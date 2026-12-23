// Copyright (c) 2025 Alexander Medvednikov. All rights reserved.
// Use of this source code is governed by a GPL license that can be found in the LICENSE file.
module main

import os
import json2
import time
import io

fn index_test_app() &App {
	return &App{
		open_files: map[string]string{}
		temp_dir:   os.temp_dir()
	}
}

fn index_test_tmpdir(tag string) string {
	dir := os.join_path(os.temp_dir(), 'vls_index_${tag}_${os.getpid()}_${time.now().unix_nano()}')
	os.mkdir_all(dir) or { assert false, 'mkdir failed: ${err}' }
	return dir
}

fn test_index_reserve_target_covers_partial_walks() {
	// A partial walk reserves what it found too, so growth toward the global
	// cap is bounded either way: both branches share this target.
	assert index_reserve_target(0, 0) == 0
	assert index_reserve_target(0, 50) == 50
	assert index_reserve_target(500, 50) == 550
	assert index_reserve_target(0, index_max_files) == index_max_files
	// Crossing the cap clamps to it rather than dropping the reservation: the
	// walk can still add entries up to the cap one at a time.
	assert index_reserve_target(12_000, 10_000) == index_max_files
	assert index_reserve_target(12_000, 20) == 12_020
	// Already at or above the cap: reserve nothing.
	assert index_reserve_target(index_max_files, 1) == 0
	assert index_reserve_target(index_max_files + 100, 1) == 0
	// Nothing new to add.
	assert index_reserve_target(500, 0) == 0
	assert index_reserve_target(0, 0) == 0
}

fn test_partial_walk_still_reserves_what_it_found() {
	// The reservation is not gated on the walk being complete: an incomplete
	// walk indexes what it found, and that count still sizes the map. The walk
	// here is genuinely partial — the budget cuts it off — rather than a
	// complete one with the scope marked afterwards.
	root := index_test_tmpdir('partial_reserve')
	defer {
		os.rmdir_all(root) or {}
	}
	for i in 0 .. 30 {
		os.write_file(os.join_path(root, 'p${i}.v'), 'module p${i}\n\nfn p${i}() {}\n') or {
			assert false, 'write fixture failed: ${err}'
			return
		}
	}
	mut app := index_test_app()
	app.index_walk_budget = 12
	assert index_reserve_target(0, 12) == 12
	app.ensure_dirs_indexed([root])
	// The walk stopped at the budget, so the scope is incomplete and only what
	// it found was indexed: the reservation counted those files.
	assert 'recursive:${root}' in app.index_incomplete_scopes, 'the walk completed'
	assert app.symbol_index.len == 12, 'got ${app.symbol_index.len}'
	assert index_reserve_target(0, 30) == 30
	// With the budget lifted the same walk completes and clears the scope.
	app.index_walk_budget = 0
	app.indexed_dirs.delete(root)
	app.ensure_dirs_indexed([root])
	assert 'recursive:${root}' !in app.index_incomplete_scopes
	assert app.symbol_index.len == 30, 'got ${app.symbol_index.len}'
}

fn test_bulk_walk_presizes_symbol_index_without_losing_entries() {
	// ensure_dirs_indexed reserves the map before a bulk walk so inserts do
	// not double the backing store repeatedly under a fragmented heap.
	mut app := index_test_app()
	app.symbol_index['file:///old.v'] = IndexEntry{}
	app.symbol_index.reserve(1000)
	assert app.symbol_index.len == 1, 'reserve must keep existing entries'
	root := index_test_tmpdir('presized')
	defer {
		os.rmdir_all(root) or {}
	}
	for i in 0 .. 50 {
		os.write_file(os.join_path(root, 'f${i}.v'), 'module main\n\nfn f${i}() {}\n') or {
			assert false, 'write fixture failed: ${err}'
			return
		}
	}
	app.ensure_dirs_indexed([root])
	assert app.symbol_index.len == 51, 'got ${app.symbol_index.len}'
	assert 'file:///old.v' in app.symbol_index
}

fn test_index_workspace_symbols_from_open_buffers() {
	mut app := index_test_app()
	app.open_files['file:///tmp/a.v'] = 'module main\n\nfn alpha() {}\n\nstruct Beta {\n\tx int\n}\n'
	app.open_files['file:///tmp/b.v'] = 'module main\n\nfn gamma() {}\n'
	// No workspace root / v.mod, so only the open buffers are indexed (no walk).
	app.ensure_dirs_indexed(app.index_query_dirs())

	all := app.query_workspace_symbols('')
	names := all.map(it.name)
	assert names.any(it == 'alpha')
	assert names.any(it == 'gamma')
	assert names.any(it == 'Beta')
	assert names.any(it == 'Beta.x')

	// Filtered query is case-insensitive and substring-based.
	betas := app.query_workspace_symbols('bet')
	assert betas.any(it.name == 'Beta')
	assert betas.all(it.name.to_lower().contains('bet'))
}

fn test_index_walk_reuses_equivalent_open_document_uri() {
	root := index_test_tmpdir('open_uri')
	defer {
		os.rmdir_all(root) or {}
	}
	path := os.join_path(root, 'main.v')
	os.write_file(path, 'module main\n\nfn stale_disk_symbol() {}\n') or {
		assert false, 'write main.v failed: ${err}'
		return
	}
	canonical_uri := path_to_uri(path)
	open_uri := canonical_uri.replace_once('file:///', 'file://localhost/')
	mut app := index_test_app()
	app.open_files[open_uri] = 'module main\n\nfn authoritative_open_symbol() {}\n'

	app.ensure_dirs_indexed([root])

	assert open_uri in app.symbol_index
	assert canonical_uri !in app.symbol_index
	assert app.query_workspace_symbols('stale_disk_symbol').len == 0
	open_symbols := app.query_workspace_symbols('authoritative_open_symbol')
	assert open_symbols.len == 1
	assert open_symbols[0].location.uri == open_uri
}

fn test_shallow_index_maps_parent_alias_to_open_buffer() {
	// A shallow walk reaching the file through a parent-directory alias must
	// still use the open buffer's URI. Constructing a second disk URI would
	// expose both the stale disk declaration and the unsaved buffer.
	root := index_test_tmpdir('parent_alias')
	defer {
		os.rmdir_all(root) or {}
	}
	sub := os.join_path(root, 'sub')
	os.mkdir_all(sub) or {
		assert false, 'mkdir failed: ${err}'
		return
	}
	util_path := os.join_path(root, 'util.v')
	os.write_file(util_path, 'module main\n\nfn old_disk_symbol() {}\n') or {
		assert false, 'write failed: ${err}'
		return
	}
	open_uri := path_to_uri(util_path)
	mut app := index_test_app()
	app.open_files[open_uri] = 'module main\n\nfn new_buffer_symbol() {}\n'
	app.reindex_uri(open_uri)
	app.ensure_dir_shallow_indexed(os.join_path(sub, '..'))

	assert open_uri in app.symbol_index
	assert path_to_uri(os.join_path(os.join_path(sub, '..'), 'util.v')) !in app.symbol_index
	assert app.query_workspace_symbols('old_disk_symbol').len == 0
	new_symbols := app.query_workspace_symbols('new_buffer_symbol')
	assert new_symbols.len == 1
	assert new_symbols[0].location.uri == open_uri
}

fn test_index_incremental_reindex_reflects_change() {
	mut app := index_test_app()
	uri := 'file:///tmp/inc.v'
	app.open_files[uri] = 'module main\n\nfn one() {}\n'
	app.reindex_uri(uri)
	assert app.query_workspace_symbols('one').len == 1
	assert app.query_workspace_symbols('two').len == 0

	// Edit the buffer and reindex: the old symbol is gone, the new one appears.
	app.open_files[uri] = 'module main\n\nfn two() {}\n'
	app.reindex_uri(uri)
	assert app.query_workspace_symbols('one').len == 0
	assert app.query_workspace_symbols('two').len == 1
}

fn test_index_reindex_skips_unchanged_content() {
	mut app := index_test_app()
	uri := 'file:///tmp/same.v'
	app.open_files[uri] = 'module main\n\nfn f() {}\n'
	app.reindex_uri(uri)
	fp1 := app.symbol_index[uri].fingerprint
	app.reindex_uri(uri) // same content
	fp2 := app.symbol_index[uri].fingerprint
	assert fp1 == fp2
}

fn test_watched_file_reindex_drops_oversized_disk_entry() {
	root := index_test_tmpdir('watched_large')
	defer {
		os.rmdir_all(root) or {}
	}
	path := os.join_path(root, 'large.v')
	uri := path_to_uri(path)
	os.write_file(path, 'module main\n\nfn before_growth() {}\n') or {
		assert false, 'write initial file failed: ${err}'
		return
	}
	mut app := index_test_app()
	app.on_did_change_watched_files(Request{
		params: json2.encode(DidChangeWatchedFilesParams{
			changes: [FileEvent{
				uri:        uri
				event_type: 1
			}]
		})
	})
	assert uri in app.symbol_index
	app.occurrences_for(uri)
	assert uri in app.ref_occurrences

	os.write_file(path, 'x'.repeat(int(index_max_file_bytes) + 1)) or {
		assert false, 'grow watched file failed: ${err}'
		return
	}
	app.on_did_change_watched_files(Request{
		params: json2.encode(DidChangeWatchedFilesParams{
			changes: [FileEvent{
				uri:        uri
				event_type: 2
			}]
		})
	})
	assert uri !in app.symbol_index
	assert uri !in app.ref_occurrences
}

fn test_open_buffer_reindex_skips_oversized_content() {
	// Open buffers bypass the disk size gate; a huge buffer must not force
	// an unbounded index build.
	root := index_test_tmpdir('open_large')
	defer {
		os.rmdir_all(root) or {}
	}
	path := os.join_path(root, 'large.v')
	uri := path_to_uri(path)
	os.write_file(path, 'module main\n\nfn small() {}\n') or {
		assert false, 'write initial file failed: ${err}'
		return
	}
	mut app := index_test_app()
	big := 'x'.repeat(int(index_max_file_bytes) + 1)
	app.open_files[uri] = big
	app.reindex_uri(uri)
	assert uri !in app.symbol_index
	assert uri !in app.ref_occurrences
	assert uri in app.index_skipped_uris
	// Shrinking the buffer below the gate re-indexes it.
	app.open_files[uri] = 'module main\n\nfn small_again() {}\n'
	app.reindex_uri(uri)
	assert uri in app.symbol_index
	assert uri !in app.index_skipped_uris
}

fn test_an_unsaved_oversized_buffer_counts_as_not_indexed() {
	// An unsaved buffer has no file on disk, so the file test alone would read
	// its skipped entry as indexed: a destructive operation would proceed over
	// references it never saw. Both completeness checks must say otherwise.
	root := index_test_tmpdir('unsaved_large')
	defer {
		os.rmdir_all(root) or {}
	}
	// The two files live in separate projects, so one scope's skipped entry
	// does not describe the other.
	large_dir := os.join_path(root, 'big')
	small_dir := os.join_path(root, 'small')
	os.mkdir_all(large_dir) or {
		assert false, 'mkdir big failed: ${err}'
		return
	}
	os.mkdir_all(small_dir) or {
		assert false, 'mkdir small failed: ${err}'
		return
	}
	small := os.join_path(small_dir, 'main.v')
	small_content := 'module main\n\nfn main() {}\n'
	os.write_file(small, small_content) or {
		assert false, 'write small file failed: ${err}'
		return
	}
	unsaved := os.join_path(large_dir, 'unsaved.v')
	unsaved_uri := path_to_uri(unsaved)
	assert !os.exists(unsaved), 'the fixture must not write the file'
	mut app := index_test_app()
	small_uri := path_to_uri(small)
	app.open_files[small_uri] = small_content
	app.open_files[unsaved_uri] = 'x'.repeat(int(index_max_file_bytes) + 1)
	app.reindex_uri(unsaved_uri)

	assert unsaved_uri in app.index_skipped_uris
	assert unsaved_uri !in app.symbol_index
	assert !app.index_is_complete_for_scope(app.index_scope_for_uri(unsaved_uri)), 'an unsaved oversized buffer reads as indexed'
	assert !app.index_is_complete(), 'an unsaved oversized buffer reads as indexed'
	// The other project's scope is unaffected by the first file's size.
	assert app.index_is_complete_for_scope(app.index_scope_for_uri(small_uri))
}

