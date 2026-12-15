module main

import json2
import os

// Resolve support uses an options object so clients know which extra request
// can enrich an item. Keep the boolean variant for protocol fixtures.
type BoolOrResolveOptions = bool | ResolveProviderOptions

struct ResolveProviderOptions {
	resolve_provider bool @[json: 'resolveProvider']
}

type SemanticTokensFull = bool | SemanticTokensFullOptions

struct SemanticTokensFullOptions {
	delta bool
}

struct SemanticTokensDeltaParams {
	text_document      TextDocumentIdentifier @[json: 'textDocument']
	previous_result_id string                 @[json: 'previousResultId']
}

struct SemanticTokensEdit {
	start        int
	delete_count int @[json: 'deleteCount']
	data         []int
}

struct SemanticTokensDelta {
	result_id string @[json: 'resultId']
	edits     []SemanticTokensEdit
}

struct SemanticTokenSnapshot {
	result_id string
	data      []int
}

const semantic_snapshot_limit = 128
const semantic_snapshot_max_items = 250_000

// The diff operates on the wire integer array; edits need not align with token
// boundaries. One prefix/suffix splice is sufficient and avoids quadratic work.
fn semantic_token_edits(previous []int, current []int) []SemanticTokensEdit {
	mut first := 0
	for first < previous.len && first < current.len && previous[first] == current[first] {
		first++
	}
	if first == previous.len && first == current.len {
		return []
	}
	mut old_end := previous.len
	mut new_end := current.len
	for old_end > first && new_end > first && previous[old_end - 1] == current[new_end - 1] {
		old_end--
		new_end--
	}
	return [SemanticTokensEdit{
		start:        first
		delete_count: old_end - first
		data:         current[first..new_end].clone()
	}]
}

fn (mut app App) remember_semantic_tokens(uri string, data []int) SemanticTokens {
	app.semantic_token_sequence++
	result_id := app.semantic_token_sequence.str()
	if data.len <= semantic_snapshot_max_items {
		if uri !in app.semantic_token_snapshots && app.semantic_token_snapshots.len >= semantic_snapshot_limit {
			app.semantic_token_snapshots.delete(app.semantic_token_snapshots.keys()[0])
		}
		app.semantic_token_snapshots[uri] = SemanticTokenSnapshot{
			result_id: result_id
			data:      data.clone()
		}
	} else {
		app.semantic_token_snapshots.delete(uri)
	}
	return SemanticTokens{ result_id: result_id, data: data }
}

fn (mut app App) handle_semantic_tokens_delta(request Request) Response {
	params := json2.decode[SemanticTokensDeltaParams](request.params) or {
		return Response{ id: request.id, result: 'null' }
	}
	previous := app.semantic_token_snapshots[params.text_document.uri] or { SemanticTokenSnapshot{} }
	app.ensure_index_scope_for_request(app.index_scope_for_uri(params.text_document.uri))
	full := app.handle_semantic_tokens(Request{
		id:     request.id
		params: json2.encode(SemanticTokensParams{ text_document: params.text_document })
	})
	if full.result is SemanticTokens {
		current := full.result as SemanticTokens
		if previous.result_id != '' && previous.result_id == params.previous_result_id {
			return Response{
				id:     request.id
				result: SemanticTokensDelta{
					result_id: current.result_id or { '' }
					edits:     semantic_token_edits(previous.data, current.data)
				}
			}
		}
	}
	// Unknown, evicted, and other-document result ids require a complete answer.
	return full
}

struct CompletionResolveData {
	uri      string
	position Position
	symbol   string
}

struct HintResolveData {
	uri      string
	position Position
	category string
}

fn completion_items_with_resolve_data(uri string, position Position, items []Detail) []Detail {
	return items.map(Detail{
		...it
		data: CompletionResolveData{ uri: uri, position: position, symbol: it.label }
	})
}

