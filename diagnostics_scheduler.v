// Copyright (c) 2026 Alexander Medvednikov. All rights reserved.
// Use of this source code is governed by a GPL license that can be found in the LICENSE file.
module main

import net
import os
import sync
import time

// A check starts as soon as a change arrives: a newer change stops the check
// that runs, whose answer would be stale, and a question goes to a server of
// its own, which a check does not hold (see DiagnosticsServer.busy). The worker
// wakes when work arrives or a deadline passes.
// The fast tier answers from the index without a compiler; the slow tier
// runs the full check after the user pauses. The slow answer replaces the
// fast one, so a fast finding the check does not reproduce is corrected.
const diagnostics_slow_debounce_ms = 75

// DiagnosticsKind is the tier a job belongs to. Slow is the zero value, so
// a job built without a kind behaves like today's single-tier check.
enum DiagnosticsKind {
	slow
	fast
}

struct DiagnosticsJob {
	uri                 string
	content             string
	version             ?i64
	project_key         string
	project_generation  u64
	position_encoding   PositionEncoding
	open_files          map[string]string
	project_generations map[string]int
	// The worker must see the request loop's editor defines and project config.
	config_store      &VlsConfigStore = &VlsConfigStore{}
	write_mutex       &sync.Mutex
	tcp_conn          ?&net.TcpConn
	global_generation u64
	generation        u64
	ready_at          i64
	kind              DiagnosticsKind
}

struct DiagnosticsTicket {
	uri                string
	global_generation  u64
	generation         u64
	project_generation u64
	kind               DiagnosticsKind
}

// diagnostics_job_key identifies a pending job: one URI holds a fast and a
// slow job with independent debounce deadlines.
fn diagnostics_job_key(uri string, kind DiagnosticsKind) string {
	suffix := if kind == .fast { 'fast' } else { 'slow' }
	return '${uri}\x00${suffix}'
}

struct DiagnosticsProjectMutation {
	project_key string
	tickets     []DiagnosticsTicket
}

struct DiagnosticsSchedulerTelemetry {
pub mut:
	slow_jobs_enqueued         int
	slow_jobs_completed        int
	slow_jobs_retired          int
	fast_jobs_enqueued         int
	fast_jobs_completed        int
	diag_cache_hits            int
	diag_cache_misses          int
	unexplained_latency_alarms int
	max_unexplained_ms         i64
	last_wall_ms               i64
}

fn (t DiagnosticsSchedulerTelemetry) diag_cache_hit_rate() f64 {
	total := t.diag_cache_hits + t.diag_cache_misses
	if total <= 0 {
		return 0.0
	}
	return f64(t.diag_cache_hits) / f64(total)
}

@[heap]
struct DiagnosticsScheduler {
mut:
	mutex               sync.Mutex
	generations         map[string]u64
	project_generations map[string]u64
	global_generation   u64
	pending_jobs        map[string]DiagnosticsJob
	worker_running      bool
	worker_started      bool
	worker_done         chan bool
	wake                chan bool = chan bool{cap: 1}
	stopped             bool
	// Shared diagnostics cache populated by worker checks, so pull requests
	// (handle_pull_diagnostic) can serve the errors a check published even
	// though they run on the main App, whose own diag_cache the worker never
	// touches (P1: pull diagnostics never receive async results).
	diag_cache map[string]DiagCacheEntry
	// Tracks what is still displayed even after an edit invalidates its pull
	// cache entry. A clean fast result may clear only an earlier fast publish.
	fast_published     map[string]bool
	fast_type_builtin  FastTypeBuiltin
	active_uri         string
	active_project_key string
	active_generation  u64
	// The open files the last check of each program answered for, by program
	// directory.
	program_members map[string][]string
	// The diagnostics servers outlive the worker, which exits when idle. Each
	// one parses and collects builtin once, and they answer the questions about
	// the programs they check too, from the same checks (see ProgramCopy).
	servers &DiagnosticsServerPool = new_shared_diagnostics_server_pool()
	// A paused scheduler starts no worker and keeps its jobs pending: a test
	// can look at the queue a change leaves, which a check started at once
	// would empty.
	paused bool
	// Fingerprint memo kept between slow jobs. Each worker gets a private copy
	// and hands its warm copy back when it finishes; a watcher event clears the
	// memo and bumps the epoch, so a job that started before the change cannot
	// put its stale listing back. Both maps are advisory: content entries are
	// gated by size/inode/mtime and listings have a TTL. The "disk already
	// loaded" marker is not carried: it belongs to the worker's result cache,
	// which is empty at the start of every job.
	memo_epoch      u64
	file_list_cache map[string]FileListEntry
	content_memo    map[string]ContentMemo
	telemetry       DiagnosticsSchedulerTelemetry
}

