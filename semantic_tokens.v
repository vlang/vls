// Copyright (c) 2025 Alexander Medvednikov. All rights reserved.
// Use of this source code is governed by a GPL license that can be found in the LICENSE file.
module main

import json2
import os

// Semantic token type indices — must match the order returned by semantic_token_types().
const sem_tok_keyword = 0
const sem_tok_comment = 1
const sem_tok_string = 2
const sem_tok_number = 3
const sem_tok_type = 4 // structs, enums, interfaces; uppercase-named identifiers
const sem_tok_function = 5
const sem_tok_method = 6
const sem_tok_property = 7
const sem_tok_variable = 8
const sem_tok_namespace = 9
const sem_tok_macro = 10
const sem_tok_parameter = 11
const sem_tok_receiver_parameter = 12
const sem_tok_attribute = 13
const sem_mod_constant = 1 << 1
const sem_mod_mutable = 1 << 2
const sem_mod_default_library = 1 << 3

const semantic_comptime_variables = ['VROOT', 'VMODROOT', 'VEXEROOT', 'FN', 'METHOD', 'MOD', 'STRUCT',
	'VEXE', 'FILE', 'DIR', 'LINE', 'COLUMN', 'VHASH', 'VCURRENTHASH', 'VMOD_FILE', 'VMODHASH',
	'FILE_LINE', 'LOCATION', 'BUILD_DATE', 'BUILD_TIME', 'BUILD_TIMESTAMP', 'OS', 'CCOMPILER',
	'BACKEND', 'PLATFORM']

// vfmt off
const num_literal_chars = [
	`0`, `1`, `2`, `3`, `4`, `5`, `6`, `7`, `8`, `9`,
	`.`, `_`, `x`, `X`, `o`, `O`,
	`a`, `b`, `c`, `d`, `e`, `f`,
	`A`, `B`, `C`, `D`, `E`, `F`
]!

// vfmt on

// semantic_token_types returns the ordered list of token-type names that forms
// the server's SemanticTokensLegend. Indices must match the sem_tok_* constants.
fn semantic_token_types() []string {
	return ['keyword', 'comment', 'string', 'number', 'type', 'function', 'method', 'property',
		'variable', 'namespace', 'macro', 'parameter', 'receiverParameter', 'attribute']
}

// semantic_token_modifiers returns the ordered list of modifier names.
fn semantic_token_modifiers() []string {
	return ['declaration', 'constant', 'mutable', 'defaultLibrary']
}

// SemToken holds the absolute position and classification of one semantic token.
struct SemToken {
	line     int
	start    int
	length   int
	type_idx int
	mod_bits int
}

// ByteSpan is an inclusive/exclusive byte range `[start, end)` in a line, used to carry
// function-signature group and parameter-name positions for lowercase type detection.
struct ByteSpan {
	start int
	end   int
}

struct TokenizeState {
	import_aliases               map[string]bool
	constant_variables           map[string]bool
	mutable_variables            map[string]bool
	parameter_variables          map[string]bool
	receiver_parameter_variables map[string]bool
	// goto_label_names holds every identifier that a `goto <name>` in the file
	// names. A `name:` that matches one is a goto label declaration, not a
	// struct-literal field key.
	goto_label_names map[string]bool
mut:
	in_block_comment   bool
	variable_scope     int // function scope of the current line; 0 is file level
	prev_trailer       int // last code byte of the previous line, for a lifetime opening a continuation line
	in_attribute_depth int // >0 while inside an `@[...]` attribute; carried across lines
	// in_attribute_parens is >0 while the current attribute scan is inside the
	// `(...)` argument list of a function-call-style attribute (`@[attr(...)]`);
	// carried across lines for multi-line call-style attributes.
	in_attribute_parens int
}

// tokenize_v_source returns all semantic tokens for the given V source text.
fn tokenize_v_source(content string) []SemToken {
	return semantic_source_tokens(content, 'full', .utf8, -1)
}

// The binding pass needs the full document. The token pass only needs the
// prefix through the requested range, including any earlier block comments.
fn semantic_source_tokens(content string, mode string, enc PositionEncoding, last_line int) []SemToken {
	lines, ascii := outline_source_lines(content)
	mut import_aliases := map[string]bool{}
	for binding in parse_import_bindings_in_lines(lines) {
		if binding.alias != '' && binding.module_path != '' {
			import_aliases[binding.alias] = true
		}
	}
	constant_variables, mutable_variables, parameter_variables, receiver_parameter_variables, line_scopes := collect_bindings_and_scopes(lines)
	mut state := TokenizeState{
		import_aliases:               import_aliases
		constant_variables:           constant_variables
		mutable_variables:            mutable_variables
		parameter_variables:          parameter_variables
		receiver_parameter_variables: receiver_parameter_variables
		goto_label_names:             collect_goto_label_names(lines)
	}
	mut tokens := []SemToken{cap: lines.len}
	for line_idx, line in lines {
		if last_line >= 0 && line_idx > last_line { break }
		state.variable_scope = line_scopes[line_idx]
		tokenize_v_line(line, line_idx, mut state, mut tokens)
		// A `'` opening a continuation line is a lifetime when the previous
		// line ends in `[` or `,`; track the trailer so the next line knows.
		trailer := line_trailer_byte(line)
		if trailer >= 0 {
			state.prev_trailer = trailer
		}
	}
	if mode == 'syntax' {
		tokens = tokens.filter(it.type_idx in [sem_tok_keyword, sem_tok_comment, sem_tok_string,
			sem_tok_number, sem_tok_macro])
	}
	if ascii || enc == .utf8 { return tokens }
	return convert_tokens_to_encoding(tokens, lines, enc)
}

