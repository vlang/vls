module main

import os
import json2

fn test_module_changes_refresh_open_declarations_without_rescanning_disk() {
	root := make_unique_temp_path('vls_scan_edits', '/project')
	os.mkdir_all(root) or { panic(err) }
	defer { os.rmdir_all(root) or {} }
	main_path := os.join_path(root, 'main.v')
	uri := path_to_uri(main_path)
	sibling := os.join_path(root, 'helper.v')
	os.write_file(sibling, 'module probe\nfn helper() {}') or { panic(err) }
	content := 'module probe\nfn local_one() {}'
	os.write_file(main_path, content) or { panic(err) }
	mut app := App{
		open_files: {
			uri: content
		}
	}
	app.collect_module_completions(uri, root)
	initial := app.last_module_scan or { panic('no scan') }
	assert initial.full
	assert app.find_indexed_source_definition(root, 'helper', '', false, 'probe').location != none
	app.open_files[uri] = 'module probe\n\nfn local_two() {}'
	app.invalidate_index_uri(uri)
	assert app.find_indexed_source_definition(root, 'local_one', '', false, 'probe').location == none
	location := app.find_indexed_source_definition(root, 'local_two', '', false, 'probe').location or { panic('unsaved declaration missing') }
	assert location.range.start.line == 2
	reused := app.last_module_scan or { panic('scan discarded') }
	assert reused.generation == initial.generation
	assert reused.generation < app.index_generation
	assert app.find_indexed_source_definition(root, 'helper', '', false, 'probe').location != none
	// A duplicate in the open buffer must still make the jump ambiguous.
	app.open_files[uri] = 'module probe\nfn helper() {}'
	app.invalidate_index_uri(uri)
	assert app.find_indexed_source_definition(root, 'helper', '', false, 'probe').location == none
	os.rm(sibling) or { panic(err) }
	remaining := app.find_indexed_source_definition(root, 'helper', '', false, 'probe').location or { panic('deletion missed') }
	assert remaining.uri == uri
	os.write_file(sibling, 'module probe\nfn new_name() {}') or { panic(err) }
	assert app.find_indexed_source_definition(root, 'new_name', '', false, 'probe').location != none
	os.write_file(sibling, 'module probe\nfn replacement() {}') or { panic(err) }
	app.indexed_dir_walk_ms[root] = 0
	assert app.find_indexed_source_definition(root, 'new_name', '', false, 'probe').location == none
	assert app.find_indexed_source_definition(root, 'replacement', '', false, 'probe').location != none
}

fn test_targeted_walk_cannot_hide_unindexed_siblings() {
	root := make_unique_temp_path('vls_partial_scan', '/project')
	os.mkdir_all(root) or { panic(err) }
	defer { os.rmdir_all(root) or {} }
	for name in ['alpha', 'beta'] {
		os.write_file(os.join_path(root, name + '.v'), 'module probe\nfn ${name}() {}') or { panic(err) }
	}
	mut app := App{}
	assert app.find_indexed_source_definition(root, 'alpha', '', false, 'probe').location != none
	assert app.last_module_scan == none
	assert app.find_indexed_source_definition(root, 'beta', '', false, 'probe').location != none
	assert app.last_module_scan != none
}

fn scan_position_params(uri string, line int, col int) string {
	return json2.encode(TextDocumentPositionParams{ text_document: TextDocumentIdentifier{ uri: uri }, position: Position{line, col} })
}

fn test_response_reuse_stays_within_identifier_and_encoding() {
	uri := 'file:///sample.v'
	s := 'module probe\r\n🚀 helper other\rhelper'
	for enc in [PositionEncoding.utf8, .utf16, .utf32] {
		app := App{
			position_encoding: enc
			open_files:        {
				uri: s
			}
		}
		start := byte_to_encoded_col('🚀 ', '🚀 '.len, enc)
		params := scan_position_params(uri, 1, start + 1)
		inside := scan_position_params(uri, 1, start + 4)
		assert app.same_position_identifier(params, inside)
		assert !app.same_position_identifier(params, scan_position_params(uri, 1, start + 6))
		assert !app.same_position_identifier(params, scan_position_params(uri, 1, start + 8))
		assert !app.same_position_identifier(params, scan_position_params(uri, 2, 3))
		assert !app.same_position_identifier(params, scan_position_params(uri + '2', 1, start + 2))
		assert app.word_prefix_at_cursor(uri, Position{1, start + 4}) == 'help'
		assert app.word_prefix_at_cursor(uri, Position{2, 2}) == 'he'
	}
}

fn test_outline_line_views_match_parser_line_endings_and_encodings() {
	for source in ['', '\r', '\n\r\n', 'a\rb\r\nc\n', 'module m\nfn abc() {}',
		'module m\r/* 𐐀 */ pub fn hi() {}\n'] {
		lines, ascii := outline_source_lines(source)
		assert lines == source.split_into_lines()
		assert ascii == source.bytes().all(it < 128)
		for enc in [PositionEncoding.utf8, .utf16, .utf32] {
			assert build_outline_entry(source, enc, source.hash()).symbols() == build_index_entry(source, enc, source.hash()).doc_symbols
		}
	}
}

fn test_workspace_letter_filter_preserves_parent_and_child_hits() {
	source := 'module sample\nstruct RequestData {\n\tentry_id int\n}\nenum State {\n\tready\n}\nfn get_id() {}'
	uri := 'file:///sample.v'
	mut app := App{}
	app.symbol_index[uri] = build_outline_entry(source, .utf16, source.hash())
	all := app.query_workspace_symbols('')
	assert all.len == 5
	for query in ['RequestData.entry_id', 'rDeI', 'r.d', 'sta.r', 'state', 'ID', '_id', 'gTi',
		'aaa', 'zzz'] {
		needle := fuzzy_normalize(query)
		mut ranked := []FuzzyRankedSymbol{}
		for item in all {
			fuzzy_rank_prepared(mut ranked, item.name, fuzzy_normalize(item.name), uri, item.kind,
				item.location.range, needle, fuzzy_trigrams(needle), needle.len >= 3)
		}
		ranked.sort_with_compare(fuzzy_rank_compare)
		assert app.query_workspace_symbols(query).map(it.name) == ranked.map(it.name), query
	}
}
