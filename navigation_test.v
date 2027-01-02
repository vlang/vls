module main

import json2
import os

fn navigation_fixture(files map[string]string) (&App, string) {
	dir := make_unique_temp_path('vls_navigation', '/fixture')
	os.mkdir_all(dir) or { panic(err) }
	os.write_file(os.join_path(dir, 'v.mod'), "Module { name: 'navigation_fixture' }") or { panic(err) }
	mut app := &App{
		workspace_roots:   [dir]
		position_encoding: .utf16
		open_files:        map[string]string{}
	}
	for relative, content in files {
		path := os.join_path(dir, relative)
		os.mkdir_all(os.dir(path)) or { panic(err) }
		os.write_file(path, content) or { panic(err) }
		uri := path_to_uri(path)
		app.open_files[uri] = content
		app.reindex_uri(uri)
	}
	return app, dir
}

fn navigation_test_position(content string, needle string, offset int, enc PositionEncoding) Position {
	idx := content.index(needle) or { panic('missing `${needle}`') }
	return byte_offset_to_position(content, idx + offset, enc)
}

fn navigation_test_request(uri string, position Position) Request {
	return Request{
		id:     91
		params: json2.encode(TextDocumentPositionParams{
			text_document: TextDocumentIdentifier{ uri: uri }
			position:      position
		})
	}
}

fn test_implementation_rejects_duplicate_or_unparsed_member_declarations() {
	source := 'module main\ninterface Reader {\n\tread() int\n}\nstruct Ambiguous {}\nfn (a Ambiguous) read() string { return "" }\nfn (a Ambiguous) read() int { return 1 }\ninterface Incomplete {\n\tread() int\n\t@[deprecated] write(value int)\n}\ninterface Duplicate {\n\tread() int\n\tread() int\n}\n'
	mut app, dir := navigation_fixture({
		'main.v': source
	})
	defer { os.rmdir_all(dir) or {} }
	uri := path_to_uri(os.join_path(dir, 'main.v'))
	position := navigation_test_position(source, 'Reader', 2, app.position_encoding)
	ambiguous := app.implementation_locations_at(uri, position)
	assert ambiguous.len == 0
	for name in ['Incomplete', 'Duplicate'] {
		typ := app.navigation_named_type(uri, source, name) or { panic('missing interface') }
		mut shapes := map[string]NavigationShape{}
		assert !app.navigation_shape(typ, mut shapes, []).valid
	}
}

fn test_type_definition_resolves_inferred_values_and_members_across_files() {
	main_source := 'module main\nfn main() {\n\tticket := Ticket{}\n\tbox := Envelope{item: ticket}\n\tprintln(ticket)\n\tprintln(box.item)\n}\n'
	types_source := 'module main\nstruct Ticket {}\nstruct Envelope {\n\titem Ticket\n}\n'
	mut app, dir := navigation_fixture({
		'main.v':  main_source
		'types.v': types_source
	})
	defer { os.rmdir_all(dir) or {} }
	uri := path_to_uri(os.join_path(dir, 'main.v'))
	for needle, offset in {
		'println(ticket)': 10
		'box.item':        5
		'ticket :=':       2
	} {
		position := navigation_test_position(main_source, needle, offset, app.position_encoding)
		response := app.handle_type_definition(navigation_test_request(uri, position))
		assert response.result is []Location
		locations := response.result as []Location
		assert locations.len == 1
		assert locations[0].uri == path_to_uri(os.join_path(dir, 'types.v'))
		assert locations[0].range.start.line == 1
		assert locations[0].range.start.char == 7
	}
}

