// Copyright (c) 2025 Alexander Medvednikov. All rights reserved.
// Use of this source code is governed by a GPL license that can be found in the LICENSE file.
module main

import json2
import os

// semantic_token_types returns the ordered list of token-type names that forms
// the server's SemanticTokensLegend. Indices must match the sem_tok_* constants.
fn semantic_token_types() []string {
	return ['keyword', 'comment', 'string', 'number', 'type', 'function', 'method', 'field', 'variable',
		'namespace', 'macro', 'parameter', 'receiverParameter', 'attribute', 'enumMember']
}

// semantic_token_modifiers returns the ordered list of modifier names.
fn semantic_token_modifiers() []string {
	return ['declaration', 'constant', 'mutable', 'defaultLibrary', 'synthetic']
}

// SemToken holds the absolute position and classification of one semantic token.
struct SemToken {
mut:
	line     int
	start    int
	length   int
	type_idx int
	mod_bits int
	// provisional marks a token the local classifier resolved by heuristic
	// (step 4 of section 5.2) rather than by a binding, member or declaration,
	// so the resolver may correct it from the module table. It is internal:
	// encode_semantic_tokens ignores it, so the wire shape is unchanged.
	provisional bool
}

// ByteSpan is an inclusive/exclusive byte range `[start, end)` in a line, used to carry
// function-signature group and parameter-name positions for lowercase type detection.
struct ByteSpan {
	start int
	end   int
}

// tokenize_v_source returns all semantic tokens for the given V source text.
// It is the thin pipeline facade: lex (stage 1), collect this file's facts,
// classify (stage 2).
fn tokenize_v_source(content string) []SemToken {
	lines := content.split_into_lines()
	lexed, _ := lex_v_lines(lines)
	mut import_aliases := map[string]bool{}
	for alias, _ in parse_import_aliases(content) {
		import_aliases[alias] = true
	}
	facts := build_file_facts(lines, lexed)
	mut state := build_classify_state(facts, import_aliases, facts.labels)
	return classify_v_tokens(lines, lexed, mut state)
}

// Syntax mode keeps classifications known without interpreting identifiers.
// The legend stays stable across modes, so an existing delta can clear or
// replace tokens after a configuration change. `semantic_tokens_for` is the
// cache-aware pipeline (phase 5); syntax mode drops the non-lexical kinds from
// its result so repeated requests answer from the cache.
fn tokenize_v_source_for_mode(mut app App, uri string, content string, mode string) []SemToken {
	if mode == 'none' {
		return []SemToken{}
	}
	tokens := app.serve_merged_tokens(uri, content, mode)
	if mode == 'syntax' {
		return tokens.filter(it.type_idx in [sem_tok_keyword, sem_tok_comment, sem_tok_string,
			sem_tok_number, sem_tok_macro])
	}
	return tokens
}