// collect_goto_label_names returns the set of identifiers that appear as the
// target of a `goto <name>` in `lines`. A statement label `name:` is only ever
// declared for a `goto` that targets it, so matching a `name:` key against this
// set reliably tells a goto label apart from a struct-literal field key.
fn collect_goto_label_names(lines []string) map[string]bool {
	mut names := map[string]bool{}
	for line in lines {
		mut i := 0
		for i < line.len {
			if i + 4 <= line.len && line[i..i + 4] == 'goto'
				&& (i == 0 || !is_ident_char(line[i - 1])) {
				// Skip whitespace between `goto` and its target label.
				mut j := i + 4
				for j < line.len && (line[j] == ` ` || line[j] == `\t`) {
					j++
				}
				if j < line.len && is_ident_start(line[j]) {
					mut k := j
					for k < line.len && is_ident_char(line[k]) {
						k++
					}
					names[line[j..k]] = true
					i = k
					continue
				}
			}
			i++
		}
	}
	return names
}

// tokenize_v_line scans one source line and appends recognised tokens to `tokens`.
fn tokenize_v_line(line string, line_idx int, mut state TokenizeState, mut tokens []SemToken) {
	n := line.len
	mut col := 0

	// If we enter this line already inside an `@[...]` attribute (a multi-line
	// attribute opened on an earlier line), keep scanning the attribute content
	// until its `]` closes it or the line ends.
	if state.in_attribute_depth > 0 {
		col, _ = scan_attribute_content(line, col, n, line_idx, mut state, mut tokens)
	}

	// If we enter this line already inside a /* … */ block comment, advance until
	// the */ closing marker or end-of-line.
	if state.in_block_comment {
		start := 0
		for col < n {
			if col + 1 < n && line[col] == `*` && line[col + 1] == `/` {
				col += 2
				state.in_block_comment = false
				break
			}
			col++
		}
		if col > start {
			tokens << SemToken{
				line:     line_idx
				start:    start
				length:   col - start
				type_idx: sem_tok_comment
			}
		}
		if state.in_block_comment {
			return
		}
	}
	tokenize_v_code(line, col, n, line_idx, mut state, mut tokens)
}

// tokenize_v_code scans `line[from..to]` as V code and appends its tokens. It is
// used for whole lines and for the expressions inside string interpolations.
fn tokenize_v_code(line string, from int, to int, line_idx int, mut state TokenizeState, mut tokens []SemToken) {
	n := to
	mut col := from
	for col < n {
		c := line[col]

		// Skip whitespace.
		if c == ` ` || c == `\t` {
			col++
			continue
		}

		// Block comment: /* … */
		if col + 1 < n && c == `/` && line[col + 1] == `*` {
			start := col
			col += 2
			mut closed := false
			for col < n {
				if col + 1 < n && line[col] == `*` && line[col + 1] == `/` {
					col += 2
					closed = true
					break
				}
				col++
			}
			if !closed {
				state.in_block_comment = true
			}
			tokens << SemToken{
				line:     line_idx
				start:    start
				length:   col - start
				type_idx: sem_tok_comment
			}
			continue
		}

		// Line comment: // …
		if col + 1 < n && c == `/` && line[col + 1] == `/` {
			tokens << SemToken{
				line:     line_idx
				start:    col
				length:   n - col
				type_idx: sem_tok_comment
			}
			return
		}

		// String with prefix: c"…", r"…", c'…', r'…'
		if (c == `c` || c == `r`) && col + 1 < n && (line[col + 1] == `"` || line[col + 1] == `'`) {
			start := col
			col++ // skip prefix
			quote := line[col]
			col++ // skip opening quote
			for col < n {
				if line[col] == `\\` {
					col += 2
					continue
				}
				if line[col] == quote {
					col++
					break
				}
				col++
			}
			tokens << SemToken{
				line:     line_idx
				start:    start
				length:   col - start
				type_idx: sem_tok_string
			}
			continue
		}

		// String literals: "…" or '…'. A lifetime annotation is type
		// syntax: tokenizing `'a` as a string would paint it and shift
		// every token after it on the line. A `'` opening a continuation
		// line falls back to the previous line's trailing delimiter.
		if c == `'` {
			mut prev_nonspace := previous_nonspace_byte(line, col)
			if prev_nonspace == 0 {
				prev_nonspace = state.prev_trailer
			}
			_, life_end := lifetime_at(line, col, prev_nonspace)
			if life_end > col {
				col = life_end
				continue
			}
		}
		if c == `"` || c == `'` {
			col = tokenize_v_string(line, col, n, line_idx, mut state, mut tokens)
			continue
		}

		// Rune literal: `x`, `\n`, `中` — a single character between backticks.
		// Runes are character literals (like c'…' bytes), so they are string tokens;
		// backticks must not be mistaken for an identifier, type or number.
		if c == `\`` {
			start := col
			col++
			for col < n {
				if line[col] == `\\` {
					col += 2
					continue
				}
				if line[col] == `\`` {
					col++
					break
				}
				col++
			}
			tokens << SemToken{
				line:     line_idx
				start:    start
				length:   col - start
				type_idx: sem_tok_string
			}
			continue
		}

		// Number literal (integer or float).
		if c.is_digit() {
			start := col
			for col < n {
				ch := line[col]
				if ch in num_literal_chars {
					col++
				} else {
					break
				}
			}
			tokens << SemToken{
				line:     line_idx
				start:    start
				length:   col - start
				type_idx: sem_tok_number
			}
			continue
		}

		// Compile-time constructs include their sigil. Escaped identifiers such
		// as @type are not compile-time variables and retain normal tokenization.
		if c in [`$`, `@`] && col + 1 < n && is_ident_start(line[col + 1]) {
			mut end := col + 1
			for end < n && is_ident_char(line[end]) { end++ }
			name := line[col + 1..end]
			if c == `$` || name in semantic_comptime_variables {
				tokens << SemToken{
					line:     line_idx
					start:    col
					length:   end - col
					type_idx: sem_tok_macro
					mod_bits: if c == `@` { sem_mod_constant | sem_mod_default_library } else { 0 }
				}
				col = end
				continue
			}
		}

		// V attribute: `@[...]` (e.g. `@[params]`, `@[json: 'x']`,
		// `@[module.attr]`, `@[name(args)]`, and `;`/`,`-separated multiples).
		// The whole `@[...]` region is an attribute; names and delimiters are
		// `attribute`, argument values keep their natural type.
		if c == `@` && col + 1 < n && line[col + 1] == `[` {
			col = tokenize_v_attribute(line, col, n, line_idx, mut state, mut tokens)
			continue
		}

		// Identifier, keyword, type, or builtin function name.
		if is_ident_start(c) {
			start := col
			for col < n {
				ch := line[col]
				if ch in identifier_chars {
					col++
				} else {
					break
				}
			}
			word := line[start..col]
			mut tok_type := classify_v_identifier_at(line, start, col, word, state.import_aliases)
			// A `name:` occurrence is either a struct-literal field key (`Foo{ name: x }`,
			// the named arguments of a `[params]`-struct call) or a `goto` statement label
			// (`name:`). A goto label is the target of a `goto <name>` elsewhere in the
			// file. Neither is a local binding: a field key is a property, a goto label is
			// a bare variable, and both must not inherit the token type or modifier of a
			// same-named mutable/parameter/receiver binding.
			is_field_label := occurrence_is_field_label(line, col) && word !in v_keywords
			is_goto_label := is_field_label && word in state.goto_label_names
			if is_goto_label {
				// A goto label declaration stays a plain `variable` with no binding
				// annotations (it is not a struct property).
			} else if is_field_label {
				tok_type = sem_tok_property
			} else if tok_type == sem_tok_variable
				&& variable_binding_key(state.variable_scope, word) in state.receiver_parameter_variables {
				tok_type = sem_tok_receiver_parameter
			}
			if tok_type == sem_tok_variable
				&& !is_field_label
				&& variable_binding_key(state.variable_scope, word) in state.parameter_variables {
				tok_type = sem_tok_parameter
			}
			if tok_type >= 0 {
				mut mod_bits := 0
				// A field label or goto label has no scope-keyed binding, so it never
				// matches a mutable variable, parameter or receiver — its mutability is
				// decided by the struct definition or the label itself, which a
				// line-based scanner cannot see. Keep it unmodified.
				if !is_field_label && (tok_type == sem_tok_variable || tok_type == sem_tok_property
					|| tok_type == sem_tok_parameter || tok_type == sem_tok_receiver_parameter) {
					// A binding at the current function scope shadows a same-named
					// module-level mutable, so only its own mutability applies.
					local_key := variable_binding_key(state.variable_scope, word)
					if local_key in state.mutable_variables {
						mod_bits |= sem_mod_mutable
					} else if !is_receiver_or_parameter_at(state, word)
						&& variable_binding_key(0, word) in state.mutable_variables {
						// No function-scope shadow: a module-level mutable applies.
						mod_bits |= sem_mod_mutable
					}
				}
				// constant is global-only. A mutable local that shadows a global const
				// name is mutable, not constant.
				if tok_type == sem_tok_variable && !is_field_label && mod_bits & sem_mod_mutable == 0
					&& variable_binding_key(0, word) in state.constant_variables {
					mod_bits |= sem_mod_constant
				}
				if previous_nonspace_byte(line, start) != `.`
					&& ((tok_type == sem_tok_type && word in v_builtin_types)
						|| (tok_type == sem_tok_function && word in v_builtins)) {
					mod_bits |= sem_mod_default_library
				}
				tokens << SemToken{
					line:     line_idx
					start:    start
					length:   col - start
					type_idx: tok_type
					mod_bits: mod_bits
				}
			}
			continue
		}

		col++
	}
}

