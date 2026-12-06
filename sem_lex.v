// Copyright (c) 2025 Alexander Medvednikov. All rights reserved.
// Use of this source code is governed by a GPL license that can be found in the LICENSE file.
module main

// Stage 1 of the semantic-token pipeline: the V lexer. It decides where a
// token starts and ends and which lexical kind it has, and never decides what
// an identifier means.

// semantic_comptime_variables names the `@`-prefixed compile-time variables the
// lexer folds into a single macro token with their sigil; any other `@name`
// stays an escaped identifier (`@` and the name lex apart).
const semantic_comptime_variables = ['VROOT', 'VMODROOT', 'VEXEROOT', 'FN', 'METHOD', 'MOD', 'STRUCT',
	'VEXE', 'FILE', 'DIR', 'LINE', 'COLUMN', 'VHASH', 'VCURRENTHASH', 'VMOD_FILE', 'VMODHASH',
	'FILE_LINE', 'LOCATION', 'BUILD_DATE', 'BUILD_TIME', 'BUILD_TIMESTAMP', 'OS', 'CCOMPILER',
	'BACKEND', 'PLATFORM']

// vfmt off
const digit_chars = [`0`, `1`, `2`, `3`, `4`, `5`, `6`, `7`, `8`, `9`]!

const num_literal_chars = [
	`0`, `1`, `2`, `3`, `4`, `5`, `6`, `7`, `8`, `9`,
	`.`, `_`, `x`, `X`, `o`, `O`,
	`a`, `b`, `c`, `d`, `e`, `f`,
	`A`, `B`, `C`, `D`, `E`, `F`
]!

const up_alpha_chars = [
	`A`, `B`, `C`, `D`, `E`, `F`, `G`, `H`, `I`, `J`, `K`, `L`, `M`,
	`N`, `O`, `P`, `Q`, `R`, `S`, `T`, `U`, `V`, `W`, `X`, `Y`, `Z`
]!

const identifier_start_chars = [
	`a`, `b`, `c`, `d`, `e`, `f`, `g`, `h`, `i`, `j`, `k`, `l`, `m`,
	`n`, `o`, `p`, `q`, `r`, `s`, `t`, `u`, `v`, `w`, `x`, `y`, `z`,
	`A`, `B`, `C`, `D`, `E`, `F`, `G`, `H`, `I`, `J`, `K`, `L`, `M`,
	`N`, `O`, `P`, `Q`, `R`, `S`, `T`, `U`, `V`, `W`, `X`, `Y`, `Z`,
	`_`
]!

const identifier_chars = [
	`a`, `b`, `c`, `d`, `e`, `f`, `g`, `h`, `i`, `j`, `k`, `l`, `m`,
	`n`, `o`, `p`, `q`, `r`, `s`, `t`, `u`, `v`, `w`, `x`, `y`, `z`,
	`A`, `B`, `C`, `D`, `E`, `F`, `G`, `H`, `I`, `J`, `K`, `L`, `M`,
	`N`, `O`, `P`, `Q`, `R`, `S`, `T`, `U`, `V`, `W`, `X`, `Y`, `Z`,
	`0`, `1`, `2`, `3`, `4`, `5`, `6`, `7`, `8`, `9`,
	`_`,
]!
// vfmt on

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
		if c in digit_chars {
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
		if c in [`$`, `@`] && col + 1 < n && line[col + 1] in identifier_start_chars {
			mut end := col + 1
			for end < n && line[end] in identifier_chars { end++ }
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
		if c in identifier_start_chars {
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
