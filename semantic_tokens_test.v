module main

import json2
import os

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

// A single-quoted string inside a multi-line interpolation body must lex as a
// string even when it appears right after a `(` and contains a `}`. Before the
// fix interp_brace_end unconditionally skipped `'x` as a lifetime (because the
// previous byte was `(`), so it never saw the closing quote and mistook the `}`
// inside the string for the body's closing brace, putting the interpolation's
// real `}` (and everything after it) at the wrong byte.
fn test_interp_body_single_quote_brace_is_string_content() {
	// `s := "a\n${foo +\nf('x}')} b"` — the `'x}'` string sits in the body of
	// the interpolation that opened on line 1, on a line after it.
	content := 's := "a\n\${foo +\nf(\'x}\')} b"\n'
	lines := content.split_into_lines()
	tokens, _ := lex_v_source(content)
	t2 := tokens.filter(it.line == 2)
	// Line 2 is `f('x}')} b"`: byte 2 open quote, 4 the `}` inside the string,
	// 5 close quote, 6 `)`, 7 the interpolation body's real `}`.
	// The inner `'x}'` is one string_text token whose `}` is string content,
	// not a delimiter, and that body's real `}` closes the interpolation.
	inner := t2.filter(it.kind == .string_text && it.start == 2)
	assert inner.len == 1, "inner `'x}'` string_text token present, got ${t2}"
	inner_txt := lines[2][inner[0].start..inner[0].start + inner[0].len]
	assert inner_txt == "'x}'", 'inner string keeps its `}`, got "${inner_txt}"'
	// The interpolation's own closing `}` (byte 7) is the token, not the `}`
	// on byte 4 inside the string. Line 1's `${` opener has no token; the body
	// closes on line 2.
	assert t2.any(it.kind == .interpolation && it.start == 7), 'interp closes at byte 7, got ${t2}'
	assert !t2.any(it.kind == .interpolation && it.start == 4), '`}` inside the string is not the close, got ${t2}'

	// The same string may carry a space before the `}` (`f('x }')`); the closing
	// quote still lands, in the body, before the interpolation's own `}`.
	content2 := 's := "a\n\${foo +\nf(\'x }\')} b"\n'
	lines2 := content2.split_into_lines()
	tokens2, _ := lex_v_source(content2)
	t2b := tokens2.filter(it.line == 2)
	inner2 := t2b.filter(it.kind == .string_text && it.start == 2)
	assert inner2.len == 1, "inner `'x }'` string_text token present, got ${t2b}"
	assert lines2[2][inner2[0].start..inner2[0].start + inner2[0].len] == "'x }'", t2b.str()
	assert t2b.any(it.kind == .interpolation && it.start == 8), 'interp closes at byte 8, got ${t2b}'
	assert !t2b.any(it.kind == .interpolation && it.start == 5), '`}` inside the spaced string is not the close, got ${t2b}'
}

// The same single-quoted string inside a multi-line interpolation body must also
// lex as a string when the body's real closing `}` is on a LATER line. Before
// the fix interp_quote_opens_string only looked for a closing `}` after the
// quoted run on the current line, so when that run was followed by more body
// code (rather than the body's own close), the `'x` was skipped as a lifetime,
// the `}` inside the string was taken as the body's close, and the later-line
// closing `}` — plus everything on it — was swallowed as literal string
// continuation.
fn test_interp_body_single_quote_brace_is_string_content_later_line_close() {
	// `s := "a\n${foo +\nf('x}') +\nmore}"` — the interpolation body opens on
	// line 1 and closes with `}` on line 3; line 2 holds `f('x}') +`.
	content := 's := "a\n\${foo +\nf(\'x}\') +\nmore}"\n'
	lines := content.split_into_lines()
	tokens, _ := lex_v_source(content)
	t2 := tokens.filter(it.line == 2)
	// Line 2 is `f('x}') +`: byte 2 open quote, 4 the `}` inside the string, 5
	// close quote, 6 `)`, 7 `+`. The inner `'x}'` is one string_text token.
	inner := t2.filter(it.kind == .string_text && it.start == 2)
	assert inner.len == 1, "inner `'x}'` string_text token present, got ${t2}"
	assert lines[2][inner[0].start..inner[0].start + inner[0].len] == "'x}'", 'inner string keeps its `}`, got "${lines[2][inner[0].start..inner[0].start + inner[0].len]}"'
	// The `}` at byte 4 is string content, not the interpolation's close.
	assert !t2.any(it.kind == .interpolation && it.start == 4), '`}` inside the string is not the close, got ${t2}'
	// The body's real close `}` is on line 3 `more}` at byte 4.
	t3 := tokens.filter(it.line == 3)
	assert t3.any(it.kind == .interpolation && it.start == 4), 'interp closes on line 3 byte 4, got ${t3}'
	// Line 3 is code (`more` identifier, `}` close) plus the resumed outer
	// literal's `"` at byte 5 — not the whole line swallowed as a string.
	t3s := t3.filter(it.kind == .string_text)
	assert t3s.len == 1 && t3s[0].start == 5 && t3s[0].len == 1, 'line 3 only holds the outer `"`, got ${t3}'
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
		toks := tokens.filter(it.type_idx == sem_tok_field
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
	field := tokens.filter(it.type_idx == sem_tok_field
		&& lines[it.line][it.start..it.start + it.length] == 'field')
	assert field.len == 1, tokens.str()
	// `s.call()` is a real method call.
	call := tokens.filter(it.type_idx == sem_tok_method
		&& lines[it.line][it.start..it.start + it.length] == 'call')
	assert call.len == 1, tokens.str()
	// `arr.len` — the member of the range upper-bound expression — stays a field.
	len_tok := tokens.filter(it.type_idx == sem_tok_field
		&& lines[it.line][it.start..it.start + it.length] == 'len')
	assert len_tok.len == 1, tokens.str()
	// `arr` — the lower-expr start of the range bound — must not be a field.
	assert !tokens.any(it.type_idx == sem_tok_field
		&& lines[it.line][it.start..it.start + it.length] == 'arr'), tokens.str()
}

// sem_em_find returns every token of `name` on `line` in `tokens`, mirroring the
// assertion helper `sem_r_find` from sem_resolve_test.v (same package, shared by
// every _test.v in the module).
fn sem_em_find(tokens []SemToken, lines []string, line int, name string) []SemToken {
	l := if line < lines.len { lines[line] } else { '' }
	return tokens.filter(it.line == line && l[it.start..it.start + it.length] == name)
}

// sem_em_resolve runs the file-only resolution pipeline (lex, facts, classify,
// then correct provisional tokens from the file's own module table). It mirrors
// the helper `sem_test_resolve` from sem_resolve_test.v but lives in this file,
// so a `-run-only` run that compiles only this file still has it available.
fn sem_em_resolve(content string) []SemToken {
	s := build_stage_local(content)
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
		'field', 'variable', 'namespace', 'macro', 'parameter', 'receiverParameter', 'attribute']
}

// A plain enum value declaration (`enum Color { red green }`) is an enumMember
// with the declaration modifier, classified without any resolution; a method
// declaration in the same file keeps its method kind. (A struct field use
// `s.f` staying `field` is asserted by the dotted-use test below.)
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

// A method whose name collides with a V builtin function (e.g. `free`, `copy`,
// `error`) must still be a `method`, not the bare `function` kind the builtin
// heuristic would claim. Classification decides this from the declaration
// position itself (`fn (receiver Type) name(`), so it holds in classify-only
// and after resolution; a genuine bare use of the builtin stays a function.
fn test_method_named_after_builtin_is_method() {
	content := 'import os\nstruct Foo {}\nfn (f Foo) free() {}\nfn (f Foo) error() {}\n' +
		"fn main() { _ := os.read_file('x').len }\n"
	lines := content.split_into_lines()
	// Classify-only run: the method declaration names are methods.
	plain := tokenize_v_source(content)
	// `free` is on line 2, `error` on line 3 (both methods on `Foo`).
	mut decl := sem_em_find(plain, lines, 2, 'free')
	assert decl.len == 1, 'free decl token, got ${decl.len}: ${plain}'
	assert decl[0].type_idx == sem_tok_method, 'free decl is method, got ${decl[0].type_idx}'
	assert decl[0].mod_bits & sem_mod_declaration != 0, 'free carries <declaration>'
	decl = sem_em_find(plain, lines, 3, 'error')
	assert decl.len == 1, 'error decl token, got ${decl.len}: ${plain}'
	assert decl[0].type_idx == sem_tok_method, 'error decl is method, got ${decl[0].type_idx}'
	assert decl[0].mod_bits & sem_mod_declaration != 0, 'error carries <declaration>'
	// After resolution the method declarations stay methods.
	resolved := sem_em_resolve(content)
	decl = sem_em_find(resolved, lines, 2, 'free')
	assert decl.len == 1, 'free resolved token, got ${decl.len}: ${resolved}'
	assert decl[0].type_idx == sem_tok_method, 'free resolved stays method, got ${decl[0].type_idx}'
	decl = sem_em_find(resolved, lines, 3, 'error')
	assert decl.len == 1, 'error resolved token, got ${decl.len}: ${resolved}'
	assert decl[0].type_idx == sem_tok_method, 'error resolved stays method, got ${decl[0].type_idx}'
}

// A method whose receiver type itself contains a parenthesised group (a
// function-typed receiver like `fn (cb fn (n int) int) name(...)`) must still
// have its NAME classified as a method. is_method_declaration_identifier locates
// the receiver's closing `)` to find the name; taking the FIRST `)` after `fn (`
// lands inside the nested receiver type and misses the method name entirely.
fn test_method_decl_with_function_typed_receiver_is_method() {
	// `fn (cb fn (n int) int) callBack(n int) int` — receiver type `fn (n int) int`
	// holds a nested paren group, so the first `)` after `fn (` is inside the
	// receiver. `callBack` is still a method declaration name.
	content := 'struct A {}\n' +
		'fn (cb fn (n int) int) callBack(n int) int {\n\treturn cb(n)\n}\n' +
		'fn (a A) run() {}\n'
	lines := content.split_into_lines()
	tokens := tokenize_v_source(content)
	cb := sem_em_find(tokens, lines, 1, 'callBack')
	assert cb.len == 1, 'method name callBack present, got ${cb.len}: ${tokens}'
	assert cb[0].type_idx == sem_tok_method, 'callBack is a method, got ${cb[0].type_idx}'
	assert cb[0].mod_bits & sem_mod_declaration != 0, 'callBack carries <declaration>'
	// A plain receiver method in the same file is unaffected.
	run := sem_em_find(tokens, lines, 4, 'run')
	assert run.len == 1 && run[0].type_idx == sem_tok_method, 'plain method run stays a method, got ${run}'
}

