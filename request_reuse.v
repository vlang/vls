// Copyright (c) 2026 Alexander Medvednikov. All rights reserved.
// Use of this source code is governed by a GPL license that can be found in the LICENSE file.
module main

import time
import json2

// Editors can send the same position request from several views of a buffer.
// Keep only the preceding successful answer during a short burst. Never retain
// a request id, and always go through normal validation and cancellation.
struct PositionReply {
	method  Method
	params  string
	files   int
	index   u64
	imports u64
	at_ms   i64
	result  ResponseResult
}

fn (app &App) position_reply(method Method, request Request, response Response) ?PositionReply {
	if request.params.len > 4096 || response.id != request.id || response.result is string {
		return none
	}
	if response.result is CompletionList {
		list := response.result as CompletionList
		if list.items.len == 0 || list.items.len > completion_item_budget { return none }
	}
	return PositionReply{
		method:  method
		params:  request.params
		files:   app.open_files_generation
		index:   app.index_generation
		imports: app.completion_imports_generation
		at_ms:   time.now().unix_milli()
		result:  response.result
	}
}

fn (reply &PositionReply) reuse(app &App, method Method, request Request) ?Response {
	if reply.method != method
		|| reply.files != app.open_files_generation || reply.index != app.index_generation
		|| reply.imports != app.completion_imports_generation {
		return none
	}
	elapsed := time.now().unix_milli() - reply.at_ms
	if elapsed < 0 || elapsed >= 100 { return none }
	if reply.params != request.params {
		// An indexed hover or jump belongs to a token. Completion and
		// signature help depend on the exact insertion point.
		if method !in [.hover, .definition, .declaration]
			|| !app.same_position_identifier(reply.params, request.params) {
			return none
		}
	}
	if method == .completion {
		if scan := app.completion_imports_scan {
			if scan.result.len > 0 { return none }
		}
	}
	return Response{ id: request.id, result: reply.result }
}

struct WorkspaceMatches {
	query      string
	generation u64
	items      []WorkspaceSymbol
}

// A complete result for a three-byte (or longer) prefix contains every
// subsequence match. Longer prefixes can only remove candidates. Rank again
// because an exact or word-boundary hit can change as the user types.
fn (cached &WorkspaceMatches) refine(query string) ?[]WorkspaceSymbol {
	if cached.query == query { return cached.items }
	if cached.items.len >= workspace_symbol_budget { return none }
	prefix := fuzzy_normalize(cached.query)
	needle := fuzzy_normalize(query)
	if prefix.len < 3 || !needle.starts_with(prefix) { return none }
	trigrams := fuzzy_trigrams(needle)
	mut ranked := []FuzzyRankedSymbol{cap: cached.items.len}
	for item in cached.items {
		fuzzy_rank_prepared(mut ranked, item.name, fuzzy_normalize(item.name), item.location.uri,
			item.kind, item.location.range, needle, trigrams, true)
	}
	ranked.sort_with_compare(fuzzy_rank_compare)
	mut matches := []WorkspaceSymbol{cap: ranked.len}
	for hit in ranked {
		matches << WorkspaceSymbol{ name: hit.name, kind: hit.kind, location: Location{ uri: hit.uri, range: hit.sel } }
	}
	return matches
}

// Both positions must be strictly inside the same identifier. At its edges
// individual handlers can prefer the adjacent punctuation or member.
fn (app &App) same_position_identifier(first string, second string) bool {
	a := json2.decode[TextDocumentPositionParams](first) or { return false }
	b := json2.decode[TextDocumentPositionParams](second) or { return false }
	if a.text_document.uri != b.text_document.uri || a.position.line != b.position.line {
		return false
	}
	content := app.open_files[a.text_document.uri] or { return false }
	line := source_line_at_index(content, a.position.line) or { return false }
	start, end := find_word_bounds_at_col(line, a.position.char, app.position_encoding)
	return start >= 0 && a.position.char > start && a.position.char < end
		&& b.position.char > start && b.position.char < end
}
