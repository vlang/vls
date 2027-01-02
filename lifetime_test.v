// Regression tests for lifetime syntax and opt-in ownership mode.
module main

import os

// test_lifetime_at_recognises_both_spellings covers the compiler's current
// `^a` form and the newer `'a` form VLS accepts for forward compatibility.
fn test_lifetime_at_recognises_both_spellings() {
	name, end := lifetime_at('^a MultiBuffer', 0, 0)
	assert name == 'a'
	assert end == 2

	name2, end2 := lifetime_at("&'a MultiBuffer", 1, int(`&`))
	assert name2 == 'a'
	assert end2 == 3

	// Multiple lifetimes and lifetime-qualified generic applications.
	name3, end3 := lifetime_at("['a, 'b]", 1, int(`[`))
	assert name3 == 'a'
	assert end3 == 3
	name4, end4 := lifetime_at("['a, 'b]", 5, int(`,`))
	assert name4 == 'b'
	assert end4 == 7
	name5, end5 := lifetime_at("Container['a]", 10, int(`[`))
	assert name5 == 'a'
	assert end5 == 12
}

// test_lifetime_at_leaves_strings_alone is the safety property: single quotes
// are strings in every position that is not a type position.
fn test_lifetime_at_leaves_strings_alone() {
	for source in ["message := 'hello'", "value := 'a'.len", "escaped := '\\n'", "text := 'some string'",
		"arr := ['x', 'y']"] {
		for i, c in source {
			if c == `'` {
				name, end := lifetime_at(source, i, previous_nonspace_byte(source, i))
				assert name == '' && end == i, 'string quote misread as lifetime: ${source}'
			}
		}
	}
	// Even after `[`, a quote followed by a closing quote is a string.
	name, end := lifetime_at("['a']", 1, int(`[`))
	assert name == '' && end == 1
}

// test_fuzzy_symbol_cache_invalidates_on_index_change checks that workspace
// symbol search follows an edit rather than the prepared generation's names.
fn test_fuzzy_symbol_cache_invalidates_on_index_change() {
	dir := make_unique_temp_path('vls_fuzzy', '/')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	path := os.join_path(dir, 'symbols.v')
	os.write_file(path, 'module probe\n\nfn alpha_symbol() {}\n') or { panic(err) }
	uri := path_to_uri(path)
	mut app := &App{
		symbol_index: map[string]IndexEntry{}
	}
	app.reindex_uri(uri)
	assert app.query_workspace_symbols('alpha_symbol').any(it.name == 'alpha_symbol')

	os.write_file(path, 'module probe\n\nfn beta_symbol() {}\n') or { panic(err) }
	app.reindex_uri(uri)
	assert app.query_workspace_symbols('beta_symbol').any(it.name == 'beta_symbol')
	assert app.query_workspace_symbols('alpha_symbol').len == 0
}

// test_top_level_function_needs_no_canonicalization checks that the rename
// anchor of a plain function is known canonical from the index, so a compiler
// query is not spent looking for another declaration it cannot name. Methods
// must still take the general path: they can canonicalize to an interface.
fn test_top_level_function_needs_no_canonicalization() {
	dir := make_unique_temp_path('vls_canon', '/')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	path := os.join_path(dir, 'canon.v')
	content := 'module probe\n\nfn alpha_symbol() {}\n\nstruct Holder {}\n\nfn (h Holder) beta_method() {}\n'
	os.write_file(path, content) or { panic(err) }
	uri := path_to_uri(path)
	mut app := &App{
		symbol_index: map[string]IndexEntry{}
	}
	app.reindex_uri(uri)
	entry := app.symbol_index[uri] or { panic('the file was not indexed') }
	mut fn_loc := ?Location(none)
	for sym in entry.doc_symbols {
		if sym.name == 'alpha_symbol' {
			fn_loc = Location{
				uri:   uri
				range: sym.selection_range
			}
		}
	}
	assert fn_loc != none, 'the top-level function is in the index'
	loc := fn_loc or { panic('unreachable') }
	assert app.is_top_level_function_declaration(loc, 'alpha_symbol')
	mut cache := map[string]?Location{}
	assert same_anchor_location(app.canonical_declaration(loc, 'alpha_symbol', mut cache), loc)
	assert !app.is_top_level_function_declaration(loc, 'beta_method')
}

// test_format_cache_reuses_and_invalidates verifies repeated formatting of an
// unchanged buffer reuses the cached compiler answer, while an edit rebuilds it.
fn test_format_cache_reuses_and_invalidates() {
	dir := make_unique_temp_path('vls_fmtcache', '/main.v')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	uri := path_to_uri(os.join_path(dir, 'main.v'))
	content := 'module main\n\nfn  main( ) {}\n'
	mut app := &App{ format_cache: map[string]FormatCacheEntry{} }
	first, formatted := app.format_content(uri, content)
	assert formatted != '', 'the sample should need formatting'
	assert first.len > 0
	assert uri in app.format_cache

	second, same := app.format_content(uri, content)
	assert same == formatted
	assert second == first

	changed := 'module main\n\nfn main() {}\n'
	_, clean := app.format_content(uri, changed)
	assert clean == '', 'already-formatted source yields no edits'
	assert app.format_cache[uri].input == changed
	assert app.format_cache[uri].compiler == compiler_fingerprint()
}