// A return value type inside a function type (`fn (params) Ret`, used as a field
// type, an fn-call/assign value, or a type alias RHS) reads to the declaration
// heuristic as `fn (...)` then an identifier, exactly like a method declaration
// header `fn (receiver Type) name`. Requiring the identifier to be followed by
// its own `(` keeps a method's NAME a method while a function type's RETURN TYPE
// stays a `type` (for the conventionally uppercase name) instead of being
// misclassified as a method; a lowercase-named return type falls back to a
// plain `variable`, never a method.
fn test_ret_type_in_function_type_is_type_not_method() {
	content := 'struct S { cb fn (a int) CustomT }\n' +
		'type Alias = fn (int) CustomT\n' +
		'typedef := fn (a int) CustomT\n' +
		'type LowerAlias = fn (int) customt\n'
	lines := content.split_into_lines()
	// Classify-only: the uppercase return type is a `type` wherever it appears.
	plain := tokenize_v_source(content)
	for line in [0, 1, 2] {
		occurrences := sem_em_find(plain, lines, line, 'CustomT')
		assert occurrences.len == 1, 'one CustomT ret-type on line ${line}, got ${occurrences.len}: ${plain}'
		assert occurrences[0].type_idx == sem_tok_type, 'CustomT ret-type is a type on line ${line}, got ${occurrences[0].type_idx}: ${plain}'
	}
	// A lowercase-named return type is never a method (it falls back to variable).
	lower := sem_em_find(plain, lines, 3, 'customt')
	assert lower.len == 1, 'one customt ret-type on line 3, got ${lower.len}: ${plain}'
	assert lower[0].type_idx != sem_tok_method, 'customt ret-type is not a method, got ${lower[0].type_idx}'
	// A real method declaration still classifies as a method after the change.
	mtokens := tokenize_v_source('fn (s S) m() {}\nstruct S {}\n')
	mline := 'fn (s S) m() {}'
	meth := mtokens.filter(it.line == 0 && mline[it.start..it.start + it.length] == 'm')
	assert meth.len == 1, 'method m token, got ${meth.len}: ${mtokens}'
	assert meth[0].type_idx == sem_tok_method, 'real method m stays method, got ${meth[0].type_idx}'
}

// A struct/union/interface field whose name shadows a V keyword or builtin is
// still a `field`, both at its declaration and when accessed through a dot. A
// keyword-named field (`struct S { type int }`) lexes as a keyword, so it must
// be routed into field-member handling in the facts builder; a builtin-named
// field (`free`, `string`) lexes as an identifier, so its declaration already
// records the member. At a dotted USE the member path decides by the receiver's
// members, so both stay `field` (never `keyword`/`type`/`function`).
fn test_keyword_and_builtin_shadowing_fields() {
	// Declaration positions: keyword- and builtin-named fields across struct,
	// union and interface are fields with the <declaration> modifier.
	content := 'struct S {\n\ttype int\n\tfor Foo\n\tfree Foo\n}\nunion U {\n\tmatch Foo\n\tstring int\n}\n' +
		'interface I {\n\tin Foo\n\tprint Foo\n}\nstruct Foo {}\n'
	lines := content.split_into_lines()
	plain := tokenize_v_source(content)
	// struct: line1=`type int`, line2=`for Foo`, line3=`free Foo`
	assert sem_em_find(plain, lines, 1, 'type')[0].type_idx == sem_tok_field, 'struct keyword field `type` is a field, got ${sem_em_find(plain, lines, 1, 'type')[0].type_idx}'
	assert sem_em_find(plain, lines, 2, 'for')[0].type_idx == sem_tok_field, 'struct keyword field `for` is a field, got ${sem_em_find(plain, lines, 2, 'for')[0].type_idx}'
	assert sem_em_find(plain, lines, 3, 'free')[0].type_idx == sem_tok_field, 'struct builtin field `free` is a field, got ${sem_em_find(plain, lines, 3, 'free')[0].type_idx}'
	// union: line6=`match Foo`, line7=`string int`
	assert sem_em_find(plain, lines, 6, 'match')[0].type_idx == sem_tok_field, 'union keyword field `match` is a field, got ${sem_em_find(plain, lines, 6, 'match')[0].type_idx}'
	assert sem_em_find(plain, lines, 7, 'string')[0].type_idx == sem_tok_field, 'union builtin-type field `string` is a field, got ${sem_em_find(plain, lines, 7, 'string')[0].type_idx}'
	// interface: line10=`in Foo`, line11=`print Foo`
	assert sem_em_find(plain, lines, 10, 'in')[0].type_idx == sem_tok_field, 'interface keyword field `in` is a field, got ${sem_em_find(plain, lines, 10, 'in')[0].type_idx}'
	assert sem_em_find(plain, lines, 11, 'print')[0].type_idx == sem_tok_field, 'interface builtin field `print` is a field, got ${sem_em_find(plain, lines, 11, 'print')[0].type_idx}'
	// Every declaration carries the <declaration> modifier.
	mut names := ['type', 'for', 'free', 'match', 'string', 'in', 'print']
	mut decl_lines := [1, 2, 3, 6, 7, 10, 11]
	for i in 0 .. names.len {
		tok := sem_em_find(plain, lines, decl_lines[i], names[i])
		assert tok.len == 1, '${names[i]}@l${decl_lines[i]} decl present, got ${tok.len}'
		assert tok[0].mod_bits & sem_mod_declaration != 0, '${names[i]}@l${decl_lines[i]} has <declaration>, got ${tok[0].mod_bits}'
	}
	// Dotted USES of keyword- and builtin-named fields stay `field` after resolve.
	use_content := 'struct S {\n\ttype Foo\n\tfor Foo\n\tfree Foo\n}\nstruct Foo {}\nfn main() {\n\t' +
		's := S{}\n\t_ = s.type\n\t_ = s.for\n\t_ = s.free\n}\n'
	use_lines := use_content.split_into_lines()
	resolved := sem_em_resolve(use_content)
	// `s.type`/`s.for`/`s.free` are on lines 8, 9, 10.
	mut use := sem_em_find(resolved, use_lines, 8, 'type')
	assert use.len == 1, 'dotted use type@l8 present, got ${use.len}: ${resolved}'
	assert use[0].type_idx == sem_tok_field, 'dotted use type is field, got ${use[0].type_idx}'
	use = sem_em_find(resolved, use_lines, 9, 'for')
	assert use.len == 1, 'dotted use for@l9 present, got ${use.len}: ${resolved}'
	assert use[0].type_idx == sem_tok_field, 'dotted use for is field, got ${use[0].type_idx}'
	use = sem_em_find(resolved, use_lines, 10, 'free')
	assert use.len == 1, 'dotted use free@l10 present, got ${use.len}: ${resolved}'
	assert use[0].type_idx == sem_tok_field, 'dotted use free is field, got ${use[0].type_idx}'
}

// Dotted enum value uses resolve to enumMember from the file's own enum under
// the resolver, while a genuine struct field stays a field, a method call
// stays a method, and a builtin `.len` stays a field.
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
	// The dotted struct field use is a field, the method call a method, `.len`
	// a field.
	field := tokens.filter(it.type_idx == sem_tok_field && word_has(it, 'f')
		&& is_dotted_use(it))
	assert field.len == 1, 'b.f is field: ${field}'
	call := tokens.filter(it.type_idx == sem_tok_method && word_has(it, 'call')
		&& is_dotted_use(it))
	assert call.len == 1, 'b.call() is method: ${call}'
	len_tok := tokens.filter(it.type_idx == sem_tok_field && word_has(it, 'len')
		&& is_dotted_use(it))
	assert len_tok.len == 1, 'arr.len is field: ${len_tok}'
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

// sem_em_app_resolve runs the full app-aware pipeline (lex, facts, classify,
// then correct_app via resolve_local) over a fresh in-memory App, so a shorthand
// enum case arm can be typed from the match subject's type. It uses only
// production entry points (build_stage_local / resolve_local), so it does not
// depend on the test helpers of another _test.v file (which -run-only does not
// always compile).
fn sem_em_app_resolve(content string) []SemToken {
	s := build_stage_local(content)
	mut app := &App{}
	return resolve_local(mut app, 'file:///sem_em_shorthand.v', content, 'full', &s)
}

// The same shorthand resolve works through the full app pipeline
// (app-aware `correct_app`), where a match case arm `.red` against a variable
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

// A declared struct/interface field (`struct S { f int }`) is a `field` token
// with the declaration modifier at its declaration site, while an enum member
// declaration and a method declaration keep their kinds.
fn test_field_declaration_is_field() {
	content := 'enum Color { red }\nstruct S {\n\tf int\n\tg int\n}\nfn (s S) m() {}\n'
	lines := content.split_into_lines()
	tokens := tokenize_v_source(content)
	for i, value in ['f', 'g'] {
		toks := sem_em_find(tokens, lines, 2 + i, value)
		assert toks.len == 1, '${value} decl, got ${toks.len}: ${tokens}'
		assert toks[0].type_idx == sem_tok_field, '${value} decl is field, got ${toks[0].type_idx}'
		assert toks[0].mod_bits & sem_mod_declaration != 0, '${value} decl carries <declaration>'
	}
	// The enum member declaration stays enumMember, the method stays method.
	assert sem_em_find(tokens, lines, 0, 'red')[0].type_idx == sem_tok_enum_member, tokens.str()
	assert sem_em_find(tokens, lines, 5, 'm')[0].type_idx == sem_tok_method, tokens.str()
}

// A struct-literal key (`Person{ name: "x", age: 1 }`) is `field` — the key is a
// field of the literal's type — inside a `{ ... }` group.
fn test_field_struct_literal_key_is_field() {
	content := 'struct Person {\n\tname string\n\tage  int\n}\nfn main() {\n\tp := Person{ name: "x", age: 1 }\n}\n'
	lines := content.split_into_lines()
	tokens := tokenize_v_source(content)
	for value in ['name', 'age'] {
		toks := sem_em_find(tokens, lines, 5, value)
		assert toks.len == 1, '${value} key, got ${toks.len}: ${tokens}'
		assert toks[0].type_idx == sem_tok_field, '${value} struct-literal key is field, got ${toks[0].type_idx}'
		assert toks[0].type_idx != sem_tok_parameter, '${value} struct-literal key is NOT parameter'
	}
}

// C6: a struct-literal field key that shares a name with a file-global goto
// label stays a field; it must never be re-highlighted as a goto label. The
// goto label set is collected file-globally and unqualified, so the classifier
// recognises the enclosing `{` as a struct-literal brace (preceded by a type
// name) and keeps the field key a `field`, while the neighbouring real goto
// label and `goto` use are untouched.
fn test_goto_label_name_is_not_stolen_from_struct_field_key() {
	content := 'struct User {\n\tskip int\n}\nfn main() {\n\tgoto skip\n\tskip:\n\tu := User{ skip: 1 }\n}\n'
	lines := content.split_into_lines()
	tokens := tokenize_v_source(content)
	// The struct-literal field key `skip` on line 6 stays a field.
	field := sem_em_find(tokens, lines, 6, 'skip')
	assert field.len == 1, 'struct-literal field key present, got ${field.len}: ${tokens}'
	assert field[0].type_idx == sem_tok_field, 'field key is field, got ${field[0].type_idx}'
	// The real goto label declaration on line 5 is still a bare variable.
	label := sem_em_find(tokens, lines, 5, 'skip')
	assert label.len == 1, 'goto label present, got ${label.len}'
	assert label[0].type_idx == sem_tok_variable && label[0].mod_bits == 0, 'goto label is a bare variable'
	// The `goto skip` use on line 4 stays a variable.
	use := sem_em_find(tokens, lines, 4, 'skip')
	assert use.len == 1 && use[0].type_idx == sem_tok_variable, 'goto use is a variable'
}

