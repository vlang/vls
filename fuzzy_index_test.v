module main

fn test_parity_fuzzy_word_boundary_queries_include_camel_snake_and_acronyms() {
	assert fuzzy_word_boundary_match('hR', 'HttpRequest')
	assert fuzzy_word_boundary_match('hr', 'http_request')
	assert fuzzy_word_boundary_match('hs', 'HTTPServer')
	assert fuzzy_word_boundary_match('htreq', 'HttpRequest')
	assert !fuzzy_word_boundary_match('hp', 'HttpRequest')
	assert !fuzzy_word_boundary_match('ae', 'alphabet')
}

fn test_parity_workspace_symbol_boundary_matches_rank_before_substrings() {
	mut ranked := []FuzzyRankedSymbol{}
	for name in ['xhrvalue', 'HttpRequestLong', 'HttpRequest', 'hr', 'hr_prefix'] {
		normalized := fuzzy_normalize(name)
		fuzzy_rank_prepared(mut ranked, name, normalized,
			'file:///parity.v', sym_kind_function, LSPRange{}, 'hr', []string{}, false)
	}
	ranked.sort_with_compare(fuzzy_rank_compare)
	assert ranked.map(it.name) == ['hr', 'hr_prefix', 'HttpRequest', 'HttpRequestLong', 'xhrvalue']
}

fn test_fuzzy_overlap_matches_capped_distinct_trigrams() {
	queries := ['aaaa', 'abc', 'xyz0123', '789', 'aa']
	for name in ['aa', 'aaaaaa', 'abcdefghijklmnopqrstuvwxyz0123456789', 'abc'.repeat(24)] {
		for query in queries {
			tris := fuzzy_trigrams(query)
			stored := fuzzy_trigrams(name)
			assert fuzzy_overlap(name, tris) == tris.filter(it in stored).len
		}
	}
}
