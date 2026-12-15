module main

import json2
import os
import time

fn presentation_test_app() &App {
	return &App{
		open_files:          map[string]string{}
		temp_dir:            os.temp_dir()
		position_encoding:   .utf16
		suppress_lsp_output: true
	}
}

fn presentation_test_position(content string, needle string, after int) Position {
	offset := content.index(needle) or { panic('missing ${needle}') }
	return byte_offset_to_position(content, offset + after, .utf16)
}

fn presentation_test_range(content string) LSPRange {
	return LSPRange{
		start: Position{}
		end:   byte_offset_to_position(content, content.len, .utf16)
	}
}

fn test_presentation_constant_hints_keep_literals_and_reject_partial_expressions() {
	content := "module main\nconst (\n\tmessage = 'hello // world'\n\tanswer = 42\n\tcalculated = 1 + unknown\n)\nconst enabled = true // explanation\n"
	hints := presentation_constant_hints(content, .utf16)
	assert hints.len == 3
	assert hints.map(it.label) == [': string', ': int', ': bool']
	assert hints[0].position == presentation_test_position(content, 'message', 'message'.len)
	assert hints[2].position == presentation_test_position(content, 'enabled', 'enabled'.len)
}

fn test_presentation_enum_values_stop_on_unknown_and_resume_at_explicit_literal() {
	content := 'module main\nenum Color {\n\tred\n\tgreen = 8\n\tblue\n\tunknown = calculation()\n\tuncertain\n\treset = 20\n\tlast\n}\n'
	hints := presentation_enum_hints(content, .utf16)
	assert hints.map(it.label) == [' = 0', ' = 9', ' = 21']
	assert hints[1].position == presentation_test_position(content, 'blue', 'blue'.len)
	flags := presentation_enum_hints('@[flag]\nenum Permission {\n\tread\n\twrite\n\texecute\n}\n', .utf16)
	assert flags.map(it.label) == [' = 1', ' = 2', ' = 4']
}

fn test_presentation_flag_enum_hints_follow_explicit_bit_positions_and_hover_values() {
	for attribute in ['@[flag]', '[flag]'] {
		content := '${attribute}\nenum Access {\n\tread = 3\n\twrite\n\texecute\n\tjump = Access.read + 4\n\tnext\n}\n'
		hints := presentation_enum_hints(content, .utf16)
		assert hints.map(it.label) == [' = 16', ' = 32', ' = 256']
		for i, name in ['write', 'execute', 'next'] {
			assert hints[i].position == presentation_test_position(content, name, name.len)
		}
		hover_lines := native_hover_enum_lines(content, 'Access') or { panic('Missing enum hover') }
		assert hover_lines[1].ends_with(' (16)')
		assert hover_lines[2].ends_with(' (32)')
		assert hover_lines[4].ends_with(' (256)')
	}
}

fn test_presentation_flag_enum_hints_reject_overflow_and_resume_at_known_positions() {
	content := '@[flag]\nenum Access {\n\thigh = 63\n\ttoo_high\n\toverflow = 9223372036854775808\n\tunknown\n\treset = (1 << 1)\n\tvalid\n}\n'
	hints := presentation_enum_hints(content, .utf16)
	assert hints.map(it.label) == [' = 8']
	assert hints[0].position == presentation_test_position(content, 'valid', 'valid'.len)
	ordinary := '@[deprecated: "flag"]\nenum Plain {\n\tfirst\n\tsecond\n}\n'
	assert presentation_enum_hints(ordinary, .utf16).map(it.label) == [' = 0', ' = 1']
}

fn test_presentation_ranges_do_not_annotate_variadics_spreads_comments_or_strings() {
	mut app := presentation_test_app()
	content := "module main\nfn variadic(values ...int) {}\nfn main() {\n\ttext := '1..2 or {'\n\t// for i in 1...9 {}\n\tfor i in 0..10 {}\n\tfor i in 1...10 {}\n\tpart := values[..3]\n\tvariadic(...values)\n\tcopy := Thing{..original}\n\tvalue := read() or { return }\n}\n"
	hints := app.presentation_expression_hints('file:///presentation.v', content)
	assert hints.filter(it.label == ' < ').len == 2
	assert hints.filter(it.label == ' <= ').len == 1
	errors := hints.filter(it.label == ' err: IError')
	assert errors.len == 1
	assert errors[0].position.line == 10
}

fn test_presentation_anonymous_return_hint_requires_a_single_known_expression() {
	mut app := presentation_test_app()
	content := 'module main\nfn main() {\n\ta := fn () { return 42 }\n\tb := fn () int { return 42 }\n\tc := fn () { return missing }\n\td := fn () { if ok { return 1 }; return 2 }\n}\n'
	hints := app.presentation_expression_hints('file:///presentation.v', content)
	assert hints.len == 1
	assert hints[0].label == ' int'
	assert hints[0].position == presentation_test_position(content, 'fn ()', 'fn ()'.len)
}