// C7: a plain user top-level function that shadows a builtin name (`fn free()`)
// is not `default_library` at its declaration or at uses of the user binding,
// while a genuine unscoped builtin use (`print`) still is.
fn test_user_function_shadowing_builtin_is_not_default_library() {
	content := 'fn free() {}\nfn main() {\n\tfree()\n\tx := print\n}\n'
	lines := content.split_into_lines()
	tokens := tokenize_v_source(content)
	// The user `fn free` declaration on line 0 is not default_library.
	decl := sem_em_find(tokens, lines, 0, 'free')
	assert decl.len == 1, 'free decl present, got ${decl.len}'
	assert decl[0].mod_bits & sem_mod_default_library == 0, 'user free decl is not default_library'
	// The use of the user binding `free()` on line 2 is not default_library.
	use := sem_em_find(tokens, lines, 2, 'free')
	assert use.len == 1, 'free use present, got ${use.len}'
	assert use[0].mod_bits & sem_mod_default_library == 0, 'user free use is not default_library'
	// A genuine unscoped builtin use (`print`) keeps default_library.
	bt := sem_em_find(tokens, lines, 3, 'print')
	assert bt.len == 1 && bt[0].mod_bits & sem_mod_default_library != 0, 'unscoped builtin print keeps default_library'
}

// C8: a literal `fn (` inside a string or `//` comment that appears BEFORE the
// real `fn (receiver Type) name(` on the method line must not redirect
// is_method_declaration_identifier's offset. The method (named after a builtin,
// `free`) stays a `method`, never a bare `function` + default_library.
fn test_method_after_quoted_fn_paren_on_line_is_method() {
	// The physical line has a string containing `fn (` before the real
	// declaration. is_method_declaration_identifier reads the whole line for the
	// method-name token, so this proves the quote-aware scan skips the string's
	// `fn (` and still lands on the real `fn (f Foo) free(`.
	content := "x := 'cb fn (a int)' fn (f Foo) free() {}\n"
	lines := content.split_into_lines()
	tokens := tokenize_v_source(content)
	// `free` on line 0 is a method, not a bare function.
	decl := sem_em_find(tokens, lines, 0, 'free')
	assert decl.len == 1, 'free meth decl present, got ${decl.len}: ${tokens}'
	assert decl[0].type_idx == sem_tok_method, 'free is a method, got ${decl[0].type_idx}'
	assert decl[0].mod_bits & sem_mod_default_library == 0, 'method free is not default_library'
}

// A named-arg key in a `[params]`-struct call (`build(width: 4, height: 2)`) is
// `parameter` — it maps to the struct's parameter — because the key lives inside
// a `( ... )` group, unlike a struct-literal key.
fn test_field_params_call_named_arg_key_is_parameter() {
	content := '@[params]\nstruct Opts {\n\twidth  int\n\theight int\n}\nfn build(o Opts) {}\nfn main() {\n\tbuild(width: 4, height: 2)\n}\n'
	lines := content.split_into_lines()
	tokens := tokenize_v_source(content)
	for value in ['width', 'height'] {
		toks := sem_em_find(tokens, lines, 7, value)
		assert toks.len == 1, '${value} key, got ${toks.len}: ${tokens}'
		assert toks[0].type_idx == sem_tok_parameter, '${value} named-arg key is parameter, got ${toks[0].type_idx}'
		assert toks[0].type_idx != sem_tok_field, '${value} named-arg key is NOT field'
	}
}

// An attribute named-arg key (`@[attr(mem_size: 1)]`) is `parameter`, exactly
// like a `[params]`-call named-argument key.
fn test_field_attribute_named_arg_key_is_parameter() {
	content := "@[attr(mem_size: 1, name: 'x')]\nstruct Foo {\n\tx int\n}\n"
	lines := content.split_into_lines()
	tokens := tokenize_v_source(content)
	for value in ['mem_size', 'name'] {
		toks := sem_em_find(tokens, lines, 0, value)
		assert toks.len == 1, '${value} attr key, got ${toks.len}: ${tokens}'
		assert toks[0].type_idx == sem_tok_parameter, '${value} attribute arg key is parameter, got ${toks[0].type_idx}'
	}
}

// The legend entry at index 7 is renamed from `property` to `field`, in lockstep
// with the `sem_tok_field` constant.
fn test_field_legend_lockstep() {
	types := semantic_token_types()
	assert types[sem_tok_field] == 'field', 'legend index 7 is "field", got ${types[sem_tok_field]}'
	assert types[sem_tok_enum_member] == 'enumMember', types.str()
	assert types.len == 15, 'legend still 15 entries, got ${types.len}'
	assert sem_tok_field == 7, 'sem_tok_field keeps value 7, got ${sem_tok_field}'
}

// The `property` token and constant have been removed and replaced by `field`.
// The legend no longer advertises `'property'`, and no classifier output may
// carry the legacy name.
fn test_no_property_token_remains() {
	// The legacy name must not appear in the legend at all.
	assert !('property' in semantic_token_types()), semantic_token_types().str()
	// A struct field use is a real (non-provisional) `field` only after the
	// resolver; classify marks the dotted use provisional, so verify the field
	// name never renders as the legacy `property` constant. The constant itself
	// is gone, so this is a compile-time guarantee — here we pin the legend.
	assert semantic_token_types()[sem_tok_field] == 'field', semantic_token_types().str()
}

// A struct field USE whose name collides with a builtin TYPE is the field, not
// the builtin type. The dotted member is routed to the resolver before the
// bare-name classification, so `fo.bool` stays `field` (resolved from the
// owner's members) and gains no `defaultLibrary` modifier.
fn test_builtin_named_type_field_use_is_field() {
	content := 'struct Foo { bool is_on }\nfn f(fo Foo) {\n\t_ = fo.bool\n}\n'
	lines := content.split_into_lines()
	tokens := sem_em_resolve(content)
	// `fo.bool` on line 2 is a dotted use of the field named `bool`.
	use := tokens.filter(it.type_idx == sem_tok_field && it.line == 2
		&& lines[2][it.start..it.start + it.length] == 'bool'
		&& it.start > 0 && lines[2][it.start - 1] == `.`)
	assert use.len == 1, 'fo.bool routed to one field token: ${use}'
	assert use[0].type_idx == sem_tok_field, 'fo.bool is field, got ${use[0].type_idx}'
	assert use[0].mod_bits & sem_mod_default_library == 0, 'fo.bool carries defaultLibrary: ${use[0]}'
}

// A struct field USE whose name collides with a builtin FUNCTION is the field,
// not the builtin function. `b.print` starts provisional field and resolves
// from Bar's members, never demoting to a function.
fn test_builtin_named_function_field_use_is_field() {
	content := 'struct Bar { print int }\nfn f(b Bar) {\n\t_ = b.print\n}\n'
	lines := content.split_into_lines()
	tokens := sem_em_resolve(content)
	use := tokens.filter(it.type_idx == sem_tok_field && it.line == 2
		&& lines[2][it.start..it.start + it.length] == 'print'
		&& it.start > 0 && lines[2][it.start - 1] == `.`)
	assert use.len == 1, 'b.print routed to one field token: ${use}'
	assert use[0].type_idx == sem_tok_field, 'b.print is field, got ${use[0].type_idx}'
	assert use[0].mod_bits & sem_mod_default_library == 0, 'b.print carries defaultLibrary: ${use[0]}'
}

// Bare (non-dotted) builtin names keep their library classification. Only the
// dotted-use classification changed: `int` in a type-conversion position and a
// bare `println(...)` call are still a type/function, and `arr.len` stays a
// field.
fn test_bare_builtin_classification_unchanged() {
	content := "fn f() {\n\ta := int(3)\n\tprintln('x')\n\tarr := [1, 2]\n\t_ = arr.len\n}\n"
	lines := content.split_into_lines()
	tokens := sem_em_resolve(content)
	word_has := fn [lines] (tok SemToken, name string) bool {
		return lines[tok.line][tok.start..tok.start + tok.length] == name
	}
	// `int(` in a type-conversion position is still a type.
	assert tokens.any(it.type_idx == sem_tok_type && word_has(it, 'int')), tokens.str()
	// A bare `println(` call stays a function.
	assert tokens.any(it.type_idx == sem_tok_function && word_has(it, 'println')), tokens.str()
	assert !tokens.any(it.type_idx == sem_tok_field && word_has(it, 'println')), tokens.str()
	// `arr.len` (dotted, array receiver) stays a field.
	len_tok := tokens.filter(it.type_idx == sem_tok_field && word_has(it, 'len'))
	assert len_tok.len == 1, 'arr.len stays field: ${len_tok}'
}

// NegAssertion: no dotted use of a builtin-named member may carry the
// `defaultLibrary` modifier. A field/method access is never the default
// library, whatever name it was given.
fn test_no_dotted_builtin_use_has_default_library() {
	content := 'struct Foo { bool is_on }\nstruct Bar { print int }\n' +
		'fn f(fo Foo, b Bar) {\n\t_ = fo.bool\n\t_ = b.print\n}\n'
	lines := content.split_into_lines()
	tokens := sem_em_resolve(content)
	for tok in tokens {
		if tok.start > 0 && lines[tok.line][tok.start - 1] == `.` {
			assert tok.mod_bits & sem_mod_default_library == 0, 'dotted use carries defaultLibrary: ${tok}'
		}
	}
}

// A field whose TYPE is a user-declared type follows the field name on the same
// line (`f SomeType`). The type token is a `type`, never a `field`, and the
// field name keeps `field` + <declaration>. Regression for the field's type
// being mis-registered as a `.field` member of the struct.
fn test_field_type_token_is_type_not_field() {
	content := 'struct S { f SomeType }'
	lines := content.split_into_lines()
	tokens := tokenize_v_source(content)
	// `f` stays a field declaration; `SomeType` is a type.
	name := sem_em_find(tokens, lines, 0, 'f')
	assert name.len == 1, 'field decl present: ${name}'
	assert name[0].type_idx == sem_tok_field, 'f is field, got ${name[0].type_idx}'
	assert name[0].mod_bits & sem_mod_declaration != 0, 'f carries <declaration>'
	ty := sem_em_find(tokens, lines, 0, 'SomeType')
	assert ty.len == 1, 'type token present: ${ty}'
	assert ty[0].type_idx == sem_tok_type, 'the field TYPE is type, got ${ty[0].type_idx}'
}

// A single-line multi-field body `a int b int` registers both `a` and `b` as
// fields and the keyword-type `int` tokens (which lex as identifiers) as types.
// Previously the `int` tokens were also mis-registered as fields.
fn test_single_line_multi_field_types_are_type() {
	content := 'struct S { a int b int }'
	lines := content.split_into_lines()
	tokens := tokenize_v_source(content)
	for value in ['a', 'b'] {
		toks := sem_em_find(tokens, lines, 0, value)
		assert toks.len == 1, '${value} decl: ${toks}'
		assert toks[0].type_idx == sem_tok_field, '${value} is field, got ${toks[0].type_idx}'
		assert toks[0].mod_bits & sem_mod_declaration != 0, '${value} carries <declaration>'
	}
	ints := tokens.filter(it.line == 0 && lines[0][it.start..it.start + it.length] == 'int')
	assert ints.len == 2, 'two int type tokens, got ${ints.len}: ${ints}'
	for it in ints {
		assert it.type_idx == sem_tok_type, 'int type token is type, got ${it.type_idx}'
	}
}

// A field whose type is a user-declared, uppercase type name (`cfg Config`): the
// field name is a `field`, the type token is a `type`.
fn test_field_config_type_is_type() {
	content := 'struct C { cfg Config }'
	lines := content.split_into_lines()
	tokens := tokenize_v_source(content)
	name := sem_em_find(tokens, lines, 0, 'cfg')
	assert name.len == 1 && name[0].type_idx == sem_tok_field, 'cfg is field: ${name}'
	ty := sem_em_find(tokens, lines, 0, 'Config')
	assert ty.len == 1 && ty[0].type_idx == sem_tok_type, 'Config is type: ${ty}'
}

