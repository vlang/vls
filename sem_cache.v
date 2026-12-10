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
