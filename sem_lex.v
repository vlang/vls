// Copyright (c) 2025 Alexander Medvednikov. All rights reserved.
// Use of this source code is governed by a GPL license that can be found in the LICENSE file.
module main

// Stage 1 of the semantic-token pipeline: the V lexer. It decides where a
// token starts and ends and which lexical kind it has, and never decides what
// an identifier means — classification is stage 2 (sem_classify.v).

// LexKind is the lexical kind of a token: it answers "what text is this",
// never "what does this mean". `foo` is an identifier whether it turns out to
// be a variable, a type or a function.
enum LexKind {
	identifier
	keyword
	macro // `$name` / an `@`-comptime variable, sigil included in the span
	number
	string_text   // a run of literal text inside a string, quotes included
	interpolation // `${` or the matching `}`
	comment
	attribute // `@[` ... `]` delimiters and attribute names
	rune
	lifetime
	punct
}

// LexToken is one lexical token. Spans are per line, absolute, sorted and
// non-overlapping; `len` is a byte length. Every non-trivia byte of the source
// belongs to exactly one token, punctuation included, so a later stage can
// bracket-match the stream.
struct LexToken {
	line  int
	start int
	len   int
	kind  LexKind
}

// LexState carries only the lexical state that outlives a single token: a
// block comment or an `@[...]` attribute can span lines, and a `'` opening a
// continuation line consults the previous line's trailing byte. Semantic
// facts (bindings, scopes, aliases) never live here.
struct LexState {
mut:
	in_block_comment bool
	prev_trailer     int // last code byte of the previous line, for a lifetime opening a continuation line
	attribute_depth  int // >0 while inside an `@[...]` attribute; carried across lines
	// attribute_parens is >0 while the current attribute scan is inside the
	// `(...)` argument list of a function-call-style attribute (`@[attr(...)]`);
	// carried across lines for multi-line call-style attributes.
	attribute_parens int
}

// lex_v_source lexes the whole file: every line in order, carrying the
// lexical state (block comments, attributes) across lines and tracking the
// previous line's trailing byte for continuation-line lifetimes. It is pure:
// no index, no compiler, no file IO.
fn lex_v_source(content string) ([]LexToken, LexState) {
	lines := content.split_into_lines()
	mut state := LexState{}
	mut tokens := []LexToken{}
	for line_idx, line in lines {
		lex_v_line(line, line_idx, mut state, mut tokens)
		// A `'` opening a continuation line is a lifetime when the previous
		// line ends in `[` or `,`; track the trailer so the next line knows.
		trailer := line_trailer_byte(line)
		if trailer >= 0 {
			state.prev_trailer = trailer
		}
	}
	return tokens, state
}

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

// lex_v_line scans one source line and appends recognised tokens to `tokens`.
fn lex_v_line(line string, line_idx int, mut state LexState, mut tokens []LexToken) {
	n := line.len
	mut col := 0

	// If we enter this line already inside an `@[...]` attribute (a multi-line
	// attribute opened on an earlier line), keep scanning the attribute content
	// until its `]` closes it or the line ends.
	if state.attribute_depth > 0 {
		col, _ = lex_attribute_content(line, col, n, line_idx, mut state, mut tokens)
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
			tokens << LexToken{
				line:  line_idx
				start: start
				len:   col - start
				kind:  .comment
			}
		}
		if state.in_block_comment {
			return
		}
	}
	lex_v_code(line, col, n, line_idx, mut state, mut tokens)
}

// lex_v_code scans `line[from..to]` as V code and appends its tokens. It is
// used for whole lines and for the expressions inside string interpolations.
fn lex_v_code(line string, from int, to int, line_idx int, mut state LexState, mut tokens []LexToken) {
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
			tokens << LexToken{
				line:  line_idx
				start: start
				len:   col - start
				kind:  .comment
			}
			continue
		}

		// Line comment: // …
		if col + 1 < n && c == `/` && line[col + 1] == `/` {
			tokens << LexToken{
				line:  line_idx
				start: col
				len:   n - col
				kind:  .comment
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
			tokens << LexToken{
				line:  line_idx
				start: start
				len:   col - start
				kind:  .string_text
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
				tokens << LexToken{
					line:  line_idx
					start: col
					len:   life_end - col
					kind:  .lifetime
				}
				col = life_end
				continue
			}
		}
		if c == `"` || c == `'` {
			col = lex_v_string(line, col, n, line_idx, mut state, mut tokens)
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
			tokens << LexToken{
				line:  line_idx
				start: start
				len:   col - start
				kind:  .rune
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
			tokens << LexToken{
				line:  line_idx
				start: start
				len:   col - start
				kind:  .number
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
				tokens << LexToken{
					line:  line_idx
					start: col
					len:   end - col
					kind:  .macro
				}
				col = end
				continue
			}
		}

		// V attribute: `@[...]` (e.g. `@[params]`, `@[json: 'x']`,
		// `@[module.attr]`, `@[name(args)]`, and `;`/`,`-separated multiples).
		// The whole `@[...]` region is scanned as attribute content; the lexer
		// only marks where it starts and what each item is.
		if c == `@` && col + 1 < n && line[col + 1] == `[` {
			col = lex_attribute(line, col, n, line_idx, mut state, mut tokens)
			continue
		}

		// Identifier or keyword. The lexer marks the word as a keyword when it
		// is one — that is a lexical fact — but never decides what the
		// identifier means; that is stage 2's job.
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
			tokens << LexToken{
				line:  line_idx
				start: start
				len:   col - start
				kind:  if word in v_keywords { LexKind.keyword } else { LexKind.identifier }
			}
			continue
		}

		// Any other non-trivia byte is punctuation: emitted (never skipped) so
		// a later stage can bracket-match the stream, and never a semantic
		// token by itself.
		tokens << LexToken{
			line:  line_idx
			start: col
			len:   1
			kind:  .punct
		}
		col++
	}
}