// test_multiword_string_is_not_a_lifetime covers the review finding: an
// apostrophe after `[` starts a string when a closing quote follows on the
// same line, even though the first word is followed by whitespace.
fn test_multiword_string_is_not_a_lifetime() {
	source := "items := ['hello world']"
	name, end := lifetime_at(source, 11, int(`[`))
	assert name == '' && end == 11

	occurrences := extract_identifier_occurrences(source, .utf8)
	assert occurrences['hello'].len == 0, 'string text must not be indexed as a lifetime'

	masked := v_source_code_mask(source).bytestr()
	assert !masked.contains('hello world'), 'the whole string must be masked'
}

// test_long_word_after_bracket_is_not_a_lifetime is the P1 follow-up: after
// `[` or `,` only a single-letter `'a` is a lifetime. A longer `'target`
// there is array-string text (`['target value']`), even when no closing
// quote is visible on the scanned fragment. `&'a T` keeps any length because
// `&` unambiguously introduces a type.
fn test_long_word_after_bracket_is_not_a_lifetime() {
	source := "items := ['target value']"
	name, end := lifetime_at(source, 11, int(`[`))
	assert name == '' && end == 11, 'array string misread as lifetime'

	after_comma := "f(['a', 'target value'])"
	mut found_target := false
	for i, c in after_comma {
		if c == `'` {
			n, e := lifetime_at(after_comma, i, previous_nonspace_byte(after_comma, i))
			if e > i && n == 'target' {
				found_target = true
			}
		}
	}
	assert !found_target, 'comma string misread as lifetime'

	occ := extract_identifier_occurrences(source, .utf8)
	assert 'target' !in occ, 'string word must not be indexed'
	assert 'value' !in occ, 'string word must not be indexed'

	// Single-letter lifetimes after `[`/`,` still work.
	n1, e1 := lifetime_at("['a, 'b]", 1, int(`[`))
	assert n1 == 'a' && e1 == 3
	n2, e2 := lifetime_at("['a, 'b]", 5, int(`,`))
	assert n2 == 'b' && e2 == 7
}

// test_review_strings_stay_masked locks in the exact review repros: `['hello
// world']` and `f(x, 'hello world')` are strings in every source mask, so the
// opening quote never stays visible as code and the closing quote never flips
// later lines into string state. The `f('hello world')` (long name after `(`)
// and single-letter-with-space (`['a world']`) variants pin both guards: the
// bracket/comma length guard and the closing-quote lookahead.
fn test_review_strings_stay_masked() {
	for src in ["arr := ['hello world']", "f(x, 'hello world')", "f('hello world')",
		"arr := ['a world']", "f(x, 'a world')", "arr := ['ab', 'cd']", "f('a', 'b')"] {
		full := 'module main\n\nfn main() {\n\t${src}\n\tprintln(1)\n}\n'
		joined := source_code_lines(full).join('\n')
		assert joined.contains('println'), 'code hidden after string in ${src}: ${joined}'
		assist_masked := masked_v_code(full)
		assert assist_masked.contains('println'), 'assist mask hid code after ${src}'
		lens_masked := v_source_code_mask(full).bytestr()
		assert lens_masked.contains('println'), 'lens mask hid code after ${src}'
		occ := extract_identifier_occurrences(full, .utf8)
		for word in ['hello', 'world', 'ab', 'cd'] {
			if src.contains(word) {
				assert word !in occ, '${word} from a string was indexed (${src})'
				assert !joined.contains(word), 'string leaked into import code (${src})'
			}
		}
	}
	// Genuine lifetimes still survive every mask.
	gen := "module main\n\nfn read['a, 'b](x int) int {\n\treturn x\n}\n"
	gjoined := source_code_lines(gen).join('\n')
	assert gjoined.contains("'a") && gjoined.contains("'b"), 'lifetimes masked: ${gjoined}'
	assert masked_v_code(gen).contains("'a"), 'assist mask hid a lifetime'
}

// test_lifetime_audit_second_wave locks in the follow-up sweep for the same
// bug class in every other raw quote scanner: each of these treated `'a` as
// a string opener, hiding the code after it on the line.
fn test_lifetime_audit_second_wave() {
	// rename's brace mask: `&'a T` must not blank the braces around it.
	masked := source_mask("module main\n\nfn f(x &'a Foo) Bar {\n\ty := 'str'\n}\n")
	assert masked.count('{') == 1 && masked.count('}') == 1, 'brace lost to lifetime: ${masked}'
	assert !masked.contains('str'), 'string content leaked: ${masked}'

	// call hierarchy: calls after a lifetime on the same line are found.
	mut calls := map[string][]LSPRange{}
	find_fn_calls_in_line("y := foo(&'a Bar) + bar(x)", 0, .utf8, mut calls)
	assert 'foo' in calls, 'call before lifetime missed: ${calls.keys()}'
	assert 'bar' in calls, 'call after lifetime missed: ${calls.keys()}'

	// folding: braces after a lifetime still count.
	assert line_brace_delta("f(&'a T) {") == 1, 'fold brace lost to lifetime'
	assert line_brace_delta('s := "{ not code"') == 0, 'string brace still skipped'

	// semantic tokens: a generic lifetime list is not a string.
	stoks := tokenize_v_source("module main\n\nfn read['a, 'b](x int) int {\n\treturn x\n}\n")
	strings := stoks.filter(it.type_idx == sem_tok_string)
	assert strings.len == 0, 'lifetime painted as string: ${strings.str()}'

	// assist comment search: the `//` after a lifetime is still found.
	commented := "x := f(&'a T) // note"
	assert assist_comment_offset(commented) == commented.index('//') or { -1 }, 'comment lost to lifetime'

	// comment stripping and bracket depth on lifetime-bearing fragments.
	assert without_trailing_comment("a := ['a] // done") == "a := ['a] ", 'comment kept or code eaten'
	assert bracket_depth("x := Foo['a]{ y := 1 }") == 0, 'lifetime brackets miscounted'

	// backward receiver scan: a lifetime stops at its name like a plain
	// `&Bar` operand does, instead of jumping into an earlier string.
	assert expression_start_before("y := 'x' + foo(&'a Bar", 18) == 17, 'receiver scan went astray'
}

