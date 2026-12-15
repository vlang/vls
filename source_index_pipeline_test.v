module main

import json2
import os
import time

fn source_index_test_project(files map[string]string) string {
	root := make_unique_temp_path('vls_source_index', '/project')
	os.mkdir_all(root) or { panic(err) }
	os.write_file(os.join_path(root, 'v.mod'), "Module { name: 'source_index_test' }\n") or { panic(err) }
	for name, content in files {
		path := os.join_path(root, name)
		os.mkdir_all(os.dir(path)) or { panic(err) }
		os.write_file(path, content) or { panic(err) }
	}
	// Some writer tests name files before creating them. Resolve the existing
	// parent first so those paths share its canonical prefix on macOS.
	return os.real_path(root)
}

fn source_index_test_job(app &App, root string, cache string, workers int) IndexRefreshJob {
	return IndexRefreshJob{
		...app.index_refresh_job(root)
		parse_workers:   workers
		cache_directory: cache
		parser_version:  source_index_parser_version()
	}
}

fn source_index_test_task(root string, name string, content string, cache string) SourceIndexParseTask {
	path := os.join_path(root, name)
	return SourceIndexParseTask{
		uri:             path_to_uri(path)
		path:            normalized_index_path(path)
		root:            normalized_index_path(root)
		content:         content
		encoding:        .utf16
		cache_directory: cache
		parser_version:  source_index_parser_version()
	}
}

fn test_source_index_options_are_explicit_and_workers_are_bounded() {
	previous_workers := os.getenv_opt('VLS_INDEX_WORKERS')
	previous_cache := os.getenv_opt('VLS_INDEX_CACHE_DIR')
	defer {
		if value := previous_workers {
			os.setenv('VLS_INDEX_WORKERS', value, true)
		} else {
			os.unsetenv('VLS_INDEX_WORKERS')
		}
		if value := previous_cache {
			os.setenv('VLS_INDEX_CACHE_DIR', value, true)
		} else {
			os.unsetenv('VLS_INDEX_CACHE_DIR')
		}
	}
	for raw, expected in {
		'':        1
		'invalid': 1
		'-3':      1
		'0':       1
		'1':       1
		'4':       4
		'12':      8
	} {
		os.setenv('VLS_INDEX_WORKERS', raw, true)
		assert source_index_workers() == expected
	}
	os.unsetenv('VLS_INDEX_CACHE_DIR')
	assert !source_index_cache_enabled()
	assert source_index_cache_base_dir().ends_with('vls-source-index-v1')
	os.setenv('VLS_INDEX_CACHE_DIR', os.temp_dir(), true)
	assert source_index_cache_enabled()
	assert source_index_cache_base_dir() == os.join_path(os.abs_path(os.temp_dir()), 'vls-source-index-v1')
}

fn test_source_index_pool_parses_simultaneously_without_cross_file_state() {
	root := source_index_test_project({})
	defer { os.rmdir_all(root) or {} }
	entered := chan string{cap: 4}
	release := chan bool{cap: 4}
	parser := fn [entered, release] (task SourceIndexParseTask) SourceIndexParseResult {
		entered <- task.uri
		_ := <-release or { false }
		return source_index_parse(task)
	}
	pool := new_source_index_parse_pool(4, parser)
	for number in 0 .. 4 {
		content := 'module main\n// Documentation ${number}.\nfn symbol_${number}() {}\n'
		pool.tasks <- source_index_test_task(root, '${number}.v', content, '')
	}
	mut entered_count := 0
	for _ in 0 .. 4 {
		select {
			_ := <-entered {
				entered_count++
			}
			2 * time.second {
				break
			}
		}
	}
	// Release even after a failure so joining the pool cannot block the test.
	for _ in 0 .. 4 { release <- true }
	mut results := map[string]SourceIndexParseResult{}
	for _ in 0 .. 4 {
		parsed := <-pool.results or { panic('pool closed early') }
		results[parsed.uri] = parsed
	}
	pool.close()
	assert entered_count == 4, 'all four parsers must enter before any can finish'
	assert results.len == 4
	for number in 0 .. 4 {
		entry := results[path_to_uri(os.join_path(root, '${number}.v'))].record.entry
		assert entry.doc_symbols.len == 1
		assert entry.doc_symbols[0].name == 'symbol_${number}'
		assert entry.docs['symbol_${number}'].contains('Documentation ${number}')
	}
}