// tokenize_v_attribute emits the `@[` opener of a V attribute as an `attribute`
// token and scans the rest of its content. `col` points at the `@` on entry and
// moves past the closing `]` (or to end-of-line if the attribute spans lines).
fn tokenize_v_attribute(line string, col int, n int, line_idx int, mut state TokenizeState,
	mut tokens []SemToken) int {
	start := col
	state.in_attribute_depth = 1
	mut newcol := col + 2 // skip `@[`
	tokens << SemToken{
		line:     line_idx
		start:    start
		length:   newcol - start
		type_idx: sem_tok_attribute
	}
	newcol, _ = scan_attribute_content(line, newcol, n, line_idx, mut state, mut tokens)
	return newcol
}

// scan_attribute_content continues scanning the inside of an `@[...]` attribute
// from `col`. Attribute names, delimiters and the `.` of qualified names are
// `attribute`; string and number argument values keep their natural type. It
// tracks `state.in_attribute_depth` for nested `[`/`]` and multi-line
// attributes. Returns the next column to scan and whether the attribute closed.
fn scan_attribute_content(line string, col int, n int, line_idx int, mut state TokenizeState,
	mut tokens []SemToken) (int, bool) {
	mut i := col
	for i < n && state.in_attribute_depth > 0 {
		c := line[i]
		// Whitespace separates attribute items.
		if c == ` ` || c == `\t` {
			i++
			continue
		}
		// String argument values: '…', "…", r'…', c'…', r"…", c"…".
		if c == `"` || c == `'` {
			i = tokenize_v_string(line, i, n, line_idx, mut state, mut tokens)
			continue
		}
		if (c == `c` || c == `r`) && i + 1 < n && (line[i + 1] == `"` || line[i + 1] == `'`) {
			start := i
			i++
			quote := line[i]
			i++
			for i < n {
				if line[i] == `\\` {
					i += 2
				} else if line[i] == quote {
					i++
					break
				} else {
					i++
				}
			}
			tokens << SemToken{
				line:     line_idx
				start:    start
				length:   i - start
				type_idx: sem_tok_string
			}
			continue
		}
		// Number argument values.
		if c in digit_chars {
			start := i
			for i < n {
				if line[i] in num_literal_chars {
					i++
				} else {
					break
				}
			}
			tokens << SemToken{
				line:     line_idx
				start:    start
				length:   i - start
				type_idx: sem_tok_number
			}
			continue
		}
		// Nested bracket changes the attribute depth.
		if c == `[` {
			state.in_attribute_depth++
			tokens << SemToken{
				line:     line_idx
				start:    i
				length:   1
				type_idx: sem_tok_attribute
			}
			i++
			continue
		}
		if c == `]` {
			state.in_attribute_depth--
			tokens << SemToken{
				line:     line_idx
				start:    i
				length:   1
				type_idx: sem_tok_attribute
			}
			i++
			continue
		}
		// Function-call-style attribute args open and close with parentheses.
		if c == `(` {
			state.in_attribute_parens++
			i++
			continue
		}
		if c == `)` {
			if state.in_attribute_parens > 0 {
				state.in_attribute_parens--
			}
			i++
			continue
		}
		// Attribute name, possibly qualified (`module.attr`) or a bare config /
		// condition name (the value of `@[if foo]` or `@[c malloc]`).
		if is_ident_start(c) {
			start := i
			for i < n {
				ch := line[i]
				if is_ident_char(ch) {
					i++
				} else {
					break
				}
			}
			// Consume a `.name` suffix so a qualified attribute reads as one name.
			for i < n && line[i] == `.` && i + 1 < n && is_ident_start(line[i + 1]) {
				i++ // the dot
				for i < n && is_ident_char(line[i]) {
					i++
				}
			}
			// A `name:` key inside a function-call-style argument list
			// (`@[attr(name: 1, other: 'x')]`) is a named argument, so it is a
			// property — just like struct-init and `[params]`-call field keys.
			tok_type := if state.in_attribute_parens > 0 && occurrence_is_field_label(line, i) {
				sem_tok_property
			} else {
				sem_tok_attribute
			}
			tokens << SemToken{
				line:     line_idx
				start:    start
				length:   i - start
				type_idx: tok_type
			}
			continue
		}
		// Other punctuation inside the attribute (`:` `(` `)` `;` `,` `=` `.` `@`) is
		// part of the attribute structure, not a token on its own.
		i++
	}
	// Leave the depth in `state` so a following line can continue a multi-line
	// attribute. When it reached zero the attribute is closed on this line.
	return i, state.in_attribute_depth == 0
}

