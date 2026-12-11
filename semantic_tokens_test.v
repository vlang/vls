module main

// V interpolates only `${expr}` in strings; an unbraced `$name` is plain text
// (V prints it as it is), so it stays inside the string token.
fn test_unbraced_dollar_name_is_string_text() {
	line := "\tprintln('a: \$name.len and \$u.name b')"
	tokens := tokenize_v_source('fn main() {\n${line}\n}\n').filter(it.line == 1)
	quote := line.index_u8(`'`)
	strings := tokens.filter(it.type_idx == sem_tok_string)
	assert strings.len == 1, strings.str()
	assert strings[0].start == quote
	assert strings[0].length == line.len - 1 - quote
	assert !tokens.any(it.start > quote && it.type_idx != sem_tok_string), tokens.str()
}

// A braced interpolation is code: the string tokens stop around it and its
// identifiers get tokens of their own.
fn test_braced_interpolation_is_code() {
	line := "\tprintln('a: \${name.len} b')"
	tokens := tokenize_v_source('fn main() {\n\tname := 1\n${line}\n}\n').filter(it.line == 2)
	strings := tokens.filter(it.type_idx == sem_tok_string)
	assert strings.len == 2, strings.str()
	name_col := line.index('name') or { -1 }
	assert tokens.any(it.start == name_col && it.type_idx != sem_tok_string), tokens.str()
}

// A range (`a..b`, `a ... b`) always precedes its upper bound with a dot that is
// itself part of the `..` / `...` operator, never a member-access dot. Such a
// bound is a value expression, not a property. Regression for range bounds being
// misclassified as `property`.
fn test_range_bound_is_not_a_property() {
	lines_content := ['for i in 0..limit {', '\t_ = i', '}', 'part := values[0..count]',
		'from := start .. finish']
	body := lines_content.join('\n')
	full := 'fn f() {\n${body}\n}\n'
	split_lines := full.split_into_lines()
	tokens := tokenize_v_source(full)
	for name in ['limit', 'count', 'finish'] {
		toks := tokens.filter(it.type_idx == sem_tok_property
			&& split_lines[it.line][it.start..it.start + it.length] == name)
		// A genuine range upper bound must never be a property token.
		assert toks.len == 0, '${name} became a property: ${tokens}'
	}
	// The value-expression bound still resolves as a variable.
	for name in ['limit', 'count', 'finish', 'start'] {
		assert tokens.any(it.type_idx == sem_tok_variable
			&& split_lines[it.line][it.start..it.start + it.length] == name), '${name} expected a variable token: ${tokens}'
	}
}

// A genuine member access keeps its call/field classification; only the dot of a
// range operator refutes `property`.
fn test_member_access_preserved_next_to_ranges() {
	content := 'fn f(s S, arr []int) {\n\ta := s.field\n' +
		'b := s.call()\n\tfor i in 0..arr.len {\n\t\t_ = i\n\t}\n}\n'
	lines := content.split_into_lines()
	tokens := tokenize_v_source(content)
	// `s.field` is a real field access.
	field := tokens.filter(it.type_idx == sem_tok_property
		&& lines[it.line][it.start..it.start + it.length] == 'field')
	assert field.len == 1, tokens.str()
	// `s.call()` is a real method call.
	call := tokens.filter(it.type_idx == sem_tok_method
		&& lines[it.line][it.start..it.start + it.length] == 'call')
	assert call.len == 1, tokens.str()
	// `arr.len` — the member of the range upper-bound expression — stays a property.
	len_tok := tokens.filter(it.type_idx == sem_tok_property
		&& lines[it.line][it.start..it.start + it.length] == 'len')
	assert len_tok.len == 1, tokens.str()
	// `arr` (the lower-expr start of the range bound) is a parameter, never a property.
	assert !tokens.any(it.type_idx == sem_tok_property
		&& lines[it.line][it.start..it.start + it.length] == 'arr'), tokens.str()
}

// sem_em_find returns every token of `name` on `line` in `tokens`, mirroring the
// assertion helper `sem_r_find` from sem_resolve_test.v (same package, shared by
// every _test.v in the module).
fn sem_em_find(tokens []SemToken, lines []string, line int, name string) []SemToken {
	l := if line < lines.len { lines[line] } else { '' }
	return tokens.filter(it.line == line && l[it.start..it.start + it.length] == name)
}

// sem_em_resolve is the pure stage 3 pipeline (lex, facts, classify, then correct
// provisional tokens from the file's own module table). It mirrors the phase-3
// helper `sem_test_resolve` from sem_resolve_test.v but lives in this file, so a
// `-run-only` run that compiles only this file still has it available.
fn sem_em_resolve(content string) []SemToken {
	s := stage12_for(content)
	mut r := new_resolver(build_module_table(&s.facts), s.lines)
	return r.correct(&s.facts, s.local, s.lines)
}

