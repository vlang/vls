// Copyright (c) 2025 Alexander Medvednikov. All rights reserved.
// Use of this source code is governed by a GPL license that can be found in the LICENSE file.
module main

import os
import json2
import io
import time

fn integration_test_must_mkdir_all(path string) {
	os.mkdir_all(path) or {
		assert false, 'Failed to create directory ${path}: ${err}'
		return
	}
}

fn integration_test_must_write_file(path string, content string) {
	os.write_file(path, content) or {
		assert false, 'Failed to write file ${path}: ${err}'
		return
	}
}

fn integration_test_frame_message(payload string) string {
	return 'Content-Length: ${payload.len}\r\n\r\n${payload}'
}

fn integration_test_parse_strict_frames(output string) ![]string {
	mut frames := []string{}
	mut remaining := output
	for remaining.len > 0 {
		header_end := remaining.index('\r\n\r\n') or {
			return error('missing CRLF header separator')
		}
		header := remaining[..header_end]
		if !header.starts_with('Content-Length:') {
			return error('missing Content-Length header')
		}
		content_length := parse_content_length_header(header.all_after(':'))!
		body_start := header_end + 4
		body_end := body_start + content_length
		if body_end > remaining.len {
			return error('truncated LSP frame body')
		}
		frames << remaining[body_start..body_end]
		remaining = remaining[body_end..]
	}
	return frames
}

fn integration_test_slurp_fd(fd int, output chan string) {
	output <- os.fd_slurp(fd).join('')
}

fn create_integration_test_env() (&App, string) {
	// Use a unique directory per test so a stale Windows file lock or a
	// leftover file from a previous test can never pollute the next one.
	// On Windows consecutive unix_nano readings usually fall in the same
	// tick, so a static counter separates two calls (see
	// make_unique_temp_path for the same pattern).
	unsafe {
		mut static seq := u64(0)
		seq++
		temp_dir := os.join_path(os.temp_dir(), 'vls_integration_test_${os.getpid()}_${time.now().unix_nano()}_${seq}')
		integration_test_must_mkdir_all(temp_dir)

		project_dir := os.join_path(temp_dir, 'test_project')
		integration_test_must_mkdir_all(project_dir)

		app := &App{
			text:       ''
			open_files: map[string]string{}
			temp_dir:   temp_dir
		}
		return app, project_dir
	}
}

fn cleanup_integration_test_env(_ &App, project_dir string) {
	parent := os.dir(project_dir)
	os.rmdir_all(parent) or {}
}

fn test_integration_stdio_initialize_completion_and_hover() {
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}
	test_file := os.join_path(project_dir, 'main.v')
	content := 'module main\n\nimport os\n\nfn main() {\n\t_ := os.join_path("a", "b")\n}\n'
	integration_test_must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	encoded_uri := json2.encode(uri, escape_unicode: true)
	encoded_root_uri := json2.encode(path_to_uri(project_dir), escape_unicode: true)
	encoded_content := json2.encode(content, escape_unicode: true)
	payloads := [
		'{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"rootUri":${encoded_root_uri},"capabilities":{}}}',
		'{"jsonrpc":"2.0","method":"initialized","params":{}}',
		'{"jsonrpc":"2.0","method":"workspace/didChangeConfiguration","params":{"settings":{"vls":{"diagnostics":false}}}}',
		'{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":${encoded_uri},"languageId":"v","version":1,"text":${encoded_content}}}}',
		'{"jsonrpc":"2.0","id":2,"method":"textDocument/completion","params":{"textDocument":{"uri":${encoded_uri}},"position":{"line":5,"character":9}}}',
		'{"jsonrpc":"2.0","id":3,"method":"textDocument/hover","params":{"textDocument":{"uri":${encoded_uri}},"position":{"line":5,"character":12}}}',
		'{"jsonrpc":"2.0","id":4,"method":"shutdown","params":null}',
		'{"jsonrpc":"2.0","method":"exit","params":null}',
	]
	mut input := ''
	for payload in payloads {
		input += integration_test_frame_message(payload)
	}

	mut transport := os.pipe() or {
		assert false, 'failed to create stdio test pipe: ${err}'
		return
	}
	saved_stdin := os.fd_dup(0)
	assert saved_stdin >= 0
	defer {
		os.fd_dup2(saved_stdin, 0)
		os.fd_close(saved_stdin)
		transport.close()
	}
	transport.write(input.bytes()) or {
		assert false, 'failed to write stdio test input: ${err}'
		return
	}
	os.fd_close(transport.write_fd)
	transport.write_fd = -1
	// Keep this outside `assert`: `-prod` removes assert statements whole, so a dup2
	// hidden in one never runs and the read below waits on the real stdin forever.
	os.fd_dup2(transport.read_fd, 0)

	mut capture := os.stdio_capture() or {
		assert false, 'failed to capture stdio test output: ${err}'
		return
	}
	defer {
		capture.stop()
		capture.close()
	}
	stdout_output := chan string{cap: 1}
	spawn integration_test_slurp_fd(capture.stdout.read_fd, stdout_output)
	mut reader := new_stdin_buffered_reader()
	app.handle_requests(mut reader)
	capture.stop()
	stdout := <-stdout_output
	capture.close()

	frames := integration_test_parse_strict_frames(stdout) or {
		assert false, 'failed to parse strict LSP frames: ${err}'
		return
	}
	mut initialize_response := ''
	mut completion_response := ''
	mut hover_response := ''
	mut shutdown_response := ''
	for frame in frames {
		if frame.contains('"id":1') {
			initialize_response = frame
		} else if frame.contains('"id":2') {
			completion_response = frame
		} else if frame.contains('"id":3') {
			hover_response = frame
		} else if frame.contains('"id":4') {
			shutdown_response = frame
		}
	}

	assert initialize_response.contains('"completionProvider"')
	assert initialize_response.contains('"hoverProvider":true')
	assert completion_response.contains('"label":"join_path"'), 'missing join_path completion: ${completion_response}'
	assert hover_response.contains('join_path'), 'missing join_path hover: ${hover_response}'
	assert shutdown_response.contains('"result":null')
	assert app.is_shutdown
	assert app.exit_was_requested
}

fn test_integration_initialize_capabilities() {
	// Simulate what the server returns for initialize
	response := Response{
		id:     0
		result: Capabilities{
			capabilities: Capability{
				text_document_sync:      TextDocumentSyncOptions{
					open_close: true
					change:     1
				}
				completion_provider:     CompletionProvider{
					trigger_characters: ['.']
				}
				signature_help_provider: SignatureHelpOptions{
					trigger_characters: ['(', ',']
				}
				definition_provider:     true
			}
		}
	}

	// Verify capabilities structure
	if response.result is Capabilities {
		caps := response.result.capabilities
		assert caps.definition_provider == true
		assert caps.completion_provider.trigger_characters == ['.']
		assert caps.signature_help_provider.trigger_characters == ['(', ',']
		assert caps.text_document_sync.open_close == true
		assert caps.text_document_sync.change == 1
	} else {
		assert false, 'Expected Capabilities result'
	}
}

fn test_integration_initialize_response_structure() {
	// Verify response has proper JSON-RPC structure
	response := Response{
		id:     0
		result: Capabilities{
			capabilities: Capability{
				definition_provider: true
			}
		}
	}

	encoded := json2.encode(response, escape_unicode: true)
	assert encoded.contains('"id":0')
	assert encoded.contains('"jsonrpc":"2.0"')
	assert encoded.contains('"result"')
	assert encoded.contains('"definitionProvider":true')
	assert !encoded.contains('"snippetSupport"')
}

fn test_integration_initialize_does_not_advertise_client_snippet_support() {
	response := Response{
		id:     0
		result: Capabilities{
			capabilities: Capability{
				completion_provider: CompletionProvider{
					trigger_characters: ['.']
				}
			}
		}
	}

	encoded := json2.encode(response, escape_unicode: true)
	assert !encoded.contains('"snippetSupport"')
}

fn test_integration_initialize_workspace_capabilities() {
	response := Response{
		id:     0
		result: Capabilities{
			capabilities: Capability{
				execute_command_provider: ExecuteCommandOptions{
					commands: ['vls.runFile', 'vls.runTests', 'vls.generateTest']
				}
				workspace:                WorkspaceCapability{
					file_operations:   WorkspaceFileOperations{
						will_create: FileOperationRegistrationOptions{
							filters: [
								FileOperationFilter{
									pattern: FileOperationPattern{
										glob: '**/*.v'
									}
								},
							]
						}
						will_rename: FileOperationRegistrationOptions{
							filters: [
								FileOperationFilter{
									pattern: FileOperationPattern{
										glob: '**/*.v'
									}
								},
							]
						}
						will_delete: FileOperationRegistrationOptions{
							filters: [
								FileOperationFilter{
									pattern: FileOperationPattern{
										glob: '**/*.v'
									}
								},
							]
						}
					}
					workspace_folders: WorkspaceFoldersServerCapability{
						supported:            true
						change_notifications: true
					}
				}
			}
		}
	}

	encoded := json2.encode(response, escape_unicode: true)
	assert encoded.contains('"executeCommandProvider":{"commands":["vls.runFile","vls.runTests","vls.generateTest"]}')
	assert encoded.contains('"workspaceFolders":{"supported":true,"changeNotifications":true}')
	assert encoded.contains('"fileOperations":{"willCreate"')
	assert encoded.contains('"glob":"**/*.v"')
	assert !encoded.contains('"positionEncoding"')
}

fn test_integration_document_lifecycle() {
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}

	// Create a valid V file
	test_file := os.join_path(project_dir, 'main.v')
	content := "module main\n\nfn main() {\n\tprintln('hello')\n}\n"
	integration_test_must_write_file(test_file, content)

	uri := path_to_uri(test_file)

	// 1. Open document
	open_request := Request{
		id:      1
		method:  'textDocument/didOpen'
		jsonrpc: '2.0'
		params:  json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
		},
			escape_unicode: true
		)
	}
	app.on_did_open(open_request)

	assert uri in app.open_files
	assert app.open_files.len == 1

	// 2. Change document
	new_content := "module main\n\nfn main() {\n\tprintln('world')\n}\n"
	change_request := Request{
		id:      2
		method:  'textDocument/didChange'
		jsonrpc: '2.0'
		params:  json2.encode(Params{
			text_document:   TextDocumentIdentifier{
				uri: uri
			}
			content_changes: [ContentChange{
				text: new_content
			}]
		},
			escape_unicode: true
		)
	}
	app.on_did_change(change_request)

	assert app.text == new_content
	assert app.open_files[uri] == new_content
}

fn test_integration_document_open_close_cycle() {
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}

	test_file := os.join_path(project_dir, 'test.v')
	content := 'module main'
	integration_test_must_write_file(test_file, content)

	uri := path_to_uri(test_file)

	// Open
	app.on_did_open(Request{
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
		},
			escape_unicode: true
		)
	})
	assert app.open_files.len == 1

	// Open another file
	test_file2 := os.join_path(project_dir, 'test2.v')
	integration_test_must_write_file(test_file2, 'module main')
	uri2 := path_to_uri(test_file2)

	app.on_did_open(Request{
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri2
			}
		},
			escape_unicode: true
		)
	})
	assert app.open_files.len == 2
}

fn test_integration_multifile_project() {
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}

	// Create multiple V files
	main_file := os.join_path(project_dir, 'main.v')
	utils_file := os.join_path(project_dir, 'utils.v')

	main_content := 'module main\n\nfn main() {\n\thelper()\n}\n'
	utils_content := "module main\n\nfn helper() {\n\tprintln('helper')\n}\n"

	integration_test_must_write_file(main_file, main_content)
	integration_test_must_write_file(utils_file, utils_content)

	main_uri := path_to_uri(main_file)
	utils_uri := path_to_uri(utils_file)

	// Open both files
	app.on_did_open(Request{
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: main_uri
			}
		},
			escape_unicode: true
		)
	})
	app.on_did_open(Request{
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: utils_uri
			}
		},
			escape_unicode: true
		)
	})

	assert app.open_files.len == 2
	assert main_uri in app.open_files
	assert utils_uri in app.open_files
}

fn test_integration_multifile_cross_file_reference() {
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}

	// Create files with cross-file references
	main_file := os.join_path(project_dir, 'main.v')
	helper_file := os.join_path(project_dir, 'helper.v')

	main_content := 'module main\n\nfn main() {\n\tmy_helper()\n}\n'
	helper_content := 'module main\n\nfn my_helper() {\n\tprintln("from helper")\n}\n'

	integration_test_must_write_file(main_file, main_content)
	integration_test_must_write_file(helper_file, helper_content)

	main_uri := path_to_uri(main_file)
	helper_uri := path_to_uri(helper_file)

	// Open both files
	app.on_did_open(Request{
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: main_uri
			}
		},
			escape_unicode: true
		)
	})
	app.on_did_open(Request{
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: helper_uri
			}
		},
			escape_unicode: true
		)
	})

	// Verify both files are tracked
	assert app.open_files.len == 2
}

fn test_integration_multifile_nested_directories() {
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}

	// Create nested directory structure
	src_dir := os.join_path(project_dir, 'src')
	lib_dir := os.join_path(project_dir, 'lib')
	integration_test_must_mkdir_all(src_dir)
	integration_test_must_mkdir_all(lib_dir)

	main_file := os.join_path(src_dir, 'main.v')
	lib_file := os.join_path(lib_dir, 'utils.v')

	integration_test_must_write_file(main_file, 'module src\n\nfn main() {}')
	integration_test_must_write_file(lib_file, 'module lib\n\nfn util() {}')

	main_uri := path_to_uri(main_file)
	lib_uri := path_to_uri(lib_file)

	app.on_did_open(Request{
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: main_uri
			}
		},
			escape_unicode: true
		)
	})
	app.on_did_open(Request{
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: lib_uri
			}
		},
			escape_unicode: true
		)
	})

	assert app.open_files.len == 2
}

fn test_integration_diagnostics_syntax_error() {
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}

	// Create a file with a syntax error
	test_file := os.join_path(project_dir, 'error.v')
	// Missing closing brace - syntax error
	error_content := "module main\n\nfn main() {\n\tprintln('hello')\n"
	integration_test_must_write_file(test_file, error_content)

	uri := path_to_uri(test_file)

	// Open the file
	app.on_did_open(Request{
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
		},
			escape_unicode: true
		)
	})

	// Trigger change to get diagnostics
	change_request := Request{
		params: json2.encode(Params{
			text_document:   TextDocumentIdentifier{
				uri: uri
			}
			content_changes: [ContentChange{
				text: error_content
			}]
		},
			escape_unicode: true
		)
	}

	result := app.on_did_change(change_request)

	// Should return a notification with diagnostics (or none if V check succeeds somehow)
	// We just verify the notification structure if returned
	if notif := result {
		assert notif.method == 'textDocument/publishDiagnostics'
		assert notif.params.uri == uri
	}
}

fn test_integration_diagnostics_valid_code() {
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}

	// Create a valid V file
	test_file := os.join_path(project_dir, 'valid.v')
	valid_content := "module main\n\nfn main() {\n\tprintln('hello')\n}\n"
	integration_test_must_write_file(test_file, valid_content)

	uri := path_to_uri(test_file)

	app.on_did_open(Request{
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
		},
			escape_unicode: true
		)
	})

	change_request := Request{
		params: json2.encode(Params{
			text_document:   TextDocumentIdentifier{
				uri: uri
			}
			content_changes: [ContentChange{
				text: valid_content
			}]
		},
			escape_unicode: true
		)
	}

	result := app.on_did_change(change_request)

	// For valid code, diagnostics should be empty
	if notif := result {
		assert notif.method == 'textDocument/publishDiagnostics'
		// Diagnostics array may be empty for valid code
	}
}

