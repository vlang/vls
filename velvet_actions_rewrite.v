// Use of this source code is governed by the GPL license in the LICENSE file.
module main

import strconv

struct VelvetIfBranch {
	value string
	body  string
}

struct VelvetMatchSpan {
	subject string
	open    int
	close   int
}

// Restrict the subject to a name and each case to a scalar literal or enum
// constant. Replacing repeated evaluation of a call/property with one match
// would otherwise change program behavior.
fn velvet_match_case_key(value string) ?string {
	if value == '' || value.contains('$') {
		return none
	}
	parts := value.trim_left('.').split('.')
	if value.starts_with('.') && parts.len == 1 && is_plain_identifier(parts[0]) {
		return 'enum:' + parts[0]
	}
	if parts.len == 2 && is_type_name(parts[0]) && is_plain_identifier(parts[1]) {
		return 'enum:' + parts[1]
	}
	kind, _ := receiver_scalar_literal(value) or { return none }
	if kind == 'int' {
		number := strconv.parse_int(value.replace('_', ''), 0, 64) or { return none }
		return 'int:' + number.str()
	}
	if kind == 'bool' {
		return 'bool:' + value
	}
	if kind in ['string', 'rune'] && !value.contains('\\') && !value.starts_with('r') {
		return kind + ':' + value[1..value.len - 1]
	}
	// Escaped/raw strings and floating conversions need the compiler's exact
	// value normalization. Decline rather than introduce duplicate match cases.
	return none
}

fn velvet_skip_space(text string, start int) int {
	mut cursor := start
	for cursor < text.len && text[cursor] in [` `, `\t`, `\r`, `\n`] {
		cursor++
	}
	return cursor
}

fn (app &App) velvet_if_to_match_action(uri string, content string, rng LSPRange) ?CodeAction {
	masked := masked_v_code(content)
	starts := line_start_offsets(content)
	line := line_text_without_terminator(masked, starts, rng.start.line)
	header := line.trim_space()
	if !header.starts_with('if ') {
		return none
	}
	start := starts[rng.start.line] + line_indent(line).len
	if velvet_brace_depth(masked, start) == 0 {
		return none
	}
	mut cursor := start
	mut subject := ''
	mut seen := map[string]bool{}
	mut branches := []VelvetIfBranch{}
	mut final_end := -1
	for _ in 0 .. 32 {
		if !masked[cursor..].starts_with('if ') {
			return none
		}
		open := masked.index_after('{', cursor + 3) or { return none }
		condition := masked[cursor + 3..open]
		equals := condition.index('==') or { return none }
		left := content[cursor + 3..cursor + 3 + equals].trim_space()
		value := content[cursor + 3 + equals + 2..open].trim_space()
		key := velvet_match_case_key(value) or { return none }
		if !is_plain_identifier(left) || key in seen
			|| (subject != '' && subject != left) {
			return none
		}
		subject = left
		seen[key] = true
		close := matching_delimiter(masked, open, `{`, `}`)
		if close < 0 {
			return none
		}
		branches << VelvetIfBranch{
			value: value
			body:  content[open + 1..close]
		}
		after := velvet_skip_space(masked, close + 1)
		// Do not delete a comment between a branch and its else.
		if content[close + 1..after].trim_space() != ''
			|| !masked[after..].starts_with('else') {
			return none
		}
		next := velvet_skip_space(masked, after + 4)
		if masked[next..].starts_with('if ') {
			cursor = next
			continue
		}
		if next >= masked.len || masked[next] != `{`
			|| content[after + 4..next].trim_space() != '' {
			return none
		}
		else_close := matching_delimiter(masked, next, `{`, `}`)
		if else_close < 0 {
			return none
		}
		branches << VelvetIfBranch{
			value: 'else'
			body:  content[next + 1..else_close]
		}
		final_end = else_close + 1
		break
	}
	if final_end < 0 || branches.len < 2 {
		return none
	}
	indent := line_indent(line)
	nl := line_ending_after_line(content, rng.start.line)
	mut replacement := 'match ' + subject + ' {' + nl
	for branch in branches {
		// Keep each body byte-for-byte, including multiline string whitespace.
		replacement += indent + '\t' + branch.value + ' {' + branch.body + '}' + nl
	}
	replacement += indent + '}'
	return app.velvet_edit_action(uri, content, 'Convert if/else to match',
		code_action_kind_refactor, start, final_end, replacement)
}

