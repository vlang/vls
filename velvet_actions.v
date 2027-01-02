// Use of this source code is governed by the GPL license in the LICENSE file.
module main

import os

// These assists use the same masked source and module index as the existing
// VLS refactors. Each action requires a complete, unambiguous source shape.
// Generated method bodies are editable scaffolds; existing declarations are
// never overwritten.
struct VelvetField {
	name string
	typ  string
}

struct VelvetMethod {
	signature string
	mutable   bool
}

fn (mut app App) build_velvet_parity_actions(uri string, content string, sel_range LSPRange, only []string) []CodeAction {
	if content == '' {
		return []
	}
	lines := content.split_into_lines()
	if sel_range.start.line < 0 || sel_range.start.line >= lines.len {
		return []
	}
	code := source_code_lines(content)
	conditions := conditional_lines_from_masked(code)
	if conditions[sel_range.start.line] != .none {
		return []
	}
	options := app.code_action_options_for_uri(uri)
	mut actions := []CodeAction{}
	if code_action_kind_wanted(only, code_action_kind_refactor) {
		if st := impl_struct_declaration(content, sel_range) {
			masked := masked_v_code(content)
			starts := line_start_offsets(content)
			if velvet_brace_depth(masked, starts[st.decl_line]) == 0 {
				texts := app.velvet_module_sources(uri, content)
				if fields := velvet_struct_fields(content, st) {
					if options.generate_constructor {
						if action := app.velvet_constructor_action(uri, content, st, fields, texts) {
							actions << action
						}
					}
					if options.generate_str {
						if action := app.velvet_str_action(uri, content, st, fields, texts) {
							actions << action
						}
					}
				}
				if options.extract_interface {
					if action := app.velvet_extract_interface_action(uri, content, st, texts) {
						actions << action
					}
				}
			}
		}
		if options.add_attributes {
			actions << app.velvet_attribute_actions(uri, content, sel_range)
		}
		if options.convert_if_to_match {
			if action := app.velvet_if_to_match_action(uri, content, sel_range) {
				actions << action
			}
		}
		if options.make_public {
			if action := app.velvet_make_public_action(uri, content, sel_range) {
				actions << action
			}
		}
	}
	if code_action_kind_wanted(only, code_action_kind_quickfix) {
		if options.make_mutable {
			if action := app.velvet_make_mutable_action(uri, content, sel_range) {
				actions << action
			}
		}
		if options.add_missing_match_arms {
			if action := app.velvet_missing_match_arms_action(uri, content, sel_range) {
				actions << action
			}
		}
	}
	return actions
}

fn (app &App) velvet_edit_action(uri string, content string, title string, kind string, start int, end int, text string) CodeAction {
	return CodeAction{
		title: title
		kind:  kind
		edit:  WorkspaceEdit{
			changes: {
				uri: [
					TextEdit{
						range:    LSPRange{
							start: byte_offset_to_position(content, start, app.position_encoding)
							end:   byte_offset_to_position(content, end, app.position_encoding)
						}
						new_text: text
					},
				]
			}
		}
	}
}

fn (mut app App) velvet_module_sources(uri string, content string) []string {
	dir := os.dir(uri_to_path(uri)).replace('\\', '/').trim_right('/')
	if dir != '' && dir != '/' && os.is_dir(dir) {
		app.ensure_dir_shallow_indexed(dir)
	}
	if uri in app.open_files {
		app.reindex_uri(uri)
	}
	mod_name := indexed_module_name(content)
	mut texts := []string{}
	for text in app.impl_program_files(uri, content, dir) {
		if indexed_module_name(text) == mod_name {
			texts << text
		}
	}
	return texts
}

// Fields must occupy separate lines and have explicit types. Embeddings and
// conditional members need semantic expansion, so they suppress generation.
fn velvet_struct_fields(content string, st ImplStruct) ?[]VelvetField {
	if st.type_params != '' {
		return none
	}
	masked := masked_v_code(content)
	starts := line_start_offsets(content)
	open := impl_brace_offset(masked, starts, st.decl_line, `{`)
	if open < 0 {
		return none
	}
	mut fields := []VelvetField{}
	mut seen := map[string]bool{}
	for line in masked[open + 1..st.insert - 1].split_into_lines() {
		raw := line.trim_space()
		if raw == '' || raw in ['pub:', 'mut:', 'pub mut:'] {
			continue
		}
		if raw.starts_with('@[') && raw.ends_with(']') {
			if source_attribute_content_is_conditional(raw[2..raw.len - 1]) {
				return none
			}
			continue
		}
		name := struct_field_name_from_line(raw)
		if !is_valid_v_identifier_name(name) || name == '_' || name[0].is_capital()
			|| name in seen || embedded_struct_type(raw) != '' {
			return none
		}
		typ := struct_field_source_type(raw, name)
		if typ == '' || typ.contains_any('{};') || raw.contains('$')
			|| raw.contains('@[if') {
			return none
		}
		seen[name] = true
		fields << VelvetField{
			name: name
			typ:  typ
		}
	}
	return fields
}