fn test_presentation_merge_filters_the_exact_range_and_preserves_compiler_hint() {
	mut app := presentation_test_app()
	content := 'module main\nconst value = 7\nconst other = true\n'
	position := presentation_test_position(content, 'value', 'value'.len)
	base := [InlayHint{ position: position, label: ': int', kind: 1, tooltip: 'Compiler answer' }]
	result := app.presentation_inlay_hints('file:///presentation.v', content,
		LSPRange{ start: position, end: position }, base)
	assert result.len == 1
	assert result[0].tooltip or { '' } == 'Compiler answer'
	data := result[0].data or { panic('missing resolve context') }
	assert data.uri == 'file:///presentation.v'
	assert data.position == position
}

fn test_presentation_struct_hints_follow_declared_order_and_utf16_columns() {
	root := os.join_path(os.temp_dir(), 'vls_presentation_${time.now().unix_nano()}')
	os.mkdir_all(root) or { panic(err) }
	defer { os.rmdir_all(root) or {} }
	path := os.join_path(root, 'main.v')
	uri := path_to_uri(path)
	content := "module main\nstruct Pair {\n\tname string\n\tcount int\n}\nfn main() {\n\tp := Pair{'😀', 3}\n\tq := Pair{count: 3, name: 'x'}\n}\n"
	os.write_file(path, content) or { panic(err) }
	mut app := presentation_test_app()
	app.open_files[uri] = content
	hints := app.presentation_struct_hints(uri, content)
	assert hints.map(it.label) == ['name: ', 'count: ', '#1 ']
	assert hints[0].position == presentation_test_position(content, "'😀'", 0)
	assert hints[1].position == presentation_test_position(content, "'😀', 3", "'😀', ".len)
	assert (hints[2].tooltip or { '' }).contains('field 1')
}

fn test_presentation_inline_completion_uses_visible_local_scope_and_suffix_edits() {
	app := presentation_test_app()
	content := 'module main\nfn main(count int) {\n\tcopy := 1\n\tif true {\n\t\tconcealed := 2\n\t}\n\tprintln(co)\n}\n'
	position := presentation_test_position(content, 'println(co)', 'println(co'.len)
	items := app.presentation_inline_completions(content, position)
	assert items.map(it.insert_text) == ['py', 'unt']
	for item in items {
		assert item.range.start == position
		assert item.range.end == position
	}
	complete := content.replace('println(co)', 'println(count)')
	assert app.presentation_inline_completions(complete,
		presentation_test_position(complete, 'println(count)', 'println(co'.len)).map(it.insert_text) == ['py']
}

fn test_presentation_inline_completion_rejects_comments_strings_and_members() {
	app := presentation_test_app()
	for line in ["println('co')", '// co', 'object.co', 'object. co'] {
		content := 'module main\nfn main(count int) {\n\t${line}\n}\n'
		position := presentation_test_position(content, line, (line.index('co') or { 0 }) + 2)
		assert app.presentation_inline_completions(content, position).len == 0
	}
	assert app.presentation_inline_completions('', Position{ line: -1 }).len == 0
	assert app.presentation_inline_completions('fn main(count int) { co',
		Position{ line: 0, char: 999 }).len == 0
}

fn test_presentation_inline_completion_positions_follow_negotiated_encoding() {
	app := presentation_test_app()
	content := "module main\nfn main(count int) {\n\tprintln('😀'); println(co)\n}\n"
	position := presentation_test_position(content, 'println(co)', 'println(co'.len)
	items := app.presentation_inline_completions(content, position)
	assert items.len == 1
	assert items[0].insert_text == 'unt'
	assert items[0].range.start == position
	assert items[0].range.start.char < content.split_into_lines()[2].len - 1
}

fn test_presentation_debug_values_include_parameters_and_only_live_shadowed_bindings() {
	app := presentation_test_app()
	content := 'module main\nfn main(parameter int) {\n\tvalue := 1\n\tif true {\n\t\tvalue := 2\n\t\tonly_here := 3\n\t\tprintln(value + parameter + only_here)\n\t}\n\tprintln(value + parameter)\n}\n'
	inside := presentation_test_position(content, 'println(value + parameter + only_here)',
		'println(value + parameter + only_here)'.len)
	values := app.presentation_debug_values(content, presentation_test_range(content), inside)
	names := values.map(it.variable_name or { '' })
	assert names.len == 3
	assert 'parameter' in names
	assert 'only_here' in names
	assert values.filter(it.variable_name or { '' } == 'value')[0].range.start.line == 4
	outside := presentation_test_position(content, '\tprintln(value + parameter)',
		'\tprintln(value + parameter)'.len)
	outer := app.presentation_debug_values(content, presentation_test_range(content), outside)
	assert outer.map(it.variable_name or { '' }).sorted() == ['parameter', 'value']
	assert outer.filter(it.variable_name or { '' } == 'value')[0].range.start.line == 2
}

