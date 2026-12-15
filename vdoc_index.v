// Copyright (c) 2026 Alexander Medvednikov. All rights reserved.
// Use of this source code is governed by a GPL license that can be found in the LICENSE file.
module main

import json2
import os
import sync
import time

// VDocIndex integration reads an explicitly configured JSON export, or invokes
// an executable explicitly enabled by editor settings/the environment. Exports
// carry module/name/recv/kind/signature/snippet/deprecated/source metadata.
struct VDocIndexOptions {
	enable       bool
	path         string
	replace      bool
	packages     bool = true
	executable   string
	max_age_days int
	package_dirs []string
	timeout_ms   int
}

struct VDocIndexEntry {
	module_name string
	name        string
	receiver    string
	kind        string
	signature   string
	snippet     string
	deprecated  string
	origin      string
	version     string
	source_path string
}

struct VDocIndexFile {
	entries    map[string][]VDocIndexEntry
	signature  string
	checked_ms i64
	read_ms    i64
}

struct VDocIndexProject {
	options ?VDocIndexOptions
	at_ms   i64
}

// Workers share this pointer, while the immutable snapshots returned from the
// cache remain valid when a later request replaces or evicts an entry.
struct VDocIndexCache {
mut:
	mu          &sync.Mutex     = sync.new_mutex()
	workers     &sync.WaitGroup = sync.new_waitgroup()
	editor      ?VDocIndexOptions
	files       map[string]VDocIndexFile
	projects    map[string]VDocIndexProject
	jobs        map[string]VDocIndexJob
	generation  u64
	stopping    bool
	active_jobs int
}

struct VDocIndexTarget {
	module_name string
	name        string
	receiver    string
	kind        string
	source_path string
}

const vdocindex_max_bytes = 16 * 1024 * 1024
const vdocindex_max_entries = 50_000
const vdocindex_file_limit = 2
const vdocindex_project_limit = 16
const vdocindex_check_ms = 250
const vdocindex_refresh_ms = 10_000

fn vdocindex_json_string(object map[string]json2.Any, key string) string {
	value := object[key] or { return '' }
	if value is string { return value }
	return ''
}

fn vdocindex_json_bool(object map[string]json2.Any, key string, fallback bool) bool {
	value := object[key] or { return fallback }
	if value is bool { return value }
	return fallback
}

fn vdocindex_json_int(object map[string]json2.Any, key string, upper int) int {
	value := object[key] or { return 0 }
	if value is int || value is i64 {
		number := value.i64()
		if number >= 0 && number <= upper { return int(number) }
	}
	if value is f64 {
		if value >= 0 && value <= f64(upper) && value == f64(int(value)) { return int(value) }
	}
	return 0
}

fn vdocindex_json_strings(object map[string]json2.Any, key string) []string {
	mut result := []string{}
	value := object[key] or { return result }
	if value is []json2.Any {
		for item in value {
			if item is string {
				if item.trim_space() != '' && result.len < 32 { result << item.trim_space() }
			}
		}
	}
	return result
}

// Configuration snapshots accept the same direct, sectioned and initialization
// wrappers as the other VLS settings. Missing editor settings reveal the lower
// project/environment tier; an explicit enable:false overrides those tiers.
fn vdocindex_settings(raw string) ?VDocIndexOptions {
	value := json2.decode_standard[json2.Any](raw) or { return none }
	if value !is map[string]json2.Any { return none }
	mut object := value as map[string]json2.Any
	for _ in 0 .. 4 {
		if 'vdocindex' in object { break }
		mut unwrapped := false
		for key in ['initializationOptions', 'settings', 'vls'] {
			if nested := object[key] {
				if nested is map[string]json2.Any {
					object = nested.clone()
					unwrapped = true
					break
				}
			}
		}
		if !unwrapped { return none }
	}
	section := object['vdocindex'] or { return none }
	if section !is map[string]json2.Any { return VDocIndexOptions{} }
	options := section as map[string]json2.Any
	return VDocIndexOptions{
		enable:       vdocindex_json_bool(options, 'enable', false)
		path:         vdocindex_json_string(options, 'path').trim_space()
		replace:      vdocindex_json_bool(options, 'replace', false)
		packages:     vdocindex_json_bool(options, 'packages', true)
		executable:   vdocindex_json_string(options, 'executable').trim_space()
		max_age_days: vdocindex_json_int(options, 'max_age_days', 36_500)
		package_dirs: vdocindex_json_strings(options, 'package_dirs')
		timeout_ms:   vdocindex_json_int(options, 'timeout_ms', 300_000)
	}
}

