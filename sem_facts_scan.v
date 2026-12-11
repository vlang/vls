module main

fn (mut b FactBuilder) run() {
	mut i := 0
	for i < b.tokens.len {
		tok := b.tokens[i]
		txt := b.token_text(tok)
		match tok.kind {
			.keyword {
				b.on_keyword(i, tok, txt)
			}
			.identifier {
				b.on_identifier(i, tok, txt)
			}
			.punct {
				b.on_punct(i, tok, txt)
			}
			else {}
		}
		i++
	}
	for b.scope_stack.len > 1 {
		b.pop_scope(if b.lines.len == 0 { 0 } else { b.lines.len - 1 })
	}
}

fn (mut b FactBuilder) finalize() {
	if b.facts.line_scope.len == 0 {
		return
	}
	for line in 0 .. b.facts.line_scope.len {
		mut best := 0
		mut best_span := 1_000_000
		for si, scope in b.facts.scopes {
			if line >= scope.start_line && line <= scope.end_line {
				span := scope.end_line - scope.start_line
				if span < best_span || (span == best_span && si >= best) {
					best = si
					best_span = span
				}
			}
		}
		b.facts.line_scope[line] = best
	}
}

fn (mut b FactBuilder) on_keyword(i int, tok LexToken, text string) {
	match text {
		'module' {
			if b.is_top_level() {
				if next := b.next_non_comment(i) {
					if next.kind == .identifier {
						b.facts.module_name = b.token_text(next)
					}
				}
			}
		}
		'import' {
			if b.brace_depth == 0 && b.paren_depth == 0 && b.bracket_depth == 0 && !b.in_import_group {
				b.handle_import(i)
			}
		}
		'struct', 'union' {
			if b.is_top_level() {
				b.start_type_decl(i, .struct_)
			}
		}
		'enum' {
			if b.is_top_level() {
				b.start_type_decl(i, .enum_)
			}
		}
		'interface' {
			if b.is_top_level() {
				b.start_type_decl(i, .interface_)
			}
		}
		'type' {
			if b.is_top_level() {
				b.start_type_decl(i, .alias_)
			}
		}
		'fn' {
			if b.should_start_fn_sig(i) {
				b.start_fn_sig(tok)
			}
		}
		'const' {
			if b.brace_depth == 0 && b.paren_depth == 0 {
				b.handle_const(i)
			}
		}
		'__global' {
			b.handle_global(i)
		}
		'mut' {
			b.handle_mut_keyword(i)
		}
		'pub' {
			b.handle_pub_keyword(i)
		}
		else {}
	}
}

fn (mut b FactBuilder) start_type_decl(i int, kind TypeKind) {
	mut j := i + 1
	for j < b.tokens.len {
		t := b.tokens[j]
		if t.kind == .comment || t.kind == .attribute {
			j++
			continue
		}
		txt := b.token_text(t)
		if t.kind == .keyword && txt == 'pub' {
			j++
			continue
		}
		if t.kind == .identifier {
			name := txt
			b.in_type_decl = true
			b.type_decl_brace = b.brace_depth
			b.type_name = name
			b.type_kind = kind
			b.struct_mut_section = false
			b.facts.mark_decl(t.line, t.start)
			b.facts.types << TypeFacts{
				name: name
				kind: kind
				line: t.line
			}
			return
		}
		return
	}
}

fn (mut b FactBuilder) handle_mut_keyword(i int) {
	// mut: / pub mut: inside struct body toggles mutable section.
	if b.in_type_decl && b.brace_depth == b.type_decl_brace + 1 {
		if b.is_mut_section_label(i) {
			b.struct_mut_section = true
		}
	}
}

fn (mut b FactBuilder) handle_pub_keyword(i int) {
	// pub: or pub mut: section label inside struct body
	if b.in_type_decl && b.brace_depth == b.type_decl_brace + 1 {
		// pub mut:
		j := b.next_non_comment_idx(i)
		if j >= 0 {
			t := b.tokens[j]
			txt := b.token_text(t)
			if t.kind == .keyword && txt == 'mut' {
				if b.is_mut_section_label(j) {
					b.struct_mut_section = true
					return
				}
			}
			if t.kind == .punct && txt == ':' {
				// plain pub: section (not mutable)
				b.struct_mut_section = false
				return
			}
		}
	}
}

