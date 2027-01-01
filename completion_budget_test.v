module main

import os
import time

fn budget_test_items(n int) []Detail {
	mut items := []Detail{}
	for i in 0 .. n {
		items << Detail{
			kind:          6
			label:         'item_${i}'
			detail:        ''
			declaration:   ''
			documentation: ''
		}
	}
	return items
}

fn test_completion_budget_empty() {
	budgeted, truncated := apply_completion_budget([]Detail{})
	assert budgeted.len == 0
	assert truncated == false
}

fn test_completion_budget_under_limit() {
	items := budget_test_items(completion_item_budget - 1)
	budgeted, truncated := apply_completion_budget(items)
	assert budgeted.len == completion_item_budget - 1
	assert truncated == false
}

fn test_completion_budget_at_limit() {
	items := budget_test_items(completion_item_budget)
	budgeted, truncated := apply_completion_budget(items)
	assert budgeted.len == completion_item_budget
	assert truncated == false
}

fn test_completion_budget_truncates() {
	items := budget_test_items(completion_item_budget + 50)
	budgeted, truncated := apply_completion_budget(items)
	assert budgeted.len == completion_item_budget
	assert truncated == true
	for i in 0 .. completion_item_budget {
		assert budgeted[i].label == 'item_${i}'
	}
}

fn test_completion_budget_is_positive() {
	assert completion_item_budget > 0
}

fn test_optional_imports_return_after_local_completion() {
	root := make_unique_temp_path('vls_completion_imports', '/main.v')
	module_dir := os.join_path(root, 'latencyfixture')
	os.mkdir_all(module_dir) or { panic(err) }
	defer { os.rmdir_all(root) or {} }
	path := os.join_path(root, 'main.v')
	content := 'module main\n\nfn main() {\n\tlatencyfixture_local := 1\n\tlatencyfixture\n}\n'
	os.write_file(path, content) or { panic(err) }
	os.write_file(os.join_path(root, 'v.mod'), "Module { name: 'fixture' }\n") or { panic(err) }
	os.write_file(os.join_path(module_dir, 'latencyfixture.v'), 'module latencyfixture\n') or {
		panic(err)
	}
	uri := path_to_uri(path)
	mut app := &App{
		received_initialize: true
		open_files:          {
			uri: content
		}
	}
	defer { app.stop_index_refresh() }
	position := Position{ line: 4, char: 15 }
	first := app.indexed_completions(uri, position, 'latencyfixture')
	assert first.items.any(it.label == 'latencyfixture_local')
	assert first.imports_pending
	for _ in 0 .. 500 {
		result := app.indexed_completions(uri, position, 'latencyfixture')
		if !result.imports_pending {
			assert result.items.any(it.label == 'latencyfixture' && (it.additional_text_edits or { []TextEdit{} }).len == 1)
			return
		}
		time.sleep(10 * time.millisecond)
	}
	assert false, 'optional auto-import scan did not complete'
}

fn test_compiler_completion_reuse_requires_same_position_and_revisions() {
	uri := 'file:///example.v'
	mut app := &App{
		open_files:               {
			uri: 'module main'
		}
		last_compiler_completion: CompilerCompletion{
			uri:       uri
			line_info: '1:3'
			at_ms:     time.now().unix_milli()
			items:     [Detail{ label: 'example' }]
		}
	}
	items := app.cached_compiler_completion(uri, '1:3') or { panic('cache miss') }
	assert items[0].label == 'example'
	assert app.cached_compiler_completion(uri, '1:4') == none
	app.open_files_generation++
	assert app.cached_compiler_completion(uri, '1:3') == none
	app.open_files_generation--
	app.index_generation++
	assert app.cached_compiler_completion(uri, '1:3') == none
}

fn test_conditional_completion_filters_before_truncating() {
	root := make_unique_temp_path('vls_conditional_budget', '/project')
	os.mkdir_all(root) or { panic(err) }
	defer { os.rmdir_all(root) or {} }
	path := os.join_path(root, 'main.v')
	mut content := 'module main\n'
	for i in 0 .. completion_item_budget {
		content += 'fn other_${i}() {}\n'
	}
	content += '\$if linux {\nfn conditional() {}\n}\nfn wanted() {}\nfn main() {\n\twant\n}\n'
	os.write_file(path, content) or { panic(err) }
	uri := path_to_uri(path)
	mut app := &App{
		received_initialize: true
		open_files:          {
			uri: content
		}
	}
	defer { app.stop_index_refresh() }
	position := Position{ line: content.split_into_lines().index('\twant'), char: 5 }
	indexed := app.indexed_completions(uri, position, 'want')
	assert indexed.use_compiler
	app.last_compiler_completion = CompilerCompletion{
		uri:              uri
		line_info:        '${position.line + 1}:5'
		index_generation: app.index_generation
		at_ms:            time.now().unix_milli()
		items:            [Detail{ label: 'wanted_extra' }]
	}
	result := app.completion_result_at(uri, position)
	assert result.items.any(it.label == 'wanted')
	assert result.items.any(it.label == 'wanted_extra')
	assert !result.items.any(it.label == 'other_0')
}