// test_lifetime_audit_third_wave locks in the remaining raw quote scanners:
// the semantic tokenizer's line loop and interpolation-end scan, the
// structural-replace interpolation scan, and the extract-assist expression
// parser all treated `'a` as a string opener.
fn test_lifetime_audit_third_wave() {
	// Multiline generic lifetimes stay code in semantic tokens: the `'` on
	// a continuation line falls back to the previous line's `[` trailer.
	multi := "module main\n\nfn read[\n\t'a,\n\t'b,\n\tT\n](x T) T {\n\treturn x\n}\n"
	mstoks := tokenize_v_source(multi)
	assert mstoks.filter(it.type_idx == sem_tok_string).len == 0, 'multiline lifetime painted as string: ${mstoks.str()}'

	// A generic call inside an interpolation keeps its end: the call stays
	// code and the string resumes after `}` instead of swallowing it.
	interp_line := "\tprintln('\${read['a](x)} b')"
	itoks := tokenize_v_source('module main\nfn main() {\n\tx := 1\n${interp_line}\n}\n').filter(it.line == 3)
	assert itoks.filter(it.type_idx == sem_tok_string).len == 2, 'interpolation end lost: ${itoks.str()}'
	x_col := (interp_line.index('(x)') or { -1 }) + 1
	assert itoks.any(it.start == x_col && it.type_idx != sem_tok_string), 'call in interpolation not code'

	// Structural replace sees through the interpolation too: the trailing
	// string is outside it, while the call site is inside.
	ssr_content := 'v := "\${f[\'a](x)}" + \'s\''
	after := ssr_content.index("'s'") or { panic('fixture broken') }
	assert ssr_in_interpolation(ssr_content, (ssr_content.index('f[') or { panic('fixture broken') }) + 2), 'call site must be inside'
	assert !ssr_in_interpolation(ssr_content, after + 1), 'trailing string misread as interpolation'

	// The extract assist keeps single-lifetime generic calls pure instead of
	// refusing them or consuming across them as a string. Only the call's
	// base is a receiver: the lifetime is not a local and `y` is an argument.
	receivers := assist_pure_expression("read['a](y)") or { panic('lifetime call refused') }
	assert receivers == ['read'], 'wrong receivers: ${receivers}'
}

// test_lifetime_after_optional_and_result_prefix covers `?'a T` and `!'a T`.
fn test_lifetime_after_optional_and_result_prefix() {
	typ, _ := type_at("?'a MultiBuffer", 0)
	assert typ == "?'a MultiBuffer"
	typ2, _ := type_at("!'a MultiBuffer", 0)
	assert typ2 == "!'a MultiBuffer"
	assert member_receiver_type("?'a MultiBuffer") == 'MultiBuffer'
}

// test_lifetime_at_preserves_xor keeps `^` as XOR outside type positions.
fn test_lifetime_at_preserves_xor() {
	source := 'value = left ^ right'
	for i, c in source {
		if c == `^` {
			name, end := lifetime_at(source, i, previous_nonspace_byte(source, i))
			assert name == '' && end == i
		}
	}
	// A bare caret with no name is never a lifetime either.
	name, end := lifetime_at('^ ', 0, 0)
	assert name == '' && end == 0
}

// test_type_at_keeps_lifetime_in_rendered_type checks the type parser does not
// silently drop the annotation when rendering hover and signature text.
fn test_type_at_keeps_lifetime_in_rendered_type() {
	typ, end := type_at("&'a MultiBuffer", 0)
	assert typ == "&'a MultiBuffer"
	assert end == 15

	old, _ := type_at('^a MultiBuffer', 0)
	assert old == '^a MultiBuffer'
}

// test_receiver_types_ignore_lifetimes checks that both receiver normalisers
// reach the base type, so member lookup still works on borrowed receivers.
fn test_receiver_types_ignore_lifetimes() {
	assert member_receiver_type("&'a MultiBuffer") == 'MultiBuffer'
	assert member_receiver_type('^a MultiBuffer') == 'MultiBuffer'
	assert normalize_receiver_type("&'a Box[int]") == 'Box'
	assert normalize_receiver_type('^a Pair[int, string]') == 'Pair'
}

// test_generics_include_lifetime_parameters makes a lifetime rename able to
// find its declaration and references without touching string literals.
fn test_generics_include_lifetime_parameters() {
	names := generic_list_names("fn read['a, 'b, T](a T) T")
	assert names == ['a', 'b', 'T']
	assert source_occurrence_is_generic_parameter(["fn read['a]() {}"], 0, 9, 10)
}

