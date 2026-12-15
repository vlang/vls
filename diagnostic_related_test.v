module main

import os
import json2

fn related_test_diagnostic(content string, line int, name string, message string, enc PositionEncoding) LSPDiagnostic {
	text := content.split_into_lines()[line]
	start := text.last_index(name) or { panic('missing test name') }
	return LSPDiagnostic{
		range:    LSPRange{
			start: Position{ line: line, char: byte_to_encoded_col(text, start, enc) }
			end:   Position{ line: line, char: byte_to_encoded_col(text, start + name.len, enc) }
		}
		message:  message
		severity: 1
		source:   'vlang'
	}
}

fn test_duplicate_related_links_each_repeat_to_first_exact_declaration() {
	content := 'module main\nfn repeat() {}\nfn repeat() {}\nfn repeat() {}\n'
	diagnostics := [
		related_test_diagnostic(content, 1, 'repeat', 'redefinition of function `repeat`', .utf16),
		related_test_diagnostic(content, 2, 'repeat', 'redefinition of function `repeat`', .utf16),
		related_test_diagnostic(content, 3, 'repeat', 'redefinition of function `repeat`', .utf16),
	]
	result := add_duplicate_diagnostic_related_information('file:///project/main.v', content, diagnostics, .utf16)
	assert result.len == diagnostics.len
	assert result[0].related_information == none
	for diagnostic in result[1..] {
		related := diagnostic.related_information or { panic('missing related information') }
		assert related.len == 1
		assert related[0].location.uri == 'file:///project/main.v'
		assert related[0].location.range == LSPRange{ start: Position{ line: 1, char: 3 }, end: Position{ line: 1, char: 9 } }
		assert related[0].message.contains('also declared here')
	}
	encoded := json2.encode(result[1])
	assert encoded.contains('"relatedInformation"')
	assert encoded.contains('"location"')
}

fn test_duplicate_related_methods_are_keyed_by_receiver_type() {
	content := 'module main\nstruct Cat {}\nstruct Dog {}\nfn (c Cat) speak() {}\nfn (d Dog) speak() {}\nfn (mut other Cat) speak() {}\n'
	diagnostics := [
		related_test_diagnostic(content, 4, 'speak', 'duplicate method `speak`', .utf16),
		related_test_diagnostic(content, 5, 'speak', 'duplicate method `speak`', .utf16),
	]
	result := add_duplicate_diagnostic_related_information('file:///test.v', content, diagnostics, .utf16)
	assert result[0].related_information == none
	related := result[1].related_information or { panic('missing Cat method link') }
	assert related[0].location.range.start.line == 3
}

fn test_duplicate_related_types_share_namespace_and_constants_include_blocks() {
	content := 'module main\nstruct Shape {}\ninterface Shape {}\nconst (\n\tanswer = 1\n)\nconst answer = 2\n'
	diagnostics := [
		related_test_diagnostic(content, 2, 'Shape', 'cannot register interface `Shape`, another type with this name exists', .utf16),
		related_test_diagnostic(content, 6, 'answer', 'duplicate const `answer`', .utf16),
	]
	result := add_duplicate_diagnostic_related_information('file:///test.v', content, diagnostics, .utf16)
	assert (result[0].related_information or { panic('type link missing') })[0].location.range.start.line == 1
	assert (result[1].related_information or { panic('const link missing') })[0].location.range.start.line == 4
}

fn test_duplicate_related_preserves_unicode_crlf_and_existing_links() {
	content := 'module main\r\n/* 🚀 */ fn repeat() {}\r\nfn repeat() {}\r\n'
	diagnostic := related_test_diagnostic(content, 2, 'repeat', 'redefinition of function `repeat`', .utf16)
	for enc in [PositionEncoding.utf8, .utf16, .utf32] {
		result := add_duplicate_diagnostic_related_information('file:///test.v', content, [diagnostic], enc)
		related := result[0].related_information or { panic('missing unicode link') }
		line := content.split_into_lines()[1]
		start := line.index('repeat') or { panic('missing repeat') }
		assert related[0].location.range.start.char == byte_to_encoded_col(line, start, enc)
	}
	with_link := LSPDiagnostic{
		...diagnostic
		related_information: [DiagnosticRelatedInformation{
			location: Location{ uri: 'file:///compiler-provided.v', range: LSPRange{} }
			message:  'compiler-provided evidence'
		}]
	}
	result := add_duplicate_diagnostic_related_information('file:///test.v', content, [with_link], .utf16)
	assert result == [with_link]
}

