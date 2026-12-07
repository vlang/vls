// Copyright (c) 2026 Alexander Medvednikov. All rights reserved.
// Use of this source code is governed by a GPL license that can be found in the LICENSE file.
module main

// These summaries follow vlang/v's docs and compiler source, including the
// json2/ORM READMEs, reviewed at 325230cf47b32d3c5f76c079227d0c9e88d5dbc5.
// A closed list keeps an ordinary identifier or a custom attribute from
// receiving invented compiler documentation.
fn builtin_attribute_description(name string) ?string {
	return match name {
		'inline' {
			'Asks the backend compiler to inline this function. Inlining can reduce call overhead and can increase executable size.'
		}
		'noinline' {
			'Prevents this function from being inlined.'
		}
		'assert_continues' {
			'Keeps executing this function after a failed assert while still reporting the assertion failure.'
		}
		'comptime' {
			'Allows supported function calls with constant arguments to be evaluated in enum expressions at compile time.'
		}
		'noreturn' {
			'Declares that a function never returns to its caller. It has no return type and must finish by looping forever or calling another non-returning function.'
		}
		'heap' {
			'Requires instances of this struct to use heap storage. See the V documentation for the reference and embedding rules.'
		}
		'unsafe' {
			'Requires calls to this function to appear inside an unsafe block. Its body still receives normal checks outside explicitly unsafe blocks.'
		}
		'manualfree' {
			'Disables autofree processing for this function, leaving its memory management to the programmer. This attribute does not disable the garbage collector.'
		}
		'keep_args_alive' {
			'For a C declaration, keeps the memory referenced by pointer arguments alive in the garbage collector until the call returns.'
		}
		'weak' {
			'Marks a C interop symbol as weak so a strong definition with the same linker name can take precedence.'
		}
		'c_extern' {
			'Declares that a global is defined by C code. V can access the symbol without defining or initializing its storage.'
		}
		'typedef' {
			'Marks a C struct declaration whose C name is provided by a typedef.'
		}
		'callconv' {
			'Selects a C calling convention for a foreign function or function-type alias, such as cdecl, stdcall, or fastcall.'
		}
		'must_use' {
			"Warns when a call discards this function's return value."
		}
		'console' {
			'Legacy Windows-only attribute for main that requests a console for a graphical application. Consult the current compiler subsystem options.'
		}
		'deprecated' {
			'Marks a declaration as deprecated. An optional message can explain its replacement; deprecated_after can schedule when diagnostics become stronger.'
		}
		'deprecated_after' {
			'Sets a deprecation date in YYYY-MM-DD form. Use it together with deprecated to give callers a migration period.'
		}
		'flag' {
			'Treats an enum as a set of bit flags. Implicit values use successive bits and the enum supports flag operations.'
		}
		'_allow_multiple_values' {
			'Allows more than one enum member to have the same numeric value.'
		}
		'_constructor' {
			'Emits a GNU constructor hook that can run before main with supporting C compilers. The hook must not rely on the V runtime already being initialized; MSVC ignores it.'
		}
		'_destructor' {
			'Emits a GNU destructor hook that can run after main with supporting C compilers. MSVC ignores this attribute.'
		}
		'if' {
			'Conditionally includes a function and its calls when the named compiler define is enabled. V still checks their types.'
		}
		'noalloc' {
			'Checks that reachable function code does not allocate, while allowing growth of an existing mutable array parameter. The strict argument also forbids that growth.'
		}
		'direct_array_access' {
			'Omits array bounds checks in this function. The programmer is responsible for ensuring that every array access stays within bounds.'
		}
		'packed' {
			'Uses a packed struct layout with reduced padding. Unaligned fields can be slower or unsupported on some targets.'
		}
		'aligned' {
			"Specifies a minimum alignment for a struct or union. It can increase the natural alignment; without a value, the compiler selects the target's maximum useful alignment."
		}
		'minify' {
			'Allows the compiler to reorder struct fields to reduce padding. Field reordering can affect binary serialization and reflection.'
		}
		'noinit' {
			'Prevents direct construction of this struct outside its defining module. The module can expose a constructor function instead.'
		}
		'required' {
			'Requires a struct field to be explicitly initialized. JSON decoding also reports a missing field when it carries this attribute.'
		}
		'params' {
			'Marks a configuration struct used with trailing struct-literal arguments, allowing its fields to be supplied at the call site.'
		}
		'nonnull' {
			'Compatibility attribute name for a non-null pointer contract. The reviewed V compiler does not document or recognize it as a built-in V declaration attribute; its C-header handling recognizes the separate C nonnull annotation. Do not assume it changes V pointer checks.'
		}
		'nocopy' {
			'Restricts copying, passing by value, and value captures of this struct. Use a reference where a copy would otherwise occur.'
		}
		'soa' {
			'Enables generation of a struct-of-arrays companion for this struct, storing its fields in separate arrays for operations over many instances.'
		}
		'json' {
			'Sets the JSON name for a struct field. A value of "-" omits the field from JSON encoding.'
		}
		'omitempty' {
			'Omits an empty struct field when encoding JSON. This affects encoding only: decoding still assigns explicit empty values from the input.'
		}
		'json_as_number' {
			'Encodes this enum using its underlying integer value instead of its member name in JSON.'
		}
		'primary' {
			'Marks a struct field as the primary key for V ORM database operations.'
		}
		'sql' {
			'Configures an ORM field: a quoted name changes its SQL column name, "-" skips the field, and supported type or serial arguments control its database representation.'
		}
		'table' {
			'Sets the SQL table name used for this struct by V ORM.'
		}
		'skip' {
			'Omits a struct field from supported serialization, including JSON and SQL ORM handling. Use json: "-" or sql: "-" to target one of them.'
		}
		'export' {
			'Gives an exported function or global a specified external symbol name, for example when exposing a shared-library API to C.'
		}
		'live' {
			'Marks a function for per-function hot reloading in compiler modes that support it. Support depends on the compiler and backend; consult the live-reload documentation.'
		}
		'attribute' {
			'Declares a struct as a custom attribute schema. Its fields describe the metadata accepted by uses of that attribute.'
		}
		'strict_map_index' {
			'Requires missing-key handling for map indexing in this module, such as an or block or an if guard.'
		}
		'ignore_overflow' {
			'Disables compiler-inserted integer overflow checks for this function.'
		}
		else { return none }
	}
}

