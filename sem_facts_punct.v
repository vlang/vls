module main

fn (mut b FactBuilder) on_punct(i int, tok LexToken, text string) {
	match text {
		'(' {
			if b.in_fn_sig && !b.fn_sig_seen_paren {
				b.fn_sig_seen_paren = true
				b.fn_sig_paren_depth = b.paren_depth
			}
			if b.in_anon_sig && !b.anon_sig_paren_seen {
				b.anon_sig_paren_seen = true
				b.anon_sig_paren_depth = b.paren_depth
			}
			b.paren_depth++
		}
		')' {
			if b.paren_depth > 0 {
				b.paren_depth--
			}
			// The receiver paren group of a signature closes when it returns to the
			// signature's own depth and no function name has been seen yet, e.g.
			// `fn (mut app App)`. After this point an operator overload takes its
			// right operand in a second paren group, whose idents are parameters.
			if b.in_fn_sig && b.fn_name == '' && b.fn_receiver_name != ''
				&& b.paren_depth == b.fn_sig_paren_depth {
				b.fn_sig_receiver_closed = true
			}
			// end of receiver parens: fn (mut r T) name(  -> we just closed receiver paren
			// end of param parens: fn name(...) -> closed param list
			if b.in_const_block && b.paren_depth == b.const_block_paren_depth {
				b.in_const_block = false
			}
			if b.in_global_block && b.paren_depth == b.global_block_paren_depth {
				b.in_global_block = false
			}
			if b.in_import_group && b.paren_depth == b.import_group_paren_depth {
				b.in_import_group = false
			}
		}
		'{' {
			// An anonymous inline struct/union PARAMETER type's body opens in the
			// signature (`fn f(p struct { x int }) int {`). Its `{` is a type
			// body, not the function body: push no fn-body scope, do not set
			// FunctionFacts end_line, and keep `in_fn_sig` true so the real `{`
			// below still becomes the function body. brace_depth still increments
			// so the type body is scanned at one deeper depth.
			if b.sig_anon_brace_depth >= 0 && b.brace_depth == b.sig_anon_brace_depth {
				b.brace_depth++
				return
			}
			// An anonymous function literal's body opens here (the enclosing real
			// fn's body already opened, so in_fn_sig is false). Its anon scope was
			// already pushed at the `fn` and its params bound as they were
			// collected, so reuse that scope as the body scope and do NOT push a
			// duplicate. A fn-typed `fn` inside a still-open real signature (e.g.
			// `cb fn (a int) string` before the enclosing fn's `{`) is a TYPE: its
			// signature ends here (this `{` is the enclosing fn's body) and the
			// enclosing signature branch below proceeds normally.
			mut anon_body := false
			if b.in_anon_sig {
				if !b.in_fn_sig {
					anon_body = true
				}
				b.in_anon_sig = false
				b.anon_sig_paren_seen = false
				b.anon_scope = -1
			}
			// fn body opens
			if b.in_fn_sig {
				// The body scope's span starts at the signature's `fn` keyword (not
				// the `{`), so the receiver/parameter declarations that sit in the
				// signature before the `{` resolve inside the scope, including on
				// an earlier line or earler column of a single-line signature. Its
				// end is the body's `}` (set by pop_scope).
				scope_idx := b.push_scope(b.fn_start_line, b.fn_start_col, b.brace_depth)
				b.fn_body_scope = scope_idx
				b.fn_body_brace_depth = b.brace_depth
				// Drop rather than invent: a signature whose name was never
				// captured (an operator overload, e.g. `fn (a Vec) + (b Vec) Vec`)
				// cannot be represented in FunctionFacts, so no phantom record is
				// added for it.
				if b.fn_name != '' {
					b.facts.functions << FunctionFacts{
						name:          b.fn_name
						receiver_type: b.fn_receiver_type
						start_line:    b.fn_start_line
						end_line:      tok.line
						params:        b.fn_params.clone()
					}
				}
				if b.fn_receiver_name != '' {
					b.add_binding(scope_idx, Binding{
						name:      b.fn_receiver_name
						kind:      .receiver
						mutable:   b.fn_receiver_mut
						decl_line: b.fn_start_line
						decl_col:  0
						typ:       b.fn_receiver_type
					})
				}
				for p in b.fn_params {
					b.add_binding(scope_idx, p)
				}
				b.in_fn_sig = false
				b.fn_sig_seen_paren = false
			} else if anon_body {
				// literal anon fn body: the scope is already on the stack.
			} else if b.in_type_decl && b.brace_depth == b.type_decl_brace && b.type_name != '' {
				// struct/enum body open: do not push binding scope
				b.struct_mut_section = false
			} else {
				if b.should_push_block_scope(i) {
					// For a control block the scope starts at the header keyword
					// (not the `{`), so header-declared `for x in` / `if x :=`
					// names resolve at their declaration column. A bare block
					// (no header keyword, or an `or`/`else`/method trailing
					// closure) starts at the `{` as before. The bare-block branch
					// also synthesizes the block's implicit names (`err` for
					// `or { }`/guard `else { }`, `it`/`a`/`b` for a chain-method
					// trailing closure).
					header_idx := b.control_header_index(i)
					if header_idx >= 0 && header_idx < b.tokens.len {
						h := b.tokens[header_idx]
						scope_idx := b.push_scope(h.line, h.start, b.brace_depth)
						if b.add_control_flow_bindings(i, scope_idx, header_idx) {
							b.guard_scopes[scope_idx] = true
						}
					} else {
						scope_idx := b.push_scope(tok.line, tok.start, b.brace_depth)
						b.add_control_flow_bindings(i, scope_idx, -1)
						b.add_implicit_closure_bindings(i, scope_idx)
					}
				}
			}
			b.brace_depth++
		}
		'}' {
			if b.brace_depth > 0 {
				b.brace_depth--
			}
			// close a signature-owned inline struct/union parameter body: keep
			// the enclosing function signature (`in_fn_sig`) open and mark its
			// `{` cleared so the real body `{` is recognized as the fn body.
			if b.sig_anon_brace_depth >= 0 && b.brace_depth == b.sig_anon_brace_depth {
				b.sig_anon_brace_depth = -1
			}
			// close type decl
			if b.in_type_decl && b.brace_depth == b.type_decl_brace && b.type_name != '' {
				b.in_type_decl = false
				b.type_name = ''
				b.struct_mut_section = false
			}
			// close an anonymous inline struct/union body: its `}` puts
			// brace_depth back at anon_type_decl_brace. Restore the mut
			// section that was active when the anon body opened so the outer
			// struct's remaining members keep their correct mutability.
			if b.in_anon_type && b.brace_depth == b.anon_type_decl_brace {
				b.finalize_anon_type(tok.line, tok.start)
				b.in_anon_type = false
				b.anon_type_decl_brace = -1
				b.struct_mut_section = b.anon_outer_mut_section
			}
			// close fn body scope
			if b.fn_body_scope >= 0 && b.scope_stack.len > 1 && b.cur_scope() == b.fn_body_scope
				&& b.brace_depth == b.fn_body_brace_depth {
				b.pop_scope(tok.line, tok.start)
				if b.facts.functions.len > 0 {
					b.facts.functions[b.facts.functions.len - 1].end_line = tok.line
				}
				b.fn_body_scope = -1
			} else {
				// close generic block scope(s) opened at this brace depth
				for b.scope_stack.len > 1 && b.block_scope_marks.len > 0 {
					mark := b.block_scope_marks[b.block_scope_marks.len - 1]
					if mark == b.brace_depth && b.cur_scope() != b.fn_body_scope {
						b.pop_scope(tok.line, tok.start)
						continue
					}
					break
				}
			}
		}
		'[' {
			b.bracket_depth++
		}
		']' {
			if b.bracket_depth > 0 {
				b.bracket_depth--
			}
		}
		else {}
	}
}

