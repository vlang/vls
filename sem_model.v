// Copyright (c) 2026 Alexander Medvednikov. All rights reserved.
// Use of this source code is governed by a GPL license that can be found in the LICENSE file.
module main

import os
import sync
import time

// The document model (the file-local layer: lex+facts+classify, see
// sem_resolve.v / sem_file_facts.v) is OWNED per-uri by sem_doc_cache, but it is
// no longer re-derived on every request. `didChange` schedules a debounced,
// background model warm via SemModelScheduler (mirroring the diagnostics
// scheduler's ticket/generation/debounce pattern); the request-path consumers
// (`semantic_tokens_for` / `facts_for_open`) read the warm model through a
// non-building get and never force a synchronous lex+facts+classify when a warm
// model for the same fingerprint is available.
//
// Threading: `build_stage_local` is pure text -> StageLocal, so it is computed
// on the worker goroutine. The result is published into a mutex-guarded map on
// THIS struct. The request loop only ever reads that map under the mutex and
// then writes into its own main-thread `sem_doc_cache`; it never shares a map
// across threads (V maps are not thread-safe), which is why the warm model is
// staged here rather than directly in the App map.

// sem_model_debounce_ms is how long the worker waits after the newest change
// before rebuilding, coalescing a burst of keystrokes into one model patch.
const sem_model_debounce_ms = 75

// SemModelWarm is one background-computed file-local model (StageLocal) held
// against its source fingerprint and the generation it was built for. The main
// thread copies it into sem_doc_cache only when the requested text still
// matches.
struct SemModelWarm {
	fingerprint int
	generation  u64
	local       StageLocal
}

// SemModelRequest is the newest pending rebuild for one URI.
struct SemModelRequest {
	content     string
	fingerprint int
	generation  u64
	ready_at    i64
}

// SemResolved is one background-computed app-aware resolve of a document's
// file-local model, held against its source fingerprint, the per-URI buffer-edit
// generation it was scheduled for, and the app's index generation its snapshot
// was captured against. The main thread copies it into sem_doc_cache only when
// all three still match, exactly like SemModelWarm — so the resolve worker never
// writes to the request loop's own maps.
struct SemResolved {
	fingerprint      int
	generation       u64 // per-URI buffer-edit generation at schedule time
	index_generation u64 // app.index_generation the snapshot was captured against
	ready_at         i64
	tokens           []SemToken
}

// SemResolveRequest is the newest pending app-aware resolve for one URI. It
// carries the document's file-local model (lex+facts+classify) so the worker
// does not rebuild it, and the App snapshot it should resolve against. The
// snapshot is created on the scheduling (request) thread, which is the only
// thread allowed to read the shared App maps; the worker only ever mutates the
// private snapshot.
struct SemResolveRequest {
	content     string
	local       StageLocal
	fingerprint int
	generation  u64
	ready_at    i64
	snapshot    &App
}

@[heap]
struct SemModelScheduler {
mut:
	mutex           sync.Mutex
	generations     map[string]u64
	pending         map[string]SemModelRequest
	warmed          map[string]SemModelWarm
	resolve_pending map[string]SemResolveRequest
	resolve_done    map[string]SemResolved
	wake            chan bool = chan bool{cap: 1}
	worker_running  bool
	worker_started  bool
	worker_done     chan bool
	paused          bool // tests keep jobs pending to inspect the queue
	stopped         bool
	inflight        &RequestsInFlight // live-request gate shared with the App (Step 2)
	// published is signalled (non-blocking, cap 1) whenever `publish` stores a
	// fresh warm model. The Step-3 semantic-token cache-miss fast path watches it
	// to reuse an in-flight worker's build instead of redundantly rebuilding on
	// the request path.
	published chan string = chan string{cap: 1}
}

fn new_sem_model_scheduler() &SemModelScheduler {
	return &SemModelScheduler{
		generations:     map[string]u64{}
		pending:         map[string]SemModelRequest{}
		warmed:          map[string]SemModelWarm{}
		resolve_pending: map[string]SemResolveRequest{}
		resolve_done:    map[string]SemResolved{}
		inflight:        unsafe { nil } // wired by main to the App's shared gate
	}
}

