// Copyright (c) 2025 Alexander Medvednikov. All rights reserved.
// Use of this source code is governed by a GPL license that can be found in the LICENSE file.
module main

import json2
import os
import v.vmod
import strings
import sync
import time

// Keep runtime-derived compiler settings behind functions. Function-call module constants can
// crash V3's parallel constant precomputation while compiling VLS.
fn resolve_v_compiler_exe() string {
	configured := os.getenv('VLS_V_COMMAND').trim_space()
	if configured != '' {
		unwrapped := resolve_wrapper_target(configured)
		if unwrapped != '' {
			return normalize_compiler_path(unwrapped)
		}
		// A bare name (`v`, `v.exe`) names an executable, not a path: resolve
		// it through PATH so `VLS_V_COMMAND=v` keeps working when `v` is on
		// PATH but the literal string `v` is not a file. Anything with a path
		// separator is a path and is kept as given (modulo `.exe` below).
		if !configured.contains(os.path_separator) && !configured.contains('/') {
			if found := os.find_abs_path_of_executable(configured) {
				// PATH may resolve the name to a launcher shim, exactly like
				// the no-override path below: unwrap it before normalizing.
				path_unwrapped := resolve_wrapper_target(found)
				if path_unwrapped != '' {
					return normalize_compiler_path(path_unwrapped)
				}
				return normalize_compiler_path(found)
			}
			return configured
		}
		return normalize_compiler_path(configured)
	}
	found := os.find_abs_path_of_executable('v') or { 'v' }
	unwrapped := resolve_wrapper_target(found)
	if unwrapped != '' {
		return normalize_compiler_path(unwrapped)
	}
	return normalize_compiler_path(found)
}

// normalize_compiler_path appends `.exe` on Windows when the candidate names a
// path without an extension but only the `.exe` sibling exists (e.g.
// `VLS_V_COMMAND=C:\V\v` while the file is `C:\V\v.exe`). `CreateProcessW`
// never appends an extension to a name that already carries one, so names with
// an extension are returned untouched. On other platforms this is identity.
fn normalize_compiler_path(candidate string) string {
	$if windows {
		if candidate == '' || candidate == 'v' {
			return candidate
		}
		if os.is_file(candidate) {
			return candidate
		}
		lower := candidate.to_lower()
		if lower.ends_with('.exe') || lower.ends_with('.bat') || lower.ends_with('.cmd') {
			return candidate
		}
		with_exe := candidate + '.exe'
		if os.is_file(with_exe) {
			return with_exe
		}
		return candidate
	} $else {
		return candidate
	}
}

// resolve_wrapper_target unwraps a Windows launcher shim (a `.bat`/`.cmd`
// file that forwards to the real compiler executable) so compiler-relative
// lookups such as the vlib directory resolve against the real installation
// instead of the shim's directory. It returns '' when `candidate` is not a
// wrapper or no usable target is found, in which case the caller keeps the
// original path.
fn resolve_wrapper_target(candidate string) string {
	if candidate == '' || candidate == 'v' {
		return ''
	}
	lower := candidate.to_lower()
	if !(lower.ends_with('.bat') || lower.ends_with('.cmd')) {
		return ''
	}
	content := os.read_file(candidate) or { return '' }
	for line in content.split_into_lines() {
		trimmed := line.trim_space()
		if !trimmed.starts_with('"') {
			continue
		}
		end := trimmed[1..].index('"') or { continue }
		target := trimmed[1..end + 1]
		target_lower := target.to_lower()
		if target_lower.ends_with('.bat') || target_lower.ends_with('.cmd') {
			continue
		}
		if os.is_file(target) {
			return target
		}
	}
	return ''
}

// compiler_is_available reports whether the V compiler was resolved to a real
// executable path. When false, compiler-backed features cannot work
// and the failure should be surfaced to the user rather than masked as empty
// results (P1-03).
fn compiler_is_available() bool {
	v_exe := resolve_v_compiler_exe()
	return v_exe != 'v' && os.exists(v_exe)
}

// hex_nibble returns the numeric value of a single hex digit, or none.
fn hex_nibble(c u8) ?u8 {
	return match c {
		`0`...`9` { u8(c - `0`) }
		`a`...`f` { u8(c - `a` + 10) }
		`A`...`F` { u8(c - `A` + 10) }
		else { none }
	}
}

// percent_decode decodes %XX escapes in a URI path component into raw bytes.
// Invalid escapes are left untouched so the function never fails on odd input.
fn percent_decode(s string) string {
	if !s.contains('%') {
		return s
	}
	mut out := []u8{cap: s.len}
	mut i := 0
	for i < s.len {
		c := s[i]
		if c == `%` && i + 2 < s.len {
			hi := hex_nibble(s[i + 1]) or {
				out << c
				i++
				continue
			}
			lo := hex_nibble(s[i + 2]) or {
				out << c
				i++
				continue
			}
			out << u8(hi * 16 + lo)
			i += 3
			continue
		}
		out << c
		i++
	}
	return out.bytestr()
}

// path_needs_escape reports whether a byte must be percent-encoded in a URI
// path. Unreserved characters (RFC 3986) plus the path separators '/' are kept.
fn path_byte_needs_escape(c u8) bool {
	return match c {
		`a`...`z`, `A`...`Z`, `0`...`9`, `-`, `.`, `_`, `~`, `/`, `:` { false }
		else { true }
	}
}

// percent_encode_path percent-encodes a filesystem path for use in a file URI,
// preserving '/' separators and drive-letter colons.
fn percent_encode_path(s string) string {
	mut sb := strings.new_builder(s.len + 8)
	for c in s.bytes() {
		if path_byte_needs_escape(c) {
			sb.write_string('%')
			sb.write_string(c.hex().to_upper())
		} else {
			sb.write_u8(c)
		}
	}
	return sb.str()
}

// uri_to_path converts a `file:` DocumentUri to a local filesystem path.
// It percent-decodes the path component, strips an empty authority, drops any
// query/fragment, and normalizes Windows drive paths (/C:/... -> C:/...).
// Non-`file:` URIs and bare paths are returned unchanged.
fn uri_to_path(uri string) string {
	if uri == '' {
		return ''
	}
	if !uri.starts_with('file:') {
		return uri
	}
	mut rest := uri[5..].clone() // strip 'file:'
	mut authority := ''
	if rest.starts_with('//') {
		rest = rest[2..]
		if slash := rest.index('/') {
			authority = rest[..slash]
			rest = rest[slash..]
		} else {
			// Authority only, no path component.
			authority = rest
			rest = ''
		}
	}
	// Strip fragment then query (these are only meaningful when unescaped).
	if hash := rest.index('#') {
		rest = rest[..hash]
	}
	if q := rest.index('?') {
		rest = rest[..q]
	}
	decoded := percent_decode(rest)
	// An empty or `localhost` authority denotes the local machine (RFC 8089), so
	// the path is local: file://localhost/tmp/main.v -> /tmp/main.v. A genuine
	// remote authority is preserved as a UNC path (//server/share/...).
	if authority != '' && authority.to_lower() != 'localhost' {
		return '//' + authority + decoded
	}
	// Windows drive path: /C:/Users/... -> C:/Users/...
	if decoded.len > 2 && decoded[0] == `/` && decoded[2] == `:` {
		return decoded[1..]
	}
	return decoded
}

// path_is_within_with_case reports whether `path` lies inside `dir` using the
// requested case sensitivity. Both arguments are expected to use '/' separators.
fn path_is_within_with_case(path string, dir string, case_insensitive bool) bool {
	if dir == '' {
		return false
	}
	// Normalize path separators so Windows backslash paths compare correctly.
	mut p := path.replace('\\', '/')
	mut d := dir.replace('\\', '/').trim_right('/')
	if case_insensitive {
		p = p.to_lower()
		d = d.to_lower()
	}
	if d == '' {
		// dir was the filesystem root.
		return p.starts_with('/')
	}
	return p == d || p.starts_with(d + '/')
}

// path_is_within reports whether `path` lies inside directory `dir`, using a
// boundary-aware comparison so that e.g. /foo/barley is NOT treated as inside
// /foo/bar (P1-01). Windows filesystem paths are compared case-insensitively.
fn path_is_within(path string, dir string) bool {
	$if windows {
		return path_is_within_with_case(path, dir, true)
	}
	return path_is_within_with_case(path, dir, false)
}

// path_relative_to_with_case returns `path` relative to `dir` using the
// requested case sensitivity. It slices by the original prefix length so paths
// that differ only in casing still produce a valid relative path.
fn path_relative_to_with_case(path string, dir string, case_insensitive bool) ?string {
	if !path_is_within_with_case(path, dir, case_insensitive) {
		return none
	}
	d := dir.trim_right('/')
	if d == '' {
		return path.trim_string_left('/')
	}
	if path.len == d.len {
		return ''
	}
	return path[d.len..].trim_string_left('/')
}

// path_relative_to returns `path` relative to `dir` using platform filesystem
// case rules.
fn path_relative_to(path string, dir string) ?string {
	$if windows {
		return path_relative_to_with_case(path, dir, true)
	}
	return path_relative_to_with_case(path, dir, false)
}

// path_to_uri converts a local filesystem path to a `file:` DocumentUri,
// percent-encoding characters that are not allowed unescaped in a URI path.
fn path_to_uri(path string) string {
	if path == '' {
		return 'file:///'
	}
	mut normalized := os.to_slash(path)
	// A UNC path carries its host in the URI authority (RFC 8089), so
	// `//server/share/main.v` must become `file://server/share/main.v`. Treating
	// it as an ordinary absolute path instead yields `file:////server/share/...`,
	// which is not a valid file URI and, worse, no longer round-trips: a client
	// that opened the file as `file://server/share/main.v` would never match the
	// key VLS derives for it.
	if normalized.starts_with('//') {
		return 'file:' + percent_encode_path(normalized)
	}
	// Windows drive letter: C:/Users/... -> /C:/Users/... so the URI keeps a
	// leading slash before the authority-less path.
	if normalized.len >= 2 && normalized[1] == `:` {
		normalized = '/' + normalized
	}
	encoded := percent_encode_path(normalized)
	if encoded.starts_with('/') {
		return 'file://' + encoded
	}
	return 'file:///' + encoded
}

// make_unique_temp_path returns a collision-resistant temp file path in the
// system temp dir, tagged with the caller's purpose, the pid, a nanosecond
// timestamp, and a per-process counter, so sequential requests for same-named
// files never return the same path (P1-12). The counter is what separates two
// calls: on Windows consecutive `unix_nano` readings usually fall in the same
// tick, so the timestamp alone does not tell them apart.
fn make_unique_temp_path(tag string, real_path string) string {
	ext := os.file_ext(real_path)
	safe_ext := if ext == '' { '.v' } else { ext }
	name := os.file_name(real_path)
	base := if name.contains('.') { name.all_before_last('.') } else { name }
	// A function-local static keeps the counter out of module scope. It needs
	// `unsafe` because statics are unchecked shared state; the bump happens
	// before anything else reads it.
	unsafe {
		mut static seq := u64(0)
		seq++
		return os.join_path(os.temp_dir(), '${tag}_${os.getpid()}_${time.now().unix_nano()}_${seq}_${base}${safe_ext}')
	}
}

fn make_singlefile_temp_path(temp_root string, real_path string, purpose string) string {
	root := if temp_root != '' { temp_root } else { os.temp_dir() }
	ext := os.file_ext(real_path)
	safe_ext := if ext == '' { '.v' } else { ext }
	tag := if purpose == '' { 'work' } else { purpose }
	return os.join_path(root, 'vls_${tag}_${os.getpid()}_${time.now().unix_nano()}${safe_ext}')
}

// build_v_check_args_single builds the check arguments for one file. Every
// value is passed as a separate argv element to os.Process, so no shell
// metacharacter in a path can alter the executed command.
fn build_v_check_args_single(file_to_check string, is_library_module bool) []string {
	return build_v_check_args(file_to_check, is_library_module)
}

fn build_v_check_args_multifile(is_library_module bool) []string {
	return build_v_check_args('.', is_library_module)
}

fn build_v_check_args(target string, is_library_module bool) []string {
	mut args := []string{cap: 4}
	if is_library_module {
		// Library modules have no `fn main()`. Without `-shared`, the compiler
		// reports that absence as an error before checking the actual source.
		args << '-shared'
	}
	// Do not add `-w`: omitting it preserves V3's default warning diagnostics.
	args << ['-check', '-nocolor', target]
	return args
}

fn build_v_line_info_args_multifile(rel_file string, line_info string) []string {
	return ['-w', '-check', '-nocolor', '-vls-mode', '-line-info', '${rel_file}:${line_info}',
		'.']
}

fn build_v_line_info_args_single(file_to_check string, line_info string, compile_target string) []string {
	return ['-w', '-check', '-nocolor', '-vls-mode', '-line-info', '${file_to_check}:${line_info}',
		compile_target]
}

// LineInfoMode records whether the configured `v` answers the `-line-info`
// checker that serves hover, completion, signature help, and go-to-definition.
// The mode is probed from the first real request: a compiler that refuses or
// cannot serve the options retires compiler-backed lookups for the session
// instead of paying a process spawn per request.
enum LineInfoMode {
	unknown // not probed yet — try the options as-is
	direct  // the compiler answers `-vls-mode` / `-line-info` itself
	missing // no compiler serves them — answer from VLS's own index
}

// line_info_flags are the options older compilers may reject when asked for line info.
const line_info_flags = ['-line-info', '-vls-mode', '-json-errors']

// compiler_rejects_any_option reports whether a compiler invocation failed
// because one of `options` is not understood. V prints "unknown option `-flag`"
// on a line of its own and exits before doing any work, so a refusal is read off
// a normal request instead of costing a separate probe process. The match is
// anchored to a whole line so a diagnostic that merely quotes the text cannot
// change how VLS drives the compiler for the rest of the session.
fn compiler_rejects_any_option(output string, options []string) bool {
	if !output.contains('unknown option `') && !output.contains('Unknown argument `') {
		return false
	}
	for line in output.split_into_lines() {
		trimmed := line.trim_space()
		for option in options {
			if trimmed == 'unknown option `${option}`' || trimmed == 'Unknown argument `${option}`' {
				return true
			}
		}
	}
	return false
}

fn compiler_rejects_line_info(output string) bool {
	return compiler_rejects_any_option(output, line_info_flags)
}

// compiler_reports_missing_compat_compiler reports whether the compiler output
// shows that no checker can serve `-vls-mode` / `-line-info` (e.g. "`-vls-mode`
// requires the compatibility compiler, but no usable ... fallback was found").
// Retrying would only burn another compile, so the session should retire
// compiler-backed lookups instead of paying doomed process spawns per request.
fn compiler_reports_missing_compat_compiler(output string) bool {
	return output.contains('requires the compatibility compiler') && output.contains('no usable')
}

// compiler_refused_and_stopped reports whether an invocation printed its refusal
// and nothing else, which is how a launcher with no answer at all behaves. One
// that recovers by rerunning the request against a compatibility compiler always
// says more — at minimum the notice naming that compiler — so an empty payload
// from it is an ordinary "nothing here" rather than proof that the options are
// unserviceable. Only the former may retire the compiler-backed lookups.
fn compiler_refused_and_stopped(output string) bool {
	mut refusals := 0
	for line in output.split_into_lines() {
		trimmed := line.trim_space()
		if trimmed == '' {
			continue
		}
		if !trimmed.starts_with('unknown option `') && !trimmed.starts_with('Unknown argument `') {
			return false
		}
		refusals++
	}
	return refusals > 0
}

// compiler_lacks_compatibility_compiler reports whether an older V launcher
// could not reach the V1 compatibility compiler it used to need for
// `-vls-mode` / `-line-info`. The launcher prints a single-line refusal and
// exits without compiling, and that refusal is not an "unknown option" line,
// so `compiler_rejects_line_info` never sees it. Without this check VLS keeps
// paying a process launch per request for an answer that can never arrive,
// and answers every hover, completion, and definition with an empty result
// while saying nothing about why. Each refusal form below is one
// `ensure_v1_fallback` failure in such a launcher.
fn compiler_lacks_compatibility_compiler(output string) bool {
	for line in output.split_into_lines() {
		trimmed := line.trim_space()
		if trimmed == '' {
			continue
		}
		// A launcher can announce a fallback build before either answering the
		// request or reporting that the build failed. Keep scanning for a failure.
		if trimmed.contains('running `make v1` now') {
			continue
		}
		if trimmed.starts_with('`-vls-mode` requires the compatibility compiler, but ') {
			return true
		}
		if trimmed.starts_with('`make v1` failed') {
			return true
		}
		if trimmed.starts_with('`make v1` completed without installing') {
			return true
		}
	}
	return false
}

// report_missing_compatibility_compiler tells the user that the configured `v`
// cannot serve the compiler-backed lookups, and how to fix it. Without this the
// editor shows a VLS that highlights code but silently answers nothing for
// completion, hover, signature help, and go to definition, which is
// indistinguishable from VLS being broken.
//
// No "already warned" flag is needed: the caller sets `line_info_mode` to
// `.missing` first, and from then on `run_v_line_info` returns from its early
// `.missing` check without reaching this point, so it is reached at most once per
// session.
fn (mut app App) report_missing_compatibility_compiler() {
	app.send_show_message('vls: the configured V compiler cannot serve completion, hover, signature help, or go to definition, because it does not support `-vls-mode` / `-line-info`. Set `VLS_V_COMMAND` to a V compiler that does. Diagnostics and formatting are unaffected.', 2)
}

// report_line_info_unavailable runs once per session when the compiler refuses
// the line-info request before doing any work.
fn (mut app App) report_line_info_unavailable(compatibility_missing bool) {
	mut message := 'vls: the configured V compiler cannot answer editor queries. Hover, completion, signature help, and go to definition may have limited results.'
	if compatibility_missing {
		message += ' To build the compatibility compiler for this V version, run `make v1` in its source directory.'
	}
	message += ' Update V or set `VLS_V_COMMAND` to a V compiler that supports `-line-info`.'
	app.send_show_message(message, 2)
}

// normalize_v_line_info_output extracts the line-info payload from combined
// stdout and stderr, which may also contain compiler diagnostics or notices.
fn normalize_v_line_info_output(output string, method Method) string {
	trimmed := output.trim_space()
	if method == .inlay_hint {
		// A single JSON line; errors and warnings may be printed around it.
		for line in trimmed.split_into_lines() {
			if line.starts_with('{"inlay_hints":') {
				return line
			}
		}
		return ''
	}
	if method in [.completion, .signature_help, .hover] {
		start := trimmed.index('{') or { return '' }
		end := trimmed.last_index('}') or { return '' }
		if end < start {
			return ''
		}
		return trimmed[start..end + 1]
	}
	if method in [.definition, .declaration, .type_definition, .implementation] {
		lines := trimmed.split_into_lines()
		for i := lines.len - 1; i >= 0; i-- {
			line := lines[i].trim_space()
			fields := line.split(':')
			if fields.len >= 3 && fields[fields.len - 2].is_int()
				&& fields[fields.len - 1].is_int() {
				return line
			}
		}
	}
	return ''
}

// CompilerInlayHints is the output of the compiler's `-line-info file:L:ih^C` mode.
struct CompilerInlayHints {
	inlay_hints []CompilerInlayHint
}