fn (b &FactBuilder) should_push_block_scope(i int) bool {
	if b.in_type_decl && b.brace_depth == b.type_decl_brace && b.type_name != '' {
		return false
	}
	if b.in_import_group {
		return false
	}
	prev := b.prev_non_comment(i) or { return false }
	ptxt := b.token_text(prev)
	if prev.kind == .punct {
		if ptxt == ')' || ptxt == ']' {
			return true
		}
		// struct literal: name{ / map{ / = { / : { / , { / ( { / [ { => do not push
		return false
	}
	if prev.kind == .keyword {
		if ptxt in ['else', 'defer', 'unsafe', 'lock', 'rlock', 'spawn', 'go', 'asm', 'or', 'match',
			'select', 'for', 'if', 'compiletime'] {
			return true
		}
		// if true {, or true {-style: prev is a literal keyword; look back for control keyword.
		if ptxt in ['true', 'false', 'none', 'nil'] {
			return b.header_has_control_keyword(i)
		}
		return false
	}
	// identifier/number before '{': could be if cond { / or x in arr { or struct literal Foo{.
	// Look back for an unmatched control-flow keyword on the header.
	if prev.kind == .identifier || prev.kind == .number || prev.kind == .string_text || prev.kind == .rune {
		return b.header_has_control_keyword(i)
	}
	return false
}

