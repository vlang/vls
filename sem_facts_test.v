module main

import os

fn facts_tokens(content string) ([]string, []LexToken) {
	lines := content.split_into_lines()
	tokens, _ := lex_v_source(content)
	return lines, tokens
}

fn test_build_file_facts_module_and_imports() {
	content := 'module mymod\n\nimport os\nimport net.http as nh\nimport time { now, utc }\n'
	lines, tokens := facts_tokens(content)
	facts := build_file_facts(lines, tokens)
	assert facts.module_name == 'mymod'
	assert 'os' in facts.imports
	assert facts.imports['os'].module_path == 'os'
	assert 'nh' in facts.imports
	assert facts.imports['nh'].module_path == 'net.http'
	assert 'time' in facts.imports
	assert facts.imports['time'].module_path == 'time'
	assert 'now' in facts.imports['time'].names
	assert 'utc' in facts.imports['time'].names
}

// A single `import a.b` must not fold a following identifier-led top-level line
// into its module path. Before the fix the single-import terminator only broke on
// a declaration keyword, so `import a.b\nfoo(x)` recorded a bogus `a.b.foo` import.
// A newline is a strong statement boundary for a single import in V; the only line
// it may legitimately span is one that continues the dotted path right around a `.`.
fn test_build_file_facts_single_import_does_not_fold_next_line() {
	// Plain top-level call on the next line stays out of the import path.
	facts := sem_facts_for('import a.b\nfoo(x)\n')
	assert 'a.b' in facts.imports.values().map(it.module_path), 'import a.b recorded'
	assert 'b' in facts.imports, 'import alias is the last path segment'
	assert facts.imports['b'].module_path == 'a.b', 'module path is exactly a.b, not a.b.foo'
	// The following identifier-led declaration must not become part of any import.
	for _, fact in facts.imports {
		assert 'foo' !in fact.module_path.split('.'), 'next-line identifier must not fold into the path'
	}

	// Keyword-led top-level lines were already a boundary.
	facts2 := sem_facts_for('import x.y\nstruct S {}\n')
	assert 'y' in facts2.imports && facts2.imports['y'].module_path == 'x.y', 'x.y import intact before struct'

	// A genuine dotted-path continuation across a newline still works.
	facts3 := sem_facts_for('import foo\n.bar\n')
	assert 'bar' in facts3.imports && facts3.imports['bar'].module_path == 'foo.bar', 'trailing-dot continuation keeps foo.bar, got ${facts3.imports['bar'].module_path}'
	facts4 := sem_facts_for('import foo.\nbar\n')
	assert 'bar' in facts4.imports && facts4.imports['bar'].module_path == 'foo.bar', 'dot-then-newline continuation keeps foo.bar, got ${facts4.imports['bar'].module_path}'

	// Normal single-line imports (plain, dotted-as, targeted) are unaffected.
	facts5 := sem_facts_for('import os\nimport net.http as nh\nimport time { now, utc }\n')
	assert facts5.imports['os'].module_path == 'os'
	assert facts5.imports['nh'].module_path == 'net.http'
	assert facts5.imports['time'].module_path == 'time'
	assert 'now' in facts5.imports['time'].names && 'utc' in facts5.imports['time'].names

	// A targeted-import body opening on the next line is a continuation, not a
	// fold terminator: `import m\n{ x }` still binds x to m.
	facts6 := sem_facts_for('import m\n{ x, y }\n')
	assert 'm' in facts6.imports && facts6.imports['m'].module_path == 'm'
	assert 'x' in facts6.imports['m'].names && 'y' in facts6.imports['m'].names, 'targeted import brace on the next line still binds its names'
}

fn test_build_file_facts_scopes_and_shadowing() {
	content := 'fn main() {\n\tx := 1\n\tif true {\n\t\tx := 2\n\t\ty := x\n\t}\n\tz := x\n}\n'
	lines, tokens := facts_tokens(content)
	facts := build_file_facts(lines, tokens)
	outer := facts.binding_at('x', 1, 1) or {
		assert false, 'outer x missing'
		return
	}
	assert outer.decl_line == 1
	assert outer.kind == .local
	inner := facts.binding_at('x', 3, 2) or {
		assert false, 'inner x missing'
		return
	}
	assert inner.decl_line == 3
	assert inner.decl_line != outer.decl_line
	inner_y := facts.binding_at('y', 4, 2) or {
		assert false, 'inner y missing'
		return
	}
	assert inner_y.decl_line == 4
	if _ := facts.binding_at('y', 6, 1) {
		assert false, 'y should not be visible after block'
	}
	after := facts.binding_at('x', 6, 7) or {
		assert false, 'outer x not visible after block'
		return
	}
	assert after.decl_line == 1
}

// A block that opens and closes on one line hosts both an outer and an inner
// binding at different columns on that line. scope_at must pick the scope by
// column: the `x` used in the `if` condition (before the inner `{`) is the
// outer one, while the `x` body use (after the inner `{`) is the inner one.
fn test_build_file_facts_column_aware_same_line_shadowing() {
	content := 'fn main() {\n\tx := 0; if x > 3 { x := 5 }; use(x)\n}\n'
	lines, tokens := facts_tokens(content)
	facts := build_file_facts(lines, tokens)
	// line 1: "\tx := 0; if x > 3 { x := 5 }; use(x)"
	// outer `x := 0` at col 1; `if` at col 9; condition `x` at col 12; inner `{`
	// at col 18; inner `x := 5` at col 20; closing `}` at col 27; `x` in `use(x)`
	// at col 34.
	cond := facts.binding_at('x', 1, 12) or {
		assert false, 'condition x missing'
		return
	}
	assert cond.decl_col == 1, 'condition x is the outer binding'
	inner := facts.binding_at('x', 1, 20) or {
		assert false, 'inner block x missing'
		return
	}
	assert inner.decl_col == 20, 'body x is the inner binding'
	// After the closing `}` (col >= 27) the outer `x` is visible again.
	after := facts.binding_at('x', 1, 34) or {
		assert false, 'x after block missing'
		return
	}
	assert after.decl_col == 1, 'x after block reverts to the outer binding'
}

