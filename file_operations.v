module main

import os
import json2

struct FileRenameItem {
	old_uri string @[json: 'oldUri']
	new_uri string @[json: 'newUri']
}

struct RenameFilesParams {
	files []FileRenameItem
}

struct ModulePathMove {
	root     string
	old_path string
	new_path string
	old_dir  string
	new_dir  string
}

fn validate_file_operation_params(method Method, params_json string) ?string {
	match method {
		.will_rename_files, .did_rename_files {
			params := json2.decode[RenameFilesParams](params_json) or {
				return 'Invalid file rename params: ${err.msg()}'
			}
			for file in params.files {
				if file.old_uri == '' || file.new_uri == '' { return 'Missing oldUri or newUri' }
			}
		}
		.will_create_files, .did_create_files, .will_delete_files, .did_delete_files {
			params := json2.decode[FileOperationParams](params_json) or {
				return 'Invalid file operation params: ${err.msg()}'
			}
			for file in params.files {
				if file.uri == '' { return 'Missing files[i].uri' }
			}
		}
		else {}
	}
	return none
}

fn v_file_operations_capability() WorkspaceFileOperations {
	options := FileOperationRegistrationOptions{
		filters: [FileOperationFilter{ scheme: 'file', pattern: FileOperationPattern{ glob: '**/*' } }]
	}
	return WorkspaceFileOperations{
		will_create: options
		did_create:  options
		will_rename: options
		did_rename:  options
		will_delete: options
		did_delete:  options
	}
}

fn module_path_relative_to(root string, dir string) string {
	base := lexical_index_path(root).trim_right('/')
	path := lexical_index_path(dir)
	if base == '' || path == base || !path.starts_with(base + '/') { return '' }
	mut relative := path[base.len + 1..]
	if relative.starts_with('modules/') { relative = relative['modules/'.len..] }
	for part in relative.split('/') {
		if !is_valid_v_identifier_name(part) { return '' }
	}
	return relative.replace('/', '.')
}

// A V import names a directory, not a .v filename. Only moving an entire
// directory, or all its V files together, changes that import's identity.
fn (mut app App) module_moves(files []FileRenameItem) []ModulePathMove {
	mut result := []ModulePathMove{}
	mut seen := map[string]bool{}
	for file in files {
		if !file.old_uri.starts_with('file://') || !file.new_uri.starts_with('file://') { continue }
		old_path := uri_to_path(file.old_uri)
		new_path := uri_to_path(file.new_uri)
		is_dir := os.is_dir(old_path)
		if !is_dir && !old_path.ends_with('.v') { continue }
		if !is_dir && !new_path.ends_with('.v') { continue }
		old_dir := if is_dir { old_path } else { os.dir(old_path) }
		new_dir := if is_dir { new_path } else { os.dir(new_path) }
		if lexical_index_path(old_dir) == lexical_index_path(new_dir) { continue }
		scope := app.index_scope_for_uri(if is_dir {
			path_to_uri(os.join_path(old_dir, '__module.v'))
		} else {
			file.old_uri
		})
		if !scope.recursive || !path_is_within(lexical_index_path(new_dir), lexical_index_path(scope.dir)) {
			continue
		}
		if !is_dir {
			mut whole_module := true
			entries := os.ls(old_dir) or { continue }
			for entry in entries {
				if !entry.ends_with('.v') { continue }
				candidate := lexical_index_path(os.join_path(old_dir, entry))
				if !files.any(lexical_index_path(uri_to_path(it.old_uri)) == candidate
					&& lexical_index_path(os.dir(uri_to_path(it.new_uri))) == lexical_index_path(new_dir)) {
					whole_module = false
					break
				}
			}
			// A newly created editor buffer may not exist on disk yet. It still
			// belongs to the module and must be included in an all-files move.
			for uri in app.open_files.keys() {
				candidate := lexical_index_path(uri_to_path(uri))
				if !candidate.ends_with('.v') || lexical_index_path(os.dir(candidate)) != lexical_index_path(old_dir) {
					continue
				}
				if !files.any(lexical_index_path(uri_to_path(it.old_uri)) == candidate
					&& lexical_index_path(os.dir(uri_to_path(it.new_uri))) == lexical_index_path(new_dir)) {
					whole_module = false
					break
				}
			}
			if !whole_module { continue }
		}
		old_module := module_path_relative_to(scope.dir, old_dir)
		new_module := module_path_relative_to(scope.dir, new_dir)
		key := '${scope.dir}|${old_module}'
		if old_module == '' || new_module == '' || old_module == new_module || key in seen {
			continue
		}
		seen[key] = true
		result << ModulePathMove{
			root:     scope.dir
			old_path: old_module
			new_path: new_module
			old_dir:  old_dir
			new_dir:  new_dir
		}
	}
	return result
}

