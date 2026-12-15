// Use of this source code is governed by the GPL license in the LICENSE file.
module main

struct UnusedImportName {
	name  string
	start int
	end   int
}

struct UnusedImportStatement {
	start        int
	end          int
	binding      string
	select_start int = -1
	select_end   int = -1
	names        []UnusedImportName
}

fn unused_import_word(line string, from int) ?UnusedImportName {
	mut pos := from
	for pos < line.len && line[pos].is_space() { pos++ }
	start := pos
	if pos >= line.len || !is_ident_start(line[pos]) { return none }
	for pos < line.len && is_ident_char(line[pos]) { pos++ }
	return UnusedImportName{ name: line[start..pos], start: start, end: pos }
}

// Parse a single complete import statement. Current V requires one line;
// legacy blocks and malformed/ambiguous clauses are left for the compiler.
fn unused_import_statement(line string) ?UnusedImportStatement {
	keyword := unused_import_word(line, 0) or { return none }
	if keyword.name != 'import' { return none }
	mut path := unused_import_word(line, keyword.end) or { return none }
	mut pos := path.end
	for pos < line.len && line[pos] == `.` {
		next := unused_import_word(line, pos + 1) or { return none }
		if next.start != pos + 1 { return none }
		path = next
		pos = next.end
	}
	mut binding := path.name
	mut core_end := pos
	for pos < line.len && line[pos].is_space() { pos++ }
	if pos < line.len && line[pos] != `{` {
		alias_keyword := unused_import_word(line, pos) or { return none }
		if alias_keyword.name != 'as' { return none }
		alias := unused_import_word(line, alias_keyword.end) or { return none }
		binding = alias.name
		pos = alias.end
		core_end = pos
		for pos < line.len && line[pos].is_space() { pos++ }
	}
	mut select_start := -1
	mut select_end := -1
	mut names := []UnusedImportName{}
	if pos < line.len && line[pos] == `{` {
		select_start = pos
		pos++
		for {
			for pos < line.len && line[pos].is_space() { pos++ }
			if pos >= line.len { return none }
			if line[pos] == `}` {
				select_end = pos + 1
				pos++
				break
			}
			name := unused_import_word(line, pos) or { return none }
			if name.name == '_' || names.any(it.name == name.name) || names.len >= 100 {
				return none
			}
			names << name
			pos = name.end
			for pos < line.len && line[pos].is_space() { pos++ }
			if pos < line.len && line[pos] == `,` {
				pos++
				continue
			}
			if pos >= line.len || line[pos] != `}` { return none }
		}
		if names.len == 0 { return none }
	}
	end := if select_end >= 0 { select_end } else { core_end }
	if line[pos..].trim_space() != '' || binding in ['_', 'C', 'JS'] { return none }
	return UnusedImportStatement{
		start:        keyword.start
		end:          end
		binding:      binding
		select_start: select_start
		select_end:   select_end
		names:        names
	}
}

// Counting raw identifiers is intentionally conservative. Comments and strings
// can suppress an action, but simple and braced string interpolation, macros,
// aliases and incomplete code can never hide a live use from this check.
fn unused_import_bindings_used(content string, names []string, skip_start int, skip_end int) map[string]bool {
	mut candidates := map[string]bool{}
	for name in names { candidates[name] = true }
	mut used := map[string]bool{}
	mut pos := 0
	for pos < content.len {
		if pos == skip_start {
			pos = skip_end
			continue
		}
		if !is_ident_start(content[pos]) {
			pos++
			continue
		}
		start := pos
		for pos < content.len && is_ident_char(content[pos]) { pos++ }
		word := content[start..pos]
		if word in candidates {
			used[word] = true
			if used.len == candidates.len { break }
		}
	}
	return used
}

fn unused_import_deletion_has_comment(text string) bool {
	return text.contains('//') || text.contains('/*') || text.contains('*/')
}