fn test_build_file_facts_fn_params_and_receiver() {
	content := 'struct App {\n\tx int\n}\n\nfn (mut app App) run(mut value int, name string) int {\n\treturn value\n}\n'
	lines, tokens := facts_tokens(content)
	facts := build_file_facts(lines, tokens)
	assert facts.functions.len >= 1
	mut found := false
	for f in facts.functions {
		if f.name == 'run' {
			found = true
			assert f.receiver_type == 'App'
			assert f.params.any(it.name == 'value' && it.mutable)
			assert f.params.any(it.name == 'name' && !it.mutable)
		}
	}
	assert found, 'run function not found'
	rec := facts.binding_at('app', 5, 1) or {
		assert false, 'receiver not visible in body'
		return
	}
	assert rec.kind == .receiver
	// The receiver binding records its real declaration position (the `app` in
	// `fn (mut app App)` on line 4 at byte column 8), not a hardcoded 0.
	assert rec.decl_line == 4, 'receiver decl is on the signature line'
	assert rec.decl_col == 8, 'receiver decl col is the name position, not 0'
	assert rec.mutable
	param := facts.binding_at('value', 5, 8) or {
		assert false, 'param not visible in body'
		return
	}
	assert param.kind == .parameter
	assert param.mutable
}

// An inline struct used as a function-signature PARAMETER type carries a body
// `{` that is not the function body. FunctionFacts.end_line must come from the
// real function body `{` (and its `}`), not from the inline struct's `{`.
fn test_build_file_facts_inline_struct_param_fn_end_line() {
	content := 'fn main() {\n\tuse(p)\n}\n\nfn handle(p struct {\n\tx int\n\ty string\n}) bool {\n\treturn p.x > 0\n}\n'
	lines, tokens := facts_tokens(content)
	facts := build_file_facts(lines, tokens)
	mut h := ?FunctionFacts(none)
	for f in facts.functions {
		if f.name == 'handle' { h = f }
	}
	mut handle := h or {
		assert false, 'handle function facts missing'
		return
	}
	// The `fn handle(...) bool {` line is index 4; the real body spans to the
	// closing `}` on the last line (index 9). end_line must be the body close, not
	// the inline struct `{` line (index 4's `{` after `struct`).
	assert handle.start_line == 4, 'handle start is the fn keyword line'
	assert handle.end_line == 9, 'end_line is the real body close, not the struct {'
	// The param `p` is a real parameter, visible in the body.
	p := facts.binding_at('p', 8, 2) or {
		assert false, 'param p missing in body'
		return
	}
	assert p.kind == .parameter
}

fn test_build_file_facts_struct_mut_section_scoping() {
	content := 'struct Foo {\n\ta int\nmut:\n\tb int\npub mut:\n\tc int\n}\n\nfn main() {\n\tmut x := 0\n\tx = 1\n}\n'
	lines, tokens := facts_tokens(content)
	facts := build_file_facts(lines, tokens)
	mut foo := ?TypeFacts(none)
	for t in facts.types {
		if t.name == 'Foo' { foo = t }
	}
	tf := foo or {
		assert false, 'Foo type not found'
		return
	}
	mut a_mut := false
	mut b_mut := false
	mut c_mut := false
	for m in tf.members {
		if m.name == 'a' { a_mut = m.mutable }
		if m.name == 'b' { b_mut = m.mutable }
		if m.name == 'c' { c_mut = m.mutable }
	}
	assert a_mut == false
	assert b_mut == true
	assert c_mut == true
	bind := facts.binding_at('x', 10, 1) or {
		assert false, 'local x missing'
		return
	}
	assert bind.mutable == true
	if _ := facts.binding_at('b', 9, 0) {
		assert false, 'struct field b leaked as binding'
	}
}

// FactBuilder synthesizes bindings the source never declares but the language
// makes available: `it` for a `.map/.filter/.all/.any/.count` chain, `a`/`b` for
// `.sort/.sorted`, `err` for `or { }` and for `else { }` after a closed guard,
// and the `x` of an `if x := ... {` guard. Each is a scope-only entry (never an
// identifier/index member); the predefined closure names carry `synthetic`, while
// the user-typed guard `x` does not.
fn test_build_file_facts_synthesizes_implicit_bindings() {
	content := 'fn main() {\n\tnums := [3, 1, 2]\n\tsorted := nums.sorted(a > b)\n\tcount := nums.filter(it > 0).len\n\tread := os.read_file("f") or { eprintln(err)\n\t\t""\n\t}\n\tif v := check() { println(v)\n\t} else { println(err) }\n}\n'
	lines, tokens := facts_tokens(content)
	facts := build_file_facts(lines, tokens)
	// `nums.sorted(a > b)` binds `a`/`b` as synthetic comparator operands region-
	// scoped to the call's parens; their uses inside the call resolve to `a`/`b`.
	// Line 2 is `\tsorted := nums.sorted(a > b)` (a at col 23, b at col 26).
	a := facts.binding_at('a', 2, 23) or {
		assert false, 'sorted a binding missing'
		return
	}
	assert a.kind == .local && a.synthetic, 'a is a synthetic local'
	assert !a.mutable
	b_ := facts.binding_at('b', 2, 26) or {
		assert false, 'sorted b binding missing'
		return
	}
	assert b_.synthetic
	// `or { ... }` binds `err` into its block.
	err := facts.binding_at('err', 4, 41) or {
		assert false, 'or block err missing'
		return
	}
	assert err.kind == .local && err.synthetic, 'err is a synthetic local'
	// `if v := ... { ... } else { ... }`: the guard binds a user-typed local v
	// (NOT synthetic), and the else binds the synthetic err.
	v := facts.binding_at('v', 7, 4) or {
		assert false, 'guard v binding missing'
		return
	}
	assert v.kind == .local && !v.synthetic, 'guard v is a real (non-synthetic) local'
	else_err := facts.binding_at('err', 8, 18) or {
		assert false, 'guard else err missing'
		return
	}
	assert else_err.synthetic, 'guard else err is a synthetic local'
}

