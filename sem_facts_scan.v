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
		b.pop_scope(if b.lines.len == 0 { 0 } else { b.lines.len - 1 },
			if b.lines.len == 0 { 0 } else { b.lines[b.lines.len - 1].len })
	}
}

// finalize fills line_scope[line] with the innermost scope covering column 0 of
// that line (the column-aware `scope_at` selection). It exists to keep the
// one-scope-per-line compatibility index populated for consumers that still read
// it; the column-aware primitive is `scope_at`, which the binding lookups use so
// a block that opens and closes on one line can host bindings at different
// columns. The old union-find smallest-span sweep is gone: it worked around the
// missing column dimension by collapsing each line to a single scope.
fn (mut b FactBuilder) finalize() {
	n := b.facts.line_scope.len
	if n == 0 || b.facts.scopes.len == 0 {
		return
	}
	for line in 0 .. n {
		b.facts.line_scope[line] = b.facts.scope_at(line, 0)
	}
}

fn (mut b FactBuilder) on_keyword(i int, tok LexToken, text string) {
	// A reserved keyword reused as an enum value (`enum State { type for }`)
	// lexes as a keyword, not an identifier, so it never reaches
	// `on_identifier`'s type-member path. Route it into the same member
	// handling so the facts record it as an enum_value with a member_at entry
	// and a declaration mark, exactly like a plain-identifier member.
	if b.in_type_decl && b.type_kind == .enum_ && b.brace_depth == b.type_decl_brace + 1
		&& b.is_enum_member_name(i) {
		b.handle_type_member(i, tok, text)
		return
	}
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
			} else if b.in_type_decl && b.brace_depth == b.type_decl_brace + 1 {
				// An anonymous inline struct/union used as a field's type
				// (`x struct { a int }`) inside a named type body. It is not a
				// top-level declaration, but its body's fields must still be
				// scanned and highlighted. Enter a transient "anon type body"
				// mode so handle_type_member fires at the anon body's inner
				// depth; the members are recorded without a name.
				b.start_anon_type(i)
			} else if b.in_fn_sig {
				// An anonymous inline struct/union used as a function-signature
				// PARAMETER type (`fn f(p struct { x int }) int {`). It is not a
				// declaration and not owned by a containing type; record where its
				// body opens so the `{` is not mistaken for the function body.
				b.start_sig_anon_type(i)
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
			} else {
				b.start_anon_sig(tok)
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
			b.field_name_line = -1
			b.field_name_col = -1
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

// start_anon_type opens the scan of the body of an anonymous inline struct/union
// field type. The `struct`/`union` keyword sits directly inside a named type
// body (brace_depth == type_decl_brace + 1), so the anon body's contents live
// one deeper (type_decl_brace + 2). Members there are recorded as anonymous
// members: their declaration positions highlight as `field`, but they are not
// attached to any named type (an anon type has no name to index members under).
// The enclosing `struct_mut_section` is saved so a mut:` active around the field
// carries onto the anon body's own members, exactly as it would for a normal
// one-line nameless field list.
fn (mut b FactBuilder) start_anon_type(i int) {
	if b.in_anon_type {
		// Nested anonymous inline types are out of scope; keep the outermost
		// anon body as the active one.
		return
	}
	b.in_anon_type = true
	b.anon_type_decl_brace = b.brace_depth
	b.anon_outer_mut_section = b.struct_mut_section
	// Synthetic identity for the nameless body, derived from the body-opening
	// `struct`/`union` keyword position. Deterministic (re-derivable on any
	// re-lex), collision-free (V type names cannot begin with `@`), and carries
	// no `.`, so it survives `member_receiver_base`'s `all_after('.')` intact.
	// The owning file's MODULE name qualifies it so an anonymous body at the same
	// `<line>:<col>` in a different file (`@anon` is position-only otherwise) gets
	// a distinct identity, letting a USE in another file of the same module (or an
	// imported module) resolve to THIS body, not a same-position body elsewhere.
	// `:` (not `.`) and the module name (not the file URI) are deliberate: `:` is
	// invisible to `member_receiver_base`'s `all_after('.')`, while a URI would
	// introduce `/`/`\` and leak machine paths; module name + positions uniquely
	// identifies a body within a compiled module and is stable across edits that
	// keep the anon keyword on the same line. Every file in the module derives the
	// same `<module>` from the same-body owner, so the declaring file's facts and
	// every using file's index agree.
	mod := if b.facts.module_name == '' { 'main' } else { b.facts.module_name }
	tok := b.tokens[i]
	b.anon_synth = '@anon:${mod}:${tok.line}:${tok.start}'
	b.anon_body_members = []MemberFacts{}
	// The owning field (`x` in `Outer`) is the member most recently added to the
	// enclosing named type being declared: it sits immediately before the `struct`
	// keyword.
	b.anon_owner_type_name = b.type_name
	mut idx := -1
	for k := b.facts.types.len - 1; k >= 0; k-- {
		if b.facts.types[k].name == b.type_name {
			idx = k
			break
		}
	}
	b.anon_owner_field = ''
	if idx >= 0 && b.facts.types[idx].members.len > 0 {
		b.anon_owner_field = b.facts.types[idx].members[b.facts.types[idx].members.len - 1].name
	}
}

// start_sig_anon_type records an anonymous inline `struct { }`/`union { }` used
// as a function-signature parameter type (`fn f(p struct { x int }) int {`).
// Such a `struct` keyword is not a declaration and has no owning type, so its
// body `{` must not be mistaken for the function body: the `{`/`}` punct handler
// uses `sig_anon_brace_depth` to skip the fn-body/end_line work while keeping the
// enclosing real signature (`in_fn_sig`) open, so the real body `{` still becomes
// the function body and FunctionFacts.end_line is set from it.
fn (mut b FactBuilder) start_sig_anon_type(_i int) {
	b.sig_anon_brace_depth = b.brace_depth
}

fn (mut b FactBuilder) handle_mut_keyword(i int) {
	// mut: / pub mut: inside struct body toggles mutable section.
	if (b.in_type_decl && b.brace_depth == b.type_decl_brace + 1)
		|| (b.in_anon_type && b.brace_depth == b.anon_type_decl_brace + 1) {
		if b.is_mut_section_label(i) {
			b.struct_mut_section = true
		}
	}
}

fn (mut b FactBuilder) handle_pub_keyword(i int) {
	// pub: or pub mut: section label inside struct body
	if (b.in_type_decl && b.brace_depth == b.type_decl_brace + 1)
		|| (b.in_anon_type && b.brace_depth == b.anon_type_decl_brace + 1) {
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
	b.fn_start_col = tok.start
	b.fn_params = []
	b.fn_body_scope = -1
}

// start_anon_sig opens a lightweight signature scope for an anonymous function
// literal or a function-typed `fn` (one for which should_start_fn_sig returned
// false). Such a `fn` still has a real parameter list whose names must bind as
// `.parameter`, but it is NOT a named declaration: it must not emit a
// FunctionFacts record and must not reset the enclosing real signature. The
// params are bound into a dedicated scope owned by this `fn` (its body for a
// literal, or a scope spanning it for a fn type) so they are classified as
// parameter+declaration without leaking into the enclosing function's param
// list. The enclosing real fn keeps its own state untouched.
fn (mut b FactBuilder) start_anon_sig(tok LexToken) {
	b.in_anon_sig = true
	b.anon_sig_paren_depth = 0
	b.anon_sig_paren_seen = false
	b.anon_sig_brace_depth = b.brace_depth
	b.anon_params = []
	b.anon_brace_depth = b.brace_depth
	b.anon_scope = b.push_scope(tok.line, tok.start, b.brace_depth)
	b.anon_mark_depth = b.brace_depth
}

// should_start_fn_sig reports whether the `fn` keyword at index `i` begins a real
// function/method signature rather than an anonymous function literal or a
// function-typed parameter/field type. A nested `fn` must never start (and reset)
// a signature: doing so derails an already-open enclosing signature, captures an
// anon fn's return type as the function name and miscasts its params.
//
// The decision is made purely from statement-scope cues (the preceding token and
// whether it sits on the same line), never from the heuristic paren_depth /
// bracket_depth counters: those can be left NONZERO mid-file by an earlier
// imprecisely-parsed construct, and when they are, every subsequent real `fn`
// would be wrongly refused a signature (bug-1-5 regression). A real top-level fn
// opens a fresh statement and is never immediately preceded by an
// expression-position token or a name on the same line.
fn (b &FactBuilder) should_start_fn_sig(i int) bool {
	prev := b.prev_non_comment(i) or { return true }
	ptxt := b.token_text(prev)

	// Expression or argument position: an anon fn literal follows `=`, `:=`, `:`,
	// `,`, `(`, `[` or `.`, e.g. `x := fn () int {...}`, `arr.map(fn (v int) int
	// {...})` or `name: fn () int {...}`. A real declaration never does.
	//
	// Only these statement/argument-openers are rejected. Arithmetic, bitwise and
	// comparison operators (`+ - * / % > < & | ^ ! ~`) are deliberately NOT in
	// the list: they legitimately precede real `fn` declarations mid-file, e.g.
	// the `]!` of a `const ... = [...]!` or the `>` of a C interop
	// `#include <....h>` before the next function, and rejecting them would
	// wrongly refuse a real signature (bug-1-5 regression, again).
	if prev.kind == .punct && ptxt in [':', '=', ',', '(', '[', '.'] {
		return false
	}

	// `return fn ...`, `else fn ...`, `or fn ...`: an expression, not a declaration.
	if prev.kind == .keyword && ptxt in ['return', 'else', 'or', 'in'] {
		return false
	}

	// A fn-typed parameter/field type or an anon coercion follows the enclosing
	// identifier on the same line (`cancelled fn () bool`), so `fn` there is not
	// at a statement boundary. A real declaration is preceded by a fresh-line
	// token, `}`, `;`, `pub` or an attribute closer.
	if prev.kind == .identifier && prev.line == b.tokens[i].line {
		return false
	}

	// A fn-typed parameter's own return type (`build fn (n int) fn () ?string`)
	// follows `)` on the same line. That `fn` is a type, not a declaration: it
	// must not start (and reset) a real signature, or the enclosing function's
	// name and params are lost and its FunctionFacts never emit. A real
	// declaration never sits directly after `)` on its own line.
	if prev.kind == .punct && ptxt == ')' && prev.line == b.tokens[i].line {
		return false
	}

	// Remaining predecessors (`}`, `;`, `pub`, `]` of an attribute/generic
	// closer, a number/identifier on an earlier line, or the start of the file)
	// are real-declaration boundaries.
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