// forget_diagnostics_memo invalidates the fingerprint memo after a disk
// change. Caller must hold scheduler.mutex.
fn (mut scheduler DiagnosticsScheduler) forget_diagnostics_memo() {
	scheduler.memo_epoch++
	scheduler.file_list_cache = map[string]FileListEntry{}
	scheduler.content_memo = map[string]ContentMemo{}
}

// forget_content_memo_for drops one file's cached content hash after an
// in-place edit. The stat gate (size, inode, mtime) cannot see an equal-length
// rewrite inside one mtime tick, so the watcher notification is the only signal
// that the bytes changed. The epoch moves too: a worker that cloned the memo
// before the edit must not hand the stale entry back when it finishes. The
// cached listing stays, since a content-only change does not add or remove
// files. Caller must hold scheduler.mutex.
fn (mut scheduler DiagnosticsScheduler) forget_content_memo_for(path string) {
	scheduler.memo_epoch++
	scheduler.content_memo.delete(normalize_overlay_path(path))
}

fn new_diagnostics_scheduler() &DiagnosticsScheduler {
	return &DiagnosticsScheduler{
		generations:         map[string]u64{}
		project_generations: map[string]u64{}
		pending_jobs:        map[string]DiagnosticsJob{}
		diag_cache:          map[string]DiagCacheEntry{}
	}
}

fn (mut scheduler DiagnosticsScheduler) next_generation(uri string) (u64, u64) {
	scheduler.mutex.lock()
	defer {
		scheduler.mutex.unlock()
	}
	scheduler.generations[uri] = scheduler.generations[uri] + 1
	return scheduler.global_generation, scheduler.generations[uri]
}

// begin_project_schedule invalidates jobs whose snapshots include an older
// buffer from the same project, then returns tickets for replacement jobs.
fn (mut scheduler DiagnosticsScheduler) begin_project_schedule(uri string, project_key string) []DiagnosticsTicket {
	return scheduler.begin_project_mutation(project_key, uri, [])
}

// begin_project_mutation invalidates pending and active jobs in a project. A
// non-empty requested_uri also schedules diagnostics for that document, and
// `others` for documents the mutation can change the diagnostics of.
fn (mut scheduler DiagnosticsScheduler) begin_project_mutation(project_key string, requested_uri string, others []string) []DiagnosticsTicket {
	scheduler.mutex.lock()
	defer {
		scheduler.mutex.unlock()
	}
	mut affected := map[string]bool{}
	if requested_uri != '' {
		affected[requested_uri] = true
	}
	for other in others {
		affected[other] = true
	}
	mut pending_keys := []string{}
	for key, job in scheduler.pending_jobs {
		if job.project_key == project_key {
			affected[job.uri] = true
			pending_keys << key
		}
	}
	for key in pending_keys {
		scheduler.pending_jobs.delete(key)
	}
	if scheduler.active_project_key == project_key && scheduler.active_uri != '' {
		affected[scheduler.active_uri] = true
	}
	scheduler.project_generations[project_key] = scheduler.project_generations[project_key] + 1
	project_generation := scheduler.project_generations[project_key]
	if requested_uri != '' {
		// The document changed, so the last published result no longer describes
		// it: drop it rather than letting a pull re-serve fixed errors until
		// the new check completes. Other affected documents keep their entries:
		// their content did not change, so the last published result is still
		// what a pull must agree with until their recheck publishes.
		scheduler.diag_cache.delete(requested_uri)
	}
	mut tickets := []DiagnosticsTicket{cap: affected.len * 2}
	for affected_uri, _ in affected {
		scheduler.generations[affected_uri] = scheduler.generations[affected_uri] + 1
		tickets << DiagnosticsTicket{
			uri:                affected_uri
			global_generation:  scheduler.global_generation
			generation:         scheduler.generations[affected_uri]
			project_generation: project_generation
			kind:               .slow
		}
		// The fast pass only rescans a buffer for parse/import errors, which
		// cannot appear in a document whose text did not change. Siblings need
		// the compiler pass; only the changed document gets both.
		if affected_uri == requested_uri {
			tickets << DiagnosticsTicket{
				uri:                affected_uri
				global_generation:  scheduler.global_generation
				generation:         scheduler.generations[affected_uri]
				project_generation: project_generation
				kind:               .fast
			}
		}
	}
	return tickets
}

fn (mut scheduler DiagnosticsScheduler) is_current(uri string, global_generation u64, generation u64) bool {
	scheduler.mutex.lock()
	defer {
		scheduler.mutex.unlock()
	}
	return scheduler.is_current_locked(uri, global_generation, generation)
}