fn test_occurrences_of_an_oversized_source_are_not_built() {
	// The occurrence map of a source this large is unbounded work, and the
	// local-binding hover builds one per keystroke: the same gate the index
	// applies applies here.
	root := index_test_tmpdir('occ_large')
	defer {
		os.rmdir_all(root) or {}
	}
	path := os.join_path(root, 'large.v')
	uri := path_to_uri(path)
	os.write_file(path, 'module main\n\nfn small() {}\n') or {
		assert false, 'write initial file failed: ${err}'
		return
	}
	mut app := index_test_app()
	app.open_files[uri] = 'x'.repeat(int(index_max_file_bytes) + 1)
	occ := app.occurrences_for(uri)
	assert occ.len == 0, 'a large buffer built ${occ.len} occurrence groups'
	assert uri !in app.ref_occurrences, 'a large buffer was cached'
	// Below the gate the occurrences are built and cached as before.
	app.open_files[uri] = 'module main\n\nfn alpha() {\n\talpha()\n}\n'
	small := app.occurrences_for(uri)
	assert small.len > 0, 'a normal buffer built nothing'
	assert 'alpha' in small, 'a normal buffer is missing its names'
	assert uri in app.ref_occurrences
}

fn test_watched_file_reindex_obeys_total_entry_limit() {
	root := index_test_tmpdir('watched_count')
	defer {
		os.rmdir_all(root) or {}
	}
	path := os.join_path(root, 'beyond_limit.v')
	uri := path_to_uri(path)
	os.write_file(path, 'module main\n\nfn beyond_limit() {}\n') or {
		assert false, 'write watched file failed: ${err}'
		return
	}
	mut app := index_test_app()
	for i in 0 .. index_max_files {
		app.symbol_index['file:///already_indexed_${i}.v'] = IndexEntry{}
	}
	app.on_did_change_watched_files(Request{
		params: json2.encode(DidChangeWatchedFilesParams{
			changes: [FileEvent{
				uri:        uri
				event_type: 1
			}]
		})
	})
	assert app.symbol_index.len == index_max_files
	assert uri !in app.symbol_index
}

fn test_watched_file_reuses_equivalent_open_document_uri() {
	root := index_test_tmpdir('watched_open_uri')
	defer {
		os.rmdir_all(root) or {}
	}
	path := os.join_path(root, 'main.v')
	os.write_file(path, 'module main\n\nfn stale_disk_symbol() {}\n') or {
		assert false, 'write main.v failed: ${err}'
		return
	}
	event_uri := path_to_uri(path)
	open_uri := event_uri.replace_once('file:///', 'file://localhost/')
	mut app := index_test_app()
	app.watched_files_active = true
	app.open_files[open_uri] = 'module main\n\nfn authoritative_open_symbol() {}\n'
	app.reindex_uri(open_uri)

	app.on_did_change_watched_files(Request{
		params: json2.encode(DidChangeWatchedFilesParams{
			changes: [FileEvent{
				uri:        event_uri
				event_type: 2
			}]
		})
	})

	assert open_uri in app.symbol_index
	assert event_uri !in app.symbol_index
	assert app.query_workspace_symbols('stale_disk_symbol').len == 0
	open_symbols := app.query_workspace_symbols('authoritative_open_symbol')
	assert open_symbols.len == 1
	assert open_symbols[0].location.uri == open_uri
}

fn test_reconcile_indexed_dir_retains_entries_after_incomplete_walk() {
	mut app := index_test_app()
	kept_uri := 'file:///workspace/kept.v'
	unseen_uri := 'file:///workspace/unseen.v'
	app.symbol_index[kept_uri] = IndexEntry{}
	app.symbol_index[unseen_uri] = IndexEntry{}
	app.ref_occurrences[unseen_uri] = OccEntry{}
	present := {
		kept_uri: true
	}

	// A partial walk did not see unseen.v, but it must retain the old entry.
	app.reconcile_indexed_dir('/workspace', present, false)
	assert unseen_uri in app.symbol_index
	assert unseen_uri in app.ref_occurrences

	// The same absence after a complete walk proves the file was deleted.
	app.reconcile_indexed_dir('/workspace', present, true)
	assert kept_uri in app.symbol_index
	assert unseen_uri !in app.symbol_index
	assert unseen_uri !in app.ref_occurrences
}

fn test_index_doc_lookup() {
	mut app := index_test_app()
	app.open_files['file:///tmp/doc.v'] = 'module main\n\n// greet says hello\nfn greet() {}\n'
	app.ensure_dirs_indexed(app.index_query_dirs())
	assert app.find_indexed_doc_in_scope('greet', '/tmp', '', '') == 'greet says hello'
	assert app.find_indexed_doc_in_scope('missing', '/tmp', '', '') == ''
}

fn test_index_doc_lookup_scoped_to_project() {
	mut app := index_test_app()
	// Two unrelated projects each declare a documented `foo` in module `main`.
	app.open_files['file:///projA/lib.v'] = 'module main\n\n// A-foo does A\npub fn foo() {}\n'
	app.open_files['file:///projB/lib.v'] = 'module main\n\n// B-foo does B\npub fn foo() {}\n'
	app.ensure_dirs_indexed(app.index_query_dirs())
	// A hover in project A must not pick up project B's doc for the same name.
	assert app.find_indexed_doc_in_scope('foo', '/projA', '/projA', '') == 'A-foo does A'
	assert app.find_indexed_doc_in_scope('foo', '/projB', '/projB', '') == 'B-foo does B'
}

fn test_index_find_fn() {
	mut app := index_test_app()
	uri := 'file:///tmp/fn.v'
	app.open_files[uri] = 'module main\n\nfn target() {}\n'
	app.ensure_dirs_indexed(app.index_query_dirs())
	found_uri, sym := app.find_indexed_fn('target', false, []) or {
		assert false, 'expected to find target'
		return
	}
	assert found_uri == uri
	assert extract_simple_fn_name(sym.name) == 'target'
}

fn test_index_find_fn_restricted_to_dirs() {
	mut app := index_test_app()
	// Same simple function name in two unrelated indexed roots.
	app.open_files['file:///rootA/a.v'] = 'module main\n\nfn shared() {}\n'
	app.open_files['file:///rootB/b.v'] = 'module main\n\nfn shared() {}\n'
	app.ensure_dirs_indexed(app.index_query_dirs())

	// Restricting to rootB must return rootB's declaration, never rootA's, even
	// though rootA sorts first.
	uri_b, _ := app.find_indexed_fn('shared', false, ['/rootB']) or {
		assert false, 'expected to find shared in rootB'
		return
	}
	assert uri_b == 'file:///rootB/b.v'
	uri_a, _ := app.find_indexed_fn('shared', false, ['/rootA']) or {
		assert false, 'expected to find shared in rootA'
		return
	}
	assert uri_a == 'file:///rootA/a.v'
}

fn test_index_find_fn_skips_test_files() {
	mut app := index_test_app()
	prod := 'file:///tmp/proj/lib.v'
	test := 'file:///tmp/proj/lib_test.v'
	app.open_files[prod] = 'module main\n\nfn helper() {}\n'
	app.open_files[test] = 'module main\n\nfn helper() {}\n'
	app.ensure_dirs_indexed(app.index_query_dirs())

	// Production lookup must resolve to the production file, never the test one,
	// regardless of URI sort order (lib.v sorts before lib_test.v here, but the
	// filter is what guarantees it).
	prod_uri, _ := app.find_indexed_fn('helper', false, []) or {
		assert false, 'expected to find helper in production'
		return
	}
	assert prod_uri == prod
	assert !prod_uri.ends_with('_test.v')

	// A query originating from a test file may resolve into test declarations.
	any_uri, _ := app.find_indexed_fn('helper', true, []) or {
		assert false, 'expected to find helper with tests included'
		return
	}
	assert any_uri in [prod, test]
}

fn test_find_project_root_walks_up_to_v_mod() {
	root := index_test_tmpdir('proot')
	defer {
		os.rmdir_all(root) or {}
	}
	os.write_file(os.join_path(root, 'v.mod'), 'Module {}\n') or {
		assert false, 'write v.mod failed'
		return
	}
	nested := os.join_path(root, 'sub', 'deep')
	os.mkdir_all(nested) or {
		assert false, 'mkdir nested failed'
		return
	}
	assert find_project_root(nested) == root
	// A directory with no v.mod above it has no project root.
	no_mod := index_test_tmpdir('nomod')
	defer {
		os.rmdir_all(no_mod) or {}
	}
	assert find_project_root(no_mod) == ''
}

fn test_collect_v_files_excludes_hidden_and_heavy_dirs() {
	root := index_test_tmpdir('collect')
	defer {
		os.rmdir_all(root) or {}
	}
	os.write_file(os.join_path(root, 'main.v'), 'module main\n') or { return }
	os.mkdir_all(os.join_path(root, '.git')) or { return }
	os.write_file(os.join_path(root, '.git', 'hooked.v'), 'module main\n') or { return }
	os.mkdir_all(os.join_path(root, 'node_modules')) or { return }
	os.write_file(os.join_path(root, 'node_modules', 'dep.v'), 'module main\n') or { return }
	os.mkdir_all(os.join_path(root, 'sub')) or { return }
	os.write_file(os.join_path(root, 'sub', 'lib.v'), 'module main\n') or { return }

	mut files := []string{}
	assert collect_v_files(root, index_max_files, mut files)
	assert files.any(it.ends_with('main.v'))
	assert files.any(it.ends_with('lib.v'))
	assert files.all(!it.contains('.git'))
	assert files.all(!it.contains('node_modules'))
}

fn test_collect_v_files_excludes_out_of_tree_symlink() {
	root := index_test_tmpdir('containment')
	outside := index_test_tmpdir('outside')
	defer {
		os.rmdir_all(root) or {}
		os.rmdir_all(outside) or {}
	}
	os.write_file(os.join_path(root, 'in.v'), 'module main\n') or {
		assert false, 'write in.v failed'
		return
	}
	os.write_file(os.join_path(outside, 'out.v'), 'module main\n') or {
		assert false, 'write out.v failed'
		return
	}
	// A directory symlink inside the workspace whose target is outside it.
	os.symlink(outside, os.join_path(root, 'external')) or {
		// Symlink creation can be unavailable (permissions/filesystem); skip then.
		return
	}
	mut files := []string{}
	assert collect_v_files(root, index_max_files, mut files)
	assert files.any(it.ends_with('in.v'))
	// The out-of-tree file reachable only via the symlink must NOT be indexed.
	assert files.all(!it.ends_with('out.v'))
}