fn test_integration_library_module_diagnostics_do_not_require_main() {
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}

	integration_test_must_write_file(os.join_path(project_dir, 'v.mod'), "Module {\n\tname: 'library_test'\n}\n")
	module_dir := os.join_path(project_dir, 'library')
	integration_test_must_mkdir_all(module_dir)
	test_file := os.join_path(module_dir, 'library.v')
	content := 'module library\n\npub fn answer() int {\n\treturn 42\n}\n'
	integration_test_must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content

	diagnostics := app.run_v_check(uri, content)
	assert diagnostics.len == 0
	assert !diagnostics.any(it.message.contains('project must include a `main` module'))

	invalid_content := 'module library\n\npub fn answer() int {\n\treturn missing_value\n}\n'
	app.open_files[uri] = invalid_content
	invalid_diagnostics := app.run_v_check(uri, invalid_content)
	assert invalid_diagnostics.any(it.message.contains('missing_value'))
	assert !invalid_diagnostics.any(it.message.contains('project must include a `main` module'))
}

fn test_integration_diagnostics_deduplication() {
	// Test that duplicate errors at same position are filtered
	mut seen_positions := map[string]bool{}

	// Simulate errors from V compiler
	errors := [
		JsonError{
			line_nr: 5
			col:     10
			message: 'first error'
		},
		JsonError{
			line_nr: 5
			col:     10
			message: 'duplicate error'
		}, // Same position
		JsonError{
			line_nr: 6
			col:     1
			message: 'different position'
		},
	]

	mut diagnostics := []LSPDiagnostic{}
	for err in errors {
		pos_key := '${err.line_nr}:${err.col}'
		if pos_key in seen_positions {
			continue
		}
		seen_positions[pos_key] = true
		diagnostics << v_error_to_lsp_diagnostic(err)
	}

	assert diagnostics.len == 2 // Only 2 unique positions
}

fn test_integration_diagnostics_empty_file() {
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}

	test_file := os.join_path(project_dir, 'empty.v')
	integration_test_must_write_file(test_file, '')

	uri := path_to_uri(test_file)

	app.on_did_open(Request{
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
		},
			escape_unicode: true
		)
	})

	// Empty content should be processed and return diagnostics for the empty file
	result := app.on_did_change(Request{
		params: json2.encode(Params{
			text_document:   TextDocumentIdentifier{
				uri: uri
			}
			content_changes: [ContentChange{
				text: ''
			}]
		},
			escape_unicode: true
		)
	})

	if notif := result {
		assert notif.method == 'textDocument/publishDiagnostics'
		assert notif.params.uri == uri
	} else {
		assert false, 'expected a notification for empty file'
	}
}

fn test_integration_completion_request() {
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}

	test_file := os.join_path(project_dir, 'completion.v')
	content := 'module main\n\nfn main() {\n\tos.\n}\n'
	integration_test_must_write_file(test_file, content)

	uri := path_to_uri(test_file)

	app.on_did_open(Request{
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
		},
			escape_unicode: true
		)
	})
	app.text = content
	app.open_files[uri] = content

	// Request completion at the position after "os."
	request := Request{
		id:      1
		method:  'textDocument/completion'
		jsonrpc: '2.0'
		params:  json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      Position{
				line: 3
				char: 4
			} // After "os."
		},
			escape_unicode: true
		)
	}

	response := app.operation_at_pos(.completion, request)
	assert response.id == 1
	// Response should contain result (may be empty if V compiler not available)
}

fn test_integration_completion_request_id_preserved() {
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}

	test_file := os.join_path(project_dir, 'test.v')
	content := 'module main\n\nfn main() {}\n'
	integration_test_must_write_file(test_file, content)

	uri := path_to_uri(test_file)
	app.text = content
	app.open_files[uri] = content

	// Test with various IDs
	for id in [1, 42, 100, 999] {
		request := Request{
			id:     id
			params: json2.encode(Params{
				text_document: TextDocumentIdentifier{
					uri: uri
				}
				position:      Position{
					line: 2
					char: 0
				}
			},
				escape_unicode: true
			)
		}
		response := app.operation_at_pos(.completion, request)
		assert response.id == id
	}
}

fn test_integration_completion_at_function_call() {
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}

	test_file := os.join_path(project_dir, 'test.v')
	content := 'module main\n\nfn main() {\n\tprintln(\n}\n'
	integration_test_must_write_file(test_file, content)

	uri := path_to_uri(test_file)
	app.text = content
	app.open_files[uri] = content

	request := Request{
		id:     1
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      Position{
				line: 3
				char: 9
			}
		},
			escape_unicode: true
		)
	}

	response := app.operation_at_pos(.completion, request)
	assert response.id == 1
}

fn test_integration_definition_request() {
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}

	test_file := os.join_path(project_dir, 'definition.v')
	content := 'module main\n\nfn helper() {}\n\nfn main() {\n\thelper()\n}\n'
	integration_test_must_write_file(test_file, content)

	uri := path_to_uri(test_file)

	app.on_did_open(Request{
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
		},
			escape_unicode: true
		)
	})
	app.text = content
	app.open_files[uri] = content

	// Request definition at the call site of helper()
	request := Request{
		id:      2
		method:  'textDocument/definition'
		jsonrpc: '2.0'
		params:  json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      Position{
				line: 5
				char: 2
			} // At "helper()"
		},
			escape_unicode: true
		)
	}

	response := app.operation_at_pos(.definition, request)
	assert response.id == 2
	// Must resolve to the `fn helper()` declaration (line 2), not return null —
	// guards the compiler-interop path end to end.
	assert response.result is Location
	loc := response.result as Location
	assert loc.range.start.line == 2
}

fn test_integration_definition_multifile() {
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}

	// Create main file that calls function from utils
	main_file := os.join_path(project_dir, 'main.v')
	utils_file := os.join_path(project_dir, 'utils.v')

	main_content := 'module main\n\nfn main() {\n\thelper()\n}\n'
	utils_content := "module main\n\nfn helper() {\n\tprintln('helper')\n}\n"

	integration_test_must_write_file(main_file, main_content)
	integration_test_must_write_file(utils_file, utils_content)

	main_uri := path_to_uri(main_file)
	utils_uri := path_to_uri(utils_file)

	// Open both files
	app.on_did_open(Request{
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: main_uri
			}
		},
			escape_unicode: true
		)
	})
	app.on_did_open(Request{
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: utils_uri
			}
		},
			escape_unicode: true
		)
	})
	app.text = main_content
	app.open_files[main_uri] = main_content
	app.open_files[utils_uri] = utils_content

	// Request definition from main file
	request := Request{
		id:     3
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: main_uri
			}
			position:      Position{
				line: 3
				char: 2
			}
		},
			escape_unicode: true
		)
	}

	response := app.operation_at_pos(.definition, request)
	assert response.id == 3
}

fn test_integration_cross_module_features_use_unsaved_project_overlay() {
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}
	integration_test_must_write_file(os.join_path(project_dir, 'v.mod'), "Module {\n\tname: 'cross_module_test'\n}\n")
	source_dir := os.join_path(project_dir, 'src')
	module_dir := os.join_path(source_dir, 'mathutil')
	integration_test_must_mkdir_all(module_dir)
	module_file := os.join_path(module_dir, 'mathutil.v')
	module_content := 'module mathutil\n\npub fn answer(value int) int {\n\treturn value\n}\n'
	integration_test_must_write_file(module_file, module_content)

	main_file := os.join_path(source_dir, 'main.v')
	// Disk deliberately lacks the import and call. Compiler-backed features must
	// use the authoritative unsaved editor buffer while retaining project imports.
	integration_test_must_write_file(main_file, 'module main\n\nfn main() {}\n')
	open_content := 'module main\n\nimport mathutil\n\nfn main() {\n\tprintln(mathutil.answer(42))\n}\n'
	main_uri := path_to_uri(main_file)
	module_uri := path_to_uri(module_file)
	app.open_files[main_uri] = open_content
	app.text = open_content
	app.workspace_roots = [project_dir]

	invalid_content := open_content.replace('answer(42)', "answer('wrong')")
	app.open_files[main_uri] = invalid_content
	app.text = invalid_content
	diagnostics := app.run_v_check(main_uri, invalid_content)
	assert diagnostics.len > 0
	assert diagnostics.all(normalized_index_path(it.path) == normalized_index_path(main_file))
	assert diagnostics.any(it.message.contains('string'))
	app.open_files[main_uri] = open_content
	app.text = open_content

	definition := app.operation_at_pos(.definition, Request{
		id:     31
		method: 'textDocument/definition'
		params: json2.encode(TextDocumentPositionParams{
			text_document: TextDocumentIdentifier{
				uri: main_uri
			}
			position:      Position{
				line: 5
				char: 20
			}
		},
			escape_unicode: true
		)
	})
	assert definition.result is Location
	definition_location := definition.result as Location
	assert definition_location.uri == module_uri
	assert definition_location.range.start.line == 2

	hover := app.operation_at_pos(.hover, Request{
		id:     32
		method: 'textDocument/hover'
		params: json2.encode(TextDocumentPositionParams{
			text_document: TextDocumentIdentifier{
				uri: main_uri
			}
			position:      Position{
				line: 5
				char: 20
			}
		},
			escape_unicode: true
		)
	})
	assert hover.result is Hover
	assert (hover.result as Hover).contents.value.contains('answer')

	signature := app.operation_at_pos(.signature_help, Request{
		id:     33
		method: 'textDocument/signatureHelp'
		params: json2.encode(TextDocumentPositionParams{
			text_document: TextDocumentIdentifier{
				uri: main_uri
			}
			position:      Position{
				line: 5
				char: 25
			}
		},
			escape_unicode: true
		)
	})
	assert signature.result is SignatureHelp
	signature_help := signature.result as SignatureHelp
	assert signature_help.signatures.any(it.label.contains('answer'))

	completion := app.operation_at_pos(.completion, Request{
		id:     34
		method: 'textDocument/completion'
		params: json2.encode(TextDocumentPositionParams{
			text_document: TextDocumentIdentifier{
				uri: main_uri
			}
			position:      Position{
				line: 5
				char: 18
			}
		},
			escape_unicode: true
		)
	})
	assert completion.result is CompletionList
	items := (completion.result as CompletionList).items
	assert items.any(it.label == 'answer')
}

// VlangVCallAnchor pins a call site in the vlang/v `cmd/v/v.v` entry point to
// the declaration it must resolve to. V reorganized its own sources when V3
// became the default backend in `vlib/v` and V1 was removed, so these workspace
// tests use whichever anchor the checkout under VLS_VLANG_V_REPO actually
// contains instead of one call that only exists on one side of that move.
struct VlangVCallAnchor {
	call      string // text identifying the call line in cmd/v/v.v
	qualifier string // module or receiver prefix on that line, including the dot
	name      string // function or method being called
	decl_rel  string // '/'-separated path of the declaring file, from the repo root
	decl_text string // text identifying the declaration line in that file
}

fn (a VlangVCallAnchor) decl_path(root string) string {
	return os.join_path(root, ...a.decl_rel.split('/'))
}

// Module-qualified calls to a free function: `driver.run` once V3 moved into
// vlib/v, `builder.compile` before that.
const vlang_v_module_call_anchors = [
	VlangVCallAnchor{
		call:      'driver.run('
		qualifier: 'driver.'
		name:      'run'
		decl_rel:  'vlib/v/driver/driver.v'
		decl_text: 'fn run('
	},
	VlangVCallAnchor{
		call:      "builder.compile('build'"
		qualifier: 'builder.'
		name:      'compile'
		decl_rel:  'vlib/v/builder/compile.v'
		decl_text: 'fn compile('
	},
]

// Method calls on a local variable, for receiver-type inference.
const vlang_v_method_call_anchors = [
	VlangVCallAnchor{
		call:      'build.set_args(build_args)'
		qualifier: 'build.'
		name:      'set_args'
		decl_rel:  'vlib/os/process.v'
		decl_text: 'fn (mut p Process) set_args('
	},
	VlangVCallAnchor{
		call:      'process.set_args('
		qualifier: 'process.'
		name:      'set_args'
		decl_rel:  'vlib/os/process.v'
		decl_text: 'fn (mut p Process) set_args('
	},
	VlangVCallAnchor{
		call:      "timers.show('v start'"
		qualifier: 'timers.'
		name:      'show'
		decl_rel:  'vlib/v/util/timers.v'
		decl_text: 'fn (mut t Timers) show('
	},
]

// find_vlang_v_call_anchor returns the first anchor whose declaring file exists
// in this checkout and whose call site is present in `lines`, along with the
// 0-based line the call sits on.
fn find_vlang_v_call_anchor(root string, lines []string, anchors []VlangVCallAnchor) ?(VlangVCallAnchor, int) {
	for anchor in anchors {
		if !os.is_file(anchor.decl_path(root)) {
			continue
		}
		for i, line in lines {
			if line.contains(anchor.call) {
				return anchor, i
			}
		}
	}
	return none
}

// vlang_v_declaration_line returns the 0-based line the anchor's declaration
// sits on, read from the checkout rather than pinned to a line number.
fn vlang_v_declaration_line(root string, anchor VlangVCallAnchor) ?int {
	content := os.read_file(anchor.decl_path(root)) or { return none }
	for i, line in content.split_into_lines() {
		if line.contains(anchor.decl_text) {
			return i
		}
	}
	return none
}