// A one-line body holding pointers, arrays, generics and a map distinguishes
// every field name (a `field`) from its type tokens (a `type`): `p &Node`,
// `arr []int`, `g Box[int]` and `m map[string]int`.
fn test_field_pointer_array_generic_map_types_on_one_line() {
	content := 'struct S { p &Node arr []int g Box[int] m map[string]int }'
	lines := content.split_into_lines()
	tokens := sem_em_resolve(content)
	name_has := fn [lines] (tok SemToken, name string) bool {
		return lines[tok.line][tok.start..tok.start + tok.length] == name
	}
	// Every field NAME is a field token.
	for name in ['p', 'arr', 'g', 'm'] {
		field := tokens.filter(it.type_idx == sem_tok_field && name_has(it, name))
		assert field.len == 1, '${name} is a field: ${field}'
	}
	// Every TYPE token is a type, not a field.
	for tyname in ['Node', 'int', 'Box', 'string'] {
		ty := tokens.filter(it.type_idx == sem_tok_type && name_has(it, tyname))
		assert ty.len >= 1, '${tyname} is a type: ${ty}'
	}
	// NegAssertion: no token in this struct declaration carrying a type token's
	// text that sits at a TYPE position may be a field. Concretely, the builtin
	// type names used as field types (`Node`/`int`/`Box`/`string`) must never
	// read as `field`.
	assert !tokens.any(it.type_idx == sem_tok_field
		&& (name_has(it, 'Node') || name_has(it, 'Box') || name_has(it, 'string'))), tokens.str()
}

// Field declarations under a `mut:` section stay fields and carry the mutable
// modifier, and their keyword types read as types (`a int b int`).
fn test_mut_section_fields_stay_mutable_field() {
	content := 'struct S { mut: a int b int }'
	lines := content.split_into_lines()
	tokens := tokenize_v_source(content)
	for value in ['a', 'b'] {
		toks := sem_em_find(tokens, lines, 0, value)
		assert toks.len == 1, '${value} decl: ${toks}'
		assert toks[0].type_idx == sem_tok_field, '${value} is field, got ${toks[0].type_idx}'
		assert toks[0].mod_bits & sem_mod_declaration != 0, '${value} carries <declaration>'
		// m=5 = declaration(1) | mutable(4)
		assert toks[0].mod_bits & sem_mod_mutable != 0, '${value} carries <mutable>'
	}
	for it in tokens.filter(it.line == 0 && lines[0][it.start..it.start + it.length] == 'int') {
		assert it.type_idx == sem_tok_type, 'int in mut: section is type, got ${it.type_idx}'
	}
}

// NegAssertion: a field's TYPE position must never carry the `field` token. Check
// a spread of field-type shapes (`name type`, pointers, arrays, generics, maps)
// and assert no token that is a type of a declared field reads as a field.
fn test_no_field_type_position_is_field() {
	content := 'struct A { g Foo }\nstruct B { x Some }\nstruct C { p &Ptr }\n' +
		'struct D { arr []Raw }\nstruct E { k Box[Lik] }\nstruct F { m map[Key]Val }\n'
	lines := content.split_into_lines()
	tokens := sem_em_resolve(content)
	type_names := ['Foo', 'Some', 'Ptr', 'Raw', 'Lik', 'Key', 'Val']
	for tyname in type_names {
		ty := tokens.filter(it.type_idx == sem_tok_field
			&& lines[it.line][it.start..it.start + it.length] == tyname)
		// Each of these is a field's TYPE token, which must never be a field.
		assert ty.len == 0, 'field TYPE ${tyname} misclassified as field: ${ty}'
	}
}

// An anonymous inline struct used as a field's type is not a top-level type
// declaration, but its body's fields must still scan and highlight. All of
// `x`, `a` and `b` are field declarations; the builtin `int` types are types.
fn test_anon_struct_field_members_are_fields() {
	content := 'struct Outer { x struct { a int b int } }'
	lines := content.split_into_lines()
	tokens := tokenize_v_source(content)
	for value in ['x', 'a', 'b'] {
		toks := sem_em_find(tokens, lines, 0, value)
		assert toks.len == 1, '${value} anon member decl, got ${toks.len}: ${tokens}'
		assert toks[0].type_idx == sem_tok_field, '${value} is field, got ${toks[0].type_idx}'
		assert toks[0].mod_bits & sem_mod_declaration != 0, '${value} carries <declaration>'
	}
	ints := tokens.filter(it.line == 0 && lines[0][it.start..it.start + it.length] == 'int')
	assert ints.len == 2, 'two int types, got ${ints.len}: ${ints}'
	for it in ints {
		assert it.type_idx == sem_tok_type, 'anon inner int is type, got ${it.type_idx}'
	}
}

// The `mut:` section active around an anonymous struct field type carries into
// its body: the field `x` and the anon body's `v` are both mutable field
// declarations, and `f32` is a type.
fn test_anon_struct_field_under_mut_section_stays_mutable() {
	content := 'struct Outer { mut: x struct { v f32 } }'
	lines := content.split_into_lines()
	tokens := tokenize_v_source(content)
	for value in ['x', 'v'] {
		toks := sem_em_find(tokens, lines, 0, value)
		assert toks.len == 1, '${value} decl, got ${toks.len}: ${tokens}'
		assert toks[0].type_idx == sem_tok_field, '${value} is field, got ${toks[0].type_idx}'
		assert toks[0].mod_bits & sem_mod_declaration != 0, '${value} carries <declaration>'
		assert toks[0].mod_bits & sem_mod_mutable != 0, '${value} carries <mutable>'
	}
	ty := tokens.filter(it.line == 0 && lines[0][it.start..it.start + it.length] == 'f32')
	assert ty.len == 1 && ty[0].type_idx == sem_tok_type, 'f32 is type: ${ty}'
}

// A named `union`'s body is already scanned like a struct (union -> .struct_),
// so its members are field declarations and its basic types are types. Locked
// in so anon-union work does not regress named unions.
fn test_union_members_are_fields() {
	content := 'union U { a int b f32 }'
	lines := content.split_into_lines()
	tokens := tokenize_v_source(content)
	for value in ['a', 'b'] {
		toks := sem_em_find(tokens, lines, 0, value)
		assert toks.len == 1, '${value} union member, got ${toks.len}: ${tokens}'
		assert toks[0].type_idx == sem_tok_field, '${value} is field, got ${toks[0].type_idx}'
	}
	for tyname in ['int', 'f32'] {
		ty := tokens.filter(it.line == 0 && lines[0][it.start..it.start + it.length] == tyname)
		assert ty.len >= 1 && ty[0].type_idx == sem_tok_type, '${tyname} is type: ${ty}'
	}
}

// An embedded/promoted name (`struct Child { Base }`) is simultaneously a
// promotable field AND a type reference. At this type-position the name is a
// `type` token (like every other type name in a field/embedded position), not a
// value `field`, and it still carries the `declaration` modifier.
fn test_embedded_type_reference_struct_is_type() {
	content := 'struct Child { Base }'
	lines := content.split_into_lines()
	tokens := tokenize_v_source(content)
	base := sem_em_find(tokens, lines, 0, 'Base')
	assert base.len == 1, 'embedded Base decl, got ${base.len}: ${tokens}'
	assert base[0].type_idx == sem_tok_type, 'embedded Base is type, got ${base[0].type_idx}'
	assert base[0].mod_bits & sem_mod_declaration != 0, 'embedded Base carries <declaration>'
	child := sem_em_find(tokens, lines, 0, 'Child')
	assert child.len == 1 && child[0].type_idx == sem_tok_type, 'Child is type: ${child}'
	// NegAssertion: an embedded type reference is never a value `field`.
	assert base[0].type_idx != sem_tok_field, 'embedded Base must not be field'
}

// An embedded INTERFACE reference (`interface I { J }`) is a type too.
fn test_embedded_type_reference_interface_is_type() {
	content := 'interface I { J }'
	lines := content.split_into_lines()
	tokens := tokenize_v_source(content)
	j := sem_em_find(tokens, lines, 0, 'J')
	assert j.len == 1, 'embedded J decl, got ${j.len}: ${tokens}'
	assert j[0].type_idx == sem_tok_type, 'embedded J is type, got ${j[0].type_idx}'
	assert j[0].mod_bits & sem_mod_declaration != 0, 'embedded J carries <declaration>'
}

// An ordinary typed value field keeps classifying as `field`, and its type as
// `type`. An embedded name is only `type` when no type follows it.
fn test_ordinary_field_still_field() {
	content := 'struct S { count int }'
	lines := content.split_into_lines()
	tokens := tokenize_v_source(content)
	count := sem_em_find(tokens, lines, 0, 'count')
	assert count.len == 1 && count[0].type_idx == sem_tok_field, 'count is field: ${count}'
	int_ := sem_em_find(tokens, lines, 0, 'int')
	assert int_.len == 1 && int_[0].type_idx == sem_tok_type, 'int is type: ${int_}'
	// NegAssertion: no ordinary value field is a type.
	assert count[0].type_idx != sem_tok_type, 'count must not be type'
}

// A qualified imported embedded name (`struct W { mod.Base }`) is a type.
fn test_imported_embedded_type_is_type() {
	content := 'struct W { mod.Base }'
	lines := content.split_into_lines()
	tokens := tokenize_v_source(content)
	base := sem_em_find(tokens, lines, 0, 'Base')
	assert base.len == 1, 'embedded Base decl, got ${base.len}: ${tokens}'
	assert base[0].type_idx == sem_tok_type, 'embedded Base is type, got ${base[0].type_idx}'
}

// A mixed single line holds an ordinary field, its type and an embedded type.
fn test_mixed_single_line_field_and_embedded_type() {
	content := 'struct S { a int Base }'
	lines := content.split_into_lines()
	tokens := tokenize_v_source(content)
	a := sem_em_find(tokens, lines, 0, 'a')
	assert a.len == 1 && a[0].type_idx == sem_tok_field, 'a is field: ${a}'
	int_ := sem_em_find(tokens, lines, 0, 'int')
	assert int_.len == 1 && int_[0].type_idx == sem_tok_type, 'int is type: ${int_}'
	base := sem_em_find(tokens, lines, 0, 'Base')
	assert base.len == 1, 'embedded Base decl, got ${base.len}: ${tokens}'
	assert base[0].type_idx == sem_tok_type, 'embedded Base is type, got ${base[0].type_idx}'
	assert base[0].type_idx != sem_tok_field, 'embedded Base must not be field'
}

// NegAssertion: inner fields of an anonymous struct body are recorded as
// anonymous members, never attached to the enclosing named struct. The outer
// struct keeps only its own members, and a field that follows the anon body on
// the same line still resolves as an outer field.
fn test_anon_struct_inner_fields_not_swallowed_by_outer() {
	content := 'struct Outer { x struct { a int b int } y int }'
	lexed, _ := lex_v_source(content)
	facts := build_file_facts(content.split_into_lines(), lexed)
	mut outer := ?TypeFacts(none)
	for t in facts.types {
		if t.name == 'Outer' {
			outer = t
		}
	}
	tf := outer or {
		assert false, 'Outer type not found'
		return
	}
	// The inner fields `a`/`b` must not appear as members of `Outer`.
	for m in tf.members {
		assert m.name !in ['a', 'b'], 'inner anon field ${m.name} swallowed by Outer'
	}
	// Outer's own fields are present: `x` (the anon-typed field) and `y`.
	outer_names := tf.members.map(it.name)
	assert 'x' in outer_names, 'Outer field x present: ${outer_names}'
	assert 'y' in outer_names, 'Outer field y present: ${outer_names}'
	// The inner anon members are still recorded as anonymous members, so their
	// declarations classify as fields.
	assert facts.anon_members.any(it.name == 'a' && it.name != ''), 'anon member a recorded'
	assert facts.anon_members.any(it.name == 'b'), 'anon member b recorded'
	// At the token level, `a`/`b` are field declarations and the trailing `y`
	// (an outer field after the anon body) is a field too.
	toks := tokenize_v_source(content)
	tlines := content.split_into_lines()
	for value in ['a', 'b', 'y'] {
		tt := sem_em_find(toks, tlines, 0, value)
		assert tt.len == 1, '${value} is one field, got ${tt.len}: ${toks}'
		assert tt[0].type_idx == sem_tok_field, '${value} is field, got ${tt[0].type_idx}'
	}
}

