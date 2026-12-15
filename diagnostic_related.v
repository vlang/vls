// Use of this source code is governed by the GPL license in the LICENSE file.
module main

// Related locations are evidence about the current buffer, not a name search
// through a potentially stale workspace index. Only a compiler-confirmed
// duplicate at an exact declaration receives a link to an earlier declaration
// of the same identity in this file.
const duplicate_related_max_source_bytes = 2 * 1024 * 1024
const duplicate_related_max_declarations = 10_000
const duplicate_related_max_diagnostics = 1000

struct DuplicateSourceDeclaration {
	key   string
	name  string
	line  int
	start int
	end   int
}

fn duplicate_declaration_at(line string, line_nr int, in_const_group bool) ?DuplicateSourceDeclaration {
	mut pos := 0
	for pos < line.len && line[pos].is_space() { pos++ }
	// Attributes may share a line with their declaration.
	for pos < line.len && (line[pos..].starts_with('@[') || line[pos] == `[`) {
		open := if line[pos] == `@` { pos + 1 } else { pos }
		close := matching_delimiter(line, open, `[`, `]`)
		if close < 0 { return none }
		pos = close + 1
		for pos < line.len && line[pos].is_space() { pos++ }
	}
	if pos < line.len && line[pos..].starts_with('pub ') {
		pos += 4
		for pos < line.len && line[pos].is_space() { pos++ }
	}
	mut kind := 'const'
	mut receiver := ''
	if !in_const_group {
		word_start := pos
		for pos < line.len && is_ident_char(line[pos]) { pos++ }
		keyword := line[word_start..pos]
		if keyword !in ['fn', 'struct', 'enum', 'interface', 'type', 'union', 'const'] {
			return none
		}
		kind = match keyword {
			'fn' { 'fn' }
			'const' { 'const' }
			else { 'type' }
		}
		for pos < line.len && line[pos].is_space() { pos++ }
		if keyword == 'fn' && pos < line.len && line[pos] == `(` {
			close := matching_delimiter(line, pos, `(`, `)`)
			if close < 0 { return none }
			mut fields := line[pos + 1..close].fields()
			if fields.len > 0 && fields[0] in ['mut', 'shared'] { fields.delete(0) }
			if fields.len != 2 || !is_valid_v_identifier_name(fields[0]) { return none }
			receiver = fields[1].trim_left('&').all_before('[')
			if !is_valid_v_identifier_name(receiver) { return none }
			kind = 'method'
			pos = close + 1
			for pos < line.len && line[pos].is_space() { pos++ }
		}
	}
	start := pos
	if pos >= line.len || !is_ident_start(line[pos]) { return none }
	for pos < line.len && is_ident_char(line[pos]) { pos++ }
	if kind == 'fn' && pos < line.len && line[pos] == `.` {
		pos++
		if pos >= line.len || !is_ident_start(line[pos]) { return none }
		for pos < line.len && is_ident_char(line[pos]) { pos++ }
	}
	name := line[start..pos]
	if name == '_' || name in ['init', 'C', 'JS'] || name.starts_with('C.')
		|| name.starts_with('JS.') || (pos < line.len && line[pos] == `.`) {
		return none
	}
	if kind == 'const' {
		rest := line[pos..].trim_space()
		if !rest.starts_with('=') || rest.starts_with('==') { return none }
	}
	return DuplicateSourceDeclaration{
		key:   '${kind}:${receiver}:${name}'
		name:  name
		line:  line_nr
		start: start
		end:   pos
	}
}

