module main

import os
import json2

fn module_move_import_edits(content string, moves []ModulePathMove, enc PositionEncoding) []TextEdit {
	return module_move_import_edits_for_refs(content, moves, enc, file_operation_import_refs(content))
}

fn fileops_fixture(files map[string]string) (&App, string) {
	dir := make_unique_temp_path('vls_file_operations', '')
	os.mkdir_all(dir) or { panic(err) }
	os.write_file(os.join_path(dir, 'v.mod'), "Module { name: 'fileops_fixture' }") or { panic(err) }
	mut app := &App{ workspace_roots: [dir], capture_output: true, position_encoding: .utf16 }
	for relative, content in files {
		path := os.join_path(dir, relative)
		os.mkdir_all(os.dir(path)) or { panic(err) }
		os.write_file(path, content) or { panic(err) }
	}
	app.ensure_dirs_indexed([dir])
	return app, dir
}

fn fileops_apply(content string, edits []TextEdit) string {
	mut sorted := edits.clone()
	sorted.sort_with_compare(fn (a &TextEdit, b &TextEdit) int {
		if a.range.start.line != b.range.start.line {
			return b.range.start.line - a.range.start.line
		}
		return b.range.start.char - a.range.start.char
	})
	mut result := content
	for edit in sorted {
		starts := line_start_offsets(result)
		start := position_to_byte_offset(result, starts, edit.range.start.line, edit.range.start.char, .utf16)
		end := position_to_byte_offset(result, starts, edit.range.end.line, edit.range.end.char, .utf16)
		result = result[..start] + edit.new_text + result[end..]
	}
	return result
}

fn test_parity_file_operations_rewrite_imports_and_module_before_directory_move() {
	main_content := 'module main\nimport old { answer }\nfn main() { println(answer()); println(old.answer()) }\n'
	module_content := 'module old\npub fn answer() int { return 42 }\n'
	mut app, root := fileops_fixture({
		'main.v':      main_content
		'old/value.v': module_content
	})
	defer { os.rmdir_all(root) or {} }
	main_uri := path_to_uri(os.join_path(root, 'main.v'))
	module_uri := path_to_uri(os.join_path(root, 'old', 'value.v'))
	response := app.handle_will_rename_files(Request{
		params: json2.encode(RenameFilesParams{
			files: [FileRenameItem{
				old_uri: path_to_uri(os.join_path(root, 'old'))
				new_uri: path_to_uri(os.join_path(root, 'newmod'))
			}]
		})
	})
	assert response.result is WorkspaceEdit
	edit := response.result as WorkspaceEdit
	main_after := fileops_apply(main_content, edit.changes[main_uri])
	module_after := fileops_apply(module_content, edit.changes[module_uri])
	assert main_after.contains('import newmod as old')
	assert main_after.contains('old.answer()')
	assert module_after.starts_with('module newmod\n')
	// willRename returns reviewable edits and never writes to the user's files.
	assert os.read_file(os.join_path(root, 'main.v')) or { '' } == main_content
	os.write_file(os.join_path(root, 'main.v'), main_after) or { panic(err) }
	os.write_file(os.join_path(root, 'old', 'value.v'), module_after) or { panic(err) }
	os.mv(os.join_path(root, 'old'), os.join_path(root, 'newmod')) or { panic(err) }
	checked := run_v_argv(['-check', '.'], root)
	assert checked.exit_code == 0, checked.output
}

fn test_parity_file_operations_respect_aliases_selective_imports_comments_and_unicode() {
	content := 'module main\n/* 🚀 */ import old as named\nimport old { Thing }\nimport old.sub\nimport older\n// import old\n'
	moves := [ModulePathMove{ old_path: 'old', new_path: 'newmod' }]
	result := fileops_apply(content, module_move_import_edits(content, moves, .utf16))
	assert result.contains('/* 🚀 */ import newmod as named')
	assert result.contains('import newmod as old { Thing }')
	assert result.contains('import newmod.sub')
	assert result.contains('import older')
	assert result.contains('// import old')
}

