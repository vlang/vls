module main

import json2

fn (app &App) reference_lens_command(data PresentationLensData, args []string, locations []Location) Command {
	title := if locations.len == 1 { '1 reference' } else { '${locations.len} references' }
	if app.client_name == 'Sublime Text LSP' {
		// Reuse the LSP encodings of Position and Location for Sublime's picker.
		uri := json2.encode(data.uri)
		position := json2.encode(data.position)
		matches := json2.encode(locations)
		if arguments := json2.decode[[]json2.Any]('[${uri},${position},${matches}]') {
			return Command{
				title:     title
				command:   'editor.action.showReferences'
				arguments: arguments
			}
		}
	}
	return Command{
		title:     title
		command:   if app.supports_show_document {
			'vls.pickReferences'
		} else {
			'vls.showReferences'
		}
		arguments: args.map(json2.Any(it))
	}
}

fn (mut app App) pick_reference_location(locations []Location) {
	if locations.len == 0 {
		app.send_show_message('No references found.', 3)
		return
	}
	if locations.len == 1 {
		app.show_reference_location(locations[0])
		return
	}
	mut actions := []MessageActionItem{cap: locations.len}
	mut choices := map[string]Location{}
	for location in locations {
		path := uri_to_path(location.uri)
		label := if app.workspace_roots.len == 1 {
			path_relative_to(path, app.workspace_roots[0]) or { path }
		} else {
			path
		}
		start := location.range.start
		title := '${label}:${start.line + 1}:${start.char + 1}'
		actions << MessageActionItem{ title: title }
		choices[title] = location
	}
	id := app.next_request_id
	app.next_request_id++
	app.reference_picker_choices[id.str()] = choices
	app.write_raw_request(id, 'window/showMessageRequest', json2.encode(ShowMessageRequestParams{
		type_:   3
		message: 'Go to reference'
		actions: actions
	}, escape_unicode: true))
}

struct ReferencePickerResponse {
	result ?MessageActionItem
}

fn (mut app App) note_reference_picker_response(content string) bool {
	if app.reference_picker_choices.len == 0 {
		return false
	}
	id := extract_raw_id(content) or { return false }
	if id !in app.reference_picker_choices {
		return false
	}
	defer { app.reference_picker_choices.delete(id) }
	if app.is_shutdown {
		return true
	}
	response := json2.decode[ReferencePickerResponse](content) or { return true }
	selected := response.result or { return true }
	location := app.reference_picker_choices[id][selected.title] or { return true }
	app.show_reference_location(location)
	return true
}

fn (mut app App) show_reference_location(location Location) {
	id := app.next_request_id
	app.next_request_id++
	app.write_raw_request(id, 'window/showDocument', json2.encode(ShowDocumentParams{
		uri:        location.uri
		take_focus: true
		selection:  location.range
	}, escape_unicode: true))
}
