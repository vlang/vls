module main

import json2
import os
import time

fn maintenance_test_dir(name string) string {
	path := os.join_path(os.temp_dir(), 'vls_maintenance_' + name + '_' + os.getpid().str() +
		'_' + time.now().unix_nano().str())
	os.mkdir_all(path) or { panic(err) }
	return path
}

fn maintenance_test_restore_env(name string, value ?string) {
	if previous := value {
		os.setenv(name, previous, true)
	} else {
		os.unsetenv(name)
	}
}

fn test_maintenance_init_uses_project_root_and_never_overwrites() {
	root := maintenance_test_dir('init')
	defer { os.rmdir_all(root) or {} }
	os.write_file(os.join_path(root, 'v.mod'), "Module { name: 'sample' }\n") or { panic(err) }
	subdir := os.join_path(root, 'src', 'inner')
	os.mkdir_all(subdir) or { panic(err) }
	first := maintenance_init_project(subdir) or { panic(err) }
	assert first.created
	assert first.path == os.join_path(os.real_path(root), 'vls.json')
	raw := os.read_file(first.path) or { panic(err) }
	config := json2.decode[VlsProjectFile](raw) or { panic(err) }
	assert config.diagnostics == ?bool(true)
	assert config.inlay_hints == ?bool(true)
	assert !os.exists(os.join_path(subdir, 'vls.json'))
	custom := '{"defines":["-d","local"],"diagnostics":false}\n'
	os.write_file(first.path, custom) or { panic(err) }
	second := maintenance_init_project(subdir) or { panic(err) }
	assert !second.created
	assert os.read_file(first.path) or { '' } == custom
}

fn test_maintenance_init_keeps_dangling_symlink() {
	$if windows {
		return
	}
	root := maintenance_test_dir('init_link')
	defer { os.rmdir_all(root) or {} }
	config := os.join_path(root, 'vls.json')
	target := os.join_path(root, 'absent.json')
	os.symlink(target, config) or { panic(err) }
	report := maintenance_init_project(root) or { panic(err) }
	assert !report.created
	assert os.is_link(config)
	assert !os.exists(target)
}

fn maintenance_test_cache() string {
	return json2.encode(DiagDiskCache{
		version:  diag_disk_cache_version
		compiler: 'v test-toolchain'
		state:    DiagDiskState{
			fingerprint: 'fixture'
			files:       map[string][]JsonError{}
		}
	})
}

fn test_maintenance_clear_cache_removes_only_owned_regular_files() {
	root := maintenance_test_dir('cache')
	defer { os.rmdir_all(root) or {} }
	owned := os.join_path(root, 'prog_deadbeef.json')
	lookalike := os.join_path(root, 'prog_bad.json')
	note := os.join_path(root, 'notes.txt')
	nested := os.join_path(root, 'nested')
	os.write_file(owned, maintenance_test_cache()) or { panic(err) }
	os.write_file(lookalike, '{"user":"data"}') or { panic(err) }
	os.write_file(note, 'do not remove') or { panic(err) }
	os.mkdir_all(nested) or { panic(err) }
	os.write_file(os.join_path(nested, 'prog_1234.json'), maintenance_test_cache()) or { panic(err) }
	report := maintenance_clear_cache(root) or { panic(err) }
	assert report.removed == 1
	assert report.bytes > 0
	assert report.skipped == 3
	assert !os.exists(owned)
	assert os.read_file(note) or { '' } == 'do not remove'
	assert os.exists(lookalike)
	assert os.exists(os.join_path(nested, 'prog_1234.json'))
}

fn test_maintenance_clear_cache_never_follows_symlinks() {
	$if windows {
		return
	}
	root := maintenance_test_dir('cache_link')
	defer { os.rmdir_all(root) or {} }
	cache := os.join_path(root, 'cache')
	os.mkdir_all(cache) or { panic(err) }
	target := os.join_path(root, 'keep.json')
	os.write_file(target, maintenance_test_cache()) or { panic(err) }
	link := os.join_path(cache, 'prog_1234.json')
	os.symlink(target, link) or { panic(err) }
	report := maintenance_clear_cache(cache) or { panic(err) }
	assert report.removed == 0
	assert os.exists(target)
	assert os.is_link(link)
	directory_link := os.join_path(root, 'linked-cache')
	os.symlink(cache, directory_link) or { panic(err) }
	if _ := maintenance_clear_cache(directory_link) {
		assert false, 'a linked directory must not be cleared'
	}
}