// sem_model_schedulers_enabled returns a fresh scheduler when the background
// sem-model/resolve warmers are wanted, or none under the validation toggle
// VLS_NO_SEM_MODEL_WARM=1. The toggle is the Step-0 benchmark baseline: it
// disables both background workers and the synchronous cold-build path they
// feed, so the resulting rows isolate the sem-tok refactor's own cost from the
// scheduler interference the idle-gate (Step 2) and ST fast path (Step 3)
// later remove. The scheduler call sites are already no-ops when the schedulers
// are absent, so only the dispatch-loop cold build (`semantic_tokens_for`) still
// runs under the toggle.
fn sem_model_schedulers_enabled() ?&SemModelScheduler {
	if os.getenv('VLS_NO_SEM_MODEL_WARM') == '1' {
		return none
	}
	return new_sem_model_scheduler()
}

// RequestsInFlight is a tiny mutex-guarded count of how many LSP requests the
// main dispatch loop is currently executing. The background sem-model and
// resolve workers consult it so a build they are about to start yields to an
// active request instead of stealing its CPU and inflating that row's latency.
// The main thread alone writes it (enter/leave); the eager workers only read it.
@[heap]
struct RequestsInFlight {
mut:
	mutex sync.Mutex
	count int
}

fn new_requests_in_flight() &RequestsInFlight {
	return &RequestsInFlight{}
}

// request_in_flight_enter marks one live LSP request on the shared gate. It is
// a no-op when the gate is not wired (tests/TCP mode, where the field stays the
// none option).
fn (mut app App) request_in_flight_enter() {
	if r := app.requests_in_flight {
		r.enter()
	}
}

// request_in_flight_leave drops the live-request mark. See RequestsInFlight.leave
// for the clamp-at-zero behaviour; this is the mirror the dispatch loop calls for
// every continue to keep the gate balanced, and that a line-info worker calls
// when it ran the handler off-loop (Step 2).
fn (mut app App) request_in_flight_leave() {
	if r := app.requests_in_flight {
		r.leave()
	}
}

fn (mut r RequestsInFlight) enter() {
	r.mutex.lock()
	r.count++
	r.mutex.unlock()
}

// leave drops the counter once; it clamps at zero so a cold test path that
// drops the mark without a matching enter can never go negative or wedge the
// workers (Step 3 drops the mark mid-dispatch in production and re-marks on the
// fallback).
fn (mut r RequestsInFlight) leave() {
	r.mutex.lock()
	if r.count > 0 {
		r.count--
	}
	r.mutex.unlock()
}

fn (r &RequestsInFlight) now() int {
	r.mutex.lock()
	n := r.count
	r.mutex.unlock()
	return n
}

// wait_idle blocks while requests are in flight, re-checking every `poll_ms`
// and bailing after `cap_ms` so a worker can never be starved by a stream of
// back-to-back requests. A build starts only once the loop is in a dark period
// (no request executing); any active request's row is therefore never inflated
// by the worker stealing its cores.
fn (r &RequestsInFlight) wait_idle(poll_ms int, cap_ms int) {
	sw := time.new_stopwatch()
	for r.count > 0 {
		if sw.elapsed().milliseconds() > cap_ms {
			return
		}
		time.sleep(poll_ms * time.millisecond)
	}
}

// inflight_now returns the shared in-flight count the worker should yield to,
// or 0 when the scheduler has no gate installed (tests).
fn (s &SemModelScheduler) inflight_now() int {
	if s.inflight == unsafe { nil } {
		return 0
	}
	return s.inflight.now()
}

