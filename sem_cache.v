// Copyright (c) 2025 Alexander Medvednikov. All rights reserved.
// Use of this source code is governed by a GPL license that can be found in the LICENSE file.
module main

// Stage 5: the per-document semantic-token cache (semantic-tokens architecture
// section 8.2/8.3). It holds each open document's stage 1-2 output (lex, facts,
// local tokens) and its stage 3 resolved byte tokens, so a repeated request for
// unchanged text answers from the cache, and an index change (a sibling-file
// edit, `index_generation` moving) re-runs only resolution — never the full
// lex/facts/classify pass. `didClose` drops the entry and the map is LRU-bounded
// to one constant, matching the definition_cache / format_cache pattern.

// SemDocCache is one document's cached pipeline output.
struct SemDocCache {
mut:
	// fingerprint is `content.hash()`: any text change keys a full rebuild.
	fingerprint int
	// local holds the stage 1-2 output, reused across index generations.
	local StageLocal
	// resolved is the stage 3 byte-token stream (positions are bytes, per-line,
	// sorted). Stage 4 (encoding) is derived from it on demand so range slicing
	// and position encoding changes work from the same source.
	resolved []SemToken
	// resolved_generation is the index_generation at which `resolved` was produced.
	resolved_generation u64
	// last_request is a sequence used for LRU eviction.
	last_request u64
}

// sem_cache_max_entries bounds the per-document semantic-token cache.
const sem_cache_max_entries = 128

// semantic_tokens_for is the cache-aware stage 1-4 pipeline. It returns the
// resolved byte tokens for `content`, reusing cached stage 1-2 and stage 3 work
// when the text (fingerprint) and the index generation are unchanged, and
// re-resolving only when the index moved. Mode 'none' yields nothing.
fn (mut app App) semantic_tokens_for(uri string, content string, mode string) []SemToken {
	if mode == 'none' {
		return []SemToken{}
	}
	fingerprint := content.hash()
	if cached := app.sem_doc_cache[uri] {
		if cached.fingerprint == fingerprint && cached.resolved_generation == app.index_generation {
			// Full hit: same text, same index. Bump LRU recency and return.
			mut entry := cached
			app.sem_cache_request_seq++
			entry.last_request = app.sem_cache_request_seq
			app.sem_doc_cache[uri] = entry
			return entry.resolved
		}
		if cached.fingerprint == fingerprint {
			// Text unchanged but the index moved (a sibling-file edit): reuse the
			// stage 1-2 output and re-run resolution only.
			app.sem_cache_request_seq++
			resolved := resolve_local(mut app, uri, content, mode, &cached.local)
			app.sem_doc_cache[uri] = SemDocCache{
				fingerprint:         fingerprint
				local:               cached.local
				resolved:            resolved
				resolved_generation: app.index_generation
				last_request:        app.sem_cache_request_seq
			}
			return resolved
		}
	}
	// Text changed (or first request): full rebuild, then evict if over-bounded.
	app.sem_cache_request_seq++
	local := stage12_for(content)
	resolved := resolve_local(mut app, uri, content, mode, &local)
	if uri !in app.sem_doc_cache && app.sem_doc_cache.len >= sem_cache_max_entries {
		app.evict_sem_cache()
	}
	app.sem_doc_cache[uri] = SemDocCache{
		fingerprint:         fingerprint
		local:               local
		resolved:            resolved
		resolved_generation: app.index_generation
		last_request:        app.sem_cache_request_seq
	}
	return resolved
}