fn test_maintenance_doctor_reports_invalid_config_and_missing_compiler() {
	root := maintenance_test_dir('doctor_bad')
	previous := os.getenv_opt('VLS_V_COMMAND')
	defer {
		maintenance_test_restore_env('VLS_V_COMMAND', previous)
		os.rmdir_all(root) or {}
	}
	os.write_file(os.join_path(root, 'vls.json'), '{ invalid json') or { panic(err) }
	os.setenv('VLS_V_COMMAND', os.join_path(root, 'no-compiler'), true)
	report := maintenance_doctor(root) or { panic(err) }
	assert report.config_exists
	assert !report.config_valid
	assert !report.compiler_available
	assert report.issues.len == 2
	assert report.issues.any(it.contains('Invalid project configuration'))
	assert report.issues.any(it.contains('V compiler not found'))
	assert (os.ls(root) or { [] }).len == 1, 'doctor must not create caches or config'
}

fn test_maintenance_doctor_merges_project_settings_and_probes_compiler() {
	root := maintenance_test_dir('doctor_good')
	previous_v := os.getenv_opt('VLS_V_COMMAND')
	previous_defines := os.getenv_opt('VLS_DEFINES')
	defer {
		maintenance_test_restore_env('VLS_V_COMMAND', previous_v)
		maintenance_test_restore_env('VLS_DEFINES', previous_defines)
		os.rmdir_all(root) or {}
	}
	os.setenv('VLS_V_COMMAND', @VEXE, true)
	os.setenv('VLS_DEFINES', '-d fallback', true)
	os.write_file(os.join_path(root, 'vls.json'),
		'{"defines":["-d","chosen"],"diagnostics":false,"inlayHints":false}') or { panic(err) }
	report := maintenance_doctor(root) or { panic(err) }
	assert report.issues.len == 0
	assert report.compiler_available
	assert report.compiler_version.starts_with('V ')
	assert report.defines == ['-d', 'chosen']
	assert !report.diagnostics
	assert !report.inlay_hints
}

fn test_maintenance_update_parser_compares_semantic_versions() {
	body := '{"tag_name":"v0.10.0","html_url":"https://github.com/vlang/vls/releases/tag/v0.10.0"}'
	update := maintenance_update_report('0.9.0', 200, body) or { panic(err) }
	assert update.status == 'update_available'
	assert update.latest_version == '0.10.0'
	same := maintenance_update_report('0.10.0+local', 200, body) or { panic(err) }
	assert same.status == 'up_to_date', 'build metadata does not affect release precedence'
	ahead := maintenance_update_report('1.0.0', 200, body) or { panic(err) }
	assert ahead.status == 'local_ahead'
	no_release := maintenance_update_report('0.1.0', 404, '{}') or { panic(err) }
	assert no_release.status == 'no_release'
}

fn test_maintenance_update_parser_handles_api_failures_and_bad_tags() {
	if _ := maintenance_update_report('0.1.0', 403, '{"message":"rate limit"}') {
		assert false, 'API failures must not claim the installation is current'
	}
	if _ := maintenance_update_report('0.1.0', 200, '{"tag_name":"nightly"}') {
		assert false, 'a non-version tag must not compare as zero'
	}
	if _ := maintenance_update_report('0.1.0', 200, '{"tag_name":"v1.0.0-rc.1","prerelease":true}') {
		assert false, 'the stable-release check must not recommend prereleases'
	}
}

