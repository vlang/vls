module main

import os

struct SourceCallTarget {
	position         Position
	active_parameter int
}

// source_call_target finds the function identifier for the call containing the cursor.
// It is used only when the compiler's signature-help query has no payload, so the
// backward scan is bounded to the preceding 32 source lines.
fn source_call_target(content string, cursor Position, enc PositionEncoding) ?SourceCallTarget {
	starts := line_start_offsets(content)
	if cursor.line < 0 || cursor.line >= starts.len || cursor.char < 0 {
		return none
	}
	cursor_byte := position_to_byte_offset(content, starts, cursor.line, cursor.char, enc)
	mask := v_source_code_mask(content)
	first_line := if cursor.line > 32 { cursor.line - 32 } else { 0 }
	scan_start := starts[first_line]
	mut depth := 0
	mut open_paren := -1
	mut i := cursor_byte - 1
	for i >= scan_start {
		if mask[i] == `)` {
			depth++
		} else if mask[i] == `(` {
			if depth == 0 {
				open_paren = i
				break
			}
			depth--
		}
		i--
	}
	if open_paren < 0 {
		return none
	}
	mut name_end := open_paren
	for name_end > scan_start && content[name_end - 1].is_space() {
		name_end--
	}
	if name_end > scan_start && mask[name_end - 1] == `]` {
		mut generic_depth := 0
		mut generic_start := -1
		mut generic_pos := name_end - 1
		for generic_pos >= scan_start {
			if mask[generic_pos] == `]` {
				generic_depth++
			} else if mask[generic_pos] == `[` {
				generic_depth--
				if generic_depth == 0 {
					generic_start = generic_pos
					break
				}
			}
			generic_pos--
		}
		if generic_start < 0 {
			return none
		}
		name_end = generic_start
		for name_end > scan_start && content[name_end - 1].is_space() {
			name_end--
		}
	}
	mut name_start := name_end
	for name_start > scan_start && is_ident_char(content[name_start - 1]) {
		name_start--
	}
	if name_start == name_end {
		return none
	}
	mut active_parameter := 0
	depth = 0
	for j in open_paren + 1 .. cursor_byte {
		if mask[j] in [`(`, `[`, `{`] {
			depth++
		} else if mask[j] in [`)`, `]`, `}`] && depth > 0 {
			depth--
		} else if mask[j] == `,` && depth == 0 {
			active_parameter++
		}
	}
	mut target_line := cursor.line
	for target_line > first_line && starts[target_line] > name_start {
		target_line--
	}
	target_line_text := line_text_without_terminator(content, starts, target_line)
	name_start_in_line := name_start - starts[target_line]
	probe_byte := if name_end - name_start > 2 {
		name_start_in_line + 2
	} else {
		name_start_in_line
	}
	return SourceCallTarget{
		position:         Position{
			line: target_line
			char: byte_to_encoded_col(target_line_text, probe_byte, enc)
		}
		active_parameter: active_parameter
	}
}

// source_declaration_at returns a compact declaration header for a compiler
// definition location. A small line cap prevents malformed source from causing
// an unbounded scan.
fn (app &App) source_declaration_at(location Location) string {
	content := app.index_source_for(location.uri) or { return '' }
	return source_declaration_at_line(content, content.split_into_lines(), location.range.start.line)
}

fn source_declaration_at_line(content string, lines []string, start_line int) string {
	if start_line < 0 || start_line >= lines.len {
		return ''
	}
	first_part := lines[start_line].trim_space()
	if first_part == '' {
		return ''
	}
	first_mask := v_source_code_mask(first_part)
	if !source_declaration_opens_body(first_mask) {
		// A declaration without a body goes on over the lines that start with
		// `|`: the variants of a sum type, as vfmt writes a long one, or the
		// operands of an `|` written over several lines.
		mut parts := [first_part]
		for line in lines[start_line + 1..] {
			part := line.trim_space()
			if !part.starts_with('|') {
				break
			}
			parts << part
		}
		return parts.join('\n')
	}
	// Single-line headers already have a lexical mask. A brace inside
	// a string, comment, parameter or generic argument is not a body.
	mut nesting := 0
	for i, c in first_mask {
		if c == `{` && nesting == 0 {
			return first_part[..i].trim_space()
		}
		if c in [`(`, `[`] {
			nesting++
		} else if c in [`)`, `]`] && nesting > 0 {
			nesting--
		}
	}
	starts := line_start_offsets(content)
	masked_source := v_source_code_mask(content)
	end_line := if start_line + 16 < lines.len { start_line + 16 } else { lines.len }
	start_byte := starts[start_line]
	end_byte := if end_line < starts.len { starts[end_line] } else { content.len }
	mut header_end := end_byte
	// A function without a body, as builtin declares the methods of arrays,
	// ends with the line that closes its parameters.
	mut depth := 0
	for pos in start_byte .. end_byte {
		c := masked_source[pos]
		if c == `{` && depth == 0 {
			header_end = pos
			break
		}
		if c in [`(`, `[`] {
			depth++
		} else if c in [`)`, `]`] && depth > 0 {
			depth--
		} else if c == `\n` && depth == 0 {
			header_end = pos
			break
		}
	}
	mut parts := []string{}
	for raw_part in content[start_byte..header_end].split_into_lines() {
		part := raw_part.trim_space()
		if part != '' {
			parts << part
		}
	}
	return parts.join('\n').trim_space()
}

fn source_declaration_opens_body(mask []u8) bool {
	mut pos := 0
	for pos < mask.len {
		for pos < mask.len && mask[pos].is_space() {
			pos++
		}
		if pos + 1 < mask.len && mask[pos] == `@` && mask[pos + 1] == `[` {
			mut depth := 1
			pos += 2
			for pos < mask.len && depth > 0 {
				if mask[pos] == `[` {
					depth++
				} else if mask[pos] == `]` {
					depth--
				}
				pos++
			}
			continue
		}
		if pos >= mask.len || !is_ident_start(mask[pos]) {
			return false
		}
		start := pos
		for pos < mask.len && is_ident_char(mask[pos]) {
			pos++
		}
		keyword := mask[start..pos].bytestr()
		if keyword in ['pub', 'unsafe'] {
			continue
		}
		return keyword in ['fn', 'struct', 'enum', 'interface', 'union']
	}
	return false
}