// wait_for_request_gap is the idle gate both workers call after a debounce wake
// and before starting a job: it blocks while the main loop is executing a
// request, so a background build never competes with the request whose latency
// the benchmark is measuring. Bounded by wait_idle's cap so the worker still
// makes progress under a continuous request stream.
fn (s &SemModelScheduler) wait_for_request_gap() {
	if s.inflight_now() > 0 && s.inflight != unsafe { nil } {
		s.inflight.wait_idle(5, 500)
	}
}

// schedule_sem_model marks `content` of `uri` dirty and requests a background
// model warm. A newer edit for the same URI bumps its generation (cancelling the
// stale build) and replaces the pending request; a single worker coalesces the
// burst through the debounce. This is the `didChange` hook's entry point. It is
// a no-op when the scheduler is absent, so apps/tests that never install one
// keep today's behaviour.
fn (mut app App) schedule_sem_model(uri string, content string) {
	if mut s := app.sem_model_scheduler {
		fingerprint := content.hash()
		mut should_start := false
		s.mutex.lock()
		if !s.stopped {
			s.generations[uri] = s.generations[uri] + 1
			s.pending[uri] = SemModelRequest{
				content:     content
				fingerprint: fingerprint
				generation:  s.generations[uri]
				ready_at:    time.now().unix_milli() + sem_model_debounce_ms
			}
			// `paused` (tests) keeps a job pending so the queue can be inspected
			// without starting the worker; otherwise start/coalesce the worker.
			if !s.paused {
				should_start = !s.worker_running
				if should_start {
					s.worker_started = true
					s.worker_done = chan bool{}
				}
				s.worker_running = true
				s.wake.try_push(true)
			}
		}
		s.mutex.unlock()
		if should_start {
			spawn run_sem_model_worker(mut s)
		}
	}
}

// sem_model_take consumes a warm model for `uri` whose fingerprint still
// matches `content`. It is the request-path get that never builds: on a hit it
// returns the warm file-local model and removes it so a later plain edit does
// not re-serve it. On a miss it returns none and the caller falls back to
// building. (When the caller is about to build anyway, consuming the warm model
// is exactly free; when the caller is a cold `semantic_tokens_for`/
// `facts_for_open`, it avoids the synchronous lex+facts+classify.)
fn (mut app App) sem_model_take(uri string, content string) ?StageLocal {
	if mut s := app.sem_model_scheduler {
		fingerprint := content.hash()
		s.mutex.lock()
		w := s.warmed[uri] or {
			s.mutex.unlock()
			return none
		}
		if w.fingerprint != fingerprint {
			s.mutex.unlock()
			return none
		}
		s.warmed.delete(uri)
		local := w.local
		s.mutex.unlock()
		return local
	}
	return none
}

// drop_sem_model removes any warm/pending model for a closed URI. Called from
// `drop_sem_cache` on didClose.
fn (mut app App) drop_sem_model(uri string) {
	if mut s := app.sem_model_scheduler {
		s.mutex.lock()
		s.generations[uri] = s.generations[uri] + 1
		s.pending.delete(uri)
		s.warmed.delete(uri)
		s.generations.delete(uri)
		s.mutex.unlock()
	}
}

// run_sem_model_worker is the background model warmer. It reuses the diagnostics
// worker's scheduling rhythm: take the newest pending rebuild, wait out the
// debounce (re-picking if a newer edit arrives), then build and publish. When
// idle it blocks on the wake channel rather than exiting, so one worker serves
// the scheduler for life. Only a `stopped` scheduler makes it return (teardown).
fn run_sem_model_worker(mut s SemModelScheduler) {
	s.mutex.lock()
	done := s.worker_done
	wake := s.wake
	s.mutex.unlock()
	defer {
		done.close()
	}
	for {
		uri, req_, has := s.take_newest()
		if !has {
			// Idle: wait for a wake (a new job or a stop), or a poll tick that
			// re-checks `stopped`. The poll is load-bearing: cancel wins the debounce
			// wake token first, so a cancelled worker that then reaches this idle
			// block must still notice the stop without a second wake to nudge it.
			select {
				_ := <-wake {
				}
				sem_model_debounce_ms * time.millisecond {
				}
			}
			if s.is_stopped() {
				return
			}
			continue
		}
		// Debounce: a newer change during this window wakes us; re-pick then.
		select {
			_ := <-wake {
			}
			sem_model_debounce_ms * time.millisecond {
			}
		}
		if !s.is_current(uri, req_.generation) {
			continue
		}
		// Idle gate: do not start the build over an active request. The main
		// loop's live-request count is read here so a keystroke-driven build
		// defers to the request it was triggered by instead of inflating that
		// row (the debounce above delays but never idles the worker).
		s.wait_for_request_gap()
		local := build_stage_local(req_.content)
		s.publish(uri, req_.fingerprint, req_.generation, local)
	}
}

