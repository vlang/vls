// Copyright (c) 2025 Alexander Medvednikov. All rights reserved.
// Use of this source code is governed by a GPL license that can be found in the LICENSE file.
module main

import os
import json2
import time

fn interop_test_must_mkdir_all(path string) {
	os.mkdir_all(path) or {
		assert false, 'Failed to create directory ${path}: ${err}'
		return
	}
}

fn interop_test_must_write_file(path string, content string) {
	os.write_file(path, content) or {
		assert false, 'Failed to write file ${path}: ${err}'
		return
	}
}

// ============================================================================
// Unit tests for interop utilities (URI/path conversion)
// ============================================================================

fn test_resolve_v_compiler_exe_prefers_configured_command() {
	old_command := os.getenv('VLS_V_COMMAND')
	defer {
		if old_command == '' {
			os.unsetenv('VLS_V_COMMAND')
		} else {
			os.setenv('VLS_V_COMMAND', old_command, true)
		}
	}
	configured := os.join_path(os.temp_dir(), 'configured-v-compiler')
	os.setenv('VLS_V_COMMAND', configured, true)
	assert resolve_v_compiler_exe() == configured
}

fn test_resolve_wrapper_target_ignores_plain_executable() {
	assert resolve_wrapper_target('C:\\v\\v.exe') == ''
	assert resolve_wrapper_target('/usr/local/bin/v') == ''
	assert resolve_wrapper_target('') == ''
	assert resolve_wrapper_target('v') == ''
}

fn test_resolve_wrapper_target_ignores_missing_wrapper() {
	missing := os.join_path(os.temp_dir(), 'vls_no_such_wrapper_${os.getpid()}.bat')
	assert resolve_wrapper_target(missing) == ''
}

fn test_resolve_wrapper_target_unwraps_bat_forwarding_to_exe() {
	base := os.join_path(os.temp_dir(), 'vls_wrapper_probe_${os.getpid()}')
	bin := os.join_path(base, '.bin')
	interop_test_must_mkdir_all(bin)
	defer {
		os.rmdir_all(base) or {}
	}
	target := os.join_path(base, 'v.exe')
	interop_test_must_write_file(target, '')
	wrapper := os.join_path(bin, 'v.bat')
	interop_test_must_write_file(wrapper, '@echo off\n"${target}" %*\n')
	assert resolve_wrapper_target(wrapper) == target
}

fn test_resolve_wrapper_target_ignores_bat_without_quoted_target() {
	base := os.join_path(os.temp_dir(), 'vls_wrapper_bare_${os.getpid()}')
	interop_test_must_mkdir_all(base)
	defer {
		os.rmdir_all(base) or {}
	}
	wrapper := os.join_path(base, 'v.bat')
	interop_test_must_write_file(wrapper, '@echo off\nv.exe %*\n')
	assert resolve_wrapper_target(wrapper) == ''
}

fn test_resolve_wrapper_target_ignores_wrapper_chain() {
	base := os.join_path(os.temp_dir(), 'vls_wrapper_chain_${os.getpid()}')
	interop_test_must_mkdir_all(base)
	defer {
		os.rmdir_all(base) or {}
	}
	inner := os.join_path(base, 'inner.bat')
	interop_test_must_write_file(inner, '@echo off\necho hi\n')
	outer := os.join_path(base, 'outer.bat')
	interop_test_must_write_file(outer, '@echo off\n"${inner}" %*\n')
	assert resolve_wrapper_target(outer) == ''
}

fn test_resolve_v_compiler_exe_unwraps_configured_wrapper() {
	old_command := os.getenv('VLS_V_COMMAND')
	defer {
		if old_command == '' {
			os.unsetenv('VLS_V_COMMAND')
		} else {
			os.setenv('VLS_V_COMMAND', old_command, true)
		}
	}
	base := os.join_path(os.temp_dir(), 'vls_wrapper_env_${os.getpid()}')
	bin := os.join_path(base, '.bin')
	interop_test_must_mkdir_all(bin)
	defer {
		os.rmdir_all(base) or {}
	}
	target := os.join_path(base, 'v.exe')
	interop_test_must_write_file(target, '')
	// A real V installation holds vlib next to the compiler; without it the
	// walk-up has no V home to find.
	interop_test_must_mkdir_all(os.join_path(base, 'vlib'))
	wrapper := os.join_path(bin, 'v.bat')
	interop_test_must_write_file(wrapper, '@echo off\n"${target}" %*\n')
	os.setenv('VLS_V_COMMAND', wrapper, true)
	assert resolve_v_compiler_exe() == target
	assert find_v_dir() == os.dir(os.real_path(target))
}

fn test_resolve_v_compiler_exe_falls_back_for_unknown_bare_name() {
	old_command := os.getenv('VLS_V_COMMAND')
	defer {
		if old_command == '' {
			os.unsetenv('VLS_V_COMMAND')
		} else {
			os.setenv('VLS_V_COMMAND', old_command, true)
		}
	}
	// A bare name with no PATH hit is kept as given so the missing-compiler
	// message still names what the user configured.
	bare := 'vls-no-such-compiler-${os.getpid()}'
	os.setenv('VLS_V_COMMAND', bare, true)
	assert resolve_v_compiler_exe() == bare
}

fn test_resolve_v_compiler_exe_resolves_bare_name_via_path() {
	old_command := os.getenv('VLS_V_COMMAND')
	old_path := os.getenv('PATH')
	defer {
		if old_command == '' {
			os.unsetenv('VLS_V_COMMAND')
		} else {
			os.setenv('VLS_V_COMMAND', old_command, true)
		}
		os.setenv('PATH', old_path, true)
	}
	base := os.join_path(os.temp_dir(), 'vls_bare_path_${os.getpid()}')
	interop_test_must_mkdir_all(base)
	defer {
		os.rmdir_all(base) or {}
	}
	$if windows {
		target := os.join_path(base, 'vls-probe-v.exe')
		interop_test_must_write_file(target, '')
		os.setenv('PATH', base + ';' + old_path, true)
		os.setenv('VLS_V_COMMAND', 'vls-probe-v', true)
		assert resolve_v_compiler_exe() == target
	} $else {
		target := os.join_path(base, 'vls-probe-v')
		interop_test_must_write_file(target, '#!/bin/sh\nexit 0\n')
		os.chmod(target, 0o755) or {}
		os.setenv('PATH', base + ':' + old_path, true)
		os.setenv('VLS_V_COMMAND', 'vls-probe-v', true)
		assert resolve_v_compiler_exe() == target
	}
}

fn test_resolve_v_compiler_exe_unwraps_bare_name_resolved_to_wrapper() {
	$if windows {
		old_command := os.getenv('VLS_V_COMMAND')
		old_path := os.getenv('PATH')
		defer {
			restore_v_command(old_command)
			os.setenv('PATH', old_path, true)
		}
		base := os.join_path(os.temp_dir(), 'vls_bare_wrapper_${os.getpid()}')
		bin := os.join_path(base, 'bin')
		interop_test_must_mkdir_all(bin)
		defer {
			os.rmdir_all(base) or {}
		}
		target := os.join_path(base, 'v.exe')
		interop_test_must_write_file(target, '')
		// A real V installation holds vlib next to the compiler; without it the
		// walk-up has no V home to find.
		interop_test_must_mkdir_all(os.join_path(base, 'vlib'))
		wrapper := os.join_path(bin, 'vls-probe-v.bat')
		interop_test_must_write_file(wrapper, '@echo off\n"${target}" %*\n')
		os.setenv('PATH', bin + ';' + old_path, true)
		os.setenv('VLS_V_COMMAND', 'vls-probe-v', true)
		// A bare configured name names an executable, so PATH may resolve it to
		// a launcher shim. It must be unwrapped like any other wrapper, or the
		// batch file is spawned and the shim's ancestors are searched for vlib.
		resolved := resolve_v_compiler_exe()
		assert resolved == target, 'bare configured name resolved to wrapper `${resolved}`, want `${target}`'
		assert find_v_dir() == os.dir(os.real_path(target))
	}
}

fn test_normalize_compiler_path_keeps_existing_file() {
	base := os.join_path(os.temp_dir(), 'vls_normalize_${os.getpid()}')
	interop_test_must_mkdir_all(base)
	defer {
		os.rmdir_all(base) or {}
	}
	target := os.join_path(base, 'v')
	interop_test_must_write_file(target, '')
	assert normalize_compiler_path(target) == target
	assert normalize_compiler_path('v') == 'v'
	assert normalize_compiler_path('/nonexistent/vls-v') == '/nonexistent/vls-v'
}

fn test_normalize_compiler_path_appends_exe_sibling_on_windows() {
	$if windows {
		base := os.join_path(os.temp_dir(), 'vls_normalize_exe_${os.getpid()}')
		interop_test_must_mkdir_all(base)
		defer {
			os.rmdir_all(base) or {}
		}
		with_exe := os.join_path(base, 'v.exe')
		interop_test_must_write_file(with_exe, '')
		bare := os.join_path(base, 'v')
		assert normalize_compiler_path(bare) == with_exe
		assert normalize_compiler_path(with_exe) == with_exe
	}
}

fn test_vls_cache_dir_respects_override() {
	old := os.getenv('VLS_DIAG_CACHE_DIR')
	defer {
		if old == '' {
			os.unsetenv('VLS_DIAG_CACHE_DIR')
		} else {
			os.setenv('VLS_DIAG_CACHE_DIR', old, true)
		}
	}
	os.setenv('VLS_DIAG_CACHE_DIR', os.join_path(os.temp_dir(), 'vls-cache-override'), true)
	assert diag_cache_base_dir() == os.getenv('VLS_DIAG_CACHE_DIR')
}

fn test_vls_cache_dir_default_layout() {
	old := os.getenv('VLS_DIAG_CACHE_DIR')
	defer {
		if old == '' {
			os.unsetenv('VLS_DIAG_CACHE_DIR')
		} else {
			os.setenv('VLS_DIAG_CACHE_DIR', old, true)
		}
	}
	os.unsetenv('VLS_DIAG_CACHE_DIR')
	base := diag_cache_base_dir()
	assert base.ends_with(os.join_path('vls', 'check-diag')), 'default cache is <vls>/check-diag, got ${base}'
	$if windows {
		assert base.contains('vls'), 'windows cache names vls, got ${base}'
	} $else $if macos {
		home := os.home_dir().trim_space()
		if home != '' {
			assert base == os.join_path(home, 'Library', 'Caches', 'vls', 'check-diag'), 'macos cache is ~/Library/Caches/vls, got ${base}'
		}
	} $else {
		assert base.contains(os.join_path('vls', 'check-diag')), 'unix cache names vls/check-diag, got ${base}'
	}
}

// --- uri_to_path tests ---

fn test_uri_to_path_unix_style() {
	// Standard Unix path
	assert uri_to_path('file:///home/user/project/main.v') == '/home/user/project/main.v'
	assert uri_to_path('file:///tmp/test.v') == '/tmp/test.v'
	assert uri_to_path('file:///root/vls/handlers.v') == '/root/vls/handlers.v'
}

fn test_uri_to_path_windows_style() {
	// Windows path with drive letter
	result := uri_to_path('file:///C:/Users/test/project/main.v')
	// On Unix systems, this should strip the leading slash before the drive letter
	assert result == 'C:/Users/test/project/main.v' || result == '/C:/Users/test/project/main.v'
}

fn test_uri_to_path_with_file_prefix() {
	// Both file:// and file:/// prefixes should work
	result1 := uri_to_path('file:///path/to/file.v')
	result2 := uri_to_path('file://path/to/file.v')
	// file:// removes 7 characters, leaving /path/to/file.v or path/to/file.v
	assert result1.contains('file.v')
	assert result2.contains('file.v')
}

fn test_uri_to_path_no_prefix() {
	// If no file:// prefix, should return as-is
	assert uri_to_path('/home/user/test.v') == '/home/user/test.v'
	assert uri_to_path('relative/path.v') == 'relative/path.v'
}

fn test_uri_to_path_special_characters() {
	// Percent-encoded spaces must be decoded to real spaces (P0-10).
	result := uri_to_path('file:///home/user/my%20project/test.v')
	assert result == '/home/user/my project/test.v'
}

fn test_uri_to_path_percent_encoded_hash_and_percent() {
	// %23 -> '#', %25 -> '%' must round back to the literal characters.
	assert uri_to_path('file:///home/user/a%23b.v') == '/home/user/a#b.v'
	assert uri_to_path('file:///home/user/100%25.v') == '/home/user/100%.v'
}

fn test_uri_to_path_localhost_authority_is_local() {
	// A `localhost` authority denotes the local machine (RFC 8089), so the path
	// must resolve to the local file, not a //localhost/... UNC-style path.
	assert uri_to_path('file://localhost/tmp/main.v') == '/tmp/main.v'
	assert uri_to_path('file://LOCALHOST/tmp/main.v') == '/tmp/main.v'
	// A genuine remote authority is still preserved as a UNC path.
	assert uri_to_path('file://server/share/main.v') == '//server/share/main.v'
}

fn test_uri_to_path_drops_fragment_and_query() {
	assert uri_to_path('file:///home/user/test.v#L10') == '/home/user/test.v'
	assert uri_to_path('file:///home/user/test.v?rev=2') == '/home/user/test.v'
}

fn test_uri_path_roundtrip_with_spaces_and_hash() {
	for original in ['/home/user/my project/a#b.v', '/tmp/weird %name%.v', '/a/plus+file.v'] {
		uri := path_to_uri(original)
		// The URI must not contain a raw space.
		assert !uri.contains(' ')
		assert uri_to_path(uri) == original
	}
}

fn test_path_to_uri_encodes_space() {
	assert path_to_uri('/home/user/my project/a.v') == 'file:///home/user/my%20project/a.v'
}

fn test_uri_to_path_empty_string() {
	result := uri_to_path('')
	assert result == ''
}

fn test_uri_to_path_root() {
	result := uri_to_path('file:///')
	assert result == '/' || result == ''
}

fn test_uri_to_path_nested_deep() {
	result := uri_to_path('file:///a/b/c/d/e/f/g/h/i/j/file.v')
	assert result == '/a/b/c/d/e/f/g/h/i/j/file.v'
}

fn test_uri_to_path_with_dots() {
	result := uri_to_path('file:///path/./to/../file.v')
	assert result == '/path/./to/../file.v'
}

fn test_path_is_within_with_case_accepts_windows_case_differences() {
	assert path_is_within_with_case('c:/repo/src/main.v', 'C:/Repo', true)
	assert path_is_within_with_case('//server/share/FILE.v', '//SERVER/SHARE', true)
	assert !path_is_within_with_case('c:/repository/main.v', 'C:/Repo', true)
	assert !path_is_within_with_case('c:/repo/src/main.v', 'C:/Repo', false)
	relative := path_relative_to_with_case('c:/repo/src/Main.v', 'C:/Repo', true) or {
		assert false, 'expected a relative Windows path'
		return
	}
	assert relative == 'src/Main.v'
}

fn test_normalize_overlay_path_before_windows_containment_checks() {
	path := normalize_overlay_path_with_windows_rules(r'C:\Users\Alex\project\src\main.v', true)
	root := normalize_overlay_path_with_windows_rules(r'c:\users\alex\project', true)
	assert path == 'C:/Users/Alex/project/src/main.v'
	assert root == 'c:/users/alex/project'
	assert path_is_within_with_case(path, root, true)
	relative := path_relative_to_with_case(path, root, true) or {
		assert false, 'expected normalized Windows path to remain inside the project'
		return
	}
	assert relative == 'src/main.v'
}

fn test_normalize_overlay_path_preserves_posix_backslashes() {
	path := r'/tmp/project\name/main.v'
	assert normalize_overlay_path_with_windows_rules(path, false) == path
	$if !windows {
		assert normalize_overlay_path(path) == path
	}
}

fn test_source_path_from_overlay_normalizes_windows_relative_join() {
	overlay := CompilationOverlay{
		source_display_root: r'C:\repo'
		temp_root:           r'C:\temp\overlay'
		temp_work_dir:       r'C:\temp\overlay\src'
	}
	mapped := source_path_from_overlay_with_windows_rules('./main.v', overlay, true, '')
	assert mapped == 'C:/repo/src/main.v'
}

fn test_overlay_relative_path_prefers_nested_symlink_layout() {
	temp_dir := os.join_path(os.temp_dir(), 'vls_overlay_relative_symlink_${os.getpid()}_${time.now().unix_nano()}')
	defer {
		os.rmdir_all(temp_dir) or {}
	}
	project_dir := os.join_path(temp_dir, 'project')
	shared_src := os.join_path(temp_dir, 'shared', 'src')
	lexical_src := os.join_path(project_dir, 'src')
	interop_test_must_mkdir_all(project_dir)
	interop_test_must_mkdir_all(shared_src)
	os.symlink(shared_src, lexical_src) or { return }

	lexical_file := os.join_path(lexical_src, 'main.v')
	relative := overlay_relative_path(lexical_file, project_dir) or {
		assert false, 'expected the lexical source path to remain inside the project'
		return
	}
	assert relative == 'src/main.v'
}

fn test_overlay_path_lists_can_use_windows_case_rules() {
	tracked_paths := ['Src/Main.v']
	assert overlay_path_in_with_case('src/main.v', tracked_paths, true)
	assert overlay_path_has_descendant_with_case('src', tracked_paths, true)
	assert !overlay_path_in_with_case('src/main.v', tracked_paths, false)
	assert !overlay_path_has_descendant_with_case('src', tracked_paths, false)
}

fn test_path_to_uri_keeps_the_authority_of_a_unc_path() {
	// An editor opens a file on a Windows network share as `file://server/...`,
	// and `uri_to_path` already resolves that authority to a `//server/share/...`
	// UNC path. Re-encoding that path must reproduce the same URI, because VLS
	// keys open buffers, the index, and every published diagnostic by URI.
	assert uri_to_path('file://server/share/proj/main.v') == '//server/share/proj/main.v'
	assert path_to_uri('//server/share/proj/main.v') == 'file://server/share/proj/main.v'
	assert path_to_uri(uri_to_path('file://server/share/proj/main.v')) == 'file://server/share/proj/main.v'
	// The share is the authority, not the first path segment: four slashes put it
	// in the path and produce a URI no client will match.
	assert !path_to_uri('//server/share/proj/main.v').starts_with('file:////')
	// Characters that need escaping still are, and the round trip holds.
	assert path_to_uri('//server/share/my project/main.v') == 'file://server/share/my%20project/main.v'
	assert uri_to_path(path_to_uri('//server/share/my project/main.v')) == '//server/share/my project/main.v'
	// A single leading slash stays an ordinary local path, so POSIX paths and
	// Windows drive paths are unaffected.
	assert path_to_uri('/home/user/project/main.v') == 'file:///home/user/project/main.v'
	assert path_to_uri('C:/Users/me/main.v') == 'file:///C:/Users/me/main.v'
}

// --- path_to_uri tests ---

fn test_path_to_uri_unix() {
	result := path_to_uri('/home/user/project/main.v')
	assert result == 'file:///home/user/project/main.v'
}

fn test_path_to_uri_relative() {
	// Relative paths should get file:/// prefix
	result := path_to_uri('project/main.v')
	assert result == 'file:///project/main.v'
}

fn test_path_to_uri_with_backslashes() {
	// On POSIX a backslash is a valid, literal filename character. It must be
	// percent-encoded in the URI (never left raw) and must round-trip exactly.
	// Windows treats the same bytes as path separators and normalizes them.
	original := '/home/user\\project\\main.v'
	result := path_to_uri(original)
	assert !result.contains('\\')
	$if windows {
		assert uri_to_path(result) == original.replace('\\', '/')
	} $else {
		assert uri_to_path(result) == original
	}
}

fn test_path_to_uri_empty() {
	result := path_to_uri('')
	assert result == 'file:///'
}

fn test_path_to_uri_single_file() {
	result := path_to_uri('file.v')
	assert result == 'file:///file.v'
}

fn test_path_to_uri_current_dir() {
	result := path_to_uri('./file.v')
	assert result.contains('file.v')
}

fn test_path_to_uri_parent_dir() {
	result := path_to_uri('../file.v')
	assert result.contains('file.v')
}

fn test_compiler_location_reuses_equivalent_open_uri() {
	temp_dir := os.join_path(os.temp_dir(), 'vls_compiler_location_${os.getpid()}')
	interop_test_must_mkdir_all(temp_dir)
	defer {
		os.rmdir_all(temp_dir) or {}
	}
	path := os.join_path(temp_dir, 'main.v')
	interop_test_must_write_file(path, 'aaaa target\n')
	canonical_uri := path_to_uri(path)
	open_uri := canonical_uri.replace_once('file:///', 'file://localhost/')
	mut app := &App{
		open_files:        map[string]string{}
		position_encoding: .utf16
	}
	app.open_files[open_uri] = '🚀 target\n'

	location := app.compiler_location(path, 0, 5)

	assert location.uri == open_uri
	assert location.range.start.char == 3
	assert location.range.end.char == 3

	app.position_encoding = .utf32
	location_utf32 := app.compiler_location(path, 0, 5)
	assert location_utf32.uri == open_uri
	assert location_utf32.range.start.char == 2
}

// --- Round-trip conversion tests ---

fn test_path_uri_roundtrip() {
	// Test roundtrip conversion
	original := '/home/user/project/test.v'
	uri := path_to_uri(original)
	back := uri_to_path(uri)
	assert back == original
}

fn test_path_uri_roundtrip_multiple() {
	paths := [
		'/home/user/test.v',
		'/tmp/file.v',
		'/root/vls/main.v',
		'/a/b/c/d.v',
	]

	for path in paths {
		uri := path_to_uri(path)
		back := uri_to_path(uri)
		assert back == path
	}
}

fn test_make_singlefile_temp_path_uses_given_root() {
	temp_root := os.join_path(os.temp_dir(), 'vls_interop_temp_root')
	path := make_singlefile_temp_path(temp_root, '/tmp/example.v', 'check')
	assert path.starts_with(temp_root)
	assert path.ends_with('.v')
	assert path.contains('vls_check_')
}

fn test_make_singlefile_temp_path_has_unique_tag_for_purpose() {
	root := os.temp_dir()
	path_a := make_singlefile_temp_path(root, '/tmp/example.v', 'lineinfo')
	path_b := make_singlefile_temp_path(root, '/tmp/example.v', 'check')
	assert path_a != path_b
}

fn test_make_singlefile_temp_path_avoids_test_suffix_regression() {
	root := os.temp_dir()
	path := make_singlefile_temp_path(root, '/tmp/test.v', 'check')
	assert !path.ends_with('_test.v')
	assert path.ends_with('.v')
}

fn test_cleanup_compilation_temp_removes_singlefile_path() {
	tmppath := os.join_path(os.temp_dir(), 'vls_cleanup_single_${os.getpid()}_${time.now().unix_nano()}.v')
	interop_test_must_write_file(tmppath, 'module main\n')
	assert os.exists(tmppath)
	cleanup_compilation_temp('', tmppath)
	assert !os.exists(tmppath)
}

fn test_cleanup_compilation_temp_removes_project_dir() {
	project_dir := os.join_path(os.temp_dir(), 'vls_cleanup_project_${os.getpid()}_${time.now().unix_nano()}')
	interop_test_must_mkdir_all(project_dir)
	interop_test_must_write_file(os.join_path(project_dir, 'main.v'), 'module main\n')
	assert os.exists(project_dir)
	cleanup_compilation_temp(project_dir, '')
	assert !os.exists(project_dir)
}

// Compiler invocation is now argv-based (no shell). These tests assert that
// filenames — including ones containing shell metacharacters — are passed as
// single, literal argument-vector elements, so command injection is impossible.

fn test_build_v_check_args_single_passes_path_literally() {
	args := build_v_check_args_single('/tmp/a b/test.v', false)
	// Exact equality also guards against extra compiler-selection arguments.
	assert args == ['-check', '-nocolor', '/tmp/a b/test.v']
	assert '-vls-mode' !in args
	assert '-json-errors' !in args
	// The compiler emits warnings by default; no `-w` here.
	assert '-w' !in args
}

fn test_build_v_check_args_multifile_uses_plain_flags() {
	args := build_v_check_args_multifile(false)
	assert args == ['-check', '-nocolor', '.']
	assert '-vls-mode' !in args
	assert '-json-errors' !in args
	assert '-w' !in args
}

fn test_build_v_check_args_use_shared_for_library_modules() {
	single_args := build_v_check_args_single('/tmp/library.v', true)
	assert single_args == ['-shared', '-check', '-nocolor', '/tmp/library.v']

	multifile_args := build_v_check_args_multifile(true)
	assert multifile_args == ['-shared', '-check', '-nocolor', '.']
}

fn test_build_v_check_args_single_no_shell_injection() {
	// A path containing command substitution must remain one literal argv element.
	malicious := '/tmp/\$(touch /tmp/pwned)/x.v'
	args := build_v_check_args_single(malicious, false)
	assert malicious in args
	// The dangerous text is never split or interpreted; it is exactly one element.
	mut count := 0
	for a in args {
		if a == malicious {
			count++
		}
	}
	assert count == 1
}

fn test_build_v_fmt_args_passes_temp_file_literally() {
	args := build_v_fmt_args('/tmp/fmt file.v')
	assert args == ['fmt', '-inprocess', '-w', '/tmp/fmt file.v']
}

fn test_build_v_run_args_targets_containing_module() {
	assert build_v_run_args() == ['-nocolor', 'run', '.']
	assert build_v_run_compile_args('/tmp/code lens program') == [
		'-nocolor',
		'-o',
		'/tmp/code lens program',
		'.',
	]
}

fn test_build_v_test_args_selects_one_test_without_a_shell() {
	file_path := '/tmp/file with spaces_test.v'
	args := build_v_test_args(file_path, 'test_one')
	assert args == ['-nocolor', 'test', file_path, '-run-only', 'test_one']
	assert build_v_test_args(file_path, '') == ['-nocolor', 'test', file_path]
	assert build_v_test_compile_args(file_path, 'test_one', '/tmp/test program') == [
		'-nocolor',
		'-skip-running',
		'-o',
		'/tmp/test program',
		file_path,
		'-run-only',
		'test_one',
	]
}

fn test_build_v_line_info_args_single_embeds_line_info() {
	args := build_v_line_info_args_single('/tmp/a.v', '10:gd^5', '/tmp/a.v')
	assert '/tmp/a.v:10:gd^5' in args
	assert '-line-info' in args
	assert '-json-errors' !in args
	assert '-vls-mode' in args
}

fn test_compiler_rejects_line_info_detects_a_v_without_the_v1_checker() {
	// V prints exactly this and exits before doing any work.
	assert compiler_rejects_line_info('unknown option `-vls-mode`')
	assert compiler_rejects_line_info('unknown option `-line-info`')
	assert compiler_rejects_line_info('Unknown argument `-line-info`')
	assert compiler_rejects_line_info('unknown option `-json-errors`')
	// A compiler that understands the options answers with its payload instead.
	assert !compiler_rejects_line_info('{"contents":{"kind":"markdown","value":"fn f()"}}')
	assert !compiler_rejects_line_info('')
	assert !compiler_rejects_line_info('unknown option `-nosuch`')
	// A refusal is only recognized as a whole line, so a diagnostic that merely
	// quotes the message cannot disable compiler-backed lookups for the session.
	assert !compiler_rejects_line_info('a.v:1:1: error: unknown option `-vls-mode` in flag list')
	assert compiler_rejects_any_option('unknown option `-nosuchflag`', ['-nosuchflag'])
	assert !compiler_rejects_any_option('unknown option `-vls-mode`', ['-nosuchflag'])
}

fn test_compiler_refused_and_stopped_separates_a_dead_end_from_a_recovery() {
	// A launcher with no answer prints its refusal and exits.
	assert compiler_refused_and_stopped('unknown option `-vls-mode`')
	assert compiler_refused_and_stopped('unknown option `-vls-mode`\n\n')
	assert compiler_refused_and_stopped('Unknown argument `-line-info`')
	// One that reruns the request against a compatibility compiler says more,
	// even when that rerun finds nothing to report.
	assert !compiler_refused_and_stopped('unknown option `-vls-mode`\nV compilation failed (compiler_error); retrying with `/v1_fallback`.')
	assert !compiler_refused_and_stopped('unknown option `-vls-mode`\nV compilation failed (compiler_error); retrying with `/v1_fallback`.\n./main.v:3:7')
	// An invocation that was never refused is not a dead end either.
	assert !compiler_refused_and_stopped('')
	assert !compiler_refused_and_stopped('./main.v:3:7')
}

fn test_compiler_lacks_compatibility_compiler_detects_every_launcher_refusal() {
	// These are the single-line refusals `ensure_v1_fallback` prints in the V
	// launcher, verbatim. None of them is an "unknown option" line, so before
	// this was recognized VLS never retired the lookups and never said anything.
	assert compiler_lacks_compatibility_compiler('`-vls-mode` requires the compatibility compiler, but no usable V 0.5.2 fallback was found and make is unavailable. Install make, then run `make v1` in `C:\\Users\\me\\v`.')
	// vlang/v#29369 rewrote the tail of that refusal: the hint after "make is
	// unavailable" is now platform specific, and the sentence is split. Detection
	// keys on "requires the compatibility compiler", so both spellings must retire
	// the lookups, and this test has to hold either side of that change.
	assert compiler_lacks_compatibility_compiler('`-vls-mode` requires the compatibility compiler, but no usable V 0.5.2 fallback was found and make is unavailable. On Windows, install GNU make in MSYS2 (`make` or `mingw32-make`) and put its tools, including `sh`, on PATH. Then run `make v1` in `C:\\Users\\me\\v`.')
	assert compiler_lacks_compatibility_compiler('`-vls-mode` requires the compatibility compiler, but the V source tree could not be found. Run `make v1` in the V source directory.')
	assert compiler_lacks_compatibility_compiler('`make v1` failed with exit code 2. Run it manually in `/home/me/v` for more details.')
	assert compiler_lacks_compatibility_compiler('`make v1` completed without installing a usable V 0.5.2 fallback at `/home/me/.cache/v1_fallback`.')
	// A launcher that recovers on its own only announces the fallback before
	// rerunning, then answers. Retiring the lookups on that would cost the
	// session every compiler-backed hover, signature, and receiver definition.
	assert !compiler_lacks_compatibility_compiler('unknown option `-vls-mode`')
	assert !compiler_lacks_compatibility_compiler('unknown option `-vls-mode`\nV compilation failed (compiler_error); retrying with `/v1_fallback`.')
	assert !compiler_lacks_compatibility_compiler('`-vls-mode` requires the compatibility compiler, but no usable V 0.5.2 fallback was found; running `make v1` now...\n{"contents":{"kind":"markdown","value":"fn f()"}}')
	// Starting an automatic fallback build does not mean that it succeeds.
	building := '`-vls-mode` requires the compatibility compiler, but no usable V 0.5.2 fallback was found; running `make v1` now...\n'
	assert compiler_lacks_compatibility_compiler(building + '`make v1` failed with exit code 2. Run it manually in `/v` for more details.')
	assert compiler_lacks_compatibility_compiler(building + '`make v1` completed without installing a usable V 0.5.2 fallback at `/v1_fallback`.')
	// A working compiler's payload, an ordinary diagnostic, and empty output.
	assert !compiler_lacks_compatibility_compiler('{"contents":{"kind":"markdown","value":"fn f()"}}')
	assert !compiler_lacks_compatibility_compiler('./main.v:3:7: error: unknown option')
	assert !compiler_lacks_compatibility_compiler('')
}

// A launcher that understands `-vls-mode` but cannot reach the compatibility
// compiler that implements it, and stops there. Its refusal is not an "unknown
// option" line, which is what made it invisible to the dead-end check.
const no_compat_compiler_launcher_stub = r'#!/bin/sh
echo "\`-vls-mode\` requires the compatibility compiler, but no usable V 0.5.2 fallback was found and make is unavailable. Install make, then run \`make v1\` in \`/v\`." >&2
exit 1
'

fn test_run_v_line_info_retires_lookups_when_the_compatibility_compiler_is_missing() {
	$if windows {
		// The stand-in launcher is a POSIX shell script.
		return
	}
	previous := os.getenv('VLS_V_COMMAND')
	mut app, uri, root := line_info_stub_app('vls_no_compat_compiler', no_compat_compiler_launcher_stub)
	defer {
		restore_v_command(previous)
		os.rmdir_all(root) or {}
	}

	assert app.run_v_line_info(.hover, uri, '6:hv^4') == ResponseResult('null')
	assert app.line_info_mode == .missing
}