// An array-literal `init:` field ([]T{len: n, init: ...}) gives its
// initializer expression the implicit loop binding `index`, which the
// source never declares. It must be a scope-only synthetic local, exactly
// like the closure `it`/`err` synthetics. Uses of `index` inside the init
// expression resolve to it and carry the `synthetic` token modifier. `it` is
// intentionally not bound (that name is left to the closure heuristics alone),
// and an `init :=` local declaration and `fn init()` must not synthesize.
fn test_build_file_facts_synthesizes_array_init_index_bindings() {
	content := 'module m\n\nfn make() []i32 {\n\tarr := []i32{len: 10, init: index + 1}\n\treturn arr\n}\n'
	lines, tokens := facts_tokens(content)
	facts := build_file_facts(lines, tokens)
	// The use of `index` inside the init expression (line 3) resolves to the
	// synthetic local bound at the `init` field.
	b := facts.binding_at('index', 3, 30) or {
		assert false, 'array init binding index missing'
		return
	}
	assert b.kind == .local && b.synthetic, 'index is a synthetic local'
	assert !b.mutable, 'index is read-only'
	// `it` is not synthesized for an array `init:` field.
	assert facts.binding_at('it', 3, 30) or { Binding{} }.name != 'it', 'init does not bind it'
	// The classifier marks index as a synthetic variable.
	st := tokenize_v_source(content)
	init_index := st.filter(it.line == 3 && lines[3][it.start..it.start + it.length] == 'index')
	assert init_index.len == 1, 'index token classified'
	assert init_index[0].type_idx == sem_tok_variable, 'index is a variable'
	assert init_index[0].mod_bits & sem_mod_synthetic != 0, 'index carries synthetic'
}

// `init` as a local declaration (`init :=`) or as the module init function name
// (`fn init()`) must NOT synthesize an array-init `index` binding.
fn test_build_file_facts_array_init_binding_rejects_false_positives() {
	content := 'module m\n\nfn init() {\n\tinit := 5\n\t_ := init\n}\n'
	lines, tokens := facts_tokens(content)
	facts := build_file_facts(lines, tokens)
	for scope in facts.scopes {
		assert 'index' !in scope.bindings, 'no synthetic index from init:= or fn init()'
	}
}

fn test_build_file_facts_enum_members() {
	content := 'enum Color {\n\tred\n\tgreen\n\tblue\n}\n'
	lines, tokens := facts_tokens(content)
	facts := build_file_facts(lines, tokens)
	mut ce := ?TypeFacts(none)
	for t in facts.types {
		if t.name == 'Color' { ce = t }
	}
	tf := ce or {
		assert false, 'Color not found'
		return
	}
	assert tf.kind == .enum_
	names := tf.members.map(it.name)
	assert 'red' in names
	assert 'green' in names
	assert 'blue' in names
	for m in tf.members {
		assert m.kind == .enum_value
	}
}

fn test_build_file_facts_global_one_line_and_block() {
	content := '__global g_counter int\n__global (\n\tg_total int\n\tg_name string\n)\n'
	lines, tokens := facts_tokens(content)
	facts := build_file_facts(lines, tokens)
	assert 'g_counter' in facts.globals
	assert 'g_total' in facts.globals
	assert 'g_name' in facts.globals
}

fn test_build_file_facts_multiline_fn_signature() {
	content := 'fn long_func(\n\tmut a int,\n\tb string,\n) int {\n\treturn a\n}\n'
	lines, tokens := facts_tokens(content)
	facts := build_file_facts(lines, tokens)
	mut found := false
	for f in facts.functions {
		if f.name == 'long_func' {
			found = true
			assert f.params.any(it.name == 'a' && it.mutable)
			assert f.params.any(it.name == 'b' && !it.mutable)
		}
	}
	assert found
	ab := facts.binding_at('a', 4, 8) or {
		assert false, 'param a missing in body'
		return
	}
	assert ab.kind == .parameter
	assert ab.mutable
}

fn test_declaration_modifier_on_decl_and_use_sites() {
	// `declaration` is emitted on declaration-site tokens (type name, fn/method
	// name, receiver, params, struct fields, const/global names, enum members)
	// but never on reference/use sites or struct-literal field keys.
	content := 'struct Counter {\n\tcount int\n}\n\nconst limit = 10\n\n' +
		'fn (mut app Counter) bump(mut n int) int {\n\treturn n + app.count + limit\n}\n\n' +
		'fn main() {\n\tc := Counter{count: 5}\n\t_ := c.bump(1)\n\t_ := c.count\n}\n'
	lines := content.split_into_lines()
	tok := fn [lines] (t []SemToken, ln int, txt string) []SemToken {
		return t.filter(it.line == ln && lines[it.line][it.start..it.start + it.length] == txt)
	}
	// Type name declaration carries `declaration`.
	type_decl := tok(tokenize_v_source(content), 0, 'Counter')
	assert type_decl.len == 1 && type_decl[0].mod_bits & sem_mod_declaration != 0, 'type declaration carries declaration'
	// Struct field declaration carries `declaration`.
	field_decl := tok(tokenize_v_source(content), 1, 'count')
	assert field_decl.len == 1 && field_decl[0].mod_bits & sem_mod_declaration != 0, 'field declaration carries declaration'
	// Const declaration carries `declaration`.
	const_decl := tok(tokenize_v_source(content), 4, 'limit')
	assert const_decl.len == 1 && const_decl[0].mod_bits & sem_mod_declaration != 0, 'const declaration carries declaration'
	// Receiver declaration carries `declaration`.
	recv_decl := tok(tokenize_v_source(content), 6, 'app')
	assert recv_decl.len == 1 && recv_decl[0].mod_bits & sem_mod_declaration != 0, 'receiver declaration carries declaration'
	// Parameter declaration carries `declaration`.
	param_decl := tok(tokenize_v_source(content), 6, 'n')
	assert param_decl.len == 1 && param_decl[0].mod_bits & sem_mod_declaration != 0, 'parameter declaration carries declaration'
	// The struct-literal field key at the use site must NOT carry declaration.
	field_key := tok(tokenize_v_source(content), 11, 'count')
	key := field_key.filter(it.type_idx == sem_tok_field)
	assert key.len == 1 && key[0].mod_bits & sem_mod_declaration == 0, 'struct-literal field key carries no declaration'
	// A reference/use site of `limit` (line 7 body) must NOT carry declaration.
	limit_use := tok(tokenize_v_source(content), 7, 'limit')
	use := limit_use.filter(it.mod_bits & sem_mod_constant != 0)
	assert use.len == 1 && use[0].mod_bits & sem_mod_declaration == 0, 'const use site carries no declaration'
}

fn sem_facts_fn_name(facts FileFacts, name string) bool {
	for f in facts.functions {
		if f.name == name {
			return true
		}
	}
	return false
}

