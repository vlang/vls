module main

import json2
import os

fn script_index_fixture(files map[string]string) string {
	root := make_unique_temp_path('vls_script_index', '/project')
	os.mkdir_all(root) or { panic(err) }
	os.write_file(os.join_path(root, 'v.mod'), "Module { name: 'scripts' }\n") or { panic(err) }
	for name, content in files {
		path := os.join_path(root, name)
		os.mkdir_all(os.dir(path)) or { panic(err) }
		os.write_file(path, content) or { panic(err) }
	}
	return root
}

fn test_script_index_recursive_shallow_and_parallel_discovery_include_vsh() {
	root := script_index_fixture({
		'main.v':            'module main\nfn ordinary() {}\n'
		'build.vsh':         '#!/usr/bin/env -S v\nfn build_script() {}\n'
		'nested/deploy.vsh': 'fn deploy_script() {}\n'
		'excluded.vv':       'fn vv_script() {}\n'
		'notes.txt':         'fn text_file() {}\n'
	})
	defer { os.rmdir_all(root) or {} }
	mut files := []string{}
	complete := collect_v_files(root, index_max_files, mut files)
	assert complete
	assert files.len == 3
	assert files.all(source_index_file_name(it))
	mut shallow := App{}
	shallow.ensure_dir_shallow_indexed(root)
	assert shallow.symbol_index.len == 2
	assert path_to_uri(os.join_path(root, 'build.vsh')) in shallow.symbol_index
	mut recursive := App{}
	mut serial := recursive.run_recursive_index_refresh(IndexRefreshJob{
		...recursive.index_refresh_job(root)
		parse_workers:   1
		cache_directory: ''
	})
	recursive.merge_index_refresh(mut serial)
	assert recursive.symbol_index.len == 3
	scripts := recursive.query_workspace_symbols('script')
	assert scripts.len == 2
	assert scripts.all(it.location.uri.ends_with('.vsh'))
	mut parallel := App{}
	mut parsed := parallel.run_recursive_index_refresh(IndexRefreshJob{
		...parallel.index_refresh_job(root)
		parse_workers:   2
		cache_directory: os.join_path(root, 'vls-source-index-v1')
		parser_version:  source_index_parser_version()
	})
	parallel.merge_index_refresh(mut parsed)
	assert parsed.reindexed == 3
	assert parallel.symbol_index == recursive.symbol_index
}

fn script_index_watch(mut app App, uri string, kind int) {
	app.on_did_change_watched_files(Request{
		params: json2.encode(DidChangeWatchedFilesParams{
			changes: [FileEvent{ uri: uri, event_type: kind }]
		})
	})
}

fn test_script_index_watching_tracks_disk_changes_and_preserves_unsaved_aliases() {
	root := script_index_fixture({})
	defer { os.rmdir_all(root) or {} }
	path := os.join_path(root, 'build.vsh')
	uri := path_to_uri(path)
	alias := uri.replace('file:///', 'file://localhost/')
	mut app := App{ diagnostics_enabled: false, capture_output: true }
	os.write_file(path, 'fn created_script() {}\n') or { panic(err) }
	script_index_watch(mut app, uri, 1)
	assert app.symbol_index[uri].doc_symbols[0].name == 'created_script'
	os.write_file(path, 'fn changed_script() {}\n') or { panic(err) }
	script_index_watch(mut app, uri, 2)
	assert app.symbol_index[uri].doc_symbols[0].name == 'changed_script'
	app.open_files[alias] = 'fn unsaved_script() {}\n'
	app.reindex_uri(alias)
	os.write_file(path, 'fn disk_script() {}\n') or { panic(err) }
	script_index_watch(mut app, uri, 2)
	assert uri !in app.symbol_index
	assert app.symbol_index[alias].doc_symbols[0].name == 'unsaved_script'
	os.rm(path) or { panic(err) }
	script_index_watch(mut app, uri, 3)
	assert app.open_files[alias] == 'fn unsaved_script() {}\n'
	assert app.symbol_index[alias].doc_symbols[0].name == 'unsaved_script'
	app.open_files.delete(alias)
	script_index_watch(mut app, alias, 3)
	assert alias !in app.symbol_index
}

fn test_script_index_registers_v_and_vsh_watchers_once() {
	mut app := App{
		capture_output:                              true
		supports_dynamic_watched_files_registration: true
		did_request_workspace_configuration:         true
	}
	app.on_initialized(Request{})
	assert app.captured_output.len == 1
	registration := app.captured_output[0]
	assert registration.contains('client/registerCapability')
	assert registration.contains('"**/*.v"')
	assert registration.contains('"**/*.vsh"')
	assert !registration.contains('"**/*.vv"')
	app.on_initialized(Request{})
	assert app.captured_output.len == 1
}

fn test_script_index_does_not_merge_script_declarations_into_module_scope() {
	root := script_index_fixture({
		'entry.v':       'module main\nfn entry() {}\n'
		'helper.v':      'module main\n// Module neighbor.\nfn neighbor() {}\n'
		'build.vsh':     '// Script neighbor.\nfn neighbor() {}\n// Script only.\nfn script_only() {}\n'
		'other/entry.v': 'module main\n// Other module.\nfn other_neighbor() {}\n'
	})
	defer { os.rmdir_all(root) or {} }
	mut app := App{}
	app.ensure_dirs_indexed([root])
	entry := path_to_uri(os.join_path(root, 'entry.v'))
	script := path_to_uri(os.join_path(root, 'build.vsh'))
	items := app.query_module_fn_completions('main', entry, root)
	assert items.map(it.label) == ['neighbor']
	script_items := app.query_module_fn_completions('main', script, root)
	assert script_items.len == 0
	assert app.find_indexed_doc_in_scope('neighbor', root, root, '') == 'Module neighbor.'
	assert app.find_indexed_doc_in_scope('script_only', root, root, '') == ''
	found_uri, _ := app.find_indexed_fn('neighbor', false, [root]) or {
		panic('expected ordinary module function')
	}
	assert found_uri == path_to_uri(os.join_path(root, 'helper.v'))
	assert app.find_indexed_fn('script_only', false, [root]) == none
	// The caller must not fall back to sibling .v documentation for a script.
	script_doc := app.find_doc_comment_for_symbol('other_neighbor', ['println(other_neighbor())'], script, '')
	assert script_doc == ''
}