fn test_integration_vlang_v_cross_module_features_from_env() {
	configured_root := os.getenv('VLS_VLANG_V_REPO')
	if configured_root == '' {
		return
	}
	root := os.real_path(configured_root)
	assert os.is_file(os.join_path(root, 'v.mod')), 'VLS_VLANG_V_REPO must point at a vlang/v checkout'

	main_file := os.join_path(root, 'cmd', 'v', 'v.v')
	assert os.is_file(main_file), 'expected cmd/v/v.v in vlang/v checkout'
	content := os.read_file(main_file) or {
		assert false, 'failed to read ${main_file}: ${err}'
		return
	}
	lines := content.split_into_lines()
	anchor, call_line := find_vlang_v_call_anchor(root, lines, vlang_v_module_call_anchors) or {
		assert false, 'no known module call anchor found in cmd/v/v.v'
		return
	}
	compile_col := lines[call_line].index(anchor.name) or { -1 }
	assert compile_col >= 0

	mut app, scratch_project := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, scratch_project)
	}
	main_uri := path_to_uri(main_file)
	app.open_files[main_uri] = content
	app.text = content
	app.workspace_roots = [root]
	expected_file := anchor.decl_path(root)
	expected_line := vlang_v_declaration_line(root, anchor) or {
		assert false, 'expected ${anchor.decl_text} declaration in ${anchor.decl_rel}'
		return
	}
	expected_definition := path_to_uri(expected_file)

	for i, method in [Method.definition, .declaration, .type_definition, .implementation] {
		response := app.operation_at_pos(method, Request{
			id:     40 + i
			params: json2.encode(TextDocumentPositionParams{
				text_document: TextDocumentIdentifier{
					uri: main_uri
				}
				position:      Position{
					line: call_line
					char: compile_col + 2
				}
			},
				escape_unicode: true
			)
		})
		assert response.result is Location
		location := response.result as Location
		assert location.uri == expected_definition
		assert location.range.start.line == expected_line
	}

	hover := app.operation_at_pos(.hover, Request{
		id:     44
		params: json2.encode(TextDocumentPositionParams{
			text_document: TextDocumentIdentifier{
				uri: main_uri
			}
			position:      Position{
				line: call_line
				char: compile_col + 2
			}
		},
			escape_unicode: true
		)
	})
	assert hover.result is Hover
	assert (hover.result as Hover).contents.value.contains('fn ${anchor.name}(')

	call_text := anchor.qualifier + anchor.name + '('
	open_paren_col := lines[call_line].index(call_text) or { -1 }
	assert open_paren_col >= 0
	signature := app.operation_at_pos(.signature_help, Request{
		id:     45
		params: json2.encode(TextDocumentPositionParams{
			text_document: TextDocumentIdentifier{
				uri: main_uri
			}
			position:      Position{
				line: call_line
				char: open_paren_col + call_text.len
			}
		},
			escape_unicode: true
		)
	})
	assert signature.result is SignatureHelp
	assert (signature.result as SignatureHelp).signatures.any(it.label.starts_with('${anchor.name}('))

	dot_col := lines[call_line].index(anchor.qualifier) or { -1 }
	assert dot_col >= 0
	mut completion_lines := lines.clone()
	completion_lines[call_line] = lines[call_line][..dot_col + anchor.qualifier.len]
	completion_content := completion_lines.join('\n')
	app.open_files[main_uri] = completion_content
	app.text = completion_content
	completion := app.operation_at_pos(.completion, Request{
		id:     46
		params: json2.encode(TextDocumentPositionParams{
			text_document: TextDocumentIdentifier{
				uri: main_uri
			}
			position:      Position{
				line: call_line
				char: dot_col + anchor.qualifier.len
			}
		},
			escape_unicode: true
		)
	})
	assert completion.result is CompletionList
	assert (completion.result as CompletionList).items.any(it.label == anchor.name)
}

fn test_integration_vlang_v_indexed_completion_and_receiver_definition_from_env() {
	configured_root := os.getenv('VLS_VLANG_V_REPO')
	if configured_root == '' {
		return
	}
	root := os.real_path(configured_root)
	main_file := os.join_path(root, 'cmd', 'v', 'v.v')
	content := os.read_file(main_file) or {
		assert false, 'failed to read ${main_file}: ${err}'
		return
	}
	lines := content.split_into_lines()
	module_anchor, compile_line := find_vlang_v_call_anchor(root, lines, vlang_v_module_call_anchors) or {
		assert false, 'no known module call anchor found in cmd/v/v.v'
		return
	}
	method_anchor, method_line := find_vlang_v_call_anchor(root, lines, vlang_v_method_call_anchors) or {
		assert false, 'no known method call anchor found in cmd/v/v.v'
		return
	}
	compile_dot_col := (lines[compile_line].index(module_anchor.qualifier) or { -1 }) + module_anchor.qualifier.len
	method_dot_col := (lines[method_line].index(method_anchor.qualifier) or { -1 }) + method_anchor.qualifier.len
	method_col := lines[method_line].index(method_anchor.name) or { -1 }
	assert compile_dot_col >= module_anchor.qualifier.len
	assert method_dot_col >= method_anchor.qualifier.len
	assert method_col >= 0

	mut app, scratch_project := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, scratch_project)
	}
	main_uri := path_to_uri(main_file)
	app.open_files[main_uri] = content
	app.workspace_roots = [root]

	module_completion := app.operation_at_pos(.completion, Request{
		id:     47
		method: 'textDocument/completion'
		params: json2.encode(TextDocumentPositionParams{
			text_document: TextDocumentIdentifier{
				uri: main_uri
			}
			position:      Position{
				line: compile_line
				char: compile_dot_col
			}
		},
			escape_unicode: true
		)
	})
	assert module_completion.result is CompletionList
	assert (module_completion.result as CompletionList).items.any(it.label == module_anchor.name)

	receiver_completion := app.operation_at_pos(.completion, Request{
		id:     48
		method: 'textDocument/completion'
		params: json2.encode(TextDocumentPositionParams{
			text_document: TextDocumentIdentifier{
				uri: main_uri
			}
			position:      Position{
				line: method_line
				char: method_dot_col
			}
		},
			escape_unicode: true
		)
	})
	assert receiver_completion.result is CompletionList
	assert (receiver_completion.result as CompletionList).items.any(it.label == method_anchor.name)

	definition := app.operation_at_pos(.definition, Request{
		id:     49
		method: 'textDocument/definition'
		params: json2.encode(TextDocumentPositionParams{
			text_document: TextDocumentIdentifier{
				uri: main_uri
			}
			position:      Position{
				line: method_line
				char: method_col + 2
			}
		},
			escape_unicode: true
		)
	})
	assert definition.result is Location
	location := definition.result as Location
	assert location.uri == path_to_uri(method_anchor.decl_path(root))
	expected_method_line := vlang_v_declaration_line(root, method_anchor) or {
		assert false, 'expected ${method_anchor.decl_text} declaration in ${method_anchor.decl_rel}'
		return
	}
	assert location.range.start.line == expected_method_line
}

fn test_integration_signature_help_request() {
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}

	test_file := os.join_path(project_dir, 'signature.v')
	content := 'module main\n\nfn greet(name string, age int) {}\n\nfn main() {\n\tgreet(\n}\n'
	integration_test_must_write_file(test_file, content)

	uri := path_to_uri(test_file)

	app.on_did_open(Request{
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
		},
			escape_unicode: true
		)
	})
	app.text = content
	app.open_files[uri] = content

	// Request signature help after opening paren
	request := Request{
		id:      3
		method:  'textDocument/signatureHelp'
		jsonrpc: '2.0'
		params:  json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      Position{
				line: 5
				char: 7
			} // After "greet("
		},
			escape_unicode: true
		)
	}

	response := app.operation_at_pos(.signature_help, request)
	assert response.id == 3
	// Must return the actual signature via the compiler-interop path, not null.
	assert response.result is SignatureHelp
	sh := response.result as SignatureHelp
	assert sh.signatures.len > 0
	assert sh.signatures[0].label.contains('greet')
}

fn test_integration_signature_help_with_params() {
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}

	test_file := os.join_path(project_dir, 'sig.v')
	content := 'module main\n\nfn add(a int, b int) int { return a + b }\n\nfn main() {\n\tadd(1, \n}\n'
	integration_test_must_write_file(test_file, content)

	uri := path_to_uri(test_file)
	app.text = content
	app.open_files[uri] = content

	// At second parameter position
	request := Request{
		id:     4
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      Position{
				line: 5
				char: 7
			}
		},
			escape_unicode: true
		)
	}

	response := app.operation_at_pos(.signature_help, request)
	assert response.id == 4
}

fn test_integration_temp_file_single() {
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}

	test_file := os.join_path(project_dir, 'single.v')
	content := 'module main\n\nfn main() {}\n'
	integration_test_must_write_file(test_file, content)

	uri := path_to_uri(test_file)

	// Only one file open - should use single file mode
	app.on_did_open(Request{
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
		},
			escape_unicode: true
		)
	})

	assert app.open_files.len == 1
}

fn test_integration_temp_file_multifile() {
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}

	file1 := os.join_path(project_dir, 'a.v')
	file2 := os.join_path(project_dir, 'b.v')

	integration_test_must_write_file(file1, 'module main\n\nfn a() {}\n')
	integration_test_must_write_file(file2, 'module main\n\nfn b() {}\n')

	uri1 := path_to_uri(file1)
	uri2 := path_to_uri(file2)

	app.on_did_open(Request{
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri1
			}
		},
			escape_unicode: true
		)
	})
	app.on_did_open(Request{
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri2
			}
		},
			escape_unicode: true
		)
	})

	// Multiple files - should use multi-file mode
	assert app.open_files.len == 2
}

fn test_integration_write_tracked_files() {
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}

	file1 := os.join_path(project_dir, 'main.v')
	integration_test_must_write_file(file1, 'module main\n\nfn main() {}\n')

	uri1 := path_to_uri(file1)
	app.open_files[uri1] = 'module main\n\nfn main() { changed }\n'

	temp_project := app.write_tracked_files_to_temp(project_dir) or {
		assert false, 'Failed to write tracked files: ${err}'
		return
	}
	defer {
		os.rmdir_all(temp_project) or {}
	}

	// Verify temp directory was created
	assert os.exists(temp_project)

	// Verify file was written with modified content
	temp_file := os.join_path(temp_project, 'main.v')
	if os.exists(temp_file) {
		written_content := os.read_file(temp_file) or { '' }
		assert written_content.contains('changed')
	}
}

fn test_integration_json_error_parsing() {
	// Test parsing of V compiler JSON error output
	json_output := '[{"path":"/test/file.v","message":"undefined identifier `foo`","line_nr":10,"col":5,"len":3}]'

	errors := json2.decode[[]JsonError](json_output) or {
		assert false, 'Failed to parse JSON errors: ${err}'
		return
	}

	assert errors.len == 1
	assert errors[0].path == '/test/file.v'
	assert errors[0].message == 'undefined identifier `foo`'
	assert errors[0].line_nr == 10
	assert errors[0].col == 5
	assert errors[0].len == 3
}

fn test_integration_json_error_parsing_empty() {
	json_output := '[]'

	errors := json2.decode[[]JsonError](json_output) or {
		assert false, 'Failed to parse empty JSON errors: ${err}'
		return
	}

	assert errors.len == 0
}

fn test_integration_json_error_parsing_multiple() {
	json_output := '[{"path":"/test/a.v","message":"error 1","line_nr":1,"col":1,"len":1},{"path":"/test/b.v","message":"error 2","line_nr":2,"col":2,"len":2}]'

	errors := json2.decode[[]JsonError](json_output) or {
		assert false, 'Failed to parse multiple JSON errors: ${err}'
		return
	}

	assert errors.len == 2
	assert errors[0].message == 'error 1'
	assert errors[1].message == 'error 2'
}

fn test_integration_json_error_with_special_chars() {
	json_output := '[{"path":"/test/file.v","message":"cannot use `string` as `int` in argument","line_nr":5,"col":10,"len":6}]'

	errors := json2.decode[[]JsonError](json_output) or {
		assert false, 'Failed to parse JSON errors with special chars: ${err}'
		return
	}

	assert errors.len == 1
	assert errors[0].message.contains('string')
	assert errors[0].message.contains('int')
}

fn test_integration_response_encoding() {
	response := Response{
		id:     42
		result: 'null'
	}

	encoded := encode_response_payload(response)

	// Should be valid JSON with required fields
	assert encoded.contains('"id":42')
	assert encoded.contains('"jsonrpc":"2.0"')
	assert encoded.contains('"result":null')
}

fn test_integration_notification_encoding() {
	notification := Notification{
		method: 'textDocument/publishDiagnostics'
		params: PublishDiagnosticsParams{
			uri:         'file:///test.v'
			diagnostics: [
				LSPDiagnostic{
					range:    LSPRange{
						start: Position{
							line: 0
							char: 0
						}
						end:   Position{
							line: 0
							char: 5
						}
					}
					message:  'test error'
					severity: 1
				},
			]
		}
	}

	encoded := json2.encode(notification, escape_unicode: true)

	assert encoded.contains('"method":"textDocument/publishDiagnostics"')
	assert encoded.contains('"jsonrpc":"2.0"')
	assert encoded.contains('"uri":"file:///test.v"')
	assert encoded.contains('"message":"test error"')
}

fn test_integration_begin_progress_without_client_support_emits_nothing() {
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}

	app.capture_output = true
	token := app.begin_progress('Searching workspace symbols…')

	assert token == ''
	assert app.captured_output.len == 0
}

fn test_integration_begin_progress_with_client_support_emits_create_and_begin() {
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}

	app.capture_output = true
	app.supports_work_done_progress = true
	token := app.begin_progress('Searching workspace symbols…')

	assert token != ''
	assert app.captured_output.len == 2
	assert app.captured_output[0].contains('"method":"window/workDoneProgress/create"')
	assert app.captured_output[0].contains('"token":"${token}"')
	assert app.captured_output[1].contains('"method":"\$/progress"')
	assert app.captured_output[1].contains('"kind":"begin"')
	assert app.captured_output[1].contains('"title":"Searching workspace symbols')
}

fn test_integration_completion_response_encoding() {
	details := [
		Detail{
			kind:   6
			label:  'println'
			detail: 'fn println(s string)'
		},
		Detail{
			kind:   6
			label:  'print'
			detail: 'fn print(s string)'
		},
	]

	response := Response{
		id:     1
		result: details
	}

	encoded := json2.encode(response, escape_unicode: true)
	assert encoded.contains('"label":"println"')
	assert encoded.contains('"label":"print"')
}

fn test_integration_location_response_encoding() {
	response := Response{
		id:     1
		result: Location{
			uri:   'file:///test/main.v'
			range: LSPRange{
				start: Position{
					line: 10
					char: 5
				}
				end:   Position{
					line: 10
					char: 15
				}
			}
		}
	}

	encoded := json2.encode(response, escape_unicode: true)
	assert encoded.contains('"uri":"file:///test/main.v"')
	assert encoded.contains('"line":10')
}

fn test_integration_signature_help_response_encoding() {
	response := Response{
		id:     1
		result: SignatureHelp{
			signatures:       [
				SignatureInformation{
					label:      'fn test(a int, b string)'
					parameters: [
						ParameterInformation{
							label: 'a int'
						},
						ParameterInformation{
							label: 'b string'
						},
					]
				},
			]
			active_signature: 0
			active_parameter: 1
		}
	}

	encoded := json2.encode(response, escape_unicode: true)
	assert encoded.contains('"activeSignature":0')
	assert encoded.contains('"activeParameter":1')
	assert encoded.contains('"label":"fn test(a int, b string)"')
}

fn test_integration_request_id_preserved() {
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}

	test_file := os.join_path(project_dir, 'test.v')
	content := 'module main\n\nfn main() {}\n'
	integration_test_must_write_file(test_file, content)

	uri := path_to_uri(test_file)
	app.text = content
	app.open_files[uri] = content

	// Test with different request IDs
	for id in [1, 42, 999, 0] {
		request := Request{
			id:     id
			method: 'textDocument/completion'
			params: json2.encode(Params{
				text_document: TextDocumentIdentifier{
					uri: uri
				}
				position:      Position{
					line: 2
					char: 0
				}
			},
				escape_unicode: true
			)
		}

		response := app.operation_at_pos(.completion, request)
		assert response.id == id
	}
}

fn test_integration_method_unknown_handling() {
	// Verify unknown methods are handled gracefully — only empty string is truly unknown now.
	assert Method.from_string('') == .unknown
	// workspace/executeCommand is now supported.
	assert Method.from_string('workspace/executeCommand') == .execute_command
}