struct CompilerInlayHint {
	line    int // 0-based
	col     int // 0-based byte column
	label   string
	kind    int
	tooltip string
}

fn build_v_fmt_args(temp_file string) []string {
	return ['fmt', '-inprocess', '-w', temp_file]
}

// run_v_fmt prefers the lower-latency `-inprocess` formatter and falls back to
// the standalone `v fmt -w` invocation when it fails (for example on older V
// releases without `-inprocess`, or when its first-run compilation times out).
// Both attempts' diagnostics are returned if the fallback also fails.
fn run_v_fmt(temp_file string) os.Result {
	inprocess := run_v_argv(build_v_fmt_args(temp_file), '')
	if inprocess.exit_code == 0 {
		return inprocess
	}
	fallback := run_v_argv(['fmt', '-w', temp_file], '')
	if fallback.exit_code == 0 {
		return fallback
	}
	return os.Result{
		exit_code: fallback.exit_code
		output:    'inprocess: ${inprocess.output}\nfallback: ${fallback.output}'
	}
}

// build_v_run_args builds the compiler arguments used by the Run Main code lens.
// Run Main executes the whole containing module from its working directory.
fn build_v_run_args() []string {
	return ['-nocolor', 'run', '.']
}

fn build_v_run_compile_args(executable_path string) []string {
	return ['-nocolor', '-o', executable_path, '.']
}

// build_v_test_args builds the compiler arguments used by the Run File and Run Test lenses.
// An empty function name runs every test in the file; otherwise only that test is selected.
fn build_v_test_args(file_path string, fn_name string) []string {
	mut args := ['-nocolor', 'test', file_path]
	if fn_name != '' {
		args << ['-run-only', fn_name]
	}
	return args
}

fn build_v_test_compile_args(file_path string, fn_name string, executable_path string) []string {
	mut args := ['-nocolor', '-skip-running', '-o', executable_path, file_path]
	if fn_name != '' {
		args << ['-run-only', fn_name]
	}
	return args
}

// parse_v_check_diagnostics converts V3's flat-AST checker output into the
// compiler-neutral diagnostic representation used by the LSP layer. V3 emits
// headers as `path:line:column: severity: message`; stage-specific severities
// such as `builder error` are exposed to LSP clients as errors. Paths may
// themselves contain colons, so location fields are peeled from the right.
fn parse_v_check_diagnostics(output string, source_dir string) []JsonError {
	mut diagnostics := []JsonError{}
	mut active := -1
	// A function declared twice is said without a position, `builder error:
	// redefinition of function `f``, and then where each declaration is, on
	// lines of their own: each declaration gets that error.
	mut unplaced := ''
	for line in output.split_into_lines() {
		if diagnostic := parse_v_check_diagnostic_header(line, source_dir) {
			diagnostics << if diagnostic.level == 'conflicting declaration' {
				JsonError{
					...diagnostic
					message: if unplaced != '' {
						unplaced
					} else {
						'conflicting declaration: ${diagnostic.message}'
					}
					level:   'error'
				}
			} else {
				diagnostic
			}
			active = diagnostics.len - 1
			continue
		}
		if _, message := program_diagnostic_level(line) {
			unplaced = message
			continue
		}
		if active >= 0 && diagnostics[active].len == 0 {
			underline_len := v_diagnostic_underline_len(line)
			if underline_len > 0 {
				diagnostics[active] = JsonError{
					...diagnostics[active]
					len: underline_len
				}
			}
		}
	}
	return diagnostics
}

// parse_v_check_program_diagnostics reads the diagnostics V prints without a
// position, which are about the program rather than a place in it, as a module
// imported under a name its files do not declare. Each is placed in the files of
// `source_dir` it names, else in `checked_file`: on the import, the module
// declaration or the function it quotes, else on the first line.
fn parse_v_check_program_diagnostics(output string, source_dir string, checked_file string) []JsonError {
	mut result := []JsonError{}
	mut seen := map[string]bool{}
	lines := output.split_into_lines()
	for i, line in lines {
		level, message := program_diagnostic_level(line) or { continue }
		// A redefinition names its declarations on the lines that follow, which
		// show it (see parse_v_check_diagnostics).
		if i + 1 < lines.len && lines[i + 1].contains(': conflicting declaration: ') {
			continue
		}
		mut targets := []string{}
		for word in message.fields() {
			token := word.trim('`"\'(),;').trim_right('.:')
			if !token.ends_with('.v') || token in targets {
				continue
			}
			token_path := if os.is_abs_path(token) {
				token
			} else {
				os.join_path(source_dir, token)
			}
			if os.is_file(token_path) {
				targets << token
			}
		}
		if targets.len == 0 {
			targets << checked_file
		}
		quoted := quoted_words(message)
		// What the message is about comes first: a function it names is looked
		// for before a module of the same name.
		keywords := if message.contains('function') {
			['fn ', 'pub fn ', 'import ', 'module ']
		} else {
			['import ', 'module ', 'fn ', 'pub fn ']
		}
		for target in targets {
			path := if os.is_abs_path(target) { target } else { os.join_path(source_dir, target) }
			line_nr, col, len := program_diagnostic_place(os.read_lines(path) or { []string{} },
				quoted, keywords)
			key := '${target}:${line_nr}:${message}'
			if key in seen {
				continue
			}
			seen[key] = true
			result << JsonError{
				path:    target
				message: message
				line_nr: line_nr
				col:     col
				len:     len
				level:   level
			}
		}
	}
	return result
}

// program_diagnostic_level returns the level and the message of a diagnostic
// line that has no position.
fn program_diagnostic_level(line string) ?(string, string) {
	for prefix in ['builder error: ', 'checker error: ', 'parser error: ', 'cgen error: ', 'error: '] {
		if line.starts_with(prefix) {
			return 'error', line[prefix.len..]
		}
	}
	for level in ['warning', 'notice'] {
		if line.starts_with('${level}: ') {
			return level, line[level.len + 2..]
		}
	}
	return none
}

// quoted_words returns what `message` quotes with backticks or double quotes.
fn quoted_words(message string) []string {
	mut words := []string{}
	for quote in ['`', '"'] {
		parts := message.split(quote)
		for i := 1; i < parts.len; i += 2 {
			if parts[i] != '' {
				words << parts[i]
			}
		}
	}
	return words
}

// program_diagnostic_place returns the line, column and length that a diagnostic
// quoting `words` is shown at in a file of `lines`: the first line that starts
// with one of `keywords`, in their order, followed by one of the words, else the
// first line.
fn program_diagnostic_place(lines []string, words []string, keywords []string) (int, int, int) {
	for keyword in keywords {
		for i, line in lines {
			trimmed := line.trim_space()
			for word in words {
				if !trimmed.starts_with(keyword + word) {
					continue
				}
				rest := trimmed[keyword.len + word.len..]
				if rest == '' || rest[0] in [` `, `\t`, `(`, `{`] {
					return i + 1, line.len - line.trim_left(' \t').len + 1, trimmed.len
				}
			}
		}
	}
	return 1, 1, if lines.len > 0 { lines[0].trim_space().len } else { 0 }
}

fn diagnostic_source_path_is_valid(path string, source_dir string) bool {
	if !path.ends_with('.v') && !path.ends_with('.vsh') && !path.ends_with('.vv') {
		return false
	}
	if source_dir == '' {
		return true
	}
	resolved_path := if os.is_abs_path(path) { path } else { os.join_path(source_dir, path) }
	return os.is_file(resolved_path)
}

fn parse_v_check_diagnostic_header(line string, source_dir string) ?JsonError {
	mut best_marker_idx := -1
	mut best := JsonError{}
	for level in ['builder error', 'parser error', 'checker error', 'cgen error', 'error', 'warning',
		'notice', 'conflicting declaration'] {
		marker := ': ${level}: '
		mut search_end := line.len
		for search_end > 0 {
			marker_idx := line[..search_end].last_index(marker) or { break }
			location := line[..marker_idx]
			col_separator := location.last_index(':') or {
				search_end = marker_idx
				continue
			}
			line_location := location[..col_separator]
			line_separator := line_location.last_index(':') or {
				search_end = marker_idx
				continue
			}
			path := line_location[..line_separator]
			line_nr_text := line_location[line_separator + 1..]
			col_text := location[col_separator + 1..]
			if !diagnostic_source_path_is_valid(path, source_dir)
				|| !decimal_text_is_valid(line_nr_text) || !decimal_text_is_valid(col_text) {
				search_end = marker_idx
				continue
			}
			if marker_idx > best_marker_idx {
				best_marker_idx = marker_idx
				best = JsonError{
					path:    path
					message: line[marker_idx + marker.len..]
					line_nr: line_nr_text.int()
					col:     col_text.int()
					level:   if level.contains('error') { 'error' } else { level }
				}
			}
			break
		}
	}
	if best_marker_idx >= 0 {
		return best
	}
	return none
}

fn decimal_text_is_valid(text string) bool {
	if text == '' {
		return false
	}
	for c in text {
		if c < `0` || c > `9` {
			return false
		}
	}
	return true
}

fn v_diagnostic_underline_len(line string) int {
	separator := line.index('|') or { return 0 }
	marker := line[separator + 1..].trim_space()
	if marker == '' {
		return 0
	}
	for c in marker {
		if c != `~` && c != `^` {
			return 0
		}
	}
	return marker.len
}

// cache_v_check_result never retains timed-out output because it may be partial.
// Other failed invocations are cacheable only when they produced parsed
// diagnostics; otherwise a transient compiler crash must be retried.
fn (mut app App) cache_v_check_result(path string, program_root string, fingerprint string, errors []JsonError, exit_code int, parsed_diagnostic_count int) {
	if exit_code == compiler_exit_timeout || (exit_code != 0 && parsed_diagnostic_count == 0) {
		app.diag_cache.delete(path)
		return
	}
	entry := DiagCacheEntry{
		fingerprint: fingerprint
		errors:      errors
	}
	app.diag_cache[path] = entry
	save_diag_disk_entry(program_root, path, entry)
}

// Sentinel exit code returned when a compiler invocation is killed for
// exceeding compiler_timeout_ms. 124 matches the coreutils `timeout` convention.
const compiler_exit_timeout = 124

// resolve_compiler_timeout_ms returns the maximum time a compiler/formatter invocation
// may run before it is force-killed, so a hung or runaway `v` process can never
// freeze the server indefinitely (partial P0-04). Overridable via VLS_TIMEOUT_MS.
fn resolve_compiler_timeout_ms() i64 {
	env := os.getenv('VLS_TIMEOUT_MS')
	if env != '' {
		n := env.i64()
		if n > 0 {
			return n
		}
	}
	return 30_000
}

// run_v_argv executes the V compiler with the given argument vector in
// `work_folder` (set on the child process, never via a process-global chdir).
// stdout and stderr are merged into one combined buffer because the compiler
// writes diagnostics and `-line-info` output to STDERR; returning stdout alone
// would silently drop them. The child is killed if it exceeds
// compiler_timeout_ms. This is the single, shell-free entry point for all
// compiler invocations.
// CancelFlag lets the request loop cancel an in-flight compiler run. The
// worker polls it in its drain loop; the loop sets it on $/cancelRequest.
// It also carries capability findings back: the worker answers through a
// private snapshot, so a refusal or unsupported-probe it discovers must be
// handed to the session through this shared flag, or the session would keep
// dispatching workers that repeat the same doomed probe.
struct CancelFlag {
mut:
	mutex     sync.Mutex
	cancelled bool
	finished  bool
	// Capability findings recorded by the worker under the same mutex, merged
	// into the session by purge_finished_line_info before the flag is dropped.
	line_info_missing       bool
	v3_one_shot_unsupported bool
	completion              ?CompilerCompletion
	inlay_update            ?InlayHintUpdate
}

fn (mut flag CancelFlag) cancel() {
	flag.mutex.lock()
	defer {
		flag.mutex.unlock()
	}
	flag.cancelled = true
}

fn (mut flag CancelFlag) is_cancelled() bool {
	flag.mutex.lock()
	defer {
		flag.mutex.unlock()
	}
	return flag.cancelled
}

fn (mut flag CancelFlag) finish() {
	flag.mutex.lock()
	defer {
		flag.mutex.unlock()
	}
	flag.finished = true
}

fn (mut flag CancelFlag) is_finished() bool {
	flag.mutex.lock()
	defer {
		flag.mutex.unlock()
	}
	return flag.finished
}

// record_line_info_missing notes that the compiler definitively refused a
// one-shot editor query, so the session retires compiler-backed lookups.
fn (mut flag CancelFlag) record_line_info_missing() {
	flag.mutex.lock()
	defer {
		flag.mutex.unlock()
	}
	flag.line_info_missing = true
}

// record_v3_one_shot_unsupported notes that the V in use has no V3 answering
// `-line-info` in a process of its own, so the session stops probing it.
fn (mut flag CancelFlag) record_v3_one_shot_unsupported() {
	flag.mutex.lock()
	defer {
		flag.mutex.unlock()
	}
	flag.v3_one_shot_unsupported = true
}

// line_info_missing_reported reads the worker's recorded refusal.
fn (mut flag CancelFlag) line_info_missing_reported() bool {
	flag.mutex.lock()
	defer {
		flag.mutex.unlock()
	}
	return flag.line_info_missing
}

// v3_one_shot_unsupported_reported reads the worker's recorded probe result.
fn (mut flag CancelFlag) v3_one_shot_unsupported_reported() bool {
	flag.mutex.lock()
	defer {
		flag.mutex.unlock()
	}
	return flag.v3_one_shot_unsupported
}

// run_v_argv runs a compiler command without cancellation.
fn run_v_argv(args []string, work_folder string) os.Result {
	return run_v_argv_cancelled(args, work_folder, fn () bool {
		return false
	})
}

// run_v_argv_cancelled also ends a diagnostics fallback when its session closes
// or a newer buffer makes its answer obsolete.
fn run_v_argv_cancelled(args []string, work_folder string, cancelled fn () bool) os.Result {
	if cancelled() {
		return os.Result{
			exit_code: diagnostics_check_cancelled
		}
	}
	if work_folder != '' && !os.is_dir(work_folder) {
		msg := 'Working dir does not exist: ${work_folder}'
		log(msg)
		return os.Result{
			exit_code: 1
			output:    msg
		}
	}
	mut v_exe := resolve_v_compiler_exe()
	if v_exe == 'v' {
		// A bare name spawns only when the OS resolves it; resolve it here
		// so a missing compiler degrades instead of failing loudly.
		v_exe = os.find_abs_path_of_executable('v') or {
			msg := 'V compiler not found on PATH'
			log(msg)
			return os.Result{
				exit_code: 1
				output:    msg
			}
		}
	}
	if !os.exists(v_exe) {
		// Spawning a missing executable fails loudly in the OS call; refuse
		// with an ordinary error result instead. A missing compiler must
		// never crash the server.
		msg := 'V compiler not found: ${v_exe}'
		log(msg)
		return os.Result{
			exit_code: 1
			output:    msg
		}
	}
	timeout_ms := resolve_compiler_timeout_ms()
	mut p := os.new_process(v_exe)
	p.set_args(args)
	if '-line-info' in args {
		// Older macOS launchers honor this setting. Let the default checker
		// answer bare queries and allow normal launcher routing for VLS mode.
		mut child_env := os.environ()
		if '-vls-mode' in args {
			child_env.delete('V_MACOS_V3_NO_FALLBACK')
		} else {
			// The caller handles compatibility when the native query fails.
			child_env['V_MACOS_V3_NO_FALLBACK'] = '1'
		}
		p.set_environment(child_env)
	}
	if work_folder != '' {
		p.set_work_folder(work_folder)
	}
	p.set_redirect_stdio()
	p.run()
	// The V compiler writes diagnostics and `-line-info` output to STDERR,
	// so both streams are captured into one combined buffer (equivalent to the
	// shell `2>&1` the previous implementation relied on). Returning stdout alone
	// would silently drop every diagnostic.
	mut out := strings.new_builder(1024)
	start_ms := time.now().unix_milli()
	mut timed_out := false
	mut was_cancelled := false
	// Drain both pipes on every iteration and enforce the deadline. `pipe_read`
	// is non-blocking (it polls the fd and returns none immediately when no data
	// is pending), so a child that writes only to stderr, or one that hangs
	// silently, never wedges this loop: the stderr drain still runs so a large
	// payload cannot fill the pipe and deadlock the child, and the timeout check
	// below still fires to kill a stuck process.
	for p.is_alive() {
		if cancelled() {
			kill_compiler_process(mut p)
			was_cancelled = true
			break
		}
		mut got_data := false
		if chunk := p.pipe_read(.stdout) {
			out.write_string(chunk)
			got_data = true
		}
		if chunk := p.pipe_read(.stderr) {
			out.write_string(chunk)
			got_data = true
		}
		if time.now().unix_milli() - start_ms > timeout_ms {
			log('v invocation exceeded ${timeout_ms}ms; killing child')
			kill_compiler_process(mut p)
			timed_out = true
			break
		}
		if !got_data {
			// Avoid busy-spinning while the child is compiling.
			time.sleep(time.millisecond)
		}
	}
	out.write_string(p.stdout_slurp())
	out.write_string(p.stderr_slurp())
	p.wait()
	code := p.code
	p.close()
	if was_cancelled {
		return os.Result{
			exit_code: diagnostics_check_cancelled
		}
	}
	if timed_out {
		return os.Result{
			exit_code: compiler_exit_timeout
			output:    ''
		}
	}
	return os.Result{
		exit_code: code
		output:    out.str()
	}
}

// run_v_argv_cancellable bridges the async line-info workers' CancelFlag to
// run_v_argv_cancelled: $/cancelRequest sets the flag and the drain loop kills
// the child instead of waiting out the full compiler timeout.
fn run_v_argv_cancellable(args []string, work_folder string, cancel ?&CancelFlag) os.Result {
	// Unwrap the optional before closing over it: a closure over the
	// optional itself miscompiles (it calls a per-option wrapper that is
	// never generated), while one over the plain pointer calls the method
	// directly.
	if mut flag := cancel {
		mut f := flag
		return run_v_argv_cancelled(args, work_folder, fn [mut f] () bool {
			return f.is_cancelled()
		})
	}
	return run_v_argv(args, work_folder)
}

// line_info_cancel_fn bridges the request's CancelFlag to the polling callbacks
// the pooled compilers take: $/cancelRequest sets the flag and a pooled wait
// stops instead of holding a worker until the query times out. A request with
// no flag to set (the request loop's own one-shot runs) never cancels.
fn (app &App) line_info_cancel_fn() fn () bool {
	// Unwrap the optional before closing over it: a closure over the
	// optional itself miscompiles (it calls a per-option wrapper that is
	// never generated), while one over the plain pointer calls the method
	// directly.
	if mut flag := app.line_info_cancel {
		mut f := flag
		return fn [mut f] () bool {
			return f.is_cancelled()
		}
	}
	return fn () bool {
		return false
	}
}

fn cleanup_compilation_temp(temp_project_dir string, singlefile_tmppath string) {
	if temp_project_dir != '' {
		os.rmdir_all(temp_project_dir) or { log('Failed to clean up temp project dir: ${err}') }
	} else if singlefile_tmppath != '' {
		os.rm(singlefile_tmppath) or { log('Failed to remove temp file: ${err}') }
	}
}

