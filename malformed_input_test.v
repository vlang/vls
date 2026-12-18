// Copyright (c) 2025 Alexander Medvednikov. All rights reserved.
// Use of this source code is governed by a GPL license that can be found in the LICENSE file.
module main

import json2
import os

// Adversarial client positions: negative, past-EOF, and huge. One bad position
// must never panic the server process: every entry point below answers
// gracefully with none, an empty list, or a null response.
const malformed_probe_positions = [
	Position{ line: -1, char: 0 },
	Position{ line: 0, char: -1 },
	Position{ line: -3, char: -7 },
	// A maximum line overflows the `+ 1` of the SSR rule-line guard.
	Position{ line: max_int, char: 0 },
	Position{ line: 1000000, char: 0 },
	Position{ line: 0, char: 1000000 },
	Position{ line: 1000000, char: 1000000 },
	// Past the end of the ten-line fixture below.
	Position{ line: 100, char: 0 },
]

const malformed_fixture_source = 'module main\n\nfn helper() int {\n\treturn 1\n}\n\nfn main() {\n\tx := helper()\n\tprintln(x)\n}\n'

fn malformed_mkdir_all(path string) {
	os.mkdir_all(path) or {
		assert false, 'Failed to create directory ${path}: ${err}'
		return
	}
}

fn malformed_write_file(path string, content string) {
	os.write_file(path, content) or {
		assert false, 'Failed to write file ${path}: ${err}'
		return
	}
}

fn malformed_create_app() &App {
	temp_dir := os.join_path(os.temp_dir(), 'vls_malformed_${os.getpid()}')
	os.mkdir_all(temp_dir) or {
		assert false, 'Failed to create test temp dir: ${err}'
		return &App{
			text:       ''
			open_files: map[string]string{}
			temp_dir:   temp_dir
		}
	}
	return &App{
		text:       ''
		open_files: map[string]string{}
		temp_dir:   temp_dir
	}
}

fn malformed_cleanup_app(app &App) {
	os.rmdir_all(app.temp_dir) or {}
}

fn malformed_open_fixture(mut app App) string {
	dir := os.join_path(app.temp_dir, 'malformed')
	malformed_mkdir_all(dir)
	path := os.join_path(dir, 'main.v')
	malformed_write_file(path, malformed_fixture_source)
	uri := path_to_uri(path)
	app.open_files[uri] = malformed_fixture_source
	return uri
}

fn malformed_pos_request(id int, method string, uri string, pos Position) Request {
	return Request{
		id:     id
		method: method
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      pos
		}, escape_unicode: true)
	}
}

// with_unusable_compiler points VLS_V_COMMAND at a path that cannot be spawned,
// so every compiler-backed path must degrade instead of hanging the test. The
// retired-lookup test proves this fails fast on all platforms.
fn with_unusable_compiler() string {
	previous := os.getenv('VLS_V_COMMAND')
	os.setenv('VLS_V_COMMAND', os.join_path(os.temp_dir(), 'vls_no_such_compiler'), true)
	return previous
}

fn malformed_restore_compiler(previous string) {
	if previous == '' {
		os.unsetenv('VLS_V_COMMAND')
	} else {
		os.setenv('VLS_V_COMMAND', previous, true)
	}
}