fn test_source_index_parallel_cold_and_persistent_warm_results_are_identical() {
	root := source_index_test_project({
		'first.v':  'module main\n// First function.\nfn first() {}\n'
		'second.v': 'module main\n/* 🚀 */ struct Second {\n\tvalue int\n}\n'
	})
	defer { os.rmdir_all(root) or {} }
	cache := os.join_path(root, 'cache')
	mut first := App{ position_encoding: .utf16 }
	mut cold := first.run_recursive_index_refresh(source_index_test_job(first, root, cache, 4))
	assert first.symbol_index.len == 0, 'workers must not publish into App'
	assert cold.reindexed == 2
	assert cold.cache_hits == 0
	assert cold.parse_workers == 4
	first.merge_index_refresh(mut cold)
	assert first.symbol_index.len == 2
	mut restarted := App{ position_encoding: .utf16 }
	mut warm := restarted.run_recursive_index_refresh(source_index_test_job(restarted, root, cache, 2))
	assert warm.reindexed == 0
	assert warm.cache_hits == 2
	assert warm.entries == cold.entries
	restarted.merge_index_refresh(mut warm)
	assert restarted.symbol_index == first.symbol_index
}

fn test_source_index_cache_invalidates_same_size_disk_edits_without_mtime_change() {
	original := 'module main\nfn alpha() {}\n'
	changed := 'module main\nfn bravo() {}\n'
	assert original.len == changed.len
	root := source_index_test_project({
		'main.v': original
	})
	defer { os.rmdir_all(root) or {} }
	cache := os.join_path(root, 'cache')
	path := os.join_path(root, 'main.v')
	stamp := (os.stat(path) or { panic(err) }).mtime
	mut first := App{}
	first.run_recursive_index_refresh(source_index_test_job(first, root, cache, 2))
	os.write_file(path, changed) or { panic(err) }
	os.utime(path, stamp, stamp) or { panic(err) }
	mut restarted := App{}
	result := restarted.run_recursive_index_refresh(source_index_test_job(restarted, root, cache, 2))
	assert result.cache_hits == 0
	assert result.reindexed == 1
	assert result.entries[path_to_uri(path)].doc_symbols[0].name == 'bravo'
}

fn test_source_index_merge_rejects_unwatched_edits_and_deletions_after_parsing() {
	root := source_index_test_project({
		'first.v':  'module main\nfn alpha() {}\n'
		'second.v': 'module main\nfn other() {}\n'
	})
	defer { os.rmdir_all(root) or {} }
	mut app := App{}
	mut result := app.run_recursive_index_refresh(source_index_test_job(app, root, os.join_path(root, 'cache'), 4))
	assert result.entries.len == 2
	os.write_file(os.join_path(root, 'first.v'), 'module main\nfn bravo() {}\n') or { panic(err) }
	os.rm(os.join_path(root, 'second.v')) or { panic(err) }
	app.merge_index_refresh(mut result)
	assert app.symbol_index.len == 0
	assert root !in app.indexed_dirs
	assert 'recursive:${root}' in app.index_incomplete_scopes
	mut fresh := app.run_recursive_index_refresh(source_index_test_job(app, root, os.join_path(root, 'cache'), 4))
	app.merge_index_refresh(mut fresh)
	assert app.symbol_index.len == 1
	assert app.symbol_index[path_to_uri(os.join_path(root, 'first.v'))].doc_symbols[0].name == 'bravo'
}

fn test_source_index_cached_disk_never_overrides_an_open_buffer_or_uri_alias() {
	disk := 'module main\nfn disk_symbol() {}\n'
	unsaved := 'module main\nfn unsaved_symbol() {}\n'
	root := source_index_test_project({
		'main.v': disk
	})
	defer { os.rmdir_all(root) or {} }
	cache := os.join_path(root, 'cache')
	path := os.join_path(root, 'main.v')
	uri := path_to_uri(path)
	mut app := App{}
	mut result := app.run_recursive_index_refresh(source_index_test_job(app, root, cache, 4))
	// Simulate the buffer changing after the snapshot, including a different
	// client URI spelling. The merge independently recognizes its physical path.
	alias := uri.replace('file:///', 'file://localhost/')
	app.open_files[alias] = unsaved
	app.reindex_uri(alias)
	app.merge_index_refresh(mut result)
	assert uri !in app.symbol_index
	assert app.symbol_index[alias].doc_symbols[0].name == 'unsaved_symbol'
	without_open := app.run_recursive_index_refresh(source_index_test_job(app, root, cache, 4))
	assert without_open.entries.len == 0
	assert without_open.cache_hits == 0
	unsaved_record := source_index_cache_record(root, path, unsaved, .utf16, build_index_entry(unsaved, .utf16, unsaved.hash()))
	assert !os.exists(source_index_cache_record_path(cache, unsaved_record))
	mut restarted := App{}
	warm := restarted.run_recursive_index_refresh(source_index_test_job(restarted, root, cache, 2))
	assert warm.cache_hits == 1
	assert warm.entries[uri].doc_symbols[0].name == 'disk_symbol'
}

