// Copyright (c) 2026 Alexander Medvednikov. All rights reserved.
// Use of this source code is governed by a GPL license that can be found in the LICENSE file.
module main

import os

// A name being introduced is not a reference. Keep expression completion
// available in initializers, calls, and nested struct literals.
enum DeclarationSlot {
	keyword
	name
	field
	typ
}

struct DeclarationSite {
	slot      DeclarationSlot
	prefix    string
	header    string
	qualifier string
}

// Editors trigger signature help on every opening brace and parenthesis.
// The header that declares a function or type has no call to look up.
fn (app &App) signature_on_declaration(uri string, pos Position) bool {
	content := app.index_source_for(uri) or { return false }
	line := source_line_at_index(content, pos.line) or { return false }
	col := encoded_col_to_byte(line, pos.char, app.position_encoding)
	head := line[..col].trim_space().trim_string_left('pub ')
	if head.contains('{') && head.index_u8(`{`) != head.len - 1 {
		return false
	}
	if head.starts_with('fn ') || head.starts_with('struct ') || head.starts_with('union ')
		|| head.starts_with('interface ') || head.starts_with('enum ') {
		return true
	}
	if !head.ends_with('{') { return false }
	_, selector := literal_type_selector(head, head.len - 1)
	return !is_type_name(normalize_receiver_type(selector))
		&& (head.starts_with('if ') || head.starts_with('for ')
			|| head.starts_with('match ') || head in ['for {', 'select {', '} else {'])
}

fn declaration_type_site(header string, fragment string) DeclarationSite {
	mut start := fragment.len
	for start > 0 && is_ident_char(fragment[start - 1]) {
		start--
	}
	mut qualifier := ''
	if start > 0 && fragment[start - 1] == `.` {
		mut left := start - 1
		for left > 0 && is_ident_char(fragment[left - 1]) {
			left--
		}
		qualifier = fragment[left..start - 1]
	}
	return DeclarationSite{.typ, fragment[start..], header, qualifier}
}

// The part after the field or parameter name is a type, including the
// element of []T, the value of map[K]V and the target of an & or ?.
fn named_type_site(header string, fragment string, field bool) ?DeclarationSite {
	text := fragment.trim_left(' \t')
	if text.contains_any('=;{}@') {
		return none
	}
	if field && text.starts_with('pub ') && 'mut'.starts_with(text[4..]) {
		return DeclarationSite{.field, text[4..], header, 'pub'}
	}
	if text.contains(':') {
		return none
	}
	mut end := 0
	for end < text.len && is_ident_char(text[end]) {
		end++
	}
	if end == text.len {
		if field && is_type_name(text) {
			return declaration_type_site(header, text)
		}
		return DeclarationSite{if field { DeclarationSlot.field } else { DeclarationSlot.name }, text, header, ''}
	}
	if field && text[end] == `.` {
		return declaration_type_site(header, text)
	}
	if !text[end].is_space() {
		return none
	}
	return declaration_type_site(header, text[end..])
}

fn function_declaration_site(header string) ?DeclarationSite {
	mut rest := header[3..].trim_left(' \t')
	// A method's receiver comes before the method name.
	if rest.starts_with('(') {
		close := matching_delimiter(rest, 0, `(`, `)`)
		if close < 0 {
			return named_type_site(header, rest[1..].trim_string_left('mut '), false)
		}
		rest = rest[close + 1..].trim_left(' \t')
	}
	open := rest.index('(') or { return DeclarationSite{ slot: .name } }
	close := matching_delimiter(rest, open, `(`, `)`)
	if close >= 0 {
		return declaration_type_site(header, rest[close + 1..])
	}
	argument := rest[open + 1..].all_after_last(',').trim_left(' \t')
	return named_type_site(header, argument.trim_string_left('mut '), false)
}