fn (mut app App) handle_completion_resolve(request Request) Response {
	item := json2.decode[Detail](request.params) or {
		return Response{ id: request.id, result: 'null' }
	}
	mut resolved := item
	if data := item.data {
		if item.documentation == '' && data.uri != '' {
			content := app.open_files[data.uri] or { os.read_file(uri_to_path(data.uri)) or { '' } }
			lines := content.split_into_lines()
			name := data.symbol.all_before('(').trim_space()
			mut imported := ''
			if data.position.line >= 0 && data.position.line < lines.len {
				line := lines[data.position.line]
				byte_col := encoded_col_to_byte(line, data.position.char, app.position_encoding)
				imported = app.imported_module_at_symbol(line, byte_col, content, data.position)
			}
			doc := app.find_doc_comment_for_symbol(name, lines, data.uri, imported)
			resolved = Detail{ ...item, documentation: doc }
		}
		enriched := app.enrich_completion_documentation(data.uri, data.position, [resolved])
		if enriched.len == 1 { resolved = enriched[0] }
	}
	return Response{ id: request.id, result: resolved }
}

fn (mut app App) enrich_position_response(method Method, request Request, response Response) Response {
	if method !in [.hover, .completion] { return response }
	params := json2.decode[TextDocumentPositionParams](request.params) or { return response }
	uri := params.text_document.uri
	if response.result is Hover {
		return Response{ ...response, result: app.enrich_hover_documentation(uri, params.position, response.result as Hover) }
	}
	if response.result is CompletionList {
		items := response.result as CompletionList
		return Response{
			...response
			result: CompletionList{
				...items
				items: app.enrich_completion_documentation(uri, params.position, items.items)
			}
		}
	}
	return response
}

fn (mut app App) attribute_response_at(request Request) ?Response {
	params := json2.decode[TextDocumentPositionParams](request.params) or { return none }
	content := app.index_source_for(params.text_document.uri) or { return none }
	hover := attribute_hover_at(content, params.position, app.position_encoding) or { return none }
	return Response{ id: request.id, result: hover }
}

fn (mut app App) handle_workspace_symbol_resolve(request Request) Response {
	item := json2.decode[WorkspaceSymbol](request.params) or {
		return Response{ id: request.id, result: 'null' }
	}
	// Workspace search already supplies a complete location. Resolving preserves
	// its identity and all optional fields instead of doing a second fuzzy search.
	return Response{ id: request.id, result: item }
}

fn validate_parity_request_params(method Method, params_json string) ?string {
	if error := validate_file_operation_params(method, params_json) {
		return error
	}
	match method {
		.typehierarchy_prepare, .inline_completion {
			params := json2.decode[TextDocumentPositionParams](params_json) or {
				return 'Invalid textDocument/position params: ${err.msg()}'
			}
			if params.text_document.uri == '' { return 'Missing textDocument.uri' }
			if params.position.line < 0 || params.position.char < 0 { return 'Invalid position' }
		}
		.typehierarchy_supertypes, .typehierarchy_subtypes {
			params := json2.decode[TypeHierarchyParams](params_json) or {
				return 'Invalid typeHierarchy params: ${err.msg()}'
			}
			if params.item.uri == '' { return 'Missing item.uri' }
		}
		.semantic_tokens_delta {
			params := json2.decode[SemanticTokensDeltaParams](params_json) or {
				return 'Invalid semanticTokens/full/delta params: ${err.msg()}'
			}
			if params.text_document.uri == '' { return 'Missing textDocument.uri' }
			if params.previous_result_id == '' { return 'Missing previousResultId' }
		}
		.completion_resolve {
			params := json2.decode[Detail](params_json) or {
				return 'Invalid completionItem/resolve params: ${err.msg()}'
			}
			if params.label == '' { return 'Missing label' }
		}
		.workspace_symbol_resolve {
			params := json2.decode[WorkspaceSymbol](params_json) or {
				return 'Invalid workspaceSymbol/resolve params: ${err.msg()}'
			}
			if params.name == '' || params.location.uri == '' {
				return 'Missing symbol name or location'
			}
		}
		.inlay_hint_resolve {
			json2.decode[InlayHint](params_json) or {
				return 'Invalid inlayHint/resolve params: ${err.msg()}'
			}
		}
		else {}
	}
	return none
}
