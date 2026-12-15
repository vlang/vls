module main

import os

fn test_reused_position_answers_follow_request_and_revision() {
	mut app := App{}
	request := Request{ id: 1, params: '{"position":{"line":2}}' }
	next := Request{ ...request, id: 42 }
	response := Response{ id: 1, result: Location{ uri: 'file:///target.v' } }
	reply := app.position_reply(.definition, request, response) or { panic('missing reply') }
	answer := reply.reuse(app, .definition, next) or { panic('not reused') }
	assert answer.id == 42
	assert (answer.result as Location).uri == 'file:///target.v'
	assert reply.reuse(app, .hover, next) == none
	assert reply.reuse(app, .definition, Request{ params: '{}' }) == none
	app.index_generation++
	assert reply.reuse(app, .definition, next) == none
	app.index_generation--
	app.open_files_generation++
	assert reply.reuse(app, .definition, next) == none
	app.open_files_generation--
	old := PositionReply{ ...reply, at_ms: reply.at_ms - 1000 }
	assert old.reuse(app, .definition, next) == none
}

fn test_ready_auto_imports_invalidate_repeated_completion() {
	mut app := App{}
	request := Request{ id: 1 }
	scan := CompletionImportsScan{ result: chan []ImportableModule{cap: 1} }
	app.completion_imports_scan = scan
	response := Response{ id: 1, result: CompletionList{ items: [Detail{ label: 'local' }], is_incomplete: true } }
	reply := app.position_reply(.completion, request, response) or { panic('missing reply') }
	scan.result <- []ImportableModule{}
	assert reply.reuse(app, .completion, request) == none
}

fn test_guarded_names_only_request_compiler_when_relevant() {
	source := 'module sample\npub fn ready() {}\n\$if custom_feature ? {\npub fn guarded[T]() {}\n}\n'
	entry := build_index_entry(source, .utf8, source.hash())
	assert entry.conditional_labels.map(it.label) == ['guarded']
	indexed := IndexedCompletionResult{
		conditional_labels: entry.conditional_labels
		items:              [Detail{ label: 'ready' }, Detail{ label: 'garden' }]
		use_compiler:       true
	}
	assert !indexed.needs_compiler_for_prefix('rea', true)
	assert indexed.needs_compiler_for_prefix('grd', true)
	assert indexed.needs_compiler_for_prefix('missing', true)
	assert indexed.needs_compiler_for_prefix('', true)
	group := IndexedCompletionResult{ ...indexed, conditional_labels: [GuardedCompletion{}] }
	assert group.needs_compiler_for_prefix('rea', true)
}

fn test_cold_outline_workers_and_workspace_reply_invalidation() {
	root := make_unique_temp_path('vls_cold_workers', '/project')
	os.mkdir_all(root) or { panic(err) }
	defer { os.rmdir_all(root) or {} }
	for i in 0 .. 513 {
		os.write_file(os.join_path(root, 'file_${i}.v'), 'module sample\nfn item_${i}() {}') or { panic(err) }
	}
	mut app := App{ workspace_roots: [root], watched_files_active: true }
	uri := path_to_uri(os.join_path(root, 'file_0.v'))
	app.open_files[uri] = 'module sample\nfn unsaved() {}'
	app.reindex_uri(uri)
	mut refresh := app.run_recursive_index_refresh(app.index_refresh_job(root))
	assert refresh.entries.len == 512
	if os.getenv('VLS_INDEX_WORKERS') == '' && !source_index_cache_enabled() {
		assert refresh.parse_workers == 3
	}
	app.merge_index_refresh(mut refresh)
	assert app.symbol_index.len == 513
	assert app.query_workspace_symbols('item_512')[0].name == 'item_512'
	query := Request{ params: '{"query":"unsaved"}' }
	for i in 0 .. 2 {
		reply := app.handle_workspace_symbol(Request{ ...query, id: i })
		assert reply.id == i
		assert (reply.result as []WorkspaceSymbol).len == 1
	}
	app.open_files[uri] = 'module sample\nfn changed() {}'
	app.invalidate_index_uri(uri)
	updated := app.handle_workspace_symbol(query)
	assert (updated.result as []WorkspaceSymbol).len == 0
}

fn test_v_repo_indexed_completion_from_env() {
	root := os.getenv('VLS_VLANG_V_REPO')
	if root == '' { return }
	path := os.real_path(os.join_path(root, 'vlib/os/path_ops.v'))
	source := os.read_file(path) or { panic(err) }
	uri := path_to_uri(path)
	mut app := App{
		received_initialize: true
		open_files:          {
			uri: source
		}
	}
	defer { app.stop_index_refresh() }
	for i, line in source.split_into_lines() {
		start := line.index('read_file(src)') or { continue }
		pos := Position{i, start + 5}
		indexed := app.indexed_completions(uri, pos, 'read_')
		assert indexed.items.any(it.label == 'read_file')
		return
	}
	assert false, 'update the benchmark location in path_ops.v'
}

fn test_disabled_guard_only_suppresses_hosted_bare_names() {
	source := 'module sample\n\$if freestanding || syscalls {\nfn platform() {\nif true {\n}\n}\n} \$else {\nfn portable() {}\n}\n'
	entry := build_index_entry(source, .utf8, source.hash())
	assert entry.conditional_labels.len == 2
	assert !entry.conditional_labels[0].matches('plat', true)
	assert entry.conditional_labels[0].matches('plat', false)
	assert entry.conditional_labels[1].matches('port', true)
	qualified := GuardedCompletion{ label: 'C.pthread_self' }
	assert !qualified.matches('thread', true)
	assert !disabled_host_branch('\$if !freestanding {')
	assert !disabled_host_branch('\$if syscalls || custom ? {')
}

fn test_workspace_refinement_reranks_and_rejects_partial_or_short_results() {
	mut app := App{}
	source := 'module sample\nfn get() {}\nfn get_all() {}\nfn get_apple() {}\nfn get_last() {}\n'
	app.symbol_index['file:///sample.v'] = build_outline_entry(source, .utf8, source.hash())
	matches := WorkspaceMatches{ query: 'get', items: app.query_workspace_symbols('get') }
	for query in ['get_a', 'GETall', 'getl', 'get_empty'] {
		narrowed := matches.refine(query) or { panic('missed prefix') }
		assert narrowed == app.query_workspace_symbols(query)
	}
	assert matches.refine('g') == none
	short := WorkspaceMatches{ query: 'ge' }
	assert short.refine('get') == none
	partial := WorkspaceMatches{ query: 'get', items: []WorkspaceSymbol{len: workspace_symbol_budget} }
	assert partial.refine('get_a') == none
}