fn test_maintenance_dispatch_falls_through_and_rejects_extra_arguments() {
	assert run_maintenance_command(['vls']) == none
	assert run_maintenance_command(['vls', '--mcp']) == none
	assert run_maintenance_command(['vls', 'check', 'main.v']) == none
	if _ := maintenance_dispatch(['vls', 'clear-cache', '/a/project']) {
		assert false, 'cache clear must not accept an arbitrary project path'
	}
	help := maintenance_dispatch(['vls', 'doctor', '--help']) or { panic(err) }
	assert help.status == 0
	assert help.output.starts_with('Usage: vls doctor')
}

fn maintenance_test_source_index_record(root string, directory string, name string) string {
	source_path := os.join_path(root, name + '.v')
	content := 'module main\nfn ' + name + '() {}\n'
	os.write_file(source_path, content) or { panic(err) }
	entry := build_index_entry(content, .utf16, content.hash())
	record := source_index_cache_record(root, source_path, content, .utf16, entry)
	path := source_index_cache_record_path(directory, record)
	os.mkdir_all(directory) or { panic(err) }
	os.write_file(path, json2.encode(record)) or { panic(err) }
	assert source_index_cache_file_is_owned(path), 'fixture must satisfy production cache ownership checks'
	return path
}

fn test_maintenance_clear_cache_dispatch_removes_both_verified_cache_families() {
	root := maintenance_test_dir('both_caches')
	previous_diag := os.getenv_opt('VLS_DIAG_CACHE_DIR')
	previous_index := os.getenv_opt('VLS_INDEX_CACHE_DIR')
	defer {
		maintenance_test_restore_env('VLS_DIAG_CACHE_DIR', previous_diag)
		maintenance_test_restore_env('VLS_INDEX_CACHE_DIR', previous_index)
		os.rmdir_all(root) or {}
	}
	diag := os.join_path(root, 'diagnostic')
	os.mkdir_all(diag) or { panic(err) }
	os.setenv('VLS_DIAG_CACHE_DIR', diag, true)
	os.setenv('VLS_INDEX_CACHE_DIR', os.join_path(root, 'source_base'), true)
	index := source_index_cache_base_dir()
	diagnostic_file := os.join_path(diag, 'prog_deadbeef.json')
	os.write_file(diagnostic_file, maintenance_test_cache()) or { panic(err) }
	index_file := maintenance_test_source_index_record(root, index, 'cached')
	raw_index := os.read_file(index_file) or { panic(err) }
	nested := os.join_path(index, 'nested')
	os.mkdir_all(nested) or { panic(err) }
	nested_file := os.join_path(nested, os.file_name(index_file))
	os.write_file(nested_file, raw_index) or { panic(err) }
	unrelated := os.join_path(index, 'notes.txt')
	os.write_file(unrelated, 'keep this file') or { panic(err) }
	lock_file := os.join_path(index, '.writer.lock')
	os.write_file(lock_file, '') or { panic(err) }
	lookalike := os.join_path(index, 'source_' + 'f'.repeat(64) + '.json')
	os.write_file(lookalike, '{"format":"user-owned","version":1}') or { panic(err) }
	result := maintenance_dispatch(['vls', 'clear-cache', '--json']) or { panic(err) }
	report := json2.decode[MaintenanceCachesReport](result.output) or { panic(err) }
	assert report.diagnostics.directory == diag
	assert report.diagnostics.removed == 1
	assert report.source_index.directory == index
	assert report.source_index.removed == 1
	assert report.source_index.bytes == u64(raw_index.len)
	assert report.source_index.skipped == 4
	assert !os.exists(diagnostic_file)
	assert !os.exists(index_file)
	assert os.exists(lookalike)
	assert os.exists(lock_file)
	assert os.read_file(unrelated) or { '' } == 'keep this file'
	assert os.read_file(nested_file) or { '' } == raw_index
	assert maintenance_caches_text(report).contains('source-index cache files')
}

