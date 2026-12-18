// Copyright (c) 2026 Alexander Medvednikov. All rights reserved.
// Use of this source code is governed by a GPL license that can be found in the LICENSE file.
module main

import json2
import os

fn test_highlight_and_jump_use_the_same_imported_member_identity() {
	root := make_unique_temp_path('vls_navigation', '')
	os.mkdir_all(root) or { panic(err) }
	defer { os.rmdir_all(root) or {} }
	for name in ['first', 'second'] {
		dir := os.join_path(root, name)
		os.mkdir_all(dir) or { panic(err) }
		source := 'module ' + name + '\npub struct Item {\npub:\n\tvalue int\n}\npub fn make_item() Item { return Item{} }\n'
		os.write_file(os.join_path(dir, 'item.v'), source) or { panic(err) }
	}
	uri := path_to_uri(os.join_path(root, 'main.v'))
	content := 'module main
import first
import second
fn main() {
	a := first.make_item()
	b := second.make_item()
	c := first.make_item()
	println(a.value)
	println(b.value)
	println(c.value)
}'
	mut app := &App{ workspace_roots: [root] }
	app.open_files[uri] = content
	for pos in [Position{4, 13}, Position{7, 12}] {
		request := Request{
			id:     42
			params: json2.encode(TextDocumentPositionParams{
				text_document: TextDocumentIdentifier{ uri: uri }
				position:      pos
			})
		}
		target := app.operation_at_pos_indexed(.definition, request)
		assert target.done
		assert (target.resp.result as Location).uri == path_to_uri(os.join_path(root, 'first', 'item.v'))
		response := app.finish_line_info_request(.document_highlight, request, none)
		highlights := response.result as []DocumentHighlight
		assert highlights.map(it.range.start.line) == [pos.line, pos.line + 2]
		assert !app.line_info_probe_done
	}
}

fn test_hint_worker_cache_respects_edits_and_client_settings() {
	uri := 'file:///vls_navigation_test/main.v'
	source := 'module main\nfn main() {\n\tx := 1\n\tprintln(x)\n}'
	mut app := &App{ watched_files_active: true }
	app.open_files[uri] = source
	app.open_files_versions[uri] = 8
	app.bump_generation(uri)
	app.set_inlay_hint_toggles(InlayHintToggles{ parameter_names: false })
	request := Request{
		id:     7
		params: json2.encode(InlayHintParams{
			text_document: TextDocumentIdentifier{ uri: uri }
			range:         LSPRange{Position{0, 0}, Position{4, 0}}
		})
	}
	mut flag := &CancelFlag{}
	app.current_request_raw_id = '"scroll"'
	app.line_info_cancels[app.current_request_raw_id] = flag
	mut worker := app.inlay_hint_snapshot(flag)
	worker.capture_output = true
	stamp := app.inlay_hint_stamp(uri, source)
	assert worker.inlay_hint_stamp(uri, source) == stamp
	assert !worker.inlay_hint_toggles().parameter_names
	worker.inlay_hint_cache[uri] = CachedInlayHints{
		stamp: stamp
		hints: [InlayHint{ position: Position{2, 2}, label: 'int', kind: inlay_hint_kind_type }]
	}
	assert uri !in app.inlay_hint_cache
	app.set_inlay_hint_toggles(InlayHintToggles{})
	worker.line_info_workers.add(1)
	run_async_line_info_job(LineInfoJob{
		snapshot: worker
		method:   .inlay_hint
		request:  request
		cancel:   flag
	})
	assert worker.captured_output[0].contains('"id":"scroll"')
	assert !worker.line_info_probe_done
	app.purge_finished_line_info()
	assert app.inlay_hint_toggles().parameter_names
	assert app.inlay_hint_cache[uri].stamp == stamp
	mut next := app.inlay_hint_snapshot(&CancelFlag{})
	result := next.finish_line_info_request(.inlay_hint, request, none)
	assert (result.result as []InlayHint).any(it.label == 'int')
	assert !next.line_info_probe_done

	mut stale := &CancelFlag{}
	app.line_info_cancels['8'] = stale
	stale.inlay_update = next.inlay_hint_update(request)
	app.bump_generation(uri)
	app.inlay_hint_cache.delete(uri)
	stale.finish()
	app.purge_finished_line_info()
	assert uri !in app.inlay_hint_cache
}

fn test_cancelled_highlight_worker_replies_once_with_the_original_id() {
	uri := 'file:///vls_navigation_test/main.v'
	mut app := &App{ capture_output: true, current_request_raw_id: '"cursor"' }
	app.open_files[uri] = 'module main\nfn main() { println(42) }'
	mut flag := &CancelFlag{}
	worker := app.line_info_snapshot(flag)
	flag.cancel()
	worker.line_info_workers.add(1)
	run_async_line_info_job(LineInfoJob{
		snapshot: worker
		method:   .document_highlight
		request:  Request{
			params: json2.encode(TextDocumentPositionParams{
				text_document: TextDocumentIdentifier{ uri: uri }
				position:      Position{1, 13}
			})
		}
		cancel:   flag
	})
	assert flag.is_finished()
	assert worker.captured_output.len == 1
	assert worker.captured_output[0].contains('"id":"cursor"')
	assert worker.captured_output[0].contains('-32800')
}