fn (mut app App) apply_vdocindex_settings(raw string) {
	mut cache := app.vdoc_index
	cache.mu.lock()
	defer { cache.mu.unlock() }
	cache.editor = vdocindex_settings(raw)
	cache.projects = map[string]VDocIndexProject{}
	cache.generation++
	cache.jobs = map[string]VDocIndexJob{}
}

fn vdocindex_resolved_options(options VDocIndexOptions, root string) VDocIndexOptions {
	if !options.enable || (options.path == '' && options.executable == '') {
		return VDocIndexOptions{}
	}
	path := if options.path != '' { vdocindex_resolve_path(options.path, root) } else { '' }
	executable := if options.executable.contains('/') || options.executable.contains('\\') {
		vdocindex_resolve_path(options.executable, root)
	} else {
		options.executable
	}
	mut directories := []string{}
	for directory in options.package_dirs {
		resolved := vdocindex_resolve_path(directory, root)
		if resolved !in directories { directories << resolved }
	}
	return VDocIndexOptions{ ...options, path: path, executable: executable, package_dirs: directories }
}

fn vdocindex_resolve_path(path string, root string) string {
	expanded := if path.starts_with('~/') || path.starts_with('~\\') {
		os.join_path(os.home_dir(), path[2..])
	} else {
		path
	}
	return normalize_overlay_path(if os.is_abs_path(expanded) {
		expanded
	} else {
		os.join_path(root, expanded)
	})
}

fn (mut cache VDocIndexCache) options_for(root string, now_ms i64) VDocIndexOptions {
	cache.mu.lock()
	defer { cache.mu.unlock() }
	if editor := cache.editor { return vdocindex_resolved_options(editor, root) }
	mut project := cache.projects[root] or { VDocIndexProject{ at_ms: -1 } }
	if project.at_ms < 0 || now_ms - project.at_ms >= 1_000 {
		raw := vdocindex_read_bounded(os.join_path(root, vls_config_file_name), 128 * 1024) or { '' }
		project = VDocIndexProject{ options: vdocindex_settings(raw), at_ms: now_ms }
		if root !in cache.projects && cache.projects.len >= vdocindex_project_limit {
			mut oldest_key := ''
			mut oldest_ms := i64(9223372036854775807)
			for key, entry in cache.projects {
				if entry.at_ms < oldest_ms {
					oldest_key = key
					oldest_ms = entry.at_ms
				}
			}
			cache.projects.delete(oldest_key)
		}
		cache.projects[root] = project
	}
	executable := os.getenv('VLS_VDOCINDEX_EXECUTABLE').trim_space()
	if options := project.options {
		// Repository configuration cannot opt the editor into running a program.
		// Only a separately configured environment value can authorize this mode.
		return vdocindex_resolved_options(VDocIndexOptions{ ...options, executable: executable }, root)
	}
	path := os.getenv('VLS_VDOCINDEX_PATH').trim_space()
	return vdocindex_resolved_options(VDocIndexOptions{ enable: path != '' || executable != '', path: path, executable: executable }, root)
}

fn vdocindex_file_signature(path string, limit int) string {
	info := os.stat(path) or { return '' }
	if info.get_filetype() != .regular || info.size > u64(limit) { return '' }
	return '${info.inode}:${info.size}:${info.mtime}'
}

fn vdocindex_read_bounded(path string, limit int) ?string {
	info := os.stat(path) or { return none }
	if info.get_filetype() != .regular || info.size > u64(limit) { return none }
	mut file := os.open(path) or { return none }
	defer { file.close() }
	// Read one byte beyond the observed size so concurrent growth is rejected.
	raw := file.read_bytes(int(info.size) + 1).bytestr()
	if raw.len != int(info.size) { return none }
	return raw
}

fn vdocindex_receiver(value string) string {
	mut receiver := value.trim_space()
	if receiver.starts_with('(') && receiver.ends_with(')') {
		receiver = receiver[1..receiver.len - 1].trim_space()
	}
	if receiver.contains(' ') { receiver = receiver.fields().last() }
	return normalize_receiver_type(receiver).all_after_last('.')
}