fn (b &FactBuilder) header_has_control_keyword(brace_idx int) bool {
	mut j := brace_idx - 1
	mut paren := 0
	mut bracket := 0
	for j >= 0 {
		t := b.tokens[j]
		txt := b.token_text(t)
		if t.kind == .punct {
			match txt {
				')' {
					paren++
					j--
					continue
				}
				'(' {
					if paren == 0 {
						// crossed into a call/param list - stop
						j--
						continue
					}
					paren--
					j--
					continue
				}
				']' {
					bracket++
					j--
					continue
				}
				'[' {
					if bracket > 0 { bracket-- }
					j--
					continue
				}
				'{', '}', ';' {
					return false
				}
				else {}
			}
		}
		if paren == 0 && bracket == 0 {
			if t.kind == .keyword && txt in ['if', 'for', 'match', 'select', 'or', 'else'] {
				return true
			}
			// a declaration keyword means this '{' belongs to that decl, not control flow
			if t.kind == .keyword && txt in ['fn', 'struct', 'enum', 'interface', 'union', 'type',
				'const', 'import', 'module', 'return'] {
				return false
			}
		}
		j--
	}
	return false
}

// control_header_index walks backward from the block-open `{` at token `i` to
// find the controlling keyword (`for`/`if`) that opened this block, returning
// its token index, or -1 when the block has no such keyword (a bare `else {}`,
// a struct literal, or a non-control block). The scan balances parens, brackets
// and inner braces so that `{` of a struct literal or closure inside the header
// (e.g. `for t in [Box{}] {`) does not stop the walk. The same position is used
// to (a) place the block scope's start column at the header keyword and
// (b) anchor for/if header bindings, so a header-declared name resolves at its
// declaration column on the line of the keyword, not just inside the `{`.
fn (b &FactBuilder) control_header_index(i int) int {
	mut j := i - 1
	mut paren := 0
	mut bracket := 0
	mut brace_bal := 0
	for j >= 0 {
		t := b.tokens[j]
		if t.kind == .punct {
			txt := b.token_text(t)
			match txt {
				')' { paren++ }
				'(' {
					if paren > 0 { paren-- }
				}
				']' { bracket++ }
				'[' {
					if bracket > 0 { bracket-- }
				}
				'}' { brace_bal++ }
				'{' {
					if paren > 0 || bracket > 0 || brace_bal > 0 {
						if brace_bal > 0 {
							brace_bal--
						}
					} else {
						break
					}
				}
				else {}
			}
		}
		if t.kind == .keyword && paren == 0 && bracket == 0 {
			txt := b.token_text(t)
			if txt == 'for' || txt == 'if' {
				return j
			}
			if txt in ['else', 'match', 'select', 'defer', 'unsafe', 'lock', 'rlock', 'spawn',
				'go', 'asm', 'or', 'compiletime'] {
				return -1
			}
		}
		j--
	}
	return -1
}