// An anonymous function literal's return type must not carry the `declaration`
// modifier. The sign of a phantom: the `string` (return type) of
// `fill := fn [typ] (text string) string {` is recorded as a fake function name
// and flagged as a declaration site. With the fn guard it is neither a phantom
// function nor a declaration.
fn test_classify_anon_fn_return_type_carries_no_declaration() {
	content := 'fn language_member_items(typ string) string {\n' +
		'\tfill := fn [typ] (text string) string {\n' +
		'\t\treturn text\n' +
		'\t}\n' +
		'\treturn fill(typ)\n}\n'
	lines := content.split_into_lines()
	tokens := tokenize_v_source(content)
	// The return-type `string` of the anon literal sits on line 1. It must not
	// carry the declaration modifier.
	mut ret_strings := []SemToken{}
	for t in tokens {
		if t.line == 1 && lines[1][t.start..t.start + t.length] == 'string' {
			ret_strings << t
		}
	}
	// The first `string` is the enclosing fn's return type (a real declaration
	// site); the second is the anon literal's return type, which must not be a
	// declaration. The anon literal's return type appears just before `{`.
	assert ret_strings.len >= 1
	for i in 1 .. ret_strings.len {
		assert ret_strings[i].mod_bits & sem_mod_declaration == 0, 'anon fn return type carries no declaration'
	}
}

// A `fn`-typed parameter must not derail the enclosing function signature: the
// anonymous `fn () bool` inside the parameter list previously started (and
// reset) the signature, capturing `bool` as a phantom function name and losing
// the real function. The enclosing function keeps its record and params, and no
// phantom `bool` function is invented.
fn test_build_file_facts_fn_typed_param_keeps_enclosing_signature() {
	content := 'fn run_v_argv_cancelled(args []string, cancelled fn () bool) os.Result {\n' +
		'\treturn os.Result{}\n}\n'
	lines, tokens := facts_tokens(content)
	facts := build_file_facts(lines, tokens)
	assert sem_facts_fn_name(facts, 'run_v_argv_cancelled'), 'real function keeps its record'
	assert !sem_facts_fn_name(facts, 'bool'), 'no phantom function named bool'
	assert !sem_facts_fn_name(facts, 'os.Result'), 'no phantom function named os.Result'
	mut params := []string{}
	for f in facts.functions {
		if f.name == 'run_v_argv_cancelled' {
			params = f.params.map(it.name)
		}
	}
	assert params.len == 2, 'enclosing fn keeps both params, got ${params}'
	assert 'args' in params && 'cancelled' in params
}

// An anonymous function literal in expression position must not derail the
// enclosing signature nor invent a phantom record for its return type. Before the
// fix `fill := fn [t,e,k,v] (text string) string {` started a nested signature,
// capturing `string` as a phantom function name and miscasting text/string as
// receiver/params.
fn test_build_file_facts_anon_fn_literal_does_not_create_phantom() {
	content := 'fn language_member_items(typ string) string {\n' +
		'\tfill := fn [typ] (text string) string {\n' +
		'\t\treturn text\n' +
		'\t}\n' +
		'\treturn fill(typ)\n}\n'
	lines, tokens := facts_tokens(content)
	facts := build_file_facts(lines, tokens)
	assert sem_facts_fn_name(facts, 'language_member_items'), 'enclosing fn keeps its record'
	assert !sem_facts_fn_name(facts, 'string'), 'no phantom function named string'
	assert !sem_facts_fn_name(facts, 'text'), 'no phantom function named text'
}

// A single-line enum body (space-separated members on the same line) declares
// every member, not just the first. Multiline enums already worked.
fn test_build_file_facts_single_line_enum_all_members() {
	content := 'enum Flags { a b c }\n'
	lines, tokens := facts_tokens(content)
	facts := build_file_facts(lines, tokens)
	mut flags := ?TypeFacts(none)
	for t in facts.types {
		if t.name == 'Flags' {
			flags = t
		}
	}
	tf := flags or {
		assert false, 'Flags type not found'
		return
	}
	assert tf.kind == .enum_
	names := tf.members.map(it.name)
	assert 'a' in names, 'member a declared'
	assert 'b' in names, 'member b declared'
	assert 'c' in names, 'member c declared'
	for m in tf.members {
		assert m.kind == .enum_value
	}
}

// A single-line `mut:` section: `struct S { mut: a int }` records field `a` as a
// mutable member, exactly as the multiline `mut:` section does.
fn test_build_file_facts_single_line_mut_section() {
	content := 'struct S {\n\tmut: a int\n\tb int\n}\n'
	lines, tokens := facts_tokens(content)
	facts := build_file_facts(lines, tokens)
	mut s := ?TypeFacts(none)
	for t in facts.types {
		if t.name == 'S' {
			s = t
		}
	}
	tf := s or {
		assert false, 'S type not found'
		return
	}
	mut a_mut := false
	mut found_a := false
	for m in tf.members {
		if m.name == 'a' {
			found_a = true
			a_mut = m.mutable
		}
	}
	assert found_a, 'field a recorded'
	assert a_mut, 'mut: field a is mutable'

	// The single-line form (body on one line) behaves identically.
	content2 := 'struct S { mut: a int b int }\n'
	lines2, tokens2 := facts_tokens(content2)
	facts2 := build_file_facts(lines2, tokens2)
	mut s2 := ?TypeFacts(none)
	for t in facts2.types {
		if t.name == 'S' {
			s2 = t
		}
	}
	tf2 := s2 or {
		assert false, 'S type not found in single-line form'
		return
	}
	mut a2_mut := false
	mut found_a2 := false
	mut found_b2 := false
	for m in tf2.members {
		if m.name == 'a' {
			found_a2 = true
			a2_mut = m.mutable
		}
		if m.name == 'b' {
			found_b2 = true
		}
	}
	assert found_a2 && a2_mut, 'single-line body field a is a mutable member'
	assert found_b2, 'single-line body field b is also recorded'
}

