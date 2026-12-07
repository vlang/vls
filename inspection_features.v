// Use of this source code is governed by the GPL license in the LICENSE file.
module main

// Supplemental inspections use complete, bounded source shapes. Compiler
// diagnostics remain authoritative; uncertain references suppress a warning.
struct SourceInspection {
	kind    string
	name    string
	message string
	start   int
	end     int
}

struct InspectionFunction {
	name           string
	params_start   int
	params_end     int
	body_start     int
	body_end       int
	receiver_name  string
	receiver_start int
	receiver_mut   bool
}

fn inspection_word_counts(text string) map[string]int {
	mut counts := map[string]int{}
	mut pos := 0
	for pos < text.len {
		if !is_ident_start(text[pos]) {
			pos++
			continue
		}
		start := pos
		for pos < text.len && is_ident_char(text[pos]) { pos++ }
		counts[text[start..pos]]++
	}
	return counts
}

fn inspection_function(mask string, start int, name string) ?InspectionFunction {
	if start < 0 || start >= mask.len { return none }
	limit := int_min(mask.len, start + 8192)
	fn_offset := mask[start..limit].index('fn ') or { return none }
	mut pos := start + fn_offset + 3
	for pos < limit && mask[pos].is_space() { pos++ }
	mut receiver_name := ''
	mut receiver_start := 0
	mut receiver_mut := false
	if pos < limit && mask[pos] == `(` {
		close := matching_delimiter(mask, pos, `(`, `)`)
		if close < 0 || close >= limit { return none }
		mut word := unused_import_word(mask[pos + 1..close], 0) or { return none }
		if word.name == 'mut' {
			receiver_mut = true
			word = unused_import_word(mask[pos + 1..close], word.end) or { return none }
		}
		receiver_name = word.name
		receiver_start = pos + 1 + word.start
		pos = close + 1
	}
	for pos < limit && mask[pos] != `(` {
		if mask[pos] in [`{`, `}`, `;`] { return none }
		pos++
	}
	if pos >= limit { return none }
	params_start := pos + 1
	params_end := matching_delimiter(mask, pos, `(`, `)`)
	if params_end < 0 || params_end >= limit { return none }
	pos = params_end + 1
	for pos < limit && mask[pos] != `{` {
		if mask[pos] == `}` || mask[pos] == `;` { return none }
		pos++
	}
	if pos >= limit { return none }
	// Anonymous return-type declarations have braces separate from the body.
	returned := mask[params_end + 1..pos]
	if returned.contains('struct') || returned.contains('interface') || returned.contains('fn ') {
		return none
	}
	body_end := matching_delimiter(mask, pos, `{`, `}`)
	if body_end < 0 { return none }
	return InspectionFunction{
		name:           name
		params_start:   params_start
		params_end:     params_end
		body_start:     pos + 1
		body_end:       body_end
		receiver_name:  receiver_name
		receiver_start: receiver_start
		receiver_mut:   receiver_mut
	}
}

fn inspection_unused_parameters(content string, mask string, function InspectionFunction, budget int) []SourceInspection {
	if function.name.starts_with('test_') { return [] }
	mut reports := []SourceInspection{}
	uses := inspection_word_counts(content[function.body_start..function.body_end])
	mut offset := function.params_start
	for segment in split_top_level_commas(mask[function.params_start..function.params_end]) {
		if reports.len >= budget { break }
		mut word := unused_import_word(segment, 0) or {
			offset += segment.len + 1
			continue
		}
		if word.name in ['mut', 'shared', 'atomic'] {
			word = unused_import_word(segment, word.end) or {
				offset += segment.len + 1
				continue
			}
		}
		name := word.name
		if !name.starts_with('_') && name != 'fn' {
			if uses[name] == 0 {
				reports << SourceInspection{
					kind:    'unused_parameter'
					name:    name
					message: 'unused parameter `${name}`'
					start:   offset + word.start
					end:     offset + word.end
				}
			}
		}
		offset += segment.len + 1
	}
	return reports
}

