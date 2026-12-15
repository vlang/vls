module main

import os
import time

fn test_native_hover_interface_members_include_fields_methods_and_sections() {
	content := 'module main\ninterface Animal {\n\tname string\n\t// Documentation stays outside the declaration body.\n\tsound() string\n\tmove(\n\t\tx int,\n\t\ty int\n\t) !string\nmut:\n\tage int\n\tadvance()\n}\n'
	mut app := App{}
	actual := app.declaration_hover_value('', content, 'interface Animal')
	assert actual == '```v\ninterface Animal {\n\tname string\n\tsound() string\n\tmove( x int, y int ) !string\n\tmut:\n\tage int\n\tadvance()\n}\n```'
	assert declaration_type_name('pub interface Reader[T]') == 'Reader'
	assert declaration_type_name('type Reader = fn () string') == ''
}

fn test_native_hover_interface_and_enum_keep_member_bounds() {
	mut members := []string{}
	for i in 0 .. 23 { members << 'method_${i}() int' }
	mut app := App{}
	source := 'interface Large {\n${members.join('\n')}\n}\n'
	actual := app.declaration_hover_value('', source, 'interface Large')
	assert actual.contains('method_19() int')
	assert !actual.contains('method_20() int')
	assert actual.contains('// ... 3 more')
	mut fields := []string{}
	for i in 0 .. 23 { fields << 'value_${i}' }
	enum_source := 'enum Many {\n${fields.join('\n')}\n}\n'
	enum_hover := app.declaration_hover_value('', enum_source, 'enum Many')
	assert enum_hover.contains('value_19 = 19')
	assert !enum_hover.contains('value_20 =')
	assert enum_hover.contains('// ... 3 more')
}

fn test_native_hover_computes_integer_enum_values_and_resumes_after_unknowns() {
	source := 'enum Number {\n\tnegative = -2\n\tprevious\n\tzero\n\thex = 0x10\n\tshifted = (1 << 2)\n\treference = Number.shifted + 2\n\topaque = external_value\n\tunknown\n\treset = 1_000\n\tnext\n\toverflow = 9223372036854775807\n\tunrepresentable\n}\n'
	values := native_hover_enum_lines(source, 'Number') or { panic('Missing enum') }
	assert values == ['negative = -2', 'previous = -1', 'zero = 0', 'hex = 16', 'shifted = 4',
		'reference = 6', 'opaque = external_value', 'unknown', 'reset = 1000', 'next = 1001',
		'overflow = 9223372036854775807', 'unrepresentable']
}

fn test_native_hover_flag_values_use_bit_positions_and_exact_attribute_names() {
	for prefix in ['@[flag]', '[flag]'] {
		source := '${prefix}\nenum Access {\n\tread\n\twrite = 3\n\texecute\n}\n'
		values := native_hover_enum_lines(source, 'Access') or { panic('Missing enum') }
		assert values == ['read = 0b00001 (1)', 'write = 0b01000 (8)', 'execute = 0b10000 (16)']
	}
	ordinary := '@[deprecated: "flag"]\nenum Plain {\n\tfirst\n\tsecond\n}\n'
	assert native_hover_enum_lines(ordinary, 'Plain') or { []string{} } == ['first = 0', 'second = 1']
	unknown := '@[flag]\nenum Flags {\n\ta = external\n\tb\n\tc = 2\n\td\n}\n'
	assert native_hover_enum_lines(unknown, 'Flags') or { []string{} } == [
		'a = external',
		'b',
		'c = 0b0100 (4)',
		'd = 0b1000 (8)',
	]
}

fn test_native_hover_keeps_quoted_expressions_and_strips_comments_from_signatures() {
	source := 'enum Character {\n\tfirst = `a` // this value needs compiler evaluation\n\tnext\n}\n'
	assert native_hover_enum_lines(source, 'Character') or { []string{} } == [
		'first = `a`',
		'next',
	]
	iface := 'interface Reader {\n\tread( // next line is a parameter\n\t\tname string // parameter documentation\n\t) string\n}\n'
	assert native_hover_interface_lines(iface, 'Reader') or { []string{} } == ['read( name string ) string']
}