// A launcher that answers `-line-info` with the plain argument vector: any
// extra compiler-selection argument makes it refuse the request.
const plain_line_info_launcher_stub = r'#!/bin/sh
if [ "$#" -gt 7 ]; then
  echo "unexpected extra compiler arguments: $*" >&2
  exit 1
fi
case " $* " in
  *hv^4*) echo "{\"contents\":{\"kind\":\"markdown\",\"value\":\"fn helper()\"}}" ;;
esac
'

fn test_run_v_line_info_sends_plain_arguments() {
	$if windows {
		return
	}
	previous := os.getenv('VLS_V_COMMAND')
	mut app, uri, root := line_info_stub_app('vls_plain_arguments', plain_line_info_launcher_stub)
	defer {
		restore_v_command(previous)
		os.rmdir_all(root) or {}
	}
	app.capture_output = true

	for _ in 0 .. 2 {
		hover := app.run_v_line_info(.hover, uri, '6:hv^4')
		assert !app.line_info_unavailable, 'a direct compiler keeps line-info available'
		assert hover is Hover
		if hover is Hover {
			assert hover.contents.value.contains('fn helper()')
		}
	}
	assert app.captured_output.len == 0
}

const failed_compatibility_build_launcher_stub = r'#!/bin/sh
echo "\`-vls-mode\` requires the compatibility compiler, but no usable V 0.5.2 fallback was found; running \`make v1\` now..." >&2
echo "\`make v1\` failed with exit code 2. Run it manually in \`/v\` for more details." >&2
exit 1
'

fn test_run_v_line_info_retires_lookups_after_automatic_compatibility_build_fails() {
	$if windows {
		return
	}
	previous := os.getenv('VLS_V_COMMAND')
	mut app, uri, root := line_info_stub_app('vls_failed_compatibility_build', failed_compatibility_build_launcher_stub)
	defer {
		restore_v_command(previous)
		os.rmdir_all(root) or {}
	}
	app.capture_output = true

	for _ in 0 .. 2 {
		result := app.run_v_line_info(.hover, uri, '6:hv^4')
		assert result == ResponseResult('null')
		assert app.line_info_unavailable
	}
	assert app.captured_output.len == 1
	assert app.captured_output[0].contains('window/showMessage')
}

fn test_report_missing_compatibility_compiler_names_the_repair() {
	// The editor otherwise shows a VLS that highlights code but answers nothing
	// for completion, hover, signature help, or go to definition, with no hint
	// that the compiler is the reason. Platform-independent: no stub compiler.
	mut app := App{
		capture_output: true
	}
	app.report_missing_compatibility_compiler()
	assert app.captured_output.len == 1
	assert app.captured_output[0].contains('window/showMessage')
	// Name the actual repair, not just the symptom.
	assert app.captured_output[0].contains('VLS_V_COMMAND')
	assert app.captured_output[0].contains('-vls-mode')
	assert app.captured_output[0].contains('type":2')
}

fn test_a_retired_lookup_never_reports_the_missing_compiler_again() {
	// Once the one-shot lookups are retired, the index answers subsequent
	// queries without spawning the compiler or sending another notice.
	previous := os.getenv('VLS_V_COMMAND')
	mut app := App{
		capture_output:        true
		line_info_unavailable: true
		open_files:            map[string]string{}
	}
	uri := 'file:///tmp/vls_retired_lookup.v'
	app.open_files[uri] = 'module main\n\n// greet writes a greeting.\nfn greet() {}\n\nfn main() {\n\tgreet()\n}\n'
	// A compiler that cannot be spawned at all: reaching it would fail loudly.
	os.setenv('VLS_V_COMMAND', os.join_path(os.temp_dir(), 'vls_no_such_compiler'), true)
	defer {
		restore_v_command(previous)
	}

	hover := app.run_v_line_info(.hover, uri, '7:hv^1')
	// Answered from the index, from the document's own vdoc comment.
	assert hover is Hover
	if hover is Hover {
		assert hover.contents.value.contains('greet writes a greeting.')
	}
	// Nothing was said to the client, and no compiler was launched.
	assert app.captured_output.len == 0
	assert app.line_info_unavailable
}

// line_info_stub_app writes `script` as an executable stand-in for `v`, points
// VLS_V_COMMAND at it, and returns an App plus the URI of a lone source file.
// The source sits in its own directory so the request takes the single-file
// path, and scratch files land elsewhere so they never become its siblings.
fn line_info_stub_app(name string, script string) (&App, string, string) {
	root := os.join_path(os.temp_dir(), '${name}_${os.getpid()}_${time.now().unix_nano()}')
	source_dir := os.join_path(root, 'src')
	interop_test_must_mkdir_all(os.join_path(root, 'bin'))
	interop_test_must_mkdir_all(source_dir)
	interop_test_must_mkdir_all(os.join_path(root, 'work'))
	stub := os.join_path(root, 'bin', 'v')
	interop_test_must_write_file(stub, script)
	os.chmod(stub, 0o755) or { assert false, 'Failed to chmod ${stub}: ${err}' }
	os.setenv('VLS_V_COMMAND', stub, true)
	source_file := os.join_path(source_dir, 'main.v')
	interop_test_must_write_file(source_file, 'module main\n\nfn helper() {}\n\nfn main() {\n\thelper()\n}\n')
	mut app := &App{
		temp_dir: os.join_path(root, 'work')
	}
	return app, path_to_uri(source_file), root
}

fn restore_v_command(previous string) {
	if previous == '' {
		os.unsetenv('VLS_V_COMMAND')
	} else {
		os.setenv('VLS_V_COMMAND', previous, true)
	}
}

// A launcher that announces a compatibility retry on every invocation but
// still answers `-line-info`. The standing refusal must not be read as proof
// that nothing here can serve line info.
const recovering_launcher_stub = r'#!/bin/sh
echo "unknown option \`-vls-mode\`" >&2
echo "V compilation failed (compiler_error); retrying with \`/v1_fallback\`." >&2
case " $* " in
	*hv^4*) echo "{\"contents\":{\"kind\":\"markdown\",\"value\":\"fn helper()\"}}" ;;
esac
'

// A launcher that refuses the line-info options and stops there.
const dead_end_launcher_stub = r'#!/bin/sh
echo "unknown option \`-vls-mode\`" >&2
exit 1
'

fn test_run_v_line_info_keeps_a_recovering_launcher_after_an_empty_lookup() {
	// Regression: an empty lookup used to be read together with the launcher's
	// standing refusal as proof that nothing serves `-line-info`, retiring
	// compiler-backed hover, signature help, and receiver definitions for the
	// rest of the session (PR #516 review, discussion_r3998999227).
	$if windows {
		// The stand-in launcher is a POSIX shell script.
		return
	}
	previous := os.getenv('VLS_V_COMMAND')
	mut app, uri, root := line_info_stub_app('vls_recovering_launcher', recovering_launcher_stub)
	defer {
		restore_v_command(previous)
		os.rmdir_all(root) or {}
	}

	// A hover past the end of the file resolves nothing, which is an ordinary
	// answer and not a reason to stop asking.
	assert app.run_v_line_info(.hover, uri, '9:hv^1') == ResponseResult('null')
	assert !app.line_info_unavailable

	// So the very next hover still reaches the launcher.
	hover := app.run_v_line_info(.hover, uri, '6:hv^4')
	assert !app.line_info_unavailable
	assert hover is Hover
	if hover is Hover {
		assert hover.contents.value.contains('fn helper()')
	}
}

fn test_run_v_line_info_retires_lookups_when_the_launcher_only_refuses() {
	// The other direction: a launcher that refuses and stops really has no
	// answer, so the session stops spawning a process per request.
	$if windows {
		return
	}
	previous := os.getenv('VLS_V_COMMAND')
	mut app, uri, root := line_info_stub_app('vls_dead_end_launcher', dead_end_launcher_stub)
	defer {
		restore_v_command(previous)
		os.rmdir_all(root) or {}
	}

	assert app.run_v_line_info(.hover, uri, '6:hv^4') == ResponseResult('null')
	assert app.line_info_mode == .missing
}

fn test_build_v_line_info_args_are_plain() {
	// Exact equality guards against extra compiler-selection arguments.
	assert build_v_line_info_args_single('/tmp/a.v', '10:gd^5', '/tmp/a.v') == [
		'-w',
		'-check',
		'-nocolor',
		'-vls-mode',
		'-line-info',
		'/tmp/a.v:10:gd^5',
		'/tmp/a.v',
	]
	assert build_v_line_info_args_multifile('a.v', '10:gd^5') == [
		'-w',
		'-check',
		'-nocolor',
		'-vls-mode',
		'-line-info',
		'a.v:10:gd^5',
		'.',
	]
}

fn test_line_info_unavailable_result_answers_hover_from_the_index() {
	// When no compiler can serve `-line-info`, hover still resolves the vdoc
	// comment, completion returns an augmentable empty list, and the remaining
	// methods report "nothing found" rather than an empty popup.
	mut app := App{}
	uri := 'file:///tmp/vls_line_info_unavailable.v'
	app.open_files[uri] = 'module main\n\n// greet writes a greeting.\nfn greet() {}\n\nfn main() {\n\tgreet()\n}\n'

	hover := app.line_info_unavailable_result(.hover, uri, '7:hv^1')
	assert hover is Hover
	if hover is Hover {
		assert hover.contents.value.contains('greet writes a greeting.')
	}
	// A cursor that is not on a symbol has no documentation to report.
	assert app.line_info_unavailable_result(.hover, uri, '5:hv^0') == ResponseResult('null')

	completion := app.line_info_unavailable_result(.completion, uri, '7:1')
	assert completion is []Detail
	if completion is []Detail {
		assert completion.len == 0
	}

	assert app.line_info_unavailable_result(.signature_help, uri, '7:fn^6') == ResponseResult('null')
	assert app.line_info_unavailable_result(.definition, uri, '7:gd^1') == ResponseResult('null')
}

fn test_normalize_v_line_info_output_ignores_launcher_notices() {
	signature := 'unknown option `-vls-mode`\n{"signatures":[],"activeSignature":0}'
	assert normalize_v_line_info_output(signature, .signature_help) == '{"signatures":[],"activeSignature":0}'
	definition := 'unknown option `-vls-mode`\n./main.v:3:7\n'
	assert normalize_v_line_info_output(definition, .definition) == './main.v:3:7'
	assert normalize_v_line_info_output('unknown option `-vls-mode`', .definition) == ''
}

fn test_parse_v_check_diagnostics_reads_v3_output() {
	output := '/tmp/main.v:4:7: error: undefined variable: `missing_name`
    2 |
    3 | fn main() {
    4 |     x := missing_name
      |          ~~~~~~~~~~~~
    5 | }
/tmp/main.v:8:3: warning: unused variable `value`
    8 |   value := 1
      |   ~~~~~
'
	diagnostics := parse_v_check_diagnostics(output, '')
	assert diagnostics.len == 2
	assert diagnostics[0] == JsonError{
		path:    '/tmp/main.v'
		message: 'undefined variable: `missing_name`'
		line_nr: 4
		col:     7
		len:     12
		level:   'error'
	}
	assert diagnostics[1].level == 'warning'
	assert diagnostics[1].line_nr == 8
	assert diagnostics[1].col == 3
	assert diagnostics[1].len == 5
}

fn test_parse_v_check_program_diagnostics_places_errors_without_a_position() {
	// Some errors are about the program rather than a place in it, as a module
	// imported under a name its files do not declare. V prints them without a
	// position; they are shown where they point: at the import and at the module
	// declaration of the files they name, else in the file that was checked.
	dir := os.join_path(os.vtmp_dir(), 'vls_program_errors_${os.getpid()}')
	os.rmdir_all(dir) or {}
	defer {
		os.rmdir_all(dir) or {}
	}
	interop_test_must_mkdir_all(os.join_path(dir, 'lib'))
	interop_test_must_write_file(os.join_path(dir, 'main.v'), 'module main\n\nimport lib\n\nfn main() {\n\tprintln(lib.valor())\n}\n')
	interop_test_must_write_file(os.join_path(dir, 'lib', 'lib.v'), 'module otro\n\npub fn valor() int {\n\treturn 1\n}\n')
	bad_module := 'bad module definition: ./main.v imports module "lib" but ./lib/lib.v is defined as module `otro`'
	output := 'error: ${bad_module}\nbuilder error: redefinition of function `main`\n'
	got := parse_v_check_program_diagnostics(output, dir, os.join_path(dir, 'main.v')).map('${os.file_name(it.path)}:${it.line_nr}:${it.col}:${it.len} ${it.level}: ${it.message}')
	assert got == [
		'main.v:3:1:10 error: ${bad_module}', // `import lib`
		'lib.v:1:1:11 error: ${bad_module}', // `module otro`
		'main.v:5:1:11 error: redefinition of function `main`', // `fn main() {`, the checked file
	], got.str()
}