fn test_malformed_positions_degrade_gracefully() {
	previous := with_unusable_compiler()
	defer {
		malformed_restore_compiler(previous)
	}
	mut app := malformed_create_app()
	defer {
		malformed_cleanup_app(app)
	}
	uri := malformed_open_fixture(mut app)
	line_count := malformed_fixture_source.split_into_lines().len
	for i, pos in malformed_probe_positions {
		if _ := app.resolve_indexed_definition(uri, pos) {
			assert false, 'malformed ${pos} resolved a definition'
		}
		if _ := app.hover_at(uri, pos) {
			assert false, 'malformed ${pos} produced hover'
		}
		assert app.get_word_at_position(uri, pos.line, pos.char) == '', 'malformed ${pos} named a word'
		assert app.word_prefix_at_cursor(uri, pos) == '', 'malformed ${pos} had a prefix'
		if pos.char < 0 || pos.line < 0 || pos.line >= line_count {
			assert app.indexed_completions(uri, pos).items.len == 0, 'malformed ${pos} completed'
		} else {
			// A huge column clamps to end-of-line and completes like EOL:
			// graceful, never a panic.
			_ := app.indexed_completions(uri, pos).items
		}
		refs := app.find_references(Request{
			id:     800 + i
			method: 'textDocument/references'
			params: json2.encode(ReferenceParams{
				text_document: TextDocumentIdentifier{
					uri: uri
				}
				position:      pos
				context:       ReferenceContext{}
			}, escape_unicode: true)
		})
		assert refs.result == ResponseResult('null'), 'malformed ${pos} listed references'
		if _ := app.prepare_rename_request(malformed_pos_request(900 + i, 'textDocument/prepareRename',
			uri, pos))
		{
			assert false, 'malformed ${pos} prepared a rename'
		}
		for method in [Method.hover, .definition, .completion] {
			resp := app.operation_at_pos(method, malformed_pos_request(1000 + i * 10 + int(method),
				method.str(), uri, pos))
			if method == .completion {
				if pos.line < 0 || pos.char < 0 {
					// The negative-position guard answers before completion runs.
					assert resp.result == ResponseResult('null'), 'malformed ${pos} broke completion'
				} else {
					assert resp.result is CompletionList, 'malformed ${pos} broke completion'
				}
			} else {
				assert resp.result == ResponseResult('null'), 'malformed ${pos} answered ${method}'
			}
		}
		sel := app.handle_selection_range(Request{
			id:     1100 + i
			method: 'textDocument/selectionRange'
			params: json2.encode(SelectionRangeParams{
				text_document: TextDocumentIdentifier{
					uri: uri
				}
				positions:     [pos]
			}, escape_unicode: true)
		})
		assert sel.result is []SelectionRange, 'malformed ${pos} broke selectionRange'
		ranges := sel.result as []SelectionRange
		assert ranges.len == 1, 'malformed ${pos} lost its echo range'
		sem := app.handle_semantic_tokens_range(Request{
			id:     1200 + i
			method: 'textDocument/semanticTokens/range'
			params: json2.encode(SemanticTokensRangeParams{
				text_document: TextDocumentIdentifier{
					uri: uri
				}
				range:         LSPRange{
					start: pos
					end:   pos
				}
			}, escape_unicode: true)
		})
		assert sem.result is SemanticTokens, 'malformed ${pos} broke semanticTokens/range'
		tokens := sem.result as SemanticTokens
		assert tokens.data.len == 0, 'malformed ${pos} tokenized an empty range'
		hl := app.handle_document_highlight(malformed_pos_request(1300 + i, 'textDocument/documentHighlight',
			uri, pos))
		assert hl.result is []DocumentHighlight, 'malformed ${pos} broke documentHighlight'
	}
}

fn test_malformed_positions_on_unknown_uri_degrade_gracefully() {
	previous := with_unusable_compiler()
	defer {
		malformed_restore_compiler(previous)
	}
	mut app := malformed_create_app()
	defer {
		malformed_cleanup_app(app)
	}
	uri := 'file:///vls_no_such_dir_${os.getpid()}/main.v'
	pos := Position{ line: 0, char: 0 }
	if _ := app.resolve_indexed_definition(uri, pos) {
		assert false, 'unknown uri resolved a definition'
	}
	if _ := app.hover_at(uri, pos) {
		assert false, 'unknown uri produced hover'
	}
	assert app.get_word_at_position(uri, 0, 0) == '', 'unknown uri named a word'
	refs := app.find_references(Request{
		id:     1
		method: 'textDocument/references'
		params: json2.encode(ReferenceParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      pos
			context:       ReferenceContext{}
		}, escape_unicode: true)
	})
	assert refs.result == ResponseResult('null'), 'unknown uri listed references'
	resp := app.operation_at_pos(.hover, malformed_pos_request(2, 'textDocument/hover', uri,
		pos))
	assert resp.id == 2, 'unknown uri lost the request id'
	assert resp.result == ResponseResult('null'), 'unknown uri answered hover'
}