fn (mut b FactBuilder) add_control_flow_bindings(i int, scope_idx int, header_idx int) bool {
	// header_idx is the controlling `for`/`if` keyword index (from
	// control_header_index); parse the header's mut bindings into the block scope
	// and report whether the block was an `if x := ...` guard.
	if header_idx < 0 {
		return false
	}
	t := b.tokens[header_idx]
	txt := b.token_text(t)
	if txt == 'for' {
		b.add_for_bindings(header_idx, i, scope_idx)
		return false
	}
	if txt == 'if' {
		return b.add_if_guard_bindings(header_idx, i, scope_idx)
	}
	return false
}

// anonymous body of a higher-order method call, kept in sync with the document
// heuristic `implicit_method_bindings` (handlers.v) that drives completion and
// definition for the same calls. `.sort`/`.sorted` get `a`/`b`; the iteration
// methods get `it`.
const implied_method_bindings = {
	'all':    ['it']
	'any':    ['it']
	'count':  ['it']
	'filter': ['it']
	'map':    ['it']
	'sort':   ['a', 'b']
	'sorted': ['a', 'b']
}

// find_trailing_closure_method scans back from a block-open brace at token
// `brace_idx` to find the `.method(...) ` that a trailing closure body belongs
// to (`x.sort(a, b) { ... }`). It returns the method name and its token index,
// or (-1, '') when the `{` is not a trailing closure (no matching `)`/`(` call
// directly before it, or the callee is not a known higher-order method).
fn (b &FactBuilder) find_trailing_closure_method(brace_idx int) (int, string) {
	prev := b.prev_non_comment(brace_idx) or { return -1, '' }
	if prev.kind != .punct || b.token_text(prev) != ')' {
		return -1, ''
	}
	// match the `)` to its opening `(`.
	mut paren := 0
	mut open := -1
	for j := brace_idx - 1; j >= 0; j-- {
		t := b.tokens[j]
		if t.kind != .punct {
			continue
		}
		txt := b.token_text(t)
		if txt == ')' {
			paren++
		} else if txt == '(' {
			if paren == 0 {
				// a standalone '(' before any closing paren: not a trailing
				// closure (e.g. `fn (a, b) {`-style), so stop.
				return -1, ''
			}
			paren--
			if paren == 0 {
				open = j
				break
			}
		} else if txt == ',' || txt == ';' || txt == '=' {
			// a statement boundary before the call opens: the `{` is a control
			// block or struct literal, not a method trailing closure.
			if paren == 0 {
				return -1, ''
			}
		}
	}
	if open < 0 {
		return -1, ''
	}
	// The callee is the single identifier immediately before the `(`, and must
	// be a method: a `.` precedes it (`arr.sort(...)`). Reading only that one
	// identifier (not walking further back) keeps `arr.sort` from being seen as
	// one name whose head is `arr`.
	mut method_idx := open - 1
	for method_idx >= 0 && b.tokens[method_idx].kind == .comment {
		method_idx--
	}
	if method_idx < 0 || b.tokens[method_idx].kind != .identifier {
		return -1, ''
	}
	method := b.token_text(b.tokens[method_idx])
	if method !in implied_method_bindings {
		return -1, ''
	}
	mut dot_idx := method_idx - 1
	for dot_idx >= 0 && b.tokens[dot_idx].kind == .comment {
		dot_idx--
	}
	if dot_idx < 0 || b.tokens[dot_idx].kind != .punct || b.token_text(b.tokens[dot_idx]) != '.' {
		return -1, ''
	}
	return method_idx, method
}

// header_is_or reports whether the control header ending at the block-open brace
// `brace_idx` is a bare `or` (`... or { }`), for which `err` is implicit.
fn (b &FactBuilder) header_is_or(brace_idx int) bool {
	prev := b.prev_non_comment(brace_idx) or { return false }
	return prev.kind == .keyword && b.token_text(prev) == 'or'
}

