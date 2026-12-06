// Copyright (c) 2025 Alexander Medvednikov. All rights reserved.
// Use of this source code is governed by a GPL license that can be found in the LICENSE file.
module main

// Stage 2b: the local classifier. Turns a span into a token type and modifier
// bits from this file alone, with no index and no resolution.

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

fn classify_v_identifier_at(line string, start int, end int, word string, import_aliases map[string]bool) int {
	prefix := line[..start].trim_space()
	if prefix == 'module' || prefix == 'import' || prefix.starts_with('import ') {
		return sem_tok_namespace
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

// classify_v_identifier returns the semantic token type index for an identifier,
// or -1 when no special highlighting is needed.
fn classify_v_identifier(word string) int {
	if word in v_keywords {
		return sem_tok_keyword
	}
	if word in v_builtins {
		return sem_tok_function
	}
	if word in v_builtin_types {
		return sem_tok_type
	}
	// V naming convention: types start with an uppercase letter.
	if word != '' && word[0] in up_alpha_chars {
		return sem_tok_type
	}
	return -1
}
