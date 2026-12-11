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