fn test_parity_file_operations_do_not_rewrite_partial_module_or_filename_moves() {
	mut app, root := fileops_fixture({
		'main.v':  'module main\n'
		'old/a.v': 'module old\n'
		'old/b.v': 'module old\n'
	})
	defer { os.rmdir_all(root) or {} }
	for target in ['newmod/a.v', 'old/renamed.v'] {
		response := app.handle_will_rename_files(Request{
			params: json2.encode(RenameFilesParams{
				files: [FileRenameItem{
					old_uri: path_to_uri(os.join_path(root, 'old', 'a.v'))
					new_uri: path_to_uri(os.join_path(root, target))
				}]
			})
		})
		assert response.result is WorkspaceEdit
		assert (response.result as WorkspaceEdit).changes.len == 0
	}
}

fn test_parity_file_operations_include_unsaved_imports() {
	mut app, root := fileops_fixture({
		'main.v':  'module main\n'
		'old/a.v': 'module old\n'
	})
	defer { os.rmdir_all(root) or {} }
	uri := path_to_uri(os.join_path(root, 'main.v'))
	app.open_files[uri] = 'module main\nimport old as saved_alias\n'
	app.open_files_versions[uri] = 4
	app.reindex_uri(uri)
	response := app.handle_will_rename_files(Request{
		params: json2.encode(RenameFilesParams{
			files: [FileRenameItem{
				old_uri: path_to_uri(os.join_path(root, 'old'))
				new_uri: path_to_uri(os.join_path(root, 'renamed'))
			}]
		})
	})
	edit := response.result as WorkspaceEdit
	documents := edit.document_changes or { panic('missing versioned edits') }
	assert documents.filter(it.text_document.uri == uri)[0].text_document.version == json2.Any(i64(4))
	assert fileops_apply(app.open_files[uri], edit.changes[uri]).contains('import renamed as saved_alias')
	assert module_path_relative_to(root, os.dir(root)) == ''
}

fn test_parity_file_operations_preserve_unsaved_buffers_and_versions_during_swap() {
	mut app, root := fileops_fixture({
		'a.v': 'module main\nfn a() {}\n'
		'b.v': 'module main\nfn b() {}\n'
	})
	defer { os.rmdir_all(root) or {} }
	a := path_to_uri(os.join_path(root, 'a.v'))
	b := path_to_uri(os.join_path(root, 'b.v'))
	app.open_files[a] = 'module main\nfn unsaved_a() {}\n'
	app.open_files[b] = 'module main\nfn unsaved_b() {}\n'
	app.open_files_versions[a] = 7
	app.open_files_versions[b] = 9
	app.on_did_file_operations(.did_rename_files, Request{
		params: json2.encode(RenameFilesParams{
			files: [FileRenameItem{ old_uri: a, new_uri: b }, FileRenameItem{ old_uri: b, new_uri: a }]
		})
	})
	assert app.open_files[a].contains('unsaved_b')
	assert app.open_files[b].contains('unsaved_a')
	assert app.open_files_versions[a] == 9
	assert app.open_files_versions[b] == 7
	assert (app.index_source_for(a) or { '' }).contains('unsaved_b')
	assert (app.index_source_for(b) or { '' }).contains('unsaved_a')
}

fn test_parity_file_operations_create_and_delete_update_the_index() {
	mut app, root := fileops_fixture({
		'main.v': 'module main\n'
	})
	defer { os.rmdir_all(root) or {} }
	path := os.join_path(root, 'created.v')
	uri := path_to_uri(path)
	os.write_file(path, 'module main\nfn created() {}\n') or { panic(err) }
	request := Request{ params: json2.encode(FileOperationParams{ files: [FileOperationItem{ uri: uri }] }) }
	app.on_did_file_operations(.did_create_files, request)
	assert uri in app.symbol_index
	os.rm(path) or { panic(err) }
	app.on_did_file_operations(.did_delete_files, request)
	assert uri !in app.symbol_index
	assert app.captured_output.any(it.contains('textDocument/publishDiagnostics') && it.contains(uri))
}