// OverlayCacheEntry is one reusable compilation overlay: a temp project view
// whose symlinked tree is rebuilt only when the tracked file set changes or
// the entry grows stale. Open buffers are still rewritten per request, but
// only when their content hash changed. Rebuilds publish a fresh staging
// directory and retire the previous tree instead of deleting it in place, so
// an in-flight compiler run never reads a half-rebuilt tree.
struct OverlayCacheEntry {
mut:
	temp_root         string
	source_root       string
	source_work_dir   string
	built_ms          i64
	used_ms           i64 // last request that used the tree; eviction clocks from this
	tracked_rel_paths []string
	file_hashes       map[string]int
	retired           []RetiredOverlay
}

// RetiredOverlay is a superseded overlay tree kept alive for in-flight
// readers. It is deleted once older than any possible compiler run.
struct RetiredOverlay {
	root       string
	retired_ms i64
}

// OverlayCacheStore shares overlay entries between the request thread and the
// diagnostics worker. Entries self-validate (tracked set + TTL), so a nil
// store simply means today's per-request behavior.
@[heap]
struct OverlayCacheStore {
mut:
	mutex   sync.Mutex
	entries map[string]OverlayCacheEntry
	// Bumped by every watcher invalidation. A staging build snapshots it before
	// building and refuses to publish if it changed meanwhile: the disk it
	// mirrored is no longer current, so publishing would overwrite the
	// invalidation with stale contents.
	epoch u64
}

fn new_overlay_cache_store() &OverlayCacheStore {
	return &OverlayCacheStore{
		entries: map[string]OverlayCacheEntry{}
	}
}

// overlay_cache_ttl_ms bounds how long a symlinked overlay tree is trusted
// without a rebuild. It mirrors index_refresh_interval_ms: file-system changes
// can linger for the same window the symbol index already accepts.
const overlay_cache_ttl_ms = i64(10_000)

// overlay_cache_key identifies a cached overlay by both the project root it
// mirrors and the directory the compiler checks from. Nested programs under
// one v.mod can have different local-import closures, so keying only by the
// root would let one program reuse another's incomplete tree.
fn overlay_cache_key(source_root string, source_work_dir string) string {
	return '${source_root}\n${source_work_dir}'
}

// overlay_temp_root returns the stable process-wide directory for the overlay
// of `source_root`. Stable names (instead of per-request unique dirs) are what
// makes reuse across requests and across diagnostics jobs possible.
fn overlay_temp_root(source_root string) string {
	return os.join_path(os.temp_dir(), 'vls_ov_${os.getpid()}_${source_root.hash()}')
}

// overlay_staging_root returns a unique directory for building the next overlay
// generation of `source_root`. Rebuilds never touch the published tree: the
// staging tree becomes visible only when the cache entry is swapped to it.
fn overlay_staging_root(source_root string) string {
	// Consecutive clock readings collide on Windows, so a counter keeps two
	// rebuilds in the same tick from staging into the same directory.
	unsafe {
		mut static seq := u64(0)
		seq++
		return '${overlay_temp_root(source_root)}_staging_${time.now().unix_nano()}_${seq}'
	}
}

// overlay_retired_ttl_ms bounds how long a retired tree is kept for draining
// readers: longer than any compiler run the server will wait for.
fn overlay_retired_ttl_ms() i64 {
	return resolve_compiler_timeout_ms() + 30_000
}

// write_file_atomic replaces `dest_path` without an observable truncated
// state: readers see either the complete old content or the complete new
// content, never a half-written file.
fn write_file_atomic(dest_path string, content string) ! {
	tmp_path := '${dest_path}.tmp_${os.getpid()}_${time.now().unix_nano()}'
	os.write_file(tmp_path, content) or {
		return error('Failed to write overlay file ${tmp_path}: ${err}')
	}
	os.mv(tmp_path, dest_path) or {
		// Some Windows CRT renames do not replace: remove and retry once.
		os.rm(dest_path) or {}
		os.mv(tmp_path, dest_path) or {
			os.rm(tmp_path) or {}
			return error('Failed to replace overlay file ${dest_path}: ${err}')
		}
	}
}

// tracked_overlay_rel_paths lists every open buffer under `source_root`, as
// paths relative to it. The set must match the cached entry: opening or
// closing a file changes which paths are materialized versus symlinked.
fn (app &App) tracked_overlay_rel_paths(source_root string) []string {
	mut rel_paths := []string{}
	for uri, _ in app.open_files {
		file_path := normalize_overlay_path(uri_to_path(uri))
		rel := overlay_relative_path(file_path, source_root) or { continue }
		rel_path := if rel == '' { os.file_name(file_path) } else { rel }
		rel_paths << rel_path
	}
	rel_paths.sort()
	return rel_paths
}

// materialize_overlay_buffers writes every open buffer under `source_root`
// into the overlay, skipping files whose content hash matches `known_hashes`.
// It returns the fresh hash map for the cache entry.
fn materialize_overlay_buffers(temp_root string, source_root string, open_files map[string]string, known_hashes map[string]int) !map[string]int {
	mut hashes := map[string]int{}
	for uri, content in open_files {
		file_path := normalize_overlay_path(uri_to_path(uri))
		rel := overlay_relative_path(file_path, source_root) or { continue }
		rel_path := if rel == '' { os.file_name(file_path) } else { rel }
		hash := content.hash()
		hashes[rel_path] = hash
		if known_hash := known_hashes[rel_path] {
			if known_hash == hash {
				continue
			}
		}
		temp_file_path := os.join_path(temp_root, rel_path)
		os.mkdir_all(os.dir(temp_file_path)) or {
			return error('Failed to create overlay directory ${os.dir(temp_file_path)}: ${err}')
		}
		// Atomic replace: an in-flight compile reading this buffer must see
		// a complete version, never a truncated one.
		write_file_atomic(temp_file_path, content) or { return err }
	}
	return hashes
}

// overlay_work_paths derives the compiler working directory and the temp file
// relative path inside a (possibly reused) overlay root.
fn overlay_work_paths(source_root string, source_work_dir string, source_path string, temp_root string) !(string, string) {
	work_rel := overlay_relative_path(source_work_dir, source_root) or {
		return error('Source work directory is outside overlay root: ${source_work_dir}')
	}
	file_rel := overlay_relative_path(source_path, source_root) or {
		return error('Source file is outside overlay root: ${source_path}')
	}
	temp_work_dir := if work_rel == '' {
		temp_root
	} else {
		os.join_path(temp_root, work_rel)
	}
	if !os.exists(temp_work_dir) {
		os.mkdir_all(temp_work_dir) or {
			return error('Failed to create overlay work directory ${temp_work_dir}: ${err}')
		}
	}
	return temp_work_dir, file_rel
}

// overlay_is_shared reports whether `temp_root` belongs to the overlay cache,
// current or retired. Callers use it to skip deleting a tree that later
// requests still need. A nil store (tests, code-lens runs) always reports
// false, preserving the old per-request cleanup behavior exactly.
fn (mut app App) overlay_is_shared(temp_root string) bool {
	if temp_root == '' {
		return false
	}
	mut store := app.overlay_cache_store or { return false }
	store.mutex.lock()
	defer {
		store.mutex.unlock()
	}
	for _, entry in store.entries {
		if entry.temp_root == temp_root {
			return true
		}
		for retired in entry.retired {
			if retired.root == temp_root {
				return true
			}
		}
	}
	return false
}

// retire_overlay_entry_locked moves the entry's current tree to the retired
// list and collects age-eligible retired roots for deletion. The caller must
// hold the store mutex; deletion of the collected roots happens after unlock.
fn retire_overlay_entry_locked(mut entry OverlayCacheEntry, now_ms i64, mut gc_roots []string) {
	if entry.temp_root != '' {
		entry.retired << RetiredOverlay{
			root:       entry.temp_root
			retired_ms: now_ms
		}
		entry.temp_root = ''
	}
	mut keep := []RetiredOverlay{cap: entry.retired.len}
	for retired in entry.retired {
		if now_ms - retired.retired_ms > overlay_retired_ttl_ms() {
			gc_roots << retired.root
		} else {
			keep << retired
		}
	}
	entry.retired = keep
}

// drop_overlay_temp_root retires one cached overlay so the next request
// rebuilds from a clean tree instead of reusing a suspect one. The tree
// itself is deleted only once no in-flight reader can still use it, so this
// never pulls the tree out from under a running compiler.
fn (mut app App) drop_overlay_temp_root(temp_root string) {
	if temp_root == '' {
		return
	}
	mut store := app.overlay_cache_store or { return }
	now_ms := time.now().unix_milli()
	store.mutex.lock()
	mut found := ''
	for key, entry in store.entries {
		if entry.temp_root == temp_root {
			found = key
			break
		}
	}
	mut gc_roots := []string{}
	if found != '' {
		mut entry := store.entries[found]
		retire_overlay_entry_locked(mut entry, now_ms, mut gc_roots)
		if entry.temp_root == '' && entry.retired.len == 0 {
			store.entries.delete(found)
		} else {
			store.entries[found] = entry
		}
	}
	store.mutex.unlock()
	for root in gc_roots {
		os.rmdir_all(root) or {}
	}
}

// overlay_idle_evict_ms bounds how long an unused cache entry keeps its tree.
// Hits already stop being trusted after overlay_cache_ttl_ms; this window is
// longer than any compiler run the server waits for, so removing a tree here
// cannot pull it out from under a reader.
const overlay_idle_evict_ms = i64(60_000)

// evict_expired_overlays removes entries no request has used within the idle
// window. The published tree is retired rather than deleted at once: a compiler
// run may have started just before the idle window closed and still be reading
// it (VLS_TIMEOUT_MS can exceed the idle window), so it is deleted only once
// older than any possible compiler run, like a superseded rebuild.
fn (mut app App) evict_expired_overlays(now_ms i64) {
	mut store := app.overlay_cache_store or { return }
	mut gc_roots := []string{}
	store.mutex.lock()
	for key, entry in store.entries {
		if now_ms - entry.used_ms <= overlay_idle_evict_ms {
			continue
		}
		mut young := []RetiredOverlay{}
		if entry.temp_root != '' {
			young << RetiredOverlay{
				root:       entry.temp_root
				retired_ms: now_ms
			}
		}
		for retired in entry.retired {
			if now_ms - retired.retired_ms > overlay_retired_ttl_ms() {
				gc_roots << retired.root
			} else {
				// Still needed by an in-flight reader: keep the owner so a
				// later pass (or session teardown) can delete it.
				young << retired
			}
		}
		if young.len == 0 {
			store.entries.delete(key)
		} else {
			mut kept := entry
			kept.temp_root = ''
			kept.retired = young
			store.entries[key] = kept
		}
	}
	store.mutex.unlock()
	for root in gc_roots {
		os.rmdir_all(root) or {}
	}
}

// drop_overlays_under retires the cached overlays of a workspace folder the
// client closed. Keeping them as cache hits would leave temp trees for projects
// no longer open in the session. The trees themselves are retired, not deleted:
// an async compiler worker may still be reading one, so each is deleted only
// once older than any possible compiler run, like a superseded rebuild.
fn (mut app App) drop_overlays_under(path string) {
	mut store := app.overlay_cache_store or { return }
	removed_root := normalize_overlay_path(path)
	now_ms := time.now().unix_milli()
	mut gc_roots := []string{}
	store.mutex.lock()
	for key, entry in store.entries {
		if !path_is_within(entry.source_root, removed_root)
			&& !path_is_within(removed_root, entry.source_root) {
			continue
		}
		mut young := []RetiredOverlay{}
		if entry.temp_root != '' {
			young << RetiredOverlay{
				root:       entry.temp_root
				retired_ms: now_ms
			}
		}
		for retired in entry.retired {
			if now_ms - retired.retired_ms > overlay_retired_ttl_ms() {
				gc_roots << retired.root
			} else {
				young << retired
			}
		}
		if young.len == 0 {
			store.entries.delete(key)
		} else {
			// Keep the owner with no published tree so a later eviction pass
			// (or session teardown) deletes the draining trees by age.
			store.entries[key] = OverlayCacheEntry{
				source_root:     entry.source_root
				source_work_dir: entry.source_work_dir
				retired:         young
			}
		}
	}
	store.mutex.unlock()
	for root in gc_roots {
		os.rmdir_all(root) or {}
	}
}

// drop_all_overlays deletes every cached overlay tree, including retired ones
// draining in-flight readers. It runs on shutdown after workers are joined,
// so no reader can still reference these trees.
fn (mut app App) drop_all_overlays() {
	mut store := app.overlay_cache_store or { return }
	store.mutex.lock()
	mut roots := []string{}
	for _, entry in store.entries {
		if entry.temp_root != '' {
			roots << entry.temp_root
		}
		for retired in entry.retired {
			roots << retired.root
		}
	}
	store.entries.clear()
	store.mutex.unlock()
	for root in roots {
		os.rmdir_all(root) or {}
	}
}

// invalidate_overlay_for_disk_change marks the cached overlay entries that
// hold `changed_path` stale, so the next request rebuilds the symlinked tree
// instead of serving a stale listing or stale materialized bytes. The tracked
// set only covers open buffers: local imports are materialized as links or
// copies, so a closed file's content change can leave a hard link pointing at
// the old inode. Hits never refresh the build-anchored TTL, so without this a
// hot entry would keep serving old source indefinitely.
fn (mut app App) invalidate_overlay_for_disk_change(changed_path string) {
	mut store := app.overlay_cache_store or { return }
	changed := normalize_overlay_path(changed_path)
	store.mutex.lock()
	defer {
		store.mutex.unlock()
	}
	// Any staging build in flight mirrored the disk before this change; bumping
	// the epoch makes it discard its tree instead of publishing stale contents.
	store.epoch++
	for key, mut entry in store.entries {
		if entry.temp_root == '' {
			continue
		}
		if overlay_relative_path(changed, entry.source_root) != none
			|| overlay_relative_path(entry.source_root, changed) != none {
			entry.built_ms = 0
			store.entries[key] = entry
		}
	}
}

struct CompilationOverlay {
	source_root         string
	source_display_root string
	temp_root           string
	source_work_dir     string
	temp_work_dir       string
	temp_source_file    string
}

// normalize_overlay_path converts native Windows separators before paths enter
// the overlay's slash-based containment and relative-path helpers.
fn normalize_overlay_path_with_windows_rules(path string, windows bool) string {
	if windows {
		return path.replace('\\', '/')
	}
	return path
}

fn normalize_overlay_path(path string) string {
	$if windows {
		return normalize_overlay_path_with_windows_rules(path, true)
	}
	return normalize_overlay_path_with_windows_rules(path, false)
}

// compilation_overlay_root returns the broadest source root needed to preserve
// local module imports. A v.mod project is overlaid from its root; loose modules
// retain the historical same-directory scope. The lexical path is preserved so
// a nested directory symlink keeps its project-relative position.
fn compilation_overlay_root(source_path string) string {
	normalized_source_path := normalize_overlay_path(source_path)
	work_dir := normalize_overlay_path(os.dir(normalized_source_path))
	project_root := find_project_root(work_dir)
	normalized_project_root := normalize_overlay_path(project_root)
	if normalized_project_root != '' && normalized_project_root != '/'
		&& path_is_within(normalized_source_path, normalized_project_root) {
		return normalized_project_root
	}
	return work_dir
}

// compilation_work_dir returns the directory a file is checked from: its own,
// unless the v.mod of its project lists, in `subdirs`, the subdirectory that
// holds it. V compiles such a subdirectory as part of the program next to the
// v.mod, as V's own directory walk does, so checking the subdirectory alone
// misses the rest of the program and reports none of the file's diagnostics.
fn compilation_work_dir(source_path string) string {
	file_dir := normalize_overlay_path(os.dir(normalize_overlay_path(source_path)))
	root := find_project_root(file_dir)
	if root == '' {
		return file_dir
	}
	program_dir := normalize_overlay_path(root)
	if program_dir == file_dir {
		return file_dir
	}
	manifest := vmod.from_file(os.join_path(program_dir, 'v.mod')) or { return file_dir }
	for subdir in manifest.unknown['subdirs'] or { []string{} } {
		listed := normalize_overlay_path(os.join_path(program_dir, subdir))
		if file_dir == listed || path_is_within(file_dir, listed) {
			return program_dir
		}
	}
	return file_dir
}

// overlay_relative_path prefers the lexical hierarchy supplied by the client.
// Canonical paths are only a fallback for equivalent aliases such as macOS
// `/tmp` and `/private/tmp`; a nested symlink must retain its lexical segment.
fn overlay_relative_path(path string, root string) ?string {
	normalized_path := normalize_overlay_path(path)
	normalized_root := normalize_overlay_path(root)
	if rel := path_relative_to(normalized_path, normalized_root) {
		return rel
	}
	canonical_path := normalize_overlay_path(os.real_path(normalized_path))
	canonical_root := normalize_overlay_path(os.real_path(normalized_root))
	return path_relative_to(canonical_path, canonical_root)
}

fn should_use_compilation_overlay(real_path string, open_file_count int) bool {
	work_dir := os.dir(real_path)
	return find_project_root(work_dir) != '' || open_file_count > 1
		|| has_sibling_v_files(work_dir, real_path)
}

// prepare_compilation_overlay builds a temporary project view in which every
// open buffer is materialized and unchanged project paths are symlinked back to
// disk. The compiler runs in the overlaid counterpart of the source module.
// How many directories above a module's own are searched for the program that
// imports it, when no v.mod says where the project ends.
const program_root_max_depth = 4

// program_root returns the directory the program a file belongs to is checked
// from, as `v .` is run there to build it. A file of module main belongs to the
// program of its own directory, or of the v.mod root when the v.mod lists that
// directory in `subdirs`. A file of another module belongs to the program that
// imports the module, directly or through other local modules: the closest
// directory above it whose module main reaches it, not past the v.mod root. A
// module that no program here reaches is checked on its own, from its directory.
fn (app &App) program_root(source_path string) string {
	normalized_source := normalize_overlay_path(source_path)
	file_dir := normalize_overlay_path(os.dir(normalized_source))
	open_text := app.open_file_text_by_path()
	if get_module_name(source_text_in(normalized_source, open_text)) in ['', 'main'] {
		return compilation_work_dir(normalized_source)
	}
	vmod_root := normalize_overlay_path(find_project_root(file_dir))
	limit := if vmod_root != '' { 64 } else { program_root_max_depth }
	mut dir := file_dir
	for _ in 0 .. limit {
		parent := normalize_overlay_path(os.dir(dir))
		if parent == dir || (vmod_root != '' && !path_is_within(parent, vmod_root)) {
			break
		}
		dir = parent
		if app.program_reaches_in(dir, vmod_root, file_dir, open_text) {
			return dir
		}
	}
	return file_dir
}

// program_reaches reports whether the program in `dir`, if there is one there,
// imports the module in `module_dir`, directly or through other local modules.
fn (app &App) program_reaches(dir string, vmod_root string, module_dir string) bool {
	return app.program_reaches_in(dir, vmod_root, module_dir, app.open_file_text_by_path())
}

struct FileModuleInfo {
	name    string
	imports []string
}