fn test_type_definition_preserves_aliases_and_resolves_pointer_generic_containers() {
	source := 'module main\nstruct Ticket {}\nstruct Box[T] {\n\tvalue T\n}\ntype TicketAlias = Ticket\nfn inspect(value &Box[int], alias TicketAlias, tickets []Ticket) {\n\tprintln(value)\n\tprintln(alias)\n\tprintln(tickets)\n}\n'
	mut app, dir := navigation_fixture({
		'main.v': source
	})
	defer { os.rmdir_all(dir) or {} }
	uri := path_to_uri(os.join_path(dir, 'main.v'))
	for needle, expected in {
		'println(value)':   'Box[T]'
		'println(alias)':   'TicketAlias'
		'println(tickets)': 'Ticket'
	} {
		position := navigation_test_position(source, needle, 10, app.position_encoding)
		typ := app.navigation_type_at(uri, position) or { panic('missing type for ${needle}') }
		assert typ.symbol.name == expected
	}
	assert navigation_type_name('?&Box[int]') == 'Box'
	assert navigation_type_name('map[string][]Ticket') == 'Ticket'
}

fn test_type_definition_uses_import_aliases_and_negotiated_unicode_positions() {
	source := 'module main\nimport model as m\nfn show(value m.Ticket) {\n\tprintln(value)\n}\n'
	model := 'module model\n/* 🚀 */ pub struct Ticket {}\n'
	mut app, dir := navigation_fixture({
		'main.v':        source
		'model/model.v': model
	})
	defer { os.rmdir_all(dir) or {} }
	uri := path_to_uri(os.join_path(dir, 'main.v'))
	position := navigation_test_position(source, 'println(value)', 10, app.position_encoding)
	typ := app.navigation_type_at(uri, position) or { panic('missing imported type') }
	assert typ.uri == path_to_uri(os.join_path(dir, 'model/model.v'))
	assert typ.symbol.selection_range.start.char == 20
	assert typ.symbol.selection_range.end.char == 26
}

fn test_type_definition_does_not_return_value_declarations_or_text_in_comments() {
	source := 'module main\nstruct Ticket {}\nfn main() {\n\tvalue := 1\n\tprintln(value)\n\t// Ticket should not navigate\n\tprintln("Ticket")\n}\n'
	mut app, dir := navigation_fixture({
		'main.v': source
	})
	defer { os.rmdir_all(dir) or {} }
	uri := path_to_uri(os.join_path(dir, 'main.v'))
	for needle, offset in {
		'println(value)': 10
		'// Ticket':      5
		'"Ticket"':       3
	} {
		position := navigation_test_position(source, needle, offset, app.position_encoding)
		assert app.navigation_type_at(uri, position) == none
	}
}

fn test_implementation_checks_signatures_and_navigates_methods_in_both_directions() {
	iface := 'module main\ninterface Writer {\n\twrite(text string) int\n}\n'
	implementations := 'module main\nstruct Good {}\nfn (g Good) write(value string) int { return 0 }\nstruct Wrong {}\nfn (w Wrong) write(value int) int { return 0 }\nstruct BadResult {}\nfn (b BadResult) write(value string) bool { return false }\n'
	mut app, dir := navigation_fixture({
		'interface.v':       iface
		'implementations.v': implementations
	})
	defer { os.rmdir_all(dir) or {} }
	uri := path_to_uri(os.join_path(dir, 'interface.v'))
	impl_uri := path_to_uri(os.join_path(dir, 'implementations.v'))
	position := navigation_test_position(iface, 'Writer', 2, app.position_encoding)
	types := app.implementation_locations_at(uri, position)
	assert types.len == 1
	assert types[0].uri == impl_uri
	assert types[0].range.start.line == 1
	method_position := navigation_test_position(iface, 'write(', 2, app.position_encoding)
	methods := app.implementation_locations_at(uri, method_position)
	assert methods.len == 1
	assert methods[0].uri == impl_uri
	assert methods[0].range.start.line == 2
	reverse := app.implementation_locations_at(impl_uri, methods[0].range.start)
	assert reverse.len == 1
	assert reverse[0].uri == uri
	assert reverse[0].range.start.line == 2
}