fn declaration_signature_label(declaration string, name string) string {
	if name == '' {
		return ''
	}
	mask := v_source_code_mask(declaration)
	mut search_start := 0
	for search_start + name.len <= declaration.len {
		relative_start := declaration[search_start..].index(name) or { return '' }
		start := search_start + relative_start
		name_end := start + name.len
		if (start == 0 || !is_ident_char(mask[start - 1]))
			&& (name_end == declaration.len || !is_ident_char(mask[name_end])) {
			mut open_paren := name_end
			for open_paren < declaration.len && mask[open_paren].is_space() {
				open_paren++
			}
			if open_paren < declaration.len && mask[open_paren] == `[` {
				mut generic_depth := 0
				for open_paren < declaration.len {
					if mask[open_paren] == `[` {
						generic_depth++
					} else if mask[open_paren] == `]` {
						generic_depth--
						if generic_depth == 0 {
							open_paren++
							break
						}
					}
					open_paren++
				}
				for open_paren < declaration.len && mask[open_paren].is_space() {
					open_paren++
				}
			}
			if open_paren < declaration.len && mask[open_paren] == `(` {
				mut paren_depth := 0
				mut close_paren := -1
				for i in open_paren .. declaration.len {
					if mask[i] == `(` {
						paren_depth++
					} else if mask[i] == `)` {
						paren_depth--
						if paren_depth == 0 {
							close_paren = i
							break
						}
					}
				}
				if close_paren < 0 {
					return ''
				}
				mut end := declaration.len
				for i in close_paren + 1 .. declaration.len {
					if mask[i] == `{` {
						end = i
						break
					}
				}
				return declaration[start..end].trim_space()
			}
		}
		search_start = name_end
	}
	return ''
}

fn signature_parameters(label string) []ParameterInformation {
	mask := v_source_code_mask(label)
	open_paren := mask.bytestr().index('(') or { return [] }
	mut close_paren := -1
	mut paren_depth := 0
	for i in open_paren .. label.len {
		if mask[i] == `(` {
			paren_depth++
		} else if mask[i] == `)` {
			paren_depth--
			if paren_depth == 0 {
				close_paren = i
				break
			}
		}
	}
	if close_paren <= open_paren + 1 {
		return []
	}
	mut parameters := []ParameterInformation{}
	mut parameter_start := open_paren + 1
	mut depth := 0
	for i in open_paren + 1 .. close_paren {
		if mask[i] in [`(`, `[`, `{`] {
			depth++
		} else if mask[i] in [`)`, `]`, `}`] && depth > 0 {
			depth--
		} else if mask[i] == `,` && depth == 0 {
			parameter := label[parameter_start..i].trim_space()
			if parameter != '' {
				parameters << ParameterInformation{
					label: parameter
				}
			}
			parameter_start = i + 1
		}
	}
	if parameter_start < close_paren {
		parameter := label[parameter_start..close_paren].trim_space()
		if parameter != '' {
			parameters << ParameterInformation{
				label: parameter
			}
		}
	}
	return parameters
}

fn signature_active_parameter(parameters []ParameterInformation, requested int) int {
	if parameters.len > 0 && requested >= parameters.len {
		last_parameter := parameters[parameters.len - 1]
		last_mask := v_source_code_mask(last_parameter.label).bytestr()
		if last_mask.contains('...') {
			return parameters.len - 1
		}
	}
	return requested
}

// hover_with_written_declaration puts the declaration the source writes in place
// of the one the compiler re-prints, and keeps the documentation the compiler
// found. The compiler renders a declaration from its own types, so a function
// type arrives without the names of its parameters. The declaration is the one
// at `declared_at`, where the compiler says the name is declared, or where the
// index finds it.
fn (mut app App) hover_with_written_declaration(uri string, position Position, result ResponseResult, declared_at ?Location) ResponseResult {
	if result !is Hover {
		return result
	}
	hover := result as Hover
	value := hover.contents.value
	open_fence := value.index('```v\n') or { return result }
	body_start := open_fence + 5
	close_offset := value[body_start..].index('```') or { return result }
	printed := value[body_start..body_start + close_offset].trim_space()
	word := app.get_word_at_position(uri, position.line, position.char)
	if word == '' || !printed.contains(word) {
		return result
	}
	location := declared_at or { app.resolve_indexed_definition(uri, position) or { return result } }
	// A local or a parameter is declared by a statement or by a signature,
	// which say less of it than the compiler does.
	if app.declares_local_at(location) {
		return result
	}
	declaration := app.source_declaration_at(location)
	if declaration == '' || !declaration.contains(word) {
		return result
	}
	return Hover{
		contents: MarkupContent{
			kind:  hover.contents.kind
			value: value[..body_start] + declaration + '\n' + value[body_start + close_offset..]
		}
	}
}