fn test_parity_file_operations_do_not_rewrite_a_shadowed_submodule() {
	mut app, root := fileops_fixture({
		'old/a.v':              'module old\n'
		'consumer/main.v':      'module consumer\nimport old.sub\n'
		'consumer/old/sub/a.v': 'module sub\n'
	})
	defer { os.rmdir_all(root) or {} }
	response := app.handle_will_rename_files(Request{
		params: json2.encode(RenameFilesParams{
			files: [FileRenameItem{
				old_uri: path_to_uri(os.join_path(root, 'old'))
				new_uri: path_to_uri(os.join_path(root, 'renamed'))
			}]
		})
	})
	edit := response.result as WorkspaceEdit
	assert path_to_uri(os.join_path(root, 'consumer', 'main.v')) !in edit.changes
}

fn test_parity_file_operations_preserve_comment_and_tab_separated_aliases() {
	source := 'module main\nimport old as\tnamed\nimport old /* explanation */ as named2\n'
	edits := module_move_import_edits(source, [ModulePathMove{ old_path: 'old', new_path: 'renamed' }], .utf16)
	assert fileops_apply(source, edits) == 'module main\nimport renamed as\tnamed\nimport renamed /* explanation */ as named2\n'
}

fn test_parity_file_operations_do_not_rewrite_an_unrelated_workspace_root() {
	mut app, root := fileops_fixture({
		'main.v':  'module main\nimport old\n'
		'old/a.v': 'module old\n'
	})
	_, other := fileops_fixture({
		'main.v':  'module main\nimport old\n'
		'old/a.v': 'module old\n'
	})
	defer {
		os.rmdir_all(root) or {}
		os.rmdir_all(other) or {}
	}
	app.workspace_roots << other
	app.ensure_dirs_indexed([other])
	response := app.handle_will_rename_files(Request{
		params: json2.encode(RenameFilesParams{
			files: [FileRenameItem{
				old_uri: path_to_uri(os.join_path(root, 'old'))
				new_uri: path_to_uri(os.join_path(root, 'renamed'))
			}]
		})
	})
	edit := response.result as WorkspaceEdit
	assert path_to_uri(os.join_path(root, 'main.v')) in edit.changes
	assert path_to_uri(os.join_path(other, 'main.v')) !in edit.changes
}

fn test_parity_file_operations_preserve_import_keyword_spacing_and_comments() {
	source := 'module main\nimport\told as named\nimport   old { answer }\nimport /* λ🙂 */ old\nimport (\n\told.sub\n)\nfn main() {\n\told := 1\n\tprintln(old)\n}\n'
	edits := module_move_import_edits(source, [ModulePathMove{ old_path: 'old', new_path: 'renamed' }], .utf16)
	assert edits.len == 4
	assert fileops_apply(source, edits) == 'module main\nimport\trenamed as named\nimport   renamed as old { answer }\nimport /* λ🙂 */ renamed as old\nimport (\n\trenamed.sub\n)\nfn main() {\n\told := 1\n\tprintln(old)\n}\n'
	// A closed one-line import block must not turn later declarations into imports.
	inline_block := 'import (old)\nstruct Thing {\n\told int\n}\n'
	assert module_move_import_edits(inline_block, [ModulePathMove{ old_path: 'old', new_path: 'renamed' }], .utf16).len == 1
}

fn test_parity_file_operations_module_declaration_edit_preserves_tabs_and_comments() {
	source := '/* λ🙂 */ module\t/* name */ old // trailing comment\npub fn value() int { return 1 }\n'
	edit := moved_module_declaration_edit(source, 'old', 'renamed', .utf16) or { panic('Missing module declaration edit') }
	assert fileops_apply(source, [edit]) == '/* λ🙂 */ module\t/* name */ renamed // trailing comment\npub fn value() int { return 1 }\n'
	assert moved_module_declaration_edit('module_other old\n', 'old', 'renamed', .utf16) == none
}