fn test_collect_v_files_excludes_out_of_tree_file_symlink() {
	root := index_test_tmpdir('file_containment')
	outside := index_test_tmpdir('file_outside')
	defer {
		os.rmdir_all(root) or {}
		os.rmdir_all(outside) or {}
	}
	os.write_file(os.join_path(root, 'in.v'), 'module main\n') or {
		assert false, 'write in.v failed'
		return
	}
	outside_file := os.join_path(outside, 'out.v')
	os.write_file(outside_file, 'module external\n') or {
		assert false, 'write out.v failed'
		return
	}
	os.symlink(outside_file, os.join_path(root, 'external.v')) or {
		// Symlink creation can be unavailable (permissions/filesystem); skip then.
		return
	}

	mut files := []string{}
	assert collect_v_files(root, index_max_files, mut files)
	assert files.any(it.ends_with('in.v'))
	assert files.all(!it.ends_with('external.v'))
}

fn test_collect_v_files_deduplicates_in_tree_file_symlink() {
	root := index_test_tmpdir('file_alias')
	defer {
		os.rmdir_all(root) or {}
	}
	real_file := os.join_path(root, 'real.v')
	os.write_file(real_file, 'module main\n\nfn unique_symbol() {}\n') or {
		assert false, 'write real.v failed: ${err}'
		return
	}
	os.symlink(real_file, os.join_path(root, 'alias.v')) or {
		// Symlink creation can be unavailable (permissions/filesystem); skip then.
		return
	}

	mut files := []string{}
	assert collect_v_files(root, index_max_files, mut files)
	assert files.len == 1
	assert normalized_index_path(files[0]) == normalized_index_path(real_file)

	mut app := index_test_app()
	app.ensure_dirs_indexed([root])
	assert app.query_workspace_symbols('unique_symbol').len == 1
	assert app.symbol_index.len == 1
}

fn test_index_scoped_to_v_mod_project_walks_disk() {
	root := index_test_tmpdir('scoped')
	defer {
		os.rmdir_all(root) or {}
	}
	os.write_file(os.join_path(root, 'v.mod'), 'Module {}\n') or { return }
	os.write_file(os.join_path(root, 'lib.v'), 'module main\n\nfn ondisk_fn() {}\n') or { return }
	// Open a different file in the same project (not the one with the symbol).
	uri := path_to_uri(os.join_path(root, 'main.v'))
	app_content := 'module main\n\nfn main() {}\n'
	os.write_file(os.join_path(root, 'main.v'), app_content) or { return }
	mut app := index_test_app()
	app.open_files[uri] = app_content

	app.ensure_dirs_indexed(app.index_query_dirs())
	// The on-disk sibling in the same v.mod project is indexed even though it was
	// never opened.
	assert app.query_workspace_symbols('ondisk_fn').len == 1
}

fn test_index_module_fn_completions_same_module_only() {
	mut app := index_test_app()
	app.open_files['file:///tmp/mod/a.v'] = 'module foo\n\npub fn helper(x int) int {\n\treturn x\n}\n'
	app.open_files['file:///tmp/mod/b.v'] = 'module foo\n\nfn main() {}\n'
	app.open_files['file:///tmp/mod/c.v'] = 'module bar\n\nfn other() {}\n'

	comps := app.collect_module_fn_completions('file:///tmp/mod/b.v', '/tmp/mod')
	// helper is a same-module (foo) sibling of b.v
	assert comps.any(it.label == 'helper')
	// other belongs to module bar and must be excluded
	assert !comps.any(it.label == 'other')
	// b.v's own functions are excluded (it is the current file)
	assert !comps.any(it.label == 'main')
}

fn test_index_module_fn_completions_scoped_to_directory() {
	mut app := index_test_app()
	// Two unrelated projects that both declare `module main`.
	app.open_files['file:///proj1/a.v'] = 'module main\n\npub fn one() {}\n'
	app.open_files['file:///proj1/b.v'] = 'module main\n\nfn main() {}\n'
	app.open_files['file:///proj2/c.v'] = 'module main\n\npub fn two() {}\n'

	comps := app.collect_module_fn_completions('file:///proj1/b.v', '/proj1')
	// A same-directory sibling in the same module is offered.
	assert comps.any(it.label == 'one')
	// A file with the same module name in a DIFFERENT directory must not leak in.
	assert !comps.any(it.label == 'two')
}

fn test_shallow_index_refreshes_and_reconciles_without_watchers() {
	root := index_test_tmpdir('shallow')
	defer {
		os.rmdir_all(root) or {}
	}
	sib := os.join_path(root, 'sib.v')
	os.write_file(sib, 'module main\n\nfn gamma() {}\n') or {
		assert false, 'write sib.v failed'
		return
	}
	mut app := index_test_app()
	app.supports_dynamic_watched_files_registration = false // no client watchers
	app.ensure_dir_shallow_indexed(root)
	assert app.query_workspace_symbols('gamma').len == 1

	// An external edit to the unopened sibling is picked up on a throttled refresh.
	os.write_file(sib, 'module main\n\nfn delta() {}\n') or {
		assert false, 'rewrite sib.v failed'
		return
	}
	app.indexed_dir_walk_ms[root] = 0
	app.ensure_dir_shallow_indexed(root)
	assert app.query_workspace_symbols('gamma').len == 0
	assert app.query_workspace_symbols('delta').len == 1

	// Deleting the sibling reconciles its entry out of the index.
	os.rm(sib) or {
		assert false, 'rm sib.v failed'
		return
	}
	app.indexed_dir_walk_ms[root] = 0
	app.ensure_dir_shallow_indexed(root)
	assert app.query_workspace_symbols('delta').len == 0
}

fn test_shallow_index_excludes_out_of_tree_file_symlink() {
	root := index_test_tmpdir('shallow_file_containment')
	outside := index_test_tmpdir('shallow_file_outside')
	defer {
		os.rmdir_all(root) or {}
		os.rmdir_all(outside) or {}
	}
	os.write_file(os.join_path(root, 'in.v'), 'module main\n\nfn inside_symbol() {}\n') or {
		assert false, 'write in.v failed: ${err}'
		return
	}
	outside_file := os.join_path(outside, 'out.v')
	os.write_file(outside_file, 'module main\n\nfn external_symbol() {}\n') or {
		assert false, 'write out.v failed: ${err}'
		return
	}
	os.symlink(outside_file, os.join_path(root, 'external.v')) or {
		// Symlink creation can be unavailable (permissions/filesystem); skip then.
		return
	}

	mut app := index_test_app()
	app.ensure_dir_shallow_indexed(root)

	assert app.query_workspace_symbols('inside_symbol').len == 1
	assert app.query_workspace_symbols('external_symbol').len == 0
	assert path_to_uri(os.join_path(root, 'external.v')) !in app.symbol_index
}

fn test_shallow_index_skips_reconciliation_after_hitting_entry_cap() {
	root := index_test_tmpdir('shallow_cap')
	defer {
		os.rmdir_all(root) or {}
	}
	new_path := os.join_path(root, 'a_new.v')
	kept_path := os.join_path(root, 'z_kept.v')
	os.write_file(new_path, 'module main\n\nfn new_symbol() {}\n') or {
		assert false, 'write new file failed: ${err}'
		return
	}
	os.write_file(kept_path, 'module main\n\nfn kept_symbol() {}\n') or {
		assert false, 'write kept file failed: ${err}'
		return
	}
	mut app := index_test_app()
	for i in 0 .. index_max_files {
		app.symbol_index['file:///already_indexed_${i}.v'] = IndexEntry{}
	}
	app.symbol_index.delete('file:///already_indexed_0.v')
	kept_uri := path_to_uri(kept_path)
	app.reindex_uri(kept_uri)
	assert app.symbol_index.len == index_max_files
	app.indexed_dir_walk_ms[root] = 0

	app.ensure_dir_shallow_indexed(root)

	assert 'shallow:${root}' in app.index_incomplete_scopes
	assert kept_uri in app.symbol_index
	assert app.query_workspace_symbols('kept_symbol').len == 1
}

// --- reference / occurrence index (P1-05) ---

fn test_extract_identifier_occurrences_skips_comments_strings_numbers() {
	content := 'fn foo() {\n\tbar := 123 // baz\n\ts := "qux"\n\tfoo()\n}\n'
	occ := extract_identifier_occurrences(content, .utf16)
	// foo: declaration (line 0) + call (line 3)
	assert occ['foo'].len == 2
	assert occ['foo'][0].line == 0
	assert occ['foo'][0].start_char == 3
	assert occ['foo'][0].end_char == 6
	assert occ['foo'][1].line == 3
	// bar assigned once
	assert occ['bar'].len == 1
	// identifiers inside a line comment (baz) and a string (qux) are not indexed
	assert 'baz' !in occ
	assert 'qux' !in occ
	// number literals are not identifiers
	assert '123' !in occ
}

fn test_extract_identifier_occurrences_indexes_string_interpolations() {
	content := "fn greet(name string) string {\n\tother := 'ignored'\n\treturn 'hello \${name} \${other.to_upper()} \$name literal_name'\n}\n"
	occ := extract_identifier_occurrences(content, .utf16)

	// The parameter plus its braced interpolation reference. Unbraced `$name`
	// is ordinary string text in current V syntax.
	assert occ['name'].len == 2
	// The declaration and its use inside a compound interpolation expression.
	assert occ['other'].len == 2
	assert occ['to_upper'].len == 1
	// Ordinary literal text remains excluded from rename candidates.
	assert 'ignored' !in occ
	assert 'hello' !in occ
	assert 'literal_name' !in occ
}

fn test_extract_identifier_occurrences_skips_raw_string_interpolation_text() {
	content := "fn helper() {}\nfn plain() {}\nfn main() {\n\traw := r'\${helper()} \$helper'\n\ttext := '\$plain \${helper()}'\n}\n"
	occ := extract_identifier_occurrences(content, .utf16)

	// Raw strings suppress all interpolation, while ordinary strings index only
	// braced expressions.
	assert occ['helper'].len == 2
	assert occ['plain'].len == 1
	assert 'r' !in occ
}

fn test_extract_identifier_occurrences_skips_c_string_prefixes() {
	content := "fn c() {}\nfn main() {\n\ttext := c'hello'\n\tprintln(text)\n}\n"
	occ := extract_identifier_occurrences(content, .utf16)

	// The declaration is indexed, but the C-string prefix and contents are not
	// references to top-level declarations with matching names.
	assert occ['c'].len == 1
	assert occ['c'][0].line == 0
	assert 'hello' !in occ
}

fn test_extract_identifier_occurrences_tracks_multiline_interpolations() {
	content := "fn helper() int { return 1 }\nfn main() {\n\tvalue := 1\n\ttext := 'result \${match value {\n\t\t1 {\n\t\t\thelper()\n\t\t}\n\t\telse { 0 }\n\t}} literal_helper'\n\thelper()\n}\n"
	occ := extract_identifier_occurrences(content, .utf16)

	// Nested braces remain part of the interpolation across line boundaries.
	// Scanning resumes as literal text after its matching closing brace.
	assert occ['helper'].len == 3
	assert occ['helper'][1].line == 5
	assert occ['helper'][2].line == 9
	assert occ['value'].len == 2
	assert 'literal_helper' !in occ
}

fn test_extract_identifier_occurrences_skips_multiline_block_comments() {
	mut content := 'fn target() {}\n/*\n'
	for _ in 0 .. reference_semantic_max_candidates + 1 {
		content += 'target\n'
	}
	content += '*/\nfn use() { target() }\n'
	occ := extract_identifier_occurrences(content, .utf16)

	// Only the declaration and real call are candidates; repeated comment text
	// cannot push rename over its semantic candidate cap.
	assert occ['target'].len == 2
}

fn test_extract_identifier_occurrences_tracks_nested_block_comments() {
	content := 'module main\n/* outer\n\t/* inner */\n\tfn helper() {}\n*/\nfn main() { helper() }\n'
	occ := extract_identifier_occurrences(content, .utf16)

	// Closing the nested comment must not expose the remainder of the outer
	// comment to identifier indexing.
	assert occ['helper'].len == 1
	assert occ['helper'][0].line == 5
}