fn (scheduler &DiagnosticsScheduler) is_current_locked(uri string, global_generation u64, generation u64) bool {
	return scheduler.global_generation == global_generation
		&& scheduler.generations[uri] == generation
}

fn (mut scheduler DiagnosticsScheduler) is_job_current(job DiagnosticsJob) bool {
	scheduler.mutex.lock()
	defer {
		scheduler.mutex.unlock()
	}
	return scheduler.is_job_current_locked(job)
}

fn (scheduler &DiagnosticsScheduler) is_job_current_locked(job DiagnosticsJob) bool {
	return scheduler.is_current_locked(job.uri, job.global_generation, job.generation)
		&& scheduler.project_generations[job.project_key] == job.project_generation
}

// enqueue replaces an older pending job for the same document and returns true
// only when the caller must start the single diagnostics worker.
fn (mut scheduler DiagnosticsScheduler) enqueue(job DiagnosticsJob) bool {
	scheduler.mutex.lock()
	defer {
		scheduler.mutex.unlock()
	}
	if scheduler.stopped {
		return false
	}
	if job.kind == .fast {
		scheduler.telemetry.fast_jobs_enqueued++
	} else {
		scheduler.telemetry.slow_jobs_enqueued++
	}
	scheduler.pending_jobs[diagnostics_job_key(job.uri, job.kind)] = job
	if scheduler.paused {
		return false
	}
	should_start := !scheduler.worker_running
	if should_start {
		scheduler.worker_started = true
		scheduler.worker_done = chan bool{}
	}
	scheduler.worker_running = true
	scheduler.wake.try_push(true)
	return should_start
}

// take_ready_jobs removes at most one job whose debounce deadline has passed.
// The second result tells the worker that the queue is empty and it can stop.
fn (mut scheduler DiagnosticsScheduler) take_ready_jobs(now i64) ([]DiagnosticsJob, bool) {
	scheduler.mutex.lock()
	defer {
		scheduler.mutex.unlock()
	}
	mut ready := []DiagnosticsJob{cap: 1}
	mut ready_key := ''
	if scheduler.active_uri == '' {
		// A ready fast job wins over a ready slow one: index answers publish
		// while the compiler check still waits out its longer debounce.
		mut slow_key := ''
		mut has_slow := false
		for key, job in scheduler.pending_jobs {
			if job.ready_at > now {
				continue
			}
			if job.kind == .fast {
				ready << job
				ready_key = key
				break
			}
			if !has_slow {
				has_slow = true
				slow_key = key
			}
		}
		if ready_key == '' && has_slow {
			if slow_job := scheduler.pending_jobs[slow_key] {
				ready << slow_job
				ready_key = slow_key
			}
		}
	}
	if ready_key != '' {
		job := ready[0]
		scheduler.pending_jobs.delete(ready_key)
		scheduler.active_uri = job.uri
		scheduler.active_project_key = job.project_key
		scheduler.active_generation = job.generation
	}
	should_stop := ready.len == 0 && scheduler.pending_jobs.len == 0
		&& scheduler.active_uri == ''
	if should_stop {
		scheduler.worker_running = false
	}
	return ready, should_stop
}

// rush_pending_slow_job moves the deadline of the pending slow job of `uri` to
// now, so the check a read waits for can start on the worker instead of
// waiting out its debounce: a question about the program — a hover, a definition,
// a signature — is answered against what the editor already shows, and until the
// slow check publishes that is last-keystroke's overlay (clangd's debounce
// policy "read"). A busy worker is never jumped, and a job a newer change
// superseded is left waiting, because the generation checks decide what runs.
fn (mut scheduler DiagnosticsScheduler) rush_pending_slow_job(uri string) {
	scheduler.mutex.lock()
	defer {
		scheduler.mutex.unlock()
	}
	if scheduler.active_uri != '' {
		return
	}
	slow_key := diagnostics_job_key(uri, .slow)
	job := scheduler.pending_jobs[slow_key] or { return }
	if !scheduler.is_job_current_locked(job) {
		return
	}
	// The fast tier publishes first and the slow answer supersedes it, so a fast
	// job of the same project still waiting out its own debounce holds this one
	// back: flushed past it, the two would publish the wrong way round. One that
	// is already due is taken on the poll before this one, so the order holds
	// there too.
	now := time.now().unix_milli()
	for _, pending in scheduler.pending_jobs {
		if pending.kind == .fast && pending.project_key == job.project_key && pending.ready_at > now {
			return
		}
	}
	scheduler.pending_jobs[slow_key] = DiagnosticsJob{
		...job
		ready_at: now
	}
	scheduler.wake.try_push(true)
}

