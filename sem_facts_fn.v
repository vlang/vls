module main

fn (mut b FactBuilder) handle_fn_sig_identifier(i int, tok LexToken, text string) {
	// We need to recognize:
	// - receiver: fn (mut r Type) name(...)
	// - name: fn name(...)  or fn (..) name(...)
	// - param names inside (...)
	if !b.fn_sig_seen_paren {
		// before first paren we may see receiverless name? no, fn name( means paren comes after name
		// actually: `fn name(` => name comes before paren
		// So if next token is '(' this identifier is either fn name or receiver type? need to be careful.
		if next := b.next_non_comment(i) {
			ntxt := b.token_text(next)
			// A receiverless name is `fn name(` or, for a generic receiverless
			// function, `fn name[T](`. Either way the identifier before the first
			// `(` (possibly after a `[...]` generic list) is the function name.
			if (next.kind == .punct && ntxt == '(') || (next.kind == .punct && ntxt == '[') {
				// this is the function name (receiverless) OR could be `fn C.name`? no, C is ident, . is punct
				b.fn_name = text
				b.facts.mark_decl(tok.line, tok.start)
			}
		}
		return
	}

	// we've seen '('. Are we inside receiver parens or param parens?
	// Receiver parens: fn_sig_seen_paren true, fn_name == '', paren_depth was fn_sig_paren_depth+? 
	// We detect by: if fn_name is empty and we're at paren_depth == fn_sig_paren_depth+1
	if b.fn_name == '' && b.fn_receiver_name == '' && b.paren_depth == b.fn_sig_paren_depth + 1 {
		// inside receiver list: (mut name Type) or (name Type) or (name &Type)
		b.handle_receiver_ident(i, tok, text)
		return
	}

	// The receiver group's type: after the receiver name (`fn_receiver_name`)
	// and still inside the first paren group (`!fn_sig_receiver_closed`), any
	// further identifier before the `)` is part of the receiver type, so route it
	// through handle_receiver_ident even though the name is already captured.
	if b.fn_name == '' && b.fn_receiver_name != '' && !b.fn_sig_receiver_closed
		&& b.paren_depth == b.fn_sig_paren_depth + 1 {
		b.handle_receiver_ident(i, tok, text)
		return
	}

	// An operator overload binds a receiver in the first paren group and then
	// takes ordinary parameters in a second paren group, e.g.
	// `fn (a Vec) + (other Vec) Vec`. Once the receiver group has closed
	// (`fn_sig_receiver_closed`) and no method name follows, the idents inside
	// the second paren group are parameters, not receivers.
	if b.fn_name == '' && b.fn_receiver_name != '' && b.fn_sig_receiver_closed
		&& b.paren_depth == b.fn_sig_paren_depth + 1 {
		b.handle_param_ident(i, tok, text)
		return
	}

	// After receiver closed (or for receiverless fns), the identifier at top
	// paren depth before the param list is the function/method name. It may be
	// followed by a generic list first, e.g. `fn (b Box[T]) transform[U](c U)`.
	// At paren_depth == fn_sig_paren_depth the only identifier that belongs to
	// the signature is the fn name, so record it even when the next token is `[`.
	//
	// An operator overload, however, has no identifier-name between the closed
	// receiver group and the body: `fn (a Vec) == (other Vec) Vec` puts the
	// return type at this position. Requiring the name to be followed by a `(`
	// or `[` (a real name always opens a parameter/generic list) keeps an
	// operator overload's return type from being captured as a phantom name.
	if b.fn_name == '' && b.paren_depth == b.fn_sig_paren_depth {
		if next := b.next_non_comment(i) {
			ntxt := b.token_text(next)
			if next.kind == .punct && ntxt in ['(', '['] {
				b.fn_name = text
				b.facts.mark_decl(tok.line, tok.start)
				return
			}
		}
		return
	}

	// param list: fn_name is set and we're inside the param parens
	if b.fn_name != '' && b.paren_depth == b.fn_sig_paren_depth + 1 {
		b.handle_param_ident(i, tok, text)
		return
	}
}