// file_module_info caches the module declaration and imports of a file for one
// request: a program that imports several modules visits the same file from
// more than one hop, and parsing it again each time only repeats work.
fn file_module_info(path string, open_text map[string]string, mut cache map[string]FileModuleInfo) FileModuleInfo {
	if info := cache[path] {
		return info
	}
	content := source_text_in(path, open_text)
	info := FileModuleInfo{
		name:    get_module_name(content)
		imports: parse_imports(content)
	}
	cache[path] = info
	return info
}

fn (app &App) program_reaches_in(dir string, vmod_root string, module_dir string, open_text map[string]string) bool {
	mut open_paths := map[string]bool{}
	for path, _ in open_text {
		open_paths[path] = true
	}
	mut dir_cache := map[string][]string{}
	mut module_cache := map[string]FileModuleInfo{}
	mut pending := []string{}
	mut is_program := false
	for file in v_files_in_cached(dir, open_paths, mut dir_cache) {
		info := file_module_info(file, open_text, mut module_cache)
		if info.name in ['', 'main'] {
			is_program = true
			pending << info.imports
		}
	}
	if !is_program {
		return false
	}
	mut seen := map[string]bool{}
	for pending.len > 0 {
		module_path := pending.pop()
		if module_path == '' || module_path in seen {
			continue
		}
		seen[module_path] = true
		imported_dir := resolve_local_module_dir(module_path, dir, vmod_root) or { continue }
		if imported_dir == module_dir {
			return true
		}
		for file in v_files_in_cached(imported_dir, open_paths, mut dir_cache) {
			pending << file_module_info(file, open_text, mut module_cache).imports
		}
	}
	return false
}

// is_program_dir reports whether `dir` holds a program, files of module main,
// rather than a library module.
fn (app &App) is_program_dir(dir string) bool {
	return app.v_files_in(dir).any(get_module_name(app.source_text(it)) in ['', 'main'])
}

// imports_local_module reports whether the file at `path` imports a module that
// sits in a directory of its program, which a check of the file alone could not
// find.
fn (app &App) imports_local_module(path string, program_dir string) bool {
	vmod_root := normalize_overlay_path(find_project_root(program_dir))
	for module_path in parse_imports(app.source_text(path)) {
		if _ := resolve_local_module_dir(module_path, program_dir, vmod_root) {
			return true
		}
	}
	return false
}

// narrow_check_dir returns the module directory of the file at `real_path` when
// a check of that directory alone, as `v -check -shared .` there, answers for
// the program it belongs to — the cheapest sufficient answer for a change that
// cannot alter what the program resolves — or '' when the program's own
// directory stays the target. Three things are required, and none of them is
// assumed:
//
//   - The program's directory is not the module's own, so the narrowed target
//     covers strictly less than the program tree does.
//   - The parsed imports of the new content are those of the content the
//     program was last checked with, so the change can be no new, removed or
//     reordered import: what the program resolves is the resolve it already
//     resolved, and the compiler finds every module of it in the same place.
//   - The program's main module imports the module of the changed file, and
//     every module of the project its files import sits in that module's
//     directory. The check walks the directory it is run in and what that
//     imports, so a module the program imports from elsewhere would stop being
//     checked at all, and the program's other open files would lose the answer
//     the whole program gives them.
//
// The reachability is read off program_reaches and the per-import resolution
// off resolve_local_module_dir; no import closure is walked again here.
fn (app &App) narrow_check_dir(real_path string, program_dir string, text string) string {
	module_dir := normalize_overlay_path(os.dir(normalize_overlay_path(real_path)))
	if module_dir == program_dir {
		return ''
	}
	// The file's previous content is the one the program was last checked
	// from: what the file holds on disk, since a buffer that was never saved
	// has none, and a buffer that was saved has its own save as the previous
	// state.
	previous := os.read_file(real_path) or { return '' }
	if parse_imports(text) != parse_imports(previous) {
		return ''
	}
	vmod_root := normalize_overlay_path(find_project_root(program_dir))
	open_text := app.open_file_text_by_path()
	mut open_paths := map[string]bool{}
	for path, _ in open_text {
		open_paths[path] = true
	}
	mut dir_cache := map[string][]string{}
	mut module_cache := map[string]FileModuleInfo{}
	if !app.program_reaches_in(program_dir, vmod_root, module_dir, open_text) {
		return ''
	}
	for program_file in v_files_in_cached(program_dir, open_paths, mut dir_cache) {
		for module_path in file_module_info(program_file, open_text, mut module_cache).imports {
			if imported := resolve_local_module_dir(module_path, program_dir, vmod_root) {
				if imported != module_dir {
					return ''
				}
			}
		}
	}
	return module_dir
}

// resolve_local_module_dir returns the directory of the module imported as
// `module_path` by a program in `program_dir`, if it is one of the project's:
// `a.b` is `a/b` below the program or below the v.mod root, and `proj.a` is `a`
// below a v.mod root in a directory named `proj`.
fn resolve_local_module_dir(module_path string, program_dir string, vmod_root string) ?string {
	rel := module_path.replace('.', '/')
	for base in [program_dir, vmod_root] {
		if base == '' {
			continue
		}
		candidate := normalize_overlay_path(os.join_path(base, rel))
		if os.is_dir(candidate) {
			return candidate
		}
	}
	if vmod_root != '' && module_path.contains('.')
		&& module_path.all_before('.') == os.file_name(vmod_root) {
		candidate := normalize_overlay_path(os.join_path(vmod_root, module_path.all_after('.').replace('.',
			'/')))
		if os.is_dir(candidate) {
			return candidate
		}
	}
	return none
}

// v_files_in returns the V files of `dir` that make up its module, tests left
// out: those on disk, and those open in the editor and not saved yet.
fn (app &App) v_files_in(dir string) []string {
	mut open_paths := map[string]bool{}
	for uri, _ in app.open_files {
		open_paths[normalize_overlay_path(uri_to_path(uri))] = true
	}
	mut cache := map[string][]string{}
	return v_files_in_cached(dir, open_paths, mut cache)
}

// v_files_in_cached reuses one directory listing and one open-path set across
// the whole import walk of a request. Each hop of program_reaches used to pay
// for an os.ls plus a scan of every open document again.
fn v_files_in_cached(dir string, open_paths map[string]bool, mut cache map[string][]string) []string {
	if files := cache[dir] {
		return files
	}
	mut files := []string{}
	mut seen := map[string]bool{}
	for entry in os.ls(dir) or { []string{} } {
		if entry.ends_with('.v') && !entry.ends_with('_test.v') {
			p := normalize_overlay_path(os.join_path(dir, entry))
			if p !in seen {
				seen[p] = true
				files << p
			}
		}
	}
	for path, _ in open_paths {
		if path.ends_with('.v') && !path.ends_with('_test.v') && os.dir(path) == dir
			&& path !in seen {
			seen[path] = true
			files << path
		}
	}
	cache[dir] = files
	return files
}

// source_text returns the text of the file at `path`: the editor's buffer when
// the file is open, what is on disk otherwise.
fn (app &App) source_text(path string) string {
	return source_text_in(path, app.open_file_text_by_path())
}

// open_file_text_by_path builds the normalized-path → buffer map once for a
// request chain that reads many files (program_root walks imports recursively).
fn (app &App) open_file_text_by_path() map[string]string {
	mut paths := map[string]string{}
	for uri, content in app.open_files {
		paths[normalize_overlay_path(uri_to_path(uri))] = content
	}
	return paths
}

// source_text_in is the O(1) form for callers that already hold the map.
fn source_text_in(path string, open_text map[string]string) string {
	key := normalize_overlay_path(path)
	if content := open_text[key] {
		return content
	}
	return os.read_file(path) or { '' }
}

// program_overlay_root returns the directory mirrored to check the program in
// `program_dir`: the project's, or the program's when it sits above the file.
fn program_overlay_root(source_path string, program_dir string) string {
	root := compilation_overlay_root(source_path)
	return if path_is_within(program_dir, root) { root } else { program_dir }
}

// prepare_compilation_overlay mirrors the project of `real_path` into a
// temporary work directory using the program root inferred from the file.
fn (mut app App) prepare_compilation_overlay(real_path string) !CompilationOverlay {
	return app.prepare_compilation_overlay_in(real_path, compilation_work_dir(normalize_overlay_path(real_path)))
}

// prepare_compilation_overlay_in mirrors the project with the editor's buffers so
// that the program in `work_dir`, which holds the file at `real_path`, can be
// checked as the editor shows it.
fn (mut app App) prepare_compilation_overlay_in(real_path string, work_dir string) !CompilationOverlay {
	return app.prepare_compilation_overlay_with(real_path, work_dir, map[string]string{})
}

// prepare_line_info_overlay is prepare_compilation_overlay_in for the V1 checker
// of `-line-info`, which reads the imports of a symlinked file from where the
// link points, outside the overlay. When the file lies in a module that the
// program in `work_dir` imports, the program's own files import it: they are
// written into the overlay like buffers, so the modules they import are read
// from it too.
fn (mut app App) prepare_line_info_overlay(real_path string, work_dir string) !CompilationOverlay {
	source_work_dir := normalize_overlay_path(work_dir)
	mut importers := map[string]string{}
	if normalize_overlay_path(os.dir(normalize_overlay_path(real_path))) != source_work_dir {
		mut open_paths := map[string]bool{}
		for uri, _ in app.open_files {
			open_paths[normalize_overlay_path(uri_to_path(uri))] = true
		}
		for entry in os.ls(source_work_dir) or { [] } {
			path := normalize_overlay_path(os.join_path(source_work_dir, entry))
			if !entry.ends_with('.v') || entry.ends_with('_test.v') || path in open_paths
				|| !os.is_file(path) {
				continue
			}
			importers[path] = os.read_file(path) or { continue }
		}
	}
	return app.prepare_compilation_overlay_with(real_path, work_dir, importers)
}

// overlay_file_content_matches reports whether the file at `existing_path`
// already holds `content`, comparing content hashes before any write: an
// overlay that persists across checks rewrites only what changed. A file that
// changed always differs, so it is never skipped.
fn overlay_file_content_matches(existing_path string, content string) bool {
	existing := os.read_file(existing_path) or { return false }
	if existing.len != content.len {
		return false
	}
	return existing.hash() == content.hash()
}

// drop_failed_overlay removes a freshly built overlay after a failure. A stable
// overlay is kept: it still holds the last good sync, and the next check syncs
// it again.
fn drop_failed_overlay(temp_root string, stable bool) {
	if stable {
		return
	}
	os.rmdir_all(temp_root) or {}
}

// remove_stale_stable_overlay_files drops what a stable overlay holds that the
// current sync no longer tracks: a buffer that is closed again reads from disk,
// so its copy goes and the symlink step links it back, and a link whose source
// is gone goes too. Copies that still match disk stay, wherever they came from.
fn remove_stale_stable_overlay_files(temp_root string, source_root string, tracked map[string]string) {
	mut keep := map[string]bool{}
	for uri, _ in tracked {
		if rel := overlay_relative_path(normalize_overlay_path(uri_to_path(uri)), source_root) {
			keep[normalize_overlay_path(rel)] = true
		}
	}
	mut pending := ['']

	for pending.len > 0 {
		rel_dir := pending.pop()
		dir := if rel_dir == '' { temp_root } else { os.join_path(temp_root, rel_dir) }
		for entry in os.ls(dir) or { continue } {
			entry_rel := if rel_dir == '' { entry } else { rel_dir + '/' + entry }
			normalized_rel := normalize_overlay_path(entry_rel)
			copy_path := os.join_path(temp_root, entry_rel)
			if os.is_link(copy_path) {
				if normalized_rel in keep {
					continue
				}
				if !os.exists(os.join_path(source_root, entry_rel)) {
					os.rm(copy_path) or {}
				}
				continue
			}
			if os.is_dir(copy_path) {
				pending << entry_rel
				continue
			}
			if normalized_rel in keep {
				continue
			}
			source_path := os.join_path(source_root, entry_rel)
			if !os.is_file(source_path) {
				os.rm(copy_path) or {}
				continue
			}
			if !overlay_file_content_matches(copy_path, os.read_file(source_path) or { '' }) {
				os.rm(copy_path) or {}
			}
		}
	}
}

// prepare_compilation_overlay_with builds the overlay with `importers`, files
// from disk by path, written into it next to the buffers.
fn (mut app App) prepare_compilation_overlay_with(real_path string, work_dir string, importers map[string]string) !CompilationOverlay {
	source_path := normalize_overlay_path(real_path)
	source_work_dir := normalize_overlay_path(work_dir)
	source_root := program_overlay_root(source_path, source_work_dir)
	source_display_root := source_root
	// A stable overlay persists across checks: it is synced, not rebuilt, so
	// only files whose buffer content differs get rewritten. Otherwise the
	// shared cache reuses the symlinked project tree of `source_root` across
	// requests and diagnostics jobs; a nil store (tests, code-lens runs) falls
	// through to the historical per-request overlay below, which the caller
	// cleans.
	if app.overlay_dir == '' {
		if mut store := app.overlay_cache_store {
			return app.prepare_cached_overlay(mut store, source_path, source_root,
				source_display_root, source_work_dir, importers)
		}
	}
	stable := app.overlay_dir != ''
	had_stable_overlay := stable && os.is_dir(app.overlay_dir)
	temp_root_unresolved := app.write_tracked_files_to_temp(source_root)!
	temp_root := normalize_overlay_path(os.real_path(temp_root_unresolved))
	mut tracked := map[string]string{}
	for uri, content in app.open_files {
		open_path := normalize_overlay_path(uri_to_path(uri))
		if overlay_relative_path(open_path, source_root) == none {
			continue
		}
		tracked[uri] = content
	}
	for path, content in importers {
		rel := overlay_relative_path(path, source_root) or { continue }
		target := os.join_path(temp_root, rel)
		if !overlay_file_content_matches(target, content) {
			os.write_file(target, content) or {
				drop_failed_overlay(temp_root, stable)
				return error('Failed to write ${rel} into the compilation overlay: ${err}')
			}
		}
		tracked[path_to_uri(path)] = content
	}
	if had_stable_overlay {
		remove_stale_stable_overlay_files(temp_root, source_root, tracked)
	}
	symlink_untracked_files(source_root, source_work_dir, temp_root, tracked) or {
		drop_failed_overlay(temp_root, stable)
		return error('Failed to populate compilation overlay: ${err}')
	}

	work_rel := overlay_relative_path(source_work_dir, source_root) or {
		drop_failed_overlay(temp_root, stable)
		return error('Source work directory is outside overlay root: ${source_work_dir}')
	}
	file_rel := overlay_relative_path(source_path, source_root) or {
		drop_failed_overlay(temp_root, stable)
		return error('Source file is outside overlay root: ${source_path}')
	}
	temp_work_dir := if work_rel == '' {
		temp_root
	} else {
		os.join_path(temp_root, work_rel)
	}
	if !os.exists(temp_work_dir) {
		os.mkdir_all(temp_work_dir) or {
			drop_failed_overlay(temp_root, stable)
			return error('Failed to create overlay work directory ${temp_work_dir}: ${err}')
		}
	}
	return CompilationOverlay{
		source_root:         source_root
		source_display_root: source_display_root
		temp_root:           temp_root
		source_work_dir:     source_work_dir
		temp_work_dir:       temp_work_dir
		temp_source_file:    os.join_path(temp_root, file_rel)
	}
}

// prepare_cached_overlay reuses the symlinked project tree of `source_root`
// across requests and diagnostics jobs. Only open buffers whose content hash
// changed are rewritten (atomically); the expensive full-tree symlink walk
// runs only when the tracked file set changes or the entry grows stale, and
// it builds a fresh staging directory that becomes visible only at publish.
// A rebuild therefore never deletes or half-rewrites a tree an in-flight
// compiler run is reading; the previous tree is retired for draining readers
// and deleted once older than any possible compiler run. A cache hit never
// mutates the published tree: concurrent async requests carry different
// open-file snapshots, and per-file atomic replacement cannot keep a whole
// snapshot (files plus committed hashes) consistent. A hit whose buffers
// differ from the entry therefore rebuilds a private staging tree instead of
// overwriting the tree another compiler is reading; only an exact content
// match reuses the published root. A hit preserves the entry's build time, so
// the TTL stays anchored to the build: refreshing it on every hit would let
// requests less than one TTL apart keep a stale symlinked listing (a new or
// deleted `.v` sibling on disk) alive indefinitely. `importers` are the disk files the
// line-info overlay writes next to the buffers (see prepare_line_info_overlay);
// they travel through the cache like buffers so the cached tree keeps them.
fn (mut app App) prepare_cached_overlay(mut store &OverlayCacheStore, source_path string, source_root string, source_display_root string, source_work_dir string, importers map[string]string) !CompilationOverlay {
	app.evict_expired_overlays(time.now().unix_milli())
	cache_key := overlay_cache_key(source_root, source_work_dir)
	for _ in 0 .. 3 {
		// Snapshot under one short lock: the entry, the tracked set, and the
		// open buffers the build must materialize.
		store.mutex.lock()
		build_epoch := store.epoch
		mut tracked := app.tracked_overlay_rel_paths(source_root)
		for path, _ in importers {
			if rel := overlay_relative_path(path, source_root) {
				rel_path := if rel == '' { os.file_name(path) } else { rel }
				if rel_path !in tracked {
					tracked << rel_path
				}
			}
		}
		tracked.sort()
		mut open_snapshot := app.open_files.clone()
		for path, content in importers {
			open_snapshot[path_to_uri(path)] = content
		}
		now_ms := time.now().unix_milli()
		mut hit_root := ''
		mut hit_hashes := map[string]int{}
		if entry := store.entries[cache_key] {
			if entry.temp_root != '' && now_ms - entry.built_ms < overlay_cache_ttl_ms
				&& entry.tracked_rel_paths == tracked && os.is_dir(entry.temp_root) {
				hit_root = entry.temp_root
				hit_hashes = entry.file_hashes.clone()
			}
		}

		if hit_root != '' {
			// A hit reuses the published tree only when the requesting
			// snapshot holds exactly what the entry holds: concurrent async
			// requests carry different open-file snapshots against the same
			// root, and overwriting the shared tree in place would let one
			// worker's files mix with another's committed hashes. A content
			// mismatch falls through to the staging rebuild below, which
			// publishes a private tree and retires the previous one for
			// draining readers instead of mutating it under them.
			mut matches := true
			mut seen := 0
			for uri, content in open_snapshot {
				file_path := normalize_overlay_path(uri_to_path(uri))
				rel := overlay_relative_path(file_path, source_root) or { continue }
				rel_path := if rel == '' { os.file_name(file_path) } else { rel }
				seen++
				if known := hit_hashes[rel_path] {
					if known != content.hash() {
						matches = false
						break
					}
				} else {
					matches = false
					break
				}
			}
			if matches && seen != hit_hashes.len {
				matches = false
			}
			if !matches {
				store.mutex.unlock()
				// A different snapshot: rebuild below instead of overwriting.
			} else {
				temp_work_dir, file_rel := overlay_work_paths(source_root, source_work_dir,
					source_path, hit_root) or {
					store.mutex.unlock()
					return err
				}
				// The hit reuses the published tree as-is: its build time is
				// preserved so the TTL stays anchored to the build. Refreshing
				// it here would let requests less than one TTL apart keep a
				// stale symlinked listing (a new or deleted `.v` sibling) alive
				// indefinitely. The entry expires on its original deadline and
				// the next rebuild re-symlinks the current tree.
				mut current_root := ''
				if mut entry := store.entries[cache_key] {
					current_root = entry.temp_root
					// Refresh only the idle clock: the build time stays anchored
					// so the hit cannot keep a stale symlink listing alive.
					entry.used_ms = now_ms
					store.entries[cache_key] = entry
				}
				store.mutex.unlock()
				if current_root == '' || current_root == hit_root {
					return CompilationOverlay{
						source_root:         source_root
						source_display_root: source_display_root
						temp_root:           hit_root
						source_work_dir:     source_work_dir
						temp_work_dir:       temp_work_dir
						temp_source_file:    os.join_path(hit_root, file_rel)
					}
				}
				// Swapped concurrently: retry against the new tree.
				continue
			}
		} else {
			store.mutex.unlock()
		}

		mut staging := overlay_staging_root(source_root)
		os.mkdir_all(staging) or {
			return error('Failed to create compilation overlay directory ${staging}: ${err}')
		}
		// The compiler reports canonical absolute paths for imported modules.
		// Keep the cached root in that same form so reported locations map back
		// to the original source instead of leaking a temp-tree path.
		staging = normalize_overlay_path(os.real_path(staging))
		hashes := materialize_overlay_buffers(staging, source_root, open_snapshot, map[string]int{}) or {
			os.rmdir_all(staging) or {}
			return err
		}
		symlink_untracked_files(source_root, source_work_dir, staging, open_snapshot) or {
			os.rmdir_all(staging) or {}
			return error('Failed to populate compilation overlay: ${err}')
		}
		temp_work_dir, file_rel := overlay_work_paths(source_root, source_work_dir, source_path,
			staging) or {
			os.rmdir_all(staging) or {}
			return err
		}
		// Publish: the staging tree becomes visible here, fully built. The
		// previous tree is retired for draining readers. A concurrent
		// rebuild publishes its own staging; both trees stay valid and the
		// last publish wins for new readers.
		store.mutex.lock()
		if store.epoch != build_epoch {
			// A watcher invalidated the disk this staging mirrored while it was
			// building. Publishing would overwrite that invalidation with stale
			// contents; discard the tree and rebuild against the current disk.
			store.mutex.unlock()
			os.rmdir_all(staging) or {}
			continue
		}
		mut gc_roots := []string{}
		publish_ms := time.now().unix_milli()
		if mut entry := store.entries[cache_key] {
			if entry.temp_root != '' && entry.temp_root != staging {
				entry.retired << RetiredOverlay{
					root:       entry.temp_root
					retired_ms: publish_ms
				}
			}
			mut keep := []RetiredOverlay{cap: entry.retired.len}
			for retired in entry.retired {
				if publish_ms - retired.retired_ms > overlay_retired_ttl_ms() {
					gc_roots << retired.root
				} else {
					keep << retired
				}
			}
			entry.retired = keep
			entry.temp_root = staging
			entry.source_root = source_root
			entry.source_work_dir = source_work_dir
			entry.built_ms = publish_ms
			entry.used_ms = publish_ms
			entry.tracked_rel_paths = tracked
			entry.file_hashes = hashes
			store.entries[cache_key] = entry
		} else {
			store.entries[cache_key] = OverlayCacheEntry{
				temp_root:         staging
				source_root:       source_root
				source_work_dir:   source_work_dir
				built_ms:          publish_ms
				used_ms:           publish_ms
				tracked_rel_paths: tracked
				file_hashes:       hashes
			}
		}
		store.mutex.unlock()
		for root in gc_roots {
			os.rmdir_all(root) or {}
		}
		return CompilationOverlay{
			source_root:         source_root
			source_display_root: source_display_root
			temp_root:           staging
			source_work_dir:     source_work_dir
			temp_work_dir:       temp_work_dir
			temp_source_file:    os.join_path(staging, file_rel)
		}
	}
	return error('Failed to prepare compilation overlay: entry swapped repeatedly')
}

