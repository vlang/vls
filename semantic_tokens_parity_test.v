module main

fn test_parity_semantic_tokens_classify_comptime_constructs_and_builtin_variables() {
	source := '\$if debug {\n\tprintln(@FILE)\n} \$else {\n\t\$for field in Thing.fields { println(field.name) }\n}\n'
	lines := source.split_into_lines()
	tokens := tokenize_v_source(source)
	macro_names := tokens.filter(it.type_idx == sem_tok_macro).map(lines[it.line][it.start..it.start + it.length])
	assert macro_names == ['\$if', '@FILE', '\$else', '\$for']
	file_tokens := tokens.filter(it.type_idx == sem_tok_macro && it.line == 1)
	assert file_tokens[0].mod_bits & sem_mod_default_library != 0
	assert semantic_token_types()[sem_tok_macro] == 'macro'
}

fn test_parity_semantic_tokens_do_not_classify_comments_strings_or_escaped_names_as_macros() {
	source := '// \$if @FILE\ntext := "\$if @FILE"\n@type := 1\n'
	assert tokenize_v_source(source).filter(it.type_idx == sem_tok_macro).len == 0
}

fn test_parity_semantic_tokens_mark_builtins_without_marking_module_members() {
	source := 'fn show(n int) { println(n); custom.println(n) }'
	tokens := tokenize_v_source(source)
	mut marked := []string{}
	for token in tokens {
		if token.mod_bits & sem_mod_default_library != 0 {
			marked << source[token.start..token.start + token.length]
		}
	}
	assert marked == ['int', 'println']
}