fn test_extract_identifier_occurrences_skips_multiline_strings() {
	content := "module main\n\nfn helper() {}\n\nfn main() {\n\ttext := 'first\nhelper\nlast'\n\tprintln(text)\n}\n"
	occ := extract_identifier_occurrences(content, .utf16)

	// The declaration is indexed, but the continuation line inside the literal
	// is not treated as code. Scanning resumes after the closing quote.
	assert occ['helper'].len == 1
	assert occ['helper'][0].line == 2
	assert occ['println'].len == 1
	assert occ['text'].len == 2
}

// test_extract_identifier_occurrences_tracks_multiline_generic_lifetimes
// covers the review finding: the scanner passes only the current line to
// lifetime_at, so a `'a` opening a continuation line must fall back to the
// previous line's trailing delimiter (`[` or `,`) instead of reading the
// apostrophe as a string opener that would hide the declaration.
fn test_extract_identifier_occurrences_tracks_multiline_generic_lifetimes() {
	content := "module main\n\nfn read[\n\t'a,\n\t'b,\n\tT\n](x T) T {\n\treturn x\n}\n"
	occ := extract_identifier_occurrences(content, .utf8)
	assert occ['a'].len == 1, 'a lifetime on a continuation line must be indexed'
	assert occ['a'][0].line == 3
	assert occ['b'].len == 1
	assert occ['b'][0].line == 4
	assert occ['read'].len == 1
	assert occ['x'].len == 2

	// A multi-word string on a continuation line is still a string, even
	// with a `[` trailer: only single-letter names are lifetimes there.
	strings := "module main\n\nfn main() {\n\titems := [\n\t\t'hello',\n\t\t'world',\n\t]\n\tprintln(items)\n}\n"
	str_occ := extract_identifier_occurrences(strings, .utf8)
	assert 'hello' !in str_occ && 'world' !in str_occ, 'continuation-line strings must not be indexed'
	assert str_occ['items'].len == 2
}

// test_extract_identifier_occurrences_skips_call_argument_strings checks
// single-quoted call arguments after `(` and `,`: the immediate closing
// quote marks them as strings, so neither a phantom lifetime nor a masked
// rest-of-line may appear in the reference index.
fn test_extract_identifier_occurrences_skips_call_argument_strings() {
	content := "module main\n\nfn main() {\n\tf('a', 'b')\n\tprintln('done')\n}\n"
	occ := extract_identifier_occurrences(content, .utf8)
	assert 'a' !in occ && 'b' !in occ, 'call argument strings must not be lifetimes'
	assert occ['f'].len == 1
	assert occ['println'].len == 1
	assert 'done' !in occ, 'string contents must not be indexed'
}

fn test_extract_identifier_occurrences_skips_rune_literals() {
	content := 'fn f() {}\nfn main() {\n\tch := `f`\n\tprintln(ch)\n}\n'
	occ := extract_identifier_occurrences(content, .utf16)

	// The function declaration is indexed, but the matching rune contents are
	// literal text rather than a reference to that function.
	assert occ['f'].len == 1
	assert occ['f'][0].line == 0
	assert occ['ch'].len == 2
}

// test_extract_malformed_unterminated_never_panics (review C12) feeds inputs
// whose lexical tokens can report a line index the split-into-lines view does
// not contain (an unterminated construct straddling a trailing line). The
// reference-index tokenizer must degrade gracefully -- skip that occurrence --
// instead of indexing past `lines.len` and panicking the server. Every
// returned occurrence must keep its line inside [0, split_into_lines().len);
// that invariant is what the guards in index.v and rename.v protect.
fn test_extract_identifier_occurrences_malformed_unterminated_degrades() {
	mut app := index_test_app()
	contents := [
		'module main\n',
		'module main',
		'fn main() {\n',
		"fn main() {\n\tx := 'unterminated\n}\n",
		'/* unterminated\nfn x() {}\n',
		'module main\nfn main() {\n\tprintln(',
		'module main\n\nfn main() {\n\tprintln("\n\tprintln(\\")\n}\n',
		'module main\n\n\n\n',
		'@[broken',
		"'a\n'b\n",
	]
	for content in contents {
		lines := content.split_into_lines()
		occ := extract_identifier_occurrences(content, .utf8)
		for name, positions in occ {
			for p in positions {
				assert p.line >= 0 && p.line < lines.len, 'occurrence ${name} line ${p.line} outside [0, ${lines.len}) for malformed input: ${content}'
			}
		}
		// The index occurrence-caching path must degrade the same way.
		uri := 'file:///tmp/malformed_${content.hash()}.v'
		app.open_files[uri] = content
		cached := app.occurrences_for(uri)
		for name, positions in cached {
			for p in positions {
				assert p.line >= 0 && p.line < lines.len, 'cached occurrence ${name} line ${p.line} outside [0, ${lines.len}) for malformed input: ${content}'
			}
		}
	}
}

// test_scoped_candidates_from_facts_skips_out_of_range_occurrence (review C12)
// drives the rename/occurrence consumer with an occurrence whose line is outside
// [0, split_into_lines().len). A malformed tokenizer output must not let
// `lines[p.line]` index past the end and panic; the consumer must instead
// discard the out-of-range occurrence and keep only in-bounds ones.
fn test_scoped_candidates_from_facts_skips_out_of_range_occurrence() {
	// An operator-overload body has scopes and bindings but no `facts.functions`
	// record (fn_name is empty), so `first` stays -1 and the positions loop is not
	// shielded by function-extent narrowing: an out-of-range occurrence reaches
	// `lines[p.line]` directly and must be discarded, not indexed past the end.
	content := 'module main

type Vec []int

fn (a Vec) + (b Vec) Vec {
	r := a
	return r
}
'
	lines := content.split_into_lines()
	lexed, _ := lex_v_source(content)
	facts := build_file_facts(lines, lexed)
	mut app := App{
		position_encoding: .utf8
		open_files:        map[string]string{}
		sem_doc_cache:     map[string]SemDocCache{}
	}
	uri := 'file:///tmp/rename_guard.v'
	app.sem_doc_cache[uri] = SemDocCache{
		fingerprint: content.hash()
		local:       StageLocal{ lines: lines, facts: facts }
	}
	// Anchor at the `r` on its declaration line (byte column 1).
	anchor := Location{
		uri:   uri
		range: LSPRange{
			start: Position{ line: 5, char: 1 }
			end:   Position{ line: 5, char: 2 }
		}
	}
	positions := [
		TokenOccurrence{ line: 999, start_char: 0, end_char: 1 }, // out of range
		TokenOccurrence{ line: 6, start_char: 7, end_char: 8 }, // the `r` in `return r`
	]
	result := app.scoped_candidates_from_facts('r', uri, content, positions, anchor) or {
		// Fallback / cold-facts path: the consumer degraded to none -- still graceful.
		return
	}
	for oc in result {
		assert oc.line >= 0 && oc.line < lines.len, 'rename consumer kept out-of-range occurrence line ${oc.line}'
	}
}

fn test_occurrences_for_caches_by_fingerprint() {
	mut app := index_test_app()
	uri := 'file:///tmp/occ.v'
	app.open_files[uri] = 'module main\n\nfn a() {\n\ta()\n}\n'
	first := app.occurrences_for(uri)
	assert first['a'].len == 2
	fp1 := app.ref_occurrences[uri].fingerprint
	// Unchanged content reuses the cache entry.
	app.occurrences_for(uri)
	assert app.ref_occurrences[uri].fingerprint == fp1
	// Changing the buffer rebuilds it.
	app.open_files[uri] = 'module main\n\nfn a() {\n\ta()\n\ta()\n}\n'
	second := app.occurrences_for(uri)
	assert second['a'].len == 3
}

fn test_search_symbol_in_dirs_finds_cross_file_occurrences() {
	mut app := index_test_app()
	app.open_files['file:///tmp/r/a.v'] = 'module main\n\nfn foo() {}\n'
	app.open_files['file:///tmp/r/b.v'] = 'module main\n\nfn bar() {\n\tfoo()\n}\n'
	locs := app.search_symbol_in_dirs('foo', 0)
	// declaration in a.v + call in b.v
	assert locs.len == 2
	uris := locs.map(it.uri)
	assert uris.any(it.ends_with('a.v'))
	assert uris.any(it.ends_with('b.v'))
}

fn test_search_symbol_in_dirs_indexes_loose_unopened_siblings() {
	root := index_test_tmpdir('loose')
	defer {
		os.rmdir_all(root) or {}
	}
	// A loose multi-file module: no v.mod, no workspace root.
	a := os.join_path(root, 'a.v')
	b := os.join_path(root, 'b.v')
	os.write_file(a, 'module main\n\nfn foo() {}\n') or {
		assert false, 'write a.v failed'
		return
	}
	os.write_file(b, 'module main\n\nfn bar() {\n\tfoo()\n}\n') or {
		assert false, 'write b.v failed'
		return
	}
	mut app := index_test_app()
	// Only a.v is open; b.v is an unopened sibling that exists only on disk.
	app.open_files[path_to_uri(a)] = os.read_file(a) or { '' }

	locs := app.search_symbol_in_dirs('foo', 0)
	uris := locs.map(it.uri)
	// The declaration in the open a.v AND the call in the unopened sibling b.v
	// must both be found — otherwise rename would leave the module uncompilable.
	assert uris.any(it.ends_with('a.v'))
	assert uris.any(it.ends_with('b.v'))
}

fn test_generation_key_scopes_to_project_root() {
	root := index_test_tmpdir('genkey')
	defer {
		os.rmdir_all(root) or {}
	}
	os.write_file(os.join_path(root, 'v.mod'), 'Module {}\n') or {
		assert false, 'write v.mod failed'
		return
	}
	sub := os.join_path(root, 'sub')
	os.mkdir_all(sub) or {
		assert false, 'mkdir sub failed'
		return
	}
	mut app := index_test_app()
	// Two files in different directories of the same project share a generation
	// key (the project root), so editing one invalidates the other's cache.
	uri_a := path_to_uri(os.join_path(root, 'a.v'))
	uri_b := path_to_uri(os.join_path(sub, 'b.v'))
	assert app.generation_key(uri_a) == app.generation_key(uri_b)
	before := app.project_generation(uri_a)
	app.bump_generation(uri_b)
	assert app.project_generation(uri_a) == before + 1
}

fn test_index_refresh_discovers_new_files_without_watchers() {
	root := index_test_tmpdir('refresh')
	defer {
		os.rmdir_all(root) or {}
	}
	os.write_file(os.join_path(root, 'v.mod'), 'Module {}\n') or {
		assert false, 'write v.mod failed'
		return
	}
	os.write_file(os.join_path(root, 'a.v'), 'module main\n\nfn alpha() {}\n') or {
		assert false, 'write a.v failed'
		return
	}
	mut app := index_test_app()
	app.supports_dynamic_watched_files_registration = false // no client watchers
	app.ensure_dirs_indexed([root])
	assert app.query_workspace_symbols('alpha').len == 1
	assert app.query_workspace_symbols('beta').len == 0

	// A file created after the first walk is discovered on a throttled re-walk.
	os.write_file(os.join_path(root, 'b.v'), 'module main\n\nfn beta() {}\n') or {
		assert false, 'write b.v failed'
		return
	}
	app.indexed_dir_walk_ms[root] = 0 // force the throttle to treat the dir as stale
	app.ensure_dirs_indexed([root])
	assert app.query_workspace_symbols('beta').len == 1
}

