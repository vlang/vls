module main

// Fuzzy workspace-symbol ranking. Trigrams are calculated only for symbols
// that match the current query: persisting 32 short strings plus map entries
// per symbol consumed substantial memory on large Windows workspaces.

// fuzzy_trigram_max_per_symbol caps the stored trigram list per symbol, so the
// cache grows with the symbol count and never with name length.
const fuzzy_trigram_max_per_symbol = 32

// Match classes, best first. Only classes 0..4 are returned; anything else is
// not a match.
const fuzzy_class_exact = 0
const fuzzy_class_prefix = 1
const fuzzy_class_boundary = 2
const fuzzy_class_substring = 3
const fuzzy_class_subsequence = 4

// CamelCase, acronym transitions, and snake_case boundaries permit short
// queries such as hR -> HttpRequest without matching arbitrary interior letters.
fn fuzzy_word_boundary_match(query string, name string) bool {
	needle := fuzzy_normalize(query)
	if needle == '' { return false }
	lower := name.to_lower()
	mut matched := 0
	mut previous := -2
	for i, c in name {
		boundary := i == 0 || !is_ident_char(name[i - 1]) || name[i - 1] == `_`
			|| (c >= `A` && c <= `Z` && ((name[i - 1] >= `a` && name[i - 1] <= `z`)
				|| (i + 1 < name.len && name[i + 1] >= `a` && name[i + 1] <= `z`)))
		if (boundary || i == previous + 1) && lower[i] == needle[matched] {
			previous = i
			matched++
			if matched == needle.len { return true }
		}
	}
	return false
}

// fuzzy_normalize lowercases and drops underscores so `helper_name` also
// matches `helpername`-style queries.
fn fuzzy_normalize(s string) string {
	return s.to_lower().replace('_', '')
}

// fuzzy_trigrams returns the distinct trigrams of an already-normalized name
// in first-seen order, capped at fuzzy_trigram_max_per_symbol. Names shorter
// than 3 characters contribute no trigrams. Dedup scans the output slice
// instead of a map: at most 32 entries, so a linear scan is cheaper than
// hashing, and it allocates nothing per symbol.
fn fuzzy_trigrams(normalized string) []string {
	if normalized.len < 3 {
		return []string{}
	}
	mut out := []string{cap: fuzzy_trigram_max_per_symbol}
	for i in 0 .. normalized.len - 2 {
		if out.len >= fuzzy_trigram_max_per_symbol {
			break
		}
		tri := normalized[i..i + 3]
		mut dup := false
		for prev in out {
			if prev == tri {
				dup = true
				break
			}
		}
		if !dup {
			out << tri
		}
	}
	return out
}

// fuzzy_is_subsequence reports whether every byte of `needle` appears in
// `haystack` in order. Both sides must already be normalized.
fn fuzzy_is_subsequence(needle string, haystack string) bool {
	if needle.len == 0 {
		return true
	}
	mut ni := 0
	for hi in 0 .. haystack.len {
		if haystack[hi] == needle[ni] {
			ni++
			if ni >= needle.len {
				return true
			}
		}
	}
	return false
}

// fuzzy_match_class ranks how one symbol relates to the query: exact, prefix,
// or substring on the normalized name, else
// subsequence-only, else -1 for no match.
fn fuzzy_match_class(normalized_name string, nq string) int {
	if normalized_name == nq {
		return fuzzy_class_exact
	}
	if normalized_name.starts_with(nq) {
		return fuzzy_class_prefix
	}
	if normalized_name.contains(nq) {
		return fuzzy_class_substring
	}
	if fuzzy_is_subsequence(nq, normalized_name) {
		return fuzzy_class_subsequence
	}
	return -1
}

// FuzzyRankedSymbol is one workspace-symbol candidate with its ranking keys.
struct FuzzyRankedSymbol {
	overlap int
	cls     int
	name    string
	uri     string
	kind    int
	sel     LSPRange
}

// Exact, prefix, and word-boundary matches precede weaker matches. Trigram
// overlap distinguishes candidates within a class, with shorter names first,
// then name/uri/position/kind so the order is total and stable
// across runs.
fn fuzzy_rank_compare(a &FuzzyRankedSymbol, b &FuzzyRankedSymbol) int {
	if a.cls != b.cls {
		return a.cls - b.cls
	}
	if a.overlap != b.overlap {
		return b.overlap - a.overlap
	}
	if a.name.len != b.name.len { return a.name.len - b.name.len }
	if a.name != b.name {
		return if a.name < b.name { -1 } else { 1 }
	}
	if a.uri != b.uri {
		return if a.uri < b.uri { -1 } else { 1 }
	}
	if a.sel.start.line != b.sel.start.line {
		return a.sel.start.line - b.sel.start.line
	}
	if a.sel.start.char != b.sel.start.char {
		return a.sel.start.char - b.sel.start.char
	}
	if a.kind != b.kind {
		return a.kind - b.kind
	}
	return 0
}

// A short name has at most 32 distinct trigrams. Test membership directly
// there and preserve first-seen truncation for longer matching names.
fn fuzzy_overlap(normalized string, query_tris []string) int {
	if query_tris.len == 0 { return 0 }
	mut overlap := 0
	if normalized.len <= fuzzy_trigram_max_per_symbol + 2 {
		for tri in query_tris {
			if normalized.contains(tri) { overlap++ }
		}
	} else {
		trigrams := fuzzy_trigrams(normalized)
		for tri in query_tris {
			if tri in trigrams { overlap++ }
		}
	}
	return overlap
}

fn fuzzy_rank_prepared(mut ranked []FuzzyRankedSymbol, name string, normalized string,
	uri string, kind int, sel LSPRange, nq string,
	query_tris []string, use_fuzzy_recall bool) {
	mut cls := fuzzy_match_class(normalized, nq)
	if cls >= fuzzy_class_substring && fuzzy_word_boundary_match(nq, name) {
		cls = fuzzy_class_boundary
	}
	if cls < 0 || cls > fuzzy_class_subsequence {
		return
	}
	if cls == fuzzy_class_subsequence && !use_fuzzy_recall {
		return
	}
	ranked << FuzzyRankedSymbol{
		overlap: fuzzy_overlap(normalized, query_tris)
		cls:     cls
		name:    name
		uri:     uri
		kind:    kind
		sel:     sel
	}
}
