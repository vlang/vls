module main

fn (mut b FactBuilder) handle_type_member(i int, tok LexToken, text string) {
	// detect `mut:` / `pub mut:` / `pub:` section labels
	if text == 'mut' {
		if next := b.next_non_comment(i) {
			if next.kind == .punct && b.token_text(next) == ':' {
				// only treat as section if at start of line context (prev is start or pub keyword)
				if b.is_section_label(i) {
					b.struct_mut_section = true
					return
				}
			}
		}
	}
	if text == 'pub' {
		// pub mut: or pub:
		return
	}

	// skip section labels like `pub:` `mut:` `__global:` forms are not here
	if b.is_section_label_name(i, text) {
		return
	}

	match b.type_kind {
		.enum_ {
			// enum member: identifier at start of member position (not after = in value? keep simple)
			if b.is_enum_member_name(i) {
				b.add_type_member(text, .enum_value, false, tok.line, tok.start)
			}
		}
		.struct_, .interface_ {
			// field declaration: `name type` or `name type = default` (identifier followed by type token)
			// skip method declarations inside interface (they look like `name(`)
			if next := b.next_non_comment(i) {
				ntxt := b.token_text(next)
				if next.kind == .punct && ntxt == '(' {
					// method in interface/struct - record as method member
					b.add_type_member(text, .method, false, tok.line, tok.start)
					// also register fn-like fact? no, method fact comes from fn sig path
					return
				}
				// field: identifier followed by a type-ish token or keyword type
				if b.is_struct_field_name(i) {
					b.add_type_member(text, .field, b.struct_mut_section, tok.line, tok.start)
				}
			}
		}
		.alias_, .sum_, .class_ {
			// no member extraction needed for now
		}
	}
}

fn (b &FactBuilder) is_section_label(i int) bool {
	// `mut:` at start-of-logical-line in struct body: prev non-comment is '{' or newline boundary (prev line < cur) or another field ended
	prev := b.prev_non_comment(i) or { return true }
	if prev.line != b.tokens[i].line {
		// start of line; check it's the section keyword
		return true
	}
	ptxt := b.token_text(prev)
	// `pub mut:`
	if prev.kind == .keyword && ptxt == 'pub' {
		return true
	}
	// A single-line body puts `mut:` right after `{`, or after a `;`/`}` (or a
	// closing attribute `]`) that ended the previous member, all on the same line.
	if prev.kind == .punct && ptxt in ['{', ';', '}', ']'] {
		return true
	}
	return false
}

fn (b &FactBuilder) is_section_label_name(i int, text string) bool {
	// `pub:` section label
	if text == 'pub' {
		if next := b.next_non_comment(i) {
			ntxt := b.token_text(next)
			if next.kind == .punct && ntxt == ':' {
				return true
			}
			if next.kind == .keyword && ntxt == 'mut' {
				return true
			}
		}
	}
	return false
}

fn (b &FactBuilder) is_enum_member_name(i int) bool {
	// An enum member is an identifier at "field position": start of line (logically),
	// not preceded by '=' on same member expr, not a type/name pair.
	prev := b.prev_non_comment(i) or { return true }
	if prev.line != b.tokens[i].line {
		return true
	}
	ptxt := b.token_text(prev)
	// after `{` or `,` or comment boundary => member
	if prev.kind == .punct && ptxt in ['{', ',', '}'] {
		return true
	}
	// Single-line enum body separates members with whitespace on the same line.
	// The previous member may itself be a reserved keyword reused as a value
	// (`enum State { a type for }`), so a keyword prev is a member boundary too.
	if prev.kind in [.identifier, .keyword] && prev.line == b.tokens[i].line {
		return true
	}
	return false
}

fn (b &FactBuilder) is_struct_field_name(i int) bool {
	prev := b.prev_non_comment(i) or { return true }
	if prev.line != b.tokens[i].line {
		// first token on its line in struct body => field name candidate
		// but could be a keyword like `mut` / `pub` / `if` etc - those are keywords kind, not identifier
		return true
	}
	ptxt := b.token_text(prev)
	if prev.kind == .punct && ptxt in ['{', ';', ':'] {
		return true
	}
	// A single-line body can hold several fields: `struct S { a int b int }`.
	// The second field's name follows the previous field's type on the same line.
	if prev.kind == .identifier && prev.line == b.tokens[i].line {
		return true
	}
	// after `pub mut` section keywords handled elsewhere
	if prev.kind == .keyword && ptxt in ['mut', 'pub'] {
		// could be `pub mut:` handled, or could be something else
		return false
	}
	return false
}

fn (mut b FactBuilder) add_type_member(name string, kind MemberKind, mutable bool, line int, col int) {
	if b.facts.types.len == 0 {
		return
	}
	// add to last type (the one being declared)
	mut idx := b.facts.types.len - 1
	// find the type matching current decl
	for k := b.facts.types.len - 1; k >= 0; k-- {
		if b.facts.types[k].name == b.type_name {
			idx = k
			break
		}
	}
	b.facts.types[idx].members << MemberFacts{
		name:    name
		kind:    kind
		mutable: mutable
		line:    line
		col:     col
	}
	b.facts.mark_decl(line, col)
}
