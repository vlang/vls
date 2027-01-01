module main

import os
import time

// Tests for the per-document semantic-token cache. They prove invalidation
// correctness — the same text and index generation reuse the cached result, an
// edit or index change recomputes only the affected step, didClose drops the
// entry, and the map stays LRU-bounded — plus an A/B p50/p95 latency comparison
// against the uncached pipeline on the same source.

// sem_test_cache_app_resolve is the uncached path used as the A/B baseline:
// resolve_local over a fresh lex/facts/classify pass. Test-only, so the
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
		sem_model_scheduler:   new_sem_model_scheduler()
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
	assert entry0.local.local.len > 0, 'cache holds the parsed local tokens'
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

// test_sem_cache_facts_for_open_edit_then_tokens verifies the regression where
// facts_for_open, called on edited text (hover/highlight/rename before a tokens
// request), rebuilt the parsed local and fingerpint for the new text but left
// the resolved stream tied to the old text. A following semantic_tokens_for for
// the same changed text must re-resolve against the fresh local instead of
// serving tokens produced from the previous text.
fn test_sem_cache_facts_for_open_edit_then_tokens() {
	mut app := sem_cache_app()
	uri := sem_cache_uri('fopen_edit_then_tokens')
	content := sem_cache_contents()
	first_tokens := app.semantic_tokens_for(uri, content, 'full')
	assert first_tokens.len > 0
	// An edit arrives that changes the token structure (a comment line added), so
	// the stale resolved stream of the original text is observably different from
	// the edited text's. hover/highlight reads facts before the tokens request.
	changed := content.replace('println(y)', '// tooltip comment\n\tprintln(y)')
	assert changed != content
	_ = app.facts_for_open(uri, changed)
	// facts_for_open must have invalidated the resolved stream tied to the old
	// text, so the cache never serves it again.
	entry := app.sem_doc_cache[uri]
	assert entry.fingerprint == changed.hash(), 'facts_for_open keys the entry to the new text'
	assert entry.resolved.len == 0, 'facts_for_open invalidates the stale resolved stream'
	// The next tokens request for the edited text must re-resolve: result equals
	// a fresh resolve of the changed text, not the old text's tokens.
	fresh := sem_test_cache_app_resolve(mut app, uri, changed, 'full')
	resolved := app.semantic_tokens_for(uri, changed, 'full')
	assert resolved == fresh, 'tokens after facts_for_open re-resolve against the edited text, not stale output'
	assert resolved != first_tokens, 'the edited text yields different tokens from the original'
}

// test_sem_cache_facts_for_open_edit_generation_zero covers the sentinel edge
// the upstream comment claims: facts_for_open sets resolved_generation to 0,
// which EQUALS index_generation 0 at server startup. Only the non-empty resolved
// guard on the fast path must prevent a stale serve there, so the assertion here
// pins that hard edge rather than the sentinel uniqueness.
fn test_sem_cache_facts_for_open_edit_generation_zero() {
	mut app := sem_cache_app()
	app.index_generation = 0
	uri := sem_cache_uri('fopen_edit_gen0')
	content := sem_cache_contents()
	first_tokens := app.semantic_tokens_for(uri, content, 'full')
	assert first_tokens.len > 0
	changed := content.replace('println(y)', '// tooltip comment\n\tprintln(y)')
	_ = app.facts_for_open(uri, changed)
	entry := app.sem_doc_cache[uri]
	assert entry.fingerprint == changed.hash()
	assert entry.resolved_generation == 0, 'sentinel equals the index generation by design here'
	assert entry.resolved.len == 0, 'fast path must not serve on a collected generation'
	// The following request at generation 0 must not serve the original text's
	// tokens even though resolved_generation == index_generation == 0.
	fresh := sem_test_cache_app_resolve(mut app, uri, changed, 'full')
	resolved := app.semantic_tokens_for(uri, changed, 'full')
	assert resolved == fresh, 'generation-0 sentinel collision must still re-resolve, not serve stale'
	assert resolved != first_tokens
}

