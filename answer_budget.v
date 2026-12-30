// Copyright (c) 2026 Alexander Medvednikov. All rights reserved.
// Use of this source code is governed by a GPL license that can be found in the LICENSE file.
module main

const answer_budget_ms = 50
const perf_stage_unexplained_min_ms = i64(1000)
const perf_cache_bypass_min_misses = 20

// PerfStageBreakdown captures per-stage timings against total wall time so
// unattributed overhead can be isolated (inspired by Blood's CallRecord residual_ms
// and unaccounted_ms telemetry).
struct PerfStageBreakdown {
	fp_ms    i64
	prep_ms  i64
	run_ms   i64
	parse_ms i64
	total_ms i64
}

fn (b PerfStageBreakdown) accounted_ms() i64 {
	mut sum := i64(0)
	for v in [b.fp_ms, b.prep_ms, b.run_ms, b.parse_ms] {
		if v > 0 {
			sum += v
		}
	}
	return sum
}

fn (b PerfStageBreakdown) unaccounted_ms() i64 {
	if b.total_ms <= 0 {
		return 0
	}
	diff := b.total_ms - b.accounted_ms()
	return if diff > 0 { diff } else { 0 }
}

// perf_stage_unexplained reports whether unattributed latency exceeds both the
// absolute threshold and one quarter of total wall time (`u > total / 4`),
// matching Blood's `perf_stage_unexplained` alarm without integer overflow.
fn perf_stage_unexplained(unaccounted_ms i64, total_ms i64, min_ms i64) bool {
	if unaccounted_ms <= min_ms || total_ms <= 0 {
		return false
	}
	return unaccounted_ms > total_ms / 4
}

fn (b PerfStageBreakdown) is_unexplained(min_ms i64) bool {
	return perf_stage_unexplained(b.unaccounted_ms(), b.total_ms, min_ms)
}

// PerfCacheStats tracks cache hit/miss/eviction counters for index and
// diagnostics caches, plus cache-bypass detection when a cache is active yet
// yields zero hits across repeated lookups.
struct PerfCacheStats {
mut:
	hits      int
	misses    int
	stores    int
	evictions int
}

fn (s PerfCacheStats) hit_rate() f64 {
	total := s.hits + s.misses
	if total <= 0 {
		return 0.0
	}
	return f64(s.hits) / f64(total)
}

fn (s PerfCacheStats) bypass_alarm(cache_enabled bool, min_misses int) bool {
	return cache_enabled && s.misses > min_misses && s.hits == 0
}

// AnswerBudgetTelemetry summarizes compiler-answer latencies against
// `answer_budget_ms`, unexplained residuals, and persistent source-index
// cache telemetry across tracked documents.
struct AnswerBudgetTelemetry {
	tracked_entries           int
	within_budget             int
	over_budget               int
	max_elapsed_ms            i64
	over_budget_ms            i64
	source_index_cache        PerfCacheStats
	source_index_bypass_alarm bool
}

// answer_budget_key identifies a measured compiler answer. The cost can differ
// by document and by method.
fn answer_budget_key(uri string, method Method) string {
	return '${uri}\x00${method}'
}

// compiler_answer_is_held reports whether a pending or active diagnostics job
// may delay a compiler-backed hover beyond its budget. Measurements come from
// requests that needed the compiler.
fn (mut app App) compiler_answer_is_held(uri string, method Method) bool {
	if !app.diagnostics_enabled_for_uri(uri) {
		return false
	}
	mut scheduler := app.diagnostics_scheduler or { return false }
	if !scheduler.check_in_flight(uri) {
		return false
	}
	return !app.compiler_answer_is_quick(uri, method)
}

fn (app &App) compiler_answer_is_quick(uri string, method Method) bool {
	elapsed_ms := app.compiler_answer_ms[answer_budget_key(uri, method)] or { return false }
	return elapsed_ms in 0 .. answer_budget_ms
}

fn (mut app App) note_compiler_answer(uri string, method Method, elapsed_ms i64) {
	if elapsed_ms >= 0 {
		app.compiler_answer_ms[answer_budget_key(uri, method)] = elapsed_ms
	}
}

fn (app &App) answer_budget_telemetry() AnswerBudgetTelemetry {
	mut within := 0
	mut over := 0
	mut max_ms := i64(0)
	mut excess_ms := i64(0)
	for _, elapsed in app.compiler_answer_ms {
		if elapsed > max_ms {
			max_ms = elapsed
		}
		if elapsed in 0 .. answer_budget_ms {
			within++
		} else {
			over++
			excess_ms += elapsed - answer_budget_ms
		}
	}
	return AnswerBudgetTelemetry{
		tracked_entries:           app.compiler_answer_ms.len
		within_budget:             within
		over_budget:               over
		max_elapsed_ms:            max_ms
		over_budget_ms:            excess_ms
		source_index_cache:        app.source_index_cache_stats
		source_index_bypass_alarm: app.source_index_cache_stats.bypass_alarm(source_index_cache_enabled(),
			perf_cache_bypass_min_misses)
	}
}