fn vdocindex_entries(raw string) map[string][]VDocIndexEntry {
	return vdocindex_parse_entries(raw) or { map[string][]VDocIndexEntry{} }
}

fn vdocindex_parse_entries(raw string) ?map[string][]VDocIndexEntry {
	mut entries := map[string][]VDocIndexEntry{}
	decoded := json2.decode_standard[json2.Any](raw) or { return none }
	if decoded !is []json2.Any { return none }
	items := decoded as []json2.Any
	if items.len > vdocindex_max_entries { return none }
	for item in items {
		if item !is map[string]json2.Any { continue }
		object := item as map[string]json2.Any
		entry := VDocIndexEntry{
			module_name: vdocindex_json_string(object, 'module')
			name:        vdocindex_json_string(object, 'name')
			receiver:    vdocindex_receiver(vdocindex_json_string(object, 'recv'))
			kind:        vdocindex_json_string(object, 'kind')
			signature:   vdocindex_json_string(object, 'signature')
			snippet:     vdocindex_json_string(object, 'snippet')
			deprecated:  vdocindex_json_string(object, 'deprecated')
			origin:      vdocindex_json_string(object, 'origin')
			version:     vdocindex_json_string(object, 'version')
			source_path: vdocindex_json_string(object, 'src_path')
		}
		if entry.module_name == '' || entry.name == '' || entry.snippet == ''
			|| entry.name.len > 256 || entry.module_name.len > 512 || entry.snippet.len > 32768
			|| entry.kind !in ['fn', 'method', 'struct', 'enum', 'type', 'interface', 'const'] {
			continue
		}
		key := '${entry.module_name}\x00${entry.name}'
		entries[key] << entry
	}
	return entries
}

fn (mut cache VDocIndexCache) entries_for(path string, now_ms i64) map[string][]VDocIndexEntry {
	cache.mu.lock()
	defer { cache.mu.unlock() }
	if previous := cache.files[path] {
		if now_ms - previous.checked_ms < vdocindex_check_ms { return previous.entries }
	}
	signature := vdocindex_file_signature(path, vdocindex_max_bytes)
	if previous := cache.files[path] {
		if signature == previous.signature && now_ms - previous.read_ms < vdocindex_refresh_ms {
			cache.files[path] = VDocIndexFile{ ...previous, checked_ms: now_ms }
			return previous.entries
		}
	}
	raw := if signature != '' {
		vdocindex_read_bounded(path, vdocindex_max_bytes) or { '' }
	} else {
		''
	}
	entries := vdocindex_entries(raw)
	if path !in cache.files && cache.files.len >= vdocindex_file_limit {
		mut oldest_key := ''
		mut oldest_ms := i64(9223372036854775807)
		for key, entry in cache.files {
			if entry.checked_ms < oldest_ms {
				oldest_key = key
				oldest_ms = entry.checked_ms
			}
		}
		cache.files.delete(oldest_key)
	}
	cache.files[path] = VDocIndexFile{
		entries:    entries
		signature:  signature
		checked_ms: now_ms
		read_ms:    now_ms
	}
	return entries
}

fn vdocindex_symbol_kind(kind int) string {
	return match kind {
		sym_kind_function { 'fn' }
		sym_kind_method { 'method' }
		sym_kind_struct { 'struct' }
		sym_kind_enum { 'enum' }
		sym_kind_interface { 'interface' }
		sym_kind_class { 'type' }
		sym_kind_constant { 'const' }
		else { '' }
	}
}

fn (mut app App) vdocindex_module(request_uri string, request_content string, target_uri string, target_content string) string {
	target_dir := normalize_overlay_path(os.dir(uri_to_path(target_uri)))
	mut imported := []string{}
	for _, module_path in parse_import_aliases(request_content) {
		module_dir := app.resolve_indexed_import_module_dir(module_path, os.dir(uri_to_path(request_uri)))
		if module_dir != '' && normalize_overlay_path(module_dir) == target_dir && module_path !in imported {
			imported << module_path
		}
	}
	if imported.len == 1 { return imported[0] }
	if imported.len > 1 { return '' }
	mut module_roots := [os.join_path(app.v_dir(), 'vlib')]
	module_roots << os.vmodules_paths()
	project := project_root_for_path(uri_to_path(target_uri))
	module_roots << os.join_path(project, 'modules')
	module_roots << os.join_path(project, 'vendor')
	module_roots << project
	for root in module_roots {
		normalized := normalize_overlay_path(root).trim_right('/')
		if normalized != '' && target_dir.starts_with(normalized + '/') {
			return target_dir[normalized.len + 1..].replace('/', '.')
		}
	}
	return indexed_module_name(target_content)
}