fn (mut b FactBuilder) handle_receiver_ident(i int, tok LexToken, text string) {
	// patterns: name Type | mut name Type | name &Type | name mut Type (rare)
	// Identify which ident is the receiver name vs type.
	prev := b.prev_non_comment(i) or { return }
	ptxt := b.token_text(prev)
	// if prev is '(' or 'mut' or 'shared' keyword right after '(' => this is the receiver name
	if prev.kind == .punct && ptxt == '(' {
		b.fn_receiver_name = text
		b.facts.mark_decl(tok.line, tok.start)
		return
	}
	if prev.kind == .keyword && ptxt in ['mut', 'shared'] {
		// mut name Type
		b.fn_receiver_name = text
		b.fn_receiver_mut = true
		b.facts.mark_decl(tok.line, tok.start)
		return
	}
	// otherwise this is likely the type name (or part of it) after receiver name
	if b.fn_receiver_name != '' && b.fn_receiver_type == '' {
		// could be &Type or Type
		b.fn_receiver_type = text
	}
}

fn (mut b FactBuilder) handle_param_ident(i int, tok LexToken, text string) {
	// Param patterns: name Type | mut name Type | name mut Type | ...rest
	// Also handle grouped types: a b int (a,b share type) - harder; best-effort.
	// We treat an ident as a param name if it is in "name position":
	// preceded by '(' or ',' or 'mut'/'shared' keyword in param list.
	prev := b.prev_non_comment(i) or { return }
	ptxt := b.token_text(prev)
	is_name_pos := (prev.kind == .punct && ptxt in ['(', ','])
		|| (prev.kind == .keyword && ptxt in ['mut', 'shared'])
	if !is_name_pos {
		return
	}
	mut mutable := false
	if prev.kind == .keyword && ptxt == 'mut' {
		mutable = true
	}
	// skip if this looks like a type-only context; but in params, name comes first.
	// Heuristic: if next token is another identifier/keyword/[ / & it's a name+type pair => this is name.
	// if next token is ',' or ')' and there was already a name pending without type, ambiguous. Accept as name.
	b.facts.mark_decl(tok.line, tok.start)
	b.fn_params << Binding{
		name:      text
		kind:      .parameter
		mutable:   mutable
		decl_line: tok.line
		decl_col:  tok.start
		typ:       b.fn_param_type_after(i)
	}
}

// handle_anon_param_ident binds an identifier inside an anonymous function
// literal's or a function-typed `fn`'s own parameter list as a `.parameter`
// into that `fn`'s dedicated anon scope. It mirrors handle_param_ident (same
// name-position rule, same `mark_decl`) but writes to `anon_params` and the
// anon scope instead of the enclosing real signature's `fn_params`, so the
// enclosing function's params and receiver are never touched.
fn (mut b FactBuilder) handle_anon_param_ident(i int, tok LexToken, text string) {
	// Only identifiers in the anon signature's own first paren group are params.
	// Generic-capture bracket names (`fn [a] (x T)`) are outside that group and
	// fall through to the default heuristic, which classifies them as before.
	if b.anon_sig_paren_seen && b.paren_depth == b.anon_sig_paren_depth + 1 {
		prev := b.prev_non_comment(i) or { return }
		ptxt := b.token_text(prev)
		is_name_pos := (prev.kind == .punct && ptxt in ['(', ','])
			|| (prev.kind == .keyword && ptxt in ['mut', 'shared'])
		if !is_name_pos {
			return
		}
		mut mutable := false
		if prev.kind == .keyword && ptxt == 'mut' {
			mutable = true
		}
		b.facts.mark_decl(tok.line, tok.start)
		b.anon_params << Binding{
			name:      text
			kind:      .parameter
			mutable:   mutable
			decl_line: tok.line
			decl_col:  tok.start
			typ:       b.fn_param_type_after(i)
			anon:      true
		}
		// Bind immediately so a fn type (no body) still resolves: the anon scope
		// already exists on the stack. Binding twice is harmless (map keyed).
		b.add_binding(b.anon_scope, b.anon_params[b.anon_params.len - 1])
	}
}