fn (mut scheduler DiagnosticsScheduler) finish(job DiagnosticsJob) {
	scheduler.mutex.lock()
	if scheduler.active_uri == job.uri && scheduler.active_generation == job.generation {
		scheduler.active_uri = ''
		scheduler.active_project_key = ''
		scheduler.active_generation = 0
	}
	scheduler.mutex.unlock()
}

// clear_published_diagnostics forgets every push result. A change of editor
// defines or a global diagnostics switch invalidates the meaning of all results.
fn (mut scheduler DiagnosticsScheduler) clear_published_diagnostics() {
	scheduler.mutex.lock()
	defer {
		scheduler.mutex.unlock()
	}
	scheduler.diag_cache.clear()
}

// clear_published_diagnostics_for_root forgets only one project's results
// when its vls.json or resolved configuration changes.
fn (mut scheduler DiagnosticsScheduler) clear_published_diagnostics_for_root(root string) {
	scheduler.mutex.lock()
	defer {
		scheduler.mutex.unlock()
	}
	root_path := normalize_overlay_path(root)
	mut stale := []string{}
	for uri, _ in scheduler.diag_cache {
		if path_is_within(normalize_overlay_path(uri_to_path(uri)), root_path) {
			stale << uri
		}
	}
	for uri in stale {
		scheduler.diag_cache.delete(uri)
	}
}

// forget_published_errors drops the last published result for `uri`, so a
// pull stops serving it. Lock-guarded: callers outside the scheduler mutex
// (the request loop, the worker) must not touch the map directly.
fn (mut scheduler DiagnosticsScheduler) forget_published_errors(uri string) {
	scheduler.mutex.lock()
	defer {
		scheduler.mutex.unlock()
	}
	scheduler.diag_cache.delete(uri)
}

// diag_cache_entry returns the cached errors for `uri` from the shared cache.
fn (mut scheduler DiagnosticsScheduler) diag_cache_entry(uri string) ?DiagCacheEntry {
	scheduler.mutex.lock()
	defer {
		scheduler.mutex.unlock()
	}
	if entry := scheduler.diag_cache[uri] {
		scheduler.telemetry.diag_cache_hits++
		return entry
	}
	scheduler.telemetry.diag_cache_misses++
	return none
}

fn (mut scheduler DiagnosticsScheduler) record_job_telemetry(kind DiagnosticsKind, wall_ms i64, unaccounted_ms i64) bool {
	scheduler.mutex.lock()
	defer {
		scheduler.mutex.unlock()
	}
	if kind == .fast {
		scheduler.telemetry.fast_jobs_completed++
	} else {
		scheduler.telemetry.slow_jobs_completed++
	}
	if wall_ms >= 0 {
		scheduler.telemetry.last_wall_ms = wall_ms
	}
	if unaccounted_ms > scheduler.telemetry.max_unexplained_ms {
		scheduler.telemetry.max_unexplained_ms = unaccounted_ms
	}
	alarm := perf_stage_unexplained(unaccounted_ms, wall_ms, perf_stage_unexplained_min_ms)
	if alarm {
		scheduler.telemetry.unexplained_latency_alarms++
	}
	return alarm
}

fn (mut scheduler DiagnosticsScheduler) telemetry_snapshot() DiagnosticsSchedulerTelemetry {
	scheduler.mutex.lock()
	defer {
		scheduler.mutex.unlock()
	}
	return scheduler.telemetry
}

// check_in_flight reports whether a check for the document at `uri` waits for
// its debounce deadline or already runs. Either holds the compilers of the
// buffers it checks, so a question about the same files asked alongside it is
// answered late (see answer_budget.v).
fn (mut scheduler DiagnosticsScheduler) check_in_flight(uri string) bool {
	scheduler.mutex.lock()
	defer {
		scheduler.mutex.unlock()
	}
	if scheduler.active_uri == uri {
		return true
	}
	for key in [diagnostics_job_key(uri, .slow), diagnostics_job_key(uri, .fast)] {
		if key in scheduler.pending_jobs {
			return true
		}
	}
	return false
}

fn (mut scheduler DiagnosticsScheduler) cancel(uri string) {
	scheduler.mutex.lock()
	scheduler.generations[uri] = scheduler.generations[uri] + 1
	scheduler.pending_jobs.delete(diagnostics_job_key(uri, .slow))
	scheduler.pending_jobs.delete(diagnostics_job_key(uri, .fast))
	scheduler.fast_published.delete(uri)
	scheduler.wake.try_push(true)
	scheduler.mutex.unlock()
}

fn (mut scheduler DiagnosticsScheduler) cancel_all() {
	scheduler.mutex.lock()
	scheduler.global_generation++
	scheduler.pending_jobs.clear()
	scheduler.wake.try_push(true)
	scheduler.mutex.unlock()
}