// source_path_from_overlay maps compiler paths in the temporary project back to
// their original source paths.
fn source_path_from_overlay_with_windows_rules(reported_path string, overlay CompilationOverlay, windows bool, base_dir string) string {
	mut candidate := normalize_overlay_path_with_windows_rules(reported_path, windows)
	resolve_base := if base_dir != '' { base_dir } else { overlay.temp_work_dir }
	if candidate.starts_with('./') || candidate.starts_with('.\\') {
		candidate = os.join_path(resolve_base, candidate[2..])
	} else if !os.is_abs_path(candidate) {
		candidate = os.join_path(resolve_base, candidate)
	}
	candidate = normalize_overlay_path_with_windows_rules(candidate, windows)
	temp_root := normalize_overlay_path_with_windows_rules(overlay.temp_root, windows)
	if path_is_within_with_case(candidate, temp_root, windows) {
		rel := path_relative_to_with_case(candidate, temp_root, windows) or { return candidate }
		return normalize_overlay_path_with_windows_rules(os.join_path(overlay.source_display_root, rel), windows)
	}
	return candidate
}

fn source_path_from_overlay(reported_path string, overlay CompilationOverlay, base_dir string) string {
	$if windows {
		return source_path_from_overlay_with_windows_rules(reported_path, overlay, true, base_dir)
	}
	return source_path_from_overlay_with_windows_rules(reported_path, overlay, false, base_dir)
}

fn (mut app App) run_v_check(path string, text string) []JsonError {
	// Stage timings are pure observation: each stage records wall-clock
	// milliseconds, and one summary line is logged at the end of the check.
	stages_total_start_ms := time.now().unix_milli()
	fp_stage_start_ms := time.now().unix_milli()
	real_path := uri_to_path(path)
	working_dir := os.dir(real_path)
	mut temp_project_dir := ''
	mut file_to_check := ''
	mut compile_target := ''
	mut use_multifile := false
	mut singlefile_tmppath := ''
	mut overlay := CompilationOverlay{}

	// The fingerprint covers the program's contents and the compiler: an
	// identical state reuses the answer without invoking the compiler,
	// within the session and across restarts (see diag_cache.v).
	program_dir := app.program_root(real_path)
	overlay_root := program_overlay_root(real_path, program_dir)
	// The target the check runs against: the program's directory, or the
	// module directory of the changed file when that alone answers for the
	// program (see narrow_check_dir).
	mut narrow_dir := app.narrow_check_dir(real_path, program_dir, text)
	check_target := if narrow_dir != '' { 'narrow' } else { 'full' }
	// The defines a check runs with are resolved here, before the fingerprint
	// they salt and the arguments they are appended to (see vls_config.v).
	defines := app.check_defines(real_path)
	ownership := app.check_ownership(real_path)
	if ownership && !app.compiler_supports_ownership() {
		// V 0.5.1 rejects `-ownership` with `Unknown argument`, so running
		// the check would surface that as a confusing failure. Name the
		// upgrade instead; the probe is memoized, so this costs no compiler
		// spawn per keystroke.
		return [
			JsonError{
				path:    real_path
				message: ownership_unsupported_message('')
				line_nr: 1
				col:     1
				len:     1
				level:   'error'
			},
		]
	}
	mut fingerprint := compiler_fingerprint() + '\n' + app.program_content_fingerprint(overlay_root)
	if defines.len > 0 {
		// Other defines answer other errors for the same sources, so they are
		// part of the fingerprint. An empty set adds nothing, which leaves
		// every result cached before defines existed exactly as it was.
		fingerprint += '\ndefines:${defines.join(' ')}'
	}
	if ownership {
		// Ownership checking produces a different set of diagnostics for the
		// same sources, so its result must never reuse a normal check's entry.
		fingerprint += '\nownership:1'
	}
	fp_ms := time.now().unix_milli() - fp_stage_start_ms
	mut cache_hit := ''
	if cached := app.diag_cache[path] {
		if cached.fingerprint == fingerprint {
			cache_hit = 'mem'
		}
	}
	if cache_hit == '' {
		app.ensure_diag_disk_cache(program_dir, fingerprint)
		if cached := app.diag_cache[path] {
			if cached.fingerprint == fingerprint {
				cache_hit = 'disk'
			}
		}
	}
	if os.getenv('VLS_PERF_LOG') != '' {
		app.send_log_message('diagnostics cache root=${overlay_root} fp=${fingerprint.hash().hex()} hit=${cache_hit} target=${check_target}',
			4)
	}
	if cache_hit != '' {
		log('Returning ${cache_hit}-cached diagnostics for ${path}')
		return app.diag_cache[path].errors
	}
	// Prep covers overlay/program-copy/single-file preparation and argument
	// setup, up to just before the compiler is spawned.
	prep_stage_start_ms := time.now().unix_milli()
	log('running v.exe check for ${real_path}')
	log('Open files count: ${app.open_files.len}')
	mut pool := app.diagnostics_servers
	if pool != unsafe { nil } && !pool.begin_operation() {
		return []
	}
	defer {
		if pool != unsafe { nil } {
			pool.end_operation()
		}
	}

	// A diagnostics server answers for the input it started with, so the files
	// it checks keep their paths from one check to the next.
	server_exe := if app.diagnostics_servers != unsafe { nil } {
		resolve_diagnostics_server_exe() or { '' }
	} else {
		''
	}
	// The file is checked as part of its program: from the program's directory
	// (computed above for the cache fingerprint), with the local modules it
	// imports, as `v .` there builds it.
	// The copy of the program that the questions about it use too, whose lock
	// this check holds until it is answered: the same check answers both.
	mut shared_copy := &ProgramCopy(unsafe { nil })
	if should_use_compilation_overlay(real_path, app.open_files.len)
		|| program_dir != normalize_overlay_path(working_dir)
		|| app.imports_local_module(real_path, program_dir) {
		if server_exe != '' && app.diagnostics_servers.shared {
			mut servers := app.diagnostics_servers
			mut program := servers.program_copy(program_dir)
			program.mutex.lock()
			if written := app.write_program_copy(mut servers, mut program, real_path, program_dir,
				text)
			{
				shared_copy = program
				overlay = program.project.overlay
				temp_project_dir = overlay.temp_root
				file_to_check = written
				compile_target = overlay.temp_work_dir
				use_multifile = true
				log('checking the copy of ${program_dir} the questions use: ${compile_target}')
			} else {
				program.mutex.unlock()
			}
		}
		if shared_copy == unsafe { nil } {
			if server_exe != '' {
				app.overlay_dir = app.diagnostics_servers.stable_dir('project', program_overlay_root(normalize_overlay_path(real_path),
					program_dir))
			}
			overlay = app.prepare_compilation_overlay_in(real_path, program_dir) or {
				log('Failed to prepare compilation overlay: ${err}')
				CompilationOverlay{}
			}
			app.overlay_dir = ''
			if overlay.temp_root != '' {
				temp_project_dir = overlay.temp_root
				file_to_check = overlay.temp_source_file
				compile_target = overlay.temp_work_dir
				use_multifile = true
				log('temp_project_dir=${temp_project_dir}, file_to_check=${file_to_check}, compile_target=${compile_target}')
			}
		}
	}

	if !use_multifile {
		log('USING SINGLEFILE')
		singlefile_tmppath = if server_exe != '' {
			stable_dir := app.diagnostics_servers.stable_dir('file', real_path)
			os.mkdir_all(stable_dir) or {}
			ext := os.file_ext(real_path)
			os.join_path(stable_dir, 'vls_check${if ext == '' { '.v' } else { ext }}')
		} else {
			make_singlefile_temp_path(app.temp_dir, real_path, 'check')
		}
		os.write_file(singlefile_tmppath, text) or {
			log('Failed to write temp file ${singlefile_tmppath}: ${err}')
			return []
		}
		file_to_check = singlefile_tmppath
		compile_target = singlefile_tmppath
	}

	// A narrowed check walks only the module directory of the changed file, in
	// its counterpart inside the same overlay: the buffers that overlay holds
	// are the ones it reads, and the rest of the program is not walked at all.
	mut narrow_work_dir := ''
	if narrow_dir != '' && use_multifile {
		if narrow_rel := overlay_relative_path(narrow_dir, overlay.source_root) {
			narrow_work_dir = os.join_path(overlay.temp_root, narrow_rel)
		}
	}
	if narrow_work_dir != '' {
		compile_target = narrow_work_dir
	} else {
		// No overlay to narrow it in: the whole program stays the target.
		narrow_dir = ''
	}
	mut cmd_args := []string{}
	module_name := get_module_name(text)
	// A module checked with the program that imports it is not a library there,
	// and the directory a narrowed check walks holds a library module on its
	// own, which has no `fn main()` of its own to satisfy.
	is_library_module := if use_multifile {
		!app.is_program_dir(if narrow_dir != '' { narrow_dir } else { overlay.source_work_dir })
	} else {
		module_name != '' && module_name != 'main'
	}
	mut check_args := if use_multifile {
		build_v_check_args_multifile(is_library_module)
	} else {
		build_v_check_args_single(file_to_check, is_library_module)
	}
	check_args = check_args_with_defines(check_args, defines)
	cmd_args = check_args_with_ownership(check_args, ownership)
	if use_multifile {
		log('MULTIFILE CMD - compile_target=${compile_target} narrow=${narrow_dir != ''}): v ${cmd_args.join(' ')}')
	} else {
		log('SINGLEFILE CMD: v ${cmd_args.join(' ')}')
	}

	exec_dir := if use_multifile { compile_target } else { working_dir }
	diagnostic_source_dir := if use_multifile { exec_dir } else { os.dir(file_to_check) }
	program_uris := if use_multifile {
		app.program_open_files_answered(real_path, program_dir, narrow_dir)
	} else {
		map[string]string{}
	}
	// A server can send the errors its check found before the slow end of the
	// check: they are shown at once (see DiagnosticsServer.ask).
	publish := app.diagnostics_partial
	partial := if publish != unsafe { nil } {
		fn [publish, diagnostic_source_dir, file_to_check, use_multifile, overlay, real_path, program_uris, compile_target, path] (answer os.Result) {
			found := split_check_errors(answer.output, diagnostic_source_dir, file_to_check,
				use_multifile, overlay, real_path, program_uris, compile_target)
			publish(path, found)
		}
	} else {
		unsafe { nil }
	}
	cancelled := if app.diagnostics_cancelled != unsafe { nil } {
		app.diagnostics_cancelled
	} else {
		fn () bool {
			return false
		}
	}
	prep_ms := time.now().unix_milli() - prep_stage_start_ms
	run_stage_start_ms := time.now().unix_milli()
	x := if server_exe != '' {
		mut servers := app.diagnostics_servers
		servers.check(server_exe, cmd_args, exec_dir, cancelled, partial) or {
			run_v_argv_cancelled(cmd_args, exec_dir, cancelled)
		}
	} else {
		run_v_argv_cancelled(cmd_args, exec_dir, cancelled)
	}
	run_ms := time.now().unix_milli() - run_stage_start_ms
	if shared_copy != unsafe { nil } {
		shared_copy.mutex.unlock()
	}

	log('Check - RUN RES ${x}')
	if x.exit_code == diagnostics_check_cancelled {
		// A newer check replaced this one; its answer goes nowhere.
		return []
	}
	// Parse covers splitting the compiler output into per-file diagnostics.
	parse_stage_start_ms := time.now().unix_milli()
	found := split_check_errors(x.output, diagnostic_source_dir, file_to_check, use_multifile,
		overlay, real_path, program_uris, compile_target)
	parse_ms := time.now().unix_milli() - parse_stage_start_ms
	if os.getenv('VLS_PERF_LOG') != '' {
		total_ms := time.now().unix_milli() - stages_total_start_ms
		app.send_log_message('diagnostics stages fp=${fp_ms} prep=${prep_ms} run=${run_ms} parse=${parse_ms} total=${total_ms} target=${check_target}',
			4)
	}
	// A shared cache entry outlives the check that populated it: the next
	// request or check revalidates it (tracked set + TTL) instead of
	// rebuilding the symlinked tree.
	if server_exe == '' && !app.overlay_is_shared(temp_project_dir) {
		cleanup_compilation_temp(temp_project_dir, singlefile_tmppath)
	}

	if use_multifile {
		// The check covered the whole program, so it answers for every open file
		// of that program too, including the ones it found nothing in. A narrowed
		// one covered the module directory of the changed file alone, so
		// program_uris held only the program's open files that sit inside it: the
		// rest are not published for at all and keep what they already show.
		app.program_errors = found.program.clone()
		app.program_dir_checked = if narrow_dir != '' {
			narrow_dir
		} else {
			overlay.source_work_dir
		}
		log('FILTERED ERRORS: ${found.file.len} of ${found.parsed}')
		app.cache_v_check_result(path, program_dir, fingerprint, found.file, x.exit_code, found.parsed)
		return found.file
	}

	log('V3 CHECK ERRORS: ${found.parsed}')
	app.cache_v_check_result(path, program_dir, fingerprint, found.file, x.exit_code, found.parsed)
	return found.file
}

// CheckErrors are the diagnostics of a check: those of the file it was run for,
// and, when it checked its whole program, those of each other open file of the
// program, by URI (none for a file it found nothing in); `parsed` counts them all.
struct CheckErrors {
	file    []JsonError
	program map[string][]JsonError
	parsed  int
}

// program_open_files returns the other open files of the program `overlay`
// checks than the file at `real_path`: their URIs by normalized path.
fn (app &App) program_open_files(real_path string, overlay CompilationOverlay) map[string]string {
	return app.program_open_files_answered(real_path, overlay.source_work_dir, '')
}

// program_open_files_answered is program_open_files for the program directory
// given directly, restricted to the files inside `answered_dir` when the check
// answers only for those (a narrowed target, see narrow_check_dir). A check of
// one module directory says nothing about the program's other open files, so
// they keep the diagnostics they have rather than be told they hold none: an
// empty set would clear the errors the last check of the whole program found in
// them.
fn (app &App) program_open_files_answered(real_path string, program_dir string, answered_dir string) map[string]string {
	mut program_uris := map[string]string{}
	real_norm := normalized_index_path(real_path)
	for open_uri, _ in app.open_files {
		open_path := uri_to_path(open_uri)
		open_norm := normalized_index_path(open_path)
		if open_norm == real_norm {
			continue
		}
		if app.program_root(open_path) != program_dir {
			continue
		}
		if answered_dir != '' && !path_is_within(normalize_overlay_path(open_path), answered_dir) {
			continue
		}
		program_uris[open_norm] = open_uri
	}
	return program_uris
}