fn test_maintenance_source_index_cleanup_is_available_when_cache_is_disabled() {
	root := maintenance_test_dir('disabled_index_cache')
	previous := os.getenv_opt('VLS_INDEX_CACHE_DIR')
	defer {
		maintenance_test_restore_env('VLS_INDEX_CACHE_DIR', previous)
		os.rmdir_all(root) or {}
	}
	index := os.join_path(root, 'source_cache')
	path := maintenance_test_source_index_record(root, index, 'cached')
	os.unsetenv('VLS_INDEX_CACHE_DIR')
	assert !source_index_cache_enabled()
	report := maintenance_clear_all_caches(os.join_path(root, 'absent_diag'), index) or { panic(err) }
	assert report.diagnostics.removed == 0
	assert report.source_index.removed == 1
	assert !os.exists(path)
}

fn test_maintenance_source_index_cleanup_preserves_file_symlinks_and_refuses_linked_directories() {
	$if windows {
		return
	}
	root := maintenance_test_dir('source_index_links')
	defer { os.rmdir_all(root) or {} }
	index := os.join_path(root, 'index')
	os.mkdir_all(index) or { panic(err) }
	target_dir := os.join_path(root, 'external_cache')
	target := maintenance_test_source_index_record(root, target_dir, 'outside')
	link := os.join_path(index, os.file_name(target))
	os.symlink(target, link) or { panic(err) }
	first := maintenance_clear_all_caches(os.join_path(root, 'absent_diag'), index) or { panic(err) }
	assert first.source_index.removed == 0
	assert first.source_index.skipped == 1
	assert os.is_link(link)
	assert os.exists(target)
	diag := os.join_path(root, 'diag')
	os.mkdir_all(diag) or { panic(err) }
	diag_file := os.join_path(diag, 'prog_1234.json')
	os.write_file(diag_file, maintenance_test_cache()) or { panic(err) }
	directory_link := os.join_path(root, 'index_link')
	os.symlink(target_dir, directory_link) or { panic(err) }
	if _ := maintenance_clear_all_caches(diag, directory_link) {
		assert false, 'a linked index namespace must be rejected before clearing either cache'
	}
	assert os.exists(diag_file)
	assert os.exists(target)
}

fn test_maintenance_doctor_reports_source_index_opt_in_without_mutating_cache() {
	root := maintenance_test_dir('source_index_doctor')
	previous_index := os.getenv_opt('VLS_INDEX_CACHE_DIR')
	previous_v := os.getenv_opt('VLS_V_COMMAND')
	defer {
		maintenance_test_restore_env('VLS_INDEX_CACHE_DIR', previous_index)
		maintenance_test_restore_env('VLS_V_COMMAND', previous_v)
		os.rmdir_all(root) or {}
	}
	os.setenv('VLS_V_COMMAND', @VEXE, true)
	os.setenv('VLS_INDEX_CACHE_DIR', os.join_path(root, 'cache_base'), true)
	index := source_index_cache_base_dir()
	path := maintenance_test_source_index_record(root, index, 'cached')
	raw := os.read_file(path) or { panic(err) }
	os.write_file(os.join_path(index, 'unrelated.txt'), 'preserve') or { panic(err) }
	report := maintenance_doctor(root) or { panic(err) }
	assert report.source_index_cache_enabled
	assert report.source_index_cache_directory == index
	assert report.source_index_cache_files == 1
	assert report.source_index_cache_bytes == u64(raw.len)
	assert maintenance_doctor_text(report).contains('enabled via VLS_INDEX_CACHE_DIR')
	assert os.read_file(path) or { '' } == raw
	assert (os.ls(index) or { []string{} }).len == 2
	// An opt-in path is reported before first use without creating its namespace.
	os.setenv('VLS_INDEX_CACHE_DIR', os.join_path(root, 'new_cache_base'), true)
	uncreated := source_index_cache_base_dir()
	assert !os.exists(uncreated)
	empty_report := maintenance_doctor(root) or { panic(err) }
	assert empty_report.source_index_cache_enabled
	assert empty_report.source_index_cache_files == 0
	assert !os.exists(uncreated)
	os.unsetenv('VLS_INDEX_CACHE_DIR')
	disabled := maintenance_doctor(root) or { panic(err) }
	assert !disabled.source_index_cache_enabled
	assert maintenance_doctor_text(disabled).contains('disabled; set VLS_INDEX_CACHE_DIR to opt in')
}