// Import edits need exact byte columns. The general import scanner trims the
// space after `import`, which is sufficient for discovery but shifts an edit
// when that space contains tabs, several spaces, or a block comment.
fn file_operation_import_refs(content string) []ImportRef {
	mut result := []ImportRef{}
	mut in_block := false
	for line_nr, line in masked_v_code(content).split_into_lines() {
		mut start := 0
		for start < line.len && line[start].is_space() { start++ }
		if start == line.len { continue }
		if in_block {
			if line[start] == `)` {
				in_block = false
				continue
			}
		} else {
			if !line[start..].starts_with('import') { continue }
			start += 'import'.len
			if start >= line.len || !line[start].is_space() { continue }
			for start < line.len && line[start].is_space() { start++ }
			if start < line.len && line[start] == `(` {
				in_block = true
				start++
				for start < line.len && line[start].is_space() { start++ }
			}
		}
		if start >= line.len || !is_ident_start(line[start]) { continue }
		mut end := start + 1
		for end < line.len && (is_ident_char(line[end]) || line[end] == `.`) { end++ }
		if end < line.len && !line[end].is_space() && line[end] !in [`{`, `)`, `;`] { continue }
		path := line[start..end]
		if path.split('.').any(!is_valid_v_identifier_name(it)) { continue }
		result << ImportRef{ line: line_nr, col: start, path: path }
		if in_block && line[end..].contains(')') { in_block = false }
	}
	return result
}

fn module_move_import_edits_for_refs(content string, moves []ModulePathMove, enc PositionEncoding, references []ImportRef) []TextEdit {
	lines := content.split_into_lines()
	masked := masked_v_code(content)
	masked_lines := masked.split_into_lines()
	mut edits := []TextEdit{}
	for reference in references {
		if reference.line < 0 || reference.line >= lines.len { continue }
		line := lines[reference.line]
		if reference.col < 0 || reference.col + reference.path.len > line.len { continue }
		mut selected := ModulePathMove{}
		for movement in moves {
			if (reference.path == movement.old_path || reference.path.starts_with(movement.old_path + '.'))
				&& movement.old_path.len > selected.old_path.len {
				selected = movement
			}
		}
		if selected.old_path == '' { continue }
		mut replacement := selected.new_path + reference.path[selected.old_path.len..]
		old_name := reference.path.all_after_last('.')
		new_name := replacement.all_after_last('.')
		tail := masked_lines[reference.line][reference.col + reference.path.len..].trim_space()
		has_alias := tail.fields().len > 0 && tail.fields()[0] == 'as'
		// Selective imports also permit qualified uses, so preserve their
		// implicit module qualifier as well as their selected symbol names.
		if old_name != new_name && !has_alias {
			replacement += ' as ${old_name}'
		}
		edits << TextEdit{
			range:    LSPRange{
				start: Position{ line: reference.line, char: byte_to_encoded_col(line, reference.col, enc) }
				end:   Position{ line: reference.line, char: byte_to_encoded_col(line, reference.col + reference.path.len, enc) }
			}
			new_text: replacement
		}
	}
	return edits
}