// stop_and_wait cancels the session's last check and waits for its compiler,
// files and transport borrower to be released before the session can return.
fn (mut scheduler DiagnosticsScheduler) stop_and_wait() {
	scheduler.mutex.lock()
	scheduler.stopped = true
	scheduler.global_generation++
	scheduler.pending_jobs.clear()
	scheduler.wake.try_push(true)
	started := scheduler.worker_started
	done := scheduler.worker_done
	scheduler.mutex.unlock()
	scheduler.servers.stop_all()
	if started {
		_ := <-done or { false }
	}
	scheduler.servers.wait_closed()
}

fn (mut app App) schedule_diagnostics(uri string, content string) bool {
	mutation := app.begin_diagnostics_project_schedule(uri)
	return app.finish_diagnostics_project_schedule(mutation, uri, content)
}

fn (mut app App) begin_diagnostics_project_schedule(uri string) DiagnosticsProjectMutation {
	if !app.diagnostics_enabled_for_uri(uri) {
		app.cancel_scheduled_diagnostics(uri)
		return DiagnosticsProjectMutation{}
	}
	if mut scheduler := app.diagnostics_scheduler {
		project_key := app.generation_key(uri)
		return DiagnosticsProjectMutation{
			project_key: project_key
			tickets:     scheduler.begin_project_schedule(uri, project_key)
		}
	}
	return DiagnosticsProjectMutation{}
}

fn (mut app App) finish_diagnostics_project_schedule(mutation DiagnosticsProjectMutation, uri string, content string) bool {
	if mutation.tickets.len == 0 || !app.diagnostics_enabled_for_uri(uri) {
		return false
	}
	if mut scheduler := app.diagnostics_scheduler {
		app.enqueue_diagnostics_tickets(mut scheduler, mutation.tickets, mutation.project_key, uri, content, '')
		return true
	}
	return false
}

// begin_diagnostics_project_mutation invalidates existing jobs before App state
// changes. finish_diagnostics_project_mutation rebuilds them from fresh state.
fn (mut app App) begin_diagnostics_project_mutation(uri string) DiagnosticsProjectMutation {
	mut cache := map[string]string{}
	return app.begin_diagnostics_project_mutation_cached(uri, mut cache)
}

// begin_diagnostics_project_mutation_cached reuses project keys already
// computed during this notification; see generation_key_cached.
fn (mut app App) begin_diagnostics_project_mutation_cached(uri string, mut cache map[string]string) DiagnosticsProjectMutation {
	if mut scheduler := app.diagnostics_scheduler {
		// The changed document's last published result no longer describes it;
		// drop it before the mutation rebuilds this project's tickets.
		scheduler.forget_published_errors(uri)
		project_key := app.generation_key_cached(uri, mut cache)
		return DiagnosticsProjectMutation{
			project_key: project_key
			tickets:     scheduler.begin_project_mutation(project_key, uri, app.open_files_affected_by_cached(uri,
				project_key, mut cache))
		}
	}
	return DiagnosticsProjectMutation{}
}

// open_files_affected_by returns the other open files whose diagnostics a change
// to the file at `uri` can change without them changing: those of its project,
// and those of any program whose directory holds it, since creating, deleting or
// renaming a file there decides whether an import resolves.
fn (app &App) open_files_affected_by(uri string, project_key string) []string {
	mut cache := map[string]string{}
	return app.open_files_affected_by_cached(uri, project_key, mut cache)
}

fn (app &App) open_files_affected_by_cached(uri string, project_key string, mut cache map[string]string) []string {
	changed := normalize_overlay_path(uri_to_path(uri))
	mut affected := []string{}
	for open_uri, _ in app.open_files {
		if open_uri == uri {
			continue
		}
		key := app.generation_key_cached(open_uri, mut cache)
		if key == project_key || path_is_within(changed, normalize_overlay_path(key)) {
			affected << open_uri
		}
	}
	return affected
}

fn (mut app App) finish_diagnostics_project_mutation(mutation DiagnosticsProjectMutation, excluded_uri string) {
	if mutation.tickets.len == 0 {
		return
	}
	if mut scheduler := app.diagnostics_scheduler {
		app.enqueue_diagnostics_tickets(mut scheduler, mutation.tickets, mutation.project_key, '', '', excluded_uri)
	}
}