// Bug 5 interim stopgap: unrecognizable signatures (operator overloads, anon fn
// literals, multi-value returns) must not invent phantom records in the module
// table — neither a function named by a return type nor a
// `methods['Vec']['Vec']`-style self-method entry. The common case is already
// dropped because an operator overload's `fn_name` is never captured
// (`+`, `==`, ... are punctuation, not identifiers), so the signature guard must
// not fabricate a method entry for it.
fn test_build_file_facts_operator_overload_invents_no_phantom_method() {
	content := 'struct Vec { x int\n y int }\n' +
		'fn (a Vec) + (other Vec) Vec {\n\treturn a\n}\n' +
		'fn (a Vec) == (other Vec) bool {\n\treturn false\n}\n'
	lines, tokens := facts_tokens(content)
	facts := build_file_facts(lines, tokens)
	table := build_module_table(&facts)
	// No phantom function named from a return type (e.g. `bool` for the `==`
	// overload) is invented.
	assert !sem_facts_fn_name(facts, 'bool'), 'no phantom function named bool'
	// No operator overload recorded as a member of Vec (would surface as a
	// methods['Vec'][...] self-entry; here the receiver type must not equal a
	// member name).
	if m := table.methods['Vec'] {
		for name, _ in m {
			assert name != 'Vec', 'nod phantom methods[Vec][Vec] entry'
		}
	}
	// The two overloads (fn_name '') must not be recorded as functions at all —
	// dropped rather than invented.
	for f in facts.functions {
		assert f.name != '', 'no receiverless phantom fn record invented for operator overload'
	}
}

// Real-source regression: the two files Ferret flagged (interop.v and
// expression_types.v) carry anon-fn literals and fn-typed params. Tokenizing
// them must not invent phantom function/method entries in the module table — no
// function named `bool`/`string` from an anon-fn return type, and no
// `methods[Vec][Vec]` self-method.
fn test_real_files_produce_no_phantom_records() {
	paths := ['interop.v', 'expression_types.v']
	for path in paths {
		if !os.exists(path) {
			continue
		}
		content := os.read_file(path) or { continue }
		lines := content.split_into_lines()
		tokens, _ := lex_v_source(content)
		facts := build_file_facts(lines, tokens)
		table := build_module_table(&facts)
		// No phantom function invented from a builtin return type.
		for name, _ in table.functions {
			assert name !in ['bool', 'string', 'int', 'os.Result', 'Vec'], 'phantom bool/string fn in ${path}'
		}
		// No self-method inventoried under a type's own name.
		for recv, methods in table.methods {
			for name, _ in methods {
				assert name != recv, 'phantom ${recv}.${name} in ${path}'
			}
		}
	}
	// Stage-3 resolve over interop.v: `run_v_argv_cancelled` stays a function (not
	// demoted to a type), and neither it nor a declared helper ever loses its kind.
	if os.exists('interop.v') {
		content := os.read_file('interop.v') or { '' }
		if content != '' {
			s := build_stage_local(content)
			mut r := new_resolver(build_module_table(&s.facts), s.lines)
			resolved := r.correct(&s.facts, s.local, s.lines)
			mut found_ravc := false
			mut ravc_is_function := false
			for tok in resolved {
				line := if tok.line < s.lines.len { s.lines[tok.line] } else { '' }
				word := token_word(tok, line)
				if word == 'run_v_argv_cancelled' {
					found_ravc = true
					if tok.type_idx == sem_tok_function {
						ravc_is_function = true
					}
				}
			}
			assert found_ravc, 'run_v_argv_cancelled tokenized in interop.v'
			assert ravc_is_function, 'run_v_argv_cancelled resolves as a function, not a type'
		}
	}
}

// Bug-1-5 follow-up regression (a80e7d5): a real function whose parameters
// follow content that leaves the heuristic paren_depth/bracket_depth counters
// NONZERO must still classify its parameters as `sem_tok_parameter`. Before the
// fix the depth guard in should_start_fn_sig refused the real `fn` a signature,
// so `a` in `fn f2(a int)` degraded to `sem_tok_variable`.
//
// Both poison cases repro through tokenize_v_source: the first leaves an
// unbalanced `(` (paren_depth > 0), the second an unbalanced `[`
// (bracket_depth > 0), yet the following real fn's param must stay a parameter.
fn test_real_fn_params_survive_stale_paren_and_bracket_depth() {
	// Poison 1: a real fn after content with an unbalanced `(`.
	paren := 'fn f1() { x := foo((1)\nfn f2(a int) int { return a }\n'
	plines := paren.split_into_lines()
	p_toks := tokenize_v_source(paren).filter(it.line == 1
		&& plines[1][it.start..it.start + it.length] == 'a')
	assert p_toks.len >= 1, 'param a tokenized in paren-poison case'
	for t in p_toks {
		assert t.type_idx == sem_tok_parameter, 'paren-poison: a must be parameter, got ${t.type_idx}'
	}

	// Poison 2: a real fn after content with an unbalanced `[`.
	bracket := 'fn f1() { x := [1 2 3\nfn f2(a int) int { return a }\n'
	blines := bracket.split_into_lines()
	b_toks := tokenize_v_source(bracket).filter(it.line == 1
		&& blines[1][it.start..it.start + it.length] == 'a')
	assert b_toks.len >= 1, 'param a tokenized in bracket-poison case'
	for t in b_toks {
		assert t.type_idx == sem_tok_parameter, 'bracket-poison: a must be parameter, got ${t.type_idx}'
	}
}

// Bug-2 behavior must be preserved: anonymous fn literals and fn-typed params
// must never start (and reset) a real signature, and must not create phantom
// function records named from their return type. The gate rewrote on top of a
// statement-boundary test (rather than paren_depth/bracket_depth counters) must
// still refuse these four cases.
fn test_anon_fns_still_never_start_a_signature() {
	// (a) fn-typed parameter inside a param list.
	facts_a := sem_facts_for('fn run_v_argv_cancelled(args []string, cancelled fn () bool) os.Result {\n\treturn os.Result{}\n}\n')
	assert sem_facts_fn_name(facts_a, 'run_v_argv_cancelled'), 'enclosing fn keeps its record'
	assert !sem_facts_fn_name(facts_a, 'bool'), 'no phantom function named bool'
	assert !sem_facts_fn_name(facts_a, 'os.Result'), 'no phantom function named os.Result'

	// (b) `:=` expression-position anon fn with a generic list.
	facts_b := sem_facts_for('fn language_member_items(typ string) string {\n\tfill := fn [typ] (text string) string {\n\t\treturn text\n\t}\n\treturn fill(typ)\n}\n')
	assert sem_facts_fn_name(facts_b, 'language_member_items'), 'enclosing fn keeps its record'
	assert !sem_facts_fn_name(facts_b, 'string'), 'no phantom function named string'
	assert !sem_facts_fn_name(facts_b, 'text'), 'no phantom function named text'

	// (c) `:=` expression-position anon fn.
	facts_c := sem_facts_for('fn h() {\n\tx := fn () int { return 1 }\n}\n')
	assert !sem_facts_fn_name(facts_c, 'int'), 'no phantom function named int for `x := fn () int`'

	// (d) anon fn passed as an argument inside an open paren group.
	facts_d := sem_facts_for('fn j() {\n\tarr := [1]\n\t_ := arr.map(fn (v int) int { return v })\n}\n')
	assert !sem_facts_fn_name(facts_d, 'int'), 'no phantom function named int for arr.map(fn (v int) int)'
	assert !sem_facts_fn_name(facts_d, 'v'), 'no phantom function named v'
}