fn test_implementation_checks_fields_and_mutability() {
	source := 'module main\ninterface Named {\nmut:\n\tname string\n}\nstruct Good {\nmut:\n\tname string\n}\nstruct Immutable {\n\tname string\n}\nstruct WrongType {\nmut:\n\tname int\n}\n'
	mut app, dir := navigation_fixture({
		'main.v': source
	})
	defer { os.rmdir_all(dir) or {} }
	uri := path_to_uri(os.join_path(dir, 'main.v'))
	position := navigation_test_position(source, 'Named', 2, app.position_encoding)
	locations := app.implementation_locations_at(uri, position)
	assert locations.len == 1
	assert locations[0].range.start.line == 5
}

fn test_implementation_reads_inline_field_modifiers() {
	source := 'module main\ninterface Named {\nmut:\n\tname string\n\tage int\n}\nstruct Inline {\n\tmut name string\n\tpub mut age int\n}\nstruct LaterField {\n\tmut name string\n\tage int\n}\nstruct PublicOnly {\nmut:\n\tname string\n\tpub age int\n}\n'
	mut app, dir := navigation_fixture({
		'main.v': source
	})
	defer { os.rmdir_all(dir) or {} }
	uri := path_to_uri(os.join_path(dir, 'main.v'))
	position := navigation_test_position(source, 'Named', 2, app.position_encoding)
	locations := app.implementation_locations_at(uri, position)
	assert locations.map(it.range.start.line) == [6]
	typ := app.navigation_named_type(uri, source, 'Inline') or { panic('missing struct') }
	mut cache := map[string]NavigationShape{}
	shape := app.navigation_shape(typ, mut cache, [])
	assert !shape.members['name'].is_public
	assert shape.members['age'].is_public
	assert shape.members['age'].location.range.start == Position{ line: 8, char: 9 }
}

fn test_implementation_distinguishes_equal_type_names_in_other_modules() {
	contracts := 'module contracts\npub struct Message {}\npub interface Consumer {\n\tconsume(message Message) int\n}\n'
	implementations := 'module main\nimport contracts\nstruct Good {}\npub fn (g Good) consume(value contracts.Message) int { return 0 }\nstruct Message {}\nstruct Wrong {}\npub fn (w Wrong) consume(value Message) int { return 0 }\nfn use(value contracts.Consumer) {}\n'
	mut app, dir := navigation_fixture({
		'contracts/api.v': contracts
		'main.v':          implementations
	})
	defer { os.rmdir_all(dir) or {} }
	uri := path_to_uri(os.join_path(dir, 'main.v'))
	position := navigation_test_position(implementations, 'contracts.Consumer', 12, app.position_encoding)
	locations := app.implementation_locations_at(uri, position)
	assert locations.len == 1
	assert locations[0].uri == uri
	assert locations[0].range.start.line == 2
}

fn test_type_hierarchy_handles_structural_interfaces_and_sum_variants() {
	source := 'module main\ninterface Basic {\n\tname() string\n}\ninterface Rich {\n\tBasic\n\tcount() int\n}\nstruct Item {}\nfn (i Item) name() string { return "" }\nfn (i Item) count() int { return 0 }\nstruct Other {}\ntype Choice = Item | Other\n'
	mut app, dir := navigation_fixture({
		'main.v': source
	})
	defer { os.rmdir_all(dir) or {} }
	uri := path_to_uri(os.join_path(dir, 'main.v'))
	position := navigation_test_position(source, 'Basic', 2, app.position_encoding)
	prepared := app.handle_prepare_type_hierarchy(navigation_test_request(uri, position))
	assert prepared.result is []CallHierarchyItem
	items := prepared.result as []CallHierarchyItem
	assert items.len == 1
	assert items[0].range.end.line == 3
	request := Request{ id: 92, params: json2.encode(TypeHierarchyParams{ item: items[0] }) }
	subtypes := app.handle_type_hierarchy_subtypes(request)
	assert subtypes.result is []CallHierarchyItem
	names := (subtypes.result as []CallHierarchyItem).map(it.name)
	assert names == ['Rich', 'Item']
	item := app.navigation_named_type(uri, source, 'Item') or { panic('missing Item') }
	supers := app.handle_type_hierarchy_supertypes(Request{
		id:     93
		params: json2.encode(TypeHierarchyParams{ item: navigation_item(item, app.position_encoding) })
	})
	supernames := (supers.result as []CallHierarchyItem).map(it.name)
	assert supernames == ['Basic', 'Rich', 'Choice']
	choice := app.navigation_named_type(uri, source, 'Choice') or { panic('missing Choice') }
	choices := app.handle_type_hierarchy_subtypes(Request{
		id:     94
		params: json2.encode(TypeHierarchyParams{ item: navigation_item(choice, app.position_encoding) })
	})
	assert (choices.result as []CallHierarchyItem).map(it.name) == ['Item', 'Other']
}

