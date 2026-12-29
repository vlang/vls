module main

// Local, resolution-free facts built from the lexical token stream for the
// semantic-tokens feature. Replaces the line-based collectors (formerly in
// sem_facts.v, folded here): collect_bindings_and_scopes, collect_struct_mut_fields,
// collect_parameter_and_receiver_bindings, collect_for_loop_mut_bindings,
// collect_if_mut_bindings and collect_goto_label_names. See Ferret's report §5.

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
	// `a`/`b` for a higher-order method call, an `err` in an `or`/guard `else`,
	// or the `index` of an array `init:` field) rather than one written in the
	// source's declaration. These are always predefined names the user never
	// declares in source; a user-typed guard variable (`if n := ...`) is NOT
	// synthetic. Synthetic bindings are scope/classification-model entries only:
	// they never surface in identifier occurrence or index content. The
	// semantic-token layer distinguishes them with a dedicated modifier.
	synthetic bool
	// region_start_line/col, region_end_line/col bound the source region inside
	// which a synthetic binding wins over a same-named real binding even when both
	// live in the same scope (a bare higher-order call like `arr.filter(it > 0)`
	// scopes its synthetic `it` to the call's parens, an array `init:` field
	// scopes `index` to its initializer). `region_start_line == -1` (default)
	// means the synthetic has no region restriction and behaves as before.
	region_start_line int = -1
	region_start_col  int
	region_end_line   int
	region_end_col    int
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
	// region_synthetics holds synthetic bindings that only win within their
	// source region (see Binding.region_*). They are kept out of `bindings` so a
	// same-named real binding can live in the map's sole slot, and binding_at
	// consults this list first, preferring a region-matching synthetic over a
	// same-scope real binding.
	region_synthetics []Binding
}

// AnonScopeHeld is the captured data of a fn-typed parameter's anon scope
// (`cb fn (a int) string`) at the moment the enclosing real function's body
// `{` opens. The scope itself is popped (so it is no longer an ancestor of the
// body scope or of later scopes), and this record lets the builder re-attach it
// as a CHILD of the fn body scope, keeping its params classified as
// parameter+declaration on the signature line without leaking them anywhere
// else. `bindings` is a shallow copy of the scope's binding map.
struct AnonScopeHeld {
	start_line int
	start_col  int
mut:
	end_line int
	end_col  int
	bindings map[string]Binding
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
	// decl_positions holds the position key (see `position_key`) of every
	// declaration site the classifier should annotate with the `declaration`
	// modifier: function and method names, receivers, parameters, struct/enum
	// members, const/global names and type names. Local variable declarations are
	// intentionally not included. A packed integer key avoids building a
	// `"line:col"` string for every identifier the classifier visits.
	decl_positions map[i64]bool
	// scope_at_key is a frozen O(1) position -> innermost-scope index built once
	// the facts build completes (see build_scope_index). It maps a token
	// position (see `position_key`) to the index of the innermost scope covering
	// it, so the classifier's per-token `binding_at`/`scope_at` lookups never
	// reverse-walk the scope list. Queries at positions with no exact token
	// (hover/highlight/rename) fall back to the reverse walk in `scope_at`, so
	// behavior is unchanged.
	scope_at_key map[i64]int
}

// ScopeStartKey orders scopes by their opening (start_line, start_col) point for
// build_scope_index's sweep. Sorting by line, then column, then index gives a
// stable push order where a deeper scope (pushed later, larger index) opens last
// among scopes sharing a start point, so it lands on top of the covering stack.
struct ScopeStartKey {
	idx  int
	line int
	col  int
}

// position_key packs a (line, byte column) pair into one integer, so the
// classifier's per-identifier lookups hash an integer instead of allocating and
// hashing a `"line:col"` string.
fn position_key(line int, col int) i64 {
	return (i64(line) << 32) | i64(u32(col))
}

// is_decl_position reports whether the token at byte `col` on `line` is a
// declaration site that the classifier should annotate with `declaration`.
fn (facts &FileFacts) is_decl_position(line int, col int) bool {
	return position_key(line, col) in facts.decl_positions
}