// test_mask_keeps_lifetimes_but_hides_strings verifies the shared scanners used
// for indexing, completion and fast diagnostics agree about lifetimes.
fn test_mask_keeps_lifetimes_but_hides_strings() {
	content := "module main\nfn (b &'a Box) read['a]() {\n\ts := 'hello'\n}\n"
	masked := v_source_code_mask(content).bytestr()
	assert masked.contains("&'a Box")
	assert masked.contains("read['a]")
	assert !masked.contains('hello')

	lines := source_code_lines(content)
	assert lines[1].contains("&'a Box")
	assert !lines[2].contains('hello')
}

// test_ownership_is_opt_in checks the config tiers and the cache signature.
fn test_ownership_is_opt_in() {
	plain := merge_config_tiers(EditorSettings{}, VlsProjectFile{}, [])
	assert ownership_enabled(plain) == false
	assert !config_signature(plain).contains('ownership')

	project := merge_config_tiers(EditorSettings{}, VlsProjectFile{ ownership: true }, [])
	assert ownership_enabled(project) == true
	assert config_signature(project).contains('ownership:true')

	editor := merge_config_tiers(EditorSettings{ ownership: false }, VlsProjectFile{
		ownership: true
	}, [])
	assert ownership_enabled(editor) == false, 'editor must override the project'
	assert config_signature(editor).contains('ownership:false')
}

// test_check_args_appends_real_ownership_flag keeps `-ownership` distinct from
// a `-d` define, which `define_args` deliberately drops.
fn test_check_args_appends_real_ownership_flag() {
	base := ['-check', '-nocolor', '.']
	plain := check_args_with_ownership(base, false)
	assert plain == base
	enabled := check_args_with_ownership(base, true)
	assert enabled == ['-check', '-nocolor', '.', '-ownership']
	assert define_args(['-ownership']).len == 0, 'a define list cannot carry -ownership'
}

// test_ownership_probe_gates_on_compiler_support covers the review finding:
// V 0.5.1 rejects `-ownership` with `Unknown argument`, so the probe must
// distinguish that from a supporting compiler, and the diagnostic must name
// the upgrade instead of surfacing the raw compiler error.
fn test_ownership_probe_gates_on_compiler_support() {
	assert ownership_probe_supports(0, 'V 0.5.2 eda77f9') == true
	assert ownership_probe_supports(1, 'V 0.5.1: Unknown argument `-ownership`') == false
	assert ownership_probe_supports(0, 'Unknown argument') == false
	assert ownership_unsupported_message('').contains('newer version of V')
	assert ownership_unsupported_message('V 0.5.1').contains('V 0.5.1')
}

// test_editor_ownership_payload reads the switch from the settings shape.
fn test_editor_ownership_payload() {
	enabled := resolve_editor_ownership('{"settings":{"vls":{"ownership":true}}}')
	assert enabled or { false }
	disabled := resolve_editor_ownership('{"settings":{"ownership":false}}')
	assert !(disabled or { true })
	absent := resolve_editor_ownership('{"settings":{"vls":{"diagnostics":true}}}')
	assert absent == none
}

// test_lifetime_helpers_agree_on_marker_spelling ties the display helper to the
// scanner so a future spelling change cannot leave them inconsistent.
fn test_lifetime_helpers_agree_on_marker_spelling() {
	assert strip_lifetime_prefix("&'a MultiBuffer") == 'MultiBuffer'
	assert strip_lifetime_prefix('^a MultiBuffer') == 'MultiBuffer'
	assert strip_lifetime_prefix("?'a MultiBuffer") == 'MultiBuffer'
}

// test_lifetime_across_line_break checks that a lifetime after the `[` of a
// multiline generic declaration is still recognised. The scanner's previous
// byte helper used to stop at the newline, so the apostrophe opened a string
// state and masked the rest of the declaration.
fn test_lifetime_across_line_break() {
	content := "struct Box[T] {\n\tvalue T\n}\n\nfn take[\n\t'a T\n](x &'a T) {}\n"
	mut found := 0
	mut i := 0
	for i < content.len {
		_, end := lifetime_at(content, i, previous_nonspace_byte(content, i))
		if end > 0 {
			found++
			i += end
			continue
		}
		i++
	}
	// The apostrophe after `[` on the previous line and the one after `&`
	// are lifetimes, not string openers.
	assert found >= 2, 'both multiline lifetimes are recognised'
}

// test_definition_in_file_without_module_declaration covers the reported
// breakout.v case: V defaults such a file to `main`, and the index must use
// that name or every definition falls through to a full compiler check.
fn test_definition_in_file_without_module_declaration() {
	assert indexed_module_name('fn main() {}') == 'main'
	assert indexed_module_name('module probe\nfn main() {}') == 'probe'

	dir := make_unique_temp_path('vls_nomodule', '/')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	content := 'struct Game {}\n\nfn (g Game) reset() {}\n\nfn main() {\n\tmut g := Game{}\n\tg.reset()\n}\n'
	path := os.join_path(dir, 'main.v')
	os.write_file(path, content) or { panic(err) }
	uri := path_to_uri(path)
	mut app := &App{
		open_files:               {
			uri: content
		}
		symbol_index:             map[string]IndexEntry{}
		definition_cache:         map[string]DefinitionCache{}
		ref_occurrences:          map[string]OccEntry{}
		module_completions_cache: map[string]ModuleCompletionsCache{}
	}
	app.reindex_uri(uri)
	location := app.resolve_indexed_definition(uri, Position{ line: 6, char: 5 }) or {
		panic('method definition was not resolved from the index')
	}
	assert location.range.start.line == 2
}