fn test_index_completeness_is_scoped_to_relevant_project() {
	parent := index_test_tmpdir('scoped_complete')
	defer {
		os.rmdir_all(parent) or {}
	}
	root_a := os.join_path(parent, 'root_a')
	root_b := os.join_path(parent, 'root_b')
	os.mkdir_all(root_a) or {
		assert false, 'mkdir root_a failed: ${err}'
		return
	}
	os.mkdir_all(root_b) or {
		assert false, 'mkdir root_b failed: ${err}'
		return
	}
	for root in [root_a, root_b] {
		os.write_file(os.join_path(root, 'v.mod'), 'Module {}\n') or {
			assert false, 'write v.mod failed: ${err}'
			return
		}
	}
	path_a := os.join_path(root_a, 'main.v')
	os.write_file(path_a, 'module main\n\nfn target() {}\n') or {
		assert false, 'write root_a file failed: ${err}'
		return
	}
	path_b := os.join_path(root_b, 'oversized.v')
	os.write_file(path_b, 'x'.repeat(int(index_max_file_bytes) + 1)) or {
		assert false, 'write oversized root_b file failed: ${err}'
		return
	}
	mut app := index_test_app()
	app.workspace_roots = [root_a, root_b]
	app.ensure_dirs_indexed(app.index_query_dirs())
	scope_a := app.index_scope_for_uri(path_to_uri(path_a))
	scope_b := app.index_scope_for_uri(path_to_uri(path_b))

	assert app.index_is_complete_for_scope(scope_a)
	assert !app.index_is_complete_for_scope(scope_b)
	assert !app.index_is_complete()
}

fn test_index_refresh_removes_deleted_files_without_watchers() {
	root := index_test_tmpdir('reconcile')
	defer {
		os.rmdir_all(root) or {}
	}
	os.write_file(os.join_path(root, 'v.mod'), 'Module {}\n') or {
		assert false, 'write v.mod failed'
		return
	}
	os.write_file(os.join_path(root, 'a.v'), 'module main\n\nfn alpha() {}\n') or {
		assert false, 'write a.v failed'
		return
	}
	b_path := os.join_path(root, 'b.v')
	os.write_file(b_path, 'module main\n\nfn beta() {}\n') or {
		assert false, 'write b.v failed'
		return
	}
	mut app := index_test_app()
	app.supports_dynamic_watched_files_registration = false // no client watchers
	app.ensure_dirs_indexed([root])
	assert app.query_workspace_symbols('alpha').len == 1
	assert app.query_workspace_symbols('beta').len == 1

	// Delete an unopened file on disk. Without watchers there is no delete
	// notification, so a throttled refresh must reconcile it out of the index.
	os.rm(b_path) or {
		assert false, 'rm b.v failed'
		return
	}
	app.indexed_dir_walk_ms[root] = 0 // force the throttle to treat the dir as stale
	app.ensure_dirs_indexed([root])
	assert app.query_workspace_symbols('beta').len == 0
	// The surviving file is untouched.
	assert app.query_workspace_symbols('alpha').len == 1
}

fn test_index_no_refresh_when_watchers_available() {
	root := index_test_tmpdir('nowatch')
	defer {
		os.rmdir_all(root) or {}
	}
	os.write_file(os.join_path(root, 'v.mod'), 'Module {}\n') or {
		assert false, 'write v.mod failed'
		return
	}
	os.write_file(os.join_path(root, 'a.v'), 'module main\n\nfn alpha() {}\n') or {
		assert false, 'write a.v failed'
		return
	}
	mut app := index_test_app()
	app.watched_files_active = true // registration acknowledged; rely on watcher events
	app.ensure_dirs_indexed([root])
	assert app.query_workspace_symbols('alpha').len == 1

	// With watchers active, freshness comes from didChangeWatchedFiles, so a bare
	// re-index call does NOT re-walk even when the recorded walk time looks stale.
	os.write_file(os.join_path(root, 'b.v'), 'module main\n\nfn beta() {}\n') or {
		assert false, 'write b.v failed'
		return
	}
	app.indexed_dir_walk_ms[root] = 0
	app.ensure_dirs_indexed([root])
	assert app.query_workspace_symbols('beta').len == 0
}

fn test_drop_index_under_removes_folder_entries() {
	mut app := index_test_app()
	app.open_files['file:///proj/a/x.v'] = 'module main\n\nfn ax() {}\n'
	app.open_files['file:///proj/b/y.v'] = 'module main\n\nfn by() {}\n'
	app.reindex_uri('file:///proj/a/x.v')
	app.reindex_uri('file:///proj/b/y.v')
	app.occurrences_for('file:///proj/a/x.v')
	app.indexed_dirs['/proj/a'] = true

	app.drop_index_under('/proj/a')
	// Entries under /proj/a are gone; /proj/b remains.
	assert 'file:///proj/a/x.v' !in app.symbol_index
	assert 'file:///proj/a/x.v' !in app.ref_occurrences
	assert 'file:///proj/b/y.v' in app.symbol_index
	// A boundary-similar path is NOT dropped.
	assert app.indexed_dirs.len == 0
}

fn test_removed_workspace_root_keeps_only_open_buffer_indexed() {
	root := index_test_tmpdir('removed_root')
	defer {
		os.rmdir_all(root) or {}
	}
	os.write_file(os.join_path(root, 'v.mod'), 'Module {}\n') or {
		assert false, 'write v.mod failed: ${err}'
		return
	}
	open_path := os.join_path(root, 'main.v')
	sibling_path := os.join_path(root, 'sibling.v')
	os.write_file(open_path, 'module main\n\nfn disk_open_symbol() {}\n') or {
		assert false, 'write main.v failed: ${err}'
		return
	}
	os.write_file(sibling_path, 'module main\n\nfn removed_sibling_symbol() {}\n') or {
		assert false, 'write sibling.v failed: ${err}'
		return
	}
	open_uri := path_to_uri(open_path)
	mut app := index_test_app()
	app.workspace_roots = [root]
	app.open_files[open_uri] = 'module main\n\nfn retained_open_symbol() {}\n'
	app.ensure_dirs_indexed(app.index_query_dirs())
	assert app.query_workspace_symbols('removed_sibling_symbol').len == 1

	app.on_did_change_workspace_folders(Request{
		params: json2.encode(DidChangeWorkspaceFoldersParams{
			event: WorkspaceFoldersChangeEvent{
				removed: [WorkspaceFolder{
					uri: path_to_uri(root)
				}]
			}
		})
	})
	app.ensure_dirs_indexed(app.index_query_dirs())
	app.ensure_loose_file_dirs_shallow_indexed()

	assert app.index_query_dirs().len == 0
	assert open_uri in app.symbol_index
	assert app.query_workspace_symbols('retained_open_symbol').len == 1
	assert app.query_workspace_symbols('removed_sibling_symbol').len == 0

	app.on_did_change_workspace_folders(Request{
		params: json2.encode(DidChangeWorkspaceFoldersParams{
			event: WorkspaceFoldersChangeEvent{
				added: [WorkspaceFolder{
					uri: path_to_uri(root)
				}]
			}
		})
	})
	app.ensure_dirs_indexed(app.index_query_dirs())
	assert app.query_workspace_symbols('removed_sibling_symbol').len == 1
}

fn test_index_large_multifile_project_stays_complete_and_incremental() {
	root := index_test_tmpdir('many_files')
	defer {
		os.rmdir_all(root) or {}
	}
	os.write_file(os.join_path(root, 'v.mod'), "Module {\n\tname: 'large_index_test'\n}\n") or {
		assert false, 'write v.mod failed: ${err}'
		return
	}

	file_count := 1500
	files_per_dir := 50
	for i in 0 .. file_count {
		dir := os.join_path(root, 'module_${i / files_per_dir:02}')
		os.mkdir_all(dir) or {
			assert false, 'mkdir ${dir} failed: ${err}'
			return
		}
		mut body := 'module large_index_test\n\nfn stress_symbol_${i}() int {\n\treturn ${i}\n}\n'
		if i == 0 {
			body += '\nfn shared_stress_symbol() {}\n'
		}
		if i == file_count - 1 {
			body += '\nfn use_shared_stress_symbol() {\n\tshared_stress_symbol()\n}\n'
		}
		os.write_file(os.join_path(dir, 'file_${i:04}.v'), body) or {
			assert false, 'write stress file ${i} failed: ${err}'
			return
		}
	}

	mut app := index_test_app()
	app.workspace_roots = [root]
	app.watched_files_active = true
	app.ensure_dirs_indexed([root])

	assert app.symbol_index.len == file_count
	assert app.index_is_complete()
	assert app.query_workspace_symbols('stress_symbol_0').any(it.name == 'stress_symbol_0')
	assert app.query_workspace_symbols('stress_symbol_749').any(it.name == 'stress_symbol_749')
	assert app.query_workspace_symbols('stress_symbol_1499').any(it.name == 'stress_symbol_1499')

	shared_locations := app.search_symbol_in_dirs('shared_stress_symbol', 0)
	assert shared_locations.len == 2
	assert shared_locations.any(it.range.start.line == 6)
	assert shared_locations.any(it.range.start.line == 7)

	changed_path := os.join_path(root, 'module_14', 'file_0749.v')
	changed_uri := path_to_uri(changed_path)
	os.write_file(changed_path, 'module large_index_test\n\nfn stress_symbol_reindexed() int {\n\treturn 749\n}\n') or {
		assert false, 'rewrite stress file failed: ${err}'
		return
	}
	app.on_did_change_watched_files(Request{
		params: json2.encode(DidChangeWatchedFilesParams{
			changes: [FileEvent{
				uri:        changed_uri
				event_type: 2
			}]
		})
	})
	assert app.symbol_index.len == file_count
	assert app.query_workspace_symbols('stress_symbol_749').len == 0
	assert app.query_workspace_symbols('stress_symbol_reindexed').len == 1
}

fn test_large_vlang_v_workspace_from_env() {
	configured_root := os.getenv('VLS_VLANG_V_REPO')
	if configured_root == '' {
		return
	}
	root := os.real_path(configured_root)
	assert os.is_file(os.join_path(root, 'v.mod')), 'VLS_VLANG_V_REPO must point at a vlang/v checkout'

	mut files := []string{}
	assert collect_v_files(root, index_max_files, mut files), 'vlang/v walk must finish without hitting index bounds'
	assert files.len >= 2000, 'expected a large vlang/v checkout, found only ${files.len} V files'

	mut app := index_test_app()
	app.workspace_roots = [root]
	app.watched_files_active = true
	app.ensure_dirs_indexed([root])

	// On Windows the index has a stricter aggregate source-byte ceiling:
	// a complete index is preferred, but a memory-safe partial index must
	// explicitly refuse destructive requests rather than exhaust the GC heap.
	if app.index_is_complete() {
		assert app.symbol_index.len >= 2000
		assert app.index_skipped_uris.len == 0
		assert app.symbol_index.len == files.len
	} else {
		assert app.symbol_index.len > 0
		assert app.symbol_index.len < files.len
		assert app.index_skipped_uris.len > 0
		assert 'recursive:${root}' in app.index_incomplete_scopes
		assert !app.index_is_complete_for_scope(IndexScope{
			dir:       root
			recursive: true
		})
	}

	mut outline_bytes := u64(0)
	for _, entry in app.symbol_index {
		assert entry.compact
		outline_bytes += u64(entry.outline.names.len) + u64(entry.outline.rows.cap) * sizeof(OutlineRow[u16])
		outline_bytes += u64(entry.outline.wide.cap) * sizeof(OutlineRow[int])
	}
	assert outline_bytes > 0
	eprintln('${app.symbol_index.len} files, ${outline_bytes} bytes of outline data')
	preferences := app.query_workspace_symbols('Preferences')
	assert app.fuzzy_uri_cache.len == 0
	if preferences.len == 0 {
		// The source-byte budget may stop before the file defining this symbol.
		assert !app.index_is_complete()
		return
	}
	preferences_uri := preferences[0].location.uri
	preference_occurrences := app.occurrences_for(preferences_uri)
	assert preference_occurrences['Preferences'].len > 0

	if main_uri, main_symbol := app.find_indexed_fn('main', false, [
		os.join_path(root, 'cmd'),
	]) {
		assert main_uri.starts_with(path_to_uri(os.join_path(root, 'cmd')))
		assert main_symbol.name == 'main'
	} else {
		// A bounded partial index may not have visited the cmd directory.
		assert !app.index_is_complete(), 'complete workspace must contain a production main'
	}
}