// The enumMember legend entry is the 15th type (index 14), in lockstep with the
// order declared in semantic_token_types(). This pins both the constant and the
// wire name, and guarantees the legend array grew by exactly one element over
// the documented 14-type baseline.
fn test_enum_member_legend_lockstep() {
	types := semantic_token_types()
	assert types[sem_tok_enum_member] == 'enumMember', types.str()
	assert types.len == 15, 'legend must have grown to 15 entries, got ${types.len}'
	// The new entry is the final one: the pre-existing 14 types keep their order.
	assert types[..14] == ['keyword', 'comment', 'string', 'number', 'type', 'function', 'method',
		'property', 'variable', 'namespace', 'macro', 'parameter', 'receiverParameter', 'attribute']
}

// A plain enum value declaration (`enum Color { red green }`) is an enumMember
// with the declaration modifier, classified without any resolution; a method
// declaration in the same file keeps its method kind. (A struct field use
// `s.f` staying `property` is asserted by the dotted-use test below.)
fn test_enum_member_declaration_is_enum_member() {
	content := 'enum Color { red green }\nstruct S {\n\tf int\n}\nfn (s S) m() {}\n'
	lines := content.split_into_lines()
	tokens := tokenize_v_source(content)
	// Enum value declarations on line 0 are enumMember with <declaration>.
	for value in ['red', 'green'] {
		toks := sem_em_find(tokens, lines, 0, value)
		assert toks.len == 1, '${value} declaration, got ${toks.len}: ${tokens}'
		assert toks[0].type_idx == sem_tok_enum_member, '${value} is enumMember, got ${toks[0].type_idx}'
		assert toks[0].mod_bits & sem_mod_declaration != 0, '${value} carries <declaration>'
	}
	// The struct field declaration carries the declaration modifier and the
	// method declaration stays a method.
	field := sem_em_find(tokens, lines, 2, 'f')
	assert field.len == 1, 'field decl present: ${field}'
	assert field[0].mod_bits & sem_mod_declaration != 0, 'field decl has <declaration>: ${field}'
	meth := sem_em_find(tokens, lines, 4, 'm')
	assert meth.len == 1 && meth[0].type_idx == sem_tok_method, 'method decl is method: ${meth}'
}

// Dotted enum value uses resolve to enumMember from the file's own enum under
// the resolver, while a genuine struct field stays a property, a method call
// stays a method, and a builtin `.len` stays a property.
fn test_enum_member_dotted_use_resolves() {
	content := 'enum Color { red green }\nstruct S { f int\n\tg int }\n' +
		'fn (s S) call() {}\nfn main() {\n\t_ := Color.red\n\tc := Color.green\n' +
		'\tmatch _ { Color.red {}\n\t\tColor.green {} }\n' +
		'\tb := S{1, 2}\n\t_ = b.f\n\t_ = b.call()\n\tarr := [1, 2]\n\t_ = arr.len\n}\n'
	lines := content.split_into_lines()
	tokens := sem_em_resolve(content)
	word_has := fn [lines] (tok SemToken, name string) bool {
		return lines[tok.line][tok.start..tok.start + tok.length] == name
	}
	is_dotted_use := fn [lines] (tok SemToken) bool {
		return tok.start > 0 && lines[tok.line][tok.start - 1] == `.`
	}
	// Every dotted enum value use (`Color.red`, `c := Color.green`, the match
	// arms and the match subject use) is enumMember.
	assert tokens.any(it.type_idx == sem_tok_enum_member
		&& word_has(it, 'red') && is_dotted_use(it)), tokens.str()
	assert tokens.any(it.type_idx == sem_tok_enum_member
		&& word_has(it, 'green') && is_dotted_use(it)), tokens.str()
	// Genuine struct field / method / builtin member accesses are not enumMember.
	assert !tokens.any((it.type_idx == sem_tok_enum_member && word_has(it, 'f'))
		|| (it.type_idx == sem_tok_enum_member && word_has(it, 'call'))
		|| (it.type_idx == sem_tok_enum_member && word_has(it, 'len'))), tokens.str()
	// The dotted struct field use is a property, the method call a method, `.len`
	// a property.
	field := tokens.filter(it.type_idx == sem_tok_property && word_has(it, 'f')
		&& is_dotted_use(it))
	assert field.len == 1, 'b.f is property: ${field}'
	call := tokens.filter(it.type_idx == sem_tok_method && word_has(it, 'call')
		&& is_dotted_use(it))
	assert call.len == 1, 'b.call() is method: ${call}'
	len_tok := tokens.filter(it.type_idx == sem_tok_property && word_has(it, 'len')
		&& is_dotted_use(it))
	assert len_tok.len == 1, 'arr.len is property: ${len_tok}'
}

