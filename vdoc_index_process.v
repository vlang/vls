// Copyright (c) 2026 Alexander Medvednikov. All rights reserved.
// Use of this source code is governed by a GPL license that can be found in the LICENSE file.
module main

import json2
import os
import strings
import time

struct VDocIndexJob {
	entries    map[string][]VDocIndexEntry
	at_ms      i64
	in_flight  bool
	generation u64
}

struct VDocIndexProcessResult {
	output    string
	exit_code int
	cancelled bool
	timed_out bool
	too_large bool
}

const vdocindex_process_refresh_ms = 60_000

// Prewarm configured executables after workspace roots and initialization
// settings are known. The same scheduler is used lazily by hover/completion.
fn (mut app App) start_vdocindex_sync() {
	mut cache := app.vdoc_index
	for root in app.workspace_roots {
		now_ms := time.now().unix_milli()
		options := cache.options_for(root, now_ms)
		if options.enable && options.path == '' && options.executable != '' {
			cache.process_entries_for(options, root, now_ms)
		}
	}
}

// Shutdown/configuration cancellation is polled while draining process pipes;
// it never waits for the network timeout or accepts stale worker output.
fn (mut app App) stop_vdocindex_sync() {
	mut cache := app.vdoc_index
	cache.mu.lock()
	cache.stopping = true
	cache.generation++
	cache.jobs = map[string]VDocIndexJob{}
	cache.mu.unlock()
	// Cancellation stops pipe polling promptly. Join after releasing the mutex
	// so workers can observe cancellation and reap children before VLS exits.
	cache.workers.wait()
}

fn (mut cache VDocIndexCache) documentation_for(options VDocIndexOptions, root string, now_ms i64) map[string][]VDocIndexEntry {
	if options.path != '' { return cache.entries_for(options.path, now_ms) }
	return cache.process_entries_for(options, root, now_ms)
}

fn vdocindex_job_key(options VDocIndexOptions, root string) string {
	return '${root}\x00${json2.encode(options)}'
}

fn (mut cache VDocIndexCache) process_entries_for(options VDocIndexOptions, root string, now_ms i64) map[string][]VDocIndexEntry {
	cache.mu.lock()
	if cache.stopping || !options.enable || options.executable == '' {
		cache.mu.unlock()
		return map[string][]VDocIndexEntry{}
	}
	key := vdocindex_job_key(options, root)
	previous := cache.jobs[key] or { VDocIndexJob{ at_ms: -1 } }
	if previous.in_flight || (previous.at_ms >= 0 && now_ms - previous.at_ms < vdocindex_process_refresh_ms) {
		cache.mu.unlock()
		return previous.entries
	}
	// Reconfiguration may cancel old jobs while replacing their map entries.
	// Count those workers too until they have actually reaped their children.
	if cache.active_jobs >= vdocindex_file_limit {
		cache.mu.unlock()
		return previous.entries
	}
	if key !in cache.jobs && cache.jobs.len >= vdocindex_file_limit {
		mut oldest_key := ''
		mut oldest_ms := i64(9223372036854775807)
		for candidate, job in cache.jobs {
			if !job.in_flight && job.at_ms < oldest_ms {
				oldest_key = candidate
				oldest_ms = job.at_ms
			}
		}
		if oldest_key == '' {
			cache.mu.unlock()
			return map[string][]VDocIndexEntry{}
		}
		cache.jobs.delete(oldest_key)
	}
	generation := cache.generation
	cache.jobs[key] = VDocIndexJob{ ...previous, in_flight: true, generation: generation }
	cache.active_jobs++
	cache.workers.add(1)
	cache.mu.unlock()
	spawn vdocindex_refresh_job(mut cache, key, options, root, generation)
	return previous.entries
}

fn (mut cache VDocIndexCache) process_cancelled(generation u64) bool {
	cache.mu.lock()
	defer { cache.mu.unlock() }
	return cache.stopping || cache.generation != generation
}

fn vdocindex_find_executable(value string) ?string {
	path := if os.is_abs_path(value) {
		value
	} else {
		os.find_abs_path_of_executable(value) or { return none }
	}
	if !os.is_file(path) || !os.is_executable(path) { return none }
	// VDocIndex stores data beside its executable. Follow a PATH symlink so
	// freshness checks inspect the same directory as the launched binary.
	return os.real_path(path)
}

fn vdocindex_cache_is_fresh(executable string, max_age_days int, now_seconds i64) bool {
	if max_age_days <= 0 { return false }
	raw := vdocindex_read_bounded(os.join_path(os.dir(executable), 'data', '.last_sync'), 256) or { return false }
	stamp := time.parse_rfc3339(raw.trim_space()) or { return false }
	age := now_seconds - stamp.unix()
	return age >= 0 && age < i64(max_age_days) * 86_400
}