fn test_index_encode_range_chars_converts_byte_cols_to_encoding() {
	r := LSPRange{
		start: Position{
			line: 0
			char: 2
		}
		end:   Position{
			line: 1
			char: 3
		}
	}
	lines := ['abcdef', 'xyz']
	got := encode_range_chars(r, lines, .utf8)
	assert got.start.line == 0, 'start line is preserved'
	assert got.start.char == 2, 'utf-8 start col passes through'
	assert got.end.line == 1, 'end line is preserved'
	assert got.end.char == 3, 'utf-8 end col passes through'
	oob := LSPRange{
		start: Position{
			line: 9
			char: 4
		}
		end:   Position{
			line: 9
			char: 6
		}
	}
	oob_got := encode_range_chars(oob, lines, .utf8)
	assert oob_got.start.line == 9, 'out-of-range start line is preserved'
	assert oob_got.start.char == 0, 'out-of-range line measures against empty text'
	assert oob_got.end.char == 0, 'out-of-range end col measures against empty text'
}

fn test_index_ascii_fast_path_includes_source_whitespace() {
	ascii := 'module probe\r\nstruct Alpha {\r\n\tvalue int\r\n}\r\n'
	assert source_has_single_unit_bytes(ascii)
	assert !source_has_single_unit_bytes(ascii + '// café')
	for text in [ascii, ascii.replace('value int', 'value string = "🚀"')] {
		for encoding in [PositionEncoding.utf8, .utf16, .utf32] {
			expected := encode_document_symbols(parse_document_symbols(text), text.split_into_lines(),
				encoding)
			entry := build_index_entry(text, encoding, text.hash())
			assert entry.doc_symbols == expected
		}
	}
}

fn test_index_encode_range_chars_counts_multibyte_units_in_utf16() {
	r := LSPRange{
		start: Position{
			line: 0
			char: 2
		}
		end:   Position{
			line: 0
			char: 3
		}
	}
	// U+00E9 is two bytes in UTF-8 but one UTF-16 unit.
	got := encode_range_chars(r, ['éx'], .utf16)
	assert got.start.char == 1, 'two leading bytes are one utf-16 unit'
	assert got.end.char == 2, 'three leading bytes are two utf-16 units'
}

fn test_index_path_is_in_index_scope_matches_recursive_scope() {
	assert !path_is_in_index_scope('/a/b/c.v', IndexScope{}), 'empty scope matches nothing'
	rec := IndexScope{
		dir:       '/a/b'
		recursive: true
	}
	assert path_is_in_index_scope('/a/b/c.v', rec), 'direct child is in recursive scope'
	assert path_is_in_index_scope('/a/b/sub/c.v', rec), 'nested child is in recursive scope'
	assert !path_is_in_index_scope('/a/barley/c.v', rec), 'name with shared prefix is not inside'
	assert !path_is_in_index_scope('/a/c.v', rec), 'sibling is not in recursive scope'
}

fn test_index_path_is_in_index_scope_shallow_matches_same_dir_only() {
	dir := os.join_path(os.temp_dir(), 'vls_scope_${os.getpid()}_${time.now().unix_nano()}')
	os.mkdir_all(dir) or { assert false, 'mkdir failed: ${err}' }
	defer {
		os.rmdir_all(dir) or {}
	}
	sub := os.join_path(dir, 'sub')
	os.mkdir_all(sub) or { assert false, 'mkdir sub failed: ${err}' }
	shallow := IndexScope{
		dir: dir
	}
	assert path_is_in_index_scope(os.join_path(dir, 'a.v'), shallow), 'file in scope dir matches'
	assert !path_is_in_index_scope(os.join_path(sub, 'b.v'), shallow), 'file in subdir does not match shallow scope'
}

fn test_index_uri_is_in_index_scope_delegates_to_path_scope() {
	dir := os.join_path(os.temp_dir(), 'vls_uri_scope_${os.getpid()}_${time.now().unix_nano()}')
	os.mkdir_all(dir) or { assert false, 'mkdir failed: ${err}' }
	defer {
		os.rmdir_all(dir) or {}
	}
	uri := path_to_uri(os.join_path(dir, 'a.v'))
	rec := IndexScope{
		dir:       dir
		recursive: true
	}
	assert uri_is_in_index_scope(uri, rec), 'uri under recursive dir is in scope'
	assert !uri_is_in_index_scope(uri, IndexScope{}), 'empty scope matches no uri'
}

fn test_index_uri_within_any_matches_paths_under_dirs() {
	dir := os.join_path(os.temp_dir(), 'vls_within_${os.getpid()}_${time.now().unix_nano()}')
	os.mkdir_all(dir) or { assert false, 'mkdir failed: ${err}' }
	defer {
		os.rmdir_all(dir) or {}
	}
	uri := path_to_uri(os.join_path(dir, 'a.v'))
	assert uri_within_any(uri, [dir]), 'uri under dir matches'
	assert !uri_within_any(uri, [os.join_path(dir, 'sub')]), 'uri outside subdir does not match'
	assert !uri_within_any(uri, []string{}), 'empty dir list matches nothing'
}

// --- trigram/fuzzy workspace symbol ranking (see fuzzy_index.v) ---

fn test_fuzzy_normalize_drops_underscores_and_case() {
	assert fuzzy_normalize('Helper_Name') == 'helpername', 'underscore and case are dropped'
	assert fuzzy_normalize('abc') == 'abc', 'plain names pass through'
	assert fuzzy_normalize('') == '', 'empty stays empty'
}

fn test_fuzzy_trigrams_cap_bounds_memory() {
	assert fuzzy_trigrams('ab').len == 0, 'names shorter than 3 contribute no trigrams'
	assert fuzzy_trigrams('abc') == ['abc'], 'a 3-letter name yields its single trigram'
	tris := fuzzy_trigrams('abcdefghijklmnopqrstuvwxyz0123456789')
	assert tris.len == fuzzy_trigram_max_per_symbol, 'long names are capped, got ${tris.len}'
	assert tris[0] == 'abc', 'trigrams keep first-seen order'
}

fn test_query_workspace_symbols_ranks_overlap_then_match_class() {
	mut app := index_test_app()
	app.open_files['file:///tmp/fuzzy_rank.v'] = 'module main\n\nfn alphabet() {}\n\nfn xxalphabet() {}\n\nfn axlphabet() {}\n'
	app.ensure_dirs_indexed(app.index_query_dirs())
	got := app.query_workspace_symbols('alphabet').map(it.name)
	assert got == ['alphabet', 'xxalphabet', 'axlphabet'], 'exact, then higher-overlap substring, then subsequence-only, got ${got}'
}

fn test_query_workspace_symbols_matches_underscore_insensitive_and_subsequence() {
	mut app := index_test_app()
	app.open_files['file:///tmp/fuzzy_sub.v'] = 'module main\n\nfn helper_name() {}\n\nfn unrelated() {}\n'
	app.ensure_dirs_indexed(app.index_query_dirs())
	exact := app.query_workspace_symbols('helpername').map(it.name)
	assert exact == ['helper_name'], 'underscore-insensitive exact match, got ${exact}'
	sub := app.query_workspace_symbols('hlprnm').map(it.name)
	assert sub == ['helper_name'], 'subsequence-only match with zero trigram overlap, got ${sub}'
}

fn test_query_workspace_symbols_short_query_keeps_substring_recall() {
	mut app := index_test_app()
	app.open_files['file:///tmp/fuzzy_short.v'] = 'module main\n\nfn alpha() {}\n\nfn beta() {}\n'
	app.ensure_dirs_indexed(app.index_query_dirs())
	got := app.query_workspace_symbols('al').map(it.name)
	assert got == ['alpha'], 'two-letter query keeps legacy substring recall, got ${got}'
}

fn test_fuzzy_ranking_follows_reindex_and_drop_without_resident_cache() {
	mut app := index_test_app()
	uri := 'file:///tmp/fuzzy_inc.v'
	app.open_files[uri] = 'module main\n\nfn one() {}\n'
	app.reindex_uri(uri)
	assert app.query_workspace_symbols('one').len == 1
	app.open_files[uri] = 'module main\n\nfn two() {}\n'
	app.reindex_uri(uri)
	assert app.query_workspace_symbols('one').len == 0, 'old symbol must not match'
	assert app.query_workspace_symbols('two').len == 1, 'new symbol must match'
	app.drop_index_uri(uri)
	assert app.query_workspace_symbols('two').len == 0, 'dropped uri yields no symbols'
}

fn test_fuzzy_long_names_remain_ranked_with_bounded_on_demand_trigrams() {
	mut app := index_test_app()
	uri := 'file:///tmp/fuzzy_cap.v'
	long_name := 'abcdefghijklmnopqrstuvwxyz0123456789'
	app.open_files[uri] = 'module main\n\nfn ${long_name}() {}\n'
	app.reindex_uri(uri)
	assert fuzzy_trigrams(fuzzy_normalize(long_name)).len == fuzzy_trigram_max_per_symbol
	assert app.query_workspace_symbols(long_name).any(it.name == long_name), 'long symbol still ranks as an exact match'
}

// index_request_refresh_app returns an app whose read requests answer from the
// index and leave a refresh to the background worker, over `root` as its project.
fn index_request_refresh_app(root string) (&App, &IndexRefreshScheduler) {
	mut app := index_test_app()
	mut scheduler := new_index_refresh_scheduler()
	app.index_refresh = scheduler
	app.supports_dynamic_watched_files_registration = false // no client watchers
	app.ensure_dirs_indexed([root])
	return app, scheduler
}

fn test_indexed_for_request_answers_from_the_index_as_it_stands() {
	root := index_test_tmpdir('request_nowalk')
	defer {
		os.rmdir_all(root) or {}
	}
	os.write_file(os.join_path(root, 'v.mod'), 'Module {}\n') or {
		assert false, 'write v.mod failed: ${err}'
		return
	}
	os.write_file(os.join_path(root, 'a.v'), 'module main\n\nfn alpha() {}\n') or {
		assert false, 'write a.v failed: ${err}'
		return
	}
	mut app, scheduler := index_request_refresh_app(root)
	assert app.query_workspace_symbols('alpha').len == 1, 'the project walk indexed a.v'
	assert app.query_workspace_symbols('beta').len == 0, 'beta does not exist yet'

	// A file created after the walk makes the directory stale for the next
	// request: its throttle has expired and it would be re-walked.
	os.write_file(os.join_path(root, 'b.v'), 'module main\n\nfn beta() {}\n') or {
		assert false, 'write b.v failed: ${err}'
		return
	}
	app.indexed_dir_walk_ms[root] = 0

	app.ensure_indexed_for_request([root])
	assert app.query_workspace_symbols('alpha').len == 1, 'the already-indexed symbol is still answered from the index'
	assert app.query_workspace_symbols('beta').len == 0, 'a read request must not walk the workspace: it answered with the symbol of the file it had not indexed'

	// The refresh did run, on the background worker: joining it and merging its
	// result is what makes the new file visible.
	app.stop_index_refresh()
	assert scheduler.refreshes == 1, 'the request left exactly one refresh for the worker, got ${scheduler.refreshes}'
	app.apply_index_refresh_results()
	assert app.query_workspace_symbols('beta').len == 1, 'the background refresh indexed the file it found'
	assert app.query_workspace_symbols('alpha').len == 1, 'the untouched file keeps its entry'
}

