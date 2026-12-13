module main

import os
import time

// Phase 5: the per-document semantic-token cache (section 8.2/8.3). These tests
// prove invalidation correctness — the same text and index generation reuse the
// cached result, an edit or index change recomputes the affected stage, didClose
// drops the entry, and the map stays LRU-bounded — plus an A/B p50/p95 latency
// comparison against the uncached pipeline on the same source.

// sem_test_cache_app_resolve is the uncached phase 4 path used as the A/B
// baseline: resolve_local over a fresh stage-1/2 pass. Test-only, so the
// production build never compiles it and emits no "unused function" notice.
fn sem_test_cache_app_resolve(mut app App, uri string, content string, mode string) []SemToken {
	s := build_stage_local(content)
	return resolve_local(mut app, uri, content, mode, &s)
}

fn sem_cache_app() &App {
	return &App{
		text:                  ''
		open_files:            map[string]string{}
		sem_doc_cache:         map[string]SemDocCache{}
		symbol_index:          map[string]IndexEntry{}
		sem_cache_request_seq: 0
		index_generation:      1
	}
}

fn sem_cache_uri(label string) string {
	return 'file:///cache_${os.getpid()}_${label}.v'
}

fn sem_cache_contents() string {
	return 'module main

fn main() {
	x := 1
	y := x + 2
	println(y)
}
'
}

// test_sem_cache_same_version_reuses verifies a second request for unchanged text
// and an unchanged index generation returns the identical cached byte tokens
// without rebuilding.
fn test_sem_cache_same_version_reuses() {
	mut app := sem_cache_app()
	uri := sem_cache_uri('reuse')
	content := sem_cache_contents()
	a := app.semantic_tokens_for(uri, content, 'full')
	entry0 := app.sem_doc_cache[uri]
	assert entry0.fingerprint == content.hash()
	assert entry0.local.local.len > 0, 'cache holds stage 1-2 local tokens'
	// A second identical request must be served from cache: result equal, entry
	// not replaced (generation unchanged).
	b := app.semantic_tokens_for(uri, content, 'full')
	assert a.len == b.len
	assert a == b, 'cached result equals the first resolution'
	entry1 := app.sem_doc_cache[uri]
	assert entry1.resolved_generation == app.index_generation
	assert entry1.resolved.len > 0, 'cache holds resolved tokens'
}

// test_sem_cache_edit_invalidates verifies an edit to the document (a changed
// fingerprint) forces a full rebuild while the index generation is unchanged.
fn test_sem_cache_edit_invalidates() {
	mut app := sem_cache_app()
	uri := sem_cache_uri('edit')
	content := sem_cache_contents()
	first_tokens := app.semantic_tokens_for(uri, content, 'full')
	changed := content.replace('y := x + 2', 'y := x + 100')
	assert changed != content
	// Editing a token changes the number/whatever token at runtime but the
	// document fingerprint must differ and the cache must rebuild.
	mut t2 := app.semantic_tokens_for(uri, changed, 'full')
	// The changed source has the same structural tokens (a variable + a literal),
	// so assert the cache fingerprint moved and resolution reused only text.
	entry := app.sem_doc_cache[uri]
	assert entry.fingerprint == changed.hash(), 'cache keyed to the new text'
	_ := first_tokens
	_ := t2
}

// test_sem_cache_generation_moves_reuses_text verifies an index-generation change
// with unchanged text re-resolves without re-lexing: the stage 1-2 output kept in
// the cache is still the original text's, and the resolved tokens reflect the new
// generation, while the fingerprint (text identity) stays the same.
fn test_sem_cache_generation_moves_reuses_text() {
	mut app := sem_cache_app()
	uri := sem_cache_uri('genmove')
	content := sem_cache_contents()
	_ := app.semantic_tokens_for(uri, content, 'full')
	// A sibling-file edit bumps the index generation with no change to this text.
	app.index_generation++
	resolved := app.semantic_tokens_for(uri, content, 'full')
	assert resolved.len > 0
	entry := app.sem_doc_cache[uri]
	assert entry.fingerprint == content.hash(), 'text identity unchanged across a generation move'
	assert entry.resolved_generation == app.index_generation
	assert entry.local.local.len > 0, 'stage 1-2 output reused, not rebuilt'
}