fn test_integration_method_all_supported() {
	// Verify all supported methods are recognized
	supported := {
		'initialize':                          Method.initialize
		'initialized':                         Method.initialized
		'textDocument/didOpen':                Method.did_open
		'textDocument/didChange':              Method.did_change
		'textDocument/didClose':               Method.did_close
		'textDocument/didSave':                Method.did_save
		'textDocument/completion':             Method.completion
		'textDocument/definition':             Method.definition
		'textDocument/declaration':            Method.declaration
		'textDocument/typeDefinition':         Method.type_definition
		'textDocument/implementation':         Method.implementation
		'textDocument/signatureHelp':          Method.signature_help
		'textDocument/prepareRename':          Method.prepare_rename
		'workspace/symbol':                    Method.workspace_symbol
		'textDocument/rangeFormatting':        Method.range_formatting
		'textDocument/documentHighlight':      Method.document_highlight
		'textDocument/selectionRange':         Method.selection_range
		'textDocument/semanticTokens/range':   Method.semantic_tokens_range
		'workspace/didChangeWatchedFiles':     Method.did_change_watched_files
		'textDocument/codeLens':               Method.code_lens
		'codeLens/resolve':                    Method.code_lens_resolve
		'workspace/executeCommand':            Method.execute_command
		'textDocument/inlineValue':            Method.inline_value
		'textDocument/linkedEditingRange':     Method.linked_editing_range
		'workspace/willCreateFiles':           Method.will_create_files
		'workspace/willRenameFiles':           Method.will_rename_files
		'workspace/willDeleteFiles':           Method.will_delete_files
		'textDocument/onTypeFormatting':       Method.on_type_formatting
		'workspace/didChangeWorkspaceFolders': Method.workspace_did_change_workspace_folders
		'shutdown':                            Method.shutdown
		'exit':                                Method.exit
		r'$/setTrace':                         Method.set_trace
		r'$/cancelRequest':                    Method.cancel_request
	}

	for method_str, expected in supported {
		actual := Method.from_string(method_str)
		assert actual == expected, 'Method ${method_str} should be ${expected}, got ${actual}'
	}
}

fn test_integration_uri_path_edge_cases() {
	// Test various URI formats
	test_cases := [
		'file:///simple.v',
		'file:///path/to/file.v',
		'file:///path/with spaces/file.v',
		'file:///very/deep/nested/path/to/file.v',
	]

	for uri in test_cases {
		path := uri_to_path(uri)
		reconstructed := path_to_uri(path)
		// Should be able to convert back (approximately)
		assert reconstructed.contains('file://')
		assert reconstructed.contains('.v')
	}
}

fn test_integration_uri_special_characters() {
	// Paths with special characters
	paths := [
		'/home/user/project/main.v',
		'/tmp/test-file.v',
		'/path/with.dots/file.v',
	]

	for path in paths {
		uri := path_to_uri(path)
		back := uri_to_path(uri)
		assert back == path
	}
}

fn test_integration_full_lifecycle() {
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}

	// 1. Create test file
	test_file := os.join_path(project_dir, 'lifecycle.v')
	initial_content := 'module main\n\nfn main() {\n\t// initial\n}\n'
	integration_test_must_write_file(test_file, initial_content)
	uri := path_to_uri(test_file)

	// 2. Simulate initialize (verify capabilities)
	caps := Capabilities{
		capabilities: Capability{
			text_document_sync:      TextDocumentSyncOptions{
				open_close: true
				change:     1
			}
			completion_provider:     CompletionProvider{
				trigger_characters: ['.']
			}
			signature_help_provider: SignatureHelpOptions{
				trigger_characters: ['(', ',']
			}
			definition_provider:     true
		}
	}
	assert caps.capabilities.definition_provider == true

	// 3. Open document
	app.on_did_open(Request{
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
		},
			escape_unicode: true
		)
	})
	assert uri in app.open_files

	// 4. Make changes
	modified_content := 'module main\n\nfn helper() {}\n\nfn main() {\n\thelper()\n}\n'
	app.on_did_change(Request{
		params: json2.encode(Params{
			text_document:   TextDocumentIdentifier{
				uri: uri
			}
			content_changes: [ContentChange{
				text: modified_content
			}]
		},
			escape_unicode: true
		)
	})
	assert app.text == modified_content

	// 5. Request completion
	comp_response := app.operation_at_pos(.completion, Request{
		id:     1
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      Position{
				line: 5
				char: 2
			}
		},
			escape_unicode: true
		)
	})
	assert comp_response.id == 1

	// 6. Request definition
	def_response := app.operation_at_pos(.definition, Request{
		id:     2
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      Position{
				line: 5
				char: 2
			}
		},
			escape_unicode: true
		)
	})
	assert def_response.id == 2

	// 7. Verify final state
	assert app.open_files[uri] == modified_content
}

fn test_integration_shutdown_response() {
	// Verify shutdown response structure
	shutdown_resp := Response{
		id:     1
		result: 'null'
	}

	encoded := json2.encode(shutdown_resp, escape_unicode: true)
	assert encoded.contains('"id":1')
	assert encoded.contains('"result":"null"')
	assert encoded.contains('"jsonrpc":"2.0"')
	transport_encoded := encode_response_payload(shutdown_resp)
	assert transport_encoded.contains('"result":null')
}

fn test_integration_shutdown_cancels_diagnostics_before_response() {
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}
	app.capture_output = true
	mut scheduler := new_diagnostics_scheduler()
	app.diagnostics_scheduler = scheduler
	global_generation, generation := scheduler.next_generation('file:///shutdown.v')

	app.accept_shutdown(2)

	assert app.is_shutdown
	assert !scheduler.is_current('file:///shutdown.v', global_generation, generation)
	assert app.captured_output.len == 1
	assert app.captured_output[0].contains('"id":2')
}

fn test_integration_malformed_json_request_writes_parse_error_response() {
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}

	payload := '{"jsonrpc":"2.0","method":"initialize","params":'
	framed := integration_test_frame_message(payload)
	input_path := os.join_path(project_dir, 'malformed_lsp_input.txt')
	integration_test_must_write_file(input_path, framed)

	mut input := os.open(input_path) or {
		assert false, 'Failed to open malformed request input: ${err}'
		return
	}
	defer {
		input.close()
	}

	app.capture_output = true
	mut reader := io.new_buffered_reader(reader: input, cap: 1)
	app.handle_requests(mut reader)

	assert app.captured_output.len >= 1
	outbound := app.captured_output[0]
	assert outbound.contains('Content-Length: ')
	assert outbound.contains('"code":-32700')
	assert outbound.contains('"id":null')
}

fn test_integration_malformed_numeric_id_writes_parse_error_response() {
	// `12x` is not valid JSON, so it must be a Parse Error (-32700), not an
	// Invalid Request: only valid JSON with a disallowed id type is -32600.
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}

	payload := '{"jsonrpc":"2.0","id":12x,"method":"initialize","params":{}}'
	framed := integration_test_frame_message(payload)
	input_path := os.join_path(project_dir, 'malformed_numeric_id_input.txt')
	integration_test_must_write_file(input_path, framed)

	mut input := os.open(input_path) or {
		assert false, 'Failed to open malformed numeric id input: ${err}'
		return
	}
	defer {
		input.close()
	}

	app.capture_output = true
	mut reader := io.new_buffered_reader(reader: input, cap: 1)
	app.handle_requests(mut reader)

	assert app.captured_output.len >= 1
	outbound := app.captured_output[0]
	assert outbound.contains('"code":-32700')
	assert outbound.contains('"id":null')
}

fn test_integration_bool_id_writes_invalid_request_response() {
	// `true` is valid JSON but not a legal JSON-RPC id, so it must be an
	// Invalid Request (-32600), distinct from malformed JSON (-32700).
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}

	payload := '{"jsonrpc":"2.0","id":true,"method":"initialize","params":{}}'
	framed := integration_test_frame_message(payload)
	input_path := os.join_path(project_dir, 'bool_id_input.txt')
	integration_test_must_write_file(input_path, framed)

	mut input := os.open(input_path) or {
		assert false, 'Failed to open bool id input: ${err}'
		return
	}
	defer {
		input.close()
	}

	app.capture_output = true
	mut reader := io.new_buffered_reader(reader: input, cap: 1)
	app.handle_requests(mut reader)

	assert app.captured_output.len >= 1
	outbound := app.captured_output[0]
	assert outbound.contains('"code":-32600')
	assert outbound.contains('"id":null')
}

fn test_integration_bool_id_numeric_method_writes_invalid_request_response() {
	// Valid JSON with two defects at once (boolean id, numeric method) must
	// still be Invalid Request (-32600): only malformed JSON is -32700.
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}

	payload := '{"jsonrpc":"2.0","id":true,"method":123}'
	framed := integration_test_frame_message(payload)
	input_path := os.join_path(project_dir, 'bool_id_numeric_method_input.txt')
	integration_test_must_write_file(input_path, framed)

	mut input := os.open(input_path) or {
		assert false, 'Failed to open bool id numeric method input: ${err}'
		return
	}
	defer {
		input.close()
	}

	app.capture_output = true
	mut reader := io.new_buffered_reader(reader: input, cap: 1)
	app.handle_requests(mut reader)

	assert app.captured_output.len >= 1
	outbound := app.captured_output[0]
	assert outbound.contains('"code":-32600')
	assert outbound.contains('"id":null')
}

fn test_integration_valid_id_numeric_method_writes_invalid_request_response() {
	// Valid JSON with a valid id but a mistyped `method` is an Invalid
	// Request (-32600) that echoes the id, not a Parse Error.
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}

	payload := '{"jsonrpc":"2.0","id":1,"method":123}'
	framed := integration_test_frame_message(payload)
	input_path := os.join_path(project_dir, 'valid_id_numeric_method_input.txt')
	integration_test_must_write_file(input_path, framed)

	mut input := os.open(input_path) or {
		assert false, 'Failed to open valid id numeric method input: ${err}'
		return
	}
	defer {
		input.close()
	}

	app.capture_output = true
	mut reader := io.new_buffered_reader(reader: input, cap: 1)
	app.handle_requests(mut reader)

	assert app.captured_output.len >= 1
	outbound := app.captured_output[0]
	assert outbound.contains('"code":-32600')
	assert outbound.contains('"id":1')
}

fn test_integration_non_default_charset_content_type_header_is_rejected() {
	// LSP content must be UTF-8. A declared utf-16 charset is rejected with a
	// parse error rather than silently misdecoded (P0-11).
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}

	payload := '{"jsonrpc":"2.0","id":99,"method":"initialize","params":{}}'
	frame := 'Content-Length: ${payload.len}\r\nContent-Type: application/vscode-jsonrpc; charset=utf-16\r\n\r\n${payload}'
	input_path := os.join_path(project_dir, 'non_default_charset_header_input.txt')
	integration_test_must_write_file(input_path, frame)

	mut input := os.open(input_path) or {
		assert false, 'Failed to open non-default-charset header input: ${err}'
		return
	}
	defer {
		input.close()
	}

	app.capture_output = true
	mut reader := io.new_buffered_reader(reader: input, cap: 1)
	app.handle_requests(mut reader)

	assert app.captured_output.len >= 1
	outbound := app.captured_output[0]
	assert outbound.contains('"code":-32700')
	assert outbound.contains('"id":null')
}

fn test_integration_pre_initialize_request_rejected_with_server_not_initialized() {
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}

	payload := '{"jsonrpc":"2.0","id":1,"method":"textDocument/completion","params":{"textDocument":{"uri":"file:///tmp/a.v"},"position":{"line":0,"character":0}}}'
	framed := integration_test_frame_message(payload)
	input_path := os.join_path(project_dir, 'pre_init_request_input.txt')
	integration_test_must_write_file(input_path, framed)

	mut input := os.open(input_path) or {
		assert false, 'Failed to open pre-initialize request input: ${err}'
		return
	}
	defer {
		input.close()
	}

	app.capture_output = true
	mut reader := io.new_buffered_reader(reader: input, cap: 1)
	app.handle_requests(mut reader)

	assert app.captured_output.len >= 1
	outbound := app.captured_output[0]
	assert outbound.contains('"id":1')
	assert outbound.contains('"code":-32002')
	assert outbound.contains('"message":"Server not yet initialized"')
}

fn test_integration_pre_initialize_notification_is_ignored() {
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}

	did_open_before_init := '{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"file:///tmp/preinit.v","text":"module main"}}}'
	initialize := '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}'
	framed := integration_test_frame_message(did_open_before_init) + integration_test_frame_message(initialize)
	input_path := os.join_path(project_dir, 'pre_init_notification_input.txt')
	integration_test_must_write_file(input_path, framed)

	mut input := os.open(input_path) or {
		assert false, 'Failed to open pre-initialize notification input: ${err}'
		return
	}
	defer {
		input.close()
	}

	app.capture_output = true
	mut reader := io.new_buffered_reader(reader: input, cap: 1)
	app.handle_requests(mut reader)

	assert app.open_files.len == 0
	assert app.received_initialize
	assert app.captured_output.len == 1
	assert app.captured_output[0].contains('"id":1')
	assert app.captured_output[0].contains('"result"')
}

fn test_integration_initialized_notification_after_initialize_registers_watcher() {
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}

	initialize := '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{"workspace":{"didChangeWatchedFiles":{"dynamicRegistration":true}}}}}'
	initialized := '{"jsonrpc":"2.0","method":"initialized","params":{}}'
	framed := integration_test_frame_message(initialize) + integration_test_frame_message(initialized)
	input_path := os.join_path(project_dir, 'initialized_notification_input.txt')
	integration_test_must_write_file(input_path, framed)

	mut input := os.open(input_path) or {
		assert false, 'Failed to open initialized notification input: ${err}'
		return
	}
	defer {
		input.close()
	}

	app.capture_output = true
	mut reader := io.new_buffered_reader(reader: input, cap: 1)
	app.handle_requests(mut reader)

	// initialize response + client/registerCapability server-initiated request
	assert app.captured_output.len == 2
	assert app.captured_output[0].contains('"id":1')
	assert app.captured_output[0].contains('"result"')
	assert app.captured_output[1].contains('"method":"client/registerCapability"')
	assert app.captured_output[1].contains('"workspace/didChangeWatchedFiles"')
	assert app.captured_output[1].contains('"**/*.v"')
}

fn test_integration_initialized_notification_without_dynamic_support_skips_registration() {
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}

	initialize := '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}'
	initialized := '{"jsonrpc":"2.0","method":"initialized","params":{}}'
	framed := integration_test_frame_message(initialize) + integration_test_frame_message(initialized)
	input_path := os.join_path(project_dir, 'initialized_no_dynamic_support_input.txt')
	integration_test_must_write_file(input_path, framed)

	mut input := os.open(input_path) or {
		assert false, 'Failed to open initialized-without-dynamic-support input: ${err}'
		return
	}
	defer {
		input.close()
	}

	app.capture_output = true
	mut reader := io.new_buffered_reader(reader: input, cap: 1)
	app.handle_requests(mut reader)

	assert app.received_initialize
	assert !app.supports_dynamic_watched_files_registration
	assert app.captured_output.len == 1
	assert app.captured_output[0].contains('"id":1')
	assert app.captured_output[0].contains('"result"')
	assert !app.captured_output[0].contains('client/registerCapability')
}