fn builtin_attribute_documentation_url(name string) string {
	if name in ['primary', 'sql', 'table'] {
		return 'https://github.com/vlang/v/blob/master/vlib/orm/README.md#attributes'
	}
	if name in ['omitempty', 'json_as_number'] {
		return 'https://github.com/vlang/v/blob/master/vlib/json2/README.md'
	}
	if name in ['nonnull', 'nocopy', 'soa'] {
		return 'https://github.com/vlang/v/blob/master/vlib/v/types/checker.v'
	}
	base := 'https://github.com/vlang/v/blob/master/doc/'
	return base + match name {
		'noalloc' { 'noalloc.md' }
		'attribute' { 'custom_attributes.md' }
		'noinit' { 'docs.md#noinit-structs' }
		'required' { 'docs.md#required-fields' }
		'params' { 'docs.md#trailing-struct-literal-arguments' }
		'assert_continues' { 'docs.md#asserts-that-do-not-abort-your-program' }
		'json', 'skip' { 'docs.md#encodingdecoding-json' }
		'export' { 'docs.md#export-to-shared-library' }
		'live' { 'docs.md#hot-code-reloading' }
		'direct_array_access', 'packed', 'aligned', 'minify' { 'docs.md#tuning-operations-details' }
		'strict_map_index', 'ignore_overflow' { 'docs.md' }
		else { 'docs.md#attributes' }
	}
}

// attribute_hover_at recognizes names in modern attributes and in legacy
// bracket attributes when their surrounding declaration establishes the syntax.
// The byte-preserving mask excludes comments, strings, and attribute arguments
// while retaining the original coordinates for UTF-8, UTF-16 and UTF-32 clients.
fn attribute_hover_at(content string, position Position, encoding PositionEncoding) ?Hover {
	lines := content.split_into_lines()
	if position.line < 0 || position.line >= lines.len || position.char < 0 { return none }
	line := lines[position.line]
	col := encoded_col_to_byte(line, position.char, encoding)
	if byte_to_encoded_col(line, col, encoding) != position.char { return none }
	starts := line_start_offsets(content)
	masked := masked_v_code(content)
	mut cursor := starts[position.line] + col
	if cursor == masked.len || !is_ident_char(masked[cursor]) {
		if cursor <= 0 || !is_ident_char(masked[cursor - 1]) { return none }
		cursor--
	}
	mut name_start := cursor
	mut name_end := cursor + 1
	for name_start > 0 && is_ident_char(masked[name_start - 1]) { name_start-- }
	for name_end < masked.len && is_ident_char(masked[name_end]) { name_end++ }
	name := masked[name_start..name_end]
	description := builtin_attribute_description(name) or { return none }
	mut i := 0
	for i + 1 < masked.len && i < name_start {
		modern := masked[i] == `@` && masked[i + 1] == `[`
		if !modern && masked[i] != `[` {
			i++
			continue
		}
		open := if modern { i + 1 } else { i }
		close := matching_delimiter(masked, open, `[`, `]`)
		end := if close < 0 { masked.len } else { close }
		if name_start >= end {
			i = end + 1
			continue
		}
		if !modern && !legacy_attribute_context(masked, open, close) {
			i++
			continue
		}
		mut token := open + 1
		mut expects_name := true
		mut nested := 0
		for token < end {
			ch := masked[token]
			if expects_name && ch.is_space() {
				token++
				continue
			}
			if expects_name {
				if token == name_start {
					return Hover{
						contents: MarkupContent{
							kind:  'markdown'
							value: '```v\n${if modern { '@' } else { '' }}[${name}]\n```\n\n${description}\n\n[V documentation](${builtin_attribute_documentation_url(name)})'
						}
						range:    LSPRange{
							start: byte_offset_to_position(content, name_start, encoding)
							end:   byte_offset_to_position(content, name_end, encoding)
						}
					}
				}
				expects_name = false
			}
			if ch in [`(`, `[`, `{`] { nested++ }
			if ch in [`)`, `]`, `}`] && nested > 0 { nested-- }
			if ch == `;` && nested == 0 { expects_name = true }
			token++
		}
		return none
	}
	return none
}