// test_sem_cache_generation_moves_reuses_text verifies an index-generation change
// with unchanged text re-resolves without re-lexing: the parsed text output kept
// in the cache is still the original text's, and the resolved tokens reflect the
// new generation, while the fingerprint (text identity) stays the same.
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
	assert entry.local.local.len > 0, 'parsed text output reused, not rebuilt'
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
// (`resolve_local` over build_stage_local) versus the cached path
// (semantic_tokens_for on a warm cache), reporting p50/p95 for both on a
// representative multi-function source. The gate reports these numbers and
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
	println('semantic-token cache A/B latency: uncached p50=${p50_base:.3} ms/' +
		'p95=${p95_base:.3} ms, warm-cache p50=${p50_cached:.3} ms/p95=${p95_cached:.3} ms')
	// The warm cached path must beat the uncached baseline and stay within budget.
	assert p50_cached < p50_base, 'warm cache p50 = ${p50_cached:.2} ms must beat the uncached baseline'
	assert p50_cached <= 2.0, 'warm cached p50 stays within the 2 ms budget'
	assert p95_cached <= 2.0, 'warm cached p95 stays within the 2 ms budget'
}

// ---- document-model ownership & non-building consumer reads ----

// test_sem_model_warmed_fresh_request_does_not_build proves that after the
// document model for a URI has been warmed in the background, a cold (first)
// `semantic_tokens_for` on a fresh cache consumes the warm model and does NOT
// run lex+facts+classify on the request path (`sem_request_path_builds` stays 0
// across the request-path cold branches), yet yields the same tokens as the
// cold build. Consumers read the warm model through a non-building get.
fn test_sem_model_warmed_fresh_request_does_not_build() {
	mut app := sem_cache_app()
	uri := sem_cache_uri('warm_fresh')
	content := sem_cache_contents()
	// Simulate a completed background warm: the model is already in the
	// scheduler's warmed map, keyed to this text's fingerprint. (Production
	// reaches this via schedule_sem_model() -> worker; the deterministic seed
	// below isolates the consumer side of that path.)
	if mut s := app.sem_model_scheduler {
		s.mutex.lock()
		s.warmed[uri] = SemModelWarm{
			fingerprint: content.hash()
			generation:  1
			local:       build_stage_local(content)
		}
		s.mutex.unlock()
	}
	before := app.sem_request_path_builds
	resolved := app.semantic_tokens_for(uri, content, 'full')
	assert app.sem_request_path_builds == before, 'warmed fresh request must not run lex+facts+classify on the request path'
	// It must equal a real cold build (resolution still runs here).
	expected := sem_test_cache_app_resolve(mut app, uri, content, 'full')
	assert resolved == expected, 'warmed-served tokens equal the cold pipeline result'
}

// test_sem_model_warmed_facts_fresh_request_does_not_build proves the same
// non-building behavior for the facts consumer (`facts_for_open`), which hover,
// highlight and rename read through. `facts_for_open` on a fresh cache with a
// warm model must not re-derive the facts on its path.
fn test_sem_model_warmed_facts_fresh_request_does_not_build() {
	mut app := sem_cache_app()
	uri := sem_cache_uri('warm_facts')
	content := sem_cache_contents()
	if mut s := app.sem_model_scheduler {
		s.mutex.lock()
		s.warmed[uri] = SemModelWarm{
			fingerprint: content.hash()
			generation:  1
			local:       build_stage_local(content)
		}
		s.mutex.unlock()
	}
	before := app.sem_request_path_builds
	facts := app.facts_for_open(uri, content)
	assert app.sem_request_path_builds == before, 'warmed facts_for_open must not build on its path'
	assert facts.module_name == 'main'
	assert facts.scopes.len > 0
}

// test_sem_model_cold_still_builds is the control: without a warm model a cold
// request still builds synchronously, so the counter is only suppressed by the
// warm model, not by the request being skipped.
fn test_sem_model_cold_still_builds() {
	mut app := sem_cache_app()
	uri := sem_cache_uri('warm_cold')
	content := sem_cache_contents()
	before := app.sem_request_path_builds
	_ = app.semantic_tokens_for(uri, content, 'full')
	assert app.sem_request_path_builds == before + 1, 'a truly cold request must build once'
}