fn test_native_hover_integer_evaluation_uses_v_precedence_and_rejects_unsafe_guesses() {
	values := {
		'base': i64(5)
	}
	assert native_hover_integer('1 | 2 ^ 3', values, 'Number') or { -1 } == 0
	assert native_hover_integer('1 << 2 * 3', values, 'Number') or { -1 } == 12
	assert native_hover_integer('1 + 2 * 3', values, 'Number') or { -1 } == 7
	assert native_hover_integer('(.base + 3) & 0xff', values, 'Number') or { -1 } == 8
	assert native_hover_integer('-9223372036854775808', values, 'Number') or { 0 } == min_i64
	for expression in ['1 / 0', '1 % 0', '1 << 64', '1 << -1', '9223372036854775807 + 1',
		'9223372036854775808', '-9223372036854775809', '0xffffffffffffffff', '10foo',
		'-9223372036854775808 - 1', '-9223372036854775808 / -1', '-9223372036854775808 * -1',
		'9223372036854775807 * 2', 'other.base', 'function()', 'u64(3)', '1 +', '((1)'] {
		assert native_hover_integer(expression, values, 'Number') == none, expression
	}
}

fn test_vv_script_diagnostic_and_run_targets_keep_existing_validation() {
	root := os.join_path(os.temp_dir(), 'vls_vv_audit_${os.getpid()}_${time.now().unix_nano()}')
	os.mkdir_all(root) or { panic(err) }
	defer { os.rmdir_all(root) or {} }
	path := os.join_path(root, 'script.vv')
	os.write_file(path, 'println(unknown)\n') or { panic(err) }
	assert diagnostic_source_path_is_valid('script.vv', '')
	assert diagnostic_source_path_is_valid('script.vv', root)
	assert !diagnostic_source_path_is_valid('missing.vv', root)
	assert !diagnostic_source_path_is_valid('script.vv.bak', '')
	diagnostic := parse_v_check_diagnostic_header('${path}:1:9: error: unknown identifier', root) or {
		panic('Missing .vv compiler diagnostic')
	}
	assert diagnostic.path == path
	assert diagnostic.line_nr == 1
	assert diagnostic.col == 9
	assert diagnostic.message == 'unknown identifier'
	mut app := App{}
	uri, target, problem := app.code_lens_command_target([path])
	assert problem == ''
	assert uri == path_to_uri(path)
	assert target == normalize_overlay_path(path)
	unsaved := path_to_uri(os.join_path(root, 'unsaved.vv'))
	app.open_files[unsaved] = 'println(1)\n'
	_, _, unsaved_problem := app.code_lens_command_target([unsaved])
	assert unsaved_problem == ''
	_, _, remote_problem := app.code_lens_command_target(['https://example.com/script.vv'])
	assert remote_problem == 'only local files can be run'
}

fn test_vv_run_overlay_preserves_original_source_path_macros() {
	root := os.join_path(os.temp_dir(), 'vls_vv_overlay_${os.getpid()}_${time.now().unix_nano()}')
	source_root := os.join_path(root, 'source')
	temp_root := os.join_path(root, 'overlay')
	os.mkdir_all(source_root) or { panic(err) }
	os.mkdir_all(temp_root) or { panic(err) }
	defer { os.rmdir_all(root) or {} }
	source_path := os.join_path(source_root, 'script.vv')
	temp_path := os.join_path(temp_root, 'script.vv')
	source := 'println(@FILE)\n'
	os.write_file(source_path, source) or { panic(err) }
	os.write_file(temp_path, source) or { panic(err) }
	overlay := CompilationOverlay{
		source_root:   normalize_overlay_path(source_root)
		temp_root:     normalize_overlay_path(temp_root)
		temp_work_dir: normalize_overlay_path(temp_root)
	}
	preserve_code_lens_overlay_source_paths(overlay, map[string]string{}) or { panic(err) }
	rewritten := os.read_file(temp_path) or { panic(err) }
	assert !rewritten.contains('@FILE')
	assert rewritten.contains(normalize_overlay_path(source_path))
	assert os.read_file(source_path) or { '' } == source
}
