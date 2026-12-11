module main

fn (mut b FactBuilder) handle_import(i int) {
	mut j := i + 1
	for j < b.tokens.len {
		t := b.tokens[j]
		if t.kind == .comment {
			j++
			continue
		}
		txt := b.token_text(t)
		if t.kind == .punct && txt == '(' {
			b.in_import_group = true
			b.import_group_paren_depth = b.paren_depth
			return
		}
		break
	}
	// single import line: import foo.bar.baz [as alias] | import foo { a, b as c }
	mut parts := []string{}
	mut alias := ''
	mut saw_as := false
	mut k := j
	mut last_line := b.tokens[i].line
	for k < b.tokens.len {
		t := b.tokens[k]
		if t.kind == .comment {
			k++
			continue
		}
		txt := b.token_text(t)
		if t.line > last_line && t.kind == .keyword && txt in ['import', 'fn', 'struct', 'enum',
			'interface', 'const', 'pub', 'type', '__global', 'module', 'union'] {
			break
		}
		if t.kind == .punct && txt == '{' {
			mod_path := parts.join('.')
			mod_alias := if alias != '' {
				alias
			} else if parts.len > 0 {
				parts[parts.len - 1]
			} else {
				''
			}
			mut names := []string{}
			mut nk := k + 1
			mut pending := ''
			mut pending_as := false
			for nk < b.tokens.len {
				nt := b.tokens[nk]
				ntxt := b.token_text(nt)
				if nt.kind == .comment {
					nk++
					continue
				}
				if nt.kind == .punct && ntxt == '}' { break }
				if nt.kind == .punct && ntxt == ',' {
					if pending != '' { names << pending }
					pending = ''
					pending_as = false
					nk++
					continue
				}
				if nt.kind == .keyword && ntxt == 'as' {
					pending_as = true
					nk++
					continue
				}
				if nt.kind == .identifier {
					if pending_as {
						pending = ntxt
						pending_as = false
					} else if pending == '' {
						pending = ntxt
					} else {
						pending = ntxt
					}
					last_line = nt.line
				}
				nk++
			}
			if pending != '' { names << pending }
			if mod_alias != '' && mod_path != '' {
				b.facts.imports[mod_alias] = ImportFact{ module_path: mod_path, names: names }
			}
			return
		}
		if t.kind == .punct && txt == '.' {
			k++
			continue
		}
		if t.kind == .keyword && txt == 'as' {
			saw_as = true
			k++
			continue
		}
		if t.kind == .identifier {
			if saw_as {
				alias = txt
				saw_as = false
			} else {
				parts << txt
			}
			last_line = t.line
			k++
			continue
		}
		break
	}
	if parts.len > 0 {
		mod_path := parts.join('.')
		mod_alias := if alias != '' { alias } else { parts[parts.len - 1] }
		b.facts.imports[mod_alias] = ImportFact{ module_path: mod_path }
	}
}