fn test_source_index_cache_isolates_projects_versions_and_position_encodings() {
	content := 'module main\n/* 🚀 */ struct Ticket {}\n'
	root := source_index_test_project({
		'main.v': content
	})
	other := source_index_test_project({
		'main.v': content
	})
	defer {
		os.rmdir_all(root) or {}
		os.rmdir_all(other) or {}
	}
	cache := os.join_path(root, 'cache')
	mut app := App{ position_encoding: .utf16 }
	app.run_recursive_index_refresh(source_index_test_job(app, root, cache, 2))
	mut second := App{ position_encoding: .utf8 }
	encoded := second.run_recursive_index_refresh(source_index_test_job(second, root, cache, 2))
	assert encoded.cache_hits == 0
	assert encoded.entries[path_to_uri(os.join_path(root, 'main.v'))].doc_symbols[0].selection_range.start.char == 18
	mut third := App{ position_encoding: .utf16 }
	separate := third.run_recursive_index_refresh(source_index_test_job(third, other, cache, 2))
	assert separate.cache_hits == 0
	assert separate.entries.len == 1
	versioned := third.run_recursive_index_refresh(IndexRefreshJob{
		...source_index_test_job(third, root, cache, 2)
		parser_version: 'different-parser-version'
	})
	assert versioned.cache_hits == 0
}

fn test_source_index_invalid_cache_falls_back_to_parsing_and_enforces_read_bounds() {
	content := 'module main\nfn valid_symbol() {}\n'
	root := source_index_test_project({
		'main.v': content
	})
	defer { os.rmdir_all(root) or {} }
	cache := os.join_path(root, 'cache')
	task := source_index_test_task(root, 'main.v', content, cache)
	parsed := source_index_parse(task)
	mut writer := source_index_cache_writer(cache)
	stored := writer.store(parsed.record)
	assert stored
	writer.close()
	path := source_index_cache_record_path(cache, parsed.record)
	assert source_index_cache_file_is_owned(path)
	os.write_file(path, '{"unrelated":true}') or { panic(err) }
	assert !source_index_cache_file_is_owned(path)
	missing := source_index_parse(task)
	assert !missing.cache_hit
	assert missing.record.entry.doc_symbols[0].name == 'valid_symbol'
	os.write_file(path, ' '.repeat(source_index_cache_max_record_bytes + 1)) or { panic(err) }
	assert source_index_cache_load(cache, parsed.record) == none
	assert !source_index_cache_file_is_owned(path)
}

fn test_source_index_cache_writer_enforces_count_and_byte_limits_without_deleting_other_files() {
	root := source_index_test_project({})
	defer { os.rmdir_all(root) or {} }
	cache := os.join_path(root, 'cache')
	mut writer := source_index_cache_writer(cache)
	assert writer.locked
	writer.max_files = 2
	writer.max_bytes = 16 * 1024
	os.write_file(os.join_path(cache, 'unrelated.json'), '{"keep":true}') or { panic(err) }
	mut records := []SourceIndexDiskCache{}
	for index in 0 .. 3 {
		content := 'module main\nfn symbol_${index}() {}\n'
		record := source_index_cache_record(root, os.join_path(root, '${index}.v'), content, .utf16, build_index_entry(content, .utf16, content.hash()))
		records << record
		stored := writer.store(record)
		assert stored
		assert writer.files.len <= 2
		assert writer.bytes <= writer.max_bytes
	}
	assert !os.exists(source_index_cache_record_path(cache, records[0]))
	assert source_index_cache_file_is_owned(source_index_cache_record_path(cache, records[2]))
	assert os.read_file(os.join_path(cache, 'unrelated.json')) or { '' } == '{"keep":true}'
	writer.max_bytes = 1
	more := source_index_cache_record(root, os.join_path(root, 'new.v'), 'fn new_symbol() {}', .utf16, IndexEntry{})
	accepted := writer.store(more)
	assert !accepted
	writer.close()
}

fn test_source_index_writer_lock_serializes_coordinators_and_is_reusable() {
	root := source_index_test_project({})
	defer { os.rmdir_all(root) or {} }
	cache := os.join_path(root, 'cache')
	mut first := source_index_cache_writer(cache)
	assert first.locked
	mut second := source_index_cache_writer(cache)
	assert !second.locked, 'a second coordinator must skip writes without waiting'
	second.close()
	first.close()
	mut reopened := source_index_cache_writer(cache)
	assert reopened.locked
	reopened.close()
}

