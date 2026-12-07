module main

import json2
import os
import time

fn vdocindex_process_test_directory() string {
	dir := make_unique_temp_path('vls_vdocindex_process', '/fixture with spaces')
	os.mkdir_all(dir) or { panic(err) }
	return dir
}

fn vdocindex_process_test_script(dir string, body string) string {
	path := os.join_path(dir, 'documentation helper')
	os.write_file(path, '#!/bin/sh\n' + body + '\n') or { panic(err) }
	os.chmod(path, 0o700) or { panic(err) }
	return path
}

fn vdocindex_process_test_wait(mut cache VDocIndexCache, key string) VDocIndexJob {
	deadline := time.now().unix_milli() + 5000
	for time.now().unix_milli() < deadline {
		cache.mu.lock()
		job := cache.jobs[key] or { VDocIndexJob{ in_flight: true } }
		cache.mu.unlock()
		if !job.in_flight { return job }
		time.sleep(5 * time.millisecond)
	}
	panic('documentation worker did not complete')
}

fn test_vdocindex_executable_requires_editor_or_environment_opt_in() {
	dir := vdocindex_process_test_directory()
	defer { os.rmdir_all(dir) or {} }
	previous := os.getenv_opt('VLS_VDOCINDEX_EXECUTABLE')
	defer {
		if value := previous {
			os.setenv('VLS_VDOCINDEX_EXECUTABLE', value, true)
		} else {
			os.unsetenv('VLS_VDOCINDEX_EXECUTABLE')
		}
	}
	os.unsetenv('VLS_VDOCINDEX_EXECUTABLE')
	os.write_file(os.join_path(dir, 'vls.json'), '{"vdocindex":{"enable":true,"executable":"project-tool","max_age_days":7,"package_dirs":["modules with spaces"]}}') or { panic(err) }
	mut cache := VDocIndexCache{}
	untrusted := cache.options_for(dir, 0)
	assert !untrusted.enable
	os.setenv('VLS_VDOCINDEX_EXECUTABLE', 'vdocindex', true)
	options := cache.options_for(dir, 1)
	assert options.enable
	assert options.executable == 'vdocindex'
	assert options.max_age_days == 7
	assert options.package_dirs == [normalize_overlay_path(os.join_path(dir, 'modules with spaces'))]
	cache.editor = VDocIndexOptions{ enable: true, executable: 'editor-tool', max_age_days: 0 }
	editor_options := cache.options_for(dir, 2)
	assert editor_options.executable == 'editor-tool'
	cache.editor = VDocIndexOptions{ enable: false }
	disabled_options := cache.options_for(dir, 3)
	assert !disabled_options.enable
}

fn test_vdocindex_arguments_obey_cache_age_and_keep_package_paths_separate() {
	dir := vdocindex_process_test_directory()
	defer { os.rmdir_all(dir) or {} }
	os.mkdir_all(os.join_path(dir, 'data')) or { panic(err) }
	os.mkdir_all(os.join_path(dir, 'modules')) or { panic(err) }
	extra := os.join_path(dir, 'package files')
	os.mkdir_all(extra) or { panic(err) }
	executable := os.join_path(dir, 'vdocindex')
	now := i64(1800000000)
	options := VDocIndexOptions{
		enable:       true
		executable:   executable
		max_age_days: 3
		package_dirs: [
			extra,
			extra,
		]
	}
	stale := vdocindex_process_arguments(options, dir, executable, now)
	assert '--local-cache-only' !in stale
	os.write_file(os.join_path(dir, 'data', '.last_sync'), time.unix(now - 3600).format_rfc3339()) or { panic(err) }
	fresh := vdocindex_process_arguments(options, dir, executable, now)
	assert '--local-cache-only' in fresh
	assert fresh == ['--all', '--json', '--local-cache-only', '--packages', '--pkg-dir',
		normalize_overlay_path(os.real_path(extra)), '--pkg-dir',
		normalize_overlay_path(os.real_path(os.join_path(dir, 'modules')))]
	os.write_file(os.join_path(dir, 'data', '.last_sync'), 'not a timestamp') or { panic(err) }
	offline := vdocindex_process_arguments(VDocIndexOptions{ ...options, max_age_days: 0, packages: false }, dir, executable, now)
	assert offline == ['--all', '--json', '--local-cache-only']
	assert vdocindex_process_timeout(options, stale) == 300000
	assert vdocindex_process_timeout(options, fresh) == 15000
	assert vdocindex_process_timeout(VDocIndexOptions{ timeout_ms: 1 }, fresh) == 100
}

fn test_vdocindex_process_keeps_stderr_out_of_json_and_bounds_stdout() {
	$if windows {
		return
	}
	dir := vdocindex_process_test_directory()
	defer { os.rmdir_all(dir) or {} }
	script := vdocindex_process_test_script(dir, "printf '%s\\n' '[]'\nprintf '%s\\n' 'progress' >&2")
	mut cache := VDocIndexCache{}
	result := vdocindex_run_process(script, ['--all', '--json', 'path with spaces'], dir, 2000, 1024, mut cache, 0)
	assert result.exit_code == 0
	assert result.output.trim_space() == '[]'
	assert !result.timed_out && !result.too_large && !result.cancelled
	vdocindex_process_test_script(dir, "printf '%02048d' 0")
	large := vdocindex_run_process(script, [], dir, 2000, 1024, mut cache, 0)
	assert large.too_large
	assert large.output.len <= 1024
}