// split_check_errors reads the diagnostics of `output`, what a check printed,
// for the file at `real_path`, and, when the check covered its program, for the
// other open files of the program, `program_uris` (see program_open_files).
fn split_check_errors(output string, diagnostic_source_dir string, file_to_check string, use_multifile bool, overlay CompilationOverlay, real_path string, program_uris map[string]string, base_dir string) CheckErrors {
	// Parse V3's native flat-AST checker diagnostics so ordinary diagnostics stay
	// on the default backend.
	mut v_errors := parse_v_check_diagnostics(output, diagnostic_source_dir)
	v_errors << parse_v_check_program_diagnostics(output, diagnostic_source_dir, file_to_check)
	if !use_multifile {
		return CheckErrors{
			file:   v_errors
			parsed: v_errors.len
		}
	}
	mut program := map[string][]JsonError{}
	for _, open_uri in program_uris {
		program[open_uri] = []JsonError{}
	}
	mut filtered_errors := []JsonError{}
	real_norm := normalized_index_path(real_path)
	for err in v_errors {
		err_file := source_path_from_overlay(err.path, overlay, base_dir)
		err_norm := normalized_index_path(err_file)
		if err_norm == real_norm {
			filtered_errors << JsonError{
				path:    real_path
				message: err.message
				line_nr: err.line_nr
				col:     err.col
				len:     err.len
				level:   err.level
			}
			log('INCLUDING ERROR from err_file=${err_file}: ${err.message}')
		} else {
			if other_uri := program_uris[err_norm] {
				program[other_uri] << JsonError{
					path:    err_file
					message: err.message
					line_nr: err.line_nr
					col:     err.col
					len:     err.len
					level:   err.level
				}
			}
			log('EXCLUDING ERROR from err_file=${err_file} real_path=${real_path}')
		}
	}
	return CheckErrors{
		file:    filtered_errors
		program: program
		parsed:  v_errors.len
	}
}

fn (mut app App) write_tracked_files_to_temp(working_dir string) !string {
	log('WRITING ${app.open_files.len} tracked files to temp directory')

	// create subdir; a diagnostics server checks the same stable directory every
	// time, so it is synced in place instead of rebuilt
	temp_project_dir := if app.overlay_dir != '' {
		app.overlay_dir
	} else {
		os.join_path(app.temp_dir, 'project_${time.now().unix_nano()}')
	}
	os.mkdir_all(temp_project_dir) or { return error('Failed to create temp project dir: ${err}') }

	// write file structure
	for uri, content in app.open_files {
		file_path := normalize_overlay_path(uri_to_path(uri))
		normalized_working := normalize_overlay_path(working_dir)

		// Skip files outside the working dir. On Windows the containment check is
		// case-insensitive, while the returned path preserves its original case.
		mut rel_path := overlay_relative_path(file_path, normalized_working) or {
			log('SKIPPING FILE: ${file_path}')
			continue
		}

		if rel_path == '' {
			rel_path = os.file_name(file_path)
		}
		temp_file_path := os.join_path(temp_project_dir, rel_path)

		// Sync-only-changed: a buffer the overlay already holds is left alone,
		// keeping its modification time. A file that changed always differs, so
		// the file the check runs for is never skipped.
		if overlay_file_content_matches(temp_file_path, content) {
			log('KEPT FILE: ${temp_file_path}')
			continue
		}

		// create parent dir
		temp_file_dir := os.dir(temp_file_path)
		os.mkdir_all(temp_file_dir) or {
			log('Failed to create dir ${temp_file_dir}: ${err}')
			continue
		}

		// write file
		os.write_file(temp_file_path, content) or {
			log('Failed to write ${temp_file_path}: ${err}')
			continue
		}
		log('WROTE FILE: ${temp_file_path}')
	}

	return temp_project_dir
}

// has_sibling_v_files reports whether the directory of the current file holds
// another `.v` file, i.e. the file is part of a multi-file V module. This uses a
// shallow directory listing rather than a full recursive tree walk: V modules
// are per-directory, and recursively walking (e.g. a huge workspace or /tmp) on
// every diagnostics cycle was a major, unnecessary cost.
fn has_sibling_v_files(working_dir string, current_file string) bool {
	cur_name := os.file_name(current_file)
	entries := os.ls(working_dir) or { return false }
	for entry in entries {
		if entry == cur_name {
			continue
		}
		if entry.ends_with('.v') {
			full := os.join_path(working_dir, entry)
			if os.is_file(full) {
				return true
			}
		}
	}
	return false
}

type OverlayLinkFn = fn (string, string) !

const overlay_copy_excluded_dirs = ['.git', '.hg', '.svn', '.cache', '.idea', '.vscode', '.vmodules',
	'node_modules', 'thirdparty', '_build', 'build', 'target']
// These limits apply across the entire fallback overlay, not per directory.
const overlay_copy_max_files = 4096
const overlay_copy_max_bytes = u64(64 * 1024 * 1024)

struct OverlayCopyBudget {
	max_files int
	max_bytes u64
mut:
	files int
	bytes u64
}

fn new_overlay_copy_budget() OverlayCopyBudget {
	return OverlayCopyBudget{
		max_files: overlay_copy_max_files
		max_bytes: overlay_copy_max_bytes
	}
}

fn (mut budget OverlayCopyBudget) try_reserve(path string) bool {
	if budget.files >= budget.max_files {
		return false
	}
	size := os.file_size(path)
	if size > budget.max_bytes || budget.bytes > budget.max_bytes - size {
		return false
	}
	budget.files++
	budget.bytes += size
	return true
}

fn overlay_path_in_with_case(path string, paths []string, case_insensitive bool) bool {
	for candidate in paths {
		if path_is_within_with_case(path, candidate, case_insensitive)
			&& path_is_within_with_case(candidate, path, case_insensitive) {
			return true
		}
	}
	return false
}

fn overlay_path_in(path string, paths []string) bool {
	$if windows {
		return overlay_path_in_with_case(path, paths, true)
	}
	return overlay_path_in_with_case(path, paths, false)
}

fn overlay_path_has_descendant_with_case(path string, paths []string, case_insensitive bool) bool {
	for candidate in paths {
		if path_is_within_with_case(candidate, path, case_insensitive) {
			return true
		}
	}
	return false
}

fn overlay_path_has_descendant(path string, paths []string) bool {
	$if windows {
		return overlay_path_has_descendant_with_case(path, paths, true)
	}
	return overlay_path_has_descendant_with_case(path, paths, false)
}

fn create_overlay_symlink(source_path string, target_path string) ! {
	os.symlink(source_path, target_path)!
}

fn create_overlay_hard_link(source_path string, target_path string) ! {
	os.link(source_path, target_path)!
}

fn materialize_overlay_file_with_linker(source_path string, target_path string, link_fn OverlayLinkFn, mut budget OverlayCopyBudget) !bool {
	link_fn(source_path, target_path) or {
		if !budget.try_reserve(source_path) {
			return false
		}
		os.cp(source_path, target_path)!
	}
	return true
}

fn materialize_overlay_file(source_path string, target_path string, mut budget OverlayCopyBudget) !bool {
	return materialize_overlay_file_with_linker(source_path, target_path, create_overlay_hard_link, mut budget)
}

// create_overlay_untracked_link links an untracked path into the overlay. On
// Windows a symlink needs elevation, so files use hard links instead: the
// overlay replaces a linked file with a copy before writing to it, so this
// never writes through to the project. Directories keep the symlink path and
// fall back to the bounded copy where the OS refuses it.
fn create_overlay_untracked_link(source_path string, target_path string) ! {
	$if windows {
		if os.is_file(source_path) {
			os.link(source_path, target_path)!
			return
		}
	}
	os.symlink(source_path, target_path)!
}

fn symlink_untracked_files(source_root string, source_module_dir string, temp_dir string, tracked_files map[string]string) ! {
	symlink_untracked_files_with_linker(source_root, source_module_dir, temp_dir, tracked_files, create_overlay_untracked_link)!
}

fn symlink_untracked_files_with_linker(source_root string, source_module_dir string, temp_dir string, tracked_files map[string]string, link_fn OverlayLinkFn) ! {
	log('SYMLINKING FROM ${source_root} TO ${temp_dir}')
	mut tracked_rel_paths := []string{}
	normalized_source_root := normalize_overlay_path(source_root)
	normalized_module_dir := normalize_overlay_path(source_module_dir)
	for uri, _ in tracked_files {
		file_path := normalize_overlay_path(uri_to_path(uri))
		if rel := overlay_relative_path(file_path, normalized_source_root) {
			tracked_rel_paths << normalize_overlay_path(rel)
		}
	}
	local_import_dirs := local_import_rel_dirs(normalized_source_root, normalized_module_dir, tracked_files)
	mut copy_budget := new_overlay_copy_budget()
	thirdparty_references := referenced_thirdparty_rel_paths(normalized_source_root, normalized_module_dir, tracked_files, local_import_dirs)
	materialize_referenced_thirdparty_inputs(normalized_source_root, temp_dir, thirdparty_references, mut copy_budget)!
	symlink_untracked_tree(normalized_source_root, normalized_source_root, temp_dir, '', tracked_rel_paths, local_import_dirs, link_fn, mut copy_budget)!
}

// local_import_rel_dirs returns project-local module directories imported by
// tracked buffers, including their local import closure. These directories must
// be real directories in the overlay: the V checker resolves symlinked local
// module files back outside the temporary project and gd^ can then stop at the
// import declaration instead of the requested symbol.
fn local_import_rel_dirs(source_root string, source_module_dir string, tracked_files map[string]string) []string {
	mut pending := []string{}
	for _, content in tracked_files {
		pending << parse_imports(content)
	}
	mut seen_modules := map[string]bool{}
	mut seen_dirs := map[string]bool{}
	mut result := []string{}
	for pending.len > 0 {
		module_path := pending.pop()
		if module_path == '' || module_path in seen_modules {
			continue
		}
		seen_modules[module_path] = true
		rel_dir := module_path.replace('.', '/')
		mut module_dir := os.join_path(source_module_dir, rel_dir)
		if !os.is_dir(module_dir) {
			module_dir = os.join_path(source_root, rel_dir)
		}
		if !os.is_dir(module_dir) {
			continue
		}
		normalized_module_dir := normalize_overlay_path(module_dir)
		normalized_rel := overlay_relative_path(normalized_module_dir, source_root) or { continue }
		if normalized_rel == '' || normalized_rel in seen_dirs {
			continue
		}
		seen_dirs[normalized_rel] = true
		result << normalized_rel
		for entry in os.ls(module_dir) or { [] } {
			if !entry.ends_with('.v') || entry.ends_with('_test.v') {
				continue
			}
			content := os.read_file(os.join_path(module_dir, entry)) or { continue }
			pending << parse_imports(content)
		}
	}
	return result
}

fn parse_embed_file_literal_paths(content string) []string {
	marker := r'$embed_file'
	mut result := []string{}
	mut search_start := 0
	for search_start < content.len {
		offset := content[search_start..].index(marker) or { break }
		mut pos := search_start + offset + marker.len
		for pos < content.len && content[pos].is_space() {
			pos++
		}
		if pos >= content.len || content[pos] != `(` {
			search_start = pos
			continue
		}
		pos++
		for pos < content.len && content[pos].is_space() {
			pos++
		}
		mut is_raw := false
		if pos + 1 < content.len && content[pos] == `r` && content[pos + 1] in [`'`, `"`] {
			is_raw = true
			pos++
		}
		if pos >= content.len || content[pos] !in [`'`, `"`] {
			search_start = pos
			continue
		}
		quote := content[pos]
		pos++
		path_start := pos
		for pos < content.len {
			if !is_raw && content[pos] == `\\` && pos + 1 < content.len {
				pos += 2
				continue
			}
			if content[pos] == quote {
				result << content[path_start..pos]
				pos++
				break
			}
			pos++
		}
		search_start = pos
	}
	return result
}

fn parse_vmodroot_thirdparty_paths(content string) []string {
	marker := '@VMODROOT/thirdparty'
	mut result := []string{}
	mut search_start := 0
	for search_start < content.len {
		offset := content[search_start..].index(marker) or { break }
		start := search_start + offset
		mut end := start + marker.len
		for end < content.len && !content[end].is_space()
			&& content[end] !in [`'`, `"`, `)`, `]`, `}`, `,`, `;`] {
			end++
		}
		result << content[start..end]
		search_start = end
	}
	return result
}

fn resolve_thirdparty_overlay_reference(reference string, source_file string, source_root string) ?string {
	mut source_path := if reference.starts_with('@VMODROOT/') {
		os.join_path(source_root, reference['@VMODROOT/'.len..])
	} else if reference == '@VMODROOT' {
		source_root
	} else if os.is_abs_path(reference) || reference.starts_with('@VEXEROOT') {
		return none
	} else {
		os.join_path(os.dir(source_file), reference)
	}
	source_path = normalize_overlay_path(os.norm_path(source_path))
	rel := overlay_relative_path(source_path, source_root) or { return none }
	normalized_rel := normalize_overlay_path(os.norm_path(rel))
	if normalized_rel != 'thirdparty' && !normalized_rel.starts_with('thirdparty/') {
		return none
	}
	if !os.exists(source_path) {
		return none
	}
	return normalized_rel
}

fn referenced_thirdparty_rel_paths(source_root string, source_module_dir string, tracked_files map[string]string, local_import_dirs []string) []string {
	mut source_contents := map[string]string{}
	for uri, content in tracked_files {
		source_path := normalize_overlay_path(uri_to_path(uri))
		overlay_relative_path(source_path, source_root) or { continue }
		source_contents[source_path] = content
	}
	mut module_dirs := [source_module_dir]
	for rel_dir in local_import_dirs {
		module_dirs << os.join_path(source_root, rel_dir)
	}
	mut seen_dirs := map[string]bool{}
	for module_dir in module_dirs {
		normalized_dir := normalize_overlay_path(module_dir)
		if normalized_dir in seen_dirs {
			continue
		}
		seen_dirs[normalized_dir] = true
		for entry in os.ls(module_dir) or { [] } {
			if !entry.ends_with('.v') || entry.ends_with('_test.v') {
				continue
			}
			source_path := normalize_overlay_path(os.join_path(module_dir, entry))
			if source_path in source_contents {
				continue
			}
			source_contents[source_path] = os.read_file(source_path) or { continue }
		}
	}
	mut references := map[string]bool{}
	for source_file, content in source_contents {
		mut candidates := parse_embed_file_literal_paths(content)
		candidates << parse_vmodroot_thirdparty_paths(content)
		for candidate in candidates {
			rel := resolve_thirdparty_overlay_reference(candidate, source_file, source_root) or {
				continue
			}
			references[rel] = true
		}
	}
	mut result := references.keys()
	result.sort()
	return result
}

fn is_overlay_compilation_file(path string) bool {
	name := os.file_name(path)
	if name == 'v.mod' {
		return true
	}
	for suffix in ['.v', '.vsh', '.vv', '.c', '.h', '.cc', '.cpp', '.cxx', '.hpp', '.m', '.mm',
		'.s', '.asm', '.js', '.a', '.o', '.so', '.dylib', '.dll', '.lib'] {
		if name.ends_with(suffix) {
			return true
		}
	}
	return false
}

fn copy_bounded_overlay_entry_pass(source_path string, target_path string, compilation_files bool, mut budget OverlayCopyBudget, mut visited map[string]bool) !int {
	if os.is_dir(source_path) {
		real_path := normalize_overlay_path(os.real_path(source_path))
		if real_path in visited {
			return 0
		}
		name := os.file_name(source_path)
		if name in overlay_copy_excluded_dirs {
			return 0
		}
		visited[real_path] = true
		mut copied := 0
		for entry in os.ls(source_path)! {
			copied += copy_bounded_overlay_entry_pass(os.join_path(source_path, entry), os.join_path(target_path, entry), compilation_files, mut budget, mut visited)!
		}
		return copied
	}
	if !os.is_file(source_path) || is_overlay_compilation_file(source_path) != compilation_files {
		return 0
	}
	if os.exists(target_path) || os.is_link(target_path) {
		return 0
	}
	if !budget.try_reserve(source_path) {
		return 0
	}
	os.mkdir_all(os.dir(target_path))!
	os.cp(source_path, target_path)!
	return 1
}

// copy_bounded_overlay_entry is the fallback for hosts where directory symlinks
// are unavailable. It follows existing project symlinks, including links outside
// the project root, while the shared budget and canonical-directory cycle
// detection keep the copy bounded. Compiler inputs are copied before assets, and
// files beyond the limit are skipped without invalidating the partial overlay.
fn copy_bounded_overlay_entry(source_path string, target_path string, mut budget OverlayCopyBudget, mut visited map[string]bool) !int {
	mut copied := copy_bounded_overlay_entry_pass(source_path, target_path, true, mut budget, mut visited)!
	mut asset_visited := map[string]bool{}
	copied += copy_bounded_overlay_entry_pass(source_path, target_path, false, mut budget, mut asset_visited)!
	return copied
}

fn materialize_referenced_thirdparty_inputs(source_root string, target_root string, references []string, mut budget OverlayCopyBudget) ! {
	for rel_path in references {
		source_path := os.join_path(source_root, rel_path)
		target_path := os.join_path(target_root, rel_path)
		if os.is_dir(source_path) {
			mut visited := map[string]bool{}
			if os.file_name(source_path) == 'thirdparty' {
				for entry in os.ls(source_path)! {
					copy_bounded_overlay_entry_pass(os.join_path(source_path, entry), os.join_path(target_path, entry), true, mut budget, mut visited)!
				}
			} else {
				copy_bounded_overlay_entry_pass(source_path, target_path, true, mut budget, mut visited)!
			}
			continue
		}
		if !os.is_file(source_path) || os.exists(target_path) || os.is_link(target_path) {
			continue
		}
		os.mkdir_all(os.dir(target_path))!
		if materialize_overlay_file(source_path, target_path, mut budget)! {
			log('Materialized referenced thirdparty input: ${source_path} -> ${target_path}')
		} else {
			log('Skipped referenced thirdparty input after reaching the overlay copy limit: ${source_path}')
		}
	}
}

fn symlink_untracked_tree(source_root string, source_dir string, target_dir string, relative_dir string, tracked_rel_paths []string, local_import_dirs []string, link_fn OverlayLinkFn, mut copy_budget OverlayCopyBudget) ! {
	unordered_entries := os.ls(source_dir)!
	mut critical_entries := []string{}
	mut compilation_entries := []string{}
	mut other_entries := []string{}
	for entry in unordered_entries {
		source_path := os.join_path(source_dir, entry)
		relative_path := if relative_dir == '' {
			entry
		} else {
			relative_dir + '/' + entry
		}
		if overlay_path_has_descendant(relative_path, tracked_rel_paths)
			|| overlay_path_in(relative_path, local_import_dirs)
			|| overlay_path_has_descendant(relative_path, local_import_dirs) {
			critical_entries << entry
		} else if is_overlay_compilation_file(source_path) {
			compilation_entries << entry
		} else {
			other_entries << entry
		}
	}
	critical_entries.sort()
	compilation_entries.sort()
	other_entries.sort()
	mut entries := []string{cap: unordered_entries.len}
	for entry in critical_entries {
		entries << entry
	}
	for entry in compilation_entries {
		entries << entry
	}
	for entry in other_entries {
		entries << entry
	}
	for entry in entries {
		source_path := os.join_path(source_dir, entry)
		relative_path := if relative_dir == '' {
			entry
		} else {
			relative_dir + '/' + entry
		}
		target_path := os.join_path(target_dir, entry)
		if overlay_path_in(relative_path, tracked_rel_paths) {
			continue
		}

		has_tracked_descendant := overlay_path_has_descendant(relative_path, tracked_rel_paths)
		materialize_dir := overlay_path_in(relative_path, local_import_dirs)
			|| overlay_path_has_descendant(relative_path, local_import_dirs)
		if os.is_dir(source_path) && (has_tracked_descendant || materialize_dir) {
			if !os.exists(target_path) {
				os.mkdir_all(target_path)!
			}
			symlink_untracked_tree(source_root, source_path, target_path, relative_path, tracked_rel_paths, local_import_dirs, link_fn, mut copy_budget)!
			continue
		}
		if os.exists(target_path) || os.is_link(target_path) {
			continue
		}
		if overlay_path_in(relative_dir, local_import_dirs) && source_path.ends_with('.v')
			&& os.is_file(source_path) {
			if materialize_overlay_file(source_path, target_path, mut copy_budget)! {
				log('Materialized local module file: ${source_path} -> ${target_path}')
			} else {
				log('Skipped local module file after reaching the overlay copy limit: ${source_path}')
			}
			continue
		}
		link_fn(source_path, target_path) or {
			log('Failed to symlink ${source_path}; using bounded overlay copy: ${err}')
			mut visited := map[string]bool{}
			copied := copy_bounded_overlay_entry(source_path, target_path, mut copy_budget, mut visited)!
			log('Copied ${copied} project files from ${source_path} into the overlay')
			continue
		}
		log('Symlinked untracked path: ${source_path} -> ${target_path}')
	}
}

