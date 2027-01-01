// Copyright (c) 2026 Alexander Medvednikov. All rights reserved.
// Use of this source code is governed by a GPL license that can be found in the LICENSE file.
module main

import os
import time

// Stage-timing regression guard for the semantic-token pipeline (the performance
// admission gate). The production stages are:
//
//   S1 lex      lex_v_lines
//   S2 facts    build_file_facts
//   S3 classify classify_v_tokens
//   S4 resolve  file-local `correct` (served synchronously on the request path
//               when a background app-aware resolve is scheduled) / app-aware
//               `resolve_local` (deferred to a background ticket; measured here
//               in a no-scheduler harness).
//
// `perf_regression_test.v` guards completion/watcher/snapshot hot paths but does
// NOT measure stage timing, so this file is the dedicated stage-split gate. It
// follows the same conventions: in-process, toolchain-independent (no compiler
// subprocess), and order-of-magnitude asserts with wide margins so ordinary CI
// noise cannot flake it.
//
// The corpus is an apples-to-apples set. When the vlib sources are present at
// their documented install paths they are read and timed exactly as in the
// baseline; a missing file falls back to a synthetic source of the same line
// scale so the gate stays runnable without a vlib checkout. Both paths must
// hold: a superlinear S2/S3 regression would push the large files to hundreds
// of ms or seconds, far past the bounds below (the pre-background-path code
// measured ~1331/3268 ms on parser.v and ~2441/6030 ms on checker.v).

// sem_stage_corpus is the plan's corpus: name -> vlib path.
const sem_stage_corpus = {
	'token':   'D:/Tools/v/vlib/v/token/token.v'
	'os':      'D:/Tools/v/vlib/os/os.v'
	'regex':   'D:/Tools/v/vlib/regex/regex.v'
	'parser':  'D:/Tools/v/vlib/v/parser/parser.v'
	'checker': 'D:/Tools/v/vlib/v/types/checker.v'
}

// sem_stage_corpus_lines is each file's plan baseline line scale, used to size
// the synthetic fallback when the vlib file is absent.
const sem_stage_corpus_lines = {
	'token':   344
	'os':      1851
	'regex':   2957
	'parser':  20488
	'checker': 24473
}

const sem_stage_uri = 'file:///none.v'

// SemStageTiming holds one run's per-stage milliseconds for a single file.
struct SemStageTiming {
mut:
	name     string
	lines    int
	s1_lex   i64
	s2_facts i64
	s3_class i64
	s13_loc  i64 // build_stage_local (S1+S2+S3), the resolver's text-only input
	s4_local i64 // file-local correct() served synchronously on the request path
}