fn (app &App) velvet_make_mutable_action(uri string, content string, rng LSPRange) ?CodeAction {
	lines := content.split_into_lines()
	code := source_code_lines(content)
	line := lines[rng.start.line]
	word_start, word_end := find_word_bounds_at_col(line, rng.start.char, app.position_encoding)
	if word_start < 0 || word_end <= word_start {
		return none
	}
	name := substr_by_char_bounds(line, word_start, word_end, app.position_encoding)
	start_byte := encoded_col_to_byte(line, word_start, app.position_encoding)
	end_byte := encoded_col_to_byte(line, word_end, app.position_encoding)
	// `code` has comments stripped, so its line can be shorter than `line`: a
	// word inside `// note` has no code under it at all.
	code_line := code[rng.start.line]
	if !is_valid_v_identifier_name(name) || name in ['_', 'it', 'err']
		|| end_byte > code_line.len || code_line[start_byte..end_byte] != name
		|| (start_byte > 0 && code_line[start_byte - 1] == `.`) {
		return none
	}
	mut decl_line := -1
	current := code[rng.start.line].trim_space()
	if current.starts_with(name) && current[name.len..].trim_left(' \t').starts_with(':=') {
		if containing_function_start(lines, rng.start, app.position_encoding) >= 0 {
			decl_line = rng.start.line
		}
	} else {
		bindings := app.local_scope_bindings(content, rng.start)
		for i := bindings.len - 1; i >= 0; i-- {
			if bindings[i].name == name {
				decl_line = bindings[i].line
				break
			}
		}
	}
	if decl_line < 0 || decl_line >= code.len {
		return none
	}
	declaration := code[decl_line].trim_space()
	if !declaration.starts_with(name)
		|| !declaration[name.len..].trim_left(' \t').starts_with(':=') {
		return none
	}
	starts := line_start_offsets(content)
	at := starts[decl_line] + line_indent(code[decl_line]).len
	return app.velvet_edit_action(uri, content, 'Make ' + name + ' mutable',
		code_action_kind_quickfix, at, at, 'mut ')
}

fn (app &App) velvet_enclosing_match(content string, rng LSPRange) ?VelvetMatchSpan {
	masked := masked_v_code(content)
	starts := line_start_offsets(content)
	code := source_code_lines(content)
	probe := position_to_byte_offset(content, starts, rng.start.line, rng.start.char,
		app.position_encoding)
	mut result := ?VelvetMatchSpan(none)
	for line_idx in 0 .. rng.start.line + 1 {
		line := code[line_idx]
		match_column := line.index('match ') or { continue }
		prefix := line[..match_column].trim_space()
		if prefix != '' && prefix != 'return' && !prefix.ends_with(':=') {
			continue
		}
		start := starts[line_idx] + match_column
		open := impl_brace_offset(masked, starts, line_idx, `{`)
		if open <= start {
			continue
		}
		close := matching_delimiter(masked, open, `{`, `}`)
		if close < probe || close < 0 {
			continue
		}
		subject := content[start + 6..open].trim_space()
		if !is_plain_identifier(subject) {
			continue
		}
		result = VelvetMatchSpan{
			subject: subject
			open:    open
			close:   close
		}
	}
	return result
}

// Every parsed arm must be an enum label (or a comma-separated list of them).
// An else or a form we cannot understand suppresses the repair.
fn velvet_present_match_arms(masked string, span VelvetMatchSpan, enum_name string, members []string) ?[]string {
	mut cursor := span.open + 1
	mut present := []string{}
	for {
		cursor = velvet_skip_space(masked, cursor)
		if cursor >= span.close {
			break
		}
		open := masked.index_after('{', cursor) or { return none }
		if open >= span.close {
			return none
		}
		for raw_label in masked[cursor..open].trim_space().split(',') {
			label := raw_label.trim_space()
			name := if label.starts_with('.') {
				label[1..]
			} else if label.starts_with(enum_name + '.') {
				label[enum_name.len + 1..]
			} else {
				return none
			}
			if name !in members || name in present {
				return none
			}
			present << name
		}
		close := matching_delimiter(masked, open, `{`, `}`)
		if close < 0 || close >= span.close {
			return none
		}
		cursor = close + 1
	}
	return present
}

fn velvet_enum_members(texts []string, name string) ?[]string {
	mut matches := 0
	mut members := []string{}
	for text in texts {
		code := source_code_lines(text)
		conditions := conditional_lines_from_masked(code)
		for symbol in parse_document_symbols(text) {
			if symbol.kind != sym_kind_enum || symbol.name != name {
				continue
			}
			matches++
			if conditions[symbol.range.start.line] != .none {
				return none
			}
			for child in symbol.children {
				if child.kind != sym_kind_enum_member || !is_plain_identifier(child.name)
					|| child.name in members || conditions[child.range.start.line] != .none {
					return none
				}
				members << child.name
			}
		}
	}
	if matches != 1 || members.len == 0 {
		return none
	}
	return members
}

fn (mut app App) velvet_missing_match_arms_action(uri string, content string, rng LSPRange) ?CodeAction {
	span := app.velvet_enclosing_match(content, rng) or { return none }
	typ := app.infer_receiver_type_at_position(uri, content, span.subject, rng.start)
	if !is_type_name(typ) || typ.contains('.') {
		return none
	}
	texts := app.velvet_module_sources(uri, content)
	members := velvet_enum_members(texts, typ) or { return none }
	masked := masked_v_code(content)
	present := velvet_present_match_arms(masked, span, typ, members) or { return none }
	missing := members.filter(it !in present)
	if missing.len == 0 {
		return none
	}
	starts := line_start_offsets(content)
	header_line := byte_to_line_number(starts, span.open)
	line := line_text_without_terminator(content, starts, header_line)
	indent := line_indent(line)
	nl := line_ending_after_line(content, header_line)
	mut text := nl
	for name in missing {
		text += indent + '\t.' + name + ' {' + nl +
			indent + "\t\tpanic('TODO: handle " + typ + '.' + name + "')" + nl +
			indent + '\t}' + nl
	}
	text += indent
	return app.velvet_edit_action(uri, content, 'Add missing match arms',
		code_action_kind_quickfix, span.close, span.close, text)
}