// hover_result answers a hover from the compiler: where the name under the
// cursor is declared, and what the compiler says of it. A function, a method or
// a method of an interface shows its declaration as the source writes it, with
// the documentation written above it, the same where it is declared and where
// it is used; anything else what the compiler says of it, with the
// documentation of its own declaration. `line_info` asks the hover.
fn (mut app App) hover_result(uri string, position Position, line_info string) ResponseResult {
	// Real hovers reach v3_hover / run_v_line_info_once directly, bypassing
	// run_v_line_info. Record the probe here too, or a session that only ever
	// hovers keeps every later miss on the request loop.
	defer {
		app.line_info_probe_done = true
	}
	real_path := uri_to_path(uri)
	// No flush here: every read below answers from the buffer or the index,
	// never from the overlay a pending slow check would publish. v3_hover
	// asks with the buffer's own content, the indexed lookups read the index
	// as it stands, and the one-shot line-info writes the buffer to its own
	// overlay. Flushing would only start a full compile concurrently with the
	// one these reads may already run, and the debounced slow check still
	// publishes on its own afterwards. (run_v_line_info keeps its flush: the
	// definition family can read what only a checked program says.)
	mut located := false
	if answer := app.v3_hover(uri, real_path, line_info) {
		if location := answer.declared_at {
			located = true
			if hover := app.function_declaration_hover(uri, location) {
				return hover
			}
			// A local or a parameter V3 knows no type of: nothing else can tell
			// what it holds, and what declares it is a statement.
			if answer.hover !is Hover && app.declares_local_at(location) {
				return ResponseResult('null')
			}
		}
		if answer.hover is Hover {
			return app.hover_with_written_declaration(uri, position, answer.hover, answer.declared_at)
		}
	}
	// If the query did not resolve a function, try the source index before
	// making a one-shot compiler request.
	if !located {
		if location := app.resolve_indexed_definition(uri, position) {
			if hover := app.function_declaration_hover(uri, location) {
				return hover
			}
		}
	}
	result := app.run_v_line_info_once(.hover, uri, line_info, compilation_work_dir(normalize_overlay_path(real_path)))
	return app.hover_with_written_declaration(uri, position, result, none)
}

// function_declaration_hover shows the function, the method or the method of an
// interface declared at `location` as its declaration writes it, with the
// documentation written above it: what a hover shows for its declaration and
// for each of its uses. `uri` is the document the hover is asked in, so a
// declaration from another file of the project links to it. None when something
// else is declared there.
fn (mut app App) function_declaration_hover(uri string, location Location) ?Hover {
	content := app.index_source_for(location.uri) or { return none }
	lines := content.split_into_lines()
	line := location.range.start.line
	if line < 0 || line >= lines.len {
		return none
	}
	start := encoded_col_to_byte(lines[line], location.range.start.char, app.position_encoding)
	if !declares_function_at(lines, line, start) {
		return none
	}
	declaration := source_declaration_at_line(content, lines, line)
	if declaration == '' {
		return none
	}
	doc := extract_doc_comment(lines, line)
	link := app.declaration_file_link(uri, location)
	mut value := '```v\n${declaration}\n```'
	if doc != '' {
		value += '\n\n${doc}'
	}
	if link != '' {
		value += '\n\n${link}'
	}
	return Hover{
		contents: MarkupContent{
			kind:  'markdown'
			value: value
		}
	}
}

// declares_function_at reports whether the name at byte `start` of line `line`
// is the one that a function, a method or a method of an interface declares:
// the name after `fn`, after the receiver or after the type of a static
// method, followed by the parameters.
fn declares_function_at(lines []string, line int, start int) bool {
	text := lines[line]
	if start < 0 || start >= text.len || !is_ident_start(text[start]) {
		return false
	}
	mut end := start
	for end < text.len && is_ident_char(text[end]) {
		end++
	}
	mut after := text[end..].trim_left(' \t')
	if after.starts_with('[') {
		close := matching_delimiter(after, 0, `[`, `]`)
		if close < 0 {
			return false
		}
		after = after[close + 1..].trim_left(' \t')
	}
	if !after.starts_with('(') {
		return false
	}
	mut head := text[..start].trim_space()
	if head.starts_with('pub ') {
		head = head[4..].trim_space()
	}
	if head == '' {
		// A method of an interface is declared by its name alone.
		return source_occurrence_is_interface_method_signature(lines, line, start, end)
	}
	return head == 'fn' || head.starts_with('fn ') || head.starts_with('fn(')
}

// declaration_doc is the documentation written above the declaration at
// `location`. A local or a parameter has none: V documents neither, and a
// comment of the body above one is not about it.
fn (mut app App) declaration_doc(location Location) string {
	if app.declares_local_at(location) {
		return ''
	}
	content := app.index_source_for(location.uri) or { return '' }
	lines := content.split_into_lines()
	line := location.range.start.line
	if line < 0 || line >= lines.len {
		return ''
	}
	return extract_doc_comment(lines, line)
}

// declares_local_at reports whether `location` is where a local or a parameter
// is declared: in a function, in its parameters or in its body, and not the
// name the function declares. The nearest line from it up that starts a
// declaration at the top level of the file starts a function.
fn (mut app App) declares_local_at(location Location) bool {
	content := app.index_source_for(location.uri) or { return false }
	return location_declares_local(content.split_into_lines(), location.range.start,
		app.position_encoding)
}

fn location_declares_local(lines []string, position Position, enc PositionEncoding) bool {
	line := position.line
	if line < 0 || line >= lines.len {
		return false
	}
	start := encoded_col_to_byte(lines[line], position.char, enc)
	if declares_function_at(lines, line, start) {
		return false
	}
	for i := line; i >= 0; i-- {
		text := lines[i]
		// An attribute belongs to the declaration below it.
		if text.starts_with('@[') || !top_level_starts.any(text.starts_with(it)) {
			continue
		}
		return text.starts_with('fn ') || text.starts_with('pub fn ')
	}
	return false
}

fn (mut app App) source_hover_fallback(uri string, position Position) ?Hover {
	location := app.resolve_indexed_definition(uri, position) or {
		app.resolve_symbol_anchor(uri, position.line, position.char) or { return none }
	}
	return app.hover_for_indexed_location(location)
}

// source_hover_fallback_indexed is the index-only half of
// source_hover_fallback for the preflight phase: it never spawns the
// compiler. When the index cannot resolve the name, the caller defers to the
// async worker instead of blocking the request loop and repeating the lookup
// there.
fn (mut app App) source_hover_fallback_indexed(uri string, position Position) ?Hover {
	location := app.resolve_indexed_definition(uri, position) or { return none }
	return app.hover_for_indexed_location(location)
}