// own_overlay_dirs makes the directories of the overlay from its root down to
// `rel_dir` its own, so that a file written there stays in the overlay: one
// that links the project's directory becomes a directory whose entries link the
// project's entries, or are copies of them within `budget` where no link can be
// made, and one that is missing is created. It returns those it made of links,
// relative to the overlay's root.
fn own_overlay_dirs(source_root string, temp_root string, rel_dir string, mut budget OverlayCopyBudget) ![]string {
	return own_overlay_dirs_with_linker(source_root, temp_root, rel_dir, create_overlay_symlink, mut
		budget)
}

fn own_overlay_dirs_with_linker(source_root string, temp_root string, rel_dir string, link_fn OverlayLinkFn, mut budget OverlayCopyBudget) ![]string {
	mut owned := []string{}
	mut rel := ''
	for part in normalize_overlay_path(rel_dir).split('/') {
		if part in ['', '.'] {
			continue
		}
		rel = if rel == '' { part } else { rel + '/' + part }
		target := os.join_path(temp_root, rel)
		if os.is_link(target) {
			$if windows {
				os.rmdir(target)!
			} $else {
				os.rm(target)!
			}
			os.mkdir(target)!
			symlink_untracked_tree(source_root, os.join_path(source_root, rel), target, rel,
				[], [], link_fn, mut budget)!
			owned << rel
		} else if !os.exists(target) {
			os.mkdir(target)!
		}
	}
	return owned
}

// on_did_change_watched_files handles workspace/didChangeWatchedFiles.
// When an externally tracked file is created, changed, or deleted on disk,
// this notification keeps the in-memory open_files map consistent.
fn (mut app App) on_did_change_watched_files(request Request) {
	params := json2.decode[DidChangeWatchedFilesParams](request.params) or {
		$if debug {
			log('Failed to decode DidChangeWatchedFilesParams: ${err}')
		}
		return
	}
	// An editor save often emits several events for the same file. Every step
	// below invalidates by URI, so repeating one only repeats the syscalls and
	// the diagnostics requeues. Collapse identical (uri, type) pairs first.
	mut seen_changes := map[string]bool{}
	mut changes := []FileEvent{cap: params.changes.len}
	for change in params.changes {
		key := '${change.uri}\x00${change.event_type}'
		if key in seen_changes {
			continue
		}
		seen_changes[key] = true
		changes << change
	}
	// A module folder may have appeared, gone or changed its module name.
	app.importable_modules_cache = map[string]ImportableModulesCache{}
	for change in changes {
		app.forget_module_folder(uri_to_path(change.uri))
		// A project's `vls.json` holds the defines its checks run with, so a
		// change of it is a change of the configuration (see vls_config.v).
		app.forget_config_file(uri_to_path(change.uri))
		// A file appearing or disappearing changes the listing a fingerprint
		// walks; a file only changing leaves the listing intact.
		if change.event_type == 1 || change.event_type == 3 {
			app.forget_project_files_in(uri_to_path(change.uri))
		}
		if mut scheduler := app.diagnostics_scheduler {
			scheduler.mutex.lock()
			if change.event_type == 1 || change.event_type == 3 {
				// The worker fingerprint memo holds a listing and per-file
				// hashes; both can go stale when a file appears or disappears.
				scheduler.forget_diagnostics_memo()
			} else if change.event_type == 2 {
				// The stat gate misses an equal-length rewrite inside one mtime
				// tick, so the watcher is the only signal that the bytes changed.
				// Drop this file's hash and move the epoch; the listing stays.
				scheduler.forget_content_memo_for(uri_to_path(change.uri))
			}
			scheduler.mutex.unlock()
		}
	}
	open_uris_by_path := app.open_index_uris_by_path()
	// Project keys do not change during a notification (no v.mod is created
	// here), so resolve each URI once and share the result across events.
	mut key_cache := map[string]string{}
	for change in changes {
		event_uri := change.uri
		uri := open_uris_by_path[normalized_index_path(uri_to_path(event_uri))] or { event_uri }
		// A watcher may spell an open document URI differently from the client
		// (for example file:///tmp/a.v versus file://localhost/tmp/a.v). Remove
		// any disk-backed alias and keep all subsequent work on the authoritative
		// editor-owned URI.
		if event_uri != uri {
			app.drop_index_uri(event_uri)
			app.index_skipped_uris.delete(event_uri)
			app.diag_cache.delete(event_uri)
		}
		app.v3_query_notice_disk_change(uri_to_path(event_uri), change.event_type)
		// A create/delete changes the overlay's tree itself. A content change
		// of a closed file matters too: local imports are materialized as hard
		// links or copies, so a shared-cache hit can keep serving stale bytes
		// until its build-anchored TTL expires. Rebuild on all three.
		if change.event_type == 1 || change.event_type == 2 || change.event_type == 3 {
			app.invalidate_overlay_for_disk_change(uri_to_path(event_uri))
		}
		match change.event_type {
			3 {
				diagnostics_mutation := app.begin_diagnostics_project_mutation_cached(uri, mut key_cache)
				is_open := uri in app.open_files
				// Deleted on disk. Invalidate cached diagnostics, but do NOT drop
				// an open editor buffer: the editor still owns the in-memory
				// document even if the on-disk file was removed (P0-07 item 8).
				if uri in app.diag_cache {
					app.diag_cache.delete(uri)
				}
				if diagnostics_mutation.project_key != '' {
					app.bump_generation_for_key(diagnostics_mutation.project_key)
				} else {
					app.bump_generation(uri)
				}
				// Re-index from disk when no editor buffer owns the URI (the file
				// was removed, so this drops the entry).
				if uri !in app.open_files {
					app.reindex_uri(uri)
				}
				app.finish_diagnostics_project_mutation(diagnostics_mutation, if is_open {
					''
				} else {
					uri
				})
				log('on_did_change_watched_files: disk delete for ${uri}')
			}
			1, 2 {
				diagnostics_mutation := app.begin_diagnostics_project_mutation_cached(uri, mut key_cache)
				// Created or Changed on disk. The editor buffer is authoritative
				// for any open document, so we must never overwrite open_files
				// with disk content — doing so would erase unsaved edits (P0-07
				// item 8). We only invalidate caches so future checks re-read
				// non-open files from disk.
				if uri in app.open_files {
					log('on_did_change_watched_files: ignoring disk change for open buffer ${uri}')
				} else {
					// Re-read this file from disk into the index.
					app.reindex_uri(uri)
				}
				if uri in app.diag_cache {
					app.diag_cache.delete(uri)
				}
				// Inlay hints of a document can name parameters declared in a
				// closed file of the same program. A disk change to that file
				// must drop the per-document hint answers and the cached
				// signatures from its directory, or the old names survive.
				for hint_uri in app.inlay_hint_cache.keys() {
					if hint_uri.starts_with('file://') {
						app.inlay_hint_cache.delete(hint_uri)
					}
				}
				app.evict_inlay_fn_cache_under(os.dir(uri_to_path(uri)))
				// Reuse the project key already resolved for the mutation instead
				// of walking ancestors again.
				if diagnostics_mutation.project_key != '' {
					app.bump_generation_for_key(diagnostics_mutation.project_key)
				} else {
					app.bump_generation(uri)
				}
				// A closed file's change can affect hints and diagnostics of any
				// project that imports it, and generation_key of the importer is
				// not always the key of the changed file. Bump every project so
				// every dependent stamp changes.
				for key in app.project_generations.keys() {
					app.project_generations[key]++
				}
				app.finish_diagnostics_project_mutation(diagnostics_mutation, '')
			}
			else {}
		}
	}
}

// hover_doc_comment returns the vdoc comment attached to the symbol under the
// cursor described by `line_info` ("${line_nr}:hv^${byte_col}"). It augments a
// compiler hover, and is the only hover source when no compiler can answer.
fn (mut app App) hover_doc_comment(path string, line_info string) string {
	// line_info format for hover is "${line_nr}:hv^${col}"
	info_parts := line_info.split(':')
	if info_parts.len < 2 {
		return ''
	}
	// Use the requested document's buffer, else this exact file from disk
	// — never a global last-touched buffer (P1-02).
	file_content := app.open_files[path] or { os.read_file(uri_to_path(path)) or { '' } }
	file_lines := file_content.split_into_lines()
	cursor_line := info_parts[0].int() - 1
	// cursor_col comes from the compiler line-info, which is a byte column, so
	// treat it as a byte offset (utf8) here.
	cursor_col := info_parts[1].all_after('hv^').int()
	if cursor_line < 0 || cursor_line >= file_lines.len {
		return ''
	}
	cursor_symbol := get_word_at_col(file_lines[cursor_line], cursor_col, .utf8)
	if cursor_symbol == '' {
		return ''
	}
	cursor_position := Position{
		line: cursor_line
		char: byte_to_encoded_col(file_lines[cursor_line], cursor_col, app.position_encoding)
	}
	imported_module := app.imported_module_at_symbol(file_lines[cursor_line], cursor_col, file_content, cursor_position)
	// A member is documented by the declaration it resolves to, even one without
	// documentation: the one found for its name alone may be another type's.
	receiver := member_expression_at_cursor(file_lines[cursor_line], cursor_position.char,
		app.position_encoding)
	if receiver != '' {
		mut location := app.resolve_indexed_definition(path, cursor_position) or { Location{} }
		if location.uri == '' {
			// The definition of a member of an expression, as `'abc'.to_upper`, is
			// left to the compiler; the type of the expression says whose it is.
			typ := app.expression_type(path, file_content, receiver, cursor_position)
			if typ != '' {
				found := app.indexed_method_symbols(path, file_content, member_receiver_type(typ),
					cursor_symbol).locations
				if found.len == 1 {
					location = found[0]
				}
			}
		}
		if location.uri != '' {
			source := app.index_source_for(location.uri) or { '' }
			return extract_doc_comment(source.split_into_lines(), location.range.start.line)
		}
	}
	doc_symbol := static_method_doc_symbol_at(file_lines[cursor_line], cursor_col, cursor_symbol)
	// A member of a value whose declaration was not found: the name alone would
	// find another type's member, or no member at all, as the type `map` for
	// the method `map` of an array. A member of a module or of a type, as
	// `os.join_path` or `User.new`, is still found by its qualified name.
	if receiver != '' && imported_module == '' && doc_symbol == cursor_symbol {
		return ''
	}
	// A local or a parameter, where it is declared or used: V documents neither,
	// and a declaration of its name elsewhere is not about it.
	if receiver == '' && app.names_a_local(file_content, file_lines[cursor_line], cursor_symbol,
		cursor_position) {
		return ''
	}
	return app.find_doc_comment_for_symbol(doc_symbol, file_lines, path, imported_module)
}

// names_a_local reports whether `name` at `position`, on `line` of `content`,
// is a local or a parameter: one declared before it in its scope, or one that
// the declaration it is in introduces.
fn (app &App) names_a_local(content string, line string, name string, position Position) bool {
	if app.local_scope_bindings(content, position).any(it.name == name) {
		return true
	}
	start, _ := find_word_bounds_at_col(line, encoded_col_to_byte(line, position.char,
		app.position_encoding), .utf8)
	if _ := receiver_declaration_on_line(line, name, [start]) {
		return true
	}
	return false
}

// line_info_unavailable_result answers a `-line-info` request without a
// compiler. Hover still resolves vdoc comments from the index, and completion
// returns an empty list that the caller augments with keywords and module
// functions; the remaining methods report "nothing found" as LSP null. Callers
// of definition consult resolve_indexed_definition first, so the index stays the
// answer for the common cases.
fn (mut app App) line_info_unavailable_result(method Method, path string, line_info string) ResponseResult {
	match method {
		.hover {
			doc := app.hover_doc_comment(path, line_info)
			if doc == '' {
				return ResponseResult('null')
			}
			return Hover{
				contents: MarkupContent{
					kind:  'markdown'
					value: doc
				}
			}
		}
		.completion {
			return []Detail{}
		}
		else {
			return ResponseResult('null')
		}
	}
}

// LineInfoJob carries everything an async line-info worker needs. The snapshot
// shares immutable index values with the request loop (entries are only ever
// replaced, never mutated) but owns private copies of every map it writes, so
// the loop never blocks on a compiler run.
struct LineInfoJob {
mut:
	snapshot   &App
	method     Method
	request    Request
	cancel     &CancelFlag
	completion ?PendingCompletion
}

// line_info_snapshot clones the request-loop state an async line-info worker
// needs: open buffers, workspace roots, the fingerprint-checked index (values
// are shared read-only; the maps themselves are private copies), the vlib
// cache, and the transport write path. Keep the revision for completion
// cache validation. A worker never publishes diagnostics.
fn (mut app App) line_info_snapshot(cancel &CancelFlag) &App {
	// clone() copies the map's key/value and metadata arrays in bulk. Filling
	// a new map entry by entry hashes every key again, which was the dominant
	// cost of starting an async line-info worker on a large index.
	// The worker asks the same pooled compilers the session asks through, so
	// the pool (already the session's, created below in dispatch when needed)
	// and the flags that gate it are shared, never duplicated: a worker that
	// made its own pool would leave query servers the session shutdown never
	// stops. The worker never stops the shared pool; the session does, after
	// it has joined the workers. The async worker threads are joined through
	// the same group the loop waits on at shutdown.
	return &App{
		text:                    app.text
		open_files:              app.open_files.clone()
		open_files_generation:   app.open_files_generation
		index_generation:        app.index_generation
		received_initialize:     app.received_initialize
		config_store:            app.config_store
		v_compiler_exe:          app.v_compiler_exe
		v_compiler_exe_cached:   app.v_compiler_exe_cached
		v_dir:                   app.v_dir
		v_dir_cached:            app.v_dir_cached
		open_files_versions:     map[string]i64{}
		workspace_roots:         app.workspace_roots.clone()
		removed_workspace_roots: app.removed_workspace_roots.clone()
		position_encoding:       app.position_encoding
		symbol_index:            app.symbol_index.clone()
		ref_occurrences:         map[string]OccEntry{}
		vlib_fn_cache:           app.vlib_fn_cache.clone()
		indexed_dirs:            app.indexed_dirs.clone()
		indexed_dir_walk_ms:     app.indexed_dir_walk_ms.clone()
		index_skipped_uris:      app.index_skipped_uris.clone()
		index_incomplete_scopes: app.index_incomplete_scopes.clone()
		diag_cache:              map[string]DiagCacheEntry{}
		project_generations:     map[string]int{}
		line_info_mode:          app.line_info_mode
		v3_line_info_enabled:    app.v3_line_info_enabled
		v3_one_shot_unsupported: app.v3_one_shot_unsupported
		v3_query_servers:        app.v3_query_servers
		current_request_raw_id:  app.current_request_raw_id
		write_mutex:             app.write_mutex
		line_info_workers:       app.line_info_workers
		tcp_conn:                app.tcp_conn
		capture_output:          app.capture_output
		temp_dir:                os.temp_dir()
		line_info_cancel:        cancel
		overlay_cache_store:     app.overlay_cache_store
		vdoc_index:              app.vdoc_index
		cancelled_requests:      map[int]bool{}
		cancelled_raw_ids:       map[string]bool{}
		line_info_cancels:       map[string]&CancelFlag{}
	}
}

// A hint worker needs the document revisions used by inlay_hint_stamp and
// the client's per-kind switches, which are stored alongside the raw hints.
fn (mut app App) inlay_hint_snapshot(cancel &CancelFlag) &App {
	mut snap := app.line_info_snapshot(cancel)
	snap.open_files_versions = app.open_files_versions.clone()
	snap.project_generations = app.project_generations.clone()
	snap.watched_files_active = app.watched_files_active
	snap.inlay_hints_enabled = app.inlay_hints_enabled
	snap.inlay_hint_cache = app.inlay_hint_cache.clone()
	snap.disk_fingerprint_memo = app.disk_fingerprint_memo.clone()
	snap.content_memo = app.content_memo.clone()
	snap.struct_field_cache = app.struct_field_cache.clone()
	return snap
}

// Return only the requested document's raw hints. Replacing the whole
// snapshot would undo newer settings and other documents' cache updates.
struct InlayHintUpdate {
	uri              string
	files_generation int
	cached           CachedInlayHints
	root             string
	memo             ?DiskFingerprintMemo
}

fn (app &App) inlay_hint_update(request Request) ?InlayHintUpdate {
	params := json2.decode[InlayHintParams](request.params) or { return none }
	uri := params.text_document.uri
	cached := app.inlay_hint_cache[uri] or { return none }
	root := app.generation_key(uri)
	return InlayHintUpdate{
		uri:              uri
		files_generation: app.open_files_generation
		cached:           cached
		root:             root
		memo:             app.disk_fingerprint_memo[root] or { none }
	}
}

fn (mut app App) finish_line_info_request(method Method, request Request, completion ?PendingCompletion) Response {
	if method == .inlay_hint {
		return app.handle_inlay_hints(request)
	}
	if method == .document_highlight {
		return app.handle_document_highlight(request)
	}
	if plan := completion {
		response := app.finish_completion(request, plan)
		return app.enrich_position_response(method, request, response)
	}
	return app.operation_at_pos(method, request)
}

fn run_async_line_info_job(job LineInfoJob) {
	defer {
		job.snapshot.line_info_workers.done()
	}
	mut snap := job.snapshot
	trace := os.getenv('VLS_PERF_LOG') != ''
	started_ms := if trace { time.now().unix_milli() } else { i64(0) }
	resp := snap.finish_line_info_request(job.method, job.request, job.completion)
	mut update := ?InlayHintUpdate(none)
	if job.method == .inlay_hint {
		update = snap.inlay_hint_update(job.request)
	}
	mut flag := job.cancel
	flag.mutex.lock()
	was_cancelled := flag.cancelled
	if !was_cancelled {
		flag.completion = snap.last_compiler_completion
		flag.inlay_update = update
	}
	flag.finished = true
	flag.mutex.unlock()
	if was_cancelled {
		snap.write_error_response(make_cancelled_error_response(job.request.id))
		return
	}
	snap.write_response(resp)
	if trace {
		elapsed_ms := time.now().unix_milli() - started_ms
		snap.send_log_message('worker method=${job.method.str()} elapsed_ms=${elapsed_ms} ' +
			'id=${snap.current_request_raw_id}', 4)
	}
}