// mark_decl is the single place the builder records a declaration position.
fn (mut facts FileFacts) mark_decl(line int, col int) {
	facts.decl_positions[position_key(line, col)] = true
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
	// Fast path: a frozen position-keyed index built during the facts build. The
	// classifier's hot loop queries only at exact token positions, so it always
	// hits here (O(1)) instead of reverse-walking the scope list. Positions with
	// no exact key (cursor queries for hover/highlight/rename) take the reverse
	// walk below, which is unchanged, so behavior is identical.
	key := position_key(line, col)
	if key in facts.scope_at_key {
		return facts.scope_at_key[key]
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

// region_contains reports whether the point (line,col) falls inside the region of
// a region-scoped synthetic binding.
fn (facts &FileFacts) region_contains(b Binding, line int, col int) bool {
	if b.region_start_line < 0 {
		return false
	}
	if line < b.region_start_line || line > b.region_end_line {
		return false
	}
	if line == b.region_start_line && col < b.region_start_col {
		return false
	}
	if line == b.region_end_line && col > b.region_end_col {
		return false
	}
	return true
}

fn (facts &FileFacts) binding_at(name string, line int, col int) ?Binding {
	if facts.scopes.len == 0 {
		return none
	}
	mut cur := facts.scope_at(line, col)
	for cur >= 0 && cur < facts.scopes.len {
		scope := facts.scopes[cur]
		// Region-scoped synthetics take precedence: a same-scope or outer real
		// binding of the same name must not mask the synthetic inside its region.
		for sb in scope.region_synthetics {
			if sb.name == name && facts.region_contains(sb, line, col) {
				return sb
			}
		}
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

// visible_bindings_at returns the bindings visible at byte column `byte_col` of
// `line`, walking from the innermost covering scope up only the scopes that
// enclose the position. It is the cursor-local view of the facts model: it
// never builds or resolves, and on the warm model it is an O(#visible) indexed
// read off `scope_at` (which is O(1) via `scope_at_key` for exact token
// positions and a shallow reverse walk for arbitrary cursor columns). Bindings
// are deduped by name with the innermost scope winning, and each carries a
// uniform (name, line, column) identity so callers rely on consistent positions.
fn (facts &FileFacts) visible_bindings_at(line int, byte_col int) []LocalBinding {
	mut result := []LocalBinding{}
	if facts.scopes.len == 0 {
		return result
	}
	mut cur := facts.scope_at(line, byte_col)
	mut seen := map[string]bool{}
	for cur >= 0 && cur < facts.scopes.len {
		scope := facts.scopes[cur]
		for sb in scope.region_synthetics {
			if sb.name !in seen && facts.region_contains(sb, line, byte_col) {
				seen[sb.name] = true
				result << LocalBinding{
					name:   sb.name
					line:   sb.decl_line
					column: sb.decl_col
					typ:    sb.typ
				}
			}
		}
		for name, b in scope.bindings {
			if b.decl_line < line || (b.decl_line == line && b.decl_col <= byte_col) {
				if name !in seen {
					seen[name] = true
					result << LocalBinding{
						name:   name
						line:   b.decl_line
						column: b.decl_col
						typ:    b.typ
					}
				}
			}
		}
		cur = facts.scopes[cur].parent
	}
	return result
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
	b.build_scope_index()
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

// The FactBuilder (built by build_file_facts) consumes the lexical token
// stream and produces FileFacts: a scope tree of bindings, struct/enum members,
// function signatures and imports, used by the classifier and the resolver. The
// methods below are grouped by concern but all mutate the single FactBuilder:
//   - scan:  the token-loop driver (run / on_keyword dispatcher / finalize)
//   - ident: identifiers (imports, for-loop bindings, function names)
//   - members: struct/enum/union type members and mut section handling
//   - punct: the punctuation state machine (parens, brackets, lambdas, `:=`)
//   - fn:    function and anonymous-closure signature recognition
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
	fn_receiver_line       int
	fn_receiver_col        int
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
	// anon_sig_scopes tracks every anon signature scope still open on the stack.
	// A fn-typed parameter (`cb fn (a int) string`) opens an anon scope for its
	// TYPE params; when the enclosing real fn's body `{` opens, every such pending
	// scope must be popped there so its params never leak past the signature. A
	// nested fn type (`cb fn (a int) fn (x int) int`) pushes more than one, so a
	// single `anon_scope` is not enough: this list records them all in push order.
	anon_sig_scopes []int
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

// add_region_synthetic registers a synthetic binding that wins only inside its
// source region (binding_at/visible_bindings_at prefer it there over a
// same-scope real binding). It is kept in the scope's `region_synthetics` list
// rather than the `bindings` map, so a real binding of the same name retains the
// map's sole slot and still resolves outside the region.
fn (mut b FactBuilder) add_region_synthetic(scope_idx int, bind Binding) {
	if scope_idx < 0 || scope_idx >= b.facts.scopes.len {
		return
	}
	if bind.name == '_' || bind.name == '' || bind.region_start_line < 0 {
		return
	}
	b.facts.scopes[scope_idx].region_synthetics << bind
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
// missing column dimension by collapsing each line to a single scope. This uses
// an O(scopes + lines) sweep over scope coverage rather than `scope_at`'s
// per-line reverse walk, so it does not contribute a quadratic term of its own.
fn (mut b FactBuilder) finalize() {
	n := b.facts.line_scope.len
	if n == 0 || b.facts.scopes.len == 0 {
		return
	}
	// A scope first covers column 0 of a line on its `start_line` when it opens
	// at column 0, otherwise on `start_line + 1` (from its opening column it
	// covers only to the right, not (line, 0)); it covers through `end_line`.
	// Scopes are laminar, so the set covering (line, 0) is a nesting chain and
	// the innermost is the top of an insertion-ordered stack.
	mut order := []ScopeStartKey{cap: b.facts.scopes.len}
	for s in 0 .. b.facts.scopes.len {
		sc := b.facts.scopes[s]
		cover_line := if sc.start_col == 0 { sc.start_line } else { sc.start_line + 1 }
		order << ScopeStartKey{
			idx:  s
			line: cover_line
			col:  0
		}
	}
	order.sort_with_compare(fn (a &ScopeStartKey, b &ScopeStartKey) int {
		if a.line < b.line {
			return -1
		}
		if a.line > b.line {
			return 1
		}
		// Tie: the deeper scope (larger index) opens last, landing on top.
		if a.idx < b.idx {
			return -1
		}
		if a.idx > b.idx {
			return 1
		}
		return 0
	})
	mut oi := 0
	mut active := []int{}
	for line in 0 .. n {
		for oi < order.len && order[oi].line <= line {
			active << order[oi].idx
			oi++
		}
		for active.len > 0 {
			top := b.facts.scopes[active[active.len - 1]]
			if top.end_line < line {
				active.pop()
			} else {
				break
			}
		}
		if active.len > 0 {
			b.facts.line_scope[line] = active[active.len - 1]
		} else {
			b.facts.line_scope[line] = 0
		}
	}
}

// build_scope_index freezes the column-aware innermost-scope lookup (`scope_at`)
// into an O(1) position-keyed map for every token position, so classify's
// per-token binding lookup never reverse-walks the scope list. It sweeps the
// token stream in document order, maintaining the stack of covering scopes from
// each scope's final start/end span; the innermost scope covering a token is the
// stack top. This is exactly equivalent to `scope_at`'s reverse walk (both are
// the innermost-laminar-scope-covers-point), and it correctly handles the
// backdated fn-body / control-header scopes whose open column precedes where the
// builder pushed them. Queries at positions with no exact token keep the
// reverse-walk fallback in `scope_at`, so no caller changes behaviour.
fn (mut b FactBuilder) build_scope_index() {
	if b.tokens.len == 0 || b.facts.scopes.len == 0 {
		return
	}
	// Scopes sorted by opening point. The builder pushes them in document order,
	// so start positions are non-decreasing; the explicit sort makes the tie
	// handling below exact regardless of array order (deeper scopes open last
	// among those sharing a start point, so they land on top of the stack).
	mut order := []ScopeStartKey{cap: b.facts.scopes.len}
	for s in 0 .. b.facts.scopes.len {
		sc := b.facts.scopes[s]
		order << ScopeStartKey{
			idx:  s
			line: sc.start_line
			col:  sc.start_col
		}
	}
	order.sort_with_compare(fn (a &ScopeStartKey, b &ScopeStartKey) int {
		if a.line < b.line {
			return -1
		}
		if a.line > b.line {
			return 1
		}
		if a.col < b.col {
			return -1
		}
		if a.col > b.col {
			return 1
		}
		// Tie on the opening point: the deeper scope (larger index, pushed later)
		// comes after its parent so it opens last, landing on top of the stack.
		if a.idx < b.idx {
			return -1
		}
		if a.idx > b.idx {
			return 1
		}
		return 0
	})
	mut oi := 0
	mut active := []int{}
	mut keyed := map[i64]int{}
	for t in b.tokens {
		// Push every scope that has opened at or before this token's position.
		for oi < order.len {
			o := order[oi]
			if o.line < t.line || (o.line == t.line && o.col <= t.start) {
				active << o.idx
				oi++
			} else {
				break
			}
		}
		// Pop every scope whose closing span is strictly before this token's
		// position. Scopes are laminar, so a scope whose end passed can only be
		// at the top of the stack (its children have already closed).
		for active.len > 0 {
			last := b.facts.scopes[active[active.len - 1]]
			if last.end_line < t.line || (last.end_line == t.line && last.end_col < t.start) {
				active.pop()
			} else {
				break
			}
		}
		if active.len > 0 {
			keyed[position_key(t.line, t.start)] = active[active.len - 1]
		}
	}
	b.facts.scope_at_key = keyed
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
	// A struct/union/interface field whose name is a V keyword (`struct S { type int }`,
	// `union U { match int }`) lexes as a keyword, so it never reaches
	// `on_identifier`'s field-member path. Route such a keyword at a field-name
	// position into the same member handling so the facts record it as a field,
	// exactly like the enum-value branch above. `mut`/`pub`/`struct`/`union` are
	// the harder cases: each can be a keyword-named FIELD (`struct S { mut int }`
	// — a member literally named `mut`) OR keep its own structural meaning — a
	// `:`/`pub mut:` section label (handled in handle_mut_keyword/handle_pub_keyword
	// below) or an anonymous inline struct/union field TYPE (`x struct { ... }`,
	// where `is_struct_field_name` is false because the preceding `x` was just
	// registered as a field name). So a keyword is a field name here exactly when
	// it sits at a field-name position AND (for `mut`/`pub`) is not a section
	// label, or (for `struct`/`union`) is not the `{`-opening anon-type keyword.
	if b.in_type_decl
		&& b.type_kind in [.struct_, .interface_]
		&& b.brace_depth == b.type_decl_brace + 1 {
		mut keyword_field := false
		if text in ['mut', 'pub'] {
			// A `mut`/`pub` field name has a type after it (`{ mut int }`); a
			// section label is followed by `:` (`mut:`, `pub:`, `pub mut:`). The
			// label forms fall through to the match below which sets
			// struct_mut_section; anything else at a field-name position is a
			// field literally named the keyword.
			n := b.next_non_comment_idx(i)
			is_label := n >= 0 && b.tokens[n].kind == .punct && b.token_text(b.tokens[n]) == ':'
			keyword_field = b.is_struct_field_name(i) && !is_label
		} else if text in ['struct', 'union'] {
			// A keyword-named field has a type after it (`{ union int }`); an
			// anonymous inline field TYPE is the `x struct {`/`x union {` form,
			// where this keyword is followed by `{` and is not a field-name
			// position. The anon form keeps its meaning in the match below
			// (start_anon_type / start_sig_anon_type).
			n := b.next_non_comment_idx(i)
			is_anon_type := n >= 0 && b.tokens[n].kind == .punct && b.token_text(b.tokens[n]) == '{'
			keyword_field = b.is_struct_field_name(i) && !is_anon_type
		} else if b.is_struct_field_name(i) {
			keyword_field = true
		}
		if keyword_field {
			b.handle_type_member(i, tok, text)
			return
		}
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
	// no `.`. The owning file's module qualifies it, so a body at the same
	// `<line>:<col>` in a different file gets a distinct identity and a USE in
	// another file resolves to THIS body. The module name + position is stable
	// across edits that keep the anon keyword on the same line, and is shared
	// by the declaring file's facts and every using file's index.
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
	b.fn_receiver_line = 0
	b.fn_receiver_col = 0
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
	b.anon_sig_scopes << b.anon_scope
	b.anon_mark_depth = b.brace_depth
}

// hold_anon_scope captures the data of one pending fn-type anon scope (its span
// and the parameters already bound into it) so the `{` handler can pop it and
// later re-attach it under the fn body scope. The caller pops the scope from the
// build stack after holding; the captured record is what survives.
fn (b &FactBuilder) hold_anon_scope(idx int) AnonScopeHeld {
	mut held := AnonScopeHeld{}
	if idx >= 0 && idx < b.facts.scopes.len {
		s := b.facts.scopes[idx]
		held = AnonScopeHeld{
			start_line: s.start_line
			start_col:  s.start_col
			end_line:   s.end_line
			end_col:    s.end_col
			bindings:   s.bindings.clone()
		}
	}
	return held
}

// attach_anon_scope appends a new Scope to the fact list (NOT to the active
// scope stack) under `parent`, carrying `held`'s span and bindings. Because it
// is appended last, it has a higher array index than the fn body scope, so
// scope_at returns it as the innermost scope on the signature line (its params
// keep classifying as parameter+declaration) while its span ends at the closing
// `{` and it never leaks into the body or later lines.
fn (mut b FactBuilder) attach_anon_scope(parent int, held AnonScopeHeld) int {
	idx := b.facts.scopes.len
	b.facts.scopes << Scope{
		parent:     parent
		start_line: held.start_line
		start_col:  held.start_col
		end_line:   held.end_line
		end_col:    held.end_col
		bindings:   held.bindings
	}
	return idx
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
	// Arithmetic and comparison operators are deliberately absent: they can
	// legitimately precede a real `fn` mid-file (e.g. the `]!` of a
	// `const ... = [...]!` or the `>` of a `#include <....h>`), so rejecting
	// them would wrongly refuse a real signature.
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
	mut prev_was_dot := false
	mut k := j
	mut last_line := b.tokens[i].line
	for k < b.tokens.len {
		t := b.tokens[k]
		if t.kind == .comment {
			k++
			continue
		}
		txt := b.token_text(t)
		// A single import statement ends at a line/statement boundary: an
		// identifier on a later line than the last path token starts a new
		// top-level statement (`import a.b\nfoo(x)`) and must NOT be folded into
		// the path as another dotted segment. Only an identifier that continues
		// the same module path right after a trailing `.` (the one way V lets a
		// path legitimately span a newline) is kept. A `{` on a later line is a
		// targeted-import body continuation, not a fold, so it is not a boundary.
		if t.line > last_line && t.kind == .identifier && !prev_was_dot {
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
			names, renamed, _ := b.import_names_from(k)
			if mod_alias != '' && mod_path != '' {
				b.facts.imports[mod_alias] = ImportFact{
					module_path: mod_path
					names:       names
					renamed:     renamed
				}
			}
			return
		}
		if t.kind == .punct && txt == '.' {
			prev_was_dot = true
			k++
			continue
		}
		if t.kind == .keyword && txt == 'as' {
			saw_as = true
			prev_was_dot = false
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
			prev_was_dot = false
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

// import_names_from parses a targeted-import body `{ name, export as local }`
// whose `{` is the token at index `start`, and returns the bare (local) names,
// the map of renamed bare name -> module export label, and the index just past
// the closing `}`. A `B as C` rename yields a bare name `C` (what the source
// uses) plus `renamed['C'] = 'B'`, so the resolver can type it from the
// module's exported `B`. V only allows targeted imports to name real exports,
// so the resolver confirms a bare name against the module's public completions
// before using it. The body may span several lines (`import os {\n x\n y\n }`),
// so iteration is bounded by the closing `}` (returned on) or end of tokens,
// never by a single line.
fn (b &FactBuilder) import_names_from(start int) ([]string, map[string]string, int) {
	mut names := []string{}
	mut renamed := map[string]string{}
	mut nk := start + 1
	mut export := ''
	mut local := ''
	mut renamed_item := false
	mut await_local := false
	for nk < b.tokens.len {
		nt := b.tokens[nk]
		ntxt := b.token_text(nt)
		if nt.kind == .comment {
			nk++
			continue
		}
		if nt.kind == .punct && ntxt == '}' {
			if export != '' {
				names << local
				if renamed_item {
					renamed[local] = export
				}
			}
			return names, renamed, nk + 1
		}
		if nt.kind == .punct && ntxt == ',' {
			if export != '' {
				names << local
				if renamed_item {
					renamed[local] = export
				}
			}
			export = ''
			local = ''
			renamed_item = false
			await_local = false
			nk++
			continue
		}
		if nt.kind == .keyword && ntxt == 'as' {
			renamed_item = true
			await_local = true
			nk++
			continue
		}
		if nt.kind == .identifier {
			if await_local {
				local = ntxt
				await_local = false
			} else if export == '' {
				export = ntxt
				local = ntxt
			} else {
				// A space-separated next item (no comma, not a rename): a bare
				// identifier after a completed name starts a new targeted item.
				names << local
				if renamed_item {
					renamed[local] = export
				}
				export = ntxt
				local = ntxt
				renamed_item = false
			}
		}
		nk++
	}
	if export != '' {
		names << local
		if renamed_item {
			renamed[local] = export
		}
	}
	return names, renamed, nk
}

fn (mut b FactBuilder) on_identifier(i int, tok LexToken, text string) {
	// 0b) A signature-owned anonymous inline struct/union body
	// (`fn read_point(p struct { x int }) int`): while `in_fn_sig` is still true
	// its param handler would read a body identifier at a field-name position as
	// a parameter type. Checked before the fn-signature path so each member is
	// recorded as an anon `field` and the body's `{`/`}` stay the signature-inline
	// type body (sig_anon_brace_depth) rather than the function body.
	if b.sig_anon_brace_depth >= 0 && b.brace_depth == b.sig_anon_brace_depth + 1 {
		b.handle_sig_anon_member(i, tok, text)
		return
	}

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
	if (b.in_type_decl && b.type_kind != .alias_ && b.brace_depth == b.type_decl_brace + 1)
		|| (b.in_anon_type && b.brace_depth == b.anon_type_decl_brace + 1) {
		b.handle_type_member(i, tok, text)
		return
	}

	// 5) import group line: `import ( name ... )` style - record module path
	if b.in_import_group && b.paren_depth == b.import_group_paren_depth + 1 {
		b.handle_import_group_identifier(i, tok, text)
		return
	}

	// 5.5) array-literal `init:` field: synthesize the implicit loop binding the
	// compiler injects into the initializer expression. `index` is bound to the
	// current element index, so uses inside `[]T{init: ...}` resolve to a
	// synthetic local (never occurrences, never declarations).
	b.maybe_add_array_init_bindings(i, tok)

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

fn (mut b FactBuilder) handle_import_group_identifier(i int, tok LexToken, _text string) {
	// Inside `import ( ... )` each line is a module path like `os` or `net.http`
	// or `net.http as nh`, optionally with a targeted `{ name }` body. We record
	// on the alias token (last ident, or the one after `as`). Only the first
	// identifier token on a group line drives parsing; the rest of the line
	// (a second `module { name }` on the same line) is consumed by the loop
	// below so the duplicate handler calls fall through.
	line := tok.line
	prev := b.prev_non_comment(i) or { LexToken{} }
	if prev.line == line {
		return
	}
	mut j := i
	for j < b.tokens.len && b.tokens[j].line == line {
		tt := b.tokens[j]
		if tt.kind == .comment {
			j++
			continue
		}
		ttxt := b.token_text(tt)
		if tt.kind == .keyword && ttxt == 'import' {
			j++
			continue
		}
		if tt.kind == .punct && (ttxt == '(' || ttxt == ')' || ttxt == ',') {
			j++
			continue
		}
		// Module path: idents separated by dots, optional `as alias`.
		mut parts := []string{}
		mut alias := ''
		mut saw_as := false
		for j < b.tokens.len && b.tokens[j].line == line {
			t := b.tokens[j]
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
		if parts.len == 0 {
			break
		}
		mod_path := parts.join('.')
		mod_alias := if alias != '' { alias } else { parts[parts.len - 1] }
		if j < b.tokens.len && b.tokens[j].line == line
			&& b.tokens[j].kind == .punct && b.token_text(b.tokens[j]) == '{' {
			names, renamed, after := b.import_names_from(j)
			b.facts.imports[mod_alias] = ImportFact{
				module_path: mod_path
				names:       names
				renamed:     renamed
			}
			j = after
			continue
		}
		b.facts.imports[mod_alias] = ImportFact{ module_path: mod_path }
	}
}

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
		// `pub:`/`pub mut:` are section labels and stop here; a `pub` followed by
		// a type token is a field literally named `pub` (`struct S { pub int }`)
		// and continues to the member match below.
		if next := b.next_non_comment(i) {
			ntxt := b.token_text(next)
			if next.kind == .punct && ntxt == ':' {
				return
			}
			if next.kind == .keyword && ntxt == 'mut' {
				return
			}
		}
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

// handle_sig_anon_member records a field declaration inside a signature-owned
// anonymous inline struct/union body (`fn read_point(p struct { x int }) int`).
// Such a `struct { ... }` type body has no owning type name to index its members
// under, and `in_anon_type` is off (that mode belongs to a field's anon body in a
// named struct), so the body opens at `sig_anon_brace_depth`. The classifier needs
// the body's identifiers at field-name positions to highlight as `field`, never
// `type`, so each is appended to the flat `anon_members` list (the source the
// classifier's member_at reads) with the same field-name/type disambiguation and
// embedded-type detection as a named body. Unlike add_anon_member it does not push
// to anon_body_members: there is no owning anon body to finalize, so accumulating
// there would only leak.
fn (mut b FactBuilder) handle_sig_anon_member(i int, tok LexToken, text string) {
	if b.is_section_label_name(i, text) {
		return
	}
	if b.is_struct_field_name(i) {
		embedded := b.is_embedded_type_member(i, text)
		b.facts.anon_members << MemberFacts{
			name:     text
			mutable:  b.struct_mut_section
			embedded: embedded
			line:     tok.line
			col:      tok.start
		}
		b.field_name_line = tok.line
		b.field_name_col = tok.start
		b.facts.mark_decl(tok.line, tok.start)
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
	if text == '' || !is_up_alpha_byte(text[0]) {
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
	if text == '' || !is_up_alpha_byte(text[0]) {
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
			// A bare higher-order method call (`arr.filter(it...)`, `arr.sorted(a > b)`)
			// gives its argument scope an implicit binding, mirroring the document
			// heuristic implicit_call_bindings: `it` for `.map/.filter/.all/.any/.count`,
			// `a`/`b` for `.sort/.sorted`, marked synthetic and region-scoped to the
			// call's parens (see add_implicit_call_bindings).
			b.add_implicit_call_bindings(i)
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
			// Captured data of pending fn-type anon scopes (see re-parent below).
			mut anon_reparent := []AnonScopeHeld{}
			if b.in_anon_sig {
				if !b.in_fn_sig {
					// anonymous fn literal body: reuse the anon scope as the body
					// scope (already on the stack); do not pop it here.
					anon_body = true
				} else {
					// A fn-typed parameter's anon scope (`cb fn (a int) string`)
					// was pushed when the `fn` was seen and its params bound as
					// they were collected, but it is a TYPE scope, not a body.
					// This `{` is the enclosing real fn's body. Each pending type
					// scope must end here (at this `{`) and must NOT be an ancestor
					// of the fn body scope or of any later function's scope, or its
					// params would leak past the signature into the body and into
					// later fns. Save their spans/bindings, then pop them; after the
					// fn body scope is pushed below they are re-attached as its
					// children (see the re-parent block) so the params still
					// classify as parameter+declaration on the signature line.
					for n := b.anon_sig_scopes.len - 1; n >= 0; n-- {
						mut held := b.hold_anon_scope(b.anon_sig_scopes[n])
						// The type scope ends at this very `{` so it never covers the fn
						// body or any later line.
						held.end_line = tok.line
						held.end_col = tok.start
						anon_reparent << held
						b.pop_scope(tok.line, tok.start)
					}
				}
				b.in_anon_sig = false
				b.anon_sig_paren_seen = false
				b.anon_scope = -1
				b.anon_sig_scopes.clear()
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
						decl_line: b.fn_receiver_line
						decl_col:  b.fn_receiver_col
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
					// (no header keyword, or an `or`/`else`) starts at the `{` as before. The
					// bare-block branch also synthesizes the block's implicit `err`
					// for `or { }`/guard `else { }`.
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
			// Re-attach the popped fn-type anon scopes as children of the fn body
			// scope (the capture lives at the top of this `{` branch). attach_
			// anon_scope appends each to the fact list after the body scope, so it
			// has a higher array index: scope_at returns it as the innermost scope
			// on the signature line (its params still classify as parameter+
			// declaration), while its span ends at this `{` and it is not on the
			// active scope stack, so it never becomes an ancestor that leaks its
			// params into the body or into later functions.
			if anon_reparent.len > 0 && b.fn_body_scope >= 0 {
				mut parent := b.fn_body_scope
				// anon_reparent holds the scopes in pop (inner-first) order; rebuild
				// outer-first so nesting follows the original structure, leaving the
				// innermost deepest (highest index).
				for n := anon_reparent.len - 1; n >= 0; n-- {
					parent = b.attach_anon_scope(parent, anon_reparent[n])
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
		// if true {, for true {-style: prev is a literal keyword; look back for control keyword.
		if ptxt in ['true', 'false', 'none', 'nil'] {
			return b.header_has_control_keyword(i)
		}
		return false
	}
	// identifier/number before '{': could be if cond { / for x in arr { or struct literal Foo{.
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

// (Removed) find_trailing_closure_method used to synthesize `a`/`b`/`it` for a
// `.method(...) { ... }` trailing block (`x.sort(a, b) { ... }`). That trailing
// form is not valid V in the supported compiler (`.sort`/`.sorted` take a bare
// comparison argument like `a > b`, not a paren pair plus block), and it has been
// superseded by the region-scoped bare-call synthetics in
// add_implicit_call_bindings. The function is kept deleted; header_is_or /
// header_is_else below handle the only valid implicit block bindings (`err`).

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

// add_implicit_call_bindings synthesizes the implicit-binding names that a bare
// higher-order method call opened by the `(` at token `open_idx` gives its
// arguments, marking them synthetic. It mirrors handlers.v implicit_call_bindings:
// scan back from the `(` for `.method`, and if `method` is one of the implied
// higher-order methods, bind its names as region-scoped synthetics confined to the
// call's `(...)`. Scoping to the call's parens means the synthetic `it`/`a`/`b`
// (a) always wins inside the call even when an outer real local of the same name
// exists, and (b) does not leak past the call, so a later `println(it)` resolves
// back to the outer real variable (or no binding).
fn (mut b FactBuilder) add_implicit_call_bindings(open_idx int) {
	// The identifier immediately before the `(` is the callee; it must be a
	// method (preceded by a `.`), not a bare function or a declaration.
	method_idx := b.prev_non_comment_idx(open_idx)
	if method_idx < 0 || b.tokens[method_idx].kind != .identifier {
		return
	}
	dot_idx := b.prev_non_comment_idx(method_idx)
	if dot_idx < 0 || b.tokens[dot_idx].kind != .punct || b.token_text(b.tokens[dot_idx]) != '.' {
		return
	}
	method := b.token_text(b.tokens[method_idx])
	names := implied_method_bindings[method] or { return }
	if names.len == 0 {
		return
	}
	mt := b.tokens[method_idx]
	// Compute the call region `( ... )` so the synthetics win only there.
	close_idx := b.matching_close_paren_idx(open_idx)
	open_tok := b.tokens[open_idx]
	close_tok := if close_idx >= 0 { b.tokens[close_idx] } else { open_tok }
	scope_idx := b.cur_scope()
	for name in names {
		b.add_region_synthetic(scope_idx, Binding{
			name:              name
			kind:              .local
			mutable:           false
			decl_line:         mt.line
			decl_col:          mt.start
			synthetic:         true
			region_start_line: open_tok.line
			region_start_col:  open_tok.start
			region_end_line:   close_tok.line
			region_end_col:    close_tok.start + close_tok.len
		})
	}
}

// matching_close_paren_idx returns the token index of the `)` that closes the
// `(` at `open_idx`, scanning the full (pre-lexed) token list forward with naive
// paren-depth counting, or -1 if no match is found.
fn (b &FactBuilder) matching_close_paren_idx(open_idx int) int {
	mut depth := 0
	for j := open_idx; j < b.tokens.len; j++ {
		t := b.tokens[j]
		if t.kind != .punct {
			continue
		}
		txt := b.token_text(t)
		if txt == '(' {
			depth++
		} else if txt == ')' {
			depth--
			if depth == 0 {
				return j
			}
		}
	}
	return -1
}

// maybe_add_array_init_bindings synthesizes the implicit loop binding that an
// array-literal `init:` field (`[]i32{len: n, init: index + 1}`) gives its
// initializer expression. The compiler binds `index` to the current element
// index while filling the array; so do we. It is a scope/classification-only
// synthetic local, exactly like the closure `it`/`err` synthetics, and never
// surfaces as an occurrence or declaration. The identifier `init` is recognized
// as the field key only when it is followed by a `:` whose next token is not `=`
// (excluding `init :=` local declarations) after a `{` or `,` (a field-key
// position, not an `init()` call).
fn (mut b FactBuilder) maybe_add_array_init_bindings(i int, tok LexToken) {
	if b.token_text(tok) != 'init' {
		return
	}
	colon := b.next_non_comment_idx(i)
	if colon < 0 || colon >= b.tokens.len || b.tokens[colon].kind != .punct
		|| b.token_text(b.tokens[colon]) != ':' {
		return
	}
	// `init :=` is a local declaration (or the value `=`) — not an array field.
	after := b.next_non_comment_idx(colon)
	if after >= 0 && after < b.tokens.len && b.tokens[after].kind == .punct
		&& b.token_text(b.tokens[after]) == '=' {
		return
	}
	// Field-key position: previous token opened the literal or a field list.
	prev := b.prev_non_comment_idx(i)
	if prev < 0 || prev >= b.tokens.len || b.tokens[prev].kind != .punct
		|| b.token_text(b.tokens[prev]) !in ['{', ','] {
		return
	}
	// The `index` synthetic is confined to the `init:` initializer expression,
	// which runs from the token after the `:` up to the closing `}` or the next
	// field separator (`,` / `;`) at brace-depth 0.
	start_tok := b.tokens[after]
	end_idx := b.init_expr_end_idx(after)
	end_tok := b.tokens[end_idx]
	scope_idx := b.cur_scope()
	b.add_region_synthetic(scope_idx, Binding{
		name:              'index'
		kind:              .local
		mutable:           false
		decl_line:         tok.line
		decl_col:          tok.start
		synthetic:         true
		region_start_line: start_tok.line
		region_start_col:  start_tok.start
		region_end_line:   end_tok.line
		region_end_col:    end_tok.start + end_tok.len
	})
}

// init_expr_end_idx returns the token index just before the end of an array
// `init:` initializer expression beginning at `from_idx`: the last token before
// the initializer is closed by the literal's `}` or a field separator (`,`/`;`)
// at brace-depth 0. Nested `(...)`, `[...]` and `{...}` are skipped.
fn (b &FactBuilder) init_expr_end_idx(from_idx int) int {
	mut round := 0
	mut square := 0
	mut curly := 0
	mut end := from_idx
	for j := from_idx; j < b.tokens.len; j++ {
		t := b.tokens[j]
		if t.kind != .punct {
			end = j
			continue
		}
		txt := b.token_text(t)
		match txt {
			'(' {
				round++
				end = j
			}
			')' {
				if round > 0 {
					round--
				}
				end = j
			}
			'[' {
				square++
				end = j
			}
			']' {
				if square > 0 {
					square--
				}
				end = j
			}
			'{' {
				curly++
				end = j
			}
			'}' {
				if curly > 0 {
					curly--
					end = j
				} else {
					// the array literal's own closing brace ends the init expr
					return end
				}
			}
			',', ';' {
				if round == 0 && square == 0 && curly == 0 {
					return end
				}
				end = j
			}
			else {
				end = j
			}
		}
	}
	return end
}

// add_implicit_closure_bindings synthesizes bindings into the block scope opened
// at `brace_idx` that the source never declares but which the language makes
// available inside that block, mirroring the document heuristics (a
// `closed_guard_block` in handlers.v):
//   - `err` for `or { ... }` and for `else { ... }` that follows a closed guard.
// The names are marked synthetic so the semantic-token layer can use a dedicated
// modifier and so identifiers that really redeclare them win.
fn (mut b FactBuilder) add_implicit_closure_bindings(brace_idx int, scope_idx int) {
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
			// The lexer emits `:=` as `:` then `=` (two punct tokens), so a single
			// `':='` token never appears; next_is_assign recognizes both forms.
			if n.kind == .punct && ntxt in [':', ':='] && b.next_is_assign(j) {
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
				// A typed-array element type can be module-qualified
				// (`[]geom.Point{...}`). Consume the full dotted name so the
				// loop element's receiver resolves against `geom.Point`, not
				// just the `geom` module segment, mirroring how fn_param_type_after
				// / import handling consume `.ident` segments.
				mut name := txt
				mut jj := j
				mut l := 0
				for jj + 1 < brace_idx && jj + 1 < b.tokens.len && l < 20 {
					dt := b.tokens[jj + 1]
					if dt.kind == .punct && b.token_text(dt) == '.' {
						still := jj + 2
						if still < brace_idx && still < b.tokens.len
							&& b.tokens[still].kind == .identifier {
							name += '.' + b.token_text(b.tokens[still])
							jj = still
							l++
							continue
						}
					}
					break
				}
				return name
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
	// `err`. The guard name is bound into the block scope, but with `synthetic`
	// unset: unlike the predefined closure names (`it`/`a`/`b`/`err`/`index`),
	// the guard variable is user-typed, so it is a real (read-/mutable) local
	// binding, not a synthesized one.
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
		b.fn_receiver_line = tok.line
		b.fn_receiver_col = tok.start
		b.facts.mark_decl(tok.line, tok.start)
		return
	}
	if prev.kind == .keyword && ptxt in ['mut', 'shared'] {
		// mut name Type
		b.fn_receiver_name = text
		b.fn_receiver_mut = true
		b.fn_receiver_line = tok.line
		b.fn_receiver_col = tok.start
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
		// A function-type parameter list may hold bare (anonymous) types with no
		// name: `type Cb = fn (voidptr, string)`, `fn (Node[int], string)`, or
		// `fn (geom.Point, string)`. A bare type sits in name position and is
		// *not* followed by a separate type (its generic-args and module-qualifier
		// segments belong to the type), whereas a real parameter name is always
		// followed by its type. Binding such a bare type as a parameter name makes
		// `sem_classify` upgrade it from a `type` to a `parameter` (C10). Skip
		// binding when there is no name to bind.
		if b.is_bare_anon_type(i) {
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

// is_bare_anon_type reports whether the identifier at `i`, already known to sit
// in name position inside an anonymous/function-type parameter group, is in fact
// a bare (anonymous) parameter TYPE rather than a named parameter. It consumes
// the identifier as the root of a type expression -- optional module-qualified
// `.ident` segments (`geom.Point`) and `[...]` generic-args groups
// (`Node[int]`, `map[string]int`) -- and returns true only if that whole
// expression is then followed by the enclosing group's `,`/`)` delimiter. A real
// parameter name is always followed by its type, so a trailing type token (an
// identifier, a keyword, a sigil, another `[`) means `i` was a name, not a type.
fn (b &FactBuilder) is_bare_anon_type(i int) bool {
	mut j := i + 1
	mut limit := 0
	for j < b.tokens.len && limit < 20 {
		t := b.tokens[j]
		if t.kind == .comment {
			j++
			limit++
			continue
		}
		txt := b.token_text(t)
		if t.kind != .punct {
			break
		}
		if txt == '.' {
			// Module qualifier: `geom.Point`. Skip the `.` and the following
			// identifier as part of this same type.
			if j + 1 < b.tokens.len && b.tokens[j + 1].kind == .identifier {
				j += 2
				limit++
				continue
			}
			break
		}
		if txt == '[' {
			// Generic-args group: `Node[int]`. The whole group belongs to the type.
			j = b.skip_until_bracket_close(j)
			limit++
			continue
		}
		// Any other punct (`&`, `?`, `!`, `{`, ...) is a type token that follows
		// a name; a bare type's own trailing delimiter has not been seen yet.
		break
	}
	// A `,` or `)` right after the consumed type expression means the identifier
	// was the whole (bare) parameter type -- there is no parameter name to bind.
	// `j` already points one past the consumed expression (past any comments).
	if j >= b.tokens.len {
		return false
	}
	nxt := b.tokens[j]
	return nxt.kind == .punct && b.token_text(nxt) in [',', ')']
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
//
// A `ident {` initializer is always a struct/union literal, so its identifier
// is returned as the type unconditionally. A `ident (` initializer is only a
// type when `ident` is a known type in this file (a declared type or a V
// primitive); otherwise it is a plain function call, and returning the function
// name as the local's type would make a later `x.field` resolve as a member of
// a bogus function-name type. For that call form the type is left unknown.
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
				if k2.kind == .punct {
					if ktxt == '{' {
						return txt
					}
					if ktxt == '(' && b.is_known_constructor_type(txt) {
						return txt
					}
					break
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

// is_known_constructor_type reports whether `name` is a type this file would
// construct with `name(...)`: a V primitive or a type declared in this file.
// It deliberately does not cover imported or cross-module types; erring on the
// unknown side (leaving the local's type empty) is safer than mis-deriving the
// type as the name of a function call like `x := handler()`.
fn (b &FactBuilder) is_known_constructor_type(name string) bool {
	if name in [
		'int'
		'i8'
		'i16'
		'i32'
		'i64'
		'i128'
		'u8'
		'u16'
		'u32'
		'u64'
		'u128'
		'byte'
		'rune'
		'f32'
		'f64'
		'string'
		'bool'
		'any'
		'voidptr'
		'byteptr'
		'charptr'
		'isize'
		'usize'
	] {
		return true
	}
	for t in b.facts.types {
		if t.name == name {
			return true
		}
	}
	return false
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
