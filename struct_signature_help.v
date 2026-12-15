// Use of this source code is governed by the GPL license in the LICENSE file.
module main

struct StructSignatureEntry {
	start int
	end   int
}

fn struct_signature_entries(masked string, start int, end int) ?[]StructSignatureEntry {
	mut entries := []StructSignatureEntry{}
	mut beginning := start
	mut round := 0
	mut square := 0
	mut curly := 0
	for i in start .. end {
		match masked[i] {
			`(` { round++ }
			`)` { round-- }
			`[` { square++ }
			`]` { square-- }
			`{` { curly++ }
			`}` { curly-- }
			`,`, `\n` {
				if round == 0 && square == 0 && curly == 0 {
					entries << StructSignatureEntry{ start: beginning, end: i }
					beginning = i + 1
				}
			}
			else {}
		}
		if round < 0 || square < 0 || curly < 0 || entries.len > 200 { return none }
	}
	entries << StructSignatureEntry{ start: beginning, end: end }
	return entries
}

// Return field help even while the closing brace is not written yet. An
// unclosed inner call wins over a surrounding literal, so function signature
// help continues to work while a field's expression is being edited.
fn (mut app App) source_struct_literal_signature(uri string, position Position) ?SignatureHelp {
	content := app.index_source_for(uri) or { return none }
	if content.len > 2 * 1024 * 1024 || position.line < 0 || position.char < 0 { return none }
	starts := line_start_offsets(content)
	if position.line >= starts.len { return none }
	cursor := position_to_byte_offset(content, starts, position.line, position.char, app.position_encoding)
	masked := v_source_code_mask(content).bytestr()
	open := previous_unmatched_open_brace(masked, cursor)
	if open < 0 || cursor - open > 64 * 1024 { return none }
	selector_start, type_name := literal_type_selector(masked, open)
	if selector_start < 0 || !is_type_name(normalize_receiver_type(type_name))
		|| word_before_is_keyword(masked, selector_start)
		|| struct_literal_brace_is_match_arm(masked, open) {
		return none
	}
	fn_start := last_fn_keyword_index(masked[..open])
	if fn_start >= 0 && !masked[fn_start..open].contains('{')
		&& !masked[fn_start..open].contains('}') {
		return none
	}
	mut round := 0
	mut square := 0
	for ch in masked[open + 1..cursor] {
		match ch {
			`(` { round++ }
			`)` { round-- }
			`[` { square++ }
			`]` { square-- }
			else {}
		}
	}
	if round != 0 || square != 0 { return none }
	close := matching_delimiter(masked, open, `{`, `}`)
	end := if close >= 0 { close } else { masked.len }
	if cursor > end || end - open > 64 * 1024 { return none }
	entries := struct_signature_entries(masked, open + 1, end) or { return none }
	fields := app.struct_declared_fields(uri, content, type_name)
	if fields.len == 0 || fields.len > 128 { return none }
	field_names := fields.map(it.name)
	mut filled := map[string]bool{}
	mut current_name := ''
	mut current_prefix := ''
	mut positional_before := 0
	mut positional_count := 0
	mut keyed := false
	for entry in entries {
		code := masked[entry.start..entry.end].trim_space()
		current := cursor >= entry.start && cursor <= entry.end
		if code.starts_with('..') { return none }
		if colon := code.index(':') {
			name := code[..colon].trim_space()
			if !is_valid_v_identifier_name(name) || name !in field_names { return none }
			keyed = true
			if current {
				current_name = name
			} else {
				filled[name] = true
			}
		} else if current {
			prefix := masked[entry.start..cursor].trim_space()
			if prefix == '' || is_valid_v_identifier_name(prefix) { current_prefix = prefix }
		} else if content[entry.start..entry.end].trim_space() != '' {
			// Comment-only entries do not consume a positional field.
			raw := content[entry.start..entry.end].trim_space()
			if code == '' && (raw.starts_with('//') || raw.starts_with('/*')) { continue }
			positional_count++
			if entry.end < cursor { positional_before++ }
		}
	}
	if keyed && positional_count > 0 { return none }
	mut remaining := []StructDeclaredField{}
	if keyed {
		for field in fields {
			if field.name !in filled { remaining << field }
		}
	} else {
		if positional_before >= fields.len { return none }
		remaining = fields[positional_before..].clone()
	}
	if remaining.len == 0 { return none }
	mut active := 0
	if current_name != '' {
		for i, field in remaining {
			if field.name == current_name {
				active = i
				break
			}
		}
	} else if current_prefix != '' {
		for i, field in remaining {
			if field.name.starts_with(current_prefix) {
				active = i
				break
			}
		}
	}
	mut parameters := []ParameterInformation{cap: remaining.len}
	for field in remaining {
		parameters << ParameterInformation{ label: '${field.name}: ${field.declared_type}' }
	}
	return SignatureHelp{
		signatures:       [SignatureInformation{
			label:      type_name + '{ ' + parameters.map(it.label).join(', ') + ' }'
			parameters: parameters
		}]
		active_parameter: active
	}
}
