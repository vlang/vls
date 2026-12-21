// Copyright (c) 2025 Alexander Medvednikov. All rights reserved.
// Use of this source code is governed by a GPL license that can be found in the LICENSE file.
module main

import os
import json2
import time
import v.pref

const v_keywords = ['asm', 'as', 'assert', 'atomic', 'break', 'const', 'continue', 'defer', 'dump',
	'else', 'enum', 'false', 'fn', 'for', 'go', 'goto', 'if', 'ilike', 'implements', 'import',
	'in', 'interface', 'is', 'isreftype', 'like', 'lock', 'match', 'module', 'mut', 'nil', 'none',
	'or', 'pub', 'return', 'rlock', 'select', 'shared', 'sizeof', 'spawn', 'static', 'struct',
	'true', 'type', 'typeof', 'union', 'unsafe', 'volatile', '__global', '__offsetof', '_likely_',
	'_unlikely_']!

const v_builtins = ['copy', 'eprintln', 'eprint', 'error', 'error_with_code', 'exit', 'flush_stderr',
	'flush_stdout', 'free', 'isnil', 'panic', 'print', 'print_backtrace', 'println', 'recover']!

// v_builtin_types are the types V builds in: `i128` and `u128` since V's #28877,
// and no `byte` since #29141.
const v_builtin_types = ['any', 'array', 'bool', 'byteptr', 'chan', 'char', 'charptr', 'f32', 'f64',
	'i8', 'i16', 'i32', 'i64', 'i128', 'int', 'uint', 'isize', 'IError', 'map', 'rune', 'string',
	'thread', 'u8', 'u16', 'u32', 'u64', 'u128', 'usize', 'void', 'voidptr']!

const completion_item_budget = 200

// workspace_symbol_budget caps the symbols one query returns. Ranking is best
// first, so a cap only drops what a client would never scroll to, while a
// broad query over a large workspace otherwise encodes megabytes of JSON per
// keystroke.
const workspace_symbol_budget = 1000

// module_completions_cache_max_entries and definition_cache_max_entries bound
// the per-scope completion and definition lookups. Both keys include the
// active test filename, so visiting many test files would otherwise retain a
// full result per variant forever: generation changes make old entries
// unusable but never free them. Eviction prefers stale generations first.
const module_completions_cache_max_entries = 512
const definition_cache_max_entries = 512

struct IndexedCompletionResult {
	conditional_labels []GuardedCompletion
	imports_pending    bool
	items              []Detail
	use_compiler       bool
	embedded_types     []string
	// field_types holds each field's type as member lookup needs it, without
	// `&`, `?` or `!`; field_declared_types keeps it as the source writes it.
	field_types          map[string]string
	field_declared_types map[string]string
	resolved_type        bool
}

struct IndexedMethodSymbolResult {
	locations    []Location
	items        []Detail
	use_compiler bool
}

struct IndexedModuleCompletionResult {
	conditional_labels []GuardedCompletion
	items              []Detail
	use_compiler       bool
}

// Keep only declaration data in the index. Expand optional LSP fields on demand.
struct IndexedCompletion {
	kind      int
	label     string
	detail    string
	insert    string
	is_public bool
}

fn (item IndexedCompletion) to_detail() Detail {
	if item.kind != 3 {
		return Detail{ kind: item.kind, label: item.label, detail: item.detail }
	}
	return Detail{
		kind:               item.kind
		label:              item.label
		detail:             item.detail
		insert_text:        item.insert
		insert_text_format: if item.insert.contains('\$') { 2 } else { 1 }
	}
}

struct ParsedModuleCompletionIndex {
	conditional_labels     []GuardedCompletion
	items                  []IndexedCompletion
	has_conditional        bool
	has_conditional_public bool
}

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
	source_mask := v_source_code_mask(content)
	end_line := if start_line + 16 < lines.len { start_line + 16 } else { lines.len }
	start_byte := starts[start_line]
	end_byte := if end_line < starts.len { starts[end_line] } else { content.len }
	mut header_end := end_byte
	// A function without a body, as builtin declares the methods of arrays,
	// ends with the line that closes its parameters.
	mut depth := 0
	for pos in start_byte .. end_byte {
		c := source_mask[pos]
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

// anon_param_written_type returns the type written right after an anonymous
// function literal's parameter `name` in its own signature (`fn (ptr &Point)`),
// preserving sigils such as `&`, `?` and `!` that the bare FileFacts Binding.typ
// drops (`&Point` reduces to `Point` in the model). The signature may span lines:
// the continuation is joined until the parameter paren group or a `,`/`{` closes,
// then the first full type after the name is read. '' when the type cannot be
// told, so the caller falls back to the FileFacts bare type.
fn anon_param_written_type(lines []string, decl_line int, decl_col int, name string) string {
	if decl_line < 0 || decl_line >= lines.len {
		return ''
	}
	after := decl_col + name.len
	text := if after <= lines[decl_line].len {
		lines[decl_line][after..].trim_space()
	} else {
		''
	}
	if text == '' {
		return ''
	}
	mut cut := text.len
	mut depth := 0
	for i in 0 .. text.len {
		c := text[i]
		if c == `(` {
			depth++
		} else if c == `)` && depth > 0 {
			depth--
		} else if (c == `)` || c == `,` || c == `{`) && depth == 0 {
			cut = i
			break
		}
	}
	typ, _ := type_at(text[..cut], 0)
	return typ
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

// IndexedPhase is the result of the index-first half of operation_at_pos.
// done reports whether the index fully answered the request; resp is only
// meaningful when done is true.
struct IndexedPhase {
	done       bool
	resp       Response
	completion ?PendingCompletion
}

// operation_at_pos_indexed answers hover, signature help, and go-to requests
// from the incremental source index without spawning the compiler. It mirrors
// the index-first half of operation_at_pos; when it cannot answer, the caller
// falls back to the compiler (synchronously or on a worker). For completions
// the worker keeps the indexed candidates and adds just the compiler results.
fn (mut app App) operation_at_pos_indexed(method Method, request Request) IndexedPhase {
	if method == .hover {
		if response := app.attribute_response_at(request) {
			return IndexedPhase{ done: true, resp: response }
		}
	}
	phased := app.operation_at_pos_indexed_native(method, request)
	if !phased.done { return phased }
	return IndexedPhase{ done: true, resp: app.enrich_position_response(method, request, phased.resp) }
}

fn (mut app App) operation_at_pos_indexed_native(method Method, request Request) IndexedPhase {
	if method == .type_definition {
		return IndexedPhase{ done: true, resp: app.handle_type_definition(request) }
	}
	if method == .implementation {
		return IndexedPhase{ done: true, resp: app.handle_implementation(request) }
	}
	params := json2.decode[TextDocumentPositionParams](request.params) or {
		return IndexedPhase{
			done: true
			resp: Response{
				id:     request.id
				result: 'null'
			}
		}
	}
	if params.text_document.uri == '' {
		return IndexedPhase{
			done: true
			resp: Response{
				id:     request.id
				result: 'null'
			}
		}
	}
	if params.position.line < 0 || params.position.char < 0 {
		return IndexedPhase{
			done: true
			resp: Response{
				id:     request.id
				result: 'null'
			}
		}
	}
	if method == .completion {
		return app.completion_phase(request, params)
	}
	path := params.text_document.uri

	// Resolve declarations from the index before reaching for the
	// compatibility compiler, matching operation_at_pos.
	if method in [.definition, .declaration] {
		if location := app.resolve_source_definition(path, params.position, true) {
			return IndexedPhase{
				done: true
				resp: Response{
					id:     request.id
					result: location
				}
			}
		}
		return IndexedPhase{}
	}
	if method == .hover {
		if binding := app.local_binding_hover(path, params.position) {
			// What a `$if`, `is` or `match` makes of a value the compiler
			// narrows, the index cannot tell: fall through to the compiler
			// instead of answering the broad declared type, mirroring the
			// synchronous path in operation_at_pos below.
			if app.binding_type_narrows(path, params.position, binding) {
				return IndexedPhase{}
			}
			return IndexedPhase{
				done: true
				resp: Response{
					id:     request.id
					result: binding
				}
			}
		}
		if member := app.member_selector_hover(path, params.position) {
			return IndexedPhase{
				done: true
				resp: Response{
					id:     request.id
					result: member
				}
			}
		}
		if fallback := app.source_hover_fallback_indexed(path, params.position) {
			return IndexedPhase{
				done: true
				resp: Response{
					id:     request.id
					result: fallback
				}
			}
		}
		return IndexedPhase{}
	}
	if method == .signature_help {
		if app.signature_on_declaration(path, params.position) {
			return IndexedPhase{ done: true, resp: Response{ id: request.id, result: 'null' } }
		}
		if sig := app.source_signature_fallback_indexed(path, params.position) {
			return IndexedPhase{
				done: true
				resp: Response{
					id:     request.id
					result: sig
				}
			}
		}
		return IndexedPhase{}
	}
	return IndexedPhase{}
}

// operation_at_pos handles LSP requests at a given position (completion, hover, signature, definition).
fn (mut app App) operation_at_pos(method Method, request Request) Response {
	if method == .hover {
		if response := app.attribute_response_at(request) { return response }
	}
	response := app.operation_at_pos_native(method, request)
	return app.enrich_position_response(method, request, response)
}

fn (mut app App) operation_at_pos_native(method Method, request Request) Response {
	if method == .type_definition {
		return app.handle_type_definition(request)
	}
	if method == .implementation {
		return app.handle_implementation(request)
	}
	params := json2.decode[TextDocumentPositionParams](request.params) or {
		$if debug {
			log('Failed to decode TextDocumentPositionParams: ${err}')
		}
		return Response{
			id:     request.id
			result: 'null'
		}
	}
	if params.text_document.uri == '' {
		$if debug {
			log('operation_at_pos: missing textDocument.uri')
		}
		return Response{
			id:     request.id
			result: 'null'
		}
	}
	// LSP positions are non-negative; reject malformed negative positions rather
	// than indexing arrays with negative values (P1-09).
	if params.position.line < 0 || params.position.char < 0 {
		return Response{
			id:     request.id
			result: 'null'
		}
	}
	if method == .completion {
		phase := app.completion_phase(request, params)
		if pending := phase.completion {
			return app.finish_completion(request, pending)
		}
		return phase.resp
	}
	line_nr := params.position.line + 1
	col := params.position.char
	path := params.text_document.uri
	// The V compiler consumes byte columns, so convert the client's character
	// offset (in the negotiated encoding) to a byte offset within the cursor line
	// before building the -line-info string (P0-01).
	byte_col := app.client_col_to_byte_col(path, params.position.line, col)

	line_info := match method {
		.hover {
			'${line_nr}:hv^${byte_col}'
		}
		.signature_help {
			'${line_nr}:fn^${byte_col}'
		}
		.definition, .declaration {
			'${line_nr}:gd^${byte_col}'
		}
		else {
			''
		}
	}

	// Prefer the index-backed signature before spawning the compiler: a
	// resolved declaration plus its parameter list answers plain calls without
	// paying a full `v` run per keystroke, mirroring hover and completion.
	// Anything the index cannot resolve still falls through to the compiler.
	if method == .signature_help {
		if app.signature_on_declaration(path, params.position) {
			return Response{ id: request.id, result: 'null' }
		}
		if sig := app.source_signature_fallback(path, params.position) {
			return Response{
				id:     request.id
				result: sig
			}
		}
	}

	// Resolve declarations from VLS's authoritative source index before reaching
	// for a compiler `-line-info` query. Free functions and top-level declarations
	// do not require receiver type inference, so this path is both deterministic
	// and aware of unsaved files.
	if method in [.definition, .declaration] {
		if location := app.resolve_source_definition(path, params.position, true) {
			return Response{
				id:     request.id
				result: location
			}
		}
	}

	if method == .hover {
		if binding := app.local_binding_hover(path, params.position) {
			// What a `$if`, `is` or `match` makes of a value of a type parameter,
			// a sum type or an interface, the compiler tells: its answer first,
			// and the index's when it has none.
			if app.binding_type_narrows(path, params.position, binding) {
				compiled := app.hover_result(path, params.position, '${line_nr}:hv^${byte_col}')
				if !(compiled is string && compiled == 'null') {
					return Response{
						id:     request.id
						result: compiled
					}
				}
			}
			return Response{
				id:     request.id
				result: binding
			}
		}
		// A field of a chain has to be answered here: the compiler describes the
		// receiver of the selector instead of the field the cursor is on. The
		// declaration from the index waits until after the compiler, which brings
		// the documentation with its answer.
		if member := app.member_selector_hover(path, params.position) {
			return Response{
				id:     request.id
				result: member
			}
		}
		// A resolved function shows its written signature and documentation, the
		// same content hover_result builds from a compiler definition location.
		if location := app.resolve_indexed_definition(path, params.position) {
			if function := app.function_declaration_hover(path, location) {
				return Response{
					id:     request.id
					result: function
				}
			}
		}
		// When diagnostics holds the compiler, use any remaining source fallback
		// to keep the request responsive.
		if app.compiler_answer_is_held(path, .hover) {
			if declaration := app.source_hover_fallback(path, params.position) {
				return Response{
					id:     request.id
					result: declaration
				}
			}
		}
	}

	started_ms := time.now().unix_milli()
	mut result := app.compiler_answer(method, path, params.position, line_info)
	app.note_compiler_answer(path, method, time.now().unix_milli() - started_ms)
	$if debug {
		log(result.str())
	}
	return Response{
		id:     request.id
		result: result
	}
}

// compiler_answer asks the compiler what the index could not say: what the name
// under the cursor is, or where it is declared, with the fallbacks applied to an
// answer the compiler has none for.
fn (mut app App) compiler_answer(method Method, uri string, position Position, line_info string) ResponseResult {
	mut result := if method == .hover {
		app.hover_result(uri, position, line_info)
	} else {
		app.run_v_line_info(method, uri, line_info)
	}
	if result is string && result == 'null' {
		if method == .hover {
			if fallback := app.source_hover_fallback(uri, position) {
				result = fallback
			}
		} else if method == .signature_help {
			if fallback := app.source_signature_fallback(uri, position) {
				result = fallback
			}
		}
	}
	return result
}

// apply_completion_budget caps the items sent to the client so a huge index
// cannot stall the editor. It returns the possibly truncated items and whether
// truncation happened, in which case the caller sets is_incomplete so the
// client re-queries with a longer prefix.
fn apply_completion_budget(items []Detail) ([]Detail, bool) {
	if items.len <= completion_item_budget {
		return items, false
	}
	return items[..completion_item_budget], true
}

// Read just the cursor line, including in CR-only documents.
fn source_line_at_index(content string, target int) ?string {
	if target < 0 { return none }
	mut start := 0
	mut line := 0
	mut i := 0
	for i < content.len {
		if content[i] == `\n` || content[i] == `\r` {
			if line == target { return content[start..i] }
			if content[i] == `\r` && i + 1 < content.len && content[i + 1] == `\n` { i++ }
			line++
			start = i + 1
		}
		i++
	}
	if line == target { return content[start..] }
	return none
}

fn (app &App) word_prefix_at_cursor(uri string, position Position) string {
	content := app.open_files[uri] or { os.read_file(uri_to_path(uri)) or { '' } }
	line := source_line_at_index(content, position.line) or { return '' }
	col := encoded_col_to_byte(line, position.char, app.position_encoding)
	if col <= 0 || byte_to_encoded_col(line, col, app.position_encoding) != position.char {
		return ''
	}
	mut start := col
	for start > 0 && is_ident_char(line[start - 1]) {
		start--
	}
	return line[start..col]
}

// The request loop performs the index lookup once, even when a compiler
// supplement is needed. A worker completes this exact buffer revision.
struct PendingCompletion {
	uri             string
	position        Position
	line_info       string
	query           string
	items           []Detail
	imports_pending bool
}

fn (mut app App) completion_phase(request Request, params TextDocumentPositionParams) IndexedPhase {
	uri := params.text_document.uri
	pos := params.position
	query := app.word_prefix_at_cursor(uri, pos).to_lower()
	indexed := app.indexed_completions(uri, pos, query)
	line_info := if indexed.use_compiler {
		'${pos.line + 1}:${app.client_col_to_byte_col(uri, pos.line, pos.char)}'
	} else {
		''
	}
	plan := PendingCompletion{
		uri:             uri
		position:        pos
		line_info:       line_info
		query:           if indexed.use_compiler && !app.received_initialize { '' } else { query }
		items:           indexed.items
		imports_pending: indexed.imports_pending
	}
	if indexed.use_compiler {
		// After a dot the query is empty. Supplements are appended, so if
		// the index already overflows the menu no compiler item can reach
		// the client. The incomplete list is refined on the next keystroke.
		if query == '' && indexed.items.len > completion_item_budget {
			return IndexedPhase{ done: true, resp: plan.response(request.id, []) }
		}
		if cached := app.cached_compiler_completion(uri, line_info) {
			return IndexedPhase{ done: true, resp: plan.response(request.id, cached) }
		}
		if !app.received_initialize || indexed.needs_compiler_for_prefix(query, app.default_host_build(uri)) {
			return IndexedPhase{ completion: plan }
		}
	}
	return IndexedPhase{ done: true, resp: plan.response(request.id, []) }
}

fn (mut app App) finish_completion(request Request, plan PendingCompletion) Response {
	return plan.response(request.id, app.compiler_completion(plan.uri, plan.line_info))
}

fn (plan &PendingCompletion) response(id int, extra []Detail) Response {
	items := if extra.len > 0 { merge_completion_items(plan.items, extra) } else { plan.items }
	matches := if plan.query == '' { items } else { completion_matches(items, plan.query) }
	budgeted, truncated := apply_completion_budget(matches)
	return Response{
		id:     id
		result: CompletionList{
			is_incomplete: truncated || plan.imports_pending
			items:         completion_items_with_resolve_data(plan.uri, plan.position, budgeted)
		}
	}
}

// A direct prefix can arrive after hundreds of fuzzy matches in a large
// module. Reserve room for it before truncating, and retain the ordering
// for clients that sort their own menus by sortText.
fn completion_matches(items []Detail, query string) []Detail {
	mut direct := []Detail{}
	mut fuzzy := []Detail{}
	for item in items {
		if item.label.to_lower().starts_with(query) {
			direct << item
			if direct.len > completion_item_budget { break }
		} else if fuzzy.len <= completion_item_budget && fuzzy_subsequence_matches(query, item.label) {
			fuzzy << item
		}
	}
	if direct.len == 0 { return fuzzy }
	if fuzzy.len == 0 { return direct }
	for item in fuzzy {
		direct << Detail{
			...item
			sort_text: item.sort_text or { '~' + item.label }
		}
		if direct.len > completion_item_budget { break }
	}
	return direct
}

// Reuse only the last compiler supplement, after refreshing the source index.
// Buffer and watcher changes invalidate it immediately. Without watchers the
// same refresh interval as disk indexing bounds reuse of external changes.
struct CompilerCompletion {
	uri              string
	line_info        string
	files_generation int
	index_generation u64
	at_ms            i64
	items            []Detail
}

fn (app &App) cached_compiler_completion(uri string, line_info string) ?[]Detail {
	cached := app.last_compiler_completion or { return none }
	if cached.uri != uri || cached.line_info != line_info || uri !in app.open_files
		|| cached.files_generation != app.open_files_generation
		|| cached.index_generation != app.index_generation
		|| time.now().unix_milli() - cached.at_ms >= index_refresh_interval_ms {
		return none
	}
	return cached.items
}

fn (mut app App) compiler_completion(uri string, line_info string) []Detail {
	if items := app.cached_compiler_completion(uri, line_info) {
		return items
	}
	result := app.run_v_line_info(.completion, uri, line_info)
	if result is []Detail {
		if uri in app.open_files && result.len <= 10 * completion_item_budget {
			app.last_compiler_completion = CompilerCompletion{
				uri:              uri
				line_info:        line_info
				files_generation: app.open_files_generation
				index_generation: app.index_generation
				at_ms:            time.now().unix_milli()
				items:            result
			}
		}
		return result
	}
	return []
}

fn merge_completion_items(indexed_items []Detail, compiler_items []Detail) []Detail {
	mut items := indexed_items.clone()
	mut seen_labels := map[string]bool{}
	for item in indexed_items {
		seen_labels[item.label] = true
	}
	for item in compiler_items {
		if item.label in seen_labels {
			continue
		}
		seen_labels[item.label] = true
		items << item
	}
	return items
}

// indexed_completions returns useful completions without compiling the project.
// The compiler-backed path rebuilt an unsaved project overlay and launched V for
// every request; on vlang/v that was roughly 400 ms even for a warm request.
fn (mut app App) indexed_completions(uri string, position Position, queries ...string) IndexedCompletionResult {
	content := app.open_files[uri] or { os.read_file(uri_to_path(uri)) or { '' } }
	lines := content.split_into_lines()
	if position.line < 0 || position.line >= lines.len || position.char < 0 {
		return IndexedCompletionResult{}
	}
	line := lines[position.line]
	if is_import_completion_line(line) {
		typed := line[..encoded_col_to_byte(line, position.char, app.position_encoding)]
		mut items := get_import_completions(typed, os.dir(uri_to_path(uri)))
		listed := items.map(it.label)
		for item in app.import_line_module_completions(uri_to_path(uri), typed) {
			if item.label !in listed {
				items << item
			}
		}
		return IndexedCompletionResult{
			items: items
		}
	}
	if site := declaration_site(lines, position, app.position_encoding) {
		return IndexedCompletionResult{ items: app.declaration_completions(uri, lines, site) }
	}
	if position.char > 0 {
		qualifier, has_member_access, standalone_qualifier := member_qualifier_at_cursor(line, position.char, app.position_encoding)
		if has_member_access {
			if standalone_qualifier {
				if module_path := parse_import_aliases(content)[qualifier] {
					has_local_binding := app.local_scope_bindings_in_lines(lines, position).any(it.name == qualifier)
					if !has_local_binding {
						module_result := app.get_imported_module_member_completions(module_path, os.dir(uri_to_path(uri)))
						return IndexedCompletionResult{
							conditional_labels: module_result.conditional_labels
							items:              module_result.items
							use_compiler:       module_result.use_compiler
						}
					}
				}
			}
			expression := member_expression_at_cursor(line, position.char, app.position_encoding)
			if expression == '' {
				// A bare `.`: the value of the enum expected at this spot.
				if enum_items := app.shorthand_enum_completions(uri, content, lines, position) {
					return IndexedCompletionResult{
						items: enum_items
					}
				}
			} else if expression == qualifier && is_type_name(qualifier)
				&& !app.local_scope_bindings_in_lines(lines, position).any(it.name == qualifier.all_before('.')) {
				// `Color.`: the values and static functions of the type named before the dot.
				if static_items := app.type_static_completions(uri, content, qualifier) {
					return IndexedCompletionResult{
						items: static_items
					}
				}
			}
			return app.indexed_receiver_completions(uri, content, expression, position)
		}
	}
	struct_type := struct_literal_type_at_cursor(content, position, app.position_encoding)
	if struct_type != '' {
		field_result := app.indexed_struct_field_completions(uri, content, struct_type)
		return IndexedCompletionResult{
			items:        field_result.items
			use_compiler: field_result.use_compiler || field_result.items.len == 0
		}
	}

	working_dir := os.dir(uri_to_path(uri))
	module_result := if working_dir != '' {
		app.collect_module_completions(uri, working_dir)
	} else {
		IndexedModuleCompletionResult{}
	}
	query := queries[0] or { '' }
	mut details := app.callback_argument_completions(uri, content, lines, position)
	keywords := make_keyword_completions()
	details << if query == '' || v_builtins.any(fuzzy_subsequence_matches(query, it))
		|| v_builtin_keyword_functions.any(fuzzy_subsequence_matches(query, it)) {
		app.with_builtin_calls(keywords)
	} else {
		keywords
	}
	details << postfix_completions()
	mut seen_labels := map[string]bool{}
	for detail in details {
		seen_labels[detail.label] = true
	}
	for detail in app.local_scope_completions(content, position) {
		if detail.label !in seen_labels {
			details << detail
			seen_labels[detail.label] = true
		}
	}
	for binding in parse_import_bindings(content) {
		if binding.alias != '' && binding.alias !in seen_labels {
			details << Detail{
				kind:   9 // CompletionItemKind.Module
				label:  binding.alias
				detail: binding.module_path
			}
			seen_labels[binding.alias] = true
		}
	}
	// Reject nonmatching module entries before expanding the merged list.
	// The same label in any other source fails the same final filter.
	for detail in module_result.items {
		if app.received_initialize && query != '' && !fuzzy_subsequence_matches(query, detail.label) {
			continue
		}
		if detail.label !in seen_labels {
			details << detail
			seen_labels[detail.label] = true
		}
	}
	// Auto imports come last. They cannot enter the result once the earlier
	// matching items already fill the budget and make the list incomplete.
	matching := details.count(fuzzy_subsequence_matches(query, it.label))
	mut imports_pending := false
	if queries.len == 0 || matching <= completion_item_budget {
		mut imports := []Detail{}
		if app.received_initialize && queries.len > 0 {
			if !position_in_string_or_comment(content, position, app.position_encoding) {
				modules, pending := app.completion_imports(uri_to_path(uri), query)
				imports = module_import_items(content, query, modules)
				imports_pending = pending
			}
		} else {
			imports = app.module_import_completions(uri, content, position, query)
		}
		for detail in imports {
			if detail.label !in seen_labels {
				details << detail
			}
		}
	}
	return IndexedCompletionResult{
		items:              details
		conditional_labels: module_result.conditional_labels
		use_compiler:       module_result.use_compiler
		imports_pending:    imports_pending
	}
}

fn is_import_completion_line(line string) bool {
	trimmed := line.trim_space()
	return trimmed.starts_with('import')
		&& (trimmed.len == 6 || !is_ident_char(trimmed[6]))
}

fn starts_binding_scope_header(source string) bool {
	trimmed := source.trim_space()
	return trimmed.starts_with('for ') || trimmed.starts_with('\$for ')
		|| trimmed.starts_with('if ') || trimmed.starts_with('else if ')
}

fn binding_scope_header_ends_with_literal_type(source string) bool {
	trimmed := source.trim_space()
	mut type_start := trimmed.len
	mut square_depth := 0
	for type_start > 0 {
		c := trimmed[type_start - 1]
		if c == `]` {
			square_depth++
			type_start--
			continue
		}
		if square_depth > 0 {
			if c == `[` {
				square_depth--
			}
			type_start--
			continue
		}
		if is_ident_char(c) || c == `.` {
			type_start--
			continue
		}
		break
	}
	if type_start == trimmed.len || square_depth != 0 {
		return false
	}
	type_expression := trimmed[type_start..]
	if type_expression.contains('{') || type_expression.contains('}') {
		return false
	}
	prefix_fields := trimmed[..type_start].trim_space().fields()
	if prefix_fields.len > 0 && prefix_fields.last() in ['is', '!is'] {
		return false
	}
	if type_expression.starts_with('map[') {
		return true
	}
	if type_expression.starts_with('[') {
		mut element_type := type_expression
		for element_type.starts_with('[') {
			array_end := matching_delimiter(element_type, 0, `[`, `]`)
			if array_end < 0 || array_end + 1 >= element_type.len {
				return false
			}
			element_type = element_type[array_end + 1..]
		}
		item_type := element_type.all_before('[').all_after_last('.')
		return item_type != ''
	}
	type_name := type_expression.all_before('[').all_after_last('.')
	return type_name != '' && type_name[0] >= `A` && type_name[0] <= `Z`
}

fn binding_scope_header_starts_literal(source string) bool {
	trimmed := source.trim_space()
	if !starts_binding_scope_header(trimmed) || trimmed == '' {
		return false
	}
	if trimmed.ends_with(' in') {
		return true
	}
	return trimmed[trimmed.len - 1] in [`=`, `:`, `,`, `(`, `[`]
		|| binding_scope_header_ends_with_literal_type(trimmed)
}

struct AnonymousFunctionHeader {
	found           bool
	complete        bool
	parameter_names []string
	parameter_types map[string]string
}

fn last_fn_keyword_index(source string) int {
	if source.len < 2 {
		return -1
	}
	mut index := source.len - 2
	for index >= 0 {
		if source[index] == `f` && source[index + 1] == `n`
			&& (index == 0 || !is_ident_char(source[index - 1]))
			&& (index + 2 == source.len || !is_ident_char(source[index + 2])) {
			return index
		}
		index--
	}
	return -1
}

fn anonymous_function_header(source string) AnonymousFunctionHeader {
	fn_index := last_fn_keyword_index(source)
	if fn_index < 0 {
		return AnonymousFunctionHeader{}
	}
	mut rest := source[fn_index + 2..].trim_space()
	if rest == '' {
		return AnonymousFunctionHeader{
			found: true
		}
	}
	if rest.starts_with('[') {
		capture_end := matching_delimiter(rest, 0, `[`, `]`)
		if capture_end < 0 {
			return AnonymousFunctionHeader{
				found: true
			}
		}
		rest = rest[capture_end + 1..].trim_space()
	}
	if !rest.starts_with('(') {
		return AnonymousFunctionHeader{}
	}
	params_end := matching_delimiter(rest, 0, `(`, `)`)
	if params_end < 0 {
		return AnonymousFunctionHeader{
			found: true
		}
	}
	mut names := []string{}
	mut types := map[string]string{}
	for parameter in split_top_level_commas(rest[1..params_end]) {
		fields := parameter.fields()
		for field_idx, field in fields {
			if field !in ['mut', 'shared', 'atomic', '_'] {
				if field !in names {
					names << field
				}
				if field_idx + 1 < fields.len {
					types[field] = fields[field_idx + 1..].join(' ')
				}
				break
			}
		}
	}
	return AnonymousFunctionHeader{
		found:           true
		complete:        true
		parameter_names: names
		parameter_types: types
	}
}

fn expression_line_is_continued(line string) bool {
	trimmed := line.trim_space()
	if trimmed == '' {
		return false
	}
	return trimmed[trimmed.len - 1] in [`.`, `,`, `+`, `-`, `*`, `/`, `%`, `&`, `|`, `^`, `=`,
		`!`, `<`, `>`, `?`, `:`]
}

fn struct_literal_cursor_is_at_field(prefix string, open_brace int, raw_lines []string) bool {
	mut round_depth := 0
	mut square_depth := 0
	mut curly_depth := 0
	mut in_value := false
	mut value_has_expression := false
	mut line_idx := prefix[..open_brace].count('\n')
	mut current_line := []u8{}
	for c in prefix[open_brace + 1..] {
		if c != `\n` {
			current_line << c
		}
		if in_value && c !in [` `, `\t`, `\r`, `\n`] {
			value_has_expression = true
		}
		match c {
			`(` { round_depth++ }
			`)` { round_depth-- }
			`[` { square_depth++ }
			`]` { square_depth-- }
			`{` { curly_depth++ }
			`}` { curly_depth-- }
			`:` {
				if round_depth == 0 && square_depth == 0 && curly_depth == 0 {
					in_value = true
					value_has_expression = false
				}
			}
			`,` {
				if round_depth == 0 && square_depth == 0 && curly_depth == 0 {
					in_value = false
					value_has_expression = false
				}
			}
			`\n` {
				if round_depth == 0 && square_depth == 0 && curly_depth == 0 {
					mut continuation_line := current_line.bytestr()
					if in_value && !value_has_expression && line_idx >= 0
						&& line_idx < raw_lines.len {
						raw_value := raw_lines[line_idx].all_after_last(':')
						value_has_expression = source_fragment_starts_with_literal(raw_value)
						if value_has_expression {
							continuation_line = raw_lines[line_idx]
						}
					}
					if in_value && value_has_expression
						&& !expression_line_is_continued(continuation_line) {
						in_value = false
						value_has_expression = false
					}
				}
				line_idx++
				current_line = []u8{}
			}
			else {}
		}
	}
	return !in_value
}

fn previous_unmatched_open_brace(source string, before int) int {
	mut depth := 0
	mut index := before - 1
	for index >= 0 {
		if source[index] == `}` {
			depth++
		} else if source[index] == `{` {
			if depth == 0 {
				return index
			}
			depth--
		}
		index--
	}
	return -1
}

fn last_match_keyword_index(source string) int {
	if source.len < 5 {
		return -1
	}
	mut index := source.len - 5
	for index >= 0 {
		if source[index..index + 5] == 'match'
			&& (index == 0 || !is_ident_char(source[index - 1]))
			&& (index + 5 == source.len || !is_ident_char(source[index + 5])) {
			return index
		}
		index--
	}
	return -1
}

fn brace_starts_match_body(source string, open_brace int) bool {
	match_index := last_match_keyword_index(source[..open_brace])
	if match_index < 0 {
		return false
	}
	mut curly_depth := 0
	for c in source[match_index + 5..open_brace] {
		if c == `{` {
			curly_depth++
		} else if c == `}` {
			if curly_depth == 0 {
				return false
			}
			curly_depth--
		}
	}
	return curly_depth == 0
}

fn struct_literal_brace_is_match_arm(prefix string, open_brace int) bool {
	parent_open_brace := previous_unmatched_open_brace(prefix, open_brace)
	return parent_open_brace >= 0 && brace_starts_match_body(prefix, parent_open_brace)
}

fn struct_literal_type_at_cursor(content string, position Position, enc PositionEncoding) string {
	lines := content.split_into_lines()
	if position.line < 0 || position.line >= lines.len || position.char < 0 {
		return ''
	}
	mut code_lines := []string{cap: position.line + 1}
	mut raw_fragments := []string{cap: position.line + 1}
	mut scan_state := ImportScanState{}
	for line_idx in 0 .. position.line + 1 {
		raw_line := lines[line_idx]
		fragment := if line_idx == position.line {
			byte_col := encoded_col_to_byte(raw_line, position.char, enc)
			raw_line[..byte_col]
		} else {
			raw_line
		}
		raw_fragments << fragment
		code_lines << source_line_import_code(fragment, mut scan_state)
	}
	prefix := code_lines.join('\n')
	mut brace_depth := 0
	mut open_brace := -1
	mut col := prefix.len - 1
	for col >= 0 {
		if prefix[col] == `}` {
			brace_depth++
		} else if prefix[col] == `{` {
			if brace_depth == 0 {
				open_brace = col
				break
			}
			brace_depth--
		}
		col--
	}
	if open_brace < 0 {
		return ''
	}
	if !struct_literal_cursor_is_at_field(prefix, open_brace, raw_fragments) {
		return ''
	}
	if struct_literal_brace_is_match_arm(prefix, open_brace) {
		return ''
	}
	fn_index := last_fn_keyword_index(prefix[..open_brace])
	if fn_index >= 0 {
		function_header := prefix[fn_index..open_brace]
		if !function_header.contains('{') && !function_header.contains('}') {
			return ''
		}
	}
	mut type_end := open_brace
	for type_end > 0 && prefix[type_end - 1] in [` `, `\t`, `\r`, `\n`] {
		type_end--
	}
	mut type_start := type_end
	mut square_depth := 0
	for type_start > 0 {
		c := prefix[type_start - 1]
		if c == `]` {
			square_depth++
			type_start--
			continue
		}
		if square_depth > 0 {
			if c == `[` {
				square_depth--
			}
			type_start--
			continue
		}
		if is_ident_char(c) || c == `.` {
			type_start--
			continue
		}
		break
	}
	if type_start == type_end || square_depth != 0 {
		return ''
	}
	type_name := prefix[type_start..type_end].trim_space()
	simple_name := normalize_receiver_type(type_name).all_after_last('.')
	if simple_name == '' || !(simple_name[0] >= `A` && simple_name[0] <= `Z`) {
		return ''
	}
	mut keyword_end := type_start
	for keyword_end > 0 && prefix[keyword_end - 1] in [` `, `\t`, `\r`, `\n`] {
		keyword_end--
	}
	mut keyword_start := keyword_end
	for keyword_start > 0 && is_ident_char(prefix[keyword_start - 1]) {
		keyword_start--
	}
	if prefix[keyword_start..keyword_end] in ['enum', 'for', 'if', 'interface', 'is', 'match',
		'struct', 'union'] {
		return ''
	}
	return type_name
}

fn member_qualifier_at_cursor(line string, cursor_col int, enc PositionEncoding) (string, bool, bool) {
	if line == '' || cursor_col <= 0 {
		return '', false, false
	}
	cursor_byte := encoded_col_to_byte(line, cursor_col, enc)
	mut member_start := cursor_byte
	for member_start > 0 && is_ident_char(line[member_start - 1]) {
		member_start--
	}
	if member_start == 0 || line[member_start - 1] != `.` {
		return '', false, false
	}
	dot_byte := member_start - 1
	mut receiver_start := dot_byte
	mut scan_end := dot_byte
	mut has_parent_access := false
	for scan_end > 0 {
		mut identifier_start := scan_end
		for identifier_start > 0 && is_ident_char(line[identifier_start - 1]) {
			identifier_start--
		}
		if identifier_start == scan_end {
			break
		}
		receiver_start = identifier_start
		if identifier_start == 0 || line[identifier_start - 1] != `.` {
			break
		}
		has_parent_access = true
		scan_end = identifier_start - 1
	}
	if receiver_start == dot_byte {
		return '', true, false
	}
	return line[receiver_start..dot_byte], true, !has_parent_access
}

fn binding_identifiers(text string) []string {
	mut names := []string{}
	mut col := 0
	ignored := ['_', 'atomic', 'else', 'for', 'if', 'lock', 'match', 'mut', 'rlock', 'select',
		'shared']
	for col < text.len {
		if !is_ident_char(text[col]) || (text[col] >= `0` && text[col] <= `9`) {
			col++
			continue
		}
		start := col
		col++
		for col < text.len && is_ident_char(text[col]) {
			col++
		}
		name := text[start..col]
		if name !in ignored && name !in names {
			names << name
		}
	}
	return names
}

fn matching_delimiter(text string, open_idx int, open u8, close u8) int {
	if open_idx < 0 || open_idx >= text.len || text[open_idx] != open {
		return -1
	}
	mut depth := 0
	for idx in open_idx .. text.len {
		if text[idx] == open {
			depth++
		} else if text[idx] == close {
			depth--
			if depth == 0 {
				return idx
			}
		}
	}
	return -1
}

fn split_top_level_commas(text string) []string {
	mut parts := []string{}
	mut start := 0
	mut round_depth := 0
	mut square_depth := 0
	mut curly_depth := 0
	for idx, c in text {
		match c {
			`(` { round_depth++ }
			`)` { round_depth-- }
			`[` { square_depth++ }
			`]` { square_depth-- }
			`{` { curly_depth++ }
			`}` { curly_depth-- }
			`,` {
				if round_depth == 0 && square_depth == 0 && curly_depth == 0 {
					parts << text[start..idx]
					start = idx + 1
				}
			}
			else {}
		}
	}
	parts << text[start..]
	return parts
}

fn function_parameter_names(header string) []string {
	fn_idx := header.index('fn ') or { return []string{} }
	mut rest := header[fn_idx + 3..].trim_space()
	mut names := []string{}
	if rest.starts_with('(') {
		receiver_end := matching_delimiter(rest, 0, `(`, `)`)
		if receiver_end < 0 {
			return names
		}
		receiver_fields := rest[1..receiver_end].fields()
		for field in receiver_fields {
			if field !in ['mut', 'shared', 'atomic', '_'] {
				names << field
				break
			}
		}
		rest = rest[receiver_end + 1..].trim_space()
	}
	params_start := rest.index('(') or { return names }
	params_end := matching_delimiter(rest, params_start, `(`, `)`)
	if params_end < 0 {
		return names
	}
	for parameter in split_top_level_commas(rest[params_start + 1..params_end]) {
		fields := parameter.fields()
		for field in fields {
			if field !in ['mut', 'shared', 'atomic', '_'] {
				if field !in names {
					names << field
				}
				break
			}
		}
	}
	return names
}

fn containing_function_start(lines []string, position Position, enc PositionEncoding) int {
	mut scan_state := ImportScanState{}
	mut brace_depth := 0
	mut pending_start := -1
	mut function_start := -1
	for line_idx, raw_line in lines {
		if line_idx > position.line {
			break
		}
		line := if line_idx == position.line {
			byte_col := encoded_col_to_byte(raw_line, position.char, enc)
			raw_line[..byte_col]
		} else {
			raw_line
		}
		code := source_line_import_code(line, mut scan_state)
		trimmed := code.trim_space()
		declaration := if trimmed.starts_with('pub fn ') {
			trimmed[4..]
		} else {
			trimmed
		}
		if brace_depth == 0 && declaration.starts_with('fn ') {
			pending_start = line_idx
		}
		for c in code {
			if c == `{` {
				if brace_depth == 0 && pending_start >= 0 {
					function_start = pending_start
				}
				brace_depth++
			} else if c == `}` && brace_depth > 0 {
				brace_depth--
				if brace_depth == 0 {
					function_start = -1
					pending_start = -1
				}
			}
		}
	}
	if function_start >= 0 {
		return function_start
	}
	return pending_start
}

fn local_declaration_names(code string) []string {
	mut names := []string{}
	for raw_statement in code.split(';') {
		statement := raw_statement.trim_space()
		if assign_idx := statement.index(':=') {
			assignment_prefix := statement[..assign_idx]
			lhs := if brace_idx := assignment_prefix.last_index('{') {
				assignment_prefix[brace_idx + 1..]
			} else {
				assignment_prefix
			}
			for name in binding_identifiers(lhs) {
				if name !in names {
					names << name
				}
			}
		} else if statement.starts_with('for ') || statement.starts_with('\$for ') {
			mut in_idx := statement.index(' in ') or { -1 }
			if in_idx < 0 && statement.ends_with(' in') {
				in_idx = statement.len - 3
			}
			names_start := statement.index(' ') or { 0 } + 1
			if in_idx >= names_start {
				for name in binding_identifiers(statement[names_start..in_idx]) {
					if name !in names {
						names << name
					}
				}
			}
		}
	}
	return names
}

fn starts_or_block_header(source string) bool {
	trimmed := source.trim_space()
	return trimmed == 'or' || trimmed.ends_with(' or')
}

// implicit_method_bindings are the names an array method gives the expression in
// its parentheses: `it`, the element, to a predicate or a callback, and `a` and
// `b`, the two elements compared, to a sort.
const implicit_method_bindings = {
	'all':    ['it']
	'any':    ['it']
	'count':  ['it']
	'filter': ['it']
	'map':    ['it']
	'sort':   ['a', 'b']
	'sorted': ['a', 'b']
}

// implicit_call_bindings returns the names that the call opened by the `(` at
// `open_paren` gives its arguments (see implicit_method_bindings).
fn implicit_call_bindings(source string, open_paren int) []string {
	mut name_end := open_paren
	for name_end > 0 && source[name_end - 1] in [` `, `\t`, `\r`, `\n`] {
		name_end--
	}
	mut name_start := name_end
	for name_start > 0 && is_ident_char(source[name_start - 1]) {
		name_start--
	}
	if name_start == name_end || name_start == 0 || source[name_start - 1] != `.` {
		return []
	}
	return implicit_method_bindings[source[name_start..name_end]] or { [] }
}

// implicit_bindings_at_cursor returns the names that the calls still open at the
// end of `source` give their arguments.
fn implicit_bindings_at_cursor(source string) []string {
	mut scopes := [][]string{}
	for index, c in source {
		if c == `(` {
			scopes << implicit_call_bindings(source, index)
		} else if c == `)` && scopes.len > 0 {
			scopes.delete_last()
		}
	}
	mut names := []string{}
	for scope in scopes {
		for name in scope {
			if name !in names {
				names << name
			}
		}
	}
	return names
}

struct LocalBinding {
	name   string
	line   int
	column int
	typ    string
}

fn local_binding_column(segment string, segment_start int, name string) int {
	relative_column := identifier_index(segment, name)
	if relative_column < 0 {
		return -1
	}
	return segment_start + relative_column
}

fn (app &App) local_scope_bindings(content string, position Position) []LocalBinding {
	return app.local_scope_bindings_in_lines(content.split_into_lines(), position)
}

// local_scope_bindings_in_lines is the hot-path form: callers that already
// hold the file's lines (the index snapshots of references and highlights)
// avoid re-splitting the whole file for every candidate.
fn (app &App) local_scope_bindings_in_lines(lines []string, position Position) []LocalBinding {
	if position.line < 0 || position.line >= lines.len {
		return []LocalBinding{}
	}
	function_start := containing_function_start(lines, position, app.position_encoding)
	if function_start < 0 {
		return []LocalBinding{}
	}
	mut header_lines := []string{}
	for line_idx in function_start .. position.line + 1 {
		line := if line_idx == position.line {
			byte_col := encoded_col_to_byte(lines[line_idx], position.char, app.position_encoding)
			lines[line_idx][..byte_col]
		} else {
			lines[line_idx]
		}
		header_lines << line
		if line.contains('{') {
			break
		}
	}
	parameter_names := function_parameter_names(header_lines.join('\n').all_before('{'))
	mut parameter_bindings := []LocalBinding{}
	for name in parameter_names {
		parameter_bindings << LocalBinding{
			name:   name
			line:   function_start
			column: -1
		}
	}
	mut scopes := [][]LocalBinding{}
	scopes << parameter_bindings
	mut scan_state := ImportScanState{}
	mut body_started := false
	mut pending_block_names := []string{}
	mut pending_block_line := -1
	mut pending_block_columns := map[string]int{}
	mut pending_block_expects_expression := false
	mut pending_closure_header := ''
	mut pending_closure_line := -1
	mut literal_brace_depth := 0
	mut active_code_lines := []string{}
	// Which open blocks are those of `if x := call() {`, and whether the block
	// closed last was one: the `else` after it gets `err`.
	mut guard_blocks := []bool{}
	mut closed_guard_block := false
	for line_idx in 0 .. position.line + 1 {
		raw_line := if line_idx == position.line {
			byte_col := encoded_col_to_byte(lines[line_idx], position.char, app.position_encoding)
			lines[line_idx][..byte_col]
		} else {
			lines[line_idx]
		}
		code := source_line_import_code(raw_line, mut scan_state)
		if line_idx < function_start {
			continue
		}
		active_code_lines << code
		mut segment_start := 0
		for col, c in code {
			if c != `{` && c != `}` {
				continue
			}
			if literal_brace_depth > 0 {
				if c == `{` {
					literal_brace_depth++
				} else {
					literal_brace_depth--
					if literal_brace_depth == 0 {
						pending_block_expects_expression = false
					}
				}
				continue
			}
			segment := code[segment_start..col]
			if c == `{`
				&& (binding_scope_header_starts_literal(segment)
					|| (pending_block_expects_expression && segment.trim_space() == '')) {
				literal_brace_depth = 1
				segment_names := local_declaration_names(segment)
				if segment_names.len > 0 {
					pending_block_names = segment_names.clone()
					pending_block_line = line_idx
					pending_block_columns = map[string]int{}
					for name in segment_names {
						pending_block_columns[name] = local_binding_column(segment, segment_start, name)
					}
				}
				continue
			}
			segment_names := local_declaration_names(segment)
			binding_scope_header := c == `{` && starts_binding_scope_header(segment)
			error_scope_header := c == `{`
				&& (starts_or_block_header(segment) || (closed_guard_block && segment.trim_space() == 'else'))
			closure_source := if pending_closure_header != '' {
				pending_closure_header + '\n' + segment
			} else {
				segment
			}
			closure_header := anonymous_function_header(closure_source)
			block_names := if closure_header.complete {
				closure_header.parameter_names
			} else if binding_scope_header {
				segment_names
			} else if error_scope_header {
				['err']
			} else {
				pending_block_names
			}
			block_line := if closure_header.complete {
				if pending_closure_line >= 0 { pending_closure_line } else { line_idx }
			} else if binding_scope_header {
				line_idx
			} else if error_scope_header {
				line_idx
			} else {
				pending_block_line
			}
			if body_started && scopes.len > 0 {
				outer_segment_names := if binding_scope_header { []string{} } else { segment_names }
				for name in outer_segment_names {
					if !scopes.last().any(it.name == name) {
						scopes[scopes.len - 1] << LocalBinding{
							name:   name
							line:   line_idx
							column: local_binding_column(segment, segment_start, name)
						}
					}
				}
			}
			if c == `{` {
				closed_guard_block = false
				if body_started {
					guard_blocks << (binding_scope_header && segment.contains(':=')
						&& !segment.trim_space().starts_with('for '))
					scopes << []LocalBinding{}
					if block_names.len > 0 {
						for name in block_names {
							if !scopes.last().any(it.name == name) {
								scopes[scopes.len - 1] << LocalBinding{
									name:   name
									line:   block_line
									column: if binding_scope_header {
										local_binding_column(segment, segment_start, name)
									} else {
										pending_block_columns[name] or { -1 }
									}
									typ:    if closure_header.complete {
										closure_header.parameter_types[name] or { '' }
									} else {
										''
									}
								}
							}
						}
					}
				} else {
					body_started = true
				}
				pending_block_names = []string{}
				pending_block_line = -1
				pending_block_columns = map[string]int{}
				pending_block_expects_expression = false
				pending_closure_header = ''
				pending_closure_line = -1
			} else if body_started && scopes.len > 1 {
				scopes.delete_last()
				closed_guard_block = guard_blocks.len > 0 && guard_blocks.pop()
			}
			segment_start = col + 1
		}
		if body_started && scopes.len > 0 {
			tail := code[segment_start..]
			tail_names := local_declaration_names(tail)
			if starts_binding_scope_header(tail) && tail_names.len > 0 {
				pending_block_names = tail_names.clone()
				pending_block_line = line_idx
				pending_block_columns = map[string]int{}
				for name in tail_names {
					pending_block_columns[name] = local_binding_column(tail, segment_start, name)
				}
				pending_block_expects_expression = binding_scope_header_starts_literal(tail)
			} else {
				closure_source := if pending_closure_header != '' {
					pending_closure_header + '\n' + tail
				} else {
					tail
				}
				closure_header := anonymous_function_header(closure_source)
				for name in tail_names {
					if !scopes.last().any(it.name == name) {
						scopes[scopes.len - 1] << LocalBinding{
							name:   name
							line:   line_idx
							column: local_binding_column(tail, segment_start, name)
						}
					}
				}
				if starts_or_block_header(tail) {
					pending_block_names = ['err']
					pending_block_line = line_idx
				} else if closure_header.found {
					if pending_closure_line < 0 {
						pending_closure_line = line_idx
					}
					if closure_header.complete {
						pending_block_names = closure_header.parameter_names.clone()
						pending_block_line = pending_closure_line
						pending_closure_header = ''
					} else {
						pending_closure_header = closure_source
					}
				}
			}
		}
	}
	// The names a call such as `filter` or `sort` gives its arguments, unless the
	// code declares one itself.
	for name in implicit_bindings_at_cursor(active_code_lines.join('\n')) {
		mut declared := false
		for scope in scopes {
			if scope.any(it.name == name) {
				declared = true
				break
			}
		}
		if !declared && scopes.len > 0 {
			scopes[scopes.len - 1] << LocalBinding{
				name:   name
				line:   position.line
				column: -1
			}
		}
	}
	mut bindings := []LocalBinding{}
	for scope in scopes {
		for binding in scope {
			bindings << binding
		}
	}
	return bindings
}

fn (app &App) local_scope_completions(content string, position Position) []Detail {
	mut names := []string{}
	for binding in app.local_scope_bindings(content, position) {
		if binding.name != '' && binding.name !in names {
			names << binding.name
		}
	}
	return names.filter(it != '').map(Detail{
		kind:   6 // CompletionItemKind.Variable
		label:  it
		detail: 'local binding'
	})
}

fn identifier_index(text string, name string) int {
	if name == '' || text.len < name.len {
		return -1
	}
	mut start := 0
	for start + name.len <= text.len {
		rel := text[start..].index(name) or { return -1 }
		idx := start + rel
		before_ok := idx == 0 || !is_ident_char(text[idx - 1])
		after := idx + name.len
		after_ok := after == text.len || !is_ident_char(text[after])
		if before_ok && after_ok {
			return idx
		}
		start = idx + name.len
	}
	return -1
}

fn type_after_identifier(text string, name string) string {
	mut search_start := 0
	for search_start < text.len {
		rel := identifier_index(text[search_start..], name)
		if rel < 0 {
			return ''
		}
		mut col := search_start + rel + name.len
		for col < text.len && text[col] in [` `, `\t`, `\r`, `\n`] {
			col++
		}
		if col + 1 < text.len && text[col] == `:` && text[col + 1] == `=` {
			search_start = col + 2
			continue
		}
		typ, _ := type_at(text, col)
		if typ != '' {
			return typ
		}
		search_start = col + 1
	}
	return ''
}

fn callable_or_constructor(rhs string) (string, bool) {
	mut col := 0
	for col < rhs.len {
		if !is_ident_char(rhs[col]) {
			col++
			continue
		}
		start := col
		col++
		for col < rhs.len && (is_ident_char(rhs[col]) || rhs[col] == `.`) {
			col++
		}
		name := rhs[start..col]
		for col < rhs.len && rhs[col] in [` `, `\t`, `\r`, `\n`] {
			col++
		}
		if col >= rhs.len || rhs[col] !in [`(`, `{`] {
			continue
		}
		if name in ['unsafe', 'lock', 'rlock', 'shared', 'if', 'match'] {
			col++
			continue
		}
		is_constructor := rhs[col] == `{`
		if is_constructor {
			prefix := rhs[..start].trim_space()
			if prefix !in ['', '&'] {
				return '', false
			}
			type_name := name.all_after_last('.')
			if type_name == '' || !(type_name[0] >= `A` && type_name[0] <= `Z`) {
				col++
				continue
			}
			// A literal that the value goes on from, `Host{}.first_of(xs)`, is not
			// what the value is: its member or its call decides that.
			close := matching_delimiter(rhs, col, `{`, `}`)
			if close >= 0 {
				after := rhs[close + 1..].trim_space()
				if after != '' && !after.starts_with('//') {
					return '', false
				}
			}
		}
		return name, is_constructor
	}
	return '', false
}

fn source_fragment_starts_with_literal(source string) bool {
	trimmed := source.trim_space()
	if trimmed == '' {
		return false
	}
	if trimmed[0] in [`'`, `"`, 96] {
		return true
	}
	return trimmed.len > 1 && trimmed[0] == `r` && trimmed[1] in [`'`, `"`]
}

fn receiver_rhs_has_open_delimiter(rhs string) bool {
	mut round_depth := 0
	mut square_depth := 0
	mut curly_depth := 0
	for c in rhs {
		match c {
			`(` { round_depth++ }
			`)` { round_depth-- }
			`[` { square_depth++ }
			`]` { square_depth-- }
			`{` { curly_depth++ }
			`}` { curly_depth-- }
			else {}
		}
	}
	return round_depth > 0 || square_depth > 0 || curly_depth > 0
}

fn receiver_rhs_needs_continuation(rhs string, has_expression bool, scan_state &ImportScanState) bool {
	if scan_state.quote != 0 || receiver_rhs_has_open_delimiter(rhs) {
		return true
	}
	if !has_expression {
		return true
	}
	trimmed := rhs.trim_space()
	if trimmed == '' {
		return false
	}
	return trimmed[trimmed.len - 1] in [`.`, `,`, `+`, `-`, `*`, `/`, `%`, `&`, `|`, `^`, `=`,
		`!`, `<`, `>`, `?`, `:`]
}

struct ReceiverDeclaration {
	rhs            string
	binding_index  int
	binding_count  int
	binding_column int
	assignment_end int
}

fn receiver_declaration_on_line(code string, receiver string, active_columns []int) ?ReceiverDeclaration {
	mut statement_start := 0
	mut found := false
	mut latest := ReceiverDeclaration{}
	for raw_statement in code.split(';') {
		assign_idx := raw_statement.index(':=') or {
			statement_start += raw_statement.len + 1
			continue
		}
		assignment_prefix := raw_statement[..assign_idx]
		mut lhs_start := 0
		if brace_idx := assignment_prefix.last_index('{') {
			lhs_start = brace_idx + 1
		}
		lhs := assignment_prefix[lhs_start..]
		bindings := binding_identifiers(lhs)
		binding_index := bindings.index(receiver)
		if binding_index < 0 {
			statement_start += raw_statement.len + 1
			continue
		}
		receiver_column := identifier_index(lhs, receiver)
		if receiver_column < 0
			|| statement_start + lhs_start + receiver_column !in active_columns {
			statement_start += raw_statement.len + 1
			continue
		}
		latest = ReceiverDeclaration{
			rhs:            raw_statement[assign_idx + 2..].trim_space()
			binding_index:  binding_index
			binding_count:  bindings.len
			binding_column: statement_start + lhs_start + receiver_column
			assignment_end: statement_start + assign_idx + 2
		}
		found = true
		statement_start += raw_statement.len + 1
	}
	if found {
		return latest
	}
	return none
}

fn normalize_receiver_type(source_type string) string {
	mut result := source_type.trim_space()
	for {
		if result.len > 0 && result[0] in [`&`, `?`, `!`] {
			result = result[1..].trim_space()
			continue
		}
		// A lifetime annotation (`^a` or `'a`) qualifies the receiver but is
		// not part of its base type name.
		_, life_end := leading_lifetime(result)
		if life_end > 0 {
			result = result[life_end..].trim_space()
			continue
		}
		break
	}
	if generic_start := result.index('[') {
		result = result[..generic_start]
	}
	return result
}

fn (mut app App) function_return_type(uri string, content string, candidate string) string {
	return member_receiver_type(app.function_return_type_raw(uri, content, candidate))
}

fn (mut app App) function_return_type_raw(uri string, content string, candidate string) string {
	mut fn_index := map[string]string{}
	parse_fn_signatures_into(content, '', mut fn_index)
	if return_type := fn_index[candidate] {
		return return_type
	}
	if !candidate.contains('.') {
		return app.module_function_return_type_raw(uri, content, candidate)
	}
	qualifier := candidate.all_before_last('.')
	fn_name := candidate.all_after_last('.')
	module_path := parse_import_aliases(content)[qualifier] or { return '' }
	dir := app.resolve_indexed_import_module_dir(module_path, os.dir(uri_to_path(uri)))
	if dir == '' || !os.is_dir(dir) {
		return ''
	}
	app.ensure_dir_shallow_indexed(dir)
	normalized_dir := normalized_index_path(dir)
	for open_uri, _ in app.open_files {
		if normalized_index_path(os.dir(uri_to_path(open_uri))) == normalized_dir {
			app.reindex_uri(open_uri)
		}
	}
	expected_module := module_path.all_after_last('.')
	mut return_types := map[string]bool{}
	for indexed_uri in app.indexed_uris_in_dir(dir) {
		entry := app.symbol_index[indexed_uri] or { continue }
		if entry.module_name != expected_module {
			continue
		}
		for symbol in entry.symbols() {
			if symbol.kind != sym_kind_function || extract_simple_fn_name(symbol.name) != fn_name
				|| !source_declaration_is_public(indexed_uri, symbol, app) {
				continue
			}
			source := app.index_source_for(indexed_uri) or { continue }
			mut source_index := map[string]string{}
			parse_fn_signatures_into(source, '', mut source_index)
			if return_type := source_index[fn_name] {
				return_types[return_type] = true
			}
		}
	}
	if return_types.len != 1 {
		return ''
	}
	return qualify_member_type(return_types.keys()[0], candidate)
}

// module_function_return_type returns the return type of the function `fn_name`
// declared in another file of the requesting file's module.
fn (mut app App) module_function_return_type(uri string, content string, fn_name string) string {
	return member_receiver_type(app.module_function_return_type_raw(uri, content, fn_name))
}

fn (mut app App) module_function_return_type_raw(uri string, content string, fn_name string) string {
	dir := os.dir(uri_to_path(uri))
	if dir == '' || !os.is_dir(dir) {
		return ''
	}
	app.ensure_dir_shallow_indexed(dir)
	module_name := indexed_module_name(content)
	for indexed_uri in app.indexed_uris_in_dir(dir) {
		entry := app.symbol_index[indexed_uri] or { continue }
		if entry.module_name != module_name
			|| !entry.symbols().any(it.kind == sym_kind_function && it.name == fn_name) {
			continue
		}
		source := app.index_source_for(indexed_uri) or { continue }
		mut source_index := map[string]string{}
		parse_fn_signatures_into(source, '', mut source_index)
		if return_type := source_index[fn_name] {
			return return_type
		}
	}
	return ''
}

fn (mut app App) infer_receiver_type(uri string, content string, receiver string, use_line int) string {
	lines := content.split_into_lines()
	if use_line < 0 || use_line >= lines.len {
		return ''
	}
	return app.infer_receiver_type_at_position(uri, content, receiver, Position{
		line: use_line
		char: byte_to_encoded_col(lines[use_line], lines[use_line].len, app.position_encoding)
	})
}

// infer_receiver_type_at_position returns the type whose members follow
// `receiver_expression.`: the type of the expression without the `&`, `?` or `!`
// it may hold.
fn (mut app App) infer_receiver_type_at_position(uri string, content string, receiver_expression string, use_position Position) string {
	return member_receiver_type(app.expression_type(uri, content, receiver_expression, use_position))
}

// infer_binding_type_at_position returns the type of the binding `receiver` in
// scope at `use_position`, keeping the `&`, `?` and `!` it holds: the type its
// declaration writes down, or else the type of the value it is given.
fn (mut app App) infer_binding_type_at_position(uri string, content string, receiver string, use_position Position) string {
	if receiver == '' {
		return ''
	}
	lines := content.split_into_lines()
	use_line := use_position.line
	if use_line < 0 || use_line >= lines.len || use_position.char < 0 {
		return ''
	}
	// Read the innermost visible binding of `receiver` from FileFacts (column-aware
	// scope resolution) instead of the text heuristics. facts_byte_col is the byte
	// column the FileFacts decl columns are expressed in.
	mut has_active_binding := false
	mut active_binding := LocalBinding{}
	mut active_declaration_columns := map[int][]int{}
	facts_byte_col := encoded_col_to_byte(lines[use_line], use_position.char, app.position_encoding)
	// Item 2: cursor-local read (warm FileFacts or cheap text-scanner fallback)
	// so a hover / type-inference request never forces a full-document build.
	if b := app.cursor_binding_at(uri, content, receiver, use_line, facts_byte_col) {
		has_active_binding = true
		active_binding = LocalBinding{
			name:   b.name
			line:   b.decl_line
			column: b.decl_col
			// Only the anonymous parameters of a function literal (a closure's own
			// `(x Listener)` signature) carry a type the textual written_binding_type
			// could not read: it only scans a real function's header. Everything else
			// (a real parameter, a receiver, a `:=` local) keeps the textual inference,
			// so an inferred local like `value := missing_function(1)` never wins a
			// wrong constructor type from the model. The closure's own written type
			// keeps its sigils (`&`, `?`, `!`), which the bare FileFacts Binding.typ
			// drops (`&Point` reduces to `Point`), so a `ptr &Point` hover stays
			// `ptr &Point`; the bare type is only the fallback when none is written.
			typ:    if b.anon {
				a := anon_param_written_type(lines, b.decl_line, b.decl_col, b.name)
				if a != '' { a } else { b.typ }
			} else {
				''
			}
		}
		if b.decl_col >= 0 {
			active_declaration_columns[b.decl_line] << b.decl_col
		}
	}
	if !has_active_binding {
		return ''
	}
	written := app.written_binding_type(uri, content, lines, active_binding, use_position)
	if written != '' {
		return written
	}
	mut header_start := -1
	mut scan_state := ImportScanState{}
	mut latest_rhs := ''
	mut latest_raw_rhs := ''
	mut latest_declaration_line := -1
	mut latest_binding_index := 0
	mut latest_binding_count := 1
	// Item 4: the loop only ever sets `latest_*` on the active binding's own
	// declaration line, and `header_start` is the enclosing function of that
	// declaration. Bounding the scan to `active_binding.line` (instead of the
	// far-ahead `use_line`) removes the O(use_line) sweep while keeping every
	// result identical: no line after the declaration can change the binding's
	// assignment, and the RHS continuation below starts a fresh scan state. A
	// non-positive bound (binding declared before line 0) simply yields an empty
	// scan, which is correct.
	for i := 0; i <= active_binding.line; i++ {
		raw_line := lines[i]
		line := if i == use_line {
			byte_col := encoded_col_to_byte(raw_line, use_position.char, app.position_encoding)
			raw_line[..byte_col]
		} else {
			raw_line
		}
		code := source_line_import_code(line, mut scan_state)
		trimmed := code.trim_space()
		declaration := if trimmed.starts_with('pub fn ') {
			trimmed[4..]
		} else {
			trimmed
		}
		if declaration.starts_with('fn ') {
			header_start = i
			latest_rhs = ''
			latest_raw_rhs = ''
			latest_declaration_line = -1
			latest_binding_index = 0
			latest_binding_count = 1
		}
		// Still track lexical state and the function header, but only the
		// active binding's own line can supply its assignment.
		if i != active_binding.line || active_binding.column < 0 {
			continue
		}
		if receiver_declaration := receiver_declaration_on_line(code, receiver, [active_binding.column]) {
			latest_rhs = receiver_declaration.rhs
			latest_raw_rhs = if receiver_declaration.assignment_end <= line.len {
				line[receiver_declaration.assignment_end..]
			} else {
				''
			}
			latest_declaration_line = i
			latest_binding_index = receiver_declaration.binding_index
			latest_binding_count = receiver_declaration.binding_count
		}
	}

	if latest_declaration_line >= 0 {
		mut rhs_scan_state := ImportScanState{}
		source_line_import_code(latest_raw_rhs, mut rhs_scan_state)
		mut rhs_has_expression := latest_rhs.trim_space() != ''
			|| source_fragment_starts_with_literal(latest_raw_rhs)
		mut next_line := latest_declaration_line + 1
		for next_line <= use_line && next_line < lines.len
			&& receiver_rhs_needs_continuation(latest_rhs, rhs_has_expression, &rhs_scan_state) {
			next_code := source_line_import_code(lines[next_line], mut rhs_scan_state)
			if !receiver_rhs_has_open_delimiter(latest_rhs)
				&& local_declaration_names(next_code).len > 0 {
				break
			}
			latest_rhs += '\n' + next_code
			// The source of the value too, which the literals keep: what follows the
			// first line (`}.x`) can change its type.
			latest_raw_rhs += ' ' + without_trailing_comment(lines[next_line])
			rhs_has_expression = rhs_has_expression || next_code.trim_space() != ''
				|| source_fragment_starts_with_literal(lines[next_line])
			next_line++
		}
		mut receiver_rhs := latest_rhs
		if latest_binding_count > 1 {
			rhs_values := split_top_level_commas(latest_rhs)
			if rhs_values.len != latest_binding_count || latest_binding_index >= rhs_values.len {
				return ''
			}
			receiver_rhs = rhs_values[latest_binding_index]
		}
		if thread_type := app.spawned_thread_type(uri, content, receiver_rhs) {
			return thread_type
		}
		if thread_array_type := thread_array_literal_type(receiver_rhs) {
			return thread_array_type
		}
		if channel_type := channel_literal_type(receiver_rhs) {
			return channel_type
		}
		if enum_type := app.enum_value_type(uri, content, receiver_rhs) {
			return enum_type
		}
		// The scanned rhs has literal contents blanked out; read the source instead.
		if latest_binding_count == 1 {
			if literal_type := receiver_literal_type(latest_raw_rhs) {
				return literal_type
			}
			if array_type := array_literal_type(latest_raw_rhs) {
				return array_type
			}
		}
		// Any other expression (`'a'.to_upper()`, `arr.map(it * 2)`, `pts[0]`): its type,
		// read as for member completion.
		rhs_type := app.expression_type(uri, content, if latest_binding_count == 1 {
			latest_raw_rhs
		} else {
			receiver_rhs
		}, Position{
			line: latest_declaration_line
		})
		if rhs_type != '' {
			return rhs_type
		}
		candidate, is_constructor := callable_or_constructor(receiver_rhs)
		if candidate != '' {
			if is_constructor {
				return normalize_receiver_type(candidate)
			}
			// V does not let a call's option or result be bound as it is: an `or`
			// block, a `!` or `?`, or an `if` guard unwraps it first, and the reference
			// it holds stays.
			return_type := unwrap_option_type(app.function_return_type_raw(uri, content,
				candidate))
			if return_type != '' {
				return return_type
			}
		}
	}

	if header_start >= 0 {
		mut end_line := header_start + 12
		if end_line > use_line + 1 {
			end_line = use_line + 1
		}
		if end_line > lines.len {
			end_line = lines.len
		}
		header := lines[header_start..end_line].join('\n').all_before('{')
		return type_after_identifier(header, receiver)
	}
	return ''
}

fn method_receiver_type(method_name string) string {
	if !method_name.starts_with('(') {
		return ''
	}
	close_idx := method_name.index(')') or { return '' }
	fields := method_name[1..close_idx].fields()
	if fields.len < 2 {
		return ''
	}
	return normalize_receiver_type(fields.last())
}

fn complete_function_signature(lines []string, start_line int, initial string) string {
	if start_line < 0 || start_line >= lines.len {
		return initial
	}
	mut signature := ''
	mut parenthesis_depth := 0
	mut found_parameters := false
	for line_idx in start_line .. lines.len {
		segment := if line_idx == start_line {
			initial.trim_space()
		} else {
			lines[line_idx].trim_space()
		}
		if signature != '' && segment != '' {
			signature += ' '
		}
		signature += segment
		code_segment := segment.all_before('//')
		for c in code_segment {
			if c == `(` {
				parenthesis_depth++
				found_parameters = true
			} else if c == `)` && parenthesis_depth > 0 {
				parenthesis_depth--
			}
		}
		if found_parameters && parenthesis_depth == 0 {
			break
		}
	}
	return signature
}

fn method_completion_from_lines(lines []string, symbol DocumentSymbol) ?Detail {
	line_idx := symbol.range.start.line
	if line_idx < 0 || line_idx >= lines.len {
		return none
	}
	trimmed := lines[line_idx].trim_space()
	initial_after_fn := if trimmed.starts_with('pub fn ') {
		trimmed[7..]
	} else if trimmed.starts_with('fn ') {
		trimmed[3..]
	} else {
		return none
	}
	after_fn := complete_function_signature(lines, line_idx, initial_after_fn)
	close_receiver := after_fn.index(')') or { return none }
	after_receiver := after_fn[close_receiver + 1..].trim_space()
	paren_idx := after_receiver.index('(') or { return none }
	name := after_receiver[..paren_idx].trim_space()
	if name == '' {
		return none
	}
	insert := build_fn_snippet(name, after_receiver[paren_idx..])
	return Detail{
		kind:               2
		label:              name
		detail:             '${if trimmed.starts_with('pub ') { 'pub ' } else { '' }}fn ${after_fn}'.all_before('{').trim_space()
		insert_text:        insert
		insert_text_format: if insert.contains('\$') { 2 } else { 1 }
	}
}

// builtin_receiver_types are the types whose methods live in vlib/builtin.
const builtin_receiver_types = ['bool', 'string', 'rune', 'char', 'u8', 'u16', 'u32', 'u64', 'u128',
	'usize', 'i8', 'i16', 'i32', 'int', 'i64', 'i128', 'isize', 'f32', 'f64']

fn (mut app App) receiver_type_scope(uri string, content string, receiver_type string) (string, string, bool, string) {
	normalized_type := normalize_receiver_type(receiver_type)
	if normalized_type == '' {
		return '', '', false, ''
	}
	if normalized_type in builtin_receiver_types {
		// `fn (n int) str()` and friends are declared in vlib/builtin, not in
		// the requesting module.
		return os.join_path(app.v_dir(), 'vlib', 'builtin'), normalized_type, true, 'builtin'
	}
	if normalized_type.contains('.') {
		qualifier := normalized_type.all_before_last('.')
		type_name := normalized_type.all_after_last('.')
		// Nested-field inference stores the declaration file's full module path,
		// which may not have an alias in the requesting file.
		module_path := parse_import_aliases(content)[qualifier] or { qualifier }
		work_dir := os.dir(uri_to_path(uri))
		mut dir := app.resolve_indexed_import_module_dir(module_path, work_dir)
		expected_module := module_path.all_after_last('.')
		if dir == '' && work_dir != '' {
			// No module directory: `import a` may be satisfied by a
			// same-directory file whose name differs from its module name, so
			// the module's types live in the current directory itself. Resolve
			// to `work_dir` only when it holds an indexed file of that module;
			// consumers later filter entries by `expected_module`. (The consumer
			// that walks the directory shallow-indexes it, so an unindexed
			// fresh-session sibling is still discovered.)
			for indexed_uri in app.indexed_uris_in_dir(work_dir) {
				entry := app.symbol_index[indexed_uri] or { continue }
				if entry.module_name == expected_module || entry.module_name == module_path {
					dir = work_dir
					break
				}
			}
		}
		return dir, type_name, true, expected_module
	}
	return os.dir(uri_to_path(uri)), normalized_type, false, indexed_module_name(content)
}

// builtin_composite_owner is `array` for an array type, `[]int`, and `map` for a
// map type, `map[string]int`: the receiver that vlib/builtin declares their
// methods on. '' for any other type.
fn builtin_composite_owner(typ string) string {
	mut t := typ.trim_space()
	for t.len > 0 && t[0] in [`&`, `?`, `!`] {
		t = t[1..].trim_space()
	}
	if t.starts_with('[]') {
		return 'array'
	}
	if t.starts_with('map[') {
		return 'map'
	}
	return ''
}

fn (mut app App) indexed_method_symbols(uri string, content string, receiver_type string, method_name string) IndexedMethodSymbolResult {
	mut dir, mut type_name, mut require_public, mut expected_module := app.receiver_type_scope(uri,
		content, receiver_type)
	// vlib/builtin declares the methods of every array on `array`, and those of
	// every map on `map`.
	owner := builtin_composite_owner(receiver_type)
	if owner != '' {
		dir = os.join_path(app.v_dir(), 'vlib', 'builtin')
		type_name = owner
		require_public = true
		expected_module = 'builtin'
	}
	if dir == '' || type_name == '' || expected_module == '' || !os.is_dir(dir) {
		return IndexedMethodSymbolResult{}
	}
	mut matches := []Location{}
	mut items := []Detail{}
	mut has_conditional := false
	mut scan := app.receiver_scan(uri, dir, type_name, require_public, method_name)
	for indexed_uri in scan.uris {
		entry := app.symbol_index[indexed_uri] or { continue }
		if entry.module_name != expected_module {
			continue
		}
		cached := scan.methods[indexed_uri] or { ReceiverMethods{} }
		methods := if indexed_uri in scan.methods && cached.fingerprint == entry.fingerprint {
			cached.methods
		} else {
			found := app.receiver_methods(indexed_uri, entry, type_name, method_name) or { continue }
			if method_name == '' {
				scan.methods[indexed_uri] = ReceiverMethods{entry.fingerprint, found}
			}
			found
		}
		for method in methods {
			if (method_name != '' && method.name != method_name) || (require_public && !method.is_public) {
				continue
			}
			// An @[if] method still has a declaration even when the target
			// elides its calls. A $if block may select another definition.
			if method.condition == .block || (method.condition == .attribute && method_name == '') {
				has_conditional = true
				continue
			}
			if detail := method.detail {
				items << detail
			}
			matches << Location{ uri: indexed_uri, range: method.selection }
		}
	}
	return IndexedMethodSymbolResult{
		locations:    matches
		items:        items
		use_compiler: has_conditional
	}
}

// Open files are reindexed before lookup and may change between calls that
// share the same disk scan. Only reuse a complete list for the same source.
struct ReceiverMethods {
	fingerprint int
	methods     []ReceiverMethod
}

// Keep validated signatures in the receiver scan. Visibility and conditional
// compilation depend on the caller, so they are applied at lookup time.
struct ReceiverMethod {
	name      string
	selection LSPRange
	condition CompileTimeCondition
	is_public bool
	detail    ?Detail
}

fn (app &App) receiver_methods(uri string, entry &IndexEntry, type_name string, method_name string) ?[]ReceiverMethod {
	mut candidates := []DocumentSymbol{}
	for symbol in entry.symbols() {
		if symbol.kind != sym_kind_method || !symbol.name.contains(type_name)
			|| (method_name != '' && extract_simple_fn_name(symbol.name) != method_name)
			|| method_receiver_type(symbol.name) != type_name {
			continue
		}
		candidates << symbol
	}
	if candidates.len == 0 { return [] }
	source := app.index_source_for(uri)?
	if u64(source.len) > index_max_file_bytes || source.hash() != entry.fingerprint { return none }
	lines := source.split_into_lines()
	occurrences := extract_declaration_occurrences(lines, candidates, app.position_encoding)
	mut methods := []ReceiverMethod{cap: candidates.len}
	for symbol in candidates {
		name := extract_simple_fn_name(symbol.name)
		if !source_declaration_occurrence_is_code(symbol, occurrences[name] or { continue }) {
			continue
		}
		line := symbol.range.start.line
		methods << ReceiverMethod{
			name:      name
			selection: symbol.selection_range
			condition: entry.condition_at(line)
			is_public: lines[line].trim_space().starts_with('pub ')
			detail:    method_completion_from_lines(lines, symbol)
		}
	}
	return methods
}

// A direct field of one known struct has an exact source location. Leave
// promoted fields, ambiguous declarations and incomplete scopes to V.
fn (mut app App) indexed_field_location(uri string, content string, receiver_type string, name string) ?Location {
	if !is_type_name(receiver_type) {
		return none
	}
	dir, type_name, require_public, expected_module := app.receiver_type_scope(uri, content, receiver_type)
	if dir == '' || type_name == '' || expected_module == '' || !os.is_dir(dir) {
		return none
	}
	scan := app.receiver_scan(uri, dir, type_name, require_public, '')
	if scan.scan.dir == '' {
		return none
	}
	mut found := ?Location(none)
	for candidate in scan.uris {
		entry := app.symbol_index[candidate] or { continue }
		if entry.module_name != expected_module {
			continue
		}
		for owner in entry.symbols() {
			if owner.kind != sym_kind_struct || normalize_receiver_type(owner.name) != type_name {
				continue
			}
			if found != none || entry.condition_at(owner.range.start.line) != .none {
				return none
			}
			fields := owner.children.filter(it.kind == sym_kind_field && it.name == name)
			if fields.len != 1 || entry.condition_at(fields[0].range.start.line) != .none {
				return none
			}
			field := fields[0]
			source := app.index_source_for(candidate)?
			if source.hash() != entry.fingerprint {
				return none
			}
			lines, _ := outline_source_lines(source)
			code := mask_source_lines(lines)
			declaration := code[owner.range.start.line] or { return none }
			if require_public && (!declaration.trim_space().starts_with('pub ')
				|| !struct_field_is_public(code, owner, field)) {
				return none
			}
			if field_completion_from_symbol(lines, code, field) == none
				|| embedded_struct_type(code[field.range.start.line]) != '' {
				return none
			}
			occ := extract_declaration_occurrences(lines, fields, app.position_encoding)
			if !source_declaration_occurrence_is_code(field, occ[name] or { return none }) {
				return none
			}
			found = Location{ uri: candidate, range: field.selection_range }
		}
	}
	return found
}

fn struct_field_is_public(lines []string, struct_symbol DocumentSymbol, field_symbol DocumentSymbol) bool {
	start_line := struct_symbol.range.start.line + 1
	end_line := field_symbol.range.start.line
	if start_line < 0 || end_line < start_line || end_line >= lines.len {
		return false
	}
	mut is_public := false
	for line_idx in start_line .. end_line + 1 {
		access_label := lines[line_idx].trim_space()
		if access_label == 'pub:' || access_label == 'pub mut:' {
			is_public = true
		} else if access_label in ['mut:', 'private:', '__global:'] {
			is_public = false
		}
	}
	return is_public
}

fn field_completion_from_symbol(lines []string, code_lines []string, symbol DocumentSymbol) ?Detail {
	line_idx := symbol.range.start.line
	if line_idx < 0 || line_idx >= lines.len || line_idx >= code_lines.len {
		return none
	}
	if !is_valid_v_identifier_name(symbol.name) {
		return none
	}
	code := code_lines[line_idx].trim_space()
	if code.starts_with('@[') || first_word(code) != symbol.name {
		return none
	}
	return Detail{
		kind:   5 // CompletionItemKind.Field
		label:  symbol.name
		detail: lines[line_idx].trim_space()
	}
}

fn embedded_struct_type(code_line string) string {
	fields := code_line.trim_space().fields()
	if fields.len == 0 || (fields.len > 1 && !fields[1].starts_with('@[')) {
		return ''
	}
	type_name := normalize_receiver_type(fields[0]).all_after_last('.')
	if type_name == '' || !(type_name[0] >= `A` && type_name[0] <= `Z`) {
		return ''
	}
	return fields[0]
}

fn qualify_embedded_receiver_type(receiver_type string, embedded_type string) string {
	embedded := normalize_receiver_type(embedded_type)
	if embedded.contains('.') {
		return embedded
	}
	parent := normalize_receiver_type(receiver_type)
	if parent.contains('.') {
		return '${parent.all_before_last('.')}.${embedded}'
	}
	return embedded
}

fn struct_field_source_type(code_line string, field_name string) string {
	code := code_line.trim_space()
	if field_name == '' || first_word(code) != field_name {
		return ''
	}
	return type_after_identifier(code, field_name)
}

// canonical_field_receiver_type translates a field's source type into a type
// that receiver_type_scope can resolve from the requesting file. Imported
// aliases belong to the struct's declaration file, not necessarily the caller.
fn canonical_field_receiver_type(parent_receiver_type string, field_source_type string, receiver_imports map[string]string, declaration_imports map[string]string) string {
	source_type := member_receiver_type(field_source_type)
	if source_type != '' && !is_type_name(source_type.all_before('[')) {
		// Builtin and composite types (`int`, `[]Point`, `map[string]int`) only need
		// their element named from the requesting file.
		return qualify_member_type(source_type, parent_receiver_type)
	}
	field_type := normalize_receiver_type(field_source_type)
	if field_type == '' {
		return ''
	}
	field_name := field_type.all_after_last('.')
	if field_name == '' || !(field_name[0] >= `A` && field_name[0] <= `Z`) {
		return ''
	}
	if field_type.contains('.') {
		qualifier := field_type.all_before_last('.')
		module_path := declaration_imports[qualifier] or { qualifier }
		return '${module_path}.${field_name}'
	}
	parent_type := normalize_receiver_type(parent_receiver_type)
	if parent_type.contains('.') {
		qualifier := parent_type.all_before_last('.')
		module_path := receiver_imports[qualifier] or { qualifier }
		return '${module_path}.${field_type}'
	}
	return field_type
}

fn (mut app App) indexed_struct_field_completions(uri string, content string, receiver_type string) IndexedCompletionResult {
	mut visited := map[string]bool{}
	return app.indexed_struct_field_completions_visited(uri, content, receiver_type, mut visited)
}

fn (mut app App) indexed_struct_field_completions_visited(uri string, content string, receiver_type string, mut visited map[string]bool) IndexedCompletionResult {
	dir, type_name, require_public, expected_module := app.receiver_type_scope(uri, content, receiver_type)
	if dir == '' || type_name == '' || expected_module == '' || !os.is_dir(dir) {
		return IndexedCompletionResult{}
	}
	normalized_dir := normalized_index_path(dir)
	visited_key := '${normalized_dir}|${expected_module}|${type_name}'
	if visited_key in visited {
		return IndexedCompletionResult{
			resolved_type: true
		}
	}
	visited[visited_key] = true
	receiver_imports := if require_public {
		parse_import_aliases(content)
	} else {
		map[string]string{}
	}
	mut items := []Detail{}
	mut seen_items := map[string]bool{}
	mut embedded_types := []string{}
	mut field_types := map[string]string{}
	mut field_declared_types := map[string]string{}
	mut has_conditional := false
	mut has_unresolved_embedded := false
	mut resolved_type := false
	for indexed_uri in app.receiver_scan(uri, dir, type_name, require_public, '').uris {
		entry := app.symbol_index[indexed_uri] or { continue }
		if entry.module_name != expected_module { continue }
		symbols := entry.symbols()
		if !symbols.any(it.kind == sym_kind_struct && normalize_receiver_type(it.name) == type_name) {
			continue
		}
		source := app.index_source_for(indexed_uri) or { continue }
		source_lines := source.split_into_lines()
		code_lines := mask_source_lines(source_lines)
		declaration_imports := parse_import_aliases(source)
		for symbol in symbols {
			if symbol.kind != sym_kind_struct || normalize_receiver_type(symbol.name) != type_name {
				continue
			}
			if entry.condition_at(symbol.range.start.line) != .none {
				has_conditional = true
				continue
			}
			if require_public && !source_declaration_is_public(indexed_uri, symbol, app) {
				continue
			}
			resolved_type = true
			for field in symbol.children {
				if field.kind != sym_kind_field
					|| (require_public && !struct_field_is_public(code_lines, symbol, field)) {
					continue
				}
				if field.range.start.line >= 0 && field.range.start.line < code_lines.len {
					embedded_source_type := embedded_struct_type(code_lines[field.range.start.line])
					if embedded_source_type != '' {
						embedded_type := qualify_embedded_receiver_type(receiver_type, embedded_source_type)
						if embedded_type !in embedded_types {
							embedded_types << embedded_type
						}
						promoted := app.indexed_struct_field_completions_visited(uri, content, embedded_type, mut visited)
						has_conditional = has_conditional || promoted.use_compiler
						has_unresolved_embedded = has_unresolved_embedded || !promoted.resolved_type
						for promoted_type in promoted.embedded_types {
							if promoted_type !in embedded_types {
								embedded_types << promoted_type
							}
						}
						for detail in promoted.items {
							if detail.label !in seen_items {
								items << detail
								seen_items[detail.label] = true
							}
						}
						for field_name, field_type in promoted.field_types {
							if field_name !in field_types {
								field_types[field_name] = field_type
							}
						}
						for field_name, declared_type in promoted.field_declared_types {
							if field_name !in field_declared_types {
								field_declared_types[field_name] = declared_type
							}
						}
						continue
					}
				}
				if detail := field_completion_from_symbol(source_lines, code_lines, field) {
					if detail.label !in seen_items {
						items << detail
						seen_items[detail.label] = true
					}
					// A field whose declared type is an anonymous inline
					// struct/union body has no indexed top-level type; attribute
					// its type to the body's module-qualified synthetic name so a
					// USE in another file types `owner.field` back to the body.
					if synth := entry.anon_field_types['${type_name}.${field.name}'] {
						field_types[detail.label] = synth
						field_declared_types[detail.label] = synth
						continue
					}
					field_source_type := struct_field_source_type(code_lines[field.range.start.line], field.name)
					field_type := canonical_field_receiver_type(receiver_type, field_source_type,
						receiver_imports, declaration_imports)
					if field_type != '' {
						field_types[detail.label] = field_type
					}
					if field_source_type != '' {
						field_declared_types[detail.label] = field_source_type
					}
				}
			}
		}
	}
	return IndexedCompletionResult{
		items:                items
		use_compiler:         has_conditional || has_unresolved_embedded
		embedded_types:       embedded_types
		field_types:          field_types
		field_declared_types: field_declared_types
		resolved_type:        resolved_type
	}
}

// spawned_thread_type returns `thread T` for a `spawn`/`go` of a function literal
// or call (plain `thread` when it returns nothing), so the handle is not typed as
// the spawned function's return value.
fn (mut app App) spawned_thread_type(uri string, content string, rhs string) ?string {
	trimmed := rhs.trim_space()
	mut spawned := ''
	for keyword in ['spawn ', 'go '] {
		if trimmed.starts_with(keyword) {
			spawned = trimmed[keyword.len..].trim_space()
			break
		}
	}
	if spawned == '' {
		return none
	}
	if spawned.starts_with('fn ') || spawned.starts_with('fn(') {
		return thread_type_for_return(fn_literal_return_type(spawned))
	}
	candidate, is_constructor := callable_or_constructor(spawned)
	if candidate == '' || is_constructor {
		return 'thread'
	}
	return thread_type_for_return(app.function_return_type_raw(uri, content, candidate))
}

fn thread_type_for_return(return_type string) string {
	ret := return_type.trim_space()
	if ret == '' || ret == 'void' {
		return 'thread'
	}
	return 'thread ${ret}'
}

// fn_literal_return_type extracts `T` from `fn (params) T {`; it is empty for
// literals that return nothing.
fn fn_literal_return_type(literal string) string {
	open_idx := literal.index('(') or { return '' }
	close_idx := matching_delimiter(literal, open_idx, `(`, `)`)
	if close_idx < 0 {
		return ''
	}
	after_params := literal[close_idx + 1..]
	body := after_params.index('{') or { return '' }
	return after_params[..body].trim_space()
}

// thread_array_literal_type returns `[]thread` or `[]thread T` for an array of
// thread handles created with a `[]thread T{...}` literal.
fn thread_array_literal_type(rhs string) ?string {
	trimmed := rhs.trim_space()
	if !trimmed.starts_with('[]thread') {
		return none
	}
	brace := trimmed.index('{') or { return none }
	elem := trimmed[2..brace].fields().join(' ')
	if elem != 'thread' && !elem.starts_with('thread ') {
		return none
	}
	return '[]${elem}'
}

// thread_wait_completion offers `wait()` for thread handles and arrays of them,
// which neither the index nor the compiler's `-line-info` completion lists.
fn thread_wait_completion(receiver_type string) ?Detail {
	mut thread_type := receiver_type.trim_space()
	is_array := thread_type.starts_with('[]')
	if is_array {
		thread_type = thread_type[2..]
	}
	if thread_type != 'thread' && !thread_type.starts_with('thread ') {
		return none
	}
	payload := thread_type.all_after('thread').trim_space()
	receiver := if is_array { 'a []${thread_type}' } else { 't ${thread_type}' }
	result := if payload == '' {
		''
	} else if is_array && payload[0] in [`?`, `!`] {
		// Waiting on `[]thread !T` gives `![]T` (and `?[]T` for `?T`).
		' ${payload[..1]}[]${payload[1..]}'
	} else if is_array {
		' []${payload}'
	} else {
		' ${payload}'
	}
	return Detail{
		kind:               2
		label:              'wait'
		detail:             'fn (${receiver}) wait()${result}'
		insert_text:        'wait()'
		insert_text_format: 1
	}
}

// channel_literal_type returns `chan T` for a `chan T{...}` literal.
fn channel_literal_type(rhs string) ?string {
	trimmed := rhs.trim_space()
	if !trimmed.starts_with('chan ') {
		return none
	}
	brace := trimmed.index('{') or { return none }
	channel_type := trimmed[..brace].fields().join(' ')
	if channel_type.len <= 'chan '.len {
		return none
	}
	return channel_type
}

// without_operator_completions drops operator overloads (`+`, `==`, ...), which
// are declared like methods but cannot be called with `.`.
fn without_operator_completions(items []Detail) []Detail {
	return items.filter(it.label.len > 0 && (it.label[0].is_letter() || it.label[0] == `_`))
}

// receiver_literal_type returns the builtin type of a right-hand side that is a
// single complete literal (`5`, `1.5`, `true`, `'x'`, `r'x'`, `` `a` ``), optionally
// followed by a `//` comment, or none. Anything more (`'abc'.len`, `'a' + b`)
// is left to the other inference paths.
fn receiver_literal_type(rhs string) ?string {
	kind, _ := receiver_scalar_literal(rhs.trim_space())?
	return kind
}

fn receiver_scalar_literal(r string) ?(string, int) {
	if r == '' {
		return none
	}
	is_raw := r.len > 1 && r[0] == `r` && r[1] in [`'`, `"`]
	mut literal_type := ''
	mut end := 0
	if r[0] in [`'`, `"`, 96] || is_raw {
		start := if is_raw { 2 } else { 1 }
		quote := r[start - 1]
		mut i := start
		mut closed := false
		for i < r.len {
			if r[i] == `\\` && !is_raw {
				i += 2
				continue
			}
			if r[i] == quote {
				closed = true
				break
			}
			i++
		}
		if !closed {
			return none
		}
		end = i + 1
		literal_type = if quote == 96 { 'rune' } else { 'string' }
	} else {
		for end < r.len && r[end] !in [` `, `\t`] && !r[end..].starts_with('//') {
			end++
		}
		token := r[..end]
		if token in ['true', 'false'] {
			literal_type = 'bool'
		} else {
			numeric := infer_type_from_literal(token)
			if numeric in ['int', 'f64'] && !token.contains_any('()[]{}') {
				literal_type = numeric
			}
		}
		if literal_type == '' {
			return none
		}
	}
	rest := r[end..].trim_space()
	if rest != '' && !rest.starts_with('//') {
		return none
	}
	return literal_type, end
}

// indexed_enum_members lists the values of the enum `type_name` (`Color`, or
// `mod.Color` through an import) as completion items, or none when it does not
// name an indexed enum.
fn (mut app App) indexed_enum_members(uri string, content string, type_name string) ?[]Detail {
	short_name := type_name.all_after_last('.')
	if short_name == '' || !short_name[0].is_capital() {
		return none
	}
	dir, name, _, expected_module := app.receiver_type_scope(uri, content, type_name)
	if dir == '' || name == '' || expected_module == '' || !os.is_dir(dir) {
		return none
	}
	app.ensure_dir_shallow_indexed(dir)
	normalized_dir := normalized_index_path(dir)
	for open_uri, _ in app.open_files {
		if normalized_index_path(os.dir(uri_to_path(open_uri))) == normalized_dir {
			app.reindex_uri(open_uri)
		}
	}
	for indexed_uri in app.indexed_uris_in_dir(dir) {
		entry := app.symbol_index[indexed_uri] or { continue }
		if entry.module_name != expected_module {
			continue
		}
		for symbol in entry.symbols() {
			if symbol.kind == sym_kind_enum && symbol.name == name {
				return symbol.children.filter(it.kind == sym_kind_enum_member).map(Detail{
					kind:   20 // CompletionItemKind.EnumMember
					label:  it.name
					detail: type_name
				})
			}
		}
	}
	return none
}

// enum_value_type returns the enum of a right-hand side like `Color.red`.
fn (mut app App) enum_value_type(uri string, content string, rhs string) ?string {
	r := rhs.trim_space()
	if !r.contains('.') || !r.bytes().all(is_ident_char(it) || it == `.`) {
		return none
	}
	type_name := r.all_before_last('.')
	member := r.all_after_last('.')
	members := app.indexed_enum_members(uri, content, type_name) or { return none }
	if !members.any(it.label == member) {
		return none
	}
	return type_name
}

// shorthand_enum_completions lists the values of the enum expected where a bare
// `.` is typed: a struct field value, after `x = `/`x == `/`x != `, a call
// argument, or a `match` branch.
fn (mut app App) shorthand_enum_completions(uri string, content string, lines []string, position Position) ?[]Detail {
	line := lines[position.line]
	mut member_start := encoded_col_to_byte(line, position.char, app.position_encoding)
	for member_start > 0 && is_ident_char(line[member_start - 1]) {
		member_start--
	}
	dot := member_start - 1
	if dot < 0 || line[dot] != `.` {
		return none
	}
	before := line[..dot].trim_right(' \t')
	enum_type := app.expected_enum_type(uri, content, lines, position, before) or { return none }
	return app.indexed_enum_members(uri, content, enum_type)
}

fn (mut app App) expected_enum_type(uri string, content string, lines []string, position Position, before string) ?string {
	if before.ends_with(':') && !before.ends_with('::') {
		field := trailing_selector(before[..before.len - 1].trim_right(' \t'))
		struct_type := struct_literal_type_before(lines, position.line, before)
		if field != '' && !field.contains('.') && struct_type != '' {
			fields := app.indexed_struct_field_completions(uri, content, struct_type)
			if field_type := fields.field_types[field] {
				return field_type
			}
		}
	}
	for op in ['==', '!=', '='] {
		if before.ends_with(op) {
			if op == '=' && before.len > 1 && before[before.len - 2] in [`:`, `<`, `>`, `+`, `-`,
				`*`, `/`, `%`, `|`, `&`, `^`] {
				break
			}
			left := trailing_selector(before[..before.len - op.len].trim_right(' \t'))
			if left != '' {
				left_type := app.infer_receiver_type_at_position(uri, content, left, position)
				if left_type != '' {
					return left_type
				}
			}
			break
		}
	}
	if help := app.source_signature_fallback(uri, position) {
		if help.signatures.len > 0 && help.active_parameter >= 0
			&& help.active_parameter < help.signatures[0].parameters.len {
			param := help.signatures[0].parameters[help.active_parameter].label.trim_space()
			// The whole type: `chan Color` takes no enum value.
			_, _, declared := parameter_parts(param)
			param_type := declared.trim_left('&?!')
			if param_type != '' {
				return param_type
			}
		}
	}
	if before == '' {
		if subject := enclosing_match_subject(lines, position.line) {
			subject_type := app.infer_receiver_type_at_position(uri, content, subject, position)
			if subject_type != '' {
				return subject_type
			}
		}
	}
	return none
}

// struct_literal_type_before returns `Pixel` when the text before the cursor
// (`before`, on `line_idx`) is inside the braces of a `Pixel{` literal.
fn struct_literal_type_before(lines []string, line_idx int, before string) string {
	mut scan_state := ImportScanState{}
	mut code := []string{cap: line_idx + 1}
	for i in 0 .. line_idx {
		code << source_line_import_code(lines[i], mut scan_state)
	}
	code << source_line_import_code(before, mut scan_state)
	prefix := code.join('\n')
	mut depth := 0
	for col := prefix.len - 1; col >= 0; col-- {
		if prefix[col] == `}` {
			depth++
		} else if prefix[col] == `{` {
			if depth > 0 {
				depth--
				continue
			}
			name := trailing_selector(prefix[..col].trim_right(' \t'))
			short := name.all_after_last('.')
			return if short.len > 0 && short[0].is_capital() { name } else { '' }
		}
	}
	return ''
}

// trailing_selector returns the identifier chain that ends `text` (`b` in
// `if b`, `p.color` in `p.color`).
fn trailing_selector(text string) string {
	mut start := text.len
	for start > 0 && (is_ident_char(text[start - 1]) || text[start - 1] == `.`) {
		start--
	}
	return text[start..].trim_left('.')
}

// enclosing_match_subject returns `x` when `line_idx` is inside the braces of a
// `match x {`, looking upwards for the first brace left open.
fn enclosing_match_subject(lines []string, line_idx int) ?string {
	mut depth := 0
	for i := line_idx - 1; i >= 0; i-- {
		text := lines[i]
		for j := text.len - 1; j >= 0; j-- {
			if text[j] == `}` {
				depth++
			} else if text[j] == `{` {
				if depth > 0 {
					depth--
					continue
				}
				header := text[..j].trim_space()
				idx := header.index('match ') or { return none }
				if idx > 0 && is_ident_char(header[idx - 1]) {
					return none
				}
				subject := header[idx + 'match '.len..].trim_space()
				return if subject == '' { none } else { subject }
			}
		}
	}
	return none
}

// array_literal_type returns `[]int` for `[3, 1, 2]` and `[]string` for
// `[]string{}` or `[]u8{len: 4}`, optionally followed by a `//` comment, or none.
fn array_literal_type(rhs string) ?string {
	r := rhs.trim_space()
	if r.starts_with('[]') {
		brace := r.index('{') or { return none }
		typ := r[..brace].trim_space()
		close := matching_delimiter(r, brace, `{`, `}`)
		if close < 0 || typ.len <= 2 {
			return none
		}
		rest := r[close + 1..].trim_space()
		if (rest != '' && !rest.starts_with('//'))
			|| !typ[2..].bytes().all(is_ident_char(it) || it in [`.`, `[`, `]`, `&`]) {
			return none
		}
		return typ
	}
	if !r.starts_with('[') {
		return none
	}
	close := matching_delimiter(r, 0, `[`, `]`)
	if close < 0 {
		return none
	}
	rest := r[close + 1..].trim_space()
	if rest != '' && !rest.starts_with('//') {
		// `[1, 2]!` is a fixed array, `[1, 2].len` is not the array itself
		return none
	}
	elements := split_top_level_commas(r[1..close])
	if elements.len == 0 {
		return none
	}
	elem := receiver_literal_type(elements[0]) or { return none }
	return '[]${elem}'
}

// array_member_completions lists the members of a `[]T` receiver, typed for `T`.
fn array_member_completions(receiver_type string) []Detail {
	array_type := receiver_type.trim_space()
	if !array_type.starts_with('[]') {
		return []
	}
	return language_member_items(array_type, composite_member_kinds(array_type), false)
}

// parameter_parts splits a parameter as a signature writes it into its modifier,
// its name and its type: `mut buf []u8` is `mut `, `buf` and `[]u8`, and
// `c chan Color` is `c` and `chan Color`. A type can take several words, so the
// first word is only a name when what follows it is the type: a parameter of a
// function type that is one whole type (`thread int`) has no name.
fn parameter_parts(param string) (string, string, string) {
	mut modifier := ''
	mut rest := param.trim_space()
	for word in ['mut ', 'shared '] {
		if rest.starts_with(word) {
			modifier = word
			rest = rest[word.len..].trim_space()
			break
		}
	}
	whole, whole_end := type_at(rest, 0)
	if whole != '' && rest[whole_end..].trim_space() == '' {
		return modifier, '', whole
	}
	mut name_end := 0
	for name_end < rest.len && is_ident_char(rest[name_end]) {
		name_end++
	}
	if name_end == 0 {
		return modifier, '', rest
	}
	typ, _ := type_at(rest, name_end)
	return modifier, rest[..name_end], if typ != '' { typ } else { rest[name_end..].trim_space() }
}

// callback_skeleton builds the simplest function literal of type `fn_type`
// (`fn (int) bool`): its completion label (`fn (x int) bool`) and a snippet
// with the cursor inside the body. Parameters that the type already names
// (`fn (a &int, b &int) int`) keep their names. A generic return type (`U`)
// becomes a placeholder that defaults to `generic_default`.
fn callback_skeleton(fn_type string, generic_default string) ?(string, string) {
	t := fn_type.trim_space()
	if !t.starts_with('fn (') {
		return none
	}
	close := matching_delimiter(t, 'fn '.len, `(`, `)`)
	if close < 0 {
		return none
	}
	param_types := split_top_level_commas(t['fn ('.len..close]).map(it.trim_space()).filter(it != '')
	ret := t[close + 1..].trim_space()
	names := if param_types.len == 1 { ['x'] } else { ['a', 'b', 'c', 'd', 'e', 'f'] }
	mut params := []string{cap: param_types.len}
	for i, param_type in param_types {
		modifier, param_name, typ := parameter_parts(param_type)
		if param_name != '' {
			params << param_type
		} else {
			name := if i < names.len { names[i] } else { 'p${i}' }
			params << '${modifier}${name} ${typ}'
		}
	}
	signature := 'fn (${params.join(', ')})'
	label := if ret == '' { signature } else { '${signature} ${ret}' }
	ret_snippet := if ret == '' {
		''
	} else if ret.len == 1 && ret[0].is_capital() && generic_default != '' {
		' \${1:${generic_default}}'
	} else {
		' ${ret}'
	}
	return label, '${signature}${ret_snippet} {\n\t\$0\n}'
}

// callback_argument_completions offers, when the cursor is on an empty argument
// whose parameter is a function (`nums.filter(|)`, `apply(|)`), the simplest
// function of that type, ranked first.
fn (mut app App) callback_argument_completions(uri string, content string, lines []string, position Position) []Detail {
	line := lines[position.line]
	mut arg_start := encoded_col_to_byte(line, position.char, app.position_encoding)
	for arg_start > 0 && line[arg_start - 1] in [` `, `\t`] {
		arg_start--
	}
	if arg_start == 0 || line[arg_start - 1] !in [`(`, `,`] {
		return []
	}
	mut depth := 0
	mut arg_index := 0
	mut open := -1
	for j := arg_start - 1; j >= 0; j-- {
		c := line[j]
		if c in [`)`, `]`, `}`] {
			depth++
		} else if c in [`(`, `[`, `{`] {
			if depth > 0 {
				depth--
				continue
			}
			if c == `(` {
				open = j
			}
			break
		} else if c == `,` && depth == 0 {
			arg_index++
		}
	}
	if open <= 0 {
		return []
	}
	callee := trailing_selector(line[..open].trim_right(' \t'))
	if callee == '' {
		return []
	}
	mut fn_type := ''
	mut generic_default := ''
	if callee.contains('.') {
		receiver_type := app.infer_receiver_type_at_position(uri, content, callee.all_before_last('.'),
			position)
		method := callee.all_after_last('.')
		for item in array_member_completions(receiver_type) {
			if item.kind != 2 || item.label != method {
				continue
			}
			params_open := item.detail.index('${method}(') or { break } + method.len
			params_close := matching_delimiter(item.detail, params_open, `(`, `)`)
			if params_close < 0 {
				break
			}
			parts := split_top_level_commas(item.detail[params_open + 1..params_close])
			if arg_index < parts.len {
				fn_type = parts[arg_index].trim_space().all_after(' ')
				generic_default = receiver_type.trim_space()[2..]
			}
			break
		}
	}
	if fn_type == '' {
		if help := app.source_signature_fallback(uri, position) {
			if help.signatures.len > 0 && help.active_parameter >= 0
				&& help.active_parameter < help.signatures[0].parameters.len {
				fn_type = help.signatures[0].parameters[help.active_parameter].label.trim_space().all_after(' ')
			}
		}
	}
	label, skeleton := callback_skeleton(fn_type, generic_default) or { return [] }
	return [
		Detail{
			kind:               15 // CompletionItemKind.Snippet
			label:              label
			detail:             'function literal'
			sort_text:          '0'
			insert_text:        skeleton
			insert_text_format: 2
		},
	]
}

fn (mut app App) indexed_receiver_completions(uri string, content string, receiver string, use_position Position) IndexedCompletionResult {
	receiver_type := app.expression_type(uri, content, receiver, use_position)
	if receiver_type == '' {
		return IndexedCompletionResult{
			use_compiler: true
		}
	}
	return app.type_members(uri, content, receiver_type)
}

struct ImportedModuleBinding {
	alias       string
	module_path string
}

// get_word_before_dot returns the identifier immediately before a '.' character.
// `dot_col` is the character index of the dot itself (in `enc` units).
fn get_word_before_dot(line string, dot_col int, enc PositionEncoding) string {
	if line == '' || dot_col < 0 {
		return ''
	}
	dot_byte := encoded_col_to_byte(line, dot_col, enc)
	if dot_byte >= line.len || line[dot_byte] != `.` {
		return ''
	}
	if dot_byte == 0 || !is_ident_char(line[dot_byte - 1]) {
		return ''
	}
	mut start := dot_byte - 1
	for start > 0 && is_ident_char(line[start - 1]) {
		start--
	}
	return line[start..dot_byte]
}

// parse_import_aliases returns alias -> module path for V import statements.
// Examples: `import os` => os -> os, `import net.http` => http -> net.http,
// `import net.http as nh` => nh -> net.http. Grouped imports are supported too.
fn parse_import_aliases(content string) map[string]string {
	mut aliases := map[string]string{}
	for binding in parse_import_bindings(content) {
		if binding.alias != '' && binding.module_path != '' {
			aliases[binding.alias] = binding.module_path
		}
	}
	return aliases
}

struct ImportInterpolationState {
	quote u8
mut:
	brace_depth int
}

struct ImportScanState {
mut:
	block_comment_depth int
	quote               u8
	raw_string          bool
	interpolations      []ImportInterpolationState
	prev_trailer        int
}

fn source_line_import_code(line string, mut state ImportScanState) string {
	// Ordinary lines need no masking. Keep the preceding delimiter for lifetime
	// recognition on the next line, including across blank lines.
	if state.quote == 0 && state.block_comment_depth == 0 && state.interpolations.len == 0 {
		mut plain := true
		mut trailer := -1
		for i, c in line {
			if c == `/` && i + 1 < line.len && line[i + 1] == `/` {
				if trailer >= 0 { state.prev_trailer = trailer }
				return line[..i]
			}
			if c == `/` || c == 39 || c == 34 || c == 96 {
				plain = false
				break
			}
			if !c.is_space() { trailer = int(c) }
		}
		if plain {
			if trailer >= 0 { state.prev_trailer = trailer }
			return line
		}
	}
	mut code := []u8{cap: line.len}
	mut col := 0
	for col < line.len {
		if state.block_comment_depth > 0 {
			if col + 1 < line.len && line[col] == `/` && line[col + 1] == `*` {
				state.block_comment_depth++
				col += 2
				continue
			}
			if col + 1 < line.len && line[col] == `*` && line[col + 1] == `/` {
				state.block_comment_depth--
				code << ` `
				col += 2
				continue
			}
			col++
			continue
		}
		if state.quote != 0 {
			if !state.raw_string && line[col] == `\\` && col + 1 < line.len {
				col += 2
				continue
			}
			if !state.raw_string && line[col] == `$` && col + 1 < line.len
				&& line[col + 1] == `{` {
				state.interpolations << ImportInterpolationState{
					quote: state.quote
				}
				state.quote = 0
				code << ` `
				col += 2
				continue
			}
			if line[col] == state.quote {
				state.quote = 0
				state.raw_string = false
				code << ` `
			}
			col++
			continue
		}
		if col + 1 < line.len && line[col] == `/` && line[col + 1] == `/` {
			break
		}
		if col + 1 < line.len && line[col] == `/` && line[col + 1] == `*` {
			state.block_comment_depth = 1
			code << ` `
			col += 2
			continue
		}
		if line[col] == `{` && state.interpolations.len > 0 {
			last := state.interpolations.len - 1
			state.interpolations[last].brace_depth++
			code << line[col]
			col++
			continue
		}
		if line[col] == `}` && state.interpolations.len > 0 {
			last := state.interpolations.len - 1
			if state.interpolations[last].brace_depth == 0 {
				interpolation := state.interpolations.pop()
				state.quote = interpolation.quote
				state.raw_string = false
				code << ` `
			} else {
				state.interpolations[last].brace_depth--
				code << line[col]
			}
			col++
			continue
		}
		// Keep lifetime annotations visible; they are type syntax, not strings.
		// Only the current line is scanned, so a `'` opening a continuation
		// line falls back to the previous line's trailing delimiter.
		if line[col] == `'` {
			mut prev_nonspace := previous_nonspace_byte(line, col)
			if prev_nonspace == 0 {
				prev_nonspace = state.prev_trailer
			}
			_, life_end := lifetime_at(line, col, prev_nonspace)
			if life_end > col {
				for k in col .. life_end {
					code << line[k]
				}
				col = life_end
				continue
			}
		}
		if line[col] == `r` && col + 1 < line.len
			&& (line[col + 1] == `"` || line[col + 1] == `'`) {
			state.quote = line[col + 1]
			state.raw_string = true
			code << ` `
			col += 2
			continue
		}
		if line[col] == `"` || line[col] == `'` || line[col] == 96 {
			state.quote = line[col]
			state.raw_string = false
			code << ` `
			col++
			continue
		}
		code << line[col]
		col++
	}
	trailer := line_trailer_byte(line)
	if trailer >= 0 {
		state.prev_trailer = trailer
	}
	return code.bytestr()
}

fn source_code_lines(content string) []string {
	return mask_source_lines(content.split_into_lines())
}

fn mask_source_lines(raw_lines []string) []string {
	// Reserve once: repeated array growth fragmented the Windows GC heap
	// while indexing the compiler's many large source files.
	mut lines := []string{cap: raw_lines.len}
	mut scan_state := ImportScanState{}
	for raw_line in raw_lines {
		lines << source_line_import_code(raw_line, mut scan_state)
	}
	return lines
}

fn parse_import_binding(text string) ?ImportedModuleBinding {
	parts := text.fields()
	if parts.len == 0 {
		return none
	}
	module_path := parts[0]
	if module_path == '' {
		return none
	}
	mut alias := ''
	if parts.len >= 3 && parts[1] == 'as' {
		alias = parts[2]
	} else {
		module_parts := module_path.split('.')
		if module_parts.len > 0 {
			alias = module_parts.last()
		}
	}
	if alias == '' {
		return none
	}
	return ImportedModuleBinding{
		alias:       alias
		module_path: module_path
	}
}

fn parse_import_bindings(content string) []ImportedModuleBinding {
	return parse_import_bindings_in_lines(content.split_into_lines())
}

fn parse_import_bindings_in_lines(lines []string) []ImportedModuleBinding {
	mut bindings := []ImportedModuleBinding{}
	mut scan_state := ImportScanState{}
	mut in_import_block := false
	for raw_line in lines {
		line := source_line_import_code(raw_line, mut scan_state)
		trimmed := line.trim_space()
		if in_import_block {
			if trimmed.starts_with(')') {
				in_import_block = false
				continue
			}
			if binding := parse_import_binding(trimmed) {
				bindings << binding
			}
			continue
		}
		if !trimmed.starts_with('import ') {
			continue
		}
		rest := trimmed[7..].trim_space()
		if rest == '(' {
			in_import_block = true
			continue
		}
		if binding := parse_import_binding(rest) {
			bindings << binding
		}
	}
	return bindings
}

fn (mut app App) get_imported_module_member_completions(module_path string, work_dir string) IndexedModuleCompletionResult {
	mut items := []Detail{}
	module_dir := app.resolve_indexed_import_module_dir(module_path, work_dir)
	if module_dir == '' {
		return IndexedModuleCompletionResult{
			use_compiler: true
		}
	}
	app.ensure_dir_shallow_indexed(module_dir)
	normalized_dir := normalized_index_path(module_dir)
	for open_uri, _ in app.open_files {
		if normalized_index_path(os.dir(uri_to_path(open_uri))) == normalized_dir {
			app.reindex_uri(open_uri)
		}
	}
	active_names := app.active_indexed_source_file_names(module_dir, '')
	expected_module := module_path.all_after_last('.')
	mut seen_labels := map[string]bool{}
	mut conditional_labels := []GuardedCompletion{}
	for indexed_uri in app.indexed_uris_in_dir(module_dir) {
		entry := app.symbol_index[indexed_uri] or { continue }
		if os.file_name(uri_to_path(indexed_uri)) !in active_names || entry.module_name != expected_module {
			continue
		}
		if entry.has_conditional_public_completions {
			if entry.conditional_labels.len == 0 {
				conditional_labels << GuardedCompletion{}
			} else {
				conditional_labels << entry.conditional_labels
			}
		}
		for item in entry.module_completions {
			if !item.is_public || item.label in seen_labels {
				continue
			}
			seen_labels[item.label] = true
			items << item.to_detail()
		}
	}
	return IndexedModuleCompletionResult{
		items:              items
		conditional_labels: conditional_labels
		use_compiler:       conditional_labels.len > 0 || items.len == 0
	}
}

fn resolve_import_module_dir(module_path string, work_dir string) string {
	rel := module_path.replace('.', os.path_separator)
	vlib_dir := os.join_path(find_v_dir(), 'vlib', rel)
	if os.is_dir(vlib_dir) {
		return vlib_dir
	}
	if work_dir != '' {
		local_dir := os.join_path(work_dir, rel)
		if os.is_dir(local_dir) {
			return local_dir
		}
	}
	return ''
}

fn (app &App) workspace_root_containing(path string) string {
	normalized_path := path.replace('\\', '/')
	mut best_root := ''
	mut best_len := 0
	for root in app.workspace_roots {
		normalized_root := root.replace('\\', '/')
		if path_is_within(normalized_path, normalized_root) && normalized_root.len > best_len {
			best_root = root
			best_len = normalized_root.len
		}
	}
	return best_root
}

// resolve_indexed_import_module_dir prefers modules in the requesting file's
// active project or workspace root over the V installation used to launch VLS.
// Unrelated workspace folders are not compiler import roots and must not affect
// indexed resolution.
fn (app &App) resolve_indexed_import_module_dir(module_path string, work_dir string) string {
	rel := module_path.replace('.', os.path_separator)
	mut root := find_project_root(work_dir)
	if root == '' || root == '/' {
		root = app.workspace_root_containing(work_dir)
	}
	if root != '' && root != '/' {
		for candidate in [os.join_path(root, rel), os.join_path(root, 'vlib', rel)] {
			if os.is_dir(candidate) {
				return candidate
			}
		}
	}
	if work_dir != '' {
		source_relative_dir := os.join_path(work_dir, rel)
		if os.is_dir(source_relative_dir) {
			return source_relative_dir
		}
	}
	found := resolve_import_module_dir(module_path, work_dir)
	if found != '' {
		return found
	}
	// Packages installed with `v install`.
	for vmodules in os.vmodules_paths() {
		installed := os.join_path(vmodules, rel)
		if os.is_dir(installed) {
			return installed
		}
	}
	return ''
}

fn module_type_completion_name(declaration string) string {
	name := first_word(declaration)
	return name.all_before('[')
}

fn module_completion_declaration(line string, public_only bool) bool {
	is_public := line.starts_with('pub ')
	if public_only && !is_public {
		return false
	}
	declaration := if is_public { line[4..] } else { line }
	if declaration.starts_with('fn ') {
		return !declaration[3..].trim_space().starts_with('(')
	}
	return declaration == '__global (' || declaration.starts_with('const ')
		|| declaration.starts_with('struct ')
		|| declaration.starts_with('union ') || declaration.starts_with('enum ')
		|| declaration.starts_with('interface ') || declaration.starts_with('type ')
}

fn const_block_assignment_name(line string) string {
	mut delimiter_depth := 0
	for index, c in line {
		match c {
			`(`, `[`, `{` { delimiter_depth++ }
			`)`, `]`, `}` {
				if delimiter_depth > 0 {
					delimiter_depth--
				}
			}
			`=` {
				if delimiter_depth == 0 {
					name := line[..index].trim_space()
					return if is_valid_v_identifier_name(name) { name } else { '' }
				}
			}
			else {}
		}
	}
	return ''
}

fn update_expression_delimiter_depth(line string, initial_depth int) int {
	mut depth := initial_depth
	for c in line {
		if c in [`(`, `[`, `{`] {
			depth++
		} else if c in [`)`, `]`, `}`] && depth > 0 {
			depth--
		}
	}
	return depth
}

enum CompileTimeCondition as u8 {
	none
	attribute
	block
}

// conditional_lines_from_masked derives `$if` guards from already-masked code
// lines. Index building masks a file once for symbols and completions; passing
// those lines here avoids a second split and a second full mask pass per file.
fn conditional_lines_from_masked(lines []string) []CompileTimeCondition {
	mut result := []CompileTimeCondition{len: lines.len}
	mut brace_depth := 0
	mut conditional_depths := []int{}
	mut pending_conditional_block := false
	mut pending_conditional_attribute := false
	mut attribute_depth := 0
	mut attribute_content := []u8{}
	for line_idx, line in lines {
		result[line_idx] = if conditional_depths.len > 0 {
			.block
		} else if pending_conditional_attribute {
			.attribute
		} else {
			.none
		}
		mut col := 0
		for col < line.len {
			if attribute_depth == 0 && col + 1 < line.len && line[col] == `@`
				&& line[col + 1] == `[` {
				attribute_depth = 1
				attribute_content = []u8{}
				col += 2
				continue
			}
			if attribute_depth > 0 {
				if line[col] == `[` {
					attribute_depth++
					attribute_content << line[col]
				} else if line[col] == `]` {
					attribute_depth--
					if attribute_depth == 0 {
						if source_attribute_content_is_conditional(attribute_content.bytestr()) {
							pending_conditional_attribute = true
						}
					} else {
						attribute_content << line[col]
					}
				} else {
					attribute_content << line[col]
				}
				col++
				continue
			}
			if line[col] == `$` {
				directive_len := if line[col..].starts_with('\$if') {
					3
				} else if line[col..].starts_with('\$else') {
					5
				} else {
					0
				}
				if directive_len > 0 && (col + directive_len == line.len
					|| !is_ident_char(line[col + directive_len])) {
					pending_conditional_block = true
					col += directive_len
					continue
				}
			}
			if line[col] == `{` {
				brace_depth++
				if pending_conditional_block {
					conditional_depths << brace_depth
					pending_conditional_block = false
					result[line_idx] = .block
				}
			} else if line[col] == `}` {
				if conditional_depths.len > 0 && conditional_depths.last() == brace_depth {
					conditional_depths.delete_last()
				}
				if brace_depth > 0 {
					brace_depth--
				}
			} else if line[col] !in [` `, `\t`, `\r`] && pending_conditional_attribute {
				if result[line_idx] == .none {
					result[line_idx] = .attribute
				}
				pending_conditional_attribute = false
			}
			col++
		}
		if attribute_depth > 0 {
			attribute_content << `\n`
		}
	}
	return result
}

fn parse_module_member_completions_from_lines(lines []string, conditional_lines []CompileTimeCondition, public_only bool) ParsedModuleCompletionIndex {
	mut items := []IndexedCompletion{}
	mut has_conditional := false
	mut has_conditional_public := false
	mut conditional_labels := []GuardedCompletion{}
	mut disabled_depth := 0
	mut in_const_block := false
	mut const_block_public := false
	mut const_expression_depth := 0
	mut in_global_block := false
	mut global_expression_depth := 0
	for line_idx, line in lines {
		trimmed := line.trim_space()
		if trimmed == '' || trimmed.starts_with('//') {
			continue
		}
		if disabled_depth > 0 {
			for c in trimmed {
				if c == `{` { disabled_depth++ }
				if c == `}` {
					disabled_depth--
					if disabled_depth == 0 { break }
				}
			}
		} else if conditional_lines[line_idx] == .block && disabled_host_branch(trimmed) {
			disabled_depth = 1
		}
		if conditional_lines[line_idx] != .none {
			if module_completion_declaration(trimmed, public_only) {
				// A group or an incomplete header can introduce unknown names.
				// An empty label conservatively requires compiler assistance.
				header := trimmed.trim_string_left('pub ').all_after(' ').trim_space()
				label := first_word(header).all_before('(').all_before('[').all_before('=')
				conditional_labels << GuardedCompletion{label, disabled_depth > 0}
				has_conditional = true
				if trimmed.starts_with('pub ') {
					has_conditional_public = true
				}
			}
			continue
		}
		if trimmed == '__global (' {
			in_global_block = true
			global_expression_depth = 0
			continue
		}
		if in_global_block {
			if global_expression_depth == 0 && trimmed == ')' {
				in_global_block = false
				continue
			}
			if global_expression_depth == 0 {
				mut gname := first_word(trimmed)
				global_is_pub := gname == 'pub'
				if global_is_pub {
					gname = first_word((trimmed[3..]).trim_space())
				}
				if !public_only || global_is_pub {
					if is_valid_v_identifier_name(gname) {
						items << IndexedCompletion{
							kind:   6 // CompletionItemKind.Variable
							label:  gname
							detail: '__global'
						}
					}
				}
			}
			global_expression_depth = update_expression_delimiter_depth(trimmed, global_expression_depth)
			continue
		}
		if trimmed == 'const (' || trimmed == 'pub const (' {
			in_const_block = true
			const_block_public = trimmed.starts_with('pub ')
			const_expression_depth = 0
			continue
		}
		if in_const_block {
			if const_expression_depth == 0 && trimmed == ')' {
				in_const_block = false
				const_block_public = false
				continue
			}
			if const_expression_depth == 0 {
				name := const_block_assignment_name(trimmed)
				if name != '' && (!public_only || const_block_public) {
					items << IndexedCompletion{
						is_public: const_block_public
						kind:      21 // CompletionItemKind.Constant
						label:     name
						detail:    if const_block_public { 'pub const' } else { 'const' }
					}
				}
			}
			const_expression_depth = update_expression_delimiter_depth(trimmed, const_expression_depth)
			continue
		}
		is_public := trimmed.starts_with('pub ')
		if public_only && !is_public {
			continue
		}
		declaration := if is_public { trimmed[4..] } else { trimmed }
		if declaration.starts_with('fn ') {
			complete_declaration := complete_function_signature(lines, line_idx, declaration)
			after_fn := complete_declaration[3..]
			if after_fn.starts_with('(') {
				continue
			}
			paren_idx := after_fn.index('(') or { continue }
			raw_fn_name := after_fn[..paren_idx].trim_space()
			fn_name := raw_fn_name.all_before('[')
			if fn_name == '' || fn_name.contains(' ') {
				continue
			}
			detail_str := '${if is_public { 'pub ' } else { '' }}${complete_declaration}'.all_before('{').trim_space()
			insert := build_fn_snippet(fn_name, after_fn[paren_idx..])
			items << IndexedCompletion{
				is_public: is_public
				kind:      3 // CompletionItemKind.Function
				label:     fn_name
				detail:    detail_str
				insert:    insert
			}
			continue
		}
		if declaration.starts_with('const ') {
			name := extract_const_name(declaration[6..])
			if name != '' {
				items << IndexedCompletion{
					is_public: is_public
					kind:      21
					label:     name
					detail:    trimmed.all_before('=').trim_space()
				}
			}
			continue
		}
		if declaration.starts_with('struct ') {
			name := module_type_completion_name(declaration[7..])
			if name != '' {
				items << IndexedCompletion{
					is_public: is_public
					kind:      22 // CompletionItemKind.Struct
					label:     name
					detail:    trimmed.all_before('{').trim_space()
				}
			}
			continue
		}
		if declaration.starts_with('union ') {
			name := module_type_completion_name(declaration[6..])
			if name != '' {
				items << IndexedCompletion{
					is_public: is_public
					kind:      22 // CompletionItemKind.Struct
					label:     name
					detail:    trimmed.all_before('{').trim_space()
				}
			}
			continue
		}
		if declaration.starts_with('enum ') {
			name := module_type_completion_name(declaration[5..])
			if name != '' {
				items << IndexedCompletion{
					is_public: is_public
					kind:      13 // CompletionItemKind.Enum
					label:     name
					detail:    trimmed.all_before('{').trim_space()
				}
			}
			continue
		}
		if declaration.starts_with('interface ') {
			name := module_type_completion_name(declaration[10..])
			if name != '' {
				items << IndexedCompletion{
					is_public: is_public
					kind:      8 // CompletionItemKind.Interface
					label:     name
					detail:    trimmed.all_before('{').trim_space()
				}
			}
			continue
		}
		if declaration.starts_with('type ') {
			name := module_type_completion_name(declaration[5..])
			if name != '' {
				items << IndexedCompletion{
					is_public: is_public
					kind:      7 // CompletionItemKind.Class
					label:     name
					detail:    trimmed.all_before('=').trim_space()
				}
			}
		}
	}
	return ParsedModuleCompletionIndex{
		conditional_labels:     conditional_labels
		items:                  items
		has_conditional:        has_conditional
		has_conditional_public: has_conditional_public
	}
}

// on_did_open handles the LSP didOpen notification, loading file content into
// the server state. It returns true when diagnostics were scheduled.
fn (mut app App) on_did_open(request Request) bool {
	params := json2.decode[DidOpenTextDocumentParams](request.params) or {
		$if debug {
			log('Failed to decode DidOpenTextDocumentParams: ${err}')
		}
		return false
	}
	uri := params.text_document.uri
	log('on_did_open: ${uri}')
	mut content := ''
	if text := params.text_document.text {
		// Trust the client-provided in-memory text, including empty-string documents.
		content = text
	} else {
		real_path := uri_to_path(uri)
		content = os.read_file(real_path) or {
			$if debug {
				log('Failed to read file ${real_path}: ${err}')
			}
			return false
		}
	}
	// Load this project's configuration before scheduling checks. Feature
	// switches are resolved per URI, not written to App-wide state.
	_ = app.project_config_for_path(uri_to_path(uri))
	diagnostics_mutation := app.begin_diagnostics_project_schedule(uri)
	app.open_files[uri] = content
	// A file appearing is what the fingerprint's listing memo cannot see by
	// itself, so an opened file retires it (create/delete watcher events do
	// the same for the ones no editor ever opens).
	app.forget_project_files()
	if version := params.text_document.version {
		app.open_files_versions[uri] = version
	}
	app.bump_generation(uri)
	app.diag_cache.delete(uri)
	app.invalidate_index_uri(uri) // re-parse from the buffer on next query
	app.text = content
	$if debug {
		log('STORED CONTENT for uri=${uri}, FILE COUNT: ${app.open_files.len}')
	}
	return app.finish_diagnostics_project_schedule(diagnostics_mutation, uri, content)
}

// on_did_close handles the LSP didClose notification by removing the file from
// tracked state. It also clears the diagnostic cache for the document so stale
// problems do not linger after close (P0-07). The dispatcher publishes an empty
// diagnostic set to clear editor markers.
fn (mut app App) on_did_close(request Request) {
	params := json2.decode[DidCloseTextDocumentParams](request.params) or {
		$if debug {
			log('Failed to decode DidCloseTextDocumentParams: ${err}')
		}
		return
	}
	uri := params.text_document.uri
	is_open := uri in app.open_files
	mut diagnostics_mutation := DiagnosticsProjectMutation{}
	if is_open {
		diagnostics_mutation = app.begin_diagnostics_project_mutation(uri)
	}
	app.cancel_scheduled_diagnostics(uri)
	if is_open {
		app.open_files.delete(uri)
		app.bump_generation(uri)
	}
	app.inlay_hint_cache.delete(uri)
	app.semantic_token_snapshots.delete(uri)
	app.drop_sem_cache(uri)
	if uri in app.open_files_versions {
		app.open_files_versions.delete(uri)
	}
	if uri in app.diag_cache {
		app.diag_cache.delete(uri)
	}
	if is_open {
		app.finish_diagnostics_project_mutation(diagnostics_mutation, uri)
	}
	// The buffer is gone; re-index from disk so the file's symbols remain
	// discoverable with their on-disk content. Remove the client URI alias and
	// retain one stable key so a later canonical watcher event cannot create a
	// duplicate entry for the same physical file.
	disk_path := uri_to_path(uri)
	disk_uri := index_uri_for_path(disk_path, app.open_index_uris_by_path())
	app.drop_index_aliases_for_path(disk_path, disk_uri)
	app.reindex_uri(disk_uri)
}

fn (mut app App) build_diagnostics_notification(uri string, content string) Notification {
	if !app.diagnostics_enabled_for_uri(uri) {
		return Notification{
			method: 'textDocument/publishDiagnostics'
			params: PublishDiagnosticsParams{
				uri:         uri
				version:     if uri in app.open_files_versions {
					?i64(app.open_files_versions[uri])
				} else {
					none
				}
				diagnostics: []
			}
		}
	}
	v_errors := app.run_v_check(uri, content)
	return app.build_diagnostics_notification_for_errors(uri, content, v_errors)
}

// build_diagnostics_notification_for_errors converts already-computed checker
// errors into a publishDiagnostics notification. Splitting the conversion from
// the compiler run lets diagnostics jobs reuse cached errors without spawning
// `v` again, while keeping a single conversion implementation.
fn (mut app App) build_diagnostics_notification_for_errors(uri string, content string, v_errors []JsonError) Notification {
	if !app.diagnostics_enabled {
		return Notification{
			method: 'textDocument/publishDiagnostics'
			params: PublishDiagnosticsParams{
				uri:         uri
				version:     if uri in app.open_files_versions {
					?i64(app.open_files_versions[uri])
				} else {
					none
				}
				diagnostics: []
			}
		}
	}
	log('run_v_check errors:${v_errors}')
	return app.diagnostics_notification_for(uri, content, v_errors)
}

// The editor repaints every diagnostic published for one file, so a file the
// compiler reports hundreds of errors for makes the editor itself slow to
// respond. 100 is far above the handful a cascade produces and above what the
// Problems panel is useful for, while the first ones in position order carry
// the real error the cascade grew from.
const max_published_diagnostics = 100

// diagnostics_notification_for turns the compiler's errors for one file into
// the notification that publishes them.
fn (mut app App) diagnostics_notification_for(uri string, content string, v_errors []JsonError) Notification {
	lines := if v_errors.len > 0 { content.split_into_lines() } else { []string{} }
	mut diagnostics := []LSPDiagnostic{}
	mut seen_positions := map[string]bool{}
	for v_err in v_errors {
		// Include the message and length in the dedup key so two genuinely
		// different diagnostics at the same line/column are both retained
		// (P1-06). Only exact duplicates are dropped.
		pos_key := '${v_err.line_nr}:${v_err.col}:${v_err.len}:${v_err.level}:${v_err.message}'
		if pos_key in seen_positions {
			continue
		}
		seen_positions[pos_key] = true
		// The compiler reports byte columns; re-encode the diagnostic range in
		// the client's negotiated encoding (P0-01).
		diagnostics << app.encode_diagnostic_range(v_error_to_lsp_diagnostic(v_err), lines)
	}
	diagnostics = add_duplicate_diagnostic_related_information(uri, content, diagnostics, app.position_encoding)
	diagnostics = app.supplement_source_inspections(uri, content, diagnostics)
	// Cap what reaches the editor, keeping the first diagnostics in the order
	// the compiler reported them (position order), so a cascade never buries
	// its first, real error under its own fallout. The marker is appended so
	// the truncation is visible instead of silently hiding diagnostics; the
	// dedup above already ran, so `trimmed` counts real diagnostics.
	if diagnostics.len > max_published_diagnostics {
		trimmed := diagnostics.len - max_published_diagnostics
		diagnostics.trim(max_published_diagnostics)
		diagnostics << LSPDiagnostic{
			range:    LSPRange{
				start: Position{
					line: 0
					char: 0
				}
				end:   Position{
					line: 0
					char: 0
				}
			}
			message:  '... and ${trimmed} more'
			severity: 3 // information
			source:   none
			code:     none
			tags:     none
		}
	}
	pd_params := PublishDiagnosticsParams{
		uri:         uri
		version:     if uri in app.open_files_versions {
			?i64(app.open_files_versions[uri])
		} else {
			none
		}
		diagnostics: diagnostics
	}
	return Notification{
		method: 'textDocument/publishDiagnostics'
		params: pd_params
	}
}

// Returns instant red wavy errors
fn (mut app App) on_did_change(request Request) ?Notification {
	params := json2.decode[DidChangeTextDocumentParams](request.params) or {
		log('Failed to decode DidChangeTextDocumentParams: ${err}')
		return none
	}
	return app.apply_document_changes(params)
}

fn (mut app App) apply_document_changes(params DidChangeTextDocumentParams) ?Notification {
	log('on did change(len=${params.content_changes.len})')
	if params.content_changes.len == 0 {
		log('on_did_change() no params')
		return none
	}
	uri := params.text_document.uri
	// Enforce monotonic versions: reject stale or out-of-order changes so an
	// old buffer state can never overwrite newer text (P0-07).
	if new_version := params.text_document.version {
		if old_version := app.open_files_versions[uri] {
			if new_version <= old_version {
				log('on_did_change: ignoring stale version ${new_version} <= ${old_version} for ${uri}')
				return none
			}
		}
	}
	is_open := uri in app.open_files
	mut content := app.open_files[uri] or { '' }
	for change in params.content_changes {
		if change.range != none {
			// Incremental change. If the document was never opened we have no
			// base text to apply the edit against; applying it against '' would
			// silently corrupt state, so require a full-text sync instead.
			if !is_open {
				log('on_did_change: incremental change for unopened document ${uri}; ignoring (client should re-sync)')
				return none
			}
			rng := change.range or {
				$if debug {
					log('Skipping malformed incremental change with missing range')
				}
				continue
			}

			// An invalid range must not be silently dropped while the version is
			// advanced (that desynchronizes the buffer). Refuse the whole change
			// and keep the last-good content and version (P0-07).
			if !incremental_change_is_valid(content, rng, app.position_encoding) {
				log('on_did_change: invalid incremental range for ${uri}; refusing change without advancing version')
				return none
			}
			content = apply_incremental_change(content, rng, change.text, app.position_encoding)
		} else {
			// Full text replacement.
			content = change.text
		}
	}
	// Invalidate every diagnostic snapshot for this project before publishing
	// the new buffer state. Replacements are built after the mutation below.
	diagnostics_mutation := app.begin_diagnostics_project_schedule(uri)
	app.text = content
	app.open_files[uri] = content // Update tracked file
	// The buffer changed, so the check result cached for the old content no
	// longer describes it: drop it rather than letting a pull re-serve fixed
	// errors until the new check publishes. The scheduler entry for the same
	// document is dropped by the mutation above.
	app.diag_cache.delete(uri)
	if version := params.text_document.version {
		app.open_files_versions[uri] = version
	}
	app.bump_generation(uri)
	app.invalidate_index_uri(uri) // symbols re-parsed lazily on next query
	// Item 3: maintain the document model off the request path. `content` is the
	// post-edit buffer; schedule a debounced background lex+facts+classify so the
	// next semantic-token/facts request reads a warm model instead of re-deriving
	// it synchronously. It mirrors the diagnostics scheduler's cadence (debounce
	// + generation cancel) and is a no-op when no scheduler is installed.
	app.schedule_sem_model(uri, content)
	if app.finish_diagnostics_project_schedule(diagnostics_mutation, uri, content) {
		return none
	}
	notification := app.build_diagnostics_notification(uri, content)
	$if debug {
		log('returning notification: ${notification}')
	}
	return notification
}

// encode_diagnostic_range re-encodes a diagnostic's byte-based character
// offsets (as produced from compiler output) into the client's negotiated
// position encoding, using the document `lines`.
fn (app &App) encode_diagnostic_range(diag LSPDiagnostic, lines []string) LSPDiagnostic {
	start_line := diag.range.start.line
	end_line := diag.range.end.line
	start_char := if start_line >= 0 && start_line < lines.len {
		byte_to_encoded_col(lines[start_line], diag.range.start.char, app.position_encoding)
	} else {
		diag.range.start.char
	}
	end_char := if end_line >= 0 && end_line < lines.len {
		byte_to_encoded_col(lines[end_line], diag.range.end.char, app.position_encoding)
	} else {
		diag.range.end.char
	}
	return LSPDiagnostic{
		...diag
		range: LSPRange{
			start: Position{
				line: start_line
				char: start_char
			}
			end:   Position{
				line: end_line
				char: end_char
			}
		}
	}
}

// on_did_save handles didSave by re-running diagnostics for the saved document.
fn (mut app App) on_did_save(request Request) ?Notification {
	params := json2.decode[DidSaveTextDocumentParams](request.params) or {
		$if debug {
			log('Failed to decode DidSaveTextDocumentParams: ${err}')
		}
		return none
	}
	uri := params.text_document.uri
	// A valid empty open buffer ('') must not be confused with an absent
	// document. Only fall back to didSave text / disk when the document is not
	// tracked as open (P0-07 item 6). When the client includes save text and
	// the document is open, prefer the client's text as the new source of truth.
	mut content := ''
	mut diagnostics_mutation := DiagnosticsProjectMutation{}
	if existing := app.open_files[uri] {
		content = existing
		if text := params.text {
			content = text
			diagnostics_mutation = app.begin_diagnostics_project_schedule(uri)
			app.open_files[uri] = text
			app.text = text
			app.bump_generation(uri)
			app.diag_cache.delete(uri)
			app.invalidate_index_uri(uri)
		}
	} else {
		// didSave for a document that is NOT open. Do not insert it into
		// open_files — that would leave it logically open (and editor-owned)
		// forever. Just compute diagnostics from the saved text or, failing that,
		// the on-disk content.
		if text := params.text {
			content = text
		} else {
			real_path := uri_to_path(uri)
			content = os.read_file(real_path) or {
				$if debug {
					log('on_did_save: failed to read file ${real_path}: ${err}')
				}
				return none
			}
		}
	}
	// The copy of this program is built and synced now rather than by the next
	// question, which would otherwise pay for it; the check below reuses it.
	app.prewarm_program_copy(uri_to_path(uri))
	if diagnostics_mutation.tickets.len > 0 {
		if app.finish_diagnostics_project_schedule(diagnostics_mutation, uri, content) {
			return none
		}
	} else if app.schedule_diagnostics(uri, content) {
		return none
	}
	notification := app.build_diagnostics_notification(uri, content)
	return notification
}

// on_will_save_wait_until handles willSaveWaitUntil by formatting the document
// before it is saved, returning the edits to apply atomically with the save.
fn (mut app App) on_will_save_wait_until(request Request) Response {
	params := json2.decode[WillSaveTextDocumentParams](request.params) or {
		$if debug {
			log('Failed to decode WillSaveTextDocumentParams: ${err}')
		}
		return Response{
			id:     request.id
			result: []TextEdit{}
		}
	}
	uri := params.text_document.uri
	content := app.open_files[uri] or {
		return Response{
			id:     request.id
			result: []TextEdit{}
		}
	}
	// Return the edits only. We must NOT mutate the server's document state here:
	// the client may cancel, reject, or transform the edit, and it will send the
	// authoritative new content via a subsequent didChange/didSave. Mutating now
	// would desynchronize the server from the editor (P0-07 item 7).
	edits, _ := app.format_content(uri, content)
	return Response{
		id:     request.id
		result: edits
	}
}

// handle_prepare_rename handles textDocument/prepareRename by returning the range
// and placeholder text for the identifier under the cursor, or an empty result
// when the cursor is not on a renameable symbol.
fn (mut app App) handle_prepare_rename(request Request) Response {
	return app.prepare_rename_request(request) or {
		Response{
			id:     request.id
			result: 'null'
		}
	}
}

// prepare_rename_request answers with the name a rename at the position would
// change, or with the reason the rename cannot be done: a keyword, a symbol
// declared outside the project, one the compiler cannot resolve.
fn (mut app App) prepare_rename_request(request Request) !Response {
	params := json2.decode[TextDocumentPositionParams](request.params) or {
		return error('invalid rename parameters')
	}
	uri := params.text_document.uri
	scope := app.index_scope_for_uri(uri)
	// prepareRename only answers what the name is: it never edits anything, so
	// it waits for no index refresh (the rename that follows does its own).
	app.ensure_index_scope_for_request(scope)
	mut cache := app.rename_anchor_cache()
	defer {
		app.keep_rename_anchors(cache)
	}
	target := app.rename_target(uri, params.position.line, params.position.char, scope, mut
		cache)!
	word := app.word_location(uri, params.position.line, params.position.char) or {
		return error('there is no symbol to rename here')
	}
	return Response{
		id:     request.id
		result: PrepareRenameResult{
			range:       word.range
			placeholder: target.symbol
		}
	}
}

fn add_workspace_symbol(mut results []WorkspaceSymbol, mut seen_symbols map[string]bool, name string,
	kind int, uri string, rng LSPRange) {
	key := '${name}|${uri}|${rng.start.line}:${rng.start.char}|${kind}'
	if key in seen_symbols {
		return
	}
	seen_symbols[key] = true
	results << WorkspaceSymbol{
		name:     name
		kind:     kind
		location: Location{
			uri:   uri
			range: rng
		}
	}
}

// substr_by_char_bounds returns the substring of `line` between the given
// character (code point) boundaries. It converts the character offsets to byte
// offsets first, so the slice can never land in the middle of a multi-byte
// UTF-8 sequence. Callers that receive character offsets (e.g. from
// find_word_bounds_at_col) must use this instead of raw byte slicing (P0-01).
fn substr_by_char_bounds(line string, char_start int, char_end int, enc PositionEncoding) string {
	bs := encoded_col_to_byte(line, char_start, enc)
	be := encoded_col_to_byte(line, char_end, enc)
	if bs > be || be > line.len {
		return ''
	}
	return line[bs..be]
}

// find_word_bounds_at_col returns [start, end) character bounds (in the client's
// `enc` units) for the identifier at `col`. If `col` is just after an
// identifier, it still resolves that identifier. Slice the line via
// substr_by_char_bounds, never raw byte indexing (P0-01).
fn find_word_bounds_at_col(line string, col int, enc PositionEncoding) (int, int) {
	if line == '' {
		return -1, -1
	}
	mut c := encoded_col_to_byte(line, col, enc)
	if c >= line.len {
		c = line.len - 1
	}
	if c < 0 {
		return -1, -1
	}
	if !is_ident_char(line[c]) {
		if c > 0 && is_ident_char(line[c - 1]) {
			c--
		} else {
			return -1, -1
		}
	}
	mut start := c
	mut end := c + 1
	for start > 0 && is_ident_char(line[start - 1]) {
		start--
	}
	for end < line.len && is_ident_char(line[end]) {
		end++
	}
	return byte_to_encoded_col(line, start, enc), byte_to_encoded_col(line, end, enc)
}

// handle_workspace_symbol searches all tracked and on-disk .v files in the
// open project for symbols whose names contain the query string (case-insensitive)
// and returns them as WorkspaceSymbol items.
fn (mut app App) handle_workspace_symbol(request Request) Response {
	params := json2.decode[WorkspaceSymbolParams](request.params) or {
		$if debug {
			log('Failed to decode WorkspaceSymbolParams: ${err}')
		}
		return Response{
			id:     request.id
			result: []WorkspaceSymbol{}
		}
	}
	query := params.query
	token := app.begin_progress('Searching workspace symbols…')
	// Populate/refresh the persistent index once, then answer from it. Tests are
	// included so test functions/types are discoverable (P2-11). Subsequent
	// queries reuse the index instead of re-reading and re-parsing the workspace.
	app.ensure_indexed_for_request(app.index_query_dirs())
	app.ensure_loose_file_dirs_shallow_indexed()
	// Refresh first so completed walks and edits invalidate even cached misses.
	if cached := app.last_workspace_matches {
		if cached.generation == app.index_generation {
			if matches := cached.refine(query) {
				app.end_progress(token, '')
				return Response{ id: request.id, result: matches }
			}
		}
	}
	results := app.query_workspace_symbols(query)
	if query.len <= 1024 {
		app.last_workspace_matches = WorkspaceMatches{query, app.index_generation, results}
	}
	app.end_progress(token, '')
	return Response{
		id:     request.id
		result: results
	}
}

// Helper to apply an incremental change to the document content
// line_start_offsets returns the byte offset at which each line begins,
// treating \n, \r\n, and \r as line terminators (LSP §3 treats all three as
// valid). The returned slice always has at least one entry (offset 0).
fn line_start_offsets(content string) []int {
	mut offsets := [0]
	mut i := 0
	for i < content.len {
		c := content[i]
		if c == `\n` {
			offsets << i + 1
			i++
		} else if c == `\r` {
			if i + 1 < content.len && content[i + 1] == `\n` {
				offsets << i + 2
				i += 2
			} else {
				offsets << i + 1
				i++
			}
		} else {
			i++
		}
	}
	return offsets
}

// line_text_without_terminator returns the text of `line` with any trailing
// \n, \r\n, or \r stripped, so character offsets map onto line content only.
fn line_text_without_terminator(content string, starts []int, line int) string {
	line_start := starts[line]
	seg_end := if line + 1 < starts.len { starts[line + 1] } else { content.len }
	mut e := seg_end
	if e > line_start && content[e - 1] == `\n` {
		e--
		if e > line_start && content[e - 1] == `\r` {
			e--
		}
	} else if e > line_start && content[e - 1] == `\r` {
		e--
	}
	return content[line_start..e]
}

// position_to_byte_offset maps an LSP (line, character) position to a byte
// offset within `content`. Positions past the end of a line clamp to the line's
// content end (before its terminator); positions past the last line clamp to
// the content length.
fn position_to_byte_offset(content string, starts []int, line int, character int, enc PositionEncoding) int {
	if line < 0 {
		return 0
	}
	if line >= starts.len {
		return content.len
	}
	lt := line_text_without_terminator(content, starts, line)
	byte_in_line := encoded_col_to_byte(lt, character, enc)
	return starts[line] + byte_in_line
}

// apply_incremental_change applies one incremental edit against `content`,
// splicing the raw string by byte offset so that existing line terminators
// (CRLF, CR, LF, and a final-newline distinction) are preserved exactly
// (P0-07). Returns the original content unchanged for an invalid/reversed
// range rather than corrupting the buffer.
fn apply_incremental_change(content string, range LSPRange, new_text string, enc PositionEncoding) string {
	if range.start.line < 0 || range.start.char < 0 || range.end.line < 0 || range.end.char < 0 {
		return content
	}
	if range.end.line < range.start.line
		|| (range.end.line == range.start.line && range.end.char < range.start.char) {
		return content
	}
	starts := line_start_offsets(content)
	start_byte := position_to_byte_offset(content, starts, range.start.line, range.start.char, enc)
	end_byte := position_to_byte_offset(content, starts, range.end.line, range.end.char, enc)
	if start_byte > end_byte || start_byte > content.len || end_byte > content.len {
		return content
	}
	return content[..start_byte] + new_text + content[end_byte..]
}

// incremental_change_is_valid reports whether `range` maps to an applicable byte
// span in `content` (non-negative, non-reversed, in bounds). on_did_change uses
// this to detect an edit it cannot apply, so it can refuse the change WITHOUT
// advancing the document version — dropping the edit while bumping the version
// would silently desynchronize the buffer (P0-07).
fn incremental_change_is_valid(content string, range LSPRange, enc PositionEncoding) bool {
	if range.start.line < 0 || range.start.char < 0 || range.end.line < 0 || range.end.char < 0 {
		return false
	}
	if range.end.line < range.start.line
		|| (range.end.line == range.start.line && range.end.char < range.start.char) {
		return false
	}
	starts := line_start_offsets(content)
	// Reject a range whose start or end line does not exist in the document. A
	// desynced client can send lines past EOF; position_to_byte_offset clamps
	// those to content.len, which would make an out-of-bounds edit look valid and
	// get appended at EOF while the version advances, desyncing the buffer (P0-07).
	if range.start.line >= starts.len || range.end.line >= starts.len {
		return false
	}
	// Reject a character offset past its line's encoded length. On an existing
	// line, position_to_byte_offset clamps a too-large character to the line end,
	// which would likewise make an invalid range look valid and get applied at EOL
	// while the version advances — the same desync in the character dimension.
	start_line_text := line_text_without_terminator(content, starts, range.start.line)
	if range.start.char > byte_to_encoded_col(start_line_text, start_line_text.len, enc) {
		return false
	}
	end_line_text := line_text_without_terminator(content, starts, range.end.line)
	if range.end.char > byte_to_encoded_col(end_line_text, end_line_text.len, enc) {
		return false
	}
	start_byte := position_to_byte_offset(content, starts, range.start.line, range.start.char, enc)
	end_byte := position_to_byte_offset(content, starts, range.end.line, range.end.char, enc)
	return start_byte <= end_byte && start_byte <= content.len && end_byte <= content.len
}

// find_references handles the LSP references request, returning all locations of a symbol.
fn (mut app App) find_references(request Request) Response {
	params := json2.decode[ReferenceParams](request.params) or {
		$if debug {
			log('Failed to decode ReferenceParams: ${err}')
		}
		return Response{
			id:     request.id
			result: 'null'
		}
	}
	path := params.text_document.uri
	line := params.position.line
	col := params.position.char

	// Get symbol name at cursor
	symbol := app.get_word_at_position(path, line, col)
	if symbol == '' {
		return Response{
			id:     request.id
			result: 'null'
		}
	}

	// Resolve references from the project's reference-occurrence index.
	scope := app.index_scope_for_uri(path)
	// Prefer the index for the anchor: a top-level symbol resolves without
	// spawning the compiler. Per-candidate verification below still filters
	// anything the index cannot prove, so this stays precise.
	mut anchor := app.resolve_indexed_definition(path, Position{
		line: line
		char: col
	})
	if anchor == none {
		anchor = app.resolve_symbol_anchor(path, line, col)
	}
	mut locations := if a := anchor {
		// References may fall back to lexical occurrences past the candidate cap.
		app.search_symbol_in_dirs_semantic(symbol, a, scope, request.id, true)
	} else {
		app.search_symbol_in_dirs(symbol, request.id)
	}
	if locations.len == 0 {
		locations = app.search_symbol_in_dirs(symbol, request.id)
	}
	if !params.context.include_declaration {
		if a := anchor {
			mut filtered := []Location{}
			for loc in locations {
				if !same_anchor_location(loc, a) {
					filtered << loc
				}
			}
			locations = filtered.clone()
		}
	}
	if locations.len == 0 {
		return Response{
			id:     request.id
			result: 'null'
		}
	}

	return Response{
		id:     request.id
		result: locations
	}
}

// handle_rename handles the LSP rename request, returning edits to rename a symbol.
fn (mut app App) handle_rename(request Request) Response {
	return app.rename_request(request) or {
		log('rename: ${err.msg()}')
		Response{
			id:     request.id
			result: 'null'
		}
	}
}

// rename_request answers a rename with every edit it takes, or with the reason
// it cannot be done safely.
fn (mut app App) rename_request(request Request) !Response {
	params := json2.decode[RenameParams](request.params) or {
		return error('invalid rename parameters')
	}
	path := params.text_document.uri
	new_name := params.new_name
	// A destructive rename is safe only when the bounded index covers every
	// source in the project/module. Oversized, unreadable, or count-capped files
	// may contain additional references that must not be left unchanged.
	scope := app.index_scope_for_uri(path)
	app.ensure_index_scope(scope)
	if !app.index_is_complete_for_scope(scope) {
		return error('this project is only partly indexed (a file is too large or unreadable), so a rename could miss occurrences')
	}
	mut cache := app.rename_anchor_cache()
	defer {
		app.keep_rename_anchors(cache)
	}
	target := app.rename_target(path, params.position.line, params.position.char, scope, mut
		cache)!
	symbol := target.symbol
	check_new_name(symbol, new_name)!
	app.check_implicit_name(target, new_name)!
	locations := app.rename_locations(target, scope, request.id, mut cache)!
	app.check_rename_conflicts(target, locations, new_name, scope, cache)!

	// Build WorkspaceEdit with both `changes` (compat) and `documentChanges` (preferred).
	mut changes := map[string][]TextEdit{}
	mut doc_changes := []TextDocumentEdit{}
	for loc in locations {
		end_char := if loc.range.end.char > loc.range.start.char {
			loc.range.end.char
		} else {
			loc.range.start.char + byte_to_encoded_col(symbol, symbol.len, app.position_encoding)
		}
		edit := TextEdit{
			range:    LSPRange{
				start: loc.range.start
				end:   Position{
					line: loc.range.start.line
					char: end_char
				}
			}
			new_text: new_name
		}
		if loc.uri in changes {
			changes[loc.uri] << edit
		} else {
			changes[loc.uri] = [edit]
		}
	}
	// Build documentChanges list from the same data.
	for uri, edits in changes {
		mut version := json2.Any(json2.null)
		if uri in app.open_files_versions {
			version = json2.Any(app.open_files_versions[uri])
		}
		doc_changes << TextDocumentEdit{
			text_document: OptionalVersionedTextDocumentIdentifier{
				uri:     uri
				version: version
			}
			edits:         edits
		}
	}

	return Response{
		id:     request.id
		result: WorkspaceEdit{
			changes:          changes
			document_changes: doc_changes
		}
	}
}

// client_col_to_byte_col converts a client `character` offset (in the negotiated
// encoding) on `line` of the document at `uri` to a byte column, which is the
// unit the V compiler's -line-info expects. Falls back to the raw column when
// the document/line is unavailable.
fn (app &App) client_col_to_byte_col(uri string, line int, col int) int {
	content := app.open_files[uri] or { os.read_file(uri_to_path(uri)) or { return col } }
	text := source_line_at_index(content, line) or { return col }
	return encoded_col_to_byte(text, col, app.position_encoding)
}

// byte_col_to_client_col converts a byte column reported by the compiler (for
// the document at `uri`, on 0-based `line`) back to the client's negotiated
// encoding. Falls back to the raw column when the document/line is unavailable.
fn (app &App) byte_col_to_client_col(uri string, line int, byte_col int) int {
	content := app.open_files[uri] or { os.read_file(uri_to_path(uri)) or { return byte_col } }
	text := source_line_at_index(content, line) or { return byte_col }
	return byte_to_encoded_col(text, byte_col, app.position_encoding)
}

fn (app &App) get_word_at_position(uri string, line int, col int) string {
	content := app.open_files[uri] or { os.read_file(uri_to_path(uri)) or { return '' } }
	if col < 0 { return '' }
	text := source_line_at_index(content, line) or { return '' }
	byte_col := encoded_col_to_byte(text, col, app.position_encoding)
	if byte_col >= text.len {
		return ''
	}

	// Find word boundaries (V identifiers: letters, digits, underscores)
	mut start := byte_col
	mut end := byte_col
	for start > 0 && is_ident_char(text[start - 1]) {
		start--
	}
	for end < text.len && is_ident_char(text[end]) {
		end++
	}

	if start == end {
		return ''
	}
	return text[start..end]
}

fn is_ident_char(c u8) bool {
	return (c >= `a` && c <= `z`) || (c >= `A` && c <= `Z`) || (c >= `0` && c <= `9`) || c == `_`
}

// is_ident_start reports whether `c` can begin an identifier (letter or underscore).
fn is_ident_start(c u8) bool {
	return (c >= `a` && c <= `z`) || (c >= `A` && c <= `Z`) || c == `_`
}

// PositionEncoding is the unit the client uses for LSP `character` offsets.
// LSP defaults to utf16; utf8 (byte offsets) and utf32 (code points) are only
// used when negotiated via the client's `general.positionEncodings`.
enum PositionEncoding {
	utf16
	utf8
	utf32
}

// position_encoding_string is the LSP wire string for a PositionEncoding.
fn position_encoding_string(e PositionEncoding) string {
	return match e {
		.utf16 { 'utf-16' }
		.utf8 { 'utf-8' }
		.utf32 { 'utf-32' }
	}
}

// utf8_seq_len returns the number of bytes in the UTF-8 sequence whose lead
// byte is `b` (1 for invalid lead bytes, so we always make progress).
@[inline]
fn utf8_seq_len(b u8) int {
	return if (b & 0x80) == 0 {
		1
	} else if (b & 0xe0) == 0xc0 {
		2
	} else if (b & 0xf0) == 0xe0 {
		3
	} else if (b & 0xf8) == 0xf0 {
		4
	} else {
		1
	}
}

// encoded_col_to_byte converts an LSP `character` offset expressed in `enc`
// units into a byte offset within `line`. This is the inbound half of the
// PositionCodec: every client-supplied character position must pass through it
// before indexing bytes (P0-01). Non-BMP characters count as two UTF-16 units.
fn encoded_col_to_byte(line string, col int, enc PositionEncoding) int {
	if col <= 0 {
		return 0
	}
	match enc {
		.utf8 {
			return if col >= line.len { line.len } else { col }
		}
		.utf32 {
			return utf8_char_to_byte_index(line, col)
		}
		.utf16 {
			mut units := 0
			mut i := 0
			for i < line.len {
				if units >= col {
					return i
				}
				size := utf8_seq_len(line[i])
				u := if size == 4 { 2 } else { 1 }
				if units + u > col {
					// col lands in the middle of a surrogate pair; clamp to the
					// start of this character.
					return i
				}
				units += u
				i += size
			}
			return line.len
		}
	}
}

// byte_to_encoded_col converts a byte offset within `line` into an LSP
// `character` offset in `enc` units. This is the outbound half of the codec:
// every character position returned to the client must pass through it.
fn byte_to_encoded_col(line string, byte_idx int, enc PositionEncoding) int {
	if byte_idx <= 0 {
		return 0
	}
	match enc {
		.utf8 {
			return if byte_idx >= line.len { line.len } else { byte_idx }
		}
		.utf32 {
			return utf8_byte_to_char_index(line, byte_idx)
		}
		.utf16 {
			mut units := 0
			mut i := 0
			for i < line.len && i < byte_idx {
				size := utf8_seq_len(line[i])
				units += if size == 4 { 2 } else { 1 }
				i += size
			}
			return units
		}
	}
}

fn utf8_char_to_byte_index(s string, char_idx int) int {
	if char_idx <= 0 {
		return 0
	}
	mut byte_idx := 0
	mut char_count := 0
	for byte_idx < s.len && char_count < char_idx {
		b := s[byte_idx]
		if (b & 0x80) == 0 {
			byte_idx++
		} else if (b & 0xe0) == 0xc0 {
			byte_idx += 2
		} else if (b & 0xf0) == 0xe0 {
			byte_idx += 3
		} else if (b & 0xf8) == 0xf0 {
			byte_idx += 4
		} else {
			byte_idx++
		}
		char_count++
	}
	if byte_idx > s.len {
		return s.len
	}
	return byte_idx
}

fn utf8_byte_to_char_index(s string, byte_idx int) int {
	if byte_idx <= 0 {
		return 0
	}
	mut i := 0
	mut char_count := 0
	for i < s.len && i < byte_idx {
		b := s[i]
		if (b & 0x80) == 0 {
			i++
		} else if (b & 0xe0) == 0xc0 {
			i += 2
		} else if (b & 0xf0) == 0xe0 {
			i += 3
		} else if (b & 0xf8) == 0xf0 {
			i += 4
		} else {
			i++
		}
		char_count++
	}
	return char_count
}

// get_word_at_col extracts the identifier at column `col` (in `enc` units)
// within a single line. Returns '' if the character at `col` is not an
// identifier character.
fn get_word_at_col(line string, col int, enc PositionEncoding) string {
	byte_col := encoded_col_to_byte(line, col, enc)
	if byte_col >= line.len {
		return ''
	}
	if !is_ident_char(line[byte_col]) {
		return ''
	}
	mut start := byte_col
	mut end := byte_col
	for start > 0 && is_ident_char(line[start - 1]) {
		start--
	}
	for end < line.len && is_ident_char(line[end]) {
		end++
	}
	if start == end {
		return ''
	}
	return line[start..end]
}

fn source_definition_kind_is_supported(kind int) bool {
	return kind in [sym_kind_function, sym_kind_struct, sym_kind_enum, sym_kind_interface,
		sym_kind_constant, sym_kind_class]
}

fn source_declaration_occurrence_is_code(sym DocumentSymbol, occurrences []TokenOccurrence) bool {
	return occurrences.any(it.line == sym.selection_range.start.line
		&& it.start_char == sym.selection_range.start.char
		&& it.end_char == sym.selection_range.end.char)
}

fn source_declaration_is_public(uri string, sym DocumentSymbol, app &App) bool {
	content := app.index_source_for(uri) or { return false }
	lines := content.split_into_lines()
	if sym.range.start.line < 0 || sym.range.start.line >= lines.len {
		return false
	}
	return lines[sym.range.start.line].trim_space().starts_with('pub ')
}

fn source_attribute_content_is_conditional(content string) bool {
	for attribute in content.split(';') {
		fields := attribute.fields()
		if fields.len > 0 && fields[0] == 'if' {
			return true
		}
	}
	return false
}

// source_occurrence_precedes_local_declaration recognizes every target on the
// comma-separated left side of `:=`. Invalid or ambiguous matches only defer
// to compiler-backed lookup, so this deliberately favors avoiding false
// indexed definitions for shadowed locals.
fn source_occurrence_precedes_local_declaration(lines []string, line_idx int, end_byte int) bool {
	if line_idx < 0 || line_idx >= lines.len || end_byte < 0
		|| end_byte > lines[line_idx].len {
		return false
	}
	mut scan_state := ImportScanState{}
	for current_line in 0 .. line_idx + 1 {
		raw_line := lines[current_line]
		fragment := if current_line == line_idx { raw_line[..end_byte] } else { raw_line }
		source_line_import_code(fragment, mut scan_state)
	}
	mut expects_target := false
	for current_line in line_idx .. lines.len {
		raw_line := lines[current_line]
		fragment := if current_line == line_idx { raw_line[end_byte..] } else { raw_line }
		code := source_line_import_code(fragment, mut scan_state)
		mut col := 0
		for col < code.len {
			if code[col] in [` `, `\t`, `\r`] {
				col++
				continue
			}
			if expects_target {
				if !is_ident_char(code[col]) || (code[col] >= `0` && code[col] <= `9`) {
					return false
				}
				col++
				for col < code.len && is_ident_char(code[col]) {
					col++
				}
				expects_target = false
				continue
			}
			if code[col] == `,` {
				expects_target = true
				col++
				continue
			}
			if col + 1 < code.len && code[col] == `:` && code[col + 1] == `=` {
				return true
			}
			return false
		}
	}
	return false
}

fn source_occurrence_has_colon_suffix(line string, end_byte int) bool {
	if end_byte < 0 || end_byte > line.len {
		return false
	}
	mut suffix_byte := end_byte
	for suffix_byte < line.len && (line[suffix_byte] == ` ` || line[suffix_byte] == `\t`) {
		suffix_byte++
	}
	return suffix_byte < line.len && line[suffix_byte] == `:`
}

// occurrence_is_field_label reports whether the identifier ending at `end_byte`
// is a struct-literal or named-argument label (`count:` in `S{count: 2}`): a
// colon suffix that is not a declaration (`:=`). Such a label shares the
// visible local bindings of a same-named local but references the field, so
// the local fast paths must leave it to compiler verification.
fn occurrence_is_field_label(line string, end_byte int) bool {
	if end_byte < 0 || end_byte > line.len {
		return false
	}
	after := line[end_byte..].trim_left(' \t')
	return after.starts_with(':') && !after.starts_with(':=')
}

fn source_occurrence_has_dot_suffix(line string, end_byte int) bool {
	if end_byte < 0 || end_byte > line.len {
		return false
	}
	mut suffix_byte := end_byte
	for suffix_byte < line.len && (line[suffix_byte] == ` ` || line[suffix_byte] == `\t`) {
		suffix_byte++
	}
	return suffix_byte < line.len && line[suffix_byte] == `.`
}

fn source_occurrence_is_goto_target(line string, start_byte int) bool {
	if start_byte < 0 || start_byte > line.len {
		return false
	}
	mut keyword_end := start_byte
	for keyword_end > 0 && (line[keyword_end - 1] == ` ` || line[keyword_end - 1] == `\t`) {
		keyword_end--
	}
	mut keyword_start := keyword_end
	for keyword_start > 0 && is_ident_char(line[keyword_start - 1]) {
		keyword_start--
	}
	return line[keyword_start..keyword_end] == 'goto'
}

fn source_occurrence_is_compile_time_condition(lines []string, line_idx int, start_byte int, if_occurrences []TokenOccurrence, enc PositionEncoding) bool {
	if line_idx < 0 || line_idx >= lines.len || start_byte < 0 || start_byte > lines[line_idx].len {
		return false
	}
	for occurrence in if_occurrences {
		if occurrence.line < 0 || occurrence.line > line_idx || occurrence.line >= lines.len {
			continue
		}
		directive_line := lines[occurrence.line]
		directive_start := encoded_col_to_byte(directive_line, occurrence.start_char, enc)
		directive_end := encoded_col_to_byte(directive_line, occurrence.end_char, enc)
		if directive_start <= 0 || directive_end > directive_line.len
			|| directive_line[directive_start - 1] != `$`
			|| (occurrence.line == line_idx && directive_end > start_byte) {
			continue
		}
		mut reaches_target := true
		mut scan_state := ImportScanState{}
		for scan_line_idx in occurrence.line .. line_idx + 1 {
			raw_line := lines[scan_line_idx]
			fragment_start := if scan_line_idx == occurrence.line { directive_end } else { 0 }
			fragment_end := if scan_line_idx == line_idx { start_byte } else { raw_line.len }
			if fragment_start > fragment_end {
				continue
			}
			code := source_line_import_code(raw_line[fragment_start..fragment_end], mut scan_state)
			if code.contains('{') {
				reaches_target = false
				break
			}
		}
		if reaches_target {
			return true
		}
	}
	return false
}

fn source_line_is_module_or_import_declaration(lines []string, target_line int) bool {
	mut in_import_block := false
	mut scan_state := ImportScanState{}
	for line_idx, raw_line in lines {
		if line_idx > target_line {
			break
		}
		line := source_line_import_code(raw_line, mut scan_state).trim_space()
		if in_import_block {
			if line_idx == target_line {
				return true
			}
			if line.starts_with(')') {
				in_import_block = false
			}
			continue
		}
		if line.starts_with('import ') {
			if line_idx == target_line {
				return true
			}
			if line[7..].all_before('//').trim_space() == '(' {
				in_import_block = true
			}
			continue
		}
		if line_idx == target_line {
			return line.starts_with('module ')
		}
	}
	return false
}

fn source_occurrence_is_method_declaration(lines []string, target_line int, start_byte int) bool {
	if target_line < 0 || target_line >= lines.len || start_byte < 0
		|| start_byte > lines[target_line].len {
		return false
	}
	// A receiver must end in a closing parenthesis. Leave comments,
	// strings and continuation lines to the full lexical scan.
	prev := previous_nonspace_byte(lines[target_line], start_byte)
	if prev in [`(`, `,`, `=`, `.`, `[`, `:`] { return false }
	mut code_lines := []string{cap: target_line + 1}
	mut scan_state := ImportScanState{}
	for line_idx in 0 .. target_line + 1 {
		raw_line := lines[line_idx]
		fragment := if line_idx == target_line { raw_line[..start_byte] } else { raw_line }
		code_lines << source_line_import_code(fragment, mut scan_state)
	}
	prefix := code_lines.join(' ').trim_space()
	if prefix.len < 3 || prefix[prefix.len - 1] != `)` {
		return false
	}
	mut depth := 0
	mut receiver_start := -1
	mut col := prefix.len - 1
	for col >= 0 {
		if prefix[col] == `)` {
			depth++
		} else if prefix[col] == `(` {
			depth--
			if depth == 0 {
				receiver_start = col
				break
			}
		}
		col--
	}
	if receiver_start < 0 || prefix[receiver_start + 1..prefix.len - 1].trim_space() == '' {
		return false
	}
	declaration_prefix := prefix[..receiver_start].trim_space()
	if !declaration_prefix.ends_with('fn') {
		return false
	}
	fn_start := declaration_prefix.len - 2
	return fn_start == 0 || !is_ident_char(declaration_prefix[fn_start - 1])
}

fn source_occurrence_has_compile_time_prefix(line string, start_byte int) bool {
	return start_byte > 0 && start_byte <= line.len && line[start_byte - 1] in [`@`, `$`]
}

fn source_line_is_hash_directive(lines []string, target_line int) bool {
	if target_line < 0 || target_line >= lines.len {
		return false
	}
	if !lines[target_line].contains('#') { return false }
	mut scan_state := ImportScanState{}
	for line_idx in 0 .. target_line + 1 {
		line := source_line_import_code(lines[line_idx], mut scan_state)
		if line_idx == target_line {
			return line.trim_space().starts_with('#')
		}
	}
	return false
}

fn source_occurrence_is_asm_block(lines []string, target_line int, end_byte int) bool {
	if target_line < 0 || target_line >= lines.len || end_byte < 0
		|| end_byte > lines[target_line].len {
		return false
	}
	mut brace_depth := 0
	mut asm_depths := []int{}
	mut pending_asm := false
	mut scan_state := ImportScanState{}
	for line_idx, raw_line in lines {
		if line_idx > target_line {
			break
		}
		fragment := if line_idx == target_line { raw_line[..end_byte] } else { raw_line }
		line := source_line_import_code(fragment, mut scan_state)
		mut col := 0
		for col < line.len {
			if is_ident_char(line[col]) {
				identifier_start := col
				col++
				for col < line.len && is_ident_char(line[col]) {
					col++
				}
				if line[identifier_start..col] == 'asm' {
					pending_asm = true
				}
				continue
			}
			if line[col] == `{` {
				brace_depth++
				if pending_asm {
					asm_depths << brace_depth
					pending_asm = false
				}
			} else if line[col] == `}` {
				if asm_depths.len > 0 && asm_depths.last() == brace_depth {
					asm_depths.delete_last()
				}
				if brace_depth > 0 {
					brace_depth--
				}
			}
			col++
		}
	}
	return pending_asm || asm_depths.len > 0
}

fn source_occurrence_is_sql_expression(lines []string, target_line int, start_byte int) bool {
	if target_line < 0 || target_line >= lines.len || start_byte < 0
		|| start_byte > lines[target_line].len {
		return false
	}
	mut brace_depth := 0
	mut sql_depths := []int{}
	// 1 means the contextual `sql` keyword was seen; 2 means its database
	// expression has started and remains active until the query block opens.
	mut sql_connection_state := 0
	mut scan_state := ImportScanState{}
	for line_idx, raw_line in lines {
		if line_idx > target_line {
			break
		}
		fragment := if line_idx == target_line { raw_line[..start_byte] } else { raw_line }
		line := source_line_import_code(fragment, mut scan_state)
		mut col := 0
		for col < line.len {
			if is_ident_char(line[col]) {
				identifier_start := col
				col++
				for col < line.len && is_ident_char(line[col]) {
					col++
				}
				identifier := line[identifier_start..col]
				if sql_connection_state == 0 && sql_depths.len == 0 && identifier == 'sql' {
					sql_connection_state = 1
				} else if sql_connection_state == 1 {
					sql_connection_state = 2
				}
				continue
			}
			if line[col] == `{` {
				brace_depth++
				if sql_connection_state == 2 {
					sql_depths << brace_depth
				}
				sql_connection_state = 0
			} else if line[col] == `}` {
				if sql_depths.len > 0 && sql_depths.last() == brace_depth {
					sql_depths.delete_last()
				}
				if brace_depth > 0 {
					brace_depth--
				}
				sql_connection_state = 0
			} else if sql_connection_state == 1 && line[col] != ` ` && line[col] != `\t`
				&& line[col] != `\r` {
				sql_connection_state = 0
			} else if sql_connection_state == 2 && line[col] == `;` {
				sql_connection_state = 0
			}
			col++
		}
	}
	return sql_depths.len > 0
}

fn source_occurrence_is_interface_method_signature(lines []string, target_line int, start_byte int, end_byte int) bool {
	if target_line < 0 || target_line >= lines.len || start_byte < 0 || end_byte <= start_byte
		|| end_byte > lines[target_line].len {
		return false
	}
	line := lines[target_line]
	mut suffix_byte := end_byte
	for suffix_byte < line.len && (line[suffix_byte] == ` ` || line[suffix_byte] == `\t`) {
		suffix_byte++
	}
	if suffix_byte >= line.len || line[suffix_byte] != `(` {
		return false
	}
	mut brace_depth := 0
	mut interface_depth := 0
	mut pending_interface := false
	mut scan_state := ImportScanState{}
	for line_idx, raw_line in lines {
		if line_idx > target_line {
			break
		}
		if line_idx == target_line {
			if interface_depth > 0 {
				return true
			}
			mut prefix := raw_line[..start_byte].trim_space()
			if prefix.starts_with('pub ') {
				prefix = prefix[4..].trim_space()
			}
			return (pending_interface || prefix.starts_with('interface ')) && prefix.contains('{')
		}
		code := source_line_import_code(raw_line, mut scan_state)
		if interface_depth == 0 && !pending_interface {
			mut declaration := code.trim_space()
			if declaration.starts_with('pub ') {
				declaration = declaration[4..].trim_space()
			}
			pending_interface = declaration.starts_with('interface ')
		}
		for c in code {
			if c == `{` {
				brace_depth++
				if pending_interface {
					interface_depth = brace_depth
					pending_interface = false
				}
			} else if c == `}` {
				if interface_depth == brace_depth {
					interface_depth = 0
				}
				if brace_depth > 0 {
					brace_depth--
				}
			}
		}
	}
	return false
}

fn source_occurrence_is_attribute(lines []string, target_line int, start_byte int) bool {
	if target_line < 0 || target_line >= lines.len || start_byte < 0
		|| start_byte > lines[target_line].len {
		return false
	}
	mut attribute_depth := 0
	mut scan_state := ImportScanState{}
	for line_idx, raw_line in lines {
		if line_idx > target_line {
			break
		}
		fragment := if line_idx == target_line { raw_line[..start_byte] } else { raw_line }
		line := source_line_import_code(fragment, mut scan_state)
		mut col := 0
		for col < line.len {
			if attribute_depth == 0 && col + 1 < line.len && line[col] == `@`
				&& line[col + 1] == `[` {
				attribute_depth = 1
				col += 2
				continue
			}
			if attribute_depth > 0 {
				if line[col] == `[` {
					attribute_depth++
				} else if line[col] == `]` {
					attribute_depth--
				}
			}
			col++
		}
	}
	return attribute_depth > 0
}

fn source_occurrence_is_enum_member_declaration(content string, symbol string, target_line int) bool {
	for declaration in parse_document_symbols(content) {
		if declaration.kind != sym_kind_enum {
			continue
		}
		if declaration.children.any(it.kind == sym_kind_enum_member && it.name == symbol
			&& it.selection_range.start.line == target_line) {
			return true
		}
	}
	return false
}

fn source_occurrence_is_generic_parameter(lines []string, line_idx int, start_byte int, end_byte int) bool {
	if line_idx < 0 || line_idx >= lines.len || start_byte < 0 || end_byte <= start_byte
		|| end_byte > lines[line_idx].len {
		return false
	}
	mut open_line := line_idx
	mut open_byte := start_byte
	mut found_open := false
	for {
		line := lines[open_line]
		mut col := if open_line == line_idx { start_byte } else { line.len }
		for col > 0 {
			col--
			if line[col] == `]` {
				return false
			}
			if line[col] == `[` {
				open_byte = col
				found_open = true
				break
			}
		}
		if found_open || open_line == 0 {
			break
		}
		open_line--
	}
	if !found_open {
		return false
	}
	mut close_line := line_idx
	mut close_byte := end_byte
	mut found_close := false
	for close_line < lines.len {
		line := lines[close_line]
		mut col := if close_line == line_idx { end_byte } else { 0 }
		for col < line.len {
			if line[col] == `[` {
				return false
			}
			if line[col] == `]` {
				close_byte = col
				found_close = true
				break
			}
			col++
		}
		if found_close {
			break
		}
		close_line++
	}
	if !found_close {
		return false
	}
	mut parameter_lines := []string{}
	if open_line == close_line {
		parameter_lines << lines[open_line][open_byte + 1..close_byte]
	} else {
		parameter_lines << lines[open_line][open_byte + 1..]
		for parameter_line in open_line + 1 .. close_line {
			parameter_lines << lines[parameter_line]
		}
		parameter_lines << lines[close_line][..close_byte]
	}
	for parameter in parameter_lines.join('\n').split(',') {
		mut name := parameter.trim_space()
		// A lifetime parameter is written with a marker; validate its name.
		_, life_end := leading_lifetime(name)
		if life_end > 0 {
			// Drop only the marker; the name after it is the parameter.
			name = name[1..].trim_space()
		}
		if name == '' || (name[0] >= `0` && name[0] <= `9`) {
			return false
		}
		for c in name {
			if !is_ident_char(c) {
				return false
			}
		}
	}
	mut declaration_prefix := lines[open_line][..open_byte].trim_space()
	if declaration_prefix.starts_with('pub ') {
		declaration_prefix = declaration_prefix[4..].trim_space()
	}
	return declaration_prefix.starts_with('fn ') || declaration_prefix.starts_with('struct ')
		|| declaration_prefix.starts_with('interface ') || declaration_prefix.starts_with('type ')
}

fn source_occurrence_is_for_binding(lines []string, line_idx int, start_byte int, end_byte int) bool {
	if line_idx < 0 || line_idx >= lines.len || start_byte < 0 || end_byte <= start_byte
		|| end_byte > lines[line_idx].len {
		return false
	}
	mut scan_state := ImportScanState{}
	mut before_lines := []string{cap: line_idx + 1}
	for current_line in 0 .. line_idx + 1 {
		raw_line := lines[current_line]
		fragment := if current_line == line_idx { raw_line[..start_byte] } else { raw_line }
		before_lines << source_line_import_code(fragment, mut scan_state)
	}
	mut has_for := false
	mut has_in := false
	before := before_lines.join('\n')
	mut col := 0
	for col < before.len {
		if before[col] in [`{`, `}`, `;`] {
			has_for = false
			has_in = false
			col++
			continue
		}
		if !is_ident_char(before[col]) {
			col++
			continue
		}
		start := col
		col++
		for col < before.len && is_ident_char(before[col]) {
			col++
		}
		word := before[start..col]
		if word == 'for' {
			has_for = true
			has_in = false
		} else if has_for && word == 'in' {
			has_in = true
		}
	}
	if !has_for || has_in {
		return false
	}
	mut after_lines := []string{cap: lines.len - line_idx}
	for current_line in line_idx .. lines.len {
		raw_line := lines[current_line]
		fragment := if current_line == line_idx { raw_line[end_byte..] } else { raw_line }
		after_lines << source_line_import_code(fragment, mut scan_state)
	}
	after := after_lines.join('\n')
	col = 0
	for col < after.len {
		if after[col] in [`{`, `}`, `;`] {
			return false
		}
		if !is_ident_char(after[col]) {
			col++
			continue
		}
		start := col
		col++
		for col < after.len && is_ident_char(after[col]) {
			col++
		}
		if after[start..col] == 'in' {
			return true
		}
	}
	return false
}

fn source_occurrence_has_type_suffix(lines []string, line_idx int, end_byte int) bool {
	if line_idx < 0 || line_idx >= lines.len || end_byte < 0
		|| end_byte > lines[line_idx].len {
		return false
	}
	mut scan_state := ImportScanState{}
	for current_line in 0 .. line_idx + 1 {
		raw_line := lines[current_line]
		fragment := if current_line == line_idx { raw_line[..end_byte] } else { raw_line }
		source_line_import_code(fragment, mut scan_state)
	}
	code := source_line_import_code(lines[line_idx][end_byte..], mut scan_state)
	mut has_separator := false
	for c in code {
		if c in [` `, `\t`, `\r`] {
			has_separator = true
			continue
		}
		is_type_start := (is_ident_char(c) && !(c >= `0` && c <= `9`))
			|| c in [`[`, `?`, `&`, `.`]
		return has_separator && is_type_start
	}
	return false
}

// source_occurrence_has_unresolved_type_suffix reports a type-suffixed name
// the single-line parameter classifier cannot identify. A multiline parameter
// is recorded by the binding scanner at the `fn` line, so neither the visible
// binding set nor its position proves which occurrence it is. Callers must
// defer to compiler verification; single-line parameters still classify.
fn source_occurrence_has_unresolved_type_suffix(lines []string, line_idx int, start_byte int, end_byte int) bool {
	if line_idx < 0 || line_idx >= lines.len || start_byte < 0 || end_byte <= start_byte {
		return false
	}
	return source_occurrence_has_type_suffix(lines, line_idx, end_byte)
		&& !is_fn_parameter_highlight(lines[line_idx], start_byte, end_byte)
}

// source_occurrences_have_potential_local_binding conservatively recognizes
// local declarations that can shadow a top-level or imported symbol. False
// positives only defer to compiler-backed lookup; false negatives could return
// the wrong indexed declaration, so type-suffixed names are treated as possible
// parameters even when a function signature spans multiple lines.
fn source_occurrences_have_potential_local_binding(lines []string, occurrences []TokenOccurrence, enc PositionEncoding) bool {
	for occurrence in occurrences {
		if occurrence.line < 0 || occurrence.line >= lines.len {
			continue
		}
		line := lines[occurrence.line]
		start_byte := encoded_col_to_byte(line, occurrence.start_char, enc)
		end_byte := encoded_col_to_byte(line, occurrence.end_char, enc)
		if start_byte < 0 || end_byte <= start_byte || end_byte > line.len {
			continue
		}
		if is_for_binding_highlight(line, start_byte, end_byte)
			|| source_occurrence_is_for_binding(lines, occurrence.line, start_byte, end_byte) {
			return true
		}
		if source_occurrence_precedes_local_declaration(lines, occurrence.line, end_byte) {
			return true
		}
		if source_occurrence_is_generic_parameter(lines, occurrence.line, start_byte, end_byte) {
			return true
		}
		if source_occurrence_has_type_suffix(lines, occurrence.line, end_byte) {
			return true
		}
	}
	return false
}

// v3_own_defines are the defines V3 sets for itself: vlib keeps what only V3
// builds in `*_d_v3_backend.v` files (the methods of i128 and u128, for one).
const v3_own_defines = ['v3_backend']

// name_needs_other_defines reports whether a file named `name` is left out by
// the defines VLS builds with: a `_d_` file for a define it does not pass, and
// a `_notd_` file for one it does.
fn name_needs_other_defines(name string) bool {
	if name.contains('_d_') {
		return !v3_own_defines.any(name.contains('_d_${it}.'))
	}
	return v3_own_defines.any(name.contains('_notd_${it}.'))
}

// active_indexed_source_file_names applies the compiler's native build-file
// filtering without removing inactive sources from the broader symbol index.
// The requesting test file is a direct compiler input, but sibling tests are
// separate targets, so it is judged on its own.
fn (mut app App) active_indexed_source_file_names(dir string, active_test_file_name string) map[string]bool {
	entries := os.ls(dir) or { return map[string]bool{} }
	return app.active_names_from_entries(dir, active_test_file_name, entries)
}

fn (mut app App) active_names_from_entries(dir string, active_test_file_name string, entries []string) map[string]bool {
	mut file_names := entries.filter(it.ends_with('.v'))
	file_names.sort()
	host := pref.host_target()
	if cached := app.active_source_files[dir] {
		if cached.names != file_names {
			app.active_source_files.delete(dir)
		}
	}
	if dir !in app.active_source_files {
		// The compiler's filter settles OS, arch, defines and default file
		// precedence together. Only the directory's file names affect it.
		mut saved := map[string]bool{}
		for path in pref.get_v_files_from_dir_for_target(dir, v3_own_defines, host) {
			if !path.ends_with('.wasm.v') {
				saved[os.file_name(path)] = true
			}
		}
		app.active_source_files[dir] = ActiveSourceFiles{
			names:  file_names
			active: saved
		}
	}
	cached := app.active_source_files[dir] or { ActiveSourceFiles{} }
	mut active := cached.active.clone()
	mut test_present := active_test_file_name in file_names
	normalized_dir := normalized_index_path(dir)
	lex_dir := lexical_index_path(dir)
	// A buffer the client has created but not saved is invisible to that scan,
	// so judge it from its name. Only the suffix rules can be applied this way;
	// a `_d_` file needs a define VLS does not pass, and every other name is
	// treated as active rather than hiding a file the user is editing.
	for uri, _ in app.open_files {
		path := uri_to_path(uri)
		// Lexical first: no real_path per open file on the hot path.
		// The canonical fallback only runs for symlink/case aliases.
		if !same_index_dir(os.dir(path), lex_dir, normalized_dir) {
			continue
		}
		name := os.file_name(path)
		if name == active_test_file_name {
			test_present = true
		}
		if !name.ends_with('.v') || name in active || name.ends_with('_test.v') || name_needs_other_defines(name)
			|| os.exists(os.join_path(dir, name)) {
			continue
		}
		if !name.ends_with('.wasm.v') && !pref.file_has_incompatible_target_suffix(name, host) {
			active[name] = true
		}
	}
	if test_present
		&& pref.is_test_file_for_target(os.join_path(dir, active_test_file_name), 'c', host.os) {
		active[active_test_file_name] = true
	}
	return active
}

struct ActiveSourceFiles {
	names  []string
	active map[string]bool
}

struct IndexedSourceDefinition {
	location     ?Location
	no_candidate bool
}

// find_indexed_source_definition finds one unambiguous top-level declaration
// in `dir`. A static method is indexed under its full Type.name.
fn (mut app App) find_indexed_source_definition(dir string, symbol string, active_test_file_name string, require_public bool, expected_module string) IndexedSourceDefinition {
	if dir == '' || dir == '/' || !os.is_dir(dir) || expected_module == '' {
		return IndexedSourceDefinition{}
	}
	normalized_dir := normalized_index_path(dir)
	// The shallow disk walk deliberately skips open buffers. Refresh those
	// entries explicitly so direct callers and unsaved files remain authoritative.
	for open_uri, _ in app.open_files {
		if normalized_index_path(os.dir(uri_to_path(open_uri))) == normalized_dir {
			app.reindex_uri(open_uri)
		}
	}
	active_file_names, generation := app.scan_module(dir, active_test_file_name, symbol)
	simple_name := symbol.all_after_last('.')
	mut found := ?Location(none)
	mut found_kind := 0
	// Disk declarations stay reusable during typing. Read open declarations
	// from the current buffer index so additions and removals apply immediately.
	key := '${normalized_dir}\x00${expected_module}\x00${active_test_file_name}\x00${require_public}'
	closed := app.cached_definition_symbols(key, dir, expected_module, active_file_names, generation)
	mut candidates := (closed[symbol] or { []DefinitionCandidate{} }).clone()
	for open_uri, _ in app.open_files {
		path := uri_to_path(open_uri)
		if os.file_name(path) !in active_file_names
			|| !same_index_dir(os.dir(path), lexical_index_path(dir), normalized_dir) {
			continue
		}
		entry := app.symbol_index[open_uri] or { continue }
		if entry.module_name != expected_module { continue }
		for sym in entry.symbols() {
			if source_definition_kind_is_supported(sym.kind) && extract_simple_fn_name(sym.name) == symbol {
				candidates << DefinitionCandidate{open_uri, sym}
			}
		}
	}
	for candidate in candidates {
		entry := app.symbol_index[candidate.uri] or { continue }
		sym := candidate.sym
		if !source_definition_kind_is_supported(sym.kind)
			|| extract_simple_fn_name(sym.name) != symbol {
			continue
		}
		if entry.condition_at(sym.range.start.line) != .none {
			return IndexedSourceDefinition{}
		}
		declaration_occurrences := app.occurrences_for(candidate.uri)[simple_name] or { continue }
		mut selection := sym.selection_range
		if simple_name != symbol {
			selection = LSPRange{
				start: Position{
					line: selection.end.line
					char: selection.end.char - simple_name.len
				}
				end:   selection.end
			}
		}
		if !declaration_occurrences.any(it.line == selection.start.line
			&& it.start_char == selection.start.char && it.end_char == selection.end.char) {
			continue
		}
		if require_public && !source_declaration_is_public(candidate.uri, sym, app) {
			continue
		}
		if previous := found {
			// A C implementation overrides the portable function of the same
			// source basename, for example math/sin.c.v over math/sin.v.
			if sym.kind != sym_kind_function || found_kind != sym_kind_function {
				return IndexedSourceDefinition{}
			}
			if previous.uri.ends_with('.c.v') && previous.uri[..previous.uri.len - 4] + '.v' == candidate.uri {
				continue
			}
			if !candidate.uri.ends_with('.c.v') || candidate.uri[..candidate.uri.len - 4] + '.v' != previous.uri {
				return IndexedSourceDefinition{}
			}
		}
		found_kind = sym.kind
		found = Location{
			uri:   candidate.uri
			range: selection
		}
	}
	return IndexedSourceDefinition{
		location:     found
		no_candidate: found == none && app.index_is_complete_for_scope(IndexScope{ dir: dir })
	}
}

// evict_definition_cache bounds the per-scope definition lookup. The key
// includes the active test filename, so each test file visited retains its
// own map: without a bound a session that touches many test files keeps them
// all, including after the files close or disappear. Stale generations can
// never hit again, so they go first; any remaining overflow drops arbitrary
// entries until the cache is back under half the cap.
fn (mut app App) evict_definition_cache() {
	if app.definition_cache.len <= definition_cache_max_entries {
		return
	}
	for key, entry in app.definition_cache {
		if app.definition_cache.len <= definition_cache_max_entries / 2 {
			break
		}
		if entry.generation != app.index_generation {
			app.definition_cache.delete(key)
		}
	}
	for key, _ in app.definition_cache {
		if app.definition_cache.len <= definition_cache_max_entries / 2 {
			break
		}
		app.definition_cache.delete(key)
	}
}

// evict_module_completions_cache bounds the merged per-directory completion
// list. The key includes the active test filename for the same reason as the
// definition cache above: stale generations go first, then arbitrary entries.
fn (mut app App) evict_module_completions_cache() {
	if app.module_completions_cache.len <= module_completions_cache_max_entries {
		return
	}
	for key, entry in app.module_completions_cache {
		if app.module_completions_cache.len <= module_completions_cache_max_entries / 2 {
			break
		}
		if entry.generation != app.index_generation {
			app.module_completions_cache.delete(key)
		}
	}
	for key, _ in app.module_completions_cache {
		if app.module_completions_cache.len <= module_completions_cache_max_entries / 2 {
			break
		}
		app.module_completions_cache.delete(key)
	}
}

// cached_definition_symbols returns the symbol -> declarations lookup for one
// scope of closed files, rebuilding it after a new module scan.
fn (mut app App) cached_definition_symbols(key string, dir string, expected_module string,
	active_file_names map[string]bool, generation u64) map[string][]DefinitionCandidate {
	if cached := app.definition_cache[key] {
		if cached.generation == generation && cached.open_uris == app.open_files.keys() {
			return cached.by_symbol
		}
	}
	mut by_symbol := map[string][]DefinitionCandidate{}
	for uri in app.indexed_uris_in_dir(dir) {
		if uri in app.open_files || os.file_name(uri_to_path(uri)) !in active_file_names {
			continue
		}
		entry := app.symbol_index[uri] or { continue }
		if entry.module_name != expected_module {
			continue
		}
		for sym in entry.symbols() {
			if !source_definition_kind_is_supported(sym.kind) {
				continue
			}
			name := extract_simple_fn_name(sym.name)
			if name == '' {
				continue
			}
			by_symbol[name] << DefinitionCandidate{
				uri: uri
				sym: sym
			}
		}
	}
	app.evict_definition_cache()
	app.definition_cache[key] = DefinitionCache{
		open_uris:  app.open_files.keys()
		generation: generation
		by_symbol:  by_symbol
	}
	return by_symbol
}

// resolve_indexed_definition finds declarations using the source index and
// receiver types that can be inferred from the source.
fn (mut app App) resolve_indexed_definition(uri string, position Position) ?Location {
	return app.resolve_source_definition(uri, position, false)
}

// Navigation can jump to an ordinary local declaration in the current
// buffer. Reference and rename searches still need a cross-file identity.
fn (app &App) local_navigation_target(uri string, lines []string, position Position, symbol string, occurrences []TokenOccurrence) ?Location {
	bindings := app.local_scope_bindings_in_lines(lines, position).filter(it.name == symbol)
	if bindings.len != 1 { return none }
	binding := bindings[0]
	if binding.line < 0 || binding.line >= position.line || binding.column < 0 { return none }
	line := lines[binding.line]
	end := binding.column + symbol.len
	if end > line.len || line[..binding.column].trim_space() !in ['', 'mut']
		|| line[binding.column..end] != symbol || !line[end..].trim_left(' \t').starts_with(':=') {
		return none
	}
	start_col := byte_to_encoded_col(line, binding.column, app.position_encoding)
	end_col := byte_to_encoded_col(line, end, app.position_encoding)
	if !occurrences.any(it.line == binding.line && it.start_char == start_col && it.end_char == end_col) {
		return none
	}
	return Location{
		uri:   uri
		range: LSPRange{
			start: Position{binding.line, start_col}
			end:   Position{binding.line, end_col}
		}
	}
}

fn (mut app App) resolve_source_definition(uri string, position Position, navigate bool) ?Location {
	content := app.index_source_for(uri) or { return none }
	lines := content.split_into_lines()
	if position.line < 0 || position.line >= lines.len || position.char < 0 {
		return none
	}
	line := lines[position.line]
	start, end := find_word_bounds_at_col(line, position.char, app.position_encoding)
	if start < 0 || end <= start {
		return none
	}
	symbol := substr_by_char_bounds(line, start, end, app.position_encoding)
	if symbol == '' {
		return none
	}
	// `it` can be introduced implicitly by array operations such as filter/map,
	// and `err` is implicit inside `or {}` blocks. Text-only indexing cannot
	// distinguish either binding from a top-level symbol.
	if symbol == 'it' || symbol == 'err' {
		return none
	}
	// Reuse the reference tokenizer to reject identifier-shaped text in comments
	// and string literals while still accepting executable string interpolations.
	file_occurrences := app.occurrences_for(uri)
	occurrences := file_occurrences[symbol] or { return none }
	if !occurrences.any(it.line == position.line && it.start_char == start && it.end_char == end) {
		return none
	}
	start_byte := encoded_col_to_byte(line, start, app.position_encoding)
	end_byte := encoded_col_to_byte(line, end, app.position_encoding)
	if source_line_is_module_or_import_declaration(lines, position.line) {
		// An import-line name or a module declaration names the module: jump
		// to the module's own `module X` line instead of the compiler.
		return app.module_declaration_location(uri, content, symbol)
	}
	if module_decl := app.module_qualifier_declaration(uri, content, lines, symbol, position) {
		return module_decl
	}
	if content.contains('@[') && source_occurrence_is_attribute(lines, position.line, start_byte) {
		return none
	}
	if 'enum' in file_occurrences
		&& source_occurrence_is_enum_member_declaration(content, symbol, position.line) {
		return none
	}
	if source_occurrence_is_method_declaration(lines, position.line, start_byte) {
		return none
	}
	if 'interface' in file_occurrences
		&& source_occurrence_is_interface_method_signature(lines, position.line, start_byte, end_byte) {
		return none
	}
	if source_occurrence_has_compile_time_prefix(line, start_byte) {
		return none
	}
	if source_line_is_hash_directive(lines, position.line)
		|| ('asm' in file_occurrences && source_occurrence_is_asm_block(lines, position.line, end_byte))
		|| ('sql' in file_occurrences && source_occurrence_is_sql_expression(lines, position.line, start_byte)) {
		return none
	}
	if source_occurrence_has_dot_suffix(line, end_byte) {
		if symbol == 'C' || symbol == 'JS' || symbol in parse_import_aliases(content) {
			return none
		}
	}
	if_occurrences := file_occurrences['if'] or { []TokenOccurrence{} }
	if source_occurrence_has_colon_suffix(line, end_byte)
		|| source_occurrence_is_goto_target(line, start_byte)
		|| source_occurrence_is_compile_time_condition(lines, position.line, start_byte, if_occurrences, app.position_encoding) {
		return none
	}
	alias, has_member_access, standalone_qualifier := member_qualifier_at_cursor(line, end, app.position_encoding)
	requesting_path := uri_to_path(uri)
	active_test_file_name := if requesting_path.ends_with('_test.v') {
		os.file_name(requesting_path)
	} else {
		''
	}
	if has_member_access {
		receiver := member_expression_at_cursor(line, end, app.position_encoding)
		imports := parse_import_aliases(content)
		if standalone_qualifier && alias == receiver {
			if module_path := imports[alias] {
				if !app.local_scope_bindings_in_lines(lines, position).any(it.name == alias) {
					module_dir := app.resolve_indexed_import_module_dir(module_path, os.dir(requesting_path))
					result := app.find_indexed_source_definition(module_dir, symbol, '', true,
						module_path.all_after_last('.'))
					return result.location
				}
			}
		}
		// Static calls are qualified by a type. A dotted type must be
		// qualified by an import visible in this file.
		if alias == receiver && is_type_name(receiver) {
			qualifier := receiver.all_before_last('.')
			if standalone_qualifier
				|| (qualifier in imports && !app.local_scope_bindings_in_lines(lines, position).any(it.name == qualifier)) {
				decl := app.type_declaration(uri, content, receiver)
				if decl.kind !in ['', 'builtin', 'interface'] {
					test_file := if decl.require_public { '' } else { active_test_file_name }
					result := app.find_indexed_source_definition(decl.dir, '${decl.name}.${symbol}',
						test_file, decl.require_public, decl.module_name)
					return result.location
				}
			}
		}
		receiver_type := app.infer_receiver_type_at_position(uri, content, receiver, position)
		methods := app.indexed_method_symbols(uri, content, receiver_type, symbol)
		if methods.locations.len == 1 && !methods.use_compiler {
			return methods.locations[0]
		}
		if methods.locations.len == 0 && !methods.use_compiler
			&& !line[end_byte..].trim_left(' \t').starts_with('(') {
			return app.indexed_field_location(uri, content, receiver_type, symbol)
		}
		return none
	}
	if source_occurrences_have_potential_local_binding(lines, occurrences, app.position_encoding) {
		if navigate && !source_occurrence_precedes_local_declaration(lines, position.line, end_byte)
			&& !is_for_binding_highlight(line, start_byte, end_byte) {
			return app.local_navigation_target(uri, lines, position, symbol, occurrences)
		}
		return none
	}
	result := app.find_indexed_source_definition(os.dir(requesting_path), symbol, active_test_file_name,
		false, indexed_module_name(content))
	if result.no_candidate && line[end_byte..].trim_left(' \t').starts_with('(')
		&& !parse_import_refs(content).any(lines[it.line].contains('{')) {
		builtin_dir := os.join_path(find_v_dir(), 'vlib', 'builtin')
		builtin := app.find_indexed_source_definition(builtin_dir, symbol, '', true, 'builtin')
		return builtin.location
	}
	return result.location
}

// module_declaration_location resolves a module name written on a `module` or
// `import` line to the module's own `module X` declaration: the first source
// file of the resolved module directory whose module name matches. A module
// path's last segment is looked up there; dotted paths resolve relative to the
// project root, the work directory, or the installed module folders.
fn (mut app App) module_declaration_location(requesting_uri string, content string, module_name string) ?Location {
	// The elapsed time and resolved directory make a slow import jump answer
	// "index or compiler" from one VLS_LOG trace, without a debugger.
	watch := time.new_stopwatch()
	mut resolved_dir := ''
	defer {
		log('module definition: name=${module_name} dir=${resolved_dir} elapsed_ms=${watch.elapsed().milliseconds()}')
	}
	if module_name == '' {
		return none
	}
	aliases := parse_import_aliases(content)
	if module_name in aliases {
		// A file-level declaration of the same name shadows the import, so
		// the compiler decides what the name refers to. Content-based, like
		// module_qualifier_declaration: the file may not be indexed yet.
		if find_bare_declaration_line(content.split_into_lines(), module_name) >= 0 {
			return none
		}
	}
	sym := if module_name in aliases { aliases[module_name] } else { module_name }
	leaf := sym.all_after_last('.')
	if leaf == '' {
		return none
	}
	resolved_dir = app.resolve_indexed_import_module_dir(sym, os.dir(uri_to_path(requesting_uri)))
	return app.module_name_declaration_in(resolved_dir, leaf)
}

// module_qualifier_declaration resolves a bare module qualifier such as
// `lib1` in `lib1.helper()`: a name the file imports, followed by a dot, and
// not a local binding of the same name. This keeps qualifier jumps off the
// compiler while resolving to the module's declaration, like import lines. It
// runs before the dot-suffix guard below, which would otherwise defer every
// qualifier followed by `.` to the compiler.
fn (mut app App) module_qualifier_declaration(requesting_uri string, content string, lines []string, symbol string, position Position) ?Location {
	line := lines[position.line]
	start, end := find_word_bounds_at_col(line, position.char, app.position_encoding)
	if start < 0 || end <= start {
		return none
	}
	start_byte := encoded_col_to_byte(line, start, app.position_encoding)
	end_byte := encoded_col_to_byte(line, end, app.position_encoding)
	if end_byte >= line.len || line[end_byte] != `.` {
		return none
	}
	if start_byte > 0 && line[start_byte - 1] == `.` {
		return none
	}
	name := substr_by_char_bounds(line, start, end, app.position_encoding)
	if name == '' || name != symbol || name !in parse_import_aliases(content) {
		return none
	}
	if app.local_scope_bindings(content, position).any(it.name == name) {
		return none
	}
	// A file-level declaration of the same name shadows the import
	// (`fn util()` beside `import math as util`), so the compiler decides.
	// This mirrors the dot-suffix deferral below, narrowed to the shadowed
	// case so unshadowed qualifiers still resolve from the index.
	if find_bare_declaration_line(lines, name) >= 0 {
		return none
	}
	return app.module_declaration_location(requesting_uri, content, name)
}

// module_name_declaration_in reads the declaration from an active source file.
// Prefer the conventional module file so opening the target or refreshing the
// workspace index does not change where the next jump goes.
fn (mut app App) module_name_declaration_in(dir string, module_name string) ?Location {
	if dir == '' || dir == '/' || app.path_is_in_removed_workspace(dir) || !os.is_dir(dir) {
		return none
	}
	preferred := '${module_name}.v'
	active := app.active_indexed_source_file_names(dir, '')
	mut names := active.keys().filter(it != preferred && !it.ends_with('.js.v'))
	names.sort()
	if preferred in active {
		names.prepend(preferred)
	}
	open_uris := app.open_index_uris_by_path()
	normalized_dir := normalized_index_path(dir)
	mut bytes_left := app.project_index_byte_budget()
	for name in names {
		path := os.join_path(dir, name)
		if os.is_link(path) && !path_is_within(normalized_index_path(path), normalized_dir) {
			continue
		}
		uri := index_uri_for_path(path, open_uris)
		limit := if bytes_left < index_max_file_bytes { bytes_left } else { index_max_file_bytes }
		text := app.open_files[uri] or {
			source_index_read_bounded(path, limit) or { continue }
		}
		if u64(text.len) > limit {
			continue
		}
		bytes_left -= u64(text.len)
		masked := v_source_code_mask(text).bytestr()
		for line, raw in masked.split_into_lines() {
			code := raw.trim_left(' \t')
			if !code.starts_with('module ') && !code.starts_with('module\t') {
				continue
			}
			name_and_tail := code['module'.len..].trim_left(' \t')
			if name_and_tail.trim_right(' \t') != module_name {
				break
			}
			original := text.split_into_lines()[line]
			col := raw.len - name_and_tail.len
			return TokenOccurrence{
				line:       line
				start_char: byte_to_encoded_col(original, col, app.position_encoding)
				end_char:   byte_to_encoded_col(original, col + module_name.len, app.position_encoding)
			}.location(uri)
		}
	}
	return none
}

// find_bare_declaration_line is find_declaration_line for a name used alone, not
// after a value and a dot: a method is never its declaration, as the method
// `value` of builtin's `DenseArray` is not that of a local named `value`.
fn find_bare_declaration_line(lines []string, symbol string) int {
	for i, raw_line in lines {
		line := raw_line.trim_space()
		stripped := if line.starts_with('pub ') { line[4..] } else { line }
		if stripped.starts_with('fn (') {
			continue
		}
		if find_declaration_line([raw_line], symbol) == 0 {
			return i
		}
	}
	return -1
}

// find_declaration_line searches `lines` for a top-level declaration whose name
// exactly matches `symbol` and returns its 0-based line index, or -1 if not found.
fn find_declaration_line(lines []string, symbol string) int {
	for i, raw_line in lines {
		line := raw_line.trim_space()
		stripped := if line.starts_with('pub ') { line[4..] } else { line }
		decl_prefixes := ['fn ', 'struct ', 'enum ', 'interface ', 'type ', 'const ']
		for prefix in decl_prefixes {
			if stripped.starts_with(prefix) {
				rest := stripped[prefix.len..]
				// Handle method receivers: fn (recv) name(
				actual_rest := if rest.starts_with('(') {
					close_idx := rest.index(')') or { break }
					rest[close_idx + 1..].trim_space()
				} else {
					rest
				}
				// A generic declaration writes its type parameters after its
				// name: `fn first[T](`, `struct Box[T] {`.
				name := first_word_paren(actual_rest).all_before('[')
				if name == symbol {
					return i
				}
				break
			}
		}
	}
	return -1
}

// extract_doc_comment walks backward from `decl_line` collecting consecutive
// `//` comment lines (V's vdoc convention) and returns them as Markdown (see
// doc_comment_markdown).
fn extract_doc_comment(lines []string, decl_line int) string {
	mut comments := []string{}
	mut i := decl_line - 1
	// The attributes of a declaration sit between it and its documentation.
	for i >= 0 && lines[i].trim_space().starts_with('@[') {
		i--
	}
	for i >= 0 {
		trimmed := lines[i].trim_space()
		if trimmed.starts_with('//') {
			comments << trimmed[2..]
			i--
		} else {
			break
		}
	}
	if comments.len == 0 {
		return ''
	}
	return doc_comment_markdown(comments.reverse())
}

// doc_comment_markdown renders the lines of a doc comment, each as written
// after its `//`, as Markdown: a line of text on its own line (a hard line
// break), the lines of a ``` block as written but for the space after `//`,
// and consecutive `Example: <code>` lines, which `v doc` shows as V code, as a
// ```v block under `Example:` or `Examples:`.
fn doc_comment_markdown(comments []string) string {
	mut out := []string{cap: comments.len + 4}
	mut in_block := false
	mut i := 0
	for i < comments.len {
		if !in_block {
			mut examples := []string{}
			for i < comments.len {
				examples << inline_doc_example(comments[i]) or { break }
				i++
			}
			if examples.len > 0 {
				out << if examples.len == 1 { 'Example:  ' } else { 'Examples:  ' }
				out << '```v'
				out << examples
				out << '```'
				continue
			}
		}
		text := comments[i].trim_space()
		if text.starts_with('```') {
			in_block = !in_block
			out << text
		} else if in_block {
			mut code := comments[i]
			if code.starts_with(' ') {
				code = code[1..]
			}
			out << code.trim_right(' \t')
		} else {
			// Two trailing spaces: a hard line break, so that each line of the
			// comment shows on its own line.
			out << text + '  '
		}
		i++
	}
	if in_block {
		out << '```'
	}
	if out.len > 0 && out.last().ends_with('  ') {
		out[out.len - 1] = out.last()[..out.last().len - 2]
	}
	return out.join('\n')
}

// inline_doc_example is the code of a doc comment line `Example: <code>`,
// given as written after its `//`: how vlib documents most of its examples.
fn inline_doc_example(comment string) ?string {
	text := comment.trim_space()
	if !text.starts_with('Example: ') {
		return none
	}
	code := text['Example: '.len..].trim_space()
	if code == '' {
		return none
	}
	return code
}

// get_module_name extracts the module name declared in V source content.
// Returns '' if no module declaration is found.
fn get_module_name(content string) string {
	mut scan_state := ImportScanState{}
	mut start := 0
	for start < content.len {
		end := content.index_after('\n', start) or { content.len }
		trimmed := source_line_import_code(content[start..end], mut scan_state).trim_space()
		if trimmed.starts_with('module ') {
			name := trimmed[7..].trim_space()
			if name != '' {
				return name
			}
		}
		start = end + 1
	}
	return ''
}

// parse_imports extracts the module paths from `import` statements in `content`.
// Returns a list of module paths, e.g. ['os', 'math', 'v.util'].
fn parse_imports(content string) []string {
	return parse_import_refs(content).map(it.path)
}

// get_import_completions returns completion items for an `import` line.
// It lists vlib modules and local project modules matching the typed prefix.
fn get_import_completions(line string, work_dir string) []Detail {
	if !is_import_completion_line(line) {
		return []
	}
	trimmed := line.trim_space()
	// typed is everything after 'import', e.g. '', 'enc', 'encoding', 'encoding.'
	typed := if trimmed.len > 7 { trimmed[7..].trim_space() } else { '' }

	mut results := []Detail{}

	// Split on '.' to determine nesting level.
	// e.g. 'encoding.' → parts = ['encoding', ''], base = ['encoding'], prefix = ''
	// e.g. 'encoding.b' → parts = ['encoding', 'b'], base = ['encoding'], prefix = 'b'
	// e.g. 'enc' → parts = ['enc'], base = [], prefix = 'enc'
	parts := typed.split('.')
	base_path_parts := parts[..parts.len - 1] // all but last
	prefix := parts.last() // filter on last segment

	// Build vlib search path
	vlib_dir := os.join_path(find_v_dir(), 'vlib')
	search_dir := if base_path_parts.len > 0 {
		os.join_path(vlib_dir, base_path_parts.join(os.path_separator))
	} else {
		vlib_dir
	}

	// List matching subdirectories in vlib
	if os.is_dir(search_dir) {
		entries := os.ls(search_dir) or { [] }
		for entry in entries {
			if !entry.starts_with(prefix) {
				continue
			}
			full_path := os.join_path(search_dir, entry)
			if !os.is_dir(full_path) {
				continue
			}
			// Include dirs that contain at least one non-test .v file directly,
			// or that contain subdirectories (namespaces like encoding/).
			children := os.ls(full_path) or { [] }
			has_v := children.any(it.ends_with('.v') && !it.ends_with('_test.v'))
			has_subdir := children.any(os.is_dir(os.join_path(full_path, it)))
			if !has_v && !has_subdir {
				continue
			}
			results << Detail{
				kind:        9 // CompletionItemKind.Module
				label:       entry
				detail:      'V stdlib module'
				insert_text: entry
			}
		}
	}

	// Also add local project modules (top-level only, when no dots typed yet)
	if work_dir != '' && base_path_parts.len == 0 {
		entries := os.ls(work_dir) or { [] }
		for entry in entries {
			if !entry.starts_with(prefix) || entry.starts_with('.') {
				continue
			}
			full_path := os.join_path(work_dir, entry)
			if !os.is_dir(full_path) {
				continue
			}
			// a folder is a module to import when its files declare that module
			if entry == 'main' || declared_module_of_dir(full_path) != entry {
				continue
			}
			results << Detail{
				kind:        9
				label:       entry
				detail:      'Local module'
				insert_text: entry
			}
		}
	}

	return results
}

// find_doc_comment_for_symbol searches for the vdoc comment for `symbol` across
// multiple sources in priority order:
//  1. current file lines (already split)
//  2. other open files in app.open_files
//  3. all .v files in the project working directory
//  4. vlib/builtin/ (always, for built-in functions like println)
//  5. vlib/<module>/ for each module imported in the current file
fn (mut app App) find_doc_comment_for_symbol(symbol string, current_lines []string, current_file_uri string, imported_module string) string {
	// 1. Current file, but only for an unqualified symbol. A qualified
	// `module.symbol` must never inherit a same-named local declaration's docs.
	if imported_module == '' {
		decl_line := find_bare_declaration_line(current_lines, symbol)
		if decl_line >= 0 {
			doc := extract_doc_comment(current_lines, decl_line)
			if doc != '' {
				return doc
			}
		}
	}

	// 2 & 3. Other open files and project .v files, via the persistent index
	// (avoids re-reading and re-parsing the whole project on every hover, P1-08).
	// Scope the lookup to the current module directory, then the current project,
	// so a same-named symbol from an unrelated project/module is never used. The
	// refresh runs in the background, so the hover answers from the index as it
	// stands and never walks the project on the request thread.
	app.ensure_indexed_for_request(app.index_query_dirs())
	cur_dir := os.dir(uri_to_path(current_file_uri))
	scope_root := find_project_root(cur_dir)
	if imported_module != '' {
		rel := imported_module.replace('.', os.path_separator)
		base_dir := if scope_root != '' { scope_root } else { cur_dir }
		preferred_dir := os.join_path(base_dir, rel)
		if os.is_dir(preferred_dir) {
			indexed_doc := app.find_indexed_doc_in_scope(symbol, cur_dir, scope_root, preferred_dir)
			if indexed_doc != '' {
				return indexed_doc
			}
		}
		// A qualified stdlib symbol is likewise constrained to its imported
		// module. Do not fall through to builtin or another imported module.
		module_dir := os.join_path(app.v_dir(), 'vlib', rel)
		if os.is_dir(module_dir) {
			return app.search_doc_in_vlib_dir_cached(module_dir, symbol)
		}
		return ''
	} else if !current_file_uri.ends_with('.vsh') {
		indexed_doc := app.find_indexed_doc_in_scope(symbol, cur_dir, scope_root, '')
		if indexed_doc != '' {
			return indexed_doc
		}
	}

	// 4. vlib/builtin/ — always search for built-in symbols
	builtin_dir := os.join_path(app.v_dir(), 'vlib', 'builtin')
	if os.is_dir(builtin_dir) {
		doc := app.search_doc_in_vlib_dir_cached(builtin_dir, symbol)
		if doc != '' {
			return doc
		}
	}

	// 5. Imported stdlib modules
	current_content := app.open_files[current_file_uri] or { '' }
	for module_path in parse_imports(current_content) {
		// Convert 'v.util' → 'v/util', 'os' → 'os'
		module_rel := module_path.replace('.', os.path_separator)
		module_dir := os.join_path(app.v_dir(), 'vlib', module_rel)
		if !os.is_dir(module_dir) {
			continue
		}
		doc := app.search_doc_in_vlib_dir_cached(module_dir, symbol)
		if doc != '' {
			return doc
		}
	}

	return ''
}

// imported_module_at_symbol returns the imported module path qualifying the
// symbol at byte column `col`. It handles both `module.symbol` and
// `module.Type.static_method` access.
fn (app &App) imported_module_at_symbol(line string, col int, content string, position Position) string {
	start, _ := find_word_bounds_at_col(line, col, .utf8)
	if start <= 0 || line[start - 1] != `.` {
		return ''
	}
	aliases := parse_import_aliases(content)
	alias := get_word_before_dot(line, start - 1, .utf8)
	if alias == '' {
		return ''
	}
	if module_path := aliases[alias] {
		if app.local_scope_bindings(content, position).any(it.name == alias) {
			return ''
		}
		return module_path
	}
	qualifier_start, _ := find_word_bounds_at_col(line, start - 2, .utf8)
	if qualifier_start <= 0 || line[qualifier_start - 1] != `.` {
		return ''
	}
	module_alias := get_word_before_dot(line, qualifier_start - 1, .utf8)
	module_path := aliases[module_alias] or { return '' }
	if app.local_scope_bindings(content, position).any(it.name == module_alias) {
		return ''
	}
	return module_path
}

// static_method_doc_symbol_at keeps the receiver type in a static method name,
// e.g. `App.new` instead of bare `new`, so hover docs resolve to that method.
fn static_method_doc_symbol_at(line string, col int, symbol string) string {
	start, _ := find_word_bounds_at_col(line, col, .utf8)
	if start <= 0 || line[start - 1] != `.` {
		return symbol
	}
	receiver := get_word_before_dot(line, start - 1, .utf8)
	if receiver == '' || receiver[0] < `A` || receiver[0] > `Z` {
		return symbol
	}
	return '${receiver}.${symbol}'
}

// vlib_doc_index builds, once per directory, the map of documented top-level
// declarations a hover may ask about. vlib is immutable during a session, so
// the walk and the read of every file happen on the first hover only. Without
// it, every hover re-walked and re-read all of vlib/builtin on the request
// thread, which dominated warm hover latency.
fn (mut app App) vlib_doc_index(dir string) map[string]string {
	// Take the result the initialize worker prepared, if it has finished.
	if warm := app.vlib_doc_warm_result {
		mut prepared := map[string]string{}
		if warm.try_pop(mut prepared) == .success {
			app.vlib_doc_warm_result = none
			if app.vlib_doc_warm_dir != '' {
				app.vlib_doc_cache[app.vlib_doc_warm_dir] = prepared
			}
		}
	}
	if dir in app.vlib_doc_cache {
		return app.vlib_doc_cache[dir]
	}
	mut docs := map[string]string{}
	for v_file in os.walk_ext(dir, '.v') {
		// Skip test files to avoid false positives and improve performance
		if v_file.ends_with('_test.v') {
			continue
		}
		content := os.read_file(v_file) or { continue }
		lines := content.split_into_lines()
		for i, raw_line in lines {
			line := raw_line.trim_space()
			stripped := if line.starts_with('pub ') { line[4..] } else { line }
			if stripped.starts_with('fn (') {
				continue
			}
			mut name := ''
			for prefix in ['fn ', 'struct ', 'enum ', 'interface ', 'type ', 'const '] {
				if !stripped.starts_with(prefix) {
					continue
				}
				mut rest := stripped[prefix.len..]
				if rest.starts_with('(') {
					close_idx := rest.index(')') or { break }
					rest = rest[close_idx + 1..].trim_space()
				}
				name = first_word_paren(rest).all_before('[')
				break
			}
			if name == '' || name in docs {
				continue
			}
			doc := extract_doc_comment(lines, i)
			if doc != '' {
				docs[name] = doc
			}
		}
	}
	app.vlib_doc_cache[dir] = docs
	return docs
}

// search_doc_in_vlib_dir_cached answers from the cached per-directory index.
fn (mut app App) search_doc_in_vlib_dir_cached(dir string, symbol string) string {
	return app.vlib_doc_index(dir)[symbol]
}

// restore_line_endings rewrites the formatter's LF-only output to use the line
// terminator `original` already uses, so formatting a document never changes its
// line endings. `v fmt` normalizes every terminator to LF on every platform,
// which on Windows turns a Format Document into a whole-file CRLF-to-LF rewrite.
//
// The terminator is taken from the document's first line break: a document with
// no line break at all, or one that uses LF, is left as LF. A file whose endings
// are already mixed is normalized to its first ending.
fn restore_line_endings(original string, formatted string) string {
	if !formatted.contains('\n') || formatted.contains('\r\n') {
		return formatted
	}
	mut ending := '\n'
	for i in 0 .. original.len {
		if original[i] == `\n` {
			if i > 0 && original[i - 1] == `\r` {
				ending = '\r\n'
			}
			break
		}
	}
	if ending == '\n' {
		return formatted
	}
	return formatted.replace('\n', '\r\n')
}

fn (mut app App) formatted_source(uri string, content string) ?string {
	compiler := compiler_fingerprint()
	if cached := app.format_cache[uri] {
		if cached.compiler == compiler && cached.input == content {
			return cached.formatted
		}
	}
	temp_file := make_unique_temp_path('vls_fmt', uri_to_path(uri))
	os.write_file(temp_file, content) or {
		log('Failed to write temp file for formatting: ${err}')
		return none
	}
	defer {
		os.rm(temp_file) or {}
	}

	// With -w flag, v fmt writes the formatted content back to the temp file.
	// Read from there instead of relying on stdout capture, which is
	// unreliable on Windows MSYS2.
	result := run_v_argv(build_v_fmt_args(temp_file), '')

	if result.exit_code != 0 {
		$if debug {
			log('v fmt failed with code ${result.exit_code}: ${result.output}')
		}
		return none
	}

	// `v fmt` always writes LF, including on Windows, so a CRLF document comes
	// back with every CR stripped. Returning that verbatim would rewrite the whole
	// buffer's line endings on a plain Format Document, and the `formatted ==
	// content` check below could never hold for a CRLF file, so VLS would report
	// a change even when the code was already formatted. Put back the terminator
	// the document already uses.
	output := restore_line_endings(content, os.read_file(temp_file) or { result.output })
	// All formatting requests can reuse the last result for each document.
	// Bound the number of documents and the size of each cached result.
	if output != '' && content.len + output.len <= 1024 * 1024 {
		if app.format_cache.len >= 64 && uri !in app.format_cache {
			app.format_cache.clear()
		}
		app.format_cache[uri] = FormatCacheEntry{
			compiler:  compiler
			input:     content
			formatted: output
		}
	}
	return output
}

// format_content returns the edit needed to replace the document with its
// formatted version, along with the formatted text.
fn (mut app App) format_content(uri string, content string) ([]TextEdit, string) {
	formatted := app.formatted_source(uri, content) or { return []TextEdit{}, '' }
	if formatted == '' || formatted == content {
		return []TextEdit{}, ''
	}

	// Compute the document's true end position from line-start byte offsets, not
	// split_into_lines(): the latter drops the empty line after a trailing
	// newline, which would leave the final terminator outside the replacement and
	// let `v fmt` append an extra one (P0-08). `starts.len - 1` is the number of
	// line terminators; the final segment is the text after the last terminator
	// (empty when the file ends in a newline).
	starts := line_start_offsets(content)
	end_line := starts.len - 1
	final_segment := content[starts[end_line]..]
	end_char := byte_to_encoded_col(final_segment, final_segment.len, app.position_encoding)

	edit := TextEdit{
		range:    LSPRange{
			start: Position{
				line: 0
				char: 0
			}
			end:   Position{
				line: end_line
				char: end_char
			}
		}
		new_text: formatted
	}
	return [edit], formatted
}

// handle_formatting handles the LSP formatting request, returning edits to format the document.
fn (mut app App) handle_formatting(request Request) Response {
	params := json2.decode[DocumentFormattingParams](request.params) or {
		log('Failed to decode DocumentFormattingParams: ${err}')
		return Response{
			id:     request.id
			result: []TextEdit{}
		}
	}
	path := params.text_document.uri
	real_path := uri_to_path(path)

	content := app.open_files[path] or {
		os.read_file(real_path) or {
			log('Failed to read file for formatting: ${err}')
			return Response{
				id:     request.id
				result: []TextEdit{}
			}
		}
	}

	edits, _ := app.format_content(path, content)
	return Response{
		id:     request.id
		result: edits
	}
}

// handle_document_symbols handles the LSP documentSymbol request, returning top-level symbols.
fn (mut app App) handle_document_symbols(request Request) Response {
	params := json2.decode[DocumentSymbolParams](request.params) or {
		log('Failed to decode DocumentSymbolParams: ${err}')
		return Response{
			id:     request.id
			result: []DocumentSymbol{}
		}
	}
	uri := params.text_document.uri
	// Serve from the persistent index, refreshing this one document first so it
	// reflects the latest buffer content.
	app.reindex_uri(uri)
	if entry := app.symbol_index[uri] {
		return Response{
			id:     request.id
			result: entry.symbols()
		}
	}
	content := app.open_files[uri] or { '' }
	return Response{
		id:     request.id
		result: encode_document_symbols(parse_document_symbols(content), content.split_into_lines(), app.position_encoding)
	}
}

// InlayFnEntry caches one file's fn→return-type map for inlay hints.
struct InlayFnEntry {
	fingerprint int
	fns         map[string]string
}

// InlayFnCache maps document URIs to their parsed fn signatures. Entries are
// keyed by content fingerprint, so unchanged files are never re-read or
// re-parsed on the hot path.
@[heap]
struct InlayFnCache {
mut:
	entries map[string]InlayFnEntry
}

// inlay_fn_cache_max_entries bounds the fn-signature cache: entries are only
// added, never refreshed in place, so without a bound a long-lived session
// that changes workspaces would retain maps for every file it ever indexed.
const inlay_fn_cache_max_entries = 4096

fn new_inlay_fn_cache() &InlayFnCache {
	return &InlayFnCache{
		entries: map[string]InlayFnEntry{}
	}
}

fn (mut app App) inlay_fn_cache_store() &InlayFnCache {
	if store := app.inlay_fn_cache {
		return store
	}
	store := new_inlay_fn_cache()
	app.inlay_fn_cache = store
	return store
}

// prune_inlay_fn_cache drops fn-signature entries the session no longer holds:
// files that are neither open nor indexed. When even the live set exceeds the
// bound (a pathological workspace), the cache is cleared and rebuilt lazily,
// which keeps memory bounded at the cost of one re-parse.
fn (mut app App) prune_inlay_fn_cache() {
	mut store := app.inlay_fn_cache_store()
	if store.entries.len <= inlay_fn_cache_max_entries {
		return
	}
	for key in store.entries.keys() {
		if key !in app.open_files && key !in app.symbol_index {
			store.entries.delete(key)
		}
	}
	if store.entries.len > inlay_fn_cache_max_entries {
		store.entries.clear()
	}
}

// evict_inlay_fn_cache_under drops the fn-signature entries of the files under
// `dir_path`: the index entries they mirror were just dropped (a workspace
// folder was removed or its files re-walked), so the cache must not keep them.
fn (mut app App) evict_inlay_fn_cache_under(dir_path string) {
	mut store := app.inlay_fn_cache or { return }
	d := dir_path.replace('\\', '/')
	for key in store.entries.keys() {
		if path_is_within(uri_to_path(key).replace('\\', '/'), d) {
			store.entries.delete(key)
		}
	}
}

// put_inlay_fn_entry parses `content` into the shared fn index unless the
// cache already holds this exact version, keyed like build_fn_index does:
// bare names plus file-stem-qualified names.
fn (mut store InlayFnCache) put_inlay_fn_entry(key string, fingerprint int, content string, stem string, mut index map[string]string) {
	if cached := store.entries[key] {
		if cached.fingerprint == fingerprint {
			for name, ret in cached.fns {
				index[name] = ret
			}
			return
		}
	}
	mut fns := map[string]string{}
	parse_fn_signatures_into(content, stem, mut fns)
	for name, ret in fns {
		index[name] = ret
	}
	store.entries[key] = InlayFnEntry{
		fingerprint: fingerprint
		fns:         fns
	}
}

// collect_inlay_fn_index builds the fn→return-type map for inlay hints from
// open buffers and the persistent symbol index instead of walking and
// re-reading the project on every request. Disk files reuse the index entry
// fingerprint, so only new or changed files are read and parsed.
fn (mut app App) collect_inlay_fn_index(uri string, working_dir string) map[string]string {
	mut index := map[string]string{}
	if working_dir != '' && working_dir != '/' && os.is_dir(working_dir) {
		scope := app.index_scope_for_uri(uri)
		app.ensure_index_scope(scope)
	}
	mut store := app.inlay_fn_cache_store()
	// The cache only grows as files are parsed; drop what the session no
	// longer holds before it can retain every file ever indexed.
	app.prune_inlay_fn_cache()
	// Open buffers are authoritative; parse them directly without disk I/O.
	for open_uri, open_content in app.open_files {
		if open_uri == uri {
			continue
		}
		stem := os.file_name(uri_to_path(open_uri)).replace('.v', '')
		store.put_inlay_fn_entry(open_uri, open_content.hash(), open_content, stem, mut index)
	}
	// Disk files: reuse the symbol index fingerprint so unchanged files are
	// never re-read or re-parsed on the hot path.
	if working_dir != '' && working_dir != '/' && os.is_dir(working_dir) {
		dir_norm := working_dir.replace('\\', '/')
		mut uris := app.symbol_index.keys()
		uris.sort()
		for duri in uris {
			if duri == uri || duri in app.open_files {
				continue
			}
			dpath := uri_to_path(duri)
			if !path_is_within(dpath.replace('\\', '/'), dir_norm) {
				continue
			}
			if dpath.ends_with('_test.v') {
				continue
			}
			entry := app.symbol_index[duri] or { continue }
			content := app.index_source_for(duri) or { continue }
			stem := os.file_name(dpath).replace('.v', '')
			store.put_inlay_fn_entry(duri, entry.fingerprint, content, stem, mut index)
		}
	}
	return index
}

// handle_inlay_hints handles the LSP inlayHint request, returning type hints for variables.
fn (mut app App) handle_inlay_hints(request Request) Response {
	params := json2.decode[InlayHintParams](request.params) or {
		log('Failed to decode InlayHintParams: ${err}')
		return Response{
			id:     request.id
			result: []InlayHint{}
		}
	}
	uri := params.text_document.uri
	if !app.inlay_hints_enabled_for_uri(uri) {
		return Response{
			id:     request.id
			result: []InlayHint{}
		}
	}
	content := app.open_files[uri] or { '' }
	lines := content.split_into_lines()
	start_line := params.range.start.line
	end_line := params.range.end.line

	// The compiler knows the type of every variable and the parameter names of
	// every call; the source heuristics below only run when it cannot answer.
	// Both paths report the same two LSP kinds, so the granular toggles filter
	// either answer without invalidating the compiler cache.
	if compiler_hints := app.compiler_inlay_hints(uri, content) {
		hints := app.presentation_inlay_hints(uri, content, params.range, compiler_hints)
		return Response{
			id:     request.id
			result: filter_inlay_hints_by_toggles(hints.filter(it.position.line >= start_line
				&& it.position.line <= end_line), app.inlay_hint_toggles())
		}
	}

	// Build the fn index from open buffers and the persistent symbol index
	// instead of walking and re-reading the project on every request.
	working_dir := os.dir(uri_to_path(uri))
	mut fn_index := app.collect_inlay_fn_index(uri, working_dir)

	// Only scan project directory if working_dir is a real, accessible directory.
	// Guard against fake URIs (e.g. tests using file:///test.v) which resolve
	// working_dir to '/' and would cause a full filesystem walk.
	mut imported_mods := []string{}
	if working_dir != '' && working_dir != '/' && os.is_dir(working_dir) {
		// Project files come from the symbol index now (see collect_inlay_fn_index).
		imported_mods = parse_imports(content)
	}

	// vlib module indexes are merged from a session cache below — walking and
	// parsing vlib on every inlayHint request was the dominant, needlessly
	// repeated cost.
	for mod in imported_mods {
		app.merge_vlib_module_fns(mod, mut fn_index)
	}
	// Also index functions defined in the current file (in-memory content).
	parse_fn_signatures_into(content, '', mut fn_index)

	mut hints := []InlayHint{}
	mut in_const_block := false
	for line_idx in start_line .. (end_line + 1) {
		if line_idx >= lines.len {
			break
		}
		raw := lines[line_idx]
		trimmed := raw.trim_space()

		// Skip comments and blank lines
		if trimmed == '' || trimmed.starts_with('//') {
			continue
		}

		// Track const block boundaries
		if trimmed == 'const (' {
			in_const_block = true
			continue
		}
		if in_const_block && trimmed == ')' {
			in_const_block = false
			continue
		}

		mut var_name := ''
		mut rhs := ''

		if in_const_block {
			// Inside `const (` block: lines look like `name = value`
			eq_idx := trimmed.index(' = ') or { continue }
			var_name = trimmed[..eq_idx].trim_space()
			rhs = trimmed[eq_idx + 3..].trim_space()
		} else if trimmed.starts_with('const ') && trimmed.contains(' = ') {
			// Single-line const: `const name = value`
			after_const := trimmed[6..]
			eq_idx := after_const.index(' = ') or { continue }
			var_name = after_const[..eq_idx].trim_space()
			rhs = after_const[eq_idx + 3..].trim_space()
		} else {
			// Short variable declaration: `name := value` or `mut name := value`
			assign_idx := trimmed.index(' := ') or { continue }
			lhs := trimmed[..assign_idx].trim_space()
			rhs = trimmed[assign_idx + 4..].trim_space()
			var_name = lhs
			if lhs.starts_with('mut ') {
				var_name = lhs[4..].trim_space()
			}
		}

		// Skip multi-assignment or invalid identifiers
		if var_name.contains(' ') || var_name.contains(',') || var_name == '' {
			continue
		}

		// Strip error-handling suffix from RHS: `os.read_file(p) or { [] }` → `os.read_file(p)`
		mut clean_rhs := rhs
		if or_idx := rhs.index(' or ') {
			clean_rhs = rhs[..or_idx].trim_space()
		}
		if q_idx := rhs.index(' ?') {
			_ = q_idx // optional chaining — leave as is
		}

		// Try literal inference first, then fn index lookup
		mut inferred := infer_type_from_literal(clean_rhs)
		if inferred == '' {
			inferred = lookup_fn_return_type(clean_rhs, fn_index)
			// Strip result/optional prefix for display: `!string` → `string`, `?string` → `?string`
			if inferred.starts_with('!') {
				inferred = inferred[1..]
			}
		}
		if inferred == '' {
			continue
		}

		// Position the hint right after the variable name in the raw line. The
		// byte offset is re-encoded into the client's encoding (P0-01/P2-07).
		name_col := raw.index(var_name) or { continue }
		hints << InlayHint{
			position:     Position{
				line: line_idx
				char: byte_to_encoded_col(raw, name_col + var_name.len, app.position_encoding)
			}
			label:        ': ${inferred}'
			kind:         inlay_hint_kind_type
			padding_left: false
		}
	}

	return Response{
		id:     request.id
		result: filter_inlay_hints_by_toggles(app.presentation_inlay_hints(uri, content, params.range,
			hints), app.inlay_hint_toggles())
	}
}

// inlay_hint_variable_types_disabled_key and
// inlay_hint_parameter_names_disabled_key are reserved entries of
// inlay_hint_cache holding the granular inlay-hint switches: a present entry
// means the client disabled that kind, an absent one means it is enabled, so
// a fresh server shows every hint exactly as before. Each key holds a space,
// which a document URI never holds raw, so the per-URI cache logic never
// reads them as a document. They live in the cache because App is declared
// in another file: no new server state can be added from here, and a module
// global would need `-enable-globals`, which the build does not pass.
const inlay_hint_variable_types_disabled_key = 'vls inlay variable types disabled'
const inlay_hint_parameter_names_disabled_key = 'vls inlay parameter names disabled'

// InlayHintToggles carries the granular inlay-hint switches of
// `vls.inlayHints`: `variable_types` filters the type hints (kind 1) and
// `parameter_names` filters the parameter hints (kind 2, which also covers
// the field names of positional struct literals: the compiler reports both
// with the same kind, so they cannot be toggled apart downstream).
struct InlayHintToggles {
mut:
	variable_types  bool = true
	parameter_names bool = true
}

// inlay_hint_toggles reports the granular switches, both enabled unless the
// client disabled them through workspace/didChangeConfiguration.
fn (app &App) inlay_hint_toggles() InlayHintToggles {
	return InlayHintToggles{
		variable_types:  inlay_hint_variable_types_disabled_key !in app.inlay_hint_cache
		parameter_names: inlay_hint_parameter_names_disabled_key !in app.inlay_hint_cache
	}
}

// set_inlay_hint_toggles stores the granular switches for the inlayHint
// requests that follow. It takes effect without a restart and without
// invalidating the cached compiler hints, which the toggles filter after.
fn (mut app App) set_inlay_hint_toggles(toggles InlayHintToggles) {
	if toggles.variable_types {
		app.inlay_hint_cache.delete(inlay_hint_variable_types_disabled_key)
	} else {
		app.inlay_hint_cache[inlay_hint_variable_types_disabled_key] = CachedInlayHints{}
	}
	if toggles.parameter_names {
		app.inlay_hint_cache.delete(inlay_hint_parameter_names_disabled_key)
	} else {
		app.inlay_hint_cache[inlay_hint_parameter_names_disabled_key] = CachedInlayHints{}
	}
}

// inlay_hint_kind_allowed reports whether a hint of `kind` survives the
// granular toggles. A kind the toggles do not know passes through, so a
// newer compiler reporting a new kind keeps showing it.
fn inlay_hint_kind_allowed(kind int, toggles InlayHintToggles) bool {
	if kind == inlay_hint_kind_type {
		return toggles.variable_types
	}
	if kind == inlay_hint_kind_parameter {
		return toggles.parameter_names
	}
	return true
}

// filter_inlay_hints_by_toggles drops the hint kinds the client disabled.
// With every toggle on it returns the input unchanged.
fn filter_inlay_hints_by_toggles(hints []InlayHint, toggles InlayHintToggles) []InlayHint {
	if toggles.variable_types && toggles.parameter_names {
		return hints
	}
	return hints.filter(inlay_hint_kind_allowed(it.kind, toggles))
}

struct CachedInlayHints {
	stamp string
	hints []InlayHint
}

// compiler_inlay_hints returns every inlay hint of the document, computed by the
// compiler's `ih^` line-info mode, or none when the compiler gave no answer
// (e.g. on a syntax error). Editors ask again on every scroll, so the answer is
// reused until this document or any other open one changes.
fn (mut app App) compiler_inlay_hints(uri string, content string) ?[]InlayHint {
	// log() checks the env itself, but its arguments are built first: guard the
	// clock read and the interpolated strings so disabled logging costs only
	// the check on this frequently called path.
	logging := logging_is_enabled()
	mut stamp_started := i64(0)
	if logging {
		stamp_started = time.now().unix_milli()
	}
	stamp := app.inlay_hint_stamp(uri, content)
	if logging {
		log('inlay hints: stamp took ${time.now().unix_milli() - stamp_started} ms ${uri}')
	}
	if cached := app.inlay_hint_cache[uri] {
		if cached.stamp == stamp {
			if logging {
				log('inlay hints: cache hit ${uri}')
			}
			return cached.hints
		}
		if logging {
			log('inlay hints: cache miss, stamp changed ${uri}')
		}
	} else {
		if logging {
			log('inlay hints: cache miss, no entry ${uri}')
		}
	}
	result := app.run_v_line_info(.inlay_hint, uri, '1:ih^1')
	if result is []InlayHint {
		app.inlay_hint_cache[uri] = CachedInlayHints{
			stamp: stamp
			hints: result
		}
		return result
	}
	return none
}

// inlay_hint_stamp identifies the state the hints were computed from: the
// document's text, the versions of all open documents, and the revision of its
// project (bumped when a file that is not open changes on disk), since a
// signature edited in another file changes the parameter names shown here.
fn (mut app App) inlay_hint_stamp(uri string, content string) string {
	mut versions := []string{cap: app.open_files_versions.len}
	for open_uri, version in app.open_files_versions {
		versions << '${open_uri}=${version}'
	}
	versions.sort()
	stamp := '${app.project_generation(uri)}\n${versions.join(';')}\n${content}'
	if app.watched_files_active {
		return stamp
	}
	// Without file watchers, a file that is not open changes on disk without a
	// notification: what the files of the project are on disk is part of it.
	return stamp + '\n' + app.project_disk_fingerprint(app.generation_key(uri))
}

// project_disk_max_files is how many `.v` files of a project the stamp of its
// inlay hints looks at on disk (see project_disk_fingerprint).
const project_disk_max_files = 5000
const project_disk_max_bytes = u64(8 * 1024 * 1024)

// project_disk_fingerprint is what the `.v` files under `root` are on disk:
// their paths, metadata and content hashes, bounded by project_disk_max_files
// and the same directory exclusions and symlink rules as the workspace index.
fn (mut app App) project_disk_fingerprint(root string) string {
	if root == '' || os.dir(root) == root
		|| (root.len >= 2 && root[1] == `:` && root.trim_right('/\\').len == 2)
		|| !os.is_dir(root) {
		return ''
	}
	// Inlay hints stamp every request. A memo from the current generation is
	// exact: every known mutation bumps it. Otherwise the TTL covers only
	// silent external edits, inside the index's own unwatched refresh window.
	if memo := app.disk_fingerprint_memo[root] {
		if memo.generation == app.index_generation
			|| time.now().unix_milli() - memo.at_ms < disk_fingerprint_ttl_ms {
			return memo.fp
		}
	}
	mut files := []string{}
	mut complete := collect_v_files_bounded(root, project_disk_max_files, mut files)
	files.sort()
	mut parts := []string{cap: int_min(files.len, project_disk_max_files)}
	mut bytes_read := u64(0)
	for path in files {
		info := os.stat(path) or {
			complete = false
			continue
		}
		if info.size > index_max_file_bytes || info.size > project_disk_max_bytes - bytes_read {
			complete = false
			continue
		}
		// The diagnostics fingerprint already keeps a content hash gated on
		// (size, inode, mtime). Reuse it instead of opening and hashing every
		// file on each inlay-hint request from a client without file watchers.
		key := normalize_overlay_path(path)
		mut hash := 0
		mut length := 0
		memo := app.content_memo[key]
		memo_current := memo.valid && memo.size == info.size && memo.mtime == info.mtime
			&& memo.inode == info.inode
		if memo_current {
			hash = memo.hash
			length = memo.len
		} else {
			mut file := os.open(path) or {
				complete = false
				continue
			}
			// A fixed read limit also bounds a file growing after its metadata.
			content := file.read_bytes(int(info.size) + 1).bytestr()
			file.close()
			if content.len != int(info.size) {
				complete = false
			}
			hash = diag_content_hash(content)
			length = content.len
			app.content_memo[key] = ContentMemo{
				valid: true
				hash:  hash
				len:   length
				inode: info.inode
				size:  info.size
				mtime: info.mtime
			}
		}
		if u64(length) > project_disk_max_bytes - bytes_read {
			complete = false
			bytes_read = project_disk_max_bytes
			continue
		}
		bytes_read += u64(length)
		parts << '${path}:${info.inode}:${info.size}:${info.mtime}:${hash}'
	}
	if !complete {
		// A partial traversal cannot establish that the cached hints are current.
		// It is not memoized either: the nano time below already defeats the
		// cache, and a partial walk must not stand for a complete one later.
		parts << 'incomplete:${time.now().unix_nano()}'
		return parts.join('\n')
	}
	fp := parts.join('\n')
	app.disk_fingerprint_memo[root] = DiskFingerprintMemo{
		fp:         fp
		at_ms:      time.now().unix_milli()
		generation: app.index_generation
	}
	return fp
}

// project_disk_fingerprint is the standalone form for callers without a
// session. Request paths use the App method, which reuses the content memo.
fn project_disk_fingerprint(root string) string {
	mut worker := &App{}
	return worker.project_disk_fingerprint(root)
}

// infer_type_from_literal returns the V type name for a simple literal RHS value,
// or '' if the type cannot be determined without compiler assistance.
fn infer_type_from_literal(rhs string) string {
	r := rhs.trim_space()
	if r == '' {
		return ''
	}
	// Boolean
	if r == 'true' || r == 'false' {
		return 'bool'
	}
	// String literals: single-quote, double-quote, or backtick
	first := r[0]
	if first == `'` || first == `"` || first == '`'[0] {
		return 'string'
	}
	// Already explicitly typed (struct/array/map init): skip
	if r.contains('{') || r.contains('[') {
		return ''
	}
	// Float literal: contains a '.' and digits only
	if r.contains('.') {
		mut is_float := true
		for c in r {
			is_float_char := (c >= `0` && c <= `9`) || c == `.` || c == `-` || c == `_`
			if !is_float_char {
				is_float = false
				break
			}
		}
		if is_float {
			return 'f64'
		}
	}
	// Integer literal: hex (0x), octal (0o), binary (0b), or plain digits
	if r.starts_with('0x') || r.starts_with('0X') || r.starts_with('0o') || r.starts_with('0b') {
		return 'int'
	}
	mut is_int := true
	for c in r {
		is_int_char := (c >= `0` && c <= `9`) || c == `-` || c == `_`
		if !is_int_char {
			is_int = false
			break
		}
	}
	if is_int && r.len > 0 {
		return 'int'
	}
	return ''
}

// extract_fn_call parses a RHS expression like `os.temp_dir()` or `get_value()`
// and returns (module_name, fn_name). Returns ('', '') if not a simple call.
// Skips method calls on receivers (e.g. `obj.method()`).
fn extract_fn_call(rhs string) (string, string) {
	r := rhs.trim_space()
	// Must end with `)` (allowing trailing comments stripped by caller)
	if !r.ends_with(')') {
		return '', ''
	}
	// Find the opening paren
	paren_idx := r.index('(') or { return '', '' }
	call_part := r[..paren_idx]

	if call_part.contains('.') {
		// Could be `module.fn` or `receiver.method` — only handle one dot
		dot_idx := call_part.last_index('.') or { return '', '' }
		mod_part := call_part[..dot_idx]
		fn_part := call_part[dot_idx + 1..]
		// Skip if module part looks like a variable (lowercase first char only heuristic
		// won't work reliably, so we allow both and let the index miss on methods)
		if mod_part == '' || fn_part == '' {
			return '', ''
		}
		return mod_part, fn_part
	}
	// Plain call: `get_value()`
	if call_part == '' {
		return '', ''
	}
	return '', call_part
}

// parse_fn_signatures_into scans V source `content` for simple fn declarations
// and populates `index` with fn_name → return_type and mod_name.fn_name → return_type.
// Only captures non-method, non-multi-return, non-void signatures.
fn parse_fn_signatures_into(content string, mod_name string, mut index map[string]string) {
	for line in content.split_into_lines() {
		trimmed := line.trim_space()
		// Match `fn name(` or `pub fn name(`
		mut after_fn := ''
		if trimmed.starts_with('pub fn ') {
			after_fn = trimmed[7..]
		} else if trimmed.starts_with('fn ') {
			after_fn = trimmed[3..]
		} else {
			continue
		}
		// Skip method receivers: `(mut app App) name(`
		if after_fn.starts_with('(') {
			continue
		}
		paren_idx := after_fn.index('(') or { continue }
		fn_name := after_fn[..paren_idx].trim_space()
		if fn_name == '' || fn_name.contains(' ') || fn_name.contains('[') {
			continue
		}
		// Find closing paren to locate return type
		close_paren := after_fn.index(')') or { continue }
		after_params := after_fn[close_paren + 1..].trim_space()
		// after_params could be: `string {`, `!string {`, `?string {`,
		// `(string, int) {` (multi-return — skip), ` {` (void — skip)
		if after_params == '' || after_params.starts_with('{') {
			continue
		}
		// Multi-return: starts with `(`
		if after_params.starts_with('(') {
			continue
		}
		// Strip trailing ` {` or just `{`
		ret := after_params.all_before('{').trim_space()
		if ret == '' {
			continue
		}
		index[fn_name] = ret
		if mod_name != '' {
			index['${mod_name}.${fn_name}'] = ret
		}
	}
}

// build_fn_index scans the given V source files and returns a map of
// fn_name → return_type and module_prefix.fn_name → return_type.
// Only captures simple (non-method, non-multi-return) signatures.
fn build_fn_index(files []string) map[string]string {
	mut index := map[string]string{}
	for fpath in files {
		content := os.read_file(fpath) or { continue }
		mod_name := os.file_name(fpath).replace('.v', '')
		parse_fn_signatures_into(content, mod_name, mut index)
	}
	return index
}

// merge_vlib_module_fns merges the fn→return-type index for a vlib module into
// `index`, building and caching it on first use. vlib source does not change
// during a session, so the walk+read+parse is done once per module rather than
// on every inlayHint request.
fn (mut app App) merge_vlib_module_fns(mod string, mut index map[string]string) {
	if mod !in app.vlib_fn_cache {
		mut built := map[string]string{}
		mod_path := mod.replace('.', '/')
		vlib_mod_dir := os.join_path(app.v_dir(), 'vlib', mod_path)
		if os.is_dir(vlib_mod_dir) {
			mut vfiles := []string{}
			for vf in os.walk_ext(vlib_mod_dir, '.v') {
				if !vf.ends_with('_test.v') {
					vfiles << vf
				}
			}
			built = build_fn_index(vfiles)
		}
		app.vlib_fn_cache[mod] = built.move()
	}
	for name, ret in app.vlib_fn_cache[mod] {
		index[name] = ret
	}
}

// lookup_fn_return_type looks up the return type of a function call RHS in the
// provided index. For qualified calls like `os.temp_dir()`, it checks both
// `os.temp_dir` and just `temp_dir`.
fn lookup_fn_return_type(rhs string, index map[string]string) string {
	mod_name, fn_name := extract_fn_call(rhs)
	if fn_name == '' {
		return ''
	}
	// Strip any error handling suffix from RHS for lookup: `os.read_file(p) or { ... }`
	// extract_fn_call already handles plain `)` endings; but callers may pass full line
	if mod_name != '' {
		qualified := '${mod_name}.${fn_name}'
		if qualified in index {
			return index[qualified]
		}
	}
	if fn_name in index {
		return index[fn_name]
	}
	return ''
}

// parse_document_symbols scans `content` line by line and extracts top-level
// V declarations: functions, methods, structs, enums, interfaces, constants,
// and type aliases. Struct fields and enum members are returned as children.
fn parse_document_symbols(content string) []DocumentSymbol {
	return parse_document_symbols_from_lines(content.split_into_lines(), source_code_lines(content))
}

// parse_document_symbols_from_lines derives document symbols from the original
// and masked source lines the workspace index already holds, avoiding a full
// masking allocation per file.
fn parse_document_symbols_from_lines(lines []string, code_lines []string) []DocumentSymbol {
	mut symbols := []DocumentSymbol{}
	for decl in scan_declarations(code_lines) {
		sym := make_symbol(decl.name, decl.kind, decl.line, lines[decl.line])
		if decl.kind in [sym_kind_field, sym_kind_enum_member] {
			symbols[symbols.len - 1].children << sym
		} else {
			symbols << sym
		}
	}
	return symbols
}

// Both the LSP tree and the compact workspace outline consume this same
// ordered stream. Fields and enum values always follow their owner.
struct SourceDeclaration {
	name string
	kind int
	line int
}

fn scan_declarations(code_lines []string) []SourceDeclaration {
	mut symbols := []SourceDeclaration{}
	// Track whether we are inside a struct or enum block to collect children.
	mut in_struct := false
	mut in_enum := false
	mut in_struct_attribute := false

	for i, masked in code_lines {
		// Most lines inside functions cannot start declarations. Avoid
		// copying their indentation and body into a trimmed string.
		mut first := 0
		for first < masked.len && masked[first].is_space() { first++ }
		if first == masked.len { continue }
		if !in_struct && !in_enum && masked[first] !in [`p`, `f`, `s`, `e`, `i`, `c`, `t`] {
			continue
		}
		line := masked.trim_space()

		// Skip blank lines and pure comment lines
		if line == '' || line.starts_with('//') {
			continue
		}

		// Closing brace ends a struct/enum body
		if line == '}' {
			in_struct = false
			in_enum = false
			in_struct_attribute = false
			continue
		}

		// Inside a struct body — collect field names
		if in_struct {
			if in_struct_attribute {
				if line.contains(']') {
					in_struct_attribute = false
				}
				continue
			}
			if line.starts_with('@[') {
				in_struct_attribute = !line.contains(']')
				continue
			}
			// Field lines look like `name  Type` or `mut:` / `pub:` etc.
			// Skip access modifier lines
			if line == 'mut:' || line == 'pub:' || line == 'pub mut:' || line == '__global:' {
				continue
			}
			// First token before whitespace is the field name
			field_name := first_word(line)
			if field_name != '' && !field_name.starts_with('//') {
				symbols << SourceDeclaration{field_name, sym_kind_field, i}
			}
			continue
		}

		// Inside an enum body — collect member names
		if in_enum {
			member_name := first_word(line)
			if member_name != '' && !member_name.starts_with('//') {
				symbols << SourceDeclaration{member_name, sym_kind_enum_member, i}
			}
			continue
		}

		// Collect an optional leading `pub ` so we can strip it for name extraction
		stripped := if line.starts_with('pub ') { line[4..] } else { line }

		if stripped.starts_with('fn ') {
			name := extract_fn_name(stripped[3..])
			if name == '' {
				continue
			}
			kind := if name.contains(') ') {
				// receiver present → method
				sym_kind_method
			} else {
				sym_kind_function
			}
			symbols << SourceDeclaration{name, kind, i}
		} else if stripped.starts_with('struct ') {
			name := first_word(stripped[7..])
			if name != '' {
				symbols << SourceDeclaration{name, sym_kind_struct, i}
				// Enter struct body if the opening brace is on the same line
				if line.contains('{') && !line.contains('}') {
					in_struct = true
					in_enum = false
					in_struct_attribute = false
				}
			}
		} else if stripped.starts_with('enum ') {
			name := first_word(stripped[5..])
			if name != '' {
				symbols << SourceDeclaration{name, sym_kind_enum, i}
				if line.contains('{') && !line.contains('}') {
					in_enum = true
					in_struct = false
				}
			}
		} else if stripped.starts_with('interface ') {
			name := first_word(stripped[10..])
			if name != '' {
				symbols << SourceDeclaration{name, sym_kind_interface, i}
				// Enter the interface body if the opening brace is on the same
				// line, so its members are collected as fields like a struct's.
				if line.contains('{') && !line.contains('}') {
					in_struct = true
					in_enum = false
					in_struct_attribute = false
				}
			}
		} else if stripped.starts_with('const ') {
			name := extract_const_name(stripped[6..])
			if name != '' {
				symbols << SourceDeclaration{name, sym_kind_constant, i}
			}
		} else if stripped.starts_with('type ') {
			name := first_word(stripped[5..])
			if name != '' {
				symbols << SourceDeclaration{name, sym_kind_class, i}
			}
		}
	}

	return symbols
}

// make_symbol builds a DocumentSymbol covering the single line `line_idx`.
fn make_symbol(name string, kind int, line_idx int, raw_line string) DocumentSymbol {
	// The name alone, without the type parameters a generic declaration writes
	// after it, `first` of `first[T]`: its uses name it so.
	selection_name := if kind == sym_kind_method {
		extract_simple_fn_name(name)
	} else {
		name.all_before('[')
	}
	mut col_start := raw_line.index(selection_name) or { 0 }
	if kind == sym_kind_method {
		// A receiver type can contain the method name as an identifier. Search
		// after the receiver so selectionRange points at the declared method.
		if receiver_end := raw_line.index(')') {
			if method_offset := raw_line[receiver_end + 1..].index(selection_name) {
				col_start = receiver_end + 1 + method_offset
			}
		}
	}
	col_end := col_start + selection_name.len
	line_range := LSPRange{
		start: Position{
			line: line_idx
			char: 0
		}
		end:   Position{
			line: line_idx
			char: raw_line.len
		}
	}
	sel_range := LSPRange{
		start: Position{
			line: line_idx
			char: col_start
		}
		end:   Position{
			line: line_idx
			char: col_end
		}
	}
	return DocumentSymbol{
		name:            name
		kind:            kind
		range:           line_range
		selection_range: sel_range
		children:        []DocumentSymbol{}
	}
}

// extract_fn_name returns the function/method name including a receiver if
// present, e.g. "(mut App) foo" → "(mut App) foo", "main" → "main".
// The input is everything after the leading `fn ` (and optional `pub `).
fn extract_fn_name(after_fn string) string {
	t := after_fn.trim_space()
	if t == '' {
		return ''
	}
	if t.starts_with('(') {
		// method: (recv) name(params...
		close_idx := t.index(')') or { return '' }
		rest := t[close_idx + 1..].trim_space()
		name := first_word_paren(rest)
		if name == '' {
			return ''
		}
		receiver := t[1..close_idx]
		return '(${receiver}) ${name}'
	}
	return first_word_paren(t)
}

// first_word returns the first space/tab-delimited token (stops at whitespace).
fn first_word(s string) string {
	mut end := 0
	for end < s.len && s[end] != ` ` && s[end] != `\t` && s[end] != `{` {
		end++
	}
	return s[..end].trim_space()
}

// first_word_paren returns the identifier before the first `(`, e.g.
// "foo(a int) string" → "foo".
fn first_word_paren(s string) string {
	mut end := 0
	for end < s.len && s[end] != `(` && s[end] != ` ` && s[end] != `\t` {
		end++
	}
	return s[..end].trim_space()
}

// extract_const_name handles both `const name = ...` and `const (` blocks
// by returning the identifier on the same line if available.
fn extract_const_name(after_const string) string {
	t := after_const.trim_space()
	if t == '' || t == '(' {
		return ''
	}
	return first_word(t)
}

fn (app &App) workspace_search_dirs(primary_dir string) []string {
	mut dirs := []string{}
	if primary_dir != '' && primary_dir != '/' {
		dirs << primary_dir
	}
	for root in app.workspace_roots {
		if root == '' || root == '/' {
			continue
		}
		if root !in dirs {
			dirs << root
		}
	}
	return dirs
}

// search_symbol_in_dirs returns every lexical occurrence of `symbol` across the
// indexed project, read from the reference-occurrence index rather than by
// re-walking and re-tokenizing the workspace on each request (P1-05). The
// refresh of a stale index is left to the background worker: a references
// request answers from the index as it stands.
fn (mut app App) search_symbol_in_dirs(symbol string, request_id int) []Location {
	app.ensure_indexed_for_request(app.index_query_dirs())
	app.ensure_loose_file_dirs_shallow_indexed()
	mut locations := []Location{}
	mut uris := app.symbol_index.keys()
	uris.sort()
	for uri in uris {
		if request_id in app.cancelled_requests {
			return locations
		}
		occ := app.occurrences_for(uri)
		positions := occ[symbol] or { continue }
		for p in positions {
			locations << Location{
				uri:   uri
				range: LSPRange{
					start: Position{
						line: p.line
						char: p.start_char
					}
					end:   Position{
						line: p.line
						char: p.end_char
					}
				}
			}
		}
	}
	return locations
}

// resolve_symbol_anchor resolves the canonical definition location for a symbol
// usage via compiler gd^ lookup. `ch` is a column in the client's negotiated
// encoding; it is converted to the byte column the compiler expects (P0-01).
// Returns none when the definition cannot be resolved.
fn (mut app App) resolve_symbol_anchor(uri string, line int, ch int) ?Location {
	return app.resolve_symbol_anchor_by(uri, line, ch, false)
}

// resolve_symbol_anchor_by is resolve_symbol_anchor, asking a compiler process of
// its own instead of the persistent compiler when `one_shot` is set.
fn (mut app App) resolve_symbol_anchor_by(uri string, line int, ch int, one_shot bool) ?Location {
	for probe_col in app.anchor_probe_cols(uri, line, ch) {
		byte_col := app.client_col_to_byte_col(uri, line, probe_col)
		line_info := '${line + 1}:gd^${byte_col}'
		// From the program that imports the file's module, which instantiates
		// its generic functions.
		result := if one_shot {
			app.run_v_line_info_once(.definition, uri, line_info, app.program_root(uri_to_path(uri)))
		} else {
			app.run_v_line_info(.definition, uri, line_info)
		}
		if result is Location {
			loc := result as Location
			if loc.uri != '' {
				return loc
			}
		}
	}
	return none
}

// anchor_probe_cols returns the columns to ask the compiler's gd^ lookup at for
// the name at `ch` of `line`, in the order to try them. The lookup can
// misclassify a probe exactly on the first byte of an identifier as the
// enclosing call. Indexed candidates always use that first position, so probe
// two units into the identifier (or one for a two-unit name). A one-unit or
// midpoint probe can be misclassified as the enclosing call in nested
// expressions such as `println(shared_value())`.
fn (app &App) anchor_probe_cols(uri string, line int, ch int) []int {
	mut probe_cols := []int{}
	content := app.open_files[uri] or { os.read_file(uri_to_path(uri)) or { '' } }
	lines := content.split_into_lines()
	if line >= 0 && line < lines.len {
		start, end := find_word_bounds_at_col(lines[line], ch, app.position_encoding)
		inner_offset := if end - start > 2 { 2 } else { 1 }
		inner := start + inner_offset
		// A one-unit name has no inside to probe: right after it, as in the `x` of
		// `println(x)`, the lookup still finds the name and not the enclosing call.
		if ch == start && inner > start && inner <= end {
			probe_cols << inner
		}
	}
	if probe_cols.len == 0 || probe_cols[0] == ch + 1 {
		probe_cols << ch
	}
	return probe_cols
}

fn anchor_cache_key(uri string, line int, ch int) string {
	return '${uri}:${line}:${ch}'
}

fn (mut app App) resolve_symbol_anchor_cached(uri string, line int, ch int, mut cache map[string]?Location) ?Location {
	key := anchor_cache_key(uri, line, ch)
	if key in cache {
		if cached := cache[key] {
			return cached
		}
		return none
	}
	resolved := app.resolve_symbol_anchor(uri, line, ch)
	cache[key] = resolved
	if loc := resolved {
		return loc
	}
	return none
}

fn same_anchor_location(a Location, b Location) bool {
	if a.uri != b.uri {
		return false
	}
	if a.range.start.line != b.range.start.line {
		return false
	}
	// Some compiler outputs differ by one code unit depending on context.
	delta := a.range.start.char - b.range.start.char
	return delta == 0 || delta == 1 || delta == -1
}

// reference_semantic_max_candidates bounds how many occurrences a references or
// rename request will verify with the compiler. Each verification launches a
// serial `run_v_line_info` (gd^) process, and the request loop cannot process a
// cancellation mid-scan, so an unbounded scan of a very common symbol could fire
// hundreds of serial compiles each up to compiler_timeout_ms (P1-04/P0-04). Past
// this cap the scan falls back to the unverified lexical occurrences: bounded and
// responsive, at the cost of scope precision for that one very common symbol.
const reference_semantic_max_candidates = 48

// collect_semantic_candidates returns lexical occurrences inside `scope`.
fn (mut app App) collect_semantic_candidates(symbol string, scope IndexScope) []Location {
	mut candidates := []Location{}
	mut uris := app.symbol_index.keys()
	uris.sort()
	for uri in uris {
		if !uri_is_in_index_scope(uri, scope) {
			continue
		}
		occ := app.occurrences_for(uri)
		positions := occ[symbol] or { continue }
		for p in positions {
			candidates << p.location(uri)
		}
	}
	return candidates
}

// SemanticFileSnapshot caches one candidate file's content for a scan.
struct SemanticFileSnapshot {
	content        string
	lines          []string
	if_occurrences []TokenOccurrence
}

// is_loop_binding_occurrence reports whether the occurrence at
// [start_byte, end_byte) on `line_idx` is the `item` of a `for item in items`
// binding. Loop bindings are not returned by local_scope_bindings, so the
// binding-set fast path cannot decide them and callers must defer.
fn is_loop_binding_occurrence(lines []string, line_idx int, start_byte int, end_byte int) bool {
	if line_idx < 0 || line_idx >= lines.len || start_byte < 0 || end_byte > lines[line_idx].len
		|| end_byte <= start_byte {
		return false
	}
	line := lines[line_idx]
	before := line[..start_byte]
	idx := before.last_index('for ') or { return false }
	// The `for` must start a statement, not be the tail of another identifier.
	if idx > 0 && is_ident_char(line[idx - 1]) {
		return false
	}
	// The token must still be inside the loop header: a `{` before it means
	// this is a use in the body, which local_scope_bindings does resolve.
	if before[idx..].contains('{') {
		return false
	}
	// Both `for item in items` and `for i := 0; ...` bind names the fast path
	// cannot identify; deferring either to the compiler is safe.
	return true
}

// visible_binding_keys returns the set of same-named local bindings visible at
// `pos`, keyed by declaration identity. Two occurrences reference the same
// local exactly when these sets single out the same declaration.
fn (app &App) visible_binding_keys(lines []string, pos Position, symbol string) map[string]int {
	mut keys := map[string]int{}
	for b in app.local_scope_bindings_in_lines(lines, pos) {
		if b.name == symbol {
			keys[highlight_binding_key(b.name, b.line, b.column)] = b.line
		}
	}
	return keys
}

// semantic_candidate_fast decides one references/rename candidate without the
// compiler: true accepts it, false rejects it, none defers to the existing
// compiler verification. Same-file candidates compare visible binding sets
// against the anchor; a side sitting on the binding's own declaration matches
// by (line, column) identity instead, since a line alone cannot tell same-line
// shadowing declarations apart. Bare top-level uses additionally require an
// index-resolved declaration matching the anchor.
fn (mut app App) semantic_candidate_fast(symbol string, anchor Location, anchor_keys map[string]int, anchor_member bool, anchor_is_decl bool, anchor_start_byte int, cand Location, mut file_snaps map[string]SemanticFileSnapshot, anchor_scope_unknown bool) ?bool {
	if symbol == 'it' || symbol == 'err' || anchor_scope_unknown {
		return none
	}
	if anchor_member {
		return none
	}
	snap := file_snaps[cand.uri] or {
		content := app.index_source_for(cand.uri) or { return none }
		fresh := SemanticFileSnapshot{
			content:        content
			lines:          content.split_into_lines()
			if_occurrences: app.occurrences_for(cand.uri)['if'] or { []TokenOccurrence{} }
		}
		file_snaps[cand.uri] = fresh
		fresh
	}
	cand_pos := cand.range.start
	line_text := if cand_pos.line >= 0 && cand_pos.line < snap.lines.len {
		snap.lines[cand_pos.line]
	} else {
		''
	}
	if line_text == '' {
		return none
	}
	_, cand_member, cand_standalone := member_qualifier_at_cursor(line_text, cand_pos.char, app.position_encoding)
	if cand_member {
		// A member use names its declaration through its qualifier. When the
		// index resolves it — via the import for `lib1.helper`, via receiver
		// inference for `c.bump` — and lands on the anchor, it is the same
		// use; the definition path trusts the same resolution. Anything the
		// index cannot resolve still defers to the compiler, so precision
		// never drops below the old behavior.
		if same_anchor_location(cand, anchor) {
			return true
		}
		if idx := app.resolve_indexed_definition(cand.uri, cand_pos) {
			if same_anchor_location(idx, anchor) {
				return true
			}
		}
		return none
	}
	start_byte := encoded_col_to_byte(line_text, cand_pos.char, app.position_encoding)
	end_byte := encoded_col_to_byte(line_text, cand.range.end.char, app.position_encoding)
	if is_loop_binding_occurrence(snap.lines, cand_pos.line, start_byte, end_byte) {
		return none
	}
	// A struct-literal or named-argument label (`count:` in `S{count: 2}`)
	// shares the visible locals of a same-named local but references the
	// field. Leave it to compiler verification instead of accepting it as a
	// local use.
	if occurrence_is_field_label(line_text, end_byte) {
		return none
	}
	// A multiline parameter's declaration is not recorded at its own line, and
	// a `$if` condition names the platform, not a local. Neither can be decided
	// by binding identity, so keep the compiler check for both.
	if source_occurrence_has_unresolved_type_suffix(snap.lines, cand_pos.line, start_byte, end_byte)
		|| source_occurrence_is_compile_time_condition(snap.lines, cand_pos.line, start_byte,
			snap.if_occurrences, app.position_encoding) {
		return none
	}
	if cand.uri == anchor.uri {
		cand_keys := app.visible_binding_keys(snap.lines, cand_pos, symbol)
		cand_is_decl := !source_occurrence_is_method_declaration(snap.lines, cand_pos.line, start_byte)
			&& (source_occurrence_precedes_local_declaration(snap.lines, cand_pos.line, end_byte)
				|| is_fn_parameter_highlight(line_text, start_byte, end_byte))
		// A declaration truncates its own visible set, so the set-equality
		// check below only decides uses: equal sets of uses reference the
		// same binding.
		if !cand_is_decl && cand_keys.len == anchor_keys.len {
			mut same := true
			for key, _ in anchor_keys {
				if key !in cand_keys {
					same = false
					break
				}
			}
			if same {
				if anchor_keys.len == 0 {
					if idx := app.resolve_indexed_definition(cand.uri, cand_pos) {
						if !same_anchor_location(idx, anchor) {
							return false
						}
						if highlight_candidate_is_top_level(snap.lines, line_text, cand_pos.line, start_byte, end_byte) {
							return true
						}
					}
					return none
				}
				return true
			}
		}
		if cand_is_decl && cand_pos.line == anchor.range.start.line {
			if anchor_is_decl {
				// Two declarations are one binding only for the same
				// occurrence. Both sides are occurrence bytes, so they
				// compare directly.
				if start_byte == anchor_start_byte {
					return true
				}
				return false
			}
			if visible_binding_matches(anchor_keys, cand_pos.line, start_byte) {
				return true
			}
			for key, _ in anchor_keys {
				key_line, _ := binding_key_line_col(key)
				if key_line == cand_pos.line {
					// Same line but a different (or shadowed) declaration:
					// the line alone cannot tell them apart.
					return false
				}
			}
		}
		if anchor_is_decl {
			if cand_is_decl {
				// Distinct declarations are never one binding; the shared
				// occurrence itself was accepted before the fast path.
				return false
			}
			if visible_binding_matches(cand_keys, anchor.range.start.line, anchor_start_byte) {
				return true
			}
			for key, _ in cand_keys {
				key_line, _ := binding_key_line_col(key)
				if key_line == anchor.range.start.line {
					// Same line but a different (or shadowing) use: the
					// line alone cannot tell them apart.
					return false
				}
			}
		}
		if cand_keys.len == 0 && anchor_keys.len == 0 {
			return none
		}
		return false
	}
	if idx := app.resolve_indexed_definition(cand.uri, cand_pos) {
		if !same_anchor_location(idx, anchor) {
			return false
		}
		if highlight_candidate_is_top_level(snap.lines, line_text, cand_pos.line, start_byte, end_byte) {
			return true
		}
	}
	return none
}

// semantic_anchor_is_unresolved reports an anchor whose identity the binding
// fast path cannot establish: a multiline parameter, or a `$if` condition that
// names the platform. Every candidate must then keep the compiler check.
fn semantic_anchor_is_unresolved(mut app App, uri string, lines []string, line int, start_byte int, end_byte int) bool {
	if line < 0 || line >= lines.len || start_byte < 0 || end_byte <= start_byte {
		return false
	}
	if_occurrences := app.occurrences_for(uri)['if'] or { []TokenOccurrence{} }
	return source_occurrence_has_unresolved_type_suffix(lines, line, start_byte, end_byte)
		|| source_occurrence_is_compile_time_condition(lines, line, start_byte, if_occurrences,
			app.position_encoding)
}

// search_symbol_in_dirs_semantic reads scoped candidate occurrences of `symbol`
// from the reference index and keeps only those whose compiler definition lookup
// resolves to the same declaration anchor. Compiler work is capped after scope
// filtering. References may use lexical fallback over the cap; rename may not.
fn (mut app App) search_symbol_in_dirs_semantic(symbol string, anchor Location, scope IndexScope, request_id int, allow_lexical_fallback bool) []Location {
	started_ms := time.now().unix_milli()
	app.ensure_index_scope(scope)

	mut locations := []Location{}
	mut anchor_cache := map[string]?Location{}
	// Anchor-side context for the compiler-free candidate decision below.
	anchor_content := app.index_source_for(anchor.uri) or { '' }
	anchor_lines := anchor_content.split_into_lines()
	anchor_keys := app.visible_binding_keys(anchor_lines, anchor.range.start, symbol)
	anchor_line_text := if anchor.range.start.line >= 0 && anchor.range.start.line < anchor_lines.len {
		anchor_lines[anchor.range.start.line]
	} else {
		''
	}
	_, anchor_member, _ := member_qualifier_at_cursor(anchor_line_text, anchor.range.start.char, app.position_encoding)
	anchor_start_byte := if anchor_line_text == '' {
		-1
	} else {
		encoded_col_to_byte(anchor_line_text, anchor.range.start.char, app.position_encoding)
	}
	// Compiler locations are zero-width. Recover the identifier's real end so
	// declaration detection sees the token instead of the position before it.
	mut anchor_end_col := anchor.range.end.char
	if anchor_line_text != '' && anchor_end_col <= anchor.range.start.char {
		_, token_end_col := find_word_bounds_at_col(anchor_line_text, anchor.range.start.char, app.position_encoding)
		if token_end_col > anchor.range.start.char {
			anchor_end_col = token_end_col
		}
	}
	anchor_end_byte := if anchor_line_text == '' {
		-1
	} else {
		encoded_col_to_byte(anchor_line_text, anchor_end_col, app.position_encoding)
	}
	anchor_is_decl := anchor_start_byte >= 0
		&& (source_occurrence_precedes_local_declaration(anchor_lines, anchor.range.start.line, anchor_end_byte)
			|| is_fn_parameter_highlight(anchor_line_text, anchor_start_byte, anchor_end_byte))
	anchor_scope_unknown := is_loop_binding_occurrence(anchor_lines, anchor.range.start.line,
		anchor_start_byte, anchor_end_byte)
	// The anchor itself may be a struct-literal or named-argument label. Such
	// a label is not a local reference even when its visible locals match, so
	// leave every candidate to compiler verification.
	anchor_is_field_label := anchor_end_byte >= 0
		&& occurrence_is_field_label(anchor_line_text, anchor_end_byte)
	anchor_is_unresolved := anchor_start_byte >= 0 && anchor_end_byte >= 0
		&& semantic_anchor_is_unresolved(mut app, anchor.uri, anchor_lines,
			anchor.range.start.line, anchor_start_byte, anchor_end_byte)
	// Once the anchor is a local declaration, same-named identifiers in other
	// files cannot reference it. Avoid scanning them or counting them against
	// the semantic verification budget.
	candidates := if anchor_is_decl && !anchor_member && !anchor_scope_unknown
		&& !anchor_is_field_label && !anchor_is_unresolved
		&& location_declares_local(anchor_lines, anchor.range.start, app.position_encoding) {
		app.collect_scoped_symbol_candidates(symbol, scope, anchor)
	} else {
		app.collect_semantic_candidates(symbol, scope)
	}
	if candidates.len > reference_semantic_max_candidates {
		if !allow_lexical_fallback {
			app.send_log_message('semantic-scan symbol=${symbol} candidates=${candidates.len} exceeds cap ${reference_semantic_max_candidates}; refusing scope-unsafe resolution', 2)
			return []Location{}
		}
		app.send_log_message('semantic-scan symbol=${symbol} candidates=${candidates.len} exceeds cap ${reference_semantic_max_candidates}; returning lexical occurrences', 3)
		return candidates
	}
	mut file_snaps := map[string]SemanticFileSnapshot{}
	mut fast_decisions := map[string]?bool{}
	mut ambiguous := []Location{}
	// Classify every candidate from the index before asking the compiler about
	// any of them: candidates the fast path accepts or rejects must not trigger
	// a batched V3 query.
	for cand in candidates {
		if request_id in app.cancelled_requests {
			return locations
		}
		// A definition lookup performed on the declaration itself may return no
		// location. The candidate is nevertheless safe when its indexed position
		// is the canonical anchor returned for the user's selected occurrence.
		if same_anchor_location(cand, anchor) {
			continue
		}
		if anchor_is_field_label || anchor_is_unresolved {
			ambiguous << cand
			continue
		}
		if fast := app.semantic_candidate_fast(symbol, anchor, anchor_keys, anchor_member, anchor_is_decl, anchor_start_byte, cand, mut file_snaps, anchor_scope_unknown) {
			fast_decisions[anchor_cache_key(cand.uri, cand.range.start.line, cand.range.start.char)] = fast
		} else {
			ambiguous << cand
		}
	}
	app.v3_prefetch_anchors(ambiguous, mut anchor_cache)
	for cand in candidates {
		if request_id in app.cancelled_requests {
			return locations
		}
		if same_anchor_location(cand, anchor) {
			locations << cand
			continue
		}
		key := anchor_cache_key(cand.uri, cand.range.start.line, cand.range.start.char)
		if decided := fast_decisions[key] {
			if decided {
				locations << cand
			}
			continue
		}
		resolved := app.resolve_symbol_anchor_cached(cand.uri, cand.range.start.line, cand.range.start.char, mut anchor_cache) or { continue }
		if same_anchor_location(resolved, anchor) {
			locations << cand
		}
	}
	elapsed_ms := time.now().unix_milli() - started_ms
	app.send_log_message('semantic-scan symbol=${symbol} candidates=${candidates.len} matches=${locations.len} elapsed_ms=${elapsed_ms}', 4)
	return locations
}

// handle_code_action handles the LSP codeAction request, returning quick fixes and organize imports.
fn (mut app App) handle_code_action(request Request) Response {
	params := json2.decode[CodeActionParams](request.params) or {
		$if debug {
			log('Failed to decode CodeActionParams: ${err}')
		}
		return Response{
			id:     request.id
			result: []CodeAction{}
		}
	}
	uri := params.text_document.uri
	content := app.open_files[uri] or { '' }
	lines := content.split_into_lines()
	diagnostics := params.context.diagnostics
	only := params.context.only or { []string{} }
	action_options := app.code_action_options_for_uri(uri)

	mut actions := []CodeAction{}

	// 1. Quick fixes for diagnostics.
	if code_action_kind_wanted(only, code_action_kind_quickfix) {
		for diag in diagnostics {
			message := diag.message.to_lower()
			if message.contains('unknown module') || message.contains('cannot import module') {
				line_nr := diag.range.start.line
				if line_nr >= 0 && line_nr < lines.len
					&& lines[line_nr].trim_space().starts_with('import ') {
					// Remove the whole import line. When the line has a trailing
					// terminator (a following line-start exists) delete it too by
					// ending at [line_nr+1,0), so no blank line is left behind. When
					// the import is the final line with no newline, [line_nr+1,0) is
					// out of bounds and clients may reject the whole edit, so end at
					// the final line's encoded length instead (P0-09).
					starts := line_start_offsets(content)
					end_pos := if line_nr + 1 < starts.len {
						Position{
							line: line_nr + 1
							char: 0
						}
					} else {
						Position{
							line: line_nr
							char: byte_to_encoded_col(lines[line_nr], lines[line_nr].len, app.position_encoding)
						}
					}
					edit := WorkspaceEdit{
						changes: {
							uri: [
								TextEdit{
									range:    LSPRange{
										start: Position{
											line: line_nr
											char: 0
										}
										end:   end_pos
									}
									new_text: ''
								},
							]
						}
					}
					actions << CodeAction{
						title:        'Remove unknown import'
						kind:         code_action_kind_quickfix
						is_preferred: true
						edit:         edit
						diagnostics:  [diag]
					}
				}
			}
		}
	}

	// 2. Organize Imports — only safe when every import line forms a single
	// contiguous block. If imports are separated by any other code or comments
	// we refuse the action rather than delete the intervening text (P0-09).
	if code_action_kind_wanted(only, code_action_kind_source_organize_imports) {
		if action := build_safe_organize_imports_action(uri, content, lines, app.position_encoding) {
			actions << action
		}
	}

	// 3. Fill struct literal — add the fields a literal omits, with their zero
	// values, so an incomplete literal can be completed from the lightbulb.
	if code_action_kind_wanted(only, code_action_kind_quickfix) {
		if action := app.build_fill_struct_literal_action(uri, content, params.range) {
			actions << action
		}
	}

	// 4. Extract variable — lift a pure expression into a variable of its own.
	// 5. Inline variable — fold a local that is written once back into its uses.
	// 6. Extract function — lift whole statements into a function of their own.
	// 7. Add import — the inverse of removing one, for a module the file uses.
	// 8. Implement missing members — stub the interface this struct is for.
	if code_action_kind_wanted(only, code_action_kind_quickfix) {
		if action := app.build_extract_variable_action(uri, content, params.range) {
			actions << action
		}
		if action := app.build_inline_variable_action(uri, content, params.range) {
			actions << action
		}
		if action := app.build_extract_function_action(uri, content, params.range) {
			actions << action
		}
		if action := app.build_extract_to_file_action(uri, content, params.range) {
			actions << action
		}
		if action := app.build_add_import_action(uri, content, params.range) {
			actions << action
		}
		if action_options.implement_interface {
			if action := app.build_implement_members_action(uri, content, params.range) {
				actions << action
			}
		}
	}

	// 9. Structural replace — the rule written on the line of the selection.
	if code_action_kind_wanted(only, code_action_kind_refactor) {
		rule := app.ssr_rule_at_selection(uri, params.range)
		if rule != '' {
			if action := app.build_ssr_action(uri, content, params.range, rule) {
				actions << action
			}
		} else {
			// A rule the user wrote somewhere else in the file is the one case
			// where offering nothing silently is a dead end, so the log says
			// where the rule is and what it needs. A file with no rule at all
			// stays quiet, so every ordinary request costs nothing.
			rule_line := ssr_rule_line(content)
			if rule_line >= 0 {
				rule_at := rule_line + 1
				app.send_log_message('structural replace: the rule is on line ${rule_at}, and the selection must start on it',
					2)
			}
		}
	}

	// 10. Generate test for an untested function — reads the coverage run the
	// project's `vls.json` or its editor settings point at.
	if code_action_kind_wanted(only, code_action_kind_quickfix) {
		source_path := normalize_overlay_path(os.abs_path(uri_to_path(uri)))
		actions << app.build_untested_test_actions(uri, source_path, params.range)
	}
	actions << app.build_velvet_parity_actions(uri, content, params.range, only)
	if action_options.remove_unused_imports {
		actions << app.build_unused_import_actions(uri, content, params.range, params.context.diagnostics, only)
	}

	return Response{
		id:     request.id
		result: actions
	}
}

// code_action_kind_wanted reports whether an action of `kind` should be offered
// given the client's requested `only` filter. An empty filter means "any".
// A requested kind matches if it equals or is a prefix of the action kind
// (LSP treats kinds hierarchically, e.g. 'source' covers 'source.organizeImports').
fn code_action_kind_wanted(only []string, kind string) bool {
	if only.len == 0 {
		return true
	}
	for want in only {
		if want == kind || kind.starts_with(want + '.') || kind == want {
			return true
		}
		if kind.starts_with(want) && (want.ends_with('.') || kind.len == want.len) {
			return true
		}
	}
	return false
}

// build_safe_organize_imports_action returns an Organize Imports action that is
// guaranteed to leave all non-import text byte-for-byte unchanged, or none when
// the imports are not a single contiguous block.
fn build_safe_organize_imports_action(uri string, content string, lines []string, enc PositionEncoding) ?CodeAction {
	mut import_lines := []int{}
	for i, line in lines {
		if line.trim_space().starts_with('import ') {
			import_lines << i
		}
	}
	if import_lines.len == 0 {
		return none
	}
	first := import_lines.first()
	last := import_lines.last()
	// Contiguity check: the imports must occupy every line in [first, last].
	if last - first + 1 != import_lines.len {
		log('organize imports: imports are non-contiguous; refusing to edit to avoid deleting intervening code (P0-09)')
		return none
	}
	// Sort + dedup the (trimmed) import lines.
	mut seen := map[string]bool{}
	mut unique_imports := []string{}
	for i in import_lines {
		imp := lines[i].trim_space()
		if !seen[imp] {
			unique_imports << imp
			seen[imp] = true
		}
	}
	unique_imports.sort()
	line_ending := line_ending_after_line(content, first)
	new_text := unique_imports.join(line_ending)
	// If nothing would change, don't offer a no-op edit.
	mut original := []string{}
	for i in first .. last + 1 {
		original << lines[i]
	}
	if original.join(line_ending) == new_text {
		return none
	}
	// Postcondition guard: the replaced block contains only import lines, so no
	// other text can be affected. Replace [first,0)..[last,eol_of_last).
	edit := WorkspaceEdit{
		changes: {
			uri: [
				TextEdit{
					range:    LSPRange{
						start: Position{
							line: first
							char: 0
						}
						end:   Position{
							line: last
							char: byte_to_encoded_col(lines[last], lines[last].len, enc)
						}
					}
					new_text: new_text
				},
			]
		}
	}
	return CodeAction{
		title: 'Organize Imports'
		kind:  code_action_kind_source_organize_imports
		edit:  edit
	}
}

// line_ending_after_line returns the terminator following `line`. Falling back
// to LF covers a final unterminated line and empty content.
fn line_ending_after_line(content string, line int) string {
	starts := line_start_offsets(content)
	if line < 0 || line + 1 >= starts.len {
		return '\n'
	}
	next_start := starts[line + 1]
	if next_start >= 2 && content[next_start - 2] == `\r` && content[next_start - 1] == `\n` {
		return '\r\n'
	}
	if next_start >= 1 && content[next_start - 1] == `\r` {
		return '\r'
	}
	return '\n'
}

// collect_module_fn_completions collects free-function completions from sibling
// files in the current module, via the persistent index. A V module lives in a
// single directory, so we make sure the open buffers and the current file's
// directory are indexed (cheap, shallow) and then read pre-parsed completion
// items from the index instead of re-walking and re-parsing on every keystroke.
fn (mut app App) collect_module_fn_completions(current_file_uri string, working_dir string) []Detail {
	current_content := app.open_files[current_file_uri] or {
		os.read_file(uri_to_path(current_file_uri)) or { '' }
	}
	current_module := indexed_module_name(current_content)
	// Keep open buffers fresh, then ensure the current module's directory is
	// indexed (covers loose files with no v.mod project root too).
	for uri, _ in app.open_files {
		app.reindex_uri(uri)
	}
	app.ensure_dir_shallow_indexed(working_dir)
	return app.query_module_fn_completions(current_module, current_file_uri, working_dir)
}

// collect_module_completions returns all top-level declarations visible within
// the current module from the persistent, open-buffer-aware source index.
fn (mut app App) collect_module_completions(current_file_uri string, working_dir string) IndexedModuleCompletionResult {
	current_content := app.open_files[current_file_uri] or {
		os.read_file(uri_to_path(current_file_uri)) or { '' }
	}
	current_module := indexed_module_name(current_content)
	requesting_path := uri_to_path(current_file_uri)
	active_test_name := if requesting_path.ends_with('_test.v') {
		os.file_name(requesting_path)
	} else {
		''
	}
	normalized_working_dir := normalized_index_path(working_dir)
	cache_key := '${normalized_working_dir}\x00${current_module}\x00${active_test_name}'
	working_prefix := if normalized_working_dir.ends_with('/') {
		normalized_working_dir
	} else {
		normalized_working_dir + '/'
	}
	for norm_path, open_uri in app.open_index_uris_cached() {
		// The cached keys are already canonical paths, so a lexical
		// same-directory check replaces a real_path call per open file.
		if !norm_path.starts_with(working_prefix) {
			continue
		}
		if norm_path[working_prefix.len..].contains('/') {
			continue
		}
		app.reindex_uri(open_uri)
	}
	active_names, _ := app.scan_module(working_dir, active_test_name, '')
	if cached := app.module_completions_cache[cache_key] {
		if cached.generation == app.index_generation {
			return cached.result
		}
	}
	mut items := []Detail{}
	mut conditional_labels := []GuardedCompletion{}
	mut has_conditional := false
	for indexed_uri in app.indexed_uris_in_dir(working_dir) {
		entry := app.symbol_index[indexed_uri] or { continue }
		if entry.module_name != current_module || os.file_name(uri_to_path(indexed_uri)) !in active_names {
			continue
		}
		if entry.has_conditional_module_completions {
			has_conditional = true
			if entry.conditional_labels.len == 0 {
				conditional_labels << GuardedCompletion{}
			} else {
				conditional_labels << entry.conditional_labels
			}
		}
		for item in entry.module_completions {
			items << item.to_detail()
		}
	}
	result := IndexedModuleCompletionResult{
		conditional_labels: conditional_labels
		items:              items
		use_compiler:       has_conditional
	}
	app.evict_module_completions_cache()
	app.module_completions_cache[cache_key] = ModuleCompletionsCache{
		generation: app.index_generation
		result:     result
	}
	return result
}

// build_fn_snippet builds a VSCode-style snippet string for a function call.
// `fn_name` is the bare function name; `params_str` is the portion of the
// signature starting from `(`, e.g. `(name string, age int) string`.
// Returns a snippet like `fn_name(${1:name}, ${2:age})$0`, or `fn_name()` when
// the parameter list is empty.
fn build_fn_snippet(fn_name string, params_str string) string {
	if !params_str.starts_with('(') {
		return fn_name + '()'
	}
	// Find closing paren of parameter list.
	close_idx := matching_delimiter(params_str, 0, `(`, `)`)
	if close_idx < 0 {
		return fn_name + '()'
	}
	inner := params_str[1..close_idx].trim_space()
	if inner == '' {
		return fn_name + '()'
	}
	// Split parameters by comma and extract their names.
	raw_params := split_top_level_commas(inner)
	mut placeholders := []string{}
	for raw_param in raw_params {
		// Each token looks like `name Type` or `mut name Type` or `_ Type`.
		trimmed := raw_param.trim_space()
		if trimmed == '' {
			continue
		}
		// A parameter without a name (`_ string`) shows its type instead.
		_, name, typ := parameter_parts(trimmed)
		mut param_name := if name != '' && name != '_' { name } else { typ }
		if param_name == '' {
			param_name = 'arg${placeholders.len + 1}'
		}
		placeholders << '\${${placeholders.len + 1}:${param_name}}'
	}
	return '${fn_name}(${placeholders.join(', ')})\$0'
}

fn postfix_completions() []Detail {
	return [
		Detail{
			kind:               14
			label:              '.if'
			detail:             'postfix template'
			insert_text:        'if expr {\n\t$0\n}'
			insert_text_format: 2
		},
		Detail{
			kind:               14
			label:              '.match'
			detail:             'postfix template'
			insert_text:        'match expr {\n\t$0\n}'
			insert_text_format: 2
		},
		Detail{
			kind:               14
			label:              '.for'
			detail:             'postfix template'
			insert_text:        'for x in expr {\n\t$0\n}'
			insert_text_format: 2
		},
		Detail{
			kind:               14
			label:              '.ptr'
			detail:             'postfix template'
			insert_text:        '&expr'
			insert_text_format: 2
		},
		Detail{
			kind:               14
			label:              '.unwrap'
			detail:             'postfix template'
			insert_text:        'expr or { $0 }'
			insert_text_format: 2
		},
	]
}

fn make_keyword_completions() []Detail {
	mut items := []Detail{}
	for kw in v_keywords {
		items << Detail{
			kind:   14 // Keyword
			label:  kw
			detail: kw
		}
	}
	for b in v_builtins {
		items << Detail{
			kind:   3 // Function
			label:  b
			detail: b
		}
	}
	for builtin_type in v_builtin_types {
		items << Detail{
			kind:   7 // Class
			label:  builtin_type
			detail: 'builtin type'
		}
	}
	return items
}

// The keywords written as calls: `dump`, which V documents as a builtin
// function, and the ones it answers at compile time. Their completion inserts
// the parentheses a function's does.
const v_builtin_keyword_functions = ['dump', 'isreftype', 'sizeof', 'typeof']

// with_builtin_calls gives V's builtin functions among `items` what every other
// function has: the signature that vlib/builtin declares, and a completion that
// inserts the call. One that vlib does not declare, as `dump`, which the
// compiler provides, still inserts its parentheses.
fn (mut app App) with_builtin_calls(items []Detail) []Detail {
	declared := app.builtin_call_items()
	mut out := []Detail{cap: items.len}
	for item in items {
		if item.label !in v_builtins && item.label !in v_builtin_keyword_functions {
			out << item
		} else if call := declared[item.label] {
			out << call
		} else {
			out << Detail{
				...item
				insert_text:        '${item.label}(\$0)'
				insert_text_format: 2
			}
		}
	}
	return out
}

// builtin_call_items returns V's builtin functions (v_builtins) as completion
// items, from their declarations in vlib/builtin, read once per vlib. It reads
// the declarations that a flag can leave out too, as `@[if !noprintln ?]` does
// println: without the flag, that one is what a program calls.
fn (mut app App) builtin_call_items() map[string]Detail {
	dir := os.join_path(app.v_dir(), 'vlib', 'builtin')
	if dir !in app.builtin_calls_cache {
		mut items := map[string]Detail{}
		mut files := os.ls(dir) or { []string{} }
		files.sort()
		for file in files {
			if !file.ends_with('.v') || file.ends_with('_test.v') || file.ends_with('.js.v') {
				continue
			}
			content := os.read_file(os.join_path(dir, file)) or { continue }
			lines := source_code_lines(content)
			unconditional := []CompileTimeCondition{len: lines.len}
			parsed := parse_module_member_completions_from_lines(lines, unconditional, true)
			for item in parsed.items {
				if item.kind == 3 && item.label in v_builtins && item.label !in items {
					items[item.label] = item.to_detail()
				}
			}
		}
		app.builtin_calls_cache[dir] = items.clone()
	}
	return app.builtin_calls_cache[dir] or { map[string]Detail{} }
}

// handle_range_formatting handles textDocument/rangeFormatting.
// It formats the whole file via `v fmt` and returns edits only for the requested range.
fn (mut app App) handle_range_formatting(request Request) Response {
	params := json2.decode[DocumentRangeFormattingParams](request.params) or {
		log('Failed to decode DocumentRangeFormattingParams: ${err}')
		return Response{
			id:     request.id
			result: []TextEdit{}
		}
	}
	path := params.text_document.uri
	real_path := uri_to_path(path)
	content := app.open_files[path] or {
		os.read_file(real_path) or {
			log('Failed to read file for range formatting: ${err}')
			return Response{
				id:     request.id
				result: []TextEdit{}
			}
		}
	}
	// v fmt formats whole files, so we format the full document, then compute the
	// minimal changed line hunk (common prefix/suffix). We only emit an edit when
	// that hunk is fully contained inside the requested range; otherwise we return
	// no edits rather than risk touching text outside the requested range.
	formatted := app.formatted_source(path, content) or { '' }
	if formatted == '' || formatted == content {
		return Response{
			id:     request.id
			result: []TextEdit{}
		}
	}
	original_lines := content.split_into_lines()
	formatted_lines := formatted.split_into_lines()
	req_start := if params.range.start.line < 0 { 0 } else { params.range.start.line }
	mut req_end := params.range.end.line
	if req_end >= original_lines.len {
		req_end = original_lines.len - 1
	}
	if req_start >= original_lines.len || req_start > req_end {
		return Response{
			id:     request.id
			result: []TextEdit{}
		}
	}
	// Common prefix length (number of identical leading lines).
	mut pre := 0
	for pre < original_lines.len && pre < formatted_lines.len
		&& original_lines[pre] == formatted_lines[pre] {
		pre++
	}
	// Common suffix length, not overlapping the prefix.
	mut suf := 0
	for suf < original_lines.len - pre && suf < formatted_lines.len - pre
		&& original_lines[original_lines.len - 1 - suf] == formatted_lines[formatted_lines.len - 1 - suf] {
		suf++
	}
	orig_hunk_start := pre
	orig_hunk_end := original_lines.len - suf // exclusive
	// The changed hunk must lie fully within the requested line range.
	if orig_hunk_start < req_start || orig_hunk_end - 1 > req_end {
		log('range formatting: changed hunk [${orig_hunk_start}..${orig_hunk_end}) outside requested range [${req_start}..${req_end}]; returning no edits')
		return Response{
			id:     request.id
			result: []TextEdit{}
		}
	}
	fmt_hunk_end := formatted_lines.len - suf // exclusive
	new_text := restore_line_endings(content, formatted_lines[orig_hunk_start..fmt_hunk_end].join('\n') + '\n')
	edit := TextEdit{
		range:    LSPRange{
			start: Position{
				line: orig_hunk_start
				char: 0
			}
			end:   Position{
				line: orig_hunk_end
				char: 0
			}
		}
		new_text: new_text
	}
	return Response{
		id:     request.id
		result: [edit]
	}
}

// handle_selection_range handles textDocument/selectionRange.
// For each requested cursor position it returns a two-level SelectionRange:
// the identifier under the cursor as the inner range, and the enclosing line
// as the outer (parent) range.  Clients expand the selection incrementally.
fn (mut app App) handle_selection_range(request Request) Response {
	params := json2.decode[SelectionRangeParams](request.params) or {
		$if debug {
			log('Failed to decode SelectionRangeParams: ${err}')
		}
		return Response{
			id:     request.id
			result: []SelectionRange{}
		}
	}
	uri := params.text_document.uri
	content := app.open_files[uri] or { os.read_file(uri_to_path(uri)) or { '' } }
	lines := content.split_into_lines()
	mut results := []SelectionRange{}
	for pos in params.positions {
		if pos.line < 0 || pos.char < 0 || pos.line >= lines.len {
			results << SelectionRange{
				range: LSPRange{
					start: pos
					end:   pos
				}
			}
			continue
		}
		line_text := lines[pos.line]
		// Outermost: full line range. The end char is the line length in the
		// client's encoding, not raw bytes (P0-01/P2-09).
		line_range := LSPRange{
			start: Position{
				line: pos.line
				char: 0
			}
			end:   Position{
				line: pos.line
				char: byte_to_encoded_col(line_text, line_text.len, app.position_encoding)
			}
		}
		start, end := find_word_bounds_at_col(line_text, pos.char, app.position_encoding)
		if start < 0 || end <= start {
			results << SelectionRange{
				range: line_range
			}
			continue
		}
		// Inner: identifier range; parent points to the line range.
		word_range := LSPRange{
			start: Position{
				line: pos.line
				char: start
			}
			end:   Position{
				line: pos.line
				char: end
			}
		}
		line_parent := &SelectionRange{
			range: line_range
		}
		results << SelectionRange{
			range:  word_range
			parent: line_parent
		}
	}
	return Response{
		id:     request.id
		result: results
	}
}

// on_did_change_configuration handles the workspace/didChangeConfiguration notification.
// It applies settings that affect server behaviour:
//   vls.inlayHints  – enable or disable inlay type hints
//   vls.inlayHints.variableTypes – enable or disable the type hints (kind 1)
//   vls.inlayHints.parameterNames – enable or disable the parameter hints (kind 2)
//   vls.diagnostics – enable or disable live compile-time diagnostics
fn (mut app App) on_did_change_configuration(request Request) {
	if app.configuration_notification_needs_pull(request.params) {
		app.request_workspace_configuration()
		return
	}
	// A newer explicit snapshot supersedes an outstanding pull response.
	app.configuration_request_id = ''
	app.configuration_dirty = false
	app.apply_received_configuration(request.params)
}

fn (mut app App) apply_received_configuration(params_json string) {
	app.apply_vdocindex_settings(params_json)
	resolved := resolve_workspace_settings(params_json)
	mut toggles := InlayHintToggles{}
	if variable_types := resolved.variable_types { toggles.variable_types = variable_types }
	if parameter_names := resolved.parameter_names { toggles.parameter_names = parameter_names }
	app.set_inlay_hint_toggles(toggles)
	if resolved.has_variable_types || resolved.has_parameter_names {
		log('VLS: inlay_hint_toggles=variableTypes:${toggles.variable_types},parameterNames:${toggles.parameter_names}')
	}
	// Layered configuration updates the feature switches and worker cache
	// coherently; don't mutate the booleans before it captures their old
	// values or toggling diagnostics off will fail to clear published errors.
	app.apply_editor_configuration(params_json)
	app.start_vdocindex_sync()
}

struct ResolvedWorkspaceSettings {
mut:
	inlay_hints            ?bool
	diagnostics            ?bool
	variable_types         ?bool
	parameter_names        ?bool
	coverage_directory     ?string
	ownership              ?bool
	has_inlay_hints        bool
	has_diagnostics        bool
	has_variable_types     bool
	has_parameter_names    bool
	has_coverage_directory bool
}

// resolve_editor_ownership reads the opt-in ownership switch from any of the
// settings shapes the editor may send. Keeping it separate from the feature
// switches avoids changing every merge call while still honouring the same
// payload variants.
fn resolve_editor_ownership(params_json string) ?bool {
	if decoded := json2.decode[DidChangeConfigurationParams](params_json) {
		if enabled := decoded.settings.vls.ownership {
			return enabled
		}
	}
	if decoded := json2.decode[DidChangeConfigurationParamsCompat](params_json) {
		if enabled := decoded.settings.vls.ownership {
			return enabled
		}
	}
	if decoded := json2.decode[DidChangeConfigurationParamsNestedDiagnosticsCompat](params_json) {
		if enabled := decoded.settings.vls.ownership {
			return enabled
		}
	}
	if decoded := json2.decode[DidChangeConfigurationParamsNestedFeaturesCompat](params_json) {
		if enabled := decoded.settings.vls.ownership {
			return enabled
		}
	}
	if decoded := json2.decode[DidChangeConfigurationDirectParams](params_json) {
		if enabled := decoded.settings.ownership {
			return enabled
		}
	}
	if decoded := json2.decode[DidChangeConfigurationDirectParamsCompat](params_json) {
		if enabled := decoded.settings.ownership {
			return enabled
		}
	}
	if decoded := json2.decode[DidChangeConfigurationDirectParamsNestedDiagnosticsCompat](params_json) {
		if enabled := decoded.settings.ownership {
			return enabled
		}
	}
	if decoded := json2.decode[DidChangeConfigurationDirectParamsNestedFeaturesCompat](params_json) {
		if enabled := decoded.settings.ownership {
			return enabled
		}
	}
	return none
}

fn resolve_workspace_settings(params_json string) ResolvedWorkspaceSettings {
	mut resolved := ResolvedWorkspaceSettings{}
	resolved.ownership = resolve_editor_ownership(params_json)

	sectioned_flat := json2.decode[DidChangeConfigurationParams](params_json) or {
		DidChangeConfigurationParams{}
	}
	merge_workspace_settings(mut resolved, sectioned_flat.settings.vls.inlay_hints, sectioned_flat.settings.vls.diagnostics, sectioned_flat.settings.vls.coverage_directory)

	sectioned_inlay_nested := json2.decode[DidChangeConfigurationParamsCompat](params_json) or {
		DidChangeConfigurationParamsCompat{}
	}
	merge_workspace_settings(mut resolved, sectioned_inlay_nested.settings.vls.inlay_hints.enabled, sectioned_inlay_nested.settings.vls.diagnostics, sectioned_inlay_nested.settings.vls.coverage_directory)
	merge_inlay_hint_options(mut resolved, sectioned_inlay_nested.settings.vls.inlay_hints)

	sectioned_diagnostics_nested := json2.decode[DidChangeConfigurationParamsNestedDiagnosticsCompat](params_json) or {
		DidChangeConfigurationParamsNestedDiagnosticsCompat{}
	}
	merge_workspace_settings(mut resolved, sectioned_diagnostics_nested.settings.vls.inlay_hints, sectioned_diagnostics_nested.settings.vls.diagnostics.enabled, sectioned_diagnostics_nested.settings.vls.coverage_directory)

	sectioned_nested := json2.decode[DidChangeConfigurationParamsNestedFeaturesCompat](params_json) or {
		DidChangeConfigurationParamsNestedFeaturesCompat{}
	}
	merge_workspace_settings(mut resolved, sectioned_nested.settings.vls.inlay_hints.enabled, sectioned_nested.settings.vls.diagnostics.enabled, sectioned_nested.settings.vls.coverage_directory)
	merge_inlay_hint_options(mut resolved, sectioned_nested.settings.vls.inlay_hints)

	direct_flat := json2.decode[DidChangeConfigurationDirectParams](params_json) or {
		DidChangeConfigurationDirectParams{}
	}
	merge_workspace_settings(mut resolved, direct_flat.settings.inlay_hints, direct_flat.settings.diagnostics, direct_flat.settings.coverage_directory)

	direct_inlay_nested := json2.decode[DidChangeConfigurationDirectParamsCompat](params_json) or {
		DidChangeConfigurationDirectParamsCompat{}
	}
	merge_workspace_settings(mut resolved, direct_inlay_nested.settings.inlay_hints.enabled, direct_inlay_nested.settings.diagnostics, direct_inlay_nested.settings.coverage_directory)
	merge_inlay_hint_options(mut resolved, direct_inlay_nested.settings.inlay_hints)

	direct_diagnostics_nested := json2.decode[DidChangeConfigurationDirectParamsNestedDiagnosticsCompat](params_json) or {
		DidChangeConfigurationDirectParamsNestedDiagnosticsCompat{}
	}
	merge_workspace_settings(mut resolved, direct_diagnostics_nested.settings.inlay_hints, direct_diagnostics_nested.settings.diagnostics.enabled, direct_diagnostics_nested.settings.coverage_directory)

	direct_nested := json2.decode[DidChangeConfigurationDirectParamsNestedFeaturesCompat](params_json) or {
		DidChangeConfigurationDirectParamsNestedFeaturesCompat{}
	}
	merge_workspace_settings(mut resolved, direct_nested.settings.inlay_hints.enabled, direct_nested.settings.diagnostics.enabled, direct_nested.settings.coverage_directory)
	merge_inlay_hint_options(mut resolved, direct_nested.settings.inlay_hints)
	return resolved
}

// merge_workspace_settings folds the switched settings of one decoded settings
// shape into the resolved settings. First-wins: an absent key keeps whatever an
// earlier shape already set, and unknown keys never reach it because the decoder
// drops them.
fn merge_workspace_settings(mut resolved ResolvedWorkspaceSettings, inlay_hints ?bool,
	diagnostics ?bool, coverage_directory ?string) {
	if !resolved.has_inlay_hints {
		if enabled := inlay_hints {
			resolved.inlay_hints = enabled
			resolved.has_inlay_hints = true
		}
	}
	if !resolved.has_diagnostics {
		if enabled := diagnostics {
			resolved.diagnostics = enabled
			resolved.has_diagnostics = true
		}
	}
	if !resolved.has_coverage_directory {
		if directory := coverage_directory {
			resolved.coverage_directory = directory
			resolved.has_coverage_directory = true
		}
	}
}

// merge_inlay_hint_options folds the granular inlay-hint switches of one
// decoded settings shape into the resolved settings. Like
// merge_workspace_settings it is first-wins: an absent key keeps whatever an
// earlier shape already set, and unknown keys never reach it because the
// decoder drops them.
fn merge_inlay_hint_options(mut resolved ResolvedWorkspaceSettings, inlay_hints WorkspaceInlayHintsSettings) {
	if !resolved.has_variable_types {
		if variable_types := inlay_hints.variable_types {
			resolved.variable_types = variable_types
			resolved.has_variable_types = true
		}
	}
	if !resolved.has_parameter_names {
		if parameter_names := inlay_hints.parameter_names {
			resolved.parameter_names = parameter_names
			resolved.has_parameter_names = true
		}
	}
}

fn (mut app App) on_initialize(request Request) ?string {
	params := json2.decode[InitializeParams](request.params) or {
		msg := 'Invalid initialize params: ${err.msg()}'
		$if debug {
			log(msg)
		}
		return msg
	}
	roots := resolve_initialize_workspace_roots(params)
	if roots.len > 0 {
		app.workspace_roots = roots
		log('VLS: workspace roots set to ${roots}')
		// Cache each root's settings, but never apply one project's switches
		// to the entire LSP session: feature handlers resolve them per URI.
		for root in roots {
			_ = app.project_config_for_root(root)
		}
	}
	app.supports_dynamic_watched_files_registration =
		client_supports_dynamic_watched_files_registration(params)
	if app.supports_dynamic_watched_files_registration {
		log('VLS: client supports dynamic watched-files registration')
	}
	app.supports_work_done_progress = client_supports_work_done_progress(params)
	if client := params.client_info {
		app.client_name = client.name
	}
	if capabilities := params.capabilities {
		if text := capabilities.text_document {
			if completion := text.completion {
				if item := completion.completion_item {
					app.supports_completion_snippets = item.snippet_support
				}
			}
		}
		if workspace := capabilities.workspace {
			app.supports_workspace_configuration = workspace.configuration
			if code_lens := workspace.code_lens {
				app.supports_code_lens_refresh = code_lens.refresh_support
			}
		}
		if window := capabilities.window {
			if show_document := window.show_document {
				app.supports_show_document = show_document.support
			}
		}
	}
	app.apply_initialization_configuration(request.params)
	if app.supports_work_done_progress {
		log('VLS: client supports workDoneProgress')
	}
	// Negotiate the position encoding (P0-01). LSP defaults to UTF-16, which we
	// always support. If the client advertises UTF-8 we prefer it, because the V
	// compiler works in byte offsets, so UTF-8 needs no per-line conversion.
	// UTF-32 (code points) is chosen only if it is the client's sole option.
	app.position_encoding = negotiate_position_encoding(params)
	log('VLS: negotiated positionEncoding=${position_encoding_string(app.position_encoding)}')
	app.log_effective_config(roots)
	app.start_vlib_doc_warm()
	app.start_vdocindex_sync()
	return none
}

// log_effective_config records the compiler version and the ownership switch
// that checks will actually use, for the debugging log. It runs once at
// initialize: the version comes from the compiler itself, and ownership is
// resolved through every tier, including vls.json and VLS_OWNERSHIP, rather
// than only reporting editor-settings changes.
fn (mut app App) log_effective_config(roots []string) {
	if os.getenv('VLS_PERF_LOG') == '' {
		return
	}
	version := run_v_argv(['version'], '').output.trim_space()
	ownership := if roots.len > 0 {
		app.check_ownership(roots[0])
	} else {
		app.config_store.editor_settings().ownership or { false }
	}
	app.send_log_message('VLS: compiler=${version} ownership=${ownership}', 4)
}

// start_vlib_doc_warm prepares the builtin doc index on a worker. vlib docs
// are immutable for a session, so starting this before the first hover keeps
// that request off the request thread's critical path.
fn (mut app App) start_vlib_doc_warm() {
	builtin_dir := os.join_path(app.v_dir(), 'vlib', 'builtin')
	if builtin_dir == '' || !os.is_dir(builtin_dir) || app.vlib_doc_warm_result != none {
		return
	}
	result := chan VlibDocMap{cap: 1}
	app.vlib_doc_warm_result = result
	app.vlib_doc_warm_dir = builtin_dir
	spawn warm_vlib_docs(builtin_dir, result)
}

// warm_vlib_docs prepares a directory's doc index off the request loop. The
// worker owns its own App; only the finished map crosses to the session.
fn warm_vlib_docs(dir string, result chan VlibDocMap) {
	mut worker := &App{}
	result <- worker.vlib_doc_index(dir)
}

// warm_vfmt_tool builds the vfmt tool in the compiler's cache off the request
// loop. It needs no editor state: a trivial file is enough for the launcher to
// compile and cache the tool. A formatting request made later reuses that same
// cache entry, so it does not pay the one-time build itself. Failure is silent;
// a real request falls back to building the tool as before.
fn warm_vfmt_tool() {
	temp_file := make_unique_temp_path('vls_vfmt_warm', '')
	os.write_file(temp_file, 'module main\n') or { return }
	run_v_argv(build_v_fmt_args(temp_file), '')
	os.rm(temp_file) or {}
}

// negotiate_position_encoding selects the server's position encoding from the
// client's advertised `general.positionEncodings`, preferring UTF-8, then the
// mandatory UTF-16, then UTF-32.
fn negotiate_position_encoding(params InitializeParams) PositionEncoding {
	if caps := params.capabilities {
		if general := caps.general {
			if encodings := general.position_encodings {
				mut has_utf16 := false
				mut has_utf32 := false
				for e in encodings {
					match e {
						'utf-8' {
							return PositionEncoding.utf8
						}
						'utf-16' {
							has_utf16 = true
						}
						'utf-32' {
							has_utf32 = true
						}
						else {}
					}
				}
				if has_utf16 {
					return PositionEncoding.utf16
				}
				if has_utf32 {
					return PositionEncoding.utf32
				}
			}
		}
	}
	return PositionEncoding.utf16
}

fn client_supports_dynamic_watched_files_registration(params InitializeParams) bool {
	if caps := params.capabilities {
		if workspace := caps.workspace {
			if watched := workspace.did_change_watched_files {
				return watched.dynamic_registration
			}
		}
	}
	return false
}

fn client_supports_work_done_progress(params InitializeParams) bool {
	if caps := params.capabilities {
		if window := caps.window {
			return window.work_done_progress
		}
	}
	return false
}

fn resolve_initialize_workspace_roots(params InitializeParams) []string {
	mut roots := []string{}
	if folders := params.workspace_folders {
		for folder in folders {
			if path := normalize_workspace_root(uri_to_path(folder.uri)) {
				if path !in roots {
					roots << path
				}
			}
		}
	}
	if roots.len > 0 {
		return roots
	}
	if root_uri := params.root_uri {
		if path := normalize_workspace_root(uri_to_path(root_uri)) {
			return [path]
		}
	}
	if root_path := params.root_path {
		if path := normalize_workspace_root(root_path) {
			return [path]
		}
	}
	return []
}

fn normalize_workspace_root(path string) ?string {
	normalized := path.trim_space()
	if normalized == '' || normalized == '/' {
		return none
	}
	return normalized
}

// max_cancelled_ids bounds the cancellation maps so a client that sends
// $/cancelRequest for ids that never correspond to an in-flight request cannot
// grow them without limit (P0-04). Cancellation is best-effort, so dropping the
// oldest tracked ids when the bound is exceeded is safe.
const max_cancelled_ids = 4096

fn (mut app App) on_cancel_request(request Request) {
	if app.cancelled_raw_ids.len >= max_cancelled_ids {
		app.cancelled_raw_ids.clear()
	}
	if app.cancelled_requests.len >= max_cancelled_ids {
		app.cancelled_requests.clear()
	}
	// Capture the exact raw id first: json2 aborts decoding CancelRequestParams
	// when the id is a string, but string ids must still be cancellable
	// (P0-02/P0-03).
	if raw := extract_raw_id(request.params) {
		// Only a live request can be cancelled. A cancel that arrives after its
		// worker finished has no answer to suppress; recording it would poison
		// a later request that reuses the id. The reaper drops the worker flag
		// before the loop reads this message, so that ordering is common.
		if raw in app.line_info_cancels {
			app.cancelled_raw_ids[raw] = true
			mut flag := app.line_info_cancels[raw] or { &CancelFlag{} }
			flag.cancel()
			// Match every valid id by its exact raw token. Narrowing a fractional
			// or out-of-range numeric id to int can collide with a request.
			log('VLS: request ${raw} marked as cancelled')
		} else {
			log('VLS: ignoring late cancel for request ${raw}')
		}
		return
	}
	if params := json2.decode[CancelRequestParams](request.params) {
		// Numeric ids name a live worker by its canonical raw token; a stale
		// numeric cancel must not outlive that worker either.
		mut live := false
		for raw_id in app.line_info_cancels.keys() {
			if raw_is_canonical_int(raw_id) && raw_id_to_int(raw_id) == params.id {
				live = true
				break
			}
		}
		if live {
			app.cancelled_requests[params.id] = true
			log('VLS: request ${params.id} marked as cancelled')
		} else {
			log('VLS: ignoring late cancel for request ${params.id}')
		}
	} else {
		$if debug {
			log('Failed to decode CancelRequestParams')
		}
	}
}

// on_did_change_workspace_folders handles workspace/didChangeWorkspaceFolders by
// updating the server's list of workspace roots when the client adds or removes folders.
fn (mut app App) on_did_change_workspace_folders(request Request) {
	params := json2.decode[DidChangeWorkspaceFoldersParams](request.params) or {
		$if debug {
			log('Failed to decode DidChangeWorkspaceFoldersParams: ${err}')
		}
		return
	}
	// Remove folders that were closed.
	for folder in params.event.removed {
		path := uri_to_path(folder.uri).trim_space()
		if path == '' || path == '/' {
			continue
		}
		path_key := normalized_index_path(path)
		mut new_roots := []string{}
		for r in app.workspace_roots {
			if normalized_index_path(r) != path_key {
				new_roots << r
			}
		}
		app.workspace_roots = new_roots
		mut already_removed := false
		for removed in app.removed_workspace_roots {
			if normalized_index_path(removed) == path_key {
				already_removed = true
				break
			}
		}
		if !already_removed {
			app.removed_workspace_roots << path
		}
		// Drop now-stale index entries and cached overlays that belonged to
		// the removed folder.
		app.drop_index_under(path)
		app.drop_overlays_under(path)
	}
	// Add newly opened folders.
	mut added_roots := []string{}
	for folder in params.event.added {
		path := uri_to_path(folder.uri).trim_space()
		if path == '' || path == '/' {
			continue
		}
		path_key := normalized_index_path(path)
		mut remaining_removed := []string{}
		for removed in app.removed_workspace_roots {
			if normalized_index_path(removed) != path_key {
				remaining_removed << removed
			}
		}
		app.removed_workspace_roots = remaining_removed
		mut already_active := false
		for root in app.workspace_roots {
			if normalized_index_path(root) == path_key {
				already_active = true
				break
			}
		}
		if !already_active {
			app.workspace_roots << path
			added_roots << path
		}
	}
	log('VLS: workspace roots updated to ${app.workspace_roots}')
	// The next request must see the folders this notification added, even if
	// the background worker is busy refreshing an older root. Bootstrap only
	// genuinely new roots here, using the normal file/byte bounds. Routine
	// refreshes of existing roots remain asynchronous.
	app.ensure_dirs_indexed(added_roots)
	app.ensure_indexed_for_request(app.index_query_dirs())
	app.start_vdocindex_sync()
}

// code_lens_fn_name returns the name of a free-function declaration on one line.
fn code_lens_fn_name(line string) string {
	mut declaration := line.trim_space()
	if declaration.starts_with('pub ') {
		declaration = declaration[4..].trim_space()
	}
	if !declaration.starts_with('fn ') {
		return ''
	}
	after_fn := declaration[3..].trim_space()
	if after_fn.starts_with('(') {
		return ''
	}
	paren_idx := after_fn.index('(') or { return '' }
	name := after_fn[..paren_idx].trim_space()
	if !is_valid_v_identifier_name(name) {
		return ''
	}
	return name
}

fn code_lens_range(line int, raw_line string, encoding PositionEncoding) LSPRange {
	return LSPRange{
		start: Position{
			line: line
			char: 0
		}
		end:   Position{
			line: line
			char: byte_to_encoded_col(raw_line, raw_line.len, encoding)
		}
	}
}

// handle_code_lens handles textDocument/codeLens requests.
// Run and test commands are immediate; navigation counts resolve on demand.
fn (mut app App) handle_code_lens(request Request) Response {
	params := json2.decode[CodeLensParams](request.params) or {
		$if debug {
			log('Failed to decode CodeLensParams: ${err}')
		}
		return Response{
			id:     request.id
			result: []CodeLens{}
		}
	}
	uri := params.text_document.uri
	options := app.code_lens_options_for_uri(uri)
	if !options.enabled { return Response{ id: request.id, result: []CodeLens{} } }
	content := app.open_files[uri] or { os.read_file(uri_to_path(uri)) or { '' } }
	lines := content.split_into_lines()
	mut lenses := []CodeLens{}
	mut scan_state := ImportScanState{}
	is_test_file := uri_to_path(uri).ends_with('_test.v')
	for i, raw_line in lines {
		code := source_line_import_code(raw_line, mut scan_state)
		fn_name := code_lens_fn_name(code)
		if options.run && fn_name == 'main' {
			lenses << CodeLens{
				range:   code_lens_range(i, raw_line, app.position_encoding)
				command: Command{
					title:     'Run Main'
					command:   'vls.runFile'
					arguments: [json2.Any(uri)]
				}
			}
		}
		if options.tests && is_test_file && fn_name.starts_with('test_') {
			lenses << CodeLens{
				range:   code_lens_range(i, raw_line, app.position_encoding)
				command: Command{
					title:     'Run File'
					command:   'vls.runTests'
					arguments: [json2.Any(uri)]
				}
			}
			lenses << CodeLens{
				range:   code_lens_range(i, raw_line, app.position_encoding)
				command: Command{
					title:     'Run Test'
					command:   'vls.runTests'
					arguments: [json2.Any(uri), json2.Any(fn_name)]
				}
			}
		}
	}
	lenses << app.presentation_code_lenses(uri, content)
	return Response{
		id:     request.id
		result: lenses
	}
}

// handle_code_lens_resolve handles codeLens/resolve.
// Run lenses pass through; navigation lenses are computed from the current index.
fn (mut app App) handle_code_lens_resolve(request Request) Response {
	lens := json2.decode[CodeLens](request.params) or {
		$if debug {
			log('Failed to decode CodeLens for resolve: ${err}')
		}
		return Response{
			id:     request.id
			result: 'null'
		}
	}
	return Response{
		id:     request.id
		result: app.resolve_presentation_code_lens(lens)
	}
}

fn (app &App) code_lens_command_target(arguments []string) (string, string, string) {
	if arguments.len == 0 || arguments[0].trim_space() == '' {
		return '', '', 'missing file argument'
	}
	raw_path := arguments[0]
	if raw_path.contains('://') && !raw_path.starts_with('file:') {
		return '', '', 'only local files can be run'
	}
	path := normalize_overlay_path(os.abs_path(uri_to_path(raw_path)))
	mut uri := if raw_path.starts_with('file:') { raw_path } else { path_to_uri(path) }
	mut is_open := uri in app.open_files
	if !is_open {
		path_key := normalized_index_path(path)
		for open_uri, _ in app.open_files {
			if normalized_index_path(uri_to_path(open_uri)) == path_key {
				uri = open_uri
				is_open = true
				break
			}
		}
	}
	if !is_open && !os.is_file(path) {
		return '', '', 'file does not exist: ${path}'
	}
	if !path.ends_with('.v') && !path.ends_with('.vsh') && !path.ends_with('.vv') {
		return '', '', 'not a V source file: ${path}'
	}
	return uri, path, ''
}

// handle_execute_command handles workspace/executeCommand by invoking the V compiler.
fn (mut app App) handle_execute_command(request Request) Response {
	params := json2.decode[ExecuteCommandParams](request.params) or {
		$if debug {
			log('Failed to decode ExecuteCommandParams: ${err}')
		}
		return Response{
			id:     request.id
			result: 'null'
		}
	}
	match params.command {
		'vls.pickReferences' {
			if app.supports_show_document {
				locations := app.presentation_lens_locations('vls.showReferences', params.arguments or { []string{} })
				app.pick_reference_location(locations)
			}
			return Response{ id: request.id, result: 'null' }
		}
		'vls.showReferences', 'vls.showImplementations', 'vls.showFields', 'vls.showInheritors',
		'vls.showSuperinterfaces' {
			return Response{
				id:     request.id
				result: app.presentation_lens_locations(params.command, params.arguments or { []string{} })
			}
		}
		'vls.runFile' {
			args := params.arguments or { [] }
			uri, path, path_error := app.code_lens_command_target(args)
			if path_error != '' {
				app.send_show_message('vls: cannot run main: ${path_error}', 1)
			} else if !compiler_is_available() {
				app.send_show_message('vls: the V compiler (`v`) was not found on PATH.', 1)
			} else {
				app.start_code_lens_run(CodeLensRunJob{
					kind:           .main
					title:          'Run Main'
					uri:            uri
					path:           path
					open_files:     app.open_files.clone()
					write_mutex:    app.write_mutex
					tcp_conn:       app.tcp_conn
					capture_output: app.capture_output
				})
			}
		}
		'vls.runTests' {
			args := params.arguments or { [] }
			uri, path, path_error := app.code_lens_command_target(args)
			if path_error != '' {
				app.send_show_message('vls: cannot run tests: ${path_error}', 1)
			} else if !path.ends_with('_test.v') {
				app.send_show_message('vls: tests can only be run from a _test.v file.', 1)
			} else {
				fn_name := if args.len > 1 { args[1] } else { '' }
				if fn_name != ''
					&& (!fn_name.starts_with('test_') || !is_valid_v_identifier_name(fn_name)) {
					app.send_show_message('vls: invalid test function: ${fn_name}', 1)
				} else {
					title := if fn_name == '' { 'Run File' } else { 'Run Test' }
					kind := if fn_name == '' {
						CodeLensRunKind.test_file
					} else {
						CodeLensRunKind.test_function
					}
					if !compiler_is_available() {
						app.send_show_message('vls: the V compiler (`v`) was not found on PATH.', 1)
					} else {
						app.start_code_lens_run(CodeLensRunJob{
							kind:           kind
							title:          title
							uri:            uri
							path:           path
							fn_name:        fn_name
							open_files:     app.open_files.clone()
							write_mutex:    app.write_mutex
							tcp_conn:       app.tcp_conn
							capture_output: app.capture_output
						})
					}
				}
			}
		}
		'vls.generateTest' {
			// The test body is written by `v cover --write-tests`, which is the one
			// tool that generates it. The server names the file and reports what
			// the tool wrote; the editor then reflects the file back to itself.
			args := params.arguments or { [] }
			uri, path, path_error := app.code_lens_command_target(args)
			if path_error != '' {
				app.send_show_message('vls: cannot generate a test: ${path_error}', 1)
			} else if !compiler_is_available() {
				app.send_show_message('vls: the V compiler (`v`) was not found on PATH.', 1)
			} else {
				directory := app.coverage_directory_for_path(path)
				if directory == '' {
					app.send_show_message(coverage_missing_message(), 1)
				} else if written := write_tests_for_file(directory, path) {
					app.send_show_message('vls: ${written.trim_space()}', 3)
				} else {
					app.send_show_message('vls: could not write the tests: ${err.msg()}', 1)
				}
			}
		}
		else {
			app.send_show_message('vls: unknown command ${params.command}', 2)
		}
	}

	return Response{
		id:     request.id
		result: 'null'
	}
}

// handle_inline_value handles textDocument/inlineValue.
// Returns inline text values for simple variable := literal assignments in the range.
fn (mut app App) handle_inline_value(request Request) Response {
	params := json2.decode[InlineValueParams](request.params) or {
		$if debug {
			log('Failed to decode InlineValueParams: ${err}')
		}
		return Response{
			id:     request.id
			result: []InlineValueText{}
		}
	}
	uri := params.text_document.uri
	content := app.open_files[uri] or { '' }
	lines := content.split_into_lines()
	mut values := []InlineValueText{}
	start_line := params.range.start.line
	end_line := params.range.end.line
	for i in start_line .. (end_line + 1) {
		if i >= lines.len {
			break
		}
		raw := lines[i]
		trimmed := raw.trim_space()
		assign_idx := trimmed.index(' := ') or { continue }
		lhs := trimmed[..assign_idx].trim_space()
		rhs := trimmed[assign_idx + 4..].trim_space()
		var_name := if lhs.starts_with('mut ') { lhs[4..].trim_space() } else { lhs }
		if var_name == '' || var_name.contains(' ') || var_name.contains(',') {
			continue
		}
		inferred := infer_type_from_literal(rhs)
		if inferred == '' {
			continue
		}
		col_start := raw.index(var_name) or { 0 }
		values << InlineValueText{
			range: LSPRange{
				start: Position{
					line: i
					char: col_start
				}
				end:   Position{
					line: i
					char: col_start + var_name.len
				}
			}
			text:  ': ${inferred}'
		}
	}
	return Response{
		id:     request.id
		result: values
	}
}

// handle_linked_editing_range handles textDocument/linkedEditingRange.
// Linked editing rewrites every occurrence of the name under the cursor at
// once, so its set is the set a rename would edit, resolved across the whole
// program: an occurrence in this file may name a declaration in another, and a
// same-named local elsewhere in the program is not it. Asking the rename where
// it would edit cannot produce a set that disagrees with the rename, and every
// refusal of a rename — a name V owns, a name declared outside the project, an
// occurrence the compiler cannot place, a project only partly indexed —
// answers nothing here, which the client reads as "no linked editing" instead
// of an edit that leaves an occurrence behind.
fn (mut app App) handle_linked_editing_range(request Request) Response {
	params := json2.decode[LinkedEditingRangeParams](request.params) or {
		$if debug {
			log('Failed to decode LinkedEditingRangeParams: ${err}')
		}
		return Response{
			id:     request.id
			result: 'null'
		}
	}
	uri := params.text_document.uri
	scope := app.index_scope_for_uri(uri)
	app.ensure_index_scope(scope)
	if !app.index_is_complete_for_scope(scope) {
		app.send_log_message('linked editing refused: ${scope.dir} is only partly indexed', 2)
		return Response{
			id:     request.id
			result: 'null'
		}
	}
	mut cache := app.rename_anchor_cache()
	defer {
		app.keep_rename_anchors(cache)
	}
	target := app.rename_target(uri, params.position.line, params.position.char, scope, mut cache) or {
		return Response{
			id:     request.id
			result: 'null'
		}
	}
	locations := app.rename_locations(target, scope, request.id, mut cache) or {
		app.send_log_message('linked editing refused: ${err.msg()}', 2)
		return Response{
			id:     request.id
			result: 'null'
		}
	}
	mut ranges := []LSPRange{}
	for loc in locations {
		// LinkedEditingRanges carries no document, so a range that belongs to
		// another file would be applied to this one: keep this file's ranges,
		// from the cross-file set, so that the answer is exact here.
		if loc.uri != uri {
			continue
		}
		// The answer for some occurrences carries no end column, so the length
		// of the name stands in for it, as it does in a rename.
		end_char := if loc.range.end.char > loc.range.start.char {
			loc.range.end.char
		} else {
			loc.range.start.char + byte_to_encoded_col(target.symbol, target.symbol.len, app.position_encoding)
		}
		ranges << LSPRange{
			start: loc.range.start
			end:   Position{
				line: loc.range.start.line
				char: end_char
			}
		}
	}
	if ranges.len == 0 {
		return Response{
			id:     request.id
			result: 'null'
		}
	}
	return Response{
		id:     request.id
		result: LinkedEditingRanges{
			ranges: ranges
		}
	}
}

// handle_on_type_formatting handles textDocument/onTypeFormatting.
// For now it returns empty edits — triggering v fmt on every keystroke would be too expensive.
fn (mut app App) handle_on_type_formatting(request Request) Response {
	return Response{
		id:     request.id
		result: []TextEdit{}
	}
}