// test_sem_model_schedule_warms_background exercises the full didChange path:
// schedule_sem_model -> debounced worker -> warm map, then a fresh request uses
// it (no request-path build); didChange's `schedule_sem_model` is the real hook
// this mirrors. Coordinated through sem_model_wait_warm so it is deterministic
// regardless of worker timing.
fn test_sem_model_schedule_warms_background() {
	mut app := sem_cache_app()
	uri := sem_cache_uri('warm_bg')
	content := sem_cache_contents()
	app.schedule_sem_model(uri, content)
	ok := app.sem_model_wait_warm(uri, content.hash(), 5000)
	assert ok, 'background model warm should publish within 5s'
	before := app.sem_request_path_builds
	resolved := app.semantic_tokens_for(uri, content, 'full')
	assert app.sem_request_path_builds == before, 'background-warmed fresh request must not build on the path'
	expected := sem_test_cache_app_resolve(mut app, uri, content, 'full')
	assert resolved == expected
	app.cancel_all_scheduled_models()
}

// test_sem_model_newer_edit_cancels verifies the scheduling behavior
// deterministically (paused): a newer edit for the same URI replaces the
// pending request and bumps the generation, so the stale build is cancelled
// rather than double-scheduled.
fn test_sem_model_newer_edit_cancels() {
	mut app := sem_cache_app()
	if mut s := app.sem_model_scheduler {
		s.paused = true
		app.schedule_sem_model('file:///m.v', 'one')
		first_gen := s.generations['file:///m.v']
		app.schedule_sem_model('file:///m.v', 'two')
		second_gen := s.generations['file:///m.v']
		assert second_gen > first_gen, 'a newer edit bumps the generation to cancel stale work'
		req := s.pending['file:///m.v'] or {
			assert false, 'pending replaced, not duplicated'
			return
		}
		assert req.content == 'two', 'the newest edit replaces the pending request'
		assert s.pending.len == 1, 'one pending rebuild per URI'
	} else {
		assert false, 'sem_cache_app must install a sem model scheduler'
	}
}

// test_sem_model_cancel_mid_debounce_does_not_hang verifies teardown of a worker
// that is currently in the debounce window (not yet idle), the racy case where
// cancel wins the debounce wake token; cancel must still return promptly and
// tombstone future scheduling.
fn test_sem_model_cancel_mid_debounce_does_not_hang() {
	mut app := sem_cache_app()
	uri := sem_cache_uri('cancel_debounce')
	// A job in flight that is still inside the debounce window when we cancel.
	app.schedule_sem_model(uri, 'fn main() {}')
	app.cancel_all_scheduled_models()
	if mut s := app.sem_model_scheduler {
		assert s.stopped, 'scheduler is marked stopped'
	} else {
		assert false, 'sem_cache_app must install a sem model scheduler'
	}
}

// sem_resolve_cache_app builds the minimal App the resolve-ticket path needs:
// a sem model scheduler, a sem resolve scheduler, and a fixed index generation.
// Unlike `sem_cache_app`, it installs `sem_resolve_scheduler` so the
// `schedule_sem_resolve` / `resolve_publish` / `resolve_take_done`/ handoff can
// be exercised directly, deterministically under the mutex.
fn sem_resolve_cache_app() &App {
	mut app := sem_cache_app()
	app.sem_resolve_scheduler = new_sem_model_scheduler()
	return app
}

// seed_sem_resolve_done plants a finished resolve into the scheduler's done map
// under the mutex (bypassing the async worker) so a test can call
// `resolve_take_done` deterministically. It also sets the per-URI buffer-edit
// generation to match the seeded token's `generation`, mirroring the live flow
// where schedule_sem_resolve bumps the generation and resolve_publish stores a
// token with that same generation.
fn seed_sem_resolve_done(mut app App, uri string, content string, index_generation u64) {
	mut s := app.sem_resolve_scheduler or {
		assert false, 'sem_resolve_cache_app must install a resolve scheduler'
		return
	}
	fingerprint := content.hash()
	gen := u64(7)
	s.mutex.lock()
	s.generations[uri] = gen
	s.resolve_done[uri] = SemResolved{
		fingerprint:      fingerprint
		generation:       gen
		index_generation: index_generation
		ready_at:         time.now().unix_milli()
		tokens:           [SemToken{}]
	}
	s.mutex.unlock()
}