fn test_implementation_updates_after_unsaved_edits_and_rejects_ambiguous_declarations() {
	source := 'module main\ninterface Writer {\n\twrite() int\n}\nstruct Good {}\nfn (g Good) write() int { return 0 }\n'
	mut app, dir := navigation_fixture({
		'main.v': source
	})
	defer { os.rmdir_all(dir) or {} }
	uri := path_to_uri(os.join_path(dir, 'main.v'))
	position := navigation_test_position(source, 'Writer', 2, app.position_encoding)
	before_edit := app.implementation_locations_at(uri, position)
	assert before_edit.len == 1
	app.open_files[uri] = source.replace('fn (g Good) write() int', 'fn (g Good) write() bool')
	after_edit := app.implementation_locations_at(uri, position)
	assert after_edit.len == 0
	app.open_files[uri] = source + '\nstruct Good {}\n'
	assert app.navigation_named_type(uri, app.open_files[uri], 'Good') == none
}

fn test_type_hierarchy_wire_uses_arrays_and_lsp_ranges_without_v_tags() {
	source := 'module main\nstruct Item {}\n'
	mut app, dir := navigation_fixture({
		'main.v': source
	})
	defer { os.rmdir_all(dir) or {} }
	uri := path_to_uri(os.join_path(dir, 'main.v'))
	position := navigation_test_position(source, 'Item', 1, app.position_encoding)
	response := app.handle_prepare_type_hierarchy(navigation_test_request(uri, position))
	encoded := json_response_result(response.result)
	assert encoded.starts_with('[{')
	assert encoded.contains('"selectionRange"')
	assert !encoded.contains('"_type"')
	assert !encoded.contains('"selection_range"')
}

fn test_implementation_supports_multiline_signatures_and_callback_parameter_names() {
	source := 'module main\ninterface Transformer {\n\tapply(\n\t\tinput string,\n\t\tcallback fn (text string) int\n\t) int\n}\nstruct Good {}\nfn (g Good) apply(\n\tvalue string,\n\tcb fn (value string) int\n) int { return 0 }\nstruct Wrong {}\nfn (w Wrong) apply(value string, cb fn (value int) int) int { return 0 }\n'
	mut app, dir := navigation_fixture({
		'main.v': source
	})
	defer { os.rmdir_all(dir) or {} }
	uri := path_to_uri(os.join_path(dir, 'main.v'))
	position := navigation_test_position(source, 'Transformer', 2, app.position_encoding)
	locations := app.implementation_locations_at(uri, position)
	assert locations.len == 1
	assert locations[0].range.start.line == 7
}