fn test_parity_file_operations_do_not_move_a_module_with_an_unmoved_unsaved_file() {
	mut app, root := fileops_fixture({
		'main.v':  'module main\nimport old\n'
		'old/a.v': 'module old\n'
	})
	defer { os.rmdir_all(root) or {} }
	unsaved_uri := path_to_uri(os.join_path(root, 'old', 'new_buffer.v'))
	app.open_files[unsaved_uri] = 'module old\nfn unsaved() {}\n'
	app.reindex_uri(unsaved_uri)
	response := app.handle_will_rename_files(Request{
		params: json2.encode(RenameFilesParams{
			files: [FileRenameItem{
				old_uri: path_to_uri(os.join_path(root, 'old', 'a.v'))
				new_uri: path_to_uri(os.join_path(root, 'renamed', 'a.v'))
			}]
		})
	})
	assert response.result is WorkspaceEdit
	assert (response.result as WorkspaceEdit).changes.len == 0
	assert app.open_files[unsaved_uri].starts_with('module old\n')
}

fn test_parity_file_operations_rename_collision_preserves_every_unsaved_buffer() {
	mut app, root := fileops_fixture({
		'a.v': 'module main\nfn disk_a() {}\n'
		'b.v': 'module main\nfn disk_b() {}\n'
		'c.v': 'module main\nfn disk_c() {}\n'
	})
	defer { os.rmdir_all(root) or {} }
	app.apply_editor_configuration('{"settings":{"vls":{"diagnostics":false}}}')
	a := path_to_uri(os.join_path(root, 'a.v'))
	b := path_to_uri(os.join_path(root, 'b.v'))
	c := path_to_uri(os.join_path(root, 'c.v'))
	app.open_files[a] = 'module main\nfn unsaved_a() {}\n'
	app.open_files[b] = 'module main\nfn unsaved_b() {}\n'
	app.open_files[c] = 'module main\nfn unsaved_c() {}\n'
	app.open_files_versions[a] = 3
	app.open_files_versions[b] = 4
	app.open_files_versions[c] = 5
	// The filesystem has moved a -> b -> c, but c's open document was not
	// included in the operation and still owns unsaved editor text.
	os.write_file(uri_to_path(c), 'module main\nfn disk_b() {}\n') or { panic(err) }
	os.write_file(uri_to_path(b), 'module main\nfn disk_a() {}\n') or { panic(err) }
	os.rm(uri_to_path(a)) or { panic(err) }
	app.on_did_file_operations(.did_rename_files, Request{
		params: json2.encode(RenameFilesParams{
			files: [FileRenameItem{ old_uri: a, new_uri: b }, FileRenameItem{ old_uri: b, new_uri: c }]
		})
	})
	assert app.open_files[a].contains('unsaved_a')
	assert app.open_files[b].contains('unsaved_b')
	assert app.open_files[c].contains('unsaved_c')
	assert app.open_files_versions[a] == 3
	assert app.open_files_versions[b] == 4
	assert app.open_files_versions[c] == 5
	for uri in [a, b, c] {
		assert app.index_source_for(uri) or { '' } == app.open_files[uri]
	}
}

fn test_parity_file_operations_duplicate_destinations_do_not_discard_unsaved_buffers() {
	mut app, root := fileops_fixture({
		'a.v': 'module main\n'
		'b.v': 'module main\n'
	})
	defer { os.rmdir_all(root) or {} }
	app.apply_editor_configuration('{"settings":{"vls":{"diagnostics":false}}}')
	a := path_to_uri(os.join_path(root, 'a.v'))
	b := path_to_uri(os.join_path(root, 'b.v'))
	c := path_to_uri(os.join_path(root, 'c.v'))
	app.open_files[a] = 'module main\nfn unsaved_a() {}\n'
	app.open_files[b] = 'module main\nfn unsaved_b() {}\n'
	app.on_did_file_operations(.did_rename_files, Request{
		params: json2.encode(RenameFilesParams{
			files: [FileRenameItem{ old_uri: a, new_uri: c }, FileRenameItem{ old_uri: b, new_uri: c }]
		})
	})
	assert app.open_files[a].contains('unsaved_a')
	assert app.open_files[b].contains('unsaved_b')
	assert c !in app.open_files
}