// collect_bindings_and_scopes walks `lines` and returns binding-key maps —
// (scope 0) in `constant`, mutable bindings (`mut :=' locals, `mut` parameters and struct
// fields under a `mut:` section) in `mutable`, ordinary `parameter` bindings, and the
// `receiver_parameter` bindings — together with the per-line function scope. It is a
// line-based heuristic, not a full parser.
fn collect_bindings_and_scopes(lines []string) (map[string]bool, map[string]bool, map[string]bool, map[string]bool, []int) {
	mut constant := map[string]bool{}
	mut mutable := map[string]bool{}
	mut parameter := map[string]bool{}
	mut receiver_parameter := map[string]bool{}
	mut line_scopes := []int{cap: lines.len}
	mut in_const_block := false
	mut variable_scope := 0
	mut next_scope := 1
	mut brace_depth := 0
	mut function_base_depth := 0
	mut function_body_started := false
	mut struct_scan := StructScanState{}
	for raw_line in lines {
		line := raw_line.all_before('//').trim_space()
		stripped := if line.starts_with('pub ') { line[4..] } else { line }
		if stripped.starts_with('fn ') {
			variable_scope = next_scope
			next_scope++
			function_base_depth = brace_depth
			function_body_started = false
		}
		line_scopes << variable_scope
		if line == '' {
			continue
		}
		if line == 'const (' {
			in_const_block = true
			continue
		}
		if in_const_block {
			if line == ')' {
				in_const_block = false
				continue
			}
			if eq := line.index('=') {
				// consts are only legal at module level, so their scope is always 0.
				record_binding(line[..eq].trim_space(), 0, mut constant)
			}
			continue
		}
		if line.starts_with('const ') {
			if eq := line.index('=') {
				record_binding(line[6..eq].trim_space(), 0, mut constant)
			}
		}
		if assign := line.index(' := ') {
			lhs := line[..assign].trim_space()
			// Only `mut` bindings are tracked for the mutable modifier; immutable
			// `:=` locals get no modifier.
			if lhs.starts_with('mut ') {
				names := lhs[4..]
				for name in names.split(',') {
					fields := name.fields()
					if fields.len > 0 {
						record_binding(fields.last(), variable_scope, mut mutable)
					}
				}
			}
		}
		collect_parameter_and_receiver_bindings(line, variable_scope, mut mutable, mut parameter,
			mut receiver_parameter)
		collect_for_loop_mut_bindings(line, variable_scope, mut mutable)
		collect_if_mut_bindings(line, variable_scope, mut mutable)
		collect_struct_mut_fields(line, mut struct_scan, mut mutable)
		if variable_scope != 0 {
			if line.contains('{') {
				function_body_started = true
			}
			brace_depth += line.count('{') - line.count('}')
			if function_body_started && brace_depth <= function_base_depth {
				variable_scope = 0
				function_body_started = false
			}
		} else {
			brace_depth += line.count('{') - line.count('}')
		}
	}
	return constant, mutable, parameter, receiver_parameter, line_scopes
}

// StructScanState carries the line-scan state for recognising struct fields under a
// `mut:` section. Kept as a struct so it can be passed by `mut`.
struct StructScanState {
mut:
	in_mut_section      bool
	struct_depth        int
	struct_body_started bool
}

// collect_struct_mut_fields tracks the parser flags needed to recognise fields under a
// `mut:` section and records each so-declared field (scope 0) in `mutable`.
fn collect_struct_mut_fields(line string, mut s StructScanState, mut mutable map[string]bool) {
	stripped := if line.starts_with('pub ') { line[4..] } else { line }
	if stripped.starts_with('struct ') {
		s.in_mut_section = false
		s.struct_depth = 0
		s.struct_body_started = false
		// A struct header may already open its body on the same line.
		if line.contains('{') {
			s.struct_body_started = true
			s.struct_depth = 1
		}
		return
	}
	if s.struct_depth == 0 && !s.struct_body_started {
		return
	}
	if line == 'mut:' {
		s.in_mut_section = true
		return
	}
	if line == 'pub mut:' || line == 'pub:' {
		s.in_mut_section = line == 'pub mut:'
		return
	}
	if s.in_mut_section {
		// Fields in a `mut:` section are declared as `name Type` (no colon). Skip
		// blank/brace keys, and skip the `mut:` markers already returned above.
		line_fields := line.fields()
		if line_fields.len > 0 {
			name := line_fields[0]
			// The opening line of a nested struct (or the struct's own closing brace
			// overlay) is not a field of the enclosing one, so only record plain names.
			if name != 'mut' && name != 'struct' && name != '{' && name != '}' {
				record_binding(name, 0, mut mutable)
			}
		}
	}
	s.struct_depth += line.count('{') - line.count('}')
	if s.struct_body_started && s.struct_depth <= 0 {
		s.in_mut_section = false
		s.struct_body_started = false
	}
}

