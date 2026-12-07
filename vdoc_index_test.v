module main

import json2
import os

fn vdocindex_test_fixture() (&App, string, string, string) {
	dir := make_unique_temp_path('vls_vdocindex', '/fixture')
	os.mkdir_all(os.join_path(dir, 'widgets')) or { panic(err) }
	os.write_file(os.join_path(dir, 'v.mod'), "Module { name: 'docs_fixture' }") or { panic(err) }
	source := 'module main\nimport widgets as w\nfn main() {\n\tfirst := w.Reader{}\n\tsecond := w.Writer{}\n\tfirst.read()\n\tsecond.read()\n\tw.read_file()\n\tread_file := fn () {}\n\tread_file()\n\t// w.read_file()\n}\n'
	widgets := 'module widgets\npub struct Reader {}\npub struct Writer {}\npub fn (r Reader) read() string { return "" }\npub fn (w Writer) read() string { return "" }\npub fn read_file() string { return "" }\n'
	main_uri := path_to_uri(os.join_path(dir, 'main.v'))
	widgets_path := os.join_path(dir, 'widgets', 'widgets.v')
	mut app := &App{
		workspace_roots:   [dir]
		position_encoding: .utf16
		open_files:        {
			main_uri:                  source
			path_to_uri(widgets_path): widgets
		}
	}
	os.write_file(uri_to_path(main_uri), source) or { panic(err) }
	os.write_file(widgets_path, widgets) or { panic(err) }
	app.reindex_uri(main_uri)
	app.reindex_uri(path_to_uri(widgets_path))
	index := os.join_path(dir, 'documentation.json')
	entries := [
		vdocindex_test_entry('read_file', '', widgets_path, 'Reads the selected file.'),
		vdocindex_test_entry('read', 'Reader', widgets_path, 'Reads from a Reader.'),
		vdocindex_test_entry('read', 'Writer', widgets_path, 'Reads from a Writer.'),
	]
	os.write_file(index, json2.encode(entries)) or { panic(err) }
	app.apply_vdocindex_settings('{"settings":{"vls":{"vdocindex":{"enable":true,"path":${json2.encode(index)}}}}}')
	return app, dir, main_uri, source
}

fn vdocindex_test_entry(name string, receiver string, path string, snippet string) map[string]string {
	return {
		'module':     'widgets'
		'name':       name
		'recv':       receiver
		'kind':       if receiver == '' { 'fn' } else { 'method' }
		'signature':  'pub fn ${name}() string'
		'snippet':    snippet
		'deprecated': if name == 'read_file' { 'Use read_text instead.' } else { '' }
		'origin':     'package'
		'version':    '1.2.3'
		'src_path':   path
		'src_line':   '6'
	}
}

fn vdocindex_test_position(source string, needle string, offset int) Position {
	index := source.index(needle) or { panic('missing ${needle}') }
	return byte_offset_to_position(source, index + offset, .utf16)
}

fn test_vdocindex_settings_accept_wrappers_and_explicit_disable() {
	for raw in [
		'{"vdocindex":{"enable":true,"path":"docs.json"}}',
		'{"vls":{"vdocindex":{"enable":true,"path":"docs.json"}}}',
		'{"settings":{"vls":{"vdocindex":{"enable":true,"path":"docs.json"}}}}',
		'{"initializationOptions":{"vls":{"vdocindex":{"enable":true,"path":"docs.json"}}}}',
	] {
		options := vdocindex_settings(raw) or { panic('missing options') }
		assert options.enable
		assert options.path == 'docs.json'
		assert options.packages
		assert !options.replace
	}
	assert vdocindex_settings('{"settings":{}}') == none
	assert vdocindex_settings('invalid json') == none
	disabled := vdocindex_settings('{"vdocindex":{"enable":false,"path":"docs.json"}}') or { panic('missing disable') }
	assert !disabled.enable
	assert !vdocindex_resolved_options(disabled, '/project').enable
}

fn test_vdocindex_configuration_precedence_and_bounded_project_cache() {
	dir := make_unique_temp_path('vls_vdocindex_options', '/fixture')
	os.mkdir_all(dir) or { panic(err) }
	defer { os.rmdir_all(dir) or {} }
	previous := os.getenv_opt('VLS_VDOCINDEX_PATH')
	defer {
		if value := previous {
			os.setenv('VLS_VDOCINDEX_PATH', value, true)
		} else {
			os.unsetenv('VLS_VDOCINDEX_PATH')
		}
	}
	os.setenv('VLS_VDOCINDEX_PATH', os.join_path(dir, 'environment.json'), true)
	mut cache := VDocIndexCache{}
	environment_options := cache.options_for(dir, 0)
	assert environment_options.path == normalize_overlay_path(os.join_path(dir, 'environment.json'))
	os.write_file(os.join_path(dir, 'vls.json'), '{"vdocindex":{"enable":true,"path":"project.json"}}') or { panic(err) }
	project_options := cache.options_for(dir, 1001)
	assert project_options.path == normalize_overlay_path(os.join_path(dir, 'project.json'))
	cache.editor = VDocIndexOptions{ enable: false }
	disabled_options := cache.options_for(dir, 2002)
	assert !disabled_options.enable
	cache.editor = VDocIndexOptions{ enable: true, path: 'editor.json', replace: true }
	editor_options := cache.options_for(dir, 2003)
	assert editor_options.path == normalize_overlay_path(os.join_path(dir, 'editor.json'))
	cache.editor = none
	for n in 0 .. vdocindex_project_limit + 3 {
		cache.options_for(os.join_path(dir, n.str()), 3000 + n)
	}
	assert cache.projects.len == vdocindex_project_limit
}