// test_module_qualifier_and_import_definition checks that definition jumps on
// a module qualifier (`lib1` in `lib1.helper()`) and on an import-line name
// resolve from the index to the module's `module X` line, without a compiler.
fn test_module_qualifier_and_import_definition() {
	dir := make_unique_temp_path('vls_modqual', '/')
	os.mkdir_all(dir) or { panic(err) }
	os.mkdir_all(os.join_path(dir, 'lib1')) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'lib1', 'lib1.v'), 'module lib1\n\npub fn helper1_0(x int) int {\n\treturn x\n}\n') or {
		panic(err)
	}
	content := 'module main\n\nimport lib1\n\nfn main() {\n\tx := lib1.helper1_0(1)\n\tprintln(x)\n}\n'
	path := os.join_path(dir, 'main.v')
	os.write_file(path, content) or { panic(err) }
	uri := path_to_uri(path)
	mut app := &App{
		open_files:               map[string]string{}
		symbol_index:             map[string]IndexEntry{}
		definition_cache:         map[string]DefinitionCache{}
		ref_occurrences:          map[string]OccEntry{}
		module_completions_cache: map[string]ModuleCompletionsCache{}
		indexed_dir_walk_ms:      map[string]i64{}
	}
	app.reindex_uri(uri)
	// `lib1` qualifier on the use line.
	qual := app.resolve_indexed_definition(uri, Position{ line: 5, char: 6 }) or {
		panic('module qualifier was not resolved from the index')
	}
	assert qual.uri.ends_with('lib1.v'), 'the qualifier jumps into the module'
	assert qual.range.start.line == 0, 'the qualifier lands on the module line'
	assert qual.range.start.char == 7, 'the qualifier lands on the module name'
	// The name on the import line itself.
	imp := app.resolve_indexed_definition(uri, Position{ line: 2, char: 8 }) or {
		panic('the import-line name was not resolved from the index')
	}
	assert imp.uri.ends_with('lib1.v'), 'the import jumps into the module'
	assert imp.range.start.line == 0, 'the import lands on the module line'
}

// test_cross_module_member_resolves_from_index checks that a qualified use
// of an imported member (`lib1.helper1_5`) resolves from the index to the
// member's declaration, without the compiler.
fn test_cross_module_member_resolves_from_index() {
	dir := make_unique_temp_path('vls_crossmod', '/')
	os.mkdir_all(dir) or { panic(err) }
	os.mkdir_all(os.join_path(dir, 'lib1')) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'v.mod'), "Module { name: 'probe' }\n") or { panic(err) }
	os.write_file(os.join_path(dir, 'lib1', 'lib1.v'), 'module lib1\n\n// doc helper\npub fn helper1_5(x int) int {\n\treturn x\n}\n') or {
		panic(err)
	}
	content := 'module main\n\nimport lib1\n\nfn main() {\n\tx := lib1.helper1_5(1)\n\tprintln(x)\n}\n'
	path := os.join_path(dir, 'main.v')
	os.write_file(path, content) or { panic(err) }
	uri := path_to_uri(path)
	mut app := &App{
		open_files:               map[string]string{}
		symbol_index:             map[string]IndexEntry{}
		definition_cache:         map[string]DefinitionCache{}
		ref_occurrences:          map[string]OccEntry{}
		module_completions_cache: map[string]ModuleCompletionsCache{}
		indexed_dir_walk_ms:      map[string]i64{}
	}
	app.reindex_uri(uri)
	loc := app.resolve_indexed_definition(uri, Position{ line: 5, char: 13 }) or {
		panic('a cross-module member use was not resolved from the index')
	}
	assert loc.uri.ends_with('lib1.v'), 'the use jumps into the module'
	assert loc.range.start.line == 3, 'the use lands on the declaration'
}

// test_member_candidate_accepts_index_agreement checks that a references
// candidate resolving from the index to the anchor is accepted.
fn test_member_candidate_accepts_index_agreement() {
	dir := make_unique_temp_path('vls_memcand', '/')
	os.mkdir_all(dir) or { panic(err) }
	os.mkdir_all(os.join_path(dir, 'lib1')) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'v.mod'), "Module { name: 'probe' }\n") or { panic(err) }
	os.write_file(os.join_path(dir, 'lib1', 'lib1.v'), 'module lib1\n\npub fn helper1_5(x int) int {\n\treturn x\n}\n') or {
		panic(err)
	}
	content := 'module main\n\nimport lib1\n\nfn main() {\n\tx := lib1.helper1_5(1)\n\tprintln(x)\n}\n'
	path := os.join_path(dir, 'main.v')
	os.write_file(path, content) or { panic(err) }
	uri := path_to_uri(path)
	mut app := &App{
		open_files:               map[string]string{}
		symbol_index:             map[string]IndexEntry{}
		definition_cache:         map[string]DefinitionCache{}
		ref_occurrences:          map[string]OccEntry{}
		module_completions_cache: map[string]ModuleCompletionsCache{}
		indexed_dir_walk_ms:      map[string]i64{}
	}
	app.reindex_uri(uri)
	anchor := app.resolve_indexed_definition(uri, Position{ line: 5, char: 13 }) or {
		panic('the anchor was not resolved from the index')
	}
	cand := Location{
		uri:   uri
		range: LSPRange{
			start: Position{
				line: 5
				char: 11
			}
			end:   Position{
				line: 5
				char: 20
			}
		}
	}
	decided := app.semantic_candidate_fast('helper1_5', anchor, map[string]int{}, false, false, -1, cand, mut
		map[string]SemanticFileSnapshot{}, false)
	assert decided or { false }, 'an agreeing member candidate is accepted'
}

