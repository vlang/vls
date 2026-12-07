module main

import json2
import os

fn workspace_folder_index_fixture() string {
	root := make_unique_temp_path('vls_folder_index', '/workspace')
	for name in ['first', 'second'] {
		dir := os.join_path(root, name)
		os.mkdir_all(dir) or { panic(err) }
		os.write_file(os.join_path(dir, 'v.mod'), "Module { name: '${name}' }\n") or { panic(err) }
		os.write_file(os.join_path(dir, 'main.v'), 'module ${name}\npub fn ${name}_root_symbol() {}\n') or { panic(err) }
	}
	return root
}

fn workspace_folder_index_event(added []string, removed []string) Request {
	return Request{
		params: json2.encode(DidChangeWorkspaceFoldersParams{
			event: WorkspaceFoldersChangeEvent{
				added:   added.map(WorkspaceFolder{ uri: path_to_uri(it) })
				removed: removed.map(WorkspaceFolder{ uri: path_to_uri(it) })
			}
		})
	}
}

fn workspace_folder_index_symbols(mut app App, name string) []WorkspaceSymbol {
	response := app.handle_workspace_symbol(Request{
		id:     1
		params: json2.encode(WorkspaceSymbolParams{ query: name })
	})
	return response.result as []WorkspaceSymbol
}

fn workspace_folder_index_delayed_worker(mut app App, mut scheduler IndexRefreshScheduler, release chan bool) {
	_ := <-release or { return }
	run_index_refresh_worker(mut app, mut scheduler)
}

fn test_added_workspace_folder_is_visible_before_busy_background_worker_finishes() {
	root := workspace_folder_index_fixture()
	defer { os.rmdir_all(root) or {} }
	first := os.join_path(root, 'first')
	second := os.join_path(root, 'second')
	mut scheduler := new_index_refresh_scheduler()
	mut app := &App{
		workspace_roots: [first]
		index_refresh:   scheduler
		capture_output:  true
	}
	app.ensure_dirs_indexed([first])
	// Delay the actual worker, so correctness cannot depend on which thread
	// wins the notification/next-request race.
	queued := scheduler.enqueue(app.index_refresh_job(first))
	assert queued
	release := chan bool{cap: 1}
	worker := spawn workspace_folder_index_delayed_worker(mut app, mut scheduler, release)
	app.on_did_change_workspace_folders(workspace_folder_index_event([second], []))
	added := workspace_folder_index_symbols(mut app, 'second_root_symbol')
	app.on_did_change_workspace_folders(workspace_folder_index_event([], [second]))
	removed := workspace_folder_index_symbols(mut app, 'second_root_symbol')
	// Always release and join before assertions that can fail. Production
	// builds must retain the same resource cleanup when assertions are absent.
	release <- true
	worker.wait()
	app.stop_index_refresh()
	app.apply_index_refresh_results()
	late := workspace_folder_index_symbols(mut app, 'second_root_symbol')
	assert added.len == 1
	assert added[0].location.uri == path_to_uri(os.join_path(second, 'main.v'))
	assert removed.len == 0
	assert late.len == 0, 'a late refresh must not resurrect a removed root'
}

fn test_duplicate_workspace_folder_add_keeps_existing_refresh_asynchronous() {
	root := workspace_folder_index_fixture()
	defer { os.rmdir_all(root) or {} }
	first := os.join_path(root, 'first')
	mut scheduler := new_index_refresh_scheduler()
	mut app := &App{
		workspace_roots: [first]
		index_refresh:   scheduler
		capture_output:  true
	}
	app.ensure_dirs_indexed([first])
	os.write_file(os.join_path(first, 'later.v'), 'module first\nfn later_symbol() {}\n') or { panic(err) }
	app.indexed_dir_walk_ms[first] = 0
	queued := scheduler.enqueue(app.index_refresh_job(first))
	assert queued
	release := chan bool{cap: 1}
	worker := spawn workspace_folder_index_delayed_worker(mut app, mut scheduler, release)
	app.on_did_change_workspace_folders(workspace_folder_index_event([first], []))
	before_refresh := workspace_folder_index_symbols(mut app, 'later_symbol')
	release <- true
	worker.wait()
	app.stop_index_refresh()
	app.apply_index_refresh_results()
	after_refresh := workspace_folder_index_symbols(mut app, 'later_symbol')
	assert before_refresh.len == 0, 'duplicate roots must not cause synchronous refreshes'
	assert after_refresh.len == 1
	assert app.workspace_roots == [first]
}
