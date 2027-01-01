// Copyright (c) 2025 Alexander Medvednikov. All rights reserved.
// Use of this source code is governed by a GPL license that can be found in the LICENSE file.
module main

// The V lexer: the first step of semantic tokenization. It splits each line
// into tokens, deciding where a token starts and ends and which lexical kind it
// has (identifier, keyword, number, string, …). It never decides what an
// identifier means — that is the classifier's job (sem_classify.v).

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
// belongs to exactly one token, punctuation included, so a later pass can
// bracket-match the stream.
struct LexToken {
	line  int
	start int
	len   int
	kind  LexKind
}

// LexState carries only the lexical state that outlives a single token: a
// block comment, an `@[...]` attribute or a string literal can span lines, and
// a `'` opening a continuation line consults the previous line's trailing
// byte. Semantic facts (bindings, scopes, aliases) never live here.
struct LexState {
mut:
	// in_block_comment mirrors block_comment_depth > 0 so callers that only
	// need a "currently inside a /* */ comment" answer keep working.
	in_block_comment bool
	// block_comment_depth is the nesting depth of /* */ block comments, carried
	// across lines (V allows nested block comments). A `/*` raises it and a
	// `*/` lowers it; text is comment text only while it is positive.
	block_comment_depth int
	prev_trailer        int // last code byte of the previous line, for a lifetime opening a continuation line
	attribute_depth     int // >0 while inside an `@[...]` attribute; carried across lines
	// attribute_parens is >0 while the current attribute scan is inside the
	// `(...)` argument list of a function-call-style attribute (`@[attr(...)]`);
	// carried across lines for multi-line call-style attributes.
	attribute_parens int
	// string_quote is the quote of a string literal that opened on an earlier
	// line and has not closed yet (0 outside a literal). `raw_string` marks a
	// `r'…'`/`r"…"` literal, which skips escapes. Both let a multi-line string's
	// continuation lines keep lexing as literal text instead of code.
	string_quote u8
	raw_string   bool
	// interpolations is the stack of `…${…` literal contexts suspended while an
	// interpolation body is lexed. Each frame holds the quote (and raw flag) of
	// the literal that resumes after the matching `}`, so a `${…}` in a
	// multi-line string reopens the literal on the line after its `}`. Empty
	// outside an interpolation body.
	interpolations []LexInterp
}

// LexInterp is one suspended string-literal context while a `…${…` interpolation
// body is being lexed. Its brace_depth counts nested `{` inside the body so the
// matching `}` can resume the literal, regardless of line boundaries.
struct LexInterp {
mut:
	quote       u8
	raw         bool
	brace_depth int
}

// lex_v_source lexes the whole file: every line in order, carrying the
// lexical state (block comments, attributes) across lines and tracking the
// previous line's trailing byte for continuation-line lifetimes. It is pure:
// no index, no compiler, no file IO.
fn lex_v_source(content string) ([]LexToken, LexState) {
	return lex_v_lines(content.split_into_lines())
}