// A bare `[name]` can also be an index, array literal, fixed-array size, or
// generic argument. Legacy attributes need a declaration context, unlike the
// unambiguous `@[name]` spelling. Incomplete bare brackets stay with normal hover.
fn legacy_attribute_context(masked string, open int, close int) bool {
	if close < open { return false }
	mut braces := []int{}
	mut square := 0
	mut round := 0
	for i in 0 .. open {
		match masked[i] {
			`{` { braces << i }
			`}` {
				if braces.len > 0 { braces.delete_last() }
			}
			`[` { square++ }
			`]` { square-- }
			`(` { round++ }
			`)` { round-- }
			else {}
		}
	}
	if square != 0 || round != 0 { return false }
	mut field_context := false
	mut body_start := 0
	if braces.len > 0 {
		brace := braces.last()
		start := (masked[..brace].last_index('\n') or { -1 }) + 1
		header := masked[start..brace].trim_space().trim_string_left('pub ').trim_space()
		field_context = header.starts_with('struct ') || header.starts_with('union ')
			|| header.starts_with('interface ')
		if !field_context { return false }
		body_start = brace + 1
	}
	line_start := (masked[..open].last_index('\n') or { -1 }) + 1
	start := if line_start > body_start { line_start } else { body_start }
	prefix := masked[start..open].trim_space()
	mut after := close + 1
	// Attributes can be stacked on one line or across several lines.
	for after < masked.len {
		for after < masked.len && masked[after].is_space() { after++ }
		attribute_open := if after + 1 < masked.len && masked[after] == `@`
			&& masked[after + 1] == `[` {
			after + 1
		} else {
			after
		}
		if attribute_open >= masked.len || masked[attribute_open] != `[` { break }
		attribute_close := matching_delimiter(masked, attribute_open, `[`, `]`)
		if attribute_close < 0 { return false }
		after = attribute_close + 1
	}
	if prefix == '' || legacy_attribute_prefix_only(prefix) {
		remaining := masked[after..].trim_space()
		if !field_context {
			declaration := remaining.trim_string_left('pub ').trim_space()
			return ['fn ', 'struct ', 'union ', 'enum ', 'interface ', 'type ', 'const ', '__global '].any(declaration.starts_with(it))
		}
		return legacy_attribute_field_prefix(remaining.all_before('\n'))
	}
	if !field_context || open == 0 || !masked[open - 1].is_space()
		|| !legacy_attribute_field_prefix(prefix) {
		return false
	}
	// A postfix field attribute ends the field line. A following type name
	// instead makes `[name]` a fixed-array type, never an attribute.
	end_of_line := masked[close + 1..].all_before('\n').trim_space()
	return end_of_line == '' || end_of_line == '}' || end_of_line.starts_with('@[')
		|| end_of_line.starts_with('[')
}

fn legacy_attribute_prefix_only(prefix string) bool {
	mut at := 0
	for at < prefix.len {
		for at < prefix.len && prefix[at].is_space() { at++ }
		if at == prefix.len { break }
		if prefix[at] == `@` { at++ }
		if at >= prefix.len || prefix[at] != `[` { return false }
		close := matching_delimiter(prefix, at, `[`, `]`)
		if close < 0 { return false }
		at = close + 1
	}
	return true
}

fn legacy_attribute_field_prefix(prefix string) bool {
	mut text := prefix.trim_space()
	for text.ends_with(']') {
		mut open := text.len - 1
		mut depth := 1
		for open > 0 && depth > 0 {
			open--
			if text[open] == `]` { depth++ }
			if text[open] == `[` { depth-- }
		}
		if depth != 0 || open == 0 { break }
		if text[open - 1] == `@` { open-- }
		if open == 0 || !text[open - 1].is_space() { break }
		text = text[..open].trim_space()
	}
	parts := text.fields()
	if parts.len < 2 || !is_plain_identifier(parts[0]) || parts[0] in v_keywords {
		return false
	}
	// Default expressions contain ordinary indexing too. Without a parser
	// proving their end, keep those ambiguous legacy brackets on normal hover.
	return !text.contains('=') && !text.contains(':') && parts[1][0] !in [`]`, `(`, `)`]
}