// hover_for_indexed_location renders the hover for a location the index
// resolved, shared by the compiler-touching and index-only fallbacks so the
// two cannot drift apart.
fn (mut app App) hover_for_indexed_location(location Location) ?Hover {
	// What declares a local or a parameter is a statement or a signature, not
	// what it is.
	content := app.index_source_for(location.uri) or { return none }
	lines := content.split_into_lines()
	position := location.range.start
	if location_declares_local(lines, position, app.position_encoding) {
		return none
	}
	declaration := source_declaration_at_line(content, lines, position.line)
	if declaration == '' {
		return none
	}
	mut value := app.declaration_hover_value(location.uri, content, declaration)
	doc := extract_doc_comment(lines, position.line)
	if doc != '' && !value.contains(doc) {
		value += '\n\n' + doc
	}
	return Hover{
		contents: MarkupContent{
			kind:  'markdown'
			value: value
		}
	}
}

// hover_member_cap bounds how many members a hover lists of one type, so a
// struct with a hundred fields does not fill the screen.
const hover_member_cap = 20

// declaration_hover_value is the markdown a hover on a declaration shows: the
// declaration as the source writes it, and — inside the same fence — the members
// the index knows of a struct, interface, or enum, so hovering the type shows its shape.
fn (mut app App) declaration_hover_value(uri string, content string, declaration string) string {
	mut body := declaration
	name := declaration_type_name(declaration)
	if name != '' {
		members := app.hover_type_member_lines(uri, content, name)
		if members.len > 0 {
			// The declaration the source writes is cut at the `{`, so the shape
			// opens it again before listing what is inside.
			body += ' {\n\t' + members.join('\n\t') + '\n}'
		}
	}
	return '```v\n${body}\n```'
}

// declaration_type_name returns the name of a struct, interface, or enum
// declaration header declares, without the type parameters a generic one writes
// after it (`Pair[T]` gives `Pair`), or '' for any other declaration.
fn declaration_type_name(declaration string) string {
	mut text := declaration.trim_space()
	if text.starts_with('pub ') {
		text = text[4..].trim_space()
	}
	keyword := if text.starts_with('struct ') {
		'struct '
	} else if text.starts_with('enum ') {
		'enum '
	} else if text.starts_with('interface ') {
		'interface '
	} else {
		return ''
	}
	rest := text[keyword.len..].trim_space()
	mut end := 0
	for end < rest.len && (is_ident_char(rest[end]) || rest[end] == `.`) {
		end++
	}
	name := rest[..end]
	if name == '' {
		return ''
	}
	return name.all_after_last('.')
}

// hover_type_member_lines lists what the index knows of the type `typ` for a
// hover: the fields of a struct as `name Type`, as the source writes the type,
// the declared methods/fields of an interface, or known enum numeric values.
// Members stay in declaration order and are capped at hover_member_cap with
// a tail that says how many were left out.
// Empty when the index names no members of it, which is what makes a hover fall
// back to the declaration alone.
fn (mut app App) hover_type_member_lines(uri string, content string, typ string) []string {
	mut listed := []string{}
	if interface_lines := native_hover_interface_lines(content, typ) {
		listed << interface_lines
	} else if enum_lines := native_hover_enum_lines(content, typ) {
		listed << enum_lines
	} else {
		members := app.type_members(uri, content, typ)
		if members.field_declared_types.len > 0 {
			for name, declared in members.field_declared_types {
				listed << '${name} ${declared}'
			}
		} else if variants := app.indexed_enum_members(uri, content, typ) {
			for variant in variants {
				listed << variant.label
			}
		}
	}
	if listed.len == 0 {
		return []string{}
	}
	mut lines := []string{cap: hover_member_cap + 1}
	for line in listed {
		if lines.len == hover_member_cap {
			break
		}
		lines << line
	}
	if listed.len > hover_member_cap {
		lines << '// ... ${listed.len - hover_member_cap} more'
	}
	return lines
}

// declaration_file_link is the markdown link to the file a hover's declaration
// lives in, relative to the project root, the way rust-analyzer links a
// declaration in another file. '' when it is the file the hover is asked in, or
// when the two share no project root.
fn (mut app App) declaration_file_link(uri string, location Location) string {
	if uri == '' || location.uri == '' || location.uri == uri {
		return ''
	}
	root := find_project_root(os.dir(uri_to_path(uri)))
	if root == '' {
		return ''
	}
	relative := path_relative_to(uri_to_path(location.uri).replace('\\', '/'), root.replace('\\',
		'/')) or { return '' }
	if relative == '' {
		return ''
	}
	return '[${relative}](${relative})'
}

// hovered_variable_name returns the identifier at `position` when it references a
// variable: an occurrence the index reads as code (the text inside a string or a
// comment is not, while a `${}` interpolation is), not a member after a dot, and
// not a label (`name:`, or the argument of `break`, `continue` or `goto`).
fn (mut app App) hovered_variable_name(uri string, line string, position Position) ?string {
	name := app.get_word_at_position(uri, position.line, position.char)
	if name == '' {
		return none
	}
	_, has_member_access, _ := member_qualifier_at_cursor(line, position.char, app.position_encoding)
	if has_member_access {
		return none
	}
	byte_col := encoded_col_to_byte(line, position.char, app.position_encoding)
	mut end := byte_col
	for end < line.len && is_ident_char(line[end]) {
		end++
	}
	if line[end..].trim_left(' \t').starts_with(':') && !line[end..].trim_left(' \t').starts_with(':=') {
		return none
	}
	// A label use ends the statement, but a trailing comment must not hide it.
	statement := without_trailing_comment(line).trim_space()
	for keyword in ['break ', 'continue ', 'goto '] {
		if statement.starts_with(keyword) && statement[keyword.len..].trim_space() == name {
			return none
		}
	}
	occurrences := app.occurrences_for(uri)[name] or { return none }
	if !occurrences.any(it.line == position.line && it.start_char <= position.char
		&& position.char <= it.end_char) {
		return none
	}
	return name
}