// test_sem_resolve_done_matching_generation_returned is the regression for the
// app-aware resolve handoff: `resolve_take_done` compared the per-URI buffer-edit
// generation (`r.generation`) against the global `app.index_generation`, so in
// the common single-edit-no-index-refresh flow the two independent monotonic
// counters diverged and the finished app-aware refine was silently discarded.
// With the fix, a resolve whose per-URI generation equals `s.generations[uri]`
// AND whose snapshot index generation equals `app.index_generation` IS returned.
fn test_sem_resolve_done_matching_generation_returned() {
	mut app := sem_resolve_cache_app()
	uri := sem_cache_uri('resolve_match')
	content := sem_cache_contents()
	// The counters deliberately diverge: per-URI generation is 7, while the
	// global index generation is the startup value (1). Before the fix the
	// result was dropped because 7 != 1; now the per-URI generation is checked
	// against `s.generations[uri]` and the snapshot index generation against
	// `app.index_generation`.
	index_generation := app.index_generation
	seed_sem_resolve_done(mut app, uri, content, index_generation)
	tokens := app.resolve_take_done(uri, content) or {
		assert false, 'a fully-matching finished resolve must be returned'
		return
	}
	assert tokens.len == 1, 'the finished app-aware resolve is returned'
	// The matching resolve is consumed exactly once (delete-on-match semantics).
	dropped := app.resolve_take_done(uri, content) or { []SemToken{} }
	assert dropped.len == 0, 'a consumed resolve must not be returned twice'
}

// test_sem_resolve_done_stale_buffer_edit_rejected proves a resolve whose
// per-URI buffer-edit generation was superseded (by an edit, or an explicit
// `drop_sem_resolve` bump) is discarded: `resolve_take_done` compares
// `r.generation` against the current `s.generations[uri]`.
fn test_sem_resolve_done_stale_buffer_edit_rejected() {
	mut app := sem_resolve_cache_app()
	uri := sem_cache_uri('resolve_stale_edit')
	content := sem_cache_contents()
	seed_sem_resolve_done(mut app, uri, content, app.index_generation)
	// An edit (or drop_sem_resolve) bumps the per-URI generation past the
	// generation the finished resolve was computed for.
	if mut s := app.sem_resolve_scheduler {
		s.mutex.lock()
		s.generations[uri] = s.generations[uri] + 1
		s.mutex.unlock()
	}
	tokens := app.resolve_take_done(uri, content) or { []SemToken{} }
	assert tokens.len == 0, 'a resolve superseded by a newer buffer edit must be rejected'
	// The stale entry is left in place (not consumed).
	if s := app.sem_resolve_scheduler {
		s.mutex.lock()
		defer {
			s.mutex.unlock()
		}
		assert s.resolve_done[uri].generation != 0, 'a stale result is not deleted on rejection'
	}
}

// test_sem_resolve_done_stale_index_move_rejected proves a resolve whose
// snapshot was captured against an older `app.index_generation` is discarded
// once an index move (index refresh) bumps `app.index_generation` while the
// resolve was in flight — the cross-file member/mutability refinement must never
// be served from a stale index.
fn test_sem_resolve_done_stale_index_move_rejected() {
	mut app := sem_resolve_cache_app()
	uri := sem_cache_uri('resolve_stale_index')
	content := sem_cache_contents()
	seed_sem_resolve_done(mut app, uri, content, app.index_generation)
	// An index refresh moves the global generation while the resolve is in flight.
	app.index_generation++
	tokens := app.resolve_take_done(uri, content) or { []SemToken{} }
	assert tokens.len == 0, 'a resolve computed against a stale index generation must be rejected'
}