fn test_duplicate_related_rejects_unconfirmed_names_parameters_and_conditional_declarations() {
	content := 'module main\nfn repeat() {}\nfn repeat(repeat int, repeat int) {}\n'
	good := related_test_diagnostic(content, 2, 'repeat', 'redefinition of function `repeat`', .utf16)
	for diagnostic in [
		LSPDiagnostic{ ...good, message: 'unknown function `repeat`' },
		LSPDiagnostic{ ...good, message: 'redefinition of function `other`' },
		LSPDiagnostic{ ...good, message: 'redefinition of parameter `repeat`' },
		good, // range names the parameter, not the declaration
	] {
		result := add_duplicate_diagnostic_related_information('file:///test.v', content, [diagnostic], .utf16)
		assert result[0].related_information == none
	}
	guarded := 'module main\n@[if windows]\nfn repeat() {}\nfn repeat() {}\n'
	guarded_diag := related_test_diagnostic(guarded, 3, 'repeat', 'redefinition of function `repeat`', .utf16)
	assert add_duplicate_diagnostic_related_information('file:///test.v', guarded, [guarded_diag], .utf16)[0].related_information == none
}

fn test_duplicate_related_ignores_comments_strings_local_scopes_and_foreign_declarations() {
	content := 'module main\n/* fn ghost() {} /* nested */ fn ghost() {} */\nconst text = "fn ghost() {}"\nfn outer() {\n\tfn ghost() {}\n}\nfn ghost() {}\nfn C.repeat()\nfn C.repeat()\nfn init() {}\nfn init() {}\n'
	declarations := duplicate_source_declarations(content)
	assert declarations.filter(it.name == 'ghost').len == 1
	assert declarations.filter(it.name.starts_with('C.')).len == 0
	assert declarations.filter(it.name == 'init').len == 0
}

fn test_duplicate_related_work_is_bounded() {
	content := 'module main\nfn repeat() {}\nfn repeat() {}\n'
	diagnostic := related_test_diagnostic(content, 2, 'repeat', 'redefinition of function `repeat`', .utf16)
	oversized := content + ' '.repeat(duplicate_related_max_source_bytes)
	assert add_duplicate_diagnostic_related_information('file:///test.v', oversized, [diagnostic], .utf16) == [diagnostic]
	many := []LSPDiagnostic{len: duplicate_related_max_diagnostics + 1, init: diagnostic}
	assert add_duplicate_diagnostic_related_information('file:///test.v', content, many, .utf16) == many
}

fn test_duplicate_related_enriches_actual_compiler_diagnostics() {
	for content in [
		'module main\nfn repeat() {}\nfn repeat() {}\nfn main() {}\n',
		'module main\nstruct Value {}\nstruct Value {}\nfn main() {}\n',
		'module main\nstruct Value {}\nfn (v Value) read() {}\nfn (v Value) read() {}\nfn main() {}\n',
	] {
		dir := make_unique_temp_path('vls_related_compiler', '')
		os.mkdir_all(dir) or { panic(err) }
		path := os.join_path(dir, 'main.v')
		os.write_file(path, content) or { panic(err) }
		checked := run_v_argv(['-check', path], dir)
		assert checked.exit_code != 0, 'fixture must contain a real duplicate'
		errors := parse_v_check_diagnostics(checked.output, dir)
		lines := content.split_into_lines()
		mut app := App{ position_encoding: .utf16 }
		diagnostics := errors.map(app.encode_diagnostic_range(v_error_to_lsp_diagnostic(it), lines))
		result := add_duplicate_diagnostic_related_information(path_to_uri(path), content, diagnostics, .utf16)
		assert result.any(it.related_information != none), checked.output
		os.rmdir_all(dir) or {}
	}
}
