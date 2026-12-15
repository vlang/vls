module main

import os
import json2

fn test_parity_hierarchy_lenses_distinguish_subinterfaces_from_implementations() {
	dir := make_unique_temp_path('vls_hierarchy_lenses', '')
	os.mkdir_all(dir) or { panic(err) }
	defer { os.rmdir_all(dir) or {} }
	os.write_file(os.join_path(dir, 'v.mod'), "Module { name: 'lens_fixture' }") or { panic(err) }
	uri := path_to_uri(os.join_path(dir, 'main.v'))
	content := 'module main\ninterface Base {\n\tfoo()\n}\ninterface Child {\n\tfoo()\n\tbar()\n}\nstruct Worker {}\nfn (w Worker) foo() {}\nfn (w Worker) bar() {}\n'
	os.write_file(uri_to_path(uri), content) or { panic(err) }
	mut app := App{
		workspace_roots: [dir]
		open_files:      {
			uri: content
		}
		capture_output:  true
	}
	app.reindex_uri(uri)
	inheritors := app.interface_hierarchy_locations(uri, Position{ line: 1, char: 10 }, false)
	assert inheritors.len == 1
	assert inheritors[0].range.start.line == 4
	supers := app.interface_hierarchy_locations(uri, Position{ line: 8, char: 7 }, true)
	assert supers.len == 2
	lens := app.resolve_presentation_code_lens(CodeLens{
		data: json2.encode(PresentationLensData{
			uri:      uri
			position: Position{ line: 1, char: 10 }
			kind:     'inheritors'
		})
	})
	command := lens.command or { panic('missing resolved command') }
	assert command.command == 'vls.showInheritors'
	assert command.title == '1 inheritors'
	args := command.arguments or { [] }
	assert app.presentation_lens_locations(command.command, args.map(it as string)) == inheritors
}