// header_is_else reports whether the block-open brace `brace_idx` opens a bare
// `else {` (not `else if ...` or `else <expr> {`).
fn (b &FactBuilder) header_is_else(brace_idx int) bool {
	prev := b.prev_non_comment(brace_idx) or { return false }
	if prev.kind != .keyword || b.token_text(prev) != 'else' {
		return false
	}
	// A bare `else {` follows a statement that already closed (`}` or `;`). Use
	// the same control-header walk as add_control_flow_bindings to confirm.
	return b.control_header_index(brace_idx) == -1
}

// add_implicit_closure_bindings synthesizes bindings into the block scope opened
// at `brace_idx` that the source never declares but which the language makes
// available inside that block, mirroring the document heuristics
// (`implicit_call_bindings` / closed_guard_block in handlers.v):
//   - `it` for a `.map/.filter/.all/.any/.count` trailing closure,
//   - `a`/`b` for a `.sort/.sorted` trailing closure,
//   - `err` for `or { ... }` and for `else { ... }` that follows a closed guard.
// The names are marked synthetic so the semantic-token layer can use a dedicated
// modifier and so identifiers that really redeclare them win.
fn (mut b FactBuilder) add_implicit_closure_bindings(brace_idx int, scope_idx int) {
	// higher-order method call: bind the closure's implicit name(s).
	method_idx, method := b.find_trailing_closure_method(brace_idx)
	if method_idx >= 0 && method != '' {
		names := implied_method_bindings[method]
		if names.len > 0 {
			mt := b.tokens[method_idx]
			for name in names {
				b.add_binding(scope_idx, Binding{
					name:      name
					kind:      .local
					mutable:   false
					decl_line: mt.line
					decl_col:  mt.start
					synthetic: true
				})
			}
		}
	}
	// `or { ... }`: the error result is bound as `err`.
	if b.header_is_or(brace_idx) {
		b.add_binding(scope_idx, Binding{
			name:      'err'
			kind:      .local
			mutable:   false
			decl_line: b.tokens[b.prev_non_comment_idx(brace_idx)].line
			decl_col:  b.tokens[b.prev_non_comment_idx(brace_idx)].start
			synthetic: true
		})
		return
	}
	// `else { ... }` directly after a closed `if x := ...` guard: `err` holds the
	// failed result. Only the immediate else consumes it.
	if b.header_is_else(brace_idx) && b.prev_scope_was_guard {
		prev := b.prev_non_comment(brace_idx) or { return }
		b.add_binding(scope_idx, Binding{
			name:      'err'
			kind:      .local
			mutable:   false
			decl_line: prev.line
			decl_col:  prev.start
			synthetic: true
		})
		b.prev_scope_was_guard = false
	}
}