fn (mut app App) written_binding_type(uri string, content string, lines []string, binding LocalBinding, position Position) string {
	if binding.typ != '' {
		return binding.typ
	}
	header_start := containing_function_start(lines, position, app.position_encoding)
	if header_start >= 0 && binding.line >= header_start {
		mut header_end := header_start
		for header_end < lines.len && !lines[header_end].contains('{') {
			header_end++
		}
		if binding.line <= header_end && header_end < lines.len {
			// A parameter: the header writes its type down.
			header := lines[header_start..header_end + 1].join('\n').all_before('{')
			return type_after_identifier(header, binding.name)
		}
	}
	if binding.line < 0 || binding.line >= lines.len {
		return ''
	}
	declaration := receiver_declaration_on_line(lines[binding.line], binding.name, [
		binding.column,
	]) or { return '' }
	if declaration.binding_count != 1 || declaration.assignment_end > lines[binding.line].len {
		return ''
	}
	rhs := declaration_expression(lines, binding.line, lines[binding.line][declaration.assignment_end..])
	return app.written_declaration_type(uri, content, rhs, position)
}

// written_declaration_type returns the type that the right-hand side of a
// declaration names in the source (`&Point{}` gives `&Point`, `[3]int{}`,
// `map[string]int{}`, `i64(5)`, and `5` gives `int`), or '' when naming it would
// take inference, which drops `&`, `?` and `!`.
// max_declaration_expression_lines bounds how far a declaration's value is
// followed, so an unclosed bracket cannot walk the rest of the file.
const max_declaration_expression_lines = 40

// declaration_expression returns the whole value of a declaration, joining the
// lines it spans when it is written over several of them (a struct, array or
// map literal, or a call). Every line loses its comment first, so a `//` in the
// middle does not swallow the rest.
fn declaration_expression(lines []string, start int, rhs string) string {
	text, _ := declaration_expression_span(lines, start, rhs)
	return text
}

// declaration_expression_span is declaration_expression with the line on which the
// value ends.
fn declaration_expression_span(lines []string, start int, rhs string) (string, int) {
	first := without_trailing_comment(rhs)
	mut parts := [first]
	mut depth := bracket_depth(first)
	mut line := start + 1
	for depth > 0 && line < lines.len && line - start <= max_declaration_expression_lines {
		part := without_trailing_comment(lines[line])
		depth += bracket_depth(part)
		parts << part
		line++
	}
	return parts.join(' '), line - 1
}

// bracket_depth reports how many brackets `text` leaves open, ignoring the ones
// written inside a string literal.
fn bracket_depth(text string) int {
	mut depth := 0
	mut i := 0
	for i < text.len {
		c := text[i]
		if c == `'` {
			// A lifetime annotation is type syntax, not a string opener:
			// skipping `'a` as a string would drop the brackets after it.
			_, life_end := lifetime_at(text, i, previous_nonspace_byte(text, i))
			if life_end > i {
				i = life_end
				continue
			}
		}
		if c in [`'`, `"`, `\``] {
			end := string_literal_end(text[i..]) or { return depth }
			i += end
			continue
		}
		if c in [`{`, `[`, `(`] {
			depth++
		} else if c in [`}`, `]`, `)`] {
			depth--
		}
		i++
	}
	return depth
}

fn (mut app App) written_declaration_type(uri string, content string, raw_rhs string, position Position) string {
	mut expr := without_trailing_comment(raw_rhs).trim_space()
	if literal := function_literal_type(expr) {
		return literal
	}
	mut prefix := ''
	if expr.starts_with('&') {
		prefix = '&'
		expr = expr[1..].trim_space()
	}
	if literal := receiver_literal_type(expr) {
		return literal
	}
	if channel := channel_literal_type(expr) {
		return channel
	}
	if !expression_names_its_type(expr) {
		return ''
	}
	typ, rest := app.operand_type(uri, content, expr, position)
	if typ == '' || rest.trim_space() != '' {
		return ''
	}
	return '${prefix}${typ}'
}

// expression_names_its_type reports whether an expression spells its own type out:
// a typed container (`[]int{}`, `[3]int{}`, `map[string]int{}`), a struct literal,
// a cast, or an enum value. A call or another variable does not, since reading
// those takes inference.
fn expression_names_its_type(expr string) bool {
	if expr.starts_with('[') || expr.starts_with('map[') {
		return true
	}
	mut end := 0
	for end < expr.len && (is_ident_char(expr[end]) || expr[end] == `.`) {
		end++
	}
	head := expr[..end]
	rest := expr[end..].trim_space()
	if rest.starts_with('{') || rest.starts_with('(') {
		return is_type_name(head) || head in builtin_receiver_types
	}
	return head.contains('.') && is_type_name(head.all_before_last('.'))
}

// parameter_declaration_type reads the type of the parameter the cursor sits on,
// from the signature that declares it. It covers a named function as well as a
// closure written inline, which may share the name with a variable outside.
fn (app &App) parameter_declaration_type(lines []string, position Position, name string) string {
	if position.line < 0 || position.line >= lines.len {
		return ''
	}
	line := lines[position.line]
	byte_col := encoded_col_to_byte(line, position.char, app.position_encoding)
	mut header := ''
	// A closure is written inline, so its `fn (` starts on this same line.
	inline_start := last_fn_keyword_before(line, byte_col)
	if inline_start >= 0 {
		header = line[inline_start..]
	} else {
		header_start := containing_function_start(lines, position, app.position_encoding)
		if header_start < 0 || position.line < header_start {
			return ''
		}
		mut header_end := header_start
		for header_end < lines.len && !lines[header_end].contains('{') {
			header_end++
		}
		if position.line > header_end || header_end >= lines.len {
			return ''
		}
		header = lines[header_start..header_end + 1].join('\n')
	}
	parameters := parameter_list_of(header) or { return '' }
	if !cursor_is_inside_parameters(line, byte_col, header, inline_start) {
		return ''
	}
	return type_after_identifier(parameters, name)
}

// last_fn_keyword_before returns where the `fn` of a closure written on this
// line starts, or -1 when the cursor is not on such a line.
fn last_fn_keyword_before(line string, byte_col int) int {
	mut found := -1
	mut i := 0
	for i + 1 < line.len {
		if line[i] == `f` && line[i + 1] == `n` && (i == 0 || !is_ident_char(line[i - 1])) {
			after := i + 2
			if after < line.len && !is_ident_char(line[after]) && i <= byte_col {
				found = i
			}
		}
		i++
	}
	return found
}

