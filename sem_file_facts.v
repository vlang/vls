module main

// Phase 2 (semantic-tokens refactor): local, resolution-free facts built from
// the lexical token stream. Replaces the line-based collectors in sem_facts.v.
// See Ferret's report §5.

enum BindingKind {
	parameter
	receiver
	local
	constant
	global
}

struct Binding {
	name      string
	kind      BindingKind
	mutable   bool
	decl_line int
	decl_col  int
	// typ is the declared type of a parameter, receiver or constructor-init
	// local when the builder can see it cheaply ('' when unknown). The resolver
	// uses it to type a receiver so it can correct method<>property<>function.
	typ string
	// anon marks parameters created for an anonymous function literal's or a
	// function-typed `fn`'s own signature. Only these are allowed to override the
	// local classifier's `type` answer (see classify_v_identifier_at), so the fix
	// never re-labels the return types of a real function as parameters.
	anon bool
	// synthetic marks a binding that FactBuilder synthesized (an implicit `it`,
	// `a`/`b` for a higher-order method call, or an `err` in an `or`/guard `else`)
	// rather than one written in the source's declaration. Synthetic bindings are
	// scope/classification-model entries only: they never surface in identifier
	// occurrence or index content. The semantic-token layer distinguishes them
	// with a dedicated modifier.
	synthetic bool
}

struct Scope {
	parent     int // -1 for the file scope
	start_line int
mut:
	// start_col/end_col are the byte columns of the scope's opening `{` (or the
	// leading `fn` of an anonymous fn's opening) and closing `}`. They make the
	// scope's interval on a single physical line column-aware, so a block that
	// opens and closes on one line can host an inner and an outer binding at
	// different columns (see `scope_at`).
	start_col int
	end_line  int
	end_col   int
	bindings  map[string]Binding
}

enum MemberKind {
	field
	method
	enum_value
}

enum TypeKind {
	struct_
	enum_
	interface_
	class_
	alias_
	sum_
}

struct MemberFacts {
	name     string
	kind     MemberKind
	mutable  bool
	embedded bool // true when the member is an embedded type reference (`struct Child { Base }`)
	line     int
	col      int
mut:
	// typ is the declared type of the member. Only an anonymous inline
	// struct/union field type fills it (with the body's `@anon:...` synthetic
	// name); it is written back after the body's members are collected, so it
	// must be mutable.
	typ string
}

struct TypeFacts {
	name string
	kind TypeKind
	line int
mut:
	members []MemberFacts
}

struct FunctionFacts {
	name          string
	receiver_type string
	start_line    int
mut:
	end_line int
	params   []Binding
}

struct ImportFact {
	// module_path is the imported module's full path (e.g. `net.http`).
	module_path string
mut:
	// names are the bare (local) names a targeted import pulls in, e.g.
	// `import a { Widget as W }` yields `['W']`. A non-targeted import has an
	// empty list.
	names []string
	// renamed maps a targeted bare name (the local `C` of `B as C`) to the
	// module's exported label `B`, so the resolver types the bare name from the
	// real export even though the source name differs. Empty when nothing is
	// renamed.
	renamed map[string]string
}

struct FileFacts {
mut:
	module_name string
	imports     map[string]ImportFact // alias -> fact
	types       []TypeFacts
	functions   []FunctionFacts
	constants   map[string]Binding
	globals     map[string]Binding
	labels      map[string]bool
	scopes      []Scope
	line_scope  []int
	// anon_members records the member declarations of anonymous inline
	// struct/union field types (`struct Outer { x struct { a int } }`). An
	// anonymous type has no name, so its members cannot be indexed under a
	// type (resolution keyed by owner type name is out of scope), but their
	// declaration positions must still classify as `field`. Keeping them here
	// (rather than on a TypeFacts.members) ensures they are never swallowed as
	// fields of the enclosing NAMED struct.
	anon_members []MemberFacts
	// decl_positions holds the `"line:col"` of every declaration site the
	// classifier should annotate with the `declaration` modifier: function and
	// method names, receivers, parameters, struct/enum members, const/global
	// names and type names. Local variable declarations are intentionally not
	// included.
	decl_positions map[string]bool
}