// lex_v_lines is lex_v_source over already-split lines, so a caller that needs
// the lines anyway (the resolver and the tokenizer both do) does not split the
// text twice.
fn lex_v_lines(lines []string) ([]LexToken, LexState) {
	mut state := LexState{}
	mut tokens := []LexToken{cap: lines.len * 5}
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
// vfmt on

// is_identifier_start_byte reports whether `c` can start a V identifier.
fn is_identifier_start_byte(c u8) bool {
	return (c >= `a` && c <= `z`) || (c >= `A` && c <= `Z`) || c == `_`
}

// is_identifier_byte reports whether `c` can continue a V identifier.
fn is_identifier_byte(c u8) bool {
	return (c >= `a` && c <= `z`) || (c >= `A` && c <= `Z`) || (c >= `0` && c <= `9`)
		|| c == `_`
}

// is_digit_byte reports whether `c` is an ASCII decimal digit.
fn is_digit_byte(c u8) bool {
	return c >= `0` && c <= `9`
}

// is_up_alpha_byte reports whether `c` is an ASCII upper-case letter.
fn is_up_alpha_byte(c u8) bool {
	return c >= `A` && c <= `Z`
}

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
	// the matching */ closing marker or end-of-line. V allows nested block
	// comments, so a `/*` encountered here raises the depth and only a `*/`
	// that brings it back to zero exits the comment.
	if state.in_block_comment {
		start := 0
		for col < n {
			if col + 1 < n && line[col] == `/` && line[col + 1] == `*` {
				state.block_comment_depth++
				col += 2
				continue
			}
			if col + 1 < n && line[col] == `*` && line[col + 1] == `/` {
				state.block_comment_depth--
				col += 2
				if state.block_comment_depth == 0 {
					break
				}
				continue
			}
			col++
		}
		state.in_block_comment = state.block_comment_depth > 0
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
	// A string literal continuing from an earlier line takes over the whole line:
	// its continuation lines must lex as literal text, not as code.
	if state.string_quote != 0 {
		lex_string_region(line, 0, n, line_idx, mut state, mut tokens)
		return
	}
	// An interpolation body whose `${` was on an earlier line and whose `}` has
	// not been seen yet continues here as code until it balances, then reopens
	// the suspended literal for the rest of the line (and possibly the next).
	if state.interpolations.len > 0 {
		lex_interp_region(line, col, n, line_idx, mut state, mut tokens)
		return
	}
	lex_v_code(line, col, n, line_idx, mut state, mut tokens)
}

// lex_string_region scans `line[start..to]` as a string literal whose opening
// quote was on an earlier line (so the literal text here is not code). It emits
// the literal text, lexes any `${…}` it finds (recursing into its code body),
// and when a closing quote is reached it terminates the literal and either
// returns to code for the rest of the line or stays open for the next line.
// It keeps `state.string_quote` and `state.interpolations` set so the next line
// resumes in the same context.
fn lex_string_region(line string, start int, to int, line_idx int, mut state LexState, mut tokens []LexToken) {
	mut segment_start := start
	mut col := start
	for col < to {
		ch := line[col]
		if !state.raw_string && ch == `\\` {
			col += 2
			continue
		}
		if ch == state.string_quote {
			// The literal closes on this line. Include the closing quote in the
			// token (matching lex_v_string, whose closing quote is inside the
			// literal token), reset the literal context, and lex whatever
			// follows: back into an interpolation body if one is open, else
			// ordinary code.
			append_string_token(mut tokens, line_idx, segment_start, col + 1)
			state.string_quote = 0
			state.raw_string = false
			if col + 1 < to {
				if state.interpolations.len > 0 {
					lex_interp_region(line, col + 1, to, line_idx, mut state, mut tokens)
				} else {
					lex_v_code(line, col + 1, to, line_idx, mut state, mut tokens)
				}
			}
			return
		}
		if !state.raw_string && ch == `$` && col + 1 < to && line[col + 1] == `{` {
			close := interpolation_end(line, col + 1, to)
			append_string_token(mut tokens, line_idx, segment_start, col)
			tokens << LexToken{
				line:  line_idx
				start: col
				len:   2
				kind:  .interpolation
			}
			if close < 0 {
				// The `${` does not balance on this line: suspend the literal,
				// push its context, and lex the interpolation body on this and
				// later lines as code until a `}` balances it.
				state.interpolations << LexInterp{
					quote: state.string_quote
					raw:   state.raw_string
				}
				state.string_quote = 0
				state.raw_string = false
				if col + 2 < to {
					lex_interp_region(line, col + 2, to, line_idx, mut state, mut tokens)
				}
				return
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
	// The whole line is literal text and the string is still open.
	append_string_token(mut tokens, line_idx, segment_start, col)
}

// lex_interp_region scans `line[start..to]` as the code body of an interpolation
// whose opening `${` was on an earlier line (a non-empty interpolations stack).
// It lexes the body as code, tracking nested `{`/`}` (records and map/struct
// literals) and any strings the body opens, and when a `}` balances the body it
// terminates the interpolation and resumes the suspended string literal. A body
// that does not balance on this line is lexed as code to end-of-line and the
// stack is left for the next line, mirroring the index scanner's cross-line rule.
fn lex_interp_region(line string, start int, to int, line_idx int, mut state LexState, mut tokens []LexToken) {
	mut col := start
	if state.string_quote != 0 {
		// The interpolation body opened a string on an earlier line; finish it
		// here before lexing more of the body.
		lex_string_region(line, col, to, line_idx, mut state, mut tokens)
		return
	}
	// Find the column of the `}` that balances the outermost interpolation body
	// on this line, tracking braces and hopping over strings and comments the
	// body contains. `to + 1` means the balancing `}` is on a later line.
	close_col := interp_brace_end(line, col, to, mut state)
	if close_col > to {
		// The body's `}` is not on this line. If the body opened a string that
		// did not close on this line, `interp_brace_end` left `state.string_quote`
		// set; the rest of the line is then literal text, not code. Otherwise lex
		// the line as code; the next line resumes via the still-open stack.
		if state.string_quote != 0 {
			lex_string_region(line, col, to, line_idx, mut state, mut tokens)
		} else {
			lex_v_code(line, col, to, line_idx, mut state, mut tokens)
		}
		return
	}
	// The body closes on this line: lex its code, emit the `}` delimiter, then
	// resume the suspended literal for the rest of the line.
	lex_v_code(line, col, close_col, line_idx, mut state, mut tokens)
	tokens << LexToken{
		line:  line_idx
		start: close_col
		len:   1
		kind:  .interpolation
	}
	closed := state.interpolations.pop()
	state.string_quote = closed.quote
	state.raw_string = closed.raw
	if close_col + 1 < to {
		lex_string_region(line, close_col + 1, to, line_idx, mut state, mut tokens)
	}
}

// lifetime_at_bounded is lifetime_at for an interpolation body: `'name` at a
// type-argument position (`read['a](x)`) is a lifetime. The closing-quote
// lookahead that lifetime_at uses to tell `'a` from `'hello world'` must not
// search past `to` (the end of the body's code region), because the suspended
// literal's own quote can lie beyond it on the line.
fn lifetime_at_bounded(text string, i int, prev_nonspace int, to int) (string, int) {
	if i < 0 || i >= text.len || to > text.len {
		return '', i
	}
	if text[i] != `'` {
		return '', i
	}
	mut j := i + 1
	for j < to && is_ident_char(text[j]) {
		j++
	}
	if j == i + 1 {
		return '', i
	}
	name := text[i + 1..j]
	type_prefix := [`&`, `[`, `,`, `?`, `!`, `(`]
	if !type_prefix.any(prev_nonspace == int(it)) {
		return '', i
	}
	if j < to && text[j] !in [` `, `\t`, `,`, `]`, `)`] {
		return '', i
	}
	if (prev_nonspace == int(`[`) || prev_nonspace == int(`,`)) && name.len > 1 {
		return '', i
	}
	// A closing quote within the body's own region still marks this `'` as a
	// string opener (`${foo('a')}`). Only a quote beyond `to` — belonging to
	// the suspended literal — is ignored, so a generic lifetime like
	// `read['a](x)` in a body before a trailing literal quote is recognised.
	if apostrophe_closes_string(text[j..to], 0) {
		return '', i
	}
	return name, j
}

// interp_quote_opens_string reports whether the `'` at `col` inside an
// interpolation body starts a string literal (as opposed to a generic-lifetime
// annotation like `'a`). It hypothesises that `col` opens a string, scans for
// its closing `'`, and then, treating everything inside the quoted run as
// opaque content, checks whether the body's closing `}` still occurs before the
// end of the line. If a closing `}` follows the quoted run, the `'` was a string
// opener (`f('x}')`, `f('x }')`). If no closing quote is found, or the body does
// not close after it (e.g. `read['a](x)} b'` where a quote in the resumed outer
// literal lies beyond the body's `}`), the `'` is a lifetime and must not be
// treated as string content. `cur` is the brace depth at `col`.
//
// The verdict must also hold when the body's real closing `}` is on a later
// line: `f('x}') +\nmore}` opens a string even though no `}` follows the run on
// the current line. In that case we fall back to scanning the run [col..k]
// under the lifetime interpretation and reject it only when a real body-closing
// `}` occurs before `k` (the `read['a](x)} b'` shape). A `}` immediately
// followed by `'` is string content, not a close.
fn interp_quote_opens_string(line string, col int, to int, cur int) bool {
	// (1) Locate the closing quote of the hypothesised string.
	mut k := col + 1
	for k < to {
		c := line[k]
		if c == `\\` && k + 1 < to {
			k += 2
			continue
		}
		if c == `'` {
			break
		}
		k++
	}
	// No closing quote before the end of the line: it is a lifetime.
	if k >= to {
		return false
	}
	// (1b) A `'` at `k` followed by an identifier is the opener of another string
	// or lifetime (`read['a](x, 'foo')`), not the closer of the run at `col`, so
	// `'a` is a genuine lifetime.
	if k + 1 < to && is_ident_char(line[k + 1]) {
		return false
	}
	// (2) After the quoted run, does the rest of the body close on this line?
	mut depth := cur
	mut c2 := k + 1
	for c2 < to {
		ch := line[c2]
		if ch == `\\` && c2 + 1 < to {
			c2 += 2
			continue
		}
		if ch == `'` || ch == `"` || ch == 96 {
			q := ch
			c2++
			for c2 < to && line[c2] != q {
				if line[c2] == `\\` {
					c2++
				}
				c2++
			}
			c2++
			continue
		}
		if ch == `{` {
			depth++
		} else if ch == `}` {
			if depth == 0 {
				return true
			}
			depth--
		}
		c2++
	}
	// (3) The body did not close on this line after the quoted run. The run can
	// still be a lifetime whose closing quote belongs to the suspended outer
	// literal (`read['a](x)} b'`), in which case the body's real `}` lies inside
	// the run as code. Scan the run [col..k] under the lifetime interpretation;
	// if a real body-closing `}` occurs before `k`, this `'` is a lifetime,
	// otherwise it opened a string that the body continues past.
	mut i := col + 1
	for i < k && is_ident_char(line[i]) {
		i++
	}
	depth = cur
	for i < k {
		c := line[i]
		if c == `\\` && i + 1 < k {
			i += 2
			continue
		}
		if c == `'` || c == `"` || c == 96 {
			q := c
			i++
			for i < k && line[i] != q {
				if line[i] == `\\` {
					i++
				}
				i++
			}
			i++
			continue
		}
		if c == `{` {
			depth++
		} else if c == `}` && !(i + 1 < to && line[i + 1] == `'`) {
			if depth == 0 {
				return false
			}
			depth--
		}
		i++
	}
	return true
}

// interp_brace_end returns the column of the `}` that balances the outermost
// interpolation body on this line, or the sentinel `to + 1` when that `}` is on
// a later line. Braces nested in the body are counted (starting from the depth
// already accumulated on previous lines), and strings and comments inside the
// body are skipped so a `}` within them is not mistaken for the closing brace.
// A string inside the body that does not close on this line sets
// `state.string_quote` (and `raw_string`) so the next line resumes it in string
// context before continuing the body.
fn interp_brace_end(line string, start int, to int, mut state LexState) int {
	mut col := start
	depth := state.interpolations[state.interpolations.len - 1].brace_depth
	mut cur := depth
	for col < to {
		c := line[col]
		if c == `\\` {
			col += 2
			continue
		}
		// A `'` inside the body is a lifetime annotation at a type argument
		// (`read['a](x)`), not a string opener; skip its name like the code
		// scanner does, so a generic-lifetime list is not mistaken for string
		// content and does not swallow the body's closing `}`.
		if c == `'` {
			mut prev := previous_nonspace_byte(line, col)
			if prev == 0 {
				prev = state.prev_trailer
			}
			type_prefix := [`&`, `[`, `,`, `?`, `!`, `(`]
			if type_prefix.any(prev == int(it)) {
				mut j := col + 1
				for j < to && is_ident_char(line[j]) {
					j++
				}
				// Only treat this `'` as a lifetime when it is not a string
				// opener. If a closing quote follows within the line (e.g.
				// `f('x}')` or `f('x }')` inside a body), the `'` starts a
				// string literal; skip that below so a `}` inside the string
				// is not mistaken for the body's close. This mirrors the
				// closing-quote lookahead in lifetime_at_bounded. A true
				// generic lifetime like `read['a](x)` (no closing quote
				// between the name and the body's `]`/`)`) is still skipped.
				if j > col + 1 && !interp_quote_opens_string(line, col, to, cur) {
					col = j
					continue
				}
			}
		}
		// A string literal the body opened: skip it to its closing quote.
		if c == `'` || c == `"` || c == 96 {
			quote := c
			col++
			for col < to && line[col] != quote {
				if line[col] == `\\` {
					col++
				}
				col++
			}
			if col >= to {
				// Unterminated on this line: carry the open string to the next.
				state.string_quote = quote
				state.raw_string = false
				state.interpolations[state.interpolations.len - 1].brace_depth = cur
				return to + 1
			}
			col++
			continue
		}
		if (c == `r` || c == `c`) && col + 1 < to
			&& (line[col + 1] == `'` || line[col + 1] == `"`) {
			quote := line[col + 1]
			col += 2
			for col < to && line[col] != quote {
				if line[col] == `\\` {
					col++
				}
				col++
			}
			if col >= to {
				state.string_quote = quote
				state.raw_string = c == `r`
				state.interpolations[state.interpolations.len - 1].brace_depth = cur
				return to + 1
			}
			col++
			continue
		}
		if c == `{` {
			cur++
			col++
			continue
		}
		if c == `}` {
			if cur == 0 {
				return col
			}
			cur--
			col++
			continue
		}
		if col + 1 < to && c == `/` && line[col + 1] == `/` {
			// Line comment runs to end of line.
			state.interpolations[state.interpolations.len - 1].brace_depth = cur
			return to + 1
		}
		col++
	}
	state.interpolations[state.interpolations.len - 1].brace_depth = cur
	return to + 1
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

		// Block comment: /* … */ — V allows nesting, so count `/*` and `*/`
		// and only treat the region as closed when the depth returns to zero,
		// carrying any still-open depth across lines.
		if col + 1 < n && c == `/` && line[col + 1] == `*` {
			start := col
			state.block_comment_depth = 1
			col += 2
			for col < n {
				if col + 1 < n && line[col] == `/` && line[col + 1] == `*` {
					state.block_comment_depth++
					col += 2
					continue
				}
				if col + 1 < n && line[col] == `*` && line[col + 1] == `/` {
					state.block_comment_depth--
					col += 2
					if state.block_comment_depth == 0 {
						break
					}
					continue
				}
				col++
			}
			state.in_block_comment = state.block_comment_depth > 0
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
			is_raw := c == `r`
			col++ // skip prefix
			quote := line[col]
			col++ // skip opening quote
			mut closed := false
			for col < n {
				if !is_raw && line[col] == `\\` {
					col += 2
					continue
				}
				if line[col] == quote {
					col++
					closed = true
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
			// A raw string literal may legitimately span lines. Remember the
			// open literal so the next line continues it as string text.
			if !closed {
				state.string_quote = quote
				state.raw_string = is_raw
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
			mut life_end := -1
			if state.interpolations.len > 0 {
				// Inside an interpolation body a `'name` at a type-argument
				// position is a generic lifetime (`read['a](x)`). lifetime_at's
				// closing-quote lookahead cannot see it correctly here — the
				// surrounding literal's own quote can lie ahead — so use the
				// bounded form that does not backtrack past the body.
				_, life_end = lifetime_at_bounded(line, col, prev_nonspace, n)
			} else {
				_, life_end = lifetime_at(line, col, prev_nonspace)
			}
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

		// Number literal (integer, float, or `0x`/`0o`/`0b` base literal).
		if is_digit_byte(c) {
			start := col
			col = lex_number_end(line, col, n)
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
		if c in [`$`, `@`] && col + 1 < n && is_identifier_start_byte(line[col + 1]) {
			mut end := col + 1
			for end < n && is_identifier_byte(line[end]) { end++ }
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
		// identifier means; that is the classifier's job.
		if is_identifier_start_byte(c) {
			start := col
			for col < n {
				ch := line[col]
				if is_identifier_byte(ch) {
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

// lex_number_end returns the byte index one past a V number literal that begins
// at `start` in `line` (length `n`). It recognises decimal integers and floats,
// `0x`/`0o`/`0b` base literals and float exponents, and it will not swallow the
// dot of a range operator: a `.` directly followed by another `.` ends the
// number, so `0..limit` lexes as `0`, `..`, `limit`. Base letters are only
// consumed under their own `0x`/`0o`/`0b` prefix, so an identifier bound such as
// `0..count` or `5..freq` is not truncated by greedy hex/octal digit greed.
fn lex_number_end(line string, start int, n int) int {
	mut i := start
	// Base literals: 0x / 0o / 0b.
	if i + 2 <= n && line[i] == `0` && line[i + 1] in [`x`, `X`, `o`, `O`, `b`, `B`] {
		base := line[i + 1]
		i += 2
		for i < n {
			c := line[i]
			if is_base_digit(base, c) || c == `_` {
				i++
			} else if c == `.` && !(i + 1 < n && line[i + 1] == `.`) {
				// A hex-float point (`0x1.8`); a range dot does not continue it.
				i++
			} else if c in [`p`, `P`] && is_float_exp_tail(line, i, n) {
				i = lex_exp_digits(line, i + 1, n)
			} else {
				break
			}
		}
		return i
	}
	// Decimal integer / float / exponent.
	mut saw_dot := false
	for i < n {
		c := line[i]
		if c.is_digit() || c == `_` {
			i++
		} else if c == `.` && !saw_dot && !(i + 1 < n && line[i + 1] == `.`) {
			// A float point only when not the first dot of a `..` range operator.
			saw_dot = true
			i++
		} else if c in [`e`, `E`] && is_float_exp_tail(line, i, n) {
			i = lex_exp_digits(line, i + 1, n)
		} else {
			break
		}
	}
	return i
}

// is_base_digit reports whether `c` is a valid digit for a literal with the given
// base sigil (`x`/`X` hex, `o`/`O` octal, otherwise binary).
fn is_base_digit(base u8, c u8) bool {
	return match base {
		`x`, `X` { is_hex_digit(c) }
		`o`, `O` { c >= `0` && c <= `7` }
		else { c == `0` || c == `1` }
	}
}

// is_hex_digit reports whether `c` is `0`-`9`, `a`-`f` or `A`-`F`.
fn is_hex_digit(c u8) bool {
	return (c >= `0` && c <= `9`) || (c >= `a` && c <= `f`) || (c >= `A` && c <= `F`)
}

// is_float_exp_tail reports whether the float exponent marker at `at` is really
// an exponent: it must be followed by digits (optionally signed), so an `e` that
// begins an identifier (`values[0..end]`) does not start an exponent.
fn is_float_exp_tail(line string, at int, n int) bool {
	mut i := at + 1
	if i < n && line[i] in [`+`, `-`] {
		i++
	}
	return i < n && line[i].is_digit()
}

// lex_exp_digits advances past the digits (and an optional leading sign) of a
// float exponent that begins immediately after the `e`/`E`/`p`/`P` marker.
fn lex_exp_digits(line string, i int, n int) int {
	mut j := i
	if j < n && line[j] in [`+`, `-`] {
		j++
	}
	for j < n && (line[j].is_digit() || line[j] == `_`) {
		j++
	}
	return j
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
		if is_digit_byte(c) {
			start := i
			i = lex_number_end(line, i, n)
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
		// or as a `parameter` named argument is the classifier's decision.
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
	mut closed := false
	for col < to {
		ch := line[col]
		if ch == `\\` {
			col += 2
			continue
		}
		if ch == quote {
			col++
			closed = true
			break
		}
		if ch == `$` && col + 1 < to && line[col + 1] == `{` {
			close := interpolation_end(line, col + 1, to)
			append_string_token(mut tokens, line_idx, segment_start, col)
			tokens << LexToken{
				line:  line_idx
				start: col
				len:   2
				kind:  .interpolation
			}
			if close < 0 {
				// The `${…` body does not balance on this line: suspend the
				// literal, push its context, and lex the interpolation body on
				// this and later lines as code (mirroring lex_string_region).
				state.interpolations << LexInterp{
					quote: quote
					raw:   false
				}
				if col + 2 < to {
					lex_interp_region(line, col + 2, to, line_idx, mut state, mut tokens)
				}
				// Consume the rest of this line: the whole remainder belongs to
				// the interpolation body, so the caller must not re-lex it.
				return to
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
	// The quote did not close on this line: remember the open literal so the
	// next line's scan continues it as string text instead of code.
	if !closed {
		state.string_quote = quote
	}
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
		if c == `'` || c == `"` || c == 96 {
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