fn velvet_has_declaration(texts []string, name string) bool {
	for text in texts {
		for symbol in parse_document_symbols(text) {
			if symbol.kind != sym_kind_method && symbol.name.all_before('[') == name {
				return true
			}
		}
	}
	return false
}

fn velvet_has_method(texts []string, typ string, name string) bool {
	for text in texts {
		for line in source_code_lines(text) {
			_, recv_type, method := impl_method_receiver(line)
			if normalize_receiver_type(recv_type) == typ && method == name {
				return true
			}
		}
	}
	return false
}

fn velvet_snake_name(name string) string {
	mut out := ''
	for i, c in name {
		if c.is_capital() {
			if i > 0 && (!name[i - 1].is_capital()
				|| (i + 1 < name.len && name[i + 1] >= `a` && name[i + 1] <= `z`)) {
				out += '_'
			}
			out += c.ascii_str().to_lower()
		} else {
			out += c.ascii_str()
		}
	}
	return out
}

fn velvet_insert_declaration(st ImplStruct, text string) string {
	return st.nl + st.nl + text + if st.ends_file { st.nl } else { '' }
}

fn (app &App) velvet_constructor_action(uri string, content string, st ImplStruct, fields []VelvetField, texts []string) ?CodeAction {
	name := 'new_' + velvet_snake_name(st.name)
	if velvet_has_declaration(texts, name) {
		return none
	}
	pub_prefix := if content.split_into_lines()[st.decl_line].trim_space().starts_with('pub ') {
		'pub '
	} else {
		''
	}
	params := fields.map(it.name + ' ' + it.typ).join(', ')
	mut generated := pub_prefix + 'fn ' + name + '(' + params + ') ' + st.name + ' {' + st.nl
	generated += '\treturn ' + st.name + '{'
	if fields.len > 0 {
		generated += st.nl
		for field in fields {
			generated += '\t\t' + field.name + ': ' + field.name + st.nl
		}
		generated += '\t'
	}
	generated += '}' + st.nl + '}'
	return app.velvet_edit_action(uri, content, 'Generate constructor for ' + st.name,
		code_action_kind_refactor, st.insert, st.insert, velvet_insert_declaration(st, generated))
}

fn (app &App) velvet_str_action(uri string, content string, st ImplStruct, fields []VelvetField, texts []string) ?CodeAction {
	if velvet_has_method(texts, st.name, 'str') {
		return none
	}
	// Arbitrary pointers or self-referential fields can recurse through this
	// method. Limit the scaffold to scalar fields.
	for field in fields {
		if field.typ !in zero_integer_field_types && field.typ !in ['string', 'bool'] {
			return none
		}
	}
	mut parts := []string{}
	for field in fields {
		parts << field.name + ': $' + '{value.' + field.name + '}'
	}
	generated := 'pub fn (value ' + st.name + ') str() string {' + st.nl +
		"\treturn '" + st.name + '{' + parts.join(', ') + "}'" + st.nl + '}'
	return app.velvet_edit_action(uri, content, 'Generate str() for ' + st.name,
		code_action_kind_refactor, st.insert, st.insert, velvet_insert_declaration(st, generated))
}

