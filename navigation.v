// Copyright (c) 2026 Alexander Medvednikov. All rights reserved.
// Use of this source code is governed by a GPL license that can be found in the LICENSE file.
module main

import json2
import os

// Type and call hierarchy items share the required LSP wire fields.
struct TypeHierarchyParams {
	item CallHierarchyItem
}

struct NavigationType {
	uri     string
	content string
	symbol  DocumentSymbol
	kind    string
}

struct NavigationMember {
	name       string
	signature  string
	location   Location
	is_method  bool
	is_mutable bool
	is_public  bool
}

struct NavigationShape {
	valid   bool
	members map[string]NavigationMember
}

const navigation_type_limit = 1000

fn navigation_type_name(typ string) string {
	mut t := typ.trim_space()
	for t.len > 0 {
		if t.starts_with('mut ') || t.starts_with('shared ') {
			t = t.all_after(' ').trim_space()
		} else if t[0] in [`&`, `?`, `!`] {
			t = t[1..].trim_space()
		} else if t.starts_with('[') {
			close := matching_delimiter(t, 0, `[`, `]`)
			if close < 0 { return '' }
			t = t[close + 1..].trim_space()
		} else if t.starts_with('map[') {
			close := matching_delimiter(t, 3, `[`, `]`)
			if close < 0 { return '' }
			t = t[close + 1..].trim_space()
		} else {
			break
		}
	}
	name := t.all_before('[').trim_space()
	if name == '' || name.contains(' ') || name.contains('(') || name.contains('|') { return '' }
	for part in name.split('.') {
		if !is_valid_v_identifier_name(part) { return '' }
	}
	return name
}