// is_stopped reports whether the scheduler has been torn down.
fn (s &SemModelScheduler) is_stopped() bool {
	s.mutex.lock()
	defer {
		s.mutex.unlock()
	}
	return s.stopped
}

// take_newest removes and returns the newest pending rebuild (one per URI, so
// any entry is that URI's newest). Returns (uri, request, false) when idle.
fn (mut s SemModelScheduler) take_newest() (string, SemModelRequest, bool) {
	s.mutex.lock()
	defer {
		s.mutex.unlock()
	}
	for u, req in s.pending {
		s.pending.delete(u)
		return u, req, true
	}
	return '', SemModelRequest{}, false
}

// is_current reports whether the worker's captured generation is still the URI's
// newest, i.e. no newer edit arrived while it waited out the debounce.
fn (s &SemModelScheduler) is_current(uri string, generation u64) bool {
	s.mutex.lock()
	defer {
		s.mutex.unlock()
	}
	return s.generations[uri] == generation
}

// publish stores a computed model, but only if no newer edit superseded it.
fn (mut s SemModelScheduler) publish(uri string, fingerprint int, generation u64, local StageLocal) {
	s.mutex.lock()
	defer {
		s.mutex.unlock()
	}
	if s.generations[uri] == generation {
		s.warmed[uri] = SemModelWarm{
			fingerprint: fingerprint
			generation:  generation
			local:       local
		}
		// Nudge any Step-3 cache-miss fast path parked on `published`.
		s.published.try_push(uri)
	}
}

// sem_model_will_publish reports whether the scheduler currently holds a pending
// (post-debounce) sem-model job for `uri` whose fingerprint matches `content`, or
// a warmed model matching it that is not yet consumed. The Step-3 fast path uses
// it to decide whether a worker is about to (or already would) publish the exact
// file-local model the request path would otherwise rebuild synchronously.
fn (mut s SemModelScheduler) sem_model_will_publish(uri string, fingerprint int) bool {
	s.mutex.lock()
	defer {
		s.mutex.unlock()
	}
	if w := s.warmed[uri] {
		if w.fingerprint == fingerprint {
			return true
		}
	}
	if p := s.pending[uri] {
		if p.fingerprint == fingerprint && p.ready_at <= time.now().unix_milli() {
			return true
		}
	}
	return false
}

// cancel_all_scheduled_models stops the worker and drops every pending/warmed
// model (teardown). A test may call it before an app is discarded.
fn (mut app App) cancel_all_scheduled_models() {
	if mut s := app.sem_model_scheduler {
		s.mutex.lock()
		s.stopped = true
		s.generations.clear()
		s.pending.clear()
		s.warmed.clear()
		s.resolve_pending.clear()
		s.resolve_done.clear()
		started := s.worker_started
		done := s.worker_done
		s.mutex.unlock()
		s.wake.try_push(true)
		if started {
			_ := <-done or { false }
		}
	}
	app.cancel_all_scheduled_resolves()
}

// ---- budgeted app-aware resolve ticket ----