fn declaration_site(lines []string, pos Position, enc PositionEncoding) ?DeclarationSite {
	line := lines[pos.line] or { return none }
	col := encoded_col_to_byte(line, pos.char, enc)
	before := line[..col].trim_left(' \t')
	head := before.trim_string_left('pub ')
	// The common expression and member paths need no declaration scan.
	if before.contains_any(';{}@') || (before.contains('=') && !head.starts_with('type '))
		|| (!head.starts_with('fn ') && before.contains_any('()')) {
		return none
	}
	mut state := ImportScanState{}
	mut depth := 0
	mut owner := ''
	mut owner_depth := 0
	mut parameter_start := -1
	mut parens := 0
	for i in 0 .. pos.line {
		code := source_line_import_code(lines[i], mut state)
		if depth == 0 && parameter_start < 0 && code.contains('fn ')
			&& code.trim_left(' \t').trim_string_left('pub ').starts_with('fn ') {
			parameter_start = i
		}
		for j, c in code {
			if parameter_start >= 0 {
				if c == `(` { parens++ }
				if c == `)` && parens > 0 { parens-- }
			}
			if c == `{` {
				parameter_start = -1
				parens = 0
				depth++
				if owner == '' {
					header := code[..j].trim_space().trim_string_left('pub ')
					if header.starts_with('struct ') || header.starts_with('union ')
						|| header.starts_with('enum ') || header.starts_with('interface ') {
						owner = header
						owner_depth = depth
					}
				}
			} else if c == `}` {
				if depth == owner_depth { owner = '' }
				if depth > 0 { depth-- }
			}
		}
		if parens == 0 { parameter_start = -1 }
	}
	if state.quote != 0 || state.block_comment_depth != 0
		|| source_line_import_code(line[..col], mut state).trim_left(' \t') != before {
		return none
	}
	if owner != '' && owner_depth == depth {
		if owner.starts_with('enum ') || line[col..].trim_left(' \t').starts_with(':') {
			return DeclarationSite{ slot: .name }
		}
		return named_type_site(owner, before, true)
	}
	if head.starts_with('fn ') {
		return function_declaration_site(head)
	}
	if parameter_start >= 0 {
		header := lines[parameter_start..pos.line].join(' ').trim_space().trim_string_left('pub ')
		return function_declaration_site(header + ' ' + before)
	}
	if (before.starts_with('mut ') && (before == 'mut ' || is_valid_v_identifier_name(before[4..])))
		|| (is_valid_v_identifier_name(before) && line[col..].trim_left(' \t').starts_with(':=')) {
		return DeclarationSite{ slot: .name }
	}
	if head.starts_with('type ') && head.contains('=') {
		return declaration_type_site(head, head.all_after('='))
	}
	for word in ['struct', 'enum', 'union', 'interface', 'fn', 'type', 'const', 'module'] {
		if head.starts_with(word + ' ') {
			return DeclarationSite{ slot: .name }
		}
		if depth == 0 && (head.len >= 3 || head == 'fn') && word.starts_with(head) && line[col..].trim_space() == ''
			&& word in ['struct', 'enum', 'union', 'interface', 'fn'] {
			return DeclarationSite{.keyword, word, '', ''}
		}
	}
	return none
}

fn (app &App) declaration_keyword(word string) Detail {
	if !app.supports_completion_snippets {
		return Detail{ label: word, kind: 14, detail: word }
	}
	insert := if word == 'fn' {
		'fn \${1:name}(\$2) {\n\t\$0\n}'
	} else {
		'${word} \${1:Name} {\n\t\$0\n}'
	}
	return Detail{
		kind:               15
		label:              word
		detail:             '${word} declaration'
		insert_text:        insert
		insert_text_format: 2
	}
}

fn (mut app App) declaration_completions(uri string, lines []string, site DeclarationSite) []Detail {
	if site.slot == .name { return [] }
	if site.slot == .keyword { return [app.declaration_keyword(site.prefix)] }
	mut items := []Detail{}
	if site.slot == .field {
		for section in ['pub:', 'mut:', 'pub mut:'] {
			if section.starts_with(site.prefix) && (site.qualifier == '' || section == 'mut:') {
				items << Detail{ kind: 14, label: section, detail: 'field section' }
			}
		}
		return items
	}
	dir := os.dir(uri_to_path(uri))
	query := site.prefix.to_lower()
	mut seen := map[string]bool{}
	imports := parse_import_bindings_in_lines(lines)
	if site.qualifier == '' {
		// Keep the full set of built-ins in the index. The final completion
		// response applies the same cursor filter as other candidates.
		for name in v_builtin_types {
			items << Detail{ kind: 7, label: name, detail: 'builtin type' }
			seen[name] = true
		}
		// Avoid treating an array length or map key in an argument type
		// as a generic parameter of the function.
		header := site.header.all_before('=').all_before('(')
		for name in generic_list_names(header) {
			if is_type_name(name) && name !in seen && name.to_lower().starts_with(query) {
				items << Detail{ kind: 25, label: name, detail: 'type parameter' }
				seen[name] = true
			}
		}
		for binding in imports {
			if binding.alias != '' && binding.alias !in seen && binding.alias.starts_with(query) {
				items << Detail{ kind: 9, label: binding.alias, detail: binding.module_path }
				seen[binding.alias] = true
			}
		}
		// A lower-case built-in or import prefix already has an answer.
		// Avoid indexing every sibling file for the first field in a buffer.
		if query != '' && query == site.prefix && items.any(it.label.starts_with(query)) {
			return items
		}
	}
	imported := site.qualifier != ''
	mut module_dir := dir
	mut module_name := ''
	if imported {
		binding := imports.filter(it.alias == site.qualifier)
		if binding.len == 0 { return [] }
		module_dir = app.resolve_indexed_import_module_dir(binding[0].module_path, dir)
		module_name = binding[0].module_path.all_after_last('.')
	} else {
		content := app.index_source_for(uri) or { return items }
		module_name = indexed_module_name(content)
	}
	if module_dir == '' { return items }
	// Types start with a capital. Reuse the same set of candidate files
	// through successive keystrokes, including mixed-case prefixes. Only
	// materialize details for types that can appear in the menu.
	initial := if query == '' { '' } else { query[..1].to_upper() }
	for candidate in app.receiver_scan(uri, module_dir, initial, imported, '').uris {
		entry := app.symbol_index[candidate] or { continue }
		if entry.module_name != module_name { continue }
		for item in app.completion_entries(candidate, entry) {
			if item.kind in [7, 8, 13, 22] && (!imported || item.is_public) && item.label !in seen
				&& item.label.to_lower().starts_with(query) {
				seen[item.label] = true
				items << item.to_detail()
			}
		}
	}
	return items
}