fn vdocindex_process_arguments(options VDocIndexOptions, root string, executable string, now_seconds i64) []string {
	mut args := ['--all', '--json']
	if options.max_age_days == 0 || vdocindex_cache_is_fresh(executable, options.max_age_days, now_seconds) {
		args << '--local-cache-only'
	}
	if options.packages {
		args << '--packages'
		mut directories := options.package_dirs.clone()
		directories << os.join_path(root, 'modules')
		directories << os.join_path(root, 'vendor')
		mut seen := map[string]bool{}
		for directory in directories {
			if !os.is_dir(directory) { continue }
			canonical := normalize_overlay_path(os.real_path(directory))
			if canonical in seen { continue }
			seen[canonical] = true
			args << '--pkg-dir'
			args << canonical
		}
	}
	return args
}

fn vdocindex_process_timeout(options VDocIndexOptions, args []string) int {
	if options.timeout_ms > 0 { return int_min(300_000, int_max(100, options.timeout_ms)) }
	return if '--local-cache-only' in args { 15_000 } else { 300_000 }
}

fn vdocindex_run_process(executable string, args []string, root string, timeout_ms int, output_limit int, mut cache VDocIndexCache, generation u64) VDocIndexProcessResult {
	if cache.process_cancelled(generation) { return VDocIndexProcessResult{ cancelled: true } }
	mut process := os.new_process(executable)
	process.set_args(args)
	if root != '' && os.is_dir(root) { process.set_work_folder(root) }
	process.set_redirect_stdio()
	process.run()
	mut output := strings.new_builder(1024)
	started := time.now().unix_milli()
	mut cancelled := false
	mut timed_out := false
	mut too_large := false
	for {
		alive := process.is_alive()
		mut got_data := false
		if chunk := process.pipe_read(.stdout) {
			got_data = chunk.len > 0
			if output.len + chunk.len > output_limit {
				too_large = true
			} else {
				output.write_string(chunk)
			}
		}
		// Progress and diagnostics are on stderr, never part of the JSON stream.
		// Drain without retaining them so stderr cannot grow memory or block stdout.
		if chunk := process.pipe_read(.stderr) { got_data = got_data || chunk.len > 0 }
		cancelled = cache.process_cancelled(generation)
		timed_out = time.now().unix_milli() - started > timeout_ms
		if cancelled || timed_out || too_large {
			if alive { kill_compiler_process(mut process) }
			break
		}
		if !alive && !got_data { break }
		if !got_data { time.sleep(time.millisecond) }
	}
	process.wait()
	exit_code := process.code
	process.close()
	return VDocIndexProcessResult{
		output:    output.str()
		exit_code: exit_code
		cancelled: cancelled
		timed_out: timed_out
		too_large: too_large
	}
}

fn vdocindex_process_output(output string) ?map[string][]VDocIndexEntry {
	mut raw := output.trim_space()
	// Some VDocIndex releases report an online fallback on stdout before the
	// array. Accept only the known array boundary, then require valid JSON.
	if !raw.starts_with('[') {
		start := raw.index('\n[') or { return none }
		raw = raw[start + 1..]
	}
	return vdocindex_parse_entries(raw)
}

fn vdocindex_refresh_job(mut cache VDocIndexCache, key string, options VDocIndexOptions, root string, generation u64) {
	defer {
		cache.mu.lock()
		cache.active_jobs--
		cache.mu.unlock()
		cache.workers.done()
	}
	mut entries := map[string][]VDocIndexEntry{}
	mut success := false
	if executable := vdocindex_find_executable(options.executable) {
		args := vdocindex_process_arguments(options, root, executable, time.now().unix())
		result := vdocindex_run_process(executable, args, root, vdocindex_process_timeout(options, args), vdocindex_max_bytes, mut cache, generation)
		if result.exit_code == 0 && !result.cancelled && !result.timed_out && !result.too_large {
			if parsed := vdocindex_process_output(result.output) {
				entries = parsed.clone()
				success = true
			}
		}
		if !success && !result.cancelled {
			log('VDocIndex refresh failed (exit=${result.exit_code}, timeout=${result.timed_out}, output_limit=${result.too_large}); preserving available documentation')
		}
	} else {
		log('VDocIndex executable unavailable; using native documentation')
	}
	cache.mu.lock()
	defer { cache.mu.unlock() }
	if cache.stopping || cache.generation != generation { return }
	previous := cache.jobs[key] or { return }
	if previous.generation != generation { return }
	cache.jobs[key] = VDocIndexJob{
		entries:    if success { entries } else { previous.entries }
		at_ms:      time.now().unix_milli()
		generation: generation
	}
}