// A member USE through an anonymous inline struct field type resolves the inner
// member as a real `field` (not just the provisional heuristic guess). The
// chain `o.x.a` is typed from the file's own facts: `o` is a receiver typed
// `Outer`, `x` is a field whose declared type is the anonymous body, and `a`
// then resolves in that body. `x` (an Outer member) stays a field too.
fn test_anon_inner_member_use_resolves_as_field() {
	content := 'struct Outer { x struct { a int } }\n' +
		'fn use(o Outer) int {\n\treturn o.x.a\n}\n'
	lines := content.split_into_lines()
	tokens := sem_em_app_resolve(content)
	for name, line in {
		'x': 2
		'a': 2
	} {
		toks := sem_em_find(tokens, lines, line, name)
		assert toks.len == 1, '${name} use present, got ${toks.len}: ${tokens}'
		assert toks[0].type_idx == sem_tok_field, '${name} use is field, got ${toks[0].type_idx}'
		assert toks[0].mod_bits & sem_mod_declaration == 0, '${name} use is not a declaration'
	}
	// `int` in the anon body is a field's TYPE token, never a field itself.
	ty := tokens.filter(it.line == 1 && lines[1][it.start..it.start + it.length] == 'int')
	assert ty.len == 1 && ty[0].type_idx == sem_tok_type, 'anon body int is type: ${ty}'
}

// A `mut:` field declared inside the anon body keeps its mutability at the USE
// site: `o.x.m` reads as `field` AND carries `sem_mod_mutable`, exactly like a
// mutable field on a named struct.
fn test_anon_inner_mut_field_use_carries_mutable() {
	content := 'struct Outer { x struct { mut: m int } }\n' +
		'fn use(o Outer) int {\n\treturn o.x.m\n}\n'
	lines := content.split_into_lines()
	tokens := sem_em_app_resolve(content)
	m := sem_em_find(tokens, lines, 2, 'm')
	assert m.len == 1, 'm use present, got ${m.len}: ${tokens}'
	assert m[0].type_idx == sem_tok_field, 'm use is field, got ${m[0].type_idx}'
	assert m[0].mod_bits & sem_mod_mutable != 0, 'm use carries <mutable>, got ${m[0].mod_bits}'
	assert m[0].mod_bits & sem_mod_declaration == 0, 'm use is not a declaration'
}

// A member of the anon body that is itself NAMED-typed resolves as a field
// through the same chain: `o.x.y` types `o.x` as the anon body and answers `y`
// (declared `y Inner`) as an anon-body member. `x` (the Outer field carrying the
// anon body) also stays a field.
fn test_anon_inner_named_typed_member_use_resolves() {
	content := 'struct Inner { c int }\n' +
		'struct Outer { x struct { y Inner } z int }\n' +
		'fn use(o Outer) int {\n\treturn o.x.y\n}\n'
	lines := content.split_into_lines()
	tokens := sem_em_app_resolve(content)
	// `o.x.y` on line 3: both `x` (Outer member) and `y` (anon-body member) are
	// fields. `y`'s declared type is `Inner` (a named type), but the USE of `y`
	// itself is a field of the anon body.
	for name in ['x', 'y'] {
		toks := sem_em_find(tokens, lines, 3, name)
		assert toks.len == 1, 'named-typed ${name} use present, got ${toks.len}: ${tokens}'
		assert toks[0].type_idx == sem_tok_field, 'named-typed ${name} use is field, got ${toks[0].type_idx}'
	}
}

// An anonymous inline UNION field type resolves the same way, because a union
// scans as a struct (kind `.struct_` under the hood): `o.u.q` resolves `q` as a
// field of the anonymous union body.
fn test_anon_inner_member_union_use_resolves() {
	content := 'struct Outer { u union { q int r f32 } }\n' +
		'fn use(o Outer) int {\n\treturn o.u.q\n}\n'
	lines := content.split_into_lines()
	tokens := sem_em_app_resolve(content)
	q := sem_em_find(tokens, lines, 2, 'q')
	assert q.len == 1, 'union anon q use present, got ${q.len}: ${tokens}'
	assert q[0].type_idx == sem_tok_field, 'union anon q use is field, got ${q[0].type_idx}'
	x_u := sem_em_find(tokens, lines, 2, 'u')
	assert x_u.len == 1 && x_u[0].type_idx == sem_tok_field, 'u use is field: ${x_u}'
}

// NegAssertion: an anon body's inner member is never promoted onto the enclosing
// named struct. `o.x.a` resolves `a` (via the anon body), but an access that
// skips the anon field — `o.a` — must NOT become a confirmed field of `Outer`;
// it is absent from `Outer`'s members. This locks in that mechanism A resolves
// through the anon body only, never by flattening its members onto the outer
// type.
fn test_anon_inner_member_not_promoted_to_outer() {
	content := 'struct Outer { x struct { a int } }\n' +
		'fn use(o Outer) int {\n\treturn o.a\n}\n'
	lines := content.split_into_lines()
	tokens := sem_em_app_resolve(content)
	// `a` on line 2 is `o.a`. `resolve_member(Outer, a)` finds nothing, so `a` is
	// absent from `Outer`'s member facts — the anon body never leaks its inner
	// member onto the enclosing named type. The facts check below is the real
	// guarantee; the `a` token itself remains whatever the dotted-use classifier
	// provisionally produced, never a confirmed Outer field.
	a := sem_em_find(tokens, lines, 2, 'a')
	assert a.len == 1, 'o.a token present, got ${a.len}: ${tokens}'
	lexed, _ := lex_v_source(content)
	facts := build_file_facts(content.split_into_lines(), lexed)
	mut outer := ?TypeFacts(none)
	for t in facts.types {
		if t.name == 'Outer' {
			outer = t
		}
	}
	outer_names := (outer or { TypeFacts{} }).members.map(it.name)
	assert 'a' !in outer_names, 'anon member a must not be promoted onto Outer: ${outer_names}'
}

// A module-qualified name in a TYPE position is a type, not a field, even at
// the classify-only stage. The classifier previously returned `sem_tok_field`
// for EVERY dotted name without a call paren, so `g.Point{}`, a field
// declaration type `g.Point`, a return type `g.Rect` and a cast `g.Point(p)` all
// read as a (wrong) `field`. The receiver is an import alias (`import geom as
// g`), which can only qualify exported types/functions/consts/globals, so a
// no-paren alias-qualified name is a provisional `type`. This is a classify-only
// test: it uses `tokenize_v_source` and never runs a resolver.
fn test_classify_module_qualified_type_reference_is_type() {
	content := 'import geom as g\n\nstruct S {\n\ta g.Point\n}\n\n' +
		'fn f(s S) g.Rect {\n\treturn r := g.Rect{width: 1}\n}\n'
	lines := content.split_into_lines()
	tokens := tokenize_v_source(content)
	// `Point` in the field-declaration type `a g.Point` (line 3) is a type.
	field_decl := sem_em_find(tokens, lines, 3, 'Point')
	assert field_decl.len == 1, 'qualified field-decl type token, got ${field_decl.len}: ${tokens}'
	assert field_decl[0].type_idx == sem_tok_type, 'g.Point field-decl type is type, got ${field_decl[0].type_idx}'
	// `Rect` in the return type `g.Rect` (line 6) is a type.
	ret := sem_em_find(tokens, lines, 6, 'Rect')
	assert ret.len == 1, 'qualified return-type token, got ${ret.len}: ${tokens}'
	assert ret[0].type_idx == sem_tok_type, 'g.Rect return type is type, got ${ret[0].type_idx}'
	// `Rect` in the struct literal `g.Rect{width: 1}` (line 7) is a type.
	lit := sem_em_find(tokens, lines, 7, 'Rect')
	assert lit.len == 1, 'qualified struct-literal type token, got ${lit.len}: ${tokens}'
	assert lit[0].type_idx == sem_tok_type, 'g.Rect{} literal type is type, got ${lit[0].type_idx}'
}

// A module-qualified FUNCTION CALL (`g.make(1, 2)`) stays `sem_tok_function` at
// classify-only, exactly as before the change. The call paren keeps the function
// branch; only the no-paren alias-qualified case moved to `type`.
fn test_classify_module_qualified_function_call_is_function() {
	content := 'import geom as g\n\nfn main() {\n\tp := g.make(1, 2)\n\t_ = p\n}\n'
	lines := content.split_into_lines()
	tokens := tokenize_v_source(content)
	// `p := g.make(1, 2)` is line 3.
	make := sem_em_find(tokens, lines, 3, 'make')
	assert make.len == 1, 'g.make() call token, got ${make.len}: ${tokens}'
	assert make[0].type_idx == sem_tok_function, 'g.make() is a function, got ${make[0].type_idx}'
}

// A module-qualified FUNCTION assigned to a variable WITHOUT calling it
// (`f := g.make`) is a no-paren alias-qualified name, so classify-only emits the
// provisional `type`; the resolver's `resolve_qualified` later re-demotes it to
// the function via the indexed module. At classify-only the assertion is simply
// that it is a type (never a field). The resolved kind is covered by a fixture
// in sem_resolve_test.v.
fn test_classify_module_qualified_function_value_is_provisional_type() {
	content := 'import geom as g\n\nfn main() {\n\tf := g.make\n\t_ = f\n}\n'
	lines := content.split_into_lines()
	tokens := tokenize_v_source(content)
	// `g.make` (no paren) on line 3 is a provisional type at classify stage.
	make := sem_em_find(tokens, lines, 3, 'make')
	assert make.len == 1, 'g.make value token, got ${make.len}: ${tokens}'
	assert make[0].type_idx == sem_tok_type, 'uncalled g.make is provisional type, got ${make[0].type_idx}'
	assert make[0].type_idx != sem_tok_field, 'uncalled g.make must not be a field'
}

// A module-qualified CONST or GLOBAL used without a call paren is also a
// provisional `type` at classify-only (never `field`). The resolver's
// `resolve_qualified` maps a `.constant` to `variable`+`sem_mod_constant` and a
// `.global` to `variable`+`sem_mod_mutable`, exactly as it does for the
// `g.magic`/`g.counter` convention; those resolved modifiers are asserted in a
// fixture in sem_resolve_test.v.
fn test_classify_module_qualified_const_global_is_not_field() {
	content := 'import geom as g\n\nfn main() {\n\t_ = g.magic\n\t_ = g.counter\n}\n'
	lines := content.split_into_lines()
	tokens := tokenize_v_source(content)
	// `g.magic` (line 3) and `g.counter` (line 4) are provisional types, never
	// fields, at classify stage.
	for value, line in {
		'magic':   3
		'counter': 4
	} {
		toks := sem_em_find(tokens, lines, line, value)
		assert toks.len == 1, 'g.${value} token, got ${toks.len}: ${tokens}'
		assert toks[0].type_idx == sem_tok_type, 'g.${value} is provisional type, got ${toks[0].type_idx}'
		assert toks[0].type_idx != sem_tok_field, 'g.${value} must not be a field'
	}
}