// Helper: build FileFacts for a snippet using the stage of the facts builder used
// by the corpus. Mirrors facts_tokens/build_file_facts used elsewhere in this file.
fn sem_facts_for(content string) FileFacts {
	lines, tokens := facts_tokens(content)
	return build_file_facts(lines, tokens)
}

// stok filters tokenize_v_source output to the tokens whose source text is
// `txt` on line `ln`, mirroring the per-test `tok` closure elsewhere in this
// file.
fn stok(content string, ln int, txt string) []SemToken {
	lines := content.split_into_lines()
	return tokenize_v_source(content).filter(it.line == ln
		&& lines[it.line][it.start..it.start + it.length] == txt)
}

// An anonymous function literal assigned with `:=` binds its own parameter
// names as parameters (kind `sem_tok_parameter`) carrying the `declaration`
// modifier, without creating a phantom FunctionFacts record. The first paren
// group after the `fn` is that literal's own param list, not the enclosing
// function's.
fn test_anon_fn_literal_params_bind_as_parameter_declaration() {
	content := 'fn f() {\n\tx := fn (a int, b string) int { return a }\n}\n'
	assert stok(content, 1, 'a').any(it.type_idx == sem_tok_parameter
		&& it.mod_bits & sem_mod_declaration != 0), 'anon literal param a is parameter+declaration'
	assert stok(content, 1, 'b').any(it.type_idx == sem_tok_parameter
		&& it.mod_bits & sem_mod_declaration != 0), 'anon literal param b is parameter+declaration'
}

// An anonymous function literal passed as an argument binds its own parameter
// name as parameter+declaration, even while the enclosing real function's
// signature is still open around an unbalanced `(` from the call.
fn test_anon_fn_argument_params_bind_as_parameter_declaration() {
	content := 'fn j() {\n\tarr := [1]\n\t_ := arr.map(fn (v int) int { return v })\n}\n'
	assert stok(content, 2, 'v').any(it.type_idx == sem_tok_parameter
		&& it.mod_bits & sem_mod_declaration != 0), 'anon arg param v is parameter+declaration'
}

// A fn-typed parameter's own inner parameter list (`cb fn (a int) string`)
// binds `a` as parameter+declaration bound to the inner fn's signature, while
// the enclosing real fn keeps its own record, its param `cb` stays
// parameter+declaration, and no phantom function record is created.
fn test_fn_typed_param_inner_params_bind_as_parameter_declaration() {
	content := 'fn outer(cb fn (a int) string) int { return 0 }\n'
	mut a_ok := false
	for t in tokenize_v_source(content) {
		if t.line == 0 && t.type_idx == sem_tok_parameter
			&& t.mod_bits & sem_mod_declaration != 0 {
			word := content.split_into_lines()[t.line][t.start..t.start + t.length]
			if word == 'a' {
				a_ok = true
			}
		}
	}
	assert a_ok, 'fn-typed param inner param a is parameter+declaration'
	assert stok(content, 0, 'cb').any(it.type_idx == sem_tok_parameter
		&& it.mod_bits & sem_mod_declaration != 0), 'enclosing fn param cb stays parameter+declaration'
	facts := sem_facts_for(content)
	assert sem_facts_fn_name(facts, 'outer'), 'enclosing fn keeps its record'
	assert !sem_facts_fn_name(facts, 'a'), 'no phantom function named a'
	assert !sem_facts_fn_name(facts, 'int'), 'no phantom function named int'
	assert !sem_facts_fn_name(facts, 'string'), 'no phantom function named string'
}

// A function-type alias declaration's own parameter list (`type Cb = fn (x
// int) string`) binds `x` as parameter+declaration without inventing a
// function record for the alias or the return type.
fn test_fn_type_alias_params_bind_as_parameter_declaration() {
	content := 'type Cb = fn (x int) string\n'
	assert stok(content, 0, 'x').any(it.type_idx == sem_tok_parameter
		&& it.mod_bits & sem_mod_declaration != 0), 'fn-type alias param x is parameter+declaration'
	facts := sem_facts_for(content)
	assert !sem_facts_fn_name(facts, 'x'), 'no phantom function named x'
	assert !sem_facts_fn_name(facts, 'string'), 'no phantom function named string'
}