fn test_vdocindex_cache_refreshes_changed_invalid_and_same_size_exports() {
	dir := make_unique_temp_path('vls_vdocindex_cache', '/fixture')
	os.mkdir_all(dir) or { panic(err) }
	defer { os.rmdir_all(dir) or {} }
	path := os.join_path(dir, 'docs.json')
	mut cache := VDocIndexCache{}
	first := json2.encode([vdocindex_test_entry('read', 'Reader', '', 'First version.')])
	os.write_file(path, first) or { panic(err) }
	assert cache.entries_for(path, 0)['widgets\x00read'][0].snippet == 'First version.'
	second := json2.encode([vdocindex_test_entry('read', 'Reader', '', 'A newer version with another size.')])
	os.write_file(path, second) or { panic(err) }
	assert cache.entries_for(path, 300)['widgets\x00read'][0].snippet == 'A newer version with another size.'
	third := second.replace('A newer', 'A third')
	assert third.len == second.len
	os.write_file(path, third) or { panic(err) }
	assert cache.entries_for(path, vdocindex_refresh_ms + 301)['widgets\x00read'][0].snippet == 'A third version with another size.'
	os.write_file(path, 'invalid json') or { panic(err) }
	assert cache.entries_for(path, vdocindex_refresh_ms + 601).len == 0
	os.rm(path) or { panic(err) }
	assert cache.entries_for(path, vdocindex_refresh_ms + 901).len == 0
}

fn test_vdocindex_limits_export_size_rows_and_cache_count() {
	dir := make_unique_temp_path('vls_vdocindex_limits', '/fixture')
	os.mkdir_all(dir) or { panic(err) }
	defer { os.rmdir_all(dir) or {} }
	mut cache := VDocIndexCache{}
	for n in 0 .. vdocindex_file_limit + 3 {
		path := os.join_path(dir, '${n}.json')
		os.write_file(path, '[]') or { panic(err) }
		cache.entries_for(path, n)
	}
	assert cache.files.len == vdocindex_file_limit
	path := os.join_path(dir, 'bounded.json')
	os.write_file(path, '12345678901') or { panic(err) }
	assert vdocindex_read_bounded(path, 10) == none
	assert vdocindex_file_signature(path, 10) == ''
	assert vdocindex_entries('[' + '{} ,'.repeat(vdocindex_max_entries) + '{}]').len == 0
	assert vdocindex_entries('{"module":"widgets"}').len == 0
}

fn test_vdocindex_hover_resolves_import_alias_and_preserves_range_native_docs() {
	mut app, dir, uri, source := vdocindex_test_fixture()
	defer { os.rmdir_all(dir) or {} }
	position := vdocindex_test_position(source, 'w.read_file()', 4)
	hover := Hover{
		contents: MarkupContent{ kind: 'markdown', value: 'Native documentation.' }
		range:    LSPRange{ start: position, end: Position{ line: position.line, char: position.char + 4 } }
	}
	actual := app.enrich_hover_documentation(uri, position, hover)
	assert actual.range == hover.range
	assert actual.contents.kind == 'markdown'
	assert actual.contents.value.starts_with('Native documentation.')
	assert actual.contents.value.contains('Reads the selected file.')
	assert actual.contents.value.contains('1.2.3')
	assert actual.contents.value.contains('Deprecated: Use read_text instead.')
	repeated := app.enrich_hover_documentation(uri, position, actual)
	assert repeated == actual
	local := vdocindex_test_position(source, '\n\tread_file()', 5)
	local_hover := app.enrich_hover_documentation(uri, local, hover)
	assert local_hover == hover
	comment := vdocindex_test_position(source, '// w.read_file()', 7)
	comment_hover := app.enrich_hover_documentation(uri, comment, hover)
	assert comment_hover == hover
}