fn (mut b FactBuilder) add_for_bindings(for_idx int, brace_idx int, scope_idx int) {
	// Patterns: for mut x in expr {, for i, mut x in expr {, for mut k, mut v in expr {, for mut i := 0; ...
	// Scan tokens between for_idx and brace_idx.
	// The element type of a `for ... in <rhs>` loop is needed so an element
	// variable types its member receiver like a `:=` local does (the fact that
	// `:=` locals carry a `typ` is what lets `x := Box{}; _ = x.v` resolve a
	// `mut:` field's mutability). Without it a for-loop element's binding `typ`
	// stays '', the resolver's receiver types to '', and the field keeps no
	// `mutable` modifier — the one base kind that was being dropped.
	mut in_idx := -1
	for k := for_idx + 1; k < brace_idx && k < b.tokens.len; k++ {
		if b.tokens[k].kind == .keyword && b.token_text(b.tokens[k]) == 'in' {
			in_idx = k
			break
		}
	}
	elem_type := if in_idx >= 0 { b.for_in_element_type(in_idx, brace_idx) } else { '' }
	mut j := for_idx + 1
	for j < brace_idx && j < b.tokens.len {
		t := b.tokens[j]
		txt := b.token_text(t)
		if t.kind == .keyword && txt == 'mut' {
			// next identifier is a mutable loop binding
			nj := b.next_non_comment_idx(j)
			if nj >= 0 && nj < brace_idx {
				nt := b.tokens[nj]
				if nt.kind == .identifier {
					// A `mut` before the element variable (`for mut x in`) makes
					// that identifier an element when the token right after it is
					// `in`; only then does it inherit the loop's element type. An
					// `for mut i, mut x in` pair types only the trailing element
					// through the `in` branch below, not the index `i`.
					ntok := b.next_non_comment(nj) or { LexToken{} }
					mut_elem_typ := if b.token_text(ntok) == 'in' { elem_type } else { '' }
					b.add_binding(scope_idx, Binding{
						name:      b.token_text(nt)
						kind:      .local
						mutable:   true
						decl_line: nt.line
						decl_col:  nt.start
						typ:       mut_elem_typ
					})
				}
			}
		}
		// also handle `for i :=` (immutable) and `for i, j :=` 
		if t.kind == .identifier {
			// check for `ident :=` (c-style / range index) - add as local (immutable) only if in simple for-init
			n := b.next_non_comment(j) or { break }
			ntxt := b.token_text(n)
			if n.kind == .punct && ntxt == ':=' {
				// make sure this is a for-init decl (before ';' or 'in' or '{')
				prev := b.prev_non_comment(j) or { t }
				pptxt := b.token_text(prev)
				is_decl_pos := (prev.kind == .keyword && pptxt in ['for', 'mut'])
					|| (prev.kind == .punct && pptxt == ',')
					|| (prev.line != t.line)
				if is_decl_pos && pptxt != 'mut' {
					b.add_binding(scope_idx, Binding{
						name:      txt
						kind:      .local
						mutable:   false
						decl_line: t.line
						decl_col:  t.start
					})
				}
			}
			// `for x in arr {` or `for i, x in arr {` - immutable loop vars
			if n.kind == .punct && ntxt in [','] {
				// might be `for i, x in ...` - i is local
				if b.for_header_contains_in(j, brace_idx) {
					prev := b.prev_non_comment(j) or { t }
					pptxt := b.token_text(prev)
					if (prev.kind == .keyword && pptxt == 'for') || (prev.kind == .punct && pptxt == ',') || (prev.kind == .keyword && pptxt == 'mut') {
						if pptxt != 'mut' {
							b.add_binding(scope_idx, Binding{
								name:      txt
								kind:      .local
								mutable:   false
								decl_line: t.line
								decl_col:  t.start
							})
						}
					}
				}
			}
			if n.kind == .keyword && b.token_text(n) == 'in' {
				prev := b.prev_non_comment(j) or { t }
				pptxt := b.token_text(prev)
				if (prev.kind == .keyword && pptxt == 'for') || (prev.kind == .punct && pptxt == ',') {
					b.add_binding(scope_idx, Binding{
						name:      txt
						kind:      .local
						mutable:   false
						decl_line: t.line
						decl_col:  t.start
						typ:       elem_type
					})
				}
			}
		}
		j++
	}
}