fn (mut app App) vdocindex_target_for_location(uri string, content string, location Location) ?VDocIndexTarget {
	source := app.index_source_for(location.uri) or { return none }
	app.reindex_uri(location.uri)
	for symbol in app.index_doc_symbols(location.uri) {
		if symbol.selection_range.start != location.range.start { continue }
		kind := vdocindex_symbol_kind(symbol.kind)
		if kind == '' { return none }
		name := if kind in ['fn', 'method'] {
			extract_simple_fn_name(symbol.name)
		} else {
			symbol.name.all_before('[')
		}
		if !is_valid_v_identifier_name(name) { return none }
		module_name := app.vdocindex_module(uri, content, location.uri, source)
		if module_name == '' { return none }
		return VDocIndexTarget{
			module_name: module_name
			name:        name
			receiver:    vdocindex_receiver(method_receiver_type(symbol.name))
			kind:        kind
			source_path: normalize_overlay_path(uri_to_path(location.uri))
		}
	}
	return none
}

fn (mut app App) vdocindex_hover_target(uri string, content string, position Position) ?VDocIndexTarget {
	if position_in_string_or_comment(content, position, app.position_encoding) { return none }
	app.reindex_uri(uri)
	if location := app.resolve_indexed_definition(uri, position) {
		return app.vdocindex_target_for_location(uri, content, location)
	}
	// Method declarations intentionally bypass the general definition resolver.
	// Only the declaration's own name can use this fallback, never a local use.
	for symbol in app.index_doc_symbols(uri) {
		selection := symbol.selection_range
		if position.line == selection.start.line && position.line == selection.end.line
			&& position.char >= selection.start.char && position.char < selection.end.char {
			return app.vdocindex_target_for_location(uri, content, Location{ uri: uri, range: selection })
		}
	}
	return none
}

fn (mut app App) vdocindex_completion_target(uri string, content string, position Position, item Detail) ?VDocIndexTarget {
	// Variables, parameters, fields, enum values, keywords and snippets have no
	// exported declaration entry. In particular, do not borrow a same-name fn.
	if item.kind !in [2, 3, 7, 8, 13, 21, 22] { return none }
	name := item.label.all_before('[')
	if !is_valid_v_identifier_name(name) { return none }
	lines := content.split_into_lines()
	if position.line < 0 || position.line >= lines.len || position.char < 0
		|| position_in_string_or_comment(content, position, app.position_encoding) {
		return none
	}
	line := lines[position.line]
	qualifier, member, standalone := member_qualifier_at_cursor(line, position.char, app.position_encoding)
	if member {
		receiver := member_expression_at_cursor(line, position.char, app.position_encoding)
		if standalone && qualifier == receiver {
			if module_name := parse_import_aliases(content)[qualifier] {
				if app.local_scope_bindings_in_lines(lines, position).any(it.name == qualifier) {
					return none
				}
				dir := app.resolve_indexed_import_module_dir(module_name, os.dir(uri_to_path(uri)))
				result := app.find_indexed_source_definition(dir, name, '', true, module_name.all_after_last('.'))
				location := result.location or { return none }
				return app.vdocindex_target_for_location(uri, content, location)
			}
		}
		typ := app.infer_receiver_type_at_position(uri, content, receiver, position)
		methods := app.indexed_method_symbols(uri, content, typ, name)
		if methods.use_compiler || methods.locations.len != 1 { return none }
		return app.vdocindex_target_for_location(uri, content, methods.locations[0])
	}
	if app.local_scope_bindings_in_lines(lines, position).any(it.name == name) { return none }
	active_test := if uri.ends_with('_test.v') { os.file_name(uri_to_path(uri)) } else { '' }
	result := app.find_indexed_source_definition(os.dir(uri_to_path(uri)), name, active_test, false, indexed_module_name(content))
	if location := result.location {
		return app.vdocindex_target_for_location(uri, content, location)
	}
	if result.no_candidate && item.kind == 3 {
		builtin := app.find_indexed_source_definition(os.join_path(app.v_dir(), 'vlib', 'builtin'), name, '', true, 'builtin')
		if location := builtin.location {
			return app.vdocindex_target_for_location(uri, content, location)
		}
	}
	return none
}