// sem_em_shorthand collects the tokens of `value` that are used as a bare
// shorthand member (`match c { .red {} }`): the `.name` dot is preceded by a
// non-identifier boundary, unlike a dotted `Color.red` reference.
fn sem_em_shorthand(tokens []SemToken, lines []string, value string) []SemToken {
	mut out := []SemToken{}
	for tok in tokens {
		if lines[tok.line][tok.start..tok.start + tok.length] != value || tok.start == 0 {
			continue
		}
		if lines[tok.line][tok.start - 1] != `.` {
			continue
		}
		// The dot itself must sit at a non-identifier boundary (`\t.red`, `{.red`,
		// `,.red`), not after a receiver name as in `Color.red`.
		if tok.start - 2 < 0 {
			out << tok
			continue
		}
		before := lines[tok.line][tok.start - 2]
		is_letter := (before >= `a` && before <= `z`) || (before >= `A` && before <= `Z`)
		is_digit := before >= `0` && before <= `9`
		if !is_letter && !is_digit && before != `_` {
			out << tok
		}
	}
	return out
}

// A shorthand enum value use (`match c { .red {} }`) where the file has exactly
// one enum declaring `red` resolves the bare `.red` to enumMember via the
// file-local owner inference.
fn test_enum_member_shorthand_match_resolves_file_local() {
	content := 'enum Color { red green }\nfn main() {\n\tc := Color.red\n' +
		'\tmatch c {\n\t\t.red {}\n\t\t.green {}\n\t}\n}\n'
	lines := content.split_into_lines()
	tokens := sem_em_resolve(content)
	for value in ['red', 'green'] {
		shorthand := sem_em_shorthand(tokens, lines, value)
		assert shorthand.len == 1, 'shorthand .${value} resolves, got ${shorthand.len}: ${tokens}'
		assert shorthand[0].type_idx == sem_tok_enum_member, '.${value} is enumMember, got ${shorthand[0].type_idx}'
	}
}

// sem_em_app_resolve runs the full phase-4 pipeline (stage 1-2 then correct_app
// via resolve_local) over a fresh in-memory App, so a shorthand enum case arm
// can be typed from the match subject's type. It uses only production entry
// points (stage12_for / resolve_local), so it does not depend on the test
// helpers of another _test.v file (which -run-only does not always compile).
fn sem_em_app_resolve(content string) []SemToken {
	s := stage12_for(content)
	mut app := &App{}
	return resolve_local(mut app, 'file:///sem_em_shorthand.v', content, 'full', &s)
}

// The same shorthand resolve works through the full app pipeline
// (phase-4 `correct_app`), where a match case arm `.red` against a variable
// typed `Color` is the canonical enum-member use.
fn test_enum_member_shorthand_match_resolves_app() {
	content := 'module main\n\nenum Color { red green }\n\nfn pick(c Color) string {\n' +
		'\tmut out := ""\n\tfor _ in 0 .. 1 {\n' +
		'\t\tout = match c {\n\t\t\t.red { "r" }\n\t\t\t.green { "g" }\n\t\t}\n' +
		'\t}\n\treturn out\n}\n'
	lines := content.split_into_lines()
	tokens := sem_em_app_resolve(content)
	for value in ['red', 'green'] {
		shorthand := sem_em_shorthand(tokens, lines, value)
		assert shorthand.len == 1, 'app shorthand .${value} resolves, got ${shorthand.len}: ${tokens}'
		assert shorthand[0].type_idx == sem_tok_enum_member, 'app .${value} is enumMember, got ${shorthand[0].type_idx}'
	}
}

// A reserved V keyword reused as an enum value (`enum State { type for }`) is
// declared as enumMember with <declaration>, and its dotted uses `State.type` /
// `State.for` are enumMember, never `keyword`.
fn test_enum_member_reserved_keyword_value_decl_and_use() {
	content := 'enum State { type for }\nfn main() {\n\t_ := State.type\n\t_ := State.for\n}\n'
	lines := content.split_into_lines()
	// Declaration site (classify only): the reused keywords are enumMember.
	decl := tokenize_v_source(content)
	for i, value in ['type', 'for'] {
		toks := sem_em_find(decl, lines, 0, value)
		assert toks.len == 1, '${value} decl, got ${toks.len}: ${decl}'
		assert toks[0].type_idx == sem_tok_enum_member, '${value} decl is enumMember, got ${toks[0].type_idx}'
		assert toks[0].mod_bits & sem_mod_declaration != 0, '${value} decl has <declaration>'
	}
	// Use site (resolved): `State.type` / `State.for` are enumMember, never keyword.
	use := sem_em_resolve(content)
	for i, value in ['type', 'for'] {
		toks := sem_em_find(use, lines, i + 2, value)
		assert toks.len == 1, '${value} use, got ${toks.len}: ${use}'
		assert toks[0].type_idx == sem_tok_enum_member, '${value} use is enumMember, got ${toks[0].type_idx}'
		assert toks[0].type_idx != sem_tok_keyword, '${value} use must never be a keyword'
	}
}
