// Copyright (c) 2026 Alexander Medvednikov. All rights reserved.
// Use of this source code is governed by a GPL license that can be found in the LICENSE file.
module main

import os

// One complete shallow scan can serve several lookups while the editor
// changes an open buffer. Always check the listing: an unwatched file can
// appear or disappear between two keystrokes.
struct ModuleScan {
	dir           string
	test_file     string
	entries       []string
	open_uris     []string
	active        map[string]bool
	disk_revision u64
	generation    u64
	byte_budget   u64
	walk_ms       i64
	full          bool
}

// A filtered walk can be reused for the same name only. The next unrelated
// lookup must still consider files skipped by the filter.
struct TargetedScan {
	symbol string
	scan   ModuleScan
}

fn (scan &ModuleScan) current(app &App, dir string, test_file string, entries []string) bool {
	return scan.dir == dir && scan.test_file == test_file
		&& scan.disk_revision == app.index_generation - app.buffer_index_updates
		&& scan.byte_budget == app.project_index_byte_budget()
		&& scan.walk_ms == app.indexed_dir_walk_ms[dir]
		&& scan.entries == entries && scan.open_uris == app.open_files.keys()
		&& !app.index_dir_needs_refresh(dir) && !app.path_is_in_removed_workspace(dir)
		&& app.index_is_complete_for_scope(IndexScope{ dir: dir })
}

fn (mut app App) scan_module(dir string, test_file string, symbol string) (map[string]bool, u64) {
	entries := os.ls(dir) or {
		app.last_module_scan = none
		app.last_targeted_scan = none
		app.ensure_dir_shallow_indexed(dir)
		return map[string]bool{}, app.index_generation
	}
	if cached := app.last_targeted_scan {
		if cached.symbol == symbol && cached.scan.current(app, dir, test_file, entries) {
			return cached.scan.active, cached.scan.generation
		}
	}
	scan := app.scan_module_entries(dir, test_file, symbol, entries)
	if symbol != '' && scan.dir != '' && app.last_module_scan == none {
		app.last_targeted_scan = TargetedScan{symbol, scan}
	}
	return scan.active, scan.generation
}

fn (mut app App) scan_module_entries(dir string, test_file string, symbol string, entries []string) ModuleScan {
	if scan := app.last_module_scan {
		if (scan.full || symbol != '') && scan.current(app, dir, test_file, entries) {
			return scan
		}
	}
	active := app.active_names_from_entries(dir, test_file, entries)
	app.ensure_dir_shallow_indexed(dir, ShallowIndexFilter{ symbol: symbol, active_files: active })
	app.last_module_scan = none
	if active.len == 0 || !app.index_is_complete_for_scope(IndexScope{ dir: dir }) {
		return ModuleScan{ active: active, generation: app.index_generation }
	}
	// A targeted walk may have skipped siblings without the requested name.
	// Such a result cannot certify coverage for the next symbol.
	mut missing := active.clone()
	mut full := true
	for uri in app.indexed_uris_in_dir(dir) {
		name := os.file_name(uri_to_path(uri))
		if name !in active { continue }
		entry := app.symbol_index[uri] or { continue }
		if entry.compact { full = false }
		missing.delete(name)
	}
	scan := ModuleScan{
		dir:           dir
		test_file:     test_file
		entries:       entries
		open_uris:     app.open_files.keys()
		active:        active
		disk_revision: app.index_generation - app.buffer_index_updates
		generation:    app.index_generation
		byte_budget:   app.project_index_byte_budget()
		walk_ms:       app.indexed_dir_walk_ms[dir]
		full:          full && missing.len == 0
	}
	if missing.len == 0 {
		app.last_module_scan = scan
	}
	return scan
}

// Fields, methods and the type declaration all contain the receiver's base
// name. A targeted scan is sufficient for these queries even when the rest
// of the module has no index yet. Keep a few recent receivers so switching
// between a struct and one of its fields does not repeatedly evict both.
const receiver_scan_limit = 4

struct ReceiverScan {
	scan ModuleScan
	name string
	uris []string
mut:
	methods map[string]ReceiverMethods
}

fn (entry &IndexEntry) mentions_receiver(name string) bool {
	if entry.compact {
		return entry.outline.names.contains(name)
	}
	return entry.doc_symbols.any(it.name.contains(name))
}

fn (mut app App) receiver_scan(uri string, dir string, name string, require_public bool, method string) &ReceiverScan {
	test_file := if !require_public && uri.ends_with('_test.v') {
		os.file_name(uri_to_path(uri))
	} else {
		''
	}
	lex_dir := lexical_index_path(dir)
	normalized_dir := normalized_index_path(dir)
	for open_uri, _ in app.open_files {
		if same_index_dir(os.dir(uri_to_path(open_uri)), lex_dir, normalized_dir) {
			app.reindex_uri(open_uri)
		}
	}
	entries := os.ls(dir) or {
		app.receiver_scans.clear()
		return &ReceiverScan{}
	}
	for i := app.receiver_scans.len - 1; i >= 0; i-- {
		cached := app.receiver_scans[i]
		if cached.name != name || cached.scan.dir != dir || cached.scan.test_file != test_file {
			continue
		}
		if cached.scan.current(app, dir, test_file, entries) {
			if i != app.receiver_scans.len - 1 {
				app.receiver_scans.delete(i)
				app.receiver_scans << cached
			}
			return cached
		}
		app.receiver_scans.delete(i)
		break
	}
	// A cold jump to one method can use its narrower name. It cannot
	// populate the complete receiver cache used by member completion.
	filter := if method != '' { method } else { name }
	scan := app.scan_module_entries(dir, test_file, filter, entries)
	mut uris := []string{}
	for candidate in app.indexed_uris_in_dir(dir) {
		if os.file_name(uri_to_path(candidate)) !in scan.active { continue }
		// An edit can introduce a declaration into any open file. Keep its
		// place in URI order and read the current index on every lookup.
		if name == '' || candidate in app.open_files || app.symbol_index[candidate].mentions_receiver(name) {
			uris << candidate
		}
	}
	result := &ReceiverScan{
		scan: scan
		name: name
		uris: uris
	}
	if scan.dir != '' && method == '' {
		if app.receiver_scans.len == receiver_scan_limit {
			app.receiver_scans.delete(0)
		}
		app.receiver_scans << result
	}
	return result
}