// lex_attribute emits the `@[` opener of a V attribute as an `attribute`
// token and scans the rest of its content. `col` points at the `@` on entry and
// moves past the closing `]` (or to end-of-line if the attribute spans lines).
fn lex_attribute(line string, col int, n int, line_idx int, mut state LexState,
	mut tokens []LexToken) int {
	start := col
	state.attribute_depth = 1
	mut newcol := col + 2 // skip `@[`
	tokens << LexToken{
		line:  line_idx
		start: start
		len:   newcol - start
		kind:  .attribute
	}
	newcol, _ = lex_attribute_content(line, newcol, n, line_idx, mut state, mut tokens)
	return newcol
}

// lex_attribute_content continues scanning the inside of an `@[...]` attribute
// from `col`. Attribute names, delimiters and the `.` of qualified names are
// `attribute`; string and number argument values keep their natural lexical
// kind; every other byte is `punct`. It tracks `state.attribute_depth` for
// nested `[`/`]` and multi-line attributes. Returns the next column to scan
// and whether the attribute closed.
fn lex_attribute_content(line string, col int, n int, line_idx int, mut state LexState,
	mut tokens []LexToken) (int, bool) {
	mut i := col
	for i < n && state.attribute_depth > 0 {
		c := line[i]
		// Whitespace separates attribute items.
		if c == ` ` || c == `\t` {
			i++
			continue
		}
		// String argument values: '…', "…", r'…', c'…', r"…", c"…".
		if c == `"` || c == `'` {
			i = lex_v_string(line, i, n, line_idx, mut state, mut tokens)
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
			tokens << LexToken{
				line:  line_idx
				start: start
				len:   i - start
				kind:  .string_text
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
			tokens << LexToken{
				line:  line_idx
				start: start
				len:   i - start
				kind:  .number
			}
			continue
		}
		// Nested bracket changes the attribute depth.
		if c == `[` {
			state.attribute_depth++
			tokens << LexToken{
				line:  line_idx
				start: i
				len:   1
				kind:  .attribute
			}
			i++
			continue
		}
		if c == `]` {
			state.attribute_depth--
			tokens << LexToken{
				line:  line_idx
				start: i
				len:   1
				kind:  .attribute
			}
			i++
			continue
		}
		// Function-call-style attribute args open and close with parentheses.
		// The parens are punct (a later stage bracket-matches them); only the
		// depth bookkeeping happens here.
		if c == `(` {
			state.attribute_parens++
			tokens << LexToken{
				line:  line_idx
				start: i
				len:   1
				kind:  .punct
			}
			i++
			continue
		}
		if c == `)` {
			if state.attribute_parens > 0 {
				state.attribute_parens--
			}
			tokens << LexToken{
				line:  line_idx
				start: i
				len:   1
				kind:  .punct
			}
			i++
			continue
		}
		// Attribute name, possibly qualified (`module.attr`) or a bare config /
		// condition name (the value of `@[if foo]` or `@[c malloc]`). The span
		// covers the whole qualified name; whether it renders as `attribute`
		// or as a `property` named argument is decided in stage 2.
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
			tokens << LexToken{
				line:  line_idx
				start: start
				len:   i - start
				kind:  .attribute
			}
			continue
		}
		// Other bytes inside the attribute (`:` `;` `,` `=` `.` `@` …) are part
		// of the attribute structure: punct, never a semantic token on their own.
		tokens << LexToken{
			line:  line_idx
			start: i
			len:   1
			kind:  .punct
		}
		i++
	}
	// Leave the depth in `state` so a following line can continue a multi-line
	// attribute. When it reached zero the attribute is closed on this line.
	return i, state.attribute_depth == 0
}

// lex_v_string scans the string literal whose quote is at `line[start]` and
// returns the column after it. Only its literal parts are string tokens: a
// `${expr}` is lexed as the code it is, with `${` and the matching `}` marked
// as interpolation delimiters. An unbraced `$name` is text, since V
// interpolates only `${}`, so it stays in the string token.
fn lex_v_string(line string, start int, to int, line_idx int, mut state LexState, mut tokens []LexToken) int {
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
			tokens << LexToken{
				line:  line_idx
				start: col
				len:   2
				kind:  .interpolation
			}
			lex_v_code(line, col + 2, close, line_idx, mut state, mut tokens)
			tokens << LexToken{
				line:  line_idx
				start: close
				len:   1
				kind:  .interpolation
			}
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

fn append_string_token(mut tokens []LexToken, line_idx int, start int, end int) {
	if end > start {
		tokens << LexToken{
			line:  line_idx
			start: start
			len:   end - start
			kind:  .string_text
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
