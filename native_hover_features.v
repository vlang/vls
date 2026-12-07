// Copyright (c) 2026 Alexander Medvednikov. All rights reserved.
// Use of this source code is governed by a GPL license that can be found in the LICENSE file.
module main

import strconv

struct NativeHoverBody {
	declaration_start int
	open              int
	close             int
}

// The source belongs to the declaration already resolved by the normal hover
// path. These helpers neither search other files nor start a compiler process.
fn native_hover_type_body(content string, name string, kind int) ?NativeHoverBody {
	code := source_code_lines(content)
	starts := line_start_offsets(content)
	masked := masked_v_code(content)
	for symbol in parse_document_symbols_from_lines(content.split_into_lines(), code) {
		if symbol.kind != kind || symbol.name.all_before('[') != name { continue }
		start := starts[symbol.range.start.line]
		relative := masked[start..].index('{') or { return none }
		open := start + relative
		// A forward search must not borrow another declaration's body from an
		// incomplete header. Type headers fit before the next source statement.
		for header_line in masked[start..open].split_into_lines()[1..] {
			part := header_line.trim_space()
			if ['fn ', 'pub ', 'struct ', 'interface ', 'enum ', 'const ', 'type '].any(part.starts_with(it)) {
				return none
			}
		}
		close := matching_delimiter(masked, open, `{`, `}`)
		if close < 0 { return none }
		return NativeHoverBody{ declaration_start: start, open: open, close: close }
	}
	return none
}

// Split complete members, retaining multiline method signatures as one item.
// The mask finds delimiters and comment boundaries; source text supplies the
// displayed text so quoted literals and attribute arguments stay intact.
fn native_hover_body_items(body string, commas bool) []string {
	masked := masked_v_code(body)
	mut items := []string{}
	mut start := 0
	mut round := 0
	mut square := 0
	mut curly := 0
	for i, ch in masked {
		match ch {
			`(` { round++ }
			`)` { round-- }
			`[` { square++ }
			`]` { square-- }
			`{` { curly++ }
			`}` { curly-- }
			else {}
		}
		if round == 0 && square == 0 && curly == 0
			&& (ch in [`\n`, `;`] || (commas && ch == `,`)) {
			item := native_hover_source_item(body[start..i], masked[start..i])
			if item != '' { items << item }
			start = i + 1
		}
	}
	if round != 0 || square != 0 || curly != 0 { return []string{} }
	last := native_hover_source_item(body[start..], masked[start..])
	if last != '' { items << last }
	return items
}

fn native_hover_source_item(source string, masked string) string {
	lines := source.split_into_lines()
	masked_lines := masked.split_into_lines()
	mut parts := []string{}
	for i, line in lines {
		code := masked_lines[i]
		if code.trim_space() == '' { continue }
		start := code.len - code.trim_left(' \t\r').len
		end := code.trim_right(' \t\r').len
		parts << line[start..end]
	}
	return parts.join(' ')
}

fn native_hover_interface_lines(content string, name string) ?[]string {
	body := native_hover_type_body(content, name, sym_kind_interface) or { return none }
	return native_hover_body_items(content[body.open + 1..body.close], false)
}

fn native_hover_type_has_attribute(content string, declaration_start int, name string) bool {
	masked := masked_v_code(content)
	mut end := declaration_start
	for end > 0 {
		for end > 0 && masked[end - 1].is_space() { end-- }
		if end == 0 || masked[end - 1] != `]` { return false }
		mut open := end - 1
		mut depth := 1
		for open > 0 && depth > 0 {
			open--
			if masked[open] == `]` { depth++ }
			if masked[open] == `[` { depth-- }
		}
		if depth != 0 { return false }
		modern := open > 0 && masked[open - 1] == `@`
		if !modern && !legacy_attribute_context(masked, open, end - 1) { return false }
		for attribute in native_hover_body_items(masked[open + 1..end - 1], false) {
			if attribute.all_before(':').all_before('(').trim_space() == name { return true }
		}
		end = if modern { open - 1 } else { open }
	}
	return false
}

struct NativeHoverEnumValue {
	name       string
	expression string
	known      bool
	value      i64
}

// Unknown expressions keep their source spelling and stop implicit counting
// until a known explicit initializer resumes it. Flag initializers are bit
// positions in V, including explicit positions; the display shows the mask.
fn native_hover_enum_lines(content string, name string) ?[]string {
	body := native_hover_type_body(content, name, sym_kind_enum) or { return none }
	items := native_hover_body_items(content[body.open + 1..body.close], true)
	flag := native_hover_type_has_attribute(content, body.declaration_start, 'flag')
	mut known_values := map[string]i64{}
	mut values := []NativeHoverEnumValue{}
	mut next := i64(0)
	mut next_known := true
	mut width := 1
	for item in items {
		mut end := 0
		for end < item.len && is_ident_char(item[end]) { end++ }
		member_name := item[..end]
		if !is_plain_identifier(member_name) { return []string{} }
		rest := item[end..].trim_space()
		if rest != '' && !rest.starts_with('=') { return []string{} }
		expression := if rest.starts_with('=') { rest[1..].trim_space() } else { '' }
		mut value := next
		mut known := next_known
		if rest.starts_with('=') {
			if number := native_hover_integer(expression, known_values, name) {
				value = number
				known = true
			} else {
				known = false
			}
		}
		if known {
			known_values[member_name] = value
			if flag && value >= 0 && value < 64 && int(value) + 1 > width { width = int(value) + 1 }
		}
		values << NativeHoverEnumValue{ name: member_name, expression: expression, known: known, value: value }
		next_known = known && value != max_i64
		if next_known { next = value + 1 }
	}
	mut lines := []string{cap: values.len}
	for value in values {
		if value.known && !flag {
			lines << '${value.name} = ${value.value}'
		} else if value.known && flag && value.value >= 0 && value.value < 64 {
			mask := u64(1) << u32(value.value)
			bits := strconv.format_uint(mask, 2)
			padding := if width > bits.len { '0'.repeat(width - bits.len) } else { '' }
			lines << '${value.name} = 0b${padding}${bits} (${mask})'
		} else if value.expression != '' {
			lines << '${value.name} = ${value.expression}'
		} else {
			lines << value.name
		}
	}
	return lines
}