fn (mut app App) enqueue_diagnostics_tickets(mut scheduler DiagnosticsScheduler, tickets []DiagnosticsTicket, project_key string, changed_uri string, changed_content string, excluded_uri string) {
	now := time.now().unix_milli()
	mut should_start := false
	// Every job of one mutation sees the same buffers, so the snapshot is
	// cloned once. Cloning per ticket made a mutation cost two clones per
	// affected URI, which is where the keystroke time went on a wide project.
	job_open_files := app.open_files.clone()
	job_generations := app.project_generations.clone()
	mut cleared := map[string]bool{}
	for ticket in tickets {
		if ticket.uri == excluded_uri {
			continue
		}
		if !app.diagnostics_enabled_for_uri(ticket.uri) {
			// A project disabling diagnostics must clear its own existing
			// markers without affecting other projects' queued checks.
			if ticket.uri !in cleared {
				cleared[ticket.uri] = true
				scheduler.forget_published_errors(ticket.uri)
				app.write_notification(Notification{
					method: 'textDocument/publishDiagnostics'
					params: PublishDiagnosticsParams{
						uri:         ticket.uri
						version:     if ticket.uri in app.open_files_versions {
							?i64(app.open_files_versions[ticket.uri])
						} else {
							none
						}
						diagnostics: []LSPDiagnostic{}
					}
				})
			}
			continue
		}
		job_content := if ticket.uri == changed_uri {
			changed_content
		} else if open_content := app.open_files[ticket.uri] {
			open_content
		} else {
			os.read_file(uri_to_path(ticket.uri)) or { continue }
		}
		mut version := ?i64(none)
		if current_version := app.open_files_versions[ticket.uri] {
			version = current_version
		}
		ready_at := if ticket.kind == .fast {
			now
		} else {
			now + diagnostics_slow_debounce_ms
		}
		job := DiagnosticsJob{
			uri:                 ticket.uri
			content:             job_content
			version:             version
			project_key:         project_key
			project_generation:  ticket.project_generation
			position_encoding:   app.position_encoding
			open_files:          job_open_files
			project_generations: job_generations
			config_store:        app.config_store
			write_mutex:         app.write_mutex
			tcp_conn:            app.tcp_conn
			global_generation:   ticket.global_generation
			generation:          ticket.generation
			ready_at:            ready_at
			kind:                ticket.kind
		}
		if scheduler.enqueue(job) {
			should_start = true
		}
	}
	if should_start {
		spawn run_diagnostics_worker(mut scheduler)
	}
}

fn (mut app App) cancel_scheduled_diagnostics(uri string) {
	if mut scheduler := app.diagnostics_scheduler {
		scheduler.cancel(uri)
		scheduler.forget_published_errors(uri)
	}
}

fn (mut app App) cancel_all_scheduled_diagnostics() {
	if mut scheduler := app.diagnostics_scheduler {
		scheduler.cancel_all()
	}
}

// rush_pending_diagnostics starts the slow check of `uri` at once, when one is
// pending and the worker is idle, so a request answered while a check waits does
// not read last-keystroke's overlay: the compiler that answers the question
// checks the same program the check is about to, which warms the check into the
// bargain (clangd's debounce policy "read"). It asks the scheduler and nothing
// more — no job is queued, none is started — and it asks nothing when
// diagnostics are off, since a check is either pending for a reason or none at
// all, which makes it safe on every request path.
fn (mut app App) rush_pending_diagnostics(uri string) {
	if !app.diagnostics_enabled_for_uri(uri) {
		return
	}
	if mut scheduler := app.diagnostics_scheduler {
		scheduler.rush_pending_slow_job(uri)
	}
}

fn run_diagnostics_worker(mut scheduler DiagnosticsScheduler) {
	scheduler.mutex.lock()
	done := scheduler.worker_done
	wake := scheduler.wake
	scheduler.mutex.unlock()
	defer {
		done.close()
	}
	for {
		jobs, should_stop := scheduler.take_ready_jobs(time.now().unix_milli())
		if should_stop {
			return
		}
		if jobs.len == 0 {
			scheduler.mutex.lock()
			now_ms := time.now().unix_milli()
			mut delay := i64(diagnostics_slow_debounce_ms)
			if scheduler.pending_jobs.len == 0 {
				delay = 0
			}
			for _, job in scheduler.pending_jobs {
				d := job.ready_at - now_ms
				if d < delay {
					delay = d
				}
			}
			scheduler.mutex.unlock()
			if delay > 0 {
				select {
					_ := <-wake {
					}
					delay * time.millisecond {
					}
				}
			}
			continue
		}
		for job in jobs {
			if job.kind == .fast {
				run_fast_diagnostics_job(mut scheduler, job)
			} else {
				run_diagnostics_job(mut scheduler, job)
			}
			scheduler.finish(job)
		}
	}
}