// Code actions take the client's selection range as given. A range with a
// negative line or column, or an end before its start, must be refused, never
// panic: the velvet make-mutable action used to panic on exactly that (substr
// out of bounds) and kill the server. A positive range past EOF is different:
// the LSP position contract clamps it to the document end, so it may select
// the whole file and offer an action - but every edit must stay inside the
// document.
//
// Two builders can stop before the range in a bare fixture. build_ssr_action
// is fed the rule read from the selection's line, and a rule that always
// parses, so its range conversion runs (an empty rule returns at the parse).
// build_untested_test_actions stops at the missing coverage directory, so its
// range filter is probed directly in uncovered_tests_test.v.
//
// malformed_probe_code_actions runs every code-action builder on `rng` and
// returns the actions they offered. A builder may refuse (none), and a range
// past EOF may still select the clamped document (the LSP position contract),
// so callers assert on the returned actions instead of assuming they are empty.
fn malformed_probe_code_actions(mut app App, uri string, source string, rng LSPRange) []CodeAction {
	app.open_files[uri] = source
	mut actions := []CodeAction{}
	if a := app.build_fill_struct_literal_action(uri, source, rng) {
		actions << a
	}
	if a := app.build_extract_variable_action(uri, source, rng) {
		actions << a
	}
	if a := app.build_inline_variable_action(uri, source, rng) {
		actions << a
	}
	if a := app.build_extract_function_action(uri, source, rng) {
		actions << a
	}
	if a := app.build_extract_to_file_action(uri, source, rng) {
		actions << a
	}
	if a := app.build_add_import_action(uri, source, rng) {
		actions << a
	}
	if a := app.build_implement_members_action(uri, source, rng) {
		actions << a
	}
	// The handler reads the rule off the selection's line and hands it to
	// the builder; the fixed rule guarantees the range conversion runs even
	// when that line carries none.
	if a := app.build_ssr_action(uri, source, rng, app.ssr_rule_at_selection(uri, rng)) {
		actions << a
	}
	if a := app.build_ssr_action(uri, source, rng, 'x ==>> y') {
		actions << a
	}
	actions << app.build_untested_test_actions(uri, uri_to_path(uri), rng)
	actions << app.build_velvet_parity_actions(uri, source, rng, [])
	actions << app.build_unused_import_actions(uri, source, rng, [], [])
	return actions
}

// malformed_range_is_invalid reports a range the LSP position contract cannot
// clamp: a negative line or column, or an end before the start.
fn malformed_range_is_invalid(rng LSPRange) bool {
	if rng.start.line < 0 || rng.start.char < 0 || rng.end.line < 0 || rng.end.char < 0 {
		return true
	}
	return rng.end.line < rng.start.line
		|| (rng.end.line == rng.start.line && rng.end.char < rng.start.char)
}

// malformed_assert_edit_within_document checks that one edit addresses a
// position inside `source`: a clamped client range may select the whole
// document, but it must never produce an edit past its end.
fn malformed_assert_edit_within_document(source string, rng LSPRange, title string, edit TextEdit) {
	lines := source.split_into_lines()
	edit_range := edit.range
	assert edit_range.end.line > edit_range.start.line
		|| (edit_range.end.line == edit_range.start.line && edit_range.end.char >= edit_range.start.char), 'range ${rng} produced a reversed edit in ${title}'
	for pos in [edit_range.start, edit_range.end] {
		assert pos.line >= 0 && pos.line <= lines.len, 'range ${rng} produced ${title} at line ${pos.line}, past the document'
		assert pos.char >= 0, 'range ${rng} produced ${title} at a negative column'
		if pos.line < lines.len {
			assert pos.char <= lines[pos.line].len, 'range ${rng} produced ${title} at ${pos.line}:${pos.char}, past the line'
		} else {
			// The empty line after a trailing newline holds no characters.
			assert pos.char == 0, 'range ${rng} produced ${title} at ${pos.line}:${pos.char}, past the document'
		}
	}
}

// malformed_assert_edits_within_document applies the check to every edit a
// builder returned, in both WorkspaceEdit forms.
fn malformed_assert_edits_within_document(source string, rng LSPRange, actions []CodeAction) {
	for action in actions {
		ws_edit := action.edit or { continue }
		for _, edits in ws_edit.changes {
			for edit in edits {
				malformed_assert_edit_within_document(source, rng, action.title, edit)
			}
		}
		if doc_changes := ws_edit.document_changes {
			for doc_change in doc_changes {
				for edit in doc_change.edits {
					malformed_assert_edit_within_document(source, rng, action.title, edit)
				}
			}
		}
	}
}