// schedule_sem_resolve marks `content` of `uri` dirty for the expensive,
// app-aware correction pass (`correct_app`). It is the app-aware half of the
// resolve split: `handle_semantic_tokens` serves the cheap file-local `correct`
// synchronously and calls this to push the app-aware refine onto a cancellable,
// debounced background ticket that reuses SemModelScheduler's worker scheduling
// rhythm. Like `schedule_sem_model`, it is a no-op when no scheduler is present,
// so apps/tests that never install one keep today's fully-synchronous resolve.
// The resolve worker runs on a private snapshot created here (the only thread
// that may read the shared App maps), seeded with the warm file-local model so
// the resolver's warm-model reads hit instead of falling back to the text
// scanner.
fn (mut app App) schedule_sem_resolve(uri string, content string, local StageLocal) {
	if mut s := app.sem_resolve_scheduler {
		fingerprint := content.hash()
		mut should_start := false
		s.mutex.lock()
		if s.stopped {
			s.mutex.unlock()
			return
		}
		// Coalesce a burst: a pending resolve for the same text is already planned,
		// so do not bump the generation or take a fresh (expensive) snapshot for it.
		if prev := s.resolve_pending[uri] {
			if prev.fingerprint == fingerprint {
				s.mutex.unlock()
				return
			}
		}
		s.generations[uri] = s.generations[uri] + 1
		// Snapshot the request-loop state the resolver reads, and seed its
		// sem-doc cache so `bindings_visible_at`/`facts_cached` use the warm
		// model we already hold instead of the O(n) text-scanner fallback.
		mut cancel_flag := &CancelFlag{}
		mut snap := app.line_info_snapshot(cancel_flag)
		snap.index_generation = app.index_generation
		snap.expression_type_memo = map[string]ExpressionTypeMemo{}
		snap.sem_doc_cache[uri] = SemDocCache{
			fingerprint:         fingerprint
			local:               local
			last_request:        app.sem_cache_request_seq
			resolved_generation: 0
		}
		s.resolve_pending[uri] = SemResolveRequest{
			content:     content
			local:       local
			fingerprint: fingerprint
			generation:  s.generations[uri]
			ready_at:    time.now().unix_milli() + sem_model_debounce_ms
			snapshot:    snap
		}
		if !s.paused {
			should_start = !s.worker_running
			if should_start {
				s.worker_started = true
				s.worker_done = chan bool{}
			}
			s.worker_running = true
			s.wake.try_push(true)
		}
		s.mutex.unlock()
		if should_start {
			spawn run_sem_resolve_worker(mut s)
		}
	}
}

// sem_resolve_take_newest removes and returns the newest pending resolve ticket in
// `uri` (written through the pointer) as an optional request, or none when idle.
// The URI is returned through the pointer so the empty/idle case never has to
// construct a `SemResolveRequest` literal (whose `snapshot &App` reference field
// cannot be zero-initialized).
fn (mut s SemModelScheduler) sem_resolve_take_newest(uri &string) ?SemResolveRequest {
	s.mutex.lock()
	defer {
		s.mutex.unlock()
	}
	for u, req in s.resolve_pending {
		s.resolve_pending.delete(u)
		unsafe {
			*uri = u
		}
		return req
	}
	return none
}

// resolve_publish stores a computed resolve, but only if no newer edit or index
// move superseded the generation it was computed for.
fn (mut s SemModelScheduler) resolve_publish(uri string, request SemResolveRequest, tokens []SemToken) {
	s.mutex.lock()
	defer {
		s.mutex.unlock()
	}
	if s.generations[uri] == request.generation {
		s.resolve_done[uri] = SemResolved{
			fingerprint:      request.fingerprint
			generation:       request.generation
			index_generation: request.snapshot.index_generation
			ready_at:         time.now().unix_milli()
			tokens:           tokens
		}
	}
}