// Regression: a genuine value member access without a call paren keeps its
// `field` kind. `x.field` (on a value `x`) and a bare dotted `p.x` have a
// non-alias receiver, so the change must not demote them to `type`.
fn test_classify_value_member_access_stays_field() {
	content := 'struct S { field int }\n\nfn f(x S) int {\n\tp := x\n\treturn p.field\n}\n'
	lines := content.split_into_lines()
	tokens := tokenize_v_source(content)
	// `p.field` on line 4 is a value member access, still a field.
	field := sem_em_find(tokens, lines, 4, 'field')
	assert field.len == 1, 'value member access token, got ${field.len}: ${tokens}'
	assert field[0].type_idx == sem_tok_field, 'p.field is field, got ${field[0].type_idx}'
	// `x.field`-style non-alias dotted name stays a field too (line 2 params).
	assert !tokens.any(it.type_idx == sem_tok_type
		&& lines[it.line][it.start..it.start + it.length] == 'field'), tokens.str()
}

// The synthetic `@anon:<line>:<col>` names used to index anon bodies are purely
// internal to the resolver; no token ever carries them. Token output only emits
// type_idx and mod_bits (no surface) and the module table is per-file, so the
// synthetic identity never reaches client-visible hover/completion output.
fn test_anon_synthetic_name_never_leaks_to_tokens() {
	content := 'struct Outer { x struct { a int } }\n' +
		'fn use(o Outer) int {\n\treturn o.x.a\n}\n'
	lines := content.split_into_lines()
	tokens := sem_em_app_resolve(content)
	for t in tokens {
		w := lines[t.line][t.start..t.start + t.length]
		assert !w.contains('@anon'), 'synthetic name leaked to client-visible token: "${w}"'
	}
}

// A targeted-import item on the IMPORT LINE itself is the imported symbol (a
// type here), not the module qualifier: `import util { Widget, Gadget }` must
// classify `Widget`/`Gadget` as `type`, with only the module alias `util` (and
// the `import` keyword) staying namespace/keyword. This is classify-only (no
// resolver), so an uppercase item's provisional `type` must bypass the `import `
// namespace blanket that previously forced every token after `import ` to
// `namespace`.
fn test_classify_targeted_import_items_are_type() {
	content := 'import util { Widget, Gadget }\n' +
		'import other { Widget as W }\n' +
		'import plain\n'
	lines := content.split_into_lines()
	tokens := tokenize_v_source(content)
	// `Widget` and `Gadget` in the `{ ... }` group on line 0 are types.
	for name in ['Widget', 'Gadget'] {
		toks := sem_em_find(tokens, lines, 0, name)
		assert toks.len == 1, 'line 0 ${name} token, got ${toks.len}: ${tokens}'
		assert toks[0].type_idx == sem_tok_type, 'targeted import item ${name} is a type, got ${toks[0].type_idx}'
	}
	// `Widget` (target) and `W` (alias) in the renamed group on line 1 are types.
	for name in ['Widget', 'W'] {
		toks := sem_em_find(tokens, lines, 1, name)
		assert toks.len == 1, 'line 1 ${name} token, got ${toks.len}: ${tokens}'
		assert toks[0].type_idx == sem_tok_type, 'renamed targeted ${name} is a type, got ${toks[0].type_idx}'
	}
	// The module alias `util` (line 0) and `plain` (line 2) stay namespace; the
	// `import` keyword is a keyword. Only `util` and `plain` here are module
	// aliases on their line.
	mod := sem_em_find(tokens, lines, 0, 'util')
	assert mod.len == 1 && mod[0].type_idx == sem_tok_namespace, 'module alias util stays namespace, got ${mod[0].type_idx}'
	plain := sem_em_find(tokens, lines, 2, 'plain')
	assert plain.len == 1 && plain[0].type_idx == sem_tok_namespace, 'plain import module alias stays namespace'
}

// Plan 9 broadening: a targeted-import line carrying EVERY symbol kind
// (`import util { Widget, greet, MaxItems, counters }`, where `counters` is a
// `pub __global`) classifies none of the imported symbols as `namespace` — they
// are the imported symbols, not a module qualifier. `Widget` reads as its
// provisional `type`; the lowercase `greet`, the const `MaxItems` and the
// global `counters` fall through to the normal provisional heuristic (function/
// variable) and must NOT read as the module. The module alias `util` (before the
// `{`) stays `namespace`, and a plain `import plain` alias stays `namespace`.
fn test_classify_targeted_import_items_all_kinds_not_namespace() {
	content := 'import util { Widget, greet, MaxItems, counters }\n' +
		'import other { greet as say }\n' +
		'import plain\n'
	lines := content.split_into_lines()
	tokens := tokenize_v_source(content)
	// On line 0 none of the imported symbols may read as a module namespace.
	for name in ['Widget', 'greet', 'MaxItems', 'counters'] {
		toks := sem_em_find(tokens, lines, 0, name)
		assert toks.len == 1, 'line 0 ${name} token, got ${toks.len}: ${tokens}'
		assert toks[0].type_idx != sem_tok_namespace, 'imported symbol ${name} must not read as namespace, got ${toks[0].type_idx}'
	}
	// `Widget` keeps its provisional type; the others fall through (none a type
	// by heuristic — Widget is the capital item on the group line).
	wd := sem_em_find(tokens, lines, 0, 'Widget')
	assert wd.len == 1 && wd[0].type_idx == sem_tok_type, 'targeted Widget is a provisional type, got ${wd[0].type_idx}'
	// The lowercase function `greet` on line 0 falls through past the namespace
	// blanket (it is inside the braces) to the normal classifier, so it is NOT
	// namespace. (It answers `variable` at classify-only without a call paren.)
	gr := sem_em_find(tokens, lines, 0, 'greet')
	assert gr.len == 1 && gr[0].type_idx != sem_tok_namespace, 'targeted greet is not namespace on the import line'
	// The renamed function `greet` (target) and `say` (alias) on line 1 are both
	// inside the braces and neither reads as namespace.
	for name in ['greet', 'say'] {
		toks := sem_em_find(tokens, lines, 1, name)
		assert toks.len == 1, 'line 1 ${name} token, got ${toks.len}: ${tokens}'
		assert toks[0].type_idx != sem_tok_namespace, 'renamed targeted ${name} must not read as namespace, got ${toks[0].type_idx}'
	}
	// The module alias `util` (line 0, before the `{`) and the plain `import
	// plain` alias (line 2) stay namespace.
	mod := sem_em_find(tokens, lines, 0, 'util')
	assert mod.len == 1 && mod[0].type_idx == sem_tok_namespace, 'module alias util stays namespace, got ${mod[0].type_idx}'
	plain := sem_em_find(tokens, lines, 2, 'plain')
	assert plain.len == 1 && plain[0].type_idx == sem_tok_namespace, 'plain import module alias stays namespace'
}

// The synthetic bindings FactBuilder generates (Part 3) — `it`/`a`/`b` for a
// chain-method trailing closure and `err` in an `or`/guard `else` — are read-only
// source-never-declared variables. The classifier marks them with a `synthetic`
// modifier (bit 4), wired into the
// legend so the wire shape grows by exactly one entry at the documented
// 4-modifier baseline. A user-typed `if x := ...` guard `x` is NOT synthetic.
fn test_synthetic_bindings_carry_synthetic_modifier() {
	assert semantic_token_modifiers() == ['declaration', 'constant', 'mutable', 'defaultLibrary',
		'synthetic']
	assert sem_mod_synthetic == 1 << 4
	content := 'fn main() {\n\tnums := [3, 1, 2]\n\tsorted := nums.sorted(a > b)\n\tread := os.read_file("f") or { eprintln(err) }\n\tif v := check() { println(v) }\n}\n'
	lines := content.split_into_lines()
	tokens := tokenize_v_source(content)
	// `a`/`b` of the bare `.sorted(a > b)` comparator are synthetic read-only
	// locals. Their uses inside the call parens (line 2) carry `synthetic`, not
	// `mutable`.
	for t in tokens {
		if t.line == 2 && t.start >= 13 && (lines[2][t.start..t.start + t.length] == 'a'
			|| lines[2][t.start..t.start + t.length] == 'b') {
			assert t.type_idx == sem_tok_variable, 'a/b are variables, got ${t.type_idx}'
			assert t.mod_bits & sem_mod_synthetic != 0 && t.mod_bits & sem_mod_mutable == 0, 'a/b carry synthetic (not mutable), got ${t.mod_bits}'
		}
	}
	// `err` inside the `or { }` block is synthetic and read-only.
	for t in tokens {
		if t.line == 3 && lines[3][t.start..t.start + t.length] == 'err' {
			assert t.type_idx == sem_tok_variable, 'err is a variable, got ${t.type_idx}'
			assert t.mod_bits & sem_mod_synthetic != 0, 'err carries synthetic, got ${t.mod_bits}'
		}
	}
	// The `v` of the `if v := ... { }` guard is a user-typed local: it is read-only
	// (non-mutable) but NOT synthetic (the guard name is user-written, unlike the
	// predefined `it`/`a`/`b`/`err`/`index`). Its uses inside the block inherit the
	// binding, so no `v` token carries the synthetic modifier.
	for t in tokens {
		if t.line == 4 && lines[4][t.start..t.start + t.length] == 'v' {
			assert t.mod_bits & sem_mod_synthetic == 0, 'guard v is NOT synthetic, got ${t.mod_bits}'
			assert t.mod_bits & sem_mod_mutable == 0, 'guard v stays read-only, got ${t.mod_bits}'
		}
	}
}

// REPRO-A: an import alias whose name collides with a trailing-closure param.
// The import-alias/module name `a` must not shadow a trailing-closure or bare
// higher-order call parameter named `a`/`b`/`it`: inside those calls the name is
// a synthetic variable, while the import declaration itself stays a namespace.
fn test_repro_alias_shadowing() {
	content := 'import a { No, boo }\n\nfn main() {\n\tarr := [3, 1, 2]\n\tarr.sort(a > b)\n\tarr.filter(it.str() == "x")\n}\n'
	lines := content.split_into_lines()
	tokens := tokenize_v_source(content)
	// The `import a` declaration name is a module namespace.
	for t in tokens {
		if t.line == 0 && lines[0][t.start..t.start + t.length] == 'a' {
			assert t.type_idx == sem_tok_namespace, 'import alias declaration, got type ${t.type_idx}'
		}
	}
	// Every `a`/`b`/`it` use inside the sort/filter calls is variable + synthetic.
	use_lines := [4, 4, 5]
	use_words := ['a', 'b', 'it']
	for i, l in use_lines {
		for t in tokens {
			if t.line == l && lines[l][t.start..t.start + t.length] == use_words[i]
				&& t.type_idx != sem_tok_namespace {
				assert t.type_idx == sem_tok_variable, '${use_words[i]} use at L${l} got type ${t.type_idx}, want variable: ${tokens}'
				assert t.mod_bits & sem_mod_synthetic != 0, '${use_words[i]} use at L${l} missing synthetic, mods=${t.mod_bits}'
			}
		}
	}
}