// Bare (anonymous) parameter TYPES in a function type stay `type`, not
// `parameter`: `type A = fn (voidptr, string)` has no parameter name, so the
// identifiers are types. The anon-signature binding must not capture them as
// parameter names (which would promote `type` to `parameter` in classify).
// Named inner params (`x int`) still bind as `parameter`.
fn test_fn_type_bare_params_stay_type_not_parameter() {
	content := 'type A = fn (voidptr, string) bool\n' +
		'type B = fn (cb fn (n int) int) int\n'
	// `voidptr`/`string` are bare types in A's signature: they stay `type`.
	assert stok(content, 0, 'voidptr').all(it.type_idx == sem_tok_type), 'fn-type bare param voidptr stays a type'
	assert stok(content, 0, 'string').all(it.type_idx == sem_tok_type), 'fn-type bare param string stays a type'
	// Named params keep binding as `parameter` (the intended anon path).
	assert stok(content, 1, 'cb').any(it.type_idx == sem_tok_parameter), 'fn-typed param cb is parameter'
	assert stok(content, 1, 'n').any(it.type_idx == sem_tok_parameter), 'inner fn param n is parameter'
	// Bare types must not be invented as phantom function records either.
	facts := sem_facts_for(content)
	assert !sem_facts_fn_name(facts, 'voidptr'), 'no phantom function named voidptr'
	assert !sem_facts_fn_name(facts, 'string'), 'no phantom function named string'
	// A bare type with a generic-arguments group (`Node[int]`) and a
	// module-qualified bare type (`geom.Point`) also must not bind as a
	// parameter name: their generic/qualifier segments belong to the type, not
	// to a parameter. `geom` is an unresolved module in this standalone string,
	// so the resolver routes `Point` to its generic member path (field) -- the
	// point being asserted is only that neither token is promoted to `parameter`.
	gen := 'type C = fn (Node[int], geom.Point) bool\n'
	assert stok(gen, 0, 'Node').all(it.type_idx == sem_tok_type), 'fn-type generic bare param Node stays a type'
	assert stok(gen, 0, 'Node').all(it.type_idx != sem_tok_parameter), 'fn-type generic bare param Node is not a parameter'
	assert stok(gen, 0, 'geom').all(it.type_idx != sem_tok_parameter), 'fn-type module-qualified bare param geom is not a parameter'
	assert stok(gen, 0, 'Point').all(it.type_idx != sem_tok_parameter), 'fn-type module-qualified bare param Point is not a parameter'
	assert !sem_facts_fn_name(sem_facts_for(gen), 'Node'), 'no phantom function named Node'
	// A named parameter whose type is an array/fixed-array still binds as a
	// `parameter` (the broadened bare-type guard must not swallow its type's
	// leading `[...]` and take the name for a bare type).
	arv := 'type D = fn (arr []int, fixed [4]byte) int\n'
	assert stok(arv, 0, 'arr').any(it.type_idx == sem_tok_parameter), 'array-typed param arr stays a parameter'
	assert stok(arv, 0, 'fixed').any(it.type_idx == sem_tok_parameter), 'fixed-array-typed param fixed stays a parameter'
}

// The enclosing real function's own parameters must be untouched by anon/fn-type
// param bindings: they stay parameter+declaration, and a name that appears only
// as an anon param must not resolve into the enclosing function's body as that
// anon param (no cross-contamination into the enclosing scope).
fn test_anon_params_do_not_pollute_enclosing_fn() {
	content := 'fn outer(cb fn (a int) string, p int) int {\n\treturn p\n}\n'
	assert stok(content, 0, 'cb').any(it.type_idx == sem_tok_parameter
		&& it.mod_bits & sem_mod_declaration != 0), 'outer param cb stays parameter+declaration'
	assert stok(content, 0, 'p').any(it.type_idx == sem_tok_parameter
		&& it.mod_bits & sem_mod_declaration != 0), 'outer param p stays parameter+declaration'
	assert stok(content, 0, 'a').any(it.type_idx == sem_tok_parameter
		&& it.mod_bits & sem_mod_declaration != 0), 'inner fn param a is parameter+declaration'
	// `return p` — the use of `p` in the body must resolve to outer's param, not
	// to any anon binding.
	facts := sem_facts_for(content)
	p_use := facts.binding_at('p', 1, 8) or {
		assert false, 'outer param p missing in body'
		return
	}
	assert p_use.kind == .parameter && p_use.decl_line == 0, 'body p resolves to outer param, not anon'
}

// A targeted import whose body spans several lines
// (`import foo {\n  a\n  b\n}`) must bind every name in it. Before the fix the
// parser stopped iterating at the first newline inside the body, so a and b
// were dropped even though the module_path was recorded.
fn test_build_file_facts_multiline_targeted_import() {
	content := 'module mymod\nimport foo {\n\ta\n\tb\n}\n'
	facts := sem_facts_for(content)
	assert 'foo' in facts.imports
	fact := facts.imports['foo']
	assert fact.module_path == 'foo'
	assert 'a' in fact.names
	assert 'b' in fact.names
	assert fact.names.len == 2, 'multi-line targeted import binds both names'
	assert fact.renamed.len == 0
}

fn test_build_file_facts_multiline_targeted_import_with_rename() {
	content := 'module mymod\nimport foo {\n\tA as X\n\tB as Y\n\tC\n}\n'
	facts := sem_facts_for(content)
	assert 'foo' in facts.imports
	fact := facts.imports['foo']
	assert 'X' in fact.names
	assert 'Y' in fact.names
	assert 'C' in fact.names
	assert fact.names.len == 3, 'multi-line targeted import binds names and renames'
	assert fact.renamed['X'] == 'A', 'renamed X maps to module export A'
	assert fact.renamed['Y'] == 'B', 'renamed Y maps to module export B'
	assert 'C' !in fact.renamed, 'a non-renamed name is not in the renamed map'
}

// The same multi-line targeted body form must work inside an import group
// `import (\n foo {\n  a\n  b\n }\n)` too.
fn test_build_file_facts_multiline_targeted_import_in_group() {
	content := 'module mymod\nimport (\n\tfoo {\n\t\ta\n\t\tb\n\t}\n\tbar\n)\n'
	facts := sem_facts_for(content)
	assert 'foo' in facts.imports
	foo := facts.imports['foo']
	assert 'a' in foo.names
	assert 'b' in foo.names
	assert foo.names.len == 2, 'multi-line group targeted import binds both names'
	assert 'bar' in facts.imports, 'plain group import still indexed'
	assert facts.imports['bar'].module_path == 'bar'
}

// Regression for F1 (medium): a fn-typed parameter's inner anon scope
// (`cb fn (a int) string`) must close at the enclosing real fn's body `{`; it
// must NOT stay open to EOF. Before the fix it leaked, so the sig param `a`
// stayed visible inside later functions too. Now a use of `a` inside `fn h`'s
// body must resolve to nothing (the name is out of scope there), while `a`'s
// declaration on the signature line still classifies as parameter.
fn test_fn_typed_param_anon_scope_does_not_leak_into_later_fn() {
	content := 'fn f(cb fn (a int) string) int {\n\tg(a)\n}\nfn h() {\n\tg(a)\n}\n'
	facts := sem_facts_for(content)
	// `a` inside fn h's body (line 4) must NOT resolve to the leaked cb-param.
	if b := facts.binding_at('a', 4, 2) {
		assert false, 'a resolved inside fn h (bound kind=${b.kind} decl_line=${b.decl_line}); the fn-typed-param scope leaked across functions'
	}
	// The declaration on the signature line is still a parameter.
	assert stok(content, 0, 'a').any(it.type_idx == sem_tok_parameter
		&& it.mod_bits & sem_mod_declaration != 0), 'sig param a still classifies as parameter+declaration'
}

