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
				b.add_type_member(text, .enum_value, false, tok.line, tok.start, false)
			}
		}
		.struct_, .interface_ {
			// field declaration: `name type` or `name type = default` (identifier followed by type token)
			// skip method declarations inside interface (they look like `name(`)
			if next := b.next_non_comment(i) {
				ntxt := b.token_text(next)
				if next.kind == .punct && ntxt == '(' {
					// method in interface/struct - record as method member
					b.add_type_member(text, .method, false, tok.line, tok.start, false)
					// also register fn-like fact? no, method fact comes from fn sig path
					return
				}
				// field: identifier followed by a type-ish token or keyword type
				if b.is_struct_field_name(i) {
					// A capitalized field name with no following type token is an
					// embedded type reference (`struct Child { Base }`): it is a
					// type, not a value field. Detect it here so the classifier
					// can emit `type` instead of `field`.
					embedded := b.is_embedded_type_member(i, text)
					if b.in_anon_type && b.brace_depth == b.anon_type_decl_brace + 1 {
						// An anonymous inline struct/union body: record the
						// member declaration (field token) without attaching it
						// to the enclosing named type.
						b.add_anon_member(text, .field, b.struct_mut_section, tok.line, tok.start, embedded)
					} else {
						b.add_type_member(text, .field, b.struct_mut_section, tok.line, tok.start,
							embedded)
					}
				} else if b.is_qualified_embedded_type_member(i, text) {
					// A qualified embedded type reference (`struct W { mod.Base }`):
					// `mod` was registered as the field-name slot, so this capitalized
					// tail (`Base`) is the embedded type name. Record it as an embedded
					// member at its own position without moving the field-name slot.
					b.add_embedded_member(text, tok.line, tok.start)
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
	if prev.kind == .punct && ptxt in ['{', ';', ':', '}'] {
		return true
	}
	// After a closing `]` on the same line the previous member's type has just
	// closed. Whether this identifier is a new field name depends on what the
	// bracket enclosed (see square_close_precedes_field).
	if prev.kind == .punct && ptxt == ']' {
		return b.square_close_precedes_field(b.prev_non_comment_idx(i))
	}
	// A field TYPE may open with a sigil (`&Node`, `[]int`) or a generic/pointer
	// paren; the identifier that follows one is part of that type, never a name.
	if prev.kind == .punct && ptxt in ['&', '[', '(', '*', '?', '!'] {
		return false
	}
	// A single-line body can hold several fields: `struct S { a int b int }`.
	// The second field's name follows the previous field's type on the same
	// line. The previous identifier is itself a field name exactly when it sits
	// at the position of the last identifier we registered as a field name; a
	// field name is followed on the same line by its TYPE, not another name. So:
	//   - prev is a just-registered field name  -> current is that field's TYPE
	//     (skip it, do NOT mark a member).
	//   - prev is a completed type (e.g. `b` after `int`, `SomeType` after `a`)
	//     -> current IS a new field name.
	if prev.kind == .identifier && prev.line == b.tokens[i].line {
		return !(prev.line == b.field_name_line && prev.start == b.field_name_col)
	}
	// after `pub mut` section keywords handled elsewhere
	if prev.kind == .keyword && ptxt in ['mut', 'pub'] {
		// could be `pub mut:` handled, or could be something else
		return false
	}
	return false
}

// is_embedded_type_member reports whether the field-name-position identifier at
// `i` is an embedded type reference rather than a (typed or typed-with-default)
// value field. A member name is an embedded type when it is a bare capitalized
// identifier with NO following type token — the next non-comment token ends the
// member immediately (`}`/`;`/`,`/`]`), starts the next section (`mut`/`pub`),
// or the tokens run out. In V an embedded name is both a promotable field and a
// type reference; for semantic-token purposes the type-position name is a type.
// A capitalized name followed by a type (`struct S { Base int }`) is an ordinary
// value field named `Base`, so it is not embedded.
fn (b &FactBuilder) is_embedded_type_member(i int, text string) bool {
	if text == '' || text[0] !in up_alpha_chars {
		return false
	}
	if next := b.next_non_comment(i) {
		match next.kind {
			.punct {
				return b.token_text(next) in ['}', ';', ',', ']']
			}
			.keyword {
				return b.token_text(next) in ['mut', 'pub']
			}
			else {
				return false
			}
		}
	}
	// No token follows the name: no type after it.
	return true
}

// is_qualified_embedded_type_member reports whether the capitalized identifier
// at `i` is the type-name tail of a QUALIFIED embedded type reference at a field
// position (`struct W { mod.Base }`). The token before the `.` is the identifier
// that was just registered as this member's field-name slot (`mod`), meaning the
// whole `mod.Base` is the member with no separate value name — an embedded type.
// It still must have no following type token (the member ends immediately).
fn (b &FactBuilder) is_qualified_embedded_type_member(i int, text string) bool {
	if text == '' || text[0] !in up_alpha_chars {
		return false
	}
	dot_idx := b.prev_non_comment_idx(i)
	if dot_idx < 0 || b.tokens[dot_idx].kind != .punct || b.token_text(b.tokens[dot_idx]) != '.' {
		return false
	}
	mod_idx := b.prev_non_comment_idx(dot_idx)
	if mod_idx < 0 || b.tokens[mod_idx].kind != .identifier {
		return false
	}
	mtok := b.tokens[mod_idx]
	// The member's field-name slot must still point at this `mod.Base` head.
	if mtok.line != b.field_name_line || mtok.start != b.field_name_col {
		return false
	}
	if next := b.next_non_comment(i) {
		match next.kind {
			.punct {
				return b.token_text(next) in ['}', ';', ',', ']']
			}
			.keyword {
				return b.token_text(next) in ['mut', 'pub']
			}
			else {
				return false
			}
		}
	}
	return true
}

// closes a type bracket after which the next identifier is a NEW field name,
// rather than a further type token of the current field. It scans back to the
// matching `[` on the same line and decides:
//   - The bracket is empty (`[]`) or holds only literals (`[N]`), i.e. it is an
//     array-type bracket whose element type still follows -> false.
//   - The bracket is a `map[K]` key list (the token before `[` is `map`) -> the
//     value type `V` of `map[K]V` still follows -> false.
//   - Otherwise the bracket closes a generic (`Box[T]`), a completed type ->
//     true (the next identifier is a field name).
fn (b &FactBuilder) square_close_precedes_field(close_idx int) bool {
	if close_idx < 0 {
		return false
	}
	mut depth := 0
	mut open_idx := -1
	mut inside_ident := false
	for j := close_idx; j >= 0; j-- {
		t := b.tokens[j]
		if t.line != b.tokens[close_idx].line {
			break
		}
		if t.kind == .punct && b.token_text(t) == ']' {
			depth++
		} else if t.kind == .punct && b.token_text(t) == '[' {
			depth--
			if depth == 0 {
				open_idx = j
				break
			}
		} else if depth > 0 && t.kind == .identifier {
			// A non-bracket identifier between `[` and `]`: a generic/type argument.
			inside_ident = true
		}
	}
	if open_idx <= 0 || !inside_ident {
		// Empty (`[]`) or literal-only (`[N]`) array bracket: element type follows.
		return false
	}
	mut pre := open_idx - 1
	for pre >= 0 && b.tokens[pre].kind == .comment {
		pre--
	}
	if pre < 0 {
		return true
	}
	// `map[K]V`: the map value type follows the key bracket.
	if b.tokens[pre].kind == .identifier && b.token_text(b.tokens[pre]) == 'map' {
		return false
	}
	return true
}

fn (mut b FactBuilder) add_type_member(name string, kind MemberKind, mutable bool, line int, col int,
	embedded bool) {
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
		name:     name
		kind:     kind
		mutable:  mutable
		embedded: embedded
		line:     line
		col:      col
	}
	// Record the position of a just-registered FIELD NAME so `is_struct_field_name`
	// can tell the name from its same-line TYPE (the next identifier). Only a
	// `.field` member occupies the "name" slot: enum values and interface methods
	// have no following type token on the line, so they never participate in the
	// name/type disambiguation.
	if kind == .field {
		b.field_name_line = line
		b.field_name_col = col
	}
	b.facts.mark_decl(line, col)
}

// add_anon_member records a member declaration inside an anonymous inline
// struct/union body. It marks the declaration position (so the classifier turns
// it into a `field`) and updates the same-line name/type disambiguation position
// exactly like add_type_member — but it does NOT append to any named type's
// member list, so an inner field is never swallowed as a field of the enclosing
// named struct.
fn (mut b FactBuilder) add_anon_member(name string, _kind MemberKind, mutable bool, line int, col int,
	embedded bool) {
	b.facts.anon_members << MemberFacts{
		name:     name
		mutable:  mutable
		embedded: embedded
		line:     line
		col:      col
	}
	// Also keep the member on the active anon body so finalize_anon_type can
	// register it under the body's synthetic name (in addition to the flat
	// anon_members list the classifier still reads for declaration positions).
	b.anon_body_members << MemberFacts{
		name:     name
		mutable:  mutable
		embedded: embedded
		line:     line
		col:      col
	}
	// An anonymous body's members are always field declarations (an anon
	// struct/union has methods neither here nor enum values), so every one is a
	// name/type disambiguation anchor.
	b.field_name_line = line
	b.field_name_col = col
	b.facts.mark_decl(line, col)
}

// finalize_anon_type closes the current anonymous inline struct/union body. It
// promotes the body's collected members to a synthetic TypeFacts registered
// under the body's `@anon:...` name, and marks the owning FIELD (`x` in Outer)
// as having that synthetic declared type. This is what lets the resolver index
// the nameless body's members (as `ModuleTable.members[<synth>]`) and type a
// chain like `o.x` back to `<synth>`, so `o.x.a` resolves `a` as a field.
// The flat `anon_members` list stays populated, so classification is unchanged.
fn (mut b FactBuilder) finalize_anon_type(_line int, _col int) {
	if b.anon_synth == '' || b.anon_owner_type_name == '' || b.anon_owner_field == '' {
		return
	}
	// Register the synthetic type holding exactly this body's members. Unions
	// scan as `.struct_`, so both struct and union anon bodies land here.
	b.facts.types << TypeFacts{
		name:    b.anon_synth
		kind:    .struct_
		members: b.anon_body_members
	}
	// Point the owning field (`x`) at the synthetic type so postfix/chain typing
	// of `o.x` yields `<synth>` and `resolve_member(<synth>, <member>)` answers.
	mut idx := -1
	for k := b.facts.types.len - 1; k >= 0; k-- {
		if b.facts.types[k].name == b.anon_owner_type_name {
			idx = k
			break
		}
	}
	if idx < 0 {
		return
	}
	for j in 0 .. b.facts.types[idx].members.len {
		if b.facts.types[idx].members[j].name == b.anon_owner_field {
			b.facts.types[idx].members[j].typ = b.anon_synth
		}
	}
	b.anon_synth = ''
	b.anon_body_members = []MemberFacts{}
}

// add_embedded_member records a QUALIFIED embedded type reference
// (`struct W { mod.Base }`) as an embedded member on the type being declared,
// marking its declaration position. Unlike add_type_member it deliberately does
// NOT move the field-name disambiguation slot, which for a qualified embedded
// name still points at the head (`mod`), so a field that follows on the same
// line (`struct { mod.Base other int }`) still resolves as a field name.
fn (mut b FactBuilder) add_embedded_member(name string, line int, col int) {
	if b.facts.types.len == 0 {
		return
	}
	mut idx := b.facts.types.len - 1
	for k := b.facts.types.len - 1; k >= 0; k-- {
		if b.facts.types[k].name == b.type_name {
			idx = k
			break
		}
	}
	b.facts.types[idx].members << MemberFacts{
		name:     name
		kind:     .field
		embedded: true
		line:     line
		col:      col
	}
	b.facts.mark_decl(line, col)
}