fn test_integration_duplicate_initialized_sends_single_registration() {
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}

	initialize := '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{"workspace":{"didChangeWatchedFiles":{"dynamicRegistration":true}}}}}'
	initialized_1 := '{"jsonrpc":"2.0","method":"initialized","params":{}}'
	initialized_2 := '{"jsonrpc":"2.0","method":"initialized","params":{}}'
	framed := integration_test_frame_message(initialize) + integration_test_frame_message(initialized_1) + integration_test_frame_message(initialized_2)
	input_path := os.join_path(project_dir, 'duplicate_initialized_input.txt')
	integration_test_must_write_file(input_path, framed)

	mut input := os.open(input_path) or {
		assert false, 'Failed to open duplicate-initialized input: ${err}'
		return
	}
	defer {
		input.close()
	}

	app.capture_output = true
	mut reader := io.new_buffered_reader(reader: input, cap: 1)
	app.handle_requests(mut reader)

	// initialize response + exactly one client/registerCapability request
	assert app.captured_output.len == 2
	assert app.captured_output[0].contains('"id":1')
	assert app.captured_output[0].contains('"result"')
	assert app.captured_output[1].contains('"method":"client/registerCapability"')
	assert app.sent_watched_files_registration
}

fn test_integration_post_initialize_notification_updates_state() {
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}

	uri := path_to_uri(os.join_path(project_dir, 'postinit.v'))
	content := 'module main\n\nfn main() {}\n'
	initialize := '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}'
	did_open_after_init := '{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"${uri}","text":"${content}"}}}'
	framed := integration_test_frame_message(initialize) + integration_test_frame_message(did_open_after_init)
	input_path := os.join_path(project_dir, 'post_init_notification_input.txt')
	integration_test_must_write_file(input_path, framed)

	mut input := os.open(input_path) or {
		assert false, 'Failed to open post-initialize notification input: ${err}'
		return
	}
	defer {
		input.close()
	}

	app.capture_output = true
	mut reader := io.new_buffered_reader(reader: input, cap: 1)
	app.handle_requests(mut reader)

	assert app.received_initialize
	assert uri in app.open_files
	assert app.open_files[uri] == content
	assert app.text == content
	// initialize response, then a publishDiagnostics notification emitted on
	// didOpen (P0-07 item 10).
	assert app.captured_output.len == 2
	assert app.captured_output[0].contains('"id":1')
	assert app.captured_output[0].contains('"result"')
	assert app.captured_output[1].contains('textDocument/publishDiagnostics')
	assert app.captured_output[1].contains(uri)
}

fn test_integration_pre_initialize_cancel_request_is_ignored() {
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}

	cancel_before_init := '{"jsonrpc":"2.0","method":"\$/cancelRequest","params":{"id":99}}'
	initialize := '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}'
	framed := integration_test_frame_message(cancel_before_init) + integration_test_frame_message(initialize)
	input_path := os.join_path(project_dir, 'pre_init_cancel_input.txt')
	integration_test_must_write_file(input_path, framed)

	mut input := os.open(input_path) or {
		assert false, 'Failed to open pre-initialize cancel input: ${err}'
		return
	}
	defer {
		input.close()
	}

	app.capture_output = true
	mut reader := io.new_buffered_reader(reader: input, cap: 1)
	app.handle_requests(mut reader)

	// $/cancelRequest has no id so no error response should be emitted.
	// The server still processes initialize and emits a single response.
	assert app.captured_output.len == 1
	assert app.captured_output[0].contains('"id":1')
	assert app.captured_output[0].contains('"result"')
	assert app.received_initialize
}

fn test_integration_second_initialize_rejected_with_invalid_request() {
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}

	initialize_1 := '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}'
	initialize_2 := '{"jsonrpc":"2.0","id":2,"method":"initialize","params":{}}'
	framed := integration_test_frame_message(initialize_1) + integration_test_frame_message(initialize_2)
	input_path := os.join_path(project_dir, 'double_initialize_input.txt')
	integration_test_must_write_file(input_path, framed)

	mut input := os.open(input_path) or {
		assert false, 'Failed to open double-initialize request input: ${err}'
		return
	}
	defer {
		input.close()
	}

	app.capture_output = true
	mut reader := io.new_buffered_reader(reader: input, cap: 1)
	app.handle_requests(mut reader)

	assert app.captured_output.len >= 2
	first := app.captured_output[0]
	second := app.captured_output[1]
	assert first.contains('"id":1')
	assert first.contains('"result"')
	assert second.contains('"id":2')
	assert second.contains('"code":-32600')
	assert second.contains('"message":"Server already initialized"')
}

fn test_integration_post_shutdown_request_rejected_with_invalid_request() {
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}

	initialize := '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}'
	shutdown := '{"jsonrpc":"2.0","id":2,"method":"shutdown","params":{}}'
	completion_after_shutdown := '{"jsonrpc":"2.0","id":3,"method":"textDocument/completion","params":{"textDocument":{"uri":"file:///tmp/a.v"},"position":{"line":0,"character":0}}}'
	framed := integration_test_frame_message(initialize) + integration_test_frame_message(shutdown) + integration_test_frame_message(completion_after_shutdown)
	input_path := os.join_path(project_dir, 'post_shutdown_request_input.txt')
	integration_test_must_write_file(input_path, framed)

	mut input := os.open(input_path) or {
		assert false, 'Failed to open post-shutdown request input: ${err}'
		return
	}
	defer {
		input.close()
	}

	app.capture_output = true
	mut reader := io.new_buffered_reader(reader: input, cap: 1)
	app.handle_requests(mut reader)

	assert app.captured_output.len >= 3
	third := app.captured_output[2]
	assert third.contains('"id":3')
	assert third.contains('"code":-32600')
	assert third.contains('"message":"Server has been shut down"')
}

fn test_integration_exit_after_shutdown_emits_no_exit_response() {
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}

	initialize := '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}'
	shutdown := '{"jsonrpc":"2.0","id":2,"method":"shutdown","params":{}}'
	exit_notification := '{"jsonrpc":"2.0","method":"exit","params":{}}'
	framed := integration_test_frame_message(initialize) + integration_test_frame_message(shutdown) + integration_test_frame_message(exit_notification)
	input_path := os.join_path(project_dir, 'shutdown_exit_input.txt')
	integration_test_must_write_file(input_path, framed)

	mut input := os.open(input_path) or {
		assert false, 'Failed to open shutdown+exit input: ${err}'
		return
	}
	defer {
		input.close()
	}

	app.capture_output = true
	mut reader := io.new_buffered_reader(reader: input, cap: 1)
	app.handle_requests(mut reader)

	// initialize and shutdown produce responses; exit is a notification and must not.
	assert app.captured_output.len == 2
	assert app.captured_output[0].contains('"id":1')
	assert app.captured_output[1].contains('"id":2')
	assert app.is_shutdown
	assert app.exit_was_requested
}

fn test_integration_exit_without_shutdown_emits_no_response_and_sets_flag() {
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}

	exit_notification := '{"jsonrpc":"2.0","method":"exit","params":{}}'
	framed := integration_test_frame_message(exit_notification)
	input_path := os.join_path(project_dir, 'exit_without_shutdown_input.txt')
	integration_test_must_write_file(input_path, framed)

	mut input := os.open(input_path) or {
		assert false, 'Failed to open exit-without-shutdown input: ${err}'
		return
	}
	defer {
		input.close()
	}

	app.capture_output = true
	mut reader := io.new_buffered_reader(reader: input, cap: 1)
	app.handle_requests(mut reader)

	assert app.captured_output.len == 0
	assert !app.is_shutdown
	assert app.exit_was_requested
}

fn test_integration_completion_includes_sibling_pub_fn() {
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}

	// Two files in the same module: main.v triggers completion, utils.v has a pub fn
	main_file := os.join_path(project_dir, 'main.v')
	utils_file := os.join_path(project_dir, 'utils.v')

	main_content := 'module main\n\nfn main() {\n\thelper\n}\n'
	utils_content := 'module main\n\npub fn helper_from_sibling(x int) string {\n\treturn x.str()\n}\n'

	integration_test_must_write_file(main_file, main_content)
	integration_test_must_write_file(utils_file, utils_content)

	main_uri := path_to_uri(main_file)
	utils_uri := path_to_uri(utils_file)

	// Simulate both files being open in the editor
	app.open_files[main_uri] = main_content
	app.open_files[utils_uri] = utils_content
	app.text = main_content

	// Request completion at `helper` on line 3, col 1 (not after '.')
	response := app.operation_at_pos(.completion, Request{
		id:     1
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: main_uri
			}
			position:      Position{
				line: 3
				char: 1
			}
		},
			escape_unicode: true
		)
	})

	assert response.id == 1
	result := response.result
	assert result is CompletionList, 'Expected CompletionList, got ${typeof(result).name}'
	details := (result as CompletionList).items
	labels := details.map(it.label)
	assert 'helper_from_sibling' in labels, 'Expected helper_from_sibling in completion labels'
}

fn test_integration_completion_includes_private_sibling_fn() {
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}

	main_file := os.join_path(project_dir, 'main.v')
	utils_file := os.join_path(project_dir, 'utils.v')

	main_content := 'module main\n\nfn main() {\n\tpr\n}\n'
	// Plain fn (no pub) — should appear because it belongs to the same module
	utils_content := 'module main\n\nfn private_sibling() {}\n'

	integration_test_must_write_file(main_file, main_content)
	integration_test_must_write_file(utils_file, utils_content)

	main_uri := path_to_uri(main_file)
	utils_uri := path_to_uri(utils_file)

	app.open_files[main_uri] = main_content
	app.open_files[utils_uri] = utils_content
	app.text = main_content

	response := app.operation_at_pos(.completion, Request{
		id:     1
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: main_uri
			}
			position:      Position{
				line: 3
				char: 2
			}
		},
			escape_unicode: true
		)
	})

	assert response.id == 1
	result := response.result
	assert result is CompletionList, 'Expected CompletionList, got ${typeof(result).name}'
	details := (result as CompletionList).items
	labels := details.map(it.label)
	assert 'private_sibling' in labels, 'Expected private_sibling in completion labels'
}

fn test_integration_completion_includes_current_file_fns() {
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}

	test_file := os.join_path(project_dir, 'main.v')
	// File defines helper_local before main — trigger completion inside main
	content := 'module main\n\nfn helper_local() {}\n\nfn main() {\n\the\n}\n'

	integration_test_must_write_file(test_file, content)

	uri := path_to_uri(test_file)
	app.open_files[uri] = content
	app.text = content

	response := app.operation_at_pos(.completion, Request{
		id:     1
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      Position{
				line: 5 // inside fn main, after `he`
				char: 2
			}
		},
			escape_unicode: true
		)
	})

	assert response.id == 1
	result := response.result
	assert result is CompletionList, 'Expected CompletionList, got ${typeof(result).name}'
	details := (result as CompletionList).items
	labels := details.map(it.label)
	// helper_local is defined in the same file and must appear
	assert 'helper_local' in labels, 'Expected helper_local in completion labels'
}

fn test_integration_did_close_removes_tracked_file() {
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}

	test_file := os.join_path(project_dir, 'close_test.v')
	content := 'module main\n\nfn main() {}\n'
	integration_test_must_write_file(test_file, content)
	uri := path_to_uri(test_file)

	app.on_did_open(Request{
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
		},
			escape_unicode: true
		)
	})
	assert uri in app.open_files

	app.on_did_close(Request{
		params: json2.encode(DidCloseTextDocumentParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
		},
			escape_unicode: true
		)
	})

	assert uri !in app.open_files
}

fn test_integration_did_save_returns_diagnostics_notification() {
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}

	test_file := os.join_path(project_dir, 'save_test.v')
	content := 'module main\n\nfn main() {}\n'
	integration_test_must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content

	notification := app.on_did_save(Request{
		params: json2.encode(DidSaveTextDocumentParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
		},
			escape_unicode: true
		)
	}) or {
		assert false, 'Expected didSave to produce diagnostics notification'
		return
	}

	assert notification.method == 'textDocument/publishDiagnostics'
	assert notification.params.uri == uri
}

fn test_integration_prepare_rename_returns_symbol_range() {
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}

	// A v.mod forces the multifile overlay (relative paths) instead of the
	// single-file absolute path. The single-file `-line-info` form carries a
	// Windows drive colon (C:/...) that the compiler does not parse, so the
	// local lookup fails only on Windows without this project marker.
	integration_test_must_write_file(os.join_path(project_dir, 'v.mod'), "Module {\n\tname: 'testproj'\n}\n")
	app.workspace_roots = [project_dir]
	// The perf branch serves `-line-info` through the shared overlay cache.
	// The one-shot fallback mis-handles this single-file layout on Windows,
	// while the pooled V3 path (used by the passing rename tests) answers
	// from the same program copy the diagnostics use.
	app.v3_line_info_enabled = true

	test_file := os.join_path(project_dir, 'prepare_rename.v')
	content := 'module main\n\nfn main() {\n\tvalue := 1\n\tprintln(value)\n}\n'
	integration_test_must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content

	response := app.handle_prepare_rename(Request{
		id:     301
		method: 'textDocument/prepareRename'
		params: json2.encode(TextDocumentPositionParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      Position{
				line: 4
				char: 12
			}
		},
			escape_unicode: true
		)
	})

	assert response.id == 301
	assert response.result is PrepareRenameResult
	result := response.result as PrepareRenameResult
	assert result.placeholder == 'value'
	assert result.range.start.line == 4
}

fn test_integration_workspace_symbol_query_matches() {
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}

	test_file := os.join_path(project_dir, 'workspace_symbols.v')
	content := 'module main\n\nstruct Person {\n\tname string\n}\n\nfn helper_name() {}\n'
	integration_test_must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content

	response := app.handle_workspace_symbol(Request{
		id:     302
		method: 'workspace/symbol'
		params: json2.encode(WorkspaceSymbolParams{
			query: 'name'
		},
			escape_unicode: true
		)
	})

	assert response.id == 302
	assert response.result is []WorkspaceSymbol
	syms := response.result as []WorkspaceSymbol
	labels := syms.map(it.name)
	assert 'Person.name' in labels
	assert 'helper_name' in labels
}

fn test_integration_workspace_symbol_indexes_loose_module_sibling() {
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}

	open_file := os.join_path(project_dir, 'main.v')
	open_content := 'module main\n\nfn main() {}\n'
	integration_test_must_write_file(open_file, open_content)
	sibling_file := os.join_path(project_dir, 'sibling.v')
	integration_test_must_write_file(sibling_file, 'module main\n\nfn unopened_loose_symbol() {}\n')
	app.open_files[path_to_uri(open_file)] = open_content
	assert app.workspace_roots.len == 0
	assert find_project_root(project_dir) == ''

	response := app.handle_workspace_symbol(Request{
		id:     303
		method: 'workspace/symbol'
		params: json2.encode(WorkspaceSymbolParams{
			query: 'unopened_loose'
		},
			escape_unicode: true
		)
	})

	assert response.result is []WorkspaceSymbol
	syms := response.result as []WorkspaceSymbol
	assert syms.any(it.name == 'unopened_loose_symbol'
		&& it.location.uri == path_to_uri(sibling_file))
}

fn test_integration_alias_navigation_methods_preserve_id() {
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}

	test_file := os.join_path(project_dir, 'alias_nav.v')
	content := 'module main\n\nfn helper() {}\n\nfn main() {\n\thelper()\n}\n'
	integration_test_must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content
	app.text = content

	methods := [Method.declaration, Method.type_definition, Method.implementation]
	mut request_id := 410
	for m in methods {
		resp := app.operation_at_pos(m, Request{
			id:     request_id
			method: m.str()
			params: json2.encode(TextDocumentPositionParams{
				text_document: TextDocumentIdentifier{
					uri: uri
				}
				position:      Position{
					line: 5
					char: 2
				}
			},
				escape_unicode: true
			)
		})
		assert resp.id == request_id
		request_id++
	}
}