// facts_for_open returns the FileFacts for the open buffer `content` of `uri`,
// reusing the local (stage 1-2) output of the semantic-token cache entry when the
// text fingerprint matches. When the text changed it builds stage12_for fresh and
// caches it (updating the entry's local facts and fingerprint), sharing the
// cache the semantic-token pipeline owns. The returned facts are read-only and
// shared with the resolve pass, so callers must not mutate them. This is the
// single seam the hover/document-highlight/rename features use to read local
// bindings from FileFacts instead of the text heuristics.
fn (mut app App) facts_for_open(uri string, content string) &FileFacts {
	fingerprint := content.hash()
	app.sem_cache_request_seq++
	if cached := app.sem_doc_cache[uri] {
		if cached.fingerprint == fingerprint {
			mut entry := cached
			entry.last_request = app.sem_cache_request_seq
			app.sem_doc_cache[uri] = entry
			return &entry.local.facts
		}
	}
	if uri !in app.sem_doc_cache && app.sem_doc_cache.len >= sem_cache_max_entries {
		app.evict_sem_cache()
	}
	// Reuse the existing entry when present so any already-resolved tokens and the
	// resolved generation are kept (a later resolve pass decides whether they are
	// still valid by the index generation); otherwise add a fresh one.
	if existing := app.sem_doc_cache[uri] {
		mut entry := existing
		entry.fingerprint = fingerprint
		entry.local = stage12_for(content)
		entry.last_request = app.sem_cache_request_seq
		app.sem_doc_cache[uri] = entry
		return &entry.local.facts
	}
	mut entry := SemDocCache{
		fingerprint:         fingerprint
		local:               stage12_for(content)
		resolved_generation: app.index_generation
		last_request:        app.sem_cache_request_seq
	}
	app.sem_doc_cache[uri] = entry
	return &entry.local.facts
}

// visible_facts_bindings returns, for the open buffer `content` of `uri`, every
// local binding FileFacts makes visible at byte column `byte_col` of `line`, as
// a LocalBinding. Like the text heuristic it returns, it mirrors the scope
// resolution that the resolver's binding_at uses: a scope walk from the
// innermost covering scope up to the file scope, deduped by name with the
// innermost scope winning. Param/receiver and synthetic bindings carry their
// FileFacts decl column, so callers get a uniform (name, decl_line, decl_col)
// identity (item 26 normalization).
fn (mut app App) visible_facts_bindings(uri string, content string, line int, byte_col int) []LocalBinding {
	facts := app.facts_for_open(uri, content)
	return file_facts_visible_bindings(facts, line, byte_col)
}

// file_facts_visible_bindings converts the FileFacts scope walk at a byte
// position into LocalBindings, innermost-scope-wins, deduped by name. It is the
// shared implementation both hover and document-highlight use.
fn file_facts_visible_bindings(facts &FileFacts, line int, byte_col int) []LocalBinding {
	mut result := []LocalBinding{}
	if facts.scopes.len == 0 {
		return result
	}
	mut cur := facts.scope_at(line, byte_col)
	mut seen := map[string]bool{}
	for cur >= 0 && cur < facts.scopes.len {
		scope := facts.scopes[cur]
		for name, b in scope.bindings {
			if b.decl_line < line || (b.decl_line == line && b.decl_col <= byte_col) {
				if name !in seen {
					seen[name] = true
					result << LocalBinding{
						name:   name
						line:   b.decl_line
						column: b.decl_col
						typ:    b.typ
					}
				}
			}
		}
		cur = facts.scopes[cur].parent
	}
	return result
}

// evict_sem_cache drops the least-recently-used half of the semantic-token cache,
// keeping it bounded (section 8.2).
fn (mut app App) evict_sem_cache() {
	mut items := []struct {
		uri  string
		last u64
	}{}
	for uri, entry in app.sem_doc_cache {
		items << struct {
			uri  string
			last u64
		}{ uri: uri, last: entry.last_request }
	}
	items.sort(a.last < b.last)
	for item in items {
		if app.sem_doc_cache.len <= sem_cache_max_entries / 2 {
			break
		}
		app.sem_doc_cache.delete(item.uri)
	}
}

// drop_sem_cache removes one document's cache entry, called on didClose.
fn (mut app App) drop_sem_cache(uri string) {
	app.sem_doc_cache.delete(uri)
}