// test_disk_fingerprint_memo_reuses_and_refreshes checks that the inlay-hint
// disk stamp reuses its memo within a generation, and rebuilds it after a
// mutation bumps the generation or the TTL expires.
fn test_disk_fingerprint_memo_reuses_and_refreshes() {
	dir := make_unique_temp_path('vls_diskfp', '/')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'a.v'), 'module main\n\nfn alpha() {}\n') or { panic(err) }
	mut app := &App{
		disk_fingerprint_memo: map[string]DiskFingerprintMemo{}
	}
	first := app.project_disk_fingerprint(dir)
	assert first != '', 'the fingerprint is built'
	assert app.disk_fingerprint_memo[dir].generation == app.index_generation
	// Same generation reuses the memo even with a new file on disk: only a
	// mutation or the TTL may refresh it.
	os.write_file(os.join_path(dir, 'b.v'), 'module main\n\nfn beta() {}\n') or { panic(err) }
	assert app.project_disk_fingerprint(dir) == first, 'the memo is reused within a generation'
	app.index_generation++
	// Age the memo past its TTL as well: the TTL alone would also reuse it,
	// which is its purpose for rapid successive requests.
	mut aged := app.disk_fingerprint_memo[dir] or { panic('the memo was not stored') }
	aged.at_ms -= disk_fingerprint_ttl_ms + 1
	app.disk_fingerprint_memo[dir] = aged
	second := app.project_disk_fingerprint(dir)
	assert second != first, 'a new generation rebuilds the fingerprint'
	assert second.contains('b.v'), 'the rebuilt fingerprint sees the new file'
}

// test_workspace_symbols_capped_and_incremental checks that a broad query
// returns the best-ranked symbols within the budget instead of the whole
// index, and that an edit rebuilds only the changed file's prepared keys.
fn test_workspace_symbols_capped_and_incremental() {
	dir := make_unique_temp_path('vls_wscap', '/')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	for n in 0 .. 5 {
		os.write_file(os.join_path(dir, 'helpers${n}.v'), 'module main\n\nfn helper_sym() {}\n') or {
			panic(err)
		}
	}
	mut app := &App{
		symbol_index:        map[string]IndexEntry{}
		fuzzy_uri_cache:     map[string]FuzzyUriSymbols{}
		fuzzy_symbols_cache: FuzzySymbolsCache{}
	}
	for n in 0 .. 5 {
		app.reindex_uri(path_to_uri(os.join_path(dir, 'helpers${n}.v')))
	}
	first := app.query_workspace_symbols('helper')
	assert first.len > 0 && first.len <= workspace_symbol_budget, 'broad queries are capped'
	assert first.any(it.name == 'helper_sym'), 'the best match is kept'
	cached_fp := app.fuzzy_uri_cache.values().map(it.fingerprint)
	// Touch one file: only its prepared keys may be rebuilt.
	os.write_file(os.join_path(dir, 'helpers0.v'), 'module main\n\nfn helper_sym() {}\nfn helper_extra() {}\n') or {
		panic(err)
	}
	app.reindex_uri(path_to_uri(os.join_path(dir, 'helpers0.v')))
	second := app.query_workspace_symbols('helper')
	assert second.any(it.name == 'helper_extra'), 'the edited file is re-prepared'
	mut reused := 0
	for uri, per_uri in app.fuzzy_uri_cache {
		_ = uri
		if per_uri.fingerprint in cached_fp {
			reused++
		}
	}
	assert reused >= 4, 'unchanged files reuse their prepared keys'
}

// definition lookup follows a moved declaration rather than a cached location.
fn test_definition_cache_invalidates_on_index_change() {
	dir := make_unique_temp_path('vls_defcache', '/')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	file_path := os.join_path(dir, 'decl.v')
	os.write_file(file_path, 'module probe\n\nfn helper() {}\n') or { panic(err) }
	uri := path_to_uri(file_path)
	mut app := &App{
		open_files:       map[string]string{}
		symbol_index:     map[string]IndexEntry{}
		definition_cache: map[string]DefinitionCache{}
	}
	app.reindex_uri(uri)
	first := app.find_indexed_source_definition(dir, 'helper', '', false, 'probe').location or {
		panic('declaration was not found')
	}
	assert first.range.start.line == 2

	os.write_file(file_path, 'module probe\n\n\n\nfn helper() {}\n') or { panic(err) }
	app.reindex_uri(uri)
	second := app.find_indexed_source_definition(dir, 'helper', '', false, 'probe').location or {
		panic('declaration was not found after edit')
	}
	assert second.range.start.line == 4, 'a stale definition location was returned'
}

// test_module_completions_cache_invalidates_on_index_change checks that a
// project edit drops the merged completion list instead of serving stale items.
fn test_module_completions_cache_invalidates_on_index_change() {
	dir := make_unique_temp_path('vls_modcomp', '/')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	file_path := os.join_path(dir, 'other.v')
	os.write_file(file_path, 'module probe\n\nfn helper_a() {}\n') or { panic(err) }
	uri := path_to_uri(file_path)
	mut app := &App{
		open_files:               map[string]string{}
		symbol_index:             map[string]IndexEntry{}
		module_completions_cache: map[string]ModuleCompletionsCache{}
	}
	app.reindex_uri(uri)
	first := app.collect_module_completions(uri, dir)
	assert first.items.any(it.label == 'helper_a')
	assert app.module_completions_cache.len > 0, 'the merged list must be cached'

	// Re-indexing a changed file bumps the generation and must rebuild the list.
	os.write_file(file_path, 'module probe\n\nfn helper_b() {}\n') or { panic(err) }
	app.reindex_uri(uri)
	second := app.collect_module_completions(uri, dir)
	assert second.items.any(it.label == 'helper_b')
	assert !second.items.any(it.label == 'helper_a'), 'stale completions were served'
}

