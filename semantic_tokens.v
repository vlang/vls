// Copyright (c) 2025 Alexander Medvednikov. All rights reserved.
// Use of this source code is governed by a GPL license that can be found in the LICENSE file.
module main

import json2
import os

// semantic_token_types returns the ordered list of token-type names that forms
// the server's SemanticTokensLegend. Indices must match the sem_tok_* constants.
fn semantic_token_types() []string {
	return ['keyword', 'comment', 'string', 'number', 'type', 'function', 'method', 'property',
		'variable', 'namespace', 'macro', 'parameter', 'receiverParameter', 'attribute']
}

// semantic_token_modifiers returns the ordered list of modifier names.
fn semantic_token_modifiers() []string {
	return ['declaration', 'constant', 'mutable', 'defaultLibrary']
}

// SemToken holds the absolute position and classification of one semantic token.
struct SemToken {
	line     int
	start    int
	length   int
	type_idx int
	mod_bits int
}

// ByteSpan is an inclusive/exclusive byte range `[start, end)` in a line, used to carry
// function-signature group and parameter-name positions for lowercase type detection.
struct ByteSpan {
	start int
	end   int
}

// tokenize_v_source returns all semantic tokens for the given V source text.
fn tokenize_v_source(content string) []SemToken {
	lines := content.split_into_lines()
	mut import_aliases := map[string]bool{}
	for alias, _ in parse_import_aliases(content) {
		import_aliases[alias] = true
	}
	constant_variables, mutable_variables, parameter_variables, receiver_parameter_variables, line_scopes := collect_bindings_and_scopes(lines)
	mut state := TokenizeState{
		import_aliases:               import_aliases
		constant_variables:           constant_variables
		mutable_variables:            mutable_variables
		parameter_variables:          parameter_variables
		receiver_parameter_variables: receiver_parameter_variables
		goto_label_names:             collect_goto_label_names(lines)
	}
	mut tokens := []SemToken{}
	for line_idx, line in lines {
		state.variable_scope = line_scopes[line_idx]
		tokenize_v_line(line, line_idx, mut state, mut tokens)
		// A `'` opening a continuation line is a lifetime when the previous
		// line ends in `[` or `,`; track the trailer so the next line knows.
		trailer := line_trailer_byte(line)
		if trailer >= 0 {
			state.prev_trailer = trailer
		}
	}
	return tokens
}

// Syntax mode keeps classifications known without interpreting identifiers.
// The legend stays stable across modes, so an existing delta can clear or
// replace tokens after a configuration change.
fn tokenize_v_source_for_mode(content string, mode string) []SemToken {
	if mode == 'none' { return []SemToken{} }
	tokens := tokenize_v_source(content)
	if mode == 'syntax' {
		return tokens.filter(it.type_idx in [sem_tok_keyword, sem_tok_comment, sem_tok_string,
			sem_tok_number, sem_tok_macro])
	}
	return tokens
}

// handle_semantic_tokens handles the textDocument/semanticTokens/full LSP request,
// returning semantic highlighting data for the entire document.
fn (mut app App) handle_semantic_tokens(request Request) Response {
	params := json2.decode[SemanticTokensParams](request.params) or {
		$if debug {
			log('Failed to decode SemanticTokensParams: ${err}')
		}
		return Response{
			id:     request.id
			result: 'null'
		}
	}
	uri := params.text_document.uri
	mode := app.semantic_tokens_mode_for_uri(uri)
	if mode == 'none' {
		return Response{ id: request.id, result: app.remember_semantic_tokens(uri, []) }
	}
	content := app.open_files[uri] or { os.read_file(uri_to_path(uri)) or { '' } }
	if content == '' {
		// An empty document has an empty token set, not a null result (P2-01).
		return Response{
			id:     request.id
			result: app.remember_semantic_tokens(uri, [])
		}
	}
	lines := content.split_into_lines()
	raw_tokens := convert_tokens_to_encoding(tokenize_v_source_for_mode(content, mode), lines, app.position_encoding)
	encoded := encode_semantic_tokens(raw_tokens)
	return Response{
		id:     request.id
		result: app.remember_semantic_tokens(uri, encoded)
	}
}

// handle_semantic_tokens_range handles textDocument/semanticTokens/range.
// It tokenizes the full document but only encodes tokens within the requested range,
// which reduces payload size for large files.
fn (mut app App) handle_semantic_tokens_range(request Request) Response {
	params := json2.decode[SemanticTokensRangeParams](request.params) or {
		$if debug {
			log('Failed to decode SemanticTokensRangeParams: ${err}')
		}
		return Response{
			id:     request.id
			result: 'null'
		}
	}
	uri := params.text_document.uri
	mode := app.semantic_tokens_mode_for_uri(uri)
	if mode == 'none' {
		return Response{ id: request.id, result: SemanticTokens{ data: [] } }
	}
	content := app.open_files[uri] or { os.read_file(uri_to_path(uri)) or { '' } }
	if content == '' {
		return Response{
			id:     request.id
			result: SemanticTokens{
				data: []
			}
		}
	}
	lines := content.split_into_lines()
	raw_tokens := convert_tokens_to_encoding(tokenize_v_source_for_mode(content, mode), lines, app.position_encoding)
	start_line := params.range.start.line
	start_char := params.range.start.char
	end_line := params.range.end.line
	end_char := params.range.end.char
	// semanticTokens/range must return only tokens inside the requested range, so
	// bound by character on the boundary lines too — not just by line. A token at
	// (line, start) is kept when its start position is >= the range start and <
	// the range end in (line, char) order; this excludes tokens before the start
	// character on the first line and at/after the end character on the last line.
	range_tokens := raw_tokens.filter((it.line > start_line || (it.line == start_line && it.start >= start_char))
		&& (it.line < end_line || (it.line == end_line && it.start < end_char)))
	encoded := encode_semantic_tokens(range_tokens)
	return Response{
		id:     request.id
		result: SemanticTokens{
			data: encoded
		}
	}
}