// A local initialized from a plain function call `x := handler()` must NOT be
// typed as the function name. Before the fix `fn_local_type_after` saw the
// identifier followed by `(` and returned `handler`, so a later `x.field`
// resolved as a member of a bogus function-name type instead of the call's
// return type. The conservative, parser-free rule: the `(...)` form is only a
// type when the identifier is a known constructor type (a declared type or a V
// primitive); a plain call leaves the local's type unknown.
fn test_fn_call_local_is_not_typed_as_the_function_name() {
	content := 'fn handler() int { return 0 }\nfn use() {\n\tx := handler()\n\t_ = x\n}\n'
	facts := sem_facts_for(content)
	x := facts.binding_at('x', 3, 2) or {
		assert false, 'expected the x := handler() binding'
		return
	}
	assert x.kind == .local
	assert x.typ == '', 'a function-call local must not be typed as the function name, got ${x.typ}'
}

// The struct/union literal form is unambiguous: `x := Foo{...}` still types the
// local as `Foo` even though no constructor-with-parens is involved.
fn test_struct_literal_local_keeps_its_constructor_type() {
	content := 'struct Foo { mut:\n\tv int\n}\nfn use() {\n\tx := Foo{\n\t\tv: 1\n\t}\n\t_ = x\n}\n'
	facts := sem_facts_for(content)
	x := facts.binding_at('x', 4, 2) or {
		assert false, 'expected the x := Foo{} binding'
		return
	}
	assert x.typ == 'Foo', 'a struct-literal local keeps its constructor type, got ${x.typ}'
}

// A paren initializer whose identifier is a type DECLARED in the same file
// (`x := Foo(3)` on a constructor-style fn OR a type used constructively) is
// still typed as that declared type; only a bare call against a non-type leaves
// the local untyped.
fn test_parenthesized_constructor_of_declared_type_is_typed() {
	content := 'struct Foo {}\nfn use() {\n\tx := Foo()\n\t_ = x\n}\n'
	facts := sem_facts_for(content)
	x := facts.binding_at('x', 3, 2) or {
		assert false, 'expected the x := Foo() binding'
		return
	}
	assert x.typ == 'Foo', 'a paren initializer of a same-file declared type is typed, got ${x.typ}'
}

// A primitive constructor form keeps its type too (`x := int(3)`), so the
// known-constructor set is not limited to declared structs.
fn test_parenthesized_primitive_constructor_is_typed() {
	content := 'fn use() {\n\tx := int(3)\n\t_ = x\n}\n'
	facts := sem_facts_for(content)
	x := facts.binding_at('x', 1, 2) or {
		assert false, 'expected the x := int(3) binding'
		return
	}
	assert x.typ == 'int', 'a primitive paren constructor is typed, got ${x.typ}'
}

// C2: keyword-named fields inside a named type body must be recorded as real
// fields. `mut`, `pub`, `struct` and `union` at a field-name position (a member
// literally named the keyword) are routed into member handling, while a
// `mut:`/`pub mut:` section label and an anonymous inline `x struct { }` field
// TYPE keep their structural meaning (the `mut:` section still records the
// fields under it).
fn test_build_file_facts_keyword_named_fields() {
	content := 'struct S {\n\tmut int\n\tpub string\n\tstruct bool\n\tunion f64\n\tmut: x int\n\ty int\n}\n'
	lines, tokens := facts_tokens(content)
	facts := build_file_facts(lines, tokens)
	mut tf := ?TypeFacts(none)
	for t in facts.types {
		if t.name == 'S' {
			tf = t
		}
	}
	s := tf or {
		assert false, 'S type not found'
		return
	}
	names := s.members.map(it.name)
	assert 'mut' in names, 'field literally named mut recorded, members: ${names}'
	assert 'pub' in names, 'field literally named pub recorded, members: ${names}'
	assert 'struct' in names, 'field literally named struct recorded, members: ${names}'
	assert 'union' in names, 'field literally named union recorded, members: ${names}'
	// The mut:/x/y members are also present (x,y under the mut: section).
	assert 'x' in names, 'mut: section field x recorded, members: ${names}'
	assert 'y' in names, 'mut: section field y recorded, members: ${names}'
}

// C2 companion: each keyword-named field is a `.field` member (never an
// anonymous inline type body or the section label).
fn test_build_file_facts_keyword_named_fields_are_field_kind() {
	content := 'struct S { mut int pub string struct bool union f64 }\n'
	facts := sem_facts_for(content)
	mut tf := ?TypeFacts(none)
	for t in facts.types {
		if t.name == 'S' {
			tf = t
		}
	}
	s := tf or {
		assert false, 'S type not found'
		return
	}
	for name in ['mut', 'pub', 'struct', 'union'] {
		mut found := false
		for m in s.members {
			if m.name == name {
				found = true
				assert m.kind == .field, '${name} is a field, got ${m.kind}'
			}
		}
		assert found, '${name} recorded as a field member'
	}
}

// C5: a c-style / range-loop `for i := 0; i < n; i++` declares `i` as an
// immutable local in the loop scope, even though the lexer splits `:=` into `:`
// then `=`. Previously the single-token `':='` compare could never match, so `i`
// was never bound.
fn test_build_file_facts_for_init_declares_local() {
	content := 'fn f() {\n\tfor i := 0; i < 10; i++ {\n\t\t_ = i\n\t}\n}\n'
	facts := sem_facts_for(content)
	i := facts.binding_at('i', 2, 6) or {
		assert false, 'for-init i is not bound; the `:=` was not recognized as a decl'
		return
	}
	assert i.kind == .local, 'for-init i is a local, got ${i.kind}'
	assert !i.mutable, 'for-init i is immutable'
	assert i.decl_line == 1, 'i declares at the for-init, got line ${i.decl_line}'
}

// C3: a typed-array RHS whose element type is module-qualified (`[]geom.Point{}`)
// yields the full dotted element type, so a loop element's `.field` receiver
// resolves against `geom.Point`, not just the `geom` module segment. The bound
// element `p` carries `typ == "geom.Point"`.
fn test_build_file_facts_for_in_dotted_element_type() {
	facts := sem_facts_for('fn f() { for p in []geom.Point{} {} }\n')
	p := facts.binding_at('p', 0, 13) or {
		assert false, 'loop element p not bound'
		return
	}
	assert p.typ == 'geom.Point', 'dotted element type is geom.Point, got "${p.typ}"'
}