fn test_integration_capability_flags_for_new_features() {
	caps := Capability{
		text_document_sync:        TextDocumentSyncOptions{
			open_close: true
			change:     2
			save:       SaveOptions{
				include_text: true
			}
		}
		declaration_provider:      true
		type_definition_provider:  true
		implementation_provider:   true
		rename_provider:           RenameOptions{
			prepare_provider: true
		}
		workspace_symbol_provider: true
	}

	encoded := json2.encode(Capabilities{
		capabilities: caps
	},
		escape_unicode: true
	)

	assert encoded.contains('"save":{"includeText":true}')
	assert encoded.contains('"declarationProvider":true')
	assert encoded.contains('"typeDefinitionProvider":true')
	assert encoded.contains('"implementationProvider":true')
	assert encoded.contains('"renameProvider":{"prepareProvider":true}')
	assert encoded.contains('"workspaceSymbolProvider":true')
}

// --- P0-02 / P0-03: string ids, client responses, direction (end to end) ---

fn integration_run_frames(mut app App, project_dir string, name string, payloads []string) []string {
	mut framed := ''
	for p in payloads {
		framed += integration_test_frame_message(p)
	}
	input_path := os.join_path(project_dir, '${name}_input.txt')
	integration_test_must_write_file(input_path, framed)
	mut input := os.open(input_path) or {
		assert false, 'Failed to open ${name} input: ${err}'
		return []string{}
	}
	defer {
		input.close()
	}
	app.capture_output = true
	mut reader := io.new_buffered_reader(reader: input, cap: 1)
	app.handle_requests(mut reader)
	return app.captured_output
}

// integration_test_json_string escapes a value for embedding inside a JSON string
// literal. A native Windows path contains backslashes, and a raw one makes the
// whole payload undecodable: `\U` is an unknown escape sequence, so
// json2.decode fails and the server rejects `initialize` with InvalidParams.
// Real clients percent- or backslash-escape these, so the test must too.
fn integration_test_json_string(value string) string {
	encoded := json2.encode(value)
	return encoded[1..encoded.len - 1]
}

fn test_integration_sublime_text_lsp_handshake() {
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}
	root_uri := path_to_uri(project_dir)
	root_path := integration_test_json_string(project_dir)
	initialize := '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"processId":42,"clientInfo":{"name":"Sublime Text LSP","version":"2.13.0"},"locale":"en","rootUri":"${root_uri}","rootPath":"${root_path}","workspaceFolders":[{"uri":"${root_uri}","name":"test_project"}],"capabilities":{"general":{"positionEncodings":["utf-16"]},"workspace":{"workspaceFolders":true,"configuration":true,"didChangeWatchedFiles":{"dynamicRegistration":true,"relativePatternSupport":true}},"textDocument":{"synchronization":{"dynamicRegistration":true,"willSave":true,"willSaveWaitUntil":true,"didSave":true},"completion":{"dynamicRegistration":true,"completionItem":{"snippetSupport":true,"documentationFormat":["markdown","plaintext"]}},"hover":{"dynamicRegistration":true,"contentFormat":["markdown","plaintext"]},"publishDiagnostics":{"versionSupport":true}},"window":{"workDoneProgress":true}},"initializationOptions":{}}}'
	initialized := '{"jsonrpc":"2.0","method":"initialized","params":{}}'
	output := integration_run_frames(mut app, project_dir, 'sublime_handshake', [
		initialize,
		initialized,
	])

	assert app.received_initialize
	// Workspace roots are resolved from the folder URI, so they carry the '/'
	// separators a file URI uses. Compare against the URI's own path form rather
	// than the native one, which is backslash-separated on Windows.
	assert app.workspace_roots == [uri_to_path(root_uri)]
	assert app.position_encoding == .utf16
	assert app.supports_dynamic_watched_files_registration
	assert app.supports_work_done_progress
	assert output.len == 3
	assert output[0].contains('"id":1')
	assert output[0].contains('"positionEncoding":"utf-16"')
	assert output[0].contains('"serverInfo":{"name":"vls","version":"0.0.3"}')
	assert output[1].contains('"method":"workspace/configuration"')
	assert output[1].contains('"section":"vls"')
	assert output[2].contains('"method":"client/registerCapability"')
	assert output[2].contains('"workspace/didChangeWatchedFiles"')
}

fn test_integration_string_request_id_is_echoed() {
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}
	out := integration_run_frames(mut app, project_dir, 'string_id', [
		'{"jsonrpc":"2.0","id":"init-abc","method":"initialize","params":{}}',
	])
	assert out.len == 1
	// The exact string id must be echoed, not collapsed to 0.
	assert out[0].contains('"id":"init-abc"')
	assert !out[0].contains('"id":0')
	assert out[0].contains('"result"')
}

fn test_integration_initialize_advertises_runnable_code_lenses() {
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}
	out := integration_run_frames(mut app, project_dir, 'code_lens_capabilities', [
		'{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}',
	])
	assert out.len >= 1
	assert out[0].contains('"codeLensProvider":{"resolveProvider":true}')
	assert out[0].contains('"executeCommandProvider":{"commands":[')
	for command in ['vls.runFile', 'vls.runTests', 'vls.generateTest', 'vls.showReferences',
		'vls.pickReferences', 'vls.showImplementations', 'vls.showFields'] {
		assert out[0].contains(json2.encode(command))
	}
}

fn test_integration_client_response_is_consumed_not_dispatched() {
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}
	out := integration_run_frames(mut app, project_dir, 'client_resp', [
		'{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}',
		// A response to a server-initiated request: no method. Must be consumed
		// silently, never answered with MethodNotFound.
		'{"jsonrpc":"2.0","id":2,"result":null}',
	])
	// Only the initialize response should be emitted.
	assert out.len == 1
	assert out[0].contains('"id":1')
	assert !out.any(it.contains('-32601'))
}

fn test_integration_malformed_client_response_is_not_consumed() {
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}
	app.watched_files_registration_id = '2'
	out := integration_run_frames(mut app, project_dir, 'malformed_client_resp', [
		'{"jsonrpc":"2.0","id":2,"result":null garbage}',
	])

	assert out.len == 1
	assert out[0].contains('"code":-32700')
	assert out[0].contains('"id":null')
	assert !app.watched_files_active
	assert app.index_dir_needs_refresh(project_dir)
}

fn test_integration_notification_shaped_shutdown_is_dropped() {
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}
	out := integration_run_frames(mut app, project_dir, 'notif_shutdown', [
		'{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}',
		// shutdown is request-only; sent without an id it must be dropped, never
		// answered with a bogus id:0 response.
		'{"jsonrpc":"2.0","method":"shutdown"}',
	])
	assert out.len == 1
	assert out[0].contains('"id":1')
	assert !app.is_shutdown
}

fn test_integration_request_to_notification_only_method_is_invalid_request() {
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}
	out := integration_run_frames(mut app, project_dir, 'req_to_notif', [
		'{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}',
		// didOpen is a notification; sending it as a request (with id) must yield
		// an InvalidRequest error.
		'{"jsonrpc":"2.0","id":42,"method":"textDocument/didOpen","params":{"textDocument":{"uri":"file:///tmp/x.v","text":"module main"}}}',
	])
	assert out.len == 2
	assert out[1].contains('"id":42')
	assert out[1].contains('${jsonrpc_err_invalid_request}')
}

fn test_integration_string_id_cancel_does_not_collide_with_numeric_zero() {
	// Cancelling string id "a" must NOT mark numeric id 0 as cancelled, and a
	// different string id "b" must not collide with "a" (P0-02).
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}
	// Cancel string id "a" while a worker for that exact raw id is in flight.
	app.current_request_raw_id = ''
	app.line_info_cancels['"a"'] = &CancelFlag{}
	app.on_cancel_request(Request{
		method: '\$/cancelRequest'
		params: '{"id":"a"}'
	})
	// A numeric id-0 request is NOT cancelled by the string cancel.
	app.current_request_raw_id = '0'
	assert !app.request_is_cancelled(0)
	// A different string id "b" is NOT cancelled.
	app.current_request_raw_id = '"b"'
	assert !app.request_is_cancelled(0)
	// The exact string id "a" IS cancelled.
	app.current_request_raw_id = '"a"'
	assert app.request_is_cancelled(0)
}

fn test_integration_numeric_and_string_cancel_are_independent() {
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}
	// Cancel numeric id 7 while its worker is in flight.
	app.current_request_raw_id = ''
	app.line_info_cancels['7'] = &CancelFlag{}
	app.on_cancel_request(Request{
		method: '\$/cancelRequest'
		params: '{"id":7}'
	})
	app.current_request_raw_id = '7'
	assert app.request_is_cancelled(7)
	// A string id "7" is a different request and is not cancelled.
	app.current_request_raw_id = '"7"'
	assert !app.request_is_cancelled(0)
}

fn test_integration_numeric_cancel_ids_match_exact_raw_token() {
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}

	app.line_info_cancels['1.25'] = &CancelFlag{}
	app.on_cancel_request(Request{
		method: '\$/cancelRequest'
		params: '{"id":1.25}'
	})
	assert app.cancelled_requests.len == 0
	app.current_request_raw_id = '1.75'
	assert !app.request_is_cancelled(1)
	app.current_request_raw_id = '1.25'
	assert app.request_is_cancelled(1)
	assert app.consume_cancelled_request(1, app.current_request_raw_id)
	assert !app.request_is_cancelled(1)

	app.line_info_cancels['9223372036854775808'] = &CancelFlag{}
	app.on_cancel_request(Request{
		method: '\$/cancelRequest'
		params: '{"id":9223372036854775808}'
	})
	app.current_request_raw_id = '9223372036854775809'
	assert !app.request_is_cancelled(0)
	app.current_request_raw_id = '9223372036854775808'
	assert app.request_is_cancelled(0)
}

fn test_integration_cancelled_id_reuse_is_not_cancelled() {
	// A $/cancelRequest entry must not outlive the async worker it targeted:
	// once the worker answers, a later request reusing the id is a different
	// request and must not look cancelled. The worker answers through a
	// snapshot with private cancellation maps, so the loop consumes the entry
	// when it reaps the finished worker.
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}
	app.current_request_raw_id = ''
	flag := &CancelFlag{}
	app.line_info_cancels['7'] = flag
	app.on_cancel_request(Request{
		method: '\$/cancelRequest'
		params: '{"id":7}'
	})
	app.current_request_raw_id = '7'
	assert app.request_is_cancelled(7), 'the in-flight request is cancelled'
	// The worker for request 7 answered: the loop reaps its finished flag and
	// consumes the cancellation with it.
	flag.finish()
	app.purge_finished_line_info()
	assert !app.request_is_cancelled(7), 'a later request reusing id 7 is not cancelled'
	assert '7' !in app.cancelled_raw_ids, 'the consumed entry is gone'
}

fn test_integration_late_cancel_does_not_poison_reused_id() {
	// The loop reaps finished workers before reading the next message. A cancel
	// that arrives in that window has no request to stop, and must not mark the
	// id as cancelled for a later request that reuses it.
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}
	flag := &CancelFlag{}
	flag.finish()
	app.line_info_cancels['9'] = flag
	app.purge_finished_line_info()
	assert '9' !in app.line_info_cancels, 'the finished worker was reaped'

	app.current_request_raw_id = ''
	app.on_cancel_request(Request{
		method: '\$/cancelRequest'
		params: '{"id":9}'
	})
	assert '9' !in app.cancelled_raw_ids, 'a late cancel is ignored'
	app.current_request_raw_id = '9'
	assert !app.request_is_cancelled(9), 'a later request reusing id 9 still runs'
}

fn test_kill_diagnostics_child_stops_the_windows_child_tree() {
	$if !windows {
		return
	}
	// A cancelled pooled query must terminate its child instead of waiting for
	// the query timeout. taskkill /T is the Windows counterpart of SIGKILL.
	mut child := os.new_process('cmd')
	child.set_args(['/c', 'ping -n 30 127.0.0.1 > nul'])
	child.set_redirect_stdio()
	child.run()
	assert child.pid > 0, 'the child process started'
	kill_diagnostics_child(child.pid)
	child.wait()
	assert child.code != 0, 'a killed child does not exit successfully'
}

fn test_integration_diagnostics_contain_real_compiler_errors() {
	// Regression guard: the server must surface actual compiler errors, not an
	// empty diagnostics list (the compiler writes checker output to stderr).
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}
	test_file := os.join_path(project_dir, 'err.v')
	content := 'module main\n\nfn main() {\n\tx := undefined_thing\n}\n'
	integration_test_must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content

	notification := app.build_diagnostics_notification(uri, content)
	assert notification.params.diagnostics.len > 0
	assert notification.params.diagnostics.any(it.message.contains('undefined'))
	assert notification.params.diagnostics.any(it.severity == 1)
}

fn test_integration_initialize_advertises_every_implemented_feature() {
	mut app, project_dir := create_integration_test_env()
	defer {
		cleanup_integration_test_env(app, project_dir)
	}
	output := integration_run_frames(mut app, project_dir, 'all_capabilities', [
		'{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{"general":{"positionEncodings":["utf-8","utf-16"]}}}}',
	]).join('')

	assert output.contains('"positionEncoding":"utf-8"')
	assert output.contains('"openClose":true')
	assert output.contains('"change":2')
	assert output.contains('"willSaveWaitUntil":true')
	assert output.contains('"completionProvider"')
	assert output.contains('"signatureHelpProvider"')
	assert output.contains('"definitionProvider":true')
	assert output.contains('"declarationProvider":true')
	assert output.contains('"typeDefinitionProvider":true')
	assert output.contains('"implementationProvider":true')
	assert output.contains('"hoverProvider":true')
	assert output.contains('"referencesProvider":true')
	assert output.contains('"renameProvider":{"prepareProvider":true}')
	assert output.contains('"documentFormattingProvider":true')
	assert output.contains('"documentSymbolProvider":true')
	assert output.contains('"workspaceSymbolProvider":{"resolveProvider":true}')
	assert output.contains('"inlayHintProvider":{"resolveProvider":true}')
	assert output.contains('"codeActionProvider":true')
	assert output.contains('"semanticTokensProvider"')
	assert output.contains('"full":{"delta":true}')
	assert output.contains('"foldingRangeProvider":true')
	assert output.contains('"callHierarchyProvider":true')
	assert output.contains('"typeHierarchyProvider":true')
	assert output.contains('"inlineCompletionProvider":true')
	assert output.contains('"inlineValueProvider":true')
	assert output.contains('"documentHighlightProvider":true')
	assert output.contains('"selectionRangeProvider":true')
	assert output.contains('"workspaceFolders":{"supported":true,"changeNotifications":true}')
	assert output.contains('"serverInfo":{"name":"vls","version":"0.0.3"}')
}

struct IntegrationParityReply[T] {
	result T
}

fn integration_parity_request(id int, method string, params string) string {
	return '{"jsonrpc":"2.0","id":${id},"method":${json2.encode(method)},"params":${params}}'
}

fn integration_parity_notification(method string, params string) string {
	return '{"jsonrpc":"2.0","method":${json2.encode(method)},"params":${params}}'
}