// serve_merged_tokens is the production semantic-token serving seam (Item 4). It
// splits resolve into a cheap synchronous file-local pass and an expensive
// app-aware pass, running the expensive part on a cancellable, debounced
// background ticket when a resolve scheduler is installed — so Stage D is never
// computed synchronously on the request path. Concretely it serves, in order:
// any already-published app-aware result for this text+generation, then any
// still-cached result, then (scheduler present) the file-local `correct()`
// answer while scheduling the background refine, and only in apps without a
// scheduler (the unit-test harness) does it fall back to today's fully
// synchronous resolve. `semantic_tokens_for` remains the full-synchronous,
// directly-tested pipeline.
fn (mut app App) serve_merged_tokens(uri string, content string, mode string) []SemToken {
	if mode == 'none' {
		return []SemToken{}
	}
	fingerprint := content.hash()
	// Prefer a finished background app-aware resolve that matches this exact
	// text and index generation, stale or not-yet-finished falls through.
	if finished := app.resolve_take_done(uri, content) {
		mut entry := app.sem_doc_cache[uri] or { SemDocCache{ fingerprint: fingerprint } }
		app.sem_cache_request_seq++
		entry.fingerprint = fingerprint
		entry.local = app.warm_or_build_local(uri, content)
		entry.resolved = finished
		entry.resolved_generation = app.index_generation
		entry.last_request = app.sem_cache_request_seq
		app.sem_doc_cache[uri] = entry
		return finished
	}
	if cached := app.sem_doc_cache[uri] {
		if cached.fingerprint == fingerprint && cached.resolved.len > 0
			&& cached.resolved_generation == app.index_generation {
			app.sem_cache_request_seq++
			mut entry := cached
			entry.last_request = app.sem_cache_request_seq
			app.sem_doc_cache[uri] = entry
			return entry.resolved
		}
	}
	if app.sem_resolve_scheduler != none {
		// Defer progress on the request path. `resolved` initially holds the
		// cheap file-local answer so a repeat request is served from cache; the
		// background ticket replaces it with the app-aware refine, which the
		// `resolve_take_done` branch above picks up on a later request.
		local := app.warm_or_build_local(uri, content)
		fast := app.file_local_correct(uri, content, &local)
		app.sem_cache_request_seq++
		app.sem_doc_cache[uri] = SemDocCache{
			fingerprint:         fingerprint
			local:               local
			resolved:            fast
			resolved_generation: app.index_generation
			last_request:        app.sem_cache_request_seq
		}
		app.sem_request_path_resolves++
		app.schedule_sem_resolve(uri, content, local)
		return fast
	}
	// No scheduler (unit tests, minimal apps): keep today's full synchronous
	// resolve for correctness.
	return app.semantic_tokens_for(uri, content, mode)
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
	// Ensure the project index scope like every other read feature: the
	// resolver folds cross-module member facts from the in-memory index, so the
	// module being imported must be indexed before we answer. The shallow
	// per-module ensure in `build_app_resolve_ctx` covers that even when this
	// scope ensure is a no-op on the cache-fast path. The requesting buffer is
	// excluded: this request parses that text itself, and every fact it folds
	// for that buffer comes from the parse, not from the edit's dropped index
	// entry, so reindexing it here would only parse the same bytes twice.
	app.ensure_index_scope_for_request_skipping(app.index_scope_for_uri(uri), uri)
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
	raw_tokens := convert_tokens_to_encoding(tokenize_v_source_for_mode(mut app, uri, content, mode), lines, app.position_encoding)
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
	// Same scope ensure as the full request, with the requesting buffer excluded
	// for the same reason: this request parses that text itself.
	app.ensure_index_scope_for_request_skipping(app.index_scope_for_uri(uri), uri)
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
	raw_tokens := convert_tokens_to_encoding(tokenize_v_source_for_mode(mut app, uri, content, mode), lines, app.position_encoding)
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

// convert_tokens_to_encoding rewrites each token's byte-based `start`/`length`
// into the client's negotiated position encoding, so semantic-token positions
// are consistent with the advertised encoding for non-ASCII lines (P2-01).
fn convert_tokens_to_encoding(tokens []SemToken, lines []string, enc PositionEncoding) []SemToken {
	if enc == .utf8 {
		// The tokenizer already works in byte offsets.
		return tokens
	}
	mut out := []SemToken{cap: tokens.len}
	for tok in tokens {
		if tok.line < 0 || tok.line >= lines.len {
			out << tok
			continue
		}
		line := lines[tok.line]
		enc_start := byte_to_encoded_col(line, tok.start, enc)
		enc_end := byte_to_encoded_col(line, tok.start + tok.length, enc)
		out << SemToken{
			...tok
			start:  enc_start
			length: enc_end - enc_start
		}
	}
	return out
}

// encode_semantic_tokens converts absolute-position SemTokens into the
// delta-encoded integer array required by the LSP SemanticTokens protocol.
// Tokens must already be ordered by (line, start) ascending.
fn encode_semantic_tokens(raw_tokens []SemToken) []int {
	mut result := []int{}
	mut prev_line := 0
	mut prev_char := 0
	for tok in raw_tokens {
		delta_line := tok.line - prev_line
		delta_char := if tok.line == prev_line { tok.start - prev_char } else { tok.start }
		result << delta_line
		result << delta_char
		result << tok.length
		result << tok.type_idx
		result << tok.mod_bits
		prev_line = tok.line
		prev_char = tok.start
	}
	return result
}
