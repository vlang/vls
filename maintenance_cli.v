// Use of this source code is governed by the GPL license in the LICENSE file.
module main

import json2
import net.http
import os
import semver
import time

const maintenance_release_api = 'https://api.github.com/repos/vlang/vls/releases/latest'
const maintenance_releases_page = 'https://github.com/vlang/vls/releases'

struct MaintenanceResult {
	output string
	status int
}

struct MaintenanceInitReport {
	path    string
	created bool
}

struct MaintenanceCacheReport {
	directory string
	removed   int
	skipped   int
	bytes     u64
}

struct MaintenanceCachesReport {
	diagnostics  MaintenanceCacheReport
	source_index MaintenanceCacheReport
}

struct MaintenanceDoctorReport {
	vls_version                  string
	executable                   string
	platform                     string
	project_root                 string
	config_path                  string
	config_exists                bool
	config_valid                 bool
	compiler_path                string
	compiler_available           bool
	compiler_version             string
	cache_directory              string
	cache_files                  int
	cache_bytes                  u64
	source_index_cache_enabled   bool
	source_index_cache_directory string
	source_index_cache_files     int
	source_index_cache_bytes     u64
	log_path                     string
	logging_enabled              bool
	defines                      []string
	ownership                    bool
	inlay_hints                  bool
	diagnostics                  bool
	configuration_source         string
	issues                       []string
}

struct MaintenanceRelease {
	tag_name   string
	html_url   string
	draft      bool
	prerelease bool
}

struct MaintenanceUpdateReport {
	current_version string
	latest_version  string
	status          string
	url             string
}

// Called before the LSP transport opens. Unknown arguments fall through to
// existing VLS commands; recognized commands always terminate with an exit code.
fn run_maintenance_command(args []string) ?int {
	if args.len < 2 || args[1] !in ['init', 'doctor', 'clear-cache', 'check-updates'] {
		return none
	}
	result := maintenance_dispatch(args) or {
		eprintln('vls: ' + err.msg())
		return 1
	}
	println(result.output)
	return result.status
}

fn maintenance_dispatch(args []string) !MaintenanceResult {
	command := args[1]
	mut directory := ''
	mut json_output := false
	for arg in args[2..] {
		if arg == '--json' {
			json_output = true
		} else if arg in ['--help', '-h'] {
			return MaintenanceResult{ output: maintenance_usage(command) }
		} else if !arg.starts_with('-') && directory == '' && command in ['init', 'doctor'] {
			directory = arg
		} else {
			return error('unexpected argument "' + arg + '". ' + maintenance_usage(command))
		}
	}
	if directory == '' {
		directory = os.getwd()
	}
	match command {
		'init' {
			report := maintenance_init_project(directory)!
			message := if report.created { 'Created ' } else { 'Already exists; kept ' }
			return MaintenanceResult{
				output: if json_output { json2.encode(report) } else { message + report.path }
			}
		}
		'doctor' {
			report := maintenance_doctor(directory)!
			return MaintenanceResult{
				output: if json_output {
					json2.encode(report)
				} else {
					maintenance_doctor_text(report)
				}
				status: if report.issues.len == 0 { 0 } else { 1 }
			}
		}
		'clear-cache' {
			report := maintenance_clear_all_caches(diag_cache_base_dir(), source_index_cache_base_dir())!
			return MaintenanceResult{
				output: if json_output {
					json2.encode(report)
				} else {
					maintenance_caches_text(report)
				}
			}
		}
		'check-updates' {
			response := http.fetch(
				url:            maintenance_release_api
				user_agent:     'vls/' + vls_version
				read_timeout:   10 * time.second
				write_timeout:  10 * time.second
				max_retries:    0
				allow_redirect: false
			) or { return error('could not check releases: ' + err.msg()) }
			report := maintenance_update_report(vls_version, response.status_code, response.body)!
			return MaintenanceResult{
				output: if json_output {
					json2.encode(report)
				} else {
					maintenance_update_text(report)
				}
			}
		}
		else {
			return error('unknown maintenance command')
		}
	}
}