// fn_param_type_after returns the declared type that follows the parameter name
// at index `i` inside its paren group, or '' when the code is too involved to
// read cheaply. It skips sigils (`&`, `!`, `?`), generic lists and the `mut`/
// `shared` markers to land on the type identifier, then consumes a full bare
// type: an optional `module.`-qualified name (`geom.Point`) and any `[...]`
// generic args, whose contents are skipped to their matching `]`. The stored
// type is the bare name (e.g. `geom.Point`), which `member_receiver_base`
// later reduces to `Point`.
fn (b &FactBuilder) fn_param_type_after(i int) string {
	mut j := i + 1
	mut limit := 0
	// Skip leading sigils, generic lists and the `mut`/`shared` markers to land
	// on the type identifier, e.g. `name &Type` -> `Type`.
	for j < b.tokens.len && limit < 20 {
		t := b.tokens[j]
		if t.kind == .comment {
			j++
			limit++
			continue
		}
		txt := b.token_text(t)
		if t.kind == .identifier {
			break
		}
		if t.kind == .keyword && txt in ['mut', 'shared'] {
			j++
			limit++
			continue
		}
		// `[` opens a type-arg/generic list: skip to its matching `]`.
		if t.kind == .punct && txt == '[' {
			j = b.skip_until_bracket_close(j)
			limit++
			continue
		}
		// A type sigil or attribute before the type.
		if t.kind == .punct && txt in ['&', '*', '!', '?'] {
			j++
			limit++
			continue
		}
		// End of this parameter: ',' or ')'
		return ''
	}
	if j >= b.tokens.len {
		return ''
	}
	// Consume the type identifier plus any `.ident` module-qualifier segments and
	// `[...]` generic args. The type ends at the next `,` / `)` delimiter.
	mut parts := []string{}
	for j < b.tokens.len && limit < 20 {
		t := b.tokens[j]
		if t.kind == .comment {
			j++
			limit++
			continue
		}
		txt := b.token_text(t)
		if t.kind == .identifier {
			parts << txt
			j++
			limit++
			continue
		}
		if t.kind == .punct && (txt == '.' || txt == '[') {
			if txt == '.' {
				// The dot that separates the module qualifier from the type.
				parts << '.'
				j++
				limit++
				continue
			}
			// A generic arg list: skip to its matching `]` but do not store it.
			j = b.skip_until_bracket_close(j)
			limit++
			continue
		}
		// `,` or `)` ends this parameter.
		break
	}
	return if parts.len == 0 { '' } else { parts.join('') }
}

// skip_until_bracket_close returns the index one past the `]` matching the `[`
// at `i` (a comment happened on the way is tolerated; unbalanced input caps the
// scan at the enclosing limit), or `i + 1` when nothing conclusive is found.
fn (b &FactBuilder) skip_until_bracket_close(i int) int {
	mut depth := 0
	mut j := i
	for j < b.tokens.len {
		txt := b.token_text(b.tokens[j])
		if b.tokens[j].kind == .punct {
			if txt == '[' {
				depth++
			} else if txt == ']' {
				depth--
				if depth == 0 {
					return j + 1
				}
			}
		}
		j++
	}
	return i + 1
}

fn (mut b FactBuilder) maybe_local_decl(i int, tok LexToken, text string) {
	// Detect `name :=` / `mut name :=` / `name, name :=` / `mut name, mut name :=`
	// and `for` loop vars are handled at scope-open time; here handle `:=` and `in`.
	// Simple case: next non-comment token is ':=' or ',' followed eventually by ':='
	if b.is_decl_name_in_assign(i) {
		mut mutable := false
		prev := b.prev_non_comment(i) or { LexToken{} }
		if prev.kind == .keyword && b.token_text(prev) == 'mut' {
			mutable = true
		}
		// also check for `mut` two tokens back in `a, mut b :=` form
		if !mutable {
			// handled by 'mut' being prev
		}
		b.add_binding(b.cur_scope(), Binding{
			name:      text
			kind:      .local
			mutable:   mutable
			decl_line: tok.line
			decl_col:  tok.start
			typ:       b.fn_local_type_after(i)
		})
	}
}