fn navigation_check_callback_type_prefix(prefix string) {
	other_prefix := if prefix == 'chan' { 'thread' } else { 'chan' }
	source := [
		'module main',
		'interface UnnamedCallback {',
		'\tapply(callback fn (${prefix} int) bool) int',
		'}',
		'interface NamedCallback {',
		'\tapply(callback fn (value ${prefix} int) bool) int',
		'}',
		'struct GoodNamed {}',
		'fn (g GoodNamed) apply(cb fn (value ${prefix} int) bool) int { return 0 }',
		'struct GoodUnnamed {}',
		'fn (g GoodUnnamed) apply(cb fn (${prefix} int) bool) int { return 0 }',
		'struct WrongScalar {}',
		'fn (w WrongScalar) apply(cb fn (int) bool) int { return 0 }',
		'struct WrongWrapper {}',
		'fn (w WrongWrapper) apply(cb fn (${other_prefix} int) bool) int { return 0 }',
		'struct WrongElement {}',
		'fn (w WrongElement) apply(cb fn (${prefix} string) bool) int { return 0 }',
	].join('\n') + '\n'
	mut app, dir := navigation_fixture({
		'main.v': source
	})
	defer { os.rmdir_all(dir) or {} }
	uri := path_to_uri(os.join_path(dir, 'main.v'))
	for name in ['UnnamedCallback', 'NamedCallback'] {
		position := navigation_test_position(source, name, 2, app.position_encoding)
		locations := app.implementation_locations_at(uri, position)
		assert locations.map(it.range.start.line) == [7, 9]
		assert locations.all(it.uri == uri)
		iface := app.navigation_named_type(uri, source, name) or { panic('missing interface') }
		response := app.handle_type_hierarchy_subtypes(Request{
			id:     95
			params: json2.encode(TypeHierarchyParams{
				item: navigation_item(iface, app.position_encoding)
			})
		})
		assert response.result is []CallHierarchyItem
		items := response.result as []CallHierarchyItem
		assert items.map(it.name) == ['GoodNamed', 'GoodUnnamed']
	}
}

fn test_implementation_and_hierarchy_preserve_channel_callback_types() {
	navigation_check_callback_type_prefix('chan')
}

fn test_implementation_and_hierarchy_preserve_thread_callback_types() {
	navigation_check_callback_type_prefix('thread')
}

fn test_navigation_keeps_scripts_in_standalone_type_and_method_scopes() {
	script := '#!/usr/bin/env -S v\ninterface Readable {\n\tread() int\n}\nstruct Local {}\nfn (l Local) read() int { return 1 }\nfn inspect(value Local) {\n\tprintln(value)\n}\n'
	other := 'interface Readable {\n\tread() int\n}\nstruct Local {}\nfn (l Local) read() string { return "" }\nstruct Other {}\nfn (o Other) read() int { return 1 }\n'
	module_source := 'module main\ninterface Readable {\n\tread() int\n}\nstruct Regular {}\nfn (r Regular) read() int { return 1 }\n'
	mut app, dir := navigation_fixture({
		'build.vsh': script
		'other.vsh': other
		'main.v':    module_source
	})
	defer { os.rmdir_all(dir) or {} }
	uri := path_to_uri(os.join_path(dir, 'build.vsh'))
	module_uri := path_to_uri(os.join_path(dir, 'main.v'))
	position := navigation_test_position(script, 'println(value)', 10, app.position_encoding)
	typ := app.navigation_type_at(uri, position) or { panic('missing local script type') }
	assert typ.uri == uri
	assert typ.symbol.name == 'Local'
	regular := app.navigation_named_type(uri, script, 'Regular')
	assert regular == none
	interface_position := navigation_test_position(script, 'Readable', 2, app.position_encoding)
	implementations := app.implementation_locations_at(uri, interface_position)
	assert implementations.len == 1
	assert implementations[0].uri == uri
	assert implementations[0].range.start.line == 4
	module_position := navigation_test_position(module_source, 'Readable', 2, app.position_encoding)
	module_implementations := app.implementation_locations_at(module_uri, module_position)
	assert module_implementations.len == 1
	assert module_implementations[0].uri == module_uri
	readable := app.navigation_named_type(uri, script, 'Readable') or { panic('missing interface') }
	response := app.handle_type_hierarchy_subtypes(Request{
		id:     99
		params: json2.encode(TypeHierarchyParams{ item: navigation_item(readable, app.position_encoding) })
	})
	assert response.result is []CallHierarchyItem
	items := response.result as []CallHierarchyItem
	assert items.map(it.name) == ['Local']
	assert items.all(it.uri == uri)
}