// is_decl_position reports whether the token at byte `col` on `line` is a
// declaration site that the classifier should annotate with `declaration`.
fn (facts &FileFacts) is_decl_position(line int, col int) bool {
	return '${line}:${col}' in facts.decl_positions
}

// mark_decl is the single place the builder records a declaration position.
fn (mut facts FileFacts) mark_decl(line int, col int) {
	facts.decl_positions['${line}:${col}'] = true
}

// scope_interval_contains reports whether scope `idx` covers the byte position
// `col` on `line`. A scope covers a line that lies inside its span; on its open
// line the position must be at or after the `{` column, on its close line at or
// before the `}` column. The file scope (0) covers everything.
fn (facts &FileFacts) scope_interval_contains(idx int, line int, col int) bool {
	if idx == 0 {
		return true
	}
	s := facts.scopes[idx]
	if line < s.start_line || line > s.end_line {
		return false
	}
	if line == s.start_line && col < s.start_col {
		return false
	}
	if line == s.end_line && col > s.end_col {
		return false
	}
	return true
}

// scope_at returns the innermost scope whose open/close column interval on
// `line` contains the byte column `col`. Scopes are pushed/populated in document
// order and are laminar (nested or disjoint), so the deepest scope covering a
// position is the latest-created one that still covers it; walking scopes in
// reverse and returning the first interval that contains the point is an
// O(depth)-in-practice lookup. This is the single column-aware primitive: two
// scopes that open and close on the same line can each host bindings at
// different columns, which the old per-line index could not represent.
fn (facts &FileFacts) scope_at(line int, col int) int {
	if facts.scopes.len == 0 {
		return -1
	}
	for i := facts.scopes.len - 1; i >= 0; i-- {
		if facts.scope_interval_contains(i, line, col) {
			return i
		}
	}
	return 0
}

// scope_for_line is a compatibility alias for the file-scope lookup used by the
// line-scope index: the innermost scope covering column 0 of `line`. New code
// should use `scope_at(line, col)` with the real byte column.
fn (facts &FileFacts) scope_for_line(line int) int {
	return facts.scope_at(line, 0)
}

fn (facts &FileFacts) binding_at(name string, line int, col int) ?Binding {
	if facts.scopes.len == 0 {
		return none
	}
	mut cur := facts.scope_at(line, col)
	for cur >= 0 && cur < facts.scopes.len {
		scope := facts.scopes[cur]
		if b := scope.bindings[name] {
			if b.decl_line < line || (b.decl_line == line && b.decl_col <= col) {
				return b
			}
		}
		cur = facts.scopes[cur].parent
	}
	return none
}

fn (facts &FileFacts) binding_at_decl(name string, line int, col int) ?Binding {
	mut cur := facts.scope_at(line, col)
	for cur >= 0 && cur < facts.scopes.len {
		scope := facts.scopes[cur]
		if b := scope.bindings[name] {
			if b.decl_line == line && b.decl_col == col {
				return b
			}
		}
		cur = facts.scopes[cur].parent
	}
	return none
}

fn (facts &FileFacts) is_declared_label(name string) bool {
	return name in facts.labels
}

// ---- builder ----

pub fn build_file_facts(lines []string, tokens []LexToken) FileFacts {
	mut facts := FileFacts{
		line_scope: []int{len: lines.len, init: 0}
	}
	facts.scopes << Scope{
		parent:     -1
		start_line: 0
		end_line:   if lines.len == 0 { 0 } else { lines.len - 1 }
	}
	if tokens.len == 0 {
		return facts
	}
	mut b := FactBuilder{
		lines:  lines
		tokens: tokens
	}
	b.facts = facts
	b.scope_stack = [0]
	b.block_scope_marks = []int{}
	b.run()
	b.finalize()
	b.collect_goto_labels()
	return b.facts
}