fn run_diagnostics_job(mut scheduler DiagnosticsScheduler, job DiagnosticsJob) {
	if !scheduler.is_job_current(job) {
		return
	}
	// Phase 0 baseline: opt-in timing for the full diagnostics job.
	started_ms := time.now().unix_milli()
	temp_dir := os.join_path(os.temp_dir(), 'vls_diag_${os.getpid()}_${job.generation}_${time.now().unix_nano()}')
	os.mkdir_all(temp_dir) or { return }
	defer {
		os.rmdir_all(temp_dir) or {}
	}
	mut versions := map[string]i64{}
	if version := job.version {
		versions[job.uri] = version
	}
	// Start from the scheduler's warm fingerprint memo instead of building a
	// cold listing and re-reading every project file on each job. The worker
	// owns private copies; a watcher event clears the shared memo and bumps the
	// epoch, so a stale job cannot put its old entries back.
	scheduler.mutex.lock()
	memo_epoch := scheduler.memo_epoch
	warm_files := scheduler.file_list_cache.clone()
	warm_content := scheduler.content_memo.clone()
	scheduler.mutex.unlock()
	mut worker := App{
		text:                  job.content
		open_files:            job.open_files
		open_files_versions:   versions
		temp_dir:              temp_dir
		diagnostics_enabled:   true
		diag_cache:            map[string]DiagCacheEntry{}
		project_generations:   job.project_generations
		config_store:          job.config_store
		position_encoding:     job.position_encoding
		write_mutex:           job.write_mutex
		tcp_conn:              job.tcp_conn
		diagnostics_servers:   scheduler.servers
		v3_query_servers:      scheduler.servers
		file_list_cache:       warm_files
		content_memo:          warm_content
		// A change that arrives while this check runs stops it: its answer would
		// be stale, and the newer check can start at once.
		diagnostics_cancelled: fn [mut scheduler, job] () bool {
			return !scheduler.is_job_current(job)
		}
		// The errors a check found before its slow end, the instances of generic
		// functions above all, are shown at once; its full answer replaces them.
		diagnostics_partial:   fn [mut scheduler, job] (uri string, found CheckErrors) {
			scheduler.publish_partial(job, uri, found)
		}
	}
	defer {
		scheduler.mutex.lock()
		if scheduler.memo_epoch == memo_epoch {
			scheduler.file_list_cache = worker.file_list_cache.move()
			scheduler.content_memo = worker.content_memo.move()
		}
		scheduler.mutex.unlock()
	}
	build_started_ms := time.now().unix_milli()
	notification := worker.build_diagnostics_notification(job.uri, job.content)
	build_elapsed_ms := time.now().unix_milli() - build_started_ms
	diag_elapsed_ms := time.now().unix_milli() - started_ms
	unaccounted_ms := PerfStageBreakdown{
		prep_ms:  build_elapsed_ms
		total_ms: diag_elapsed_ms
	}.unaccounted_ms()
	unexplained_alarm := scheduler.record_job_telemetry(job.kind, diag_elapsed_ms, unaccounted_ms)
	// Publish the exact diagnostic items and update the pull cache under the
	// same generation lock. Never store a completed worker's cache first: an
	// intervening edit could otherwise resurrect its old result.
	if os.getenv('VLS_PERF_LOG') != '' {
		snap := scheduler.telemetry_snapshot()
		bypass_alarm := PerfCacheStats{
			hits:   snap.diag_cache_hits
			misses: snap.diag_cache_misses
		}.bypass_alarm(true, perf_cache_bypass_min_misses)
		alarm_tag := if unexplained_alarm {
			' alarm=stage_unexplained'
		} else if bypass_alarm {
			' alarm=cache_bypass'
		} else {
			''
		}
		worker.send_log_message('diagnostics uri=${job.uri} kind=slow elapsed_ms=${diag_elapsed_ms} unaccounted_ms=${unaccounted_ms}${alarm_tag}',
			4)
	}
	if !scheduler.publish_if_current(mut worker, job, notification) {
		return
	}
	// The same check found the diagnostics of the program's other open files: a
	// change in one file shows in the others without checking them again.
	for other_uri, errors in worker.program_errors {
		other_content := job.open_files[other_uri] or { continue }
		other := worker.diagnostics_notification_for(other_uri, other_content, errors)
		scheduler.publish_if_current(mut worker, job, other)
	}
	if worker.program_dir_checked == '' {
		return
	}
	// A file that the last check of this program answered for, and this one does
	// not, left the program, as a module does when the program stops importing
	// it: nothing else checks it again, and it would keep what the program said.
	mut members := worker.program_errors.keys()
	members << job.uri
	for other_uri in scheduler.swap_program_members_if_current(job, worker.program_dir_checked, members) {
		other_content := job.open_files[other_uri] or { continue }
		other := worker.build_diagnostics_notification(other_uri, other_content)
		// Publish a clean report as an actual empty cached result, so a
		// workspace pull can clear the old errors for this URI too.
		scheduler.publish_if_current(mut worker, job, other)
	}
	// The check answered for its program's other open files too, so their
	// still-pending slow jobs would only re-derive what was just published.
	// A timed-out or crashed check caches nothing: its empty answer must not
	// retire anything.
	if job.uri in worker.diag_cache {
		scheduler.retire_superseded_slow_jobs(job, members)
	}
}