fn (mut b FactBuilder) on_identifier(i int, tok LexToken, text string) {
	// 0) Anonymous / function-typed `fn` signature: bind its own parameter list
	// into the dedicated anon scope. Checked before the enclosing real signature
	// so a fn-typed param's inner params (`cb fn (a int) string`) bind to the
	// inner scope rather than being swallowed by the outer signature handler.
	// Generic-capture bracket names (`fn [typ] (...)`) deliberately fall through
	// to the default heuristic below, which is what classified them before.
	if b.in_anon_sig
		&& b.anon_sig_paren_seen
		&& b.paren_depth == b.anon_sig_paren_depth + 1 {
		b.handle_anon_param_ident(i, tok, text)
		return
	}

	// 1) fn signature: capture receiver name/type and function name
	if b.in_fn_sig {
		b.handle_fn_sig_identifier(i, tok, text)
		return
	}

	// 2) const block member: `name = ...` at top-level const paren block
	if b.in_const_block && b.paren_depth == b.const_block_paren_depth + 1 {
		if b.is_const_name(i) {
			b.facts.mark_decl(tok.line, tok.start)
			bind := Binding{ name: text, kind: .constant, mutable: false, decl_line: tok.line, decl_col: tok.start }
			b.facts.constants[text] = bind
			b.add_binding(0, bind)
		}
		return
	}

	// 3) global block member
	if b.in_global_block && b.paren_depth == b.global_block_paren_depth + 1 {
		if b.is_global_name(i) {
			b.facts.mark_decl(tok.line, tok.start)
			bind := Binding{ name: text, kind: .global, mutable: true, decl_line: tok.line, decl_col: tok.start }
			b.facts.globals[text] = bind
			b.add_binding(0, bind)
		}
		return
	}

	// 4) type body members (struct fields / enum members)
	if (b.in_type_decl && b.brace_depth == b.type_decl_brace + 1)
		|| (b.in_anon_type && b.brace_depth == b.anon_type_decl_brace + 1) {
		b.handle_type_member(i, tok, text)
		return
	}

	// 5) import group line: `import ( name ... )` style - record module path
	if b.in_import_group && b.paren_depth == b.import_group_paren_depth + 1 {
		b.handle_import_group_identifier(i, tok, text)
		return
	}

	// 6) local declaration: `mut name :=` / `name :=` inside a scope (not file scope decls handled above)
	if b.cur_scope() != 0 {
		b.maybe_local_decl(i, tok, text)
	}
}

fn (mut b FactBuilder) is_const_name(i int) bool {
	// identifier followed eventually by '=' on same "binding" (before newline starts a new one badly)
	// Heuristic: next non-comment token is '=' or is identifier? Actually `name = expr`
	if next := b.next_non_comment(i) {
		txt := b.token_text(next)
		return next.kind == .punct && txt == '='
	}
	return false
}

fn (mut b FactBuilder) is_global_name(i int) bool {
	// first identifier on a logical line inside __global() block
	// allow `name type` or `name = expr`
	// reject if previous non-comment token on same line is an identifier or keyword other than mut/shared
	prev := b.prev_non_comment(i) or { return true }
	if prev.line != b.tokens[i].line {
		return true
	}
	ptxt := b.token_text(prev)
	if prev.kind == .keyword && ptxt in ['mut', 'shared', '__global'] {
		return true
	}
	if prev.kind == .punct && ptxt in [',', '('] {
		return true
	}
	return false
}

module main

fn (mut b FactBuilder) handle_import_group_identifier(i int, tok LexToken, _text string) {
	// Inside `import ( ... )` each line is a module path like `os` or `net.http` or `net.http as nh`
	// We record on the alias token (last ident, or the one after `as`).
	// Simple heuristic: collect idents/dots on this line into a path, detect optional `as`.
	line := tok.line
	mut parts := []string{}
	mut alias := ''
	mut saw_as := false
	mut j := i
	// walk back to start of this line-segment within the group to be safe
	// easier: just parse forward from i while on same line
	for j < b.tokens.len {
		t := b.tokens[j]
		if t.line != line { break }
		if t.kind == .comment {
			j++
			continue
		}
		txt := b.token_text(t)
		if t.kind == .punct && txt == '.' {
			j++
			continue
		}
		if t.kind == .keyword && txt == 'as' {
			saw_as = true
			j++
			continue
		}
		if t.kind == .identifier {
			if saw_as {
				alias = txt
				saw_as = false
			} else {
				parts << txt
			}
			j++
			continue
		}
		break
	}
	// only record once per line - when this token is the first identifier on the line in group
	prev := b.prev_non_comment(i) or { LexToken{} }
	if prev.line == line {
		// not the first ident on this line; skip
		return
	}
	if parts.len == 0 {
		return
	}
	mod_path := parts.join('.')
	mod_alias := if alias != '' { alias } else { parts[parts.len - 1] }
	b.facts.imports[mod_alias] = ImportFact{ module_path: mod_path }
}