// sem_stage_app returns a minimal App for the in-process resolve passes. The
// app-aware pass reads only the in-memory index (empty here), so timing this
// path measures the resolver's per-token cost, not any disk or compiler work.
fn sem_stage_app() &App {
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

// sem_stage_source loads `path` when present, else synthesizes `lines` of dense
// V so a missing vlib checkout still exercises the scopes/bindings/classify
// density that made the facts/classify stages superlinear.
fn sem_stage_source(path string, lines int) (string, int) {
	mut content := ''
	if path != '' && os.exists(path) {
		if read := os.read_file(path) {
			content = read
		}
	}
	if content == '' {
		content = sem_synthetic_source(lines)
	}
	return content, content.split_into_lines().len
}

// sem_synthetic_source builds realistic V code: many small functions with nested
// scopes, struct declarations and member accesses, so the per-token scope_at /
// binding_at cost (the credible O(n^2) in the earlier, pre-background-path code)
// is reproduced.
fn sem_synthetic_source(lines int) string {
	mut sb := []string{}
	sb << 'module synth\n\n'
	for i in 0 .. 60 {
		sb << 'pub struct Rec${i} {'
		sb << 'pub mut:'
		sb << '\tfield_a int'
		sb << '\tfield_b string'
		sb << '\tfield_c f64'
		sb << '\tfield_d []int'
		sb << '}'
		sb << 'pub fn (r Rec${i}) first() int { return r.field_a }'
		sb << 'pub fn (r Rec${i}) second() string { return r.field_b }'
	}
	mut i := 0
	for sb.len < lines {
		fn_i := i % 200
		sb << 'fn use${i}(a int, b fn (int, Rec${fn_i}) bool, r Rec${fn_i}) int {'
		sb << '\tmut acc := a'
		sb << '\tinner := r.first()'
		sb << '\tfor j in 0 .. inner {'
		sb << '\t\tacc += j + a + r.second().len'
		sb << '\t}'
		sb << '\tif acc > 100 {'
		sb << '\t\tlocal := Rec${fn_i}{ field_a: acc, field_b: r.second(), field_c: 1.5, field_d: [1, 2, 3] }'
		sb << '\t\tacc = local.first() + b(acc, local)'
		sb << '\t}'
		sb << '\treturn acc'
		sb << '}'
		i++
	}
	return sb.join('\n')
}

// sem_stage_rounds scales rounds with file size (plan methodology: more rounds
// for small files, fewer for the huge ones), averaged via microseconds.
fn sem_stage_rounds(lines int) int {
	return if lines < 3000 { 20 } else { 5 }
}

// sem_stage_timing_one single-shot, warm-corpus timing of the request-path
// stages over one file: S1 lex, S2 facts, S3 classify, S1-3 local
// (build_stage_local), and S4 file-local correct(). These are exactly the stages
// `serve_merged_tokens` runs synchronously on the request path when a background
// app-aware resolve is scheduled — the app-aware correct_app is measured
// separately (it is deferred to a background ticket, so it is bounded, not on
// the request path).
fn sem_stage_timing_one(name string, content string) SemStageTiming {
	lines := content.split_into_lines()
	mut t := SemStageTiming{
		name:  name
		lines: lines.len
	}
	rounds := sem_stage_rounds(lines.len)

	mut s1 := i64(0)
	mut s2 := i64(0)
	mut s3 := i64(0)
	mut s13 := i64(0)
	for _ in 0 .. rounds {
		sw := time.new_stopwatch()
		lexed, _ := lex_v_lines(lines)
		s1 += sw.elapsed().microseconds()

		sw2 := time.new_stopwatch()
		facts := build_file_facts(lines, lexed)
		s2 += sw2.elapsed().microseconds()

		mut import_aliases := map[string]bool{}
		for alias, _ in parse_import_aliases(content) {
			import_aliases[alias] = true
		}
		sw3 := time.new_stopwatch()
		mut state := build_classify_state(facts, import_aliases, facts.labels)
		_ = classify_v_tokens(lines, lexed, mut state)
		s3 += sw3.elapsed().microseconds()

		sw4 := time.new_stopwatch()
		_ = build_stage_local(content)
		s13 += sw4.elapsed().microseconds()
	}
	t.s1_lex = s1 / rounds / 1000
	t.s2_facts = s2 / rounds / 1000
	t.s3_class = s3 / rounds / 1000
	t.s13_loc = s13 / rounds / 1000

	// S4 (file-local): the synchronous pass serve_merged_tokens runs on every
	// request path. It is pure and cheap, so it is averaged like the other stages.
	mut app := sem_stage_app()
	s := build_stage_local(content)
	mut s4l := i64(0)
	for _ in 0 .. rounds {
		sw := time.new_stopwatch()
		_ = app.file_local_correct(sem_stage_uri, content, &s)
		s4l += sw.elapsed().microseconds()
	}
	t.s4_local = s4l / rounds / 1000
	return t
}

// test_sem_token_stage_timing_gate runs the stage split over the corpus and
// asserts order-of-magnitude bounds on the file-local pipeline, which is what
// every request path serves. The app-aware S4 pass is reported and asserted to
// terminate within a generous bound (it is deferred off the request path, so it
// never blocks a request; the gate's real job is holding the facts/classify
// stages to linear time).
fn test_sem_token_stage_timing_gate() {
	mut report := []string{}
	report << 'STAGE-PROFILE-HEAD semantic-token pipeline by stage (single shot, warm corpus)'
	report << 'cols: name | lines | S1 lex | S2 facts | S3 classify | S1-3 local | S4 file-local'
	for name in ['token', 'os', 'regex', 'parser', 'checker'] {
		path := sem_stage_corpus[name]
		lines := sem_stage_corpus_lines[name]
		content, actual := sem_stage_source(path, lines)
		t := sem_stage_timing_one(name, content)
		report << '${name}  ${actual}L  S1=${t.s1_lex}  S2=${t.s2_facts}  S3=${t.s3_class}  ' +
			'S13=${t.s13_loc}  S4local=${t.s4_local}'
		// Admission targets:
		//  - S1 lex stays linear and small; the bound is generous even for the
		//    24k-line checker.
		assert t.s1_lex <= 1500, '${name}: S1 lex took ${t.s1_lex}ms (superlinear lexer?)'
		//  - S2+S3 must be tens of ms on the 20-30k files, not seconds. The
		//    pre-background-path code measured 1331/3268 (parser) and 2441/6030
		//    (checker) here; the bound sits far above the tens-of-ms target so CI
		//    noise cannot flake while a return toward quadratic still fails.
		local := t.s2_facts + t.s3_class
		if actual >= 10000 {
			assert local <= 1200, '${name}: S2+S3 took ${local}ms on a ${actual}-line file (superlinear regression)'
		} else {
			assert local <= 600, '${name}: S2+S3 took ${local}ms (regression?)'
		}
	}
	println(report.join('\n'))
}

// test_sem_token_stage_app_aware_bounded proves the deferred app-aware resolve
// (correct_app, which runs on a background ticket in production) still terminates
// and stays bounded. It runs on a small synthetic source so the gate stays fast
// in CI (a full-corpus app-aware resolve is O(n^2)-slow by design — precisely why
// it is deferred off the request path — so it must not run on 20k-line files in
// every test cycle). The request-path number is the file-local S4 measured by
// the gate test above.
fn test_sem_token_stage_app_aware_bounded() {
	mut app := sem_stage_app()
	src := sem_synthetic_source(1000)
	s := build_stage_local(src)
	assert s.lines.len >= 900, 'app-aware test source too small: ${s.lines.len}'
	rounds := 2
	mut acc := i64(0)
	mut tokens := []SemToken{}
	for _ in 0 .. rounds {
		sw := time.new_stopwatch()
		tokens = resolve_local(mut app, sem_stage_uri, src, 'full', &s)
		acc += sw.elapsed().microseconds()
	}
	ms := acc / (rounds * 1000)
	// The deferred pass must terminate and stay within a generous wall bound;
	// it never blocks a request (file-local S4 is served synchronously instead).
	println('app-aware resolve (deferred): ${s.lines.len}L, ${ms}ms, ${tokens.len} tokens')
	assert tokens.len > 0, 'app-aware resolve produced no tokens'
	assert ms <= 15000, 'app-aware resolve took ${ms}ms on ${s.lines.len} lines (unbounded?)'
}

// test_sem_token_stage_growth_is_near_linear catches a pure superlinear
// regression directly: on synthetic sources, the facts+classify stages
// (S2+S3) for a ~20k-line file must stay within a wide margin of the
// line-proportional cost of a ~2k-line file. A return to O(n^2) makes the
// large file ~100x the small one, blowing the bound even under the 3x CI
// slack. Runs on generated code only, so it is fully toolchain-independent.
fn test_sem_token_stage_growth_is_near_linear() {
	small := sem_synthetic_source(2000)
	large := sem_synthetic_source(20000)
	small_lines := small.split_into_lines().len
	large_lines := large.split_into_lines().len
	assert small_lines >= 1500, 'small synthetic source too small: ${small_lines}'
	assert large_lines >= 15000, 'large synthetic source too small: ${large_lines}'

	// The facts+classify stages as a whole (S2+S3; lexed once, then facts and
	// classify timed together).
	measure := fn (content string) i64 {
		lines := content.split_into_lines()
		rounds := sem_stage_rounds(lines.len)
		mut total := i64(0)
		for _ in 0 .. rounds {
			lexed, _ := lex_v_lines(lines)
			facts := build_file_facts(lines, lexed)
			mut import_aliases := map[string]bool{}
			for alias, _ in parse_import_aliases(content) {
				import_aliases[alias] = true
			}
			mut state := build_classify_state(facts, import_aliases, facts.labels)
			sw := time.new_stopwatch()
			_ = build_file_facts(lines, lexed)
			_ = classify_v_tokens(lines, lexed, mut state)
			total += sw.elapsed().microseconds()
		}
		return total / rounds
	}
	small_us := measure(small)
	large_us := measure(large)
	line_ratio := f64(large_lines) / f64(small_lines)
	guard := 3.0 * line_ratio
	assert f64(large_us) <= f64(small_us) * guard, 'S2+S3 growth superlinear: ${large_us}us vs ' +
		'${small_us}us (${line_ratio:.1}x lines, guard ${guard:.1}x)'
	println('stage-growth: small=${small_lines}L ${small_us}us, large=${large_lines}L ${large_us}us ' +
		'(${(f64(large_us) / f64(small_us)):.1}x time for ${line_ratio:.1}x lines)')
}