fn test_presentation_debug_values_limit_locations_to_viewport_and_exclude_fields() {
	app := presentation_test_app()
	content := "module main\nfn main(value int) {\n\tprintln('😀'); println(value)\n\tprintln(object.value)\n}\n"
	stopped := presentation_test_position(content, 'println(object.value)', 'println(object.value)'.len)
	start := presentation_test_position(content, "println('😀')", 0)
	values := app.presentation_debug_values(content, LSPRange{ start: start, end: stopped }, stopped)
	assert values.len == 1
	assert values[0].range.start == presentation_test_position(content, 'println(value)', 'println('.len)
	assert values[0].text == none
	assert values[0].case_sensitive_lookup or { false }
}

fn test_presentation_inline_value_wire_shape_has_debugger_lookup_without_type_text() {
	mut app := presentation_test_app()
	uri := 'file:///presentation.v'
	content := 'module main\nfn main(input int) {\n\tvalue := input\n\tprintln(value)\n}\n'
	app.open_files[uri] = content
	stop := presentation_test_position(content, 'println(value)', 'println(value)'.len)
	response := app.handle_presentation_inline_value(Request{
		id:     7
		params: json2.encode(PresentationInlineValueParams{
			text_document: TextDocumentIdentifier{ uri: uri }
			range:         presentation_test_range(content)
			context:       PresentationInlineValueContext{
				stopped_location: LSPRange{ start: stop, end: stop }
			}
		})
	})
	wire := encode_response_payload(response)
	assert wire.contains('"variableName":"value"')
	assert wire.contains('"caseSensitiveLookup":true')
	assert !wire.contains('"text"')
	assert !wire.contains('"_type"')
}

fn test_presentation_code_lenses_have_lazy_navigation_and_exact_field_counts() {
	mut app := presentation_test_app()
	content := 'module main\nstruct Pair {\n\tfirst int\n\tsecond string\n}\ninterface Reader {\n\tread() string\n}\nfn main() {}\n'
	lenses := app.presentation_code_lenses('file:///presentation.v', content)
	commands := lenses.filter(it.command != none)
	assert commands.len == 1
	command := commands[0].command or { panic('missing field lens') }
	assert command.title == '2 fields'
	assert command.command == 'vls.showFields'
	mut references := 0
	mut implementations := 0
	for lens in lenses {
		if raw := lens.data {
			data := json2.decode[PresentationLensData](raw) or { panic(err) }
			if data.kind == 'references' { references++ }
			if data.kind == 'implementations' { implementations++ }
		}
	}
	assert references == 3
	assert implementations == 1
	plain := CodeLens{ range: LSPRange{}, command: Command{ title: 'Run Main', command: 'vls.runFile' } }
	assert app.resolve_presentation_code_lens(plain) == plain
}

fn test_presentation_inlay_resolve_retains_context_and_provides_explanation() {
	mut app := presentation_test_app()
	hint := InlayHint{ position: Position{ line: 3, char: 5 }, label: ': int', kind: 1 }
	response := app.handle_inlay_hint_resolve(Request{ id: 9, params: json2.encode(hint) })
	assert response.result is InlayHint
	resolved := response.result as InlayHint
	assert resolved.position == hint.position
	assert resolved.label == hint.label
	assert (resolved.tooltip or { '' }).contains('int')
}

fn test_presentation_debug_values_locate_multiline_parameters_and_not_function_names() {
	app := presentation_test_app()
	content := 'module main\nfn value(value int,\n\tsecond string\n) {\n\tprintln(value)\n\tprintln(second)\n}\n'
	stop := presentation_test_position(content, 'println(second)', 'println(second)'.len)
	values := app.presentation_debug_values(content, presentation_test_range(content), stop)
	assert values.len == 2
	value := values.filter(it.variable_name or { '' } == 'value')[0]
	assert value.range.start == presentation_test_position(content, 'value int', 0)
	second := values.filter(it.variable_name or { '' } == 'second')[0]
	assert second.range.start == presentation_test_position(content, 'second string', 0)
}

