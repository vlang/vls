module main

import os

const struct_signature_fixture_fields = 'struct Config {\n\tfirst int\n\tsecond string\n\tthird bool\n}\n'

fn struct_signature_fixture(text string, extra_files map[string]string) (App, string, string, Position) {
	root := make_unique_temp_path('vls_struct_signature', '')
	os.mkdir_all(root) or { panic(err) }
	offset := text.index('<caret>') or { panic('missing fixture cursor') }
	content := text.replace('<caret>', '')
	path := os.join_path(root, 'main.v')
	os.write_file(os.join_path(root, 'v.mod'), "Module { name: 'signature_fixture' }\n") or { panic(err) }
	os.write_file(path, content) or { panic(err) }
	for name, source in extra_files {
		destination := os.join_path(root, name)
		os.mkdir_all(os.dir(destination)) or { panic(err) }
		os.write_file(destination, source) or { panic(err) }
	}
	uri := path_to_uri(path)
	mut app := App{ workspace_roots: [root], position_encoding: .utf16 }
	app.open_files[uri] = content
	app.ensure_dirs_indexed([root])
	return app, root, uri, byte_offset_to_position(content, offset, .utf16)
}

fn test_struct_signature_empty_and_incomplete_literals_show_declared_fields() {
	for literal in ['Config{<caret>}', 'Config{<caret>'] {
		mut app, root, uri, position := struct_signature_fixture('module main\n' + struct_signature_fixture_fields +
			'fn main() {\n\t_ := ' + literal + '\n}', {})
		defer { os.rmdir_all(root) or {} }
		result := app.source_struct_literal_signature(uri, position) or { panic('signature missing') }
		assert result.signatures.len == 1
		assert result.signatures[0].parameters.map(it.label) == ['first: int', 'second: string',
			'third: bool']
		assert result.active_parameter == 0
	}
}

fn test_struct_signature_keyed_fields_disappear_except_current_field() {
	mut app, root, uri, position := struct_signature_fixture('module main\n' + struct_signature_fixture_fields +
		'fn main() {\n\t_ := Config{ first: 1, third: true<caret> }\n}', {})
	defer { os.rmdir_all(root) or {} }
	result := app.source_struct_literal_signature(uri, position) or { panic('signature missing') }
	assert result.signatures[0].parameters.map(it.label) == ['second: string', 'third: bool']
	assert result.active_parameter == 1
}

fn test_struct_signature_partial_field_prefix_selects_remaining_field() {
	mut app, root, uri, position := struct_signature_fixture('module main\n' + struct_signature_fixture_fields +
		'fn main() {\n\t_ := Config{ first: 1, thi<caret> }\n}', {})
	defer { os.rmdir_all(root) or {} }
	result := app.source_struct_literal_signature(uri, position) or { panic('signature missing') }
	assert result.signatures[0].parameters.map(it.label) == ['second: string', 'third: bool']
	assert result.active_parameter == 1
}

fn test_struct_signature_positional_literals_advance_past_filled_fields() {
	mut app, root, uri, position := struct_signature_fixture('module main\n' + struct_signature_fixture_fields +
		'fn main() {\n\t_ := Config{1, <caret>"text", false}\n}', {})
	defer { os.rmdir_all(root) or {} }
	result := app.source_struct_literal_signature(uri, position) or { panic('signature missing') }
	assert result.signatures[0].parameters.map(it.label) == ['second: string', 'third: bool']
	assert result.active_parameter == 0
}

fn test_struct_signature_defers_to_inner_calls_and_ignores_declaration_bodies() {
	for source in [
		'fn main() { _ := Config{ first: helper(1, <caret>2) } }',
		'fn helper() Config { <caret>return Config{} }',
		'fn main() { match Config{} { Config { <caret> } } }',
		'fn main() { _ := Config{ ..previous, <caret> } }',
	] {
		mut app, root, uri, position := struct_signature_fixture('module main\n' + struct_signature_fixture_fields + source, {})
		defer { os.rmdir_all(root) or {} }
		assert app.source_struct_literal_signature(uri, position) == none, source
	}
}

fn test_struct_signature_import_aliases_expose_only_public_fields() {
	main_source := 'module main\nimport settings as cfg\nfn main() { _ := cfg.Options{<caret>} }\n'
	dependency := 'module settings\npub struct Options {\n\tsecret string\npub:\n\tcount int\npub mut:\n\tenabled bool\n}\n'
	mut app, root, uri, position := struct_signature_fixture(main_source, {
		'settings/options.v': dependency
	})
	defer { os.rmdir_all(root) or {} }
	result := app.source_struct_literal_signature(uri, position) or { panic('imported signature missing') }
	assert result.signatures[0].parameters.map(it.label) == ['count: int', 'enabled: bool']
	assert result.signatures[0].label.starts_with('cfg.Options{')
}

fn test_struct_signature_nested_literals_and_unicode_positions() {
	source := 'module main\nstruct Inner {\n\tname string\n}\nstruct Outer {\n\tinner Inner\n\tother int\n}\nfn main() {\n\t/* 🚀 */ _ := Outer{inner: Inner{<caret>}}\n}\n'
	mut app, root, uri, position := struct_signature_fixture(source, {})
	defer { os.rmdir_all(root) or {} }
	result := app.source_struct_literal_signature(uri, position) or { panic('nested signature missing') }
	assert result.signatures[0].parameters.map(it.label) == ['name: string']
	assert result.signatures[0].label.starts_with('Inner{')
}

fn test_struct_signature_multiline_values_and_comments_do_not_fill_outer_fields() {
	source := 'module main\n' + struct_signature_fixture_fields +
		'fn main() {\n\t_ := Config{\n\t\t// explanation\n\t\tfirst: int([1, 2, 3].len)\n\t\tsecond: "third: false"\n\t\t<caret>\n\t}\n}\n'
	mut app, root, uri, position := struct_signature_fixture(source, {})
	defer { os.rmdir_all(root) or {} }
	result := app.source_struct_literal_signature(uri, position) or { panic('multiline signature missing') }
	assert result.signatures[0].parameters.map(it.label) == ['third: bool']
}
