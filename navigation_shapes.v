// Copyright (c) 2026 Alexander Medvednikov. All rights reserved.
// Use of this source code is governed by a GPL license that can be found in the LICENSE file.
module main

import os

// Canonical signatures compare types, not argument names. Module-qualified
// identities keep unrelated modules' equally named types apart.
fn (mut app App) navigation_signature_type(uri string, content string, raw string) ?string {
	text := raw.trim_space()
	mut out := ''
	mut i := 0
	for i < text.len {
		c := text[i]
		if c in [` `, `\t`, `\r`, `\n`] {
			i++
			continue
		}
		if !is_ident_start(c) {
			if c !in [`[`, `]`, `(`, `)`, `&`, `?`, `!`, `,`, `.`, `*`, `+`, `-`]
				&& !c.is_digit() {
				return none
			}
			out += text[i..i + 1]
			i++
			continue
		}
		start := i
		for i < text.len && (is_ident_char(text[i]) || text[i] == `.`) { i++ }
		word := text[start..i]
		if word == 'fn' && text[i..].trim_space().starts_with('(') {
			signature := app.navigation_method_signature(uri, content, text[i..].trim_space()) or {
				return none
			}
			return out + 'fn' + signature
		}
		if word in builtin_receiver_types || word in ['map', 'chan', 'thread', 'voidptr', 'byteptr',
			'charptr', 'any', 'void', 'fn', 'mut', 'shared', 'none'] {
			out += word
		} else {
			named := app.navigation_named_type(uri, content, word) or { return none }
			out += '{' + navigation_key(named) + '}'
		}
	}
	return out
}

fn (mut app App) navigation_method_signature(uri string, content string, raw string) ?string {
	open := raw.index('(') or { return none }
	close := matching_delimiter(raw, open, `(`, `)`)
	if close < 0 { return none }
	mut types := []string{}
	for argument in split_top_level_commas(raw[open + 1..close]) {
		mut arg := argument.trim_space()
		if arg == '' { continue }
		mut modifier := ''
		if arg.starts_with('mut ') || arg.starts_with('shared ') {
			modifier = arg.all_before(' ') + ':'
			arg = arg.all_after(' ').trim_space()
		}
		first := first_word(arg)
		// Unnamed callback parameters can start with these multiword type prefixes.
		if first != '' && first !in ['fn', 'chan', 'thread'] && first !in builtin_receiver_types
			&& is_valid_v_identifier_name(first) && first[0] >= `a` && first[0] <= `z`
			&& arg.len > first.len {
			arg = arg[first.len..].trim_space()
		}
		canonical := app.navigation_signature_type(uri, content, arg) or { return none }
		types << modifier + canonical
	}
	returned := app.navigation_signature_type(uri, content, raw[close + 1..].trim_space()) or {
		return none
	}
	return '(' + types.join(',') + ')' + returned
}

fn navigation_method_header(content string, line int) string {
	lines := source_code_lines(content)
	if line < 0 || line >= lines.len { return '' }
	mut result := ''
	mut parens := 0
	mut brackets := 0
	for i in line .. lines.len {
		if i > line + 30 { return '' }
		for c in lines[i] {
			if c == `{` && parens == 0 && brackets == 0 { return result.trim_space() }
			if c == `(` { parens++ }
			if c == `)` { parens-- }
			if c == `[` { brackets++ }
			if c == `]` { brackets-- }
			result += c.ascii_str()
		}
		result += ' '
	}
	return ''
}

fn navigation_body_parts(body string) []string {
	mut parts := []string{}
	mut start := 0
	mut depth := 0
	for i, c in body {
		if c in [`(`, `[`, `{`] { depth++ }
		if c in [`)`, `]`, `}`] { depth-- }
		if c == `\n` && depth == 0 {
			parts << body[start..i]
			start = i + 1
		}
	}
	parts << body[start..]
	return parts
}