fn test_presentation_settings_merge_each_option_and_apply_complete_snapshots() {
	mut app := presentation_test_app()
	app.update_presentation_options('{"settings":{"vls":{"presentation":{"enumValues":false,"referenceLenses":false,"structFieldLenses":false}}}}')
	assert !app.presentation_options.enum_values
	assert !app.presentation_options.reference_lenses
	assert app.presentation_options.range_bounds
	merged := presentation_options_from_patch(app.presentation_options, PresentationOptionsPatch{ constant_types: false })
	assert !merged.constant_types && !merged.enum_values
	assert merged.range_bounds
	app.update_presentation_options('{"settings":{"presentation":{"constantTypes":false,"enumValues":false,"referenceLenses":false,"structFieldLenses":false}}}')
	assert !app.presentation_options.constant_types
	assert !app.presentation_options.enum_values
	assert app.presentation_options.implementation_lenses
	content := 'module main\nconst count = 2\nenum Color {\n\tred\n}\nstruct Pair {\n\tvalue int\n}\n'
	hints := app.presentation_inlay_hints('file:///presentation.v', content,
		presentation_test_range(content), []InlayHint{})
	assert hints.len == 0
	lenses := app.presentation_code_lenses('file:///presentation.v', content)
	assert lenses.len == 1
	data := json2.decode[PresentationLensData](lenses[0].data or { '' }) or { panic(err) }
	assert data.kind == 'superinterfaces'
	app.update_presentation_options('{"settings":{"vls":{"presentation":{"enumValues":true}}}}')
	assert app.presentation_options.enum_values
	assert app.presentation_options.constant_types
}

fn test_presentation_navigation_lens_switches_are_independent() {
	content := 'module main\ninterface Reader {\n\tread() string\n}\ninterface Child {\n\tReader\n}\nstruct Pair {\n\tfirst int\n\tsecond string\n}\n'
	for disabled in ['implementationLenses', 'inheritorLenses', 'superinterfaceLenses'] {
		mut app := presentation_test_app()
		app.apply_editor_configuration('{"settings":{"presentation":{"referenceLenses":false,"structFieldLenses":false,"${disabled}":false}}}')
		lenses := app.presentation_code_lenses('file:///presentation.v', content)
		mut kinds := []string{}
		for lens in lenses {
			data := json2.decode[PresentationLensData](lens.data or { panic('missing navigation data') }) or { panic(err) }
			kinds << data.kind
		}
		assert kinds.filter(it == 'implementations').len == if disabled == 'implementationLenses' {
			0
		} else {
			2
		}
		assert kinds.filter(it == 'inheritors').len == if disabled == 'inheritorLenses' {
			0
		} else {
			2
		}
		assert kinds.filter(it == 'superinterfaces').len == if disabled == 'superinterfaceLenses' {
			0
		} else {
			3
		}
	}
}

fn test_presentation_struct_field_threshold_includes_boundary_and_master_gate() {
	content := 'module main\nstruct Empty {}\nstruct Small {\n\tone int\n}\nstruct Pair {\n\tone int\n\ttwo int\n}\n'
	mut app := presentation_test_app()
	app.apply_editor_configuration('{"settings":{"presentation":{"referenceLenses":false,"superinterfaceLenses":false,"structFieldLensThreshold":2}}}')
	lenses := app.presentation_code_lenses('file:///presentation.v', content)
	assert lenses.len == 1
	command := lenses[0].command or { panic('missing field count') }
	assert command.title == '2 fields'
	app.apply_editor_configuration('{"settings":{"codeLens":{"enabled":false},"presentation":{"structFieldLensThreshold":0}}}')
	disabled := app.presentation_code_lenses('file:///presentation.v', content)
	assert disabled.len == 0
	app.apply_editor_configuration('{"settings":{"presentation":{"referenceLenses":false,"superinterfaceLenses":false}}}')
	defaults := app.presentation_code_lenses('file:///presentation.v', content)
	assert defaults.len == 3
	first := defaults[0].command or { panic('missing empty-struct lens') }
	assert first.title == '0 fields'
}

fn test_vscode_uncounted_reference_lens_peeks_references() {
	mut app := presentation_test_app()
	app.client_name = 'Visual Studio Code'
	app.supports_show_document = true
	data := PresentationLensData{
		uri:      'file:///tmp/game/main.v'
		position: Position{
			line: 2
			char: 7
		}
		kind:     'references'
	}
	uncounted := app.reference_lens_command(data, none)
	assert uncounted.title == 'Find references'
	assert uncounted.command == 'editor.action.findReferences'
	single := app.reference_lens_command(data, [Location{ uri: data.uri }])
	assert single.title == '1 reference'
	assert single.command == 'vls.pickReferences'
}

fn test_static_method_reference_lens_anchors_on_method_name() {
	content := 'module main\n\nfn Game.new() {}\n'
	symbols := encode_document_symbols(parse_document_symbols(content), content.split_into_lines(),
		.utf16)
	method := symbols.filter(it.name == 'Game.new')
	assert method.len == 1
	range := reference_lens_range(method[0])
	assert range.start == Position{
		line: 2
		char: 8
	}
	assert range.end == method[0].selection_range.end
}