fn test_a_redefinition_is_shown_on_each_declaration_it_names() {
	// V says without a position that a function is declared twice, then where
	// each declaration is: each one gets the error, and the line without a
	// position is not placed again on its own.
	output := 'builder error: redefinition of function `other`
/tmp/main.v:3:1: conflicting declaration: fn other(n int) int
    3 | fn other(n int) int {
      | ~~~~~~~~~~~~~~~~~~~
/tmp/main.v:7:1: conflicting declaration: fn other(n int) int
    7 | fn other(n int) int {
      | ~~~~~~~~~~~~~~~~~~~
'
	got := parse_v_check_diagnostics(output, '').map('${it.line_nr}:${it.col}:${it.len} ${it.level}: ${it.message}')
	assert got == ['3:1:19 error: redefinition of function `other`',
		'7:1:19 error: redefinition of function `other`'], got.str()
	assert parse_v_check_program_diagnostics(output, '/tmp', '/tmp/main.v') == []
}

fn test_parse_v_check_diagnostics_maps_v3_builder_error_to_error() {
	output := '/tmp/main.v:3:1: builder error: cannot import module "missing" (not found)
    3 | import missing
      | ~~~~~~~~~~~~~~
'
	diagnostics := parse_v_check_diagnostics(output, '')
	assert diagnostics == [JsonError{
		path:    '/tmp/main.v'
		message: 'cannot import module "missing" (not found)'
		line_nr: 3
		col:     1
		len:     14
		level:   'error'
	}]
}

fn test_parse_v_check_diagnostics_preserves_windows_drive_path() {
	header := r'C:\work\project\main.v:12:9: notice: deprecated declaration'
	diagnostics := parse_v_check_diagnostics(header, '')
	assert diagnostics.len == 1
	assert diagnostics[0].path == r'C:\work\project\main.v'
	assert diagnostics[0].line_nr == 12
	assert diagnostics[0].col == 9
	assert diagnostics[0].level == 'notice'
}

fn test_parse_v_check_diagnostics_preserves_severity_marker_in_posix_path() {
	header := '/tmp/project: error: fixtures/main.v:12:9: error: unknown identifier'
	diagnostics := parse_v_check_diagnostics(header, '')
	assert diagnostics.len == 1
	assert diagnostics[0].path == '/tmp/project: error: fixtures/main.v'
	assert diagnostics[0].message == 'unknown identifier'
	assert diagnostics[0].line_nr == 12
	assert diagnostics[0].col == 9
	assert diagnostics[0].level == 'error'
}

fn test_parse_v_check_diagnostics_chooses_rightmost_marker_across_severities() {
	header := '/tmp/foo:1:2: error: dir/main.v:12:9: warning: unused variable'
	diagnostics := parse_v_check_diagnostics(header, '')
	assert diagnostics.len == 1
	assert diagnostics[0].path == '/tmp/foo:1:2: error: dir/main.v'
	assert diagnostics[0].message == 'unused variable'
	assert diagnostics[0].line_nr == 12
	assert diagnostics[0].col == 9
	assert diagnostics[0].level == 'warning'
}

fn test_parse_v_check_diagnostics_preserves_severity_marker_in_message() {
	header := '/tmp/main.v:1:1: error: failed: error: detail'
	diagnostics := parse_v_check_diagnostics(header, '')
	assert diagnostics.len == 1
	assert diagnostics[0].path == '/tmp/main.v'
	assert diagnostics[0].message == 'failed: error: detail'
	assert diagnostics[0].line_nr == 1
	assert diagnostics[0].col == 1
	assert diagnostics[0].level == 'error'
}

fn test_parse_v_check_diagnostics_rejects_header_marker_in_message() {
	temp_dir := os.join_path(os.temp_dir(), 'vls_diagnostic_source_${os.getpid()}_${time.now().unix_nano()}')
	interop_test_must_mkdir_all(temp_dir)
	defer {
		os.rmdir_all(temp_dir) or {}
	}
	source_path := os.join_path(temp_dir, 'main.v')
	interop_test_must_write_file(source_path, 'module main\n')
	header := '${source_path}:1:1: error: failed at foo.v:2:3: warning: detail'
	diagnostics := parse_v_check_diagnostics(header, temp_dir)
	assert diagnostics.len == 1
	assert diagnostics[0].path == source_path
	assert diagnostics[0].message == 'failed at foo.v:2:3: warning: detail'
	assert diagnostics[0].line_nr == 1
	assert diagnostics[0].col == 1
	assert diagnostics[0].level == 'error'
}

fn test_parse_v_check_diagnostics_ignores_non_diagnostic_output() {
	output := 'V3 compatibility fallback disabled; requested reason: compiler_error
Use `v help build` for more information.
'
	assert parse_v_check_diagnostics(output, '').len == 0
}

fn test_cache_v_check_result_retries_failure_without_diagnostics() {
	mut app := App{}
	path := 'file:///tmp/main.v'
	app.diag_cache[path] = DiagCacheEntry{
		fingerprint: 'fp'
		errors:      []
	}
	app.cache_v_check_result(path, '', 'fp2', [], compiler_exit_timeout, 0)
	assert path !in app.diag_cache
}

fn test_cache_v_check_result_retries_timeout_with_partial_diagnostics() {
	mut app := App{}
	path := 'file:///tmp/main.v'
	app.diag_cache[path] = DiagCacheEntry{
		fingerprint: 'fp'
		errors:      []
	}
	partial_errors := [
		JsonError{
			path:    '/tmp/main.v'
			message: 'partial compiler output'
			line_nr: 1
			col:     1
			level:   'error'
		},
	]
	app.cache_v_check_result(path, '', 'fp2', partial_errors, compiler_exit_timeout, partial_errors.len)
	assert path !in app.diag_cache
}

fn test_cache_v_check_result_keeps_valid_clean_and_diagnostic_results() {
	mut app := App{}
	path := 'file:///tmp/main.v'
	app.cache_v_check_result(path, '', 'fp1', [], 0, 0)
	assert path in app.diag_cache
	assert app.diag_cache[path].errors.len == 0

	app.cache_v_check_result(path, '', 'fp2', [], 1, 1)
	assert path in app.diag_cache
	assert app.diag_cache[path].fingerprint == 'fp2'
}

// with_temp_diag_cache_dir points VLS_DIAG_CACHE_DIR at a fresh temp folder.
fn with_temp_diag_cache_dir(tag string) string {
	dir := os.join_path(os.temp_dir(), 'vls_diagcache_${tag}_${os.getpid()}_${time.now().unix_nano()}')
	interop_test_must_mkdir_all(dir)
	previous := os.getenv('VLS_DIAG_CACHE_DIR')
	os.setenv('VLS_DIAG_CACHE_DIR', dir, true)
	return previous
}

fn restore_diag_cache_dir(previous string) {
	if previous == '' {
		os.unsetenv('VLS_DIAG_CACHE_DIR')
	} else {
		os.setenv('VLS_DIAG_CACHE_DIR', previous, true)
	}
}

fn test_diag_code_sketch_drops_comments_and_keeps_lines_and_strings() {
	// The sketch is cache-key material: a comment's words must not reach it,
	// only its length (as blank bytes, so code columns around it do not move).
	// The newlines a comment held must reach it, because every line under them
	// moves with them.
	for content in [
		'x := 1 // note',
		'// leading\nfn main() {\n\t// inner\n\tprintln(1)\n}\n',
		'/* block\n   spans */\nx := 2\n',
	] {
		sketch := diag_code_sketch(content)
		assert sketch.count('\n') == content.count('\n'), 'the sketch of `${content}` keeps its lines'
	}
	assert !diag_code_sketch('// dropped\np := 1 // also\n').contains('dropped')
	assert !diag_code_sketch('/* gone */\np := 1\n').contains('gone')
	assert diag_code_sketch('/* gone */\np := 1\n').contains('p := 1')
	// A string's body is kept, so an interpolation inside one still counts.
	assert diag_code_sketch("s := 'a\${b}c' // note").contains('\${b}')
	// `*/` inside a string does not close a block comment.
	assert diag_code_sketch('x := "*/" /* real */\n').contains('"*/"')
	// Rewriting a comment's words with the same length changes nothing; the
	// blanked bytes are identical. Lengthening it moves the columns of the code
	// after it on the same line, so the sketch changes and the check re-runs
	// instead of reusing stale column positions.
	with_words := 'module main\n\nfn main() {\n\tprintln(1) // a note\n}\n'
	same_len := 'module main\n\nfn main() {\n\tprintln(1) // b note\n}\n'
	assert diag_code_sketch(with_words) == diag_code_sketch(same_len), 'a same-length comment edit changed the sketch'
	longer := 'module main\n\nfn main() {\n\tprintln(1) // a considerably longer note\n}\n'
	assert diag_code_sketch(with_words) != diag_code_sketch(longer), 'a longer comment on a code line was treated as free'
	before_code_short := '/*x*/ missing_fn()\n'
	before_code_long := '/*longer comment*/ missing_fn()\n'
	assert diag_code_sketch(before_code_short) != diag_code_sketch(before_code_long), 'a longer leading comment was treated as free'

	added := 'module main\n\n// a note\nfn main() {\n\tprintln(1)\n}\n'
	assert diag_code_sketch(with_words) != diag_code_sketch(added), 'a line added was treated as free'
}

fn test_diag_fingerprint_ignores_a_comment_edit_and_not_an_interpolation_one() {
	root := os.join_path(os.temp_dir(), 'vls_fpmask_${os.getpid()}_${time.now().unix_nano()}')
	interop_test_must_mkdir_all(root)
	main_file := os.join_path(root, 'main.v')
	uri := path_to_uri(main_file)
	base := "module main\n\nfn main() {\n\ts := 'a\${x}b' // note\n\tprintln(s)\n}\n"
	interop_test_must_write_file(main_file, base)
	mut app := App{
		open_files: {
			uri: base
		}
	}
	before := app.program_content_fingerprint(root)
	assert before == app.program_content_fingerprint(root), 'the fingerprint is deterministic'
	// Rewriting the words of a comment with the same length moves no columns,
	// so the fingerprint is unchanged and the cached answer is reused.
	commented := base.replace('// note', '// moto')
	assert commented != base
	assert commented.count('\n') == base.count('\n')
	mut with_comment := App{
		open_files: {
			uri: commented
		}
	}
	assert with_comment.program_content_fingerprint(root) == before, 'a comment edit changed the fingerprint'
	// Lengthening the comment moves the columns after it, so the fingerprint
	// changes and the check re-runs instead of reusing stale positions.
	mut with_longer := App{
		open_files: {
			uri: base.replace('// note', '// a much longer note about the same line')
		}
	}
	assert with_longer.program_content_fingerprint(root) != before, 'a longer comment on a code line was treated as free'
	// Editing inside an interpolation is editing code, and must not be free.
	interpolated := base.replace('x}b', 'bad_fn()}b')
	assert interpolated != base
	mut with_interpolation := App{
		open_files: {
			uri: interpolated
		}
	}
	assert with_interpolation.program_content_fingerprint(root) != before, 'an edit inside an interpolation was treated as free'
	os.rmdir_all(root) or {}
}

fn test_program_content_fingerprint_tracks_buffers_and_siblings() {
	root := os.join_path(os.temp_dir(), 'vls_fp_${os.getpid()}_${time.now().unix_nano()}')
	interop_test_must_mkdir_all(root)
	main_file := os.join_path(root, 'main.v')
	other_file := os.join_path(root, 'other.v')
	interop_test_must_write_file(main_file, 'module main\n\nfn main() {}\n')
	interop_test_must_write_file(other_file, 'module main\n\nfn helper() {}\n')
	main_uri := path_to_uri(main_file)
	mut app := App{
		open_files: {
			main_uri: 'module main\n\nfn main() {}\n'
		}
	}
	// Deterministic for an unchanged state, buffers included.
	before := app.program_content_fingerprint(root)
	assert before == app.program_content_fingerprint(root)
	// An unsaved buffer change alters it without touching disk.
	mut changed := App{
		open_files: {
			main_uri: 'module main\n\nfn main() {\n\tprintln(1)\n}\n'
		}
	}
	assert changed.program_content_fingerprint(root) != before
	// So does a sibling changing on disk.
	interop_test_must_write_file(other_file, 'module main\n\nfn helper() int {\n\treturn 2\n}\n')
	assert app.program_content_fingerprint(root) != before
	os.rmdir_all(root) or {}
}

// A new file that was never saved is not on disk, so the walk cannot see it:
// without the open buffers the fingerprint would stay unchanged across edits
// and a check would reuse diagnostics for older code.
fn test_program_content_fingerprint_tracks_a_new_unsaved_file() {
	root := os.join_path(os.temp_dir(), 'vls_fpnew_${os.getpid()}_${time.now().unix_nano()}')
	interop_test_must_mkdir_all(root)
	defer {
		os.rmdir_all(root) or {}
	}
	interop_test_must_write_file(os.join_path(root, 'main.v'), 'module main\n\nfn main() {}\n')
	new_file := os.join_path(root, 'new.v')
	new_uri := path_to_uri(new_file)
	mut app := App{
		open_files: {
			new_uri: 'module main\n\nfn added() int {\n\treturn 1\n}\n'
		}
	}
	first := app.program_content_fingerprint(root)
	assert first == app.program_content_fingerprint(root), 'an unchanged unsaved buffer is stable'
	app.open_files[new_uri] = 'module main\n\nfn added() int {\n\treturn 2\n}\n'
	assert app.program_content_fingerprint(root) != first, 'editing a new unsaved file twice changes the fingerprint'
}

fn test_program_content_fingerprint_reuses_the_listing_and_the_hashes() {
	// The listing and the content hashes are memoised between edits; the same
	// bytes must give the same fingerprint, and a new file must change it.
	root := os.join_path(os.temp_dir(), 'vls_fpmemo_${os.getpid()}_${time.now().unix_nano()}')
	interop_test_must_mkdir_all(root)
	defer {
		os.rmdir_all(root) or {}
	}
	for i in 0 .. 4 {
		interop_test_must_write_file(os.join_path(root, 'f${i}.v'), 'module m${i}\n\nfn f${i}() {}\n')
	}
	mut app := App{}
	first := app.program_content_fingerprint(root)
	// A second call within the TTL reuses the listing and the hashes: identical.
	assert app.program_content_fingerprint(root) == first
	// The listing cache really holds: dropping it must not change the answer.
	app.forget_project_files()
	assert app.program_content_fingerprint(root) == first
	// A file appearing changes it the way production learns about it: a
	// create watcher event, or the file being opened (on_did_open drops the
	// listing for exactly this reason). Without that, a listing memo would
	// hide a new file for its TTL.
	interop_test_must_write_file(os.join_path(root, 'added.v'), 'module added\n\nfn added() {}\n')
	assert app.program_content_fingerprint(root) == first, 'the memo still hides the new file'
	app.forget_project_files()
	assert app.program_content_fingerprint(root) != first, 'a new file must change the fingerprint'
}

fn test_program_content_fingerprint_drops_the_listing_on_create_and_delete() {
	root := os.join_path(os.temp_dir(), 'vls_fpdrop_${os.getpid()}_${time.now().unix_nano()}')
	interop_test_must_mkdir_all(root)
	defer {
		os.rmdir_all(root) or {}
	}
	interop_test_must_write_file(os.join_path(root, 'main.v'), 'module main\n\nfn main() {}\n')
	mut app := App{}
	assert app.program_content_fingerprint(root) != ''
	assert root in app.file_list_cache
	app.forget_project_files()
	assert app.file_list_cache.len == 0
}

fn test_program_content_fingerprint_keeps_other_roots_listing_on_create() {
	root_a := os.join_path(os.temp_dir(), 'vls_fpscope_${os.getpid()}_${time.now().unix_nano()}')
	root_b := '${root_a}_b'
	interop_test_must_mkdir_all(root_a)
	interop_test_must_mkdir_all(root_b)
	defer {
		os.rmdir_all(root_a) or {}
		os.rmdir_all(root_b) or {}
	}
	interop_test_must_write_file(os.join_path(root_a, 'main.v'), 'module a\n\nfn main() {}\n')
	interop_test_must_write_file(os.join_path(root_b, 'main.v'), 'module b\n\nfn main() {}\n')
	mut app := App{}
	_ := app.program_content_fingerprint(root_a)
	_ := app.program_content_fingerprint(root_b)
	assert root_a in app.file_list_cache && root_b in app.file_list_cache

	app.forget_project_files_in(os.join_path(root_a, 'added.v'))
	assert root_a !in app.file_list_cache, 'the changed root listing must be dropped'
	// root_b only shares a prefix with root_a; the boundary-aware comparison
	// must keep it, or every watcher event re-walks unrelated projects.
	assert root_b in app.file_list_cache, 'an unrelated root listing must be kept'
}

fn test_diag_disk_cache_round_trip_and_rejections() {
	previous := with_temp_diag_cache_dir('roundtrip')
	defer {
		restore_diag_cache_dir(previous)
	}
	root := os.join_path(os.temp_dir(), 'vls_dc_${os.getpid()}_${time.now().unix_nano()}')
	interop_test_must_mkdir_all(root)
	entry := DiagCacheEntry{
		fingerprint: 'fp1'
		errors:      [
			JsonError{
				path:    os.join_path(root, 'main.v')
				message: 'seeded error'
				line_nr: 2
				col:     3
				len:     4
				level:   'error'
			},
		]
	}
	save_diag_disk_entry(root, 'file:///main.v', entry)
	loaded := load_diag_disk_cache(root) or {
		assert false, 'expected a stored state'
		return
	}
	assert loaded.fingerprint == 'fp1'
	assert loaded.files['file:///main.v'].len == 1
	assert loaded.files['file:///main.v'][0].message == 'seeded error'
	assert loaded.files['file:///main.v'][0].line_nr == 2
	// Unreadable content is dropped, not fatal.
	os.write_file(diag_cache_file(root), 'not json') or { panic(err) }
	assert load_diag_disk_cache(root) == none
	// Results written by another compiler are dropped.
	save_diag_disk_entry(root, 'file:///main.v', entry)
	previous_command := os.getenv('VLS_V_COMMAND')
	os.setenv('VLS_V_COMMAND', os.join_path(root, 'no-such-compiler'), true)
	assert load_diag_disk_cache(root) == none
	restore_v_command(previous_command)
	os.rmdir_all(root) or {}
}

fn test_diag_disk_state_keeps_only_the_state_its_fingerprint_names() {
	// A second file of the same check joins the state; a result from a
	// different fingerprint replaces it, so a program is never answered from
	// bytes it was not checked at.
	previous := with_temp_diag_cache_dir('states')
	defer {
		restore_diag_cache_dir(previous)
	}
	root := os.join_path(os.temp_dir(), 'vls_dcstates_${os.getpid()}_${time.now().unix_nano()}')
	interop_test_must_mkdir_all(root)
	defer {
		os.rmdir_all(root) or {}
	}
	first := DiagCacheEntry{
		fingerprint: 'fp-a'
		errors:      []
	}
	second := DiagCacheEntry{
		fingerprint: 'fp-a'
		errors:      [JsonError{
			message: 'only b'
			line_nr: 7
			level:   'error'
		}]
	}
	other := DiagCacheEntry{
		fingerprint: 'fp-b'
		errors:      []
	}
	save_diag_disk_entry(root, 'file:///a.v', first)
	save_diag_disk_entry(root, 'file:///b.v', second)
	state := load_diag_disk_cache(root) or {
		assert false, 'expected a stored state'
		return
	}
	assert state.fingerprint == 'fp-a'
	assert 'file:///a.v' in state.files
	assert 'file:///b.v' in state.files
	// The old state's results go with it.
	save_diag_disk_entry(root, 'file:///a.v', other)
	replaced := load_diag_disk_cache(root) or {
		assert false, 'expected a stored state'
		return
	}
	assert replaced.fingerprint == 'fp-b'
	assert 'file:///b.v' !in replaced.files, 'the superseded state was kept'
}

fn test_diag_disk_cache_serves_a_later_session() {
	previous := with_temp_diag_cache_dir('twosession')
	defer {
		restore_diag_cache_dir(previous)
	}
	root := os.join_path(os.temp_dir(), 'vls_2sess_${os.getpid()}_${time.now().unix_nano()}')
	interop_test_must_mkdir_all(root)
	source := os.join_path(root, 'main.v')
	content := 'module main\n\nfn main() {}\n'
	interop_test_must_write_file(source, content)
	uri := path_to_uri(source)
	// First session: compute the fingerprint exactly as run_v_check does and
	// store a result on disk.
	mut first := &App{
		open_files: {
			uri: content
		}
	}
	real_path := uri_to_path(uri)
	program_dir := first.program_root(real_path)
	fingerprint := compiler_fingerprint() + '\n' +
		first.program_content_fingerprint(program_overlay_root(real_path, program_dir))
	entry := DiagCacheEntry{
		fingerprint: fingerprint
		errors:      [
			JsonError{
				path:    real_path
				message: 'persisted diagnostic'
				line_nr: 1
				col:     1
				level:   'error'
			},
		]
	}
	save_diag_disk_entry(program_dir, uri, entry)
	// Second session: a fresh App must merge and match the same fingerprint.
	mut second := &App{
		open_files: {
			uri: content
		}
	}
	refingerprint := compiler_fingerprint() + '\n' +
		second.program_content_fingerprint(program_overlay_root(real_path,
			second.program_root(real_path)))
	second.ensure_diag_disk_cache(second.program_root(real_path), refingerprint)
	assert uri in second.diag_cache, 'disk results did not merge'
	assert second.diag_cache[uri].fingerprint == refingerprint, 'fingerprint moved between sessions'
	assert second.diag_cache[uri].errors[0].message == 'persisted diagnostic'
	// A state that does not describe these bytes merges nothing.
	second.ensure_diag_disk_cache(second.program_root(real_path), 'some other fingerprint')
	assert second.diag_cache.len == 1, 'an unrelated state was merged'
	os.rmdir_all(root) or {}
}

fn test_run_v_check_returns_cached_result_without_compiler() {
	previous_cache := with_temp_diag_cache_dir('hit')
	previous_command := os.getenv('VLS_V_COMMAND')
	defer {
		restore_diag_cache_dir(previous_cache)
		restore_v_command(previous_command)
	}
	root := os.join_path(os.temp_dir(), 'vls_hit_${os.getpid()}_${time.now().unix_nano()}')
	work := os.join_path(root, 'work')
	interop_test_must_mkdir_all(work)
	os.setenv('VLS_V_COMMAND', os.join_path(root, 'no-such-compiler'), true)
	source := os.join_path(root, 'main.v')
	content := 'module main\n\nfn main() {}\n'
	interop_test_must_write_file(source, content)
	uri := path_to_uri(source)
	mut app := &App{
		temp_dir:   work
		open_files: {
			uri: content
		}
	}
	// Seed exactly the state run_v_check will compute: with a compiler
	// that does not exist, only a fingerprint hit can answer.
	real_path := uri_to_path(uri)
	program_dir := app.program_root(real_path)
	fingerprint := compiler_fingerprint() + '\n' +
		app.program_content_fingerprint(program_overlay_root(real_path, program_dir))
	cached_errors := [
		JsonError{
			path:    real_path
			message: 'seeded diagnostic'
			line_nr: 1
			col:     1
			level:   'error'
		},
	]
	app.diag_cache[uri] = DiagCacheEntry{
		fingerprint: fingerprint
		errors:      cached_errors
	}
	got := app.run_v_check(uri, content)
	assert got.len == 1
	assert got[0].message == 'seeded diagnostic'
	// A changed buffer misses and, with no compiler, answers nothing.
	changed := content + '\n// changed\n'
	app.open_files[uri] = changed
	missing := app.run_v_check(uri, changed)
	assert missing.len == 0, missing.str()
	os.rmdir_all(root) or {}
}

fn test_two_slow_jobs_reuse_seeded_disk_diagnostics() {
	// Every worker starts with an empty result cache. A "disk already loaded"
	// marker carried from a previous worker makes the second job skip merging
	// the persisted results, so it invokes the compiler again.
	previous_cache := with_temp_diag_cache_dir('two_slow_jobs')
	previous_command := os.getenv('VLS_V_COMMAND')
	defer {
		restore_diag_cache_dir(previous_cache)
		restore_v_command(previous_command)
	}
	root := os.join_path(os.temp_dir(), 'vls_2jobs_${os.getpid()}_${time.now().unix_nano()}')
	work := os.join_path(root, 'work')
	interop_test_must_mkdir_all(work)
	defer {
		os.rmdir_all(root) or {}
	}
	// With no compiler, a memory/disk miss can only answer an empty report.
	os.setenv('VLS_V_COMMAND', os.join_path(root, 'no-such-compiler'), true)
	source := os.join_path(root, 'main.v')
	content := 'module main\n\nfn main() {}\n'
	interop_test_must_write_file(source, content)
	uri := path_to_uri(source)
	seed_app := &App{
		open_files: {
			uri: content
		}
		temp_dir:   work
	}
	real_path := uri_to_path(uri)
	program_dir := seed_app.program_root(real_path)
	fingerprint := compiler_fingerprint() + '\n' +
		seed_app.program_content_fingerprint(program_overlay_root(real_path, program_dir))
	save_diag_disk_entry(program_dir, uri, DiagCacheEntry{
		fingerprint: fingerprint
		errors:      [
			JsonError{
				path:    real_path
				message: 'persisted diagnostic'
				line_nr: 1
				col:     1
				level:   'error'
			},
		]
	})

	mut scheduler := new_diagnostics_scheduler()
	project_key := 'two-slow-jobs'
	helper := &App{}
	for i in 0 .. 2 {
		tickets := scheduler.begin_project_schedule(uri, project_key)
		slow := tickets.filter(it.kind == .slow)[0]
		job := DiagnosticsJob{
			uri:                uri
			content:            content
			open_files:         {
				uri: content
			}
			project_key:        project_key
			project_generation: slow.project_generation
			global_generation:  slow.global_generation
			generation:         slow.generation
			write_mutex:        helper.write_mutex
		}
		run_diagnostics_job(mut scheduler, job)
		scheduler.finish(job)
		entry := scheduler.diag_cache_entry(uri) or {
			assert false, 'job ${i} published nothing'
			return
		}
		items := entry.published_items or {
			assert false, 'job ${i} published no items'
			return
		}
		assert items.len == 1 && items[0].message == 'persisted diagnostic', 'job ${i} re-ran the compiler instead of reusing persisted diagnostics'
	}
}

fn test_run_v_check_nested_program_subdir_is_clean() {
	// Issue vlang/vls#474: a project whose main module sits in a subdirectory
	// reported false errors while v-analyzer stayed clean. The file must be
	// checked from its own program directory, with errors mapped back to it.
	assert compiler_is_available(), 'a V compiler must be reachable to check the nested fixture'
	previous_cache := with_temp_diag_cache_dir('nested474')
	defer {
		restore_diag_cache_dir(previous_cache)
	}
	base := os.join_path(os.temp_dir(), 'vls_nested474_${os.getpid()}_${time.now().unix_nano()}')
	interop_test_must_mkdir_all(base)
	defer {
		os.rmdir_all(base) or {}
	}
	work := os.join_path(base, 'work')
	interop_test_must_mkdir_all(work)
	for with_vmod in [false, true] {
		tag := if with_vmod { 'with_vmod' } else { 'without_vmod' }
		project := os.join_path(base, tag)
		app_dir := os.join_path(project, 'app')
		interop_test_must_mkdir_all(app_dir)
		if with_vmod {
			interop_test_must_write_file(os.join_path(project, 'v.mod'), "Module {\n\tname: 'nested474'\n}\n")
		}
		main_file := os.join_path(app_dir, 'main.v')
		util_file := os.join_path(app_dir, 'util.v')
		clean_main := 'module main\n\nfn main() {\n\tprintln(helper())\n}\n'
		util_content := "module main\n\nfn helper() string {\n\treturn 'hi'\n}\n"
		interop_test_must_write_file(main_file, clean_main)
		interop_test_must_write_file(util_file, util_content)
		main_uri := path_to_uri(main_file)
		util_uri := path_to_uri(util_file)
		mut app := &App{
			temp_dir:   work
			open_files: {
				main_uri: clean_main
				util_uri: util_content
			}
		}
		// The nested program is checked from its own directory.
		program_dir := app.program_root(main_file)
		assert program_dir == normalize_overlay_path(app_dir), '${tag}: program of ${main_file} is ${program_dir}, not ${app_dir}'
		overlay := app.prepare_compilation_overlay(main_file) or {
			assert false, '${tag}: overlay failed: ${err}'
			continue
		}
		assert overlay.source_work_dir == normalize_overlay_path(app_dir), '${tag}: overlay checks from ${overlay.source_work_dir}, not ${app_dir}'
		mapped := source_path_from_overlay(overlay.temp_source_file, overlay, overlay.temp_work_dir)
		assert normalize_overlay_path(mapped) == normalize_overlay_path(main_file), '${tag}: overlay maps to ${mapped}, not ${main_file}'
		os.rmdir_all(overlay.temp_root) or {}
		// A clean nested program reports no diagnostics.
		clean := app.run_v_check(main_uri, clean_main)
		assert clean.len == 0, '${tag}: false errors for a clean nested program: ${clean}'
		// A real error in the unsaved buffer still surfaces at the right place,
		// which proves the clean answer above came from checking the program.
		broken_main := 'module main\n\nfn main() {\n\tprintln(unknown_ident_474)\n}\n'
		app.open_files[main_uri] = broken_main
		broken := app.run_v_check(main_uri, broken_main)
		assert broken.len == 1, '${tag}: expected one error, got ${broken}'
		assert broken[0].message.contains('unknown_ident_474'), '${tag}: error names the wrong thing: ${broken[0].message}'
		assert broken[0].line_nr == 4, '${tag}: error is on line ${broken[0].line_nr}, not 4'
		assert normalize_overlay_path(broken[0].path) == normalize_overlay_path(main_file), '${tag}: error mapped to ${broken[0].path}, not ${main_file}'
	}
}

fn test_run_v_argv_reports_missing_working_dir() {
	missing_dir := os.join_path(os.temp_dir(), 'vls_missing_dir_${os.getpid()}_${time.now().unix_nano()}')
	original := os.getwd()
	result := run_v_argv(build_v_check_args_multifile(false), missing_dir)
	assert result.exit_code != 0
	// The parent process working directory must never be mutated.
	assert os.getwd() == original
}

// ============================================================================
// Tests for v_error_to_lsp_diagnostic conversion
// ============================================================================

fn test_v_error_to_lsp_diagnostic_basic() {
	v_err := JsonError{
		path:    '/test/file.v'
		message: 'undefined identifier `foo`'
		line_nr: 10
		col:     5
		len:     3
	}
	diag := v_error_to_lsp_diagnostic(v_err)

	// LSP is 0-indexed, V parser is 1-indexed
	assert diag.range.start.line == 9
	assert diag.range.start.char == 4
	assert diag.range.end.line == 9
	assert diag.range.end.char == 7 // start_char + len = 4 + 3 = 7
	assert diag.message == 'undefined identifier `foo`'
	assert diag.severity == 1 // Error
}

fn test_v_error_to_lsp_diagnostic_first_line() {
	v_err := JsonError{
		path:    '/test/file.v'
		message: 'syntax error'
		line_nr: 1
		col:     1
		len:     1
	}
	diag := v_error_to_lsp_diagnostic(v_err)

	assert diag.range.start.line == 0
	assert diag.range.start.char == 0
	assert diag.range.end.char == 1
}

fn test_v_error_to_lsp_diagnostic_long_error() {
	v_err := JsonError{
		path:    '/test/file.v'
		message: 'unexpected token'
		line_nr: 100
		col:     50
		len:     20
	}
	diag := v_error_to_lsp_diagnostic(v_err)

	assert diag.range.start.line == 99
	assert diag.range.start.char == 49
	assert diag.range.end.char == 69 // 49 + 20
}

fn test_v_error_to_lsp_diagnostic_zero_length() {
	v_err := JsonError{
		path:    '/test/file.v'
		message: 'error at position'
		line_nr: 5
		col:     10
		len:     0
	}
	diag := v_error_to_lsp_diagnostic(v_err)

	assert diag.range.start.char == 9
	assert diag.range.end.char == 9 // start + 0 = same position
}

fn test_v_error_to_lsp_diagnostic_large_line_numbers() {
	v_err := JsonError{
		path:    '/test/file.v'
		message: 'error in large file'
		line_nr: 10000
		col:     200
		len:     50
	}
	diag := v_error_to_lsp_diagnostic(v_err)

	assert diag.range.start.line == 9999
	assert diag.range.start.char == 199
	assert diag.range.end.char == 249
}

fn test_v_error_to_lsp_diagnostic_column_one() {
	v_err := JsonError{
		path:    '/test/file.v'
		message: 'error at start of line'
		line_nr: 5
		col:     1
		len:     5
	}
	diag := v_error_to_lsp_diagnostic(v_err)

	assert diag.range.start.char == 0
	assert diag.range.end.char == 5
}

// ============================================================================
// Tests for LSP data structures
// ============================================================================

fn test_position_struct() {
	pos := Position{
		line: 10
		char: 5
	}
	assert pos.line == 10
	assert pos.char == 5
}

fn test_position_struct_zero() {
	pos := Position{
		line: 0
		char: 0
	}
	assert pos.line == 0
	assert pos.char == 0
}

fn test_lsp_range_struct() {
	r := LSPRange{
		start: Position{
			line: 0
			char: 0
		}
		end:   Position{
			line: 0
			char: 10
		}
	}
	assert r.start.line == 0
	assert r.end.char == 10
}

fn test_lsp_range_multiline() {
	r := LSPRange{
		start: Position{
			line: 5
			char: 10
		}
		end:   Position{
			line: 10
			char: 5
		}
	}
	assert r.start.line < r.end.line
}

fn test_lsp_diagnostic_struct() {
	diag := LSPDiagnostic{
		range:    LSPRange{
			start: Position{
				line: 5
				char: 0
			}
			end:   Position{
				line: 5
				char: 10
			}
		}
		message:  'test error'
		severity: 1
	}
	assert diag.message == 'test error'
	assert diag.severity == 1
	assert diag.range.start.line == 5
}

fn test_lsp_diagnostic_severities() {
	// Test all severity levels
	severities := [1, 2, 3, 4] // Error, Warning, Information, Hint
	for sev in severities {
		diag := LSPDiagnostic{
			range:    LSPRange{}
			message:  'test'
			severity: sev
		}
		assert diag.severity == sev
	}
}

fn test_location_struct() {
	loc := Location{
		uri:   'file:///test/file.v'
		range: LSPRange{
			start: Position{
				line: 10
				char: 5
			}
			end:   Position{
				line: 10
				char: 15
			}
		}
	}
	assert loc.uri == 'file:///test/file.v'
	assert loc.range.start.line == 10
}

fn test_location_empty() {
	loc := Location{}
	assert loc.uri == ''
	assert loc.range.start.line == 0
}

fn test_detail_struct() {
	detail := Detail{
		kind:          6 // Function
		label:         'my_function'
		detail:        'fn my_function() string'
		documentation: 'A helper function'
	}
	assert detail.kind == 6
	assert detail.label == 'my_function'
	assert detail.detail == 'fn my_function() string'
}

fn test_detail_kinds() {
	// Test various completion item kinds
	kinds := [1, 2, 3, 4, 5, 6, 7, 8, 9, 10] // Text, Method, Function, etc.
	for k in kinds {
		detail := Detail{
			kind:  k
			label: 'test'
		}
		assert detail.kind == k
	}
}

fn test_detail_struct_with_snippet() {
	detail := Detail{
		kind:               6
		label:              'println'
		detail:             'fn println(s string)'
		documentation:      'Prints a string'
		insert_text:        'println(\${1:s})'
		insert_text_format: 2 // Snippet format
	}
	assert detail.insert_text? == 'println(\${1:s})'
	assert detail.insert_text_format? == 2
}

fn test_detail_without_snippet() {
	detail := Detail{
		kind:  6
		label: 'println'
	}
	assert detail.insert_text == none
	assert detail.insert_text_format == none
}

fn test_signature_help_struct() {
	sig := SignatureHelp{
		signatures:       [
			SignatureInformation{
				label:      'fn my_func(a int, b string) bool'
				parameters: [
					ParameterInformation{
						label: 'a int'
					},
					ParameterInformation{
						label: 'b string'
					},
				]
			},
		]
		active_signature: 0
		active_parameter: 1
	}
	assert sig.signatures.len == 1
	assert sig.active_parameter == 1
	assert sig.signatures[0].parameters.len == 2
}

fn test_signature_help_multiple_signatures() {
	sig := SignatureHelp{
		signatures:       [
			SignatureInformation{
				label: 'fn overload1(a int)'
			},
			SignatureInformation{
				label: 'fn overload2(a int, b int)'
			},
			SignatureInformation{
				label: 'fn overload3(a int, b int, c int)'
			},
		]
		active_signature: 1
		active_parameter: 0
	}
	assert sig.signatures.len == 3
	assert sig.active_signature == 1
}

fn test_signature_help_empty() {
	sig := SignatureHelp{}
	assert sig.signatures.len == 0
	assert sig.active_signature == 0
	assert sig.active_parameter == 0
}

fn test_capabilities_struct() {
	cap := Capabilities{
		capabilities: Capability{
			text_document_sync:      TextDocumentSyncOptions{
				open_close: true
				change:     1
			}
			completion_provider:     CompletionProvider{
				trigger_characters: ['.']
			}
			signature_help_provider: SignatureHelpOptions{
				trigger_characters: ['(', ',']
			}
			definition_provider:     true
		}
	}
	assert cap.capabilities.definition_provider == true
	assert cap.capabilities.completion_provider.trigger_characters == ['.']
	assert cap.capabilities.signature_help_provider.trigger_characters == ['(', ',']
	assert cap.capabilities.text_document_sync.change == 1
}

fn test_capabilities_minimal() {
	cap := Capabilities{
		capabilities: Capability{
			definition_provider: true
		}
	}
	assert cap.capabilities.definition_provider == true
	assert cap.capabilities.completion_provider.trigger_characters.len == 0
}

fn test_request_struct() {
	req := Request{
		id:      1
		method:  'textDocument/completion'
		jsonrpc: '2.0'
		params:  json2.encode(Params{
			position:      Position{
				line: 5
				char: 10
			}
			text_document: TextDocumentIdentifier{
				uri: 'file:///test.v'
			}
		},
			escape_unicode: true
		)
	}
	assert req.id == 1
	assert req.method == 'textDocument/completion'
	params := json2.decode[Params](req.params.str()) or {
		assert false, 'decode failed: ${err}'
		return
	}
	assert params.position.line == 5
}

fn test_request_params_decode_malformed_returns_error() {
	malformed := '{"textDocument":{"uri":"file:///test.v"},"position":{"line":5,"character":}}'
	if _ := json2.decode[Params](malformed) {
		assert false, 'Expected malformed params JSON to fail decoding'
	} else {
		assert true
	}
}

fn test_response_struct() {
	resp := Response{
		id:     1
		result: 'null'
	}
	assert resp.id == 1
	assert resp.jsonrpc == '2.0'
}

fn test_response_with_capabilities() {
	resp := Response{
		id:     0
		result: Capabilities{
			capabilities: Capability{
				definition_provider: true
			}
		}
	}
	assert resp.id == 0
	if resp.result is Capabilities {
		assert resp.result.capabilities.definition_provider == true
	}
}

fn test_notification_struct() {
	notif := Notification{
		method: 'textDocument/publishDiagnostics'
		params: PublishDiagnosticsParams{
			uri:         'file:///test.v'
			diagnostics: []
		}
	}
	assert notif.method == 'textDocument/publishDiagnostics'
	assert notif.jsonrpc == '2.0'
}

fn test_notification_with_diagnostics() {
	notif := Notification{
		method: 'textDocument/publishDiagnostics'
		params: PublishDiagnosticsParams{
			uri:         'file:///test.v'
			diagnostics: [
				LSPDiagnostic{
					range:    LSPRange{}
					message:  'error 1'
					severity: 1
				},
				LSPDiagnostic{
					range:    LSPRange{}
					message:  'error 2'
					severity: 1
				},
			]
		}
	}
	assert notif.params.diagnostics.len == 2
}

fn test_content_change_struct() {
	change := ContentChange{
		text: 'fn main() {\n\tprintln("hello")\n}'
	}
	assert change.text.contains('fn main()')
}

fn test_content_change_empty() {
	change := ContentChange{}
	assert change.text == ''
}

fn test_content_change_unicode() {
	change := ContentChange{
		text: "fn main() { println('Hello, 世界') }"
	}
	assert change.text.contains('世界')
}

// ============================================================================
// Tests for write_tracked_files_to_temp function
// ============================================================================

fn test_write_tracked_files_to_temp_single_file() {
	temp_dir := os.join_path(os.temp_dir(), 'vls_interop_test_${os.getpid()}')
	interop_test_must_mkdir_all(temp_dir)

	project_dir := os.join_path(temp_dir, 'project')
	interop_test_must_mkdir_all(project_dir)

	test_file := os.join_path(project_dir, 'main.v')
	interop_test_must_write_file(test_file, 'module main')

	mut app := &App{
		temp_dir:   temp_dir
		open_files: map[string]string{}
	}

	uri := path_to_uri(test_file)
	app.open_files[uri] = 'module main\n\nfn main() { modified }'

	temp_project := app.write_tracked_files_to_temp(project_dir) or {
		assert false, 'Failed to write tracked files: ${err}'
		return
	}
	defer {
		os.rmdir_all(temp_project) or {}
	}

	assert os.exists(temp_project)
	temp_file := os.join_path(temp_project, 'main.v')
	assert os.exists(temp_file)

	content := os.read_file(temp_file) or { '' }
	assert content.contains('modified')
}

fn test_write_tracked_files_to_temp_multiple_files() {
	temp_dir := os.join_path(os.temp_dir(), 'vls_interop_test2_${os.getpid()}')
	interop_test_must_mkdir_all(temp_dir)

	project_dir := os.join_path(temp_dir, 'project')
	interop_test_must_mkdir_all(project_dir)

	// Create original files
	files := ['main.v', 'utils.v', 'helpers.v']
	for file in files {
		path := os.join_path(project_dir, file)
		interop_test_must_write_file(path, 'module main\n\nfn ${file}() {}')
	}

	mut app := &App{
		temp_dir:   temp_dir
		open_files: map[string]string{}
	}

	// Track all files with modified content
	for file in files {
		path := os.join_path(project_dir, file)
		uri := path_to_uri(path)
		app.open_files[uri] = 'module main\n\nfn ${file}_modified() {}'
	}

	temp_project := app.write_tracked_files_to_temp(project_dir) or {
		assert false, 'Failed to write tracked files: ${err}'
		return
	}
	defer {
		os.rmdir_all(temp_project) or {}
	}

	// Verify all files were written
	for file in files {
		temp_file := os.join_path(temp_project, file)
		assert os.exists(temp_file)
		content := os.read_file(temp_file) or { '' }
		assert content.contains('_modified')
	}
}

fn test_write_tracked_files_to_temp_nested_directories() {
	temp_dir := os.join_path(os.temp_dir(), 'vls_interop_test3_${os.getpid()}')
	interop_test_must_mkdir_all(temp_dir)

	project_dir := os.join_path(temp_dir, 'project')
	subdir := os.join_path(project_dir, 'src', 'internal')
	interop_test_must_mkdir_all(subdir)

	// Create nested file
	nested_file := os.join_path(subdir, 'util.v')
	interop_test_must_write_file(nested_file, 'module internal')

	mut app := &App{
		temp_dir:   temp_dir
		open_files: map[string]string{}
	}

	uri := path_to_uri(nested_file)
	app.open_files[uri] = 'module internal\n\nfn modified() {}'

	temp_project := app.write_tracked_files_to_temp(project_dir) or {
		assert false, 'Failed to write tracked files: ${err}'
		return
	}
	defer {
		os.rmdir_all(temp_project) or {}
	}

	// Verify nested structure was preserved
	temp_nested := os.join_path(temp_project, 'src', 'internal', 'util.v')
	assert os.exists(temp_nested)
}

fn test_program_root_is_the_program_that_imports_a_module() {
	// `v .` in the directory of a program checks the modules it imports, wherever
	// they sit below it, so a file of such a module is checked from there: on its
	// own, the module has no program to tell what it leaves unused, and a check
	// of the program misses the changes made to it.
	temp_dir := os.join_path(os.vtmp_dir(), 'vls_program_root_${os.getpid()}')
	os.rmdir_all(temp_dir) or {}
	defer {
		os.rmdir_all(temp_dir) or {}
	}
	for with_vmod in [false, true] {
		project := os.join_path(temp_dir, if with_vmod { 'with_vmod' } else { 'without_vmod' })
		for rel, content in {
			'main.v':            'module main\n\nimport lib\n\nfn main() {}\n'
			'lib/lib.v':         'module lib\n\nimport lib.inner\n'
			'lib/inner/inner.v': 'module inner\n'
			'lone/lone.v':       'module lone\n'
			'extra/extra.v':     'module extra\n'
			'demo/main.v':       'module main\n\nfn main() {}\n'
		} {
			path := os.join_path(project, rel)
			interop_test_must_mkdir_all(os.dir(path))
			interop_test_must_write_file(path, content)
		}
		if with_vmod {
			interop_test_must_write_file(os.join_path(project, 'v.mod'), "Module {\n\tname: 'proyecto'\n}\n")
		}
		mut app := &App{
			open_files: map[string]string{}
		}
		// An import typed in the editor and not saved yet counts as well.
		app.open_files[path_to_uri(os.join_path(project, 'main.v'))] = 'module main\n\nimport lib\nimport extra\n\nfn main() {}\n'
		root := normalize_overlay_path(project)
		mut failures := []string{}
		for rel, want in {
			'main.v':            root
			'lib/lib.v':         root // imported by main.v
			'lib/inner/inner.v': root // through lib
			'extra/extra.v':     root // imported by the unsaved buffer of main.v
			'lone/lone.v':       normalize_overlay_path(os.join_path(project, 'lone')) // imported by nothing
			'demo/main.v':       normalize_overlay_path(os.join_path(project, 'demo')) // a program of its own
		} {
			got := app.program_root(os.join_path(project, rel))
			if got != want {
				failures << '${with_vmod} ${rel}: ${got}, not ${want}'
			}
		}
		assert failures.len == 0, failures.join('\n')
	}
}

fn test_prepare_compilation_overlay_checks_vmod_subdirs_from_the_program_root() {
	// V compiles the subdirectories a v.mod lists in `subdirs` as part of the
	// program next to it, so a file there is checked from that directory: a
	// check of its own directory alone misses the rest of the program.
	temp_dir := os.join_path(os.vtmp_dir(), 'vls_vmod_subdirs_${os.getpid()}')
	os.rmdir_all(temp_dir) or {}
	defer {
		os.rmdir_all(temp_dir) or {}
	}
	project_dir := os.join_path(temp_dir, 'project')
	app_temp_dir := os.join_path(temp_dir, 'app-temp')
	for dir in ['repo/deeper', 'tools', 'plugin'] {
		interop_test_must_mkdir_all(os.join_path(project_dir, dir))
	}
	interop_test_must_mkdir_all(app_temp_dir)
	interop_test_must_write_file(os.join_path(project_dir, 'v.mod'), "Module {\n\tname: 'subdirs_test'\n\tsubdirs: ['repo', 'plugin']\n}\n")
	interop_test_must_write_file(os.join_path(project_dir, 'plugin', 'v.mod'), "Module {\n\tname: 'plugin'\n}\n")
	mut app := &App{
		temp_dir: app_temp_dir
	}
	mut failures := []string{}
	for rel, expected in {
		'main.v':             ''
		'repo/repo.v':        ''
		'repo/deeper/more.v': ''
		'tools/tool.v':       'tools'
		'plugin/plugin.v':    'plugin'
	} {
		path := os.join_path(project_dir, rel)
		interop_test_must_write_file(path, 'module main\n')
		overlay := app.prepare_compilation_overlay(path) or {
			failures << '${rel}: ${err}'
			continue
		}
		os.rmdir_all(overlay.temp_root) or {}
		want := normalize_overlay_path(if expected == '' {
			project_dir
		} else {
			os.join_path(project_dir, expected)
		})
		if overlay.source_work_dir != want {
			failures << '${rel}: checked from ${overlay.source_work_dir}, not ${want}'
		}
	}
	assert failures.len == 0, failures.join('\n')
}

fn test_prepare_compilation_overlay_preserves_nested_symlink_layout() {
	temp_dir := os.join_path(os.temp_dir(), 'vls_overlay_nested_symlink_${os.getpid()}_${time.now().unix_nano()}')
	defer {
		os.rmdir_all(temp_dir) or {}
	}
	project_dir := os.join_path(temp_dir, 'project')
	shared_src := os.join_path(temp_dir, 'shared', 'src')
	lexical_src := os.join_path(project_dir, 'src')
	app_temp_dir := os.join_path(temp_dir, 'app-temp')
	interop_test_must_mkdir_all(project_dir)
	interop_test_must_mkdir_all(shared_src)
	interop_test_must_mkdir_all(app_temp_dir)
	interop_test_must_write_file(os.join_path(project_dir, 'v.mod'), "Module {\n\tname: 'nested_symlink_test'\n}\n")
	os.symlink(shared_src, lexical_src) or { return }

	main_file := os.join_path(lexical_src, 'main.v')
	interop_test_must_write_file(main_file, 'module main\n')
	main_uri := path_to_uri(main_file)
	unsaved_content := 'module main\n\nfn unsaved() {}\n'
	mut app := &App{
		temp_dir:   app_temp_dir
		open_files: {
			main_uri: unsaved_content
		}
	}

	overlay := app.prepare_compilation_overlay(main_file) or {
		assert false, 'Failed to prepare nested-symlink overlay: ${err}'
		return
	}
	defer {
		os.rmdir_all(overlay.temp_root) or {}
	}

	assert overlay.source_root == normalize_overlay_path(project_dir)
	assert overlay.source_display_root == normalize_overlay_path(project_dir)
	assert overlay.source_work_dir == normalize_overlay_path(lexical_src)
	assert overlay.temp_work_dir == os.join_path(overlay.temp_root, 'src')
	assert overlay.temp_source_file == os.join_path(overlay.temp_root, 'src', 'main.v')
	assert os.read_file(overlay.temp_source_file) or { '' } == unsaved_content
	mapped_path := source_path_from_overlay(overlay.temp_source_file, overlay, '')
	assert normalize_overlay_path(mapped_path) == normalize_overlay_path(main_file)
}

fn test_prepare_compilation_overlay_preserves_posix_backslashes() {
	$if !windows {
		temp_dir := os.join_path(os.temp_dir(), 'vls_overlay_posix_backslash_${os.getpid()}_${time.now().unix_nano()}')
		defer {
			os.rmdir_all(temp_dir) or {}
		}
		project_dir := os.join_path(temp_dir, r'project\name')
		app_temp_dir := os.join_path(temp_dir, 'app-temp')
		interop_test_must_mkdir_all(project_dir)
		interop_test_must_mkdir_all(app_temp_dir)
		interop_test_must_write_file(os.join_path(project_dir, 'v.mod'), "Module {\n\tname: 'posix_backslash_test'\n}\n")
		main_file := os.join_path(project_dir, 'main.v')
		interop_test_must_write_file(main_file, 'module main\n')
		main_uri := path_to_uri(main_file)
		assert uri_to_path(main_uri) == main_file
		unsaved_content := 'module main\n\nfn unsaved() {}\n'
		mut app := &App{
			temp_dir:   app_temp_dir
			open_files: {
				main_uri: unsaved_content
			}
		}

		overlay := app.prepare_compilation_overlay(main_file) or {
			assert false, 'Failed to prepare literal-backslash overlay: ${err}'
			return
		}
		defer {
			os.rmdir_all(overlay.temp_root) or {}
		}

		assert overlay.source_root == project_dir
		assert overlay.source_display_root == project_dir
		assert os.read_file(overlay.temp_source_file) or { '' } == unsaved_content
		mapped_path := source_path_from_overlay(overlay.temp_source_file, overlay, '')
		assert mapped_path == main_file
	}
}

fn test_write_tracked_files_skips_files_outside_working_dir() {
	temp_dir := os.join_path(os.temp_dir(), 'vls_interop_test4_${os.getpid()}')
	interop_test_must_mkdir_all(temp_dir)

	project_dir := os.join_path(temp_dir, 'project')
	other_dir := os.join_path(temp_dir, 'other')
	interop_test_must_mkdir_all(project_dir)
	interop_test_must_mkdir_all(other_dir)

	// Create files in both directories
	project_file := os.join_path(project_dir, 'main.v')
	other_file := os.join_path(other_dir, 'other.v')
	interop_test_must_write_file(project_file, 'module main')
	interop_test_must_write_file(other_file, 'module other')

	mut app := &App{
		temp_dir:   temp_dir
		open_files: map[string]string{}
	}

	// Track both files
	app.open_files[path_to_uri(project_file)] = 'module main modified'
	app.open_files[path_to_uri(other_file)] = 'module other modified'

	temp_project := app.write_tracked_files_to_temp(project_dir) or {
		assert false, 'Failed to write tracked files: ${err}'
		return
	}
	defer {
		os.rmdir_all(temp_project) or {}
	}

	// Only project file should be written
	assert os.exists(os.join_path(temp_project, 'main.v'))
	assert !os.exists(os.join_path(temp_project, 'other.v'))
}

// ============================================================================
// Tests for symlink_untracked_files function
// ============================================================================

fn test_symlink_untracked_files_basic() {
	temp_dir := os.join_path(os.temp_dir(), 'vls_symlink_test_${os.getpid()}')
	interop_test_must_mkdir_all(temp_dir)

	project_dir := os.join_path(temp_dir, 'project')
	target_dir := os.join_path(temp_dir, 'target')
	interop_test_must_mkdir_all(project_dir)
	interop_test_must_mkdir_all(target_dir)

	// Create some V files
	tracked_file := os.join_path(project_dir, 'tracked.v')
	untracked_file := os.join_path(project_dir, 'untracked.v')
	interop_test_must_write_file(tracked_file, 'module main')
	interop_test_must_write_file(untracked_file, 'module main')

	// Only track one file
	mut tracked := map[string]string{}
	tracked[path_to_uri(tracked_file)] = 'content'

	symlink_untracked_files(project_dir, project_dir, target_dir, tracked) or {
		assert false, 'Failed to symlink: ${err}'
		return
	}

	// Only untracked file should be symlinked
	assert !os.exists(os.join_path(target_dir, 'tracked.v'))
	target_untracked := os.join_path(target_dir, 'untracked.v')
	assert os.exists(target_untracked) || os.is_link(target_untracked)
}

fn test_symlink_untracked_files_nested() {
	temp_dir := os.join_path(os.temp_dir(), 'vls_symlink_test2_${os.getpid()}')
	interop_test_must_mkdir_all(temp_dir)

	project_dir := os.join_path(temp_dir, 'project')
	subdir := os.join_path(project_dir, 'src')
	target_dir := os.join_path(temp_dir, 'target')
	interop_test_must_mkdir_all(subdir)
	interop_test_must_mkdir_all(target_dir)

	// Create nested untracked file
	nested_file := os.join_path(subdir, 'nested.v')
	interop_test_must_write_file(nested_file, 'module src')

	tracked := map[string]string{}

	symlink_untracked_files(project_dir, project_dir, target_dir, tracked) or {
		assert false, 'Failed to symlink: ${err}'
		return
	}

	// Nested structure should be created
	target_nested := os.join_path(target_dir, 'src', 'nested.v')
	assert os.exists(target_nested) || os.is_link(target_nested)
}

fn test_symlink_untracked_files_empty_tracked() {
	temp_dir := os.join_path(os.temp_dir(), 'vls_symlink_test3_${os.getpid()}')
	interop_test_must_mkdir_all(temp_dir)

	project_dir := os.join_path(temp_dir, 'project')
	target_dir := os.join_path(temp_dir, 'target')
	interop_test_must_mkdir_all(project_dir)
	interop_test_must_mkdir_all(target_dir)

	// Create files
	for i in 0 .. 3 {
		interop_test_must_write_file(os.join_path(project_dir, 'file${i}.v'), 'module main')
	}

	tracked := map[string]string{} // Empty - all files untracked

	symlink_untracked_files(project_dir, project_dir, target_dir, tracked) or {
		assert false, 'Failed to symlink: ${err}'
		return
	}

	// All files should be symlinked
	for i in 0 .. 3 {
		target_file := os.join_path(target_dir, 'file${i}.v')
		assert os.exists(target_file) || os.is_link(target_file)
	}
}

fn test_symlink_untracked_files_materializes_local_imports() {
	temp_dir := os.join_path(os.temp_dir(), 'vls_symlink_local_import_${os.getpid()}_${time.now().unix_nano()}')
	defer {
		os.rmdir_all(temp_dir) or {}
	}
	project_dir := os.join_path(temp_dir, 'project')
	module_dir := os.join_path(project_dir, 'mathutil')
	target_dir := os.join_path(temp_dir, 'target')
	interop_test_must_mkdir_all(module_dir)
	interop_test_must_mkdir_all(target_dir)

	main_file := os.join_path(project_dir, 'main.v')
	main_content := 'module main\n\nimport (\n\tmathutil\n)\n'
	module_file := os.join_path(module_dir, 'mathutil.v')
	module_content := 'module mathutil\n\npub fn answer() int { return 42 }\n'
	interop_test_must_write_file(main_file, main_content)
	interop_test_must_write_file(module_file, module_content)

	mut tracked := map[string]string{}
	tracked[path_to_uri(main_file)] = main_content
	symlink_untracked_files(project_dir, project_dir, target_dir, tracked) or {
		assert false, 'Failed to populate overlay: ${err}'
		return
	}

	target_module_dir := os.join_path(target_dir, 'mathutil')
	target_module_file := os.join_path(target_module_dir, 'mathutil.v')
	assert os.is_dir(target_module_dir)
	assert !os.is_link(target_module_dir)
	assert os.is_file(target_module_file)
	assert !os.is_link(target_module_file)
	assert os.read_file(target_module_file) or { '' } == module_content
}

fn test_symlink_untracked_files_materializes_import_relative_to_source_module() {
	temp_dir := os.join_path(os.temp_dir(), 'vls_symlink_nested_import_${os.getpid()}_${time.now().unix_nano()}')
	defer {
		os.rmdir_all(temp_dir) or {}
	}
	project_dir := os.join_path(temp_dir, 'project')
	source_dir := os.join_path(project_dir, 'src')
	module_dir := os.join_path(source_dir, 'mathutil')
	target_dir := os.join_path(temp_dir, 'target')
	interop_test_must_mkdir_all(module_dir)
	interop_test_must_mkdir_all(target_dir)

	main_file := os.join_path(source_dir, 'main.v')
	main_content := 'module main\n\nimport mathutil\n'
	module_file := os.join_path(module_dir, 'mathutil.v')
	module_content := 'module mathutil\n\npub fn answer() int { return 42 }\n'
	interop_test_must_write_file(main_file, main_content)
	interop_test_must_write_file(module_file, module_content)

	mut tracked := map[string]string{}
	tracked[path_to_uri(main_file)] = main_content
	symlink_untracked_files(project_dir, source_dir, target_dir, tracked) or {
		assert false, 'Failed to populate nested-source overlay: ${err}'
		return
	}

	target_module_dir := os.join_path(target_dir, 'src', 'mathutil')
	target_module_file := os.join_path(target_module_dir, 'mathutil.v')
	assert os.is_dir(target_module_dir)
	assert !os.is_link(target_module_dir)
	assert os.is_file(target_module_file)
	assert !os.is_link(target_module_file)
	assert os.read_file(target_module_file) or { '' } == module_content
}

fn deny_overlay_symlink(_ string, _ string) ! {
	return error('permission denied')
}

fn test_symlink_untracked_files_matches_tracked_descendants_with_windows_case_rules() {
	$if windows {
		temp_dir := os.join_path(os.temp_dir(), 'vls_overlay_windows_case_${os.getpid()}_${time.now().unix_nano()}')
		defer {
			os.rmdir_all(temp_dir) or {}
		}
		project_dir := os.join_path(temp_dir, 'project')
		source_dir := os.join_path(project_dir, 'Src')
		target_dir := os.join_path(temp_dir, 'target')
		target_source_dir := os.join_path(target_dir, 'src')
		interop_test_must_mkdir_all(source_dir)
		interop_test_must_mkdir_all(target_source_dir)
		main_file := os.join_path(source_dir, 'main.v')
		sibling_file := os.join_path(source_dir, 'sibling.v')
		interop_test_must_write_file(main_file, 'module main\n')
		interop_test_must_write_file(sibling_file, 'module main\n')
		interop_test_must_write_file(os.join_path(target_source_dir, 'main.v'), 'module main\n\n// unsaved\n')

		mut tracked := map[string]string{}
		lowercase_main_file := os.join_path(project_dir, 'src', 'main.v')
		tracked[path_to_uri(lowercase_main_file)] = 'module main\n\n// unsaved\n'
		symlink_untracked_files_with_linker(project_dir, project_dir, target_dir, tracked, deny_overlay_symlink) or {
			assert false, 'Failed to populate case-insensitive overlay: ${err}'
			return
		}

		assert os.is_file(os.join_path(target_source_dir, 'sibling.v'))
	}
}

fn test_bounded_overlay_copy_caps_file_count_across_entries() {
	temp_dir := os.join_path(os.temp_dir(), 'vls_overlay_file_limit_${os.getpid()}_${time.now().unix_nano()}')
	defer {
		os.rmdir_all(temp_dir) or {}
	}
	source_dir := os.join_path(temp_dir, 'source')
	target_dir := os.join_path(temp_dir, 'target')
	interop_test_must_mkdir_all(source_dir)
	interop_test_must_write_file(os.join_path(source_dir, 'one.txt'), 'one')
	interop_test_must_write_file(os.join_path(source_dir, 'two.txt'), 'two')
	mut budget := OverlayCopyBudget{
		max_files: 1
		max_bytes: 1024
	}
	mut first_visited := map[string]bool{}
	copied := copy_bounded_overlay_entry(os.join_path(source_dir, 'one.txt'), os.join_path(target_dir, 'one.txt'), mut budget, mut first_visited) or {
		assert false, 'Failed to copy the first bounded entry: ${err}'
		return
	}
	assert copied == 1
	mut second_visited := map[string]bool{}
	second_copied := copy_bounded_overlay_entry(os.join_path(source_dir, 'two.txt'), os.join_path(target_dir, 'two.txt'), mut budget, mut second_visited) or {
		assert false, 'The overlay file limit must not abort the fallback: ${err}'
		return
	}
	assert second_copied == 0
	assert budget.files == 1
	assert !os.exists(os.join_path(target_dir, 'two.txt'))
}

fn test_directories_made_the_overlay_own_share_one_copy_budget() {
	temp_dir := os.join_path(os.temp_dir(), 'vls_overlay_own_dirs_budget_${os.getpid()}_${time.now().unix_nano()}')
	defer {
		os.rmdir_all(temp_dir) or {}
	}
	// Two directories the overlay links whole, made its own one after the other
	// where no link can be made.
	project_dir := os.join_path(temp_dir, 'project')
	overlay_dir := os.join_path(temp_dir, 'overlay')
	interop_test_must_mkdir_all(overlay_dir)
	for name in ['a', 'b'] {
		interop_test_must_mkdir_all(os.join_path(project_dir, name))
		interop_test_must_write_file(os.join_path(project_dir, name, '${name}.v'), 'module ${name}\n')
		os.symlink(os.join_path(project_dir, name), os.join_path(overlay_dir, name)) or { return }
	}
	mut budget := OverlayCopyBudget{
		max_files: 1
		max_bytes: 1024
	}
	for name in ['a', 'b'] {
		own_overlay_dirs_with_linker(project_dir, overlay_dir, name, deny_overlay_symlink, mut budget) or {
			assert false, 'Failed to make ${name} the overlay own: ${err}'
			return
		}
		assert os.is_dir(os.join_path(overlay_dir, name))
		assert !os.is_link(os.join_path(overlay_dir, name))
	}
	// The limit holds for both together: a.v was copied, b.v was not.
	assert os.is_file(os.join_path(overlay_dir, 'a', 'a.v'))
	assert !os.exists(os.join_path(overlay_dir, 'b', 'b.v'))
	assert budget.files == 1
	// Nothing was written into the project.
	assert os.read_file(os.join_path(project_dir, 'b', 'b.v'))! == 'module b\n'
}

fn test_bounded_overlay_copy_caps_bytes() {
	temp_dir := os.join_path(os.temp_dir(), 'vls_overlay_byte_limit_${os.getpid()}_${time.now().unix_nano()}')
	defer {
		os.rmdir_all(temp_dir) or {}
	}
	source_file := os.join_path(temp_dir, 'asset.txt')
	target_file := os.join_path(temp_dir, 'target', 'asset.txt')
	interop_test_must_mkdir_all(temp_dir)
	interop_test_must_write_file(source_file, 'too large')
	mut budget := OverlayCopyBudget{
		max_files: 10
		max_bytes: 4
	}
	mut visited := map[string]bool{}
	copied := copy_bounded_overlay_entry(source_file, target_file, mut budget, mut visited) or {
		assert false, 'The overlay byte limit must not abort the fallback: ${err}'
		return
	}
	assert copied == 0
	assert budget.bytes == 0
	assert !os.exists(target_file)
}

fn test_symlink_denied_fallback_copies_external_symlink_targets() {
	temp_dir := os.join_path(os.temp_dir(), 'vls_external_symlink_${os.getpid()}_${time.now().unix_nano()}')
	defer {
		os.rmdir_all(temp_dir) or {}
	}
	project_dir := os.join_path(temp_dir, 'project')
	external_dir := os.join_path(temp_dir, 'external_assets')
	linked_dir := os.join_path(project_dir, 'assets')
	target_dir := os.join_path(temp_dir, 'target')
	interop_test_must_mkdir_all(project_dir)
	interop_test_must_mkdir_all(external_dir)
	interop_test_must_mkdir_all(target_dir)
	interop_test_must_write_file(os.join_path(project_dir, 'main.v'), 'module main\n')
	interop_test_must_write_file(os.join_path(external_dir, 'config.json'), '{"external":true}\n')
	os.symlink(external_dir, linked_dir) or { return }

	symlink_untracked_files_with_linker(project_dir, project_dir, target_dir, map[string]string{}, deny_overlay_symlink) or {
		assert false, 'Failed to copy an external symlink target: ${err}'
		return
	}

	target_asset := os.join_path(target_dir, 'assets', 'config.json')
	assert os.is_file(target_asset)
	assert !os.is_link(os.join_path(target_dir, 'assets'))
	assert os.read_file(target_asset) or { '' } == '{"external":true}\n'
}

fn test_local_module_copy_fallback_shares_overlay_budget() {
	temp_dir := os.join_path(os.temp_dir(), 'vls_local_module_budget_${os.getpid()}_${time.now().unix_nano()}')
	defer {
		os.rmdir_all(temp_dir) or {}
	}
	source_dir := os.join_path(temp_dir, 'source')
	target_dir := os.join_path(temp_dir, 'target')
	interop_test_must_mkdir_all(source_dir)
	asset_file := os.join_path(source_dir, 'asset.txt')
	module_file := os.join_path(source_dir, 'helper.v')
	interop_test_must_write_file(asset_file, 'asset')
	interop_test_must_write_file(module_file, 'module helper\n')

	mut budget := OverlayCopyBudget{
		max_files: 1
		max_bytes: 1024
	}
	mut visited := map[string]bool{}
	copy_bounded_overlay_entry(asset_file, os.join_path(target_dir, 'asset.txt'), mut budget, mut visited) or {
		assert false, 'Failed to consume the first overlay budget slot: ${err}'
		return
	}
	target_module := os.join_path(target_dir, 'helper.v')
	materialized := materialize_overlay_file_with_linker(module_file, target_module, deny_overlay_symlink, mut budget) or {
		assert false, 'The local-module copy limit must not abort the overlay: ${err}'
		return
	}
	assert !materialized
	assert budget.files == 1
	assert !os.exists(target_module)
}

fn test_symlink_denied_fallback_keeps_sources_when_copy_limit_is_reached() {
	temp_dir := os.join_path(os.temp_dir(), 'vls_overlay_partial_${os.getpid()}_${time.now().unix_nano()}')
	defer {
		os.rmdir_all(temp_dir) or {}
	}
	source_dir := os.join_path(temp_dir, 'source')
	target_dir := os.join_path(temp_dir, 'target')
	interop_test_must_mkdir_all(source_dir)
	interop_test_must_mkdir_all(target_dir)
	asset_file := os.join_path(source_dir, 'aaa_asset.txt')
	source_file := os.join_path(source_dir, 'zzz_sibling.v')
	interop_test_must_write_file(asset_file, 'asset')
	interop_test_must_write_file(source_file, 'module main\n')

	mut budget := OverlayCopyBudget{
		max_files: 1
		max_bytes: 1024
	}
	symlink_untracked_tree(source_dir, source_dir, target_dir, '', []string{}, []string{}, deny_overlay_symlink, mut budget) or {
		assert false, 'The copy limit must preserve the partial overlay: ${err}'
		return
	}

	assert os.is_file(os.join_path(target_dir, 'zzz_sibling.v'))
	assert !os.exists(os.join_path(target_dir, 'aaa_asset.txt'))
	assert budget.files == 1
}

fn test_symlink_untracked_files_copies_when_symlinks_are_denied() {
	temp_dir := os.join_path(os.temp_dir(), 'vls_symlink_denied_${os.getpid()}_${time.now().unix_nano()}')
	defer {
		os.rmdir_all(temp_dir) or {}
	}
	project_dir := os.join_path(temp_dir, 'project')
	module_dir := os.join_path(project_dir, 'helper')
	target_dir := os.join_path(temp_dir, 'target')
	interop_test_must_mkdir_all(module_dir)
	interop_test_must_mkdir_all(target_dir)

	main_file := os.join_path(project_dir, 'main.v')
	vmod_file := os.join_path(project_dir, 'v.mod')
	module_file := os.join_path(module_dir, 'helper.v')
	git_dir := os.join_path(project_dir, '.git')
	node_modules_dir := os.join_path(project_dir, 'node_modules', 'dependency')
	thirdparty_dir := os.join_path(project_dir, 'thirdparty', 'native_dependency')
	build_dir := os.join_path(project_dir, 'build')
	assets_dir := os.join_path(project_dir, 'assets')
	main_content := 'module main\n'
	vmod_content := "Module {\n\tname: 'denied_symlink_test'\n}\n"
	module_content := 'module helper\n\npub fn answer() int { return 42 }\n'
	interop_test_must_mkdir_all(git_dir)
	interop_test_must_mkdir_all(node_modules_dir)
	interop_test_must_mkdir_all(thirdparty_dir)
	interop_test_must_mkdir_all(build_dir)
	interop_test_must_mkdir_all(assets_dir)
	interop_test_must_write_file(main_file, main_content)
	interop_test_must_write_file(vmod_file, vmod_content)
	interop_test_must_write_file(module_file, module_content)
	interop_test_must_write_file(os.join_path(project_dir, 'README.md'), 'project documentation\n')
	interop_test_must_write_file(os.join_path(assets_dir, 'config.json'), '{"enabled":true}\n')
	interop_test_must_write_file(os.join_path(assets_dir, 'template.txt'), 'Hello, embedded asset!\n')
	interop_test_must_write_file(os.join_path(assets_dir, 'logo.png'), 'fake png bytes')
	interop_test_must_write_file(os.join_path(git_dir, 'metadata.json'), '{"git":true}\n')
	interop_test_must_write_file(os.join_path(node_modules_dir, 'dependency.json'), '{"dependency":true}\n')
	interop_test_must_write_file(os.join_path(thirdparty_dir, 'dependency.json'), '{"native_dependency":true}\n')
	interop_test_must_write_file(os.join_path(thirdparty_dir, 'embedded.json'), '{"embedded":true}\n')
	interop_test_must_write_file(os.join_path(thirdparty_dir, 'dependency.h'), '#define DEPENDENCY 1\n')
	interop_test_must_write_file(os.join_path(thirdparty_dir, 'dependency.a'), 'fake library bytes')
	interop_test_must_write_file(os.join_path(build_dir, 'generated.json'), '{"build":true}\n')

	mut tracked := map[string]string{}
	tracked[path_to_uri(main_file)] = "module main\n\n#flag -I @VMODROOT/thirdparty/native_dependency\nconst embedded = \$embed_file('thirdparty/native_dependency/embedded.json')\n"
	symlink_untracked_files_with_linker(project_dir, project_dir, target_dir, tracked, deny_overlay_symlink) or {
		assert false, 'Failed to copy denied symlinks: ${err}'
		return
	}

	assert !os.exists(os.join_path(target_dir, 'main.v'))
	target_vmod := os.join_path(target_dir, 'v.mod')
	target_module := os.join_path(target_dir, 'helper')
	target_module_file := os.join_path(target_module, 'helper.v')
	assert os.is_file(target_vmod)
	assert !os.is_link(target_vmod)
	assert os.read_file(target_vmod) or { '' } == vmod_content
	assert os.is_dir(target_module)
	assert !os.is_link(target_module)
	assert os.read_file(target_module_file) or { '' } == module_content
	assert os.read_file(os.join_path(target_dir, 'README.md')) or { '' } == 'project documentation\n'
	assert os.read_file(os.join_path(target_dir, 'assets', 'config.json')) or { '' } == '{"enabled":true}\n'
	assert os.read_file(os.join_path(target_dir, 'assets', 'template.txt')) or { '' } == 'Hello, embedded asset!\n'
	assert os.read_file(os.join_path(target_dir, 'assets', 'logo.png')) or { '' } == 'fake png bytes'
	assert !os.exists(os.join_path(target_dir, '.git'))
	assert !os.exists(os.join_path(target_dir, 'node_modules'))
	target_thirdparty := os.join_path(target_dir, 'thirdparty', 'native_dependency')
	assert os.read_file(os.join_path(target_thirdparty, 'embedded.json')) or { '' } == '{"embedded":true}\n'
	assert os.read_file(os.join_path(target_thirdparty, 'dependency.h')) or { '' } == '#define DEPENDENCY 1\n'
	assert os.read_file(os.join_path(target_thirdparty, 'dependency.a')) or { '' } == 'fake library bytes'
	assert !os.exists(os.join_path(target_thirdparty, 'dependency.json'))
	assert !os.exists(os.join_path(target_dir, 'build'))
}

// ============================================================================
// Tests for edge cases
// ============================================================================

fn test_uri_path_edge_cases() {
	// Test various URI formats
	test_cases := [
		'file:///simple.v',
		'file:///path/to/file.v',
		'file:///path/with spaces/file.v',
		'file:///very/deep/nested/path/to/file.v',
	]

	for uri in test_cases {
		path := uri_to_path(uri)
		reconstructed := path_to_uri(path)
		// Should be able to convert back (approximately)
		assert reconstructed.contains('file://')
		assert reconstructed.contains('.v')
	}
}

fn test_json_error_defaults() {
	err := JsonError{}
	assert err.path == ''
	assert err.message == ''
	assert err.line_nr == 0
	assert err.col == 0
	assert err.len == 0
}

fn test_json_error_negative_values() {
	// LSP positions must be non-negative. Invalid compiler values are clamped
	// to 0 rather than emitted as negative positions (P1-09).
	err := JsonError{
		line_nr: -1
		col:     -1
		len:     -1
	}
	diag := v_error_to_lsp_diagnostic(err)
	assert diag.severity == 1
	assert diag.range.start.line == 0
	assert diag.range.start.char == 0
	assert diag.range.end.line == 0
	assert diag.range.end.char == 0
}

fn test_text_document_identifier() {
	doc := TextDocumentIdentifier{
		uri: 'file:///test.v'
	}
	assert doc.uri == 'file:///test.v'
}

fn test_text_document_identifier_empty() {
	doc := TextDocumentIdentifier{}
	assert doc.uri == ''
}

fn test_params_struct_complete() {
	params := Params{
		content_changes: [ContentChange{
			text: 'test'
		}]
		position:        Position{
			line: 5
			char: 10
		}
		text_document:   TextDocumentIdentifier{
			uri: 'file:///test.v'
		}
	}
	assert params.content_changes.len == 1
	assert params.position.line == 5
	assert params.text_document.uri == 'file:///test.v'
}

fn test_completion_provider_multiple_triggers() {
	provider := CompletionProvider{
		trigger_characters: ['.', ':', '@', '(']
	}
	assert provider.trigger_characters.len == 4
	assert '.' in provider.trigger_characters
	assert ':' in provider.trigger_characters
}

fn test_signature_help_options_triggers() {
	opts := SignatureHelpOptions{
		trigger_characters: ['(', ',', '<']
	}
	assert opts.trigger_characters.len == 3
}

fn test_text_document_sync_options() {
	sync := TextDocumentSyncOptions{
		open_close: true
		change:     1 // Full sync
	}
	assert sync.open_close == true
	assert sync.change == 1
}

fn test_text_document_sync_incremental() {
	sync := TextDocumentSyncOptions{
		open_close: true
		change:     2 // Incremental sync
	}
	assert sync.change == 2
}

fn test_parameter_information() {
	param := ParameterInformation{
		label: 'x int'
	}
	assert param.label == 'x int'
}

fn test_signature_information_with_params() {
	sig := SignatureInformation{
		label:      'fn test(a int, b string, c bool)'
		parameters: [
			ParameterInformation{
				label: 'a int'
			},
			ParameterInformation{
				label: 'b string'
			},
			ParameterInformation{
				label: 'c bool'
			},
		]
	}
	assert sig.parameters.len == 3
	assert sig.label.contains('test')
}

fn test_publish_diagnostics_params() {
	params := PublishDiagnosticsParams{
		uri:         'file:///test.v'
		diagnostics: [
			LSPDiagnostic{
				range:    LSPRange{}
				message:  'error'
				severity: 1
			},
		]
	}
	assert params.uri == 'file:///test.v'
	assert params.diagnostics.len == 1
}

// ============================================================================
// Compiler-compatibility matrix: one stub compiler per probed LineInfoMode.
// Each stub answers `-check` with a diagnostic (so diagnostics are
// independent of the `-line-info` mode) and answers `-line-info` the way
// its generation does. Every test asserts the probed mode, that a
// diagnostics spot-check still returns results, and that the mode never
// regresses within the session once probed.
// ============================================================================

// A current compiler answers `-line-info` itself: no refusal, no selector.
const line_info_and_check_stub = r'#!/bin/sh
case " $* " in
  *"-line-info"*)
    [ "$#" -eq 7 ] && [ "$1" = "-w" ] && [ "$2" = "-check" ] &&
      [ "$3" = "-nocolor" ] && [ "$4" = "-vls-mode" ] && [ "$5" = "-line-info" ] || exit 2
    case " $* " in
      *hv^4*) echo "{\"contents\":{\"kind\":\"markdown\",\"value\":\"fn helper()\"}}" ;;
    esac
    exit 0
    ;;
