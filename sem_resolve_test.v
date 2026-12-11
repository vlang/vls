module main

// Phase 3 resolver fixture tests (semantic-tokens architecture sections 6-9).
// Each fixture is a single-file module: the resolver operates only on a file's
// own declarations, so a fixture is self-contained and needs no compiler. The
// assertions read type_idx/mod_bits exactly as the encoder would; spans are
// covered separately.

// sem_test_resolve is the pure stage 3 pipeline used by the fixtures: lex, build
// facts, classify, then correct provisional tokens from the file's own module
// table. It lives in _test scope (the caller-visible `resolve_file_tokens`
// wrapper was removed from production), so the production build never compiles
// it and no "unused function" notice is emitted.
fn sem_test_resolve(content string) []SemToken {
	s := stage12_for(content)
	mut r := new_resolver(build_module_table(&s.facts), s.lines)
	return r.correct(&s.facts, s.local, s.lines)
}

// sem_r_find returns every token of `name` on `line` in `tokens`.
fn sem_r_find(tokens []SemToken, lines []string, line int, name string) []SemToken {
	l := if line < lines.len { lines[line] } else { '' }
	return tokens.filter(it.line == line && l[it.start..it.start + it.length] == name)
}

// A type conversion `Type(...)` where Type is a lowercase-named file type
// resolves as `type`, not as a `function` call.
fn test_resolver_type_conversion_call() {
	content := 'struct widget { x int }\n' +
		'fn build() { w := widget{5}\n\tz := widget(w) }\n'
	lines := content.split_into_lines()
	without := tokenize_v_source(content)
	with := sem_test_resolve(content)
	// The conversion `widget(w)` on line 2 must be `type`, not `function`.
	conv := sem_r_find(with, lines, 2, 'widget')
	assert conv.len == 1, 'one widget on line 2, got ${conv.len}'
	assert conv[0].type_idx == sem_tok_type, 'type conversion `widget(` resolves as type'
	base := sem_r_find(without, lines, 2, 'widget')
	assert base.len == 1 && base[0].type_idx == sem_tok_function, 'baseline conversion is a function'
}

// A bare reference to a file function (as a value, without a call) is promoted
// from a `variable` to a `function`.
fn test_resolver_bare_function_reference() {
	content := 'fn helper() {}\n' +
		'fn main() { f := helper }\n'
	lines := content.split_into_lines()
	tokens := sem_test_resolve(content)
	use := sem_r_find(tokens, lines, 1, 'helper')
	assert use.len == 1, 'one helper use, got ${use.len}'
	assert use[0].type_idx == sem_tok_function, 'bare `helper` reference is a function'
}

// resolve_bare treats a file const as a constant and a file global as a global,
// from the file's own module table alone (section 6.1).
fn test_resolver_bare_const_and_global() {
	content := 'const MaxValue = 10\n' +
		'__global counter int\n' +
		'fn main() {}\n'
	lines := content.split_into_lines()
	lexed, _ := lex_v_source(content)
	facts := build_file_facts(lines, lexed)
	mut r := new_resolver(build_module_table(&facts), lines)
	const_info := r.resolve_bare('MaxValue') or {
		assert false, 'MaxValue not resolved'
		SemSymbol{}
	}
	assert const_info.class == .constant, 'MaxValue resolves as a constant'
	global_info := r.resolve_bare('counter') or {
		assert false, 'counter not resolved'
		SemSymbol{}
	}
	assert global_info.class == .global, 'counter resolves as a global'
	assert global_info.mutable, 'a file global is mutable'
	unknown := r.resolve_bare('not_a_symbol')
	assert unknown == none, 'an unknown name resolves to none'
}

// A bare call to an unresolved name — a stdlib, imported or sibling function the
// file's own module table does not know — keeps the heuristic `function` kind. It
// must not be demoted to a `type` just because the fallback SemSymbol{} defaults
// to class `.typ` (contract sem_resolve.v:8-13): only a real resolved `.typ`
// answer demotes.
fn test_resolver_unresolved_bare_call_keeps_function() {
	content := "fn main() { println('x') }\n"
	lines := content.split_into_lines()
	without := tokenize_v_source(content)
	with := sem_test_resolve(content)
	// Baseline: `println(` is a function call.
	base := sem_r_find(without, lines, 0, 'println')
	assert base.len == 1 && base[0].type_idx == sem_tok_function, 'baseline println is a function'
	// `println` is not in the file's module table, so resolution must leave the
	// heuristic kind in place instead of demoting it to a type.
	use := sem_r_find(with, lines, 0, 'println')
	assert use.len == 1, 'one println token, got ${use.len}'
	assert use[0].type_idx == sem_tok_function, 'unresolved bare call keeps the function kind'
}

// A bare call to a lowercase-named declared type still demotes to `type`: the
// resolver has a real `.typ` answer for it. This complements the unresolved-call
// test above and guards the `.typ`-only demotion path.
fn test_resolver_unresolved_call_keeps_function_but_type_demotes() {
	content := 'struct widget { x int }\n' +
		'fn main() { w := widget{5}\n\t_ = widget(w)\n\tunknown_call(w) }\n'
	lines := content.split_into_lines()
	without := tokenize_v_source(content)
	with := sem_test_resolve(content)
	// `widget(w)` is a type conversion: resolves as `type`.
	conv := sem_r_find(with, lines, 2, 'widget')
	assert conv.len == 1 && conv[0].type_idx == sem_tok_type, 'widget(w) demotes to type'
	base := sem_r_find(without, lines, 2, 'widget')
	assert base.len == 1 && base[0].type_idx == sem_tok_function, 'baseline widget(w) is a function'
	// `unknown_call(w)` is not declared anywhere, so it stays a function.
	uc := sem_r_find(with, lines, 3, 'unknown_call')
	assert uc.len == 1 && uc[0].type_idx == sem_tok_function, 'unresolved bare call stays a function'
}

