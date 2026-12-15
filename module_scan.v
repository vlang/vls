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
	full          bool
}

fn (mut app App) scan_module(dir string, test_file string, symbol string) (map[string]bool, u64) {
	entries := os.ls(dir) or {
		app.last_module_scan = none
		app.ensure_dir_shallow_indexed(dir)
		return map[string]bool{}, app.index_generation
	}
	open_uris := app.open_files.keys()
	if scan := app.last_module_scan {
		if scan.dir == dir && scan.test_file == test_file && (scan.full || symbol != '')
			&& scan.disk_revision == app.index_generation - app.buffer_index_updates
			&& scan.byte_budget == app.project_index_byte_budget()
			&& scan.entries == entries && scan.open_uris == open_uris
			&& !app.index_dir_needs_refresh(dir) && !app.path_is_in_removed_workspace(dir)
			&& app.index_is_complete_for_scope(IndexScope{ dir: dir }) {
			return scan.active, scan.generation
		}
	}
	active := app.active_names_from_entries(dir, test_file, entries)
	app.ensure_dir_shallow_indexed(dir, ShallowIndexFilter{ symbol: symbol, active_files: active })
	app.last_module_scan = none
	if active.len == 0 || !app.index_is_complete_for_scope(IndexScope{ dir: dir }) {
		return active, app.index_generation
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
	if missing.len == 0 {
		app.last_module_scan = ModuleScan{
			dir:           dir
			test_file:     test_file
			entries:       entries
			open_uris:     open_uris
			active:        active
			disk_revision: app.index_generation - app.buffer_index_updates
			generation:    app.index_generation
			byte_budget:   app.project_index_byte_budget()
			full:          full
		}
	}
	return active, app.index_generation
}