struct NativeHoverIntegerParser {
	tokens    []string
	values    map[string]i64
	enum_name string
mut:
	at int
}

// Only side-effect-free integer syntax is evaluated. Calls, casts, unresolved
// constants and overflow remain source text; no guessed numeric value is shown.
fn native_hover_integer(expression string, values map[string]i64, enum_name string) ?i64 {
	if expression.len == 0 || expression.len > 2048 { return none }
	mut tokens := []string{}
	mut i := 0
	for i < expression.len {
		ch := expression[i]
		if ch.is_space() {
			i++
			continue
		}
		start := i
		if is_ident_char(ch) || ch == `.` {
			i++
			for i < expression.len && (is_ident_char(expression[i]) || expression[i] == `.`) { i++ }
		} else if ch in [`<`, `>`] {
			if i + 1 >= expression.len || expression[i + 1] != ch { return none }
			i += 2
		} else if ch in [`(`, `)`, `+`, `-`, `*`, `/`, `%`, `&`, `|`, `^`, `~`] {
			i++
		} else {
			return none
		}
		tokens << expression[start..i]
	}
	mut parser := NativeHoverIntegerParser{ tokens: tokens, values: values, enum_name: enum_name }
	value := parser.expression(0, 0) or { return none }
	return if parser.at == tokens.len { value } else { none }
}

fn native_hover_operator_precedence(operator string) int {
	// V groups + - | ^ together, and * / % << >> & one level above.
	return match operator {
		'+', '-', '|', '^' { 1 }
		'*', '/', '%', '<<', '>>', '&' { 2 }
		else { 0 }
	}
}

fn (mut parser NativeHoverIntegerParser) expression(minimum int, depth int) ?i64 {
	if depth > 32 || parser.at >= parser.tokens.len { return none }
	token := parser.tokens[parser.at]
	parser.at++
	mut left := i64(0)
	if token == '(' {
		left = parser.expression(0, depth + 1) or { return none }
		if parser.at >= parser.tokens.len || parser.tokens[parser.at] != ')' { return none }
		parser.at++
	} else if token in ['+', '-', '~'] {
		// The minimum signed literal cannot first be parsed as a positive i64.
		if token == '-' && parser.at < parser.tokens.len && parser.tokens[parser.at][0].is_digit() {
			left = strconv.common_parse_int('-' + parser.tokens[parser.at].replace('_', ''), 0, 64, true, true) or { return none }
			parser.at++
		} else {
			value := parser.expression(3, depth + 1) or { return none }
			if token == '-' && value == min_i64 { return none }
			left = match token {
				'-' { -value }
				'~' { ~value }
				else { value }
			}
		}
	} else if token[0].is_digit() {
		left = strconv.common_parse_int(token.replace('_', ''), 0, 64, true, true) or { return none }
	} else {
		mut name := token.trim_string_left('.')
		if name.contains('.') {
			if name.all_before('.') != parser.enum_name { return none }
			name = name.all_after('.')
		}
		left = parser.values[name] or { return none }
	}
	for parser.at < parser.tokens.len {
		operator := parser.tokens[parser.at]
		precedence := native_hover_operator_precedence(operator)
		if precedence == 0 || precedence < minimum { break }
		parser.at++
		right := parser.expression(precedence + 1, depth + 1) or { return none }
		left = native_hover_integer_operation(left, operator, right) or { return none }
	}
	return left
}

fn native_hover_integer_operation(left i64, operator string, right i64) ?i64 {
	match operator {
		'+' {
			if (right > 0 && left > max_i64 - right) || (right < 0 && left < min_i64 - right) {
				return none
			}
			return left + right
		}
		'-' {
			if (right > 0 && left < min_i64 + right) || (right < 0 && left > max_i64 + right) {
				return none
			}
			return left - right
		}
		'*' {
			if left == 0 || right == 0 { return i64(0) }
			if (left > 0 && right > 0 && left > max_i64 / right)
				|| (left > 0 && right < 0 && right < min_i64 / left)
				|| (left < 0 && right > 0 && left < min_i64 / right)
				|| (left < 0 && right < 0 && left < max_i64 / right) {
				return none
			}
			return left * right
		}
		'/', '%' {
			if right == 0 || (left == min_i64 && right == -1) { return none }
			return if operator == '/' { left / right } else { left % right }
		}
		'<<', '>>' {
			if right < 0 || right >= 64 || left < 0 { return none }
			if operator == '>>' { return left >> u32(right) }
			if left > max_i64 >> u32(right) { return none }
			return left << u32(right)
		}
		'|' { return left | right }
		'^' { return left ^ right }
		'&' { return left & right }
		else { return none }
	}
}