fn navigation_key(typ NavigationType) string {
	path := uri_to_path(typ.uri)
	scope := if path.ends_with('.vsh') { path } else { os.dir(path) }
	return '${normalized_index_path(scope)}\x00${indexed_module_name(typ.content)}\x00${typ.symbol.name.all_before('[')}'
}

fn navigation_location(typ NavigationType) Location {
	return Location{ uri: typ.uri, range: typ.symbol.selection_range }
}

fn navigation_type_from_symbol(uri string, content string, symbol DocumentSymbol) ?NavigationType {
	mut kind := match symbol.kind {
		sym_kind_struct { 'struct' }
		sym_kind_enum { 'enum' }
		sym_kind_interface { 'interface' }
		sym_kind_class { 'alias' }
		else { return none }
	}
	if kind == 'alias' && navigation_alias_rhs(content, symbol).contains('|') { kind = 'sum' }
	return NavigationType{ uri: uri, content: content, symbol: symbol, kind: kind }
}

fn navigation_alias_rhs(content string, symbol DocumentSymbol) string {
	lines := source_code_lines(content)
	line := symbol.range.start.line
	if line < 0 || line >= lines.len || !lines[line].contains('=') { return '' }
	mut rhs := lines[line].all_after('=').trim_space()
	for next in line + 1 .. lines.len {
		part := lines[next].trim_space()
		if part == '' { continue }
		if !part.starts_with('|') { break }
		rhs += ' ' + part
	}
	return rhs
}

// Preserve an alias as the destination. Wrappers and generic arguments lead
// to the named declaration; duplicate or conditional declarations are unknown.
fn (mut app App) navigation_named_type(uri string, content string, typ string) ?NavigationType {
	name := navigation_type_name(typ)
	if name == '' || name in builtin_receiver_types { return none }
	if uri.ends_with('.vsh') && !name.contains('.') {
		app.reindex_uri(uri)
		entry := app.symbol_index[uri] or { return none }
		mut matches := []NavigationType{}
		for symbol in entry.doc_symbols {
			if symbol.name.all_before('[') != name { continue }
			node := navigation_type_from_symbol(uri, content, symbol) or { continue }
			if entry.condition_at(symbol.range.start.line) != .none { return none }
			matches << node
		}
		return if matches.len == 1 { matches[0] } else { none }
	}
	dir, simple, require_public, module_name := app.receiver_type_scope(uri, content, name)
	if dir == '' || simple == '' || module_name == '' { return none }
	lexical_dir := lexical_index_path(dir)
	canonical_dir := normalized_index_path(dir)
	for open_uri, _ in app.open_files {
		if same_index_dir(os.dir(uri_to_path(open_uri)), lexical_dir, canonical_dir) {
			app.reindex_uri(open_uri)
		}
	}
	active_test := if !require_public && uri.ends_with('_test.v') {
		os.file_name(uri_to_path(uri))
	} else {
		''
	}
	active := app.active_indexed_source_file_names(dir, active_test)
	app.ensure_dir_shallow_indexed(dir, ShallowIndexFilter{ active_files: active })
	mut found := []NavigationType{}
	for candidate_uri in app.indexed_uris_in_dir(dir) {
		if os.file_name(uri_to_path(candidate_uri)) !in active { continue }
		entry := app.symbol_index[candidate_uri] or { continue }
		if entry.module_name != module_name { continue }
		source := app.index_source_for(candidate_uri) or { continue }
		lines := source_code_lines(source)
		for symbol in entry.doc_symbols {
			if symbol.name.all_before('[') != simple { continue }
			node := navigation_type_from_symbol(candidate_uri, source, symbol) or { continue }
			if entry.condition_at(symbol.range.start.line) != .none { return none }
			if require_public && (symbol.range.start.line >= lines.len
				|| !lines[symbol.range.start.line].trim_space().starts_with('pub ')) {
				continue
			}
			found << node
		}
	}
	return if found.len == 1 { found[0] } else { none }
}

fn (mut app App) navigation_type_at(uri string, position Position) ?NavigationType {
	content := app.index_source_for(uri) or { return none }
	lines := content.split_into_lines()
	if position.line < 0 || position.line >= lines.len || position.char < 0
		|| position_in_string_or_comment(content, position, app.position_encoding) {
		return none
	}
	app.reindex_uri(uri)
	line := lines[position.line]
	start, end := find_word_bounds_at_col(line, position.char, app.position_encoding)
	if start < 0 || end <= start { return none }
	first := encoded_col_to_byte(line, start, app.position_encoding)
	last := encoded_col_to_byte(line, end, app.position_encoding)
	word := line[first..last]
	if word in ['it', 'err'] || source_line_is_module_or_import_declaration(lines, position.line) {
		return none
	}
	expr := line[expression_start_before(line, last)..last]
	if is_type_name(word) {
		if named := app.navigation_named_type(uri, content, expr) { return named }
	}
	mut at := position
	// The LHS precedes the initializer. Read the whole declaration, but never
	// later statements, to determine the type at its declaration too.
	if line[last..].trim_space().starts_with(':=') {
		at = Position{
			line: position.line
			char: byte_to_encoded_col(line, line.len, app.position_encoding)
		}
	}
	mut inferred := app.expression_type(uri, content, expr, at)
	if inferred == '' && line[last..].trim_space().starts_with('(') {
		inferred = app.expression_type(uri, content, expr + '()', at)
	}
	if inferred != '' {
		if named := app.navigation_named_type(uri, content, inferred) { return named }
	}
	for symbol in app.index_doc_symbols(uri) {
		if symbol.range.start.line == position.line && symbol.kind in [
			sym_kind_function,
			sym_kind_method,
		] && extract_simple_fn_name(symbol.name) == word {
			header := navigation_method_header(content, position.line)
			return app.navigation_named_type(uri, content, signature_return_type(header))
		}
		for child in symbol.children {
			if child.kind == sym_kind_field && child.range.start.line == position.line && child.name == word {
				field_type := line[last..].all_before('=').all_before('@[').trim_space()
				return app.navigation_named_type(uri, content, field_type)
			}
		}
	}
	return none
}

fn (mut app App) handle_type_definition(request Request) Response {
	params := json2.decode[TextDocumentPositionParams](request.params) or {
		return Response{ id: request.id, result: 'null' }
	}
	if typ := app.navigation_type_at(params.text_document.uri, params.position) {
		return Response{ id: request.id, result: [navigation_location(typ)] }
	}
	return Response{ id: request.id, result: 'null' }
}

fn navigation_body(typ NavigationType) ?ByteRange {
	masked := masked_v_code(typ.content)
	starts := line_start_offsets(typ.content)
	line := typ.symbol.range.start.line
	if line < 0 || line >= starts.len { return none }
	mut start := starts[line]
	for start < masked.len && masked[start] != `{` {
		if masked[start] == `\n` && start + 1 < masked.len {
			rest := masked[start + 1..].trim_left(' \t\r\n')
			if rest.starts_with('fn ') || rest.starts_with('pub ') || rest.starts_with('struct ')
				|| rest.starts_with('interface ') || rest.starts_with('type ') {
				return none
			}
		}
		start++
	}
	if start >= masked.len { return none }
	end := matching_delimiter(masked, start, `{`, `}`)
	if end < 0 { return none }
	return ByteRange{ start: start + 1, end: end }
}

fn navigation_item(typ NavigationType, encoding PositionEncoding) CallHierarchyItem {
	mut range := typ.symbol.range
	if typ.kind in ['struct', 'interface', 'enum'] {
		if body := navigation_body(typ) {
			range = LSPRange{
				start: typ.symbol.range.start
				end:   byte_offset_to_position(typ.content, body.end + 1, encoding)
			}
		}
	}
	return CallHierarchyItem{
		name:            typ.symbol.name
		kind:            typ.symbol.kind
		uri:             typ.uri
		range:           range
		selection_range: typ.symbol.selection_range
		detail:          indexed_module_name(typ.content)
	}
}

fn (mut app App) handle_prepare_type_hierarchy(request Request) Response {
	params := json2.decode[TextDocumentPositionParams](request.params) or {
		return Response{ id: request.id, result: 'null' }
	}
	if typ := app.navigation_type_at(params.text_document.uri, params.position) {
		return Response{ id: request.id, result: [navigation_item(typ, app.position_encoding)] }
	}
	return Response{ id: request.id, result: 'null' }
}

// Snapshot the project and directly imported modules. Unsaved buffers win;
// hierarchy results are never cached across edits.
fn (mut app App) navigation_types(uri string, target NavigationType) []NavigationType {
	scope := app.index_scope_for_uri(uri)
	if uri.ends_with('.vsh') { app.reindex_uri(uri) } else { app.ensure_index_scope(scope) }
	mut allowed := map[string]bool{}
	for indexed_uri, _ in app.symbol_index {
		if indexed_uri.ends_with('.vsh') && indexed_uri != uri { continue }
		if (uri.ends_with('.vsh') && indexed_uri == uri)
			|| (!uri.ends_with('.vsh') && uri_is_in_index_scope(indexed_uri, scope))
			|| indexed_uri == target.uri {
			allowed[indexed_uri] = true
		}
	}
	for indexed_uri in allowed.keys() {
		source := app.index_source_for(indexed_uri) or { continue }
		for imported in parse_import_refs(source) {
			dir := app.resolve_indexed_import_module_dir(imported.path, os.dir(uri_to_path(indexed_uri)))
			if dir == '' { continue }
			app.ensure_dir_shallow_indexed(dir)
			for other in app.indexed_uris_in_dir(dir) {
				if !other.ends_with('.vsh') { allowed[other] = true }
			}
		}
	}
	mut uris := allowed.keys()
	uris.sort()
	mut nodes := []NavigationType{}
	mut seen := map[string]bool{}
	mut ambiguous := map[string]bool{}
	for indexed_uri in uris {
		entry := app.symbol_index[indexed_uri] or { continue }
		source := app.index_source_for(indexed_uri) or { continue }
		dir := os.dir(uri_to_path(indexed_uri))
		active := app.active_indexed_source_file_names(dir, if indexed_uri == uri && uri.ends_with('_test.v') {
			os.file_name(uri_to_path(uri))
		} else {
			''
		})
		if !(indexed_uri == uri && uri.ends_with('.vsh'))
			&& os.file_name(uri_to_path(indexed_uri)) !in active {
			continue
		}
		for symbol in entry.doc_symbols {
			node := navigation_type_from_symbol(indexed_uri, source, symbol) or { continue }
			key := navigation_key(node)
			if entry.condition_at(symbol.range.start.line) != .none || key in seen {
				ambiguous[key] = true
				continue
			}
			seen[key] = true
			nodes << node
			if nodes.len >= navigation_type_limit {
				app.send_log_message('type hierarchy: project exceeds the ${navigation_type_limit}-type analysis budget', 2)
				return []NavigationType{}
			}
		}
	}
	return nodes.filter(navigation_key(it) !in ambiguous)
}

fn (mut app App) navigation_hierarchy(request Request, supertypes bool) Response {
	params := json2.decode[TypeHierarchyParams](request.params) or {
		return Response{ id: request.id, result: []CallHierarchyItem{} }
	}
	item := params.item
	source := app.index_source_for(item.uri) or {
		return Response{ id: request.id, result: []CallHierarchyItem{} }
	}
	target := app.navigation_named_type(item.uri, source, item.name) or {
		return Response{ id: request.id, result: []CallHierarchyItem{} }
	}
	// A stale item must not silently switch to a different declaration.
	if target.uri != item.uri || target.symbol.selection_range != item.selection_range {
		return Response{ id: request.id, result: []CallHierarchyItem{} }
	}
	nodes := app.navigation_types(item.uri, target)
	mut cache := map[string]NavigationShape{}
	mut results := []CallHierarchyItem{}
	for node in nodes {
		if request.id in app.cancelled_requests { break }
		matches := if supertypes {
			app.navigation_is_subtype(target, node, mut cache)
		} else {
			app.navigation_is_subtype(node, target, mut cache)
		}
		if matches { results << navigation_item(node, app.position_encoding) }
	}
	return Response{ id: request.id, result: results }
}

fn (mut app App) handle_type_hierarchy_supertypes(request Request) Response {
	return app.navigation_hierarchy(request, true)
}

fn (mut app App) handle_type_hierarchy_subtypes(request Request) Response {
	return app.navigation_hierarchy(request, false)
}

fn (mut app App) navigation_implementation_subject(uri string, position Position) ?(NavigationType, string) {
	content := app.index_source_for(uri) or { return none }
	lines := content.split_into_lines()
	if position.line < 0 || position.line >= lines.len || position.char < 0
		|| position_in_string_or_comment(content, position, app.position_encoding) {
		return none
	}
	app.reindex_uri(uri)
	start, end := find_word_bounds_at_col(lines[position.line], position.char, app.position_encoding)
	if start < 0 || end <= start { return none }
	word := substr_by_char_bounds(lines[position.line], start, end, app.position_encoding)
	receiver := member_expression_at_cursor(lines[position.line], end, app.position_encoding)
	if receiver != '' {
		receiver_type := app.expression_type(uri, content, receiver, position)
		if typ := app.navigation_named_type(uri, content, receiver_type) { return typ, word }
	}
	for symbol in app.index_doc_symbols(uri) {
		if symbol.kind == sym_kind_method && symbol.range.start.line == position.line
			&& extract_simple_fn_name(symbol.name) == word {
			if typ := app.navigation_named_type(uri, content, method_receiver_type(symbol.name)) {
				return typ, word
			}
		}
		if symbol.kind == sym_kind_interface {
			typ := navigation_type_from_symbol(uri, content, symbol) or { continue }
			mut cache := map[string]NavigationShape{}
			shape := app.navigation_shape(typ, mut cache, [])
			if member := shape.members[word] {
				if member.location.uri == uri && member.location.range.start.line == position.line {
					return typ, word
				}
			}
		}
	}
	typ := app.navigation_type_at(uri, position) or { return none }
	return typ, ''
}

// Shared by implementation navigation and implementation-count lenses. Match
// every interface member's type/signature, not just equally named methods.
fn (mut app App) implementation_locations_at(uri string, position Position) []Location {
	target, member := app.navigation_implementation_subject(uri, position) or { return []Location{} }
	nodes := app.navigation_types(uri, target)
	mut cache := map[string]NavigationShape{}
	target_shape := app.navigation_shape(target, mut cache, [])
	mut results := []Location{}
	mut seen := map[string]bool{}
	for node in nodes {
		if navigation_key(node) == navigation_key(target) { continue }
		shape := app.navigation_shape(node, mut cache, [])
		matches := if target.kind == 'interface' {
			node.kind != 'interface' && navigation_shape_satisfies(node, shape, target, target_shape)
		} else {
			node.kind == 'interface' && navigation_shape_satisfies(target, target_shape, node, shape)
		}
		if !matches { continue }
		location := if member == '' {
			navigation_location(node)
		} else {
			matched := shape.members[member] or { continue }
			matched.location
		}
		key := '${location.uri}:${location.range.start.line}:${location.range.start.char}'
		if key !in seen {
			seen[key] = true
			results << location
		}
	}
	return results
}

fn (mut app App) handle_implementation(request Request) Response {
	params := json2.decode[TextDocumentPositionParams](request.params) or {
		return Response{ id: request.id, result: []Location{} }
	}
	return Response{
		id:     request.id
		result: app.implementation_locations_at(params.text_document.uri, params.position)
	}
}