// parameter_list_of returns the text between the parentheses of a signature.
fn parameter_list_of(header string) ?string {
	open := header.index('(') or { return none }
	close := matching_delimiter(header, open, `(`, `)`)
	if close < 0 {
		return none
	}
	return header[open + 1..close]
}

// cursor_is_inside_parameters reports whether the cursor sits between the
// parentheses of the signature, so a hover in the body is left alone.
fn cursor_is_inside_parameters(line string, byte_col int, header string, inline_start int) bool {
	if inline_start < 0 {
		// A signature spanning lines: the parameters are everything before `{`.
		brace := line.index('{') or { line.len }
		return byte_col < brace
	}
	open := header.index('(') or { return false }
	close := matching_delimiter(header, open, `(`, `)`)
	if close < 0 {
		return false
	}
	return byte_col > inline_start + open && byte_col < inline_start + close
}

// hover_at answers a hover from what VLS knows by itself: a local binding, a
// field of a chain, or the declaration the index resolves for the symbol. The
// compiler is asked only when none of these can answer.
fn (mut app App) hover_at(uri string, position Position) ?Hover {
	if binding := app.local_binding_hover(uri, position) {
		return binding
	}
	if member := app.member_selector_hover(uri, position) {
		return member
	}
	return app.source_hover_fallback(uri, position)
}

// member_selector_hover answers for the field the cursor sits on inside a chain
// such as `a.b.c`. The compiler answers those by describing the receiver of the
// selector, so `c` comes back as `b`.
fn (mut app App) member_selector_hover(uri string, position Position) ?Hover {
	content := app.index_source_for(uri) or { return none }
	lines := content.split_into_lines()
	if position.line < 0 || position.line >= lines.len {
		return none
	}
	line := lines[position.line]
	name := app.get_word_at_position(uri, position.line, position.char)
	if name == '' {
		return none
	}
	receiver := member_expression_at_cursor(line, position.char, app.position_encoding)
	if receiver == '' {
		return none
	}
	if is_type_name(receiver) {
		if static_member := app.language_static_hover(uri, content, receiver, name) {
			return static_member
		}
	}
	// A variant of an enum, `Color.red`, which the compiler says nothing of and
	// the index has the declaration of: what it carries after `=`.
	if variant := app.enum_variant_hover(uri, content, receiver, name) {
		return variant
	}
	// A constant of a module, `shapes.max_size`, whose value its declaration
	// states: the index has the module's files, and the compiler answers
	// nothing for a qualified name it did not resolve to an import.
	if module_const := app.module_const_hover(uri, content, receiver, name) {
		return module_const
	}
	typ := app.expression_type(uri, content, receiver, position)
	if typ == '' {
		return none
	}
	// Only fields: a method reads better as the signature the compiler prints.
	// The declared type, not the one member lookup uses: that one has lost its
	// `&`, `?` and `!`.
	members := app.type_members(uri, content, member_receiver_type(typ))
	field := members.field_declared_types[name] or {
		if method := app.language_method_hover(uri, content, member_receiver_type(typ), name,
			members)
		{
			return method
		}
		return none
	}
	if field == '' {
		return none
	}
	return Hover{
		contents: MarkupContent{
			kind:  'markdown'
			value: '```v\n${name} ${field}\n```'
		}
	}
}

// language_static_hover answers for `Type.name` when `name` is a static function
// that V gives the type, as `Color.from`, and not one the type declares: it has
// no declaration to show, and the compiler has nothing to say about it.
fn (mut app App) language_static_hover(uri string, content string, receiver string, name string) ?Hover {
	items := app.type_static_completions(uri, content, receiver) or { return none }
	found := items.filter(it.label == name)
	if found.len == 0 {
		return none
	}
	decl := app.type_declaration(uri, content, receiver)
	for item in language_member_items(receiver, declaration_member_kinds(decl), true) {
		if item.label == name && item.detail == found[0].detail {
			return language_member_hover(name, item.detail)
		}
	}
	return none
}

// language_method_hover answers for `value.name` when `name` is a method that V
// gives the named type of the value, as `has` of a flag enum, and not one the
// type declares or embeds, which `members` lists first. The compiler describes
// it, but without the receiver, and the documentation found for its name is the
// one of another type's method. The members of arrays, maps and channels are
// left to the compiler: vlib/builtin declares and documents most of them.
fn (mut app App) language_method_hover(uri string, content string, typ string, name string, members IndexedCompletionResult) ?Hover {
	if composite_member_kinds(typ).len > 0 {
		return none
	}
	found := members.items.filter(it.label == name)
	if found.len == 0 {
		return none
	}
	decl := app.type_declaration(uri, content, typ)
	for item in language_member_items(typ, declaration_member_kinds(decl), false) {
		if item.label == name && item.kind == 2 && item.detail == found[0].detail {
			return language_member_hover(name, item.detail)
		}
	}
	return none
}

// language_member_hover shows a member V gives a type: its signature, and what
// it does.
fn language_member_hover(name string, signature string) Hover {
	doc := language_member_docs[name] or { '' }
	return Hover{
		contents: MarkupContent{
			kind:  'markdown'
			value: '```v\n${signature}\n```' + if doc == '' { '' } else { '\n\n${doc}' }
		}
	}
}

// enum_variant_hover answers for `Type.variant` when `Type` is an enum the index
// knows: the variant with the value its declaration carries. None for anything
// else, and for a variant that declares no value.
fn (mut app App) enum_variant_hover(uri string, content string, receiver string, name string) ?Hover {
	if receiver == '' || name == '' || !is_type_name(receiver) {
		return none
	}
	declaration := app.indexed_enum_member_declaration(uri, content, receiver, name)
	if declaration == '' {
		return none
	}
	value := declaration_const_value(declaration, name)
	if value == '' {
		return none
	}
	return Hover{
		contents: MarkupContent{
			kind:  'markdown'
			value: '```v\n${receiver}.${name} = ${value}\n```'
		}
	}
}