// Bare `.sorted`/`.filter` calls without a trailing block still bind `a`/`b`/`it`
// as synthetic (the user's reported playground form), even when `a` shadows an
// import alias.
fn test_repro_bare_call_forms() {
	content := 'import a { No, boo }\n\nfn main() {\n\tmut arr := [10]\n\tarr.sorted(a > b)\n\tarr.filter(it.str() == "go")\n}\n'
	lines := content.split_into_lines()
	tokens := tokenize_v_source(content)
	for name in ['a', 'b', 'it'] {
		mut found := false
		for t in tokens {
			if lines[t.line][t.start..t.start + t.length] == name && t.line >= 3 {
				found = true
				assert t.type_idx == sem_tok_variable, '${name} (line ${t.line}) got type ${t.type_idx}, want variable: ${tokens}'
				assert t.mod_bits & sem_mod_synthetic != 0, '${name} (line ${t.line}) missing synthetic, mods=${t.mod_bits}'
			}
		}
		assert found, 'expected a synthetic use of ${name} in the bare higher-order calls'
	}
}

// An outer *real* local named `it` must not mask the synthetic `it` of a bare
// `.filter(...)` call: inside the call parens the name is synthetic, while after
// the call it resolves back to the outer real variable (non-synthetic, because the
// synthetic is region-scoped to the call and does not leak past it).
fn test_outer_real_it_does_not_mask_filter_synthetic_it() {
	content := 'fn main() {\n\tit := 5\n\tn := nums.filter(it > 0).len\n\t_ := n\n\t_ := it\n}\n'
	lines := content.split_into_lines()
	tokens := tokenize_v_source(content)
	// `it` inside `filter(it > 0)` is synthetic.
	for t in tokens {
		if t.line == 2 && t.start == 17 {
			assert t.type_idx == sem_tok_variable, 'inner it is a variable, got type ${t.type_idx}'
			assert t.mod_bits & sem_mod_synthetic != 0, 'inner it carries synthetic, got mods=${t.mod_bits}'
		}
	}
	// Post-call `it` (line 4) resolves to the real outer `it`: not synthetic.
	mut outer_found := false
	for t in tokens {
		if t.line == 4 && t.start == 6 {
			outer_found = true
			assert t.type_idx == sem_tok_variable, 'outer it is a variable, got type ${t.type_idx}'
			assert t.mod_bits & sem_mod_synthetic == 0, 'outer it must NOT be synthetic, got mods=${t.mod_bits}'
		}
	}
	assert outer_found, 'post-call it resolved'
}

// An outer *real* local `a` must not mask the synthetic `a`/`b` of a bare
// `.sort(a > b)` comparator: inside the call the names are synthetic, after the
// call `a` resolves back to the real outer variable.
fn test_outer_real_a_does_not_mask_sort_synthetic_ab() {
	content := 'fn main() {\n\ta := 5\n\tarr := [3, 1, 2]\n\tarr.sort(a > b)\n\t_ := a\n}\n'
	lines := content.split_into_lines()
	tokens := tokenize_v_source(content)
	for t in tokens {
		if t.line == 3 && (t.start == 10 || t.start == 14) {
			assert t.type_idx == sem_tok_variable, 'sort a/b are variables, got type ${t.type_idx}'
			assert t.mod_bits & sem_mod_synthetic != 0, 'sort a/b carry synthetic, got mods=${t.mod_bits}'
		}
	}
	// Post-call `a` (line 4) is the real outer variable: not synthetic.
	mut outer_found := false
	for t in tokens {
		if t.line == 4 && t.start == 6 {
			outer_found = true
			assert t.type_idx == sem_tok_variable, 'outer a is a variable, got type ${t.type_idx}'
			assert t.mod_bits & sem_mod_synthetic == 0, 'outer a must NOT be synthetic, got mods=${t.mod_bits}'
		}
	}
	assert outer_found, 'post-call a resolved'
}

// An outer *real* local `index` must not mask the synthetic `index` of an array
// `init:` initializer, and the synthetic must not leak past the initializer.
fn test_outer_real_index_does_not_mask_array_init_synthetic_index() {
	content := 'fn main() {\n\tindex := 9\n\tarr := []i32{len: 5, init: index * 2}\n\t_ := index\n}\n'
	lines := content.split_into_lines()
	tokens := tokenize_v_source(content)
	// `index` inside the `init:` expression (line 2) is synthetic.
	for t in tokens {
		if t.line == 2 && t.start == 29 {
			assert t.type_idx == sem_tok_variable, 'init index is a variable, got type ${t.type_idx}'
			assert t.mod_bits & sem_mod_synthetic != 0, 'init index carries synthetic, got mods=${t.mod_bits}'
		}
	}
	// Post-init `index` (line 3) resolves to the real outer `index`: not synthetic.
	mut outer_found := false
	for t in tokens {
		if t.line == 3 && t.start == 6 {
			outer_found = true
			assert t.type_idx == sem_tok_variable, 'outer index is a variable, got type ${t.type_idx}'
			assert t.mod_bits & sem_mod_synthetic == 0, 'outer index must NOT be synthetic, got mods=${t.mod_bits}'
		}
	}
	assert outer_found, 'post-init index resolved'
}

// An inline anonymous struct used as a parameter's type
// (`fn read_point(p struct { x int }) int`) declares its field `x` in a
// type-position brace. The classifier must read it as a `field` declaration, not
// as a `type`.
fn test_repro_anon_struct_param_field_is_field() {
	content := 'fn read_point(p struct { x int }) int {\n\treturn p.x\n}\n'
	lines := content.split_into_lines()
	tokens := tokenize_v_source(content)
	toks := sem_em_find(tokens, lines, 0, 'x')
	assert toks.len == 1, 'one x in the anon struct, got ${toks.len}: ${tokens}'
	assert toks[0].type_idx == sem_tok_field, 'anon-param field x is field, got ${toks[0].type_idx}: ${tokens}'
	assert toks[0].mod_bits & sem_mod_declaration != 0, 'anon-param field x carries <declaration>'
}

// A module-qualified enum member reference to an *imported* enum
// (`import a { Ba }` then `Ba.value`, where `pub enum Ba { value foo }`) must
// resolve to enumMember, not stay a field. Unlike a file-local `Color.red`, the
// owner `Ba` is an imported symbol and not in the file's own module table.
fn test_repro_imported_enum_member_is_enum_member() {
	mut app := &App{}
	root := os.join_path(os.temp_dir(), 'vls_repro_imported_enum_${os.getpid()}')
	os.mkdir_all(root) or { panic(err) }
	defer { os.rmdir_all(root) or {} }
	os.write_file(os.join_path(root, 'v.mod'), "Module { name: 'repro' }\n") or {
		panic(err)
	}
	os.write_file(os.join_path(root, 'a.v'),
		'module a\n\n@[Attr(f: 10)]\npub enum Ba {\n\tvalue\n\tfoo\n}\n') or {
		panic(err)
	}
	main_src := 'module main\n\nimport a { No, boo, Ba }\n\nfn main() {\n\tmut n := Ba.value\n}\n'
	main_path := os.join_path(root, 'main.v')
	os.write_file(main_path, main_src) or { panic(err) }
	app.ensure_dir_shallow_indexed(root)
	s := build_stage_local(main_src)
	tokens := resolve_local(mut app, path_to_uri(main_path), main_src, 'full', &s)
	lines := main_src.split_into_lines()
	// `value` after `Ba.` on line 5 is an enum member use.
	mut found := false
	for t in tokens {
		if t.line == 5 && lines[5][t.start..t.start + t.length] == 'value' {
			found = true
			assert t.type_idx == sem_tok_enum_member, 'imported enum member Ba.value is enumMember, got ${t.type_idx}: ${tokens}'
		}
	}
	assert found, 'Ba.value occurred on line 5: ${tokens}'
}

fn test_cached_ranges_rebase_the_first_token_without_mutating_delta_history() {
	uri := 'file:///vls_range_probe.v'
	source := "module probe\nfn hello() {\n\tprintln('🚀') // comment\n\tprintln(123)\n}"
	doc := TextDocumentIdentifier{ uri: uri }
	full := Request{ params: json2.encode(SemanticTokensParams{ text_document: doc }) }
	for enc in [PositionEncoding.utf8, .utf16, .utf32] {
		mut app := App{
			position_encoding: enc
			open_files:        {
				uri: source
			}
		}
		mode := app.semantic_tokens_mode_for_uri(uri)
		initial := app.handle_semantic_tokens(full).result as SemanticTokens
		assert initial.data.len > 0
		assert app.current_token_data(uri, source, mode) != none
		assert app.current_token_data(uri, source, 'syntax') == none
		for span in [LSPRange{Position{0, 0}, Position{5, 0}},
			LSPRange{Position{2, 4}, Position{2, 14}}, LSPRange{Position{2, 8}, Position{3, 1}},
			LSPRange{Position{1, 3}, Position{3, 4}}, LSPRange{Position{1, 3}, Position{1, 3}},
			LSPRange{Position{7, 0}, Position{8, 0}}] {
			request := Request{
				params: json2.encode(SemanticTokensRangeParams{ text_document: doc, range: span })
			}
			mut fresh := App{
				position_encoding: enc
				open_files:        {
					uri: source
				}
			}
			got := app.handle_semantic_tokens_range(request).result as SemanticTokens
			expected := fresh.handle_semantic_tokens_range(request).result as SemanticTokens
			assert got.data == expected.data
			assert app.semantic_token_snapshots[uri].data == initial.data
		}
		next := app.handle_semantic_tokens(full).result as SemanticTokens
		assert next.data == initial.data
		assert next.result_id != initial.result_id
		app.open_files[uri] = source.replace('123', '123456')
		assert app.current_token_data(uri, app.open_files[uri], mode) == none
		app.position_encoding = if enc == .utf8 { .utf16 } else { .utf8 }
		assert app.current_token_data(uri, source, mode) == none
		app.forget_semantic_tokens(uri)
		assert app.last_token_source == none
		assert uri !in app.semantic_token_snapshots
	}
}

// C2: `mut`, `pub`, `struct` and `union` used as a field NAME (a member literally
// named the keyword, e.g. `struct S { mut int }`) are field declarations with the
// <declaration> modifier — never the section label nor an anonymous inline type.
// The `struct`/`union` field names live on a UNION/STRUCT body whose decl
// keyword differs, so each field-name token is the single occurrence of its word
// on its line.
fn test_keyword_named_mut_pub_struct_union_fields_are_fields() {
	content := 'struct S { mut int pub string union f64 }\n' +
		'union U { struct bool }\n' +
		'struct T { x struct { a int } }\n' +
		'fn f(p struct { y int }) int { return p.y }\n' +
		'fn g(p struct { z int }) int {\n\treturn p.z\n}\n' +
		'fn main() {\n\ts := S{}\n\t_ = s.mut\n\tu := U{}\n\t_ = u.struct\n}\n'
	lines := content.split_into_lines()
	tokens := tokenize_v_source(content)
	// Field NAME declarations: `mut`/`pub`/`union` on line 0, `struct` on line 1.
	for name, line in {
		'mut':    0
		'pub':    0
		'union':  0
		'struct': 1
	} {
		toks := sem_em_find(tokens, lines, line, name)
		assert toks.len == 1, '${name}@l${line} decl present, got ${toks.len}: ${tokens}'
		assert toks[0].type_idx == sem_tok_field, 'keyword-named field ${name} is a field, got ${toks[0].type_idx}: ${tokens}'
		assert toks[0].mod_bits & sem_mod_declaration != 0, '${name} carries <declaration>'
	}
	// The field TYPES are types, not fields (scoped to the declaration lines).
	for tyname, line in {
		'int':    0
		'string': 0
		'f64':    0
		'bool':   1
	} {
		toks := tokens.filter(it.line == line && it.type_idx == sem_tok_type
			&& lines[it.line][it.start..it.start + it.length] == tyname)
		assert toks.len == 1, 'expected one ${tyname}@l${line} type token, got ${toks.len}: ${tokens}'
	}
	// The anonymous inline field TYPE (`x struct { a int }`) still highlights its
	// `x` and inner `a` as fields, not as a struct/union keyword named field.
	x := sem_em_find(tokens, lines, 2, 'x')
	assert x.len == 1 && x[0].type_idx == sem_tok_field, 'anon field x is a field: ${x}'
	a := sem_em_find(tokens, lines, 2, 'a')
	assert a.len == 1 && a[0].type_idx == sem_tok_field, 'anon inner a is a field: ${a}'
	// The signature-anon parameter body (`p struct { z int }`) keeps `z` a field.
	z := sem_em_find(tokens, lines, 4, 'z')
	assert z.len == 1 && z[0].type_idx == sem_tok_field, 'sig-anon z is a field: ${z}'
	// Dotted uses of the keyword-named fields stay `field` after resolve.
	resolved := sem_em_resolve(content)
	mut su := sem_em_find(resolved, lines, 9, 'mut')
	assert su.len == 1 && su[0].type_idx == sem_tok_field, 's.mut is field: ${su}'
	su = sem_em_find(resolved, lines, 11, 'struct')
	assert su.len == 1 && su[0].type_idx == sem_tok_field, 'u.struct is field: ${su}'
}