// collect_parameter_and_receiver_bindings scans a `fn` / `pub fn` declaration line and
// records each parameter name in `parameter` and the method's receiver (the first paren
// group, when the line is a method) in `receiver_parameter`. `mut`-declared names are
// also recorded in `mutable`.
fn collect_parameter_and_receiver_bindings(line string, variable_scope int, mut mutable map[string]bool,
	mut parameter map[string]bool, mut receiver_parameter map[string]bool) {
	stripped := if line.starts_with('pub fn ') {
		line[7..]
	} else if line.starts_with('fn ') {
		line[3..]
	} else {
		return
	}
	mut search_start := 0
	mut group_idx := 0
	for search_start < stripped.len {
		open_offset := stripped[search_start..].index('(') or { return }
		open := search_start + open_offset
		close_offset := stripped[open + 1..].index(')') or { return }
		close := open + 1 + close_offset
		// A method's first paren group is the receiver when a method-name token followed
		// by another `(` appears after it.
		is_receiver := group_idx == 0 && is_method_receiver_group(stripped, close)
		for raw_parameter in split_top_level_commas(stripped[open + 1..close]) {
			parts := raw_parameter.trim_space().fields()
			if parts.len < 2 {
				continue
			}
			// The name is the word after an optional `mut` / `shared` prefix, else words[0].
			is_mut := parts[0] == 'mut'
			name := if is_mut && parts.len > 1 { parts[1] } else { parts[0] }
			if is_receiver {
				record_binding(name, variable_scope, mut receiver_parameter)
			} else {
				record_binding(name, variable_scope, mut parameter)
			}
			// Only `mut` bindings are tracked for the mutable modifier.
			if is_mut && 1 < parts.len - 1 {
				record_binding(name, variable_scope, mut mutable)
			}
		}
		search_start = close + 1
		group_idx++
	}
}

// call_paren_follows reports whether the identifier ending at `word_end` is invoked as a
// call — i.e. it is followed (optionally after a balanced generic list `[...]` and
// whitespace) by an opening `(`. Returns false when nothing but whitespace/non-paren chars
// follow, so a bare function reference (`f := identity[int]`) is not a call.
fn call_paren_follows(line string, word_end int) bool {
	mut i := word_end
	for i < line.len && (line[i] == ` ` || line[i] == `\t`) {
		i++
	}
	if i < line.len && line[i] == `[` {
		// Skip a balanced [ ... ] (across nested brackets and string literal type args).
		mut depth := 0
		for i < line.len {
			c := line[i]
			if c == `'` || c == `"` {
				quote := c
				i++
				for i < line.len && line[i] != quote {
					if line[i] == `\\` {
						i++
					}
					i++
				}
			} else if c == `[` {
				depth++
			} else if c == `]` {
				depth--
				if depth == 0 {
					i++
					break
				}
			}
			i++
		}
		for i < line.len && (line[i] == ` ` || line[i] == `\t`) {
			i++
		}
	}
	return i < line.len && line[i] == `(`
}

// is_method_receiver_group reports whether the paren group closed by the `)` at `close`
// is a method receiver — i.e. a method name (an identifier, an optional generic list
// and another `(`, or an operator overload signature) begins after it — rather than an
// ordinary parameter list. Operator overloads put an operator symbol where the method
// name would be: `fn (v Vec) + (other Vec) Vec`.
fn is_method_receiver_group(s string, close int) bool {
	mut i := close + 1
	for i < s.len && (s[i] == ` ` || s[i] == `\t`) {
		i++
	}
	if i >= s.len {
		return false
	}
	if is_ident_char(s[i]) {
		// Ordinary method: an identifier method name.
		for i < s.len && is_ident_char(s[i]) {
			i++
		}
		return call_paren_follows(s, i)
	}
	// Operator overload: an operator symbol (e.g. `+`, `==`, `<<`, `[]`) where the
	// method name would be, followed by the operand's `(`.
	if is_operator_symbol_char(s[i]) {
		for i < s.len && is_operator_symbol_char(s[i]) {
			i++
		}
		return call_paren_follows(s, i)
	}
	return false
}

// is_operator_symbol_char reports whether `c` can appear in a V operator-overload
// method name (`fn (a Tile) ==`, `fn (a Matrix) []`), i.e. one of the operator symbols
// that stand where a method name would be.
fn is_operator_symbol_char(c u8) bool {
	return c == `+` || c == `-` || c == `*` || c == `/` || c == `%` || c == `<` || c == `>`
		|| c == `=` || c == `!` || c == `&` || c == `|` || c == `^` || c == `[` || c == `]`
}

// is_receiver_or_parameter_at reports whether `word` is bound as a receiver or
// parameter at the current function scope. Such a binding shadows a same-named
// module-level mutable, so the module-level mutable must not apply to it.
fn is_receiver_or_parameter_at(state TokenizeState, word string) bool {
	key := variable_binding_key(state.variable_scope, word)
	return key in state.receiver_parameter_variables || key in state.parameter_variables
}

fn variable_binding_key(variable_scope int, name string) string {
	return '${variable_scope}:${name}'
}

// collect_for_loop_mut_bindings recognises a `for ... in ...` loop whose element
// binding is declared mutable (`for mut x in arr`, `for _, mut x in arr`,
// `for i, mut x in arr`) and records the loop variable in `mutable`.
fn collect_for_loop_mut_bindings(line string, variable_scope int, mut mutable map[string]bool) {
	stripped := if line.starts_with('for ') { line[3..] } else { return }
	in_pos := stripped.index(' in ') or { return }
	head := stripped[..in_pos].trim_space()
	head_words := head.fields()
	for i, w in head_words {
		if w == 'mut' && i + 1 < head_words.len {
			record_binding(head_words[i + 1], variable_scope, mut mutable)
		}
	}
}