// module_receiver_is_local reports whether `name` is bound in this file: a
// local, a parameter, or a declaration. A bound name is never a module, even
// when a folder shares its name.
fn module_receiver_is_local(content string, candidate string) bool {
	if candidate == '' {
		return false
	}
	for raw in content.split_into_lines() {
		trimmed := raw.trim_space()
		if trimmed.starts_with('//') {
			continue
		}
		op := trimmed.index(' := ') or { -1 }
		if op > 0 {
			lhs := trimmed[..op].trim_space().trim_string_left('mut ').trim_space()
			if lhs == candidate {
				return true
			}
		}
		if trimmed.starts_with('mut ') {
			rest := trimmed[4..].trim_space()
			space := rest.index(' ') or { -1 }
			if space > 0 && rest[..space] == candidate {
				return true
			}
		}
	}
	return false
}

// module_const_hover answers for a constant reached through its module,
// `shapes.max_size`. The module is resolved the way an import of it would be,
// so a local named like the module is never followed, and the value is the one
// the declaration line states. Nothing is invented: no module, no declaration
// or no literal means no hover.
fn (mut app App) module_const_hover(uri string, content string, module_name string, name string) ?Hover {
	if module_name == '' || name == '' || !is_plain_identifier(module_name)
		|| module_name in v_keywords {
		return none
	}
	// A local of this file is not a module, even when a folder shares its name.
	if module_receiver_is_local(content, module_name) {
		return none
	}
	module_dir := app.resolve_indexed_import_module_dir(module_name, os.dir(uri_to_path(uri)))
	if module_dir == '' {
		return none
	}
	app.ensure_dir_shallow_indexed(module_dir)
	for indexed_uri in app.indexed_uris_in_dir(module_dir) {
		indexed_entry := app.symbol_index[indexed_uri] or { continue }
		source := app.index_source_for(indexed_uri) or { continue }
		source_lines := source.split_into_lines()
		for symbol in indexed_entry.symbols() {
			if symbol.kind != sym_kind_constant || symbol.name != name {
				continue
			}
			if symbol.range.start.line < 0 || symbol.range.start.line >= source_lines.len {
				continue
			}
			declaration := source_lines[symbol.range.start.line]
			value := declaration_const_value(declaration, name)
			if value == '' {
				continue
			}
			return Hover{
				contents: MarkupContent{
					kind:  'markdown'
					value: '```v\n${module_name}.${name} = ${value}\n```'
				}
			}
		}
	}
	return none
}

// indexed_enum_member_declaration returns the line that declares the member
// `name` of the enum `typ`, as the file the index holds it in writes it, or ''
// when the index names no such member.
fn (mut app App) indexed_enum_member_declaration(uri string, content string, typ string, name string) string {
	dir, type_name, _, expected_module := app.receiver_type_scope(uri, content, typ)
	if dir == '' || type_name == '' || expected_module == '' || !os.is_dir(dir) {
		return ''
	}
	app.ensure_dir_shallow_indexed(dir)
	for indexed_uri in app.indexed_uris_in_dir(dir) {
		entry := app.symbol_index[indexed_uri] or { continue }
		if entry.module_name != expected_module {
			continue
		}
		source := app.index_source_for(indexed_uri) or { continue }
		source_lines := source.split_into_lines()
		for symbol in entry.symbols() {
			if symbol.kind != sym_kind_enum || symbol.name != type_name {
				continue
			}
			for member in symbol.children {
				if member.kind != sym_kind_enum_member || member.name != name {
					continue
				}
				if member.range.start.line < 0 || member.range.start.line >= source_lines.len {
					return ''
				}
				return source_lines[member.range.start.line].trim_space()
			}
		}
	}
	return ''
}

// declaration_const_value returns the value the declaration `declaration`
// carries for `name` after its `=`: the literal of a constant (`name = 100`), or
// the whole parenthesised group of an enum variant's value (`name = (1 << 2)`).
// '' when the declaration carries no value of that name.
fn declaration_const_value(declaration string, name string) string {
	if name == '' {
		return ''
	}
	mut from := 0
	for from < declaration.len {
		relative := declaration[from..].index(name) or { return '' }
		start := from + relative
		from = start + name.len
		if (start > 0 && is_ident_char(declaration[start - 1]))
			|| (from < declaration.len && is_ident_char(declaration[from])) {
			continue
		}
		mut rest := declaration[from..].trim_left(' \t')
		if !rest.starts_with('=') || rest.starts_with('==') {
			continue
		}
		return const_value_text(rest[1..].trim_space())
	}
	return ''
}

// const_value_text is the value written after the `=` of a declaration: up to a
// trailing comment, and through the matching `)` when it is parenthesised.
fn const_value_text(rest string) string {
	if rest.starts_with('(') {
		close := matching_delimiter(rest, 0, `(`, `)`)
		if close > 0 {
			return rest[..close + 1]
		}
	}
	mut end := 0
	for end < rest.len && rest[end] !in [` `, `\t`] && !rest[end..].starts_with('//') {
		end++
	}
	return rest[..end].trim_space()
}

// binding_type_narrows reports whether the compiler tells better than the index
// what the binding that `hover` describes is at `position`: its type names a
// type parameter of the generic function around it, which a `$if` can decide,
// or is a sum type or an interface, which `is` and `match` can.
fn (mut app App) binding_type_narrows(uri string, position Position, hover Hover) bool {
	if !app.v3_line_info_enabled || os.getenv('VLS_V3_LINE_INFO') == 'off' {
		return false
	}
	text := hover.contents.value.all_after('```v\n').all_before('\n```').trim_space()
	typ := text.all_after(' ').trim_space()
	if typ == '' || typ == text {
		return false
	}
	content := app.index_source_for(uri) or { return false }
	lines := content.split_into_lines()
	start := containing_function_start(lines, position, app.position_encoding)
	if start >= 0 && start < lines.len {
		mut end := start
		for end + 1 < lines.len && !lines[end].contains('{') {
			end++
		}
		for name in generic_list_names(lines[start..end + 1].join('\n')) {
			if type_text_names(typ, name) {
				return true
			}
		}
	}
	// A type the index does not know, the compiler writes out: a generic struct
	// (the index holds `Pair[T]`), which a literal that infers its arguments
	// (`Pair{ left: 1 }`) reads as the bare `Pair`, or a field of it, `T`.
	if app.type_text_names_unknown_type(uri, content, typ) {
		return true
	}
	base := typ.trim_left('&').all_after('mut ').trim_left('?!')
	return app.type_declaration(uri, content, base).kind in ['sum', 'interface']
}