fn integration_parity_result[T](output []string, id int) T {
	for framed in output {
		bodies := integration_test_parse_strict_frames(framed) or { panic(err) }
		for body in bodies {
			if extract_raw_id(body) or { '' } != id.str() || content_has_member(body, 'method') {
				continue
			}
			assert !content_has_member(body, 'error'), body
			assert !body.contains('"_type"'), body
			response := json2.decode[IntegrationParityReply[T]](body) or { panic(err) }
			return response.result
		}
	}
	panic('No transport response for request ${id}: ${output}')
}

fn integration_parity_position(source string, needle string, offset int) Position {
	start := source.index(needle) or { panic('Fixture is missing ${needle}') }
	return byte_offset_to_position(source, start + offset, .utf16)
}

fn integration_parity_document_position(uri string, position Position) string {
	return json2.encode(TextDocumentPositionParams{
		text_document: TextDocumentIdentifier{ uri: uri }
		position:      position
	})
}

// A full-buffer client requests suggestions, outline and highlighting
// together, then edits the declaration before the next batch of requests.
fn test_integration_declare_then_use_struct_over_transport() {
	mut app, project_dir := create_integration_test_env()
	defer { cleanup_integration_test_env(app, project_dir) }
	uri := path_to_uri(os.join_path(project_dir, 'main.v'))
	document := '{"uri":${json2.encode(uri)}}'
	caps := '{"textDocument":{"completion":{"completionItem":{"snippetSupport":true}}}}'
	mut messages := [
		integration_parity_request(1, 'initialize',
			'{"rootUri":${json2.encode(path_to_uri(project_dir))},"capabilities":${caps},"initializationOptions":{"diagnostics":false}}'),
		integration_parity_notification('initialized', '{}'),
		integration_parity_notification('textDocument/didOpen',
			'{"textDocument":{"uri":${json2.encode(uri)},"languageId":"v","version":1,"text":"module main"}}'),
	]
	head := 'module main\nstruct User {\n\t'
	body := ' string\n}\nfn main() {\n\tuser := User{}\n\tprintln(user.'
	for i, marked in ['module main\nstru|', head + 'nam|\n}', head + 'name str|\n}',
		head + 'name' + body + 'na|)\n}', head + 'title' + body + 'ti|)\n}'] {
		content := marked.replace('|', '')
		position := integration_parity_position(marked, '|', 0)
		id := 10 + i * 3
		messages << integration_parity_notification('textDocument/didChange',
			'{"textDocument":{"uri":${json2.encode(uri)},"version":${i + 2}},"contentChanges":[{"text":${json2.encode(content)}}]}')
		messages << integration_parity_request(id, 'textDocument/completion',
			integration_parity_document_position(uri, position))
		messages << integration_parity_request(id + 1, 'textDocument/documentSymbol',
			'{"textDocument":${document}}')
		messages << integration_parity_request(id + 2, 'textDocument/semanticTokens/full',
			'{"textDocument":${document}}')
	}
	output := integration_run_frames(mut app, project_dir, 'declare_then_use', messages)
	for i, expected in [['struct'], []string{}, ['string'], ['name'], ['title']] {
		id := 10 + i * 3
		list := integration_parity_result[CompletionList](output, id)
		assert list.items.map(it.label) == expected
		if i == 0 { assert (list.items[0].insert_text_format or { 0 }) == 2 }
		tree := integration_parity_result[[]DocumentSymbol](output, id + 1)
		if i >= 2 { assert tree.any(it.name == 'User') }
		if i >= 3 { assert tree[0].children.map(it.name) == expected }
		tokens := integration_parity_result[SemanticTokens](output, id + 2)
		assert tokens.data.len >= 5
	}
	assert !app.line_info_probe_done
}

fn test_integration_reference_code_lens_opens_usages() {
	for client_name in ['Sublime Text LSP', 'Visual Studio Code', 'Other editor'] {
		mut app, project_dir := create_integration_test_env()
		defer { cleanup_integration_test_env(app, project_dir) }
		decl := 'module main\n\nstruct Game {}\nfn (g Game) reset() {}\nfn (g Game) start() {}\n'
		calls := 'module main\n\nfn main() {\n\tg := Game{}\n\tg.reset()\n\tg.reset()\n\tg.start()\n}\n'
		decl_path := os.join_path(project_dir, 'game.v')
		calls_path := os.join_path(project_dir, 'main.v')
		integration_test_must_write_file(os.join_path(project_dir, 'v.mod'), "Module { name: 'game' }\n")
		integration_test_must_write_file(decl_path, decl)
		integration_test_must_write_file(calls_path, calls)
		uri := path_to_uri(decl_path)
		calls_uri := path_to_uri(calls_path)
		encoded_uri := json2.encode(uri)
		root := json2.encode(path_to_uri(project_dir))
		output := integration_run_frames(mut app, project_dir, 'reference_lens', [
			integration_parity_request(10, 'initialize', '{"rootUri":${root},"clientInfo":{"name":"${client_name}"},"capabilities":{"window":{"showDocument":{"support":true}}},"initializationOptions":{"diagnostics":false}}'),
			integration_parity_notification('textDocument/didOpen', '{"textDocument":{"uri":${encoded_uri},"languageId":"v","version":1,"text":${json2.encode(decl)}}}'),
			integration_parity_request(11, 'textDocument/codeLens', '{"textDocument":{"uri":${encoded_uri}}}'),
		])
		lenses := integration_parity_result[[]CodeLens](output, 11)
		multiple := lenses.filter(it.range.start.line == 3)
		single := lenses.filter(it.range.start.line == 4)
		assert multiple.len == 1 && multiple[0].command == none
		assert single.len == 1 && single[0].command == none
		app.captured_output.clear()
		resolved := integration_run_frames(mut app, project_dir, 'resolve_references', [
			integration_parity_request(12, 'codeLens/resolve', json2.encode(multiple[0])),
			integration_parity_request(14, 'codeLens/resolve', json2.encode(single[0])),
		])
		lens := integration_parity_result[CodeLens](resolved, 12)
		command := lens.command or { panic('Missing reference command') }
		assert command.title == '2 references'
		if client_name == 'Sublime Text LSP' {
			assert command.command == 'editor.action.showReferences'
			args := command.arguments or { panic('Missing reference command arguments') }
			assert args.len == 3 && args[0] == json2.Any(uri)
			position := json2.decode[Position](json2.encode(args[1])) or { panic(err) }
			assert position == lens.range.start
			locations := json2.decode[[]Location](json2.encode(args[2])) or { panic(err) }
			assert locations.len == 2
			assert locations.all(it.uri == calls_uri)
			assert locations.any(it.range.start == Position{ line: 4, char: 3 })
			assert locations.any(it.range.start == Position{ line: 5, char: 3 })
			continue
		}
		if client_name == 'Visual Studio Code' {
			assert command.command == 'editor.action.findReferences'
			args := command.arguments or { panic('Missing VS Code command arguments') }
			assert args.len == 2
			resource := args[0] as map[string]json2.Any
			assert (resource[r'$mid'] or { panic('Missing URI type') }).int() == 1
			assert (resource['scheme'] or { panic('Missing URI scheme') }) == json2.Any('file')
			assert (resource['path'] or { panic('Missing URI path') }) == json2.Any(percent_decode(uri.all_after('file://')))
			position := args[1] as map[string]json2.Any
			assert (position['lineNumber'] or { panic('Missing line') }).int() == lens.range.start.line + 1
			assert (position['column'] or { panic('Missing column') }).int() == lens.range.start.char + 1

			single_lens := integration_parity_result[CodeLens](resolved, 14)
			single_command := single_lens.command or { panic('Missing single-reference command') }
			assert single_command.title == '1 reference'
			assert single_command.command == 'vls.pickReferences'
			app.captured_output.clear()
			clicked := integration_run_frames(mut app, project_dir, 'jump_to_reference', [
				integration_parity_request(13, 'workspace/executeCommand', json2.encode(single_command)),
			])
			assert !clicked.any(it.contains('"method":"window/showMessageRequest"'))
			opened := clicked.filter(it.contains('"method":"window/showDocument"'))
			assert opened.len == 1, clicked.str()
			assert opened[0].contains('"uri":${json2.encode(calls_uri)}')
			assert opened[0].contains('"selection":{"start":{"line":6,"character":3}')
			continue
		}
		assert command.command == 'vls.pickReferences'
		app.captured_output.clear()
		picker_id := app.next_request_id
		picked := integration_run_frames(mut app, project_dir, 'pick_reference', [
			integration_parity_request(13, 'workspace/executeCommand', json2.encode(command)),
			'{"jsonrpc":"2.0","id":${picker_id},"result":{"title":"main.v:6:4"}}',
		])
		picker := picked.filter(it.contains('"method":"window/showMessageRequest"'))
		assert picker.len == 1, picked.str()
		assert picker[0].contains('"title":"main.v:5:4"')
		assert picker[0].contains('"title":"main.v:6:4"')
		assert picked.any(it.contains('"id":13,"result":null')), picked.str()
		opened := picked.filter(it.contains('"method":"window/showDocument"'))
		assert opened.len == 1, picked.str()
		assert opened[0].contains('"uri":${json2.encode(calls_uri)}')
		assert opened[0].contains('"selection":{"start":{"line":5,"character":3}')
		assert app.reference_picker_choices.len == 0
	}
}

fn test_integration_package_jumps_with_visible_navigation_lenses() {
	mut app, project_dir := create_integration_test_env()
	defer { cleanup_integration_test_env(app, project_dir) }
	root := os.dir(project_dir)
	integration_test_must_write_file(os.join_path(root, 'v.mod'), "Module { name: 'nav' }\n")
	source := 'import drawing\nimport randomizer\n\nfn main() { drawing.paint() }\n'
	main_path := os.join_path(project_dir, 'main.v')
	integration_test_must_write_file(main_path, source)
	main_uri := path_to_uri(main_path)
	output_root := json2.encode(path_to_uri(project_dir))
	mut messages := [
		integration_parity_request(1, 'initialize', '{"rootUri":${output_root},"clientInfo":{"name":"Sublime Text LSP"},"capabilities":{"window":{"showDocument":{"support":true}}},"initializationOptions":{"diagnostics":false}}'),
		integration_parity_notification('textDocument/didOpen', '{"textDocument":{"uri":${json2.encode(main_uri)},"languageId":"v","version":1,"text":${json2.encode(source)}}}'),
	]
	mut target_uris := []string{}
	for i, name in ['drawing', 'randomizer'] {
		dir := os.join_path(root, name)
		integration_test_must_mkdir_all(dir)
		path := os.join_path(dir, '${name}.v')
		content := 'module ${name}\n\npub struct Item {}\n\npub fn paint() {}\n'
		integration_test_must_write_file(path, content)
		uri := path_to_uri(path)
		target_uris << uri
		messages << integration_parity_request(2 + i * 2, 'textDocument/definition',
			integration_parity_document_position(main_uri, Position{ line: i, char: 8 }))
		messages << integration_parity_notification('textDocument/didOpen', '{"textDocument":{"uri":${json2.encode(uri)},"languageId":"v","version":1,"text":${json2.encode(content)}}}')
		messages << integration_parity_request(3 + i * 2, 'textDocument/codeLens', '{"textDocument":{"uri":${json2.encode(uri)}}}')
	}
	initial := integration_run_frames(mut app, project_dir, 'package_jumps', messages)
	mut resolves := []string{}
	mut id := 10
	mut paint_id := -1
	for i, uri in target_uris {
		assert integration_parity_result[Location](initial, 2 + i * 2).uri == uri
		for lens in integration_parity_result[[]CodeLens](initial, 3 + i * 2) {
			if lens.data == none { continue }
			if i == 0 && lens.range.start.line == 4 {
				paint_id = id
			}
			resolves << integration_parity_request(id, 'codeLens/resolve', json2.encode(lens))
			id++
		}
	}
	resolves << integration_parity_request(id, 'textDocument/definition',
		integration_parity_document_position(main_uri, Position{ char: 8 }))
	app.captured_output.clear()
	resolved := integration_run_frames(mut app, project_dir, 'package_lenses', resolves)
	mut commands := []Command{}
	for lens_id in 10 .. id {
		lens := integration_parity_result[CodeLens](resolved, lens_id)
		commands << (lens.command or { panic('Missing package navigation command') })
	}
	assert commands.any(it.command == 'vls.pickReferences' && it.title == 'Find references')
	assert commands.any(it.command == 'vls.showSuperinterfaces' && it.title == 'Find superinterfaces')
	assert app.indexed_dirs.len == 0, 'Opening a package must not index its enclosing project to count lenses'
	assert integration_parity_result[Location](resolved, id).uri == target_uris[0]

	assert paint_id >= 10
	app.captured_output.clear()
	clicked := integration_run_frames(mut app, project_dir, 'package_references', [
		integration_parity_request(id + 1, 'workspace/executeCommand',
			json2.encode(commands[paint_id - 10])),
	])
	opened := clicked.filter(it.contains('"method":"window/showDocument"'))
	assert opened.len == 1, clicked.str()
	assert opened[0].contains('"uri":${json2.encode(main_uri)}')
}

