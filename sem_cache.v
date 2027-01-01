// Copyright (c) 2025 Alexander Medvednikov. All rights reserved.
// Use of this source code is governed by a GPL license that can be found in the LICENSE file.
module main

import time

// The per-document semantic-token cache. It stores each open document's parsed
// facts and classified local tokens along with their final resolved byte tokens,
// so an unchanged-text request answers straight from the cache. When only the
// index moved (e.g. a sibling file was edited), it re-runs just the resolution
// step — never re-lexing, re-parsing, or re-classifying the text. `didClose`
// drops the entry, and the map is LRU-bounded like the other caches.

// SemDocCache is one document's cached semantic-token pipeline output.
struct SemDocCache {
mut:
	// fingerprint is `content.hash()`; any text change keys a full rebuild.
	fingerprint int
	// local holds the parsed facts and classified local tokens, reused across
	// index generations.
	local StageLocal
	// resolved is the final per-line byte-token stream. The position-encoding
	// format is derived from it on demand, so range slicing and encoding changes
	// work from this single source.
	resolved []SemToken
	// resolved_generation is the index_generation at which `resolved` was produced.
	resolved_generation u64
	// last_request is a sequence number used for LRU eviction.
	last_request u64
}

// sem_cache_max_entries bounds the per-document semantic-token cache.
const sem_cache_max_entries = 128