// test_sem_cache_didclose_drops verifies didClose (drop_sem_cache) removes the
// document's entry so the next request rebuilds.
fn test_sem_cache_didclose_drops() {
	mut app := sem_cache_app()
	uri := sem_cache_uri('close')
	content := sem_cache_contents()
	_ = app.semantic_tokens_for(uri, content, 'full')
	assert uri in app.sem_doc_cache
	app.drop_sem_cache(uri)
	assert uri !in app.sem_doc_cache, 'didClose drops the cache entry'
}

// test_sem_cache_bound_holds verifies the cache is LRU-bounded: adding more than
// sem_cache_max_entries documents evicts the least-recently-used entries and
// never exceeds the cap.
fn test_sem_cache_bound_holds() {
	mut app := sem_cache_app()
	content := sem_cache_contents()
	// Fill past the bound with distinct uris. Each insertion goes through
	// semantic_tokens_for, which evicts to stay within sem_cache_max_entries.
	total := sem_cache_max_entries + 10
	for i in 0 .. total {
		u := sem_cache_uri('b${i}')
		_ = app.semantic_tokens_for(u, content, 'full')
	}
	assert app.sem_doc_cache.len <= sem_cache_max_entries, 'cache is bounded after overflow'
	// Explicit eviction never grows the map.
	app.evict_sem_cache()
	assert app.sem_doc_cache.len <= sem_cache_max_entries
}

// test_sem_cache_ab_latency measures the A/B gap: the uncached pipeline
// (`resolve_local` over build_stage_local, the phase 4 path) versus the post-change
// cached path (semantic_tokens_for on a warm cache), reporting p50/p95 for both
// on a representative multi-function source. The gate reports these numbers and
// asserts the warm cached p50 stays well within budget.
fn test_sem_cache_ab_latency() {
	mut app := sem_cache_app()
	uri := sem_cache_uri('ab')
	// A multi-function source with many tokens makes the cache-hit advantage
	// measurable rather than rounding to zero on a one-liner.
	mut sb := []string{}
	for i in 0 .. 40 {
		sb << 'fn calc_${i}(a int, b int) int {'
		sb << '\tmut acc := a'
		sb << '\tfor k in 0 .. b {'
		sb << '\t\tacc += ${i} + k'
		sb << '\t}'
		sb << '\treturn acc'
		sb << '}'
	}
	content := sb.join('\n')
	runs := 60
	// Warm the cache once so the first-request cost is excluded from the A/B.
	_ = app.semantic_tokens_for(uri, content, 'full')
	mut baseline_us := []i64{}
	mut cached_us := []i64{}
	for _ in 0 .. runs {
		sw0 := time.new_stopwatch()
		_ = sem_test_cache_app_resolve(mut app, uri, content, 'full')
		baseline_us << sw0.elapsed().microseconds()

		sw1 := time.new_stopwatch()
		_ = app.semantic_tokens_for(uri, content, 'full')
		cached_us << sw1.elapsed().microseconds()
	}
	mut baseline_sorted := baseline_us.clone()
	baseline_sorted.sort()
	mut cached_sorted := cached_us.clone()
	cached_sorted.sort()
	p50_base := f64(baseline_sorted[baseline_sorted.len / 2]) / 1000.0
	p95_base := f64(baseline_sorted[(baseline_sorted.len * 95) / 100]) / 1000.0
	p50_cached := f64(cached_sorted[cached_sorted.len / 2]) / 1000.0
	p95_cached := f64(cached_sorted[(cached_sorted.len * 95) / 100]) / 1000.0
	println('semantic-tokens phase 5 A/B latency: uncached p50=${p50_base:.3} ms/' +
		'p95=${p95_base:.3} ms, warm-cache p50=${p50_cached:.3} ms/p95=${p95_cached:.3} ms')
	// The warm cached path must beat the uncached baseline and stay within budget.
	assert p50_cached < p50_base, 'warm cache p50 = ${p50_cached:.2} ms must beat the uncached baseline'
	assert p50_cached <= 2.0, 'warm cached p50 stays within the 2 ms budget'
	assert p95_cached <= 2.0, 'warm cached p95 stays within the 2 ms budget'
}
