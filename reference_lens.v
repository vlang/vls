module main

import json2
import net.urllib

fn (mut app App) reference_lens_matches(data PresentationLensData, range LSPRange, uris []string) ?[]Location {
	// The lens already identifies the declaration, including method declarations
	// for which an ordinary definition lookup might have to ask the compiler.
	symbol := app.get_word_at_position(data.uri, data.position.line, data.position.char)
	if symbol == '' || data.position != range.start {
		return none
	}
	anchor := Location{ uri: data.uri, range: range }
	mut snapshots := map[string]SemanticFileSnapshot{}
	mut matches := []Location{}
	mut candidates := 0
	for uri in uris {
		occurrences := app.occurrences_for(uri)[symbol] or { continue }
		for occurrence in occurrences {
			candidate := occurrence.location(uri)
			if candidate == anchor {
				continue
			}
			candidates++
			if candidates > reference_semantic_max_candidates {
				return none
			}
			matched := app.semantic_candidate_fast(symbol, anchor, map[string]int{}, false,
				false, -1, candidate, mut snapshots, false) or {
				app.reference_lens_type_use(symbol, candidate, snapshots) or { return none }
			}
			if matched {
				matches << candidate
			}
		}
	}
	return matches
}

// reference_lens_type_use decides a candidate the fast path leaves to the
// compiler, such as `Game` in `Game.new()` or `SoundKind` in `SoundKind.paddle`.
// V reserves capitalized names for types, so an unqualified capitalized use in
// the lens scope names the declared type; anything else stays undecided.
fn (app &App) reference_lens_type_use(symbol string, candidate Location, snapshots map[string]SemanticFileSnapshot) ?bool {
	if symbol == '' || !symbol[0].is_capital() {
		return none
	}
	snap := snapshots[candidate.uri] or { return none }
	line := candidate.range.start.line
	if line < 0 || line >= snap.lines.len {
		return none
	}
	_, member, _ := member_qualifier_at_cursor(snap.lines[line], candidate.range.start.char,
		app.position_encoding)
	if member {
		return none
	}
	return true
}

fn (app &App) reference_lens_command(data PresentationLensData, locations ?[]Location) Command {
	mut title := 'Find references'
	if matches := locations {
		title = if matches.len == 1 { '1 reference' } else { '${matches.len} references' }
		if app.client_name == 'Sublime Text LSP' {
			// Reuse the LSP encodings of Position and Location for Sublime's picker.
			uri := json2.encode(data.uri)
			position := json2.encode(data.position)
			encoded_matches := json2.encode(matches)
			if arguments := json2.decode[[]json2.Any]('[${uri},${position},${encoded_matches}]') {
				return Command{
					title:     title
					command:   'editor.action.showReferences'
					arguments: arguments
				}
			}
		}
	}
	// VS Code peeks at references inline. Only a known single reference skips
	// the peek and jumps directly; an uncounted lens peeks like a counted one.
	single := if matches := locations { matches.len == 1 } else { false }
	if !single && app.client_name in ['Visual Studio Code', 'Visual Studio Code - Insiders']
		&& app.position_encoding == .utf16 {
		if arguments := vscode_find_references_arguments(data) {
			return Command{
				title:     title
				command:   'editor.action.findReferences'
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
		arguments: [json2.Any(data.uri), json2.Any(data.position.line.str()),
			json2.Any(data.position.char.str())]
	}
}

fn vscode_find_references_arguments(data PresentationLensData) ?[]json2.Any {
	uri := urllib.parse(data.uri) or { return none }
	if uri.scheme == '' || uri.opaque != '' {
		return none
	}
	// VS Code revives URI components tagged with its URI marshalling ID. The
	// editor command takes a one-based position and runs the reference provider.
	return [json2.Any({
		r'$mid':     json2.Any(1)
		'scheme':    json2.Any(uri.scheme)
		'authority': json2.Any(uri.host)
		'path':      json2.Any(uri.path)
		'query':     json2.Any(percent_decode(uri.raw_query))
		'fragment':  json2.Any(uri.fragment)
	}), json2.Any({
		'lineNumber': json2.Any(data.position.line + 1)
		'column':     json2.Any(data.position.char + 1)
	})]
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

// reference_lens_range anchors a reference lens on the name its usages share.
// A static method's selection spans `Game.new`, but its calls name `new`.
fn reference_lens_range(symbol DocumentSymbol) LSPRange {
	range := symbol.selection_range
	dot := symbol.name.last_index('.') or { return range }
	if range.start.line != range.end.line
		|| range.end.char - range.start.char != symbol.name.len {
		return range
	}
	return LSPRange{
		start: Position{
			line: range.start.line
			char: range.start.char + dot + 1
		}
		end:   range.end
	}
}