// collect_if_mut_bindings recognises an if-guard with a mutable short declaration
// (`if mut x := expr`, `if a, mut b := expr`, and the `else if` forms), and records the
// mutable binding(s) in `mutable`.
fn collect_if_mut_bindings(line string, variable_scope int, mut mutable map[string]bool) {
	if !line.starts_with('if ') && !line.starts_with('else if ') {
		return
	}
	eq := line.index(' := ') or { return }
	prefix := if line.starts_with('else if ') { 8 } else { 3 }
	lhs := line[prefix..eq].trim_space()
	lhs_words := lhs.fields()
	for i, w in lhs_words {
		if w == 'mut' && i + 1 < lhs_words.len {
			record_binding(lhs_words[i + 1], variable_scope, mut mutable)
		}
	}
}

fn record_binding(name string, variable_scope int, mut bindings map[string]bool) {
	if name == '' || name == '_' {
		return
	}
	bindings[variable_binding_key(variable_scope, name)] = true
}

fn classify_v_identifier_at(line string, start int, end int, word string, import_aliases map[string]bool) int {
	mut first := 0
	for first < start && line[first].is_space() { first++ }
	if start - first >= 6 && line[first] in [`m`, `i`] {
		prefix := line.substr_unsafe(first, start)
		if prefix.trim_space() == 'module' || prefix.trim_space() == 'import' || prefix.starts_with('import ') {
			return sem_tok_namespace
		}
	}
	if word in import_aliases {
		return sem_tok_namespace
	}
	base_type := classify_v_identifier(word)
	if base_type >= 0 {
		return base_type
	}
	mut prev := start - 1
	for prev >= 0 && (line[prev] == ` ` || line[prev] == `\t`) {
		prev--
	}
	if call_paren_follows(line, end) {
		if prev >= 0 && line[prev] == `.` {
			receiver := identifier_before_dot(line, prev)
			if receiver in import_aliases {
				return sem_tok_function
			}
			return sem_tok_method
		}
		if is_method_declaration_identifier(line, start) {
			return sem_tok_method
		}
		return sem_tok_function
	}
	if prev >= 0 && line[prev] == `.` {
		return sem_tok_property
	}
	// A lowercase-named type (produced by `translated`/`generated` code) in an
	// unambiguous declaration or function-signature position is a `type`. Ordinary
	// lowercase variables, parameters, receivers and callable names are not, so this
	// only fires for a word the grammar makes a type.
	if classify_lowercase_type_at(line, start, end, word) == sem_tok_type {
		return sem_tok_type
	}
	return sem_tok_variable
}

// classify_lowercase_type_at reports whether `word` at `line[start..end]` is a lowercase
// type name (as emitted by `translated`/`generated` code) in an unambiguous declaration or
// function-signature position, returning `sem_tok_type`, or -1 otherwise. A plain lowercase
// identifier — a variable, parameter, receiver or callable name — yields -1.
fn classify_lowercase_type_at(line string, start int, end int, word string) int {
	if word == '_' || word in v_keywords || word in v_builtins || word in v_builtin_types {
		return -1
	}
	n := line.len
	mut p := 0
	for p < n && (line[p] == ` ` || line[p] == `\t`) {
		p++
	}
	if line[p..].starts_with('pub ') {
		p += 4
		for p < n && (line[p] == ` ` || line[p] == `\t`) {
			p++
		}
	}
	// Type-declaration headers: `struct foo`, `type foo`, `enum foo`, `interface foo`.
	for kw in ['struct ', 'type ', 'enum ', 'interface '] {
		if line[p..].starts_with(kw) {
			mut ws := p + kw.len
			for ws < n && (line[ws] == ` ` || line[ws] == `\t`) {
				ws++
			}
			mut w_end := ws
			for w_end < n && is_ident_char(line[w_end]) {
				w_end++
			}
			if ws == start && w_end == end {
				return sem_tok_type
			}
			return -1
		}
	}
	// Function signatures only: `fn` / `pub fn`.
	if !line[p..].starts_with('fn ') {
		return -1
	}
	return classify_fn_signature_type(line, p + 3, start, end)
}

// classify_fn_signature_type classifies a lowercase word inside a `fn` signature declared
// on `line` (`sig_start` is just past `fn `): a receiver/parameter type, or the return type
// between the closing `)` of the signature and the body. A callable name is never a type.
fn classify_fn_signature_type(line string, sig_start int, start int, end int) int {
	n := line.len
	mut groups := []ByteSpan{}
	mut i := sig_start
	for i < n {
		if line[i] == `(` {
			open := i
			mut depth := 0
			mut j := open
			for j < n {
				if line[j] == `(` {
					depth++
				} else if line[j] == `)` {
					depth--
					if depth == 0 {
						break
					}
				}
				j++
			}
			if j < n {
				groups << ByteSpan{
					start: open
					end:   j
				}
				i = j + 1
				continue
			}
		}
		i++
	}
	if groups.len == 0 {
		return -1
	}
	last_close := groups[groups.len - 1].end
	mut body_open := last_close + 1
	for body_open < n && line[body_open] != `{` {
		body_open++
	}
	if body_open >= n {
		body_open = n
	}
	for g in groups {
		g_open := g.start
		g_close := g.end
		if start > g_open && end <= g_close {
			if is_signature_type_word(line, g_open, g_close, start, end) {
				return sem_tok_type
			}
			return -1
		}
	}
	if start >= last_close + 1 && end <= body_open {
		// A return type is the non-callable word ahead of the body. A word followed by
		// `(` would be the method's name / a bound function, not the return type.
		mut q := end
		for q < body_open && (line[q] == ` ` || line[q] == `\t`) {
			q++
		}
		if !(q < body_open && line[q] == `(`) {
			return sem_tok_type
		}
	}
	return -1
}