fn inspection_unused_locals(content string, mask string, function InspectionFunction, budget int) []SourceInspection {
	mut reports := []SourceInspection{}
	uses := inspection_word_counts(content[function.body_start..function.body_end])
	mut statement_start := function.body_start
	mut pos := function.body_start
	for pos + 1 < function.body_end && reports.len < budget {
		if mask[pos] in [`\n`, `;`, `{`, `}`] { statement_start = pos + 1 }
		if mask[pos] != `:` || mask[pos + 1] != `=` {
			pos++
			continue
		}
		lhs := mask[statement_start..pos]
		mut offset := statement_start
		mut names := []UnusedImportName{}
		mut valid := true
		for segment in lhs.split(',') {
			mut word := unused_import_word(segment, 0) or {
				valid = false
				break
			}
			if word.name == 'mut' {
				word = unused_import_word(segment, word.end) or {
					valid = false
					break
				}
			}
			if segment[word.end..].trim_space() != '' || word.name in v_keywords {
				valid = false
				break
			}
			names << UnusedImportName{ name: word.name, start: offset + word.start, end: offset + word.end }
			offset += segment.len + 1
		}
		if valid {
			for word in names {
				if reports.len >= budget { break }
				if word.name.starts_with('_') { continue }
				if uses[word.name] == 1 {
					reports << SourceInspection{
						kind:    'unused_variable'
						name:    word.name
						message: 'unused variable `${word.name}`'
						start:   word.start
						end:     word.end
					}
				}
			}
		}
		pos += 2
	}
	return reports
}

// Writes, method calls, mutable/address arguments and opaque code suppress a
// receiver warning. Interface contracts can still require a mutable receiver.
fn inspection_receiver_may_mutate(body string, name string) bool {
	if body.contains('unsafe') || body.contains('C.') || body.contains('asm') { return true }
	mut pos := 0
	for pos < body.len {
		word := unused_import_word(body, pos) or {
			pos++
			continue
		}
		pos = word.end
		if word.name != name { continue }
		prefix := body[..word.start].trim_space()
		if prefix.ends_with('.') { continue }
		if prefix.ends_with('&') || prefix.ends_with('mut') { return true }
		for pos < body.len && body[pos].is_space() { pos++ }
		if pos >= body.len || body[pos] != `.` { return true }
		for pos < body.len {
			if body[pos] == `.` {
				field := unused_import_word(body, pos + 1) or { return true }
				pos = field.end
			} else if body[pos] == `[` {
				close := matching_delimiter(body, pos, `[`, `]`)
				if close < 0 { return true }
				if identifier_index(body[pos + 1..close], name) >= 0 { return true }
				pos = close + 1
			} else {
				break
			}
			for pos < body.len && body[pos].is_space() { pos++ }
		}
		tail := body[pos..]
		if tail.starts_with('(') || tail.starts_with(',') || (tail.starts_with('=') && !tail.starts_with('=='))
			|| ['++', '--', '+=', '-=', '*=', '/=', '%=', '&=', '|=', '^=', '<<', '>>='].any(tail.starts_with(it)) {
			return true
		}
	}
	return false
}

fn inspection_unused_imports(content string, mask string, starts []int) []SourceInspection {
	mut reports := []SourceInspection{}
	uses := inspection_word_counts(content)
	for line_nr, line in mask.split_into_lines() {
		if reports.len >= max_published_diagnostics { break }
		statement := unused_import_statement(line) or { continue }
		mut names := [statement.binding]
		names << statement.names.map(it.name)
		declarations := inspection_word_counts(content[starts[line_nr] + statement.start..starts[line_nr] + statement.end])
		if names.any(uses[it] > declarations[it]) {
			for selected in statement.names {
				if reports.len >= max_published_diagnostics { break }
				if uses[selected.name] > declarations[selected.name] { continue }
				reports << SourceInspection{
					kind:    'unused_import'
					name:    selected.name
					message: 'unused imported name `${selected.name}`'
					start:   starts[line_nr] + selected.start
					end:     starts[line_nr] + selected.end
				}
			}
			continue
		}
		reports << SourceInspection{
			kind:    'unused_import'
			name:    statement.binding
			message: 'unused import `${statement.binding}`'
			start:   starts[line_nr] + statement.start
			end:     starts[line_nr] + statement.end
		}
	}
	return reports
}