// An uncertain signature invalidates the shape. A plausible match is not
// enough to claim that an unrelated type implements an interface.
fn (mut app App) navigation_shape(typ NavigationType, mut cache map[string]NavigationShape, stack []string) NavigationShape {
	key := navigation_key(typ)
	if cached := cache[key] { return cached }
	if key in stack || stack.len >= 8 || typ.symbol.name.contains('[') || typ.kind == 'sum' {
		return NavigationShape{}
	}
	mut next_stack := stack.clone()
	next_stack << key
	mut members := map[string]NavigationMember{}
	mut valid := true
	if typ.kind == 'alias' {
		rhs := navigation_alias_rhs(typ.content, typ.symbol)
		if navigation_type_name(rhs) !in builtin_receiver_types {
			base := app.navigation_named_type(typ.uri, typ.content, rhs) or {
				return NavigationShape{}
			}
			inherited := app.navigation_shape(base, mut cache, next_stack)
			if !inherited.valid { return NavigationShape{} }
			members = inherited.members.clone()
		}
	} else if typ.kind in ['struct', 'interface'] {
		body := navigation_body(typ) or { return NavigationShape{} }
		masked := masked_v_code(typ.content)
		mut offset := body.start
		mut is_mutable := false
		mut is_public := typ.kind == 'interface'
		mut declared_names := map[string]bool{}
		for part in navigation_body_parts(masked[body.start..body.end]) {
			mut segment_offset := offset
			for segment in part.split(';') {
				raw := segment.trim_space()
				if raw == '' {
					segment_offset += segment.len + 1
					continue
				}
				if raw.starts_with('@[') {
					close := matching_delimiter(raw, 1, `[`, `]`)
					// A standalone attribute contributes no member. If declaration
					// text follows on the same line, do not silently omit it.
					if close < 0 || raw[close + 1..].trim_space() != '' { valid = false }
					segment_offset += segment.len + 1
					continue
				}
				if raw in ['mut:', 'pub:', 'pub mut:', 'pub mut mut:'] {
					is_mutable = raw.contains('mut')
					is_public = raw.starts_with('pub') || typ.kind == 'interface'
					segment_offset += segment.len + 1
					continue
				}
				mut modifier := ''
				mut declaration := raw
				if typ.kind == 'struct' { modifier, declaration = split_field_modifier(raw) }
				mut name_end := 0
				for name_end < declaration.len && is_ident_char(declaration[name_end]) {
					name_end++
				}
				name := declaration[..name_end]
				rest := declaration[name_end..].trim_space()
				if name == '' || name[0].is_capital() || rest.starts_with('.') {
					embedded := app.navigation_named_type(typ.uri, typ.content, raw) or {
						valid = false
						segment_offset += segment.len + 1
						continue
					}
					shape := app.navigation_shape(embedded, mut cache, next_stack)
					valid = valid && shape.valid && (typ.kind != 'interface' || embedded.kind == 'interface')
					for member_name, member in shape.members {
						if member_name in members && members[member_name].signature != member.signature {
							valid = false
						} else if member_name !in members {
							members[member_name] = member
						}
					}
					segment_offset += segment.len + 1
					continue
				}
				is_method := rest.starts_with('(')
				if name in declared_names { valid = false }
				declared_names[name] = true
				if is_method && typ.kind != 'interface' {
					valid = false
					segment_offset += segment.len + 1
					continue
				}
				signature := if is_method {
					app.navigation_method_signature(typ.uri, typ.content, rest) or { '' }
				} else {
					app.navigation_signature_type(typ.uri, typ.content, rest.all_before('=').all_before('@[')) or { '' }
				}
				if signature == '' { valid = false }
				name_offset := segment_offset + segment.len - segment.trim_left(' \t\r').len +
					raw.len - declaration.len
				members[name] = NavigationMember{
					name:       name
					signature:  signature
					is_method:  is_method
					// An inline modifier overrides the section for this member only.
					is_mutable: if modifier == '' { is_mutable } else { modifier != 'pub' }
					is_public:  if modifier == '' { is_public } else { modifier != 'mut' }
					location:   Location{
						uri:   typ.uri
						range: LSPRange{
							start: byte_offset_to_position(typ.content, name_offset, app.position_encoding)
							end:   byte_offset_to_position(typ.content, name_offset + name.len, app.position_encoding)
						}
					}
				}
				segment_offset += segment.len + 1
			}
			offset += part.len + 1
		}
	}
	if typ.kind != 'interface' {
		dir := os.dir(uri_to_path(typ.uri))
		mut declared_methods := map[string]bool{}
		app.ensure_dir_shallow_indexed(dir)
		active := app.active_indexed_source_file_names(dir, '')
		for uri in app.indexed_uris_in_dir(dir) {
			if typ.uri.ends_with('.vsh') {
				if uri != typ.uri { continue }
			} else if os.file_name(uri_to_path(uri)) !in active {
				continue
			}
			entry := app.symbol_index[uri] or { continue }
			if entry.module_name != indexed_module_name(typ.content) { continue }
			source := app.index_source_for(uri) or { continue }
			for symbol in entry.symbols() {
				if symbol.kind != sym_kind_method
					|| method_receiver_type(symbol.name) != typ.symbol.name.all_before('[') {
					continue
				}
				if entry.condition_at(symbol.range.start.line) != .none {
					valid = false
					continue
				}
				header := navigation_method_header(source, symbol.range.start.line)
				fn_text := header.all_after('fn ').trim_space()
				close := matching_delimiter(fn_text, 0, `(`, `)`)
				if close < 0 {
					valid = false
					continue
				}
				receiver := fn_text[1..close].trim_space()
				method := fn_text[close + 1..].trim_space()
				name := extract_simple_fn_name(symbol.name)
				if name in declared_methods {
					valid = false
					continue
				}
				declared_methods[name] = true
				if method.all_before('(').contains('[') {
					valid = false
					continue
				}
				signature := app.navigation_method_signature(uri, source, method) or {
					valid = false
					continue
				}
				members[name] = NavigationMember{
					name:       name
					signature:  signature
					is_method:  true
					is_mutable: receiver.starts_with('mut ')
					is_public:  header.starts_with('pub ')
					location:   Location{ uri: uri, range: symbol.selection_range }
				}
			}
		}
	}
	shape := NavigationShape{ valid: valid, members: members }
	cache[key] = shape
	return shape
}