// C3: a loop over a typed array whose element type is module-qualified
// (`for p in []g.Point{}`) binds `p` with the FULL dotted element type, so a
// reader later types the receiver against `g.Point`, not the bare `g` module
// segment. This is the file-facts-level guarantee behind the semantic-token
// resolution; the module-qualified receiver resolution itself lives in the
// resolver (covered by sem_resolve_test.v).
fn test_for_in_dotted_element_type_use_is_field() {
	facts := build_file_facts_for_tok('fn f() { for p in []g.Point{} {} }\n')
	p := facts.binding_at('p', 0, 13) or {
		assert false, 'loop element p not bound'
		return
	}
	assert p.typ == 'g.Point', 'dotted element type is g.Point, got "${p.typ}"'
}

// Helper: build FileFacts from a source string (used by the C3 test above).
fn build_file_facts_for_tok(content string) FileFacts {
	lines := content.split_into_lines()
	tokens, _ := lex_v_source(content)
	return build_file_facts(lines, tokens)
}

// range_keep mirrors handle_semantic_tokens_range's character-boundary predicate so a
// test can compare range output against the full-document output filtered the same way.
fn range_keep(line int, start int, start_line int, start_char int, end_line int, end_char int) bool {
	return (line > start_line || (line == start_line && start >= start_char))
		&& (line < end_line || (line == end_line && start < end_char))
}

// RangeDecoded is one decoded semantic token from the LSP delta encoding, used only by
// the range tests below (kept local to this file so it never collides with the other
// test files' decoders when the whole module is compiled together).
struct RangeDecoded {
mut:
	line   int
	start  int
	length int
	type   int
	mods   int
}

// range_decode expands the delta-encoded LSP token array into absolute (line, start,
// length, type, mod) tuples, mirroring encode_semantic_tokens's delta math.
fn range_decode(data []int) []RangeDecoded {
	mut out := []RangeDecoded{}
	mut line := 0
	mut start := 0
	for i := 0; i + 4 < data.len; i += 5 {
		line += data[i]
		start = if data[i] == 0 { start + data[i + 1] } else { data[i + 1] }
		out << RangeDecoded{
			line:   line
			start:  start
			length: data[i + 2]
			type:   data[i + 3]
			mods:   data[i + 4]
		}
	}
	return out
}

// A large-file viewport range request must not run the heavy lex+facts+classify stages
// over the whole document. `sem_range_lexed_lines` is incremented by
// tokenize_v_source_for_range with the number of lines it actually fed to those stages,
// so a small range over a big file must record far fewer lines than the document has.
fn test_range_request_does_not_tokenize_the_whole_document() {
	uri := 'file:///vls_range_zoom.v'
	mut sb := 'module m\n'
	// ~500 function bodies, so a full-document tokenize would classify thousands of lines.
	for i in 0 .. 500 {
		sb += 'fn f${i}(x int) int {\n\treturn x + ${i}\n}\n'
	}
	content := sb
	lines := content.split_into_lines()
	assert lines.len > 400, 'setup: big file expected, got ${lines.len} lines'

	doc := TextDocumentIdentifier{ uri: uri }
	span := LSPRange{
		start: Position{ line: 0, char: 0 }
		end:   Position{ line: 3, char: 0 }
	}
	mut app := App{
		position_encoding: .utf8
		open_files:        {
			uri: content
		}
	}
	req := Request{
		params: json2.encode(SemanticTokensRangeParams{ text_document: doc, range: span })
	}
	resp := app.handle_semantic_tokens_range(req)
	assert resp.result is SemanticTokens
	range_tok := resp.result as SemanticTokens
	range_decoded := range_decode(range_tok.data)
	// The requested viewport is 4 lines, so the bounded pipeline must not have touched
	// anywhere near the full document. A generous loose bound keeps this robust to the
	// character-boundary filter while still proving it is not whole-document cost.
	assert app.sem_range_lexed_lines < u64(lines.len) / 4, 'range lexed ${app.sem_range_lexed_lines} lines of ${lines.len}'
	assert range_decoded.len > 0, 'small viewport still yields in-range tokens'
	for t in range_decoded {
		assert t.line >= 0 && t.line <= 3, 'range token line ${t.line} is within the 4-line viewport'
	}
}

// Every IN-RANGE token from the range handler must match the full-document handler:
// absolute coordinates (line/start/length) and classification identical to the full
// document result filtered to the same range. This proves truncation neither shifts
// coordinates (absolute) nor re-classifies an in-range token.
fn test_range_tokens_match_full_document_for_in_range_lines() {
	uri := 'file:///vls_range_stack.v'
	content := 'module demo\n\n' +
		'struct Point {\n\tx int\n\ty int\n}\n' +
		'pub fn (p Point) norm() f64 {\n\treturn f64(p.x * p.x)\n}\n' +
		'fn main() {\n\tmut p := Point{ x: 3, y: 4 }\n\thash := p.norm()\n}\n'
	doc := TextDocumentIdentifier{ uri: uri }

	mut app := App{
		position_encoding: .utf8
		open_files:        {
			uri: content
		}
	}
	full_resp := app.handle_semantic_tokens(Request{
		params: json2.encode(SemanticTokensParams{ text_document: doc })
	})
	full := full_resp.result as SemanticTokens
	full_decoded := range_decode(full.data)

	for span in [LSPRange{Position{2, 0}, Position{6, 0}}, LSPRange{Position{6, 4}, Position{9, 0}},
		LSPRange{Position{9, 0}, Position{11, 0}}, LSPRange{Position{8, 0}, Position{8, 20}}] {
		range_resp := app.handle_semantic_tokens_range(Request{
			params: json2.encode(SemanticTokensRangeParams{ text_document: doc, range: span })
		})
		range_tok := range_resp.result as SemanticTokens
		range_decoded := range_decode(range_tok.data)
		mut expected := []RangeDecoded{}
		for t in full_decoded {
			if range_keep(t.line, t.start, span.start.line, span.start.char, span.end.line,
				span.end.char) {
				expected << t
			}
		}
		assert range_decoded.len == expected.len, 'span ${span}: got ${range_decoded.len}, want ${expected.len}'
		for i in 0 .. range_decoded.len {
			assert range_decoded[i].line == expected[i].line, 'span ${span}: line ${range_decoded[i]} vs ${expected[i]}'
			assert range_decoded[i].start == expected[i].start, 'span ${span}: start ${range_decoded[i]} vs ${expected[i]}'
			assert range_decoded[i].length == expected[i].length, 'span ${span}: len ${range_decoded[i]} vs ${expected[i]}'
			assert range_decoded[i].type == expected[i].type, 'span ${span}: type ${range_decoded[i]} vs ${expected[i]}'
			assert range_decoded[i].mods == expected[i].mods, 'span ${span}: mods ${range_decoded[i]} vs ${expected[i]}'
		}
	}
}

// A multi-line construct (block comment, then a multi-line string) straddling the
// range's end line must keep its in-range tokens correctly classified, and keep
// absolute coordinates, so truncation never mis-lexes an in-range token.
fn test_range_boundary_straddling_multi_line_construct_classifies_in_range() {
	uri := 'file:///vls_range_straddle.v'
	content := 'module demo\n' +
		'/* block comment\n' +
		'   still a comment\n' +
		'   */ comment ends\n' +
		'fn main() {\n' +
		'\ts := "multi\n' +
		'\t still inside\n' +
		'\t closes"\n' +
		'\tprintln(s)\n' +
		'}\n'
	doc := TextDocumentIdentifier{ uri: uri }

	mut app := App{
		position_encoding: .utf8
		open_files:        {
			uri: content
		}
	}
	full_resp := app.handle_semantic_tokens(Request{
		params: json2.encode(SemanticTokensParams{ text_document: doc })
	})
	full := full_resp.result as SemanticTokens
	full_decoded := range_decode(full.data)

	// Both viewports end in the middle of a boundary-straddling construct: the block
	// comment spans lines 1-3 (end of the range is line 2, the `*/` is on line 3), and
	// the multi-line string spans lines 5-7 (end of the range is line 6, the closing
	// `"` is on line 7). Truncation must extend through the closing line so an in-range
	// token inside the construct keeps its comment/string classification.
	for span in [LSPRange{Position{1, 0}, Position{3, 0}}, LSPRange{Position{6, 0}, Position{7, 0}}] {
		range_resp := app.handle_semantic_tokens_range(Request{
			params: json2.encode(SemanticTokensRangeParams{ text_document: doc, range: span })
		})
		range_tok := range_resp.result as SemanticTokens
		range_decoded := range_decode(range_tok.data)
		mut expected := []RangeDecoded{}
		for t in full_decoded {
			if range_keep(t.line, t.start, span.start.line, span.start.char, span.end.line,
				span.end.char) {
				expected << t
			}
		}
		assert range_decoded.len == expected.len, 'span ${span}: got ${range_decoded.len}, want ${expected.len}'
		for i in 0 .. range_decoded.len {
			assert range_decoded[i].line == expected[i].line, 'span ${span} token ${i} line ${range_decoded[i].line} != ${expected[i].line}'
			assert range_decoded[i].start == expected[i].start, 'span ${span} token ${i} start ${range_decoded[i].start} != ${expected[i].start}'
			assert range_decoded[i].length == expected[i].length, 'span ${span} token ${i} len ${range_decoded[i].length} != ${expected[i].length}'
			assert range_decoded[i].type == expected[i].type, 'span ${span} token ${i} type ${range_decoded[i].type} != ${expected[i].type}'
			assert range_decoded[i].mods == expected[i].mods, 'span ${span} token ${i} mods ${range_decoded[i].mods} != ${expected[i].mods}'
		}
		// The first range covers only the block-comment content inside the viewport
		// (lines 1-2, pure comment text); the second covers only the string continuation
		// line 6 (a pure `string_text` run). Each must keep its construct classification.
		if span.end.line == 3 {
			assert range_decoded.len > 0
			for t in range_decoded {
				assert t.type == sem_tok_comment, 'in-range block-comment token classified ${t.type}, want comment'
			}
		}
		if span.end.line == 7 {
			assert range_decoded.len > 0
			for t in range_decoded {
				assert t.type == sem_tok_string, 'in-range string token classified ${t.type}, want string'
			}
		}
	}
}