fn moved_module_declaration_edit(content string, old_name string, new_name string, enc PositionEncoding) ?TextEdit {
	if old_name == new_name || !is_valid_v_identifier_name(new_name) { return none }
	lines := content.split_into_lines()
	for line_nr, code in masked_v_code(content).split_into_lines() {
		mut start := 0
		for start < code.len && code[start].is_space() { start++ }
		if !code[start..].starts_with('module') { continue }
		start += 'module'.len
		if start >= code.len || !code[start].is_space() { continue }
		for start < code.len && code[start].is_space() { start++ }
		name_start := start
		for start < code.len && is_ident_char(code[start]) { start++ }
		name := code[name_start..start]
		if name != old_name { return none }
		return TextEdit{
			range:    LSPRange{
				start: Position{ line: line_nr, char: byte_to_encoded_col(lines[line_nr], name_start, enc) }
				end:   Position{ line: line_nr, char: byte_to_encoded_col(lines[line_nr], name_start + name.len, enc) }
			}
			new_text: new_name
		}
	}
	return none
}

fn (mut app App) handle_will_rename_files(request Request) Response {
	params := json2.decode[RenameFilesParams](request.params) or { return Response{ id: request.id, result: 'null' } }
	moves := app.module_moves(params.files)
	if moves.len == 0 { return Response{ id: request.id, result: WorkspaceEdit{} } }
	mut roots := []string{}
	for movement in moves { if movement.root !in roots { roots << movement.root } }
	app.ensure_dirs_indexed(roots)
	// Partial import rewrites are worse than a declined refactor.
	for root in roots {
		if !app.index_is_complete_for_scope(IndexScope{ dir: root, recursive: true }) {
			return Response{ id: request.id, result: 'null' }
		}
	}
	mut changes := map[string][]TextEdit{}
	for uri in app.symbol_index.keys() {
		path := uri_to_path(uri)
		project := app.index_scope_for_uri(uri).dir
		mut applicable := []ModulePathMove{}
		for movement in moves {
			if lexical_index_path(movement.root) != lexical_index_path(project) { continue }
			resolved := app.resolve_indexed_import_module_dir(movement.old_path, os.dir(path))
			if resolved != '' && normalized_index_path(resolved) == normalized_index_path(movement.old_dir) {
				applicable << movement
			}
		}
		if applicable.len == 0 { continue }
		content := app.index_source_for(uri) or { continue }
		mut imports := []ImportRef{}
		for reference in file_operation_import_refs(content) {
			mut selected := ModulePathMove{}
			for movement in applicable {
				if (reference.path == movement.old_path || reference.path.starts_with(movement.old_path + '.'))
					&& movement.old_path.len > selected.old_path.len {
					selected = movement
				}
			}
			if selected.old_path == '' { continue }
			suffix := reference.path[selected.old_path.len..].trim_left('.')
			expected := if suffix == '' {
				selected.old_dir
			} else {
				os.join_path(selected.old_dir, suffix.replace('.', os.path_separator))
			}
			resolved := app.resolve_indexed_import_module_dir(reference.path, os.dir(path))
			if resolved != '' && normalized_index_path(resolved) == normalized_index_path(expected) {
				imports << reference
			}
		}
		mut edits := module_move_import_edits_for_refs(content, applicable, app.position_encoding, imports)
		for movement in applicable {
			if lexical_index_path(os.dir(path)) == lexical_index_path(movement.old_dir) {
				if edit := moved_module_declaration_edit(content, movement.old_path.all_after_last('.'),
					movement.new_path.all_after_last('.'), app.position_encoding) {
					edits << edit
				}
			}
		}
		if edits.len > 0 { changes[uri] = edits }
	}
	mut documents := []TextDocumentEdit{}
	for uri, edits in changes {
		mut version := json2.Any(json2.null)
		if current := app.open_files_versions[uri] { version = json2.Any(current) }
		documents << TextDocumentEdit{
			text_document: OptionalVersionedTextDocumentIdentifier{ uri: uri, version: version }
			edits:         edits
		}
	}
	return Response{ id: request.id, result: WorkspaceEdit{ changes: changes, document_changes: documents } }
}