// A reference to a file const keeps its `variable` kind and gains the constant
// modifier through the classifier's bound path (already phase 2 final).
fn test_resolver_const_reference_stable() {
	content := 'const MaxValue = 10\n' +
		'fn main() { n := MaxValue }\n'
	lines := content.split_into_lines()
	a := tokenize_v_source(content)
	b := sem_test_resolve(content)
	// The resolver must not change a bound const reference's span or kind.
	use_a := sem_r_find(a, lines, 1, 'MaxValue')
	use_b := sem_r_find(b, lines, 1, 'MaxValue')
	assert use_a.len == use_b.len && use_a.len == 1, 'one MaxValue reference each pass'
	assert use_a[0].type_idx == use_b[0].type_idx, 'resolver keeps the const kind stable'
	assert use_a[0].mod_bits == use_b[0].mod_bits, 'resolver keeps the const modifier stable'
}

// A reference to a file global keeps its modifier through the resolve pass.
fn test_resolver_global_reference_stable() {
	content := '__global counter int\n' +
		'fn main() { counter++ }\n'
	lines := content.split_into_lines()
	a := tokenize_v_source(content)
	b := sem_test_resolve(content)
	use_a := sem_r_find(a, lines, 1, 'counter')
	use_b := sem_r_find(b, lines, 1, 'counter')
	assert use_a.len == 1 && use_b.len == 1, 'one counter reference each pass'
	assert use_b[0].mod_bits & sem_mod_mutable != 0, 'global use carries the mutable modifier'
	assert use_a[0].mod_bits == use_b[0].mod_bits, 'resolver keeps the global modifier stable'
}

// A method call on a receiver typed as a file struct stays a `method` (the
// heuristic already said method, and the module table confirms it).
fn test_resolver_method_call_keeps_method() {
	content := 'struct Vec2 { x int\n y int }\n' +
		'fn (v Vec2) mag() int { return 0 }\n' +
		'fn main() { p := Vec2{0, 0}\n\tq := p.mag() }\n'
	lines := content.split_into_lines()
	tokens := sem_test_resolve(content)
	use := sem_r_find(tokens, lines, 4, 'mag')
	assert use.len == 1, 'one mag() call, got ${use.len}'
	assert use[0].type_idx == sem_tok_method, 'method call `p.mag()` stays a method'
}

// A callable field `.callback(...)`, where `callback` is a file struct field,
// resolves as a `property` and not a `method`.
fn test_resolver_callable_field_is_property() {
	content := 'struct Handler { callback fn () }\n' +
		'fn main() { h := Handler{}\n\th.callback() }\n'
	lines := content.split_into_lines()
	without := tokenize_v_source(content)
	with := sem_test_resolve(content)
	use := sem_r_find(with, lines, 2, 'callback')
	assert use.len == 1, 'one callback() call, got ${use.len}'
	assert use[0].type_idx == sem_tok_property, 'callable field `.callback()` is a property'
	base := sem_r_find(without, lines, 2, 'callback')
	assert base.len == 1 && base[0].type_idx == sem_tok_method, 'baseline callback() is a method'
}

// A method reference without a call (`.method` as a value) is promoted from a
// `property` to a `method`.
fn test_resolver_method_reference_is_method() {
	content := 'struct Vec2 { x int\n y int }\n' +
		'fn (v Vec2) mag() int { return 0 }\n' +
		'fn main() { p := Vec2{0, 0}\n\tq := p.mag }\n'
	lines := content.split_into_lines()
	without := tokenize_v_source(content)
	with := sem_test_resolve(content)
	use := sem_r_find(with, lines, 4, 'mag')
	assert use.len == 1, 'one mag reference, got ${use.len}'
	assert use[0].type_idx == sem_tok_method, 'method reference `.mag` is a method'
	base := sem_r_find(without, lines, 4, 'mag')
	assert base.len == 1 && base[0].type_idx == sem_tok_property, 'baseline `.mag` is a property'
}

// A field access on a receiver typed as a file struct is a `property`. The
// classifier already gives `.x` (no call parens) a `property`, so the resolver
// keeps it stable. (The analogous callable-field and method-reference swaps are
// covered above; `mut:` field mutability is a phase 4 concern.)
fn test_resolver_field_access_is_property() {
	content := 'struct Vec2 { mut:\n\tx int\n}\n' +
		'fn (v Vec2) set() { v.x = 1 }\n'
	lines := content.split_into_lines()
	tokens := sem_test_resolve(content)
	use := sem_r_find(tokens, lines, 3, 'x')
	assert use.len == 1, 'one x access, got ${use.len}'
	assert use[0].type_idx == sem_tok_property, 'field access `.x` is a property'
}

// The resolver never re-spans: token positions and lengths are byte-identical
// to the resolver-free tokenizer for the same content.
fn test_resolver_preserves_spans() {
	content := 'const Accel = 2\n' +
		'struct Body { cb fn () }\n' +
		'fn (b Body) vel() {}\n' +
		'fn main() { x := Accel\n\ty := b.vel() }\n'
	a := tokenize_v_source(content)
	b := sem_test_resolve(content)
	assert a.len == b.len, 'same token count, got ${a.len} vs ${b.len}'
	for i in 0 .. a.len {
		assert a[i].line == b[i].line, 'line ${i}'
		assert a[i].start == b[i].start, 'start ${i}'
		assert a[i].length == b[i].length, 'length ${i}'
	}
}
