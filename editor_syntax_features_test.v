module main

fn syntax_attribute_position(source string, needle string, offset int, encoding PositionEncoding) Position {
	start := source.index(needle) or { panic('Missing fixture token ${needle}') }
	return byte_offset_to_position(source, start + offset, encoding)
}

fn test_attribute_hover_resolves_only_attribute_names_and_links_sources() {
	source := "module main\n@[deprecated('use current()'); inline]\nfn legacy() {}\nstruct Config {\n\tname string @[json: 'displayName'; required]\n}\n"
	for name in ['deprecated', 'inline', 'json', 'required'] {
		position := syntax_attribute_position(source, name, 2, .utf16)
		hover := attribute_hover_at(source, position, .utf16) or { panic('No hover for ${name}') }
		assert hover.contents.kind == 'markdown'
		assert hover.contents.value.contains('@[${name}]')
		assert hover.contents.value.contains('https://github.com/vlang/v/blob/master/doc/')
		range := hover.range or { panic('Missing attribute range') }
		assert range.start == syntax_attribute_position(source, name, 0, .utf16)
		assert range.end == syntax_attribute_position(source, name, name.len, .utf16)
	}
	assert (builtin_attribute_description('manualfree') or { '' }).contains('does not disable the garbage collector')
	assert (builtin_attribute_description('unsafe') or { '' }).contains('body still receives normal checks')
}

fn test_attribute_hover_rejects_variables_comments_strings_and_arguments() {
	fixtures := [
		'fn main() { inline := 1; println(inline) }',
		'fn main() { values := [1]; _ = values[inline] }',
		'// @[inline]\nfn main() {}',
		'/* @[inline] */\nfn main() {}',
		"fn main() { println('@[inline]') }",
		'@[json: inline]\nstruct Item {}',
		'@[Route(inline: true)]\nfn handler() {}',
		'@[Route(values: [inline])]\nfn handler() {}',
		"@[deprecated: 'inline']\nfn old() {}",
	]
	for source in fixtures {
		position := syntax_attribute_position(source, 'inline', 2, .utf16)
		assert attribute_hover_at(source, position, .utf16) == none, source
	}
	source := '@[custom_attribute]\nfn handler() {}'
	assert attribute_hover_at(source, Position{ line: 0, char: 5 }, .utf16) == none
	assert builtin_attribute_description('custom_attribute') == none
}

fn test_attribute_hover_handles_multiline_lists_and_encoded_columns() {
	source := "struct Config {\n\tname string = 'λ🙂' @[json: 'displayName';\n\t\trequired]\n}\n"
	for encoding in [PositionEncoding.utf8, .utf16, .utf32] {
		json_pos := syntax_attribute_position(source, 'json', 2, encoding)
		hover := attribute_hover_at(source, json_pos, encoding) or { panic('Missing JSON attribute hover') }
		range := hover.range or { panic('Missing range') }
		assert range.start == syntax_attribute_position(source, 'json', 0, encoding)
		assert range.end == syntax_attribute_position(source, 'json', 4, encoding)
		required_pos := syntax_attribute_position(source, 'required', 2, encoding)
		assert attribute_hover_at(source, required_pos, encoding) != none
	}
	assert attribute_hover_at(source, Position{ line: -1 }, .utf16) == none
	assert attribute_hover_at(source, Position{ line: 1, char: -1 }, .utf16) == none
	assert attribute_hover_at(source, Position{ line: 1, char: 500 }, .utf16) == none
	assert attribute_hover_at(source, Position{ line: 100 }, .utf16) == none
}

fn test_attribute_hover_ignores_nested_call_argument_names_and_partial_custom_names() {
	source := '@[Route(options: [inline]); noinline]\nfn handler() {}\n@[unknown_inline]\nfn other() {}\n'
	assert attribute_hover_at(source, syntax_attribute_position(source, '[inline]', 3, .utf16), .utf16) == none
	assert attribute_hover_at(source, syntax_attribute_position(source, 'noinline', 2, .utf16), .utf16) != none
	assert attribute_hover_at(source, syntax_attribute_position(source, 'unknown_inline', 10, .utf16), .utf16) == none
	incomplete := '@[inline'
	assert attribute_hover_at(incomplete, Position{ char: 5 }, .utf16) != none
}

fn test_attribute_hover_covers_json_orm_and_compiler_attributes() {
	for name in ['assert_continues', 'nonnull', 'primary', 'omitempty', 'json_as_number', 'soa',
		'nocopy', 'sql', 'table'] {
		source := '@[${name}]\nstruct Record {}\n'
		hover := attribute_hover_at(source, syntax_attribute_position(source, name, 2, .utf16), .utf16) or {
			panic('Missing ${name} hover')
		}
		assert hover.contents.value.contains('@[${name}]')
		assert hover.contents.value.contains('https://github.com/vlang/v/')
	}
	assert (builtin_attribute_description('nonnull') or { '' }).contains('does not document or recognize')
	assert (builtin_attribute_description('omitempty') or { '' }).contains('encoding only')
	assert builtin_attribute_documentation_url('table').contains('/vlib/orm/README.md')
}

fn test_legacy_attribute_hover_requires_a_declaration_and_preserves_ranges() {
	sources := [
		'[heap]\n// legacy declaration\npub struct Item {}\n',
		'[deprecated: "use λ🙂"] [inline]\nfn old() {}\n',
		'struct Item {\n\tname string [json: "λ🙂"; required]\n}\n',
		'struct Item {\n\tnames []string [json: "names"] [required]\n}\n',
		'struct Item {\n\t[required]\n\tname string\n}\n',
	]
	names := ['heap', 'inline', 'required', 'required', 'required']
	for i, source in sources {
		name := names[i]
		for encoding in [PositionEncoding.utf8, .utf16, .utf32] {
			position := syntax_attribute_position(source, name, 2, encoding)
			hover := attribute_hover_at(source, position, encoding) or { panic('Missing legacy attribute in ${source}') }
			assert hover.contents.value.contains('\n[${name}]\n')
			range := hover.range or { panic('Missing range') }
			assert range.start == syntax_attribute_position(source, name, 0, encoding)
			assert range.end == syntax_attribute_position(source, name, name.len, encoding)
		}
	}
}

fn test_legacy_attribute_hover_keeps_array_index_and_generic_expressions_unchanged() {
	for source in [
		'fn main() { required := 1; values := [required]; println(values) }',
		'fn main() { values := [1]; println(values[required]) }',
		'fn main() { values := [1]; println(values [required]) }',
		'const values = [required]\nfn main() {}',
		'const values = [\n\t[required]\n]\nfn main() {}',
		'struct Item {\n\tdata [required]int\n}',
		'struct Item {\n\tdata []int = [required]\n}',
		'struct Item {\n\tdata int = values[required]\n}',
		'fn generic[required](value required) {}',
		'fn main() { call[required]() }',
		'// [required]\nstruct Item {}',
		'/* [required] */\nstruct Item {}',
		'[json: required]\nstruct Item {}',
		'[Route(values: [required])]\nfn handler() {}',
		'[required',
	] {
		position := syntax_attribute_position(source, 'required', 2, .utf16)
		assert attribute_hover_at(source, position, .utf16) == none, source
	}
}