fn (mut app App) on_did_file_operations(method Method, request Request) {
	mut events := []FileEvent{}
	if method == .did_rename_files {
		params := json2.decode[RenameFilesParams](request.params) or { return }
		mut uris := app.symbol_index.keys()
		for uri in app.open_files.keys() { if uri !in uris { uris << uri } }
		mut targets := map[string]string{}
		// Plan every mapping against the original URI set. This preserves both
		// buffers when one notification swaps two filenames or moves a folder.
		for uri in uris {
			path := lexical_index_path(uri_to_path(uri))
			mut longest := 0
			for file in params.files {
				if !file.old_uri.starts_with('file://') || !file.new_uri.starts_with('file://') {
					continue
				}
				old_path := lexical_index_path(uri_to_path(file.old_uri))
				new_path := lexical_index_path(uri_to_path(file.new_uri))
				if old_path == new_path || old_path.len <= longest { continue }
				if path != old_path && !path.starts_with(old_path + '/') { continue }
				targets[uri] = path_to_uri(new_path + path[old_path.len..])
				longest = old_path.len
			}
		}
		// An occupied destination can own unrelated unsaved text. Keep the
		// source buffer at its old URI when migrating it would discard either
		// buffer. A blocked move also blocks predecessors in a rename chain;
		// genuine swaps and cycles remain safe because every buffer moves.
		mut destination_counts := map[string]int{}
		for uri, new_uri in targets {
			if uri in app.open_files { destination_counts[new_uri]++ }
		}
		mut blocked := map[string]bool{}
		for {
			before := blocked.len
			for uri, new_uri in targets {
				if uri !in app.open_files || uri in blocked { continue }
				if destination_counts[new_uri] > 1
					|| (new_uri in app.open_files && (new_uri !in targets || new_uri in blocked)) {
					blocked[uri] = true
				}
			}
			if before == blocked.len { break }
		}
		for uri in blocked.keys() { targets.delete(uri) }
		mut buffers := map[string]string{}
		mut versions := map[string]i64{}
		for uri, new_uri in targets {
			if content := app.open_files[uri] {
				if new_uri !in app.open_files || new_uri in targets {
					buffers[new_uri] = content
					if version := app.open_files_versions[uri] { versions[new_uri] = version }
				}
			}
		}
		for uri, new_uri in targets {
			app.cancel_scheduled_diagnostics(uri)
			app.open_files.delete(uri)
			app.open_files_versions.delete(uri)
			app.inlay_hint_cache.delete(uri)
			app.semantic_token_snapshots.delete(uri)
			app.drop_index_uri(uri)
			events << FileEvent{ uri: uri, event_type: 3 }
			events << FileEvent{ uri: new_uri, event_type: 1 }
		}
		for uri, content in buffers {
			app.open_files[uri] = content
			if version := versions[uri] { app.open_files_versions[uri] = version }
		}
		for _, new_uri in targets { app.reindex_uri(new_uri) }
		for file in params.files {
			if !file.old_uri.starts_with('file://') || !file.new_uri.starts_with('file://') {
				continue
			}
			events << FileEvent{ uri: file.old_uri, event_type: 3 }
			events << FileEvent{ uri: file.new_uri, event_type: 1 }
		}
	} else {
		params := json2.decode[FileOperationParams](request.params) or { return }
		kind := if method == .did_create_files { 1 } else { 3 }
		for file in params.files {
			if !file.uri.starts_with('file://') { continue }
			events << FileEvent{ uri: file.uri, event_type: kind }
			if kind == 3 {
				path := lexical_index_path(uri_to_path(file.uri))
				for uri in app.symbol_index.keys() {
					if lexical_index_path(uri_to_path(uri)).starts_with(path + '/') {
						events << FileEvent{ uri: uri, event_type: 3 }
					}
				}
			}
		}
	}
	mut cleared := map[string]bool{}
	for event in events {
		if event.event_type == 3 && event.uri !in app.open_files && event.uri !in cleared
			&& (event.uri.ends_with('.v') || event.uri.ends_with('.vsh')) {
			cleared[event.uri] = true
			app.write_notification(Notification{
				method: 'textDocument/publishDiagnostics'
				params: PublishDiagnosticsParams{ uri: event.uri, diagnostics: []LSPDiagnostic{} }
			})
		}
	}
	app.on_did_change_watched_files(Request{ params: json2.encode(DidChangeWatchedFilesParams{ changes: events }) })
	// Refresh bounded workspace walks for previously unindexed new directories.
	for root in app.index_query_dirs() {
		app.indexed_dirs.delete(root)
		app.indexed_dir_walk_ms.delete(root)
	}
	app.ensure_indexed_for_request(app.index_query_dirs())
}
