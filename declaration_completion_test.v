module main

import json2
import os

// Drive successive requests against the same unsaved buffer. The cursor
// marker can be in the middle of a line, as with auto-paired brackets.
fn declaration_edit(mut app App, uri string, text string) Request {
	offset := text.index('<caret>') or { panic('missing cursor') }
	content := text.replace('<caret>', '')
	app.open_files[uri] = content
	app.bump_generation(uri)
	app.invalidate_index_uri(uri)
	return Request{
		id:     42
		params: json2.encode(TextDocumentPositionParams{
			text_document: TextDocumentIdentifier{ uri: uri }
			position:      byte_offset_to_position(content, offset, app.position_encoding)
		})
	}
}

fn declaration_items(mut app App, uri string, text string) []Detail {
	request := declaration_edit(mut app, uri, text)
	phase := app.operation_at_pos_indexed(.completion, request)
	assert phase.done, text
	result := phase.resp.result
	assert result is CompletionList, text
	return (result as CompletionList).items
}

fn test_edit_struct_then_use_its_fields() {
	root := make_unique_temp_path('vls_declaration_flow', '')
	os.mkdir_all(root) or { panic(err) }
	defer { os.rmdir_all(root) or {} }
	sibling := os.join_path(root, 'address.v')
	os.write_file(sibling, 'module main\nstruct Address {}\nfn address_book() {}\n') or { panic(err) }
	uri := path_to_uri(os.join_path(root, 'main.v'))
	mut app := &App{ received_initialize: true, workspace_roots: [root] }
	defer { app.stop_index_refresh() }
	plain := declaration_items(mut app, uri, 'module main\npub stru<caret>')
	assert plain.len == 1 && plain[0].label == 'struct'
	assert plain[0].insert_text_format == none
	app.supports_completion_snippets = true
	snippets := declaration_items(mut app, uri, 'module main\npub stru<caret>')
	assert (snippets[0].insert_text_format or { 0 }) == 2
	assert (snippets[0].insert_text or { '' }) == 'struct \${1:Name} {\n\t\$0\n}'
	assert declaration_items(mut app, uri, 'module main\npub struct Cust<caret>').len == 0
	head := 'module main\npub struct Customer[T] {\n'
	assert declaration_items(mut app, uri, head + 'pu<caret>\n}').map(it.label) == [
		'pub:',
		'pub mut:',
	]
	assert declaration_items(mut app, uri, head + 'pub m<caret>\n}').map(it.label) == ['mut:']
	assert declaration_items(mut app, uri, head + 'pub<caret>:\n}').len == 0
	assert declaration_items(mut app, uri, head + '\tnam<caret>\n}').len == 0
	assert declaration_items(mut app, uri, head + '\tname str<caret>\n}').map(it.label) == ['string']
	assert path_to_uri(sibling) !in app.symbol_index
	assert app.completion_imports_scan == none
	assert declaration_items(mut app, uri, head + '\tvalue <caret>\n}').any(it.label == 'Address')
	for prefix in ['address ', 'addresses []', 'lookup map[string]', 'fallback ?&', ''] {
		items := declaration_items(mut app, uri, head + '\t' + prefix + 'Add<caret>\n}')
		assert items.map(it.label) == ['Address'], prefix
	}
	generic := declaration_items(mut app, uri, head + '\tvalue T<caret>\n}')
	assert generic.any(it.label == 'T' && it.kind == 25)
	app.open_files[path_to_uri(sibling)] = 'module main\nstruct Additional {}\n'
	app.invalidate_index_uri(path_to_uri(sibling))
	assert declaration_items(mut app, uri, head + '\taddress Add<caret>\n}').map(it.label) == ['Additional']
	body := 'module main\nstruct Customer {\n\tname string\n}\nfn main() {\n'
	fields := declaration_items(mut app, uri, body + '\tuser := Customer{na<caret>}\n}')
	assert fields.any(it.label == 'name')
	used := body + '\tuser := Customer{}\n\tprintln(user.na<caret>)\n}'
	assert declaration_items(mut app, uri, used).any(it.label == 'name')
	assert !declaration_items(mut app, uri, used.replace('name string', 'size int')).any(it.label == 'name')
}

fn test_edit_parameters_return_type_and_qualified_types() {
	root := make_unique_temp_path('vls_signature_flow', '')
	model := os.join_path(root, 'model')
	os.mkdir_all(model) or { panic(err) }
	defer { os.rmdir_all(root) or {} }
	os.write_file(os.join_path(root, 'v.mod'), "Module { name: 'testing' }\n") or { panic(err) }
	os.write_file(os.join_path(model, 'types.v'), 'module model\npub struct Target {}\nstruct Temporary {}\npub fn transfer() {}\npub enum Tier { basic }\n') or { panic(err) }
	uri := path_to_uri(os.join_path(root, 'main.v'))
	mut app := &App{ received_initialize: true, workspace_roots: [root] }
	defer { app.stop_index_refresh() }
	head := 'module main\nimport model as m\n'
	for intro in ['fn main() {\n\tmut cust<caret>', 'fn main() {\n\tcust<caret> := Customer{}'] {
		assert declaration_items(mut app, uri, head + intro).len == 0
		assert app.completion_imports_scan == none
	}
	multiline := head + 'pub fn load(\n\tkey string,\n\tvalue m.Tar<caret>\n)'
	assert declaration_items(mut app, uri, multiline).map(it.label) == ['Target']
	for fragment in ['struct Child {\n\tkey m.T', 'fn load(key m.T', 'fn load() ![]m.T',
		'type Alias = m.T'] {
		items := declaration_items(mut app, uri, head + fragment + '<caret>')
		assert items.len == 2 && items.any(it.label == 'Target') && items.any(it.label == 'Tier'), fragment
	}
	for fragment in ['fn (mut c Cust', 'fn load(key int, user ?Cust', 'fn load() []Cust'] {
		items := declaration_items(mut app, uri, head + 'struct Customer {}\n' + fragment + '<caret>')
		assert items.map(it.label) == ['Customer'], fragment
	}
	for fragment in ['fn load(', 'pub fn load(user string) {', 'pub struct Customer {', 'enum Color {',
		'interface Reader {'] {
		request := declaration_edit(mut app, uri, head + fragment + '<caret>')
		phase := app.operation_at_pos_indexed(.signature_help, request)
		assert phase.done && phase.resp.result == ResponseResult('null'), fragment
	}
	for fragment in ['fn main() { load(', 'fn main() { _ := Customer{', 'fn main() {\n\tload('] {
		request := declaration_edit(mut app, uri, head + fragment + '<caret>')
		params := json2.decode[TextDocumentPositionParams](request.params) or { panic(err) }
		assert !app.signature_on_declaration(uri, params.position), fragment
	}
}