esac
case " $* " in
  *" -check "*)
    for last in "$@"; do :; done
    echo "${last}:1:1: error: stub check error" >&2
    exit 1
    ;;
esac
exit 0
'

// A launcher with no checker refuses the line-info options outright.
const compat_matrix_dead_end_stub = r'#!/bin/sh
case " $* " in
  *"-line-info"*)
    echo "$*" >> "$(dirname "$0")/queries.txt"
    echo "unknown option \`-vls-mode\`" >&2
    exit 1
    ;;
esac
case " $* " in
  *" -check "*)
    for last in "$@"; do :; done
    echo "${last}:1:1: error: stub check error" >&2
    exit 1
    ;;
esac
exit 0
'

fn test_compat_matrix_modern_direct_probes_direct() {
	$if windows {
		// The stand-in compiler is a POSIX shell script.
		return
	}
	previous := os.getenv('VLS_V_COMMAND')
	mut app, uri, root := line_info_stub_app('vls_line_info_and_check', line_info_and_check_stub)
	defer {
		restore_v_command(previous)
		os.rmdir_all(root) or {}
	}
	assert !app.line_info_unavailable

	hover := app.run_v_line_info(.hover, uri, '6:hv^4')
	assert !app.line_info_unavailable
	assert hover is Hover
	if hover is Hover {
		assert hover.contents.value.contains('fn helper()')
	}

	content := os.read_file(uri_to_path(uri)) or { '' }
	check := app.run_v_check(uri, content)
	assert check.len > 0, 'expected diagnostics from the modern stub'
	assert check[0].message.contains('stub check error')

	again := app.run_v_line_info(.hover, uri, '6:hv^4')
	assert !app.line_info_unavailable
	assert again is Hover
}

fn test_compat_matrix_dead_end_without_checker() {
	$if windows {
		// The stand-in compiler is a POSIX shell script.
		return
	}
	previous := os.getenv('VLS_V_COMMAND')
	mut app, uri, root := line_info_stub_app('vls_compat_dead_end', compat_matrix_dead_end_stub)
	defer {
		restore_v_command(previous)
		os.rmdir_all(root) or {}
	}
	app.capture_output = true
	assert !app.line_info_unavailable

	assert app.run_v_line_info(.hover, uri, '6:hv^4') == ResponseResult('null')
	assert app.line_info_unavailable

	// Diagnostics still use the compiler after it refuses the editor query.
	content := os.read_file(uri_to_path(uri)) or { '' }
	check := app.run_v_check(uri, content)
	assert check.len > 0, 'expected diagnostics from the dead-end stub'
	assert check[0].message.contains('stub check error')

	// Retired stays retired: no new process, no second notice.
	assert app.run_v_line_info(.hover, uri, '6:hv^4') == ResponseResult('null')
	assert app.line_info_unavailable
	assert app.captured_output.len == 1
	queries := os.read_lines(os.join_path(root, 'bin', 'queries.txt'))!
	assert queries.len == 1
}

// ============================================================================
// Tiered-diagnostics coverage for interop.v, diag_cache.v and run_command.v.
// Every test below names the production function it covers directly.
// ============================================================================

fn test_cov_hex_nibble_decodes_and_rejects() {
	assert (hex_nibble(`0`) or { 255 }) == 0, 'hex 0 decodes to 0'
	assert (hex_nibble(`9`) or { 255 }) == 9, 'hex 9 decodes to 9'
	assert (hex_nibble(`a`) or { 255 }) == 10, 'hex a decodes to 10'
	assert (hex_nibble(`f`) or { 255 }) == 15, 'hex f decodes to 15'
	assert (hex_nibble(`A`) or { 255 }) == 10, 'hex A decodes to 10'
	assert (hex_nibble(`F`) or { 255 }) == 15, 'hex F decodes to 15'
	if _ := hex_nibble(`g`) {
		assert false, 'g is not a hex digit'
	} else {
		assert true, 'g is rejected'
	}
	if _ := hex_nibble(`/`) {
		assert false, '/ is not a hex digit'
	} else {
		assert true, '/ is rejected'
	}
}

fn test_cov_percent_decode_keeps_invalid_escapes() {
	assert percent_decode('abc') == 'abc', 'no escape passes through'
	assert percent_decode('a%20b') == 'a b', '%20 decodes to a space'
	assert percent_decode('a%2Gb%') == 'a%2Gb%', 'invalid and trailing escapes are kept'
	assert percent_decode('100%25') == '100%', '%25 decodes to percent'
	assert percent_decode('%') == '%', 'lone percent is kept'
}

fn test_cov_path_byte_needs_escape_and_percent_encode_path() {
	assert !path_byte_needs_escape(`a`), 'lowercase is unreserved'
	assert !path_byte_needs_escape(`Z`), 'uppercase is unreserved'
	assert !path_byte_needs_escape(`0`), 'digit is unreserved'
	assert !path_byte_needs_escape(`-`), 'dash is unreserved'
	assert !path_byte_needs_escape(`/`), 'slash is kept as separator'
	assert !path_byte_needs_escape(`:`), 'colon is kept for drive letters'
	assert path_byte_needs_escape(` `), 'space must be escaped'
	assert path_byte_needs_escape(`#`), 'hash must be escaped'
	assert path_byte_needs_escape(`%`), 'percent must be escaped'
	assert path_byte_needs_escape(`\\`), 'backslash must be escaped'
	assert percent_encode_path('a b#c%d:e/f-._~') == 'a%20b%23c%25d:e/f-._~', 'encodes only reserved bytes'
}