fn test_index_refresh_requests_code_lens_refresh() {
	root := index_test_tmpdir('code_lens_refresh')
	defer {
		os.rmdir_all(root) or {}
	}
	os.write_file(os.join_path(root, 'v.mod'), 'Module {}\n') or {
		assert false, 'write v.mod failed: ${err}'
		return
	}
	os.write_file(os.join_path(root, 'a.v'), 'module main\n\nfn alpha() {}\n') or {
		assert false, 'write a.v failed: ${err}'
		return
	}
	mut app, _ := index_request_refresh_app(root)
	app.capture_output = true
	app.supports_code_lens_refresh = true
	os.write_file(os.join_path(root, 'b.v'), 'module main\n\nfn beta() {}\n') or {
		assert false, 'write b.v failed: ${err}'
		return
	}
	app.indexed_dir_walk_ms[root] = 0 // the next request sees the walk as stale
	app.ensure_indexed_for_request([root])
	app.stop_index_refresh()
	app.apply_index_refresh_results()
	refreshes := app.captured_output.filter(it.contains('"method":"workspace/codeLens/refresh"'))
	assert refreshes.len == 1, 'one merged refresh asks for one CodeLens refresh, got ${refreshes.len}'
	assert refreshes[0].contains('"id":'), refreshes[0]

	// A client that did not advertise refreshSupport must not receive the request.
	mut quiet, _ := index_request_refresh_app(root)
	quiet.capture_output = true
	quiet.indexed_dir_walk_ms[root] = 0
	quiet.ensure_indexed_for_request([root])
	quiet.stop_index_refresh()
	quiet.apply_index_refresh_results()
	assert quiet.captured_output.len == 0, quiet.captured_output.join('')
}

// idle_wait_for_message runs one request-loop idle wait and reports on
// `observed` whether it handled a finished index refresh (true) or a client
// message (false).
fn idle_wait_for_message(mut app App, incoming chan IncomingMessage, index_wake chan bool, observed chan bool) {
	if _ := app.wait_for_next_message(incoming, index_wake) {
		observed <- false
	} else {
		observed <- true
	}
}

fn test_finished_index_refresh_reaches_an_idle_request_loop() {
	root := index_test_tmpdir('idle_wake')
	defer {
		os.rmdir_all(root) or {}
	}
	os.write_file(os.join_path(root, 'v.mod'), 'Module {}\n') or {
		assert false, 'write v.mod failed: ${err}'
		return
	}
	os.write_file(os.join_path(root, 'a.v'), 'module main\n\nfn alpha() {}\n') or {
		assert false, 'write a.v failed: ${err}'
		return
	}
	mut app, scheduler := index_request_refresh_app(root)
	app.capture_output = true
	app.supports_code_lens_refresh = true
	os.write_file(os.join_path(root, 'b.v'), 'module main\n\nfn beta() {}\n') or {
		assert false, 'write b.v failed: ${err}'
		return
	}
	app.indexed_dir_walk_ms[root] = 0 // the next read request sees the walk as stale
	app.ensure_indexed_for_request([root])
	assert app.query_workspace_symbols('beta').len == 0, 'the request answered from the index and left the walk to the worker'

	// The client sends nothing else: only the finished refresh can wake the
	// request loop, and handling it must merge the walk and ask for the lenses.
	incoming := chan IncomingMessage{cap: 1}
	observed := chan bool{cap: 1}
	spawn idle_wait_for_message(mut app, incoming, scheduler.wake, observed)
	mut drained := false
	select {
		handled := <-observed {
			drained = handled
		}
		5 * time.second {
			incoming <- IncomingMessage{ content: 'timeout' }
			_ := <-observed
			assert false, 'the finished refresh did not wake the idle request loop'
		}
	}
	assert drained, 'the idle wait handled a client message instead of the refresh'
	assert app.query_workspace_symbols('beta').len == 1, 'the refresh was merged without another index query'
	refreshes := app.captured_output.filter(it.contains('"method":"workspace/codeLens/refresh"'))
	assert refreshes.len == 1, 'the merge asked for one CodeLens refresh, got ${refreshes.len}'
}

// IdleWakeReader is a request reader whose stream stays open until the test
// closes it: the request loop has nothing to read, so only the background
// index refresh can wake it.
@[heap]
struct IdleWakeReader {
	lines chan string
}

fn (mut reader IdleWakeReader) read_line() !string {
	_ := <-reader.lines or { return io.Eof{} }
	return ''
}

fn (mut reader IdleWakeReader) read(mut _buf []u8) !int {
	return io.Eof{}
}

// close_reader_after_index_merge keeps the request loop idle until the
// background walk is published, then ends the session by closing the stream.
// The worker closes worker_done only after it published its result, so the wake
// token is already waiting when the loop is released.
fn close_reader_after_index_merge(mut scheduler IndexRefreshScheduler, lines chan string) {
	_ := <-scheduler.worker_done or { false }
	time.sleep(time.second) // the idle loop merges the walk as soon as it is woken
	lines.close()
}

fn test_finished_index_refresh_reaches_the_idle_request_loop() {
	root := index_test_tmpdir('idle_loop')
	defer {
		os.rmdir_all(root) or {}
	}
	os.write_file(os.join_path(root, 'v.mod'), 'Module {}\n') or {
		assert false, 'write v.mod failed: ${err}'
		return
	}
	os.write_file(os.join_path(root, 'a.v'), 'module main\n\nfn alpha() {}\n') or {
		assert false, 'write a.v failed: ${err}'
		return
	}
	mut app, scheduler := index_request_refresh_app(root)
	app.capture_output = true
	app.supports_code_lens_refresh = true
	os.write_file(os.join_path(root, 'b.v'), 'module main\n\nfn beta() {}\n') or {
		assert false, 'write b.v failed: ${err}'
		return
	}
	app.indexed_dir_walk_ms[root] = 0 // the next read request sees the walk as stale
	app.ensure_indexed_for_request([root])
	assert app.query_workspace_symbols('beta').len == 0, 'the request answered from the index and left the walk to the worker'

	// No further client request is sent: the loop is idle from here on and
	// must still merge the finished walk and ask for the CodeLens refresh.
	mut reader := &IdleWakeReader{
		lines: chan string{}
	}
	spawn close_reader_after_index_merge(mut scheduler, reader.lines)
	app.handle_requests(mut reader)

	assert app.query_workspace_symbols('beta').len == 1, 'the idle loop merged the finished walk'
	refreshes := app.captured_output.filter(it.contains('"method":"workspace/codeLens/refresh"'))
	assert refreshes.len == 1, 'the merge asked for one CodeLens refresh, got ${refreshes.len}'
}

fn test_indexed_for_request_coalesces_a_burst_of_requests() {
	root := index_test_tmpdir('request_burst')
	defer {
		os.rmdir_all(root) or {}
	}
	os.write_file(os.join_path(root, 'v.mod'), 'Module {}\n') or {
		assert false, 'write v.mod failed: ${err}'
		return
	}
	os.write_file(os.join_path(root, 'a.v'), 'module main\n\nfn alpha() {}\n') or {
		assert false, 'write a.v failed: ${err}'
		return
	}
	mut app, scheduler := index_request_refresh_app(root)
	os.write_file(os.join_path(root, 'b.v'), 'module main\n\nfn beta() {}\n') or {
		assert false, 'write b.v failed: ${err}'
		return
	}
	app.indexed_dir_walk_ms[root] = 0 // a refresh is due on every one of these

	for _ in 0 .. 20 {
		app.ensure_indexed_for_request([root])
	}
	assert scheduler.workers_started == 1, 'a burst of 20 requests started ${scheduler.workers_started} workers'

	app.stop_index_refresh()
	assert scheduler.refreshes == 1, 'a burst of 20 requests ran ${scheduler.refreshes} refreshes'
	assert scheduler.pending.len == 0, 'the queue must be drained when the worker ends'
	assert scheduler.reindexed_files == 1, 'the one refresh indexed the one new file, got ${scheduler.reindexed_files}'
	app.apply_index_refresh_results()
	assert app.query_workspace_symbols('beta').len == 1, 'the one refresh merged the one new file'

	// A stopped scheduler starts no thread again, even for a directory that went
	// stale again afterwards.
	app.indexed_dir_walk_ms[root] = 0
	for _ in 0 .. 10 {
		app.ensure_indexed_for_request([root])
	}
	assert scheduler.workers_started == 1, 'a stopped scheduler starts no further worker, ${scheduler.workers_started} started'
	assert app.query_workspace_symbols('alpha').len == 1, 'the index still answers from what the one refresh merged'
}

fn test_watcher_event_still_indexes_on_the_request_thread() {
	root := index_test_tmpdir('watcher_sync')
	defer {
		os.rmdir_all(root) or {}
	}
	// The scheduler is in place, so only the watcher's own path can explain the
	// file being indexed without waiting for the worker.
	_, scheduler := index_request_refresh_app(root)
	path := os.join_path(root, 'watched.v')
	uri := path_to_uri(path)
	os.write_file(path, 'module main\n\nfn watched_symbol() {}\n') or {
		assert false, 'write watched.v failed: ${err}'
		return
	}
	mut app := index_test_app()
	app.index_refresh = scheduler

	app.on_did_change_watched_files(Request{
		params: json2.encode(DidChangeWatchedFilesParams{
			changes: [FileEvent{
				uri:        uri
				event_type: 1
			}]
		})
	})

	assert uri in app.symbol_index, 'a watcher event indexes the file on the thread it arrived on'
	assert app.query_workspace_symbols('watched_symbol').len == 1, 'a watcher event needs no background refresh to be visible'
	assert scheduler.workers_started == 0, 'a watcher event schedules no background refresh, ${scheduler.workers_started} started'
}

fn test_shutdown_joins_the_background_index_worker() {
	root := index_test_tmpdir('shutdown_join')
	defer {
		os.rmdir_all(root) or {}
	}
	os.write_file(os.join_path(root, 'v.mod'), 'Module {}\n') or {
		assert false, 'write v.mod failed: ${err}'
		return
	}
	os.write_file(os.join_path(root, 'a.v'), 'module main\n\nfn alpha() {}\n') or {
		assert false, 'write a.v failed: ${err}'
		return
	}
	mut app, scheduler := index_request_refresh_app(root)
	os.write_file(os.join_path(root, 'b.v'), 'module main\n\nfn beta() {}\n') or {
		assert false, 'write b.v failed: ${err}'
		return
	}
	app.indexed_dir_walk_ms[root] = 0
	app.ensure_indexed_for_request([root])
	assert app.query_workspace_symbols('beta').len == 0, 'the request answered before the refresh landed'

	app.stop_index_refresh()
	assert scheduler.refreshes == 1, 'shutdown joined the worker: the refresh had not finished (${scheduler.refreshes} done)'
	assert scheduler.results.len == 1, 'the finished refresh is published for the merge'
	assert !scheduler.worker_running, 'no worker may outlive the join'
	app.apply_index_refresh_results()
	assert app.query_workspace_symbols('beta').len == 1, 'the joined refresh left its result to merge'
}