fn maintenance_usage(command string) string {
	return match command {
		'init' { 'Usage: vls init [directory] [--json]' }
		'doctor' { 'Usage: vls doctor [directory] [--json]' }
		'clear-cache' { 'Usage: vls clear-cache [--json]' }
		'check-updates' { 'Usage: vls check-updates [--json]' }
		else { 'Commands: init, doctor, clear-cache, check-updates' }
	}
}

fn maintenance_project_root(directory string) !string {
	if directory == '' || !os.is_dir(directory) {
		return error('project directory does not exist: ' + directory)
	}
	return project_root_for_dir(os.real_path(directory))
}

fn maintenance_init_project(directory string) !MaintenanceInitReport {
	root := maintenance_project_root(directory)!
	path := os.join_path(root, vls_config_file_name)
	// An existing path, including a dangling symlink, is never replaced.
	if os.exists(path) || os.is_link(path) {
		return MaintenanceInitReport{ path: path }
	}
	template := '{\n' +
		'  "$schema": "https://raw.githubusercontent.com/vlang/vls/master/vls.schema.json",\n' +
		'  "defines": [],\n' +
		'  "diagnostics": true,\n' +
		'  "inlayHints": true,\n' +
		'  "ownership": false\n' +
		'}\n'
	os.write_file(path, template)!
	return MaintenanceInitReport{ path: path, created: true }
}

// Never recursively remove a directory: VLS_DIAG_CACHE_DIR can point at a
// shared directory. A matching name and the VLS cache envelope are both needed.
fn maintenance_owned_cache_file(path string) bool {
	name := os.file_name(path)
	if !name.starts_with('prog_') || !name.ends_with('.json') || name.len <= 10
		|| os.is_link(path) || !os.is_file(path) {
		return false
	}
	hash := name[5..name.len - 5]
	if hash.len > 16 || !hash.bytes().all(it.is_hex_digit()) {
		return false
	}
	info := os.stat(path) or { return false }
	if info.size > diag_disk_cache_max_bytes {
		return false
	}
	raw := os.read_file(path) or { return false }
	stored := json2.decode[DiagDiskCache](raw) or { return false }
	return stored.version > 0 && stored.compiler != '' && stored.state.fingerprint != ''
}

fn maintenance_clear_cache(directory string) !MaintenanceCacheReport {
	return maintenance_clear_cache_where(directory, maintenance_owned_cache_file)!
}

fn maintenance_clear_all_caches(diagnostics_directory string, source_index_directory string) !MaintenanceCachesReport {
	// Refuse invalid directory roots before either cache family is changed.
	maintenance_validate_cache_directory(diagnostics_directory)!
	maintenance_validate_cache_directory(source_index_directory)!
	return MaintenanceCachesReport{
		diagnostics:  maintenance_clear_cache(diagnostics_directory)!
		source_index: maintenance_clear_cache_where(source_index_directory, source_index_cache_file_is_owned)!
	}
}

fn maintenance_validate_cache_directory(directory string) ! {
	if os.is_link(directory) {
		return error('cache directory is a symlink; no files removed: ' + directory)
	}
	if os.exists(directory) && !os.is_dir(directory) {
		return error('cache path is not a directory: ' + directory)
	}
}

// Both cache families use their own ownership validator. Neither a shared
// cache directory nor an unrelated file may be removed wholesale.
fn maintenance_clear_cache_where(directory string, owns fn (string) bool) !MaintenanceCacheReport {
	maintenance_validate_cache_directory(directory)!
	if !os.exists(directory) { return MaintenanceCacheReport{ directory: directory } }
	mut removed := 0
	mut skipped := 0
	mut bytes := u64(0)
	for name in os.ls(directory)! {
		path := os.join_path(directory, name)
		if os.is_link(path) || !os.is_file(path) || !owns(path) {
			skipped++
			continue
		}
		info := os.stat(path)!
		os.rm(path)!
		removed++
		bytes += info.size
	}
	return MaintenanceCacheReport{
		directory: directory
		removed:   removed
		skipped:   skipped
		bytes:     bytes
	}
}