fn test_cov_path_is_within_and_path_relative_to_wrappers() {
	assert path_is_within('/a/b/c', '/a/b'), 'child is within parent'
	assert path_is_within('/a/b', '/a/b'), 'directory is within itself'
	assert !path_is_within('/a/barley', '/a/bar'), 'sibling prefix is not within'
	assert !path_is_within('/a/b', ''), 'empty dir never contains'
	assert path_relative_to('/a/b/c', '/a/b') or { '' } == 'c', 'relative strips the prefix'
	assert path_relative_to('/a/b', '/a/b') or { 'x' } == '', 'equal paths give empty relative'
	if _ := path_relative_to('/other/file.v', '/a/b') {
		assert false, 'outside path must be none'
	} else {
		assert true, 'outside path is none'
	}
}

fn test_cov_make_unique_temp_path_tags_extension() {
	tagged := make_unique_temp_path('check', '/tmp/foo.v')
	assert tagged.contains('check'), 'tag names the purpose: ${tagged}'
	assert tagged.ends_with('.v'), 'extension is kept: ${tagged}'
	assert tagged.contains('foo'), 'base name is kept: ${tagged}'
	plain := make_unique_temp_path('work', '/tmp/foo')
	assert plain.ends_with('.v'), 'extensionless input defaults to .v: ${plain}'
	other := make_unique_temp_path('check', '/tmp/foo.v')
	assert other.contains('check'), 'a repeated call keeps the tag: ${other}'
	assert other.ends_with('.v'), 'a repeated call keeps the extension: ${other}'
}

fn test_cov_build_v_line_info_args_multifile_shape() {
	args := build_v_line_info_args_multifile('main.v', '10:gd^5')
	assert args == ['-w', '-check', '-nocolor', '-vls-mode', '-line-info', 'main.v:10:gd^5', '.'], 'multifile line-info argv is exact: ${args}'
}

fn test_cov_compiler_is_available_reports_exe_presence() {
	previous := os.getenv('VLS_V_COMMAND')
	defer {
		restore_v_command(previous)
	}
	base := os.join_path(os.temp_dir(), 'vls_cov_available_${os.getpid()}')
	interop_test_must_mkdir_all(base)
	defer {
		os.rmdir_all(base) or {}
	}
	real := os.join_path(base, 'v')
	interop_test_must_write_file(real, 'stub')
	os.setenv('VLS_V_COMMAND', real, true)
	assert compiler_is_available(), 'an existing configured compiler is available'
	os.setenv('VLS_V_COMMAND', os.join_path(base, 'no-such-compiler'), true)
	assert !compiler_is_available(), 'a missing configured compiler is unavailable'
}

fn test_cov_program_diagnostic_level_prefixes() {
	if level, message := program_diagnostic_level('builder error: redefinition of function `main`') {
		assert level == 'error', 'builder error maps to error'
		assert message == 'redefinition of function `main`', 'builder message is kept'
	} else {
		assert false, 'builder error must parse'
	}
	if level, _ := program_diagnostic_level('checker error: bad') {
		assert level == 'error', 'checker error maps to error'
	} else {
		assert false, 'checker error must parse'
	}
	if level, _ := program_diagnostic_level('parser error: bad') {
		assert level == 'error', 'parser error maps to error'
	} else {
		assert false, 'parser error must parse'
	}
	if level, _ := program_diagnostic_level('cgen error: bad') {
		assert level == 'error', 'cgen error maps to error'
	} else {
		assert false, 'cgen error must parse'
	}
	if level, message := program_diagnostic_level('error: plain failure') {
		assert level == 'error', 'plain error keeps its level'
		assert message == 'plain failure', 'plain error keeps its message'
	} else {
		assert false, 'plain error must parse'
	}
	if level, _ := program_diagnostic_level('warning: unused') {
		assert level == 'warning', 'warning keeps its level'
	} else {
		assert false, 'warning must parse'
	}
	if level, _ := program_diagnostic_level('notice: hint') {
		assert level == 'notice', 'notice keeps its level'
	} else {
		assert false, 'notice must parse'
	}
	if _, _ := program_diagnostic_level('/tmp/main.v:1:1: error: placed') {
		assert false, 'a placed diagnostic is not a program diagnostic'
	} else {
		assert true, 'a placed diagnostic is skipped'
	}
}

fn test_cov_quoted_words_extracts_both_quote_styles() {
	assert quoted_words('uses `alpha` plus "beta"') == ['alpha', 'beta'], 'backticks and double quotes are read'
	assert quoted_words('nothing quoted here') == [], 'unquoted text gives no words'
	assert quoted_words('empty `` quotes') == [], 'empty quotes give no words'
}

fn test_cov_program_diagnostic_place_keyword_order_and_fallback() {
	lines := ['module main', 'import lib', 'fn main() {']
	line_nr, col, len := program_diagnostic_place(lines, ['lib'], ['import ', 'module '])
	assert line_nr == 2, 'import keyword finds line 2, got ${line_nr}'
	assert col == 1, 'column starts at 1, got ${col}'
	assert len == 'import lib'.len, 'length covers the whole line, got ${len}'
	// Keywords are tried in order: fn first finds the function even though an
	// import of another word exists.
	ordered := ['import lib', 'fn main() {']
	line_fn, _, _ := program_diagnostic_place(ordered, ['main', 'lib'], ['fn ', 'import '])
	assert line_fn == 2, 'function keyword wins when listed first, got ${line_fn}'
	fallback_nr, fallback_col, fallback_len := program_diagnostic_place(lines, ['zzz'], [
		'import ',
		'fn ',
	])
	assert fallback_nr == 1, 'unknown words fall back to line 1, got ${fallback_nr}'
	assert fallback_col == 1, 'fallback column is 1, got ${fallback_col}'
	assert fallback_len == 'module main'.len, 'fallback covers the first line, got ${fallback_len}'
	empty_nr, empty_col, empty_len := program_diagnostic_place([]string{}, ['zzz'], ['fn '])
	assert empty_nr == 1 && empty_col == 1 && empty_len == 0, 'empty files anchor at 1:1 with length 0'
}

fn test_cov_diagnostic_source_path_is_valid_suffix_and_disk() {
	assert diagnostic_source_path_is_valid('main.v', ''), '.v is valid without a source dir'
	assert diagnostic_source_path_is_valid('run.vsh', ''), '.vsh is valid without a source dir'
	assert !diagnostic_source_path_is_valid('notes.txt', ''), '.txt is never a source'
	assert !diagnostic_source_path_is_valid('novtsuffix', ''), 'suffixless paths are rejected'
	base := os.join_path(os.temp_dir(), 'vls_cov_valid_${os.getpid()}')
	interop_test_must_mkdir_all(base)
	defer {
		os.rmdir_all(base) or {}
	}
	real := os.join_path(base, 'main.v')
	interop_test_must_write_file(real, 'module main\n')
	assert diagnostic_source_path_is_valid(real, base), 'an existing absolute file is valid'
	assert !diagnostic_source_path_is_valid(os.join_path(base, 'missing.v'), base), 'a missing file is invalid'
	assert diagnostic_source_path_is_valid('main.v', base), 'a relative file present on disk is valid'
	assert !diagnostic_source_path_is_valid('missing.v', base), 'a relative file missing on disk is invalid'
}

fn test_cov_parse_v_check_diagnostic_header_accepts_and_rejects() {
	if diag := parse_v_check_diagnostic_header('/tmp/main.v:3:7: error: boom', '') {
		assert diag.path == '/tmp/main.v', 'path is kept'
		assert diag.line_nr == 3, 'line is parsed'
		assert diag.col == 7, 'column is parsed'
		assert diag.message == 'boom', 'message is parsed'
		assert diag.level == 'error', 'level is parsed'
	} else {
		assert false, 'a plain header must parse'
	}
	if diag := parse_v_check_diagnostic_header('/tmp/main.v:3:7: builder error: broken', '') {
		assert diag.level == 'error', 'builder error maps to error, got ${diag.level}'
	} else {
		assert false, 'a builder header must parse'
	}
	if _ := parse_v_check_diagnostic_header('/tmp/main.v:3:x: error: boom', '') {
		assert false, 'a non-numeric column must be rejected'
	} else {
		assert true, 'a non-numeric column is rejected'
	}
	if _ := parse_v_check_diagnostic_header('/tmp/notes.txt:3:7: error: boom', '') {
		assert false, 'a non-V path must be rejected'
	} else {
		assert true, 'a non-V path is rejected'
	}
	if _ := parse_v_check_diagnostic_header('just some log line', '') {
		assert false, 'a log line must be rejected'
	} else {
		assert true, 'a log line is rejected'
	}
}

fn test_cov_decimal_text_is_valid_cases() {
	assert decimal_text_is_valid('0'), 'zero is valid'
	assert decimal_text_is_valid('123'), 'digits are valid'
	assert !decimal_text_is_valid(''), 'empty text is invalid'
	assert !decimal_text_is_valid('12a'), 'letters are invalid'
	assert !decimal_text_is_valid('-3'), 'a sign is invalid'
}

fn test_cov_v_diagnostic_underline_len_cases() {
	assert v_diagnostic_underline_len('      |   ~~~') == 3, 'tildes measure the span'
	assert v_diagnostic_underline_len('      |   ^^^') == 3, 'carets measure the span'
	assert v_diagnostic_underline_len('no separator here') == 0, 'a line without a pipe gives 0'
	assert v_diagnostic_underline_len('  |   ') == 0, 'a blank marker gives 0'
	assert v_diagnostic_underline_len('  | ~~xx') == 0, 'mixed markers give 0'
}

fn test_cov_resolve_compiler_timeout_ms_env_override() {
	previous := os.getenv('VLS_TIMEOUT_MS')
	defer {
		if previous == '' {
			os.unsetenv('VLS_TIMEOUT_MS')
		} else {
			os.setenv('VLS_TIMEOUT_MS', previous, true)
		}
	}
	os.unsetenv('VLS_TIMEOUT_MS')
	assert resolve_compiler_timeout_ms() == 30000, 'the default timeout is 30s'
	os.setenv('VLS_TIMEOUT_MS', '1500', true)
	assert resolve_compiler_timeout_ms() == 1500, 'a positive override wins'
	os.setenv('VLS_TIMEOUT_MS', '0', true)
	assert resolve_compiler_timeout_ms() == 30000, 'zero falls back to the default'
	os.setenv('VLS_TIMEOUT_MS', '-5', true)
	assert resolve_compiler_timeout_ms() == 30000, 'a negative value falls back to the default'
	os.setenv('VLS_TIMEOUT_MS', 'abc', true)
	assert resolve_compiler_timeout_ms() == 30000, 'a non-numeric value falls back to the default'
}

fn test_cov_compilation_overlay_root_and_work_dir() {
	base := os.join_path(os.temp_dir(), 'vls_cov_root_${os.getpid()}')
	plain := os.join_path(base, 'plain')
	proj := os.join_path(base, 'proj')
	sub := os.join_path(proj, 'repo', 'deeper')
	interop_test_must_mkdir_all(sub)
	interop_test_must_mkdir_all(plain)
	interop_test_must_write_file(os.join_path(proj, 'v.mod'), "Module {\n\tname: 'covroot'\n}\n")
	plain_file := os.join_path(plain, 'main.v')
	interop_test_must_write_file(plain_file, 'module main\n')
	assert compilation_overlay_root(plain_file) == normalize_overlay_path(plain), 'loose files overlay from their own dir'
	proj_file := os.join_path(sub, 'more.v')
	interop_test_must_write_file(proj_file, 'module main\n')
	assert compilation_overlay_root(proj_file) == normalize_overlay_path(proj), 'v.mod files overlay from the project root'
	assert compilation_work_dir(plain_file) == normalize_overlay_path(plain), 'loose files check from their own dir'
	assert compilation_work_dir(proj_file) == normalize_overlay_path(sub), 'unlisted subdirs check from their own dir'
	os.rmdir_all(base) or {}
	listed_base := os.join_path(os.temp_dir(), 'vls_cov_subdirs_${os.getpid()}')
	listed_proj := os.join_path(listed_base, 'proj')
	listed_sub := os.join_path(listed_proj, 'repo')
	interop_test_must_mkdir_all(listed_sub)
	interop_test_must_write_file(os.join_path(listed_proj, 'v.mod'), "Module {\n\tname: 'covsub'\n\tsubdirs: ['repo']\n}\n")
	listed_file := os.join_path(listed_sub, 'repo.v')
	interop_test_must_write_file(listed_file, 'module main\n')
	assert compilation_work_dir(listed_file) == normalize_overlay_path(listed_proj), 'listed subdirs check from the program root'
	os.rmdir_all(listed_base) or {}
}

fn test_cov_should_use_compilation_overlay_branches() {
	base := os.join_path(os.temp_dir(), 'vls_cov_should_${os.getpid()}')
	interop_test_must_mkdir_all(base)
	defer {
		os.rmdir_all(base) or {}
	}
	lone := os.join_path(base, 'lone.v')
	interop_test_must_write_file(lone, 'module main\n')
	assert !should_use_compilation_overlay(lone, 1), 'a lone file with one buffer needs no overlay'
	assert should_use_compilation_overlay(lone, 2), 'two open buffers need an overlay'
	sibling := os.join_path(base, 'sibling.v')
	interop_test_must_write_file(sibling, 'module main\n')
	assert should_use_compilation_overlay(lone, 1), 'a sibling module file needs an overlay'
	interop_test_must_write_file(os.join_path(base, 'v.mod'), "Module {\n\tname: 'covshould'\n}\n")
	assert should_use_compilation_overlay(lone, 1), 'a v.mod project needs an overlay'
}

fn test_cov_resolve_local_module_dir_variants() {
	base := os.join_path(os.temp_dir(), 'vls_cov_localmod_${os.getpid()}')
	prog := os.join_path(base, 'prog')
	interop_test_must_mkdir_all(os.join_path(prog, 'a', 'b'))
	defer {
		os.rmdir_all(base) or {}
	}
	if got := resolve_local_module_dir('a.b', prog, '') {
		assert got == normalize_overlay_path(os.join_path(prog, 'a', 'b')), 'dotted imports resolve below the program'
	} else {
		assert false, 'a.b must resolve below the program'
	}
	if _ := resolve_local_module_dir('missing', prog, '') {
		assert false, 'an unknown module must be none'
	} else {
		assert true, 'an unknown module is none'
	}
	// A v.mod root named proj serves proj.a from its own a/ directory.
	root := os.join_path(base, 'proj')
	interop_test_must_mkdir_all(os.join_path(root, 'a'))
	if got := resolve_local_module_dir('proj.a', prog, root) {
		assert got == normalize_overlay_path(os.join_path(root, 'a')), 'the project prefix resolves below the v.mod root'
	} else {
		assert false, 'proj.a must resolve below the v.mod root'
	}
}

fn test_cov_v_files_in_and_source_text_and_has_sibling() {
	base := os.join_path(os.temp_dir(), 'vls_cov_vfiles_${os.getpid()}')
	interop_test_must_mkdir_all(base)
	defer {
		os.rmdir_all(base) or {}
	}
	main_file := os.join_path(base, 'main.v')
	other_file := os.join_path(base, 'other.v')
	interop_test_must_write_file(main_file, 'module main\n')
	interop_test_must_write_file(other_file, 'module main\n')
	interop_test_must_write_file(os.join_path(base, 'skip_test.v'), 'module main\n')
	interop_test_must_write_file(os.join_path(base, 'keep_test_test.v'), 'module main\n')
	main_uri := path_to_uri(main_file)
	mut app := &App{
		open_files: {
			main_uri:                                 'buffer wins'
			path_to_uri(os.join_path(base, 'new.v')): 'unsaved module'
		}
	}
	files := app.v_files_in(normalize_overlay_path(base))
	assert normalize_overlay_path(main_file) in files, 'disk files are listed'
	assert normalize_overlay_path(other_file) in files, 'sibling files are listed'
	assert files.any(it.ends_with('new.v')), 'unsaved buffers are listed'
	assert !files.any(it.ends_with('keep_test_test.v')), 'test files are left out'
	assert app.source_text(normalize_overlay_path(main_file)) == 'buffer wins', 'open buffers win over disk'
	assert app.source_text(normalize_overlay_path(other_file)) == 'module main\n', 'closed files read from disk'
	assert app.source_text(normalize_overlay_path(os.join_path(base, 'gone.v'))) == '', 'missing files read as empty'
	assert has_sibling_v_files(base, main_file), 'a sibling .v file is detected'
	lone_dir := os.join_path(base, 'lone')
	interop_test_must_mkdir_all(lone_dir)
	lone_file := os.join_path(lone_dir, 'only.v')
	interop_test_must_write_file(lone_file, 'module main\n')
	assert !has_sibling_v_files(lone_dir, lone_file), 'a lone file has no siblings'
	assert !has_sibling_v_files(os.join_path(base, 'no-such-dir'), lone_file), 'a missing dir has no siblings'
}

fn test_cov_program_reaches_is_program_dir_imports_local() {
	base := os.join_path(os.temp_dir(), 'vls_cov_reaches_${os.getpid()}')
	interop_test_must_mkdir_all(os.join_path(base, 'lib'))
	interop_test_must_mkdir_all(os.join_path(base, 'lone'))
	defer {
		os.rmdir_all(base) or {}
	}
	interop_test_must_write_file(os.join_path(base, 'main.v'), 'module main\n\nimport lib\n\nfn main() {}\n')
	interop_test_must_write_file(os.join_path(base, 'lib', 'lib.v'), 'module lib\n')
	interop_test_must_write_file(os.join_path(base, 'lone', 'lone.v'), 'module lone\n')
	interop_test_must_write_file(os.join_path(base, 'plain.v'), 'module main\n\nfn main() {}\n')
	lib_dir := normalize_overlay_path(os.join_path(base, 'lib'))
	lone_dir := normalize_overlay_path(os.join_path(base, 'lone'))
	root := normalize_overlay_path(base)
	mut app := &App{
		open_files: map[string]string{}
	}
	assert app.program_reaches(root, '', lib_dir), 'the program reaches its imported module'
	assert !app.program_reaches(root, '', lone_dir), 'the program does not reach an unimported module'
	assert !app.program_reaches(lib_dir, '', lone_dir), 'a library dir is not a program'
	assert app.is_program_dir(root), 'a dir with module main is a program dir'
	assert !app.is_program_dir(lib_dir), 'a library dir is not a program dir'
	assert app.imports_local_module(os.join_path(base, 'main.v'), root), 'main.v imports a local module'
	assert !app.imports_local_module(os.join_path(base, 'plain.v'), root), 'a file without local imports needs no program check'
}

fn test_cov_prepare_compilation_overlay_in_and_with_and_line_info() {
	base := os.join_path(os.temp_dir(), 'vls_cov_prep_${os.getpid()}')
	proj := os.join_path(base, 'proj')
	interop_test_must_mkdir_all(proj)
	work := os.join_path(base, 'work')
	interop_test_must_mkdir_all(work)
	defer {
		os.rmdir_all(base) or {}
	}
	main_file := os.join_path(proj, 'main.v')
	interop_test_must_write_file(main_file, 'module main\n')
	main_uri := path_to_uri(main_file)
	unsaved := 'module main\n\nfn unsaved() {}\n'
	mut app := &App{
		temp_dir:   work
		open_files: {
			main_uri: unsaved
		}
	}
	overlay := app.prepare_compilation_overlay_in(main_file, proj) or {
		assert false, 'prepare in must succeed: ${err}'
		return
	}
	defer {
		os.rmdir_all(overlay.temp_root) or {}
	}
	assert os.read_file(overlay.temp_source_file) or { '' } == unsaved, 'the buffer is materialized'
	assert overlay.source_work_dir == normalize_overlay_path(proj), 'the work dir is kept'
	with_overlay := app.prepare_compilation_overlay_with(main_file, proj, map[string]string{}) or {
		assert false, 'prepare with must succeed: ${err}'
		return
	}
	defer {
		os.rmdir_all(with_overlay.temp_root) or {}
	}
	assert with_overlay.source_work_dir == normalize_overlay_path(proj), 'prepare with keeps the work dir'
	line_overlay := app.prepare_line_info_overlay(main_file, proj) or {
		assert false, 'line info overlay must succeed: ${err}'
		return
	}
	defer {
		os.rmdir_all(line_overlay.temp_root) or {}
	}
	assert os.read_file(line_overlay.temp_source_file) or { '' } == unsaved, 'line info overlay keeps the buffer'
	// A work dir outside the source tree cannot hold the file.
	if _ := app.prepare_compilation_overlay_with(main_file, os.join_path(base, 'elsewhere'), map[string]string{}) {
		assert false, 'an outside work dir must fail'
	} else {
		assert true, 'an outside work dir fails'
	}
}

fn test_cov_program_open_files_maps_program_members() {
	base := os.join_path(os.temp_dir(), 'vls_cov_progfiles_${os.getpid()}')
	interop_test_must_mkdir_all(base)
	other_dir := os.join_path(base, 'other')
	interop_test_must_mkdir_all(other_dir)
	defer {
		os.rmdir_all(base) or {}
	}
	main_file := os.join_path(base, 'main.v')
	other_file := os.join_path(base, 'other.v')
	far_file := os.join_path(other_dir, 'far.v')
	for path in [main_file, other_file, far_file] {
		interop_test_must_write_file(path, 'module main\n')
	}
	main_uri := path_to_uri(main_file)
	other_uri := path_to_uri(other_file)
	far_uri := path_to_uri(far_file)
	mut app := &App{
		open_files: {
			main_uri:  'module main\n'
			other_uri: 'module main\n'
			far_uri:   'module main\n'
		}
	}
	overlay := CompilationOverlay{
		source_root:      normalize_overlay_path(base)
		temp_work_dir:    normalize_overlay_path(base)
		source_work_dir:  normalize_overlay_path(base)
		temp_source_file: normalize_overlay_path(main_file)
	}
	got := app.program_open_files(normalize_overlay_path(main_file), overlay)
	assert got.len == 1, 'only the other program file is mapped, got ${got.len}'
	assert got[normalized_index_path(normalize_overlay_path(other_file))] == other_uri, 'the other file maps to its uri'
}

fn test_cov_split_check_errors_single_and_program_paths() {
	base := os.join_path(os.temp_dir(), 'vls_cov_split_${os.getpid()}')
	src := os.join_path(base, 'src')
	overlay_root := os.join_path(base, 'overlay')
	interop_test_must_mkdir_all(src)
	interop_test_must_mkdir_all(overlay_root)
	defer {
		os.rmdir_all(base) or {}
	}
	main_src := os.join_path(src, 'main.v')
	other_src := os.join_path(src, 'other.v')
	interop_test_must_write_file(main_src, 'module main\n')
	interop_test_must_write_file(other_src, 'module main\n')
	main_tmp := os.join_path(overlay_root, 'main.v')
	other_tmp := os.join_path(overlay_root, 'other.v')
	interop_test_must_write_file(main_tmp, 'module main\n')
	interop_test_must_write_file(other_tmp, 'module main\n')
	single_out := '${main_src}:2:3: error: boom\n'
	single := split_check_errors(single_out, src, main_src, false, CompilationOverlay{}, main_src, map[string]string{},
		src)
	assert single.file.len == 1, 'single-file output keeps its diagnostic'
	assert single.parsed == 1, 'single-file parsed counts the diagnostic'
	assert single.file[0].message == 'boom', 'single-file message is kept'
	overlay := CompilationOverlay{
		source_root:         normalize_overlay_path(src)
		source_display_root: normalize_overlay_path(src)
		temp_root:           normalize_overlay_path(overlay_root)
		source_work_dir:     normalize_overlay_path(src)
		temp_work_dir:       normalize_overlay_path(overlay_root)
		temp_source_file:    normalize_overlay_path(main_tmp)
	}
	other_uri := 'file:///other.v'
	program_uris := {
		normalized_index_path(normalize_overlay_path(other_src)): other_uri
	}
	multi_out := '${main_tmp}:2:3: error: boom\n${other_tmp}:4:1: warning: slow\n'
	multi := split_check_errors(multi_out, overlay_root, main_tmp, true, overlay, main_src,
		program_uris, overlay_root)
	assert multi.parsed == 2, 'program output parses both diagnostics, got ${multi.parsed}'
	assert multi.file.len == 1, 'only the requested file is kept, got ${multi.file.len}'
	assert multi.file[0].path == main_src, 'kept errors point at the real path'
	assert multi.program[other_uri].len == 1, 'the other program file gets its diagnostic'
	assert multi.program[other_uri][0].level == 'warning', 'levels survive the split'
}

fn test_cov_new_overlay_copy_budget_and_try_reserve() {
	mut budget := new_overlay_copy_budget()
	assert budget.max_files == 4096, 'the file cap is 4096'
	assert budget.max_bytes == u64(64 * 1024 * 1024), 'the byte cap is 64MiB'
	base := os.join_path(os.temp_dir(), 'vls_cov_budget_${os.getpid()}')
	interop_test_must_mkdir_all(base)
	defer {
		os.rmdir_all(base) or {}
	}
	small := os.join_path(base, 'small.v')
	content := 'module main\n'
	interop_test_must_write_file(small, content)
	assert budget.try_reserve(small), 'a small file fits the budget'
	assert budget.files == 1, 'the file count moves'
	assert budget.bytes == u64(content.len), 'the byte count moves'
	mut tiny := OverlayCopyBudget{
		max_files: 1
		max_bytes: 1024
	}
	assert tiny.try_reserve(small), 'one file fits a cap of one'
	assert !tiny.try_reserve(small), 'a second file breaks the file cap'
	mut bytes := OverlayCopyBudget{
		max_files: 10
		max_bytes: 4
	}
	assert !bytes.try_reserve(small), 'an over-size file breaks the byte cap'
	assert bytes.bytes == 0, 'a refused reservation moves nothing'
}

fn test_cov_overlay_path_in_and_has_descendant_wrappers() {
	assert overlay_path_in('src/main.v', ['src/main.v']), 'an exact path is in the set'
	assert !overlay_path_in('src/other.v', ['src/main.v']), 'another path is not in the set'
	assert overlay_path_has_descendant('src', ['src/main.v']), 'a parent has a descendant in the set'
	assert !overlay_path_has_descendant('src/main.v', ['src']), 'a file has no descendant in a parent set'
	assert !overlay_path_in('src/main.v', []), 'an empty set contains nothing'
}

fn test_cov_create_links_and_materialize_overlay_file() {
	base := os.join_path(os.temp_dir(), 'vls_cov_links_${os.getpid()}')
	interop_test_must_mkdir_all(base)
	defer {
		os.rmdir_all(base) or {}
	}
	source := os.join_path(base, 'source.v')
	interop_test_must_write_file(source, 'module main\n')
	linked := os.join_path(base, 'linked.v')
	create_overlay_symlink(source, linked) or {
		// Symlinks need privileges on some machines; the fallback below is the
		// portable assertion.
		return
	}
	assert os.exists(linked), 'a symlinked overlay entry exists'
	hard := os.join_path(base, 'hard.v')
	create_overlay_hard_link(source, hard) or {
		assert false, 'a hard link must be created: ${err}'
		return
	}
	assert os.is_file(hard), 'a hard-linked overlay entry is a file'
	mut budget := new_overlay_copy_budget()
	materialized := materialize_overlay_file(source, os.join_path(base, 'mat.v'), mut budget) or {
		assert false, 'materialize must succeed: ${err}'
		return
	}
	assert materialized, 'a linkable file materializes'
	assert budget.files == 0, 'a linked file costs no budget'
	mut empty := OverlayCopyBudget{
		max_files: 0
		max_bytes: 0
	}
	denied := materialize_overlay_file_with_linker(source, os.join_path(base, 'denied.v'), deny_overlay_symlink, mut
		empty) or {
		assert false, 'an exhausted budget must not fail: ${err}'
		return
	}
	assert !denied, 'an exhausted budget skips the file'
	assert !os.exists(os.join_path(base, 'denied.v')), 'a skipped file is not written'
}

// test_overlay_untracked_link_links_files_without_elevation checks that an
// untracked project file is linked into the overlay on Windows, where symlinks
// need privileges. The old symlink-only linker copied each file instead.
fn test_overlay_untracked_link_links_files_without_elevation() {
	$if !windows {
		return
	}
	base := os.join_path(os.temp_dir(), 'vls_untracked_link_${os.getpid()}')
	interop_test_must_mkdir_all(base)
	defer {
		os.rmdir_all(base) or {}
	}
	source := os.join_path(base, 'source.v')
	interop_test_must_write_file(source, 'module main\n')
	target := os.join_path(base, 'target.v')
	create_overlay_untracked_link(source, target) or {
		assert false, 'an untracked file must be linkable: ${err}'
		return
	}
	assert os.is_file(target), 'the linked overlay entry is a file'
	assert (os.read_file(target) or { '' }) == 'module main\n', 'the link reads as the source'
}

fn test_cov_local_import_rel_dirs_closure() {
	base := os.join_path(os.temp_dir(), 'vls_cov_imports_${os.getpid()}')
	root := os.join_path(base, 'proj')
	interop_test_must_mkdir_all(os.join_path(root, 'mathutil', 'inner'))
	defer {
		os.rmdir_all(base) or {}
	}
	main_content := 'module main\n\nimport mathutil\n'
	interop_test_must_write_file(os.join_path(root, 'main.v'), main_content)
	interop_test_must_write_file(os.join_path(root, 'mathutil', 'mathutil.v'), 'module mathutil\n\nimport mathutil.inner\n')
	interop_test_must_write_file(os.join_path(root, 'mathutil', 'inner', 'inner.v'), 'module inner\n')
	main_uri := path_to_uri(os.join_path(root, 'main.v'))
	tracked := {
		main_uri: main_content
	}
	got := local_import_rel_dirs(normalize_overlay_path(root), normalize_overlay_path(root), tracked)
	assert 'mathutil' in got, 'a directly imported module is found: ${got}'
	assert 'mathutil/inner' in got, 'a transitively imported module is found: ${got}'
	empty := local_import_rel_dirs(normalize_overlay_path(root), normalize_overlay_path(root), map[string]string{})
	assert empty.len == 0, 'no buffers means no imports'
}

fn test_cov_parse_embed_and_vmodroot_paths() {
	content := 'module main\n\nconst a = \$embed_file(\'assets/a.json\')\nconst b = \$embed_file( "assets/b.txt" )\nconst c = \$embed_file(r\'assets/c.dat\')\n'
	embed := parse_embed_file_literal_paths(content)
	assert embed == ['assets/a.json', 'assets/b.txt', 'assets/c.dat'], 'quoted embed paths are read: ${embed}'
	assert parse_embed_file_literal_paths('no marker here') == [], 'missing markers give nothing'
	assert parse_embed_file_literal_paths('\$embed_file without a call') == [], 'a bare marker gives nothing'
	flagged := "module main\n#flag -I @VMODROOT/thirdparty/native\n// uses @VMODROOT/thirdparty/lib/lib.h\nconst x = \$embed_file('thirdparty/native/embedded.json')"
	thirdparty := parse_vmodroot_thirdparty_paths(flagged)
	assert thirdparty == ['@VMODROOT/thirdparty/native', '@VMODROOT/thirdparty/lib/lib.h'], 'vmodroot references are read: ${thirdparty}'
	assert parse_vmodroot_thirdparty_paths('nothing here') == [], 'missing vmodroot markers give nothing'
}

fn test_cov_resolve_thirdparty_overlay_reference_cases() {
	base := os.join_path(os.temp_dir(), 'vls_cov_third_${os.getpid()}')
	root := os.join_path(base, 'proj')
	lib := os.join_path(root, 'thirdparty', 'lib')
	interop_test_must_mkdir_all(lib)
	defer {
		os.rmdir_all(base) or {}
	}
	header := os.join_path(lib, 'lib.h')
	interop_test_must_write_file(header, '#define X 1\n')
	source_file := os.join_path(root, 'main.v')
	interop_test_must_write_file(source_file, 'module main\n')
	if got := resolve_thirdparty_overlay_reference('@VMODROOT/thirdparty/lib/lib.h', source_file, normalize_overlay_path(root)) {
		assert got == 'thirdparty/lib/lib.h', 'vmodroot references resolve, got ${got}'
	} else {
		assert false, 'a present thirdparty file must resolve'
	}
	if got := resolve_thirdparty_overlay_reference('thirdparty/lib/lib.h', source_file, normalize_overlay_path(root)) {
		assert got == 'thirdparty/lib/lib.h', 'relative references resolve from the source dir, got ${got}'
	} else {
		assert false, 'a relative thirdparty file must resolve'
	}
	if _ := resolve_thirdparty_overlay_reference('@VMODROOT/thirdparty/lib/missing.h', source_file, normalize_overlay_path(root)) {
		assert false, 'a missing thirdparty file must be none'
	} else {
		assert true, 'a missing thirdparty file is none'
	}
	if _ := resolve_thirdparty_overlay_reference('/abs/thirdparty/lib/lib.h', source_file, normalize_overlay_path(root)) {
		assert false, 'an absolute reference must be none'
	} else {
		assert true, 'an absolute reference is none'
	}
	if _ := resolve_thirdparty_overlay_reference('@VEXEROOT/thirdparty/lib/lib.h', source_file, normalize_overlay_path(root)) {
		assert false, 'a vexeroot reference must be none'
	} else {
		assert true, 'a vexeroot reference is none'
	}
	interop_test_must_write_file(os.join_path(root, 'plain.v'), 'module main\n')
	if _ := resolve_thirdparty_overlay_reference('plain.v', source_file, normalize_overlay_path(root)) {
		assert false, 'a non-thirdparty reference must be none'
	} else {
		assert true, 'a non-thirdparty reference is none'
	}
}