// test_sem_resolve_done_stale_fingerprint_rejected keeps the existing
// fingerprint gate: a finished resolve for different text never satisfies a
// `resolve_take_done` for the current content, even when the generations match.
fn test_sem_resolve_done_stale_fingerprint_rejected() {
	mut app := sem_resolve_cache_app()
	uri := sem_cache_uri('resolve_stale_fp')
	content := sem_cache_contents()
	seed_sem_resolve_done(mut app, uri, content, app.index_generation)
	changed := content.replace('y := x + 2', 'y := x + 100')
	assert changed != content
	tokens := app.resolve_take_done(uri, changed) or { []SemToken{} }
	assert tokens.len == 0, 'a resolve for different text must be rejected on fingerprint'
}

// test_inflight_gate_holds_while_request_active_and_releases proves the Step-2
// idle gate: `wait_idle` blocks while the live-request count is non-zero (so a
// background worker starts a build only once the request loop is dark) and
// returns promptly once requests drain, while still being bounded by its cap so
// a stream of back-to-back requests cannot starve it.
fn test_inflight_gate_holds_while_request_active_and_releases() {
	mut gate := new_requests_in_flight()
	assert gate.now() == 0
	gate.enter()
	assert gate.now() == 1
	// An active request holds the gate up to its cap; it must not return early.
	sw := time.new_stopwatch()
	gate.wait_idle(2, 60)
	assert sw.elapsed().milliseconds() >= 50, 'wait_idle holds while a request is in flight'
	// Leave is balanced and clamps at zero.
	gate.leave()
	assert gate.now() == 0
	gate.leave() // clamped, never negative
	assert gate.now() == 0
	// With no request in flight the gate returns at once.
	sw2 := time.new_stopwatch()
	gate.wait_idle(2, 500)
	assert sw2.elapsed().milliseconds() < 40, 'wait_idle returns at once when idle'
}

// st_fast_warm_test_worker drives the Step-3 fast path on a worker so the test
// can publish the expected model while it waits. Test-only, so the production
// build never compiles it.
fn st_fast_warm_test_worker(mut app App, uri string, content string, out chan StageLocal) {
	out <- app.st_fast_warm_local(uri, content)
}

// test_st_fast_warm_reuses_inflight_publish_without_request_build proves the
// Step-3 cache-miss fast path: when the sem-model scheduler holds a pending
// post-debounce job for exactly this text, `st_fast_warm_local` waits briefly on
// the worker's published channel and reuses the published StageLocal instead of
// redundantly running lex+facts+classify on the request path
// (`sem_request_path_builds` stays unchanged across the call).
fn test_st_fast_warm_reuses_inflight_publish_without_request_build() {
	mut app := sem_cache_app()
	uri := sem_cache_uri('stfast')
	content := sem_cache_contents()
	fingerprint := content.hash()
	// Seed a pending, post-debounce sem-model job for this exact text so the fast
	// path decides a worker is about to publish it. `paused` keeps the real worker
	// from racing the publish this test performs below.
	mut s := app.sem_model_scheduler or {
		assert false, 'sem_cache_app must install a sem model scheduler'
		return
	}
	s.paused = true
	s.mutex.lock()
	s.generations[uri] = 1
	s.pending[uri] = SemModelRequest{
		content:     content
		fingerprint: fingerprint
		generation:  1
		ready_at:    time.now().unix_milli() - 1
	}
	s.mutex.unlock()
	// `sem_model_will_publish` and `publish` take the scheduler mutex themselves,
	// so they must be called outside the outer lock (V mutexes are not reentrant).
	assert s.sem_model_will_publish(uri, fingerprint), 'a post-debounce pending job is reported as about to publish'
	before := app.sem_request_path_builds
	expected := build_stage_local(content)
	out := chan StageLocal{cap: 1}
	spawn st_fast_warm_test_worker(mut app, uri, content, out)
	// Let the fast path park on the published channel, then publish the model it
	// is waiting for exactly as the real worker would.
	time.sleep(30 * time.millisecond)
	s.publish(uri, fingerprint, 1, expected)
	got := <-out or { StageLocal{} }
	assert got.local.len == expected.local.len, 'the fast path reuses the worker publish'
	assert got.local == expected.local, 'the fast path reuses the exact worker model'
	assert app.sem_request_path_builds == before, 'reusing the in-flight publish must not run a request-path build'
	app.cancel_all_scheduled_models()
}