fn vdocindex_process_test_cancel(mut cache VDocIndexCache) {
	time.sleep(30 * time.millisecond)
	cache.mu.lock()
	cache.generation++
	cache.mu.unlock()
}

fn test_vdocindex_process_timeout_and_configuration_cancellation() {
	$if windows {
		return
	}
	dir := vdocindex_process_test_directory()
	defer { os.rmdir_all(dir) or {} }
	script := vdocindex_process_test_script(dir, 'exec sleep 2')
	mut cache := &VDocIndexCache{}
	started := time.now().unix_milli()
	result := vdocindex_run_process(script, [], dir, 100, 1024, mut cache, 0)
	assert result.timed_out
	assert time.now().unix_milli() - started < 1500
	spawn vdocindex_process_test_cancel(mut cache)
	cancelled := vdocindex_run_process(script, [], dir, 2000, 1024, mut cache, 0)
	assert cancelled.cancelled
	assert !cancelled.timed_out
	pre_cancelled := vdocindex_run_process(script, [], dir, 2000, 1024, mut cache, 0)
	assert pre_cancelled.cancelled
}

fn test_vdocindex_background_cache_deduplicates_and_preserves_success_on_failure() {
	$if windows {
		return
	}
	dir := vdocindex_process_test_directory()
	defer { os.rmdir_all(dir) or {} }
	raw := '[{"module":"docs","name":"read","kind":"fn","snippet":"Generated documentation."}]'
	script := vdocindex_process_test_script(dir, "printf '%s\\n' '${raw}'")
	options := VDocIndexOptions{ enable: true, executable: script, packages: false }
	mut cache := &VDocIndexCache{}
	key := vdocindex_job_key(options, dir)
	for _ in 0 .. 4 { cache.process_entries_for(options, dir, time.now().unix_milli()) }
	job := vdocindex_process_test_wait(mut cache, key)
	assert cache.jobs.len == 1
	assert job.entries['docs\x00read'][0].snippet == 'Generated documentation.'
	vdocindex_process_test_script(dir, 'exit 1')
	cache.mu.lock()
	cache.jobs[key] = VDocIndexJob{ ...job, at_ms: 0 }
	cache.mu.unlock()
	previous := cache.process_entries_for(options, dir, time.now().unix_milli())
	assert previous['docs\x00read'][0].snippet == 'Generated documentation.'
	failed := vdocindex_process_test_wait(mut cache, key)
	assert failed.entries == job.entries
	mut app := App{ vdoc_index: cache }
	app.stop_vdocindex_sync()
	assert cache.jobs.len == 0
	stopped_entries := cache.process_entries_for(options, dir, time.now().unix_milli())
	assert stopped_entries.len == 0
}

fn test_vdocindex_process_output_validates_optional_fallback_message() {
	raw := '[{"module":"docs","name":"read","kind":"fn","snippet":"Documentation."}]'
	entries := vdocindex_process_output('Online vlib repository unavailable, using local data\n' + raw) or { panic('valid fallback output') }
	assert entries['docs\x00read'][0].snippet == 'Documentation.'
	assert vdocindex_process_output('not JSON') == none
	assert vdocindex_process_output('[invalid]') == none
	assert vdocindex_find_executable('/missing/vdocindex') == none
	options := vdocindex_settings('{"vdocindex":{"enable":true,"executable":"vdocindex","max_age_days":7,"package_dirs":["one","two"],"timeout_ms":1200}}') or { panic('missing process settings') }
	assert options.max_age_days == 7
	assert options.package_dirs == ['one', 'two']
	assert options.timeout_ms == 1200
	assert json2.encode(options).contains('vdocindex')
}

fn test_vdocindex_shutdown_joins_in_flight_documentation_workers() {
	$if windows {
		return
	}
	dir := vdocindex_process_test_directory()
	defer { os.rmdir_all(dir) or {} }
	script := vdocindex_process_test_script(dir, 'exec sleep 2')
	options := VDocIndexOptions{ enable: true, executable: script, packages: false }
	mut app := App{}
	mut cache := app.vdoc_index
	cache.process_entries_for(options, dir, time.now().unix_milli())
	time.sleep(30 * time.millisecond)
	started := time.now().unix_milli()
	app.stop_vdocindex_sync()
	assert cache.active_jobs == 0
	assert cache.jobs.len == 0
	assert time.now().unix_milli() - started < 1500
}

fn test_vdocindex_resolves_executable_symlink_before_cache_age_lookup() {
	$if windows {
		return
	}
	dir := vdocindex_process_test_directory()
	defer { os.rmdir_all(dir) or {} }
	script := vdocindex_process_test_script(dir, 'exit 0')
	os.mkdir_all(os.join_path(dir, 'bin')) or { panic(err) }
	link := os.join_path(dir, 'bin', 'vdocindex')
	os.symlink(script, link) or { panic(err) }
	resolved := vdocindex_find_executable(link) or { panic('missing executable symlink') }
	assert resolved == os.real_path(script)
	os.mkdir_all(os.join_path(dir, 'data')) or { panic(err) }
	os.write_file(os.join_path(dir, 'data', '.last_sync'), time.unix(1800000000).format_rfc3339()) or { panic(err) }
	assert vdocindex_cache_is_fresh(resolved, 1, 1800000001)
}
