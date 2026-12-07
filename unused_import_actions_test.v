module main

import os

fn unused_import_test_actions(content string, needle string) []CodeAction {
	app := App{ position_encoding: .utf16 }
	offset := content.index(needle) or { panic('missing test needle') }
	at := byte_offset_to_position(content, offset, .utf16)
	return app.build_unused_import_actions('file:///unused.v', content, LSPRange{ start: at, end: at }, [], [])
}

fn unused_import_test_apply(content string, action CodeAction) string {
	edit := action.edit or { panic('missing edit') }
	edits := edit.changes['file:///unused.v']
	assert edits.len == 1
	one := edits[0]
	starts := line_start_offsets(content)
	start := position_to_byte_offset(content, starts, one.range.start.line, one.range.start.char, .utf16)
	end := position_to_byte_offset(content, starts, one.range.end.line, one.range.end.char, .utf16)
	return content[..start] + one.new_text + content[end..]
}

fn test_unused_import_actions_remove_module_alias_and_eof_without_diagnostics() {
	for content in ['module main\nimport os\nfn main() {}\n', 'module main\nimport os as fs'] {
		actions := unused_import_test_actions(content, 'import ')
		assert actions.len == 1
		result := unused_import_test_apply(content, actions[0])
		assert !result.contains('import ')
		assert actions[0].kind == code_action_kind_quickfix
	}
}

fn test_unused_import_actions_retain_live_bindings_blank_alias_and_ambiguous_text() {
	for content in [
		'module main\nimport os as fs\nfn main() { println(fs.args) }\n',
		'module main\nimport os as _\nfn main() {}\n',
		'module main\nimport os\n// os is needed by generated code\nfn main() {}\n',
		'module main\nimport os\nfn main() { println("\$os.args") }\n',
		'module main\nimport os { File as F }\nfn main() {}\n',
	] {
		assert unused_import_test_actions(content, 'import ').len == 0, content
	}
}

fn test_unused_import_actions_remove_one_selective_item_and_its_comma() {
	for selection in ['File', 'dir', 'file_name'] {
		content := 'module main\nimport os { File, dir, file_name }\nfn main() {}\n'
		actions := unused_import_test_actions(content, selection)
		assert actions.len == 1
		result := unused_import_test_apply(content, actions[0])
		expected := match selection {
			'File' { 'import os { dir, file_name }' }
			'dir' { 'import os { File, file_name }' }
			else { 'import os { File, dir }' }
		}
		assert result.contains(expected), result
	}
}

fn test_unused_import_actions_retain_used_selective_items_and_module_qualifier() {
	content := 'module main\nimport os { file_name, dir }\nfn main() { println(file_name("/a")) }\n'
	assert unused_import_test_actions(content, 'file_name').len == 0
	actions := unused_import_test_actions(content, 'dir }')
	assert actions.len == 1
	assert unused_import_test_apply(content, actions[0]).contains('import os { file_name }')
	qualified := 'module main\nimport os { File }\nfn main() { println(os.args) }\n'
	qualified_actions := unused_import_test_actions(qualified, 'File')
	assert qualified_actions.len == 1
	after := unused_import_test_apply(qualified, qualified_actions[0])
	assert after.contains('import os ')
	assert !after.contains('{ File }')
	assert after.contains('os.args')
}

fn test_unused_import_actions_last_selective_item_removes_whole_statement() {
	content := 'module main\nimport os { File }\nfn main() {}\n'
	actions := unused_import_test_actions(content, 'File')
	assert actions.len == 1
	assert unused_import_test_apply(content, actions[0]) == 'module main\nfn main() {}\n'
}

fn test_unused_import_actions_preserve_comments_unicode_and_crlf() {
	content := 'module main\r\n/* 🚀 */ import os // retain explanation\r\nfn main() {}\r\n'
	actions := unused_import_test_actions(content, 'import ')
	assert actions.len == 1
	assert unused_import_test_apply(content, actions[0]) == 'module main\r\n/* 🚀 */ // retain explanation\r\nfn main() {}\r\n'
	annotated := 'module main\nimport os { File /* field docs */, dir }\nfn main() {}\n'
	assert unused_import_test_actions(annotated, 'File').len == 0
}

fn test_unused_import_actions_respect_filters_and_stale_diagnostics() {
	app := App{ position_encoding: .utf16 }
	content := 'module main\nimport os\nfn main() { println(os.args) }\n'
	selected := LSPRange{ start: Position{ line: 1, char: 7 }, end: Position{ line: 1, char: 7 } }
	diagnostics := [LSPDiagnostic{ range: selected, message: 'unused import os' }]
	assert app.build_unused_import_actions('file:///unused.v', content, selected, diagnostics, []).len == 0
	unused := 'module main\nimport os\nfn main() {}\n'
	assert app.build_unused_import_actions('file:///unused.v', unused, selected, diagnostics, ['refactor']).len == 0
	actions := app.build_unused_import_actions('file:///unused.v', unused, selected, diagnostics, ['quickfix'])
	assert actions.len == 1
	assert (actions[0].diagnostics or { []LSPDiagnostic{} }) == diagnostics
	assert actions[0].is_preferred or { false }
}

fn test_unused_import_actions_result_compiles_with_used_selective_function() {
	content := 'module main\nimport os { file_name, dir }\nfn main() { println(file_name("/a")) }\n'
	actions := unused_import_test_actions(content, 'dir }')
	assert actions.len == 1
	result := unused_import_test_apply(content, actions[0])
	dir := make_unique_temp_path('vls_unused_import_check', '')
	os.mkdir_all(dir) or { panic(err) }
	defer { os.rmdir_all(dir) or {} }
	path := os.join_path(dir, 'main.v')
	os.write_file(path, result) or { panic(err) }
	checked := run_v_argv(['-check', path], dir)
	assert checked.exit_code == 0, checked.output
}