// publish_partial publishes the diagnostics a check of `job` found before its
// end, for the file at `uri` and the other open files of its program, while the
// job is current.
fn (mut scheduler DiagnosticsScheduler) publish_partial(job DiagnosticsJob, uri string, found CheckErrors) {
	mut versions := map[string]i64{}
	if version := job.version {
		versions[job.uri] = version
	}
	mut writer := App{
		open_files:          job.open_files
		open_files_versions: versions
		config_store:        job.config_store
		position_encoding:   job.position_encoding
		write_mutex:         job.write_mutex
		tcp_conn:            job.tcp_conn
		diagnostics_enabled: true
	}
	if uri == job.uri {
		scheduler.publish_if_current(mut writer, job, writer.diagnostics_notification_for(uri,
			job.content, found.file))
	}
	for other_uri, other_errors in found.program {
		other_content := job.open_files[other_uri] or { continue }
		scheduler.publish_if_current(mut writer, job, writer.diagnostics_notification_for(other_uri,
			other_content, other_errors))
	}
}

// swap_program_members_if_current records `members`, the open files a check of
// the program in `program_dir` answered for, and returns those the previous
// check of that program answered for and this one does not — but only when
// `job` is still current. The swap runs under the same lock as the currency
// check: a job that goes stale after publishing must not overwrite the member
// set a newer check published, or the newer check would diff against a stale
// set and miss clearing diagnostics for files that left the program. A stale
// job swaps nothing and reports no departures; its own clearing publishes
// were already refused.
fn (mut scheduler DiagnosticsScheduler) swap_program_members_if_current(job DiagnosticsJob, program_dir string, members []string) []string {
	scheduler.mutex.lock()
	defer {
		scheduler.mutex.unlock()
	}
	if !scheduler.is_job_current_locked(job) {
		return []string{}
	}
	previous := scheduler.program_members[program_dir] or { []string{} }
	scheduler.program_members[program_dir] = members
	return previous.filter(it !in members)
}

// retire_superseded_slow_jobs drops the still-pending slow jobs for `members`,
// the open files a completed slow check just published for, when they would
// only re-derive the published answer. Only jobs of the completed check's own
// snapshot retire: the same project at the same project generation, so a file
// changed after the check started keeps its newer job. Per-URI generations are
// not compared across files: sequential opens bump earlier files more, so a
// numeric comparison would keep redundant jobs depending on which file the
// worker took first. A superseded completion retires nothing: its publishes
// were refused, so nothing was shared.
fn (mut scheduler DiagnosticsScheduler) retire_superseded_slow_jobs(completed DiagnosticsJob, members []string) {
	scheduler.mutex.lock()
	defer {
		scheduler.mutex.unlock()
	}
	if completed.kind != .slow {
		return
	}
	if !scheduler.is_job_current_locked(completed) {
		return
	}
	for uri in members {
		key := diagnostics_job_key(uri, .slow)
		if pending := scheduler.pending_jobs[key] {
			if pending.project_key != completed.project_key {
				continue
			}
			if pending.global_generation != completed.global_generation {
				continue
			}
			if pending.project_generation != completed.project_generation {
				continue
			}
			// The pending job carries the same snapshot the check published
			// from, so running it would compile the same program again.
			scheduler.pending_jobs.delete(key)
			scheduler.telemetry.slow_jobs_retired++
		}
	}
}

// publish_if_current writes a notification and caches its exact LSP items
// atomically under the same generation lock. A fast or partial publish, a
// completed check, and an empty clearing publish all become the source of truth
// for subsequent pull requests; a superseded job can do neither.
fn (mut scheduler DiagnosticsScheduler) publish_if_current(mut app App, job DiagnosticsJob, notification Notification) bool {
	// Encoding a diagnostics payload can be expensive; do it before taking the
	// scheduler lock so it cannot stall pull requests or sibling publishes.
	payload := framed_notification(notification)
	scheduler.mutex.lock()
	defer {
		scheduler.mutex.unlock()
	}
	if !scheduler.is_job_current_locked(job) {
		return false
	}
	uri := notification.params.uri
	if job.kind == .fast && notification.params.diagnostics.len > 0 {
		scheduler.fast_published[uri] = true
	} else {
		if job.kind == .fast && uri !in scheduler.fast_published {
			return false
		}
		scheduler.fast_published.delete(uri)
	}
	app.write_data(payload)
	scheduler.diag_cache[uri] = DiagCacheEntry{
		fingerprint:     'published'
		published_items: notification.params.diagnostics.clone()
	}
	return true
}