fn maintenance_cache_usage(directory string, owns fn (string) bool) (int, u64) {
	if !os.is_dir(directory) || os.is_link(directory) { return 0, 0 }
	mut files := 0
	mut bytes := u64(0)
	for name in os.ls(directory) or { []string{} } {
		path := os.join_path(directory, name)
		if os.is_link(path) || !os.is_file(path) || !owns(path) { continue }
		info := os.stat(path) or { continue }
		files++
		bytes += info.size
	}
	return files, bytes
}

fn maintenance_caches_text(report MaintenanceCachesReport) string {
	mut lines := []string{}
	for kind, cache in {
		'diagnostic':   report.diagnostics
		'source-index': report.source_index
	} {
		lines << 'Removed ' + cache.removed.str() + ' VLS ' + kind + ' cache files (' +
			cache.bytes.str() + ' bytes) from ' + cache.directory + '.'
		lines << 'Skipped ' + cache.skipped.str() + ' other entries in that cache directory.'
	}
	lines << 'Restart running VLS sessions to discard their in-memory caches.'
	return lines.join('\n')
}

fn maintenance_doctor(directory string) !MaintenanceDoctorReport {
	root := maintenance_project_root(directory)!
	config_path := os.join_path(root, vls_config_file_name)
	config_exists := os.exists(config_path) || os.is_link(config_path)
	mut config_valid := true
	mut issues := []string{}
	mut project_file := VlsProjectFile{}
	if config_exists {
		raw := os.read_file(config_path) or {
			config_valid = false
			issues << 'Cannot read project configuration: ' + err.msg()
			''
		}
		if config_valid {
			project_file = json2.decode[VlsProjectFile](raw) or {
				config_valid = false
				issues << 'Invalid project configuration: ' + err.msg()
				VlsProjectFile{}
			}
		}
	}
	config := merge_config_tiers(EditorSettings{}, project_file, env_defines())
	compiler := resolve_v_compiler_exe()
	available := compiler_is_available()
	mut version := ''
	if available {
		result := run_v_argv(['version'], '')
		if result.exit_code == 0 {
			version = result.output.trim_space()
		} else {
			issues << 'Compiler version probe failed (exit ' + result.exit_code.str() + '): ' +
				result.output.trim_space()
		}
	} else {
		issues << 'V compiler not found; install V or set VLS_V_COMMAND to its executable.'
	}
	cache := diag_cache_base_dir()
	cache_files, cache_bytes := maintenance_cache_usage(cache, maintenance_owned_cache_file)
	index_cache_enabled := source_index_cache_enabled()
	index_cache := source_index_cache_base_dir()
	index_cache_files, index_cache_bytes := maintenance_cache_usage(index_cache, source_index_cache_file_is_owned)
	if index_cache_enabled {
		maintenance_validate_cache_directory(index_cache) or {
			issues << 'Invalid source-index cache location: ' + err.msg()
		}
	}
	return MaintenanceDoctorReport{
		vls_version:                  vls_version
		executable:                   os.executable()
		platform:                     os.user_os()
		project_root:                 root
		config_path:                  config_path
		config_exists:                config_exists
		config_valid:                 config_valid
		compiler_path:                compiler
		compiler_available:           available
		compiler_version:             version
		cache_directory:              cache
		cache_files:                  cache_files
		cache_bytes:                  cache_bytes
		source_index_cache_enabled:   index_cache_enabled
		source_index_cache_directory: index_cache
		source_index_cache_files:     index_cache_files
		source_index_cache_bytes:     index_cache_bytes
		log_path:                     current_log_file_path()
		logging_enabled:              logging_is_enabled()
		defines:                      config.defines
		ownership:                    ownership_enabled(config)
		inlay_hints:                  config.inlay_hints or { true }
		diagnostics:                  config.diagnostics or { true }
		configuration_source:         'project + environment; editor settings are available only in an editor session'
		issues:                       issues
	}
}