fn test_cov_referenced_thirdparty_rel_paths_collects() {
	base := os.join_path(os.temp_dir(), 'vls_cov_refthird_${os.getpid()}')
	root := os.join_path(base, 'proj')
	lib := os.join_path(root, 'thirdparty', 'lib')
	interop_test_must_mkdir_all(lib)
	defer {
		os.rmdir_all(base) or {}
	}
	interop_test_must_write_file(os.join_path(lib, 'embedded.json'), '{}\n')
	main_content := "module main\n#flag -I @VMODROOT/thirdparty/lib\nconst x = \$embed_file('thirdparty/lib/embedded.json')\n"
	main_file := os.join_path(root, 'main.v')
	interop_test_must_write_file(main_file, main_content)
	got := referenced_thirdparty_rel_paths(normalize_overlay_path(root), normalize_overlay_path(root), {
		path_to_uri(main_file): main_content
	}, []string{})
	assert got.contains('thirdparty/lib/embedded.json'), 'embed references are collected: ${got}'
	assert got == got.clone().sorted(), 'references are sorted'
}

fn test_cov_is_overlay_compilation_file_suffixes() {
	assert is_overlay_compilation_file('v.mod'), 'the manifest is a compilation file'
	assert is_overlay_compilation_file('main.v'), '.v is a compilation file'
	assert is_overlay_compilation_file('run.vsh'), '.vsh is a compilation file'
	assert is_overlay_compilation_file('native.h'), '.h is a compilation file'
	assert is_overlay_compilation_file('lib.a'), '.a is a compilation file'
	assert !is_overlay_compilation_file('notes.txt'), '.txt is an asset'
	assert !is_overlay_compilation_file('data.json'), '.json is an asset'
	assert !is_overlay_compilation_file('README.md'), '.md is an asset'
}

fn test_cov_copy_bounded_overlay_entry_pass_cycle_and_filter() {
	base := os.join_path(os.temp_dir(), 'vls_cov_pass_${os.getpid()}')
	src := os.join_path(base, 'src')
	dst := os.join_path(base, 'dst')
	interop_test_must_mkdir_all(os.join_path(src, '.git'))
	interop_test_must_mkdir_all(dst)
	defer {
		os.rmdir_all(base) or {}
	}
	interop_test_must_write_file(os.join_path(src, 'main.v'), 'module main\n')
	interop_test_must_write_file(os.join_path(src, 'notes.txt'), 'asset\n')
	interop_test_must_write_file(os.join_path(src, '.git', 'hidden.v'), 'module hidden\n')
	mut budget := new_overlay_copy_budget()
	mut visited := map[string]bool{}
	compilation := copy_bounded_overlay_entry_pass(src, dst, true, mut budget, mut visited) or {
		assert false, 'the compilation pass must succeed: ${err}'
		return
	}
	assert compilation == 1, 'only the .v file copies in the compilation pass, got ${compilation}'
	assert os.is_file(os.join_path(dst, 'main.v')), 'the compilation file lands'
	assert !os.exists(os.join_path(dst, '.git', 'hidden.v')), 'excluded dirs never copy'
	again := copy_bounded_overlay_entry_pass(src, dst, true, mut budget, mut visited) or {
		assert false, 'a repeated pass must succeed: ${err}'
		return
	}
	assert again == 0, 'visited dirs and existing targets copy nothing, got ${again}'
	mut assets_visited := map[string]bool{}
	assets := copy_bounded_overlay_entry_pass(src, os.join_path(base, 'assets'), false, mut budget, mut
		assets_visited) or {
		assert false, 'the asset pass must succeed: ${err}'
		return
	}
	assert assets == 1, 'only the asset copies in the asset pass, got ${assets}'
}

fn test_cov_materialize_referenced_thirdparty_inputs_copies() {
	base := os.join_path(os.temp_dir(), 'vls_cov_matthird_${os.getpid()}')
	src := os.join_path(base, 'src')
	dst := os.join_path(base, 'dst')
	lib := os.join_path(src, 'thirdparty', 'lib')
	interop_test_must_mkdir_all(lib)
	interop_test_must_mkdir_all(dst)
	defer {
		os.rmdir_all(base) or {}
	}
	interop_test_must_write_file(os.join_path(lib, 'lib.v'), 'module lib\n')
	interop_test_must_write_file(os.join_path(lib, 'notes.txt'), 'asset\n')
	mut budget := new_overlay_copy_budget()
	materialize_referenced_thirdparty_inputs(normalize_overlay_path(src), os.join_path(dst, ''), [
		'thirdparty/lib',
	], mut budget) or {
		assert false, 'materialize must succeed: ${err}'
		return
	}
	assert os.is_file(os.join_path(dst, 'thirdparty', 'lib', 'lib.v')), 'referenced compilation inputs copy'
	assert !os.exists(os.join_path(dst, 'thirdparty', 'lib', 'notes.txt')), 'assets do not copy for dir references'
}

fn test_cov_own_overlay_dirs_creates_missing_chain() {
	base := os.join_path(os.temp_dir(), 'vls_cov_own_${os.getpid()}')
	src := os.join_path(base, 'src')
	tmp := os.join_path(base, 'tmp')
	interop_test_must_mkdir_all(os.join_path(src, 'a', 'b'))
	interop_test_must_mkdir_all(tmp)
	defer {
		os.rmdir_all(base) or {}
	}
	mut budget := new_overlay_copy_budget()
	owned := own_overlay_dirs(normalize_overlay_path(src), tmp, 'a/b', mut budget) or {
		assert false, 'own must succeed: ${err}'
		return
	}
	assert owned.len == 0, 'created dirs need no link replacement, got ${owned}'
	assert os.is_dir(os.join_path(tmp, 'a', 'b')), 'the missing chain is created'
}

fn test_cov_compiler_hover_augments_and_falls_back() {
	payload := '{"contents":{"kind":"markdown","value":"fn helper()"}}'
	payload_hover := compiler_hover(payload, '')
	assert payload_hover is Hover, 'a compiler payload answers hover'
	augmented := compiler_hover(payload, 'extra docs')
	assert augmented is Hover, 'augmented hover stays hover'
	if augmented is Hover {
		assert (augmented as Hover).contents.value.contains('fn helper()'), 'the compiler value is kept'
		assert (augmented as Hover).contents.value.contains('extra docs'), 'missing docs are appended'
	}
	unchanged := compiler_hover(payload, 'fn helper()')
	assert unchanged is Hover, 'unchanged hover stays hover'
	if unchanged is Hover {
		assert !(unchanged as Hover).contents.value.contains('\n\nfn helper()'), 'present docs are not duplicated'
	}
	doc_only := compiler_hover('{}', 'vdoc comment')
	assert doc_only is Hover, 'docs alone answer hover'
	if doc_only is Hover {
		assert (doc_only as Hover).contents.value == 'vdoc comment', 'docs alone answer hover'
	}
	assert compiler_hover('', '') == ResponseResult('null'), 'no payload and no docs answer null'
}

fn test_cov_line_info_result_branches() {
	base := os.join_path(os.temp_dir(), 'vls_cov_lires_${os.getpid()}')
	interop_test_must_mkdir_all(base)
	defer {
		os.rmdir_all(base) or {}
	}
	source := os.join_path(base, 'main.v')
	content := 'module main\n\nfn helper() {}\n\nfn main() {\n\thelper()\n}\n'
	interop_test_must_write_file(source, content)
	uri := path_to_uri(source)
	mut app := &App{
		open_files: {
			uri: content
		}
	}
	overlay := CompilationOverlay{}
	completion := app.line_info_result(.completion, uri, '6:1', '{"details":[{"label":"println","kind":3},{"label":"+op","kind":3}]}',
		false, '', overlay, '')
	if completion is []Detail {
		assert (completion as []Detail).len == 1, 'operator completions are filtered'
		assert (completion as []Detail)[0].label == 'println', 'code completions are kept'
	} else {
		assert false, 'completion must decode to details'
	}
	assert app.line_info_result(.signature_help, uri, '1:1', '{"signatures":[]}', false, '', overlay,
		'') == ResponseResult('null'), 'an empty signature answers null'
	sig := app.line_info_result(.signature_help, uri, '1:1', '{"signatures":[{"label":"fn f()","parameters":[]}],"activeSignature":0}',
		false, '', overlay, '')
	assert sig is SignatureHelp, 'a found signature answers help'
	hover := app.line_info_result(.hover, uri, '4:hv^1', '{"contents":{"kind":"markdown","value":"fn helper()"}}',
		false, '', overlay, '')
	assert hover is Hover, 'a compiler hover answers hover'
	assert app.line_info_result(.inlay_hint, uri, '1:1', '', false, '', overlay, '') == ResponseResult('null'), 'an empty inlay answer is null'
	hints := app.line_info_result(.inlay_hint, uri, '1:1', '{"inlay_hints":[{"line":0,"col":1,"label":": int","kind":1,"tooltip":""}]}',
		false, '', overlay, '')
	assert hints is []InlayHint, 'inlay payload decodes to hints'
	assert app.line_info_result(.definition, uri, '1:1', '', false, '', overlay, '') == ResponseResult('null'), 'an empty definition is null'
	definition := app.line_info_result(.definition, uri, '1:1', '${source}:3:5', false, '', overlay,
		'')
	assert definition is Location, 'a definition maps to a location'
	if definition is Location {
		assert (definition as Location).uri == uri, 'the definition reuses the open uri'
		assert (definition as Location).range.start.line == 2, 'definition lines are zero-based'
	}
}

fn test_cov_run_v_argv_cancelled_branches() {
	cancelled := run_v_argv_cancelled(['-check', '.'], '', fn () bool {
		return true
	})
	assert cancelled.exit_code == diagnostics_check_cancelled, 'a cancelled check reports cancellation'
	missing_dir := os.join_path(os.temp_dir(), 'vls_cov_nodir_${os.getpid()}')
	missing := run_v_argv_cancelled(['-check', '.'], missing_dir, fn () bool {
		return false
	})
	assert missing.exit_code != 0, 'a missing work dir fails'
	assert missing.output.contains('Working dir does not exist'), 'a missing work dir is reported'
	previous := os.getenv('VLS_V_COMMAND')
	defer {
		restore_v_command(previous)
	}
	os.setenv('VLS_V_COMMAND', os.join_path(os.temp_dir(), 'vls_cov_no_compiler_${os.getpid()}'), true)
	base := os.join_path(os.temp_dir(), 'vls_cov_argv_${os.getpid()}')
	interop_test_must_mkdir_all(base)
	defer {
		os.rmdir_all(base) or {}
	}
	gone := run_v_argv_cancelled(['-check', '.'], base, fn () bool {
		return false
	})
	assert gone.exit_code != 0, 'a missing compiler fails'
	assert gone.output.contains('not found'), 'a missing compiler is reported: ${gone.output}'
}

fn test_cov_run_v_line_info_once_singlefile_via_stub() {
	$if windows {
		// The stand-in compiler is a POSIX shell script.
		return
	}
	previous := os.getenv('VLS_V_COMMAND')
	mut app, uri, root := line_info_stub_app('vls_cov_once', line_info_and_check_stub)
	defer {
		restore_v_command(previous)
		os.rmdir_all(root) or {}
	}
	work_dir := os.dir(uri_to_path(uri))
	result := app.run_v_line_info_once(.hover, uri, '6:hv^4', work_dir)
	assert !app.line_info_unavailable
	assert result is Hover, 'a direct single-file lookup answers hover'
	if result is Hover {
		assert (result as Hover).contents.value.contains('fn helper()'), 'the stub payload is kept'
	}
}

fn test_cov_run_v_line_info_pooled_returns_none_when_retired() {
	mut missing_app := App{
		line_info_mode: .missing
	}
	if _ := missing_app.run_v_line_info_pooled(.hover, 'file:///tmp/x.v', '1:hv^1') {
		assert false, 'missing mode never uses the pool'
	} else {
		assert true, 'missing mode skips the pool'
	}
}

fn test_cov_names_a_local_detects_locals() {
	content := 'module main\n\nfn main() {\n\tx := 1\n\tprintln(x)\n}\n'
	line := '\tprintln(x)'
	mut app := App{}
	at_use := Position{
		line: 4
		char: 10
	}
	assert app.names_a_local(content, line, 'x', at_use), 'a use names its local'
	assert !app.names_a_local(content, line, 'zzz', at_use), 'an unknown name is not a local'
	params := 'module main\n\nfn greet(name string) {\n\tprintln(name)\n}\n'
	param_line := '\tprintln(name)'
	param_pos := Position{
		line: 3
		char: 14
	}
	assert app.names_a_local(params, param_line, 'name', param_pos), 'a use names its parameter'
}

fn test_cov_diag_cache_base_dir_override_and_default() {
	previous := os.getenv('VLS_DIAG_CACHE_DIR')
	defer {
		restore_diag_cache_dir(previous)
	}
	custom := os.join_path(os.temp_dir(), 'vls_cov_cachebase_${os.getpid()}')
	os.setenv('VLS_DIAG_CACHE_DIR', custom, true)
	assert diag_cache_base_dir() == custom, 'an override wins'
	os.unsetenv('VLS_DIAG_CACHE_DIR')
	assert diag_cache_base_dir() == os.join_path(vls_cache_dir(), 'check-diag'), 'the default joins the OS cache dir'
}

fn test_cov_code_lens_complete_utf8_prefix_len_boundaries() {
	assert code_lens_complete_utf8_prefix_len('') == 0, 'empty input gives 0'
	assert code_lens_complete_utf8_prefix_len('abc') == 3, 'ascii is complete'
	full := 'abé'
	assert code_lens_complete_utf8_prefix_len(full) == full.len, 'a complete multi-byte tail is kept'
	truncated := full[..full.len - 1]
	assert code_lens_complete_utf8_prefix_len(truncated) == 2, 'a split multi-byte tail is cut, got ${code_lens_complete_utf8_prefix_len(truncated)}'
	emoji := 'a🙂'
	assert code_lens_complete_utf8_prefix_len(emoji) == emoji.len, 'a complete emoji is kept'
	cut_emoji := emoji[..emoji.len - 1]
	assert code_lens_complete_utf8_prefix_len(cut_emoji) == 1, 'a split emoji is cut'
}

fn test_cov_v_source_code_mask_hides_strings_and_comments() {
	mask := v_source_code_mask('a "b" c')
	mask_str := mask.bytestr()
	assert mask.len == 'a "b" c'.len, 'the mask keeps the length'
	assert mask_str[0..1] == 'a', 'code before a string is kept'
	assert mask_str[6..7] == 'c', 'code after a string is kept'
	assert mask_str[2..5] == '   ', 'string contents are hidden: ${mask_str}'
	line_mask := v_source_code_mask('code // comment\nnext')
	line_str := line_mask.bytestr()
	assert line_str.contains('code'), 'code before a comment is kept'
	assert !line_str.contains('comment'), 'line comments are hidden: ${line_str}'
	assert line_str.contains('\n'), 'newlines survive the mask'
	block_mask := v_source_code_mask('/* hidden */ code')
	block_str := block_mask.bytestr()
	assert block_str.ends_with('code'), 'code after a block comment is kept'
	assert !block_str.contains('hidden'), 'block comments are hidden: ${block_str}'
	interp_mask := v_source_code_mask("'\${x}y'")
	interp_str := interp_mask.bytestr()
	assert interp_str.contains('x'), 'interpolations stay visible: ${interp_str}'
}

fn test_cov_code_lens_mask_token_and_hash_directive() {
	source := 'println(@FILE) @FILEX'
	mask := v_source_code_mask(source)
	at := source.index('@FILE') or { -1 }
	assert at >= 0, 'the fixture contains @FILE'
	assert code_lens_mask_has_at_token(mask, at, '@FILE'), '@FILE matches at its position'
	assert !code_lens_mask_has_at_token(mask, at + 1, '@FILE'), '@FILE does not match off by one'
	assert !code_lens_mask_has_at_token(mask, mask.len - 2, '@FILE'), 'a token past the end never matches'
	second := source.last_index('@FILE') or { -1 }
	assert !code_lens_mask_has_at_token(mask, second, '@FILE'), '@FILEX is not @FILE'
	hash_source := '#flag -I @VMODROOT/x\nprintln(@FILE)'
	hash_mask := v_source_code_mask(hash_source)
	hash_at := hash_source.index('@VMODROOT') or { -1 }
	plain_at := hash_source.index('@FILE') or { -1 }
	assert code_lens_token_is_in_hash_directive(hash_mask, hash_at), 'a flag token sits in a hash directive'
	assert !code_lens_token_is_in_hash_directive(hash_mask, plain_at), 'a call token is not a directive'
}

fn test_cov_code_lens_run_target_and_executable_and_args() {
	base := os.join_path(os.temp_dir(), 'vls_cov_target_${os.getpid()}')
	interop_test_must_mkdir_all(base)
	defer {
		os.rmdir_all(base) or {}
	}
	path := os.join_path(base, 'main.v')
	interop_test_must_write_file(path, 'module main\n')
	holder := App{}
	mut main_job := CodeLensRunJob{
		kind:        .main
		title:       'Run Main'
		uri:         path_to_uri(path)
		path:        path
		open_files:  map[string]string{}
		write_mutex: holder.write_mutex
	}
	main_target := code_lens_run_target(main_job)
	assert main_target.starts_with('main:'), 'main jobs tag main: ${main_target}'
	assert main_target.ends_with(':${main_job.fn_name}'), 'the target carries the function name'
	file_job := CodeLensRunJob{
		kind:        .test_file
		title:       'Run File'
		uri:         path_to_uri(path)
		path:        path
		open_files:  map[string]string{}
		write_mutex: holder.write_mutex
	}
	assert code_lens_run_target(file_job).starts_with('test-file:'), 'file jobs tag test-file'
	fn_job := CodeLensRunJob{
		kind:        .test_function
		title:       'Run Test'
		uri:         path_to_uri(path)
		path:        path
		fn_name:     'test_one'
		open_files:  map[string]string{}
		write_mutex: holder.write_mutex
	}
	fn_target := code_lens_run_target(fn_job)
	assert fn_target.starts_with('test-function:'), 'function jobs tag test-function: ${fn_target}'
	assert fn_target.ends_with(':test_one'), 'function targets carry the test name: ${fn_target}'
	exe := code_lens_executable_path(base)
	assert exe.contains('code_lens_program'), 'the executable is named: ${exe}'
	$if windows {
		assert exe.ends_with('.exe'), 'windows executables carry .exe: ${exe}'
	} $else {
		assert !exe.ends_with('.exe'), 'posix executables carry no .exe: ${exe}'
	}
	assert code_lens_compile_args(main_job, path, exe) == build_v_run_compile_args(exe), 'main compiles as a run'
	assert code_lens_compile_args(file_job, path, exe) == build_v_test_compile_args(path, '', exe), 'a file compiles as a test file'
	assert code_lens_compile_args(fn_job, path, exe) == build_v_test_compile_args(path, 'test_one', exe), 'a function compiles with -run-only'
	assert code_lens_display_args(main_job) == build_v_run_args(), 'main displays as a run'
	assert code_lens_display_args(file_job) == build_v_test_args(path, ''), 'a file displays as a test file'
	assert code_lens_display_args(fn_job) == build_v_test_args(path, 'test_one'), 'a function displays with -run-only'
}

fn test_cov_run_command_manager_lifecycle() {
	mut manager := new_run_command_manager()
	assert manager.next_id == 0, 'a fresh manager has no ids'
	base := os.join_path(os.temp_dir(), 'vls_cov_mgr_${os.getpid()}')
	interop_test_must_mkdir_all(base)
	defer {
		os.rmdir_all(base) or {}
	}
	path := os.join_path(base, 'main.v')
	interop_test_must_write_file(path, 'module main\n')
	holder := App{}
	job := CodeLensRunJob{
		kind:        .main
		title:       'Run Main'
		uri:         path_to_uri(path)
		path:        path
		open_files:  map[string]string{}
		write_mutex: holder.write_mutex
	}
	target := code_lens_run_target(job)
	id, accepted := manager.begin_job(target)
	assert accepted, 'a fresh target is accepted'
	assert !manager.job_is_cancelled(id, target), 'a fresh job is not cancelled'
	manager.cancel_process_locked(id)
	assert !manager.job_is_cancelled(id, target), 'an empty cancel changes nothing'
	id2, accepted2 := manager.begin_job(target)
	assert accepted2, 'a newer run for the same target is accepted'
	assert manager.job_is_cancelled(id, target), 'the older run is cancelled'
	assert !manager.job_is_cancelled(id2, target), 'the newer run is current'
	mut dummy := os.new_process('v')
	assert !manager.register_process(999, target, dummy), 'an unknown id never registers'
	assert manager.register_process(id2, target, dummy), 'the current id registers'
	manager.unregister_process(id2)
	assert !manager.job_is_cancelled(id2, target), 'unregistering keeps the target current'
	manager.finish_job(id, target)
	manager.finish_job(id2, target)
	assert manager.job_is_cancelled(id2, target), 'a finished target reads as cancelled'
	// A stopped manager refuses every new worker without spawning anything.
	manager.cancel_all_and_wait()
	_, refused := manager.begin_job(target)
	assert !refused, 'a stopped manager refuses new jobs'
	assert !manager.launch(job), 'a stopped manager refuses launches'
	assert manager.run_sync(job) == [], 'a stopped manager runs nothing synchronously'
	assert manager.job_is_cancelled(id2, target), 'a stopped manager cancels everything'
	mut stopped_dummy := os.new_process('v')
	assert !manager.register_process(id2, target, stopped_dummy), 'a stopped manager registers nothing'
}

fn test_cov_run_managed_process_cancelled_and_missing_dir() {
	mut manager := new_run_command_manager()
	base := os.join_path(os.temp_dir(), 'vls_cov_managed_${os.getpid()}')
	interop_test_must_mkdir_all(base)
	defer {
		os.rmdir_all(base) or {}
	}
	target := 'main:4:${base}:'
	old_id, _ := manager.begin_job(target)
	new_id, _ := manager.begin_job(target)
	stale := run_managed_process(mut manager, old_id, target, 'v', [], base)
	assert stale.cancelled, 'a replaced job is cancelled without spawning'
	assert stale.result.exit_code == 0, 'a cancelled job carries no result'
	missing := run_managed_process(mut manager, new_id, target, 'v', [], os.join_path(base, 'no-such-dir'))
	assert !missing.cancelled, 'a current job is not cancelled'
	assert missing.result.exit_code != 0, 'a missing work dir fails'
	assert missing.result.output.contains('Working dir does not exist'), 'a missing work dir is reported'
	manager.finish_job(old_id, target)
	manager.finish_job(new_id, target)
	manager.cancel_all_and_wait()
}

fn test_cov_log_code_lens_output_and_get_manager() {
	mut worker := App{
		capture_output: true
	}
	overlay := CompilationOverlay{
		source_display_root: '/src/proj'
		temp_root:           '/tmp/overlay'
	}
	log_code_lens_output(mut worker, os.Result{
		exit_code: 0
		output:    'built /tmp/overlay/main.v\n'
	}, overlay)
	assert worker.captured_output.len == 1, 'compiler output is logged'
	assert worker.captured_output[0].contains('/src/proj/main.v'), 'overlay paths map back to sources'
	assert worker.captured_output[0].contains('logMessage'), 'output goes to the log channel'
	mut quiet := App{
		capture_output: true
	}
	log_code_lens_output(mut quiet, os.Result{
		exit_code: 0
	}, overlay)
	assert quiet.captured_output.len == 0, 'empty output logs nothing'
	mut app := App{}
	first := app.get_run_command_manager()
	second := app.get_run_command_manager()
	first.cancel_all_and_wait()
	_, accepted := second.begin_job('probe')
	assert !accepted, 'both handles are the same manager'
	app.stop_run_commands()
}

fn test_cov_preserve_code_lens_overlay_rewrites_pseudos() {
	base := os.join_path(os.temp_dir(), 'vls_cov_pseudo_${os.getpid()}')
	src := os.join_path(base, 'src')
	tmp := os.join_path(base, 'tmp')
	interop_test_must_mkdir_all(src)
	interop_test_must_mkdir_all(tmp)
	defer {
		os.rmdir_all(base) or {}
	}
	source := 'module main\n\nfn main() {\n\tprintln(@FILE)\n}\n'
	source_path := os.join_path(src, 'main.v')
	interop_test_must_write_file(source_path, source)
	temp_path := os.join_path(tmp, 'main.v')
	interop_test_must_write_file(temp_path, source)
	overlay := CompilationOverlay{
		source_root:         normalize_overlay_path(src)
		source_display_root: normalize_overlay_path(src)
		temp_root:           normalize_overlay_path(tmp)
		source_work_dir:     normalize_overlay_path(src)
		temp_work_dir:       normalize_overlay_path(tmp)
		temp_source_file:    normalize_overlay_path(temp_path)
	}
	open_sources := {
		normalize_overlay_path(source_path): source
	}
	preserve_code_lens_overlay_dir(overlay, normalize_overlay_path(tmp), open_sources) or {
		assert false, 'preserve dir must succeed: ${err}'
		return
	}
	rewritten := os.read_file(temp_path) or { '' }
	assert !rewritten.contains('@FILE'), 'pseudos are rewritten: ${rewritten}'
	assert rewritten.contains('main.v'), 'the real file name survives: ${rewritten}'
	// The map form derives the same sources from open files.
	interop_test_must_write_file(temp_path, source)
	preserve_code_lens_overlay_source_paths(overlay, {
		path_to_uri(source_path): source
	}) or {
		assert false, 'preserve paths must succeed: ${err}'
		return
	}
	again := os.read_file(temp_path) or { '' }
	assert !again.contains('@FILE'), 'the map form rewrites too: ${again}'
}

fn test_cov_run_code_lens_job_cancelled_and_start_refused() {
	mut manager := new_run_command_manager()
	base := os.join_path(os.temp_dir(), 'vls_cov_codelens_${os.getpid()}')
	interop_test_must_mkdir_all(base)
	defer {
		os.rmdir_all(base) or {}
	}
	path := os.join_path(base, 'main.v')
	interop_test_must_write_file(path, 'module main\n\nfn main() {}\n')
	holder := App{}
	job := CodeLensRunJob{
		kind:           .main
		title:          'Run Main'
		uri:            path_to_uri(path)
		path:           path
		open_files:     map[string]string{}
		write_mutex:    holder.write_mutex
		capture_output: true
	}
	target := code_lens_run_target(job)
	old_id, _ := manager.begin_job(target)
	new_id, _ := manager.begin_job(target)
	out := run_code_lens_job(mut manager, old_id, target, job)
	assert out.len == 1, 'a cancelled job only keeps its start log line: ${out}'
	assert out[0].contains('Run Main'), 'the start log names the job: ${out[0]}'
	assert !out[0].contains('showMessage'), 'a cancelled job sends no show message'
	// run_code_lens_job already finished old_id; only the replacing job is left.
	manager.finish_job(new_id, target)
	// A stopping server refuses new runs with a message instead of spawning.
	mut app := App{
		capture_output: true
	}
	app.run_command_manager = new_run_command_manager()
	app.get_run_command_manager().cancel_all_and_wait()
	app.start_code_lens_run(job)
	assert app.captured_output.len == 1, 'a refused start tells the client'
	assert app.captured_output[0].contains('cannot start'), 'the refusal names the problem: ${app.captured_output[0]}'
	app.stop_run_commands()
}

fn test_run_v_check_logs_single_stage_line_with_perf_log() {
	// The slow-check stage breakdown is pure observation: one summary line
	// gated on VLS_PERF_LOG, with no change to check semantics or caching.
	assert compiler_is_available(), 'a V compiler must be reachable to time a real check'
	previous_perf := os.getenv('VLS_PERF_LOG')
	previous_cache := with_temp_diag_cache_dir('stages')
	base := os.join_path(os.temp_dir(), 'vls_stages_${os.getpid()}_${time.now().unix_nano()}')
	interop_test_must_mkdir_all(base)
	defer {
		if previous_perf == '' {
			os.unsetenv('VLS_PERF_LOG')
		} else {
			os.setenv('VLS_PERF_LOG', previous_perf, true)
		}
		restore_diag_cache_dir(previous_cache)
		os.rmdir_all(base) or {}
	}
	os.setenv('VLS_PERF_LOG', '1', true)
	work := os.join_path(base, 'work')
	interop_test_must_mkdir_all(work)
	// A lone file with no siblings and no v.mod takes the single-file path,
	// so the check spawns the compiler exactly once.
	source := os.join_path(base, 'main.v')
	content := 'module main\n\nfn main() {\n\tprintln("hi")\n}\n'
	interop_test_must_write_file(source, content)
	uri := path_to_uri(source)
	mut app := &App{
		temp_dir:       work
		capture_output: true
		open_files:     {
			uri: content
		}
	}
	got := app.run_v_check(uri, content)
	assert got.len == 0, 'a clean lone file reports no diagnostics: ${got}'
	stages_lines := app.captured_output.filter(it.contains('diagnostics stages'))
	assert stages_lines.len == 1, 'one stage line per slow check: ${app.captured_output}'
	line := stages_lines[0]
	for key in ['fp=', 'prep=', 'run=', 'parse=', 'total='] {
		assert line.contains(key), 'the stage line names every stage: ${line}'
	}
	assert line.contains('window/logMessage'), 'the stage line goes to the log channel: ${line}'
	// A cache hit reuses the answer without checking again, so it logs the
	// cache line but no second stage line.
	again := app.run_v_check(uri, content)
	assert again.len == 0, 'a cached check answers the same: ${again}'
	assert app.captured_output.filter(it.contains('diagnostics stages')).len == 1, 'a cache hit logs no stage line: ${app.captured_output}'
	// Without VLS_PERF_LOG a slow check logs no stage line either.
	os.unsetenv('VLS_PERF_LOG')
	changed := 'module main\n\n// staged timings stay gated\n\nfn main() {\n\tprintln("hi")\n}\n'
	interop_test_must_write_file(source, changed)
	mut quiet := &App{
		temp_dir:       work
		capture_output: true
		open_files:     {
			uri: changed
		}
	}
	quiet_got := quiet.run_v_check(uri, changed)
	assert quiet_got.len == 0, 'the changed file is still clean: ${quiet_got}'
	assert quiet.captured_output.filter(it.contains('diagnostics stages')).len == 0, 'no stage line without VLS_PERF_LOG: ${quiet.captured_output}'
}

// interop_test_wait_for_next_second waits until the wall-clock second flips,
// so a file rewrite after this lands in a strictly newer second than any mtime
// read before it: an unchanged mtime then proves no write happened.
fn interop_test_wait_for_next_second() {
	start := time.now().unix()
	for _ in 0 .. 100 {
		if time.now().unix() != start {
			return
		}
		time.sleep(20 * time.millisecond)
	}
	assert time.now().unix() != start, 'the wall-clock second never flipped'
}

fn test_overlay_file_content_matches_compares_hashes() {
	base := os.join_path(os.temp_dir(), 'vls_overlay_match_${os.getpid()}_${time.now().unix_nano()}')
	interop_test_must_mkdir_all(base)
	defer {
		os.rmdir_all(base) or {}
	}
	probe := os.join_path(base, 'probe.v')
	assert !overlay_file_content_matches(probe, 'module main\n'), 'a missing file never matches'
	interop_test_must_write_file(probe, 'module main\n')
	assert overlay_file_content_matches(probe, 'module main\n'), 'identical content matches'
	assert !overlay_file_content_matches(probe, 'module main\n\n'), 'changed content does not match'
	assert !overlay_file_content_matches(probe, ''), 'emptied content does not match'
	interop_test_must_write_file(probe, '')
	assert overlay_file_content_matches(probe, ''), 'empty content matches empty'
}