fn test_vdocindex_methods_match_exact_receiver_and_reject_duplicate_entries() {
	mut app, dir, uri, source := vdocindex_test_fixture()
	defer { os.rmdir_all(dir) or {} }
	hover := Hover{ contents: MarkupContent{ kind: 'plaintext' } }
	reader := app.enrich_hover_documentation(uri, vdocindex_test_position(source, 'first.read()', 8), hover)
	writer := app.enrich_hover_documentation(uri, vdocindex_test_position(source, 'second.read()', 9), hover)
	assert reader.contents.value.contains('Reads from a Reader.')
	assert !reader.contents.value.contains('Reads from a Writer.')
	assert writer.contents.value.contains('Reads from a Writer.')
	target := VDocIndexTarget{ module_name: 'widgets', name: 'read', receiver: 'Reader', kind: 'method', source_path: os.join_path(dir, 'widgets', 'widgets.v') }
	duplicate := vdocindex_test_entry('read', 'Reader', '', 'Ambiguous documentation.')
	entries := vdocindex_entries(json2.encode([duplicate, duplicate]))
	assert app.vdocindex_match(entries, target, VDocIndexOptions{}, dir) == none
}

fn test_vdocindex_completion_preserves_edits_data_and_deprecation_flags() {
	mut app, dir, uri, source := vdocindex_test_fixture()
	defer { os.rmdir_all(dir) or {} }
	position := vdocindex_test_position(source, 'w.read_file()', 8)
	item := Detail{
		kind:                  3
		label:                 'read_file'
		documentation:         'Native docs.'
		insert_text:           'read_file()'
		additional_text_edits: [TextEdit{ range: LSPRange{}, new_text: 'import widgets\n' }]
		data:                  CompletionResolveData{ uri: uri, position: position, symbol: 'read_file' }
	}
	actual := app.enrich_completion_documentation(uri, position, [item])
	assert actual.len == 1
	assert actual[0].insert_text == item.insert_text
	assert actual[0].additional_text_edits == item.additional_text_edits
	assert actual[0].data == item.data
	assert actual[0].documentation.starts_with('Native docs.')
	assert actual[0].documentation.contains('Reads the selected file.')
	assert actual[0].deprecated or { false }
	assert (actual[0].tags or { []int{} }) == [1]
	repeated := app.enrich_completion_documentation(uri, position, actual)
	assert repeated == actual
	variable := Detail{ ...item, kind: 6 }
	variable_docs := app.enrich_completion_documentation(uri, position, [variable])
	assert variable_docs == [variable]
	method_position := vdocindex_test_position(source, 'first.read()', 9)
	methods := app.enrich_completion_documentation(uri, method_position, [Detail{ kind: 2, label: 'read' }])
	assert methods[0].documentation.contains('Reads from a Reader.')
}

fn test_vdocindex_replace_disable_missing_export_and_source_identity() {
	mut app, dir, uri, source := vdocindex_test_fixture()
	defer { os.rmdir_all(dir) or {} }
	position := vdocindex_test_position(source, 'w.read_file()', 4)
	hover := Hover{ contents: MarkupContent{ kind: 'markdown', value: 'Native docs.' } }
	index := os.join_path(dir, 'documentation.json')
	app.apply_vdocindex_settings('{"vdocindex":{"enable":true,"path":${json2.encode(index)},"replace":true}}')
	replaced := app.enrich_hover_documentation(uri, position, hover)
	assert !replaced.contents.value.contains('Native docs.')
	assert replaced.contents.value.contains('```v')
	app.apply_vdocindex_settings('{"vdocindex":{"enable":true,"path":${json2.encode(index)},"packages":false}}')
	assert app.enrich_hover_documentation(uri, position, hover) == hover
	app.apply_vdocindex_settings('{"vdocindex":{"enable":false,"path":${json2.encode(index)}}}')
	assert app.enrich_hover_documentation(uri, position, hover) == hover
	app.apply_vdocindex_settings('{"vdocindex":{"enable":true,"path":"missing.json"}}')
	assert app.enrich_hover_documentation(uri, position, hover) == hover
	target := VDocIndexTarget{ module_name: 'widgets', name: 'read_file', kind: 'fn', source_path: os.join_path(dir, 'widgets', 'widgets.v') }
	wrong := vdocindex_entries(json2.encode([vdocindex_test_entry('read_file', '', os.join_path(dir, 'other', 'widgets.v'), 'Wrong source version.')]))
	assert app.vdocindex_match(wrong, target, VDocIndexOptions{}, dir) == none
}

fn test_vdocindex_accepts_current_and_older_stdlib_source_paths() {
	mut app := App{
		v_dir_cached: true
		v_dir:        os.join_path(os.temp_dir(), 'vdocindex_fake_v_root')
	}
	target := VDocIndexTarget{
		module_name: 'os'
		name:        'read_file'
		kind:        'fn'
		source_path: normalize_overlay_path(os.join_path(app.v_dir, 'vlib', 'os', 'file.c.v'))
	}
	for source_path in ['vlib/os/file.c.v', 'os/file.c.v'] {
		entries := vdocindex_entries(json2.encode([{
			'module':   'os'
			'name':     'read_file'
			'kind':     'fn'
			'snippet':  'Reads a file.'
			'src_path': source_path
		}]))
		entry := app.vdocindex_match(entries, target, VDocIndexOptions{ packages: false }, '') or { panic('stdlib entry did not match') }
		assert entry.snippet == 'Reads a file.'
	}
}
