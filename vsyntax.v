// Shared lexical helpers for V type syntax.
//
// VLS has several independent scanners. Keeping the few rules that need to
// agree about lifetimes and strings in one place prevents a syntax update from
// fixing one feature while breaking another. The compiler is the source of
// truth: its parser consumes a lifetime annotation where a type is expected,
// and `'` otherwise opens a single-quoted string. This file mirrors that
// contextual rule instead of applying a global apostrophe replacement.
module main

// VlibDocMap is the per-directory symbol→documentation map shared between the
// background warm worker and the session. The alias keeps the channel's type
// readable and avoids an explicit map literal in the spawn expression.
type VlibDocMap = map[string]string

// lifetime_at reports a lifetime annotation starting at `i` and returns the
// index just after it. It recognises both the compiler's current `^a` form and
// the newer `'a` form, which VLS accepts so it stays usable across versions.
//
// `prev_nonspace` is the previous non-space source byte. A `'` is a lifetime
// only where a type may begin (`&'a T`, `?'a T`, `['a, 'b]`, `Box['a]`);
// elsewhere it is an ordinary string quote, including `'hello'`, `'a'.len`,
// `'\n'` and the multiword `'hello world'` in `['hello world']`. A `^` is XOR
// in expressions, so callers must only pass type positions for it.
fn lifetime_at(text string, i int, prev_nonspace int) (string, int) {
	if i < 0 || i >= text.len {
		return '', i
	}
	c := text[i]
	if c != `'` && c != `^` {
		return '', i
	}
	mut j := i + 1
	for j < text.len && is_ident_char(text[j]) {
		j++
	}
	if j == i + 1 {
		return '', i
	}
	name := text[i + 1..j]
	if c == `'` {
		// Only positions that introduce a type can hold a lifetime. `?` and
		// `!` precede a reference type too (`?'a T`).
		type_prefix := [`&`, `[`, `,`, `?`, `!`, `(`]
		if !type_prefix.any(prev_nonspace == int(it)) {
			return '', i
		}
		if j < text.len && text[j] !in [` `, `\t`, `,`, `]`, `)`] {
			return '', i
		}
		// `[` and `,` also open array literals, so a multi-character `'name`
		// there is a string (`['target value']`), never a lifetime. Generic
		// lifetime lists use single-letter names (`['a, 'b]`); `&'a T` and
		// its `?`/`!`/`(` siblings unambiguously introduce a type, so they
		// keep any length. This is the primary string guard: the closing-quote
		// lookahead below is only defence in depth.
		if (prev_nonspace == int(`[`) || prev_nonspace == int(`,`)) && name.len > 1 {
			return '', i
		}
		// A later apostrophe that closes a string makes this one a string
		// opener: `['hello world']` must not consume `hello` as a lifetime.
		// A `'` followed by an identifier starts another lifetime instead,
		// as in `['a, 'b]`. Stop at a newline or a comment so a quote in a
		// trailing comment cannot change the classification.
		if apostrophe_closes_string(text, j) {
			return '', i
		}
	}
	return name, j
}

// apostrophe_closes_string reports whether a closing quote follows `from`
// on the same line. Escaped quotes are skipped, and `//` or `/*` end the
// lookahead. A quote immediately followed by an identifier is the opener of
// the next lifetime, not a closing quote.
fn apostrophe_closes_string(text string, from int) bool {
	mut k := from
	for k < text.len {
		c := text[k]
		if c == `\n` || c == `\r` {
			return false
		}
		if c == `/` && k + 1 < text.len && (text[k + 1] == `/` || text[k + 1] == `*`) {
			return false
		}
		if c == `\\` && k + 1 < text.len {
			k += 2
			continue
		}
		if c == `'` {
			return k + 1 >= text.len || !is_ident_char(text[k + 1])
		}
		k++
	}
	return false
}

// previous_nonspace_byte returns the byte before `i` that is not whitespace,
// or zero at the start of the text. Scanners pass it to lifetime_at. Newlines
// count as whitespace too: a lifetime can follow the `[` of a generic
// declaration on an earlier line, and stopping at the newline would make the
// scanners read its apostrophe as a string opener.
@[direct_array_access]
fn previous_nonspace_byte(text string, i int) int {
	mut j := i - 1
	for j >= 0 && (text[j] == ` ` || text[j] == `\t` || text[j] == `\n` || text[j] == `\r`) {
		j--
	}
	if j >= 0 {
		return int(text[j])
	}
	return 0
}

// line_trailer_byte returns the last code byte of `line` for cross-line
// lifetime context: a trailing `//` comment is stripped, and a blank or
// comment-only line yields -1 so callers keep the previous trailer. Scanners
// that walk one line at a time use it to preserve the delimiter (`[`, `,`,
// …) a multiline generic list leaves at the end of the previous line, so a
// `'a` opening the next line is still recognised as a lifetime.
@[direct_array_access]
fn line_trailer_byte(line string) int {
	stripped := line.all_before('//').trim_space()
	if stripped == '' {
		return -1
	}
	return int(stripped[stripped.len - 1])
}

// leading_lifetime recognises a lifetime at the very start of a fragment.
// Callers have already established that the fragment is a type, so no further
// context is needed. `^` is only a lifetime here, never the XOR operator.
@[direct_array_access]
fn leading_lifetime(text string) (string, int) {
	if text.len == 0 || !(text[0] in [`'`, `^`]) {
		return '', 0
	}
	mut j := 1
	for j < text.len && is_ident_char(text[j]) {
		j++
	}
	if j == 1 {
		return '', 0
	}
	return text[1..j], j
}

// strip_lifetime_prefix removes leading lifetime annotations from a type
// string, leaving the underlying type. It is used when a type is compared by
// its base name; displays keep the annotation.
@[direct_array_access]
fn strip_lifetime_prefix(typ string) string {
	mut t := typ.trim_space()
	for {
		if t.len > 0 && t[0] in [`&`, `?`, `!`] {
			t = t[1..].trim_space()
			continue
		}
		_, end := leading_lifetime(t)
		if end == 0 {
			return t
		}
		t = t[end..].trim_space()
	}
}
