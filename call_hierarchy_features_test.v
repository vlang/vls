module main

import json2
import os

fn test_call_hierarchy_body_bounds_and_call_sites_ignore_declarations_and_text() {
	source := 'module main\nfn target() {}\nfn actual() { target() }\nfn strings() { println("target()") }\n/*\nfn commented() { target() }\n*/\nfn recursive() { recursive() }\n'
	assert find_fn_body_end(source.split_into_lines(), 1) == 1
	mut calls := []CallHierarchyIncomingCall{}
	scan_for_callers('target', 'file:///fixture.v', source, .utf16, mut calls)
	assert calls.len == 1
	assert calls[0].from.name.contains('actual')
	assert calls[0].from_ranges.len == 1
	mut recursion := []CallHierarchyIncomingCall{}
	scan_for_callers('recursive', 'file:///fixture.v', source, .utf16, mut recursion)
	assert recursion.len == 1
	assert recursion[0].from_ranges.len == 1
	assert recursion[0].from_ranges[0].start.char > recursion[0].from.selection_range.end.char
	multiline := ['fn sample(', '\tvalue struct { x int }', ') {', '\tprintln("}")', '}']
	assert find_fn_body_end(multiline, 0) == 4
}

fn test_call_hierarchy_keeps_standalone_scripts_separate_from_module_callers() {
	root := make_unique_temp_path('call_hierarchy_scripts', '/project')
	os.mkdir_all(root) or { panic(err) }
	defer { os.rmdir_all(root) or {} }
	source := 'module main\nfn helper() {}\nfn main() { helper() }\n'
	os.write_file(os.join_path(root, 'v.mod'), "Module { name: 'script_hierarchy' }\n") or { panic(err) }
	for name in ['first.vsh', 'second.vsh', 'main.v'] {
		os.write_file(os.join_path(root, name), source) or { panic(err) }
	}
	first := path_to_uri(os.join_path(root, 'first.vsh'))
	regular := path_to_uri(os.join_path(root, 'main.v'))
	mut app := App{
		workspace_roots: [root]
		open_files:      {
			first: source
		}
	}
	for target in [first, regular] {
		item := find_fn_in_content('helper', source, target, .utf16)
		incoming := app.handle_call_hierarchy_incoming(Request{
			id:     1
			params: json2.encode(CallHierarchyIncomingCallsParams{ item: item })
		})
		calls := incoming.result as []CallHierarchyIncomingCall
		assert calls.len == 1
		assert calls[0].from.uri == target
		assert calls[0].from.name.contains('main')
	}
}

fn test_call_hierarchy_outgoing_prefers_functions_in_current_script() {
	root := make_unique_temp_path('call_hierarchy_local_script', '/project')
	os.mkdir_all(root) or { panic(err) }
	defer { os.rmdir_all(root) or {} }
	source := 'module main\nfn helper() {}\nfn main() { helper() }\n'
	os.write_file(os.join_path(root, 'v.mod'), "Module { name: 'script_hierarchy' }\n") or { panic(err) }
	os.write_file(os.join_path(root, 'main.v'), source) or { panic(err) }
	uri := path_to_uri(os.join_path(root, 'script.vsh'))
	mut app := App{
		workspace_roots: [root]
		open_files:      {
			uri: source
		}
	}
	item := find_fn_in_content('main', source, uri, .utf16)
	response := app.handle_call_hierarchy_outgoing(Request{
		id:     1
		params: json2.encode(CallHierarchyOutgoingCallsParams{ item: item })
	})
	calls := response.result as []CallHierarchyOutgoingCall
	assert calls.len == 1
	assert calls[0].to.uri == uri
	assert calls[0].to.name.contains('helper')
}