// is_signature_type_word reports whether the word at `[start, end)` inside the paren group
// `line[open..close]` is a type (not the parameter/receiver name, nor an anonymous `_`).
fn is_signature_type_word(line string, open int, close int, start int, end int) bool {
	name_spans := param_name_spans(line, open, close)
	for ns in name_spans {
		if ns.start == start && ns.end == end {
			return false
		}
	}
	return true
}

// param_name_spans returns the [start, end) byte spans of every parameter/receiver name in
// the paren group `line[open..close]`, i.e. the first identifier of each comma-separated
// parameter, after any `mut`/`shared`/`atomic` modifier and ignoring anonymous `_`.
fn param_name_spans(line string, open int, close int) []ByteSpan {
	mut names := []ByteSpan{}
	mut at_segment_start := true
	mut i := open + 1
	for i < close {
		c := line[i]
		if c == `,` {
			at_segment_start = true
			i++
			continue
		}
		if at_segment_start {
			if c == ` ` || c == `\t` {
				i++
				continue
			}
			if is_ident_start(c) {
				w_start := i
				for i < close && is_ident_char(line[i]) {
					i++
				}
				w := line[w_start..i]
				if w in ['mut', 'shared', 'atomic'] {
					at_segment_start = true // skip the modifier, the name follows
					continue
				}
				if w != '_' {
					names << ByteSpan{
						start: w_start
						end:   i
					}
				}
				at_segment_start = false
				continue
			}
			// A type sigil (`&`, `?`, `!`, `[`, `*`) opens this segment's type
			// before its name, as the return tuple `(&Foo, int)` does. Skip the
			// sigil and keep looking for the segment's first identifier. Without
			// this advance the loop never terminates on such a segment, which
			// hangs tokenization of any `fn` signature that has one.
			i++
			continue
		}
		i++
	}
	return names
}

fn is_method_declaration_identifier(line string, start int) bool {
	fn_offset := line.index('fn (') or { return false }
	receiver_open := fn_offset + 3
	receiver_close_offset := line[receiver_open + 1..].index(')') or { return false }
	receiver_close := receiver_open + 1 + receiver_close_offset
	mut name_start := receiver_close + 1
	for name_start < line.len && (line[name_start] == ` ` || line[name_start] == `\t`) {
		name_start++
	}
	return start == name_start
}

fn identifier_before_dot(line string, dot int) string {
	if dot <= 0 || dot > line.len || line[dot] != `.` {
		return ''
	}
	mut start := dot
	for start > 0 && is_ident_char(line[start - 1]) {
		start--
	}
	return line[start..dot]
}

// tokenize_v_string scans the string literal whose quote is at `line[start]` and
// returns the column after it. Only its literal parts are string tokens: a
// `${expr}` is tokenized as the code it is. An unbraced `$name` is text, since V
// interpolates only `${}`, so it stays in the string token.
fn tokenize_v_string(line string, start int, to int, line_idx int, mut state TokenizeState, mut tokens []SemToken) int {
	quote := line[start]
	mut segment_start := start
	mut col := start + 1
	for col < to {
		ch := line[col]
		if ch == `\\` {
			col += 2
			continue
		}
		if ch == quote {
			col++
			break
		}
		if ch == `$` && col + 1 < to && line[col + 1] == `{` {
			close := interpolation_end(line, col + 1, to)
			if close < 0 {
				col++
				continue
			}
			append_string_token(mut tokens, line_idx, segment_start, col)
			tokenize_v_code(line, col + 2, close, line_idx, mut state, mut tokens)
			col = close + 1
			segment_start = col
			continue
		}
		col++
	}
	if col > to {
		col = to
	}
	append_string_token(mut tokens, line_idx, segment_start, col)
	return col
}

fn append_string_token(mut tokens []SemToken, line_idx int, start int, end int) {
	if end > start {
		tokens << SemToken{
			line:     line_idx
			start:    start
			length:   end - start
			type_idx: sem_tok_string
		}
	}
}

// interpolation_end returns the column of the `}` that closes the interpolation
// whose `{` is at `line[open]`, skipping nested braces and strings, or -1.
fn interpolation_end(line string, open int, to int) int {
	mut depth := 0
	mut i := open
	for i < to {
		c := line[i]
		// A lifetime annotation is type syntax, not a string opener:
		// skipping `'a` as a string would swallow the `}` that closes
		// the interpolation.
		if c == `'` {
			_, life_end := lifetime_at(line, i, previous_nonspace_byte(line, i))
			if life_end > i {
				i = life_end
				continue
			}
		}
		if c == `'` || c == `"` {
			i++
			for i < to && line[i] != c {
				if line[i] == `\\` {
					i++
				}
				i++
			}
		} else if c == `{` {
			depth++
		} else if c == `}` {
			depth--
			if depth == 0 {
				return i
			}
		}
		i++
	}
	return -1
}

// Keep the vocabulary shared with completion. A single lookup replaces
// three linear searches for every ordinary identifier.
const semantic_identifier_types = build_semantic_identifier_types()

fn build_semantic_identifier_types() map[string]int {
	mut types := map[string]int{}
	for word in v_builtin_types { types[word] = sem_tok_type }
	for word in v_builtins { types[word] = sem_tok_function }
	for word in v_keywords { types[word] = sem_tok_keyword }
	return types
}

fn classify_v_identifier(word string) int {
	if kind := semantic_identifier_types[word] { return kind }
	// V naming convention: types start with an uppercase letter.
	if word != '' && word[0] >= `A` && word[0] <= `Z` {
		return sem_tok_type
	}
	return -1
}

// convert_tokens_to_encoding rewrites each token's byte-based `start`/`length`
// into the client's negotiated position encoding, so semantic-token positions
// are consistent with the advertised encoding for non-ASCII lines (P2-01).
fn convert_tokens_to_encoding(tokens []SemToken, lines []string, enc PositionEncoding) []SemToken {
	if enc == .utf8 {
		// The tokenizer already works in byte offsets.
		return tokens
	}
	mut out := []SemToken{cap: tokens.len}
	for tok in tokens {
		if tok.line < 0 || tok.line >= lines.len {
			out << tok
			continue
		}
		line := lines[tok.line]
		enc_start := byte_to_encoded_col(line, tok.start, enc)
		enc_end := byte_to_encoded_col(line, tok.start + tok.length, enc)
		out << SemToken{
			...tok
			start:  enc_start
			length: enc_end - enc_start
		}
	}
	return out
}