fn test_integration_parity_feature_requests_resolve_over_transport() {
	mut app, project_dir := create_integration_test_env()
	defer {
		app.cancel_session_work()
		app.stop_diagnostics_servers()
		app.stop_v3_queries()
		app.stop_index_refresh()
		cleanup_integration_test_env(app, project_dir)
	}
	content := [
		'module main',
		'interface Greeter {',
		'\tgreet(name string) string',
		'}',
		'struct Person {',
		'\tname string',
		'}',
		'fn (p Person) greet(name string) string {',
		'\treturn p.name + name',
		'}',
		'// hello advances its argument.',
		'fn hello(value int) int {',
		'\treturn value + 1',
		'}',
		'const limit = 3',
		'fn main() {',
		"\tperson := Person{name: 'Ada'}",
		'\tcount := 1',
		"\tprintln(person.greet('friend'))",
		'\tprintln(hello(count))',
		'}',
		'fn inline_case() {',
		'\tcounter := 1',
		'\tco := 2',
		'\tprintln(counter + co)',
		'}',
	].join('\n') + '\n'
	file := os.join_path(project_dir, 'main.v')
	integration_test_must_write_file(file, content)
	integration_test_must_write_file(os.join_path(project_dir, 'v.mod'), "Module { name: 'parity' }\n")
	uri := path_to_uri(file)
	doc := TextDocumentIdentifier{ uri: uri }
	doc_json := '{"textDocument":${json2.encode(doc)}}'
	full := LSPRange{ end: Position{ line: content.count('\n') } }
	hello_call := integration_parity_position(content, 'println(hello', 'println(he'.len)
	greeter_pos := integration_parity_position(content, 'interface Greeter', 'interface Gr'.len)
	person_pos := integration_parity_position(content, 'struct Person', 'struct Pe'.len)
	inline_pos := integration_parity_position(content, 'println(counter + co)', 'println(counter + co'.len)
	stop := integration_parity_position(content, 'println(hello(count))', 'println(hello(count))'.len)
	output := integration_run_frames(mut app, project_dir, 'parity_initial', [
		integration_parity_request(1, 'initialize', '{"rootUri":${json2.encode(path_to_uri(project_dir))},"capabilities":{},"initializationOptions":{"diagnostics":false}}'),
		integration_parity_notification('initialized', '{}'),
		integration_parity_notification('textDocument/didOpen', '{"textDocument":{"uri":${json2.encode(uri)},"languageId":"v","version":1,"text":${json2.encode(content)}}}'),
		integration_parity_request(10, 'textDocument/completion', integration_parity_document_position(uri, hello_call)),
		integration_parity_request(11, 'textDocument/inlayHint', json2.encode(InlayHintParams{ text_document: doc, range: full })),
		integration_parity_request(12, 'workspace/symbol', '{"query":"hello"}'),
		integration_parity_request(13, 'textDocument/codeLens', doc_json),
		integration_parity_request(14, 'textDocument/semanticTokens/full', doc_json),
		integration_parity_request(15, 'textDocument/prepareTypeHierarchy', integration_parity_document_position(uri, greeter_pos)),
		integration_parity_request(16, 'textDocument/prepareTypeHierarchy', integration_parity_document_position(uri, person_pos)),
		integration_parity_request(17, 'textDocument/typeDefinition', integration_parity_document_position(uri, integration_parity_position(content, 'person.greet', 2))),
		integration_parity_request(18, 'textDocument/implementation', integration_parity_document_position(uri, greeter_pos)),
		integration_parity_request(19, 'textDocument/inlineCompletion', integration_parity_document_position(uri, inline_pos)),
		integration_parity_request(20, 'textDocument/inlineValue', '{"textDocument":${json2.encode(doc)},"range":${json2.encode(full)},"context":{"frameId":1,"stoppedLocation":${json2.encode(LSPRange{ start: stop, end: stop })}}}'),
	])
	completion := integration_parity_result[CompletionList](output, 10)
	hello_items := completion.items.filter(it.label == 'hello')
	assert hello_items.len == 1
	assert hello_items[0].data != none
	hints := integration_parity_result[[]InlayHint](output, 11).filter(it.data != none)
	assert hints.len > 0
	symbols := integration_parity_result[[]WorkspaceSymbol](output, 12)
	assert symbols.len == 1 && symbols[0].name == 'hello'
	lenses := integration_parity_result[[]CodeLens](output, 13).filter(it.data != none
		&& it.range.start.line == integration_parity_position(content, 'fn hello', 0).line)
	assert lenses.len == 1
	tokens := integration_parity_result[SemanticTokens](output, 14)
	assert tokens.data.len >= 5
	greeters := integration_parity_result[[]CallHierarchyItem](output, 15)
	people := integration_parity_result[[]CallHierarchyItem](output, 16)
	assert greeters.len == 1 && greeters[0].name == 'Greeter'
	assert people.len == 1 && people[0].name == 'Person'
	definitions := integration_parity_result[[]Location](output, 17)
	assert definitions.len == 1 && definitions[0].range.start.line == person_pos.line
	implementations := integration_parity_result[[]Location](output, 18)
	assert implementations.any(it.range.start.line == person_pos.line && it.uri == uri)
	inline_items := integration_parity_result[[]PresentationInlineCompletionItem](output, 19)
	assert inline_items.any(it.insert_text == 'unter' && it.range.start == inline_pos)
	values := integration_parity_result[[]PresentationInlineValue](output, 20)
	assert values.any((it.variable_name or { '' }) == 'count')
	assert values.all(it.case_sensitive_lookup or { false })
	assert values.all(it.text == none)

	app.captured_output.clear()
	resolved := integration_run_frames(mut app, project_dir, 'parity_resolve', [
		integration_parity_request(30, 'completionItem/resolve', json2.encode(hello_items[0])),
		integration_parity_request(31, 'inlayHint/resolve', json2.encode(hints[0])),
		integration_parity_request(32, 'workspaceSymbol/resolve', json2.encode(symbols[0])),
		integration_parity_request(33, 'codeLens/resolve', json2.encode(lenses[0])),
		integration_parity_request(34, 'textDocument/semanticTokens/full/delta', json2.encode(SemanticTokensDeltaParams{ text_document: doc, previous_result_id: tokens.result_id or { panic('Missing token id') } })),
		integration_parity_request(35, 'typeHierarchy/subtypes', json2.encode(TypeHierarchyParams{ item: greeters[0] })),
		integration_parity_request(36, 'typeHierarchy/supertypes', json2.encode(TypeHierarchyParams{ item: people[0] })),
	])
	completed := integration_parity_result[Detail](resolved, 30)
	assert completed.label == 'hello'
	assert completed.documentation.contains('hello advances')
	assert completed.insert_text == hello_items[0].insert_text
	assert completed.additional_text_edits == hello_items[0].additional_text_edits
	resolved_hint := integration_parity_result[InlayHint](resolved, 31)
	assert resolved_hint.position == hints[0].position
	assert (resolved_hint.tooltip or { '' }) != ''
	assert integration_parity_result[WorkspaceSymbol](resolved, 32) == symbols[0]
	lens := integration_parity_result[CodeLens](resolved, 33)
	command := lens.command or { panic('Reference lens was not resolved') }
	assert command.command == 'vls.showReferences'
	assert command.title == '1 reference'
	unchanged := integration_parity_result[SemanticTokensDelta](resolved, 34)
	assert unchanged.edits.len == 0
	assert integration_parity_result[[]CallHierarchyItem](resolved, 35).any(it.name == 'Person')
	assert integration_parity_result[[]CallHierarchyItem](resolved, 36).any(it.name == 'Greeter')

	changed := content.replace('count := 1', 'count := 123')
	app.captured_output.clear()
	changed_output := integration_run_frames(mut app, project_dir, 'parity_changed', [
		integration_parity_notification('textDocument/didChange', '{"textDocument":{"uri":${json2.encode(uri)},"version":2},"contentChanges":[{"text":${json2.encode(changed)}}]}'),
		integration_parity_request(40, 'textDocument/semanticTokens/full/delta', json2.encode(SemanticTokensDeltaParams{ text_document: doc, previous_result_id: unchanged.result_id })),
		integration_parity_request(41, 'workspace/executeCommand', json2.encode(command)),
	])
	delta := integration_parity_result[SemanticTokensDelta](changed_output, 40)
	assert delta.edits.len > 0
	references := integration_parity_result[[]Location](changed_output, 41)
	assert references.len == 1 && references[0].range.start.line == hello_call.line
	mut rebuilt := tokens.data.clone()
	for i := delta.edits.len - 1; i >= 0; i-- {
		edit := delta.edits[i]
		mut next := rebuilt[..edit.start].clone()
		next << edit.data
		next << rebuilt[edit.start + edit.delete_count..]
		rebuilt = next.clone()
	}
	app.captured_output.clear()
	final_output := integration_run_frames(mut app, project_dir, 'parity_full', [
		integration_parity_request(50, 'textDocument/semanticTokens/full', doc_json),
		integration_parity_request(51, 'shutdown', 'null'),
	])
	assert rebuilt == integration_parity_result[SemanticTokens](final_output, 50).data
}

fn test_integration_parity_file_operations_update_workspace_over_transport() {
	mut app, project_dir := create_integration_test_env()
	defer {
		app.cancel_session_work()
		app.stop_diagnostics_servers()
		app.stop_v3_queries()
		app.stop_index_refresh()
		cleanup_integration_test_env(app, project_dir)
	}
	integration_test_must_write_file(os.join_path(project_dir, 'v.mod'), "Module { name: 'parity' }\n")
	old_dir := os.join_path(project_dir, 'oldmod')
	new_dir := os.join_path(project_dir, 'newmod')
	integration_test_must_mkdir_all(old_dir)
	old_file := os.join_path(old_dir, 'value.v')
	new_file := os.join_path(new_dir, 'value.v')
	integration_test_must_write_file(old_file, 'module oldmod\npub fn value() int { return 1 }\n')
	main_file := os.join_path(project_dir, 'main.v')
	integration_test_must_write_file(main_file, 'module main\nimport oldmod\nfn main() { println(oldmod.value()) }\n')
	main_uri := path_to_uri(main_file)
	moves := json2.encode(RenameFilesParams{ files: [FileRenameItem{ old_uri: path_to_uri(old_file), new_uri: path_to_uri(new_file) }] })
	output := integration_run_frames(mut app, project_dir, 'parity_file_start', [
		integration_parity_request(1, 'initialize', '{"rootUri":${json2.encode(path_to_uri(project_dir))},"capabilities":{},"initializationOptions":{"diagnostics":false}}'),
		integration_parity_notification('initialized', '{}'),
		integration_parity_request(10, 'workspace/willRenameFiles', moves),
		integration_parity_request(11, 'workspace/willCreateFiles', '{"files":[{"uri":${json2.encode(path_to_uri(new_file))}}]}'),
		integration_parity_request(12, 'workspace/willDeleteFiles', '{"files":[{"uri":${json2.encode(path_to_uri(old_file))}}]}'),
	])
	edit := integration_parity_result[WorkspaceEdit](output, 10)
	main_edits := edit.changes[main_uri]
	assert main_edits.any(it.new_text.contains('newmod'))
	assert integration_parity_result[json2.Any](output, 11) is json2.Null
	assert integration_parity_result[json2.Any](output, 12) is json2.Null
	os.mv(old_dir, new_dir) or { panic(err) }
	app.captured_output.clear()
	renamed := integration_run_frames(mut app, project_dir, 'parity_file_rename', [
		integration_parity_notification('workspace/didRenameFiles', moves),
		integration_parity_request(20, 'workspace/symbol', '{"query":"value"}'),
	])
	assert integration_parity_result[[]WorkspaceSymbol](renamed, 20).any(it.location.uri == path_to_uri(new_file))
	added_file := os.join_path(project_dir, 'added.v')
	moved_file := os.join_path(project_dir, 'moved.v')
	integration_test_must_write_file(added_file, 'module main\nfn created_marker() {}\n')
	app.captured_output.clear()
	created := integration_run_frames(mut app, project_dir, 'parity_file_create', [
		integration_parity_notification('workspace/didCreateFiles', '{"files":[{"uri":${json2.encode(path_to_uri(added_file))}}]}'),
		integration_parity_request(30, 'workspace/symbol', '{"query":"created_marker"}'),
	])
	assert integration_parity_result[[]WorkspaceSymbol](created, 30).any(it.location.uri == path_to_uri(added_file))
	os.mv(added_file, moved_file) or { panic(err) }
	app.captured_output.clear()
	moved := integration_run_frames(mut app, project_dir, 'parity_file_move', [
		integration_parity_notification('workspace/didRenameFiles', json2.encode(RenameFilesParams{ files: [FileRenameItem{ old_uri: path_to_uri(added_file), new_uri: path_to_uri(moved_file) }] })),
		integration_parity_request(40, 'workspace/symbol', '{"query":"created_marker"}'),
	])
	moved_symbols := integration_parity_result[[]WorkspaceSymbol](moved, 40)
	assert moved_symbols.len == 1 && moved_symbols[0].location.uri == path_to_uri(moved_file)
	os.rm(moved_file) or { panic(err) }
	app.captured_output.clear()
	deleted := integration_run_frames(mut app, project_dir, 'parity_file_delete', [
		integration_parity_notification('workspace/didDeleteFiles', '{"files":[{"uri":${json2.encode(path_to_uri(moved_file))}}]}'),
		integration_parity_request(50, 'workspace/symbol', '{"query":"created_marker"}'),
		integration_parity_request(51, 'shutdown', 'null'),
	])
	assert integration_parity_result[[]WorkspaceSymbol](deleted, 50).len == 0
}

fn test_integration_parity_workspace_configuration_response_over_transport() {
	mut app, project_dir := create_integration_test_env()
	defer {
		app.stop_index_refresh()
		cleanup_integration_test_env(app, project_dir)
	}
	output := integration_run_frames(mut app, project_dir, 'parity_config_initial', [
		integration_parity_request(1, 'initialize', '{"rootUri":${json2.encode(path_to_uri(project_dir))},"capabilities":{"workspace":{"configuration":true}}}'),
		integration_parity_notification('initialized', '{}'),
	])
	assert output.any(it.contains('"method":"workspace/configuration"'))
	first_id := app.configuration_request_id
	assert first_id != ''
	app.captured_output.clear()
	integration_run_frames(mut app, project_dir, 'parity_config_response', [
		'{"jsonrpc":"2.0","id":${first_id},"result":[{"inlayHints":false,"presentation":{"enumValues":false}}]}',
	])
	assert !app.inlay_hints_enabled
	assert !app.presentation_options.enum_values
	assert app.captured_output.len == 0
	integration_run_frames(mut app, project_dir, 'parity_config_changed', [
		integration_parity_notification('workspace/didChangeConfiguration', '{"settings":null}'),
	])
	second_id := app.configuration_request_id
	assert second_id != '' && second_id != first_id
	app.captured_output.clear()
	integration_run_frames(mut app, project_dir, 'parity_config_reset', [
		'{"jsonrpc":"2.0","id":${second_id},"result":[null]}',
		integration_parity_request(10, 'shutdown', 'null'),
	])
	assert app.inlay_hints_enabled
	assert app.presentation_options.enum_values
}

fn test_integration_reference_code_lens_counts_type_qualifiers() {
	mut app, project_dir := create_integration_test_env()
	defer { cleanup_integration_test_env(app, project_dir) }
	src := 'module main\n\nenum Kind {\n\ta\n\tb\n}\n\nstruct Game {\n\tkind Kind\n}\n\nfn Game.new() &Game {\n\treturn &Game{\n\t\tkind: Kind.a\n\t}\n}\n\nfn main() {\n\tg := Game.new()\n\tk := Kind.b\n\tprintln(g.kind == k)\n}\n'
	path := os.join_path(project_dir, 'main.v')
	integration_test_must_write_file(os.join_path(project_dir, 'v.mod'), "Module { name: 'game' }\n")
	integration_test_must_write_file(path, src)
	uri := path_to_uri(path)
	encoded_uri := json2.encode(uri)
	root := json2.encode(path_to_uri(project_dir))
	output := integration_run_frames(mut app, project_dir, 'reference_lens_qualifiers', [
		integration_parity_request(10, 'initialize', '{"rootUri":${root},"clientInfo":{"name":"Visual Studio Code"},"capabilities":{"window":{"showDocument":{"support":true}}},"initializationOptions":{"diagnostics":false}}'),
		integration_parity_notification('textDocument/didOpen', '{"textDocument":{"uri":${encoded_uri},"languageId":"v","version":1,"text":${json2.encode(src)}}}'),
		integration_parity_request(11, 'textDocument/codeLens', '{"textDocument":{"uri":${encoded_uri}}}'),
	])
	lenses := integration_parity_result[[]CodeLens](output, 11).filter(it.command == none)
	mut frames := []string{}
	for i, lens in lenses {
		frames << integration_parity_request(100 + i, 'codeLens/resolve', json2.encode(lens))
	}
	app.captured_output.clear()
	resolved := integration_run_frames(mut app, project_dir, 'resolve_qualifiers', frames)
	mut titles := map[string]Command{}
	for i, _ in lenses {
		lens := integration_parity_result[CodeLens](resolved, 100 + i)
		command := lens.command or { continue }
		if command.title.contains('reference') {
			titles['${lens.range.start.line}:${lens.range.start.char}'] = command
		}
	}
	// `Kind.a`, `Kind.b` and `Game.new()` qualify a member with the type name.
	kind := titles['2:5'] or { panic('Missing Kind lens: ${titles}') }
	assert kind.title == '3 references'
	assert kind.command == 'editor.action.findReferences'
	game := titles['7:7'] or { panic('Missing Game lens: ${titles}') }
	assert game.title == '4 references'
	// The static method lens counts `new`, not its `Game` receiver type.
	new_lens := titles['11:8'] or { panic('Missing Game.new lens: ${titles}') }
	assert new_lens.title == '1 reference'
}