fn test_stable_overlay_syncs_only_changed_files() {
	base := os.join_path(os.temp_dir(), 'vls_stable_overlay_${os.getpid()}_${time.now().unix_nano()}')
	interop_test_must_mkdir_all(base)
	defer {
		os.rmdir_all(base) or {}
	}
	project := os.join_path(base, 'project')
	interop_test_must_mkdir_all(project)
	work := os.join_path(base, 'work')
	interop_test_must_mkdir_all(work)
	main_file := os.join_path(project, 'main.v')
	util_file := os.join_path(project, 'util.v')
	disk_main := 'module main\n\nfn main() {\n\tprintln(helper())\n}\n'
	disk_util := "module main\n\nfn helper() string {\n\treturn 'hi'\n}\n"
	interop_test_must_write_file(main_file, disk_main)
	interop_test_must_write_file(util_file, disk_util)
	main_uri := path_to_uri(main_file)
	util_uri := path_to_uri(util_file)
	// The main buffer is unsaved, so closing it later must restore the disk
	// content in the overlay instead of keeping the stale buffer.
	main_buffer := disk_main + '\n// unsaved\n'
	mut app := &App{
		temp_dir:   work
		open_files: {
			main_uri: main_buffer
			util_uri: disk_util
		}
	}
	// A stable overlay persists across checks instead of being rebuilt.
	stable := os.join_path(work, 'stable_project')
	app.overlay_dir = stable
	overlay1 := app.prepare_compilation_overlay_in(main_file, app.program_root(main_file)) or {
		assert false, 'first overlay prepare failed: ${err}'
		return
	}
	assert overlay1.temp_root == normalize_overlay_path(os.real_path(stable)), 'the stable overlay is reused, not rebuilt elsewhere: ${overlay1.temp_root}'
	overlay_main := os.join_path(overlay1.temp_root, 'main.v')
	overlay_util := os.join_path(overlay1.temp_root, 'util.v')
	assert os.read_file(overlay_main) or { '' } == main_buffer, 'the overlay holds the main buffer'
	assert os.read_file(overlay_util) or { '' } == disk_util, 'the overlay holds the util buffer'
	// An identical prepare rewrites nothing: every mtime stands still.
	interop_test_wait_for_next_second()
	main_mtime := os.file_last_mod_unix(overlay_main)
	util_mtime := os.file_last_mod_unix(overlay_util)
	interop_test_wait_for_next_second()
	overlay2 := app.prepare_compilation_overlay_in(main_file, app.program_root(main_file)) or {
		assert false, 'second overlay prepare failed: ${err}'
		return
	}
	assert overlay2.temp_root == overlay1.temp_root, 'the stable directory persists across prepares'
	assert os.file_last_mod_unix(overlay_main) == main_mtime, 'an unchanged buffer is not rewritten'
	assert os.file_last_mod_unix(overlay_util) == util_mtime, 'an unchanged buffer is not rewritten'
	// Changing one buffer rewrites exactly that file: the changed file itself
	// is never skipped.
	changed_util := disk_util.replace("'hi'", "'changed'")
	app.open_files[util_uri] = changed_util
	interop_test_wait_for_next_second()
	overlay3 := app.prepare_compilation_overlay_in(main_file, app.program_root(main_file)) or {
		assert false, 'third overlay prepare failed: ${err}'
		return
	}
	assert os.read_file(overlay_util) or { '' } == changed_util, 'the changed buffer reaches the overlay'
	assert os.file_last_mod_unix(overlay_util) > util_mtime, 'the changed file is rewritten'
	assert os.file_last_mod_unix(overlay_main) == main_mtime, 'the other buffer stays untouched'
	assert os.read_file(overlay_main) or { '' } == main_buffer, 'the untouched buffer keeps its content'
	// Closing a file returns its overlay entry to disk content.
	app.open_files.delete(main_uri)
	overlay4 := app.prepare_compilation_overlay_in(util_file, app.program_root(util_file)) or {
		assert false, 'fourth overlay prepare failed: ${err}'
		return
	}
	assert overlay4.temp_root == overlay1.temp_root, 'the stable directory still persists'
	assert os.read_file(os.join_path(overlay4.temp_root, 'main.v')) or { '' } == disk_main, 'a closed buffer reads from disk again'
	assert os.read_file(os.join_path(overlay4.temp_root, 'util.v')) or { '' } == changed_util, 'the open buffer is still the buffer'
}

fn test_stable_overlay_slow_check_reports_stage_timings() {
	assert compiler_is_available(), 'a V compiler must be reachable to time a real slow check'
	previous_perf := os.getenv('VLS_PERF_LOG')
	previous_cache := with_temp_diag_cache_dir('stableprep')
	// The stable overlay path is the one through a diagnostics server pool. The
	// V in use may speak a newer server protocol than this branch, so the
	// checks may fall back to one-shot compiler runs; the overlay they prepare
	// is still the stable per-program directory either way.
	previous_server := os.getenv('VLS_DIAGNOSTICS_SERVER')
	server_exe := resolve_v_compiler_exe()
	assert os.exists(server_exe), 'a V compiler must be reachable to time a real slow check'
	base := os.join_path(os.temp_dir(), 'vls_stableprep_${os.getpid()}_${time.now().unix_nano()}')
	interop_test_must_mkdir_all(base)
	defer {
		if previous_perf == '' {
			os.unsetenv('VLS_PERF_LOG')
		} else {
			os.setenv('VLS_PERF_LOG', previous_perf, true)
		}
		if previous_server == '' {
			os.unsetenv('VLS_DIAGNOSTICS_SERVER')
		} else {
			os.setenv('VLS_DIAGNOSTICS_SERVER', previous_server, true)
		}
		restore_diag_cache_dir(previous_cache)
		os.rmdir_all(base) or {}
	}
	os.setenv('VLS_PERF_LOG', '1', true)
	os.setenv('VLS_DIAGNOSTICS_SERVER', server_exe, true)
	work := os.join_path(base, 'work')
	interop_test_must_mkdir_all(work)
	project := os.join_path(base, 'project')
	interop_test_must_mkdir_all(project)
	main_file := os.join_path(project, 'main.v')
	util_file := os.join_path(project, 'util.v')
	main_content := 'module main\n\nfn main() {\n\tprintln(helper())\n}\n'
	util_content := "module main\n\nfn helper() string {\n\treturn 'hi'\n}\n"
	interop_test_must_write_file(main_file, main_content)
	interop_test_must_write_file(util_file, util_content)
	// Siblings that are never opened: the cold check links every one of them
	// into the overlay, while the warm check leaves them all alone.
	for i in 0 .. 50 {
		interop_test_must_write_file(os.join_path(project, 'extra_${i}.v'),
			'module main\n\nfn extra_${i}() {}\n')
	}
	main_uri := path_to_uri(main_file)
	util_uri := path_to_uri(util_file)
	mut pool := new_diagnostics_server_pool()
	defer {
		pool.stop_all()
	}
	mut app := &App{
		temp_dir:            work
		capture_output:      true
		open_files:          {
			main_uri: main_content
			util_uri: util_content
		}
		diagnostics_servers: pool
	}
	// The cold check builds the stable overlay; the warm one, with a single
	// changed buffer, only syncs it.
	first := app.run_v_check(main_uri, main_content)
	assert first.len == 0, 'a clean program reports no diagnostics: ${first}'
	program_dir := app.program_root(main_file)
	expected_stable := pool.stable_dir('project', program_overlay_root(normalize_overlay_path(main_file),
		program_dir))
	assert os.is_dir(expected_stable), 'the slow check used the stable overlay directory: ${expected_stable}'
	assert os.is_file(os.join_path(expected_stable, 'main.v')), 'the stable overlay holds main.v'
	assert os.is_file(os.join_path(expected_stable, 'util.v')), 'the stable overlay holds util.v'
	changed_util := util_content.replace("'hi'", "'warm'")
	app.open_files[util_uri] = changed_util
	second := app.run_v_check(util_uri, changed_util)
	assert second.len == 0, 'the changed program is still clean: ${second}'
	stage_lines := app.captured_output.filter(it.contains('diagnostics stages'))
	assert stage_lines.len == 2, 'one stage line per slow check: ${app.captured_output}'
	for line in stage_lines {
		assert line.contains('prep='), 'the stage line reports prep time: ${line}'
	}
	os.write_file(os.join_path(os.temp_dir(), 'vls_stable_overlay_prep_${os.getpid()}.log'),
		stage_lines.join('\n') + '\n') or {
		assert false, 'could not record stage timings: ${err}'
	}
}

// rush_test_app builds an App whose diagnostics go to a scheduler of its own,
// next to a real file to name in the jobs, and returns that file's URI and the
// temporary root to remove afterwards.
fn rush_test_app(name string) (&App, string, string) {
	root := os.join_path(os.temp_dir(), '${name}_${os.getpid()}_${time.now().unix_nano()}')
	source_dir := os.join_path(root, 'src')
	interop_test_must_mkdir_all(source_dir)
	source_file := os.join_path(source_dir, 'main.v')
	interop_test_must_write_file(source_file, 'module main\n\nfn helper() {}\n\nfn main() {\n\thelper()\n}\n')
	mut app := &App{
		temp_dir:              os.join_path(root, 'work')
		diagnostics_enabled:   true
		diagnostics_scheduler: new_diagnostics_scheduler()
	}
	return app, path_to_uri(source_file), root
}

// rush_test_schedule leaves the two jobs one change to `uri` schedules pending:
// the fast tier due at `fast_ready_at` and the slow one at `slow_ready_at`, both
// from one generation, as begin_project_mutation builds them.
fn rush_test_schedule(mut scheduler DiagnosticsScheduler, mut app App, uri string, project_key string, fast_ready_at i64, slow_ready_at i64) {
	global_generation, generation := scheduler.next_generation(uri)
	base := DiagnosticsJob{
		uri:               uri
		content:           'x'
		project_key:       project_key
		global_generation: global_generation
		generation:        generation
		write_mutex:       app.write_mutex
	}
	scheduler.enqueue(DiagnosticsJob{
		...base
		ready_at: fast_ready_at
		kind:     .fast
	})
	scheduler.enqueue(DiagnosticsJob{
		...base
		ready_at: slow_ready_at
		kind:     .slow
	})
}

// rush_test_pending_job returns the pending job of `uri` and `kind`, so a test
// can read the deadline a rush left behind.
fn rush_test_pending_job(mut scheduler DiagnosticsScheduler, uri string, kind DiagnosticsKind) ?DiagnosticsJob {
	scheduler.mutex.lock()
	defer {
		scheduler.mutex.unlock()
	}
	return scheduler.pending_jobs[diagnostics_job_key(uri, kind)] or { return none }
}

fn rush_test_scheduler(mut app App) &DiagnosticsScheduler {
	return app.diagnostics_scheduler or { panic('the rush test app needs a diagnostics scheduler') }
}

fn test_rush_starts_a_waiting_slow_job_on_the_next_poll() {
	mut app, uri, root := rush_test_app('vls_rush_idle')
	defer {
		os.rmdir_all(root) or {}
	}
	mut scheduler := rush_test_scheduler(mut app)
	project_key := 'file:///rush_project'
	now := time.now().unix_milli()
	// The change of the last keystroke, whose fast answer has published.
	rush_test_schedule(mut scheduler, mut app, uri, project_key, now, now + diagnostics_slow_debounce_ms)
	published, _ := scheduler.take_ready_jobs(now)
	assert published.len == 1, 'the worker takes the job that is due'
	assert published[0].kind == .fast, 'the fast tier publishes first'
	scheduler.finish(published[0])

	// A question about the program while the slow check still waits.
	app.rush_pending_diagnostics(uri)

	rushed := rush_test_pending_job(mut scheduler, uri, .slow) or {
		assert false, 'the slow job is still pending'
		return
	}
	assert rushed.ready_at <= time.now().unix_milli(), 'the read moved the deadline to now'
	jobs, should_stop := scheduler.take_ready_jobs(time.now().unix_milli())
	assert !should_stop, 'the worker keeps the job it was handed'
	assert jobs.len == 1, 'the worker takes the flushed job on its next poll'
	assert jobs[0].uri == uri, 'the flushed job is the one the file asked for'
	assert jobs[0].kind == .slow, 'the slow tier answers the question'
	scheduler.finish(jobs[0])
}

fn test_rush_does_nothing_while_the_worker_runs_a_job() {
	mut app, uri, root := rush_test_app('vls_rush_busy')
	defer {
		os.rmdir_all(root) or {}
	}
	mut scheduler := rush_test_scheduler(mut app)
	project_key := 'file:///rush_project'
	now := time.now().unix_milli()
	rush_test_schedule(mut scheduler, mut app, uri, project_key, now, now + diagnostics_slow_debounce_ms)
	published, _ := scheduler.take_ready_jobs(now)
	assert published.len == 1, 'the worker takes the job that is due'
	scheduler.finish(published[0])

	// A second change: the worker runs its fast answer, and its slow check waits.
	other_uri := '${uri}~2'
	rush_test_schedule(mut scheduler, mut app, other_uri, project_key, now, now + 2 * diagnostics_slow_debounce_ms)
	active, _ := scheduler.take_ready_jobs(now)
	assert active.len == 1, "the worker takes the second change's fast answer"
	assert active[0].uri == other_uri, 'the running job belongs to the second change'

	app.rush_pending_diagnostics(uri)

	waiting := rush_test_pending_job(mut scheduler, uri, .slow) or {
		assert false, 'the slow job of the first change is still pending'
		return
	}
	assert waiting.ready_at == now + diagnostics_slow_debounce_ms, 'a busy worker is not jumped'
	jobs, _ := scheduler.take_ready_jobs(time.now().unix_milli())
	assert jobs.len == 0, 'no second job starts behind the running one'
	scheduler.finish(active[0])
	later, _ := scheduler.take_ready_jobs(now + diagnostics_slow_debounce_ms)
	assert later.len == 1, 'the waiting job runs at its own deadline'
	assert later[0].uri == uri, 'the job that waited is the one that runs'
	assert later[0].kind == .slow, 'the slow tier answers it'
	scheduler.finish(later[0])
}

fn test_rush_is_a_noop_without_a_pending_job() {
	mut app, uri, root := rush_test_app('vls_rush_noop')
	defer {
		os.rmdir_all(root) or {}
	}
	mut scheduler := rush_test_scheduler(mut app)
	project_key := 'file:///rush_project'
	now := time.now().unix_milli()

	// Nothing is pending at all.
	app.rush_pending_diagnostics(uri)
	jobs, should_stop := scheduler.take_ready_jobs(now)
	assert jobs.len == 0, 'an empty queue stays empty'
	assert should_stop, 'the worker has nothing left to do'

	// The change of the last keystroke, whose fast answer has published.
	rush_test_schedule(mut scheduler, mut app, uri, project_key, now, now + diagnostics_slow_debounce_ms)
	published, _ := scheduler.take_ready_jobs(now)
	assert published.len == 1, 'the worker takes the job that is due'
	scheduler.finish(published[0])
	app.diagnostics_enabled = false
	app.rush_pending_diagnostics(uri)
	app.diagnostics_enabled = true
	waiting := rush_test_pending_job(mut scheduler, uri, .slow) or {
		assert false, 'the slow job is pending'
		return
	}
	assert waiting.ready_at == now + diagnostics_slow_debounce_ms, 'switched-off diagnostics are not flushed'

	// A session with no scheduler has nothing to ask and nothing to flush.
	app.diagnostics_scheduler = none
	app.rush_pending_diagnostics(uri)
	app.diagnostics_scheduler = scheduler
	untouched := rush_test_pending_job(mut scheduler, uri, .slow) or {
		assert false, 'the slow job is still pending'
		return
	}
	assert untouched.ready_at == now + diagnostics_slow_debounce_ms, 'a session without a scheduler flushes nothing'
}

fn test_rush_leaves_a_job_whose_generation_is_stale() {
	mut app, uri, root := rush_test_app('vls_rush_stale')
	defer {
		os.rmdir_all(root) or {}
	}
	mut scheduler := rush_test_scheduler(mut app)
	project_key := 'file:///rush_project'
	deadline := time.now().unix_milli() + diagnostics_slow_debounce_ms
	rush_test_schedule(mut scheduler, mut app, uri, project_key, deadline, deadline)
	published, _ := scheduler.take_ready_jobs(deadline)
	assert published.len == 1, 'the worker takes the job that is due'
	scheduler.finish(published[0])
	// A newer change supersedes the pending slow job: the generation checks,
	// and not the deadline, decide what may run.
	scheduler.next_generation(uri)
	pending := rush_test_pending_job(mut scheduler, uri, .slow) or {
		assert false, 'the slow job is pending'
		return
	}
	assert !scheduler.is_job_current(pending), 'a newer change supersedes the pending job'

	app.rush_pending_diagnostics(uri)

	superseded := rush_test_pending_job(mut scheduler, uri, .slow) or {
		assert false, 'the superseded job is still queued'
		return
	}
	assert superseded.ready_at == deadline, 'a stale generation is not rushed'
	jobs, _ := scheduler.take_ready_jobs(time.now().unix_milli())
	assert jobs.len == 0, 'the superseded job is not taken early either'
}

fn test_rush_leaves_the_slow_job_behind_a_waiting_fast_job() {
	mut app, uri, root := rush_test_app('vls_rush_order')
	defer {
		os.rmdir_all(root) or {}
	}
	mut scheduler := rush_test_scheduler(mut app)
	project_key := 'file:///rush_project'
	now := time.now().unix_milli()
	fast_deadline := now + 10_000
	slow_deadline := fast_deadline + diagnostics_slow_debounce_ms
	rush_test_schedule(mut scheduler, mut app, uri, project_key, fast_deadline, slow_deadline)

	app.rush_pending_diagnostics(uri)

	slow := rush_test_pending_job(mut scheduler, uri, .slow) or {
		assert false, 'the slow job is pending'
		return
	}
	assert slow.ready_at == slow_deadline, 'a fast job still waiting holds the slow one back'
	jobs, _ := scheduler.take_ready_jobs(time.now().unix_milli())
	assert jobs.len == 0, 'neither tier is due yet, so nothing publishes'
	fast, _ := scheduler.take_ready_jobs(fast_deadline)
	assert fast.len == 1, 'the fast tier publishes at its own deadline'
	assert fast[0].kind == .fast, 'the fast tier is the one that publishes'
	scheduler.finish(fast[0])
	answer, _ := scheduler.take_ready_jobs(slow_deadline)
	assert answer.len == 1, 'the slow answer follows the fast one'
	assert answer[0].kind == .slow, 'the slow tier is the one that follows'
	scheduler.finish(answer[0])
}

fn test_clean_fast_result_clears_an_earlier_fast_result_only() {
	mut app := &App{
		capture_output: true
	}
	mut scheduler := new_diagnostics_scheduler()
	uri := 'file:///fast_clear.v'
	global_generation, first := scheduler.next_generation(uri)
	job := DiagnosticsJob{
		uri:               uri
		global_generation: global_generation
		generation:        first
		kind:              .fast
		write_mutex:       app.write_mutex
	}
	broken := app.diagnostics_notification_for(uri, '}\n', [JsonError{
		message: 'unexpected delimiter'
		line_nr: 1
		col:     1
		len:     1
		level:   'error'
	}])
	assert scheduler.publish_if_current(mut app, job, broken)
	_, next := scheduler.next_generation(uri)
	scheduler.forget_published_errors(uri)
	current := DiagnosticsJob{ ...job, generation: next }
	clean := app.diagnostics_notification_for(uri, '', [])
	assert !scheduler.publish_if_current(mut app, job, clean)
	assert scheduler.publish_if_current(mut app, current, clean)
	assert !scheduler.publish_if_current(mut app, current, clean)
	assert scheduler.publish_if_current(mut app, DiagnosticsJob{ ...current, kind: .slow }, broken)
	assert !scheduler.publish_if_current(mut app, current, clean)
	assert app.captured_output.len == 3
}

fn test_rush_publishes_the_fast_tier_before_the_flushed_slow_one() {
	mut app, uri, root := rush_test_app('vls_rush_order_due')
	defer {
		os.rmdir_all(root) or {}
	}
	mut scheduler := rush_test_scheduler(mut app)
	project_key := 'file:///rush_project'
	now := time.now().unix_milli()
	// The fast answer of the change is due and not yet taken, and the slow one
	// is still waiting out its debounce.
	rush_test_schedule(mut scheduler, mut app, uri, project_key, now, now + diagnostics_slow_debounce_ms)

	app.rush_pending_diagnostics(uri)

	rushed := rush_test_pending_job(mut scheduler, uri, .slow) or {
		assert false, 'the slow job is pending'
		return
	}
	assert rushed.ready_at <= time.now().unix_milli(), 'the read flushed the slow job'
	first, _ := scheduler.take_ready_jobs(time.now().unix_milli())
	assert first.len == 1, 'the worker takes one job at a time'
	assert first[0].kind == .fast, 'the fast tier publishes before the flushed slow one'
	scheduler.finish(first[0])
	second, _ := scheduler.take_ready_jobs(time.now().unix_milli())
	assert second.len == 1, 'the flushed job follows the fast tier'
	assert second[0].kind == .slow, 'the slow answer supersedes the fast one'
	assert second[0].uri == uri, 'the flushed job is the one the file asked for'
	scheduler.finish(second[0])
}

// ============================================================================
// The narrowed check target: the module directory of the changed file
// ============================================================================

// nrw_base_files is the project of these tests: a program whose main module
// imports the module of the changed file, which sits in a directory of its own
// with a second file of the same module next to it. The changed file imports
// only the standard library, so its own directory answers for it.
fn nrw_base_files() map[string]string {
	return {
		'v.mod':         "Module {\n\tname: 'nrwproj'\n}\n"
		'main.v':        'module main\n\nimport util\n\nfn main() {\n\tprintln(util.value())\n}\n'
		'util/util.v':   "module util\n\nimport os\nimport strings\n\npub fn value() string {\n\treturn strings.to_upper(os.file_name('a'))\n}\n"
		'util/helper.v': 'module util\n\npub fn other() int {\n\treturn 1\n}\n'
	}
}

// NrwStub is the fixture of the narrowed-check tests: the project, the paths a
// test names in it, and what VLS_V_COMMAND was before the stand-in compiler.
struct NrwStub {
	dir       string // the temporary root, removed afterwards
	marker    string // where the stand-in compiler records what it was asked
	proj      string // the project root the program is checked from
	main_uri  string
	util_uri  string
	other_uri string
	previous  string
}

// nrw_stub_source is a stand-in for the V compiler. It records what it was
// asked — the argv, the working directory it was run in, and the `.v` files it
// found there — in the file VLS_NRW_MARKER names, and answers a check with one
// diagnostic per `.v` file of that directory, at line 3 column 5, so a check
// that walks a directory is told apart from one that walks the whole project.
const nrw_stub_source = r"module main

import os

fn main() {
	mut files := os.ls(os.getwd()) or { [] }
	files.sort()
	marker := os.getenv('VLS_NRW_MARKER')
	if marker != '' {
		mut f := os.open_append(marker) or { return }
		f.write_string('---\n') or {}
		f.write_string('argv=' + os.args[1..].join(' ') + '\n') or {}
		f.write_string('cwd=' + os.getwd() + '\n') or {}
		for entry in files {
			if entry.ends_with('.v') {
				f.write_string('file=' + entry + '\n') or {}
			}
		}
		f.close()
	}
	for entry in files {
		if entry.ends_with('.v') {
			println(entry + ':3:5: error: nrw stub error in ' + entry)
		}
	}
}
"

// nrw_stub_exe builds the stand-in compiler once for this test process, or ''
// when this machine has no V to build it with.
fn nrw_stub_exe() string {
	root := os.join_path(os.temp_dir(), 'vls_nrw_stub_${os.getpid()}_${nrw_stub_source.hash().hex()}')
	interop_test_must_mkdir_all(root)
	built := $if windows {
		os.join_path(root, 'stub.exe')
	} $else {
		os.join_path(root, 'stub')
	}
	if os.exists(built) {
		return built
	}
	src := os.join_path(root, 'stub.v')
	interop_test_must_write_file(src, nrw_stub_source)
	// The compiler of this machine builds it: VLS_V_COMMAND is what the tests
	// are driving, and it must not be asked for.
	previous := os.getenv('VLS_V_COMMAND')
	os.unsetenv('VLS_V_COMMAND')
	result := run_v_argv(['-o', built, src], root)
	restore_v_command(previous)
	if result.exit_code != 0 || !os.exists(built) {
		os.rm(built) or {}
		eprintln('skipped: could not build the stand-in compiler: ${result.output}')
		return ''
	}
	$if !windows {
		os.chmod(built, 0o755) or {
			eprintln('skipped: could not run the stand-in compiler: ${err}')
			return ''
		}
	}
	return built
}

// nrw_stub_app writes `files` (project-relative path to content) as the project
// of a check, opens every one of them, and points VLS_V_COMMAND at the
// stand-in compiler, which records what it was asked into the fixture's marker.
fn nrw_stub_app(name string, files map[string]string) (&App, NrwStub) {
	dir := os.join_path(os.temp_dir(), 'vls_nrw_${name}_${os.getpid()}_${time.now().unix_nano()}')
	proj := os.join_path(dir, 'nrwproj')
	work := os.join_path(dir, 'work')
	interop_test_must_mkdir_all(proj)
	interop_test_must_mkdir_all(work)
	mut open_files := map[string]string{}
	mut uris := map[string]string{}
	for rel, content in files {
		path := os.join_path(proj, rel.replace('/', os.path_separator))
		interop_test_must_mkdir_all(os.dir(path))
		interop_test_must_write_file(path, content)
		uris[rel] = path_to_uri(path)
		open_files[uris[rel]] = content
	}
	previous := os.getenv('VLS_V_COMMAND')
	marker := os.join_path(dir, 'marker.txt')
	exe := nrw_stub_exe()
	if exe != '' {
		os.setenv('VLS_V_COMMAND', exe, true)
		os.setenv('VLS_NRW_MARKER', marker, true)
	}
	mut app := &App{
		temp_dir:   work
		open_files: open_files
	}
	return app, NrwStub{
		dir:       dir
		marker:    marker
		proj:      proj
		main_uri:  uris['main.v']
		util_uri:  uris['util/util.v']
		other_uri: uris['util/helper.v']
		previous:  previous
	}
}

// nrw_stub_done puts the environment back and removes the fixture.
fn nrw_stub_done(stub NrwStub) {
	os.unsetenv('VLS_NRW_MARKER')
	restore_v_command(stub.previous)
	os.rmdir_all(stub.dir) or {}
}

// nrw_last_run returns the argv, the working directory and the `.v` files of
// the stand-in compiler's last invocation.
fn nrw_last_run(marker string) (string, string, []string) {
	content := os.read_file(marker) or { return '', '', []string{} }
	blocks := content.split('---\n')
	last := if blocks.len > 0 { blocks.last() } else { '' }
	mut argv := ''
	mut cwd := ''
	mut files := []string{}
	for line in last.split_into_lines() {
		if line.starts_with('argv=') {
			argv = line['argv='.len..]
		} else if line.starts_with('cwd=') {
			cwd = line['cwd='.len..]
		} else if line.starts_with('file=') {
			files << line['file='.len..]
		}
	}
	files.sort()
	return argv, cwd, files
}

// nrw_check_argv is what the stand-in compiler was run with, one argument at a
// time, so a target is told apart from an option.
fn nrw_check_argv(marker string) []string {
	argv, _, _ := nrw_last_run(marker)
	return argv.split(' ')
}

fn test_nrw_a_body_edit_checks_the_module_directory_alone() {
	// A change that cannot alter what the program resolves does not need the
	// program walked: the module directory of the changed file answers for it.
	previous_cache := with_temp_diag_cache_dir('nrwtarget')
	defer {
		restore_diag_cache_dir(previous_cache)
	}
	mut app, stub := nrw_stub_app('target', nrw_base_files())
	defer {
		nrw_stub_done(stub)
	}
	if !compiler_is_available() {
		return
	}
	edited := nrw_base_files()['util/util.v'].replace("'a'", "'b'")
	app.open_files[stub.util_uri] = edited
	app.run_v_check(stub.util_uri, edited)
	argv := nrw_check_argv(stub.marker)
	_, cwd, files := nrw_last_run(stub.marker)
	assert argv.len > 0, 'the stand-in compiler was never asked: ${stub.marker}'
	assert argv.last() == '.', 'the check asks for a directory, not a file: ${argv}'
	assert !argv.any(it.ends_with('.v')), 'no file is passed as the target: ${argv}'
	assert os.file_name(cwd) == 'util', 'the check runs in the module directory: ${cwd}'
	assert files == ['helper.v', 'util.v'], 'only the module directory is walked: ${files}'
}

fn test_nrw_adding_an_import_checks_the_whole_program() {
	// A new import changes what the program resolves, so the program's own
	// directory stays the target.
	previous_cache := with_temp_diag_cache_dir('nrwimport')
	defer {
		restore_diag_cache_dir(previous_cache)
	}
	mut app, stub := nrw_stub_app('import', nrw_base_files())
	defer {
		nrw_stub_done(stub)
	}
	if !compiler_is_available() {
		return
	}
	// A third import the file did not have.
	edited := "module util\n\nimport os\nimport strings\nimport sort\n\npub fn value() string {\n\treturn strings.to_upper(os.file_name('a'))\n}\n"
	app.open_files[stub.util_uri] = edited
	app.run_v_check(stub.util_uri, edited)
	argv := nrw_check_argv(stub.marker)
	_, cwd, files := nrw_last_run(stub.marker)
	assert argv.len > 0, 'the stand-in compiler was never asked: ${stub.marker}'
	assert argv.last() == '.', 'the check asks for a directory, not a file: ${argv}'
	assert os.file_name(cwd) != 'util', 'the check does not run in the module directory: ${cwd}'
	assert files == ['main.v'], 'the whole program is walked from its root: ${files}'
}

fn test_nrw_a_module_another_module_imports_checks_the_whole_program() {
	// The program's main imports the changed file's module through another one,
	// so the module directory does not hold every file the program imports and
	// the program's own directory stays the target.
	previous_cache := with_temp_diag_cache_dir('nrwcore')
	defer {
		restore_diag_cache_dir(previous_cache)
	}
	mut files := nrw_base_files()
	files['util/util.v'] = 'module util\n\nimport os\nimport core\n\npub fn value() string {\n\treturn core.name()\n}\n'
	files['core/core.v'] = "module core\n\npub fn name() string {\n\treturn 'core'\n}\n"
	mut app, stub := nrw_stub_app('core', files)
	defer {
		nrw_stub_done(stub)
	}
	if !compiler_is_available() {
		return
	}
	edited := files['core/core.v'].replace("'core'", "'renamed'")
	core_uri := path_to_uri(os.join_path(stub.proj, 'core', 'core.v'))
	app.open_files[core_uri] = edited
	app.run_v_check(core_uri, edited)
	argv := nrw_check_argv(stub.marker)
	_, cwd, walked := nrw_last_run(stub.marker)
	assert argv.len > 0, 'the stand-in compiler was never asked: ${stub.marker}'
	assert argv.last() == '.', 'the check asks for a directory, not a file: ${argv}'
	assert os.file_name(cwd) != 'core', 'the check does not run in the imported module directory: ${cwd}'
	assert walked == ['main.v'], 'the whole program is walked from its root: ${walked}'
}

fn test_nrw_the_narrow_check_reports_the_edited_files_own_errors() {
	// The narrowed target answers for the file it was run for, at the right
	// place, which is what makes it sufficient rather than merely cheaper.
	previous_cache := with_temp_diag_cache_dir('nrwerrors')
	defer {
		restore_diag_cache_dir(previous_cache)
	}
	mut app, stub := nrw_stub_app('errors', nrw_base_files())
	defer {
		nrw_stub_done(stub)
	}
	if !compiler_is_available() {
		return
	}
	edited := nrw_base_files()['util/util.v'].replace("'a'", "'b'")
	app.open_files[stub.util_uri] = edited
	got := app.run_v_check(stub.util_uri, edited)
	assert got.len == 1, 'the edited file reports its own diagnostics: ${got}'
	assert normalize_overlay_path(got[0].path) == normalize_overlay_path(os.join_path(stub.proj,
		'util', 'util.v')), 'the error is mapped back to the edited file: ${got[0].path}'
	assert got[0].message.contains('nrw stub error'), 'the error is the check%s own: ${got[0].message}'
	assert got[0].line_nr == 3 && got[0].col == 5, 'the error keeps its position: ${got[0].line_nr}:${got[0].col}'
	assert got[0].level == 'error', 'the error keeps its level: ${got[0].level}'
}