// encode_semantic_tokens converts absolute-position SemTokens into the
// delta-encoded integer array required by the LSP SemanticTokens protocol.
// Tokens must already be ordered by (line, start) ascending.
fn encode_semantic_tokens(raw_tokens []SemToken) []int {
	mut result := []int{cap: raw_tokens.len * 5}
	mut prev_line := 0
	mut prev_char := 0
	for tok in raw_tokens {
		delta_line := tok.line - prev_line
		delta_char := if tok.line == prev_line { tok.start - prev_char } else { tok.start }
		result << delta_line
		result << delta_char
		result << tok.length
		result << tok.type_idx
		result << tok.mod_bits
		prev_line = tok.line
		prev_char = tok.start
	}
	return result
}

// Editors can request both a full update and the visible range of a buffer.
// Borrow the last full result from the delta history, retaining at most one
// bounded source for exact comparisons across edits and configuration changes.
struct SemanticTokenSource {
	uri       string
	content   string
	mode      string
	encoding  PositionEncoding
	result_id string
}

fn (mut app App) forget_semantic_tokens(uri string) {
	app.semantic_token_snapshots.delete(uri)
	if source := app.last_token_source {
		if source.uri == uri {
			app.last_token_source = none
		}
	}
}

fn (app &App) current_token_data(uri string, content string, mode string) ?[]int {
	source := app.last_token_source or { return none }
	if source.uri != uri || source.mode != mode || source.encoding != app.position_encoding
		|| source.content != content {
		return none
	}
	snapshot := app.semantic_token_snapshots[uri] or { return none }
	if snapshot.result_id != source.result_id {
		return none
	}
	return snapshot.data
}

// Only the first token of a range changes its delta base. Later tokens
// still refer to their immediate predecessor in the full response.
fn semantic_token_range(data []int, requested LSPRange) []int {
	mut line := 0
	mut col := 0
	mut first := -1
	mut start := Position{}
	mut i := 0
	for ; i < data.len; i += 5 {
		line += data[i]
		col = if data[i] == 0 { col + data[i + 1] } else { data[i + 1] }
		if line > requested.end.line || (line == requested.end.line && col >= requested.end.char) {
			break
		}
		if first < 0 && (line > requested.start.line
			|| (line == requested.start.line && col >= requested.start.char)) {
			first = i
			start = Position{line, col}
		}
	}
	if first < 0 {
		return []
	}
	mut result := data[first..i].clone()
	result[0] = start.line
	result[1] = start.char
	return result
}

// handle_semantic_tokens handles the textDocument/semanticTokens/full LSP request,
// returning semantic highlighting data for the entire document.
fn (mut app App) handle_semantic_tokens(request Request) Response {
	params := json2.decode[SemanticTokensParams](request.params) or {
		$if debug {
			log('Failed to decode SemanticTokensParams: ${err}')
		}
		return Response{
			id:     request.id
			result: 'null'
		}
	}
	uri := params.text_document.uri
	mode := app.semantic_tokens_mode_for_uri(uri)
	if mode == 'none' {
		return Response{ id: request.id, result: app.remember_semantic_tokens(uri, []) }
	}
	content := app.open_files[uri] or { os.read_file(uri_to_path(uri)) or { '' } }
	if content == '' {
		// An empty document has an empty token set, not a null result (P2-01).
		return Response{
			id:     request.id
			result: app.remember_semantic_tokens(uri, [])
		}
	}
	encoded := app.current_token_data(uri, content, mode) or {
		encode_semantic_tokens(semantic_source_tokens(content, mode, app.position_encoding, -1))
	}
	tokens := app.remember_semantic_tokens(uri, encoded)
	if uri in app.open_files && u64(content.len) <= index_max_file_bytes && uri in app.semantic_token_snapshots {
		app.last_token_source = SemanticTokenSource{
			uri:       uri
			content:   content
			mode:      mode
			encoding:  app.position_encoding
			result_id: tokens.result_id or { '' }
		}
	}
	return Response{
		id:     request.id
		result: tokens
	}
}

// handle_semantic_tokens_range handles textDocument/semanticTokens/range.
// It only encodes tokens within the requested range,
// which reduces payload size for large files.
fn (mut app App) handle_semantic_tokens_range(request Request) Response {
	params := json2.decode[SemanticTokensRangeParams](request.params) or {
		$if debug {
			log('Failed to decode SemanticTokensRangeParams: ${err}')
		}
		return Response{
			id:     request.id
			result: 'null'
		}
	}
	uri := params.text_document.uri
	mode := app.semantic_tokens_mode_for_uri(uri)
	if mode == 'none' {
		return Response{ id: request.id, result: SemanticTokens{ data: [] } }
	}
	content := app.open_files[uri] or { os.read_file(uri_to_path(uri)) or { '' } }
	if content == '' {
		return Response{
			id:     request.id
			result: SemanticTokens{
				data: []
			}
		}
	}
	if data := app.current_token_data(uri, content, mode) {
		return Response{
			id:     request.id
			result: SemanticTokens{ data: semantic_token_range(data, params.range) }
		}
	}
	raw_tokens := semantic_source_tokens(content, mode, app.position_encoding, params.range.end.line)
	start_line := params.range.start.line
	start_char := params.range.start.char
	end_line := params.range.end.line
	end_char := params.range.end.char
	// semanticTokens/range must return only tokens inside the requested range, so
	// bound by character on the boundary lines too — not just by line. A token at
	// (line, start) is kept when its start position is >= the range start and <
	// the range end in (line, char) order; this excludes tokens before the start
	// character on the first line and at/after the end character on the last line.
	range_tokens := raw_tokens.filter((it.line > start_line || (it.line == start_line && it.start >= start_char))
		&& (it.line < end_line || (it.line == end_line && it.start < end_char)))
	encoded := encode_semantic_tokens(range_tokens)
	return Response{
		id:     request.id
		result: SemanticTokens{
			data: encoded
		}
	}
}