fn test_background_refresh_skips_unchanged_files_by_fingerprint() {
	root := index_test_tmpdir('request_fingerprint')
	defer {
		os.rmdir_all(root) or {}
	}
	os.write_file(os.join_path(root, 'v.mod'), 'Module {}\n') or {
		assert false, 'write v.mod failed: ${err}'
		return
	}
	os.write_file(os.join_path(root, 'a.v'), 'module main\n\nfn alpha() {}\n') or {
		assert false, 'write a.v failed: ${err}'
		return
	}
	os.write_file(os.join_path(root, 'b.v'), 'module main\n\nfn beta() {}\n') or {
		assert false, 'write b.v failed: ${err}'
		return
	}
	mut app, scheduler := index_request_refresh_app(root)
	uri_a := path_to_uri(os.join_path(root, 'a.v'))
	fingerprint_a := app.symbol_index[uri_a].fingerprint
	assert app.symbol_index.len == 2, 'both files were indexed, got ${app.symbol_index.len}'

	// A refresh with nothing changed on disk parses nothing: the fingerprint of
	// every entry already matches the content on disk, which is what keeps an
	// unchanged workspace from being re-parsed on every throttled refresh.
	app.indexed_dir_walk_ms[root] = 0
	app.ensure_indexed_for_request([root])
	app.stop_index_refresh()
	app.apply_index_refresh_results()
	assert scheduler.refreshes == 1, 'one refresh ran, got ${scheduler.refreshes}'
	assert scheduler.skipped_files == 2, 'the refresh skipped both unchanged files, got ${scheduler.skipped_files}'
	assert scheduler.reindexed_files == 0, 'no unchanged file was re-parsed, got ${scheduler.reindexed_files}'
	assert app.symbol_index.len == 2, 'the index still holds exactly the two entries, got ${app.symbol_index.len}'
	assert app.symbol_index[uri_a].fingerprint == fingerprint_a, 'the untouched file keeps its entry'
	assert app.query_workspace_symbols('alpha').len == 1, 'the untouched file is still findable'
}

fn test_background_refresh_reindexes_the_file_that_changed() {
	// The control for the skip above: the same background path on the same shape
	// of project does pick up an edit to an unopened file, so a skipped file is
	// the fingerprint deciding and not a refresh that does nothing.
	root := index_test_tmpdir('request_edit')
	defer {
		os.rmdir_all(root) or {}
	}
	os.write_file(os.join_path(root, 'v.mod'), 'Module {}\n') or {
		assert false, 'write v.mod failed: ${err}'
		return
	}
	os.write_file(os.join_path(root, 'a.v'), 'module main\n\nfn alpha() {}\n') or {
		assert false, 'write a.v failed: ${err}'
		return
	}
	b_path := os.join_path(root, 'b.v')
	os.write_file(b_path, 'module main\n\nfn beta() {}\n') or {
		assert false, 'write b.v failed: ${err}'
		return
	}
	mut app, scheduler := index_request_refresh_app(root)
	uri_a := path_to_uri(os.join_path(root, 'a.v'))
	fingerprint_a := app.symbol_index[uri_a].fingerprint

	os.write_file(b_path, 'module main\n\nfn gamma() {}\n') or {
		assert false, 'rewrite b.v failed: ${err}'
		return
	}
	app.indexed_dir_walk_ms[root] = 0
	app.ensure_indexed_for_request([root])
	app.stop_index_refresh()
	app.apply_index_refresh_results()
	assert scheduler.reindexed_files == 1, 'the edited file was re-parsed, got ${scheduler.reindexed_files}'
	assert scheduler.skipped_files == 1, 'the other file was skipped, got ${scheduler.skipped_files}'
	assert app.query_workspace_symbols('gamma').len == 1, 'the refreshed index has the new symbol'
	assert app.query_workspace_symbols('beta').len == 0, 'the refreshed index dropped the old symbol'
	assert app.symbol_index[uri_a].fingerprint == fingerprint_a, 'the untouched file still keeps its entry'
	assert app.symbol_index.len == 2, 'the refresh added no entry, got ${app.symbol_index.len}'
}

// A background scan may have read stale bytes when the filesystem watcher
// replaces or deletes that file before the scan's result reaches the App.
// The old scan must neither restore the previous symbols nor claim completion.
fn test_background_refresh_does_not_overwrite_newer_watcher_symbols() {
	root := index_test_tmpdir('refresh_watcher_edit')
	defer {
		os.rmdir_all(root) or {}
	}
	path := os.join_path(root, 'item.v')
	uri := path_to_uri(path)
	os.write_file(path, 'module main\n\nfn original() {}\n') or { panic(err) }
	mut app := index_test_app()
	app.ensure_dirs_indexed([root])
	job := app.index_refresh_job(root)
	os.write_file(path, 'module main\n\nfn scanned() {}\n') or { panic(err) }
	mut result := app.run_recursive_index_refresh(job)
	assert result.entries.len == 1
	os.write_file(path, 'module main\n\nfn latest() {}\n') or { panic(err) }
	app.on_did_change_watched_files(Request{
		params: json2.encode(DidChangeWatchedFilesParams{
			changes: [FileEvent{
				uri:        uri
				event_type: 2
			}]
		})
	})
	assert app.query_workspace_symbols('latest').len == 1
	app.merge_index_refresh(mut result)
	assert app.query_workspace_symbols('latest').len == 1
	assert app.query_workspace_symbols('scanned').len == 0
	assert root !in app.indexed_dirs, 'the stale scan must be scheduled again'
	assert 'recursive:${root}' in app.index_incomplete_scopes
	app.ensure_dirs_indexed([root])
	assert 'recursive:${root}' !in app.index_incomplete_scopes
}

fn test_background_refresh_does_not_resurrect_watcher_deleted_file() {
	root := index_test_tmpdir('refresh_watcher_delete')
	defer {
		os.rmdir_all(root) or {}
	}
	path := os.join_path(root, 'item.v')
	uri := path_to_uri(path)
	os.write_file(path, 'module main\n\nfn original() {}\n') or { panic(err) }
	mut app := index_test_app()
	job := app.index_refresh_job(root)
	mut result := app.run_recursive_index_refresh(job)
	assert result.entries.len == 1
	os.rm(path) or { panic(err) }
	app.on_did_change_watched_files(Request{
		params: json2.encode(DidChangeWatchedFilesParams{
			changes: [FileEvent{
				uri:        uri
				event_type: 3
			}]
		})
	})
	app.merge_index_refresh(mut result)
	assert uri !in app.symbol_index, 'the deleted file cannot be brought back'
	assert 'recursive:${root}' in app.index_incomplete_scopes
}

// An aggregate source-byte ceiling prevents large workspaces from exhausting
// limited Windows address space. A partial index must never authorize rename.
fn test_index_walk_byte_budget_refuses_incomplete_destructive_scope() {
	root := index_test_tmpdir('source_byte_budget')
	defer {
		os.rmdir_all(root) or {}
	}
	for i in 0 .. 4 {
		os.write_file(os.join_path(root, 'entry_${i}.v'),
			'module main\n\nfn fn_${i}() {\n\tprintln("hello")\n}\n') or {
			assert false, 'fixture write failed: ${err}'
			return
		}
	}
	mut app := index_test_app()
	app.index_walk_byte_budget = 90
	app.ensure_dirs_indexed([root])
	assert app.symbol_index.len > 0
	assert app.symbol_index.len < 4, 'the aggregate budget must stop the walk'
	assert app.index_skipped_uris.len > 0
	assert 'recursive:${root}' in app.index_incomplete_scopes
	assert !app.index_is_complete_for_scope(IndexScope{
		dir:       root
		recursive: true
	}), 'an incomplete index must refuse destructive operations'
}

fn test_background_index_refresh_respects_source_byte_budget() {
	root := index_test_tmpdir('background_source_budget')
	defer {
		os.rmdir_all(root) or {}
	}
	for i in 0 .. 4 {
		os.write_file(os.join_path(root, 'entry_${i}.v'),
			'module main\n\nfn fn_${i}() {\n\tprintln("hello")\n}\n') or {
			assert false, 'fixture write failed: ${err}'
			return
		}
	}
	mut app := index_test_app()
	app.index_walk_byte_budget = 90
	job := app.index_refresh_job(root)
	mut result := app.run_recursive_index_refresh(job)
	assert result.incomplete, 'the asynchronous walk must enforce the same cap'
	assert result.skipped.len > 0
	app.merge_index_refresh(mut result)
	assert !app.index_is_complete_for_scope(IndexScope{
		dir:       root
		recursive: true
	})
}

// A loose module is scanned shallowly, but it still needs a byte ceiling:
// a single directory can otherwise hold enough sources to exhaust Windows GC.
fn test_shallow_index_source_byte_budget_is_reported_incomplete() {
	root := index_test_tmpdir('shallow_source_budget')
	defer {
		os.rmdir_all(root) or {}
	}
	for i in 0 .. 4 {
		os.write_file(os.join_path(root, 'entry_${i}.v'),
			'module main\n\nfn fn_${i}() {\n\tprintln("hello")\n}\n') or {
			assert false, 'fixture write failed: ${err}'
			return
		}
	}
	mut app := index_test_app()
	app.index_walk_byte_budget = 90
	app.ensure_dir_shallow_indexed(root)
	assert app.symbol_index.len < 4
	assert 'shallow:${root}' in app.index_incomplete_scopes
	assert !app.index_is_complete_for_scope(IndexScope{
		dir: root
	})
}

fn test_directory_lookup_tracks_add_remove_and_preserves_order() {
	mut app := index_test_app()
	root := index_test_tmpdir('dir_lookup')
	defer { os.rmdir_all(root) or {} }
	a := path_to_uri(os.join_path(root, 'a.v'))
	b := path_to_uri(os.join_path(root, 'b.v'))
	for uri in [b, a, path_to_uri(os.join_path(root, 'other', 'c.v'))] {
		app.open_files[uri] = 'module main\nfn example() {}'
		app.reindex_uri(uri)
	}
	previous := app.indexed_uris_in_dir(root)
	assert previous == [a, b]
	app.open_files[a] = 'module main\nfn edited() {}'
	app.invalidate_index_uri(a)
	assert app.index_dir_generation == app.index_generation
	assert app.indexed_uris_in_dir(root) == [b]
	app.reindex_uri(a)
	assert app.index_dir_generation == app.index_generation
	assert previous == [a, b]
	assert app.indexed_uris_in_dir(root) == [a, b]
	app.open_files.delete(a)
	app.drop_index_uri(a)
	assert app.indexed_uris_in_dir(root) == [b]
	app.open_files[a] = 'module main'
	app.reindex_uri(a)
	assert app.indexed_uris_in_dir(root) == [a, b]
}

fn test_compact_completion_visibility_and_snippets() {
	source := 'module lib\nfn local() {}\npub fn greet(name string) {}\npub const (\nanswer = 42\n)\n@[if debug]\nfn debug_only() {}\n'
	entry := build_index_entry(source, .utf8, source.hash())
	assert entry.has_conditional_module_completions
	assert !entry.has_conditional_public_completions
	assert entry.module_completions.map(it.label) == ['local', 'greet', 'answer']
	exported := entry.module_completions.filter(it.is_public)
	assert exported.map(it.label) == ['greet', 'answer']
	assert exported[0].to_detail().insert_text_format or { 0 } == 2
	assert exported[0].to_detail().insert_text or { '' } == 'greet(\${1:name})\$0'
	assert entry.module_completions[0].to_detail().insert_text_format or { 0 } == 1
	assert sizeof(IndexedCompletion) < sizeof(Detail)
}