fn (b &FactBuilder) is_mut_section_label(i int) bool {
	// token i is 'mut'; valid section label if followed by ':' and appears at line start logically
	next := b.next_non_comment(i) or { return false }
	if !(next.kind == .punct && b.token_text(next) == ':') {
		return false
	}
	prev := b.prev_non_comment(i) or { return true }
	if prev.line != b.tokens[i].line {
		return true
	}
	ptxt := b.token_text(prev)
	if prev.kind == .keyword && ptxt == 'pub' {
		// ensure pub is at start of line
		prev2 := b.prev_non_comment(b.prev_non_comment_idx(i)) or { return true }
		return prev2.line != prev.line
	}
	// A single-line body puts `mut:` right after `{`, or after a `;`/`}` that
	// ended the previous member — all on the same line, e.g. `struct S { mut: a }`.
	if prev.kind == .punct && ptxt in ['{', ';', '}', ']'] {
		return true
	}
	return false
}

fn (mut b FactBuilder) start_fn_sig(tok LexToken) {
	b.in_fn_sig = true
	b.fn_sig_paren_depth = 0
	b.fn_sig_seen_paren = false
	b.fn_name = ''
	b.fn_receiver_name = ''
	b.fn_receiver_type = ''
	b.fn_receiver_mut = false
	b.fn_sig_receiver_closed = false
	b.fn_start_line = tok.line
	b.fn_params = []
	b.fn_body_scope = -1
}

// should_start_fn_sig reports whether the `fn` keyword at index `i` begins a real
// function/method signature rather than an anonymous function literal or a
// function-typed parameter/field type. A nested `fn` must never start (and reset)
// a signature: doing so derails an already-open enclosing signature, captures an
// anon fn's return type as the function name and miscasts its params. It only
// starts outside open paren/bracket groups and outside expression position.
fn (b &FactBuilder) should_start_fn_sig(i int) bool {
	// Inside an open paren group the `fn` is a parameter/argument type or a
	// callable passed as an argument (`cancelled fn () bool`), not a declaration;
	// inside brackets it is a generic-arg type or tuple slot. Either way it must
	// not start a signature (and so cannot reset an already-open one).
	if b.paren_depth > 0 || b.bracket_depth > 0 {
		return false
	}
	// Expression position: an anon fn literal follows `=`, `:=`, `,`, `return`,
	// and friends. A real declaration never does.
	prev := b.prev_non_comment(i) or { return true }
	if prev.kind == .punct && b.token_text(prev) in [':', '=', ',', '(', '['] {
		return false
	}
	if prev.kind == .keyword && b.token_text(prev) in ['return', 'else', 'or'] {
		return false
	}
	return true
}

fn (mut b FactBuilder) handle_const(i int) {
	mut j := i + 1
	for j < b.tokens.len {
		t := b.tokens[j]
		if t.kind == .comment || t.kind == .attribute {
			j++
			continue
		}
		txt := b.token_text(t)
		if t.kind == .punct && txt == '(' {
			b.in_const_block = true
			b.const_block_paren_depth = b.paren_depth
			return
		}
		if t.kind == .identifier {
			bind := Binding{
				name:      txt
				kind:      .constant
				mutable:   false
				decl_line: t.line
				decl_col:  t.start
			}
			b.facts.mark_decl(t.line, t.start)
			b.facts.constants[txt] = bind
			b.add_binding(0, bind)
			return
		}
		return
	}
}

fn (mut b FactBuilder) handle_global(i int) {
	mut j := i + 1
	for j < b.tokens.len {
		t := b.tokens[j]
		if t.kind == .comment || t.kind == .attribute {
			j++
			continue
		}
		txt := b.token_text(t)
		if t.kind == .punct && txt == '(' {
			b.in_global_block = true
			b.global_block_paren_depth = b.paren_depth
			return
		}
		if t.kind == .identifier {
			if b.in_global_block {
				return
			}
			bind := Binding{
				name:      txt
				kind:      .global
				mutable:   true
				decl_line: t.line
				decl_col:  t.start
			}
			b.facts.mark_decl(t.line, t.start)
			b.facts.globals[txt] = bind
			b.add_binding(0, bind)
			return
		}
		return
	}
}