fn maintenance_doctor_text(report MaintenanceDoctorReport) string {
	index_status := if report.source_index_cache_enabled {
		'enabled via VLS_INDEX_CACHE_DIR'
	} else {
		'disabled; set VLS_INDEX_CACHE_DIR to opt in'
	}
	mut lines := [
		'VLS doctor',
		'  VLS: ' + report.vls_version + ' (' + report.platform + ')',
		'  Executable: ' + report.executable,
		'  V compiler: ' + report.compiler_path,
		'  Compiler version: ' + report.compiler_version,
		'  Project: ' + report.project_root,
		'  Configuration: ' + report.config_path + if report.config_exists {
			''
		} else {
			' (defaults; no file)'
		},
		'  Defines: ' + report.defines.join(' '),
		'  Ownership: ' + report.ownership.str(),
		'  Diagnostics: ' + report.diagnostics.str(),
		'  Inlay hints: ' + report.inlay_hints.str(),
		'  Diagnostic cache: ' + report.cache_directory + ' (' + report.cache_files.str() + ' files, ' +
			report.cache_bytes.str() + ' bytes)',
		'  Source-index cache: ' + report.source_index_cache_directory + ' (' + index_status + '; ' +
			report.source_index_cache_files.str() + ' verified files, ' + report.source_index_cache_bytes.str() + ' bytes)',
		'  Logging: ' + report.logging_enabled.str() + ' (' + report.log_path + ')',
		'  Settings scope: ' + report.configuration_source,
	]
	if report.issues.len == 0 {
		lines << 'No environment problems found.'
	} else {
		lines << 'Problems:'
		for issue in report.issues {
			lines << '  - ' + issue
		}
	}
	return lines.join('\n')
}

fn maintenance_update_report(current string, status_code int, body string) !MaintenanceUpdateReport {
	if status_code == 404 {
		return MaintenanceUpdateReport{
			current_version: current
			status:          'no_release'
			url:             maintenance_releases_page
		}
	}
	if status_code != 200 {
		return error('GitHub release API returned HTTP ' + status_code.str() +
			'; check ' + maintenance_releases_page)
	}
	release := json2.decode[MaintenanceRelease](body)!
	if release.draft || release.prerelease {
		return error('latest-release response did not describe a stable published release')
	}
	remote_text := release.tag_name.trim_string_left('v')
	local_version := semver.from(current)!
	remote_version := semver.from(remote_text)!
	status := if local_version < remote_version {
		'update_available'
	} else if remote_version < local_version {
		'local_ahead'
	} else {
		'up_to_date'
	}
	return MaintenanceUpdateReport{
		current_version: current
		latest_version:  remote_text
		status:          status
		url:             if release.html_url.starts_with(maintenance_releases_page + '/') {
			release.html_url
		} else {
			maintenance_releases_page
		}
	}
}

fn maintenance_update_text(report MaintenanceUpdateReport) string {
	message := match report.status {
		'update_available' {
			'VLS ' + report.latest_version + ' is available (installed: ' +
				report.current_version + ').'
		}
		'local_ahead' {
			'Installed VLS ' + report.current_version + ' is newer than the latest release ' +
				report.latest_version + '.'
		}
		'up_to_date' { 'VLS ' + report.current_version + ' matches the latest stable release.' }
		else {
			'No stable VLS release is published; installed version: ' + report.current_version + '.'
		}
	}
	return message + '\n' + report.url +
		'\nThis compares release versions; source commits after a release are not compared.'
}