fn test_field_defaults_comments_and_calls_stay_out_of_type_completion() {
	for text in ['struct Example {\n\tname string = value.', 'struct Example {\n\t// name str',
		'struct Example {\n\tchild Child = Child{\n\t\tname: x', 'fn main() {\n\tuser.',
		'/*\nstruct Example {\n\tfield T', 'fn main() {\n\tprintln('] {
		assert declaration_site(text.split_into_lines(), byte_offset_to_position(text, text.len, .utf16), .utf16) == none, text
	}
}

fn test_jump_to_local_after_an_edit_does_not_change_rename_identity() {
	uri := 'file:///local_jump.v'
	mut app := &App{ received_initialize: true }
	head := 'module main\nfn main() {\n\tmut user := 10\n'
	for method in [Method.definition, .declaration] {
		request := declaration_edit(mut app, uri, head + "\tprintln('🌱', us<caret>er)\n}")
		phase := app.operation_at_pos_indexed(method, request)
		assert phase.done
		location := phase.resp.result as Location
		assert location.uri == uri
		assert location.range.start == Position{2, 5}
		assert location.range.end == Position{2, 9}
		params := json2.decode[TextDocumentPositionParams](request.params) or { panic(err) }
		assert app.resolve_indexed_definition(uri, params.position) == none
	}
	for tail in ['\t// us<caret>er', '\tfor user in [1] {\n\t\tprintln(us<caret>er)',
		'\tprintln("us<caret>er")'] {
		request := declaration_edit(mut app, uri, head + tail + '\n}')
		assert !app.operation_at_pos_indexed(.definition, request).done, tail
	}
}

fn test_cold_compiler_fallback_keeps_the_request_revision() {
	uri := 'file:///pending_completion.v'
	mut app := &App{ received_initialize: true }
	assert app.should_dispatch_async_line_info()
	request := declaration_edit(mut app, uri, 'module main\nfn main() {\n\tunknown.no<caret>\n}')
	phase := app.operation_at_pos_indexed(.completion, request)
	assert !phase.done && app.line_info_mode == .unknown
	plan := phase.completion or { panic('missing completion plan') }
	assert plan.query == 'no'
	reply := plan.response(42, [Detail{ label: 'notified' }, Detail{ label: 'other' }])
	assert (reply.result as CompletionList).items.map(it.label) == ['notified']
	mut flag := &CancelFlag{}
	snapshot := app.line_info_snapshot(flag)
	app.line_info_cancels['42'] = flag
	flag.completion = CompilerCompletion{
		uri:              uri
		files_generation: snapshot.open_files_generation
		index_generation: snapshot.index_generation
	}
	app.open_files_generation++
	flag.finish()
	app.purge_finished_line_info()
	assert app.last_compiler_completion == none
}

fn test_completion_prefix_survives_a_full_menu_of_fuzzy_matches() {
	mut items := []Detail{}
	for i in 0 .. completion_item_budget + 5 {
		items << Detail{ label: 'check_hash_array_${i}' }
	}
	items << Detail{ label: 'charge' }
	plan := PendingCompletion{ query: 'cha', items: items }
	response := plan.response(5, [])
	list := response.result as CompletionList
	assert list.is_incomplete
	assert list.items.len == completion_item_budget
	assert list.items[0].label == 'charge'
	assert (list.items[1].sort_text or { '' }) > 'charge'
}

fn test_importing_from_a_submodule_checks_indirect_cycles() {
	root := make_unique_temp_path('vls_import_edit', '')
	os.mkdir_all(root) or { panic(err) }
	defer { os.rmdir_all(root) or {} }
	os.write_file(os.join_path(root, 'v.mod'), "Module { name: 'editing' }\n") or { panic(err) }
	for name, imports in {
		'current': ''
		'bridge':  'import current'
		'blocked': 'import bridge'
		'basic':   ''
	} {
		os.mkdir_all(os.join_path(root, name)) or { panic(err) }
		os.write_file(os.join_path(root, name, 'mod.v'), 'module ${name}\n${imports}\n') or { panic(err) }
	}
	path := os.join_path(root, 'current', 'mod.v')
	mut app := &App{ workspace_roots: [root] }
	items := app.import_line_module_completions(path, 'import b')
	assert items.any(it.label == 'basic')
	assert !items.any(it.label in ['blocked', 'bridge'])
	assert os.real_path(os.dir(path)) !in app.module_imports_cache
}