// type_text_names_unknown_type reports whether the type `text` names a type the
// index does not know.
fn (mut app App) type_text_names_unknown_type(uri string, content string, text string) bool {
	mut i := 0
	for i < text.len {
		if !is_ident_start(text[i]) {
			i++
			continue
		}
		mut end := i
		for end < text.len && (is_ident_char(text[end]) || text[end] == `.`) {
			end++
		}
		name := text[i..end].trim_right('.')
		i = end
		if !is_type_name(name) {
			continue
		}
		if app.type_declaration(uri, content, name).kind == '' {
			return true
		}
	}
	return false
}

// type_text_names reports whether the type `text` names `name` as a whole
// identifier: `[]T` names `T`, `Tree` does not.
fn type_text_names(text string, name string) bool {
	mut i := 0
	for {
		idx := text.index_after(name, i) or { return false }
		end := idx + name.len
		if (idx == 0 || !is_ident_char(text[idx - 1]))
			&& (end >= text.len || !is_ident_char(text[end])) {
			return true
		}
		i = idx + 1
	}
	return false
}

fn (mut app App) local_binding_hover(uri string, position Position) ?Hover {
	content := app.index_source_for(uri) or { return none }
	lines := content.split_into_lines()
	if position.line < 0 || position.line >= lines.len {
		return none
	}
	name := app.hovered_variable_name(uri, lines[position.line], position)?
	// A parameter is declared in its signature, not bound by the scope around it,
	// so the search below would answer with a variable of the same name from
	// outside. The type is written right next to the name here.
	declared := app.parameter_declaration_type(lines, position, name)
	if declared != '' {
		return Hover{
			contents: MarkupContent{
				kind:  'markdown'
				value: '```v\n${name} ${declared}\n```'
			}
		}
	}
	// The name a declaration introduces: the scope at the cursor does not hold it
	// yet, and may hold an outer one of that name.
	typ := app.declared_binding_type(uri, content, lines, name, position) or {
		app.infer_binding_type_at_position(uri, content, name, position)
	}
	if typ == '' {
		return none
	}
	return Hover{
		contents: MarkupContent{
			kind:  'markdown'
			value: '```v\n${name} ${typ}\n```'
		}
	}
}

// declared_binding_type is the type of the variable whose declaration the
// cursor is on, as `double` in `double := fn (x int) int {`: the type its uses
// have, or '' when that cannot be told. None when the cursor is on no name that
// a declaration of its line introduces.
fn (mut app App) declared_binding_type(uri string, content string, lines []string, name string, position Position) ?string {
	line := lines[position.line]
	start, _ := find_word_bounds_at_col(line, encoded_col_to_byte(line, position.char,
		app.position_encoding), .utf8)
	declaration := receiver_declaration_on_line(line, name, [start])?
	written := app.written_binding_type(uri, content, lines, LocalBinding{
		name:   name
		line:   position.line
		column: start
	}, position)
	if written != '' {
		return written
	}
	// The type a use has right after the declaration, at the end of its value: a
	// value written over several lines (`Point{ ... }.x`) ends on its last one.
	rhs := if declaration.assignment_end <= line.len {
		line[declaration.assignment_end..]
	} else {
		''
	}
	_, end_line := declaration_expression_span(lines, position.line, rhs)
	end_text := lines[end_line]
	return app.infer_binding_type_at_position(uri, content, name, Position{
		line: end_line
		char: byte_to_encoded_col(end_text, end_text.len, app.position_encoding)
	})
}

fn (mut app App) source_signature_fallback(uri string, position Position) ?SignatureHelp {
	if signature := app.source_struct_literal_signature(uri, position) { return signature }
	content := app.index_source_for(uri) or { return none }
	target := source_call_target(content, position, app.position_encoding) or {
		return none
	}
	target_position := target.position
	name := app.get_word_at_position(uri, target_position.line, target_position.char)
	if name == '' {
		return none
	}
	location := app.resolve_indexed_definition(uri, target_position) or {
		app.resolve_symbol_anchor(uri, target_position.line, target_position.char) or { return none }
	}
	return app.signature_for_indexed_location(location, name, target.active_parameter)
}

// source_signature_fallback_indexed is the index-only half of
// source_signature_fallback for the preflight phase: it never spawns the
// compiler. Unresolved calls defer to the async worker instead of blocking
// the request loop on a compiler lookup the worker would repeat.
fn (mut app App) source_signature_fallback_indexed(uri string, position Position) ?SignatureHelp {
	if signature := app.source_struct_literal_signature(uri, position) { return signature }
	content := app.index_source_for(uri) or { return none }
	target := source_call_target(content, position, app.position_encoding) or {
		return none
	}
	target_position := target.position
	name := app.get_word_at_position(uri, target_position.line, target_position.char)
	if name == '' {
		return none
	}
	location := app.resolve_indexed_definition(uri, target_position) or { return none }
	return app.signature_for_indexed_location(location, name, target.active_parameter)
}

// signature_for_indexed_location renders the signature help for a location
// the index resolved, shared by the compiler-touching and index-only
// fallbacks so the two cannot drift apart.
fn (mut app App) signature_for_indexed_location(location Location, name string, active_parameter int) ?SignatureHelp {
	declaration := app.source_declaration_at(location)
	label := declaration_signature_label(declaration, name)
	if label == '' {
		return none
	}
	parameters := signature_parameters(label)
	return SignatureHelp{
		signatures:       [
			SignatureInformation{
				label:      label
				parameters: parameters
			},
		]
		active_parameter: signature_active_parameter(parameters, active_parameter)
	}
}