// resolve_take_done consumes a finished app-aware resolve whose fingerprint and
// generations (per-URI buffer-edit and snapshot index) still match, returning
// none when there is none or it is stale. It is the main-thread get from the
// worker, mirroring `sem_model_take`.
fn (mut app App) resolve_take_done(uri string, content string) ?[]SemToken {
	if mut s := app.sem_resolve_scheduler {
		fingerprint := content.hash()
		s.mutex.lock()
		r := s.resolve_done[uri] or {
			s.mutex.unlock()
			return none
		}
		// Fully-matching check: fingerprint unchanged, the per-URI buffer-edit
		// generation is current (no edit or drop_sem_resolve bump moved on), and
		// the index generation the worker's snapshot was captured against is still
		// current (no index move while the resolve was in flight). Only then is
		// the result consumed; otherwise it is dropped as stale.
		if r.fingerprint != fingerprint
			|| r.generation != s.generations[uri]
			|| r.index_generation != app.index_generation {
			s.mutex.unlock()
			return none
		}
		s.resolve_done.delete(uri)
		s.mutex.unlock()
		return r.tokens
	}
	return none
}

// drop_sem_resolve removes any pending/finished resolve for a closed URI (and
// bumps the generation to cancel in-flight work). Called from `drop_sem_cache`.
fn (mut app App) drop_sem_resolve(uri string) {
	if mut s := app.sem_resolve_scheduler {
		s.mutex.lock()
		s.generations[uri] = s.generations[uri] + 1
		s.resolve_pending.delete(uri)
		s.resolve_done.delete(uri)
		s.generations.delete(uri)
		s.mutex.unlock()
	}
}

// cancel_all_scheduled_resolves stops the resolve worker and drops every pending
// /finished resolve ticket (teardown). A test may call it before an app having a
// resolve scheduler is discarded.
fn (mut app App) cancel_all_scheduled_resolves() {
	if mut s := app.sem_resolve_scheduler {
		s.mutex.lock()
		s.stopped = true
		s.generations.clear()
		s.resolve_pending.clear()
		s.resolve_done.clear()
		started := s.worker_started
		done := s.worker_done
		s.mutex.unlock()
		s.wake.try_push(true)
		if started {
			_ := <-done or { false }
		}
	}
}

// run_sem_resolve_worker is the background app-aware resolve worker. It reuses
// SemModelScheduler's scheduling rhythm: take the newest ticket, wait out the
// debounce (re-picking if a newer edit arrives), resolve against the ticket's
// private snapshot, then publish the refined tokens. It blocks on the wake
// channel when idle and returns only on `stopped`.
fn run_sem_resolve_worker(mut s SemModelScheduler) {
	s.mutex.lock()
	done := s.worker_done
	wake := s.wake
	s.mutex.unlock()
	defer {
		done.close()
	}
	for {
		mut uri := ''
		req_ := s.sem_resolve_take_newest(&uri) or {
			select {
				_ := <-wake {
				}
				sem_model_debounce_ms * time.millisecond {
				}
			}
			if s.is_stopped() {
				return
			}
			continue
		}
		select {
			_ := <-wake {
			}
			sem_model_debounce_ms * time.millisecond {
			}
		}
		if !s.is_current(uri, req_.generation) {
			continue
		}
		// Idle gate: defer the app-aware resolve to a dark request period (see
		// run_sem_model_worker), so the expensive `correct_app` pass never runs
		// concurrently with the request it was scheduled for.
		s.wait_for_request_gap()
		mut snap := req_.snapshot
		tokens := resolve_local(mut snap, uri, req_.content, 'full', &req_.local)
		s.resolve_publish(uri, req_, tokens)
	}
}

// sem_model_wait_warm blocks (test helper) until a warm model for `uri` matching
// `fingerprint` is available, or `timeout_ms` elapses. It is how an async test
// coordinates with the background worker deterministically.
fn (app &App) sem_model_wait_warm(uri string, fingerprint int, timeout_ms int) bool {
	sw := time.new_stopwatch()
	for {
		if s := app.sem_model_scheduler {
			s.mutex.lock()
			w := s.warmed[uri]
			s.mutex.unlock()
			if w.fingerprint == fingerprint {
				return true
			}
		} else {
			return false
		}
		if sw.elapsed().milliseconds() > timeout_ms {
			return false
		}
		time.sleep(5 * time.millisecond)
	}
}