fn unused_import_whole_deletion(content string, starts []int, line_nr int, statement UnusedImportStatement) ?(int, int) {
	base := starts[line_nr]
	line := line_text_without_terminator(content, starts, line_nr)
	mut end := statement.end
	if end > line.len || unused_import_deletion_has_comment(line[statement.start..end]) {
		return none
	}
	for end < line.len && line[end].is_space() { end++ }
	if line[..statement.start].trim_space() == '' && line[end..].trim_space() == '' {
		return base, if line_nr + 1 < starts.len { starts[line_nr + 1] } else { content.len }
	}
	// A trailing or leading comment belongs to the user; retain it.
	return base + statement.start, base + end
}

fn (app &App) build_unused_import_actions(uri string, content string, selected LSPRange, diagnostics []LSPDiagnostic, only []string) []CodeAction {
	if !code_action_kind_wanted(only, code_action_kind_quickfix) || content.len > 2 * 1024 * 1024 {
		return []
	}
	starts := line_start_offsets(content)
	line_nr := selected.start.line
	if line_nr < 0 || line_nr >= starts.len || selected.end.line != line_nr { return [] }
	mask := v_source_code_mask(content).bytestr()
	line := line_text_without_terminator(mask, starts, line_nr)
	statement := unused_import_statement(line) or { return [] }
	conditions := conditional_lines_from_masked(mask.split_into_lines())
	if line_nr >= conditions.len || conditions[line_nr] != .none { return [] }
	base := starts[line_nr]
	next_line := if line_nr + 1 < starts.len { starts[line_nr + 1] } else { content.len }
	mut binding_names := statement.names.map(it.name)
	binding_names << statement.binding
	used := unused_import_bindings_used(content, binding_names, base, next_line)
	binding_used := statement.binding in used
	raw_line := line_text_without_terminator(content, starts, line_nr)
	cursor_start := encoded_col_to_byte(raw_line, selected.start.char, app.position_encoding)
	cursor_end := encoded_col_to_byte(raw_line, selected.end.char, app.position_encoding)
	mut actions := []CodeAction{}
	mut matched_diagnostics := []LSPDiagnostic{}
	for diagnostic in diagnostics {
		message := diagnostic.message.to_lower()
		if diagnostic.range.start.line == line_nr
			&& (message.contains('unused import') || message.contains('imported but never used')) {
			matched_diagnostics << diagnostic
		}
	}
	mut unused := []UnusedImportName{}
	for name in statement.names {
		if name.name !in used {
			unused << name
		}
	}
	// Removing the full statement also removes its qualifier, so require every
	// selective binding and the qualifier itself to be unused.
	on_name := statement.names.any(cursor_start >= it.start && cursor_start <= it.end)
	if !binding_used && unused.len == statement.names.len && !on_name {
		if start, end := unused_import_whole_deletion(content, starts, line_nr, statement) {
			action := app.velvet_edit_action(uri, content, 'Remove unused import `${statement.binding}`',
				code_action_kind_quickfix, start, end, '')
			actions << CodeAction{ ...action, diagnostics: matched_diagnostics, is_preferred: matched_diagnostics.len > 0 }
		}
	}
	for i, name in statement.names {
		if name.name !in unused.map(it.name) { continue }
		if on_name && !(cursor_start <= name.end && cursor_end >= name.start) { continue }
		mut start := 0
		mut end := 0
		if statement.names.len == 1 {
			if binding_used {
				start = base + statement.select_start
				end = base + statement.select_end
			} else {
				start, end = unused_import_whole_deletion(content, starts, line_nr, statement) or { continue }
			}
		} else if i + 1 < statement.names.len {
			start = base + name.start
			end = base + statement.names[i + 1].start
		} else {
			start = base + statement.names[i - 1].end
			end = base + name.end
		}
		if start >= end || unused_import_deletion_has_comment(content[start..end]) { continue }
		action := app.velvet_edit_action(uri, content, 'Remove unused import `${name.name}`',
			code_action_kind_quickfix, start, end, '')
		actions << CodeAction{ ...action, diagnostics: matched_diagnostics }
		if actions.len >= 20 { break }
	}
	return actions
}