fn (mut app App) vdocindex_match(entries map[string][]VDocIndexEntry, target VDocIndexTarget, options VDocIndexOptions, root string) ?VDocIndexEntry {
	mut matching := []VDocIndexEntry{}
	for entry in entries['${target.module_name}\x00${target.name}'] {
		if entry.kind != target.kind || entry.receiver != target.receiver
			|| (!options.packages && entry.origin == 'package') {
			continue
		}
		if entry.source_path != '' {
			path := if os.is_abs_path(entry.source_path) {
				entry.source_path
			} else if entry.origin == 'package' {
				os.join_path(root, entry.source_path)
			} else if entry.source_path.starts_with('vlib/') {
				os.join_path(app.v_dir(), entry.source_path)
			} else {
				os.join_path(app.v_dir(), 'vlib', entry.source_path)
			}
			if normalize_overlay_path(path) != target.source_path { continue }
		}
		matching << entry
	}
	// An export containing several versions/receivers must never pick the first
	// same-name symbol. Source metadata can disambiguate versions when present.
	return if matching.len == 1 { matching[0] } else { none }
}

fn vdocindex_documentation(entry VDocIndexEntry, markdown bool, include_signature bool) string {
	mut parts := []string{}
	if include_signature && entry.signature != '' {
		parts << if markdown { '```v\n${entry.signature}\n```' } else { entry.signature }
	}
	mut heading := 'VDocIndex (${entry.module_name})'
	if entry.version != '' { heading += ' · ${entry.version}' }
	parts << if markdown {
		'**${heading}**\n\n${entry.snippet}'
	} else {
		'${heading}\n${entry.snippet}'
	}
	if entry.deprecated != '' { parts << 'Deprecated: ${entry.deprecated}' }
	return parts.join('\n\n')
}

fn vdocindex_merge_documentation(existing string, extra string, replace bool) string {
	if replace || existing == '' { return extra }
	if existing.ends_with(extra) { return existing }
	return existing + '\n\n' + extra
}

fn (mut app App) enrich_hover_documentation(uri string, position Position, hover Hover) Hover {
	root := project_root_for_path(uri_to_path(uri))
	mut cache := app.vdoc_index
	now_ms := time.now().unix_milli()
	options := cache.options_for(root, now_ms)
	if !options.enable { return hover }
	entries := cache.documentation_for(options, root, now_ms)
	if entries.len == 0 { return hover }
	content := app.index_source_for(uri) or { return hover }
	target := app.vdocindex_hover_target(uri, content, position) or { return hover }
	entry := app.vdocindex_match(entries, target, options, root) or { return hover }
	kind := if hover.contents.kind == '' { 'markdown' } else { hover.contents.kind }
	extra := vdocindex_documentation(entry, kind == 'markdown', options.replace || hover.contents.value == '')
	return Hover{
		...hover
		contents: MarkupContent{
			kind:  kind
			value: vdocindex_merge_documentation(hover.contents.value, extra, options.replace)
		}
	}
}

fn (mut app App) enrich_completion_documentation(uri string, position Position, items []Detail) []Detail {
	if items.len == 0 { return items }
	root := project_root_for_path(uri_to_path(uri))
	mut cache := app.vdoc_index
	now_ms := time.now().unix_milli()
	options := cache.options_for(root, now_ms)
	if !options.enable { return items }
	entries := cache.documentation_for(options, root, now_ms)
	if entries.len == 0 { return items }
	content := app.index_source_for(uri) or { return items }
	app.reindex_uri(uri)
	mut result := []Detail{cap: items.len}
	for item in items {
		target := app.vdocindex_completion_target(uri, content, position, item) or {
			result << item
			continue
		}
		entry := app.vdocindex_match(entries, target, options, root) or {
			result << item
			continue
		}
		extra := vdocindex_documentation(entry, false, options.replace || item.documentation == '')
		documentation := vdocindex_merge_documentation(item.documentation, extra, options.replace)
		if entry.deprecated != '' {
			mut tags := (item.tags or { []int{} }).clone()
			if 1 !in tags { tags << 1 }
			result << Detail{ ...item, documentation: documentation, tags: tags, deprecated: true }
		} else {
			result << Detail{ ...item, documentation: documentation }
		}
	}
	return result
}