// test_module_completions_pick_up_changed_sibling_without_watchers covers the
// review repro: with no file-watcher events, editing an unopened sibling on
// disk (helper_a becomes helper_b in the same file) must surface on the next
// completion once the watcherless throttle expires — a cache hit must not
// keep serving the stale name. No explicit reindex stands in for the client.
fn test_module_completions_pick_up_changed_sibling_without_watchers() {
	dir := make_unique_temp_path('vls_modcomp_nochange', '/')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	file_path := os.join_path(dir, 'other.v')
	os.write_file(file_path, 'module probe\n\nfn helper_a() {}\n') or { panic(err) }
	uri := path_to_uri(file_path)
	mut app := &App{
		open_files:               map[string]string{}
		symbol_index:             map[string]IndexEntry{}
		module_completions_cache: map[string]ModuleCompletionsCache{}
		indexed_dir_walk_ms:      map[string]i64{}
		watched_files_active:     false
	}
	first := app.collect_module_completions(uri, dir)
	assert first.items.any(it.label == 'helper_a'), 'helper_a missing on first pass'

	os.write_file(file_path, 'module probe\n\nfn helper_b() {}\n') or { panic(err) }
	app.indexed_dir_walk_ms[dir] = 0
	second := app.collect_module_completions(uri, dir)
	assert second.items.any(it.label == 'helper_b'), 'changed sibling not picked up without watchers'
	assert !second.items.any(it.label == 'helper_a'), 'stale helper_a served on a cache hit'
}

// test_module_completions_refresh_without_watchers checks that a cached
// completion list does not hide a sibling file created on disk when the client
// has no file watchers. The directory is walked before the cache is consulted,
// so a new sibling is found even within the watcherless throttle: unknown URIs
// are always indexed, while the throttle only skips re-reads of unchanged files.
fn test_module_completions_refresh_without_watchers() {
	dir := make_unique_temp_path('vls_modcomp_nowatch', '/')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	file_path := os.join_path(dir, 'other.v')
	os.write_file(file_path, 'module probe\n\nfn helper_a() {}\n') or { panic(err) }
	uri := path_to_uri(file_path)
	mut app := &App{
		open_files:               map[string]string{}
		symbol_index:             map[string]IndexEntry{}
		module_completions_cache: map[string]ModuleCompletionsCache{}
		indexed_dir_walk_ms:      map[string]i64{}
		watched_files_active:     false
	}
	first := app.collect_module_completions(uri, dir)
	assert first.items.any(it.label == 'helper_a')

	// No watcher event bumps the index generation; the pre-cache walk must
	// still discover the sibling, even without forcing the throttle to expire.
	sibling := os.join_path(dir, 'sibling.v')
	os.write_file(sibling, 'module probe\n\nfn helper_sibling() {}\n') or { panic(err) }
	second := app.collect_module_completions(uri, dir)
	assert second.items.any(it.label == 'helper_sibling'), 'a new sibling must be found without watchers'
	// A second immediate call is a true cache hit and keeps the sibling.
	third := app.collect_module_completions(uri, dir)
	assert third.items.any(it.label == 'helper_sibling'), 'a cache hit must keep the sibling'
}

// test_module_completions_drop_deleted_siblings_without_watchers covers the
// review finding: with no file-watcher events, deleting an unopened sibling
// must still drop its completions. Creations are discovered by every walk,
// but deletions were only reconciled on the throttled refresh, so a removed
// file kept contributing until the interval expired. The reconcile now runs
// on every watcherless walk, which also bumps the generation and invalidates
// the cached merged list.
fn test_module_completions_drop_deleted_siblings_without_watchers() {
	dir := make_unique_temp_path('vls_modcomp_nodelete', '/')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	other_path := os.join_path(dir, 'other.v')
	os.write_file(other_path, 'module probe\n\nfn helper_a() {}\n') or { panic(err) }
	gone_path := os.join_path(dir, 'gone.v')
	os.write_file(gone_path, 'module probe\n\nfn helper_gone() {}\n') or { panic(err) }
	uri := path_to_uri(other_path)
	mut app := &App{
		open_files:               map[string]string{}
		symbol_index:             map[string]IndexEntry{}
		module_completions_cache: map[string]ModuleCompletionsCache{}
		indexed_dir_walk_ms:      map[string]i64{}
		watched_files_active:     false
	}
	first := app.collect_module_completions(uri, dir)
	assert first.items.any(it.label == 'helper_a')
	assert first.items.any(it.label == 'helper_gone')

	// No watcher event, no explicit reindex: removing the file from disk must
	// still retire its completions on the next completion-only request.
	os.rm(gone_path) or { panic(err) }
	second := app.collect_module_completions(uri, dir)
	assert second.items.any(it.label == 'helper_a')
	assert !second.items.any(it.label == 'helper_gone'), 'a deleted sibling must not contribute completions'
}