fn test_malformed_ranges_through_code_actions_degrade_gracefully() {
	previous := with_unusable_compiler()
	defer {
		malformed_restore_compiler(previous)
	}
	mut app := malformed_create_app()
	defer {
		malformed_cleanup_app(app)
	}
	uri := malformed_open_fixture(mut app)
	content := malformed_fixture_source
	mut positions := malformed_probe_positions.clone()
	// The empty line after the trailing newline is a valid LSP position that
	// split_into_lines does not return as a line.
	positions << Position{
		line: content.split_into_lines().len
		char: 0
	}
	// A column far past the end of an existing line.
	positions << Position{
		line: 7
		char: 9999
	}
	mut ranges := []LSPRange{}
	for pos in positions {
		ranges << LSPRange{
			start: pos
			end:   pos
		}
	}
	// Reversed and cross-document ranges are as malformed as a bad point.
	ranges << LSPRange{
		start: Position{
			line: 5
			char: 3
		}
		end:   Position{
			line: 2
			char: 0
		}
	}
	for rng in ranges {
		actions := malformed_probe_code_actions(mut app, uri, content, rng)
		if malformed_range_is_invalid(rng) {
			assert actions.len == 0, 'invalid range ${rng} offered ${actions.len} actions'
		} else {
			malformed_assert_edits_within_document(content, rng, actions)
		}
	}
	// A past-EOF end is clamped to the document end, so it still selects the
	// whole fixture: clamping is intended (see ssr_selection_end), and what it
	// offers must stay inside the document.
	whole_document := LSPRange{
		start: Position{}
		end:   Position{
			line: 1000000
			char: 0
		}
	}
	clamped := malformed_probe_code_actions(mut app, uri, content, whole_document)
	assert clamped.len > 0, 'a range ending past EOF no longer selects the document'
	malformed_assert_edits_within_document(content, whole_document, clamped)
	// A start past EOF clamps to the document end as well: the selection is
	// empty, so no builder may offer an action. (It used to clamp to 0 and
	// select the whole file.)
	past_eof_point := LSPRange{
		start: Position{
			line: 1000000
			char: 0
		}
		end:   Position{
			line: 1000000
			char: 0
		}
	}
	assert malformed_probe_code_actions(mut app, uri, content, past_eof_point).len == 0, 'a point past EOF selected the document'
	// Words inside a trailing comment and inside commented-out code: the raw
	// line is longer than the comment-stripped line the actions compare with.
	// The last range sits on an SSR rule line, so the rule read from the
	// selection is the one the builder parses.
	comment_source := 'module main\n\nfn main() {\n\tx := 1 // note about x\n\t// y := 2\n\t// x ==>> y\n\tprintln(x)\n}\n'
	comment_ranges := [
		LSPRange{
			start: Position{
				line: 3
				char: 20
			}
			end:   Position{
				line: 3
				char: 21
			}
		},
		LSPRange{
			start: Position{
				line: 4
				char: 4
			}
			end:   Position{
				line: 4
				char: 5
			}
		},
		LSPRange{
			start: Position{
				line: 5
				char: 0
			}
			end:   Position{
				line: 5
				char: 12
			}
		},
	]
	for rng in comment_ranges {
		actions := malformed_probe_code_actions(mut app, uri, comment_source, rng)
		malformed_assert_edits_within_document(comment_source, rng, actions)
	}
	// The valid range on the SSR rule line still reaches a builder, so the
	// probes above are not vacuously empty.
	assert malformed_probe_code_actions(mut app, uri, comment_source, comment_ranges[2]).len > 0, 'a valid range no longer reaches the builders'
}

fn test_malformed_params_become_invalid_params_errors() {
	for method in [Method.completion, .hover, .definition, .references, .rename, .code_action,
		.inlay_hint, .semantic_tokens_range, .selection_range, .formatting, .document_symbols,
		.folding_range] {
		if err_msg := validate_request_params(method, 'not json{{{') {
			assert err_msg.len > 0, '${method} reported an empty error'
		} else {
			assert false, '${method} accepted garbage params'
		}
		if err_msg := validate_request_params(method, '{}') {
			assert err_msg.len > 0, '${method} reported an empty error'
		} else {
			assert false, '${method} accepted params without a uri'
		}
	}
	// A workspace query carries no uri: garbage still fails, while an empty
	// object stays valid.
	if err_msg := validate_request_params(.workspace_symbol, 'not json{{{') {
		assert err_msg.len > 0, 'workspace_symbol reported an empty error'
	} else {
		assert false, 'workspace_symbol accepted garbage params'
	}
	if _ := validate_request_params(.workspace_symbol, '{}') {
		assert false, 'workspace_symbol rejected an empty query'
	}
	// Undecodable params never reach a handler: the dispatch answers null.
	mut app := malformed_create_app()
	defer {
		malformed_cleanup_app(app)
	}
	for method in [Method.hover, .definition, .completion] {
		resp := app.operation_at_pos(method, Request{
			id:     1
			method: method.str()
			params: '{{{'
		})
		assert resp.id == 1, '${method} lost the request id on garbage params'
		// Undecodable params never reach the completion branch: the decode
		// guard answers null first.
		assert resp.result == ResponseResult('null'), '${method} answered garbage params'
	}
}
