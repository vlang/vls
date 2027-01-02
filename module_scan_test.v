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

fn test_outline_source_lines_splits_every_terminator() {
	for source, expected in {
		'':                  []string{}
		'\n':                ['']
		'\r':                ['']
		'\r\n':              ['']
		'\n\r':              ['', '']
		'\r\r\n\n':          ['', '', '']
		'a':                 ['a']
		'a\nb':              ['a', 'b']
		'a\rb\r':            ['a', 'b']
		'a\r\nb\r\n':        ['a', 'b']
		'a\n\nb\n\n':        ['a', '', 'b', '']
		'a\rb\r\nc\n\rd\ne': ['a', 'b', 'c', '', 'd', 'e']
	} {
		lines, ascii := outline_source_lines(source)
		assert lines == expected, source.bytes().str()
		assert ascii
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

fn test_receiver_scan_reuses_closed_methods_and_tracks_buffer_and_disk_changes() {
	root := make_unique_temp_path('vls_receiver_scan', '/project')
	os.mkdir_all(root) or { panic(err) }
	defer { os.rmdir_all(root) or {} }
	uri := path_to_uri(os.join_path(root, 'main.v'))
	method_path := os.join_path(root, 'device.v')
	other_path := os.join_path(root, 'other.v')
	method_uri := path_to_uri(method_path)
	other_uri := path_to_uri(other_path)
	os.write_file(method_path, 'module probe\nstruct Device {\n\tid int\n}\nfn (d Device) read() int { return d.id }') or { panic(err) }
	os.write_file(other_path, 'module probe\nstruct Other {}\nfn (o Other) save() {}') or { panic(err) }
	content := 'module probe\nfn inspect() {}'
	mut app := App{
		open_files: {
			uri: content
		}
	}
	first := app.type_members(uri, content, 'Device')
	assert first.items.any(it.label == 'id')
	assert first.items.any(it.label == 'read')
	assert other_uri !in app.symbol_index
	assert method_uri !in app.ref_occurrences
	initial := app.receiver_scans.last()
	assert method_uri in initial.methods
	assert app.indexed_method_symbols(uri, content, 'Device', 'read').locations.len == 1
	// This open file did not mention Device at the time of the scan.
	app.open_files[uri] = 'module probe\nfn (d Device) reset() {}'
	app.invalidate_index_uri(uri)
	updated := app.type_members(uri, app.open_files[uri], 'Device')
	assert updated.items.any(it.label == 'reset')
	reused := app.receiver_scans.last()
	assert reused.scan.generation == initial.scan.generation
	app.open_files[uri] = content
	app.invalidate_index_uri(uri)
	assert !app.type_members(uri, content, 'Device').items.any(it.label == 'reset')
	// A new file changes the listing before the refresh deadline.
	extra := os.join_path(root, 'extra.v')
	os.write_file(extra, 'module probe\nfn (d Device) clear() {}') or { panic(err) }
	assert app.type_members(uri, content, 'Device').items.any(it.label == 'clear')
	os.rm(extra) or { panic(err) }
	assert !app.type_members(uri, content, 'Device').items.any(it.label == 'clear')
	os.write_file(method_path, 'module probe\nstruct Device {}\nfn (d Device) send() {}') or { panic(err) }
	app.indexed_dir_walk_ms[root] = 0
	refreshed := app.type_members(uri, content, 'Device')
	assert refreshed.items.any(it.label == 'send')
	assert !refreshed.items.any(it.label in ['read', 'id'])
	assert app.type_members(uri, content, 'Other').items.any(it.label == 'save')
}

fn test_named_jump_and_test_scopes_do_not_limit_later_method_lists() {
	root := make_unique_temp_path('vls_receiver_scopes', '/project')
	os.mkdir_all(root) or { panic(err) }
	defer { os.rmdir_all(root) or {} }
	uri := path_to_uri(os.join_path(root, 'main.v'))
	content := 'module probe\nstruct Device {}'
	mut app := App{
		open_files: {
			uri: content
		}
	}
	for name in ['read', 'send', 'alpha_test', 'beta_test'] {
		os.write_file(os.join_path(root, name + '.v'), 'module probe\nfn (d &Device) ${name}() {}') or { panic(err) }
	}
	assert app.indexed_method_symbols(uri, content, 'Device', 'read').locations.len == 1
	assert app.indexed_method_symbols(uri, content, 'Device', '').items.map(it.label) == [
		'read',
		'send',
	]
	for name in ['alpha_test', 'beta_test'] {
		test_uri := path_to_uri(os.join_path(root, name + '.v'))
		methods := app.indexed_method_symbols(test_uri, content, 'Device', '')
		assert methods.items.map(it.label) == [name, 'read', 'send']
	}
	assert app.indexed_method_symbols(uri, content, 'Device', '').items.map(it.label) == [
		'read',
		'send',
	]
}

fn test_method_validation_keeps_lexical_state_without_indexing_function_bodies() {
	source := 'module probe\n/* open\nfn (d Device) hidden() {}\n*/\nfn (d Device) show() {}\nfn body() {}'
	lines := source.split_into_lines()
	candidates := [make_symbol('(d Device) hidden', sym_kind_method, 2, lines[2]),
		make_symbol('(d Device) show', sym_kind_method, 4, lines[4])]
	for enc in [PositionEncoding.utf8, .utf16, .utf32] {
		occ := extract_declaration_occurrences(lines, candidates, enc)
		assert 'hidden' !in occ
		assert 'body' !in occ
		assert 'probe' !in occ
		assert occ['show'] == extract_identifier_occurrences(source, enc)['show']
	}
}

fn test_targeted_definition_reuse_expires_on_refresh_and_buffer_edits_stay_visible() {
	root := make_unique_temp_path('vls_targeted_refresh', '/project')
	os.mkdir_all(root) or { panic(err) }
	defer { os.rmdir_all(root) or {} }
	uri := path_to_uri(os.join_path(root, 'main.v'))
	other := os.join_path(root, 'other.v')
	os.write_file(other, 'module probe\nfn other() {}') or { panic(err) }
	mut app := App{
		open_files: {
			uri: 'module probe'
		}
	}
	assert app.find_indexed_source_definition(root, 'work', '', false, 'probe').location == none
	initial := app.last_targeted_scan or { panic('no targeted scan') }
	app.open_files[uri] = 'module probe\nfn work() {}'
	app.invalidate_index_uri(uri)
	assert app.find_indexed_source_definition(root, 'work', '', false, 'probe').location != none
	reused := app.last_targeted_scan or { panic('scan lost') }
	assert reused.scan.generation == initial.scan.generation
	os.write_file(other, 'module probe\nfn work() {}') or { panic(err) }
	app.indexed_dir_walk_ms[root] = 0
	assert app.find_indexed_source_definition(root, 'work', '', false, 'probe').location == none
}

fn test_receiver_scan_keeps_compact_entries_and_checks_visibility_per_call() {
	root := make_unique_temp_path('vls_compact_receiver', '/project')
	os.mkdir_all(os.join_path(root, 'probe')) or { panic(err) }
	defer { os.rmdir_all(root) or {} }
	path := os.join_path(root, 'probe', 'lib.v')
	uri := path_to_uri(path)
	content := 'module probe\npub struct Device {}\nfn (d Device) secret() {}\npub fn (d Device) read() {}'
	os.write_file(path, content) or { panic(err) }
	mut app := App{}
	app.index_source_uri(uri, true, '')
	assert app.indexed_method_symbols(uri, content, 'Device', '').items.len == 2
	assert app.symbol_index[uri].compact
	caller := path_to_uri(os.join_path(root, 'main.v'))
	public_methods := app.indexed_method_symbols(caller, 'module main\nimport probe', 'probe.Device', '')
	assert public_methods.items.map(it.label) == ['read']
	// A watcher can change the signature without changing the directory listing.
	os.write_file(path, content.replace('read()', 'read(count int)')) or { panic(err) }
	app.invalidate_index_uri(uri)
	updated := app.indexed_method_symbols(uri, content, 'Device', '')
	assert updated.items.any(it.label == 'read' && it.detail.contains('count int'))
}

fn test_receiver_scans_switch_types_and_refresh_open_signatures() {
	root := make_unique_temp_path('vls_scan_switch', '/project')
	os.mkdir_all(root) or { panic(err) }
	defer { os.rmdir_all(root) or {} }
	uri := path_to_uri(os.join_path(root, 'main.v'))
	source := 'module probe\nstruct Alpha {}\nstruct Beta {}\nfn (a Alpha) reset() {}\nfn (b Beta) start() {}'
	mut app := App{
		open_files: {
			uri: source
		}
	}
	assert app.type_members(uri, source, 'Alpha').items.any(it.label == 'reset')
	first := app.receiver_scans.last()
	assert uri in first.methods
	assert app.type_members(uri, source, 'Beta').items.any(it.label == 'start')
	edited := source.replace('reset()', 'reset(count int)')
	app.open_files[uri] = edited
	app.invalidate_index_uri(uri)
	assert app.type_members(uri, edited, 'Alpha').items.any(it.detail.contains('count int'))
	assert app.receiver_scans.last().scan.generation == first.scan.generation
	for i in 0 .. receiver_scan_limit + 1 {
		app.receiver_scan(uri, root, 'Other${i}', false, '')
	}
	assert app.receiver_scans.len == receiver_scan_limit
	assert !app.receiver_scans.any(it.name == 'Alpha')
}

fn test_field_definition_uses_current_source_and_defers_ambiguous_targets() {
	root := make_unique_temp_path('vls_field_jump', '/project')
	os.mkdir_all(root) or { panic(err) }
	defer { os.rmdir_all(root) or {} }
	uri := path_to_uri(os.join_path(root, 'main.v'))
	sibling := os.join_path(root, 'device.v')
	target := path_to_uri(sibling)
	content := 'module probe\nfn show(item Device) {\n\tprintln(item.value)\n}'
	source := 'module probe\nstruct Device {\n\tvalue int\n}'
	os.write_file(sibling, source) or { panic(err) }
	mut app := App{
		open_files: {
			uri: content
		}
	}
	pos := Position{2, 15}
	app.index_source_uri(target, true, '')
	loc := app.resolve_indexed_definition(uri, pos) or { panic('missing field') }
	assert loc.uri == target
	assert loc.range == LSPRange{Position{2, 1}, Position{2, 6}}
	app.open_files[target] = source.replace('value', '\n\tvalue')
	app.invalidate_index_uri(target)
	moved := app.resolve_indexed_definition(uri, pos) or { panic('missing unsaved field') }
	assert moved.range.start == Position{3, 1}
	for changed in [source.replace('value', 'other'), source + '\nstruct Device {}',
		source.replace('struct', '@[if enabled ?]\nstruct'), source.replace('value int', 'Other'),
		source.replace('value int', 'value int\n\tvalue string')] {
		app.open_files[target] = changed
		app.invalidate_index_uri(target)
		assert app.resolve_indexed_definition(uri, pos) == none, changed
	}
}

fn test_field_definition_checks_imported_visibility_and_scope_budget() {
	root := make_unique_temp_path('vls_imported_field', '/project')
	dir := os.join_path(root, 'probe')
	os.mkdir_all(dir) or { panic(err) }
	defer { os.rmdir_all(root) or {} }
	uri := path_to_uri(os.join_path(root, 'main.v'))
	target := path_to_uri(os.join_path(dir, 'device.v'))
	content := 'module main\nimport probe\nfn show(d probe.Device) {\n\tprintln(d.value)\n}'
	source := 'module probe\npub struct Device {\n\tsecret int\npub:\n\tvalue int\n}'
	mut app := App{
		open_files: {
			uri:    content
			target: source
		}
	}
	loc := app.resolve_indexed_definition(uri, Position{3, 12}) or { panic('missing public field') }
	assert loc.uri == target
	assert loc.range.start == Position{4, 1}
	assert app.indexed_field_location(uri, content, 'probe.Device', 'secret') == none
	app.open_files[target] = source.replace('pub struct', 'struct')
	app.invalidate_index_uri(target)
	assert app.indexed_field_location(uri, content, 'probe.Device', 'value') == none
	app.open_files[target] = source
	app.invalidate_index_uri(target)
	oversized := path_to_uri(os.join_path(dir, 'huge.v'))
	app.open_files[oversized] = ' '.repeat(int(index_max_file_bytes) + 1)
	assert app.indexed_field_location(uri, content, 'probe.Device', 'value') == none
}