// collect_goto_labels records every identifier that a `goto <name>` targets.
// A statement label `name:` is only ever declared for a `goto` that targets it,
// so matching a `name:` against this set tells a goto label apart from a
// struct-literal field key.
fn (mut b FactBuilder) collect_goto_labels() {
	for i, tok in b.tokens {
		if tok.kind == .keyword && b.token_text(tok) == 'goto' {
			j := b.next_non_comment_idx(i)
			if j >= 0 && j < b.tokens.len {
				nt := b.tokens[j]
				if nt.kind == .identifier {
					b.facts.labels[b.token_text(nt)] = true
				}
			}
		}
	}
}

struct FactBuilder {
	lines  []string
	tokens []LexToken
mut:
	facts             FileFacts
	scope_stack       []int
	block_scope_marks []int // parallel to scope_stack entries > 0: brace_depth at which scope was opened
	brace_depth       int
	paren_depth       int
	bracket_depth     int
	// type decl
	in_type_decl       bool
	type_decl_brace    int
	type_name          string
	type_kind          TypeKind
	struct_mut_section bool
	// Position of the most recent identifier registered as a struct-field NAME.
	// `is_struct_field_name` compares a same-line identifier's previous token
	// against this to tell a field's TYPE (the next identifier after a field
	// name) from a NEW field name (an identifier after a completed type) in a
	// single-line body like `struct S { a SomeType b OtherType }`.
	field_name_line int = -1
	field_name_col  int = -1
	// fn
	in_fn_sig              bool
	fn_sig_paren_depth     int
	fn_sig_seen_paren      bool
	fn_name                string
	fn_receiver_name       string
	fn_receiver_type       string
	fn_receiver_mut        bool
	fn_sig_receiver_closed bool
	fn_start_line          int
	fn_start_col           int
	fn_params              []Binding
	fn_body_scope          int = -1
	fn_body_brace_depth    int
	// anon / fn-type signature: a `fn` that begins a parameter list whose params
	// must bind as `.parameter` but that is NOT a named declaration (no
	// FunctionFacts record, no reset of the enclosing real signature).
	in_anon_sig          bool
	anon_sig_paren_depth int
	anon_sig_paren_seen  bool
	anon_sig_brace_depth int
	// signature-owned inline struct/union parameter body: the brace depth at
	// which a `struct { }`/`union { }` used as a fn parameter type opens. Its
	// `{` is a type body, not the function body, so the `{`/`}` handler uses this
	// to skip the fn-body/end_line work and keep the enclosing signature open.
	sig_anon_brace_depth int = -1
	anon_params          []Binding
	anon_scope           int = -1
	anon_brace_depth     int // brace_depth of the enclosing body when the anon scope was opened
	anon_mark_depth      int // block_scope_marks value so the anon `}` pops it
	// const / global / import
	in_const_block           bool
	const_block_paren_depth  int
	in_global_block          bool
	global_block_paren_depth int
	in_import_group          bool
	import_group_paren_depth int
	// block-scope synthesis state. `prev_scope_was_guard` is set when a guard
	// block (`if x := ... {`) closes, so a following `else {` binds an implicit
	// `err` (mirroring the handler's closed_guard_block). `or {` blocks bind `err`
	// unconditionally via add_implicit_closure_bindings.
	prev_scope_was_guard bool
	// guard_scopes records, per block scope index, whether it opened as a guard
	// (`if x := ... {`), read when the scope closes to seed prev_scope_was_guard.
	guard_scopes map[int]bool
	// anon inline struct/union as a field type: `x struct { a int }`. Its body
	// members are scanned like a transient (nameless) type-decl whose fields
	// still highlight as `field`, without being attributed to the enclosing
	// named struct. Modeled on the anon-fn pattern (`start_anon_sig`).
	in_anon_type           bool
	anon_type_decl_brace   int = -1
	anon_outer_mut_section bool // struct_mut_section saved on entering the anon body
	// anon_synth is the deterministic, position-derived synthetic type name of
	// the active anonymous inline struct/union body (`@anon:<module>:<line>:<col>`,
	// taken from the body-opening `struct`/`union` keyword and qualified by the
	// owning module so a same-position body in another file does not collide). It
	// gives the nameless body an identity the facts table and the resolver can
	// hold its members under, so a member USE like `o.x.a` resolves `a` as a
	// field — including from another file of the same module.
	anon_synth           string
	anon_owner_type_name string        // the enclosing NAMED type (`Outer`)
	anon_owner_field     string        // the field whose type is this anon body (`x`)
	anon_body_members    []MemberFacts // members declared in the active anon body
}

