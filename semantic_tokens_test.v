module main

import json2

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

fn test_range_tokenization_matches_full_prefix_across_comments_and_unicode() {
	for newline in ['\n', '\r\n', '\r'] {
		source := ['module probe', 'import os as fs', '/* comment', 'continued */', 'fn example() {',
			"\ttext := '🚀' + fs.home_dir()", '\tprintln(text)', '}'].join(newline)
		for enc in [PositionEncoding.utf8, .utf16, .utf32] {
			for mode in ['full', 'syntax'] {
				all := semantic_source_tokens(source, mode, enc, -1)
				for last in [0, 3, 5, 6] {
					assert semantic_source_tokens(source, mode, enc, last) == all.filter(it.line <= last)
				}
			}
			tokens := semantic_source_tokens(source, 'full', enc, 5)
			line := source.split_into_lines()[5]
			col := byte_to_encoded_col(line, line.index('fs.') or { panic('missing alias') }, enc)
			assert tokens.any(it.line == 5 && it.start == col && it.type_idx == sem_tok_namespace)
		}
	}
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