// semantic_tokens_for returns the resolved byte tokens for `content`, using the
// cache when the text (fingerprint) and index generation are unchanged, and
// re-resolving only when the index moved. Mode 'none' yields nothing.
fn (mut app App) semantic_tokens_for(uri string, content string, mode string) []SemToken {
	if mode == 'none' {
		return []SemToken{}
	}
	fingerprint := content.hash()
	if cached := app.sem_doc_cache[uri] {
		if cached.fingerprint == fingerprint && cached.resolved.len > 0
			&& cached.resolved_generation == app.index_generation {
			// Same text and same index with a non-empty resolved stream: return the
			// cached result, bumping LRU recency. `facts_for_open` clears `resolved`
			// when it rebuilds local for changed text, so an empty stream here means
			// the resolved output no longer matches the current text and must not be
			// served.
			mut entry := cached
			app.sem_cache_request_seq++
			entry.last_request = app.sem_cache_request_seq
			app.sem_doc_cache[uri] = entry
			return entry.resolved
		}
		if cached.fingerprint == fingerprint {
			// Text unchanged but the index moved (a sibling file was edited): reuse
			// the parsed local output and re-run resolution only.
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
	// Text changed (or this is a first request): rebuild everything, then evict if
	// the cache is over-bounded. The local model (lex+facts+classify) is taken
	// from the background-warmed model when one is already available for this
	// text (`warm_or_build_local`), so a fresh request right after `didChange`
	// does not pay for lexing, fact collection and classification synchronously;
	// resolution still runs here against the current index.
	app.sem_cache_request_seq++
	local := app.warm_or_build_local(uri, content)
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
// reusing the parsed facts from the semantic-token cache entry when the text
// fingerprint matches, and parsing fresh (and caching the result) otherwise.
// The returned facts are a snapshot of this file's parse, independent of the
// cache entry (V copies the entry out of the map), so callers must treat them
// as read-only. They describe the buffer at the moment of the call, which is
// all the hover/document-highlight/rename features need. This is the single
// integration point those features use to read local bindings from FileFacts
// instead of text heuristics.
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
	// Reuse the existing entry when there is one, but the text changed: keep the
	// freshly parsed `local` (so the next resolve pass reuses it), update the
	// fingerprint, and invalidate any resolved output that was produced for the
	// OLD text. `resolved_generation` is set to a value that can never equal the
	// current index, and `resolved` is cleared, so a later semantic_tokens_for
	// never serves stale tokens from before the edit; it re-resolves against the
	// new local instead. Otherwise add a fresh entry.
	if existing := app.sem_doc_cache[uri] {
		mut entry := existing
		entry.fingerprint = fingerprint
		entry.local = app.warm_or_build_local(uri, content)
		entry.resolved = []SemToken{}
		entry.resolved_generation = 0
		entry.last_request = app.sem_cache_request_seq
		app.sem_doc_cache[uri] = entry
		return &entry.local.facts
	}
	mut entry := SemDocCache{
		fingerprint:         fingerprint
		local:               app.warm_or_build_local(uri, content)
		resolved_generation: app.index_generation
		last_request:        app.sem_cache_request_seq
	}
	app.sem_doc_cache[uri] = entry
	return &entry.local.facts
}

// warm_or_build_local returns the file-local document model for `content` of
// `uri`, taking the background-warmed copy when one is already available for
// this fingerprint (a non-building read) and building it synchronously only when
// there is none. This is the integration point that gives the document model
// its per-uri ownership: after `didChange` warms the model in the background, a
// cold `semantic_tokens_for` / `facts_for_open` consumes it here instead of
// re-deriving lex+facts+classify on the request path. Apps lacking a scheduler
// keep today's synchronous cold build, counted by `sem_request_path_builds` for
// observability and as a regression guard.
fn (mut app App) warm_or_build_local(uri string, content string) StageLocal {
	if local := app.sem_model_take(uri, content) {
		return local
	}
	app.sem_request_path_builds++
	return build_stage_local(content)
}

// st_fast_warm_local is the Step-3 cache-miss fast path for semantic tokens.
// `warm_or_build_local` consumes a warm model when one already exists, else
// rebuilds on the request path. This variant additionally waits briefly for a
// sem-model worker that is about to publish the *exact* model for this text
// (a didChange already queued it, so the request and the worker are both about
// to derive the same StageLocal): instead of redundantly building it, the
// request path yields the few milliseconds the worker needs and reuses its
// publish. It always returns a correct StageLocal; on timeout it falls back to
// the synchronous build, so the happy path is a pure latency win and never a
// correctness regression.
//
// While it waits it drops the live-request mark so the worker's idle gate does
// not block it from publishing, and re-marks before returning (the dispatch
// loop's own leave balances the outer enter). The wait is bounded by
// sem_st_fast_wait_ms and re-checks the warmed map on every wake, so a publish
// for some other uri, or a second worker publish, cannot hang or overshoot it.
fn (mut app App) st_fast_warm_local(uri string, content string) StageLocal {
	if local := app.sem_model_take(uri, content) {
		return local
	}
	if mut s := app.sem_model_scheduler {
		fingerprint := content.hash()
		if s.sem_model_will_publish(uri, fingerprint) {
			// A worker holds the exact job. Nudge it and drop the live-request
			// mark so its idle gate clears, then wait for the publish.
			s.wake.try_push(true)
			app.request_in_flight_leave()
			sw := time.new_stopwatch()
			for {
				if local := app.sem_model_take(uri, content) {
					app.request_in_flight_enter()
					return local
				}
				if sw.elapsed().milliseconds() >= sem_st_fast_wait_ms {
					break
				}
				select {
					_ := <-s.published {
					}
					sem_st_fast_poll_ms * time.millisecond {
					}
				}
			}
			app.request_in_flight_enter()
		}
	}
	// No worker job in flight, or timed out: build synchronously.
	app.sem_request_path_builds++
	return build_stage_local(content)
}

// sem_st_fast_wait_ms bounds the Step-3 cache-miss wait on the worker's publish,
// and sem_st_fast_poll_ms is the re-check cadence while waiting.
const sem_st_fast_wait_ms = 40
const sem_st_fast_poll_ms = 5

// bindings_visible_at returns the FileFacts bindings visible at byte column
// `byte_col` of `line` for the open buffer `content` of `uri`, as LocalBindings.
// It walks scopes from the innermost covering one up to the file scope, deduped
// by name with the innermost scope winning. Every binding carries a uniform
// (name, line, column) identity, so callers can rely on consistent positions.
//
// This is a cursor-local read. On the warm document model it is an indexed
// `visible_bindings_at` walk; when the model is stale it falls back to the
// cheap text scanner rather than forcing a full-document build. A
// hover/highlight/rename request never builds the model on its own path.
fn (mut app App) bindings_visible_at(uri string, content string, line int, byte_col int) []LocalBinding {
	if facts := app.facts_cached(uri, content) {
		return facts.visible_bindings_at(line, byte_col)
	}
	return app.text_bindings_at(content, line, byte_col)
}

// cursor_binding_at returns the innermost visible binding named `name` at byte
// column `byte_col` of `line`, as a FileFacts Binding. On the warm model it is
// the indexed `binding_at` lookup; when the model is stale it falls back to the
// cheap cursor-local text scanner (master's behavior) so the request never
// forces a full-document build or a resolve pass on its path.
fn (mut app App) cursor_binding_at(uri string, content string, name string, line int, byte_col int) ?Binding {
	if facts := app.facts_cached(uri, content) {
		return facts.binding_at(name, line, byte_col)
	}
	bindings := app.text_bindings_at(content, line, byte_col)
	// The scanner returns bindings from the outermost scope to the innermost, so
	// the innermost same-named binding is the last match, matching FileFacts'
	// innermost-scope-wins resolution.
	for i := bindings.len - 1; i >= 0; i-- {
		if bindings[i].name == name {
			return Binding{
				name:      name
				decl_line: bindings[i].line
				decl_col:  bindings[i].column
				typ:       bindings[i].typ
			}
		}
	}
	return none
}

// facts_cached returns the warm FileFacts for the open buffer `content` of
// `uri` when a semantic-token cache entry already matches the current text, and
// none otherwise. Unlike `facts_for_open` it never builds: a miss means the
// document model is stale, and the caller falls back to the cheap cursor-local
// text scanner instead of forcing a full-document build on the request path.
fn (mut app App) facts_cached(uri string, content string) ?&FileFacts {
	fingerprint := content.hash()
	if cached := app.sem_doc_cache[uri] {
		if cached.fingerprint == fingerprint {
			return &cached.local.facts
		}
	}
	return none
}

// text_bindings_at scans the open buffer `content` from its enclosing function
// start to byte column `byte_col` of `line` with the cheap cursor-local text
// scanner (`local_scope_bindings_in_lines`), returning the visible
// LocalBindings. This is master's hover/highlight/rename path, used only when
// the FileFacts document model is stale, so those requests never block on a
// full-document build.
fn (mut app App) text_bindings_at(content string, line int, byte_col int) []LocalBinding {
	lines := content.split_into_lines()
	if line < 0 || line >= lines.len {
		return []LocalBinding{}
	}
	char_col := byte_to_encoded_col(lines[line], byte_col, app.position_encoding)
	return app.local_scope_bindings_in_lines(lines, Position{
		line: line
		char: char_col
	})
}

// evict_sem_cache drops the least-recently-used half of the semantic-token cache,
// keeping it bounded.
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
	// Drop any background-warmed model for the closed document too, so its warm
	// copy is not served if the URI is later reopened with different text.
	app.drop_sem_model(uri)
	// Cancel any in-flight or pending background app-aware resolve for it.
	app.drop_sem_resolve(uri)
	// The resolve context is self-invalidating, but a closed document will not
	// ask again, so release its copy with the rest of the entry.
	app.app_resolve_ctx_cache.delete(uri)
}