// cancel_and_join_line_info_workers cancels the in-flight async line-info
// workers and waits for them: a worker compiles against a cached overlay and
// writes through the session's transport, so the session must outlive every
// worker it scheduled. Only the request loop calls this; workers only flip
// their own flag bits.
fn (mut app App) cancel_and_join_line_info_workers() {
	for raw_id in app.line_info_cancels.keys() {
		mut f := app.line_info_cancels[raw_id] or { continue }
		f.cancel()
	}
	app.line_info_workers.wait()
}

fn (mut app App) purge_finished_line_info() {
	mut done := []string{}
	for raw_id in app.line_info_cancels.keys() {
		mut f := app.line_info_cancels[raw_id] or { continue }
		if f.is_finished() {
			done << raw_id
		}
	}
	for raw_id in done {
		mut f := app.line_info_cancels[raw_id] or { continue }
		// The worker answered through a private snapshot: merge the capability
		// findings it recorded back into the session before dropping the flag,
		// or later requests would repeat the same doomed probe or keep
		// dispatching workers for a compiler the worker already retired.
		if f.line_info_missing_reported() {
			app.line_info_mode = .missing
			app.line_info_unavailable = true
		}
		if f.v3_one_shot_unsupported_reported() {
			app.v3_one_shot_unsupported = true
		}
		// Once finished, the worker never writes the result again. Discard
		// completions that arrived after a newer edit or index refresh.
		if cached := f.completion {
			if cached.files_generation == app.open_files_generation
				&& cached.index_generation == app.index_generation {
				app.last_compiler_completion = cached
			}
		}
		if update := f.inlay_update {
			if update.files_generation == app.open_files_generation && update.uri in app.open_files {
				app.inlay_hint_cache[update.uri] = update.cached
				if memo := update.memo {
					// An index refresh can finish during the check. Keep the
					// original generation and TTL, and prefer a newer scan.
					if memo.at_ms > app.disk_fingerprint_memo[update.root].at_ms {
						app.disk_fingerprint_memo[update.root] = memo
					}
				}
			}
		}
		app.line_info_cancels.delete(raw_id)
		// The worker answered its request (cancelled or not): consume any
		// $/cancelRequest entry for it. The worker answers through its
		// snapshot, whose cancellation maps are private copies, so it cannot
		// consume the session's entry itself; without this a later request
		// reusing the id would look cancelled for a cancel aimed at the
		// answered one.
		app.cancelled_raw_ids.delete(raw_id)
		if raw_is_canonical_int(raw_id) {
			app.cancelled_requests.delete(raw_id_to_int(raw_id))
		}
	}
}

// The first query in a live session can probe the compiler on a worker too.
// The worker reports missing capabilities through its cancellation flag.
// A test capturing output in a private array needs the original writer.
fn (app &App) should_dispatch_async_line_info() bool {
	return app.line_info_mode != .missing && !app.capture_output
		&& (app.received_initialize || app.line_info_probe_done)
}

// max_async_line_info caps concurrent line-info workers. Past the cap the
// request runs synchronously instead: still correct, and it bounds thread
// pileup when many compiler runs hang at once.
const max_async_line_info_workers = 8

fn (mut app App) dispatch_async_line_info(method Method, request Request, completion ?PendingCompletion) {
	app.purge_finished_line_info()
	mut in_flight := 0
	for raw_id in app.line_info_cancels.keys() {
		mut f := app.line_info_cancels[raw_id] or { continue }
		if !f.is_finished() {
			in_flight++
		}
	}
	if in_flight >= max_async_line_info_workers {
		resp := app.finish_line_info_request(method, request, completion)
		app.write_response_or_cancelled(request.id, resp)
		return
	}
	flag := &CancelFlag{}
	app.line_info_cancels[app.current_request_raw_id] = flag
	// The worker shares the session's V3 query pool: resolve it here, on the
	// loop thread, so the snapshot carries the session's pool instead of
	// making one the session shutdown would never stop.
	app.v3_query_pool()
	mut snapshot := if method == .inlay_hint {
		app.inlay_hint_snapshot(flag)
	} else {
		app.line_info_snapshot(flag)
	}
	if method == .document_highlight {
		snapshot.ref_occurrences = app.ref_occurrences.clone()
	}
	app.line_info_workers.add(1)
	spawn run_async_line_info_job(LineInfoJob{
		snapshot:   snapshot
		method:     method
		request:    request
		cancel:     flag
		completion: completion
	})
}

// compiler_hover is the hover that the compiler's hv^ mode printed as `output`,
// with the documentation `doc` after it when the compiler did not include it.
fn compiler_hover(output string, doc string) ResponseResult {
	// Decode the Hover JSON emitted by the compiler's hv^ mode.
	hover_result := json2.decode[Hover](output) or { Hover{} }
	if hover_result.contents.value != '' {
		mut value := hover_result.contents.value
		// Augment with doc comment if the compiler didn't include one
		if doc != '' && !value.contains(doc) {
			value += '\n\n' + doc
		}
		return Hover{
			contents: MarkupContent{
				kind:  'markdown'
				value: value
			}
		}
	}
	if doc != '' {
		// Compiler returned no info but we found a vdoc comment
		return Hover{
			contents: MarkupContent{
				kind:  'markdown'
				value: doc
			}
		}
	}
	// Compiler returned no info and no vdoc comment — return null per LSP spec
	// so editors do not show empty hover popups.
	return ResponseResult('null')
}

fn (mut app App) run_v_line_info(method Method, path string, line_info string) ResponseResult {
	// Any completed line-info request tells the session whether this compiler
	// can answer, including the V3 and pooled paths that leave `line_info_mode`
	// at `.unknown`. The request loop uses this to start dispatching later
	// misses to workers instead of running every one of them synchronously.
	watch := time.new_stopwatch()
	defer {
		app.line_info_probe_done = true
		log('line-info: method=${method} path=${path} elapsed_ms=${watch.elapsed().milliseconds()}')
	}
	// Convert URI to local file path
	real_path := uri_to_path(path)
	log('real_path=${real_path}, method=${method}')

	// A read flushes the debounce: the slow check runs now, so the overlay this
	// answer is read against is the one the pause was going to publish anyway.
	app.rush_pending_diagnostics(path)

	// Ask on the shared program copy first, then try a one-shot lookup.
	if served := app.v3_line_info(method, path, real_path, line_info) {
		return served
	}

	return app.run_v_line_info_once(method, path, line_info, compilation_work_dir(normalize_overlay_path(real_path)))
}

// PooledLineInfo is the answer of the shared diagnostics-server pool to one
// `-line-info` question, with the copy of the program it comes from.
struct PooledLineInfo {
	output  string
	overlay CompilationOverlay
}

// run_v_line_info_pooled answers from the shared diagnostics-server pool,
// which checks the same copy of the program the diagnostics slow path checks
// (see ProgramCopy): a warm server answers in a fraction of the time a
// compiler process of its own takes to start. None means the pool has no
// answer, and the caller falls back to that one-shot process. The pool never
// changes how the session drives the compiler: a retired (.missing) session
// keeps its one-shot path, so the mode probes there still run.
fn (mut app App) run_v_line_info_pooled(method Method, path string, line_info string) ?PooledLineInfo {
	if app.line_info_mode == .missing {
		return none
	}
	exe := resolve_diagnostics_server_exe() or { return none }
	real_path := uri_to_path(path)
	program_dir := app.program_root(real_path)
	mut pool := app.v3_query_pool()
	if !pool.begin_operation() {
		return none
	}
	defer {
		pool.end_operation()
	}
	mut program := pool.program_copy(program_dir)
	program.mutex.lock()
	defer {
		program.mutex.unlock()
	}
	app.prepare_program_copy(mut pool, mut program, real_path, program_dir) or {
		log('no pooled copy of ${program_dir}: ${err}')
		return none
	}
	app.v3_sync_open_files(mut program.project) or {
		log('no pooled copy of ${program_dir}: ${err}')
		return none
	}
	content := app.open_files[path] or { os.read_file(real_path) or { return none } }
	copy_path := program.project.write(normalize_overlay_path(real_path), content) or {
		log('no pooled copy of ${program_dir}: ${err}')
		return none
	}
	project := program.project
	// A test file is a program of its own, which V builds with the files of
	// its module: the program of the directory leaves it out.
	target := if copy_path.ends_with('_test.v') { copy_path } else { '.' }
	// The command line of the checks of the diagnostics (see
	// build_v_check_args_multifile), whose servers answer the questions too.
	is_library := target == '.' && !app.is_program_dir(project.overlay.source_work_dir)
	args := build_v_check_args(target, is_library)
	mut servers := app.v3_query_pool()
	result := servers.query_cancelled(exe, args, project.overlay.temp_work_dir,
		'${copy_path}:${line_info}', app.line_info_cancel_fn()) or {
		return none
	}
	if result.exit_code != 0 {
		return none
	}
	output := normalize_v_line_info_output(result.output, method)
	if output == '' {
		return none
	}
	return PooledLineInfo{
		output:  output
		overlay: project.overlay
	}
}

// run_v_line_info_once answers from a compiler process of its own, which checks
// the program from `work_dir`.
fn (mut app App) run_v_line_info_once(method Method, path string, line_info string, work_dir string) ResponseResult {
	// Reuse a definitive refusal for the rest of the session. References and
	// rename can issue many serial definition lookups in one request.
	if app.line_info_unavailable {
		return app.line_info_unavailable_result(method, path, line_info)
	}
	real_path := uri_to_path(path)
	// A warm shared server answers from the copy of the program it already
	// checks, without the overlay and the compiler process of its own below.
	if pooled := app.run_v_line_info_pooled(method, path, line_info) {
		return app.line_info_result(method, path, line_info, pooled.output, true,
			pooled.overlay.temp_root, pooled.overlay, pooled.overlay.temp_work_dir)
	}
	mut working_dir := os.dir(real_path)
	mut file_to_check := real_path
	mut compile_target := real_path
	mut temp_project_dir := ''
	mut use_multifile := false
	mut singlefile_tmppath := ''
	mut overlay := CompilationOverlay{}

	log('COMPILER OVERLAY for method=${method}, open files=${app.open_files.len}')
	if should_use_compilation_overlay(real_path, app.open_files.len) {
		overlay = app.prepare_line_info_overlay(real_path, work_dir) or {
			log('Failed to prepare compilation overlay: ${err}')
			CompilationOverlay{}
		}
		if overlay.temp_root != '' {
			temp_project_dir = overlay.temp_root
			file_to_check = overlay.temp_source_file
			compile_target = overlay.temp_work_dir
			use_multifile = true
			log('temp_project_dir=${temp_project_dir}, file_to_check=${file_to_check}, compile_target=${compile_target}')
		}
	}

	if !use_multifile {
		if method == .definition || method == .declaration || method == .type_definition
			|| method == .implementation {
			log('Using single file compilation from disk')
			file_to_check = real_path
			compile_target = real_path
		} else {
			log('SINGLEFILE method=${method}')
			singlefile_tmppath = make_singlefile_temp_path(app.temp_dir, real_path, 'lineinfo')
			log('WRITING FILE ${time.now()} to temp path ${singlefile_tmppath}')
			// Overlay the requested document's open buffer, never a global
			// "last touched" field, so a request for one URI can't compile the
			// buffer of another (P1-02). Fall back to this exact file on disk, or
			// empty — never to another document's content.
			request_content := app.open_files[path] or { os.read_file(real_path) or { '' } }
			mut wrote_temp := true
			os.write_file(singlefile_tmppath, request_content) or {
				wrote_temp = false
				log('Failed to write temp file ${singlefile_tmppath}: ${err}')
				// Fall back to reading from disk instead of crashing.
				file_to_check = real_path
				compile_target = real_path
				use_multifile = false
			}
			if wrote_temp {
				file_to_check = singlefile_tmppath
				compile_target = singlefile_tmppath
			}
		}
	}

	log('running v.exe line info!')
	log('file_to_check=${file_to_check}, compile_target=${compile_target}, working_dir=${working_dir}')
	mut cmd_args := []string{}

	if use_multifile {
		// The file as the compiler, run from the work directory, reaches it.
		rel_file := overlay_relative_path(file_to_check, compile_target) or {
			os.file_name(file_to_check)
		}
		cmd_args = build_v_line_info_args_multifile(rel_file, line_info)
		log('MULTIFILE CMD compile_target=${compile_target}: v ${cmd_args.join(' ')}')
	} else {
		cmd_args = build_v_line_info_args_single(file_to_check, line_info, compile_target)
		log('SINGLEFILE CMD: v ${cmd_args.join(' ')}')
	}

	exec_dir := if use_multifile { compile_target } else { working_dir }
	mut x := run_v_argv_cancellable(cmd_args, exec_dir, app.line_info_cancel)
	mut output := normalize_v_line_info_output(x.output, method)
	if compiler_reports_missing_compat_compiler(x.output) && app.line_info_mode == .unknown {
		// The launcher cannot reach a checker and stops there, so retrying
		// (here or on later requests) only burns another compile. Retire
		// compiler-backed lookups for the session; index-backed answers and
		// source fallbacks take over from here.
		log('no checker for -line-info; falling back to the index')
		app.line_info_mode = .missing
		app.line_info_unavailable = true
		if mut flag := app.line_info_cancel {
			flag.record_line_info_missing()
		}
		app.report_missing_compatibility_compiler()
		if !app.overlay_is_shared(temp_project_dir) {
			cleanup_compilation_temp(temp_project_dir, singlefile_tmppath)
		}
		return app.line_info_unavailable_result(method, path, line_info)
	}
	if (compiler_rejects_line_info(x.output) && compiler_refused_and_stopped(x.output)) || compiler_lacks_compatibility_compiler(x.output) {
		// The invocation refused the options and did nothing else, so nothing
		// here can answer and the single-file retry below would be refused for
		// the same reason. An empty payload alone is not evidence: on a launcher
		// that recovers by itself it is just a lookup that found nothing, and
		// retiring the lookups over one of those would cost the session every
		// compiler-backed hover, signature, and receiver definition.
		log('no compiler serves -line-info; falling back to the index')
		app.line_info_mode = .missing
		app.line_info_unavailable = true
		if mut flag := app.line_info_cancel {
			flag.record_line_info_missing()
		}
		app.report_missing_compatibility_compiler()
		if !app.overlay_is_shared(temp_project_dir) {
			cleanup_compilation_temp(temp_project_dir, singlefile_tmppath)
		}
		return app.line_info_unavailable_result(method, path, line_info)
	}
	if app.line_info_mode == .unknown {
		app.line_info_mode = .direct
	}
	if (method == .definition || method == .declaration || method == .type_definition
		|| method == .implementation) && use_multifile
		&& (x.exit_code != 0 || output == '') {
		if temp_project_dir != '' {
			if app.overlay_is_shared(temp_project_dir) {
				app.drop_overlay_temp_root(temp_project_dir)
			} else {
				os.rmdir_all(temp_project_dir) or { log('Failed to clean up temp project dir: ${err}') }
			}
			temp_project_dir = ''
		}
		file_to_check = real_path
		compile_target = real_path
		cmd_fallback := build_v_line_info_args_single(file_to_check, line_info, compile_target)
		log('cmd_fallback=v ${cmd_fallback.join(' ')}')
		x = run_v_argv_cancellable(cmd_fallback, working_dir, app.line_info_cancel)
		output = normalize_v_line_info_output(x.output, method)
		log('Fallback RUN RES ${x}')
	}

	if !app.overlay_is_shared(temp_project_dir) {
		cleanup_compilation_temp(temp_project_dir, singlefile_tmppath)
	}

	log('RUN RES ${x}')
	return app.line_info_result(method, path, line_info, output, use_multifile, temp_project_dir,
		overlay, compile_target)
}

// line_info_result turns what the compiler printed into the answer the client
// expects. Both the one-shot process and the persistent compiler end here, so
// the two paths cannot drift apart.
fn (mut app App) line_info_result(method Method, path string, line_info string, output string, use_multifile bool, temp_project_dir string, overlay CompilationOverlay, compile_target string) ResponseResult {
	// Default to JSON null so any unhandled method branch produces a valid LSP response.
	mut result := ResponseResult('null')
	match method {
		.completion {
			result_tmp := json2.decode[JsonVarAC](output) or { JsonVarAC{} }
			result = without_operator_completions(result_tmp.details)
		}
		.signature_help {
			sig := json2.decode[SignatureHelp](output) or { SignatureHelp{} }
			// Return null when the compiler found no active signature so editors do not show
			// empty signature popups (LSP spec: SignatureHelp | null).
			if sig.signatures.len == 0 {
				result = 'null'
			} else {
				result = sig
			}
		}
		.hover {
			// Extract vdoc comment via cross-file search as a fallback when the
			// compiler does not provide documentation.
			result = compiler_hover(output, app.hover_doc_comment(path, line_info))
		}
		.inlay_hint {
			// Positions from the compiler's ih^ mode are 0-based lines and byte
			// columns of the checked buffer; convert them to the client encoding.
			// No JSON line (e.g. a syntax error) leaves the result as null.
			if output != '' {
				if decoded := json2.decode[CompilerInlayHints](output) {
					file_lines := (app.open_files[path] or {
						os.read_file(uri_to_path(path)) or { '' }
					}).split('\n')
					mut hints := []InlayHint{cap: decoded.inlay_hints.len}
					for h in decoded.inlay_hints {
						if h.line < 0 || h.line >= file_lines.len {
							continue
						}
						hints << InlayHint{
							position: Position{
								line: h.line
								char: byte_to_encoded_col(file_lines[h.line].trim_right('\r'),
									h.col, app.position_encoding)
							}
							label:    h.label
							kind:     h.kind
							tooltip:  if h.tooltip == '' { none } else { h.tooltip }
						}
					}
					result = hints
				}
			}
		}
		.definition, .declaration, .type_definition, .implementation {
			// file.v:line:col => Location
			fields := output.split(':')
			if fields.len < 3 || output == '' {
				// No definition found — return null so the client does not navigate anywhere.
				result = 'null'
			} else {
				line_nr := fields[fields.len - 2].int() - 1
				col := fields[fields.len - 1].int()
				mut uri_path := os.to_slash(fields[..fields.len - 2].join(':'))
				if use_multifile && temp_project_dir != '' {
					uri_path = source_path_from_overlay(uri_path, overlay, compile_target)
					log('MAPPED TO uri_path=${uri_path}')
				}
				// Build a proper percent-encoded DocumentUri so paths containing
				// spaces, `#`, `%`, or Unicode are valid and match the client's URI
				// keys (P0-10). The compiler reports a byte column; convert it to
				// the client's encoding using the target file's line (P0-01).
				result = app.compiler_location(uri_path, line_nr, col)
			}
		}
		else {}
	}

	return result
}

// compiler_location maps a compiler-reported filesystem path back to the
// original URI of an equivalent open document before converting its byte
// column. This keeps both the URI spelling and position based on the
// authoritative unsaved buffer.
fn (app &App) compiler_location(path string, line int, byte_col int) Location {
	target_uri := index_uri_for_path(path, app.open_index_uris_by_path())
	client_col := app.byte_col_to_client_col(target_uri, line, byte_col)
	return Location{
		uri:   target_uri
		range: LSPRange{
			start: Position{
				line: line
				char: client_col
			}
			end:   Position{
				line: line
				char: client_col
			}
		}
	}
}
