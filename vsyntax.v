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
// only where a type may begin (`&'a T`, `['a, 'b]`, `Box['a]`); elsewhere it is
// an ordinary string quote, including `'hello'`, `'a'.len` and `'\n'`. A `^` is
// XOR in expressions, so callers must only pass type positions for it.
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
		// A lifetime cannot contain whitespace; a string can. Only the
		// positions that introduce a type are lifetimes.
		if prev_nonspace != int(`&`) && prev_nonspace != int(`[`) && prev_nonspace != int(`,`) {
			return '', i
		}
		if j < text.len && text[j] !in [` `, `\t`, `,`, `]`, `)`] {
			return '', i
		}
	}
	return name, j
}

// previous_nonspace_byte returns the byte before `i` that is not a space or a
// tab, or zero at the start of the text. Scanners pass it to lifetime_at.
fn previous_nonspace_byte(text string, i int) int {
	mut j := i - 1
	for j >= 0 && (text[j] == ` ` || text[j] == `\t`) {
		j--
	}
	if j >= 0 {
		return int(text[j])
	}
	return 0
}

// leading_lifetime recognises a lifetime at the very start of a fragment.
// Callers have already established that the fragment is a type, so no further
// context is needed. `^` is only a lifetime here, never the XOR operator.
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

// lifetime_is_apostrophe reports whether the lifetime at `i` uses the newer
// `'a` spelling. Displays and rename use it to keep the marker verbatim.
fn lifetime_is_apostrophe(text string, i int) bool {
	return i >= 0 && i < text.len && text[i] == `'`
}
