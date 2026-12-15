module main

import json2

fn parity_apply_semantic_edits(previous []int, edits []SemanticTokensEdit) []int {
	mut result := previous.clone()
	// LSP splice offsets refer to the preceding result, so apply from the end.
	for i := edits.len - 1; i >= 0; i-- {
		edit := edits[i]
		mut next := result[..edit.start].clone()
		next << edit.data
		next << result[edit.start + edit.delete_count..]
		result = next.clone()
	}
	return result
}

fn test_parity_semantic_delta_reconstructs_insertions_deletions_and_changes() {
	samples := [
		[]int{},
		[0, 0, 4, 3, 1],
		[0, 0, 7, 3, 1],
		[0, 0, 4, 3, 1, 0, 6, 3, 1, 0],
		[1, 2, 3, 4, 5, 6],
	]
	for previous in samples {
		for current in samples {
			edits := semantic_token_edits(previous, current)
			assert parity_apply_semantic_edits(previous, edits) == current
			if previous == current {
				assert edits.len == 0
			}
		}
	}
}

fn test_parity_semantic_delta_tracks_document_and_current_result() {
	uri := 'file:///parity_main.v'
	mut app := App{
		open_files: {
			uri: 'module main\nfn main() {}\n'
		}
	}
	full_request := Request{ params: json2.encode(SemanticTokensParams{ text_document: TextDocumentIdentifier{ uri: uri } }) }
	first := app.handle_semantic_tokens(full_request).result as SemanticTokens
	first_id := first.result_id or { panic('missing result id') }
	app.open_files[uri] = 'module main\nfn main() { println(42) }\n'
	delta_request := Request{
		params: json2.encode(SemanticTokensDeltaParams{
			text_document:      TextDocumentIdentifier{ uri: uri }
			previous_result_id: first_id
		})
	}
	delta_response := app.handle_semantic_tokens_delta(delta_request)
	assert delta_response.result is SemanticTokensDelta
	delta := delta_response.result as SemanticTokensDelta
	current := app.semantic_token_snapshots[uri]
	assert parity_apply_semantic_edits(first.data, delta.edits) == current.data
	assert delta.result_id != first_id
	assert !encode_response_payload(delta_response).contains('"_type"')
	// A stale result is handled with the complete token stream.
	assert app.handle_semantic_tokens_delta(delta_request).result is SemanticTokens
	other := app.remember_semantic_tokens('file:///other.v', [0, 0, 4, 1, 0])
	foreign_request := Request{
		params: json2.encode(SemanticTokensDeltaParams{
			text_document:      TextDocumentIdentifier{ uri: uri }
			previous_result_id: other.result_id or { '' }
		})
	}
	assert app.handle_semantic_tokens_delta(foreign_request).result is SemanticTokens
}

fn test_parity_semantic_snapshots_are_bounded_and_unchanged_delta_is_empty() {
	mut app := App{}
	for i in 0 .. semantic_snapshot_limit + 3 {
		app.remember_semantic_tokens('file:///doc${i}.v', [0, 0, 4, 1, 0])
	}
	assert app.semantic_token_snapshots.len == semantic_snapshot_limit
	uri := 'file:///stable.v'
	app.open_files[uri] = 'module main\n'
	first := app.handle_semantic_tokens(Request{ params: '{"textDocument":{"uri":"${uri}"}}' }).result as SemanticTokens
	response := app.handle_semantic_tokens_delta(Request{
		params: json2.encode(SemanticTokensDeltaParams{
			text_document:      TextDocumentIdentifier{ uri: uri }
			previous_result_id: first.result_id or { '' }
		})
	})
	assert response.result is SemanticTokensDelta
	assert (response.result as SemanticTokensDelta).edits.len == 0
}

fn test_parity_completion_resolve_adds_documentation_without_losing_edits() {
	uri := 'file:///parity_resolve.v'
	content := 'module main\n// greet says hello.\nfn greet(name string) string { return name }\nfn main() {\n\tgre\n}\n'
	mut app := App{
		open_files: {
			uri: content
		}
	}
	edits := [TextEdit{ new_text: 'import os\n' }]
	items := completion_items_with_resolve_data(uri, Position{ line: 4, char: 4 }, [Detail{
		label:                 'greet'
		kind:                  3
		insert_text:           'greet(\${1:name})'
		insert_text_format:    i64(2)
		additional_text_edits: edits
	}])
	response := app.handle_completion_resolve(Request{ params: json2.encode(items[0]) })
	assert response.result is Detail
	resolved := response.result as Detail
	assert resolved.documentation.contains('greet says hello')
	assert resolved.insert_text == items[0].insert_text
	assert resolved.insert_text_format == items[0].insert_text_format
	assert resolved.additional_text_edits or { []TextEdit{} } == edits
	assert resolved.data == items[0].data
}

fn test_parity_workspace_symbol_resolve_preserves_complete_location() {
	mut app := App{}
	symbol := WorkspaceSymbol{
		name:           'Thing'
		kind:           sym_kind_struct
		tags:           [1]
		container_name: 'module'
		location:       Location{ uri: 'file:///thing.v', range: LSPRange{ start: Position{ line: 4, char: 7 }, end: Position{ line: 4, char: 12 } } }
	}
	response := app.handle_workspace_symbol_resolve(Request{ params: json2.encode(symbol) })
	assert response.result is WorkspaceSymbol
	assert response.result as WorkspaceSymbol == symbol
}

fn test_parity_protocol_methods_are_routed_and_validate_valid_requests() {
	for method in [Method.completion_resolve, .workspace_symbol_resolve, .inlay_hint_resolve,
		.semantic_tokens_delta, .typehierarchy_prepare, .typehierarchy_supertypes,
		.typehierarchy_subtypes, .inline_completion] {
		assert Method.from_string(method.str()) == method
		assert method_requires_response(method)
	}
	for method in [Method.did_create_files, .did_rename_files, .did_delete_files] {
		assert Method.from_string(method.str()) == method
		assert method_is_notification_only(method)
		assert !method_requires_response(method)
	}
	assert validate_request_params(.semantic_tokens_delta,
		'{"textDocument":{"uri":"file:///main.v"},"previousResultId":"1"}') == none
	assert validate_request_params(.typehierarchy_prepare,
		'{"textDocument":{"uri":"file:///main.v"},"position":{"line":0,"character":0}}') == none
}