// for_in_element_type returns the concrete element type of a `for ... in <rhs>`
// loop from the RHS tokens between `in_idx` and `brace_idx`, or '' when the RHS
// does not name a concrete type cheaply (a plain collection-reference RHS like
// `for t in list` would need host reasoning). It mirrors `fn_local_type_after`'s
// "only a plainly-typed constructor" scope: this is the file-facts counterpart
// that types a for-loop element's receiver the way a `:=` local is typed, so
// `for t in [Box{}] { _ = t.v }` resolves a `mut:` field's mutability exactly
// like `x := Box{}; _ = x.v` does. Handled forms: an array literal `[Box{}]`
// (element from its first typed constructor) and a typed array/map literal
// `[]Box{...}` / `[N]Box{...}` / `map[K]Box{...}` (element from the name after
// the `]`).
fn (b &FactBuilder) for_in_element_type(in_idx int, brace_idx int) string {
	mut depth := 0
	mut saw_typed_array := false
	mut j := in_idx + 1
	for j < brace_idx && j < b.tokens.len {
		t := b.tokens[j]
		if t.kind == .comment {
			j++
			continue
		}
		txt := b.token_text(t)
		if t.kind == .punct && txt == '[' {
			depth++
			j++
			continue
		}
		if t.kind == .punct && txt == ']' {
			if depth > 0 {
				depth--
			}
			if depth == 0 {
				saw_typed_array = true
			}
			j++
			continue
		}
		if depth > 0 {
			// Inside the brackets: `[Box{...}]` names its element type by the
			// identifier immediately followed by `{`/`(` (a typed constructor).
			if t.kind == .identifier {
				mut k2 := b.next_non_comment_idx(j)
				if k2 >= 0 && k2 < brace_idx {
					k2t := b.tokens[k2]
					k2txt := b.token_text(k2t)
					if k2t.kind == .punct && (k2txt == '{' || k2txt == '(') {
						return txt
					}
				}
			}
			j++
			continue
		}
		// Depth 0 reached after a closing `]`: the element type of a typed
		// array/map literal is the name after that `]` (`[]Box{...}`). Without a
		// `]` first, an identifier here is a bare collection reference, whose
		// element type this cheap pass cannot know, so it resolves to ''.
		if saw_typed_array {
			if t.kind == .identifier {
				return txt
			}
			if t.kind == .punct && (txt == '&' || txt == '?' || txt == '*') {
				j++
				continue
			}
			return ''
		}
		return ''
	}
	return ''
}

fn (b &FactBuilder) for_header_contains_in(from_idx int, brace_idx int) bool {
	mut j := from_idx
	for j < brace_idx && j < b.tokens.len {
		t := b.tokens[j]
		if t.kind == .keyword && b.token_text(t) == 'in' {
			return true
		}
		if t.kind == .punct && b.token_text(t) == ';' {
			return false
		}
		j++
	}
	return false
}

fn (mut b FactBuilder) add_if_guard_bindings(if_idx int, brace_idx int, scope_idx int) bool {
	// Pattern: if mut name := expr {  / if name := expr {. Returns whether a
	// `err`. The guard name itself is synthesized into the block scope.
	mut guard := false
	mut j := if_idx + 1
	for j < brace_idx && j < b.tokens.len {
		t := b.tokens[j]
		txt := b.token_text(t)
		if t.kind == .keyword && txt == 'mut' {
			nj := b.next_non_comment_idx(j)
			if nj >= 0 && nj < brace_idx {
				nt := b.tokens[nj]
				if nt.kind == .identifier && b.next_is_assign(nj) {
					guard = true
					b.add_binding(scope_idx, Binding{
						name:      b.token_text(nt)
						kind:      .local
						mutable:   true
						decl_line: nt.line
						decl_col:  nt.start
						synthetic: true
					})
				}
			}
		} else if t.kind == .identifier && b.next_is_assign(j) {
			prev := b.prev_non_comment(j) or { t }
			pptxt := b.token_text(prev)
			if (prev.kind == .keyword && pptxt == 'if') || (prev.line != t.line) {
				guard = true
				b.add_binding(scope_idx, Binding{
					name:      txt
					kind:      .local
					mutable:   false
					decl_line: t.line
					decl_col:  t.start
					synthetic: true
				})
			}
		}
		j++
	}
	return guard
}

// next_is_assign reports whether the token after `idx` (skipping comments) is a
// declaration assignment `:=`. The lexer emits `:` and `=` as two separate
// single-byte punctuation tokens, so a single-token `':='` comparison never
// matches; this helper recognizes both that form and the real `:`-then-`=`
// sequence that the current scanner actually produces.
fn (b &FactBuilder) next_is_assign(idx int) bool {
	n := b.next_non_comment_idx(idx)
	if n < 0 || n >= b.tokens.len {
		return false
	}
	if b.tokens[n].kind != .punct {
		return false
	}
	if b.token_text(b.tokens[n]) == ':=' {
		return true
	}
	if b.token_text(b.tokens[n]) != ':' {
		return false
	}
	n2 := b.next_non_comment_idx(n)
	if n2 < 0 || n2 >= b.tokens.len {
		return false
	}
	return b.tokens[n2].kind == .punct && b.token_text(b.tokens[n2]) == '='
}