fn source_inspections(content string, options InspectionOptions) []SourceInspection {
	if content.len > 2 * 1024 * 1024 { return [] }
	mask := masked_v_code(content)
	// Compile-time expansion requires compiler knowledge of generated uses.
	if mask.contains('$') || mask.contains('@[if') { return [] }
	starts := line_start_offsets(content)
	mut reports := if options.unused_import {
		inspection_unused_imports(content, mask, starts)
	} else {
		[]SourceInspection{}
	}
	if !options.unused_parameter && !options.unused_variable && !options.mut_receiver {
		return reports
	}
	mut count := 0
	for symbol in parse_document_symbols(content) {
		if symbol.kind !in [sym_kind_function, sym_kind_method] { continue }
		if count >= 1000 || reports.len >= max_published_diagnostics { break }
		count++
		line := symbol.range.start.line
		if line < 0 || line >= starts.len { continue }
		function := inspection_function(mask, starts[line], extract_simple_fn_name(symbol.name)) or { continue }
		if options.unused_parameter {
			reports << inspection_unused_parameters(content, mask, function, max_published_diagnostics - reports.len)
		}
		if options.unused_variable {
			reports << inspection_unused_locals(content, mask, function, max_published_diagnostics - reports.len)
		}
		if reports.len >= max_published_diagnostics { break }
		raw_body := content[function.body_start..function.body_end]
		masked_body := mask[function.body_start..function.body_end]
		opaque_receiver_use := function.receiver_mut
			&& inspection_word_counts(raw_body)[function.receiver_name] > inspection_word_counts(masked_body)[function.receiver_name]
		if options.mut_receiver && function.receiver_mut && !function.receiver_name.starts_with('_')
			&& !opaque_receiver_use && !inspection_receiver_may_mutate(masked_body, function.receiver_name) {
			reports << SourceInspection{
				kind:    'unnecessary_mut_receiver'
				name:    function.receiver_name
				message: 'method receiver `${function.receiver_name}` is declared `mut`, but this body has no observed field mutations'
				start:   function.receiver_start
				end:     function.receiver_start + function.receiver_name.len
			}
		}
	}
	return reports
}

fn inspection_matches_compiler(diagnostic LSPDiagnostic, report SourceInspection, range LSPRange) bool {
	if diagnostic.range.start.line != range.start.line { return false }
	message := diagnostic.message.to_lower()
	if report.kind != 'unused_import' && identifier_index(message, report.name.to_lower()) < 0 {
		return false
	}
	return match report.kind {
		'unused_parameter' { message.contains('unused parameter') }
		'unused_variable' { message.contains('unused variable') }
		'unused_import' {
			message.contains('unused import') || (message.contains('import') && message.contains('never used'))
		}
		'unnecessary_mut_receiver' { message.contains('receiver') && message.contains('mut') }
		else { false }
	}
}

fn inspection_position(content string, starts []int, offset int, enc PositionEncoding) Position {
	line := byte_to_line_number(starts, offset)
	text := line_text_without_terminator(content, starts, line)
	return Position{ line: line, char: byte_to_encoded_col(text, offset - starts[line], enc) }
}

fn (mut app App) supplement_source_inspections(uri string, content string, compiler []LSPDiagnostic) []LSPDiagnostic {
	// Live source is needed for these optional inspections. Compiler-only pulls
	// and malformed programs keep their existing diagnostic behavior.
	if uri !in app.open_files || compiler.any(it.severity == 1) { return compiler }
	options := app.inspection_options_for_uri(uri)
	mut result := compiler.clone()
	starts := line_start_offsets(content)
	for index, report in source_inspections(content, options) {
		if index >= max_published_diagnostics { break }
		range := LSPRange{
			start: inspection_position(content, starts, report.start, app.position_encoding)
			end:   inspection_position(content, starts, report.end, app.position_encoding)
		}
		if compiler.any(inspection_matches_compiler(it, report, range)) { continue }
		result << LSPDiagnostic{
			range:    range
			message:  report.message
			severity: 2
			source:   'vls'
			code:     report.kind
			tags:     if report.kind.starts_with('unused_') { ?[]int([1]) } else { none }
		}
	}
	return result
}