fn duplicate_source_declarations(content string) []DuplicateSourceDeclaration {
	if content.len > duplicate_related_max_source_bytes { return [] }
	masked := v_source_code_mask(content).bytestr()
	lines := masked.split_into_lines()
	conditions := conditional_lines_from_masked(lines)
	mut declarations := []DuplicateSourceDeclaration{}
	mut braces := 0
	mut parentheses := 0
	mut brackets := 0
	mut const_group := false
	for line_nr, line in lines {
		trimmed := line.trim_space()
		if trimmed.starts_with('#') { continue }
		at_top := braces == 0 && parentheses == 0 && brackets == 0
		at_const := const_group && braces == 0 && parentheses == 1 && brackets == 0
		if (at_top || at_const) && conditions[line_nr] == .none {
			if declaration := duplicate_declaration_at(line, line_nr, at_const) {
				declarations << declaration
				if declarations.len > duplicate_related_max_declarations { return [] }
			}
		}
		if at_top && (trimmed == 'const (' || trimmed == 'pub const (') {
			const_group = true
		}
		for ch in line {
			match ch {
				`{` { braces++ }
				`}` { braces-- }
				`(` { parentheses++ }
				`)` { parentheses-- }
				`[` { brackets++ }
				`]` { brackets-- }
				else {}
			}
			// Malformed preceding syntax cannot prove declaration scope.
			if braces < 0 || parentheses < 0 || brackets < 0 { return [] }
		}
		if parentheses == 0 { const_group = false }
	}
	return declarations
}

fn duplicate_diagnostic_mentions(message string, declaration DuplicateSourceDeclaration, module_name string) bool {
	lower := message.to_lower()
	is_duplicate := lower.starts_with('redefinition of function ')
		|| lower.starts_with('redefinition of type ')
		|| lower.starts_with('redefinition of `')
		|| lower.starts_with('duplicate method ')
		|| lower.starts_with('duplicate const ')
		|| lower.starts_with('duplicate constant ')
		|| lower.starts_with('duplicate type ')
		|| lower.starts_with('duplicate symbol ')
		|| (lower.starts_with('cannot register ') && lower.contains('another type with this name exists'))
	if !is_duplicate { return false }
	for word in quoted_words(message) {
		if word == declaration.name || (module_name != '' && word == '${module_name}.${declaration.name}') {
			return true
		}
	}
	return false
}

fn add_duplicate_diagnostic_related_information(uri string, content string, diagnostics []LSPDiagnostic, encoding PositionEncoding) []LSPDiagnostic {
	if diagnostics.len == 0 || diagnostics.len > duplicate_related_max_diagnostics
		|| content.len > duplicate_related_max_source_bytes {
		return diagnostics
	}
	declarations := duplicate_source_declarations(content)
	if declarations.len < 2 { return diagnostics }
	lines := content.split_into_lines()
	module_name := indexed_module_name(content)
	mut first_by_key := map[string]DuplicateSourceDeclaration{}
	mut related_by_line := map[int]DiagnosticRelatedInformation{}
	mut repeated_by_line := map[int]DuplicateSourceDeclaration{}
	for declaration in declarations {
		first := first_by_key[declaration.key] or {
			first_by_key[declaration.key] = declaration
			continue
		}
		related_by_line[declaration.line] = DiagnosticRelatedInformation{
			location: Location{
				uri:   uri
				range: LSPRange{
					start: Position{ line: first.line, char: byte_to_encoded_col(lines[first.line], first.start, encoding) }
					end:   Position{ line: first.line, char: byte_to_encoded_col(lines[first.line], first.end, encoding) }
				}
			}
			message:  '`${declaration.name}` is also declared here'
		}
		repeated_by_line[declaration.line] = declaration
	}
	mut result := diagnostics.clone()
	for i, diagnostic in result {
		if existing := diagnostic.related_information {
			if existing.len > 0 { continue }
		}
		declaration := repeated_by_line[diagnostic.range.start.line] or { continue }
		if !duplicate_diagnostic_mentions(diagnostic.message, declaration, module_name) { continue }
		// Accept an underline covering the declaration name or its header,
		// never a same-name parameter or use in the function body.
		name_start := byte_to_encoded_col(lines[declaration.line], declaration.start, encoding)
		name_end := byte_to_encoded_col(lines[declaration.line], declaration.end, encoding)
		if diagnostic.range.start.char >= name_end
			|| (diagnostic.range.end.line == declaration.line && diagnostic.range.end.char > diagnostic.range.start.char
				&& diagnostic.range.end.char <= name_start) {
			continue
		}
		related := related_by_line[declaration.line] or { continue }
		result[i] = LSPDiagnostic{
			...diagnostic
			related_information: [related]
		}
	}
	return result
}