// fn_local_type_after returns the constructor type of a `name := Type{...}` /
// `name := &Type{...}` / `name := Type(...)` declaration starting at index `i`
// (past the `:=`), or '' when the initializer is not a plain typed constructor.
// The lexer splits `:=` into `:` and `=`, so both spellings are handled.
fn (b &FactBuilder) fn_local_type_after(i int) string {
	mut j := i + 1
	mut limit := 0
	for j < b.tokens.len && limit < 40 {
		t := b.tokens[j]
		if t.kind == .comment {
			j++
			limit++
			continue
		}
		txt := b.token_text(t)
		if t.kind == .punct && (txt == ':=' || txt == ':') {
			// consume a `:=`, or a `:` (and its following `=`) of the split form
			j++
			limit++
			if txt == ':' && j < b.tokens.len {
				t2 := b.tokens[j]
				if t2.kind == .punct && b.token_text(t2) == '=' {
					j++
					limit++
				}
			}
			continue
		}
		if t.kind == .identifier {
			mut k := j + 1
			for k < b.tokens.len && limit < 40 {
				k2 := b.tokens[k]
				if k2.kind == .comment {
					k++
					continue
				}
				ktxt := b.token_text(k2)
				if k2.kind == .punct && (ktxt == '{' || ktxt == '(') {
					return txt
				}
				break
			}
			return ''
		}
		if t.kind == .punct && txt in ['&', '[', '*', '!'] {
			j++
			limit++
			continue
		}
		return ''
	}
	return ''
}

fn (b &FactBuilder) is_decl_name_in_assign(i int) bool {
	// look ahead: name :=  OR name, ... :=  (lexer emits ':' and '=' as separate punct tokens)
	next := b.next_non_comment(i) or { return false }
	ntxt := b.token_text(next)
	if next.kind == .punct && ntxt == ':' {
		n2 := b.next_non_comment(b.next_non_comment_idx(i)) or { return false }
		if n2.kind == .punct && b.token_text(n2) == '=' {
			return b.is_decl_lhs_name(i)
		}
		return false
	}
	if next.kind == .punct && ntxt == ',' {
		return b.is_decl_lhs_name(i) && b.comma_list_ends_with_decl_assign(i)
	}
	return false
}

fn (b &FactBuilder) is_decl_lhs_name(i int) bool {
	prev := b.prev_non_comment(i) or { return true }
	ptxt := b.token_text(prev)
	if prev.kind == .keyword && ptxt == 'mut' {
		// check that mut is in decl position (after start / , / for / if / guard)
		prev2 := b.prev_non_comment(b.prev_non_comment_idx(i)) or { return true }
		p2txt := b.token_text(prev2)
		if prev2.kind == .punct && p2txt in ['(', ',', '{', ';'] {
			return true
		}
		if prev2.line != prev.line {
			return true
		}
		if prev2.kind == .keyword && p2txt in ['for', 'if', 'match'] {
			return true
		}
		// `:=` lhs with mut: `mut x :=` at start of line
		return prev2.line != b.tokens[i].line
	}
	if prev.kind == .punct && ptxt in [',', '{', ';', '('] {
		// start of statement/expression list
		// but avoid treating `foo(x, y :=` weirdly; best effort
		return true
	}
	if prev.line != b.tokens[i].line {
		// first token on a new line - could be `name :=`
		return true
	}
	// after `for` keyword: `for x :=`? rare but possible
	if prev.kind == .keyword && ptxt in ['for'] {
		return true
	}
	return false
}

fn (b &FactBuilder) comma_list_ends_with_decl_assign(i int) bool {
	// scan forward past identifiers, commas, mut keywords looking for ':='
	mut j := i + 1
	mut limit := 0
	for j < b.tokens.len && limit < 40 {
		t := b.tokens[j]
		if t.kind == .comment {
			j++
			continue
		}
		txt := b.token_text(t)
		if t.kind == .punct && txt == ':=' {
			return true
		}
		// The lexer splits `:=` into a `:` and a following `=` (see handle_local
		// assignment), so a multi-target declaration `a, b := ...` reaches this
		// scan as `:` then `=` rather than one `:=` token. Recognize the split form
		// so the first (`left`) and every middle name of `left, right := ...`
		// bind. The closing `)` of the first function-typed argument must not be
		// confused with the assignment: only a `:` directly before `=` counts.
		if t.kind == .punct && txt == ':' {
			j++
			limit++
			if j < b.tokens.len && b.tokens[j].kind == .punct && b.token_text(b.tokens[j]) == '=' {
				return true
			}
			return false
		}
		if t.kind == .punct && txt == ',' {
			j++
			limit++
			continue
		}
		if t.kind == .keyword && txt == 'mut' {
			j++
			limit++
			continue
		}
		if t.kind == .identifier {
			j++
			limit++
			continue
		}
		return false
	}
	return false
}