fn (mut b FactBuilder) cur_scope() int {
	if b.scope_stack.len == 0 {
		return 0
	}
	return b.scope_stack[b.scope_stack.len - 1]
}

fn (mut b FactBuilder) push_scope(start_line int, open_col int, brace_mark int) int {
	parent := b.cur_scope()
	idx := b.facts.scopes.len
	b.facts.scopes << Scope{
		parent:     parent
		start_line: start_line
		start_col:  open_col
		end_line:   start_line
		end_col:    open_col
	}
	b.scope_stack << idx
	b.block_scope_marks << brace_mark
	return idx
}

fn (mut b FactBuilder) pop_scope(end_line int, end_col int) {
	if b.scope_stack.len <= 1 {
		return
	}
	idx := b.scope_stack.pop()
	b.block_scope_marks.pop()
	if idx >= 0 && idx < b.facts.scopes.len {
		b.facts.scopes[idx].end_line = end_line
		b.facts.scopes[idx].end_col = end_col
	}
	// A guard block (`if x := ... {`) that just closed makes a following `else {`
	// bind an implicit `err` (see add_implicit_closure_bindings).
	if b.guard_scopes[idx] {
		b.prev_scope_was_guard = true
	} else {
		b.prev_scope_was_guard = false
	}
}

fn (mut b FactBuilder) add_binding(scope_idx int, bind Binding) {
	if scope_idx < 0 || scope_idx >= b.facts.scopes.len {
		return
	}
	if bind.name == '_' || bind.name == '' {
		return
	}
	if bind.name !in b.facts.scopes[scope_idx].bindings {
		b.facts.scopes[scope_idx].bindings[bind.name] = bind
	}
}

@[direct_array_access]
fn (mut b FactBuilder) token_text(tok LexToken) string {
	if tok.line < 0 || tok.line >= b.lines.len {
		return ''
	}
	line := b.lines[tok.line]
	end := if tok.start + tok.len > line.len { line.len } else { tok.start + tok.len }
	if tok.start < 0 || tok.start > line.len || end <= tok.start {
		return ''
	}
	return line[tok.start..end]
}

fn (b &FactBuilder) prev_non_comment(i int) ?LexToken {
	mut j := i - 1
	for j >= 0 {
		if b.tokens[j].kind != .comment {
			return b.tokens[j]
		}
		j--
	}
	return none
}

fn (b &FactBuilder) next_non_comment(i int) ?LexToken {
	mut j := i + 1
	for j < b.tokens.len {
		if b.tokens[j].kind != .comment {
			return b.tokens[j]
		}
		j++
	}
	return none
}

fn (b &FactBuilder) next_non_comment_idx(i int) int {
	mut j := i + 1
	for j < b.tokens.len {
		if b.tokens[j].kind != .comment {
			return j
		}
		j++
	}
	return -1
}

fn (b &FactBuilder) prev_non_comment_idx(i int) int {
	mut j := i - 1
	for j >= 0 {
		if b.tokens[j].kind != .comment {
			return j
		}
		j--
	}
	return -1
}

fn (b &FactBuilder) is_top_level() bool {
	return b.brace_depth == 0 && b.paren_depth == 0 && b.bracket_depth == 0
}
