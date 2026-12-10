module main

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
	assert rec.mutable
	param := facts.binding_at('value', 5, 8) or {
		assert false, 'param not visible in body'
		return
	}
	assert param.kind == .parameter
	assert param.mutable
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
	key := field_key.filter(it.type_idx == sem_tok_property)
	assert key.len == 1 && key[0].mod_bits & sem_mod_declaration == 0, 'struct-literal field key carries no declaration'
	// A reference/use site of `limit` (line 7 body) must NOT carry declaration.
	limit_use := tok(tokenize_v_source(content), 7, 'limit')
	use := limit_use.filter(it.mod_bits & sem_mod_constant != 0)
	assert use.len == 1 && use[0].mod_bits & sem_mod_declaration == 0, 'const use site carries no declaration'
}
