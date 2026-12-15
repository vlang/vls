module main

import os

fn test_compact_outline_preserves_locations_hierarchy_and_guards() {
	content := 'module sample\n/* 🚀 */ pub struct Box[T] {\n\titem T\n}\n' +
		'enum Value {\n\tfirst\n\tsecond\n}\n' +
		'@[if debug]\nfn (b Box[T]) show() {}\n\$if linux {\nfn platform() {}\n}\n'
	for enc in [PositionEncoding.utf8, .utf16, .utf32] {
		full := build_index_entry(content, enc, content.hash())
		compact := build_outline_entry(content, enc, content.hash())
		assert compact.compact
		assert compact.doc_symbols.len == 0
		assert compact.docs.len == 0
		assert compact.module_completions.len == 0
		assert compact.conditional_lines.len == 0
		assert compact.symbols() == full.doc_symbols
		for sym in full.doc_symbols {
			assert compact.condition_at(sym.range.start.line) == full.condition_at(sym.range.start.line)
		}
		mut app := App{}
		uri := 'file:///sample.v'
		app.symbol_index[uri] = compact
		for query in ['', 'box', 'b_it', 'V.s', 'vlsec', 'show', 'plat'] {
			compact_hits := app.query_workspace_symbols(query)
			assert compact_hits.len > 0, query
			assert app.fuzzy_uri_cache.len == 0
		}
	}
}

fn test_background_outline_loads_docs_and_completions_on_demand() {
	root := make_unique_temp_path('vls_outline', '/project')
	os.mkdir_all(root) or { panic(err) }
	defer { os.rmdir_all(root) or {} }
	path := os.join_path(root, 'sample.v')
	uri := path_to_uri(path)
	content := 'module sample\n// Shown on hover.\npub fn example() {}\n'
	os.write_file(path, content) or { panic(err) }
	mut app := App{}
	mut refresh := app.run_recursive_index_refresh(app.index_refresh_job(root))
	app.merge_index_refresh(mut refresh)
	assert app.symbol_index[uri].compact
	assert app.find_indexed_doc_in_scope('example', root, root, '') == 'Shown on hover.'
	assert app.query_workspace_symbols('example').len == 1
	assert app.fuzzy_uri_cache.len == 0
	app.ensure_dir_shallow_indexed(root)
	assert app.symbol_index[uri].module_completions.any(it.label == 'example')
	app.open_files[uri] = 'module sample\nfn unsaved() {}'
	app.reindex_uri(uri)
	assert app.query_workspace_symbols('unsaved').len == 1
	assert app.query_workspace_symbols('example').len == 0
}

fn test_broad_workspace_search_keeps_late_best_hit_with_bounded_batches() {
	mut app := App{}
	mut source := 'module sample\n'
	for i in 0 .. workspace_symbol_budget * 3 {
		source += 'fn target_${i}() {}\n'
	}
	source += 'fn target() {}\n'
	app.symbol_index['file:///many.v'] = build_outline_entry(source, .utf8, source.hash())
	results := app.query_workspace_symbols('target')
	assert results.len == workspace_symbol_budget
	assert results[0].name == 'target'
}

fn test_outline_uses_wide_rows_without_truncating_positions_or_name_offsets() {
	for content in ['module m\n' + '\n'.repeat(65536) + 'fn late() {}',
		'module m\nfn wide() {}' + ' '.repeat(65536),
		'module m\nfn ' + 'a'.repeat(32768) + '() {}\nfn ' + 'b'.repeat(32768) + '() {}'] {
		entry := build_outline_entry(content, .utf8, content.hash())
		assert entry.outline.wide.len > 0
		assert entry.symbols() == build_index_entry(content, .utf8, content.hash()).doc_symbols
	}
}