// test_vlib_doc_index_takes_warm_result proves the prebuilt index from the
// initialize worker is adopted instead of walking the directory again.
fn test_vlib_doc_index_takes_warm_result() {
	dir := make_unique_temp_path('vls_vlib_warm', '/')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	// No source file exists: a synchronous walk would find nothing.
	result := chan VlibDocMap{cap: 1}
	result <- {
		'warmed_fn': 'prepared off thread'
	}
	mut app := &App{
		vlib_doc_cache:       map[string]map[string]string{}
		vlib_doc_warm_result: result
		vlib_doc_warm_dir:    dir
	}
	assert app.search_doc_in_vlib_dir_cached(dir, 'warmed_fn') == 'prepared off thread'
	assert app.vlib_doc_warm_result == none, 'the warm result is consumed once'
	assert dir in app.vlib_doc_cache
}

// test_vlib_doc_cache_is_reused proves the hover doc lookup walks a vlib
// directory once: after the source disappears, the cached answer is still
// returned without another filesystem scan.
fn test_vlib_doc_cache_is_reused() {
	dir := make_unique_temp_path('vls_vlib_docs', '/')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'docs.v'), 'module docs\n\n// documented helper\nfn example_fn() {}\n') or {
		panic(err)
	}
	mut app := &App{ vlib_doc_cache: map[string]map[string]string{} }
	first := app.search_doc_in_vlib_dir_cached(dir, 'example_fn')
	assert first.contains('documented helper')
	assert dir in app.vlib_doc_cache, 'the directory index must be cached'

	os.rm(os.join_path(dir, 'docs.v')) or {}
	second := app.search_doc_in_vlib_dir_cached(dir, 'example_fn')
	assert second == first && second.contains('documented helper'), 'a warm hover must not walk the directory again'
	assert app.search_doc_in_vlib_dir_cached(dir, 'absent_symbol') == ''
}

// test_import_code_masker_tracks_multiline_generic_lifetimes covers the
// review finding for handlers.v: the import-code masker scans one line at a
// time, so a `'a` opening a continuation line must fall back to the previous
// line's trailing delimiter instead of opening a string that masks the rest.
fn test_import_code_masker_tracks_multiline_generic_lifetimes() {
	content := "module main\n\nfn read[\n\t'a,\n\t'b,\n\tT\n](x T) T {\n\treturn x\n}\n"
	lines := source_code_lines(content)
	joined := lines.join('\n')
	assert joined.contains("'a") && joined.contains("'b"), 'multiline lifetimes stay visible'
	assert joined.contains('return x'), 'code survives masking'
	// A multi-word string on a continuation line is still masked, even with
	// a `[` trailer: only single-letter names are lifetimes there.
	str_content := "module main\n\nfn main() {\n\titems := [\n\t\t'hello',\n\t]\n\tprintln(items)\n}\n"
	str_lines := source_code_lines(str_content)
	assert !str_lines.join('\n').contains('hello'), 'continuation-line strings stay masked'
}

// test_per_test_caches_are_bounded covers the review finding that both cache
// keys include the active test filename and were never evicted: visiting many
// test files retained a full result per variant. The caches are now capped,
// preferring stale generations first.
fn test_per_test_caches_are_bounded() {
	mut app := &App{
		symbol_index:             map[string]IndexEntry{}
		module_completions_cache: map[string]ModuleCompletionsCache{}
		definition_cache:         map[string]DefinitionCache{}
	}
	for i in 0 .. module_completions_cache_max_entries + 50 {
		app.index_generation = u64(i)
		app.evict_module_completions_cache()
		app.module_completions_cache['dir\x00mod\x00test${i}_test.v'] = ModuleCompletionsCache{
			generation: app.index_generation
			result:     IndexedModuleCompletionResult{}
		}
		app.definition_cache['dir\x00mod\x00test${i}_test.v\x00false'] = DefinitionCache{
			generation: app.index_generation
			by_symbol:  map[string][]DefinitionCandidate{}
		}
	}
	app.index_generation++
	app.evict_module_completions_cache()
	app.evict_definition_cache()
	assert app.module_completions_cache.len <= module_completions_cache_max_entries, 'completion variants are bounded'
	assert app.definition_cache.len <= definition_cache_max_entries, 'definition variants are bounded'
}

// test_definition_refresh_without_watchers checks that a definition lookup
// discovers a sibling created on disk when the client has no file watchers.
// The shallow walk runs before the definition cache is consulted, so a new
// sibling is found even within the watcherless throttle.
fn test_definition_refresh_without_watchers() {
	dir := make_unique_temp_path('vls_def_nowatch', '/')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	file_path := os.join_path(dir, 'other.v')
	os.write_file(file_path, 'module probe\n\nfn helper_a() {}\n') or { panic(err) }
	uri := path_to_uri(file_path)
	mut app := &App{
		open_files:           map[string]string{}
		symbol_index:         map[string]IndexEntry{}
		definition_cache:     map[string]DefinitionCache{}
		indexed_dir_walk_ms:  map[string]i64{}
		watched_files_active: false
	}
	app.reindex_uri(uri)
	first := app.find_indexed_source_definition(dir, 'helper_a', '', false, 'probe').location
	assert first != none, 'the first sibling is found'

	sibling := os.join_path(dir, 'sibling.v')
	os.write_file(sibling, 'module probe\n\nfn helper_sibling() {}\n') or { panic(err) }
	second := app.find_indexed_source_definition(dir, 'helper_sibling', '', false, 'probe').location
	assert second != none, 'a new sibling must be found without watchers'
}