fn test_nrw_the_programs_other_open_files_keep_their_diagnostics() {
	// A narrowed check answers for the program's other open files only where it
	// walked, so the ones outside the module directory are published nothing at
	// all: an empty set would clear the errors a full check found in them.
	previous_cache := with_temp_diag_cache_dir('nrwothers')
	defer {
		restore_diag_cache_dir(previous_cache)
	}
	mut app, stub := nrw_stub_app('others', nrw_base_files())
	defer {
		nrw_stub_done(stub)
	}
	if !compiler_is_available() {
		return
	}
	base := nrw_base_files()
	edited := base['util/util.v'].replace("'a'", "'b'")
	app.open_files[stub.util_uri] = edited
	app.run_v_check(stub.util_uri, edited)
	narrow_answers := app.program_errors.clone()
	assert stub.other_uri in narrow_answers, 'the module directory%s other open file is answered by the same check: ${narrow_answers.keys()}'
	assert narrow_answers[stub.other_uri].len == 1, 'that file keeps the diagnostics the check found in it: ${narrow_answers[stub.other_uri]}'
	assert stub.main_uri !in narrow_answers, 'the program%s main module is published nothing, so it keeps what it shows: ${narrow_answers.keys()}'
	// The whole program answers for both of them.
	with_import := "module util\n\nimport os\nimport strings\nimport sort\n\npub fn value() string {\n\treturn strings.to_upper(os.file_name('a'))\n}\n"
	app.open_files[stub.util_uri] = with_import
	app.run_v_check(stub.util_uri, with_import)
	full_answers := app.program_errors.clone()
	assert stub.main_uri in full_answers, 'the full check answers for the main module: ${full_answers.keys()}'
	assert full_answers[stub.main_uri].len == 1, 'and publishes what it found there: ${full_answers[stub.main_uri]}'
	assert stub.other_uri in full_answers, 'the full check answers for the module directory%s other file: ${full_answers.keys()}'
	assert full_answers[stub.other_uri].len == 0, 'which holds nothing, so it is cleared to that: ${full_answers[stub.other_uri]}'
}

fn test_nrw_the_stage_line_names_the_chosen_target() {
	// The target is observation, like the rest of the stage line: it names which
	// of the two the check ran against, under the same VLS_PERF_LOG gate.
	previous_perf := os.getenv('VLS_PERF_LOG')
	previous_cache := with_temp_diag_cache_dir('nrwperf')
	defer {
		if previous_perf == '' {
			os.unsetenv('VLS_PERF_LOG')
		} else {
			os.setenv('VLS_PERF_LOG', previous_perf, true)
		}
		restore_diag_cache_dir(previous_cache)
	}
	mut app, stub := nrw_stub_app('perf', nrw_base_files())
	defer {
		nrw_stub_done(stub)
	}
	if !compiler_is_available() {
		return
	}
	os.setenv('VLS_PERF_LOG', '1', true)
	app.capture_output = true
	base := nrw_base_files()
	edited := base['util/util.v'].replace("'a'", "'b'")
	app.open_files[stub.util_uri] = edited
	app.run_v_check(stub.util_uri, edited)
	with_import := "module util\n\nimport os\nimport strings\nimport sort\n\npub fn value() string {\n\treturn strings.to_upper(os.file_name('a'))\n}\n"
	app.open_files[stub.util_uri] = with_import
	app.run_v_check(stub.util_uri, with_import)
	stage_lines := app.captured_output.filter(it.contains('diagnostics stages'))
	assert stage_lines.len == 2, 'one stage line per slow check: ${app.captured_output}'
	assert stage_lines[0].contains('target=narrow'), 'the narrowed check names its target: ${stage_lines[0]}'
	assert stage_lines[1].contains('target=full'), 'the full check names its target: ${stage_lines[1]}'
	cache_lines := app.captured_output.filter(it.contains('diagnostics cache'))
	assert cache_lines.len == 2, 'one cache line per slow check: ${app.captured_output}'
	assert cache_lines[0].contains('target=narrow'), 'the cache line names the target too: ${cache_lines[0]}'
	assert cache_lines[1].contains('target=full'), 'the cache line names the target too: ${cache_lines[1]}'
}

fn test_nrw_check_dir_requires_an_unchanged_import_block() {
	// The validity condition, without a compiler: each requirement on its own,
	// so a narrowing that dropped one is caught here rather than in a check.
	temp_dir := os.join_path(os.vtmp_dir(), 'vls_nrw_predicate_${os.getpid()}')
	os.rmdir_all(temp_dir) or {}
	defer {
		os.rmdir_all(temp_dir) or {}
	}
	proj := os.join_path(temp_dir, 'nrwproj')
	for rel, content in nrw_base_files() {
		path := os.join_path(proj, rel.replace('/', os.path_separator))
		interop_test_must_mkdir_all(os.dir(path))
		interop_test_must_write_file(path, content)
	}
	util_file := os.join_path(proj, 'util', 'util.v')
	main_file := os.join_path(proj, 'main.v')
	program_dir := normalize_overlay_path(proj)
	module_dir := normalize_overlay_path(os.join_path(proj, 'util'))
	mut app := &App{
		open_files: {
			path_to_uri(util_file): nrw_base_files()['util/util.v']
		}
	}
	// A change confined to a function body narrows the target.
	body_edit := nrw_base_files()['util/util.v'].replace("'a'", "'b'")
	assert app.narrow_check_dir(util_file, program_dir, body_edit) == module_dir, 'a body edit narrows the target'
	// A new import, a removed import, and a reordered one do not.
	for _, changed in [
		"module util\n\nimport os\nimport strings\nimport sort\n\npub fn value() string {\n\treturn 'b'\n}\n",
		"module util\n\nimport os\n\npub fn value() string {\n\treturn 'b'\n}\n",
		"module util\n\nimport strings\nimport os\n\npub fn value() string {\n\treturn 'b'\n}\n",
	] {
		assert app.narrow_check_dir(util_file, program_dir, changed) == '', 'a changed import block keeps the program the target'
	}
	// A file that was never saved has no previous content to compare with.
	unsaved := os.join_path(proj, 'util', 'never_saved.v')
	assert app.narrow_check_dir(unsaved, program_dir, 'module util\n\nimport os\n\npub fn extra() int {\n\treturn 2\n}\n') == '', 'an unsaved file keeps the program the target'
	// A file whose module directory is the program's own has nothing to narrow.
	assert app.narrow_check_dir(main_file, app.program_root(main_file), 'module main\n\nimport util\n\nfn main() {}\n') == '', 'the program%s own directory is already the whole program'
	// A module the program imports through another one is not held by the
	// changed file's directory.
	mut nested := nrw_base_files()
	nested['util/util.v'] = 'module util\n\nimport os\nimport core\n\npub fn value() string {\n\treturn core.name()\n}\n'
	nested['core/core.v'] = "module core\n\npub fn name() string {\n\treturn 'core'\n}\n"
	core_dir := os.join_path(proj, 'core')
	interop_test_must_mkdir_all(core_dir)
	interop_test_must_write_file(os.join_path(core_dir, 'core.v'), nested['core/core.v'])
	core_file := os.join_path(core_dir, 'core.v')
	assert app.narrow_check_dir(core_file, program_dir, nested['core/core.v']) == '', 'a module reached through another keeps the program the target'
}

fn test_async_line_info_dispatch_needs_a_completed_probe() {
	mut app := &App{}
	assert !app.should_dispatch_async_line_info(), 'no probe means the loop stays synchronous'
	app.line_info_mode = .direct
	assert !app.should_dispatch_async_line_info(), 'a mode set elsewhere is not a probe of this session'
	app.line_info_probe_done = true
	assert app.should_dispatch_async_line_info(), 'a probed direct compiler runs on workers'
	app.line_info_mode = .missing
	assert !app.should_dispatch_async_line_info(), 'a retired compiler never dispatches a worker'
}

fn test_line_info_cancel_fn_reports_the_request_flag() {
	mut app := &App{}
	quiet := app.line_info_cancel_fn()
	assert quiet() == false, 'no flag means no cancellation'
	flag := &CancelFlag{}
	app.line_info_cancel = flag
	poll := app.line_info_cancel_fn()
	assert poll() == false, 'an unset flag does not cancel'
	flag.cancel()
	assert poll() == true, 'a cancelled flag cancels the pooled wait'
}

fn test_line_info_snapshot_shares_the_session_query_pool() {
	mut app := &App{
		open_files:           map[string]string{}
		v3_line_info_enabled: true
	}
	_ = app.v3_query_pool()
	defer {
		app.stop_v3_queries()
	}
	flag := &CancelFlag{}
	snap := app.line_info_snapshot(flag)
	assert snap.v3_query_servers == app.v3_query_servers, 'the worker reuses the session pool instead of making its own'
	assert snap.v3_line_info_enabled == true, 'the worker keeps the session enablement'
	assert snap.v3_one_shot_unsupported == app.v3_one_shot_unsupported, 'the worker keeps the session one-shot state'
	assert snap.line_info_workers == app.line_info_workers, 'the worker joins through the session group'
}

fn test_purge_finished_line_info_merges_worker_capabilities() {
	// A worker answers through a private snapshot: a refusal or unsupported
	// probe it discovers must reach the session through the shared flag, or
	// later requests repeat the same doomed probe and keep dispatching workers.
	mut app := &App{
		line_info_cancels: map[string]&CancelFlag{}
	}
	flag := &CancelFlag{}
	app.line_info_cancels['11'] = flag
	flag.record_line_info_missing()
	flag.record_v3_one_shot_unsupported()
	flag.finish()
	app.purge_finished_line_info()
	assert app.line_info_mode == .missing, 'the worker refusal retires the session lookups'
	assert app.line_info_unavailable, 'the session stops spawning one-shot probes'
	assert app.v3_one_shot_unsupported, 'the session stops probing the unsupported V3'
	assert '11' !in app.line_info_cancels, 'the finished flag is dropped'
	// A worker that found nothing changes no capability.
	mut quiet := &App{
		line_info_mode:    .direct
		line_info_cancels: map[string]&CancelFlag{}
	}
	plain := &CancelFlag{}
	quiet.line_info_cancels['12'] = plain
	plain.finish()
	quiet.purge_finished_line_info()
	assert quiet.line_info_mode == .direct, 'a clean worker keeps the probed mode'
	assert !quiet.line_info_unavailable
	assert !quiet.v3_one_shot_unsupported
}

fn test_cancel_and_join_line_info_workers_cancels_in_flight() {
	mut app := &App{
		line_info_cancels: map[string]&CancelFlag{}
	}
	// No workers: joining returns at once.
	app.cancel_and_join_line_info_workers()
	flag := &CancelFlag{}
	app.line_info_cancels['7'] = flag
	app.cancel_and_join_line_info_workers()
	assert flag.is_cancelled(), 'shutdown cancels the in-flight worker flag'
}

fn test_accept_shutdown_cancels_line_info_workers_before_pool_teardown() {
	// A dispatched worker's flag lives in line_info_cancels until its request
	// loop can clean it up. Shutdown must cancel it itself: waiting on the
	// shared compiler pools first blocks the only thread that can set the flag
	// the worker polls, while queued workers register pool operations.
	mut app := &App{
		open_files:        map[string]string{}
		line_info_cancels: map[string]&CancelFlag{}
		capture_output:    true
	}
	flag := &CancelFlag{}
	app.line_info_cancels['17'] = flag
	app.accept_shutdown(17)
	assert flag.is_cancelled(), 'shutdown cancels in-flight line-info workers'
	assert app.is_shutdown
	assert app.captured_output.len == 1
	assert app.captured_output[0].contains('"id":17')
}

fn test_shutdown_cancels_diagnostics_before_joining_line_info_waiters() {
	// A diagnostics check holds the shared program-copy lock across its
	// compiler run and only stops when its scheduler job goes stale. An async
	// line-info query waits on that same lock and polls its own cancel flag
	// only after acquiring it, so setting the flag alone cannot let the join
	// return while diagnostics still holds the lock.
	mut app := &App{
		open_files:        map[string]string{}
		line_info_cancels: map[string]&CancelFlag{}
		capture_output:    true
	}
	mut scheduler := new_diagnostics_scheduler()
	scheduler.paused = true
	app.diagnostics_scheduler = scheduler
	job := DiagnosticsJob{
		uri:               'file:///tmp/shutdown_lock.v'
		global_generation: scheduler.global_generation
		write_mutex:       app.write_mutex
	}
	mut pool := new_shared_diagnostics_server_pool()
	mut program := pool.program_copy('/tmp/shutdown_lock')
	check_started := chan bool{cap: 1}
	mut check_thread := spawn fn [mut scheduler, job, mut program, check_started] () {
		program.mutex.lock()
		check_started <- true
		// A compiler run would hold the copy until its job goes stale. The
		// deadline keeps a wrongly ordered teardown from hanging the suite.
		deadline := time.now().unix_milli() + 1500
		for scheduler.is_job_current(job) && time.now().unix_milli() < deadline {
			time.sleep(time.millisecond)
		}
		program.mutex.unlock()
	}()
	_ = <-check_started
	mut flag := &CancelFlag{}
	flag.cancel()
	app.line_info_cancels['21'] = flag
	mut wg := app.line_info_workers
	app.line_info_workers.add(1)
	query_done := chan bool{cap: 1}
	mut query_thread := spawn fn [mut program, mut flag, query_done, mut wg] () {
		defer {
			wg.done()
		}
		program.mutex.lock()
		was_cancelled := flag.is_cancelled()
		program.mutex.unlock()
		query_done <- was_cancelled
	}()
	// Let the query reach the lock before teardown starts.
	time.sleep(5 * time.millisecond)
	started_ms := time.now().unix_milli()
	app.accept_shutdown(21)
	elapsed_ms := time.now().unix_milli() - started_ms
	was_cancelled := <-query_done
	check_thread.wait()
	query_thread.wait()
	assert elapsed_ms < 800, 'joining before cancelling diagnostics waited ${elapsed_ms}ms'
	assert was_cancelled, 'the query saw the cancellation after it got the lock'
	assert app.is_shutdown
}

fn cached_overlay_test_app(base string, proj string, sub string, main_content string) (&App, string, string) {
	interop_test_must_mkdir_all(sub)
	work := os.join_path(base, 'work')
	interop_test_must_mkdir_all(work)
	importer := os.join_path(proj, 'helper.v')
	interop_test_must_write_file(importer, 'module main\n\nfn helper() int {\n\treturn 1\n}\n')
	main_file := os.join_path(sub, 'main.v')
	interop_test_must_write_file(main_file, 'module main\n\nfn main() {\n}\n')
	main_uri := path_to_uri(main_file)
	mut app := &App{
		temp_dir:            work
		open_files:          {
			main_uri: main_content
		}
		overlay_cache_store: new_overlay_cache_store()
	}
	return app, main_file, importer
}

fn test_cached_overlay_publishes_canonical_temp_root() {
	// A lexically aliased temp root used to be stored as-is; the compiler
	// reports canonical paths, which then fail the lexical containment test in
	// source_path_from_overlay and leak temp-tree locations to the client.
	base := os.join_path(os.temp_dir(),
		'vls_ov_canonical_${os.getpid()}_${time.now().unix_nano()}')
	proj := os.join_path(base, 'proj')
	sub := os.join_path(proj, 'sub')
	stub := os.join_path(base, 'stub')
	interop_test_must_mkdir_all(stub)
	mut app, main_file, _ := cached_overlay_test_app(base, proj, sub,
		'module main\n\nfn main() {\n\tprintln(helper())\n}\n')
	previous_tmp := os.getenv('TMPDIR')
	os.setenv('TMPDIR', os.join_path(stub, '..'), true)
	defer {
		if previous_tmp == '' {
			os.unsetenv('TMPDIR')
		} else {
			os.setenv('TMPDIR', previous_tmp, true)
		}
		app.drop_all_overlays()
		os.rmdir_all(base) or {}
	}
	overlay := app.prepare_line_info_overlay(main_file, proj) or {
		assert false, 'cached overlay must succeed: ${err}'
		return
	}
	canonical_root := normalize_overlay_path(os.real_path(overlay.temp_root))
	assert overlay.temp_root == canonical_root, 'the staging root must be canonical before it is cached'
	canonical_helper := os.join_path(canonical_root, 'helper.v')
	mapped := source_path_from_overlay(canonical_helper, overlay, '')
	assert normalize_overlay_path(mapped) ==
		normalize_overlay_path(os.join_path(overlay.source_display_root, 'helper.v')), 'a canonical compiler path must map back to the original source'
}

fn test_prepare_cached_overlay_keeps_line_info_importers() {
	base := os.join_path(os.temp_dir(), 'vls_cached_importers_${os.getpid()}')
	proj := os.join_path(base, 'proj')
	sub := os.join_path(proj, 'sub')
	defer {
		os.rmdir_all(base) or {}
	}
	main_content := 'module main\n\nfn main() {\n\tprintln(helper())\n}\n'
	mut app, main_file, importer := cached_overlay_test_app(base, proj, sub, main_content)
	defer {
		app.drop_all_overlays()
	}
	importer_content := os.read_file(importer) or { '' }
	first := app.prepare_line_info_overlay(main_file, proj) or {
		assert false, 'first cached overlay must succeed: ${err}'
		return
	}
	assert os.read_file(first.temp_source_file) or { '' } == main_content, 'the buffer is materialized'
	first_copy := os.join_path(first.temp_root, 'helper.v')
	assert !os.is_link(first_copy), 'the cached tree holds the importer as a file, not a symlink'
	assert os.read_file(first_copy) or { '' } == importer_content, 'the importer content is materialized'
	// A cache hit keeps the importer: it is part of the tracked set, not
	// re-linked from disk.
	second := app.prepare_line_info_overlay(main_file, proj) or {
		assert false, 'second cached overlay must succeed: ${err}'
		return
	}
	assert second.temp_root == first.temp_root, 'the second request hits the cache'
	second_copy := os.join_path(second.temp_root, 'helper.v')
	assert !os.is_link(second_copy), 'the cache hit keeps the importer as a file'
	assert os.read_file(second_copy) or { '' } == importer_content, 'the cache hit keeps the importer content'
}

fn test_overlay_cache_separates_nested_work_dirs() {
	// Two programs under one v.mod mirror the same project root but can have
	// different local-import closures. They must not share a cached tree.
	base := os.join_path(os.temp_dir(), 'vls_overlay_workdir_${os.getpid()}')
	proj := os.join_path(base, 'proj')
	sub := os.join_path(proj, 'sub')
	work := os.join_path(base, 'work')
	interop_test_must_mkdir_all(sub)
	interop_test_must_mkdir_all(work)
	interop_test_must_write_file(os.join_path(proj, 'v.mod'), 'Module {}\n')
	main_file := os.join_path(sub, 'main.v')
	main_content := 'module main\n\nfn main() {\n}\n'
	interop_test_must_write_file(main_file, main_content)
	defer {
		os.rmdir_all(base) or {}
	}
	mut app := &App{
		temp_dir:            work
		open_files:          {
			path_to_uri(main_file): main_content
		}
		overlay_cache_store: new_overlay_cache_store()
	}
	defer {
		app.drop_all_overlays()
	}
	outer := app.prepare_line_info_overlay(main_file, proj) or {
		assert false, 'outer cached overlay must succeed: ${err}'
		return
	}
	inner := app.prepare_line_info_overlay(main_file, sub) or {
		assert false, 'inner cached overlay must succeed: ${err}'
		return
	}
	assert outer.source_root == inner.source_root, 'both checks mirror the project root'
	assert outer.source_work_dir != inner.source_work_dir, 'the checks start from different directories'
	assert outer.temp_root != inner.temp_root, 'distinct work dirs need distinct cached trees'
	mut store := app.overlay_cache_store or {
		assert false, 'the cached path sets the store'
		return
	}
	assert store.entries.len == 2, 'the cache keeps one entry per root and work dir'
}

fn test_evict_expired_overlays_frees_idle_trees() {
	base := os.join_path(os.temp_dir(), 'vls_overlay_evict_${os.getpid()}')
	proj := os.join_path(base, 'proj')
	sub := os.join_path(proj, 'sub')
	work := os.join_path(base, 'work')
	defer {
		os.rmdir_all(base) or {}
	}
	main_content := 'module main\n\nfn main() {\n}\n'
	mut app, main_file, _ := cached_overlay_test_app(base, proj, sub, main_content)
	defer {
		app.drop_all_overlays()
	}
	first := app.prepare_line_info_overlay(main_file, proj) or {
		assert false, 'cached overlay must succeed: ${err}'
		return
	}
	mut store := app.overlay_cache_store or {
		assert false, 'the cached path sets the store'
		return
	}
	mut key := ''
	for k in store.entries.keys() {
		key = k
	}
	assert os.is_dir(first.temp_root), 'the published tree exists'
	mut entry := store.entries[key] or {
		assert false, 'the cached entry exists'
		return
	}
	idle_ms := time.now().unix_milli() - overlay_idle_evict_ms - 1
	entry.built_ms = idle_ms
	entry.used_ms = idle_ms
	store.entries[key] = entry

	app.evict_expired_overlays(time.now().unix_milli())
	// The idle entry stops being a cache hit, but its tree is retired, not
	// deleted: a compiler run may still be reading it. It stays until older
	// than any possible compiler run.
	assert os.is_dir(first.temp_root), 'the retired tree stays for in-flight readers'
	mut retired_entry := store.entries[key] or {
		assert false, 'the entry stays as the owner of the retired tree'
		return
	}
	assert retired_entry.temp_root == '', 'the idle entry no longer publishes a tree'
	assert retired_entry.retired.len == 1, 'the tree is retired for draining'
	assert retired_entry.retired[0].root == first.temp_root
	// Once older than any possible compiler run, a later pass deletes it.
	aged_ms := time.now().unix_milli() + overlay_retired_ttl_ms() + 1
	app.evict_expired_overlays(aged_ms)
	assert key !in store.entries, 'an aged idle entry leaves the store'
	assert !os.is_dir(first.temp_root), 'its tree is removed once no reader can use it'
}

fn test_drop_overlays_under_removes_a_closed_workspace() {
	base := os.join_path(os.temp_dir(), 'vls_overlay_closed_ws_${os.getpid()}')
	proj := os.join_path(base, 'proj')
	sub := os.join_path(proj, 'sub')
	work := os.join_path(base, 'work')
	defer {
		os.rmdir_all(base) or {}
	}
	main_content := 'module main\n\nfn main() {\n}\n'
	mut app, main_file, _ := cached_overlay_test_app(base, proj, sub, main_content)
	defer {
		app.drop_all_overlays()
	}
	first := app.prepare_line_info_overlay(main_file, proj) or {
		assert false, 'cached overlay must succeed: ${err}'
		return
	}
	mut store := app.overlay_cache_store or {
		assert false, 'the cached path sets the store'
		return
	}
	assert store.entries.len == 1, 'the workspace has one cached entry'

	app.drop_overlays_under(proj)
	// The entry stops being a cache hit, but its tree is retired for any
	// in-flight compiler reader, not deleted at once.
	assert os.is_dir(first.temp_root), 'the retired tree stays for in-flight readers'
	assert store.entries.len == 1, 'the entry stays as the owner of the retired tree'
	mut key := ''
	for k in store.entries.keys() {
		key = k
	}
	mut retired_entry := store.entries[key] or {
		assert false, 'the retired owner exists'
		return
	}
	assert retired_entry.temp_root == '', 'closing the workspace unpublishes the tree'
	assert retired_entry.retired.len == 1, 'the tree is retired for draining'
	assert retired_entry.retired[0].root == first.temp_root
	// Once older than any possible compiler run, an eviction pass deletes it.
	aged_ms := time.now().unix_milli() + overlay_retired_ttl_ms() + 1
	app.evict_expired_overlays(aged_ms)
	assert store.entries.len == 0, 'an aged closed-workspace entry leaves the store'
	assert !os.is_dir(first.temp_root), 'its tree is removed once no reader can use it'
}

fn test_invalidate_overlay_for_disk_change_stales_only_covering_entries() {
	base := os.join_path(os.temp_dir(), 'vls_overlay_invalidate_${os.getpid()}')
	proj := os.join_path(base, 'proj')
	sub := os.join_path(proj, 'sub')
	defer {
		os.rmdir_all(base) or {}
	}
	main_content := 'module main\n\nfn main() {\n\tprintln(helper())\n}\n'
	mut app, main_file, _ := cached_overlay_test_app(base, proj, sub, main_content)
	defer {
		app.drop_all_overlays()
	}
	first := app.prepare_line_info_overlay(main_file, proj) or {
		assert false, 'cached overlay must succeed: ${err}'
		return
	}
	mut store := app.overlay_cache_store or {
		assert false, 'the cached path sets the store'
		return
	}
	mut key := ''
	for k in store.entries.keys() {
		key = k
	}
	entry := store.entries[key] or {
		assert false, 'the cached entry exists'
		return
	}
	assert entry.built_ms > 0, 'a fresh entry is trusted'
	// A file outside the project leaves the entry alone.
	app.invalidate_overlay_for_disk_change(os.join_path(base, 'elsewhere.v'))
	assert (store.entries[key] or { entry }).built_ms == entry.built_ms, 'an unrelated path invalidates nothing'
	// A created file inside the project stales the entry, so the next
	// request rebuilds the tree instead of refreshing the old listing.
	app.invalidate_overlay_for_disk_change(os.join_path(proj, 'new.v'))
	assert (store.entries[key] or { entry }).built_ms == 0, 'a disk create stales the covering entry'
	second := app.prepare_line_info_overlay(main_file, proj) or {
		assert false, 'overlay after invalidation must succeed: ${err}'
		return
	}
	assert second.temp_root != first.temp_root, 'a staled entry rebuilds the tree'
}

fn test_invalidate_overlay_bumps_epoch_and_rebuild_reflects_disk() {
	// A watcher invalidation bumps the store epoch so any staging build that
	// mirrored the disk before the change discards its tree instead of
	// publishing stale contents (the epoch guard in prepare_cached_overlay).
	// This pins the invalidation -> epoch -> fresh-rebuild contract: after a
	// create on disk, the rebuilt tree must carry the new listing.
	base := os.join_path(os.temp_dir(), 'vls_overlay_epoch_${os.getpid()}')
	proj := os.join_path(base, 'proj')
	sub := os.join_path(proj, 'sub')
	defer {
		os.rmdir_all(base) or {}
	}
	main_content := 'module main\n\nfn main() {\n\tprintln(helper())\n}\n'
	mut app, main_file, _ := cached_overlay_test_app(base, proj, sub, main_content)
	defer {
		app.drop_all_overlays()
	}
	first := app.prepare_line_info_overlay(main_file, proj) or {
		assert false, 'first cached overlay must succeed: ${err}'
		return
	}
	mut store := app.overlay_cache_store or {
		assert false, 'the cached path sets the store'
		return
	}
	epoch_before := store.epoch
	// A create inside the project stales the entry and bumps the epoch, so a
	// staging build in flight cannot publish its pre-change tree as fresh.
	new_file := os.join_path(os.dir(main_file), 'added.v')
	interop_test_must_write_file(new_file, 'module main\n\nfn added() {}\n')
	app.invalidate_overlay_for_disk_change(new_file)
	assert store.epoch > epoch_before, 'a disk change bumps the overlay epoch'
	second := app.prepare_line_info_overlay(main_file, proj) or {
		assert false, 'overlay after invalidation must succeed: ${err}'
		return
	}
	assert second.temp_root != first.temp_root, 'the staled entry rebuilds the tree'
	added_copy := os.join_path(os.dir(second.temp_source_file), os.file_name(new_file))
	assert os.exists(added_copy), 'the rebuilt tree carries the new disk listing'
}

fn test_prepare_cached_overlay_hit_preserves_build_time() {
	// The overlay TTL is anchored to the build: a cache hit reuses the tree
	// without refreshing its deadline. Refreshing it on every hit would let
	// requests less than one TTL apart keep a stale symlinked listing (a new
	// or deleted `.v` sibling on disk) alive indefinitely.
	base := os.join_path(os.temp_dir(), 'vls_overlay_ttl_${os.getpid()}')
	proj := os.join_path(base, 'proj')
	sub := os.join_path(proj, 'sub')
	defer {
		os.rmdir_all(base) or {}
	}
	main_content := 'module main\n\nfn main() {\n\tprintln(helper())\n}\n'
	mut app, main_file, _ := cached_overlay_test_app(base, proj, sub, main_content)
	defer {
		app.drop_all_overlays()
	}
	first := app.prepare_line_info_overlay(main_file, proj) or {
		assert false, 'first cached overlay must succeed: ${err}'
		return
	}
	mut store := app.overlay_cache_store or {
		assert false, 'the cached path sets the store'
		return
	}
	mut key := ''
	for k in store.entries.keys() {
		key = k
	}
	entry := store.entries[key] or {
		assert false, 'the cached entry exists'
		return
	}
	// Age the entry within the TTL, so the next request still hits the cache
	// but a refresh of the deadline would show.
	aged_ms := time.now().unix_milli() - 1000
	store.entries[key] = OverlayCacheEntry{
		...entry
		built_ms: aged_ms
	}
	second := app.prepare_line_info_overlay(main_file, proj) or {
		assert false, 'second cached overlay must succeed: ${err}'
		return
	}
	assert second.temp_root == first.temp_root, 'the second request hits the cache'
	assert (store.entries[key] or { entry }).built_ms == aged_ms, 'a hit preserves the build time instead of refreshing the TTL'
	assert (store.entries[key] or { entry }).used_ms > aged_ms, 'a hit refreshes the idle clock used for eviction'
}

fn test_tcp_disconnect_teardown_joins_line_info_workers() {
	// The request loop joins async line-info workers before it tears the
	// session down, and the TCP handler joins again before it closes the
	// connection: a client that disconnects mid-compile must never leave a
	// worker writing through the snapshot's `tcp_conn` pointer afterwards.
	// Joining twice is safe (the second join returns at once).
	mut app := &App{
		line_info_cancels: map[string]&CancelFlag{}
	}
	flag := &CancelFlag{}
	app.line_info_cancels['9'] = flag
	app.line_info_workers.add(1)
	app.line_info_workers.done()
	app.cancel_and_join_line_info_workers()
	assert flag.is_cancelled(), 'teardown cancels the in-flight worker flag'
	app.cancel_and_join_line_info_workers()
}

fn test_missing_line_info_checker_warning_pairing() {
	// The detector and the user-facing repair stay paired: the output an older
	// launcher prints when no checker is available is recognized, and the
	// warning names the repair. Windows-compatible (no compiler stub); the Unix
	// stub test covers the end-to-end retire.
	assert compiler_reports_missing_compat_compiler('`-vls-mode` requires the compatibility compiler, but no usable fallback was found; run `make v1` now...')
	mut app := &App{
		capture_output: true
	}
	app.report_missing_compatibility_compiler()
	assert app.captured_output.len == 1, 'the repair is reported once'
	assert app.captured_output[0].contains('-vls-mode'), 'the repair names the line-info options'
	assert app.captured_output[0].contains('VLS_V_COMMAND'), 'the repair names `VLS_V_COMMAND`'
}

fn test_prepare_cached_overlay_isolates_concurrent_snapshots() {
	// Two async requests carry different open-file snapshots against the same
	// root. Sharing one published tree would let the second worker's files
	// mix with the first's: each snapshot gets its own tree, and the first
	// tree keeps its own content instead of being overwritten in place.
	base := os.join_path(os.temp_dir(), 'vls_cached_isolate_${os.getpid()}')
	proj := os.join_path(base, 'proj')
	sub := os.join_path(proj, 'sub')
	defer {
		os.rmdir_all(base) or {}
	}
	first_content := 'module main\n\nfn main() {\n\tprintln(1)\n}\n'
	mut app, main_file, _ := cached_overlay_test_app(base, proj, sub, first_content)
	defer {
		app.drop_all_overlays()
	}
	first := app.prepare_line_info_overlay(main_file, proj) or {
		assert false, 'first cached overlay must succeed: ${err}'
		return
	}
	assert os.read_file(first.temp_source_file) or { '' } == first_content, 'the first tree holds the first snapshot'
	second_content := 'module main\n\nfn main() {\n\tprintln(2)\n}\n'
	main_uri := path_to_uri(main_file)
	app.open_files[main_uri] = second_content
	second := app.prepare_line_info_overlay(main_file, proj) or {
		assert false, 'second cached overlay must succeed: ${err}'
		return
	}
	assert second.temp_root != first.temp_root, 'a different snapshot gets its own tree, never an in-place overwrite'
	assert os.read_file(first.temp_source_file) or { '' } == first_content, 'the first tree still holds the first snapshot for its draining reader'
	assert os.read_file(second.temp_source_file) or { '' } == second_content, 'the second tree holds the second snapshot'
}