fn (app &App) velvet_extract_interface_action(uri string, content string, st ImplStruct, texts []string) ?CodeAction {
	if st.type_params != '' {
		return none
	}
	name := st.name + 'Interface'
	if velvet_has_declaration(texts, name) {
		return none
	}
	mut methods := []VelvetMethod{}
	mut names := map[string]bool{}
	imports := parse_import_aliases(content)
	for text in texts {
		code := source_code_lines(text)
		conditions := conditional_lines_from_masked(code)
		other_imports := parse_import_aliases(text)
		for line_idx, line in code {
			header := line.trim_space()
			if !header.starts_with('pub fn ') {
				continue
			}
			rest := header[7..].trim_space()
			if !rest.starts_with('(') {
				continue
			}
			close_recv := matching_delimiter(rest, 0, `(`, `)`)
			if close_recv < 0 {
				return none
			}
			receiver_parts := rest[1..close_recv].fields()
			if receiver_parts.len < 2
				|| normalize_receiver_type(receiver_parts.last()) != st.name {
				continue
			}
			mutable := rest[1..close_recv].trim_space().starts_with('mut ')
			tail := rest[close_recv + 1..].trim_space()
			open_params := tail.index('(') or { return none }
			method := tail[..open_params].trim_space()
			if conditions[line_idx] != .none || !is_valid_v_identifier_name(method)
				|| method in names {
				return none
			}
			close_params := matching_delimiter(tail, open_params, `(`, `)`)
			if close_params < 0 {
				return none
			}
			brace := tail.index_after('{', close_params + 1) or { return none }
			signature := tail[..brace].trim_space()
			// Sibling files may use a different alias for an imported type.
			for alias, module_name in other_imports {
				if signature.contains(alias + '.')
					&& (imports[alias] or { '' }) != module_name {
					return none
				}
			}
			names[method] = true
			methods << VelvetMethod{
				signature: signature
				mutable:   mutable
			}
		}
	}
	if methods.len == 0 {
		return none
	}
	pub_prefix := if content.split_into_lines()[st.decl_line].trim_space().starts_with('pub ') {
		'pub '
	} else {
		''
	}
	mut generated := pub_prefix + 'interface ' + name + ' {' + st.nl
	for method in methods {
		if !method.mutable {
			generated += '\t' + method.signature + st.nl
		}
	}
	if methods.any(it.mutable) {
		generated += 'mut:' + st.nl
		for method in methods {
			if method.mutable {
				generated += '\t' + method.signature + st.nl
			}
		}
	}
	generated += '}'
	return app.velvet_edit_action(uri, content, 'Extract interface ' + name,
		code_action_kind_refactor, st.insert, st.insert, velvet_insert_declaration(st, generated))
}

fn velvet_brace_depth(masked string, end int) int {
	mut depth := 0
	for c in masked[..end] {
		if c == `{` {
			depth++
		} else if c == `}` {
			depth--
		}
	}
	return depth
}

// Recognize multiline declaration attributes without reading comments as data.
fn velvet_declaration_attributes(masked string, before int) string {
	mut cursor := before
	mut attributes := ''
	for cursor > 0 {
		for cursor > 0 && masked[cursor - 1] in [` `, `\t`, `\r`, `\n`] {
			cursor--
		}
		if cursor == 0 || masked[cursor - 1] != `]` {
			break
		}
		end := cursor
		mut depth := 1
		cursor--
		for cursor > 0 && depth > 0 {
			cursor--
			if masked[cursor] == `]` {
				depth++
			} else if masked[cursor] == `[` {
				depth--
			}
		}
		if depth != 0 || cursor == 0 || masked[cursor - 1] != `@` {
			break
		}
		attributes += masked[cursor + 1..end - 1] + ';'
		cursor--
	}
	return attributes
}

fn (app &App) velvet_attribute_actions(uri string, content string, rng LSPRange) []CodeAction {
	code := source_code_lines(content)
	mut header := code[rng.start.line].trim_space()
	if header.starts_with('pub ') {
		header = header[4..].trim_space()
	}
	is_struct := header.starts_with('struct ')
	is_enum := header.starts_with('enum ')
	if (!is_struct && !is_enum) || !header.contains('{') {
		return []
	}
	starts := line_start_offsets(content)
	start := starts[rng.start.line]
	masked := masked_v_code(content)
	if velvet_brace_depth(masked, start) != 0 {
		return []
	}
	open := impl_brace_offset(masked, starts, rng.start.line, `{`)
	close := matching_delimiter(masked, open, `{`, `}`)
	if close < 0 {
		return []
	}
	if is_enum && masked[open + 1..close].contains('=') {
		return []
	}
	existing := velvet_declaration_attributes(masked, start).split_any('; \t\r\n')
	nl := line_ending_after_line(content, rng.start.line)
	candidates := if is_struct { ['heap', 'soa'] } else { ['flag'] }
	mut actions := []CodeAction{}
	for attribute in candidates {
		if attribute in existing {
			continue
		}
		actions << app.velvet_edit_action(uri, content, 'Add @[' + attribute + ']',
			code_action_kind_refactor, start, start, '@[' + attribute + ']' + nl)
	}
	return actions
}

fn (app &App) velvet_make_public_action(uri string, content string, rng LSPRange) ?CodeAction {
	code := source_code_lines(content)
	line := code[rng.start.line]
	header := line.trim_space()
	if !['fn ', 'struct ', 'interface ', 'enum ', 'type ', 'const '].any(header.starts_with(it)) {
		return none
	}
	if header.starts_with('fn C.') || header.starts_with('fn JS.') {
		return none
	}
	masked := masked_v_code(content)
	starts := line_start_offsets(content)
	offset := starts[rng.start.line] + line_indent(line).len
	if velvet_brace_depth(masked, offset) != 0 {
		return none
	}
	return app.velvet_edit_action(uri, content, 'Make declaration public',
		code_action_kind_refactor, offset, offset, 'pub ')
}