fn source_index_test_publish_records(cache string, records []SourceIndexDiskCache, ready chan string) bool {
	defer { ready.close() }
	mut writer := source_index_cache_writer(cache)
	defer { writer.close() }
	if !writer.locked { return false }
	for record in records {
		ready <- source_index_cache_record_path(cache, record)
		if !writer.store(record) { return false }
	}
	return true
}

fn test_source_index_atomic_publication_exposes_only_complete_records() {
	root := source_index_test_project({})
	defer { os.rmdir_all(root) or {} }
	cache := os.join_path(root, 'cache')
	mut records := []SourceIndexDiskCache{}
	for index in 0 .. 8 {
		content := 'module main\n// ' + 'documentation '.repeat(4000) + '\nfn item_${index}() {}\n'
		records << source_index_cache_record(root, os.join_path(root, '${index}.v'), content, .utf16, build_index_entry(content, .utf16, content.hash()))
	}
	ready := chan string{cap: records.len}
	worker := spawn source_index_test_publish_records(cache, records, ready)
	mut observed := 0
	for _ in 0 .. records.len {
		path := <-ready or { break }
		deadline := time.now().unix_milli() + 5000
		for !os.exists(path) && time.now().unix_milli() < deadline { time.sleep(time.millisecond) }
		if raw := source_index_read_bounded(path, source_index_cache_max_record_bytes) {
			stored := json2.decode[SourceIndexDiskCache](raw) or { panic('observed a partial cache record') }
			assert source_index_cache_envelope_valid(stored)
			assert source_index_cache_file_is_owned(path)
			observed++
		}
	}
	published := worker.wait()
	assert published
	assert observed == records.len
	assert !(os.ls(cache) or { []string{} }).any(it.contains('.tmp_'))
}

fn test_source_index_public_walk_and_single_file_paths_honor_opt_in_and_open_aliases() {
	root := source_index_test_project({
		'main.v':   'module main\nfn disk_symbol() {}\n'
		'helper.v': 'module main\nfn helper_symbol() {}\n'
	})
	previous_workers := os.getenv_opt('VLS_INDEX_WORKERS')
	previous_cache := os.getenv_opt('VLS_INDEX_CACHE_DIR')
	defer {
		if value := previous_workers {
			os.setenv('VLS_INDEX_WORKERS', value, true)
		} else {
			os.unsetenv('VLS_INDEX_WORKERS')
		}
		if value := previous_cache {
			os.setenv('VLS_INDEX_CACHE_DIR', value, true)
		} else {
			os.unsetenv('VLS_INDEX_CACHE_DIR')
		}
		os.rmdir_all(root) or {}
	}
	os.setenv('VLS_INDEX_WORKERS', '4', true)
	os.setenv('VLS_INDEX_CACHE_DIR', os.join_path(root, 'generated'), true)
	uri := path_to_uri(os.join_path(root, 'main.v'))
	alias := uri.replace('file:///', 'file://localhost/')
	mut app := App{
		workspace_roots: [root]
		open_files:      {
			alias: 'module main\nfn unsaved_symbol() {}\n'
		}
	}
	app.reindex_uri(uri)
	assert uri !in app.symbol_index
	assert app.symbol_index[alias].doc_symbols[0].name == 'unsaved_symbol'
	app.ensure_dirs_indexed([root])
	assert app.symbol_index.len == 2
	assert app.symbol_index[alias].doc_symbols[0].name == 'unsaved_symbol'
	mut restarted := App{}
	result := restarted.run_recursive_index_refresh(restarted.index_refresh_job(root))
	assert result.cache_hits == 1
	assert result.reindexed == 1
	assert result.entries[uri].doc_symbols[0].name == 'disk_symbol'
}

fn test_source_index_parallel_walk_keeps_byte_bounds_and_encoding_snapshot() {
	content := 'module main\n/* 🚀 */ struct Ticket {}\n'
	root := source_index_test_project({
		'a.v': content
		'b.v': content
		'c.v': content
	})
	defer { os.rmdir_all(root) or {} }
	mut app := App{ position_encoding: .utf16, index_walk_byte_budget: u64(content.len + 1) }
	job := source_index_test_job(app, root, '', 8)
	app.position_encoding = .utf8
	mut result := app.run_recursive_index_refresh(job)
	assert result.entries.len == 1
	assert result.incomplete
	assert result.skipped.len == 2
	for _, entry in result.entries {
		assert entry.doc_symbols[0].selection_range.start.char == 16
	}
	app.merge_index_refresh(mut result)
	assert !app.index_is_complete_for_scope(IndexScope{ dir: root, recursive: true })
}