fn navigation_shape_satisfies(candidate NavigationType, actual NavigationShape, iface NavigationType, required NavigationShape) bool {
	if !actual.valid || !required.valid || required.members.len == 0 { return false }
	cross_module := normalized_index_path(os.dir(uri_to_path(candidate.uri))) != normalized_index_path(os.dir(uri_to_path(iface.uri)))
	for name, want in required.members {
		have := actual.members[name] or { return false }
		if have.signature != want.signature || have.is_method != want.is_method
			|| (want.is_mutable && !have.is_mutable) || (cross_module && !have.is_public) {
			return false
		}
	}
	return true
}

fn (mut app App) navigation_is_subtype(child NavigationType, parent NavigationType, mut cache map[string]NavigationShape) bool {
	if navigation_key(child) == navigation_key(parent) { return false }
	if parent.kind == 'sum' {
		for variant in navigation_alias_rhs(parent.content, parent.symbol).split('|') {
			resolved := app.navigation_named_type(parent.uri, parent.content, variant) or { continue }
			if navigation_key(resolved) == navigation_key(child) { return true }
		}
	}
	if parent.kind != 'interface' { return false }
	actual := app.navigation_shape(child, mut cache, [])
	required := app.navigation_shape(parent, mut cache, [])
	// Equivalent shapes do not create an endlessly cycling interface graph.
	if child.kind == 'interface' && actual.members.len <= required.members.len { return false }
	return navigation_shape_satisfies(child, actual, parent, required)
}
