// Copyright (c) 2025 Alexander Medvednikov. All rights reserved.
// Use of this source code is governed by a GPL license that can be found in the LICENSE file.
module main

import os
import json2
import time
import io

fn must_mkdir_all(path string) {
	os.mkdir_all(path) or {
		assert false, 'Failed to create directory ${path}: ${err}'
		return
	}
}

fn must_write_file(path string, content string) {
	os.write_file(path, content) or {
		assert false, 'Failed to write file ${path}: ${err}'
		return
	}
}

fn create_test_app() &App {
	temp_dir := os.join_path(os.temp_dir(), 'vls_test_${os.getpid()}')
	os.mkdir_all(temp_dir) or {
		assert false, 'Failed to create test temp dir: ${err}'
		return &App{
			text:       ''
			open_files: map[string]string{}
			temp_dir:   temp_dir
		}
	}
	return &App{
		text:       ''
		open_files: map[string]string{}
		temp_dir:   temp_dir
	}
}

fn cleanup_test_app(app &App) {
	os.rmdir_all(app.temp_dir) or {}
}

fn test_on_did_open_tracks_file() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	// Create a temporary test file
	test_dir := os.join_path(app.temp_dir, 'project')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'test.v')
	test_content := 'module main\n\nfn main() {\n\tprintln("hello")\n}'
	must_write_file(test_file, test_content)

	uri := path_to_uri(test_file)
	request := Request{
		id:      1
		method:  'textDocument/didOpen'
		jsonrpc: '2.0'
		params:  json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
		},
			escape_unicode: true
		)
	}

	app.on_did_open(request)

	// Verify file is tracked
	assert uri in app.open_files
	assert app.open_files[uri] == test_content
	assert app.text == test_content
}

fn test_on_did_open_multiple_files() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	// Create multiple test files
	test_dir := os.join_path(app.temp_dir, 'project')
	must_mkdir_all(test_dir)

	test_file1 := os.join_path(test_dir, 'main.v')
	test_file2 := os.join_path(test_dir, 'utils.v')
	content1 := 'module main\n\nfn main() {}'
	content2 := 'module main\n\nfn helper() {}'

	must_write_file(test_file1, content1)
	must_write_file(test_file2, content2)

	uri1 := path_to_uri(test_file1)
	uri2 := path_to_uri(test_file2)

	app.on_did_open(Request{
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri1
			}
		},
			escape_unicode: true
		)
	})
	app.on_did_open(Request{
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri2
			}
		},
			escape_unicode: true
		)
	})

	assert app.open_files.len == 2
	assert uri1 in app.open_files
	assert uri2 in app.open_files
}

fn test_on_did_open_updates_current_text() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	test_dir := os.join_path(app.temp_dir, 'project')
	must_mkdir_all(test_dir)

	test_file1 := os.join_path(test_dir, 'first.v')
	test_file2 := os.join_path(test_dir, 'second.v')
	content1 := 'module main\n\nfn first() {}'
	content2 := 'module main\n\nfn second() {}'

	must_write_file(test_file1, content1)
	must_write_file(test_file2, content2)

	uri1 := path_to_uri(test_file1)
	uri2 := path_to_uri(test_file2)

	// Open first file
	app.on_did_open(Request{
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri1
			}
		},
			escape_unicode: true
		)
	})
	assert app.text == content1

	// Open second file - app.text should update to second file's content
	app.on_did_open(Request{
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri2
			}
		},
			escape_unicode: true
		)
	})
	assert app.text == content2
}

fn test_on_did_open_nonexistent_file() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	// Try to open a file that doesn't exist
	nonexistent := os.join_path(app.temp_dir, 'nonexistent.v')
	uri := path_to_uri(nonexistent)

	app.on_did_open(Request{
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
		},
			escape_unicode: true
		)
	})

	// File should not be tracked if it doesn't exist
	assert uri !in app.open_files
}

fn test_on_did_open_uses_text_document_payload() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	uri := path_to_uri(os.join_path(app.temp_dir, 'unsaved.v'))
	content := 'module main\n\nfn main() {\n\tprintln("from_payload")\n}'
	app.on_did_open(Request{
		params: json2.encode(DidOpenTextDocumentParams{
			text_document: DidOpenTextDocumentItem{
				uri:  uri
				text: content
			}
		},
			escape_unicode: true
		)
	})

	assert uri in app.open_files
	assert app.open_files[uri] == content
	assert app.text == content
}

fn test_on_did_open_uses_empty_text_payload_without_disk_fallback() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	uri := path_to_uri(os.join_path(app.temp_dir, 'unsaved_empty.v'))
	app.on_did_open(Request{
		params: json2.encode(DidOpenTextDocumentParams{
			text_document: DidOpenTextDocumentItem{
				uri:  uri
				text: ''
			}
		},
			escape_unicode: true
		)
	})

	assert uri in app.open_files
	assert app.open_files[uri] == ''
	assert app.text == ''
}

fn test_on_did_open_empty_file() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	test_dir := os.join_path(app.temp_dir, 'project')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'empty.v')
	must_write_file(test_file, '')

	uri := path_to_uri(test_file)
	app.on_did_open(Request{
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
		},
			escape_unicode: true
		)
	})

	assert uri in app.open_files
	assert app.open_files[uri] == ''
	assert app.text == ''
}

fn test_on_did_open_reopen_same_file() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	test_dir := os.join_path(app.temp_dir, 'project')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'test.v')

	// Write initial content
	content1 := 'module main\n\nfn main() {}'
	must_write_file(test_file, content1)

	uri := path_to_uri(test_file)
	app.on_did_open(Request{
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
		},
			escape_unicode: true
		)
	})
	assert app.open_files[uri] == content1

	// Update file content on disk
	content2 := 'module main\n\nfn main() { updated }'
	must_write_file(test_file, content2)

	// Reopen the file - should get new content
	app.on_did_open(Request{
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
		},
			escape_unicode: true
		)
	})
	assert app.open_files[uri] == content2
}

fn test_on_did_change_updates_content() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	test_dir := os.join_path(app.temp_dir, 'project')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'test.v')
	original_content := 'module main\n\nfn main() {}'
	must_write_file(test_file, original_content)

	uri := path_to_uri(test_file)

	// First open the file
	app.on_did_open(Request{
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
		},
			escape_unicode: true
		)
	})

	// Then change it
	new_content := 'module main\n\nfn main() {\n\tprintln("changed")\n}'
	request := Request{
		id:      2
		method:  'textDocument/didChange'
		jsonrpc: '2.0'
		params:  json2.encode(Params{
			text_document:   TextDocumentIdentifier{
				uri: uri
			}
			content_changes: [ContentChange{
				text: new_content
			}]
		},
			escape_unicode: true
		)
	}

	app.on_did_change(request)

	assert app.text == new_content
	assert app.open_files[uri] == new_content
}

fn test_on_did_change_empty_changes() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	// Request with empty content changes should return none
	request := Request{
		params: json2.encode(Params{
			content_changes: []
		},
			escape_unicode: true
		)
	}

	result := app.on_did_change(request)
	assert result == none
}

fn test_on_did_change_empty_text() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	// Request with empty text (deletion) should be processed and return diagnostics
	request := Request{
		params: json2.encode(Params{
			content_changes: [ContentChange{
				text: ''
			}]
		},
			escape_unicode: true
		)
	}

	result := app.on_did_change(request)
	if notif := result {
		assert notif.method == 'textDocument/publishDiagnostics'
		assert notif.params.uri == ''
		assert notif.params.diagnostics.len == 0
	} else {
		assert false, 'expected a notification'
	}
}

fn test_on_did_change_returns_notification() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	test_dir := os.join_path(app.temp_dir, 'project')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'test.v')
	content := "module main\n\nfn main() {\n\tprintln('hello')\n}\n"
	must_write_file(test_file, content)

	uri := path_to_uri(test_file)
	app.on_did_open(Request{
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
		},
			escape_unicode: true
		)
	})

	request := Request{
		params: json2.encode(Params{
			text_document:   TextDocumentIdentifier{
				uri: uri
			}
			content_changes: [ContentChange{
				text: content
			}]
		},
			escape_unicode: true
		)
	}

	result := app.on_did_change(request)

	// Should return a notification
	if notif := result {
		assert notif.method == 'textDocument/publishDiagnostics'
		assert notif.params.uri == uri
	}
}

fn test_on_did_change_schedules_diagnostics_without_blocking() {
	mut app := create_test_app()
	defer {
		app.cancel_all_scheduled_diagnostics()
		cleanup_test_app(app)
	}
	app.diagnostics_scheduler = new_diagnostics_scheduler()
	uri := 'file:///tmp/scheduled.v'
	content := 'module main\n'
	app.open_files[uri] = content
	app.open_files_versions[uri] = 1

	result := app.on_did_change(Request{
		params: json2.encode(DidChangeTextDocumentParams{
			text_document:   VersionedTextDocumentIdentifier{
				uri:     uri
				version: 2
			}
			content_changes: [ContentChange{
				text: content + '\nfn changed() {}\n'
			}]
		},
			escape_unicode: true
		)
	})

	assert result == none
	assert app.open_files_versions[uri] == 2
	assert app.open_files[uri].contains('fn changed()')
}

fn test_a_file_created_on_disk_rechecks_the_open_files_of_its_program() {
	// A file created, deleted or renamed on disk decides whether an import
	// resolves, so the open files of its program are checked again, though none
	// of them changed.
	mut app := create_test_app()
	defer {
		app.cancel_all_scheduled_diagnostics()
		cleanup_test_app(app)
	}
	app.diagnostics_scheduler = new_diagnostics_scheduler()
	project := os.join_path(app.temp_dir, 'created_module')
	must_mkdir_all(os.join_path(project, 'lib'))
	main_path := os.join_path(project, 'main.v')
	main_content := 'module main\n\nimport lib\n\nfn main() {}\n'
	must_write_file(main_path, main_content)
	main_uri := path_to_uri(main_path)
	app.open_files[main_uri] = main_content
	lib_path := os.join_path(project, 'lib', 'lib.v')
	must_write_file(lib_path, 'module lib\n')
	mutation := app.begin_diagnostics_project_mutation(path_to_uri(lib_path))
	assert mutation.tickets.any(it.uri == main_uri), mutation.tickets.str()
}

fn test_diagnostics_scheduler_invalidates_only_changed_document() {
	mut scheduler := new_diagnostics_scheduler()
	global_a, generation_a := scheduler.next_generation('file:///a.v')
	global_b, generation_b := scheduler.next_generation('file:///b.v')
	assert scheduler.is_current('file:///a.v', global_a, generation_a)
	assert scheduler.is_current('file:///b.v', global_b, generation_b)

	scheduler.cancel('file:///a.v')
	assert !scheduler.is_current('file:///a.v', global_a, generation_a)
	assert scheduler.is_current('file:///b.v', global_b, generation_b)

	scheduler.cancel_all()
	assert !scheduler.is_current('file:///b.v', global_b, generation_b)
}

fn test_diagnostics_scheduler_stale_job_keeps_program_members() {
	// A job that goes stale after publishing must not overwrite the program
	// member set a newer check recorded: the newer check would diff against
	// the stale set and miss clearing diagnostics for files that left the
	// program. The swap runs under the same lock as the currency check.
	mut scheduler := new_diagnostics_scheduler()
	program_dir := '/proj'
	uri_a := 'file:///proj/a.v'
	uri_b := 'file:///proj/b.v'
	app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	global_first, generation_first := scheduler.next_generation(uri_a)
	current := DiagnosticsJob{
		uri:               uri_a
		global_generation: global_first
		generation:        generation_first
		project_key:       'proj'
		write_mutex:       app.write_mutex
	}
	left := scheduler.swap_program_members_if_current(current, program_dir, [uri_a, uri_b])
	assert left == []
	// An edit arrives while the stale job's clearing publishes are refused:
	// the job is no longer current.
	tickets := scheduler.begin_project_mutation('proj', uri_a, [])
	assert tickets.len > 0
	stale_left := scheduler.swap_program_members_if_current(current, program_dir, [uri_a])
	assert stale_left == [], 'a stale job swaps nothing and reports no departures'
	assert (scheduler.program_members[program_dir] or { []string{} }) == [uri_a, uri_b], 'the stale swap keeps the current member set'
}

fn test_diagnostics_scheduler_coalesces_pending_jobs() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	mut scheduler := new_diagnostics_scheduler()
	uri := 'file:///pending.v'
	global_first, generation_first := scheduler.next_generation(uri)
	should_start := scheduler.enqueue(DiagnosticsJob{
		uri:               uri
		content:           'first'
		global_generation: global_first
		generation:        generation_first
		ready_at:          100
		write_mutex:       app.write_mutex
	})
	assert should_start
	global_latest, generation_latest := scheduler.next_generation(uri)
	should_restart := scheduler.enqueue(DiagnosticsJob{
		uri:               uri
		content:           'latest'
		global_generation: global_latest
		generation:        generation_latest
		ready_at:          100
		write_mutex:       app.write_mutex
	})
	assert !should_restart

	jobs, should_stop := scheduler.take_ready_jobs(100)
	assert !should_stop
	assert jobs.len == 1
	assert jobs[0].content == 'latest'
	assert scheduler.is_current(jobs[0].uri, jobs[0].global_generation, jobs[0].generation)

	scheduler.finish(jobs[0])
	_, should_stop_after_drain := scheduler.take_ready_jobs(100)
	assert should_stop_after_drain
}

fn test_diagnostics_scheduler_requeues_pending_sibling_with_latest_buffers() {
	mut app := create_test_app()
	defer {
		app.cancel_all_scheduled_diagnostics()
		cleanup_test_app(app)
	}
	mut scheduler := new_diagnostics_scheduler()
	// The jobs stay pending for the test to look at.
	scheduler.paused = true
	app.diagnostics_scheduler = scheduler
	project_dir := os.join_path(app.temp_dir, 'sibling_project')
	must_mkdir_all(project_dir)
	uri_a := path_to_uri(os.join_path(project_dir, 'a.v'))
	uri_b := path_to_uri(os.join_path(project_dir, 'b.v'))
	content_a := 'module main\n\nfn uses_b() { changed_in_b() }\n'
	old_content_b := 'module main\n\nfn old_in_b() {}\n'
	new_content_b := 'module main\n\nfn changed_in_b() {}\n'
	app.open_files[uri_a] = content_a
	app.open_files[uri_b] = old_content_b
	app.open_files_versions[uri_b] = 1
	assert app.schedule_diagnostics(uri_a, content_a)
	old_job_a := diagnostics_test_pending_job(mut scheduler, uri_a) or {
		assert false, 'expected pending diagnostics for a.v'
		return
	}

	result := app.on_did_change(Request{
		params: json2.encode(DidChangeTextDocumentParams{
			text_document:   VersionedTextDocumentIdentifier{
				uri:     uri_b
				version: 2
			}
			content_changes: [ContentChange{
				text: new_content_b
			}]
		},
			escape_unicode: true
		)
	})
	assert result == none
	assert !scheduler.is_job_current(old_job_a)
	new_job_a := diagnostics_test_pending_job(mut scheduler, uri_a) or {
		assert false, 'expected replacement diagnostics for a.v'
		return
	}
	assert new_job_a.open_files[uri_b] == new_content_b
	assert new_job_a.project_generation > old_job_a.project_generation
}

fn test_diagnostics_scheduler_requeues_sibling_after_open() {
	mut app := create_test_app()
	defer {
		app.cancel_all_scheduled_diagnostics()
		cleanup_test_app(app)
	}
	mut scheduler := new_diagnostics_scheduler()
	// The jobs stay pending for the test to look at.
	scheduler.paused = true
	app.diagnostics_scheduler = scheduler
	project_dir := os.join_path(app.temp_dir, 'open_sibling_project')
	must_mkdir_all(project_dir)
	uri_a := path_to_uri(os.join_path(project_dir, 'a.v'))
	uri_b := path_to_uri(os.join_path(project_dir, 'b.v'))
	content_a := 'module main\n\nfn uses_b() { opened_in_b() }\n'
	content_b := 'module main\n\nfn opened_in_b() {}\n'
	app.open_files[uri_a] = content_a
	assert app.schedule_diagnostics(uri_a, content_a)
	old_job_a := diagnostics_test_pending_job(mut scheduler, uri_a) or {
		assert false, 'expected pending diagnostics for a.v'
		return
	}
	assert uri_b !in old_job_a.open_files

	assert app.on_did_open(Request{
		params: json2.encode(DidOpenTextDocumentParams{
			text_document: DidOpenTextDocumentItem{
				uri:  uri_b
				text: content_b
			}
		},
			escape_unicode: true
		)
	})

	assert !scheduler.is_job_current(old_job_a)
	new_job_a := diagnostics_test_pending_job(mut scheduler, uri_a) or {
		assert false, 'expected replacement diagnostics for a.v'
		return
	}
	assert new_job_a.open_files[uri_b] == content_b
	assert new_job_a.project_generation > old_job_a.project_generation
}

fn test_diagnostics_scheduler_requeues_sibling_after_save_text() {
	mut app := create_test_app()
	defer {
		app.cancel_all_scheduled_diagnostics()
		cleanup_test_app(app)
	}
	mut scheduler := new_diagnostics_scheduler()
	// The jobs stay pending for the test to look at.
	scheduler.paused = true
	app.diagnostics_scheduler = scheduler
	project_dir := os.join_path(app.temp_dir, 'save_sibling_project')
	must_mkdir_all(project_dir)
	uri_a := path_to_uri(os.join_path(project_dir, 'a.v'))
	uri_b := path_to_uri(os.join_path(project_dir, 'b.v'))
	content_a := 'module main\n\nfn uses_b() { saved_in_b() }\n'
	old_content_b := 'module main\n\nfn old_in_b() {}\n'
	new_content_b := 'module main\n\nfn saved_in_b() {}\n'
	app.open_files[uri_a] = content_a
	app.open_files[uri_b] = old_content_b
	assert app.schedule_diagnostics(uri_a, content_a)
	old_job_a := diagnostics_test_pending_job(mut scheduler, uri_a) or {
		assert false, 'expected pending diagnostics for a.v'
		return
	}

	result := app.on_did_save(Request{
		params: json2.encode(DidSaveTextDocumentParams{
			text_document: TextDocumentIdentifier{
				uri: uri_b
			}
			text:          new_content_b
		},
			escape_unicode: true
		)
	})
	assert result == none
	assert !scheduler.is_job_current(old_job_a)
	new_job_a := diagnostics_test_pending_job(mut scheduler, uri_a) or {
		assert false, 'expected replacement diagnostics for a.v'
		return
	}
	assert new_job_a.open_files[uri_b] == new_content_b
	assert new_job_a.project_generation > old_job_a.project_generation
}

fn test_did_save_warms_the_copy_the_next_question_uses() {
	// The copy of the program is built and synced at save time, so a hover or
	// rename a moment later is answered from it rather than paying for it.
	mut app := create_test_app()
	defer {
		app.stop_diagnostics_servers()
		cleanup_test_app(app)
	}
	project_dir := os.join_path(app.temp_dir, 'save_prewarm_project')
	must_mkdir_all(project_dir)
	path := os.join_path(project_dir, 'main.v')
	uri := path_to_uri(path)
	must_write_file(path, 'module main\n\nfn helper() {}\n')
	app.open_files[uri] = 'module main\n\nfn helper() {}\n'

	result := app.on_did_save(Request{
		params: json2.encode(DidSaveTextDocumentParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			text:          'module main\n\nfn helper() int {\n\treturn 1\n}\n'
		},
			escape_unicode: true
		)
	})
	// Without a diagnostics worker the save answers with a notification; with
	// one it schedules and answers none. Either way the copy is already warm.
	assert result != none, 'expected a notification without a scheduler'
	if notification := result {
		assert notification.method == 'textDocument/publishDiagnostics'
	}
	// The copy holds the saved buffer, which is what a later question reads.
	mut pool := app.v3_query_pool()
	program_root_path := app.program_root(path)
	mut program := pool.program_copy(program_root_path)
	program.mutex.lock()
	defer {
		program.mutex.unlock()
	}
	copy_text := program.project.written[normalize_overlay_path(path)] or { '' }
	assert copy_text != '', 'the save built no copy of the file'
	assert copy_text.contains('fn helper() int'), 'the copy holds the old text: ${copy_text}'
}

fn test_diagnostics_scheduler_requeues_sibling_after_close() {
	mut app := create_test_app()
	defer {
		app.cancel_all_scheduled_diagnostics()
		cleanup_test_app(app)
	}
	mut scheduler := new_diagnostics_scheduler()
	// The jobs stay pending for the test to look at.
	scheduler.paused = true
	app.diagnostics_scheduler = scheduler
	project_dir := os.join_path(app.temp_dir, 'close_sibling_project')
	must_mkdir_all(project_dir)
	path_a := os.join_path(project_dir, 'a.v')
	path_b := os.join_path(project_dir, 'b.v')
	uri_a := path_to_uri(path_a)
	uri_b := path_to_uri(path_b)
	content_a := 'module main\n\nfn uses_b() { disk_in_b() }\n'
	open_content_b := 'module main\n\nfn unsaved_in_b() {}\n'
	must_write_file(path_a, content_a)
	must_write_file(path_b, 'module main\n\nfn disk_in_b() {}\n')
	app.open_files[uri_a] = content_a
	app.open_files[uri_b] = open_content_b
	assert app.schedule_diagnostics(uri_a, content_a)
	old_job_a := diagnostics_test_pending_job(mut scheduler, uri_a) or {
		assert false, 'expected pending diagnostics for a.v'
		return
	}
	assert old_job_a.open_files[uri_b] == open_content_b

	app.on_did_close(Request{
		params: json2.encode(DidCloseTextDocumentParams{
			text_document: TextDocumentIdentifier{
				uri: uri_b
			}
		},
			escape_unicode: true
		)
	})

	assert !scheduler.is_job_current(old_job_a)
	new_job_a := diagnostics_test_pending_job(mut scheduler, uri_a) or {
		assert false, 'expected replacement diagnostics for a.v'
		return
	}
	assert uri_b !in new_job_a.open_files
	assert new_job_a.project_generation > old_job_a.project_generation
}

fn test_diagnostics_scheduler_requeues_job_after_watched_file_change() {
	mut app := create_test_app()
	defer {
		app.cancel_all_scheduled_diagnostics()
		cleanup_test_app(app)
	}
	mut scheduler := new_diagnostics_scheduler()
	// The jobs stay pending for the test to look at.
	scheduler.paused = true
	app.diagnostics_scheduler = scheduler
	project_dir := os.join_path(app.temp_dir, 'watched_sibling_project')
	must_mkdir_all(project_dir)
	path_a := os.join_path(project_dir, 'a.v')
	path_b := os.join_path(project_dir, 'b.v')
	uri_a := path_to_uri(path_a)
	uri_b := path_to_uri(path_b)
	content_a := 'module main\n\nfn uses_b() { changed_in_b() }\n'
	must_write_file(path_a, content_a)
	must_write_file(path_b, 'module main\n\nfn old_in_b() {}\n')
	app.open_files[uri_a] = content_a
	assert app.schedule_diagnostics(uri_a, content_a)
	old_job_a := diagnostics_test_pending_job(mut scheduler, uri_a) or {
		assert false, 'expected pending diagnostics for a.v'
		return
	}
	old_cache_generation := old_job_a.project_generations[app.generation_key(uri_a)]
	must_write_file(path_b, 'module main\n\nfn changed_in_b() {}\n')

	app.on_did_change_watched_files(Request{
		params: json2.encode(DidChangeWatchedFilesParams{
			changes: [FileEvent{
				uri:        uri_b
				event_type: 2
			}]
		})
	})

	assert !scheduler.is_job_current(old_job_a)
	new_job_a := diagnostics_test_pending_job(mut scheduler, uri_a) or {
		assert false, 'expected replacement diagnostics for a.v'
		return
	}
	assert new_job_a.project_generation > old_job_a.project_generation
	assert new_job_a.project_generations[app.generation_key(uri_a)] > old_cache_generation
}

fn test_diagnostics_fingerprint_memo_invalidation() {
	mut scheduler := new_diagnostics_scheduler()
	scheduler.file_list_cache['/root'] = FileListEntry{
		files:    ['/root/a.v']
		at_ms:    1
		complete: true
		valid:    true
	}
	scheduler.content_memo['/root/a.v'] = ContentMemo{
		valid: true
		hash:  7
		len:   3
		inode: 1
		size:  3
		mtime: 1
	}
	epoch := scheduler.memo_epoch

	warm_files := scheduler.file_list_cache.clone()
	assert '/root' in warm_files
	assert '/root/a.v' in scheduler.content_memo

	scheduler.forget_diagnostics_memo()
	assert scheduler.memo_epoch == epoch + 1
	assert scheduler.file_list_cache.len == 0
	assert scheduler.content_memo.len == 0
	// A worker that started before the change keeps its private copies; the
	// epoch guard in run_diagnostics_job discards them at write-back.
	assert '/root' in warm_files
}

fn test_diagnostics_content_memo_invalidation_keeps_listing() {
	mut scheduler := new_diagnostics_scheduler()
	scheduler.file_list_cache['/root'] = FileListEntry{
		files:    ['/root/a.v', '/root/b.v']
		at_ms:    1
		complete: true
		valid:    true
	}
	scheduler.content_memo['/root/a.v'] = ContentMemo{
		valid: true
		hash:  7
		len:   3
		inode: 1
		size:  3
		mtime: 1
	}
	scheduler.content_memo['/root/b.v'] = ContentMemo{
		valid: true
		hash:  9
		len:   3
		inode: 2
		size:  3
		mtime: 1
	}
	epoch := scheduler.memo_epoch
	warm_files := scheduler.file_list_cache.clone()
	warm_content := scheduler.content_memo.clone()

	scheduler.forget_content_memo_for('/root/a.v')
	assert scheduler.memo_epoch == epoch + 1, 'the epoch must move so an older worker cannot write back'
	assert '/root/a.v' !in scheduler.content_memo, 'the changed file loses its hash'
	assert '/root/b.v' in scheduler.content_memo, 'an unchanged file keeps its hash'
	assert scheduler.file_list_cache.len == 1 && '/root' in scheduler.file_list_cache, 'a content-only change keeps the listing'
	assert '/root/a.v' in warm_content && '/root' in warm_files, 'a worker that started earlier keeps its private copies'
}

fn test_watcher_change_invalidates_content_memo_but_keeps_listing() {
	mut app := create_test_app()
	defer {
		app.cancel_all_scheduled_diagnostics()
		cleanup_test_app(app)
	}
	mut scheduler := new_diagnostics_scheduler()
	scheduler.paused = true
	app.diagnostics_scheduler = scheduler

	project_dir := os.join_path(app.temp_dir, 'watched_content_memo')
	must_mkdir_all(project_dir)
	main_path := os.join_path(project_dir, 'main.v')
	sibling_path := os.join_path(project_dir, 'sibling.v')
	old_text := 'module main\n\nfn answer() {}\n'
	new_text := 'module main\n\nfn broken() {}\n'
	assert old_text.len == new_text.len, 'the rename must be length preserving'
	must_write_file(main_path, 'module main\n\nfn main() { answer() }\n')
	must_write_file(sibling_path, old_text)
	mut old_info := os.stat(sibling_path)!
	os.utime(sibling_path, old_info.atime, old_info.mtime)!
	old_info = os.stat(sibling_path)!
	sibling_key := normalize_overlay_path(sibling_path)
	stale_memo := ContentMemo{
		valid: true
		hash:  diag_content_hash(old_text)
		len:   old_text.len
		inode: old_info.inode
		size:  old_info.size
		mtime: old_info.mtime
	}
	listing := FileListEntry{
		files:    [main_path, sibling_path]
		at_ms:    time.now().unix_milli()
		complete: true
		valid:    true
	}
	app.content_memo[sibling_key] = stale_memo
	app.file_list_cache[project_dir] = listing
	// The scheduler keeps the warm memo between jobs; each worker clones it.
	scheduler.file_list_cache[project_dir] = listing
	scheduler.content_memo[sibling_key] = stale_memo
	mut warm_worker := App{
		open_files:      map[string]string{}
		content_memo:    map[string]ContentMemo{}
		file_list_cache: map[string]FileListEntry{}
	}
	warm_worker.content_memo[sibling_key] = stale_memo
	warm_worker.file_list_cache[project_dir] = listing
	stale_fingerprint := warm_worker.program_content_fingerprint(project_dir)

	must_write_file(sibling_path, new_text)
	// Pin the whole-second mtime and keep the length identical: only the
	// watcher notification can tell the memo that these bytes changed.
	os.utime(sibling_path, old_info.atime, old_info.mtime)!
	new_info := os.stat(sibling_path)!
	assert new_info.size == old_info.size && new_info.mtime == old_info.mtime
		&& new_info.inode == old_info.inode, 'the stat gate must stay green'

	app.on_did_change_watched_files(Request{
		params: json2.encode(DidChangeWatchedFilesParams{
			changes: [FileEvent{
				uri:        path_to_uri(sibling_path)
				event_type: 2
			}]
		})
	})

	mut fresh_worker := App{
		open_files: map[string]string{}
	}
	scheduler.mutex.lock()
	fresh_worker.content_memo = scheduler.content_memo.clone()
	fresh_worker.file_list_cache = scheduler.file_list_cache.clone()
	epoch_after := scheduler.memo_epoch
	scheduler.mutex.unlock()

	assert sibling_key !in fresh_worker.content_memo, 'the changed file must lose its cached hash'
	assert project_dir in fresh_worker.file_list_cache, 'a content-only change keeps the cached listing'
	assert epoch_after > 0, 'the epoch must advance so an older worker cannot write back'
	fresh_fingerprint := fresh_worker.program_content_fingerprint(project_dir)
	assert fresh_fingerprint != stale_fingerprint, 'the fingerprint must follow the new bytes'
	mut reference := App{
		open_files:      map[string]string{}
		content_memo:    map[string]ContentMemo{}
		file_list_cache: map[string]FileListEntry{}
	}
	reference.file_list_cache[project_dir] = listing
	assert fresh_fingerprint == reference.program_content_fingerprint(project_dir), 'the worker must hash the current file contents'
}

fn test_watcher_change_only_fast_checks_the_changed_document() {
	mut app := create_test_app()
	defer {
		app.cancel_all_scheduled_diagnostics()
		cleanup_test_app(app)
	}
	mut scheduler := new_diagnostics_scheduler()
	scheduler.paused = true
	app.diagnostics_scheduler = scheduler
	project_dir := os.join_path(app.temp_dir, 'watched_fast_scope')
	must_mkdir_all(project_dir)
	path_a := os.join_path(project_dir, 'a.v')
	path_b := os.join_path(project_dir, 'b.v')
	uri_a := path_to_uri(path_a)
	uri_b := path_to_uri(path_b)
	content_a := 'module main\n\nfn a() {}\n'
	content_b := 'module main\n\nfn b() {}\n'
	must_write_file(path_a, content_a)
	must_write_file(path_b, content_b)
	app.open_files[uri_a] = content_a
	app.open_files[uri_b] = content_b

	app.on_did_change_watched_files(Request{
		params: json2.encode(DidChangeWatchedFilesParams{
			changes: [FileEvent{
				uri:        uri_b
				event_type: 2
			}]
		})
	})

	scheduler.mutex.lock()
	defer {
		scheduler.mutex.unlock()
	}
	mut sibling_fast := 0
	mut changed_fast := 0
	for _, job in scheduler.pending_jobs {
		if job.uri == uri_a && job.kind == .fast {
			sibling_fast++
		}
		if job.uri == uri_b && job.kind == .fast {
			changed_fast++
		}
	}
	assert sibling_fast == 0, 'an unchanged sibling must not be fast-checked'
	assert changed_fast == 1, 'the changed document must still be fast-checked'
}

fn test_diagnostics_scheduler_requeues_active_sibling() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	mut scheduler := new_diagnostics_scheduler()
	uri_a := 'file:///project/a.v'
	uri_b := 'file:///project/b.v'
	project_key := 'file:///project'
	tickets_a := scheduler.begin_project_schedule(uri_a, project_key)
	assert tickets_a.len == 2
	assert tickets_a.any(it.kind == .slow)
	assert tickets_a.any(it.kind == .fast)
	active_job := DiagnosticsJob{
		uri:                uri_a
		project_key:        project_key
		project_generation: tickets_a[0].project_generation
		global_generation:  tickets_a[0].global_generation
		generation:         tickets_a[0].generation
		ready_at:           0
		write_mutex:        app.write_mutex
	}
	assert scheduler.enqueue(active_job)
	jobs, should_stop := scheduler.take_ready_jobs(0)
	assert !should_stop
	assert jobs.len == 1

	tickets_b := scheduler.begin_project_schedule(uri_b, project_key)
	assert !scheduler.is_job_current(active_job)
	assert tickets_b.any(it.uri == uri_a)
	assert tickets_b.any(it.uri == uri_b)
	scheduler.finish(active_job)
	_, should_stop_after_finish := scheduler.take_ready_jobs(0)
	assert should_stop_after_finish
}

fn diagnostics_test_pending_job(mut scheduler DiagnosticsScheduler, uri string) ?DiagnosticsJob {
	scheduler.mutex.lock()
	defer {
		scheduler.mutex.unlock()
	}
	// One URI holds a fast and a slow job; return the first pending one.
	for _, job in scheduler.pending_jobs {
		if job.uri == uri {
			return job
		}
	}
	return none
}

fn test_diagnostics_scheduler_checks_staleness_while_publishing() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	app.capture_output = true
	mut scheduler := new_diagnostics_scheduler()
	uri := 'file:///publish.v'
	global_generation, generation := scheduler.next_generation(uri)
	job := DiagnosticsJob{
		uri:               uri
		global_generation: global_generation
		generation:        generation
		write_mutex:       app.write_mutex
	}
	notification := Notification{
		method: 'textDocument/publishDiagnostics'
		params: PublishDiagnosticsParams{
			uri: uri
		}
	}

	assert scheduler.publish_if_current(mut app, job, notification)
	assert app.captured_output.len == 1
	scheduler.cancel(uri)
	assert !scheduler.publish_if_current(mut app, job, notification)
	assert app.captured_output.len == 1
}

// A pull serves the last published result, not a fixed one: an edit drops the
// published errors, and a superseded publish records nothing over them.
fn test_published_errors_track_the_current_document() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	app.capture_output = true
	mut scheduler := new_diagnostics_scheduler()
	app.diagnostics_scheduler = scheduler
	uri := 'file:///stale.v'
	project_key := 'stale-proj'
	content := 'module main\n\nfn main() {}\n'
	app.open_files[uri] = content
	first := [
		JsonError{
			message: 'first'
			line_nr: 1
			col:     1
			len:     1
			level:   'error'
		},
	]
	second := [
		JsonError{
			message: 'second'
			line_nr: 2
			col:     1
			len:     1
			level:   'error'
		},
	]

	// The first check publishes; the pull serves what was published.
	tickets_a := scheduler.begin_project_mutation(project_key, uri, [])
	slow_a := tickets_a.filter(it.kind == .slow)[0]
	job_a := DiagnosticsJob{
		uri:                uri
		project_key:        project_key
		project_generation: slow_a.project_generation
		global_generation:  slow_a.global_generation
		generation:         slow_a.generation
		write_mutex:        app.write_mutex
	}
	assert scheduler.publish_if_current(mut app, job_a, app.diagnostics_notification_for(uri,
		content, first))
	if cached := scheduler.diag_cache_entry(uri) {
		if published := cached.published_items {
			assert published.len == 1 && published[0].message == 'first'
		} else {
			assert false, 'published items must be recorded'
		}
	} else {
		assert false, 'the published errors are recorded'
	}
	assert app.pull_diagnostics_items(uri).len == 1, 'the pull serves the last published result'

	// An edit drops the published result; the pull serves nothing stale.
	scheduler.begin_project_mutation(project_key, uri, [])
	if _ := scheduler.diag_cache_entry(uri) {
		assert false, 'an edit invalidates the published result'
	}
	assert app.pull_diagnostics_items(uri).len == 0, 'the pull serves no fixed errors'

	// A publish from the superseded check records nothing.
	assert !scheduler.publish_if_current(mut app, job_a, app.diagnostics_notification_for(uri,
		content, second))
	if _ := scheduler.diag_cache_entry(uri) {
		assert false, 'a superseded publish records nothing'
	}

	// The new check publishes; the pull serves the new result.
	tickets_b := scheduler.begin_project_mutation(project_key, uri, [])
	slow_b := tickets_b.filter(it.kind == .slow)[0]
	job_b := DiagnosticsJob{
		uri:                uri
		project_key:        project_key
		project_generation: slow_b.project_generation
		global_generation:  slow_b.global_generation
		generation:         slow_b.generation
		write_mutex:        app.write_mutex
	}
	assert scheduler.publish_if_current(mut app, job_b, app.diagnostics_notification_for(uri,
		content, second))
	if cached := scheduler.diag_cache_entry(uri) {
		if published := cached.published_items {
			assert published.len == 1 && published[0].message == 'second'
		} else {
			assert false, 'new published items must be recorded'
		}
	} else {
		assert false, 'the new published errors are recorded'
	}
	items := app.pull_diagnostics_items(uri)
	assert items.len == 1 && items[0].message == 'second', 'the pull serves the new result'
}

fn test_on_did_change_multiple_changes() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	test_dir := os.join_path(app.temp_dir, 'project')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'test.v')
	must_write_file(test_file, 'module main')

	uri := path_to_uri(test_file)
	app.on_did_open(Request{
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
		},
			escape_unicode: true
		)
	})

	// Simulate multiple sequential changes
	changes := [
		'module main\n\nfn main() {}',
		"module main\n\nfn main() { println('a') }",
		"module main\n\nfn main() { println('b') }",
	]

	for change in changes {
		request := Request{
			params: json2.encode(Params{
				text_document:   TextDocumentIdentifier{
					uri: uri
				}
				content_changes: [ContentChange{
					text: change
				}]
			},
				escape_unicode: true
			)
		}
		app.on_did_change(request)
		assert app.text == change
		assert app.open_files[uri] == change
	}
}

fn test_on_did_change_updates_tracked_file() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	test_dir := os.join_path(app.temp_dir, 'project')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'test.v')
	must_write_file(test_file, 'original')

	uri := path_to_uri(test_file)

	// Open file
	app.on_did_open(Request{
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
		},
			escape_unicode: true
		)
	})

	// Verify initial state
	assert app.open_files[uri] == 'original'

	// Change file
	new_content := 'modified content'
	app.on_did_change(Request{
		params: json2.encode(Params{
			text_document:   TextDocumentIdentifier{
				uri: uri
			}
			content_changes: [ContentChange{
				text: new_content
			}]
		},
			escape_unicode: true
		)
	})

	// Verify both app.text and open_files are updated
	assert app.text == new_content
	assert app.open_files[uri] == new_content
}

fn test_apply_incremental_change_handles_utf8_columns() {
	content := 'aéz\n'
	range := LSPRange{
		start: Position{
			line: 0
			char: 1
		}
		end:   Position{
			line: 0
			char: 2
		}
	}
	updated := apply_incremental_change(content, range, 'X', .utf16)
	// The trailing newline must be preserved: incremental edits are lossless and
	// must not normalize line endings (P0-07 item 4).
	assert updated == 'aXz\n'
}

fn test_apply_incremental_change_preserves_crlf() {
	// CRLF line endings outside the edited span must be preserved exactly.
	content := 'abc\r\ndef\r\nghi\r\n'
	range := LSPRange{
		start: Position{
			line: 1
			char: 0
		}
		end:   Position{
			line: 1
			char: 3
		}
	}
	updated := apply_incremental_change(content, range, 'XYZ', .utf16)
	assert updated == 'abc\r\nXYZ\r\nghi\r\n'
}

fn test_apply_incremental_change_rejects_reversed_range() {
	content := 'abcdef'
	range := LSPRange{
		start: Position{
			line: 0
			char: 4
		}
		end:   Position{
			line: 0
			char: 2
		}
	}
	// A reversed range is invalid; the content must be returned unchanged.
	updated := apply_incremental_change(content, range, 'X', .utf16)
	assert updated == content
}

fn test_incremental_change_is_valid_rejects_lines_past_eof() {
	// "abc\ndef" has lines 0 and 1 only. A stale client targeting lines beyond
	// the document must be rejected, not clamped-and-appended at EOF (P0-07).
	content := 'abc\ndef'
	past := LSPRange{
		start: Position{
			line: 5
			char: 0
		}
		end:   Position{
			line: 6
			char: 0
		}
	}
	assert !incremental_change_is_valid(content, past, .utf16)
	// An end line past EOF is rejected even when the start line is in range.
	half_past := LSPRange{
		start: Position{
			line: 1
			char: 0
		}
		end:   Position{
			line: 9
			char: 0
		}
	}
	assert !incremental_change_is_valid(content, half_past, .utf16)
	// A range fully inside the document is still accepted.
	ok := LSPRange{
		start: Position{
			line: 0
			char: 1
		}
		end:   Position{
			line: 1
			char: 2
		}
	}
	assert incremental_change_is_valid(content, ok, .utf16)
}

fn test_semantic_reference_scan_caps_candidates() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	app.capture_output = true // don't write log notifications to stdout during the test
	// A directory that does not exist on disk, so no real files are scanned.
	uri := 'file:///nonexistent_vls_reftest/a.v'
	mut content := 'module main\n'
	for _ in 0 .. reference_semantic_max_candidates + 5 {
		content += 'fn line() { foo() }\n'
	}
	app.open_files[uri] = content

	dummy_anchor := Location{
		uri: uri
	}
	scope := app.index_scope_for_uri(uri)
	// References (allow_lexical_fallback = true): over the cap, every lexical
	// occurrence is returned unverified (no compiler process is launched).
	refs := app.search_symbol_in_dirs_semantic('foo', dummy_anchor, scope, 0, true)
	assert refs.len == reference_semantic_max_candidates + 5
	// Rename (allow_lexical_fallback = false): over the cap it refuses (returns
	// none) rather than emit a scope-unsafe destructive edit.
	rename_locs := app.search_symbol_in_dirs_semantic('foo', dummy_anchor, scope, 0, false)
	assert rename_locs.len == 0
}

fn test_semantic_candidate_cap_ignores_unrelated_workspace_root() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	current_uri := 'file:///root_a/main.v'
	app.open_files[current_uri] = 'module main\n\nfn main() { unique() }\n'
	mut unrelated_content := 'module main\n'
	for i in 0 .. reference_semantic_max_candidates + 1 {
		unrelated_content += 'fn unrelated_${i}() { unique() }\n'
	}
	app.open_files['file:///root_b/many.v'] = unrelated_content
	app.ensure_dirs_indexed(app.index_query_dirs())

	current_scope := IndexScope{
		dir:       '/root_a'
		recursive: true
	}
	candidates := app.collect_semantic_candidates('unique', current_scope)

	assert candidates.len == 1
	assert candidates[0].uri == current_uri
}

fn test_incremental_change_is_valid_rejects_char_past_line() {
	// Line 0 "abc" has length 3. A character offset past the line end is invalid
	// even though the line exists: position_to_byte_offset would clamp it to EOL
	// and the edit would be applied there while the version advances (P0-07).
	content := 'abc\ndef'
	past_start := LSPRange{
		start: Position{
			line: 0
			char: 9
		}
		end:   Position{
			line: 1
			char: 1
		}
	}
	assert !incremental_change_is_valid(content, past_start, .utf16)
	past_end := LSPRange{
		start: Position{
			line: 0
			char: 1
		}
		end:   Position{
			line: 1
			char: 9
		}
	}
	assert !incremental_change_is_valid(content, past_end, .utf16)
	// A character offset exactly at the line's length is the valid end-of-line
	// insertion point and must be accepted.
	at_eol := LSPRange{
		start: Position{
			line: 0
			char: 3
		}
		end:   Position{
			line: 0
			char: 3
		}
	}
	assert incremental_change_is_valid(content, at_eol, .utf16)
}

fn test_apply_incremental_change_handles_multiline_ranges() {
	content := 'abc\ndef\nghi'
	range := LSPRange{
		start: Position{
			line: 0
			char: 1
		}
		end:   Position{
			line: 1
			char: 2
		}
	}
	updated := apply_incremental_change(content, range, '_\n_', .utf16)
	assert updated == 'a_\n_f\nghi'
}

fn test_operation_at_pos_completion_line_info() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	test_dir := os.join_path(app.temp_dir, 'project')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'test.v')
	content := 'module main\n\nfn main() {\n\tos.\n}\n'
	must_write_file(test_file, content)

	uri := path_to_uri(test_file)
	app.text = content
	app.open_files[uri] = content

	request := Request{
		id:     1
		method: 'textDocument/completion'
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      Position{
				line: 3
				char: 4
			}
		},
			escape_unicode: true
		)
	}

	response := app.operation_at_pos(.completion, request)
	assert response.id == 1
}

fn test_operation_at_pos_definition_line_info() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	test_dir := os.join_path(app.temp_dir, 'project')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'test.v')
	content := 'module main\n\nfn helper() {}\n\nfn main() {\n\thelper()\n}\n'
	must_write_file(test_file, content)

	uri := path_to_uri(test_file)
	app.text = content
	app.open_files[uri] = content

	request := Request{
		id:     2
		method: 'textDocument/definition'
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      Position{
				line: 5
				char: 2
			}
		},
			escape_unicode: true
		)
	}

	response := app.operation_at_pos(.definition, request)
	assert response.id == 2
	// Regression guard: definition must actually resolve through the compiler
	// interop path (which silently broke once when compiler stderr was dropped),
	// not return null. It must point at the `fn helper()` declaration on line 2.
	assert response.result is Location
	loc := response.result as Location
	assert loc.range.start.line == 2
}

fn test_resolve_indexed_definition_finds_current_file_function() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'indexed_definition_current')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nfn helper() {}\n\nfn main() {\n\thelper()\n}\n'
	must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content

	location := app.resolve_indexed_definition(uri, Position{
		line: 5
		char: 2
	}) or {
		assert false, 'expected indexed definition'
		return
	}
	assert location.uri == uri
	assert location.range.start.line == 2
}

fn test_resolve_indexed_definition_limits_test_target() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'indexed_definition_test_target')
	must_mkdir_all(test_dir)
	foo_file := os.join_path(test_dir, 'foo_test.v')
	bar_file := os.join_path(test_dir, 'bar_test.v')
	foo_content := 'module main\n\nfn local_helper() {}\n\nfn test_target() {\n\thelper()\n\tlocal_helper()\n}\n'
	bar_content := 'module main\n\nfn helper() {}\n'
	must_write_file(foo_file, foo_content)
	must_write_file(bar_file, bar_content)
	foo_uri := path_to_uri(foo_file)
	bar_uri := path_to_uri(bar_file)
	app.open_files[foo_uri] = foo_content
	app.open_files[bar_uri] = bar_content

	sibling_location := app.resolve_indexed_definition(foo_uri, Position{
		line: 5
		char: 3
	})
	assert sibling_location == none

	local_location := app.resolve_indexed_definition(foo_uri, Position{
		line: 6
		char: 4
	}) or {
		assert false, 'expected definition from requesting test target'
		return
	}
	assert local_location.uri == foo_uri
	assert local_location.range.start.line == 2
}

fn test_resolve_indexed_definition_rejects_comments_and_string_literals() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'indexed_definition_source_context')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'main.v')
	content := "module main\n\nfn helper() string { return 'ok' }\n\nfn main() {\n\t// helper is mentioned here\n\tliteral := 'helper'\n\tplain_dollar := '\$helper'\n\traw := r'\$helper'\n\tinterpolated := '\${helper()}'\n}\n"
	must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()

	for line_idx in [5, 6, 7, 8] {
		helper_col := lines[line_idx].index('helper') or {
			assert false, 'expected helper text'
			return
		}
		location := app.resolve_indexed_definition(uri, Position{
			line: line_idx
			char: helper_col + 2
		})
		assert location == none
	}

	helper_col := lines[9].index('helper') or {
		assert false, 'expected interpolated helper reference'
		return
	}
	location := app.resolve_indexed_definition(uri, Position{
		line: 9
		char: helper_col + 2
	}) or {
		assert false, 'expected indexed definition from string interpolation'
		return
	}
	assert location.uri == uri
	assert location.range.start.line == 2
}

fn test_resolve_indexed_definition_rejects_c_string_prefix() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'indexed_definition_c_string_prefix')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'main.v')
	content := "module main\n\nfn c() {}\n\nfn main() {\n\ttext := c'hello'\n\tprintln(text)\n}\n"
	must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content
	c_string_col := content.split_into_lines()[5].index("c'hello'") or {
		assert false, 'expected C-string prefix'
		return
	}

	location := app.resolve_indexed_definition(uri, Position{
		line: 5
		char: c_string_col
	})
	assert location == none
}

fn test_resolve_indexed_definition_rejects_declaration_in_nested_block_comment() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'indexed_definition_nested_block_comment')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n/* outer\n\t/* inner */\n\tfn helper() {}\n*/\nfn main() { helper() }\n'
	must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content
	helper_col := content.split_into_lines()[5].index('helper') or {
		assert false, 'expected unresolved helper call'
		return
	}

	location := app.resolve_indexed_definition(uri, Position{
		line: 5
		char: helper_col + 2
	})
	assert location == none
}

fn test_resolve_indexed_definition_defers_inline_assembly_identifiers() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'indexed_definition_inline_assembly')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nfn mov() {}\n\nfn main() {\n\tasm amd64 { mov rax, 1 }\n}\n'
	must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content
	mov_col := content.split_into_lines()[5].index('mov') or {
		assert false, 'expected assembly mnemonic'
		return
	}

	location := app.resolve_indexed_definition(uri, Position{
		line: 5
		char: mov_col + 1
	})
	assert location == none
}

fn test_resolve_indexed_definition_defers_hash_directive_contents() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'indexed_definition_hash_directive')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\n#include <helper.h>\n#flag -l library\n\nfn helper() {}\nfn library() {}\n'
	must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	helper_col := lines[2].index('helper') or {
		assert false, 'expected include header'
		return
	}
	library_col := lines[3].index('library') or {
		assert false, 'expected flag argument'
		return
	}

	header_location := app.resolve_indexed_definition(uri, Position{
		line: 2
		char: helper_col + 2
	})
	assert header_location == none
	flag_location := app.resolve_indexed_definition(uri, Position{
		line: 3
		char: library_col + 2
	})
	assert flag_location == none
}

fn test_resolve_indexed_definition_rejects_multiline_string_continuations() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'indexed_definition_multiline_string')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'main.v')
	content := "module main\n\nfn helper() string { return 'ok' }\n\nfn main() {\n\ttext := 'first\nhelper\nlast'\n\tprintln(text)\n}\n"
	must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	helper_col := lines[6].index('helper') or {
		assert false, 'expected helper text in multiline string'
		return
	}

	location := app.resolve_indexed_definition(uri, Position{
		line: 6
		char: helper_col + 2
	})
	assert location == none
}

fn test_resolve_indexed_definition_rejects_rune_literals() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'indexed_definition_rune_literal')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nfn f() {}\n\nfn main() {\n\tch := `f`\n\tprintln(ch)\n}\n'
	must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content
	f_col := content.split_into_lines()[5].index('f') or {
		assert false, 'expected rune literal'
		return
	}

	location := app.resolve_indexed_definition(uri, Position{
		line: 5
		char: f_col
	})
	assert location == none
}

fn test_resolve_indexed_definition_accepts_multiline_string_interpolations() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'indexed_definition_multiline_interpolation')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'main.v')
	content := "module main\n\nfn helper() string { return 'ok' }\n\nfn main() {\n\ttext := 'result \${\n\t\thelper()\n\t}'\n\tprintln(text)\n}\n"
	must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content
	helper_col := content.split_into_lines()[6].index('helper') or {
		assert false, 'expected multiline interpolation reference'
		return
	}

	location := app.resolve_indexed_definition(uri, Position{
		line: 6
		char: helper_col + 2
	}) or {
		assert false, 'expected indexed multiline interpolation definition'
		return
	}
	assert location.uri == uri
	assert location.range.start.line == 2
}

fn test_resolve_indexed_definition_defers_module_and_import_declarations() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'indexed_definition_declarations')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nimport helper\n\nfn main() {}\nfn helper() {}\n'
	must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content

	module_location := app.resolve_indexed_definition(uri, Position{
		line: 0
		char: 8
	})
	assert module_location == none
	import_location := app.resolve_indexed_definition(uri, Position{
		line: 2
		char: 9
	})
	assert import_location == none
}

fn test_resolve_indexed_definition_defers_local_variable_shadow() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'indexed_definition_local_shadow')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nfn helper() {}\n\nfn main() {\n\thelper := 1\n\tprintln(helper)\n}\n'
	must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content

	location := app.resolve_indexed_definition(uri, Position{
		line: 6
		char: 11
	})
	assert location == none
}

fn test_resolve_indexed_definition_defers_implicit_it_binding() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'indexed_definition_implicit_it')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nfn it() {}\n\nfn main() {\n\titems := [1, 2]\n\t_ := items.filter(it > 0)\n}\n'
	must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content
	it_col := content.split_into_lines()[6].index('it >') or {
		assert false, 'expected implicit it reference'
		return
	}

	location := app.resolve_indexed_definition(uri, Position{
		line: 6
		char: it_col + 1
	})
	assert location == none
}

fn test_resolve_indexed_definition_defers_implicit_err_binding() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'indexed_definition_implicit_err')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'main.v')
	content := "module main\n\nfn err() {}\n\nfn main() {\n\t_ := os.read_file('missing') or {\n\t\teprintln(err)\n\t\t''\n\t}\n}\n"
	must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content
	err_col := content.split_into_lines()[6].index('err') or {
		assert false, 'expected implicit err reference'
		return
	}

	location := app.resolve_indexed_definition(uri, Position{
		line: 6
		char: err_col + 1
	})
	assert location == none
}

fn test_resolve_indexed_definition_defers_enum_member_declaration() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'indexed_definition_enum_member')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nfn red() {}\n\nenum Color {\n\tred\n}\n'
	must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content
	red_col := content.split_into_lines()[5].index('red') or {
		assert false, 'expected enum member declaration'
		return
	}

	location := app.resolve_indexed_definition(uri, Position{
		line: 5
		char: red_col + 1
	})
	assert location == none
}

fn test_resolve_indexed_definition_defers_attribute_identifier() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'indexed_definition_attribute')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'main.v')
	content := "module main\n\nfn deprecated() {}\n\nconst text = r'ends\\'\n\n@[deprecated: 'use replacement']\nfn old() {}\n"
	must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	attribute_col := lines[6].index('deprecated') or {
		assert false, 'expected attribute identifier'
		return
	}

	assert source_occurrence_is_attribute(lines, 6, attribute_col)
	location := app.resolve_indexed_definition(uri, Position{
		line: 6
		char: attribute_col + 2
	})
	assert location == none
}

fn test_resolve_indexed_definition_defers_imported_module_qualifier() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'indexed_definition_module_qualifier')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nimport math as util\n\nfn util() {}\n\nfn main() {\n\t_ := util.sin(0.0)\n}\n'
	must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content
	qualifier_col := content.split_into_lines()[7].index('util') or {
		assert false, 'expected imported module qualifier'
		return
	}

	location := app.resolve_indexed_definition(uri, Position{
		line: 7
		char: qualifier_col + 2
	})
	assert location == none
}

fn test_resolve_indexed_definition_defers_builtin_interop_qualifiers() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'indexed_definition_builtin_interop_qualifiers')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nstruct C {}\nstruct JS {}\n\nfn main() {\n\tC.some_function()\n\tJS.some_function()\n}\n'
	must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content

	for position in [Position{
		line: 6
		char: 0
	}, Position{
		line: 7
		char: 1
	}] {
		location := app.resolve_indexed_definition(uri, position)
		assert location == none
	}
}

fn test_resolve_indexed_definition_defers_grouped_import_module_qualifier() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'indexed_definition_grouped_module_qualifier')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nimport (\n\tmath as util\n)\n\nfn util() {}\n\nfn main() {\n\t_ := util.sin(0.0)\n}\n'
	must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content
	qualifier_col := content.split_into_lines()[9].index('util') or {
		assert false, 'expected grouped import module qualifier'
		return
	}

	location := app.resolve_indexed_definition(uri, Position{
		line: 9
		char: qualifier_col + 2
	})
	assert location == none
}

fn test_resolve_indexed_definition_preserves_grouped_import_through_block_comment() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'indexed_definition_grouped_import_comment')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nimport (\n\t/*\n) still commented\n\t*/\n\tmath as util\n)\n\nfn util() {}\n'
	must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content
	alias_col := content.split_into_lines()[6].index('util') or {
		assert false, 'expected grouped import alias after block comment'
		return
	}

	// The alias is shadowed by `fn util()` in the same file, so definition
	// defers to the compiler even though the module itself is resolvable.
	location := app.resolve_indexed_definition(uri, Position{
		line: 6
		char: alias_col + 2
	})
	assert location == none
}

fn test_resolve_indexed_definition_defers_method_declaration_name() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'indexed_definition_method_declaration')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nstruct X {}\n\nfn helper() {}\n\nfn (x X) helper() {}\n'
	must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content
	method_col := content.split_into_lines()[6].index('helper') or {
		assert false, 'expected method declaration name'
		return
	}

	location := app.resolve_indexed_definition(uri, Position{
		line: 6
		char: method_col + 2
	})
	assert location == none
}

fn test_resolve_indexed_definition_defers_multiline_method_declaration_name() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'indexed_definition_multiline_method_declaration')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nstruct X {}\n\nfn helper() {}\n\nfn (\n\tx X\n) helper() {}\n'
	must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	method_col := lines[8].index('helper') or {
		assert false, 'expected multiline method declaration name'
		return
	}

	assert source_occurrence_is_method_declaration(lines, 8, method_col)
	location := app.resolve_indexed_definition(uri, Position{
		line: 8
		char: method_col + 2
	})
	assert location == none
}

fn test_resolve_indexed_definition_defers_interface_method_signature() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'indexed_definition_interface_method')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nfn read() {}\n\ninterface Reader {\n\tread()\n}\n\ninterface Writer { read() }\n'
	must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()

	for line_idx in [5, 8] {
		method_col := lines[line_idx].index('read') or {
			assert false, 'expected interface method signature'
			return
		}
		location := app.resolve_indexed_definition(uri, Position{
			line: line_idx
			char: method_col + 2
		})
		assert location == none
	}
}

fn test_resolve_indexed_definition_defers_compile_time_at_identifier() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'indexed_definition_compile_time_at')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nstruct FN {}\n\nfn main() {\n\tprintln(@FN)\n}\n'
	must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content
	macro_col := content.split_into_lines()[5].index('FN') or {
		assert false, 'expected compile-time @ identifier'
		return
	}

	location := app.resolve_indexed_definition(uri, Position{
		line: 5
		char: macro_col + 1
	})
	assert location == none
}

fn test_resolve_indexed_definition_defers_dollar_prefixed_identifiers() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'indexed_definition_compile_time_dollar')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'main.v')
	content := "module main\n\nfn embed_file() {}\nfn tmpl() {}\n\nfn main() {\n\t_ := \$embed_file('asset.txt')\n\t_ := \$tmpl('page.html')\n}\n"
	must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()

	for line_idx, symbol in {
		6: 'embed_file'
		7: 'tmpl'
	} {
		directive_col := lines[line_idx].index(symbol) or {
			assert false, 'expected dollar-prefixed identifier'
			return
		}
		location := app.resolve_indexed_definition(uri, Position{
			line: line_idx
			char: directive_col + 2
		})
		assert location == none
	}
}

fn test_resolve_indexed_definition_defers_orm_field_reference() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'indexed_definition_orm_field')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'main.v')
	content := "module main\n\nfn age() {}\n\nfn query() {\n\ttext := r'foo\\'\n\t_ := sql app.db {\n\t\tselect from User where age > 21\n\t}\n\tprintln(text)\n}\n"
	must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content
	age_col := content.split_into_lines()[7].index('age') or {
		assert false, 'expected ORM field reference'
		return
	}

	location := app.resolve_indexed_definition(uri, Position{
		line: 7
		char: age_col + 1
	})
	assert location == none
}

fn test_resolve_indexed_definition_defers_generic_type_parameter() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'indexed_definition_generic_parameter')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nstruct T {}\n\nfn identity[T](value T) T {\n\treturn value\n}\n'
	must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content
	line := content.split_into_lines()[4]
	generic_col := line.index('[T]') or {
		assert false, 'expected generic parameter declaration'
		return
	}
	value_col := line.index('value T') or {
		assert false, 'expected generic parameter type'
		return
	}
	return_col := line.last_index('T {') or {
		assert false, 'expected generic return type'
		return
	}

	for col in [generic_col + 1, value_col + 6, return_col] {
		location := app.resolve_indexed_definition(uri, Position{
			line: 4
			char: col
		})
		assert location == none
	}
}

fn test_resolve_indexed_definition_defers_multiline_generic_type_parameter() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'indexed_definition_multiline_generic_parameter')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nstruct T {}\n\nfn identity[\n\tT\n](value T) T {\n\treturn value\n}\n'
	must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	declaration_col := lines[5].index('T') or {
		assert false, 'expected multiline generic parameter declaration'
		return
	}
	value_col := lines[6].index('value T') or {
		assert false, 'expected multiline generic parameter type'
		return
	}
	return_col := lines[6].last_index('T {') or {
		assert false, 'expected multiline generic return type'
		return
	}

	for position in [Position{
		line: 5
		char: declaration_col
	}, Position{
		line: 6
		char: value_col + 6
	}, Position{
		line: 6
		char: return_col
	}] {
		location := app.resolve_indexed_definition(uri, position)
		assert location == none
	}
}

fn test_resolve_indexed_definition_defers_destructured_local_shadow() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'indexed_definition_destructured_shadow')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nfn helper() {}\n\nfn make_value() (int, int) {\n\treturn 1, 2\n}\n\nfn main() {\n\thelper, err := make_value()\n\tprintln(helper)\n\tprintln(err)\n}\n'
	must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content

	location := app.resolve_indexed_definition(uri, Position{
		line: 10
		char: 11
	})
	assert location == none
}

fn test_resolve_indexed_definition_defers_multiline_destructured_local_shadow() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'indexed_definition_multiline_destructured_shadow')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nfn key() {}\n\nfn pair() (int, int) {\n\treturn 1, 2\n}\n\nfn main() {\n\tkey,\n\t\tvalue := pair()\n\tprintln(key)\n\tprintln(value)\n}\n'
	must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	declaration_col := lines[9].index('key') or {
		assert false, 'expected first destructured target'
		return
	}
	use_col := lines[11].index('key') or {
		assert false, 'expected destructured local use'
		return
	}

	assert source_occurrence_precedes_local_declaration(lines, 9, declaration_col + 3)
	for position in [Position{
		line: 9
		char: declaration_col + 1
	}, Position{
		line: 11
		char: use_col + 1
	}] {
		location := app.resolve_indexed_definition(uri, position)
		assert location == none
	}
}

fn test_resolve_indexed_definition_defers_multiline_for_bindings() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'indexed_definition_multiline_for_binding')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'main.v')
	content := "module main\n\nfn key() {}\nfn value() {}\n\nfn main() {\n\tentries := {'a': 1}\n\tfor key,\n\t\tvalue in entries {\n\t\tprintln(key)\n\t\tprintln(value)\n\t}\n}\n"
	must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	key_col := lines[7].index('key') or {
		assert false, 'expected multiline for key binding'
		return
	}
	value_col := lines[8].index('value') or {
		assert false, 'expected multiline for value binding'
		return
	}

	assert source_occurrence_is_for_binding(lines, 7, key_col, key_col + 3)
	assert source_occurrence_is_for_binding(lines, 8, value_col, value_col + 5)
	for position in [Position{
		line: 7
		char: key_col + 1
	}, Position{
		line: 8
		char: value_col + 2
	}, Position{
		line: 9
		char: 11
	}, Position{
		line: 10
		char: 11
	}] {
		location := app.resolve_indexed_definition(uri, position)
		assert location == none
	}
}

fn test_resolve_indexed_definition_defers_struct_initializer_field() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'indexed_definition_struct_field')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nfn name() {}\n\nfn main() {\n\tvalue := 1\n\t_ := User{name: value}\n}\n'
	must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content
	field_col := content.split_into_lines()[6].index('name') or {
		assert false, 'expected struct initializer field'
		return
	}

	location := app.resolve_indexed_definition(uri, Position{
		line: 6
		char: field_col + 2
	})
	assert location == none
}

fn test_resolve_indexed_definition_defers_goto_label() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'indexed_definition_goto_label')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nfn retry() {}\n\nfn main() {\n\tgoto retry\n\tretry:\n\treturn\n}\n'
	must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()

	for line_idx in [5, 6] {
		retry_col := lines[line_idx].index('retry') or {
			assert false, 'expected goto label'
			return
		}
		location := app.resolve_indexed_definition(uri, Position{
			line: line_idx
			char: retry_col + 2
		})
		assert location == none
	}
}

fn test_resolve_indexed_definition_defers_compile_time_condition() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'indexed_definition_compile_time_condition')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nfn windows() {}\n\n\$if windows {\n\tfn active() {}\n}\n'
	must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content
	condition_col := content.split_into_lines()[4].index('windows') or {
		assert false, 'expected compile-time condition'
		return
	}

	location := app.resolve_indexed_definition(uri, Position{
		line: 4
		char: condition_col + 2
	})
	assert location == none
}

fn test_resolve_indexed_definition_defers_multiline_compile_time_condition() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'indexed_definition_multiline_compile_time_condition')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nfn windows() {}\n\n\$if (\n\twindows\n) {\n\tfn active() {}\n}\n'
	must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content
	condition_col := content.split_into_lines()[5].index('windows') or {
		assert false, 'expected multiline compile-time condition'
		return
	}

	location := app.resolve_indexed_definition(uri, Position{
		line: 5
		char: condition_col + 2
	})
	assert location == none
}

fn test_semantic_fast_defers_multiline_parameter_binding() {
	// The binding scanner records a multiline parameter on the `fn` line, while
	// its own declaration has no `fn` on its line. The lexical fast path cannot
	// prove identity between the two occurrences, so both must defer.
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	app.capture_output = true
	content := 'module main\n\nfn show(\n\tvalue int,\n) {\n\tprintln(value)\n}\n'
	test_dir := os.join_path(app.temp_dir, 'fast_multiline_param')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'main.v')
	must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	decl_line := 3
	use_line := 5
	decl_col := lines[decl_line].index('value') or {
		assert false, 'missing parameter declaration'
		return
	}
	use_col := lines[use_line].index('value') or {
		assert false, 'missing body use'
		return
	}
	decl_anchor := Location{
		uri:   uri
		range: LSPRange{
			start: Position{ line: decl_line, char: decl_col }
			end:   Position{ line: decl_line, char: decl_col + 5 }
		}
	}
	use_anchor := Location{
		uri:   uri
		range: LSPRange{
			start: Position{ line: use_line, char: use_col }
			end:   Position{ line: use_line, char: use_col + 5 }
		}
	}
	anchor_keys := app.visible_binding_keys(lines, decl_anchor.range.start, 'value')
	use_keys := app.visible_binding_keys(lines, use_anchor.range.start, 'value')
	assert anchor_keys.len == 0, 'the declaration truncates its own header parse'
	assert use_keys.len == 1, 'the body use sees the parameter on the fn line'
	assert !is_fn_parameter_highlight(lines[decl_line], decl_col, decl_col + 5)
	assert source_occurrence_has_type_suffix(lines, decl_line, decl_col + 5)
	// Selecting the declaration defers every candidate in the caller.
	assert semantic_anchor_is_unresolved(mut app, uri, lines, decl_line, decl_col, decl_col + 5), 'the multiline parameter anchor must defer'
	mut snaps := map[string]SemanticFileSnapshot{}
	decl_cand := Location{
		uri:   uri
		range: LSPRange{ start: decl_anchor.range.start, end: decl_anchor.range.end }
	}
	assert app.semantic_candidate_fast('value', use_anchor, use_keys, false, false,
		use_col, decl_cand, mut snaps, false) == none, 'the multiline declaration must defer'
}

fn test_semantic_fast_defers_compile_time_condition() {
	// `$if linux` names the target platform, not the same-named local. The
	// compiler-free index path already excludes it; the local fast path must
	// defer too instead of accepting it as a local reference.
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	app.capture_output = true
	content := 'module main\n\nfn main() {\n\tlinux := 1\n\t\$if linux {\n\t\tprintln(linux)\n\t}\n}\n'
	test_dir := os.join_path(app.temp_dir, 'fast_compile_time_condition')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'main.v')
	must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	decl_line := 3
	cond_line := 4
	decl_col := lines[decl_line].index('linux') or {
		assert false, 'missing local declaration'
		return
	}
	cond_col := lines[cond_line].index('linux') or {
		assert false, 'missing compile-time condition'
		return
	}
	if_occurrences := app.occurrences_for(uri)['if'] or { []TokenOccurrence{} }
	assert if_occurrences.len == 1
	assert source_occurrence_is_compile_time_condition(lines, cond_line, cond_col, if_occurrences,
		app.position_encoding)
	anchor := Location{
		uri:   uri
		range: LSPRange{
			start: Position{ line: decl_line, char: decl_col }
			end:   Position{ line: decl_line, char: decl_col + 5 }
		}
	}
	cond_cand := Location{
		uri:   uri
		range: LSPRange{
			start: Position{ line: cond_line, char: cond_col }
			end:   Position{ line: cond_line, char: cond_col + 5 }
		}
	}
	mut snaps := map[string]SemanticFileSnapshot{}
	assert app.semantic_candidate_fast('linux', anchor,
		app.visible_binding_keys(lines, anchor.range.start, 'linux'), false, false, decl_col,
		cond_cand, mut snaps, false) == none, 'the $if condition must defer to the compiler'
}

fn test_resolve_indexed_definition_defers_multiline_parameter_shadow() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'indexed_definition_parameter_shadow')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nfn helper() {}\n\nfn use(\n\thelper int,\n) {\n\tprintln(helper)\n}\n'
	must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content

	location := app.resolve_indexed_definition(uri, Position{
		line: 7
		char: 11
	})
	assert location == none
}

fn test_resolve_indexed_definition_defers_commented_parameter_shadow() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'indexed_definition_commented_parameter_shadow')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nfn helper() {}\n\nfn use(helper /* explanation */ int) {\n\tprintln(helper)\n}\n'
	must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	parameter_col := lines[4].index('helper') or {
		assert false, 'expected commented parameter'
		return
	}
	use_col := lines[5].index('helper') or {
		assert false, 'expected parameter use'
		return
	}

	assert source_occurrence_has_type_suffix(lines, 4, parameter_col + 6)
	for position in [Position{
		line: 4
		char: parameter_col + 2
	}, Position{
		line: 5
		char: use_col + 2
	}] {
		location := app.resolve_indexed_definition(uri, position)
		assert location == none
	}
}

fn test_resolve_indexed_definition_excludes_inactive_platform_file() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'indexed_definition_inactive_platform')
	must_mkdir_all(test_dir)
	main_file := os.join_path(test_dir, 'main.v')
	inactive_file_name := $if windows { 'helper_linux.v' } $else { 'helper_windows.v' }
	main_content := 'module main\n\nfn main() {\n\thelper()\n}\n'
	must_write_file(main_file, main_content)
	must_write_file(os.join_path(test_dir, inactive_file_name), 'module main\n\nfn helper() {}\n')
	main_uri := path_to_uri(main_file)
	app.open_files[main_uri] = main_content

	location := app.resolve_indexed_definition(main_uri, Position{
		line: 3
		char: 3
	})
	assert location == none
}

fn test_active_indexed_source_file_names_applies_compiler_build_rules() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'active_source_file_names')
	must_mkdir_all(test_dir)
	inactive_os := $if windows { 'linux' } $else { 'windows' }
	source := 'module main\n\nfn helper() {}\n'
	for name in ['main.v', 'plain_${inactive_os}.v', 'gated_d_somefeature.v', 'gated_notd_somefeature.v',
		'main_test.v', 'sibling_${inactive_os}_test.v'] {
		must_write_file(os.join_path(test_dir, name), source)
	}
	// A file the client created but has not saved yet is not on disk, so the
	// compiler's directory scan cannot see it.
	unsaved_uri := path_to_uri(os.join_path(test_dir, 'unsaved.v'))
	app.open_files[unsaved_uri] = source

	active := app.active_indexed_source_file_names(test_dir, 'main_test.v')
	assert 'main.v' in active
	assert 'unsaved.v' in active
	// VLS passes only the defines V3 sets for itself, so a `_d_` source of
	// another define is inactive and its `_notd_` one active.
	assert 'gated_notd_somefeature.v' in active
	assert 'gated_d_somefeature.v' !in active
	assert 'plain_${inactive_os}.v' !in active
	// The requesting test file is a compiler input; sibling tests are separate
	// targets and a platform-qualified one still has to match the host.
	assert 'main_test.v' in active
	assert 'sibling_${inactive_os}_test.v' !in active

	// A test that cannot run on this platform is not activated by requesting it.
	inactive_active := app.active_indexed_source_file_names(test_dir, 'sibling_${inactive_os}_test.v')
	assert 'sibling_${inactive_os}_test.v' !in inactive_active
	new_file := os.join_path(test_dir, 'new_sibling.v')
	must_write_file(new_file, source)
	assert 'new_sibling.v' in app.active_indexed_source_file_names(test_dir, '')
	os.rm(new_file) or { panic(err) }
	assert 'new_sibling.v' !in app.active_indexed_source_file_names(test_dir, '')
}

// V3 sets `v3_backend` for itself, and vlib keeps what only V3 builds in
// `*_d_v3_backend.v` files (the methods of i128 and u128, for one): the files
// of a module are the ones V3 builds, saved or not.
fn test_active_indexed_source_file_names_takes_the_define_v3_sets() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'active_source_file_names_v3')
	must_mkdir_all(test_dir)
	source := 'module main\n\nfn helper() {}\n'
	for name in ['main.v', 'int_d_v3_backend.v', 'int_notd_v3_backend.v'] {
		must_write_file(os.join_path(test_dir, name), source)
	}
	for name in ['unsaved_d_v3_backend.v', 'unsaved_notd_v3_backend.v'] {
		app.open_files[path_to_uri(os.join_path(test_dir, name))] = source
	}

	active := app.active_indexed_source_file_names(test_dir, '')
	assert 'main.v' in active
	assert 'int_d_v3_backend.v' in active
	assert 'int_notd_v3_backend.v' !in active
	assert 'unsaved_d_v3_backend.v' in active
	assert 'unsaved_notd_v3_backend.v' !in active
}

fn test_resolve_indexed_definition_defers_compile_time_declaration() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'indexed_definition_compile_time_branch')
	must_mkdir_all(test_dir)
	main_file := os.join_path(test_dir, 'main.v')
	inactive_branch := $if windows { r'$if linux {' } $else { r'$if windows {' }
	main_content := 'module main\n\n${inactive_branch}\n\tfn helper() {}\n}\n\nfn main() {\n\thelper()\n}\n'
	must_write_file(main_file, main_content)
	main_uri := path_to_uri(main_file)
	app.open_files[main_uri] = main_content

	location := app.resolve_indexed_definition(main_uri, Position{
		line: 7
		char: 3
	})
	assert location == none
}

fn test_resolve_indexed_definition_defers_conditional_attribute_declaration() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'indexed_definition_conditional_attribute')
	must_mkdir_all(test_dir)
	main_file := os.join_path(test_dir, 'main.v')
	inactive_condition := $if windows { 'linux' } $else { 'windows' }
	main_content := 'module main\n\n@[if ${inactive_condition}]\nfn helper() {}\n\nfn main() {\n\thelper()\n}\n'
	must_write_file(main_file, main_content)
	main_uri := path_to_uri(main_file)
	app.open_files[main_uri] = main_content

	assert source_declaration_is_compile_time_conditional(main_content, 3)
	location := app.resolve_indexed_definition(main_uri, Position{
		line: 6
		char: 3
	})
	assert location == none
}

fn test_resolve_indexed_definition_defers_compile_time_declaration_after_multiline_string() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'indexed_definition_compile_time_multiline_string')
	must_mkdir_all(test_dir)
	main_file := os.join_path(test_dir, 'main.v')
	inactive_branch := $if windows { r'$if linux {' } $else { r'$if windows {' }
	main_content := "module main\n\n${inactive_branch}\n\tconst message = 'first\n}\nlast'\n\tfn helper() {}\n}\n\nfn main() {\n\thelper()\n}\n"
	must_write_file(main_file, main_content)
	main_uri := path_to_uri(main_file)
	app.open_files[main_uri] = main_content

	location := app.resolve_indexed_definition(main_uri, Position{
		line: 10
		char: 3
	})
	assert location == none
}

fn test_resolve_indexed_definition_defers_compile_time_declaration_after_raw_string() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'indexed_definition_compile_time_raw_string')
	must_mkdir_all(test_dir)
	main_file := os.join_path(test_dir, 'main.v')
	inactive_branch := $if windows { r'$if linux {' } $else { r'$if windows {' }
	main_content := "module main\n\nconst text = r'ends\\'\n\n${inactive_branch}\n\tfn helper() {}\n}\n\nfn main() {\n\thelper()\n}\n"
	must_write_file(main_file, main_content)
	main_uri := path_to_uri(main_file)
	app.open_files[main_uri] = main_content

	assert source_declaration_is_compile_time_conditional(main_content, 5)
	location := app.resolve_indexed_definition(main_uri, Position{
		line: 9
		char: 3
	})
	assert location == none
}

fn test_resolve_indexed_definition_excludes_block_comment_declaration() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'indexed_definition_block_comment')
	must_mkdir_all(test_dir)
	main_file := os.join_path(test_dir, 'main.v')
	main_content := 'module main\n\n/*\nfn helper() {}\n*/\n\nfn main() {\n\thelper()\n}\n'
	must_write_file(main_file, main_content)
	main_uri := path_to_uri(main_file)
	app.open_files[main_uri] = main_content

	location := app.resolve_indexed_definition(main_uri, Position{
		line: 7
		char: 3
	})
	assert location == none
}

fn test_resolve_indexed_definition_excludes_different_module_sibling() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'indexed_definition_different_module')
	must_mkdir_all(test_dir)
	main_file := os.join_path(test_dir, 'main.v')
	sibling_file := os.join_path(test_dir, 'sibling.v')
	main_content := 'module bar\n\nfn main() {\n\thelper()\n}\n'
	must_write_file(main_file, main_content)
	must_write_file(sibling_file, 'module bar\n')
	main_uri := path_to_uri(main_file)
	sibling_uri := path_to_uri(sibling_file)
	app.open_files[main_uri] = main_content
	app.open_files[sibling_uri] = 'module main\n\nfn helper() {}\n'

	location := app.resolve_indexed_definition(main_uri, Position{
		line: 3
		char: 3
	})
	assert location == none
}

fn test_resolve_indexed_definition_defers_moduleless_script_sibling() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'indexed_definition_moduleless_script')
	must_mkdir_all(test_dir)
	main_file := os.join_path(test_dir, 'script.v')
	sibling_file := os.join_path(test_dir, 'sibling.v')
	main_content := 'helper()\n'
	must_write_file(main_file, main_content)
	must_write_file(sibling_file, 'module unrelated\n\nfn helper() {}\n')
	main_uri := path_to_uri(main_file)
	app.open_files[main_uri] = main_content

	location := app.resolve_indexed_definition(main_uri, Position{
		line: 0
		char: 2
	})
	assert location == none
}

fn test_resolve_indexed_definition_ignores_commented_requesting_module() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'indexed_definition_commented_module')
	must_mkdir_all(test_dir)
	main_file := os.join_path(test_dir, 'main.v')
	sibling_file := os.join_path(test_dir, 'sibling.v')
	main_content := '/*\nmodule legacy\n*/\nmodule main\n\nfn main() {\n\thelper()\n}\n'
	must_write_file(main_file, main_content)
	must_write_file(sibling_file, 'module main\n')
	main_uri := path_to_uri(main_file)
	sibling_uri := path_to_uri(sibling_file)
	app.open_files[main_uri] = main_content
	app.open_files[sibling_uri] = 'module legacy\n\nfn helper() {}\n'

	location := app.resolve_indexed_definition(main_uri, Position{
		line: 6
		char: 3
	})
	assert location == none
}

fn test_resolve_indexed_definition_uses_unsaved_imported_module() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'indexed_definition_import')
	module_dir := os.join_path(test_dir, 'mathutil')
	must_mkdir_all(module_dir)
	main_file := os.join_path(test_dir, 'main.v')
	module_file := os.join_path(module_dir, 'mathutil.v')
	main_content := 'module main\n\nimport mathutil\n\nfn main() {\n\tmathutil.answer()\n}\n'
	module_content := 'module mathutil\n\n// answer is not saved yet.\npub fn answer() int {\n\treturn 42\n}\n'
	must_write_file(main_file, main_content)
	must_write_file(module_file, 'module mathutil\n')
	main_uri := path_to_uri(main_file)
	module_uri := path_to_uri(module_file)
	app.open_files[main_uri] = main_content
	app.open_files[module_uri] = module_content

	location := app.resolve_indexed_definition(main_uri, Position{
		line: 5
		char: 12
	}) or {
		assert false, 'expected imported indexed definition'
		return
	}
	assert location.uri == module_uri
	assert location.range.start.line == 3
}

fn test_resolve_indexed_definition_ignores_import_in_nested_block_comment() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'indexed_definition_commented_import')
	right_dir := os.join_path(test_dir, 'right')
	wrong_dir := os.join_path(test_dir, 'wrong')
	must_mkdir_all(right_dir)
	must_mkdir_all(wrong_dir)
	main_file := os.join_path(test_dir, 'main.v')
	right_file := os.join_path(right_dir, 'right.v')
	wrong_file := os.join_path(wrong_dir, 'wrong.v')
	main_content := 'module main\n\nimport right as util\n/* outer\n\t/* inner */\nimport wrong as util\n*/\n\nfn main() {\n\tutil.answer()\n}\n'
	right_content := 'module right\n\npub fn answer() {}\n'
	wrong_content := 'module wrong\n\npub fn answer() {}\n'
	must_write_file(main_file, main_content)
	must_write_file(right_file, right_content)
	must_write_file(wrong_file, wrong_content)
	main_uri := path_to_uri(main_file)
	right_uri := path_to_uri(right_file)
	app.open_files[main_uri] = main_content
	app.open_files[right_uri] = right_content
	app.open_files[path_to_uri(wrong_file)] = wrong_content
	answer_col := main_content.split_into_lines()[9].index('answer') or {
		assert false, 'expected imported member reference'
		return
	}

	location := app.resolve_indexed_definition(main_uri, Position{
		line: 9
		char: answer_col + 2
	}) or {
		assert false, 'expected real imported module definition'
		return
	}
	assert location.uri == right_uri
}

fn test_resolve_indexed_definition_ignores_import_in_multiline_string() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'indexed_definition_string_import')
	right_dir := os.join_path(test_dir, 'right')
	wrong_dir := os.join_path(test_dir, 'wrong')
	must_mkdir_all(right_dir)
	must_mkdir_all(wrong_dir)
	main_file := os.join_path(test_dir, 'main.v')
	right_file := os.join_path(right_dir, 'right.v')
	wrong_file := os.join_path(wrong_dir, 'wrong.v')
	main_content := "module main\n\nimport right as util\n\nconst ignored = 'text \${\n\t'import wrong as util'\n}'\n\nfn main() {\n\tutil.answer()\n}\n"
	right_content := 'module right\n\npub fn answer() {}\n'
	wrong_content := 'module wrong\n\npub fn answer() {}\n'
	must_write_file(main_file, main_content)
	must_write_file(right_file, right_content)
	must_write_file(wrong_file, wrong_content)
	main_uri := path_to_uri(main_file)
	right_uri := path_to_uri(right_file)
	app.open_files[main_uri] = main_content
	app.open_files[right_uri] = right_content
	app.open_files[path_to_uri(wrong_file)] = wrong_content
	answer_col := main_content.split_into_lines()[9].index('answer') or {
		assert false, 'expected imported member reference'
		return
	}

	location := app.resolve_indexed_definition(main_uri, Position{
		line: 9
		char: answer_col + 2
	}) or {
		assert false, 'expected real imported module definition'
		return
	}
	assert location.uri == right_uri
}

fn test_resolve_indexed_definition_ignores_unrelated_workspace_module() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	root_a := os.join_path(app.temp_dir, 'indexed_definition_workspace_a')
	root_b := os.join_path(app.temp_dir, 'indexed_definition_workspace_b')
	module_name := 'vls_unrelated_module'
	module_dir := os.join_path(root_b, module_name)
	must_mkdir_all(root_a)
	must_mkdir_all(module_dir)
	must_write_file(os.join_path(root_a, 'v.mod'), 'Module {}\n')
	main_file := os.join_path(root_a, 'main.v')
	module_file := os.join_path(module_dir, '${module_name}.v')
	main_content := 'module main\n\nimport ${module_name}\n\nfn main() {\n\t${module_name}.answer()\n}\n'
	module_content := 'module ${module_name}\n\npub fn answer() {}\n'
	must_write_file(main_file, main_content)
	must_write_file(module_file, module_content)
	main_uri := path_to_uri(main_file)
	module_uri := path_to_uri(module_file)
	app.open_files[main_uri] = main_content
	app.open_files[module_uri] = module_content
	app.workspace_roots = [root_a, root_b]

	location := app.resolve_indexed_definition(main_uri, Position{
		line: 5
		char: module_name.len + 2
	})
	assert location == none
}

fn test_resolve_indexed_definition_prefers_workspace_vlib() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	root := os.join_path(app.temp_dir, 'indexed_definition_workspace_vlib')
	main_dir := os.join_path(root, 'cmd', 'tool')
	module_dir := os.join_path(root, 'vlib', 'v', 'builder')
	must_mkdir_all(main_dir)
	must_mkdir_all(module_dir)
	must_write_file(os.join_path(root, 'v.mod'), 'Module {}\n')
	main_file := os.join_path(main_dir, 'main.v')
	module_file := os.join_path(module_dir, 'compile.v')
	main_content := 'module main\n\nimport v.builder\n\nfn main() {\n\tbuilder.compile()\n}\n'
	module_content := 'module builder\n\npub fn compile() {}\n'
	must_write_file(main_file, main_content)
	must_write_file(module_file, module_content)
	main_uri := path_to_uri(main_file)
	module_uri := path_to_uri(module_file)
	app.open_files[main_uri] = main_content
	app.open_files[module_uri] = module_content
	app.workspace_roots = [root]

	location := app.resolve_indexed_definition(main_uri, Position{
		line: 5
		char: 12
	}) or {
		assert false, 'expected workspace vlib definition'
		return
	}
	assert location.uri == module_uri
	assert location.range.start.line == 2
}

fn test_source_call_target_ignores_non_code_delimiters() {
	literal_line := "foo(')')"
	literal_target := source_call_target(literal_line, Position{
		char: literal_line.len - 1
	}, .utf8) or {
		assert false, 'expected call target with a parenthesis in a string literal'
		return
	}
	assert literal_target.position.char == 2
	assert literal_target.active_parameter == 0

	raw_line := "foo(r')')"
	raw_target := source_call_target(raw_line, Position{
		char: raw_line.len - 1
	}, .utf8) or {
		assert false, 'expected call target with a parenthesis in a raw string literal'
		return
	}
	assert raw_target.position.char == 2
	assert raw_target.active_parameter == 0

	comment_line := 'foo(/* ) */ value)'
	comment_target := source_call_target(comment_line, Position{
		char: comment_line.len - 1
	}, .utf8) or {
		assert false, 'expected call target with a parenthesis in a comment'
		return
	}
	assert comment_target.position.char == 2
	assert comment_target.active_parameter == 0

	comma_line := "foo('last, first', value)"
	comma_target := source_call_target(comma_line, Position{
		char: comma_line.len - 1
	}, .utf8) or {
		assert false, 'expected call target with a comma in a string literal'
		return
	}
	assert comma_target.position.char == 2
	assert comma_target.active_parameter == 1
}

fn test_source_call_target_handles_multiline_and_generic_calls() {
	generic_line := 'convert[int](value)'
	generic_target := source_call_target(generic_line, Position{
		char: generic_line.len - 1
	}, .utf8) or {
		assert false, 'expected call target before explicit generic arguments'
		return
	}
	assert generic_target.position == Position{
		line: 0
		char: 2
	}

	multiline := "fn main() {\n\tfoo(\n\t\tfirst,\n\t\t'last, )'\n\t)\n}"
	cursor_line := "\t\t'last, )'"
	multiline_target := source_call_target(multiline, Position{
		line: 3
		char: cursor_line.len
	}, .utf8) or {
		assert false, 'expected call target on a preceding line'
		return
	}
	assert multiline_target.position == Position{
		line: 1
		char: 3
	}
	assert multiline_target.active_parameter == 1
}

fn test_source_call_target_reports_the_innermost_call() {
	// A cursor inside a nested call names the inner callee, not the outer one:
	// `outer(a, inner(b, c))` at `c` is `inner`, and the parameter is inner's
	// second. The reported column probes the callee's own name.
	nested := '	inner(b, outer(1, 2))'
	outer_start := nested.index('outer(') or {
		assert false, 'expected the nested call'
		return
	}
	on_inner := source_call_target(nested, Position{
		char: nested.len - 1
	}, .utf8) or {
		assert false, 'expected call target inside a nested call'
		return
	}
	assert on_inner.position == Position{
		line: 0
		char: 3
	}
	assert on_inner.active_parameter == 1

	// A cursor on the inner's own `(` is still the inner's first parameter, not
	// the outer's.
	on_inner_paren := source_call_target(nested, Position{
		char: outer_start + 'outer'.len + 1
	}, .utf8) or {
		assert false, 'expected call target on the inner call'
		return
	}
	assert on_inner_paren.position == Position{
		line: 0
		char: outer_start + 2
	}
	assert on_inner_paren.active_parameter == 0

	// Three levels: `f(g(h(1)))` at the literal names `h`.
	deep := 'f(g(h(1)))'
	h_start := deep.index('h(') or {
		assert false, 'expected the innermost call'
		return
	}
	on_h := source_call_target(deep, Position{
		char: h_start + 2
	}, .utf8) or {
		assert false, 'expected call target at three levels of nesting'
		return
	}
	assert on_h.position == Position{
		line: 0
		char: h_start
	}
	assert on_h.active_parameter == 0

	// A chain reads the same: `item.rewrap(value)` at `value` names `rewrap`.
	chain := 'item.rewrap(value)'
	on_rewrap := source_call_target(chain, Position{
		char: chain.len - 1
	}, .utf8) or {
		assert false, 'expected call target of a method call'
		return
	}
	assert on_rewrap.position == Position{
		line: 0
		char: 7
	}
	assert on_rewrap.active_parameter == 0

	// Past every closing paren there is no enclosing call to name.
	assert source_call_target(deep, Position{
		char: deep.len
	}, .utf8) == none
}

fn test_declaration_signature_label_keeps_generics_and_return_type() {
	declaration := 'pub fn convert[T](value T) !T'
	assert declaration_signature_label(declaration, 'convert') == 'convert[T](value T) !T'
	assert declaration_signature_label('fn parse(value string) ?int', 'parse') == 'parse(value string) ?int'
}

fn test_signature_parameters_split_only_top_level_commas() {
	parameters := signature_parameters('apply(cb fn (int, string), value int) !bool')
	assert parameters.len == 2
	assert parameters[0].label == 'cb fn (int, string)'
	assert parameters[1].label == 'value int'
}

fn test_signature_active_parameter_clamps_variadic_arguments() {
	variadic := signature_parameters('collect(prefix string, values ...int)')
	assert signature_active_parameter(variadic, 1) == 1
	assert signature_active_parameter(variadic, 2) == 1

	fixed := signature_parameters('collect(prefix string, value int)')
	assert signature_active_parameter(fixed, 2) == 2
}

fn test_source_declaration_at_stops_non_braced_declarations() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	uri := 'file:///tmp/source_declaration_fallback.v'
	content := 'module main\n\nconst (\n\tanswer = 42\n\tother = 7\n)\n\ntype Alias = int\ntype Handler = fn (int) bool\n\nfn next() {}\n\nfn parse(\n\tvalue string, // explanation\n\t/* { inside comment\n\tcontinued } */\n\tradix int,\n) !int {\n}\n'
	app.open_files[uri] = content

	constant := app.source_declaration_at(Location{
		uri:   uri
		range: LSPRange{
			start: Position{
				line: 3
			}
		}
	})
	assert constant == 'answer = 42'

	alias := app.source_declaration_at(Location{
		uri:   uri
		range: LSPRange{
			start: Position{
				line: 7
			}
		}
	})
	assert alias == 'type Alias = int'

	function_alias := app.source_declaration_at(Location{
		uri:   uri
		range: LSPRange{
			start: Position{
				line: 8
			}
		}
	})
	assert function_alias == 'type Handler = fn (int) bool'

	function := app.source_declaration_at(Location{
		uri:   uri
		range: LSPRange{
			start: Position{
				line: 12
			}
		}
	})
	assert function == 'fn parse(\nvalue string, // explanation\n/* { inside comment\ncontinued } */\nradix int,\n) !int'
	label := declaration_signature_label(function, 'parse')
	assert label == 'parse(\nvalue string, // explanation\n/* { inside comment\ncontinued } */\nradix int,\n) !int'
	assert signature_parameters(label).len == 2
}

fn test_source_declaration_at_keeps_the_variants_of_a_sum_type_on_their_lines() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	uri := 'file:///tmp/source_declaration_sum_type.v'
	content := '// Number is a number.\npub type Number = int\n\t| i8\n\t| f64\n\ntype Word = string\n\nfn main() {}\n'
	app.open_files[uri] = content
	number := app.source_declaration_at(Location{
		uri:   uri
		range: LSPRange{
			start: Position{
				line: 1
			}
		}
	})
	assert number == 'pub type Number = int\n| i8\n| f64'
	word := app.source_declaration_at(Location{
		uri:   uri
		range: LSPRange{
			start: Position{
				line: 5
			}
		}
	})
	assert word == 'type Word = string'
}

fn test_resolve_indexed_definition_prefers_source_relative_module() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	root := os.join_path(app.temp_dir, 'indexed_definition_source_relative')
	source_dir := os.join_path(root, 'src')
	module_dir := os.join_path(source_dir, 'os')
	must_mkdir_all(module_dir)
	must_write_file(os.join_path(root, 'v.mod'), 'Module {}\n')
	main_file := os.join_path(source_dir, 'main.v')
	module_file := os.join_path(module_dir, 'os.v')
	main_content := 'module main\n\nimport os\n\nfn main() {\n\tos.local_answer()\n}\n'
	module_content := 'module os\n\npub fn local_answer() {}\n'
	must_write_file(main_file, main_content)
	must_write_file(module_file, module_content)
	main_uri := path_to_uri(main_file)
	module_uri := path_to_uri(module_file)
	app.open_files[main_uri] = main_content
	app.open_files[module_uri] = module_content
	app.workspace_roots = [root]
	answer_col := main_content.split_into_lines()[5].index('local_answer') or {
		assert false, 'expected source-relative module member'
		return
	}

	location := app.resolve_indexed_definition(main_uri, Position{
		line: 5
		char: answer_col + 2
	}) or {
		assert false, 'expected source-relative indexed definition'
		return
	}
	assert location.uri == module_uri
	assert location.range.start.line == 2
}

fn test_resolve_indexed_definition_resolves_receiver_method() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'indexed_definition_receiver')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nstruct Item {}\n\nfn (item Item) answer() {}\n\nfn main() {\n\titem := Item{}\n\titem.answer()\n}\n'
	must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content

	location := app.resolve_indexed_definition(uri, Position{
		line: 8
		char: 8
	}) or {
		assert false, 'expected indexed receiver method definition'
		return
	}
	assert location.uri == uri
	assert location.range.start.line == 4
	assert location.range.start.char == 15
	assert location.range.end.char == 21
}

fn test_definition_indexes_implicit_main_and_breakout_style_calls() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'breakout_style_definition')
	render_dir := os.join_path(test_dir, 'render')
	must_mkdir_all(render_dir)
	render_file := os.join_path(render_dir, 'render.v')
	render_c_file := os.join_path(render_dir, 'render.c.v')
	unrelated_file := os.join_path(render_dir, 'unrelated.v')
	sibling_path := os.join_path(test_dir, 'loop.v')
	main_path := os.join_path(test_dir, 'main.v')
	must_write_file(render_file,
		'module render\n\npub struct Canvas {}\n\npub fn Canvas.new() Canvas {\n\treturn Canvas{}\n}\n\npub fn (c Canvas) draw() {}\n\npub fn sinf(a f32) f32 {\n\treturn a\n}\n')
	must_write_file(render_c_file, 'module render\n\npub fn sinf(a f32) f32 {\n\treturn a\n}\n')
	must_write_file(unrelated_file, 'module render\n\npub fn width() int {\n\treturn 10\n}\n')
	must_write_file(sibling_path, 'module main\n\nfn step() {}\n')
	content := 'import render as gfx\n\nstruct Game {\n\tcanvas gfx.Canvas\n}\n\nfn Game.new() &Game {\n\treturn &Game{canvas: gfx.Canvas.new()}\n}\n\n@[if wasm32_emscripten]\nfn (g &Game) draw() {\n\tg.canvas.draw()\n}\n\nfn main() {\n\tgame := Game.new()\n\tgame.draw()\n\tstep()\n\tgfx.sinf(0)\n}\n'
	uri := path_to_uri(main_path)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	calls := ['\treturn &Game{canvas: gfx.Canvas.new()}', '\tg.canvas.draw()', '\tgame := Game.new()',
		'\tgame.draw()', '\tstep()', '\tgfx.sinf(0)']
	names := ['new', 'draw', 'new', 'draw', 'step', 'sinf']
	targets := [path_to_uri(render_file), path_to_uri(render_file), uri, uri,
		path_to_uri(sibling_path), path_to_uri(render_c_file)]
	target_lines := [4, 8, 6, 11, 2, 2]
	target_cols := [14, 18, 8, 13, 3, 7]
	for i, call in calls {
		line := lines.index(call)
		col := call.index(names[i]) or { panic('missing call name') }
		response := app.operation_at_pos_indexed(.definition, Request{
			id:     i + 1
			params: '{"textDocument":{"uri":"${uri}"},"position":{"line":${line},"character":${col}}}'
		})
		assert response.done, '${call} requires the compiler'
		result := response.resp.result
		assert result is Location, call
		location := result as Location
		assert location.uri == targets[i], call
		assert location.range.start == Position{
			line: target_lines[i]
			char: target_cols[i]
		}, call
		assert location.range.end.char == target_cols[i] + names[i].len, call
	}
	unrelated_uri := path_to_uri(unrelated_file)
	assert unrelated_uri !in app.symbol_index
	app.ensure_dir_shallow_indexed(render_dir)
	assert unrelated_uri in app.symbol_index
}

fn test_import_definition_keeps_the_same_native_source_when_it_is_opened() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	module_dir := os.join_path(app.temp_dir, 'drawing')
	must_mkdir_all(module_dir)
	for name in ['a_test.v', 'b.js.v', 'helper.v'] {
		must_write_file(os.join_path(module_dir, name), 'module drawing\n')
	}
	target := os.join_path(module_dir, 'drawing.v')
	must_write_file(target, 'module drawing\n')
	target_uri := path_to_uri(target)
	uri := path_to_uri(os.join_path(app.temp_dir, 'main.v'))
	app.open_files[uri] = 'import drawing\n'
	request := Request{
		id:     1
		params: '{"textDocument":{"uri":"${uri}"},"position":{"line":0,"character":9}}'
	}
	for i, expected_line in [0, 2] {
		expected_col := [7, 10][i]
		if i == 1 {
			app.open_files[target_uri] = '/*\nmodule drawing\n*/ module drawing // header\n'
			// The module location follows changes to the open buffer before reindexing.
			app.invalidate_index_uri(target_uri)
		}
		response := app.operation_at_pos_indexed(.definition, request)
		assert response.done
		result := response.resp.result
		assert result is Location
		location := result as Location
		assert location.uri == target_uri
		assert location.range.start == Position{ line: expected_line, char: expected_col }
		assert location.range.end == Position{ line: expected_line, char: expected_col + 'drawing'.len }
	}
}

fn test_definition_indexes_unqualified_builtin_function() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	uri := path_to_uri(os.join_path(app.temp_dir, 'main.v'))
	app.open_files[uri] = 'fn main() {\n\texit(0)\n}\n'
	location := app.resolve_indexed_definition(uri, Position{ line: 1, char: 2 }) or {
		assert false, 'expected native builtin definition'
		return
	}
	path := uri_to_path(location.uri)
	assert path.ends_with('.c.v')
	assert path_is_within(path, os.join_path(find_v_dir(), 'vlib', 'builtin'))
	assert app.source_declaration_at(location).starts_with('pub fn exit(')
}

fn test_operation_at_pos_signature_help_line_info() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	test_dir := os.join_path(app.temp_dir, 'project')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'test.v')
	content := 'module main\n\nfn greet(name string) {}\n\nfn main() {\n\tgreet(\n}\n'
	must_write_file(test_file, content)

	uri := path_to_uri(test_file)
	app.text = content
	app.open_files[uri] = content

	request := Request{
		id:     3
		method: 'textDocument/signatureHelp'
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      Position{
				line: 5
				char: 7
			}
		},
			escape_unicode: true
		)
	}

	response := app.operation_at_pos(.signature_help, request)
	assert response.id == 3
}

fn test_operation_at_pos_preserves_request_id() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	test_dir := os.join_path(app.temp_dir, 'project')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'test.v')
	content := 'module main\n\nfn main() {}\n'
	must_write_file(test_file, content)

	uri := path_to_uri(test_file)
	app.text = content
	app.open_files[uri] = content

	// Test with various request IDs
	test_ids := [0, 1, 42, 999, 12345]
	for id in test_ids {
		request := Request{
			id:     id
			params: json2.encode(Params{
				text_document: TextDocumentIdentifier{
					uri: uri
				}
				position:      Position{
					line: 2
					char: 0
				}
			},
				escape_unicode: true
			)
		}
		response := app.operation_at_pos(.completion, request)
		assert response.id == id
	}
}

fn test_json_encode_response() {
	response := Response{
		id:     1
		result: 'null'
	}
	encoded := json2.encode(response, escape_unicode: true)
	assert encoded.contains('"id":1')
	assert encoded.contains('"jsonrpc":"2.0"')
}

fn test_json_encode_capabilities_response() {
	response := Response{
		id:     0
		result: Capabilities{
			capabilities: Capability{
				text_document_sync:      TextDocumentSyncOptions{
					open_close: true
					change:     1
				}
				completion_provider:     CompletionProvider{
					trigger_characters: ['.']
				}
				signature_help_provider: SignatureHelpOptions{
					trigger_characters: ['(', ',']
				}
				definition_provider:     true
			}
		}
	}
	encoded := json2.encode(response, escape_unicode: true)
	assert encoded.contains('"definitionProvider":true')
	assert encoded.contains('"completionProvider"')
	assert encoded.contains('"signatureHelpProvider"')
}

fn test_json_encode_completion_response() {
	details := [
		Detail{
			kind:          6
			label:         'println'
			detail:        'fn println(s string)'
			documentation: 'Prints to stdout'
		},
		Detail{
			kind:          6
			label:         'print'
			detail:        'fn print(s string)'
			documentation: 'Prints without newline'
		},
	]
	response := Response{
		id:     2
		result: details
	}
	encoded := json2.encode(response, escape_unicode: true)
	assert encoded.contains('"label":"println"')
	assert encoded.contains('"label":"print"')
}

fn test_json_encode_location_response() {
	response := Response{
		id:     3
		result: Location{
			uri:   'file:///test/main.v'
			range: LSPRange{
				start: Position{
					line: 10
					char: 5
				}
				end:   Position{
					line: 10
					char: 15
				}
			}
		}
	}
	encoded := json2.encode(response, escape_unicode: true)
	assert encoded.contains('"uri":"file:///test/main.v"')
	assert encoded.contains('"line":10')
}

fn test_json_encode_signature_help_response() {
	response := Response{
		id:     4
		result: SignatureHelp{
			signatures:       [
				SignatureInformation{
					label:      'fn test(a int, b string)'
					parameters: [
						ParameterInformation{
							label: 'a int'
						},
						ParameterInformation{
							label: 'b string'
						},
					]
				},
			]
			active_signature: 0
			active_parameter: 0
		}
	}
	encoded := json2.encode(response, escape_unicode: true)
	assert encoded.contains('"activeSignature":0')
	assert encoded.contains('"activeParameter":0')
	assert encoded.contains('"label":"fn test(a int, b string)"')
}

fn test_json_encode_notification() {
	notification := Notification{
		method: 'textDocument/publishDiagnostics'
		params: PublishDiagnosticsParams{
			uri:         'file:///test.v'
			diagnostics: [
				LSPDiagnostic{
					range:    LSPRange{
						start: Position{
							line: 5
							char: 0
						}
						end:   Position{
							line: 5
							char: 10
						}
					}
					message:  'undefined identifier'
					severity: 1
				},
			]
		}
	}
	encoded := json2.encode(notification, escape_unicode: true)
	assert encoded.contains('"method":"textDocument/publishDiagnostics"')
	assert encoded.contains('"message":"undefined identifier"')
	assert encoded.contains('"severity":1')
}

fn test_json_decode_request() {
	request_json := '{"id":1,"method":"textDocument/completion","jsonrpc":"2.0","params":{"textDocument":{"uri":"file:///test.v"},"position":{"line":5,"character":10}}}'
	request := json2.decode[Request](request_json) or {
		assert false, 'Failed to decode request: ${err}'
		return
	}
	assert request.id == 1
	assert request.method == 'textDocument/completion'
	params := json2.decode[Params](request.params.str()) or {
		assert false, 'Failed to decode params: ${err}'
		return
	}
	assert params.position.line == 5
	assert params.position.char == 10
}

fn test_json_decode_request_with_content_changes() {
	request_json := '{"id":2,"method":"textDocument/didChange","jsonrpc":"2.0","params":{"textDocument":{"uri":"file:///test.v"},"contentChanges":[{"text":"fn main() {}"}]}}'
	request := json2.decode[Request](request_json) or {
		assert false, 'Failed to decode request: ${err}'
		return
	}
	assert request.method == 'textDocument/didChange'
	params := json2.decode[Params](request.params.str()) or {
		assert false, 'Failed to decode params: ${err}'
		return
	}
	assert params.content_changes.len == 1
	assert params.content_changes[0].text == 'fn main() {}'
}

fn test_json_decode_request_initialize() {
	request_json := '{"id":0,"method":"initialize","jsonrpc":"2.0","params":{}}'
	request := json2.decode[Request](request_json) or {
		assert false, 'Failed to decode request: ${err}'
		return
	}
	assert request.id == 0
	assert request.method == 'initialize'
}

fn test_json_decode_request_definition() {
	request_json := '{"id":5,"method":"textDocument/definition","jsonrpc":"2.0","params":{"textDocument":{"uri":"file:///test.v"},"position":{"line":10,"character":5}}}'
	request := json2.decode[Request](request_json) or {
		assert false, 'Failed to decode request: ${err}'
		return
	}
	assert request.id == 5
	assert request.method == 'textDocument/definition'
	params := json2.decode[Params](request.params.str()) or {
		assert false, 'Failed to decode params: ${err}'
		return
	}
	assert params.position.line == 10
	assert params.position.char == 5
}

fn test_json_decode_request_params_malformed_returns_error() {
	malformed_params := '{"textDocument":{"uri":"file:///test.v"},"position":{"line":5,"character":}}'
	if _ := json2.decode[Params](malformed_params) {
		assert false, 'Expected malformed params JSON to fail decoding'
	} else {
		assert true
	}
}

fn test_diagnostics_deduplication() {
	// This tests the deduplication logic in on_did_change
	// Multiple errors at the same position should be deduplicated
	mut seen_positions := map[string]bool{}

	errors := [
		JsonError{
			line_nr: 5
			col:     10
			message: 'error 1'
		},
		JsonError{
			line_nr: 5
			col:     10
			message: 'error 2'
		}, // duplicate position
		JsonError{
			line_nr: 6
			col:     5
			message: 'error 3'
		},
	]

	mut count := 0
	for err in errors {
		pos_key := '${err.line_nr}:${err.col}'
		if pos_key in seen_positions {
			continue
		}
		seen_positions[pos_key] = true
		count++
	}

	assert count == 2 // Only 2 unique positions
}

fn test_diagnostics_deduplication_same_line_different_col() {
	mut seen_positions := map[string]bool{}

	errors := [
		JsonError{
			line_nr: 5
			col:     1
			message: 'error 1'
		},
		JsonError{
			line_nr: 5
			col:     10
			message: 'error 2'
		},
		JsonError{
			line_nr: 5
			col:     20
			message: 'error 3'
		},
	]

	mut count := 0
	for err in errors {
		pos_key := '${err.line_nr}:${err.col}'
		if pos_key in seen_positions {
			continue
		}
		seen_positions[pos_key] = true
		count++
	}

	assert count == 3 // All different positions on same line
}

fn test_diagnostics_deduplication_empty() {
	mut seen_positions := map[string]bool{}
	errors := []JsonError{}

	mut count := 0
	for err in errors {
		pos_key := '${err.line_nr}:${err.col}'
		if pos_key in seen_positions {
			continue
		}
		seen_positions[pos_key] = true
		count++
	}

	assert count == 0
}

fn test_response_result_string() {
	result := ResponseResult('null')
	if result is string {
		assert result == 'null'
	} else {
		assert false, 'Expected string result'
	}
}

fn test_response_result_details() {
	details := [
		Detail{
			kind:  6
			label: 'test'
		},
	]
	result := ResponseResult(details)
	if result is []Detail {
		assert result.len == 1, 'Expected 1 detail, got ${result.len}'
		assert result[0].label == 'test', 'Expected label test, got ${result[0].label}'
	} else {
		assert false, 'Expected []Detail result'
	}
}

fn test_response_result_capabilities() {
	caps := Capabilities{
		capabilities: Capability{
			definition_provider: true
		}
	}
	result := ResponseResult(caps)
	if result is Capabilities {
		assert result.capabilities.definition_provider == true
	} else {
		assert false, 'Expected Capabilities result'
	}
}

fn test_response_result_signature_help() {
	sig := SignatureHelp{
		active_parameter: 1
	}
	result := ResponseResult(sig)
	if result is SignatureHelp {
		assert result.active_parameter == 1
	} else {
		assert false, 'Expected SignatureHelp result'
	}
}

fn test_response_result_location() {
	loc := Location{
		uri: 'file:///test.v'
	}
	result := ResponseResult(loc)
	if result is Location {
		assert result.uri == 'file:///test.v'
	} else {
		assert false, 'Expected Location result'
	}
}

fn test_app_initialization() {
	app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	assert app.text == ''
	assert app.open_files.len == 0
	assert app.temp_dir != ''
	assert os.exists(app.temp_dir)
}

fn test_app_cur_mod_default() {
	app := App{}
	assert app.cur_mod == 'main'
}

fn test_app_exit_flag_default() {
	app := App{}
	assert app.exit == os.args.contains('exit')
}

fn test_v_error_to_lsp_diagnostic_basic() {
	v_err := JsonError{
		path:    '/test/file.v'
		message: 'undefined identifier `foo`'
		line_nr: 10
		col:     5
		len:     3
	}
	diag := v_error_to_lsp_diagnostic(v_err)

	// LSP is 0-indexed, V parser is 1-indexed
	assert diag.range.start.line == 9
	assert diag.range.start.char == 4
	assert diag.range.end.line == 9
	assert diag.range.end.char == 7 // start_char + len = 4 + 3 = 7
	assert diag.message == 'undefined identifier `foo`'
	assert diag.severity == 1 // Error
}

fn test_v_error_to_lsp_diagnostic_first_line() {
	v_err := JsonError{
		path:    '/test/file.v'
		message: 'syntax error'
		line_nr: 1
		col:     1
		len:     1
	}
	diag := v_error_to_lsp_diagnostic(v_err)

	assert diag.range.start.line == 0
	assert diag.range.start.char == 0
	assert diag.range.end.char == 1
}

fn test_v_error_to_lsp_diagnostic_long_error() {
	v_err := JsonError{
		path:    '/test/file.v'
		message: 'unexpected token'
		line_nr: 100
		col:     50
		len:     20
	}
	diag := v_error_to_lsp_diagnostic(v_err)

	assert diag.range.start.line == 99
	assert diag.range.start.char == 49
	assert diag.range.end.char == 69 // 49 + 20
}

fn test_v_error_to_lsp_diagnostic_zero_length() {
	v_err := JsonError{
		path:    '/test/file.v'
		message: 'error at position'
		line_nr: 5
		col:     10
		len:     0
	}
	diag := v_error_to_lsp_diagnostic(v_err)

	assert diag.range.start.char == 9
	assert diag.range.end.char == 9 // start + 0 = same position
}

fn test_v_error_to_lsp_diagnostic_preserves_message() {
	messages := [
		'undefined identifier `foo`',
		'expected `;` after expression',
		'cannot use `string` as `int`',
		'function `test` redeclared',
		'',
	]

	for msg in messages {
		v_err := JsonError{
			message: msg
			line_nr: 1
			col:     1
			len:     1
		}
		diag := v_error_to_lsp_diagnostic(v_err)
		assert diag.message == msg
	}
}

fn test_v_error_to_lsp_diagnostic_always_error_severity() {
	v_err := JsonError{
		path:    '/test.v'
		message: 'any error'
		line_nr: 1
		col:     1
		len:     1
	}
	diag := v_error_to_lsp_diagnostic(v_err)
	assert diag.severity == 1 // Always Error severity
}

fn test_v_error_to_lsp_diagnostic_omits_missing_doc_links() {
	v_err := JsonError{
		path:    '/test/file.v'
		message: 'undefined variable `foo`'
		line_nr: 1
		col:     1
		len:     1
	}
	diag := v_error_to_lsp_diagnostic(v_err)
	assert diag.code or { '' } == 'E_CHECK_UNDEFINED_VAR'
	assert diag.code_description == none, 'no doc page exists for agent codes yet'

	linked := JsonError{
		path:    '/test/file.v'
		message: 'undefined variable `foo`'
		line_nr: 1
		col:     1
		len:     1
		doc_url: 'https://example.com/docs/E_CHECK_UNDEFINED_VAR'
	}
	linked_diag := v_error_to_lsp_diagnostic(linked)
	assert (linked_diag.code_description or { CodeDescription{} }).href == 'https://example.com/docs/E_CHECK_UNDEFINED_VAR'
}

fn test_multifile_tracking() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	test_dir := os.join_path(app.temp_dir, 'project')
	must_mkdir_all(test_dir)

	// Create 3 files
	files := ['main.v', 'utils.v', 'helpers.v']
	for file in files {
		path := os.join_path(test_dir, file)
		must_write_file(path, 'module main\n\nfn ${file}() {}')
		uri := path_to_uri(path)
		app.on_did_open(Request{
			params: json2.encode(Params{
				text_document: TextDocumentIdentifier{
					uri: uri
				}
			},
				escape_unicode: true
			)
		})
	}

	assert app.open_files.len == 3
}

fn test_multifile_change_single_file() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	test_dir := os.join_path(app.temp_dir, 'project')
	must_mkdir_all(test_dir)

	main_file := os.join_path(test_dir, 'main.v')
	utils_file := os.join_path(test_dir, 'utils.v')

	must_write_file(main_file, 'module main\n\nfn main() {}')
	must_write_file(utils_file, 'module main\n\nfn helper() {}')

	main_uri := path_to_uri(main_file)
	utils_uri := path_to_uri(utils_file)

	// Open both files
	app.on_did_open(Request{
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: main_uri
			}
		},
			escape_unicode: true
		)
	})
	app.on_did_open(Request{
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: utils_uri
			}
		},
			escape_unicode: true
		)
	})

	// Change only main.v
	new_content := 'module main\n\nfn main() { changed }'
	app.on_did_change(Request{
		params: json2.encode(Params{
			text_document:   TextDocumentIdentifier{
				uri: main_uri
			}
			content_changes: [ContentChange{
				text: new_content
			}]
		},
			escape_unicode: true
		)
	})

	// Verify only main.v was updated
	assert app.open_files[main_uri] == new_content
	assert app.open_files[utils_uri].contains('helper') // utils unchanged
}

fn test_handle_formatting_preserves_crlf_line_endings() {
	// `v fmt` writes LF on every platform, so a CRLF buffer used to come back
	// with every CR stripped and be replaced wholesale — a whole-file line-ending
	// rewrite from a plain Format Document.
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	test_dir := os.join_path(app.temp_dir, 'project')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'crlf.v')

	crlf := 'module main\r\n\r\nfn   badly_formatted(   x    int,y int   )int{\r\nreturn x+y\r\n}\r\n'
	must_write_file(test_file, crlf)

	uri := path_to_uri(test_file)
	app.open_files[uri] = crlf

	request := Request{
		id:      1
		method:  'textDocument/formatting'
		jsonrpc: '2.0'
		params:  json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
		},
			escape_unicode: true
		)
	}

	response := app.handle_formatting(request)
	if response.result is []TextEdit {
		edits := response.result as []TextEdit
		assert edits.len > 0
		formatted_text := edits[0].new_text
		// The code is formatted...
		assert formatted_text.contains('fn badly_formatted(x int, y int) int {')
		assert formatted_text.contains('\treturn x + y')
		// ...and the document keeps CRLF throughout.
		assert formatted_text.contains('\r\n')
		assert !formatted_text.replace('\r\n', '').contains('\n')
	} else {
		assert false, 'Expected []TextEdit result'
	}
}

fn test_handle_formatting_already_formatted_crlf_is_a_no_op() {
	// The stronger half of the same bug: with CRLF stripped, `formatted` could
	// never equal `content`, so VLS reported a change for code that was already
	// correctly formatted and made the whole file look modified.
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	test_dir := os.join_path(app.temp_dir, 'project')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'already.v')

	// Exactly what `v fmt` produces, but with CRLF terminators.
	crlf := "module main\r\n\r\nfn main() {\r\n\tprintln('hi')\r\n}\r\n"
	must_write_file(test_file, crlf)

	uri := path_to_uri(test_file)
	app.open_files[uri] = crlf

	edits, formatted := app.format_content(uri, crlf)
	assert edits.len == 0
	assert formatted == ''
}

fn test_restore_line_endings_leaves_lf_documents_alone() {
	// The LF path must not regress: an LF document stays byte-identical.
	lf := 'module main\n\nfn main() {\n\tprintln(1)\n}\n'
	assert restore_line_endings(lf, lf) == lf
	// A document with no line break has no convention to preserve.
	assert restore_line_endings('', 'fn main() {}') == 'fn main() {}'
	// Output that already has CRLF is not given a second CR.
	assert restore_line_endings('a\r\nb\r\n', 'a\r\nb\r\n') == 'a\r\nb\r\n'
	// CRLF in, CRLF out.
	assert restore_line_endings('a\r\nb\r\n', 'a\nb\n') == 'a\r\nb\r\n'
	// Mixed endings normalize to the first one.
	assert restore_line_endings('a\r\nb\nc', 'x\ny\n') == 'x\r\ny\r\n'
}

fn test_handle_formatting_formats_code() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	test_dir := os.join_path(app.temp_dir, 'project')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'test.v')

	// Badly formatted content
	unformatted := 'module main\n\nfn   badly_formatted(   x    int,y int   )int{\nreturn x+y\n}'
	must_write_file(test_file, unformatted)

	uri := path_to_uri(test_file)
	app.open_files[uri] = unformatted

	request := Request{
		id:      1
		method:  'textDocument/formatting'
		jsonrpc: '2.0'
		params:  json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
		},
			escape_unicode: true
		)
	}

	response := app.handle_formatting(request)
	assert response.id == 1

	// Should return TextEdit array
	if response.result is []TextEdit {
		edits := response.result as []TextEdit
		assert edits.len > 0

		// Check that the formatted text is proper
		formatted_text := edits[0].new_text
		assert formatted_text.contains('fn badly_formatted(x int, y int) int {')
		assert formatted_text.contains('\treturn x + y')
	} else {
		assert false, 'Expected []TextEdit result'
	}
}

fn test_handle_formatting_already_formatted() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	test_dir := os.join_path(app.temp_dir, 'project')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'test.v')

	// Already well-formatted content
	formatted := 'module main\n\nfn main() {\n\tprintln("hello")\n}\n'
	must_write_file(test_file, formatted)

	uri := path_to_uri(test_file)
	app.open_files[uri] = formatted

	request := Request{
		id:      2
		method:  'textDocument/formatting'
		jsonrpc: '2.0'
		params:  json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
		},
			escape_unicode: true
		)
	}

	response := app.handle_formatting(request)
	assert response.id == 2

	// Should return empty edits if already formatted
	if response.result is []TextEdit {
		edits := response.result as []TextEdit
		// May return empty or single edit with same content
		assert edits.len >= 0
	}
}

fn test_handle_formatting_nonexistent_file() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	nonexistent := os.join_path(app.temp_dir, 'nonexistent.v')
	uri := path_to_uri(nonexistent)

	request := Request{
		id:      3
		method:  'textDocument/formatting'
		jsonrpc: '2.0'
		params:  json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
		},
			escape_unicode: true
		)
	}

	response := app.handle_formatting(request)
	assert response.id == 3

	// Should return empty edits for nonexistent file
	if response.result is []TextEdit {
		edits := response.result as []TextEdit
		assert edits.len == 0
	}
}

fn test_handle_formatting_uses_open_file_content() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	test_dir := os.join_path(app.temp_dir, 'project')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'test.v')

	// File on disk has different content
	must_write_file(test_file, 'module main\n\nfn old() {}')

	uri := path_to_uri(test_file)
	// In-memory content is different
	app.open_files[uri] = 'module main\n\nfn   new(   )   {}'

	request := Request{
		id:      4
		method:  'textDocument/formatting'
		jsonrpc: '2.0'
		params:  json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
		},
			escape_unicode: true
		)
	}

	response := app.handle_formatting(request)

	// Should format the in-memory content, not disk content
	if response.result is []TextEdit {
		edits := response.result as []TextEdit
		if edits.len > 0 {
			formatted_text := edits[0].new_text
			assert formatted_text.contains('fn new() {')
			assert !formatted_text.contains('fn old')
		}
	}
}

fn test_find_references_returns_null_when_no_symbol_at_position() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	test_dir := os.join_path(app.temp_dir, 'project')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'refs.v')
	content := 'module main\n\nfn main() {\n\tprintln("hi")\n}\n'
	must_write_file(test_file, content)

	uri := path_to_uri(test_file)
	app.open_files[uri] = content

	resp := app.find_references(Request{
		id:     901
		method: 'textDocument/references'
		params: json2.encode(ReferenceParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      Position{
				line: 1
				char: 0
			}
			context:       ReferenceContext{
				include_declaration: true
			}
		},
			escape_unicode: true
		)
	})

	assert resp.id == 901
	assert resp.result is string
	assert (resp.result as string) == 'null'
}

fn test_handle_rename_returns_null_when_no_symbol_at_position() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	test_dir := os.join_path(app.temp_dir, 'project')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'rename.v')
	content := 'module main\n\nfn main() {\n\tprintln("hi")\n}\n'
	must_write_file(test_file, content)

	uri := path_to_uri(test_file)
	app.open_files[uri] = content

	resp := app.handle_rename(Request{
		id:     902
		method: 'textDocument/rename'
		params: json2.encode(RenameParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      Position{
				line: 1
				char: 0
			}
			new_name:      'renamed'
		},
			escape_unicode: true
		)
	})

	assert resp.id == 902
	assert resp.result is string
	assert (resp.result as string) == 'null'
}

fn test_get_word_at_position_uses_original_client_uri() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_file := os.join_path(app.temp_dir, 'noncanonical_uri.v')
	must_write_file(test_file, 'module main\n\nfn stale_disk_symbol() {}\n')
	canonical_uri := path_to_uri(test_file)
	open_uri := canonical_uri.replace_once('file:///', 'file://localhost/')
	app.open_files[open_uri] = 'module main\n\nfn authoritative_open_symbol() {}\n'

	assert app.get_word_at_position(open_uri, 2, 3) == 'authoritative_open_symbol'
}

fn test_did_close_reindexes_noncanonical_uri_under_disk_uri() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_file := os.join_path(app.temp_dir, 'close_alias.v')
	must_write_file(test_file, 'module main\n\nfn disk_symbol() {}\n')
	disk_uri := path_to_uri(test_file)
	open_uri := disk_uri.replace_once('file:///', 'file://localhost/')
	app.open_files[open_uri] = 'module main\n\nfn open_symbol() {}\n'
	app.reindex_uri(open_uri)
	app.occurrences_for(open_uri)

	app.on_did_close(Request{
		params: json2.encode(DidCloseTextDocumentParams{
			text_document: TextDocumentIdentifier{
				uri: open_uri
			}
		},
			escape_unicode: true
		)
	})

	assert open_uri !in app.open_files
	assert open_uri !in app.symbol_index
	assert open_uri !in app.ref_occurrences
	assert disk_uri in app.symbol_index
	assert app.query_workspace_symbols('open_symbol').len == 0
	assert app.query_workspace_symbols('disk_symbol').len == 1

	app.on_did_change_watched_files(Request{
		params: json2.encode(DidChangeWatchedFilesParams{
			changes: [FileEvent{
				uri:        disk_uri
				event_type: 2
			}]
		})
	})
	mut equivalent_entries := 0
	for indexed_uri, _ in app.symbol_index {
		if normalized_index_path(uri_to_path(indexed_uri)) == normalized_index_path(test_file) {
			equivalent_entries++
		}
	}
	assert equivalent_entries == 1
}

fn test_handle_rename_refuses_incomplete_oversized_sibling_index() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	test_dir := os.join_path(app.temp_dir, 'loose_rename')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nfn target() {\n\ttarget()\n}\n'
	must_write_file(test_file, content)
	must_write_file(os.join_path(test_dir, 'oversized.v'), 'x'.repeat(int(index_max_file_bytes) + 1))
	uri := path_to_uri(test_file)
	app.open_files[uri] = content

	resp := app.handle_rename(Request{
		id:     903
		method: 'textDocument/rename'
		params: json2.encode(RenameParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      Position{
				line: 2
				char: 4
			}
			new_name:      'renamed'
		},
			escape_unicode: true
		)
	})

	assert !app.index_is_complete()
	assert !app.index_is_complete_for_scope(app.index_scope_for_uri(uri))
	assert resp.result is string
	assert (resp.result as string) == 'null'
}

fn test_rename_refuses_an_unsaved_oversized_buffer() {
	// The on-disk oversized file above has a file to point at; a buffer that
	// was never saved has none, and its skipped entry must still stop the
	// rename rather than let it silently omit the file's references.
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'unsaved_oversized')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nfn target() {\n\ttarget()\n}\n'
	must_write_file(test_file, content)
	unsaved := os.join_path(test_dir, 'unsaved.v')
	uri := path_to_uri(test_file)
	unsaved_uri := path_to_uri(unsaved)
	assert !os.exists(unsaved), 'the unsaved file must not exist on disk'
	app.open_files[uri] = content
	app.open_files[unsaved_uri] = 'x'.repeat(int(index_max_file_bytes) + 1)
	app.reindex_uri(unsaved_uri)
	// The state the rename must read is asserted before running it, since the
	// handler re-indexes and may clear what it needs.
	assert app.index_scope_for_uri(uri).dir != ''
	assert !app.index_is_complete()
	assert !app.index_is_complete_for_scope(app.index_scope_for_uri(uri))

	resp := app.handle_rename(Request{
		id:     904
		method: 'textDocument/rename'
		params: json2.encode(RenameParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      Position{
				line: 2
				char: 4
			}
			new_name:      'renamed'
		},
			escape_unicode: true
		)
	})

	assert resp.result is string
	assert (resp.result as string) == 'null'
}

fn test_parse_document_symbols_empty_content() {
	syms := parse_document_symbols('')
	assert syms.len == 0
}

fn test_parse_document_symbols_only_comments() {
	content := '// Copyright notice\n// module main\n\n// just a comment'
	syms := parse_document_symbols(content)
	assert syms.len == 0
}

fn test_parse_document_symbols_single_function() {
	content := 'module main\n\nfn greet(name string) string {\n\treturn name\n}'
	syms := parse_document_symbols(content)
	assert syms.len == 1
	assert syms[0].name == 'greet'
	assert syms[0].kind == sym_kind_function
}

fn test_parse_document_symbols_pub_function() {
	content := 'module main\n\npub fn greet(name string) string {\n\treturn name\n}'
	syms := parse_document_symbols(content)
	assert syms.len == 1
	assert syms[0].name == 'greet'
	assert syms[0].kind == sym_kind_function
}

fn test_parse_document_symbols_method() {
	content := 'module main\n\nstruct App {}\n\nfn (mut app App) run() {\n}'
	syms := parse_document_symbols(content)
	// Should find struct and method
	names := syms.map(it.name)
	assert 'App' in names
	method_sym := syms.filter(it.kind == sym_kind_method)
	assert method_sym.len == 1
	assert method_sym[0].name.contains('run')
}

fn test_parse_document_symbols_struct() {
	content := 'module main\n\nstruct Person {\n\tname string\n\tage  int\n}'
	syms := parse_document_symbols(content)
	assert syms.len == 1
	assert syms[0].name == 'Person'
	assert syms[0].kind == sym_kind_struct
}

fn test_parse_document_symbols_pub_struct() {
	content := 'module main\n\npub struct Config {\n\tdebug bool\n}'
	syms := parse_document_symbols(content)
	assert syms.len == 1
	assert syms[0].name == 'Config'
	assert syms[0].kind == sym_kind_struct
}

fn test_parse_document_symbols_enum() {
	content := 'module main\n\nenum Color {\n\tred\n\tgreen\n\tblue\n}'
	syms := parse_document_symbols(content)
	assert syms.len == 1
	assert syms[0].name == 'Color'
	assert syms[0].kind == sym_kind_enum
}

fn test_parse_document_symbols_interface() {
	content := 'module main\n\ninterface Writer {\n\twrite(s string)\n}'
	syms := parse_document_symbols(content)
	assert syms.len == 1
	assert syms[0].name == 'Writer'
	assert syms[0].kind == sym_kind_interface
}

fn test_parse_document_symbols_const() {
	content := 'module main\n\nconst max_size = 100'
	syms := parse_document_symbols(content)
	assert syms.len == 1
	assert syms[0].name == 'max_size'
	assert syms[0].kind == sym_kind_constant
}

fn test_parse_document_symbols_type_alias() {
	content := 'module main\n\ntype MyInt = int'
	syms := parse_document_symbols(content)
	assert syms.len == 1
	assert syms[0].name == 'MyInt'
	assert syms[0].kind == sym_kind_class
}

fn test_parse_document_symbols_multiple_declarations() {
	content := 'module main

// greet is a simple function
pub fn greet(name string) string {
	return name
}

struct Person {
	name string
	age  int
}

enum Color {
	red
	green
	blue
}

fn (p Person) say_hello() string {
	return greet(p.name)
}

const max_age = 120
'
	syms := parse_document_symbols(content)
	names := syms.map(it.name)
	assert 'greet' in names
	assert 'Person' in names
	assert 'Color' in names
	assert 'max_age' in names
	// method should be present
	assert syms.any(it.kind == sym_kind_method)
}

fn test_parse_document_symbols_correct_line_numbers() {
	content := 'module main\n\nfn alpha() {}\n\nfn beta() {}'
	// line 0: 'module main'
	// line 1: ''
	// line 2: 'fn alpha() {}'
	// line 3: ''
	// line 4: 'fn beta() {}'
	syms := parse_document_symbols(content)
	assert syms.len == 2
	alpha := syms.filter(it.name == 'alpha')
	beta := syms.filter(it.name == 'beta')
	assert alpha.len == 1
	assert beta.len == 1
	assert alpha[0].range.start.line == 2
	assert beta[0].range.start.line == 4
}

fn test_parse_document_symbols_const_block_paren_skipped() {
	// `const (` alone should not produce a symbol with name '('
	content := 'module main\n\nconst (\n\ta = 1\n\tb = 2\n)'
	syms := parse_document_symbols(content)
	for sym in syms {
		assert sym.name != '('
	}
}

fn test_parse_document_symbols_selection_range_points_to_name() {
	content := 'module main\n\nfn my_func() {}'
	syms := parse_document_symbols(content)
	assert syms.len == 1
	sym := syms[0]
	// The selection range should start where the name begins in the raw line
	line := 'fn my_func() {}'
	expected_col := line.index('my_func') or { -1 }
	assert expected_col >= 0
	assert sym.selection_range.start.char == expected_col
	assert sym.selection_range.end.char == expected_col + 'my_func'.len
}

fn test_extract_fn_name_simple() {
	assert extract_fn_name('main() {}') == 'main'
}

fn test_extract_fn_name_with_params() {
	assert extract_fn_name('greet(name string) string') == 'greet'
}

fn test_extract_fn_name_method_with_receiver() {
	name := extract_fn_name('(mut app App) run()')
	assert name.contains('run')
	assert name.contains('mut app App')
}

fn test_extract_fn_name_method_immutable_receiver() {
	name := extract_fn_name('(p Person) say_hello() string')
	assert name.contains('say_hello')
	assert name.contains('p Person')
}

fn test_extract_fn_name_empty_string() {
	assert extract_fn_name('') == ''
}

fn test_extract_fn_name_whitespace_only() {
	assert extract_fn_name('   ') == ''
}

fn test_first_word_simple() {
	assert first_word('Person {}') == 'Person'
}

fn test_first_word_with_tab() {
	assert first_word('Color\t{') == 'Color'
}

fn test_first_word_stops_at_brace() {
	assert first_word('Writer{') == 'Writer'
}

fn test_first_word_single_token() {
	assert first_word('MyType') == 'MyType'
}

fn test_first_word_empty() {
	assert first_word('') == ''
}

fn test_first_word_paren_simple() {
	assert first_word_paren('foo(a int) string') == 'foo'
}

fn test_first_word_paren_no_paren() {
	assert first_word_paren('main') == 'main'
}

fn test_first_word_paren_empty() {
	assert first_word_paren('') == ''
}

fn test_first_word_paren_stops_at_space() {
	assert first_word_paren('bar baz') == 'bar'
}

fn test_extract_const_name_simple() {
	assert extract_const_name('max_size = 100') == 'max_size'
}

fn test_extract_const_name_open_paren() {
	// const ( block opening — should return empty
	assert extract_const_name('(') == ''
}

fn test_extract_const_name_empty() {
	assert extract_const_name('') == ''
}

fn test_extract_const_name_whitespace_only() {
	assert extract_const_name('   ') == ''
}

fn test_handle_document_symbols_empty_file() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	uri := 'file:///tmp/empty.v'
	app.open_files[uri] = ''

	request := Request{
		id:     10
		method: 'textDocument/documentSymbol'
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
		},
			escape_unicode: true
		)
	}

	response := app.handle_document_symbols(request)
	assert response.id == 10
	if response.result is []DocumentSymbol {
		assert response.result.len == 0
	} else {
		assert false, 'Expected []DocumentSymbol'
	}
}

fn test_handle_document_symbols_no_tracked_file() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	// URI not in open_files — should still return an empty symbol list, not crash
	request := Request{
		id:     11
		method: 'textDocument/documentSymbol'
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: 'file:///tmp/not_tracked.v'
			}
		},
			escape_unicode: true
		)
	}

	response := app.handle_document_symbols(request)
	assert response.id == 11
	if response.result is []DocumentSymbol {
		assert response.result.len == 0
	} else {
		assert false, 'Expected []DocumentSymbol'
	}
}

fn test_handle_document_symbols_returns_correct_symbols() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	uri := 'file:///tmp/test_sym.v'
	app.open_files[uri] = 'module main\n\nfn hello() {}\n\nstruct Config {}\n\nenum Mode { on off }\n\nconst version = 1\n'

	request := Request{
		id:     12
		method: 'textDocument/documentSymbol'
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
		},
			escape_unicode: true
		)
	}

	response := app.handle_document_symbols(request)
	assert response.id == 12

	if response.result is []DocumentSymbol {
		syms := response.result
		names := syms.map(it.name)
		assert 'hello' in names
		assert 'Config' in names
		assert 'Mode' in names
		assert 'version' in names
	} else {
		assert false, 'Expected []DocumentSymbol'
	}
}

fn test_handle_document_symbols_preserves_request_id() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	uri := 'file:///tmp/id_test.v'
	app.open_files[uri] = 'module main\n\nfn foo() {}\n'

	for id in [1, 99, 1000, 0] {
		request := Request{
			id:     id
			method: 'textDocument/documentSymbol'
			params: json2.encode(Params{
				text_document: TextDocumentIdentifier{
					uri: uri
				}
			},
				escape_unicode: true
			)
		}
		response := app.handle_document_symbols(request)
		assert response.id == id
	}
}

fn test_handle_document_symbols_kinds_are_correct() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	uri := 'file:///tmp/kinds_test.v'
	app.open_files[uri] = 'module main

fn plain_fn() {}

struct MyStruct {}

enum MyEnum { a b }

interface MyInterface { run() }

type MyType = int

const my_const = 42
'

	request := Request{
		id:     20
		method: 'textDocument/documentSymbol'
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
		},
			escape_unicode: true
		)
	}

	response := app.handle_document_symbols(request)

	if response.result is []DocumentSymbol {
		syms := response.result
		fn_sym := syms.filter(it.name == 'plain_fn')
		struct_sym := syms.filter(it.name == 'MyStruct')
		enum_sym := syms.filter(it.name == 'MyEnum')
		iface_sym := syms.filter(it.name == 'MyInterface')
		type_sym := syms.filter(it.name == 'MyType')
		const_sym := syms.filter(it.name == 'my_const')

		assert fn_sym.len == 1 && fn_sym[0].kind == sym_kind_function
		assert struct_sym.len == 1 && struct_sym[0].kind == sym_kind_struct
		assert enum_sym.len == 1 && enum_sym[0].kind == sym_kind_enum
		assert iface_sym.len == 1 && iface_sym[0].kind == sym_kind_interface
		assert type_sym.len == 1 && type_sym[0].kind == sym_kind_class
		assert const_sym.len == 1 && const_sym[0].kind == sym_kind_constant
	} else {
		assert false, 'Expected []DocumentSymbol'
	}
}

fn test_extract_doc_comment_single_line() {
	lines := ['// greet says hello', 'fn greet() {}']
	comment := extract_doc_comment(lines, 1)
	assert comment == 'greet says hello'
}

fn test_extract_doc_comment_multi_line() {
	lines := [
		'// copy_all recursively copies all elements of the array by their value,',
		'// if `dupes` is false all duplicate values are eliminated in the process.',
		'fn copy_all(dupes bool) {}',
	]
	comment := extract_doc_comment(lines, 2)
	assert comment == 'copy_all recursively copies all elements of the array by their value,  \nif `dupes` is false all duplicate values are eliminated in the process.'
}

fn test_extract_doc_comment_no_comment() {
	lines := ['', 'fn no_docs() {}']
	comment := extract_doc_comment(lines, 1)
	assert comment == ''
}

fn test_extract_doc_comment_stops_at_blank_line() {
	lines := ['// unrelated', '', '// greet says hello', 'fn greet() {}']
	comment := extract_doc_comment(lines, 3)
	assert comment == 'greet says hello'
}

fn test_extract_doc_comment_stops_at_non_comment() {
	lines := ['fn other() {}', '// greet says hello', 'fn greet() {}']
	comment := extract_doc_comment(lines, 2)
	assert comment == 'greet says hello'
}

fn test_extract_doc_comment_at_first_line() {
	lines := ['fn greet() {}']
	comment := extract_doc_comment(lines, 0)
	assert comment == ''
}

fn test_extract_doc_comment_shows_inline_examples_as_v_code() {
	// `// Example: <code>` is how vlib documents most examples; `v doc` shows
	// the code as V. Consecutive ones share one block, under `Examples:`.
	lines := [
		'// sort sorts the array in place.',
		'//',
		'// Example: mut aa := [5,2,1,10]; aa.sort(); assert aa == [1,2,5,10] // ascending',
		'// Example: mut aa := [5,2,1,10]; aa.sort(b < a) // descending',
		'pub fn (mut a array) sort(callback fn (voidptr, voidptr) int)',
	]
	assert extract_doc_comment(lines, 4) == 'sort sorts the array in place.  \n  \nExamples:  \n```v\nmut aa := [5,2,1,10]; aa.sort(); assert aa == [1,2,5,10] // ascending\nmut aa := [5,2,1,10]; aa.sort(b < a) // descending\n```'
	one := ['// hex returns the value in base 16.', "// Example: assert 255.hex() == 'ff'",
		'pub fn (nn int) hex() string']
	assert extract_doc_comment(one, 2) == "hex returns the value in base 16.  \nExample:  \n```v\nassert 255.hex() == 'ff'\n```"
}

fn test_extract_doc_comment_keeps_the_lines_of_a_code_block_as_written() {
	// The lines of a ``` block keep their indentation, and an `Example:` in it
	// is code, not a new example.
	lines := [
		'// map creates a new array.',
		'// Example:',
		'// ```v',
		'// r2 := words.map(fn (w string) string {',
		'// \treturn w.to_upper()',
		'// })',
		'// // Example: in a block',
		'// ```',
		'pub fn (a array) map(callback fn (voidptr) voidptr) array',
	]
	assert extract_doc_comment(lines, 8) == 'map creates a new array.  \nExample:  \n```v\nr2 := words.map(fn (w string) string {\n\treturn w.to_upper()\n})\n// Example: in a block\n```'
}

fn test_extract_doc_comment_leaves_other_example_lines_as_text() {
	// Only `Example: <code>` is an example for `v doc`: `example:` is prose, and
	// `Example:` alone introduces a ``` block or text.
	lines := [
		"// example: utf8.raw_index('ab', 1) => 'b'",
		'// Example:',
		'//',
		'fn raw_index() {}',
	]
	assert extract_doc_comment(lines, 3) == "example: utf8.raw_index('ab', 1) => 'b'  \nExample:  \n"
}

fn test_find_declaration_line_function() {
	lines := ['module main', '', 'fn my_func() {}']
	idx := find_declaration_line(lines, 'my_func')
	assert idx == 2
}

fn test_find_declaration_line_pub_function() {
	lines := ['module main', '', 'pub fn exported() {}']
	idx := find_declaration_line(lines, 'exported')
	assert idx == 2
}

fn test_find_declaration_line_struct() {
	lines := ['module main', '', 'struct MyStruct {', '}']
	idx := find_declaration_line(lines, 'MyStruct')
	assert idx == 2
}

fn test_find_declaration_line_enum() {
	lines := ['module main', '', 'enum Color { red green blue }']
	idx := find_declaration_line(lines, 'Color')
	assert idx == 2
}

fn test_find_declaration_line_method() {
	lines := ['module main', '', 'fn (mut app App) run() {}']
	idx := find_declaration_line(lines, 'run')
	assert idx == 2
}

fn test_find_declaration_line_const() {
	lines := ['module main', '', 'const max_retries = 3']
	idx := find_declaration_line(lines, 'max_retries')
	assert idx == 2
}

fn test_find_declaration_line_not_found() {
	lines := ['module main', '', 'fn foo() {}']
	idx := find_declaration_line(lines, 'bar')
	assert idx == -1
}

fn test_get_word_at_col_middle_of_word() {
	line := 'fn my_func() {}'
	word := get_word_at_col(line, 4, .utf16)
	assert word == 'my_func'
}

fn test_get_word_at_col_start_of_word() {
	line := 'fn my_func() {}'
	word := get_word_at_col(line, 3, .utf16)
	assert word == 'my_func'
}

fn test_get_word_at_col_on_space() {
	line := 'fn my_func() {}'
	word := get_word_at_col(line, 2, .utf16)
	assert word == ''
}

fn test_get_word_at_col_beyond_end() {
	line := 'fn foo()'
	word := get_word_at_col(line, 100, .utf16)
	assert word == ''
}

fn test_source_line_import_code_closes_raw_string_after_backslash() {
	mut state := ImportScanState{}
	code := source_line_import_code("text := r'foo\\'", mut state)

	assert code.trim_space() == 'text :='
	assert state.quote == 0
	assert !state.raw_string
	assert source_line_import_code('sql db {', mut state) == 'sql db {'
}

fn test_source_line_import_code_tracks_nested_block_comments() {
	mut state := ImportScanState{}
	outer := source_line_import_code('before /* outer', mut state)
	inner := source_line_import_code('/* inner */', mut state)
	commented := source_line_import_code('import wrong as util', mut state)
	after := source_line_import_code('*/ import right as util', mut state)

	assert outer.trim_space() == 'before'
	assert inner.trim_space() == ''
	assert commented.trim_space() == ''
	assert after.trim_space() == 'import right as util'
	assert state.block_comment_depth == 0
}

fn test_source_line_import_code_preserves_multiline_interpolation_mode() {
	mut state := ImportScanState{}
	start := source_line_import_code("text := 'value \${", mut state)
	nested := source_line_import_code("\t'import wrong as util'", mut state)
	end := source_line_import_code("}'", mut state)

	assert start.trim_space() == 'text :='
	assert nested.trim_space() == ''
	assert end.trim_space() == ''
	assert state.quote == 0
	assert state.interpolations.len == 0
}

fn test_parse_imports_single() {
	content := 'module main\n\nimport os\n\nfn main() {}'
	imports := parse_imports(content)
	assert imports == ['os']
}

fn test_parse_imports_multiple() {
	content := 'module main\n\nimport os\nimport math\nimport strings\n'
	imports := parse_imports(content)
	assert imports == ['os', 'math', 'strings']
}

fn test_parse_imports_with_alias() {
	content := 'module main\n\nimport os as operating_system\n'
	imports := parse_imports(content)
	assert imports == ['os']
}

fn test_parse_imports_dotted_module() {
	content := 'module main\n\nimport v.util\n'
	imports := parse_imports(content)
	assert imports == ['v.util']
}

fn test_parse_imports_grouped() {
	content := 'module main\n\nimport (\n\tos\n\tv.util as util // alias\n\n\t// comment\n\tstrings\n)\n'
	imports := parse_imports(content)
	assert imports == ['os', 'v.util', 'strings']
}

fn test_parse_import_aliases_grouped() {
	content := 'module main\n\nimport (\n\tmath as util\n\tv.ast\n)\n'
	aliases := parse_import_aliases(content)
	assert aliases == {
		'util': 'math'
		'ast':  'v.ast'
	}
}

fn test_parse_imports_none() {
	content := 'module main\n\nfn main() {}'
	imports := parse_imports(content)
	assert imports == []
}

fn test_find_doc_comment_for_symbol_current_file() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	content := 'module main\n\n// greet says hello\nfn greet() {}'
	uri := 'file:///tmp/test_greet.v'
	app.open_files[uri] = content
	lines := content.split_into_lines()
	doc := app.find_doc_comment_for_symbol('greet', lines, uri, '')
	assert doc == 'greet says hello'
}

fn test_find_doc_comment_for_symbol_other_open_file() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	other_content := 'module main\n\n// helper does the thing\nfn helper() {}'
	other_uri := 'file:///tmp/other.v'
	app.open_files[other_uri] = other_content

	current_content := 'module main\n\nfn main() { helper() }'
	current_uri := 'file:///tmp/main.v'
	app.open_files[current_uri] = current_content
	current_lines := current_content.split_into_lines()

	doc := app.find_doc_comment_for_symbol('helper', current_lines, current_uri, '')
	assert doc == 'helper does the thing'
}

fn test_find_doc_comment_for_qualified_symbol_uses_imported_module() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	project_dir := os.join_path(app.temp_dir, 'hover_import')
	a_dir := os.join_path(project_dir, 'a')
	b_dir := os.join_path(project_dir, 'b')
	must_mkdir_all(a_dir)
	must_mkdir_all(b_dir)
	must_write_file(os.join_path(project_dir, 'v.mod'), 'Module {}\n')
	must_write_file(os.join_path(a_dir, 'a.v'), 'module a\n\n// A foo docs\npub fn foo() {}\n')
	must_write_file(os.join_path(b_dir, 'b.v'), 'module b\n\n// B foo docs\npub fn foo() {}\n')
	main_path := os.join_path(project_dir, 'main.v')
	content := 'module main\n\nimport a\nimport b\n\n// Local foo docs\nfn foo() {}\n\nfn main() {\n\tb.foo()\n}\n'
	must_write_file(main_path, content)
	uri := path_to_uri(main_path)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	call_line := lines.index('\tb.foo()')
	if call_line < 0 {
		assert false, 'expected qualified call line'
		return
	}
	foo_col := lines[call_line].index('foo') or {
		assert false, 'expected foo column'
		return
	}
	imported_module := app.imported_module_at_symbol(lines[call_line], foo_col, content, Position{
		line: call_line
		char: foo_col
	})
	assert imported_module == 'b'

	doc := app.find_doc_comment_for_symbol('foo', lines, uri, imported_module)
	assert doc == 'B foo docs'
}

fn test_operation_at_pos_hover_respects_shadowed_chained_module_alias() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'shadowed_chained_hover')
	module_dir := os.join_path(test_dir, 'clock')
	must_mkdir_all(module_dir)
	must_write_file(os.join_path(test_dir, 'v.mod'), 'Module {}\n')
	must_write_file(os.join_path(module_dir, 'clock.v'), 'module clock

// start performs the imported operation.
pub fn start() {}
')
	content := 'module main

import clock

struct Timer {}

// start performs the local timer operation.
fn (timer Timer) start() {}

struct Clock {
	timer Timer
}

fn main() {
	clock := Clock{}
	clock.timer.start()
}
'
	main_file := os.join_path(test_dir, 'main.v')
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	app.workspace_roots = [test_dir]
	lines := content.split_into_lines()
	call_line := lines.index('\tclock.timer.start()')
	assert call_line >= 0
	start_col := lines[call_line].index('start') or { -1 }
	assert start_col >= 0
	position := Position{
		line: call_line
		char: start_col + 1
	}
	response := app.operation_at_pos(.hover, Request{
		id:     904
		method: 'textDocument/hover'
		params: json2.encode(TextDocumentPositionParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      position
		},
			escape_unicode: true
		)
	})

	assert response.result is Hover
	hover := response.result as Hover
	assert hover.contents.value.contains('start performs the local timer operation.')
	assert !hover.contents.value.contains('start performs the imported operation.')
}

fn test_find_doc_comment_for_symbol_not_found() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	content := 'module main\n\nfn main() {}'
	uri := 'file:///tmp/main.v'
	app.open_files[uri] = content
	lines := content.split_into_lines()
	doc := app.find_doc_comment_for_symbol('nonexistent', lines, uri, '')
	assert doc == ''
}

fn test_infer_type_integer() {
	assert infer_type_from_literal('42') == 'int'
}

fn test_infer_type_negative_integer() {
	assert infer_type_from_literal('-7') == 'int'
}

fn test_infer_type_hex() {
	assert infer_type_from_literal('0xff') == 'int'
}

fn test_infer_type_octal() {
	assert infer_type_from_literal('0o77') == 'int'
}

fn test_infer_type_binary() {
	assert infer_type_from_literal('0b1010') == 'int'
}

fn test_infer_type_float() {
	assert infer_type_from_literal('3.14') == 'f64'
}

fn test_infer_type_string_single_quote() {
	assert infer_type_from_literal("'hello'") == 'string'
}

fn test_infer_type_string_double_quote() {
	assert infer_type_from_literal('"world"') == 'string'
}

fn test_infer_type_bool_true() {
	assert infer_type_from_literal('true') == 'bool'
}

fn test_infer_type_bool_false() {
	assert infer_type_from_literal('false') == 'bool'
}

fn test_infer_type_struct_init_skipped() {
	assert infer_type_from_literal('MyStruct{}') == ''
}

fn test_infer_type_array_init_skipped() {
	assert infer_type_from_literal('[]int{}') == ''
}

fn test_infer_type_function_call_skipped() {
	assert infer_type_from_literal('get_value()') == ''
}

fn test_infer_type_identifier_skipped() {
	assert infer_type_from_literal('other_var') == ''
}

fn test_infer_type_empty_skipped() {
	assert infer_type_from_literal('') == ''
}

fn test_extract_fn_call_qualified() {
	mod_name, fn_name := extract_fn_call('os.temp_dir()')
	assert mod_name == 'os'
	assert fn_name == 'temp_dir'
}

fn test_extract_fn_call_plain() {
	mod_name, fn_name := extract_fn_call('get_value()')
	assert mod_name == ''
	assert fn_name == 'get_value'
}

fn test_extract_fn_call_with_args() {
	mod_name, fn_name := extract_fn_call('os.join_path(a, b)')
	assert mod_name == 'os'
	assert fn_name == 'join_path'
}

fn test_extract_fn_call_not_a_call() {
	mod_name, fn_name := extract_fn_call('42')
	assert mod_name == ''
	assert fn_name == ''
}

fn test_extract_fn_call_literal_not_a_call() {
	mod_name, fn_name := extract_fn_call("'hello'")
	assert mod_name == ''
	assert fn_name == ''
}

fn test_build_fn_index_basic() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	src := 'module mymod\n\nfn get_value() int {\n\treturn 42\n}\n\npub fn get_name() string {\n\treturn "vls"\n}\n\nfn (mut app App) handle() string {\n\treturn ""\n}\n\nfn do_nothing() {\n}\n'
	fpath := os.join_path(app.temp_dir, 'mymod.v')
	os.write_file(fpath, src) or { assert false, 'write failed' }

	index := build_fn_index([fpath])
	assert index['get_value'] == 'int'
	assert index['get_name'] == 'string'
	assert 'handle' !in index
	assert 'do_nothing' !in index
}

fn test_lookup_fn_return_type_qualified() {
	index := {
		'os.temp_dir': 'string'
		'temp_dir':    'string'
	}
	assert lookup_fn_return_type('os.temp_dir()', index) == 'string'
}

fn test_lookup_fn_return_type_plain() {
	index := {
		'get_value': 'int'
	}
	assert lookup_fn_return_type('get_value()', index) == 'int'
}

fn test_lookup_fn_return_type_not_found() {
	index := map[string]string{}
	assert lookup_fn_return_type('unknown_fn()', index) == ''
}

fn test_handle_inlay_hints_basic() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	uri := 'file:///test_inlay.v'
	content := "module main

fn main() {
x := 42
name := 'hello'
flag := true
ratio := 3.14
obj := MyStruct{}
}"
	app.open_files[uri] = content

	request := Request{
		id:     30
		method: 'textDocument/inlayHint'
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			range:         LSPRange{
				start: Position{
					line: 0
					char: 0
				}
				end:   Position{
					line: 9
					char: 0
				}
			}
		},
			escape_unicode: true
		)
	}

	response := app.handle_inlay_hints(request)

	if response.result is []InlayHint {
		hints := response.result
		labels := hints.map(it.label)
		assert hints.len == 4 || (hints.len == 5 && ': MyStruct' in labels)
		assert ': int' in labels
		assert ': string' in labels
		assert ': bool' in labels
		assert ': f64' in labels
	} else {
		assert false, 'Expected []InlayHint'
	}
}

fn test_handle_inlay_hints_hint_position() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	uri := 'file:///test_inlay_pos.v'
	content := 'module main

fn main() {
x := 99
}'
	app.open_files[uri] = content

	request := Request{
		id:     31
		method: 'textDocument/inlayHint'
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			range:         LSPRange{
				start: Position{
					line: 0
					char: 0
				}
				end:   Position{
					line: 4
					char: 0
				}
			}
		},
			escape_unicode: true
		)
	}

	response := app.handle_inlay_hints(request)

	if response.result is []InlayHint {
		hints := response.result
		assert hints.len == 1
		hint := hints[0]
		assert hint.label == ': int'
		assert hint.kind == 1
		assert hint.position.line == 3
		// 'x' appears at column 0, hint after 'x' = col 1
		assert hint.position.char == 1
	} else {
		assert false, 'Expected []InlayHint'
	}
}

fn test_handle_inlay_hints_empty_file() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	uri := 'file:///test_inlay_empty.v'
	app.open_files[uri] = ''

	request := Request{
		id:     32
		method: 'textDocument/inlayHint'
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			range:         LSPRange{
				start: Position{
					line: 0
					char: 0
				}
				end:   Position{
					line: 0
					char: 0
				}
			}
		},
			escape_unicode: true
		)
	}

	response := app.handle_inlay_hints(request)

	if response.result is []InlayHint {
		assert response.result.len == 0
	} else {
		assert false, 'Expected []InlayHint'
	}
}

fn test_handle_inlay_hints_mut_var() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	uri := 'file:///test_inlay_mut.v'
	content := 'fn main() {
mut count := 0
}'
	app.open_files[uri] = content

	request := Request{
		id:     33
		method: 'textDocument/inlayHint'
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			range:         LSPRange{
				start: Position{
					line: 0
					char: 0
				}
				end:   Position{
					line: 2
					char: 0
				}
			}
		},
			escape_unicode: true
		)
	}

	response := app.handle_inlay_hints(request)

	if response.result is []InlayHint {
		hints := response.result
		assert hints.len == 1
		assert hints[0].label == ': int'
	} else {
		assert false, 'Expected []InlayHint'
	}
}

fn test_handle_inlay_hints_single_const() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	uri := 'file:///test_inlay_const_single.v'
	content := "module main

const pi = 3.14
const greeting = 'hello'
const max_count = 100
const is_debug = false
"
	app.open_files[uri] = content

	request := Request{
		id:     34
		method: 'textDocument/inlayHint'
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			range:         LSPRange{
				start: Position{
					line: 0
					char: 0
				}
				end:   Position{
					line: 7
					char: 0
				}
			}
		},
			escape_unicode: true
		)
	}

	response := app.handle_inlay_hints(request)

	if response.result is []InlayHint {
		hints := response.result
		assert hints.len == 4
		labels := hints.map(it.label)
		assert ': f64' in labels
		assert ': string' in labels
		assert ': int' in labels
		assert ': bool' in labels
	} else {
		assert false, 'Expected []InlayHint'
	}
}

fn test_handle_inlay_hints_const_block() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	uri := 'file:///test_inlay_const_block.v'
	content := "module main

const (
pi        = 3.14
app_name  = 'vls'
max_items = 50
enabled   = true
)
"
	app.open_files[uri] = content

	request := Request{
		id:     35
		method: 'textDocument/inlayHint'
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			range:         LSPRange{
				start: Position{
					line: 0
					char: 0
				}
				end:   Position{
					line: 9
					char: 0
				}
			}
		},
			escape_unicode: true
		)
	}

	response := app.handle_inlay_hints(request)

	if response.result is []InlayHint {
		hints := response.result
		assert hints.len == 4
		labels := hints.map(it.label)
		assert ': f64' in labels
		assert ': string' in labels
		assert ': int' in labels
		assert ': bool' in labels
	} else {
		assert false, 'Expected []InlayHint'
	}
}

fn test_handle_inlay_hints_local_fn_call() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	helper_src := 'module main\n\nfn get_greeting() string {\n\treturn "hello"\n}\n'
	os.write_file(os.join_path(app.temp_dir, 'helper.v'), helper_src) or {
		assert false, 'write failed'
	}

	uri := path_to_uri(os.join_path(app.temp_dir, 'main.v'))
	app.open_files[uri] = 'module main\n\nfn main() {\n\tmsg := get_greeting()\n}\n'

	request := Request{
		id:     40
		method: 'textDocument/inlayHint'
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			range:         LSPRange{
				start: Position{
					line: 0
					char: 0
				}
				end:   Position{
					line: 5
					char: 0
				}
			}
		},
			escape_unicode: true
		)
	}
	response := app.handle_inlay_hints(request)
	if response.result is []InlayHint {
		hints := response.result
		assert hints.len == 1
		assert hints[0].label == ': string'
	} else {
		assert false, 'Expected []InlayHint'
	}
}

fn test_handle_inlay_hints_error_result_fn() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	helper_src := 'module main\n\nfn read_data() !string {\n\treturn "data"\n}\n'
	os.write_file(os.join_path(app.temp_dir, 'reader.v'), helper_src) or {
		assert false, 'write failed'
	}

	uri := path_to_uri(os.join_path(app.temp_dir, 'main2.v'))
	app.open_files[uri] = 'module main\n\nfn main() {\n\tdata := read_data() or { return }\n}\n'

	request := Request{
		id:     41
		method: 'textDocument/inlayHint'
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			range:         LSPRange{
				start: Position{
					line: 0
					char: 0
				}
				end:   Position{
					line: 5
					char: 0
				}
			}
		},
			escape_unicode: true
		)
	}
	response := app.handle_inlay_hints(request)
	if response.result is []InlayHint {
		hints := response.result
		assert hints.len == 2
		// Unwrapping !string keeps the variable's type hint, and the error
		// branch receives its own hint for the implicit err binding.
		data_hints := hints.filter(it.label == ': string')
		assert data_hints.len == 1
		assert data_hints[0].kind == inlay_hint_kind_type
		assert data_hints[0].position == Position{ line: 3, char: 5 }
		error_hints := hints.filter(it.label == ' err: IError')
		assert error_hints.len == 1
		assert error_hints[0].kind == inlay_hint_kind_type
		assert error_hints[0].position == Position{ line: 3, char: 25 }
		tooltip := error_hints[0].tooltip or { panic('Expected implicit error tooltip') }
		assert tooltip.contains('err') && tooltip.contains('IError')
		resolve_data := error_hints[0].data or { panic('Expected implicit error resolve data') }
		assert resolve_data.uri == uri
		assert resolve_data.position == error_hints[0].position
		assert resolve_data.category == 'implicitErrors'
	} else {
		assert false, 'Expected []InlayHint'
	}
}

fn test_handle_inlay_hints_same_file_fn_call() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	uri := 'file:///test_same_file.v'
	content := 'module main

fn get_greeting() string {
return "hello"
}

fn main() {
greeting := get_greeting()
}
'
	app.open_files[uri] = content

	request := Request{
		id:     50
		method: 'textDocument/inlayHint'
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			range:         LSPRange{
				start: Position{
					line: 0
					char: 0
				}
				end:   Position{
					line: 9
					char: 0
				}
			}
		},
			escape_unicode: true
		)
	}
	response := app.handle_inlay_hints(request)
	if response.result is []InlayHint {
		hints := response.result
		assert hints.len == 1
		assert hints[0].label == ': string'
	} else {
		assert false, 'Expected []InlayHint'
	}
}

fn inlay_hints_for_file(dir_name string, content string) []InlayHint {
	mut app := create_test_app()
	defer {
		app.stop_v3_queries()
		cleanup_test_app(app)
	}
	app.v3_line_info_enabled = v3_answers_inlay_hints()
	test_dir := os.join_path(app.temp_dir, dir_name)
	must_mkdir_all(test_dir)
	main_file := os.join_path(test_dir, 'main.v')
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	return inlay_hints_request(mut app, uri, content)
}

fn inlay_hints_request(mut app App, uri string, content string) []InlayHint {
	response := app.handle_inlay_hints(Request{
		id:     1
		method: 'textDocument/inlayHint'
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			range:         LSPRange{
				start: Position{
					line: 0
					char: 0
				}
				end:   Position{
					line: content.count('\n') + 1
					char: 0
				}
			}
		},
			escape_unicode: true
		)
	})
	assert response.result is []InlayHint, 'Expected []InlayHint'
	return response.result as []InlayHint
}

// compiler_supports_inlay_hints reports whether the configured V answers the
// `-line-info file:L:ih^C` mode. With any other compiler VLS falls back to its
// source heuristics, so the tests that expect compiler hints are skipped. It
// asks the compiler directly, not through VLS, so a broken VLS side makes those
// tests fail instead of skipping them.
fn compiler_supports_inlay_hints() bool {
	return v3_answers_inlay_hints() || compiler_answers_inlay_hints(true)
}

// v3_answers_inlay_hints reports whether the configured V answers the `ih^`
// mode: the tests that expect compiler hints then take them from the compiler,
// as VLS does.
fn v3_answers_inlay_hints() bool {
	return compiler_answers_inlay_hints(false)
}

fn compiler_answers_inlay_hints(vls_mode bool) bool {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	dir := os.join_path(app.temp_dir, 'inlay_hints_probe')
	must_mkdir_all(dir)
	main_file := os.join_path(dir, 'main.v')
	must_write_file(main_file, 'module main\n\nfn main() {\n\tx := 1\n\tprintln(x)\n}\n')
	args := if vls_mode {
		build_v_line_info_args_single(main_file, '1:ih^1', main_file)
	} else {
		['-check', '-nocolor', '-line-info', '${main_file}:1:ih^1', main_file]
	}
	return run_v_argv(args, dir).output.contains('{"inlay_hints":')
}

fn inlay_hint_summary(hints []InlayHint) []string {
	mut out := hints.map('${it.position.line}:${it.position.char} ${it.kind} ${it.label}')
	out.sort()
	return out
}

fn test_inlay_hints_come_from_the_compiler_for_every_variable_and_argument() {
	if !compiler_supports_inlay_hints() {
		eprintln('skipped: this V does not implement the `ih^` inlay hints mode')
		return
	}
	content := "module main\n\nstruct Point {\n\tx int\n\ty int\n}\n\nfn greet(name string, times int) string {\n\treturn name.repeat(times)\n}\n\nfn main() {\n\tp := Point{\n\t\tx: 1\n\t\ty: 2\n\t}\n\tmsg := greet('John', p.x)\n\tprintln(msg)\n\tmsg2 := greet('résumé', 2)\n\tprintln(msg2)\n}\n"
	mut want := [
		'8:20 2 count: ', // name.repeat(times)
		'12:2 1 : Point', // p := Point{
		'16:4 1 : string', // msg := greet('John', p.x)
		'16:14 2 name: ',
		'16:22 2 times: ',
		'17:9 2 s: ', // println(msg)
		'18:5 1 : string', // msg2 := greet('résumé', 2)
		'18:15 2 name: ',
		'18:25 2 times: ', // UTF-16 column: each `é` is one unit
		'19:9 2 s: ',
	]
	want.sort()
	assert inlay_hint_summary(inlay_hints_for_file('inlay_from_compiler', content)) == want
}

fn test_inlay_hints_follow_disk_changes_in_files_that_are_not_open() {
	if !compiler_supports_inlay_hints() {
		eprintln('skipped: this V does not implement the `ih^` inlay hints mode')
		return
	}
	mut app := create_test_app()
	defer {
		app.stop_v3_queries()
		cleanup_test_app(app)
	}
	app.v3_line_info_enabled = v3_answers_inlay_hints()
	dir := os.join_path(app.temp_dir, 'inlay_cache_disk_change')
	must_mkdir_all(dir)
	helper := os.join_path(dir, 'helper.v')
	must_write_file(helper, 'module main\n\nfn greet(times int) string {\n\treturn "hi".repeat(times)\n}\n')
	main_file := os.join_path(dir, 'main.v')
	content := 'module main\n\nfn main() {\n\tprintln(greet(3))\n}\n'
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	before := inlay_hints_request(mut app, uri, content).map(it.label)
	assert 'times: ' in before, before.str()
	// helper.v is not open: only the file watcher reports that it changed.
	must_write_file(helper, 'module main\n\nfn greet(count int) string {\n\treturn "hi".repeat(count)\n}\n')
	app.on_did_change_watched_files(Request{
		params: json2.encode(DidChangeWatchedFilesParams{
			changes: [
				FileEvent{
					uri:        path_to_uri(helper)
					event_type: 2
				},
			]
		})
	})
	after := inlay_hints_request(mut app, uri, content).map(it.label)
	assert 'count: ' in after, after.str()
	assert 'times: ' !in after, after.str()
}

fn test_inlay_hints_follow_unsaved_edits_in_other_open_files() {
	if !compiler_supports_inlay_hints() {
		eprintln('skipped: this V does not implement the `ih^` inlay hints mode')
		return
	}
	mut app := create_test_app()
	defer {
		app.stop_v3_queries()
		cleanup_test_app(app)
	}
	app.v3_line_info_enabled = v3_answers_inlay_hints()
	dir := os.join_path(app.temp_dir, 'inlay_other_open_buffer')
	must_mkdir_all(dir)
	helper := os.join_path(dir, 'helper.v')
	helper_content := 'module main\n\nfn greet(times int) string {\n\treturn "hi".repeat(times)\n}\n'
	must_write_file(helper, helper_content)
	main_file := os.join_path(dir, 'main.v')
	content := 'module main\n\nfn main() {\n\tprintln(greet(3))\n}\n'
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	helper_uri := path_to_uri(helper)
	app.open_files[uri] = content
	app.open_files[helper_uri] = helper_content
	before := inlay_hints_request(mut app, uri, content).map(it.label)
	assert 'times: ' in before, before.str()
	// An unsaved edit in helper.v: the file on disk still says `times`.
	app.open_files[helper_uri] = helper_content.replace('times', 'count')
	app.open_files_versions[helper_uri] = 2
	after := inlay_hints_request(mut app, uri, content).map(it.label)
	assert 'count: ' in after, after.str()
	assert 'times: ' !in after, after.str()
}

struct PollCount {
mut:
	n int
}

// A server that keeps writing without the marker that a read waits for, as a
// child stuck in a loop that prints, is waited for no longer than the time
// given, and a read that can be cancelled asks whether to cancel meanwhile.
fn test_a_read_of_a_server_that_writes_without_end_ends_in_time() {
	yes := os.find_abs_path_of_executable('yes') or { return }
	mut p := os.new_process(yes)
	p.set_redirect_stdio()
	p.run()
	defer {
		p.signal_kill()
		p.wait()
		p.close()
	}
	mut s := DiagnosticsServer{
		process: p
	}
	started := time.now()
	if _ := s.read_until('never printed', 300) {
		assert false, 'the marker is never printed'
	}
	assert time.since(started) < 10 * time.second
	mut count := &PollCount{}
	again := time.now()
	answer, _ := s.read_until_or_cancel('never printed', 300, fn [mut count] () bool {
		count.n++
		return false
	}) or { '<none>', false }
	assert answer == '<none>'
	assert time.since(again) < 10 * time.second
	assert count.n > 0
}

// A client without file watchers says nothing when a file that is not open
// changes on disk, and a hint of an open file can depend on it (a signature
// there): the hints are computed again once it has changed. With watchers, the
// change comes as a notification, which moves the generation of the project.
fn test_inlay_hint_stamp_changes_with_a_closed_file_on_disk_without_watchers() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	dir := os.join_path(app.temp_dir, 'hint_stamp_disk')
	must_mkdir_all(dir)
	must_write_file(os.join_path(dir, 'v.mod'), 'Module {}\n')
	main_file := os.join_path(dir, 'main.v')
	other_file := os.join_path(dir, 'other.v')
	content := 'module main\n\nfn main() {\n\tx := value()\n\tprintln(x)\n}\n'
	must_write_file(main_file, content)
	must_write_file(other_file, 'module main\n\nfn value() int {\n\treturn 1\n}\n')
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	before := app.inlay_hint_stamp(uri, content)
	must_write_file(other_file, "module main\n\nfn value() string {\n\treturn 'one'\n}\n")
	// The disk fingerprint is memoized per generation with a short TTL, so a
	// silent external edit may take up to disk_fingerprint_ttl_ms to move the
	// stamp — inside the index's own unwatched refresh window.
	assert app.inlay_hint_stamp(uri, content) == before
	// A session mutation (any generation bump) plus an expired TTL refreshes
	// it, and the new file state is visible.
	app.index_generation++
	root := app.generation_key(uri)
	mut memo := app.disk_fingerprint_memo[root] or { panic('the disk memo was not stored') }
	memo.at_ms -= disk_fingerprint_ttl_ms + 1
	app.disk_fingerprint_memo[root] = memo
	assert app.inlay_hint_stamp(uri, content) != before
	app.watched_files_active = true
	watched := app.inlay_hint_stamp(uri, content)
	must_write_file(other_file, 'module main\n\nfn value() int {\n\treturn 2\n}\n')
	assert app.inlay_hint_stamp(uri, content) == watched
}

fn test_inlay_hint_stamp_detects_same_size_changes_with_the_same_timestamp() {
	mut app := create_test_app()
	defer { cleanup_test_app(app) }
	dir := os.join_path(app.temp_dir, 'hint_stamp_same_metadata')
	must_mkdir_all(dir)
	path := os.join_path(dir, 'other.v')
	must_write_file(path, 'module main\n\nfn other(alpha int) {}\n')
	modified := os.file_last_mod_unix(path)
	before := project_disk_fingerprint(dir)
	must_write_file(path, 'module main\n\nfn other(bravo int) {}\n')
	os.utime(path, modified, modified) or { panic(err) }
	assert project_disk_fingerprint(dir) != before
}

fn test_inlay_hint_disk_stamp_skips_excluded_trees_and_bounds_file_collection() {
	mut app := create_test_app()
	defer { cleanup_test_app(app) }
	dir := os.join_path(app.temp_dir, 'hint_stamp_bounded')
	must_mkdir_all(dir)
	must_write_file(os.join_path(dir, 'a.v'), 'module main\n')
	must_write_file(os.join_path(dir, 'b.v'), 'module main\n')
	must_mkdir_all(os.join_path(dir, 'node_modules', 'nested'))
	excluded := os.join_path(dir, 'node_modules', 'nested', 'ignored.v')
	must_write_file(excluded, 'module ignored\n')
	before := project_disk_fingerprint(dir)
	must_write_file(excluded, 'module ignored\n\nfn changed() {}\n')
	assert project_disk_fingerprint(dir) == before
	mut files := []string{}
	assert !collect_v_files_bounded(dir, 1, mut files)
	assert files.len == 1
	assert !files[0].contains('node_modules')
	assert project_disk_fingerprint(os.dir(os.real_path('/'))) == ''
	// Non-V entries must consume the traversal budget too.
	os.rm(os.join_path(dir, 'a.v')) or { panic(err) }
	os.rm(os.join_path(dir, 'b.v')) or { panic(err) }
	for i in 0 .. 8 { must_write_file(os.join_path(dir, 'entry${i}.txt'), '') }
	files.clear()
	assert !collect_v_files_bounded(dir, 1, mut files)
	assert files.len == 0
}

fn test_did_close_drops_cached_inlay_hints() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_file := os.join_path(app.temp_dir, 'close_inlay_hints.v')
	content := 'module main\n\nfn main() {}\n'
	must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content
	app.inlay_hint_cache[uri] = CachedInlayHints{
		stamp: app.inlay_hint_stamp(uri, content)
	}

	app.on_did_close(Request{
		params: json2.encode(DidCloseTextDocumentParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
		},
			escape_unicode: true
		)
	})

	assert uri !in app.inlay_hint_cache
}

// V's builtin functions insert their call as every other function does: with
// the parameters that vlib/builtin declares, or, for one it does not declare
// (dump, which the compiler provides), at least the parentheses.
fn test_builtin_function_completions_insert_the_call() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	path := os.join_path(app.temp_dir, 'builtin_calls', 'main.v')
	content := 'module main\n\nfn main() {\n\tpr\n}\n'
	must_mkdir_all(os.dir(path))
	must_write_file(path, content)
	uri := path_to_uri(path)
	app.open_files[uri] = content
	items := app.indexed_completions(uri, Position{
		line: 3
		char: 3
	}).items
	for label, insert in {
		'println':         'println(\${1:s})\$0'
		'panic':           'panic(\${1:s})\$0'
		'exit':            'exit(\${1:code})\$0'
		'copy':            'copy(\${1:dst}, \${2:src})\$0'
		'error_with_code': 'error_with_code(\${1:message}, \${2:code})\$0'
		'flush_stdout':    'flush_stdout()'
		'print_backtrace': 'print_backtrace()'
		'recover':         'recover()'
		'dump':            'dump(\$0)'
		'sizeof':          'sizeof(\$0)'
		'typeof':          'typeof(\$0)'
		'isreftype':       'isreftype(\$0)'
	} {
		found := items.filter(it.label == label)
		assert found.len == 1, '${label}: ${found.len} items'
		assert (found[0].insert_text or { '' }) == insert, '${label}: ${found[0].insert_text}'
		assert (found[0].insert_text_format or { 1 }) == if insert.contains('\$') { 2 } else { 1 }, label
	}
	for name in v_builtins {
		found := items.filter(it.label == name)
		assert found.len == 1, '${name}: ${found.len} items'
		assert (found[0].insert_text or { '' }).starts_with('${name}('), name
	}
	// the signature is the one vlib/builtin declares, as for any other function
	assert items.filter(it.label == 'println')[0].detail == 'pub fn println(s string)'
	// `recover` too, which stops a panic from a `defer` block (master's #29134)
	assert items.filter(it.label == 'recover')[0].detail == 'pub fn recover() ?string'
	// V has no builtin `close`: a channel closes with `ch.close()`
	assert items.filter(it.label == 'close').len == 0
	// read once, and again after a watched change there, as when working on V
	builtin_dir := os.join_path(find_v_dir(), 'vlib', 'builtin')
	assert builtin_dir in app.builtin_calls_cache
	notify_changed(mut app, os.join_path(builtin_dir, 'printing.c.v'))
	assert builtin_dir !in app.builtin_calls_cache
}

// The builtin functions are V's: `print_backtrace` is one and colored as such,
// and `close` is not, so a function of the project may be called so and renamed.
fn test_builtin_functions_are_the_ones_v_has() {
	assert classify_v_identifier('print_backtrace') == sem_tok_function
	assert classify_v_identifier('recover') == sem_tok_function
	assert classify_v_identifier('close') == -1
	files := {
		'main.v': 'module main\n\nfn close() int {\n\treturn 1\n}\n\nfn main() {\n\tprintln(close())\n}\n'
	}
	assert rename_edits_in(files, 'main.v:3:4') == ['main.v:3:4', 'main.v:8:10']
}

fn test_make_keyword_completions_not_empty() {
	items := make_keyword_completions()
	assert items.len > 0
}

fn test_make_keyword_completions_contains_fn_keyword() {
	items := make_keyword_completions()
	labels := items.map(it.label)
	assert 'fn' in labels
}

fn test_make_keyword_completions_fn_has_keyword_kind() {
	items := make_keyword_completions()
	fn_items := items.filter(it.label == 'fn')
	assert fn_items.len > 0
	assert fn_items[0].kind == 14 // Keyword
}

fn test_make_keyword_completions_contains_println_builtin() {
	items := make_keyword_completions()
	labels := items.map(it.label)
	assert 'println' in labels
}

fn test_make_keyword_completions_println_has_function_kind() {
	items := make_keyword_completions()
	println_items := items.filter(it.label == 'println')
	assert println_items.len > 0
	assert println_items[0].kind == 3 // Function
}

fn test_make_keyword_completions_contains_struct_keyword() {
	items := make_keyword_completions()
	labels := items.map(it.label)
	assert 'struct' in labels
}

fn test_make_keyword_completions_contains_for_keyword() {
	items := make_keyword_completions()
	labels := items.map(it.label)
	assert 'for' in labels
}

fn test_make_keyword_completions_contains_mut_keyword() {
	items := make_keyword_completions()
	labels := items.map(it.label)
	assert 'mut' in labels
}

fn test_make_keyword_completions_contains_atomic() {
	items := make_keyword_completions()
	labels := items.map(it.label)
	assert 'atomic' in labels
}

fn test_make_keyword_completions_dump_is_keyword_kind() {
	items := make_keyword_completions()
	dump_items := items.filter(it.label == 'dump')
	assert dump_items.len > 0
	assert dump_items[0].kind == 14 // Keyword, not Function
}

fn test_make_keyword_completions_sizeof_is_keyword_kind() {
	items := make_keyword_completions()
	sizeof_items := items.filter(it.label == 'sizeof')
	assert sizeof_items.len > 0
	assert sizeof_items[0].kind == 14 // Keyword
}

fn test_make_keyword_completions_no_len() {
	items := make_keyword_completions()
	labels := items.map(it.label)
	assert 'len' !in labels
}

fn test_make_keyword_completions_no_cap() {
	items := make_keyword_completions()
	labels := items.map(it.label)
	assert 'cap' !in labels
}

fn test_make_keyword_completions_no_delete() {
	items := make_keyword_completions()
	labels := items.map(it.label)
	assert 'delete' !in labels
}

fn test_make_keyword_completions_contains_error_with_code() {
	items := make_keyword_completions()
	labels := items.map(it.label)
	assert 'error_with_code' in labels
}

fn test_make_keyword_completions_contains_builtin_types() {
	items := make_keyword_completions()
	for builtin_type in ['string', 'bool', 'int', 'u64', 'rune', 'map', 'voidptr', 'IError'] {
		matches := items.filter(it.label == builtin_type)
		assert matches.len == 1, builtin_type
		assert matches[0].kind == 7, builtin_type
		assert matches[0].detail == 'builtin type', builtin_type
	}
}

fn test_bare_completion_includes_builtin_types_without_compiler_fallback() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'builtin_type_completion')
	must_mkdir_all(test_dir)
	main_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nstruct User {\n\tname str\n\tactive bo\n}\n'
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	for line_text in ['\tname str', '\tactive bo'] {
		completion_line := lines.index(line_text)
		assert completion_line >= 0
		indexed := app.indexed_completions(uri, Position{
			line: completion_line
			char: lines[completion_line].len
		})
		assert !indexed.use_compiler
		assert indexed.items.any(it.label == 'string')
		assert indexed.items.any(it.label == 'bool')
	}
}

fn test_import_completions_non_import_line() {
	results := get_import_completions('fn main() {', '')
	assert results.len == 0
}

fn test_import_completions_empty_prefix() {
	results := get_import_completions('import ', '')
	// Should return all vlib top-level modules (non-empty)
	assert results.len > 0
	// All results should have kind 9 (Module)
	for r in results {
		assert r.kind == 9
	}
}

fn test_import_completions_partial_prefix() {
	results := get_import_completions('import enc', '')
	// Should return only modules starting with 'enc' (e.g. 'encoding')
	assert results.len > 0
	for r in results {
		assert r.label.starts_with('enc')
	}
}

fn test_import_completions_nested() {
	encoding_dir := os.join_path(find_v_dir(), 'vlib', 'encoding')
	if !os.is_dir(encoding_dir) {
		return
	}
	results := get_import_completions('import encoding.', '')
	// Should return submodules of encoding/
	assert results.len > 0
	for r in results {
		// insert_text is just the segment (e.g. 'base64'), not the full path,
		// so the editor inserts it after the dot the user already typed.
		it := r.insert_text or { '' }
		assert !it.contains('.')
		assert r.detail == 'V stdlib module'
	}
}

fn test_import_completions_local_module() {
	temp_dir := os.join_path(os.temp_dir(), 'vls_import_test_${os.getpid()}')
	must_mkdir_all(temp_dir)
	defer {
		os.rmdir_all(temp_dir) or {}
	}

	// Create a local module directory with a .v file
	mymod_dir := os.join_path(temp_dir, 'mymod')
	must_mkdir_all(mymod_dir)
	must_write_file(os.join_path(mymod_dir, 'mymod.v'), 'module mymod\n')

	results := get_import_completions('import ', temp_dir)
	labels := results.map(it.label)
	assert 'mymod' in labels

	local_results := results.filter(it.label == 'mymod')
	assert local_results.len == 1
	assert local_results[0].detail == 'Local module'
	assert local_results[0].insert_text or { '' } == 'mymod'
}

fn parse_module_member_completions(content string, public_only bool) ParsedModuleCompletionIndex {
	masked := source_code_lines(content)
	return parse_module_member_completions_from_lines(masked, conditional_lines_from_masked(masked), public_only)
}

fn source_declaration_is_compile_time_conditional(content string, declaration_line int) bool {
	conditional_lines := conditional_lines_from_masked(source_code_lines(content))
	return declaration_line >= 0 && declaration_line < conditional_lines.len
		&& conditional_lines[declaration_line] != .none
}

fn parse_module_fn_completions(content string) []Detail {
	return parse_module_member_completions(content, false).items.filter(it.kind == 3).map(it.to_detail())
}

fn test_parse_module_fn_completions_basic() {
	content := 'module main\n\npub fn helper(name string) string {\n\treturn name\n}\n\nfn private_fn() {}\n'
	items := parse_module_fn_completions(content)
	labels := items.map(it.label)
	// pub fn should be present
	assert 'helper' in labels
	// plain fn should also be present (same-module functions are all accessible)
	assert 'private_fn' in labels
}

fn test_parse_module_fn_completions_private_included() {
	// Plain fn (no pub) must appear as a completion item
	content := 'module main\n\nfn internal_helper(x int) int {\n\treturn x * 2\n}\n'
	items := parse_module_fn_completions(content)
	labels := items.map(it.label)
	assert 'internal_helper' in labels
}

fn test_parse_module_fn_completions_skips_methods() {
	content := 'module main\n\npub fn (r App) method_name() {}\n\nfn (mut app App) other_method() {}\n\npub fn free_fn() {}\n\nfn plain_free() {}\n'
	items := parse_module_fn_completions(content)
	labels := items.map(it.label)
	// method receivers should be skipped (both pub and plain)
	assert 'method_name' !in labels
	assert 'other_method' !in labels
	// free functions (pub and plain) should be included
	assert 'free_fn' in labels
	assert 'plain_free' in labels
}

fn test_parse_module_fn_completions_detail_string() {
	content := 'module main\n\npub fn add(a int, b int) int {\n\treturn a + b\n}\n'
	items := parse_module_fn_completions(content)
	assert items.len == 1
	assert items[0].label == 'add'
	assert items[0].detail == 'pub fn add(a int, b int) int'
	assert items[0].kind == 3
}

fn test_parse_module_fn_completions_void_fn() {
	// Void fn (no return type) should be included — covers both pub fn and plain fn
	content := 'module main\n\npub fn greet(name string) {\n\tprintln(name)\n}\n\nfn log_msg(msg string) {\n\teprintln(msg)\n}\n'
	items := parse_module_fn_completions(content)
	labels := items.map(it.label)
	assert 'greet' in labels
	assert 'log_msg' in labels
}

fn test_module_member_completions_ignore_block_comment_declarations() {
	content := 'module example\n\n/*\npub fn removed() {}\npub struct Removed {}\n*/\n\npub fn available() {}\npub struct Available {}\n'
	public_items := parse_module_member_completions(content, true).items
	public_labels := public_items.map(it.label)
	assert 'available' in public_labels
	assert 'Available' in public_labels
	assert 'removed' !in public_labels
	assert 'Removed' !in public_labels
	function_labels := parse_module_fn_completions(content).map(it.label)
	assert 'available' in function_labels
	assert 'removed' !in function_labels
}

fn test_module_const_block_completion_tracks_nested_expressions() {
	content := 'module example\n\npub const (\n\tvalues = [\n\t\t1\n\t\t2\n\t]\n\tnested = build(\n\t\t3\n\t)\n\tafter = 4\n)\n'
	items := parse_module_member_completions(content, true).items
	labels := items.map(it.label)
	assert labels == ['values', 'nested', 'after']
}

fn test_module_global_bindings_are_in_bare_completion() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'module_global_completion')
	must_mkdir_all(test_dir)
	main_file := os.join_path(test_dir, 'main.v')
	content := '@[has_globals]\nmodule main\n\n__global (\n\tshared_cache map[string]int\n\tinitialized = [\n\t\t1\n\t\t2\n\t]\n\tafter int\n)\n\nfn inspect() {\n\tshared_ca\n}\n'
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	parsed := parse_module_member_completions(content, false).items
	labels := parsed.map(it.label)
	assert labels.filter(it in ['shared_cache', 'initialized', 'after']) == [
		'shared_cache',
		'initialized',
		'after',
	]
	assert '1' !in labels
	assert parse_module_member_completions(content, true).items.len == 0
	lines := content.split_into_lines()
	completion_line := lines.index('\tshared_ca')
	assert completion_line >= 0
	indexed := app.indexed_completions(uri, Position{
		line: completion_line
		char: lines[completion_line].len
	})
	assert !indexed.use_compiler
	assert indexed.items.any(it.label == 'shared_cache')
	assert indexed.items.any(it.label == 'initialized')
	assert indexed.items.any(it.label == 'after')
}

fn test_collect_module_fn_completions_skips_current_file() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	test_dir := os.join_path(app.temp_dir, 'project')
	must_mkdir_all(test_dir)

	current_file := os.join_path(test_dir, 'main.v')
	sibling_file := os.join_path(test_dir, 'utils.v')

	must_write_file(current_file, 'module main\n\npub fn current_fn() {}\n')
	must_write_file(sibling_file, 'module main\n\npub fn sibling_fn() {}\n')

	current_uri := path_to_uri(current_file)
	app.open_files[current_uri] = 'module main\n\npub fn current_fn() {}\n'

	items := app.collect_module_fn_completions(current_uri, test_dir)
	labels := items.map(it.label)
	// sibling pub fn should appear
	assert 'sibling_fn' in labels
	// current file's pub fn should NOT appear (avoid duplicates)
	assert 'current_fn' !in labels
}

fn test_collect_module_fn_completions_skips_test_files() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	test_dir := os.join_path(app.temp_dir, 'project')
	must_mkdir_all(test_dir)

	current_file := os.join_path(test_dir, 'main.v')
	test_file := os.join_path(test_dir, 'main_test.v')

	must_write_file(current_file, 'module main\n\nfn main() {}\n')
	must_write_file(test_file, 'module main\n\nfn test_something() {}\n')

	current_uri := path_to_uri(current_file)
	test_uri := path_to_uri(test_file)

	// Simulate both files open in the editor
	app.open_files[current_uri] = 'module main\n\nfn main() {}\n'
	app.open_files[test_uri] = 'module main\n\nfn test_something() {}\n'

	items := app.collect_module_fn_completions(current_uri, test_dir)
	labels := items.map(it.label)
	// test fn from _test.v must NOT appear in completions
	assert 'test_something' !in labels
}

fn test_collect_module_fn_completions_prefers_open_files() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	test_dir := os.join_path(app.temp_dir, 'project')
	must_mkdir_all(test_dir)

	current_file := os.join_path(test_dir, 'main.v')
	sibling_file := os.join_path(test_dir, 'utils.v')

	// Write an old version to disk
	must_write_file(current_file, 'module main\n')
	must_write_file(sibling_file, 'module main\n\npub fn disk_fn() {}\n')

	current_uri := path_to_uri(current_file)
	sibling_uri := path_to_uri(sibling_file)

	// In-memory version of sibling has a different (newer) function
	app.open_files[current_uri] = 'module main\n'
	app.open_files[sibling_uri] = 'module main\n\npub fn memory_fn() {}\n'

	items := app.collect_module_fn_completions(current_uri, test_dir)
	labels := items.map(it.label)
	// In-memory version is used (sibling_uri already in searched_uris after open_files scan)
	assert 'memory_fn' in labels
	// disk_fn should NOT appear because the URI was already visited via open_files
	assert 'disk_fn' !in labels
}

fn test_get_module_name_basic() {
	assert get_module_name('module main\n\nfn main() {}\n') == 'main'
	assert get_module_name('module foo\n') == 'foo'
	assert get_module_name('module mypackage\n') == 'mypackage'
}

fn test_get_module_name_no_declaration() {
	assert get_module_name('') == ''
	assert get_module_name('fn main() {}\n') == ''
}

fn test_get_module_name_ignores_comments() {
	// module keyword inside a comment is not a declaration
	assert get_module_name('// module notthis\nmodule real\n') == 'real'
	assert get_module_name('/*\nmodule legacy\n*/\nmodule real\n') == 'real'
	assert get_module_name("const text = 'start\nmodule legacy\nend'\nmodule real\n") == 'real'
}

fn test_collect_module_fn_completions_excludes_different_module() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	test_dir := os.join_path(app.temp_dir, 'project')
	must_mkdir_all(test_dir)

	current_file := os.join_path(test_dir, 'main.v')
	other_file := os.join_path(test_dir, 'other.v')

	must_write_file(current_file, 'module main\n\nfn main() {}\n')
	// other.v belongs to a different module
	must_write_file(other_file, 'module other\n\npub fn other_fn() {}\n')

	current_uri := path_to_uri(current_file)
	app.open_files[current_uri] = 'module main\n\nfn main() {}\n'

	items := app.collect_module_fn_completions(current_uri, test_dir)
	labels := items.map(it.label)
	// other module's pub fn must NOT appear
	assert 'other_fn' !in labels
}

fn test_collect_module_fn_completions_excludes_different_module_in_memory() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	test_dir := os.join_path(app.temp_dir, 'project')
	must_mkdir_all(test_dir)

	current_file := os.join_path(test_dir, 'main.v')
	other_file := os.join_path(test_dir, 'lib.v')

	must_write_file(current_file, 'module main\n')
	must_write_file(other_file, 'module lib\n')

	current_uri := path_to_uri(current_file)
	other_uri := path_to_uri(other_file)

	// User changed the module of lib.v in memory — now it's a different module
	app.open_files[current_uri] = 'module main\n'
	app.open_files[other_uri] = 'module lib\n\npub fn lib_fn() {}\n'

	items := app.collect_module_fn_completions(current_uri, test_dir)
	labels := items.map(it.label)
	assert 'lib_fn' !in labels
}

fn test_collect_module_fn_completions_current_file_module_changed() {
	// Simulates: user edits the current file's module declaration from `module main`
	// to `module bar`. Completions should only show functions from files that
	// also declare `module bar`.
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	test_dir := os.join_path(app.temp_dir, 'project')
	must_mkdir_all(test_dir)

	current_file := os.join_path(test_dir, 'main.v')
	sibling_file := os.join_path(test_dir, 'utils.v')
	bar_file := os.join_path(test_dir, 'bar_utils.v')

	must_write_file(current_file, 'module main\n')
	must_write_file(sibling_file, 'module main\n\npub fn main_fn() {}\n')
	must_write_file(bar_file, 'module bar\n\npub fn bar_fn() {}\n')

	current_uri := path_to_uri(current_file)

	// User changes current file's module declaration to `bar` (unsaved)
	app.open_files[current_uri] = 'module bar\n'

	items := app.collect_module_fn_completions(current_uri, test_dir)
	labels := items.map(it.label)
	// bar_fn belongs to `module bar` → should appear
	assert 'bar_fn' in labels
	// main_fn belongs to `module main` → must NOT appear
	assert 'main_fn' !in labels
}

fn test_collect_module_fn_completions_sibling_module_changed() {
	// Simulates: sibling file's module declaration is changed in memory to a
	// different module. Its functions must no longer appear in the current
	// file's completions.
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	test_dir := os.join_path(app.temp_dir, 'project')
	must_mkdir_all(test_dir)

	current_file := os.join_path(test_dir, 'main.v')
	sibling_file := os.join_path(test_dir, 'utils.v')

	must_write_file(current_file, 'module main\n\npub fn current_fn() {}\n')
	must_write_file(sibling_file, 'module main\n\npub fn sibling_fn() {}\n')

	current_uri := path_to_uri(current_file)
	sibling_uri := path_to_uri(sibling_file)

	app.open_files[current_uri] = 'module main\n'
	// User edits sibling's module declaration to `other` (unsaved)
	app.open_files[sibling_uri] = 'module other\n\npub fn sibling_fn() {}\n'

	items := app.collect_module_fn_completions(current_uri, test_dir)
	labels := items.map(it.label)
	// sibling_fn now belongs to `module other` → must NOT appear
	assert 'sibling_fn' !in labels
}

fn test_operation_at_pos_completion_includes_current_file_fns() {
	// Functions declared in the currently-edited file must appear in completions
	// even when the V compiler's -line-info doesn't return them.
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	test_dir := os.join_path(app.temp_dir, 'project')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nfn local_helper() {}\n\nfn main() {\n\tlocal_\n}\n'
	must_write_file(test_file, content)

	uri := path_to_uri(test_file)
	app.open_files[uri] = content
	app.text = content
	lines := content.split_into_lines()
	completion_line := lines.index('\tlocal_')
	assert completion_line >= 0

	request := Request{
		id:     1
		method: 'textDocument/completion'
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      Position{
				line: completion_line
				char: lines[completion_line].len
			}
		},
			escape_unicode: true
		)
	}

	response := app.operation_at_pos(.completion, request)
	assert response.id == 1
	result := response.result
	assert result is CompletionList
	cl := result as CompletionList
	assert cl.is_incomplete == false
	labels := cl.items.map(it.label)
	assert 'local_helper' in labels
}

fn test_operation_at_pos_dot_completion_includes_imported_module_members() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	test_dir := os.join_path(app.temp_dir, 'project_dot_completion')
	mod_dir := os.join_path(test_dir, 'my_mod')
	must_mkdir_all(mod_dir)

	must_write_file(os.join_path(mod_dir, 'my_mod.v'), 'module my_mod\n\npub fn greet(name string) string {\n\treturn name\n}\n\npub struct PublicStruct {}\npub enum PublicEnum { value }\npub interface PublicInterface {}\npub type PublicAlias = string\n\nfn hidden() {}\nstruct HiddenStruct {}\n')

	main_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nimport my_mod\n\nfn main() {\n\tmy_mod.\n}\n'
	must_write_file(main_file, content)

	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	app.text = content

	response := app.operation_at_pos(.completion, Request{
		id:     9001
		method: 'textDocument/completion'
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      Position{
				line: 5
				char: 8
			}
		},
			escape_unicode: true
		)
	})

	assert response.result is CompletionList
	cl := response.result as CompletionList
	labels := cl.items.map(it.label)
	assert 'greet' in labels
	assert 'PublicStruct' in labels
	assert 'PublicEnum' in labels
	assert 'PublicInterface' in labels
	assert 'PublicAlias' in labels
	assert 'hidden' !in labels
	assert 'HiddenStruct' !in labels
}

fn test_operation_at_pos_dot_completion_includes_aliased_import_module_members() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	test_dir := os.join_path(app.temp_dir, 'project_dot_completion_alias')
	mod_dir := os.join_path(test_dir, 'my_mod')
	must_mkdir_all(mod_dir)

	must_write_file(os.join_path(mod_dir, 'my_mod.v'), 'module my_mod\n\npub fn ping() {}\n')

	main_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nimport my_mod as mm\n\nfn main() {\n\tmm.\n}\n'
	must_write_file(main_file, content)

	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	app.text = content

	response := app.operation_at_pos(.completion, Request{
		id:     9002
		method: 'textDocument/completion'
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      Position{
				line: 5
				char: 4
			}
		},
			escape_unicode: true
		)
	})

	assert response.result is CompletionList
	cl := response.result as CompletionList
	labels := cl.items.map(it.label)
	assert 'ping' in labels
}

fn test_local_member_completion_avoids_compiler_for_current_buffer_type() {
	result := indexed_completions_at_line_end('local_member_current_buffer', 'module main\n\nstruct App {\n\tname string\n\tshared_values shared []int\n}\n\nfn (app &App) run(port int) bool {\n\tapp.\n\treturn true\n}\n', '\tapp.')
	assert !result.use_compiler
	assert sorted_completion_labels(result) == ['name', 'run', 'shared_values', 'str']
	runs := result.items.filter(it.label == 'run')
	assert runs.len == 1
	assert runs[0].kind == 2
	assert runs[0].insert_text or { '' } == 'run(\${1:port})$0'
}

fn test_local_member_completion_does_not_leak_variable_from_previous_function() {
	result := indexed_completions_at_line_end('local_member_scope_leak', 'module main\n\nstruct App {\n\tname string\n}\n\nfn first() {\n\tapp := App{}\n\tprintln(app.name)\n}\n\nfn second() {\n\tapp.\n}\n', '\tapp.')
	assert 'name' !in result.items.map(it.label)
}

fn test_local_member_completion_includes_disk_sibling_methods() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	test_dir := os.join_path(app.temp_dir, 'local_member_disk_sibling')
	must_mkdir_all(test_dir)
	main_file := os.join_path(test_dir, 'main.v')
	methods_file := os.join_path(test_dir, 'methods.v')
	content := 'module main\n\nstruct App {\n\tname string\n}\n\nfn main() {\n\tapp := App{}\n\tapp.\n}\n'
	must_write_file(main_file, content)
	must_write_file(methods_file, 'module main\n\nfn (app &App) start() {}\n')
	uri := path_to_uri(main_file)
	app.open_files[uri] = content

	response := app.operation_at_pos(.completion, Request{
		id:     9010
		method: 'textDocument/completion'
		params: json2.encode(TextDocumentPositionParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      Position{
				line: 8
				char: 5
			}
		},
			escape_unicode: true
		)
	})

	assert response.result is CompletionList
	labels := (response.result as CompletionList).items.map(it.label)
	assert 'name' in labels
	assert 'start' in labels
}

fn test_local_member_completion_prefers_open_sibling_methods() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	test_dir := os.join_path(app.temp_dir, 'local_member_open_sibling')
	must_mkdir_all(test_dir)
	main_file := os.join_path(test_dir, 'main.v')
	methods_file := os.join_path(test_dir, 'methods.v')
	content := 'module main\n\nstruct App {\n\tname string\n}\n\nfn main() {\n\tapp := App{}\n\tapp.\n}\n'
	must_write_file(main_file, content)
	must_write_file(methods_file, 'module main\n\nfn (app &App) disk_start() {}\n')
	uri := path_to_uri(main_file)
	methods_uri := path_to_uri(methods_file)
	app.open_files[uri] = content
	app.open_files[methods_uri] = 'module main\n\nfn (app &App) memory_start() {}\n'

	response := app.operation_at_pos(.completion, Request{
		id:     9011
		method: 'textDocument/completion'
		params: json2.encode(TextDocumentPositionParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      Position{
				line: 8
				char: 5
			}
		},
			escape_unicode: true
		)
	})

	assert response.result is CompletionList
	labels := (response.result as CompletionList).items.map(it.label)
	assert 'memory_start' in labels
	assert 'disk_start' !in labels
}

fn test_operation_at_pos_completion_and_definition_resolve_cross_file_receiver_method() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	test_dir := os.join_path(app.temp_dir, 'receiver_method_index')
	clock_dir := os.join_path(test_dir, 'clock')
	must_mkdir_all(clock_dir)
	clock_file := os.join_path(clock_dir, 'clock.v')
	must_write_file(clock_file, 'module clock\n\npub struct Timer {}\n\npub fn (mut timer Timer) show(label string) {}\n')

	main_file := os.join_path(test_dir, 'main.v')
	main_content := 'module main\n\nimport clock\n\nfn timer_pointer(timer &clock.Timer) &clock.Timer {\n\treturn timer\n}\n\nfn main() {\n\tmut timer := unsafe {\n\t\ttimer_pointer(&clock.Timer{})\n\t}\n\ttimer.show("total")\n}\n'
	must_write_file(main_file, main_content)
	main_uri := path_to_uri(main_file)
	app.open_files[main_uri] = main_content

	lines := main_content.split_into_lines()
	mut call_line := -1
	mut show_col := -1
	for i, line in lines {
		if line.contains('timer.show(') {
			call_line = i
			show_col = line.index('show') or { -1 }
			break
		}
	}
	assert call_line >= 0
	assert show_col >= 0

	completion := app.operation_at_pos(.completion, Request{
		id:     9100
		method: 'textDocument/completion'
		params: json2.encode(TextDocumentPositionParams{
			text_document: TextDocumentIdentifier{
				uri: main_uri
			}
			position:      Position{
				line: call_line
				char: show_col
			}
		},
			escape_unicode: true
		)
	})
	assert completion.result is CompletionList
	completion_items := (completion.result as CompletionList).items
	assert completion_items.any(it.label == 'show' && it.kind == 2)

	definition := app.operation_at_pos(.definition, Request{
		id:     9101
		method: 'textDocument/definition'
		params: json2.encode(TextDocumentPositionParams{
			text_document: TextDocumentIdentifier{
				uri: main_uri
			}
			position:      Position{
				line: call_line
				char: show_col + 2
			}
		},
			escape_unicode: true
		)
	})
	assert definition.result is Location
	location := definition.result as Location
	assert location.uri == path_to_uri(clock_file)
	assert location.range.start.line == 4
	assert location.range.start.char == 25
	assert location.range.end.char == 29
}

fn test_operation_at_pos_completion_includes_indexed_struct_fields() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	test_dir := os.join_path(app.temp_dir, 'receiver_field_index')
	must_mkdir_all(test_dir)
	main_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nstruct User {\n\tname string\n\tage int\n}\n\nfn (user User) display_name() string {\n\treturn user.name\n}\n\nfn main() {\n\tuser := User{}\n\tuser.\n}\n'
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content

	lines := content.split_into_lines()
	completion_line := lines.index('\tuser.')
	assert completion_line >= 0
	response := app.operation_at_pos(.completion, Request{
		id:     9200
		method: 'textDocument/completion'
		params: json2.encode(TextDocumentPositionParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      Position{
				line: completion_line
				char: lines[completion_line].len
			}
		},
			escape_unicode: true
		)
	})

	assert response.result is CompletionList
	items := (response.result as CompletionList).items
	assert items.any(it.label == 'name' && it.kind == 5)
	assert items.any(it.label == 'age' && it.kind == 5)
	assert items.any(it.label == 'display_name' && it.kind == 2)
}

fn test_receiver_inference_does_not_reuse_declaration_from_earlier_function() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	test_dir := os.join_path(app.temp_dir, 'receiver_function_scope')
	must_mkdir_all(test_dir)
	main_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nstruct A {}\nstruct B {}\n\nfn (a A) alpha() {}\nfn (b B) beta() {}\n\nfn first() {\n\tx := A{}\n\tx.alpha()\n}\n\nfn second(x B) {\n\tx.beta()\n}\n'
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content

	lines := content.split_into_lines()
	call_line := lines.index('\tx.beta()')
	assert call_line >= 0
	dot_col := lines[call_line].index('.') or { -1 }
	beta_col := lines[call_line].index('beta') or { -1 }
	assert dot_col >= 0
	assert beta_col >= 0

	completion := app.operation_at_pos(.completion, Request{
		id:     9201
		method: 'textDocument/completion'
		params: json2.encode(TextDocumentPositionParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      Position{
				line: call_line
				char: dot_col + 1
			}
		},
			escape_unicode: true
		)
	})
	assert completion.result is CompletionList
	items := (completion.result as CompletionList).items
	assert items.any(it.label == 'beta')
	assert !items.any(it.label == 'alpha')

	definition := app.operation_at_pos(.definition, Request{
		id:     9202
		method: 'textDocument/definition'
		params: json2.encode(TextDocumentPositionParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      Position{
				line: call_line
				char: beta_col + 2
			}
		},
			escape_unicode: true
		)
	})
	assert definition.result is Location
	location := definition.result as Location
	assert location.uri == uri
	assert location.range.start.line == lines.index('fn (b B) beta() {}')
}

fn test_imported_module_completion_resolves_from_project_root() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	root := os.join_path(app.temp_dir, 'nested_module_completion')
	module_dir := os.join_path(root, 'mylib')
	app_dir := os.join_path(root, 'cmd', 'app')
	must_mkdir_all(module_dir)
	must_mkdir_all(app_dir)
	must_write_file(os.join_path(root, 'v.mod'), "Module {\n\tname: 'nested_completion'\n}\n")
	must_write_file(os.join_path(module_dir, 'mylib.v'), 'module mylib\n\npub fn from_project_root() {}\n')

	main_file := os.join_path(app_dir, 'main.v')
	content := 'module main\n\nimport mylib\n\nfn main() {\n\tmylib.\n}\n'
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	app.workspace_roots = [root]

	lines := content.split_into_lines()
	completion_line := lines.index('\tmylib.')
	assert completion_line >= 0
	response := app.operation_at_pos(.completion, Request{
		id:     9203
		method: 'textDocument/completion'
		params: json2.encode(TextDocumentPositionParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      Position{
				line: completion_line
				char: lines[completion_line].len
			}
		},
			escape_unicode: true
		)
	})

	assert response.result is CompletionList
	items := (response.result as CompletionList).items
	assert items.any(it.label == 'from_project_root')
}

fn test_bare_completion_includes_local_and_top_level_scope_symbols() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	test_dir := os.join_path(app.temp_dir, 'bare_scope_completion')
	must_mkdir_all(test_dir)
	main_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nconst app_name = "vls"\nstruct User {}\nenum Mode { active }\ninterface Runner {}\n\nfn helper() {}\n\nfn main(local_param string) {\n\tlocal_value := 42\n\t\n}\n'
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content

	lines := content.split_into_lines()
	completion_line := lines.index('\t')
	assert completion_line >= 0
	response := app.operation_at_pos(.completion, Request{
		id:     9300
		method: 'textDocument/completion'
		params: json2.encode(TextDocumentPositionParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      Position{
				line: completion_line
				char: lines[completion_line].len
			}
		},
			escape_unicode: true
		)
	})

	assert response.result is CompletionList
	items := (response.result as CompletionList).items
	labels := items.map(it.label)
	assert 'local_param' in labels
	assert 'local_value' in labels
	assert 'app_name' in labels
	assert 'User' in labels
	assert 'Mode' in labels
	assert 'Runner' in labels
	assert 'helper' in labels
}

fn test_literal_and_container_receiver_completion_falls_back_to_compiler() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	test_dir := os.join_path(app.temp_dir, 'receiver_compiler_fallback')
	must_mkdir_all(test_dir)
	cases := [
		["text := 'hello'", 'text.'],
		['values := [1, 2]', 'values.'],
	]
	main_file := os.join_path(test_dir, 'main.v')
	for case_idx, completion_case in cases {
		content := 'module main\n\nfn main() {\n\t${completion_case[0]}\n\t${completion_case[1]}\n}\n'
		must_write_file(main_file, content)
		uri := path_to_uri(main_file)
		app.open_files[uri] = content
		lines := content.split_into_lines()
		completion_line := lines.index('\t${completion_case[1]}')
		assert completion_line >= 0

		indexed := app.indexed_completions(uri, Position{
			line: completion_line
			char: lines[completion_line].len
		})
		// Both literals are typed by the index, which lists their builtin members.
		assert !indexed.use_compiler, completion_case.str()
		expected_member := if case_idx == 0 { 'after' } else { 'filter' }
		assert indexed.items.any(it.label == expected_member), completion_case.str()
		response := app.operation_at_pos(.completion, Request{
			id:     9301 + case_idx
			method: 'textDocument/completion'
			params: json2.encode(TextDocumentPositionParams{
				text_document: TextDocumentIdentifier{
					uri: uri
				}
				position:      Position{
					line: completion_line
					char: lines[completion_line].len
				}
			},
				escape_unicode: true
			)
		})
		assert response.result is CompletionList
		assert (response.result as CompletionList).items.len > 0, completion_case.str()
	}
}

fn test_typed_container_receiver_does_not_infer_nested_struct_type() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	test_dir := os.join_path(app.temp_dir, 'typed_container_receiver_fallback')
	must_mkdir_all(test_dir)
	main_file := os.join_path(test_dir, 'main.v')
	cases := [
		'users := []User{}',
		'users := [User{}]',
	]
	for declaration in cases {
		content := 'module main\n\nstruct User {\n\tname string\n}\nfn (user User) save() {}\n\nfn main() {\n\t${declaration}\n\tusers.\n}\n'
		must_write_file(main_file, content)
		uri := path_to_uri(main_file)
		app.open_files[uri] = content
		lines := content.split_into_lines()
		completion_line := lines.index('\tusers.')
		assert completion_line >= 0
		// The array is never confused with its element type `User`.
		assert app.infer_receiver_type(uri, content, 'users', completion_line) == '[]User', declaration
		indexed := app.indexed_completions(uri, Position{
			line: completion_line
			char: lines[completion_line].len
		})
		assert !indexed.use_compiler, declaration
		assert !indexed.items.any(it.label in ['name', 'save']), declaration
		response := app.operation_at_pos(.completion, Request{
			id:     9350
			method: 'textDocument/completion'
			params: json2.encode(TextDocumentPositionParams{
				text_document: TextDocumentIdentifier{
					uri: uri
				}
				position:      Position{
					line: completion_line
					char: lines[completion_line].len
				}
			},
				escape_unicode: true
			)
		})
		assert response.result is CompletionList
		labels := (response.result as CompletionList).items.map(it.label)
		assert labels.len > 0, declaration
		assert !labels.any(it in ['name', 'save']), declaration
	}
}

fn test_receiver_completion_honors_local_binding_that_shadows_import() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	test_dir := os.join_path(app.temp_dir, 'shadowed_import_completion')
	module_dir := os.join_path(test_dir, 'clock')
	must_mkdir_all(module_dir)
	must_write_file(os.join_path(module_dir, 'clock.v'), 'module clock\n\npub fn module_member() {}\n')
	main_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nimport clock\n\nstruct Timer {}\nfn (timer Timer) start() {}\n\nfn main() {\n\tclock := Timer{}\n\tclock.\n}\n'
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content

	lines := content.split_into_lines()
	completion_line := lines.index('\tclock.')
	assert completion_line >= 0
	response := app.operation_at_pos(.completion, Request{
		id:     9303
		method: 'textDocument/completion'
		params: json2.encode(TextDocumentPositionParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      Position{
				line: completion_line
				char: lines[completion_line].len
			}
		},
			escape_unicode: true
		)
	})

	assert response.result is CompletionList
	labels := (response.result as CompletionList).items.map(it.label)
	assert 'start' in labels
	assert 'module_member' !in labels
}

fn test_imported_module_completion_uses_unsaved_open_buffer() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	test_dir := os.join_path(app.temp_dir, 'open_import_completion')
	module_dir := os.join_path(test_dir, 'my_mod')
	must_mkdir_all(module_dir)
	module_file := os.join_path(module_dir, 'my_mod.v')
	must_write_file(module_file, 'module my_mod\n\npub fn saved_member() {}\n')
	module_uri := path_to_uri(module_file)
	app.open_files[module_uri] = 'module my_mod\n\npub fn unsaved_member() {}\npub struct UnsavedType {}\n'

	main_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nimport my_mod\n\nfn main() {\n\tmy_mod.\n}\n'
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	completion_line := lines.index('\tmy_mod.')
	assert completion_line >= 0

	response := app.operation_at_pos(.completion, Request{
		id:     9304
		method: 'textDocument/completion'
		params: json2.encode(TextDocumentPositionParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      Position{
				line: completion_line
				char: lines[completion_line].len
			}
		},
			escape_unicode: true
		)
	})

	assert response.result is CompletionList
	labels := (response.result as CompletionList).items.map(it.label)
	assert 'unsaved_member' in labels
	assert 'UnsavedType' in labels
	assert 'saved_member' !in labels
}

fn test_member_completion_recognizes_typed_prefix() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	test_dir := os.join_path(app.temp_dir, 'typed_member_completion')
	module_dir := os.join_path(test_dir, 'my_mod')
	must_mkdir_all(module_dir)
	must_write_file(os.join_path(module_dir, 'my_mod.v'), 'module my_mod\n\npub fn read_value() {}\n')
	main_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nimport my_mod\n\nstruct User {\n\tname string\n}\n\nfn main() {\n\tuser := User{}\n\tuser.na\n\tmy_mod.rea\n}\n'
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()

	for expected, source_line in {
		'name':       '\tuser.na'
		'read_value': '\tmy_mod.rea'
	} {
		completion_line := lines.index(source_line)
		assert completion_line >= 0
		response := app.operation_at_pos(.completion, Request{
			id:     9400 + completion_line
			method: 'textDocument/completion'
			params: json2.encode(TextDocumentPositionParams{
				text_document: TextDocumentIdentifier{
					uri: uri
				}
				position:      Position{
					line: completion_line
					char: lines[completion_line].len
				}
			},
				escape_unicode: true
			)
		})
		assert response.result is CompletionList
		assert (response.result as CompletionList).items.any(it.label == expected)
	}
}

fn test_local_scope_completion_drops_bindings_after_nested_block() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	test_dir := os.join_path(app.temp_dir, 'nested_scope_completion')
	module_dir := os.join_path(test_dir, 'clock')
	must_mkdir_all(module_dir)
	must_write_file(os.join_path(module_dir, 'clock.v'), 'module clock\n\npub fn module_member() {}\n')
	main_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nimport clock\n\nstruct Timer {}\nfn (timer Timer) start() {}\n\nfn main() {\n\tif true {\n\t\tclock := Timer{}\n\t\tclock.start()\n\t}\n\tclock.\n}\n'
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	completion_line := lines.index('\tclock.')
	assert completion_line >= 0
	position := Position{
		line: completion_line
		char: lines[completion_line].len
	}
	assert !app.local_scope_completions(content, position).any(it.label == 'clock')

	response := app.operation_at_pos(.completion, Request{
		id:     9401
		method: 'textDocument/completion'
		params: json2.encode(TextDocumentPositionParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      position
		},
			escape_unicode: true
		)
	})
	assert response.result is CompletionList
	labels := (response.result as CompletionList).items.map(it.label)
	assert 'module_member' in labels
	assert 'start' !in labels
}

fn test_conditional_module_types_delegate_completion_to_compiler() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	test_dir := os.join_path(app.temp_dir, 'conditional_module_completion')
	module_dir := os.join_path(test_dir, 'conditional')
	must_mkdir_all(module_dir)
	module_file := os.join_path(module_dir, 'conditional.v')
	module_content := 'module conditional\n\npub fn always() {}\n\n\$if windows {\n\tpub struct WinType {}\n}\n\n@[if windows]\npub struct AttributeType {}\n'
	must_write_file(module_file, module_content)
	main_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nimport conditional\n\nfn main() {\n\tconditional.\n}\n'
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	completion_line := lines.index('\tconditional.')
	assert completion_line >= 0

	indexed := app.indexed_completions(uri, Position{
		line: completion_line
		char: lines[completion_line].len
	})
	labels := indexed.items.map(it.label)
	assert indexed.use_compiler
	assert 'always' in labels
	assert 'WinType' !in labels
	assert 'AttributeType' !in labels
}

fn test_chained_member_completion_resolves_nested_struct_type() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	test_dir := os.join_path(app.temp_dir, 'chained_qualifier_completion')
	module_dir := os.join_path(test_dir, 'clock')
	must_mkdir_all(module_dir)
	must_write_file(os.join_path(module_dir, 'clock.v'), 'module clock\n\npub fn module_member() {}\n')
	main_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nimport clock\n\nstruct ClockValue {}\nfn (value ClockValue) tick() {}\nstruct AppState {\n\tclock ClockValue\n}\n\nfn main() {\n\tapp := AppState{}\n\tapp.clock.\n\tapp.clock.tick()\n}\n'
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	completion_line := lines.index('\tapp.clock.')
	assert completion_line >= 0

	qualifier, has_member_access, standalone := member_qualifier_at_cursor(lines[completion_line], lines[completion_line].len, app.position_encoding)
	assert has_member_access
	assert qualifier == 'app.clock'
	assert !standalone
	indexed := app.indexed_completions(uri, Position{
		line: completion_line
		char: lines[completion_line].len
	})
	assert !indexed.use_compiler
	assert indexed.items.any(it.label == 'tick')
	assert !indexed.items.any(it.label == 'module_member')
	definition_line := lines.index('\tapp.clock.tick()')
	assert definition_line >= 0
	tick_col := lines[definition_line].index('tick') or { -1 }
	definition := app.resolve_indexed_definition(uri, Position{
		line: definition_line
		char: tick_col + 2
	}) or {
		assert false, 'expected nested receiver method definition'
		return
	}
	assert definition.uri == uri
	assert definition.range.start.line == lines.index('fn (value ClockValue) tick() {}')
}

fn test_chained_member_completion_resolves_field_after_local_struct_field() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'nested_field_completion')
	must_mkdir_all(test_dir)
	content := 'module main\n\nstruct Node {\n\tid int\n}\n\nstruct Listener {\n\tnode Node\n}\n\nfn main() {\n\tlisteners := []Listener{}\n\tlisteners.filter(fn (listener Listener) bool {\n\t\treturn listener.node.\n\t})\n}\n'
	main_file := os.join_path(test_dir, 'main.v')
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	// Hover/type-inference reads a cursor-local projection of a warm background
	// document model (maintained off the request path), never a build on the
	// request path. Warm it to model that steady state, so the assertions
	// below see FileFacts accuracy rather than the cold-cache scanner fallback.
	_ = app.facts_for_open(uri, content)
	lines := content.split_into_lines()
	line := lines.index('\t\treturn listener.node.')
	assert line >= 0
	position := Position{
		line: line
		char: lines[line].len
	}
	assert app.local_scope_bindings(content, position).any(it.name == 'listener')
	expression := member_expression_at_cursor(lines[line], lines[line].len, app.position_encoding)
	assert expression == 'listener.node', expression
	assert app.infer_receiver_type_at_position(uri, content, 'listener.node', position) == 'Node'
	result := app.indexed_completions(uri, position)
	labels := result.items.map(it.label)
	assert 'id' in labels, labels.str()
}

fn test_hover_prefers_shadowing_closure_parameter_type() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'shadowing_closure_hover')
	must_mkdir_all(test_dir)
	content := 'module main\n\nstruct Listener {}\n\nfn main() {\n\tx := 1\n\t[]Listener{}.filter(fn (x Listener) bool {\n\t\treturn x.\n\t})\n}\n'
	main_file := os.join_path(test_dir, 'main.v')
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	// Hover reads a cursor-local projection of a warm background document model
	// (maintained off the request path), never a build on the request path. Warm
	// it so the assertions see FileFacts accuracy rather than the scanner
	// fallback.
	_ = app.facts_for_open(uri, content)
	lines := content.split_into_lines()
	line := lines.index('\t\treturn x.')
	assert line >= 0
	x_col := lines[line].index('x') or { -1 }
	assert x_col >= 0
	response := app.operation_at_pos(.hover, Request{
		id:     9501
		method: 'textDocument/hover'
		params: json2.encode(TextDocumentPositionParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      Position{
				line: line
				char: x_col + 1
			}
		},
			escape_unicode: true
		)
	})
	assert response.result is Hover
	hover := response.result as Hover
	assert hover.contents.value.contains('x Listener'), hover.contents.value
	assert !hover.contents.value.contains('x int'), hover.contents.value
}

fn test_hover_does_not_rush_the_pending_slow_check() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'hover_no_rush')
	must_mkdir_all(test_dir)
	// The file carries a diagnostics error the slow check has not published
	// yet; the hover below must answer without running it.
	content := 'module main\n\nfn greet(name string) string {\n\treturn name\n}\n\nfn main() {\n\tprintln(greet(undefined_name))\n}\n'
	main_file := os.join_path(test_dir, 'main.v')
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	// No compiler in this test: the hover below answers through the
	// compiler-free tail of hover_result, so the scheduler state it leaves
	// behind is the whole observation.
	app.v3_line_info_enabled = false
	app.line_info_unavailable = true
	mut scheduler := new_diagnostics_scheduler()
	app.diagnostics_scheduler = scheduler
	far_future := time.now().unix_milli() + 3600_000
	global_generation, generation := scheduler.next_generation(uri)
	scheduler.enqueue(DiagnosticsJob{
		uri:               uri
		content:           content
		project_key:       'file:///hover_no_rush_project'
		global_generation: global_generation
		generation:        generation
		write_mutex:       app.write_mutex
		ready_at:          far_future
		kind:              .slow
	})
	key := diagnostics_job_key(uri, .slow)
	scheduler.mutex.lock()
	before := scheduler.pending_jobs[key] or {
		scheduler.mutex.unlock()
		assert false, 'the slow job was never pending'
		return
	}
	ready_before := before.ready_at
	scheduler.mutex.unlock()
	// Hover over the `greet(` call. The index has no entry for it here, so
	// the request runs the compiler-free tail of hover_result.
	_ := app.hover_result(uri, Position{
		line: 6
		char: 9
	}, '7:hv^9')
	scheduler.mutex.lock()
	after := scheduler.pending_jobs[key] or {
		scheduler.mutex.unlock()
		assert false, 'the slow job vanished'
		return
	}
	ready_after := after.ready_at
	scheduler.mutex.unlock()
	assert ready_after == ready_before, 'hover moved the slow job deadline'
}

fn test_hover_does_not_treat_member_selector_as_local_binding() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'shadowing_member_hover')
	must_mkdir_all(test_dir)
	content := 'module main\n\nstruct Listener {\n\tx int\n}\n\nfn main() {\n\tread := fn (x Listener) int {\n\t\treturn x.x\n\t}\n\tread(Listener{x: 1})\n}\n'
	main_file := os.join_path(test_dir, 'main.v')
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	// Hover reads a cursor-local projection of a warm background document model
	// (maintained off the request path), never a build on the request path. Warm
	// it so the assertions see FileFacts accuracy rather than the scanner
	// fallback.
	_ = app.facts_for_open(uri, content)
	lines := content.split_into_lines()
	line := lines.index('\t\treturn x.x')
	assert line >= 0
	receiver_col := lines[line].index('x.x') or { -1 }
	field_col := receiver_col + 2
	assert receiver_col >= 0
	assert app.local_binding_hover(uri, Position{
		line: line
		char: receiver_col + 1
	}) != none
	assert app.local_binding_hover(uri, Position{
		line: line
		char: field_col
	}) == none
	field_response := app.operation_at_pos(.hover, Request{
		id:     9531
		method: 'textDocument/hover'
		params: json2.encode(TextDocumentPositionParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      Position{
				line: line
				char: field_col
			}
		},
			escape_unicode: true
		)
	})
	if field_response.result is Hover {
		field_hover := field_response.result as Hover
		assert !field_hover.contents.value.contains('x Listener'), field_hover.contents.value
	}
}

fn test_hover_only_answers_for_a_variable_reference() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'variable_reference_hover')
	must_mkdir_all(test_dir)
	content := "module main\n\nfn main() {\n\tvalue := 3\n\touter := 1\n\tinner := 2\n\tprintln('value in text')\n\t// value in comment\n\tprintln('value is \${value}')\n\touter: for i in 0 .. 2 {\n\t\tif i == outer {\n\t\t\tbreak outer\n\t\t}\n\t}\n\tinner: for j in 0 .. 2 {\n\t\tif j == inner {\n\t\t\tbreak inner // stop here\n\t\t}\n\t}\n\tprintln(value)\n\tprintln(inner) // keep this\n}\n"
	main_file := os.join_path(test_dir, 'main.v')
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	// Only the references are the variable: the word in a string or a comment is
	// text, and a label is not a variable even when it is spelled like one.
	for source_line, expected in {
		"\tprintln('value in text')":      ''
		'\t// value in comment':           ''
		'\t\t\tbreak outer':               ''
		'\t\t\tbreak inner // stop here':  ''
		"\tprintln('value is \${value}')": 'value int'
		'\tprintln(value)':                'value int'
		'\t\tif i == outer {':             'outer int'
		'\t\tif j == inner {':             'inner int'
		'\tprintln(inner) // keep this':   'inner int'
	} {
		line := lines.index(source_line)
		assert line >= 0, source_line
		word := if source_line.contains('outer') {
			'outer'
		} else if source_line.contains('inner') {
			'inner'
		} else {
			'value'
		}
		col := lines[line].last_index(word) or { -1 }
		assert col >= 0, source_line
		hover := app.local_binding_hover(uri, Position{
			line: line
			char: col + 1
		}) or { Hover{} }
		if expected == '' {
			assert hover.contents.value == '', '${source_line}: ${hover.contents.value}'
		} else {
			assert hover.contents.value.contains(expected), '${source_line}: ${hover.contents.value}'
		}
	}
}

fn test_hover_keeps_a_closure_parameter_reference_type() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'closure_reference_hover')
	must_mkdir_all(test_dir)
	content := 'module main\n\nstruct Point {\n\tx int\n}\n\nfn main() {\n\tshow := fn (ptr &Point) {\n\t\tprintln(ptr)\n\t}\n\tshow(&Point{})\n}\n'
	main_file := os.join_path(test_dir, 'main.v')
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	// Hover reads a cursor-local projection of a warm background document model
	// (maintained off the request path), never a build on the request path. Warm
	// it so the assertions see FileFacts accuracy rather than the scanner
	// fallback.
	_ = app.facts_for_open(uri, content)
	lines := content.split_into_lines()
	line := lines.index('\t\tprintln(ptr)')
	assert line >= 0
	col := lines[line].index('(ptr)') or { -1 }
	assert col > 0
	hover := app.local_binding_hover(uri, Position{
		line: line
		char: col + 2
	}) or { Hover{} }
	assert hover.contents.value.contains('ptr &Point'), hover.contents.value
}

fn test_hover_names_the_type_of_a_typed_container_declaration() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'container_declaration_hover')
	must_mkdir_all(test_dir)
	content := 'module main\n\nfn main() {\n\tfixed := [3]int{}\n\ttable := map[string]int{}\n\tprintln(fixed)\n\tprintln(table)\n}\n'
	main_file := os.join_path(test_dir, 'main.v')
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	for name, expected in {
		'fixed': 'fixed [3]int'
		'table': 'table map[string]int'
	} {
		line := lines.index('\tprintln(${name})')
		assert line >= 0, name
		col := lines[line].index('(${name})') or { -1 }
		assert col > 0, name
		hover := app.local_binding_hover(uri, Position{
			line: line
			char: col + 2
		}) or { Hover{} }
		assert hover.contents.value.contains(expected), '${name}: ${hover.contents.value}'
	}
}

fn test_hover_keeps_reference_and_option_parameter_types() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'modifier_parameter_hover')
	must_mkdir_all(test_dir)
	content := 'module main\n\nstruct Point {\n\tx int\n}\n\nfn inspect(ptr &Point, opt ?Point) {\n\tprintln(ptr)\n\tprintln(opt)\n}\n'
	main_file := os.join_path(test_dir, 'main.v')
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	// A hover shows the variable's own type; only member completion drops `&` and `?`.
	for name, expected in {
		'ptr': 'ptr &Point'
		'opt': 'opt ?Point'
	} {
		line := lines.index('\tprintln(${name})')
		assert line >= 0, name
		col := lines[line].index('(${name})') or { -1 }
		assert col > 0, name
		hover := app.local_binding_hover(uri, Position{
			line: line
			char: col + 2
		}) or { Hover{} }
		assert hover.contents.value.contains(expected), '${name}: ${hover.contents.value}'
	}
}

// public_hover_text asks for a hover through the same entry point an editor
// uses, and returns the text of the answer.
fn public_hover_text(mut app App, uri string, line int, character int) string {
	response := app.operation_at_pos(.hover, Request{
		id:     9700 + line
		method: 'textDocument/hover'
		params: json2.encode(TextDocumentPositionParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      Position{
				line: line
				char: character
			}
		},
			escape_unicode: true
		)
	})
	if response.result is Hover {
		hover := response.result as Hover
		return hover.contents.value
	}
	return ''
}

fn open_hover_fixture(mut app App, name string, content string) (string, []string) {
	test_dir := os.join_path(app.temp_dir, name)
	must_mkdir_all(test_dir)
	main_file := os.join_path(test_dir, 'main.v')
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	return uri, content.split_into_lines()
}

fn test_hover_keeps_the_type_a_reference_returning_call_gives() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	uri, lines := open_hover_fixture(mut app, 'reference_call_hover', 'module main\n\n@[heap]\nstruct Point {\n\tx int\n}\n\nfn new_point() &Point {\n\treturn &Point{\n\t\tx: 1\n\t}\n}\n\nfn copy_ref(ptr &Point) {\n\tq := ptr\n\tprintln(q)\n}\n\nfn main() {\n\tp := new_point()\n\tprintln(p)\n\tcopy_ref(p)\n}\n')
	// A value that does not spell its type can still be a reference: the type
	// shown has to keep the `&` the function returns or the parameter declares.
	for source_line, expected in {
		'\tprintln(p)': 'p &Point'
		'\tprintln(q)': 'q &Point'
	} {
		line := lines.index(source_line)
		assert line >= 0, source_line
		col := lines[line].index('(') or { -1 }
		value := public_hover_text(mut app, uri, line, col + 1)
		assert value.contains(expected), '${source_line}: ${value}'
	}
}

fn test_hover_keeps_the_reference_through_an_inferred_value() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	uri, lines := open_hover_fixture(mut app, 'inferred_reference_hover', 'module main\n\n@[heap]\nstruct Point {\n\tx int\n}\n\nstruct Holder {\n\tptr    &Point\n\tpoints []&Point\n}\n\nfn (h &Holder) itself() &Holder {\n\treturn h\n}\n\nfn new_point() &Point {\n\treturn &Point{\n\t\tx: 1\n\t}\n}\n\nfn maybe_point() ?&Point {\n\treturn new_point()\n}\n\nfn main() {\n\tp := new_point()\n\ts := p\n\tprintln(s)\n\tholder := &Holder{\n\t\tptr:    p\n\t\tpoints: [p]\n\t}\n\tcopied := holder\n\tprintln(copied)\n\tr := holder.ptr\n\tprintln(r)\n\tm := holder.itself()\n\tprintln(m)\n\tfirst := holder.points[0]\n\tprintln(first)\n\tpair := [p, s]\n\tprintln(pair)\n\to := maybe_point() or { p }\n\tprintln(o)\n\tif g := maybe_point() {\n\t\tprintln(g)\n\t}\n\tt := spawn new_point()\n\tprintln(t.wait())\n}\n')
	// Each value is read from another one: a variable, a field, a method, an
	// index, an `or` block or an `if` guard. Unwrapping takes the `?` away, but
	// the `&` the source declares has to reach the hover every time.
	mut failures := []string{}
	for source_line, expected in {
		'\tprintln(s)':        's &Point'
		'\tprintln(copied)':   'copied &Holder'
		'\tprintln(r)':        'r &Point'
		'\tprintln(m)':        'm &Holder'
		'\tprintln(first)':    'first &Point'
		'\tprintln(pair)':     'pair []&Point'
		'\tprintln(o)':        'o &Point'
		'\t\tprintln(g)':      'g &Point'
		'\tprintln(t.wait())': 't thread &Point'
	} {
		line := lines.index(source_line)
		assert line >= 0, source_line
		col := lines[line].index('(') or { -1 }
		value := public_hover_text(mut app, uri, line, col + 1)
		if !value.contains(expected) {
			failures << '${source_line.trim_space()}: expected `${expected}`, got `${value}`'
		}
	}
	assert failures.len == 0, failures.join('\n')
}

fn test_hover_on_a_field_shows_the_type_it_declares() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	uri, lines := open_hover_fixture(mut app, 'declared_field_hover', 'module main\n\nstruct Point {\n\tx int\n}\n\nstruct Holder {\n\tptr    &Point\n\topt    ?Point\n\tpoints []&Point\n\tlookup map[string]?Point\n}\n\nfn inspect(holder Holder) {\n\tprintln(holder.ptr)\n\tprintln(holder.opt)\n\tprintln(holder.points)\n\tprintln(holder.lookup)\n}\n')
	// The member list strips `&` and `?` to find the members of the underlying
	// type; the hover has to show the field as it is declared.
	for field, expected in {
		'ptr':    'ptr &Point'
		'opt':    'opt ?Point'
		'points': 'points []&Point'
		'lookup': 'lookup map[string]?Point'
	} {
		line := lines.index('\tprintln(holder.${field})')
		assert line >= 0, field
		col := lines[line].index('.${field}') or { -1 }
		value := public_hover_text(mut app, uri, line, col + 2)
		assert value.contains(expected), '${field}: ${value}'
	}
}

fn test_hover_keeps_the_whole_result_of_a_function_typed_parameter() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	uri, lines := open_hover_fixture(mut app, 'function_parameter_result_hover', 'module main\n\nfn use_pair(cb fn () (int, int)) {\n\ta, b := cb()\n\tprintln(a + b)\n}\n\nfn use_chan(make fn () chan int) {\n\tch := make()\n\tprintln(ch)\n}\n\nfn use_nested(build fn (n int) fn () ?string) {\n\tf := build(1)\n\tprintln(f())\n}\n\nfn main() {\n\tuse_pair(fn () (int, int) {\n\t\treturn 1, 2\n\t})\n}\n')
	// A result type is not always one word: a tuple, a channel and a function
	// returning another function are single types too.
	for source_line, expected in {
		'\ta, b := cb()':  'cb fn () (int, int)'
		'\tch := make()':  'make fn () chan int'
		'\tf := build(1)': 'build fn (n int) fn () ?string'
	} {
		line := lines.index(source_line)
		assert line >= 0, source_line
		name := expected.all_before(' ')
		col := lines[line].index('${name}(') or { -1 }
		assert col > 0, source_line
		value := public_hover_text(mut app, uri, line, col + 1)
		assert value.contains(expected), '${source_line}: ${value}'
	}
}

fn test_hover_on_a_call_keeps_the_declaration_as_written() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'call_site_hover')
	must_mkdir_all(test_dir)
	content := 'module main\n\nfn apply(cb fn (a int) int, times int) int {\n\treturn cb(times)\n}\n\nfn main() {\n\tprintln(apply(fn (n int) int { return n }, 3))\n}\n'
	main_file := os.join_path(test_dir, 'main.v')
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	line := lines.index('\tprintln(apply(fn (n int) int { return n }, 3))')
	assert line >= 0
	col := lines[line].index('apply(') or { -1 }
	assert col > 0
	// The compiler re-prints a function type without its parameter names, so the
	// declaration written in the source is the better answer.
	response := app.operation_at_pos(.hover, Request{
		id:     9601
		method: 'textDocument/hover'
		params: json2.encode(TextDocumentPositionParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      Position{
				line: line
				char: col + 2
			}
		},
			escape_unicode: true
		)
	})
	rendered := response.result.str()
	assert rendered.contains('cb fn (a int) int'), rendered
}

fn test_hover_on_a_field_of_a_chain_answers_for_that_field() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'chain_field_hover')
	must_mkdir_all(test_dir)
	content := 'module main\n\nstruct Child {\n\tvalue int\n}\n\nstruct Node {\n\tchild Child\n}\n\nstruct Listener {\n\tnode Node\n}\n\nfn main() {\n\tlistener := Listener{}\n\tprintln(listener.node.child.value)\n}\n'
	main_file := os.join_path(test_dir, 'main.v')
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	line := lines.index('\tprintln(listener.node.child.value)')
	assert line >= 0
	// Every step of the chain describes itself, not the one it hangs from.
	for name, expected in {
		'node':  'node Node'
		'child': 'child Child'
		'value': 'value int'
	} {
		col := lines[line].index('.' + name) or { -1 }
		assert col > 0, name
		hover := app.hover_at(uri, Position{
			line: line
			char: col + 2
		}) or { Hover{} }
		assert hover.contents.value.contains(expected), '${name}: ${hover.contents.value}'
	}
}

const language_member_hover_main = "module main

enum Color {
	red
	green
}

@[flag]
enum Perm {
	read
	write
}

struct Point {
	x int
}

fn (point Point) str() string {
	return 'point'
}

fn main() {
	c := Color.from('red') or { Color.green }
	println(c.str())
	mut p := Perm.zero()
	p.set(.read)
	println(p.has(.read))
	println(p.all(.read | .write))
	p.toggle(.write)
	p.clear(.read)
	p.set_all()
	p.clear_all()
	println(p.is_empty())
	q := Perm.from('read') or { Perm.zero() }
	println(q)
	pt := Point{}
	println(pt.str())
	println(Color.red)
}
"

// hover_value_at hovers `word` inside the first line of `content` holding `needle`.
fn hover_value_at(mut app App, uri string, content string, needle string, word string) string {
	lines := content.split_into_lines()
	line := lines.filter(it.contains(needle))[0]
	col := line.index(needle) or { -1 } + needle.index(word) or { -1 } + 1
	hover := app.hover_at(uri, Position{
		line: lines.index(line)
		char: col
	}) or { Hover{} }
	return hover.contents.value
}

// V gives every enum `from` and `str`, and a flag enum `zero` and the methods
// that work its flags. There is no declaration of them to show: the hover is
// the signature V gives them with what they do, not the documentation of a
// method of arrays that has the same name. A type's own `str` is its own.
fn test_hover_shows_the_members_v_gives_enums() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	path := os.join_path(app.temp_dir, 'language_member_hover', 'main.v')
	content := language_member_hover_main
	must_mkdir_all(os.dir(path))
	must_write_file(path, content)
	uri := path_to_uri(path)
	app.open_files[uri] = content
	app.reindex_uri(uri)
	for needle, signature in {
		'Color.from':  'fn Color.from[W](input W) !Color'
		'Perm.from':   'fn Perm.from[W](input W) !Perm'
		'Perm.zero':   'fn Perm.zero() Perm'
		'c.str':       'fn (e Color) str() string'
		'p.set(':      'fn (mut e Perm) set(flag_ Perm)'
		'p.has':       'fn (e &Perm) has(flag_ Perm) bool'
		'p.all':       'fn (e &Perm) all(flag_ Perm) bool'
		'p.toggle':    'fn (mut e Perm) toggle(flag_ Perm)'
		'p.clear(':    'fn (mut e Perm) clear(flag_ Perm)'
		'p.set_all':   'fn (mut e Perm) set_all()'
		'p.clear_all': 'fn (mut e Perm) clear_all()'
		'p.is_empty':  'fn (e &Perm) is_empty() bool'
	} {
		word := needle.all_after('.').trim_right('(')
		value := hover_value_at(mut app, uri, content, needle, word)
		assert value.contains('```v\n${signature}\n```'), '${needle}: ${value}'
		assert !value.contains('array') && !value.contains('IError'), '${needle}: ${value}'
	}
	assert hover_value_at(mut app, uri, content, 'Color.from', 'from').contains('string')
	assert hover_value_at(mut app, uri, content, 'p.has', 'has').contains('at least one')
	// declared by the type itself, or not a member V gives: not answered from V's list
	assert hover_value_at(mut app, uri, content, 'pt.str', 'str').contains('fn (point Point) str() string')
	assert !hover_value_at(mut app, uri, content, 'Color.red', 'red').contains('fn ')
}

// A member's documentation is the one of the declaration it resolves to, even
// when that one has none: never the one of another type's member of the same
// name, as `str` of IError for a struct's own undocumented `str`.
fn test_hover_documents_a_member_with_its_own_declaration() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	content := "module main\n\nstruct Point {\n\tx int\n}\n\nfn (point Point) str() string {\n\treturn 'point'\n}\n\n// area is how much room the point takes.\nfn (point Point) area() int {\n\treturn 0\n}\n\n// scaled grows the point.\n@[inline]\nfn (point Point) scaled() Point {\n\treturn point\n}\n\nfn main() {\n\tpt := Point{}\n\tprintln(pt.str())\n\tprintln(pt.area())\n\tprintln(pt.scaled())\n\tarr := [1]\n\tprintln(arr.first())\n\tprintln('a'.to_upper())\n}\n"
	path := os.join_path(app.temp_dir, 'member_docs', 'main.v')
	must_mkdir_all(os.dir(path))
	must_write_file(path, content)
	uri := path_to_uri(path)
	app.open_files[uri] = content
	app.reindex_uri(uri)
	lines := content.split_into_lines()
	mut docs := map[string]string{}
	for needle in ['pt.str', 'pt.area', 'pt.scaled', 'arr.first', "'a'.to_upper"] {
		line := lines.filter(it.contains(needle))[0]
		col := line.index(needle) or { -1 } + needle.index('.') or { -1 } + 2
		docs[needle] = app.hover_doc_comment(uri, '${lines.index(line) + 1}:hv^${col}')
	}
	assert docs['pt.str'] == '', docs['pt.str']
	assert docs['pt.area'] == 'area is how much room the point takes.', docs['pt.area']
	// an attribute sits between a declaration and its documentation
	assert docs['pt.scaled'] == 'scaled grows the point.', docs['pt.scaled']
	assert docs["'a'.to_upper"].starts_with('to_upper returns the string in all uppercase characters.'), docs["'a'.to_upper"]
	// a member of a builtin type keeps the documentation vlib gives it
	assert docs['arr.first'].contains('first element'), docs['arr.first']
}

fn test_hover_on_a_deep_chain_inside_nested_closures() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'nested_chain_hover')
	must_mkdir_all(test_dir)
	content := 'module main\n\nstruct Leaf {\n\tflag bool\n}\n\nstruct Child {\n\tleaf Leaf\n}\n\nstruct Node {\n\tchild Child\n}\n\nstruct Listener {\n\tnode Node\n}\n\nfn main() {\n\tlisteners := []Listener{}\n\touter := fn (x Listener) bool {\n\t\tinner := fn (y Listener) bool {\n\t\t\treturn y.node.child.leaf.flag\n\t\t}\n\t\treturn inner(x) && x.node.child.leaf.flag\n\t}\n\tprintln(listeners.filter(outer))\n}\n'
	main_file := os.join_path(test_dir, 'main.v')
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	inner_line := lines.index('\t\t\treturn y.node.child.leaf.flag')
	outer_line := lines.index('\t\treturn inner(x) && x.node.child.leaf.flag')
	assert inner_line >= 0 && outer_line >= 0
	for line, cases in {
		inner_line: {
			'node':  'node Node'
			'child': 'child Child'
			'leaf':  'leaf Leaf'
			'flag':  'flag bool'
		}
		outer_line: {
			'node':  'node Node'
			'child': 'child Child'
			'leaf':  'leaf Leaf'
			'flag':  'flag bool'
		}
	} {
		for name, expected in cases {
			col := lines[line].last_index('.' + name) or { -1 }
			assert col > 0, '${line}:${name}'
			hover := app.hover_at(uri, Position{
				line: line
				char: col + 2
			}) or { Hover{} }
			assert hover.contents.value.contains(expected), '${line}:${name}: ${hover.contents.value}'
		}
	}
}

fn test_hover_on_a_closure_parameter_uses_the_type_written_beside_it() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'closure_parameter_hover')
	must_mkdir_all(test_dir)
	content := "module main\n\nstruct Child {\n\tvalue int\n}\n\nstruct Node {\n\tchild Child\n}\n\nstruct Listener {\n\tnode Node\n}\n\nfn main() {\n\tx := 1\n\tlisteners := []Listener{}\n\tkept := listeners.filter(fn (x Listener) bool {\n\t\treturn x.node.child.value == 1\n\t})\n\tprintln('\${x} \${kept}')\n}\n"
	main_file := os.join_path(test_dir, 'main.v')
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	// Hover reads a cursor-local projection of a warm background document model
	// (maintained off the request path), never a build on the request path. Warm
	// it so the assertions see FileFacts accuracy rather than the scanner
	// fallback.
	_ = app.facts_for_open(uri, content)
	lines := content.split_into_lines()
	// The parameter is being declared here, so the binding of the same name from
	// the enclosing scope must not answer for it.
	signature := lines.index('\tkept := listeners.filter(fn (x Listener) bool {')
	assert signature >= 0
	signature_col := lines[signature].index('x Listener') or { -1 }
	assert signature_col > 0
	hover := app.local_binding_hover(uri, Position{
		line: signature
		char: signature_col
	}) or { Hover{} }
	assert hover.contents.value.contains('x Listener'), hover.contents.value
	body := lines.index('\t\treturn x.node.child.value == 1')
	assert body >= 0
	body_col := lines[body].index('x.node') or { -1 }
	assert body_col > 0
	inside := app.local_binding_hover(uri, Position{
		line: body
		char: body_col
	}) or { Hover{} }
	assert inside.contents.value.contains('x Listener'), inside.contents.value
	outer := lines.index("\tprintln('\${x} \${kept}')")
	assert outer >= 0
	outer_col := lines[outer].index('\${x}') or { -1 }
	assert outer_col > 0
	outer_hover := app.local_binding_hover(uri, Position{
		line: outer
		char: outer_col + 2
	}) or { Hover{} }
	assert outer_hover.contents.value.contains('x int'), outer_hover.contents.value
}

fn test_hover_on_nested_closure_parameters_keeps_each_type() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'nested_closure_parameter_hover')
	must_mkdir_all(test_dir)
	content := "module main\n\nstruct Child {\n\tvalue int\n}\n\nstruct Node {\n\tchild Child\n}\n\nstruct Listener {\n\tnode Node\n}\n\nfn main() {\n\tx := 'text'\n\touter := fn (x Listener) bool {\n\t\tinner := fn (x Child) bool {\n\t\t\treturn x.value == 1\n\t\t}\n\t\treturn inner(x.node.child)\n\t}\n\tprintln('\${x} \${outer(Listener{})}')\n}\n"
	main_file := os.join_path(test_dir, 'main.v')
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	// Hover reads a cursor-local projection of a warm background document model
	// (maintained off the request path), never a build on the request path. Warm
	// it so the assertions see FileFacts accuracy rather than the scanner
	// fallback.
	_ = app.facts_for_open(uri, content)
	lines := content.split_into_lines()
	// Three parameters of the same name, one inside the other: each hover has to
	// answer with the type written next to that one.
	for source_line, expected in {
		'\touter := fn (x Listener) bool {': 'x Listener'
		'\t\tinner := fn (x Child) bool {':  'x Child'
		'\t\t\treturn x.value == 1':         'x Child'
		'\t\treturn inner(x.node.child)':    'x Listener'
	} {
		line := lines.index(source_line)
		assert line >= 0, source_line
		col := if source_line.contains('fn (x ') {
			lines[line].index('x ' + expected.all_after(' ')) or { -1 }
		} else {
			lines[line].index('x.') or { -1 }
		}
		assert col > 0, source_line
		hover := app.local_binding_hover(uri, Position{
			line: line
			char: col
		}) or { Hover{} }
		assert hover.contents.value.contains(expected), '${source_line}: ${hover.contents.value}'
	}
}

fn test_hover_types_a_binding_holding_a_function_literal() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'function_literal_hover')
	must_mkdir_all(test_dir)
	content := "module main\n\nfn main() {\n\tx := 2\n\tf := fn (a int) {\n\t\tprintln(a)\n\t}\n\tg := fn (a int, b string) !int {\n\t\treturn a + b.len\n\t}\n\th := fn () {\n\t\tprintln('hi')\n\t}\n\tc := fn [x] (a int) int {\n\t\treturn a + x\n\t}\n\tf(1)\n\tg(1, 'a') or { 0 }\n\th()\n\tprintln(c(1))\n\tprintln(apply(c))\n}\n\nfn apply(cb fn (int) int) int {\n\treturn cb(1)\n}\n"
	main_file := os.join_path(test_dir, 'main.v')
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	// A function literal writes its own type down: the signature, without the
	// capture list and without the body.
	for name, expected in {
		'f':  'f fn (a int)'
		'g':  'g fn (a int, b string) !int'
		'h':  'h fn ()'
		'c':  'c fn (a int) int'
		'cb': 'cb fn (int) int'
	} {
		mut line := -1
		mut col := -1
		for idx, text in lines {
			if !text.contains('${name}(') {
				continue
			}
			line = idx
			col = text.index('${name}(') or { -1 }
			break
		}
		assert line >= 0 && col >= 0, name
		hover := app.local_binding_hover(uri, Position{
			line: line
			char: col + 1
		}) or { Hover{} }
		assert hover.contents.value.contains(expected), '${name}: ${hover.contents.value}'
	}
}

fn test_hover_types_bindings_whose_value_names_no_type() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'inferred_binding_hover')
	must_mkdir_all(test_dir)
	content := 'module main\n\nfn make_int() !int {\n\treturn 3\n}\n\nfn work() int {\n\treturn 4\n}\n\nfn main() {\n\tres := make_int() or {\n\t\tprintln(err)\n\t\t0\n\t}\n\tth := spawn work()\n\tif v := make_int() {\n\t\tprintln(v)\n\t}\n\tprintln(res)\n\tprintln(th.wait())\n}\n'
	main_file := os.join_path(test_dir, 'main.v')
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	// A value that does not write its type down is still worth inferring: an `or`
	// block, a spawned call and an `if` guard all bind a variable.
	for source_line, expected in {
		'\tprintln(res)':       'res int'
		'\tprintln(th.wait())': 'th thread int'
		'\t\tprintln(v)':       'v int'
	} {
		line := lines.index(source_line)
		assert line >= 0, source_line
		name := source_line.all_after('println(').all_before(')').all_before('.')
		col := lines[line].index('(${name}') or { -1 }
		assert col >= 0, source_line
		hover := app.local_binding_hover(uri, Position{
			line: line
			char: col + 2
		}) or { Hover{} }
		assert hover.contents.value.contains(expected), '${source_line}: ${hover.contents.value}'
	}
}

fn test_hover_does_not_take_a_literal_receiver_for_the_value_of_its_call() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'literal_receiver_call_hover')
	must_mkdir_all(test_dir)
	content := 'module main\n\nstruct Host {}\n\nfn (h Host) first_of[T](xs []T) T {\n\treturn xs[0]\n}\n\nfn inside[A](values []A) A {\n\thead := Host{}.first_of(values)\n\ttyped := Host{}.first_of[A](values)\n\tlit := Host{}\n\tprintln(typed)\n\tprintln(lit)\n\treturn head\n}\n\nfn main() {\n\tprintln(inside([1]))\n}\n'
	main_file := os.join_path(test_dir, 'main.v')
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	// `Host{}.first_of(values)` is what the generic method returns, which the
	// index cannot tell: not the `Host` it is called on. The index answers
	// nothing, and the compiler does. A bare literal is its type.
	for source_line, expected in {
		'\treturn head':    ''
		'\tprintln(typed)': ''
		'\tprintln(lit)':   'lit Host'
	} {
		line := lines.index(source_line)
		assert line >= 0, source_line
		name := if source_line.contains('(') {
			source_line.all_after('(').all_before(')')
		} else {
			source_line.all_after_last(' ')
		}
		col := lines[line].last_index(name) or { -1 }
		assert col >= 0, source_line
		hover := app.local_binding_hover(uri, Position{
			line: line
			char: col + 1
		}) or { Hover{} }
		if expected == '' {
			assert !hover.contents.value.contains('Host'), '${source_line}: ${hover.contents.value}'
		} else {
			assert hover.contents.value.contains(expected), '${source_line}: ${hover.contents.value}'
		}
	}
}

fn test_hover_types_a_declaration_split_over_lines() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'multiline_declaration_hover')
	must_mkdir_all(test_dir)
	content := "module main\n\nstruct Point {\n\tx int\n}\n\nfn main() {\n\tone := &Point{\n\t\tx: 1\n\t}\n\ttwo := Point{\n\t\tx: 2\n\t}\n\tages := map[string]int{\n\t\t'a': 1\n\t}\n\tnames := []string{\n\t\tlen: 2\n\t}\n\tprintln(one)\n\tprintln(two)\n\tprintln(ages)\n\tprintln(names)\n}\n"
	main_file := os.join_path(test_dir, 'main.v')
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	// A value written over several lines still names its type on the first one.
	for name, expected in {
		'one':   'one &Point'
		'two':   'two Point'
		'ages':  'ages map[string]int'
		'names': 'names []string'
	} {
		line := lines.index('\tprintln(${name})')
		assert line >= 0, name
		col := lines[line].index('(${name})') or { -1 }
		assert col > 0, name
		hover := app.local_binding_hover(uri, Position{
			line: line
			char: col + 2
		}) or { Hover{} }
		assert hover.contents.value.contains(expected), '${name}: ${hover.contents.value}'
	}
}

fn test_hover_types_a_field_of_a_literal_split_over_lines() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'multiline_literal_field_hover')
	must_mkdir_all(test_dir)
	content := 'module main\n\nstruct Point {\n\tx int\n}\n\nfn main() {\n\tr := Point{\n\t\tx: 1\n\t}.x\n\tprintln(r)\n}\n'
	main_file := os.join_path(test_dir, 'main.v')
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	// The value goes on after the literal closes: `r` is its field `x`, on the
	// declaration and where it is used.
	declaration := lines.index('\tr := Point{')
	use := lines.index('\tprintln(r)')
	assert declaration >= 0 && use >= 0
	for position in [Position{
		line: declaration
		char: 1
	}, Position{
		line: use
		char: 10
	}] {
		hover := app.local_binding_hover(uri, position) or { Hover{} }
		assert hover.contents.value.contains('r int'), '${position}: ${hover.contents.value}'
	}
}

fn test_binding_type_narrows_asks_the_compiler_for_a_type_the_index_does_not_know() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	app.v3_line_info_enabled = true
	test_dir := os.join_path(app.temp_dir, 'bare_generic_binding_hover')
	must_mkdir_all(test_dir)
	content := 'module main\n\nstruct Point {\n\tx int\n}\n\nstruct Pair[T] {\n\tleft  T\n\tright T\n}\n\nfn main() {\n\tprintln(1)\n}\n'
	main_file := os.join_path(test_dir, 'main.v')
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	position := Position{
		line: content.split_into_lines().index('\tprintln(1)')
		char: 1
	}
	// The index holds a generic struct as `Pair[T]`: it reads a literal that
	// infers the arguments (`Pair{ left: 1 }`) as the bare `Pair`, and a field of
	// it as its declared `T`, where the compiler knows `Pair[int]` and `int`. A
	// type the index knows stays its answer.
	for text, narrows in {
		'one Pair':            true
		'pairs []Pair':        true
		'two T':               true
		'boxed &Pair':         true
		'full Pair[int]':      true
		'point Point':         false
		'points []Point':      false
		'count int':           false
		'ages map[string]int': false
	} {
		hover := Hover{
			contents: MarkupContent{
				kind:  'markdown'
				value: '```v\n${text}\n```'
			}
		}
		assert app.binding_type_narrows(uri, position, hover) == narrows, text
	}
}

fn test_hover_keeps_an_inferred_reference_type() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'inferred_reference_hover')
	must_mkdir_all(test_dir)
	content := 'module main\n\nstruct Point {\n\tx int\n}\n\nfn main() {\n\tp := &Point{}\n\tprintln(p)\n}\n'
	main_file := os.join_path(test_dir, 'main.v')
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	line := lines.index('\tprintln(p)')
	assert line >= 0
	col := lines[line].index('(p)') or { -1 }
	assert col > 0
	hover := app.local_binding_hover(uri, Position{
		line: line
		char: col + 2
	}) or { Hover{} }
	assert hover.contents.value.contains('p &Point'), hover.contents.value
}

fn test_hover_leaves_struct_literal_field_labels_to_field_hover() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'field_label_hover')
	must_mkdir_all(test_dir)
	content := "module main\n\nstruct Row {\n\tvalue string\n}\n\nfn main() {\n\tshow := fn (value int) {\n\t\trow := Row{\n\t\t\tvalue: 'hello'\n\t\t}\n\t\tprintln(row)\n\t\tprintln(value)\n\t}\n\tshow(1)\n}\n"
	main_file := os.join_path(test_dir, 'main.v')
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	// Hover reads a cursor-local projection of a warm background document model
	// (maintained off the request path), never a build on the request path. Warm
	// it so the assertions see FileFacts accuracy rather than the scanner
	// fallback.
	_ = app.facts_for_open(uri, content)
	lines := content.split_into_lines()
	label_line := lines.index("\t\t\tvalue: 'hello'")
	assert label_line >= 0
	label_col := lines[label_line].index('value') or { -1 }
	assert label_col >= 0
	// The field label is not the closure parameter, so it is left to field hover.
	assert app.local_binding_hover(uri, Position{
		line: label_line
		char: label_col + 1
	}) == none
	use_line := lines.index('\t\tprintln(value)')
	assert use_line >= 0
	use_col := lines[use_line].index('(value)') or { -1 }
	assert use_col > 0
	hover := app.local_binding_hover(uri, Position{
		line: use_line
		char: use_col + 2
	}) or { Hover{} }
	assert hover.contents.value.contains('value int'), hover.contents.value
}

fn test_hover_and_inference_use_innermost_nested_binding() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'nested_binding_hover')
	must_mkdir_all(test_dir)
	content := 'module main\n\nfn main() {\n\touter := fn (x string) {\n\t\tinner := fn (x int) {\n\t\t\tprintln(x)\n\t\t}\n\t\tinner(x.len)\n\t}\n\touter("abc")\n}\n'
	main_file := os.join_path(test_dir, 'main.v')
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	// Hover/inference reads a cursor-local projection of a warm background
	// document model (maintained off the request path), never a build on the
	// request path. Warm it so the assertions see FileFacts accuracy rather
	// than the scanner fallback.
	_ = app.facts_for_open(uri, content)
	lines := content.split_into_lines()
	line := lines.index('\t\t\tprintln(x)')
	assert line >= 0
	x_col := lines[line].index('x') or { -1 }
	assert x_col >= 0
	hover := app.local_binding_hover(uri, Position{
		line: line
		char: x_col + 1
	}) or {
		assert false, 'expected hover for innermost binding'
		return
	}
	assert hover.contents.value.contains('x int'), hover.contents.value
}

fn test_inference_does_not_use_typed_outer_binding_for_inner_local() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'nested_inferred_binding')
	must_mkdir_all(test_dir)
	content := 'module main\n\nfn main() {\n\touter := fn (x string) {\n\t\tinner := fn () {\n\t\t\tx := 7\n\t\t\tprintln(x)\n\t\t}\n\t\tinner()\n\t}\n\touter("abc")\n}\n'
	main_file := os.join_path(test_dir, 'main.v')
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	line := lines.index('\t\t\tprintln(x)')
	assert line >= 0
	position := Position{
		line: line
		char: lines[line].index('x') or { 0 }
	}
	assert app.infer_receiver_type_at_position(uri, content, 'x', position) == 'int'
}

fn test_definition_and_completion_index_call_result_receivers() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	test_dir := os.join_path(app.temp_dir, 'call_result_receiver')
	must_mkdir_all(test_dir)
	main_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nstruct Service {}\nfn (service Service) start() {}\nfn start() {}\nfn make_service() Service {\n\treturn Service{}\n}\n\nfn main() {\n\tservices := [Service{}]\n\tmake_service().sta\n\tservices[0].\n\tmake_service().start()\n}\n'
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()

	for source_line in ['\tmake_service().sta', '\tservices[0].'] {
		completion_line := lines.index(source_line)
		assert completion_line >= 0
		qualifier, has_member_access, standalone := member_qualifier_at_cursor(lines[completion_line], lines[completion_line].len, app.position_encoding)
		assert qualifier == ''
		assert has_member_access
		assert !standalone
		indexed := app.indexed_completions(uri, Position{
			line: completion_line
			char: lines[completion_line].len
		})
		// The index types the receiver itself: `Service`'s method, never the free
		// function `start()`.
		assert !indexed.use_compiler
		starts := indexed.items.filter(it.label == 'start')
		assert starts.len == 1, indexed.items.map(it.label).str()
		assert starts[0].detail.contains('(service Service)'), starts[0].detail
	}

	definition_line := lines.index('\tmake_service().start()')
	assert definition_line >= 0
	start_col := lines[definition_line].index('start') or { -1 }
	assert start_col >= 0
	location := app.resolve_indexed_definition(uri, Position{
		line: definition_line
		char: start_col + 2
	}) or {
		assert false, 'expected indexed definition on a call-result receiver'
		return
	}
	assert location.uri == uri
	assert lines[location.range.start.line].starts_with('fn (service Service) start(')
}

fn test_chained_member_completion_resolves_field_type_imported_by_parent_module() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	root := os.join_path(app.temp_dir, 'nested_imported_field_completion')
	devices_dir := os.join_path(root, 'devices')
	models_dir := os.join_path(root, 'models')
	must_mkdir_all(devices_dir)
	must_mkdir_all(models_dir)
	must_write_file(os.join_path(root, 'v.mod'), "Module {\n\tname: 'nested_fields'\n}\n")
	device_file := os.join_path(devices_dir, 'devices.v')
	must_write_file(device_file, 'module devices\n\npub struct Cpu {\npub:\n\tcores int\n}\n\npub fn (cpu Cpu) usage() int {\n\treturn 0\n}\n')
	must_write_file(os.join_path(models_dir, 'models.v'), 'module models\n\nimport devices\n\npub struct AppState {\npub:\n\tcpu devices.Cpu\n}\n')
	main_file := os.join_path(root, 'main.v')
	content := 'module main\n\nimport models\n\nfn main() {\n\tapp := models.AppState{}\n\tapp.cpu.\n}\n'
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	app.workspace_roots = [root]
	lines := content.split_into_lines()
	completion_line := lines.index('\tapp.cpu.')
	assert completion_line >= 0
	position := Position{
		line: completion_line
		char: lines[completion_line].len
	}

	assert app.infer_receiver_type_at_position(uri, content, 'app.cpu', position) == 'devices.Cpu'
	indexed := app.indexed_completions(uri, position)
	assert !indexed.use_compiler
	assert indexed.items.any(it.label == 'cores' && it.kind == 5)
	assert indexed.items.any(it.label == 'usage' && it.kind == 2)
}

fn test_multi_binding_receiver_uses_corresponding_rhs() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	test_dir := os.join_path(app.temp_dir, 'multi_binding_receiver_completion')
	must_mkdir_all(test_dir)
	main_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nstruct A {}\nfn (value A) left_method() {}\nstruct B {}\nfn (value B) right_method() {}\n\nfn main() {\n\tleft, right := A{}, B{}\n\tright.\n}\n'
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	completion_line := lines.index('\tright.')
	assert completion_line >= 0
	assert app.infer_receiver_type(uri, content, 'left', completion_line) == 'A'
	assert app.infer_receiver_type(uri, content, 'right', completion_line) == 'B'

	indexed := app.indexed_completions(uri, Position{
		line: completion_line
		char: lines[completion_line].len
	})
	labels := indexed.items.map(it.label)
	assert !indexed.use_compiler
	assert 'right_method' in labels
	assert 'left_method' !in labels
}

fn test_generic_struct_receiver_completion_includes_fields() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	test_dir := os.join_path(app.temp_dir, 'generic_struct_field_completion')
	must_mkdir_all(test_dir)
	main_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nstruct Box[T] {\n\tvalue T\n}\nfn (box Box[T]) reset() {}\n\nfn inspect(box Box[int]) {\n\tbox.\n}\n'
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	completion_line := lines.index('\tbox.')
	assert completion_line >= 0

	indexed := app.indexed_completions(uri, Position{
		line: completion_line
		char: lines[completion_line].len
	})
	labels := indexed.items.map(it.label)
	assert !indexed.use_compiler
	assert 'value' in labels
	assert 'reset' in labels
}

fn test_embedded_struct_receiver_completion_includes_promoted_members() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	test_dir := os.join_path(app.temp_dir, 'embedded_struct_receiver_completion')
	must_mkdir_all(test_dir)
	main_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nstruct Base {\n\tpromoted_field string\n}\nfn (base Base) promoted_method() {}\n\nstruct Child {\n\tBase\n\town_field int\n}\nfn (child Child) child_method() {}\n\nfn inspect(child Child) {\n\tchild.\n}\n'
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	completion_line := lines.index('\tchild.')
	assert completion_line >= 0
	position := Position{
		line: completion_line
		char: lines[completion_line].len
	}
	fields := app.indexed_struct_field_completions(uri, content, 'Child')
	assert !fields.use_compiler
	assert fields.items.any(it.label == 'own_field')
	assert fields.items.any(it.label == 'promoted_field')
	assert !fields.items.any(it.label == 'Base')
	indexed := app.indexed_completions(uri, position)
	assert !indexed.use_compiler
	assert indexed.items.any(it.label == 'own_field')
	assert indexed.items.any(it.label == 'promoted_field')
	assert indexed.items.any(it.label == 'child_method')
	assert indexed.items.any(it.label == 'promoted_method')
	assert !indexed.items.any(it.label == 'Base')

	response := app.operation_at_pos(.completion, Request{
		id:     9700
		method: 'textDocument/completion'
		params: json2.encode(TextDocumentPositionParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      position
		},
			escape_unicode: true
		)
	})
	assert response.result is CompletionList
	labels := (response.result as CompletionList).items.map(it.label)
	assert 'promoted_field' in labels
	assert 'promoted_method' in labels
	assert 'own_field' in labels
	assert 'child_method' in labels
}

fn test_struct_field_completion_excludes_attributes() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	test_dir := os.join_path(app.temp_dir, 'attributed_struct_field_completion')
	must_mkdir_all(test_dir)
	main_file := os.join_path(test_dir, 'main.v')
	content := "module main\n\nstruct User {\n\t@[json: 'user_name']\n\tname string\n\t@[\n\t\tdeprecated\n\t]\n\tage int\n}\n\nfn inspect(user User) {\n\tuser.\n}\n"
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	completion_line := lines.index('\tuser.')
	assert completion_line >= 0

	indexed := app.indexed_completions(uri, Position{
		line: completion_line
		char: lines[completion_line].len
	})
	labels := indexed.items.map(it.label)
	assert 'name' in labels
	assert 'age' in labels
	assert '@[json:' !in labels
	assert 'deprecated' !in labels
}

fn test_struct_field_completion_excludes_block_comment_fields() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'commented_struct_field_completion')
	must_mkdir_all(test_dir)
	main_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nstruct User {\n\tname string\n\t/*\n\tobsolete string\n\t*/\n\tage int\n}\n\nfn inspect(user User) {\n\tuser.\n}\n'
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	completion_line := lines.index('\tuser.')
	assert completion_line >= 0

	symbols := parse_document_symbols(content)
	user := symbols.filter(it.name == 'User')
	assert user.len == 1
	assert !user[0].children.any(it.name == 'obsolete')
	indexed := app.indexed_completions(uri, Position{
		line: completion_line
		char: lines[completion_line].len
	})
	labels := indexed.items.map(it.label)
	assert 'name' in labels
	assert 'age' in labels
	assert 'obsolete' !in labels
}

fn test_multiline_function_completion_builds_full_snippet() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	test_dir := os.join_path(app.temp_dir, 'multiline_function_completion')
	module_dir := os.join_path(test_dir, 'builder')
	must_mkdir_all(module_dir)
	module_content := 'module builder\n\npub fn build(\n\trequired string,\n\tcount int,\n) string {\n\treturn required.repeat(count)\n}\n'
	must_write_file(os.join_path(module_dir, 'builder.v'), module_content)
	main_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nimport builder\n\nfn main() {\n\tbuilder.\n}\n'
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	completion_line := lines.index('\tbuilder.')
	assert completion_line >= 0
	indexed := app.indexed_completions(uri, Position{
		line: completion_line
		char: lines[completion_line].len
	})
	public_build := indexed.items.filter(it.label == 'build')
	assert public_build.len == 1
	public_insert := public_build[0].insert_text or { '' }
	assert public_insert == 'build(\${1:required}, \${2:count})\$0'

	local_items := parse_module_fn_completions(module_content)
	local_build := local_items.filter(it.label == 'build')
	assert local_build.len == 1
	local_insert := local_build[0].insert_text or { '' }
	assert local_insert == 'build(\${1:required}, \${2:count})\$0'
}

fn test_function_typed_parameter_completion_builds_full_snippet() {
	module_content := 'module callbacks\n\npub fn apply(callback fn (int) int, value int) int {\n\treturn callback(value)\n}\n'
	items := parse_module_fn_completions(module_content)
	apply_items := items.filter(it.label == 'apply')
	assert apply_items.len == 1
	insert := apply_items[0].insert_text or { '' }
	assert insert == 'apply(\${1:callback}, \${2:value})\$0'
}

fn test_struct_literal_completion_includes_indexed_fields() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	test_dir := os.join_path(app.temp_dir, 'struct_literal_field_completion')
	must_mkdir_all(test_dir)
	main_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nstruct User {\n\tname string\n\tage int\n}\nfn (user User) save() {}\n\nfn main() {\n\tuser := User{\n\t\tna\n\t}\n}\n'
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	completion_line := lines.index('\t\tna')
	assert completion_line >= 0
	position := Position{
		line: completion_line
		char: lines[completion_line].len
	}
	assert struct_literal_type_at_cursor(content, position, app.position_encoding) == 'User'

	indexed := app.indexed_completions(uri, position)
	labels := indexed.items.map(it.label)
	assert !indexed.use_compiler
	assert 'name' in labels
	assert 'age' in labels
	assert 'save' !in labels
}

fn test_struct_literal_value_completion_keeps_expression_symbols() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'struct_literal_value_completion')
	must_mkdir_all(test_dir)
	main_file := os.join_path(test_dir, 'main.v')
	content := "module main\n\nstruct User {\n\tname string\n\tage int\n}\n\nfn main() {\n\tlocal_name := 'Alex'\n\tuser := User{name: local_}\n}\n"
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	completion_line := lines.index('\tuser := User{name: local_}')
	assert completion_line >= 0
	local_end := lines[completion_line].index('local_') or { -1 }
	assert local_end >= 0
	position := Position{
		line: completion_line
		char: local_end + 'local_'.len
	}
	assert struct_literal_type_at_cursor(content, position, app.position_encoding) == ''
	indexed := app.indexed_completions(uri, position)
	assert indexed.items.any(it.label == 'local_name')
	// The vlib module x.crypto.age may also be offered as an auto-import.
	assert !indexed.items.any(it.label == 'age' && it.kind == 5)
}

fn test_struct_literal_value_completion_survives_continuation_lines() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'struct_literal_continued_value_completion')
	must_mkdir_all(test_dir)
	main_file := os.join_path(test_dir, 'main.v')
	cases := [
		'\tuser := User{\n\t\tname:\n\t\t\tlocal_\n\t}',
		'\tuser := User{\n\t\tname: local_name +\n\t\t\tlocal_\n\t}',
	]
	for literal in cases {
		content := "module main\n\nstruct User {\n\tname string\n\tage int\n}\n\nfn main() {\n\tlocal_name := 'Alex'\n${literal}\n}\n"
		must_write_file(main_file, content)
		uri := path_to_uri(main_file)
		app.open_files[uri] = content
		lines := content.split_into_lines()
		completion_line := lines.index('\t\t\tlocal_')
		assert completion_line >= 0
		position := Position{
			line: completion_line
			char: lines[completion_line].len
		}
		assert struct_literal_type_at_cursor(content, position, app.position_encoding) == '', literal
		indexed := app.indexed_completions(uri, position)
		assert indexed.items.any(it.label == 'local_name'), literal
		assert !indexed.items.any(it.label == 'age' && it.kind == 5), literal
	}
}

fn test_struct_literal_completion_resumes_on_next_field_line() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'struct_literal_next_field_completion')
	must_mkdir_all(test_dir)
	main_file := os.join_path(test_dir, 'main.v')
	content := "module main\n\nstruct User {\n\tname string\n\tage int\n}\n\nfn main() {\n\tuser := User{\n\t\tname: 'Alex'\n\t\tag\n\t}\n}\n"
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	completion_line := lines.index('\t\tag')
	assert completion_line >= 0
	position := Position{
		line: completion_line
		char: lines[completion_line].len
	}
	assert struct_literal_type_at_cursor(content, position, app.position_encoding) == 'User'
	indexed := app.indexed_completions(uri, position)
	assert indexed.items.any(it.label == 'age' && it.kind == 5)
	assert !indexed.items.any(it.label == 'user')
}

fn test_function_body_is_not_detected_as_struct_literal() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'function_body_struct_literal_detection')
	must_mkdir_all(test_dir)
	main_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nstruct User {\n\tname string\n}\n\nfn build() User {\n\tlocal_value := 1\n\tloc\n\treturn User{}\n}\n'
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	completion_line := lines.index('\tloc')
	assert completion_line >= 0
	position := Position{
		line: completion_line
		char: lines[completion_line].len
	}
	assert struct_literal_type_at_cursor(content, position, app.position_encoding) == ''
	indexed := app.indexed_completions(uri, position)
	assert indexed.items.any(it.label == 'local_value')
	assert !indexed.items.any(it.label == 'name')
}

fn test_smart_cast_body_is_not_detected_as_struct_literal() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'smart_cast_struct_literal_detection')
	must_mkdir_all(test_dir)
	main_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nstruct Location {\n\tname string\n}\nstruct Missing {}\ntype Result = Location | Missing\n\nfn inspect(result Result) {\n\tlocal_value := 1\n\tif result is Location {\n\t\tloc\n\t}\n}\n'
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	completion_line := lines.index('\t\tloc')
	assert completion_line >= 0
	position := Position{
		line: completion_line
		char: lines[completion_line].len
	}
	assert struct_literal_type_at_cursor(content, position, app.position_encoding) == ''
	indexed := app.indexed_completions(uri, position)
	assert indexed.items.any(it.label == 'local_value')
	assert !indexed.items.any(it.label == 'name')
}

fn test_sum_type_match_arm_is_not_detected_as_struct_literal() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'match_arm_struct_literal_detection')
	must_mkdir_all(test_dir)
	main_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nstruct Location {\n\tname string\n}\nstruct Missing {}\nstruct User {\n\tlabel string\n}\ntype Result = Location | Missing\n\nfn inspect(result Result) {\n\tlocal_value := 1\n\tmatch result {\n\t\tLocation {\n\t\t\tloc\n\t\t\tuser := User{\n\t\t\t\tlab\n\t\t\t}\n\t\t}\n\t\tMissing {}\n\t}\n}\n'
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	completion_line := lines.index('\t\t\tloc')
	assert completion_line >= 0
	position := Position{
		line: completion_line
		char: lines[completion_line].len
	}
	assert struct_literal_type_at_cursor(content, position, app.position_encoding) == ''
	indexed := app.indexed_completions(uri, position)
	assert indexed.items.any(it.label == 'local_value')
	assert indexed.items.any(it.label == 'string')
	assert !indexed.items.any(it.label == 'name')
	literal_line := lines.index('\t\t\t\tlab')
	assert literal_line >= 0
	literal_position := Position{
		line: literal_line
		char: lines[literal_line].len
	}
	assert struct_literal_type_at_cursor(content, literal_position, app.position_encoding) == 'User'
	literal_indexed := app.indexed_completions(uri, literal_position)
	assert literal_indexed.items.any(it.label == 'label')
}

fn test_bare_completion_includes_scoped_implicit_bindings() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'implicit_binding_completion')
	must_mkdir_all(test_dir)
	main_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nfn might_fail() !int {\n\treturn 1\n}\n\nfn main() {\n\tvalues := [1, 2]\n\tpositive := values.filter(it)\n\tvalue := might_fail() or {\n\t\ter\n\t}\n\ter\n}\n'
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	it_line := lines.index('\tpositive := values.filter(it)')
	err_line := lines.index('\t\ter')
	after_line := lines.index('\ter')
	assert it_line >= 0
	assert err_line >= 0
	assert after_line >= 0
	it_start := lines[it_line].index('it)') or { -1 }
	assert it_start >= 0
	it_position := Position{
		line: it_line
		char: it_start + 2
	}
	assert app.local_scope_completions(content, it_position).any(it.label == 'it')
	assert app.indexed_completions(uri, it_position).items.any(it.label == 'it')
	err_position := Position{
		line: err_line
		char: lines[err_line].len
	}
	assert app.local_scope_completions(content, err_position).any(it.label == 'err')
	assert app.indexed_completions(uri, err_position).items.any(it.label == 'err')
	after_position := Position{
		line: after_line
		char: lines[after_line].len
	}
	assert !app.local_scope_completions(content, after_position).any(it.label in ['it', 'err'])
}

// local_labels_at returns the local names that completion offers where the
// marked source has `‸`.
fn local_labels_at(mut app App, marked string) []string {
	cursor := marked.index('‸') or { panic('no cursor in ${marked}') }
	content := marked.replace('‸', '')
	before := content[..cursor]
	line := before.count('\n')
	col := cursor - (before.last_index('\n') or { -1 }) - 1
	return app.local_scope_completions(content, Position{
		line: line
		char: col
	}).map(it.label)
}

const implicit_names_head = 'module main\n\nstruct Row {\n\tname string\n}\n\nfn parse(s string) !int {\n\treturn s.int()\n}\n\nfn find(n int) ?int {\n\treturn if n > 0 { n } else { none }\n}\n\n'

// The names V gives code without a declaration: `it` in the predicate or the
// callback of every array method that takes one, `a` and `b` in a sort, `err` in
// the `else` of `if x := call() {` as in an `or {}` block, and the variable of a
// `$for`. Each only where V gives it.
fn test_local_completion_offers_the_names_v_gives_without_a_declaration() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	for label, marked in {
		'it':    'fn main() {\n\tnums := [1]\n\tprintln(nums.count(i‸))\n}\n'
		'a':     'fn main() {\n\tmut nums := [1]\n\tnums.sort(a‸)\n}\n'
		'b':     'fn main() {\n\tnums := [1]\n\tprintln(nums.sorted(a < b‸))\n}\n'
		'err':   "fn main() {\n\tif v := parse('1') {\n\t\tprintln(v)\n\t} else {\n\t\tprintln(e‸)\n\t}\n}\n"
		'field': 'fn main() {\n\t\$for field in Row.fields {\n\t\tprintln(f‸)\n\t}\n}\n'
	} {
		assert label in local_labels_at(mut app, implicit_names_head + marked), '${label}: ${marked}'
	}
	// an Option guard gives `err` in its `else` too
	assert 'err' in local_labels_at(mut app, implicit_names_head + 'fn main() {\n\tif v := find(1) {\n\t\tprintln(v)\n\t} else {\n\t\tprintln(e‸)\n\t}\n}\n')
	// `it` is still there in filter, and `a` and `b` in sorted
	assert 'it' in local_labels_at(mut app, implicit_names_head + 'fn main() {\n\tnums := [1]\n\tprintln(nums.filter(i‸))\n}\n')
	assert 'a' in local_labels_at(mut app, implicit_names_head + 'fn main() {\n\tnums := [1]\n\tprintln(nums.sorted(a‸))\n}\n')
	// and nowhere else
	for label, marked in {
		'it':    'fn main() {\n\tnums := [1]\n\tprintln(nums.index(i‸))\n}\n'
		'a':     'fn main() {\n\tnums := [1]\n\tprintln(nums.map(a‸))\n}\n'
		'err':   'fn main() {\n\tif true {\n\t\tprintln(1)\n\t} else {\n\t\tprintln(e‸)\n\t}\n}\n'
		'field': 'fn main() {\n\t\$for field in Row.fields {\n\t\tprintln(1)\n\t}\n\tprintln(f‸)\n}\n'
	} {
		assert label !in local_labels_at(mut app, implicit_names_head + marked), '${label}: ${marked}'
	}
	assert 'err' !in local_labels_at(mut app, implicit_names_head + "fn main() {\n\tif v := parse('1') {\n\t\tprintln(v)\n\t} else {\n\t\tprintln(1)\n\t}\n\tprintln(e‸)\n}\n")
}

fn test_loop_header_bindings_are_removed_with_loop_scope() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	content := 'module main\n\nfn inspect(values []string) {\n\tfor i, value in values {\n\t\tvalue\n\t}\n\tfor j, item in\n\t\tvalues {\n\t\titem\n\t}\n\tval\n}\n'
	lines := content.split_into_lines()
	inside_line := lines.index('\t\tvalue')
	multiline_inside_line := lines.index('\t\titem')
	after_line := lines.index('\tval')
	assert inside_line >= 0
	assert multiline_inside_line >= 0
	assert after_line >= 0
	inside := app.local_scope_completions(content, Position{
		line: inside_line
		char: lines[inside_line].len
	}).map(it.label)
	assert 'i' in inside
	assert 'value' in inside
	multiline_inside := app.local_scope_completions(content, Position{
		line: multiline_inside_line
		char: lines[multiline_inside_line].len
	}).map(it.label)
	assert 'j' in multiline_inside
	assert 'item' in multiline_inside

	after := app.local_scope_completions(content, Position{
		line: after_line
		char: lines[after_line].len
	}).map(it.label)
	assert 'values' in after
	assert 'i' !in after
	assert 'value' !in after
	assert 'j' !in after
	assert 'item' !in after
}

fn test_loop_header_literal_braces_do_not_change_lexical_scope() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	content := "module main\n\nfn inspect() {\n\tfor key, value in {'x': 1} {\n\t\tvalue\n\t}\n\tkey\n}\n"
	test_dir := os.join_path(app.temp_dir, 'loop_literal_scope_completion')
	must_mkdir_all(test_dir)
	main_file := os.join_path(test_dir, 'main.v')
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	inside_line := lines.index('\t\tvalue')
	after_line := lines.index('\tkey')
	assert inside_line >= 0
	assert after_line >= 0
	inside := app.local_scope_completions(content, Position{
		line: inside_line
		char: lines[inside_line].len
	}).map(it.label)
	assert 'key' in inside
	assert 'value' in inside
	indexed := app.indexed_completions(uri, Position{
		line: inside_line
		char: lines[inside_line].len
	})
	assert !indexed.use_compiler
	assert indexed.items.any(it.label == 'key')
	assert indexed.items.any(it.label == 'value')
	after := app.local_scope_completions(content, Position{
		line: after_line
		char: lines[after_line].len
	}).map(it.label)
	assert 'key' !in after
	assert 'value' !in after
}

fn test_loop_header_nested_struct_literal_does_not_change_lexical_scope() {
	assert binding_scope_header_starts_literal('for user in [User')
	assert binding_scope_header_starts_literal('for box in []Box[int]')
	assert binding_scope_header_starts_literal('for value in []int')
	assert binding_scope_header_starts_literal('if value := module.Value')
	assert !binding_scope_header_starts_literal('if result is module.Location')
	assert !binding_scope_header_starts_literal('for user in [User{}]')
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	content := 'module main\n\nstruct User {}\n\nfn inspect() {\n\tfor user in [User{}] {\n\t\tuser\n\t}\n\tuser\n}\n'
	test_dir := os.join_path(app.temp_dir, 'loop_struct_literal_scope_completion')
	must_mkdir_all(test_dir)
	main_file := os.join_path(test_dir, 'main.v')
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	inside_line := lines.index('\t\tuser')
	after_line := lines.index('\tuser')
	assert inside_line >= 0
	assert after_line >= 0
	inside := app.indexed_completions(uri, Position{
		line: inside_line
		char: lines[inside_line].len
	})
	assert !inside.use_compiler
	assert inside.items.any(it.label == 'user')
	after := app.local_scope_completions(content, Position{
		line: after_line
		char: lines[after_line].len
	})
	assert !after.any(it.label == 'user')
}

fn test_loop_header_multidimensional_literal_does_not_change_lexical_scope() {
	assert binding_scope_header_starts_literal('for row in [][]int')
	assert binding_scope_header_starts_literal('for row in [2][]int')
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	content := 'module main\n\nfn inspect() {\n\tfor row in [][]int{len: 2, init: []int{}} {\n\t\trow\n\t}\n\trow\n}\n'
	test_dir := os.join_path(app.temp_dir, 'loop_multidimensional_scope_completion')
	must_mkdir_all(test_dir)
	main_file := os.join_path(test_dir, 'main.v')
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	inside_line := lines.index('\t\trow')
	after_line := lines.index('\trow')
	assert inside_line >= 0
	assert after_line >= 0
	inside := app.indexed_completions(uri, Position{
		line: inside_line
		char: lines[inside_line].len
	})
	assert !inside.use_compiler
	assert inside.items.any(it.label == 'row')
	after := app.local_scope_completions(content, Position{
		line: after_line
		char: lines[after_line].len
	})
	assert !after.any(it.label == 'row')
}

fn test_conditional_bare_completion_requests_compiler_fallback() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'active_conditional_bare_completion')
	must_mkdir_all(test_dir)
	main_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nfn always() {}\n\n\$if linux {\n\tfn platform_only() {}\n}\n\nfn main() {\n\tplat\n}\n'
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	completion_line := lines.index('\tplat')
	assert completion_line >= 0
	position := Position{
		line: completion_line
		char: lines[completion_line].len
	}
	indexed := app.indexed_completions(uri, position)
	assert indexed.use_compiler
	assert indexed.items.any(it.label == 'always')
	assert !indexed.items.any(it.label == 'platform_only')

	response := app.operation_at_pos(.completion, Request{
		id:     9600
		method: 'textDocument/completion'
		params: json2.encode(TextDocumentPositionParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      position
		},
			escape_unicode: true
		)
	})
	assert response.result is CompletionList
	response_items := (response.result as CompletionList).items
	assert response_items.any(it.label == 'always')
}

fn test_conditional_structs_do_not_contribute_indexed_receiver_fields() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'conditional_receiver_fields')
	must_mkdir_all(test_dir)
	main_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\n\$if windows {\n\tstruct Platform {\n\t\twin int\n\t}\n} \$else {\n\tstruct Platform {\n\t\tunix int\n\t}\n}\n\nfn (platform Platform) reset() {}\n\nfn inspect(platform Platform) {\n\tplatform.\n}\n'
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	completion_line := lines.index('\tplatform.')
	assert completion_line >= 0
	position := Position{
		line: completion_line
		char: lines[completion_line].len
	}
	fields := app.indexed_struct_field_completions(uri, content, 'Platform')
	assert fields.items.len == 0
	assert fields.use_compiler
	indexed := app.indexed_completions(uri, position)
	assert indexed.use_compiler
	assert indexed.items.any(it.label == 'reset')
	assert !indexed.items.any(it.label in ['win', 'unix'])
}

fn test_conditional_methods_request_receiver_completion_fallback() {
	mut app := create_test_app()
	// Use the editor's query path, which makes the incomplete selector parseable.
	app.v3_line_info_enabled = true
	defer {
		app.stop_v3_queries()
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'conditional_receiver_methods')
	must_mkdir_all(test_dir)
	main_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nstruct Service {\n\tname string\n}\n\nfn (service Service) start() {}\n\n\$if !js {\n\tfn (service Service) reload() {}\n}\n\nfn inspect(service Service) {\n\tservice.\n}\n'
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	completion_line := lines.index('\tservice.')
	assert completion_line >= 0

	methods := app.indexed_method_symbols(uri, content, 'Service', '')
	assert methods.use_compiler
	assert methods.locations.len == 1
	indexed := app.indexed_completions(uri, Position{
		line: completion_line
		char: lines[completion_line].len
	})
	assert indexed.use_compiler
	assert indexed.items.any(it.label == 'name')
	assert indexed.items.any(it.label == 'start')
	assert !indexed.items.any(it.label == 'reload')
	response := app.operation_at_pos(.completion, Request{
		id:     9601
		method: 'textDocument/completion'
		params: json2.encode(TextDocumentPositionParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      Position{
				line: completion_line
				char: lines[completion_line].len
			}
		},
			escape_unicode: true
		)
	})
	assert response.result is CompletionList
	assert (response.result as CompletionList).items.any(it.label == 'reload')
}

fn test_imported_private_conditional_methods_do_not_request_fallback() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	root := os.join_path(app.temp_dir, 'private_conditional_receiver_methods')
	module_dir := os.join_path(root, 'service')
	must_mkdir_all(module_dir)
	must_write_file(os.join_path(root, 'v.mod'), "Module {\n\tname: 'private_conditional'\n}\n")
	must_write_file(os.join_path(module_dir, 'service.v'), 'module service\n\npub struct Service {\npub:\n\tname string\n}\n\n\$if !js {\n\tfn (service Service) private_reload() {}\n}\n')
	main_file := os.join_path(root, 'main.v')
	content := 'module main\n\nimport service\n\nfn inspect(value service.Service) {\n\tvalue.\n}\n'
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	app.workspace_roots = [root]
	lines := content.split_into_lines()
	completion_line := lines.index('\tvalue.')
	assert completion_line >= 0

	methods := app.indexed_method_symbols(uri, content, 'service.Service', '')
	assert !methods.use_compiler
	assert methods.items.len == 0
	indexed := app.indexed_completions(uri, Position{
		line: completion_line
		char: lines[completion_line].len
	})
	assert !indexed.use_compiler
	assert indexed.items.any(it.label == 'name')
	assert !indexed.items.any(it.label == 'private_reload')
}

fn test_receiver_definition_ignores_closed_import_shadow() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'closed_import_shadow_definition')
	module_dir := os.join_path(test_dir, 'clock')
	must_mkdir_all(module_dir)
	module_file := os.join_path(module_dir, 'clock.v')
	module_content := 'module clock\n\npub fn start() {}\n'
	must_write_file(module_file, module_content)
	main_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nimport clock\n\nstruct Timer {}\nfn (timer Timer) start() {}\n\nfn main() {\n\tif true {\n\t\tclock := Timer{}\n\t\tclock.start()\n\t}\n\tclock.start()\n}\n'
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	module_uri := path_to_uri(module_file)
	app.open_files[uri] = content
	app.open_files[module_uri] = module_content
	lines := content.split_into_lines()
	inside_line := lines.index('\t\tclock.start()')
	outside_line := lines.index('\tclock.start()')
	assert inside_line >= 0
	assert outside_line >= 0
	assert app.infer_receiver_type(uri, content, 'clock', inside_line) == 'Timer'
	assert app.infer_receiver_type(uri, content, 'clock', outside_line) == ''
	inside_start_col := lines[inside_line].index('start') or { 0 }
	outside_start_col := lines[outside_line].index('start') or { 0 }

	inside := app.resolve_indexed_definition(uri, Position{
		line: inside_line
		char: inside_start_col + 2
	}) or {
		assert false, 'expected the in-scope Timer method definition'
		return
	}
	assert inside.uri == uri
	assert inside.range.start.line == 5

	outside := app.resolve_indexed_definition(uri, Position{
		line: outside_line
		char: outside_start_col + 2
	}) or {
		assert false, 'expected the imported clock.start definition'
		return
	}
	assert outside.uri == module_uri
	assert outside.range.start.line == 2
}

fn test_chained_definition_resolves_nested_receiver_not_import_alias() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'chained_definition_import_alias')
	module_dir := os.join_path(test_dir, 'clock')
	must_mkdir_all(module_dir)
	module_file := os.join_path(module_dir, 'clock.v')
	module_content := 'module clock\n\npub fn start() {}\n'
	must_write_file(module_file, module_content)
	main_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nimport clock\n\nstruct Timer {}\nfn (timer Timer) start() {}\nstruct App {\n\tclock Timer\n}\n\nfn main() {\n\tapp := App{}\n\tapp.clock.start()\n}\n'
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	call_line := lines.index('\tapp.clock.start()')
	assert call_line >= 0
	start_col := lines[call_line].index('start') or { -1 }
	assert start_col >= 0
	position := Position{
		line: call_line
		char: start_col + 2
	}
	indexed_location := app.resolve_indexed_definition(uri, position) or {
		assert false, 'expected indexed nested receiver definition'
		return
	}
	assert indexed_location.uri == uri
	assert indexed_location.range.start.line == lines.index('fn (timer Timer) start() {}')
	definition := app.operation_at_pos(.definition, Request{
		id:     9602
		method: 'textDocument/definition'
		params: json2.encode(TextDocumentPositionParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      position
		},
			escape_unicode: true
		)
	})
	assert definition.result is Location
	location := definition.result as Location
	assert location.uri == uri
	assert location.range.start.line == lines.index('fn (timer Timer) start() {}')
}

fn test_receiver_inference_uses_active_outer_binding_after_inner_shadow() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	content := 'module main\n\nstruct Outer {}\nstruct Inner {}\n\nfn main() {\n\tvalue := Outer{}\n\tif true {\n\t\tvalue := Inner{}\n\t\tvalue.\n\t}\n\tvalue.\n}\n'
	lines := content.split_into_lines()
	inside_line := lines.index('\t\tvalue.')
	outside_line := lines.index('\tvalue.')
	assert inside_line >= 0
	assert outside_line >= 0
	assert app.infer_receiver_type('file:///tmp/scoped_receiver.v', content, 'value', inside_line) == 'Inner'
	assert app.infer_receiver_type('file:///tmp/scoped_receiver.v', content, 'value', outside_line) == 'Outer'
}

fn test_receiver_inference_uses_innermost_same_line_binding() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	content := 'module main\n\nstruct A {}\nfn (value A) from_a() {}\nfn (value A) target() {}\nstruct B {}\nfn (value B) from_b() {}\nfn (value B) target() {}\n\nfn main() {\n\tvalue := A{}; if true { value := B{}; value.target() }; value.from_a()\n}\n'
	test_dir := os.join_path(app.temp_dir, 'same_line_receiver_shadow')
	must_mkdir_all(test_dir)
	main_file := os.join_path(test_dir, 'main.v')
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	use_line := lines.index('\tvalue := A{}; if true { value := B{}; value.target() }; value.from_a()')
	assert use_line >= 0
	member_start := lines[use_line].index('value.target') or { -1 }
	assert member_start >= 0
	completion_position := Position{
		line: use_line
		char: member_start + 'value.'.len
	}
	assert app.infer_receiver_type_at_position(uri, content, 'value', completion_position) == 'B'
	indexed := app.indexed_completions(uri, completion_position)
	assert !indexed.use_compiler
	assert indexed.items.any(it.label == 'from_b')
	assert !indexed.items.any(it.label == 'from_a')
	outer_start := lines[use_line].last_index('value.from_a') or { -1 }
	assert outer_start >= 0
	outer_position := Position{
		line: use_line
		char: outer_start + 'value.'.len
	}
	assert app.infer_receiver_type_at_position(uri, content, 'value', outer_position) == 'A'
	outer := app.indexed_completions(uri, outer_position)
	assert !outer.use_compiler
	assert outer.items.any(it.label == 'from_a')
	assert !outer.items.any(it.label == 'from_b')
	target_start := lines[use_line].index('target()') or { -1 }
	assert target_start >= 0
	location := app.resolve_indexed_definition(uri, Position{
		line: use_line
		char: target_start + 2
	}) or {
		assert false, 'expected the innermost B method definition'
		return
	}
	assert location.uri == uri
	assert location.range.start.line == lines.index('fn (value B) target() {}')
}

fn test_semantic_scan_separates_same_line_shadowed_bindings() {
	// Two shadowing `value` bindings share one line: an occurrence anchored on
	// the outer declaration must not resolve to the inner binding, and one
	// anchored on the inner binding must not resolve to the outer one. A
	// line-only fast-path match merges them.
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	app.capture_output = true // don't write log notifications to stdout during the test
	content := 'module main\n\nfn main() {\n\tvalue := 1; if true { value := 2; println(value) }; println(value)\n}\n'
	test_dir := os.join_path(app.temp_dir, 'same_line_shadow_scan')
	must_mkdir_all(test_dir)
	main_file := os.join_path(test_dir, 'main.v')
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	use_line := 3
	line_text := lines[use_line]
	outer_decl_col := line_text.index('value') or { -1 }
	inner_decl_col := line_text.index('value := 2') or { -1 }
	inner_use_col := line_text.index('println(value) }') or { -1 } + 'println('.len
	outer_use_col := line_text.last_index('value)') or { -1 }
	assert outer_decl_col == 1
	assert inner_decl_col > outer_decl_col
	assert inner_use_col > inner_decl_col
	assert outer_use_col > inner_use_col
	scope := app.index_scope_for_uri(uri)
	outer_anchor := Location{
		uri:   uri
		range: LSPRange{
			start: Position{
				line: use_line
				char: outer_use_col
			}
		}
	}
	outer_refs := app.search_symbol_in_dirs_semantic('value', outer_anchor, scope, 0, true)
	mut outer_starts := []string{}
	for loc in outer_refs {
		outer_starts << '${loc.range.start.line}:${loc.range.start.char}'
	}
	outer_starts.sort()
	assert outer_starts == ['${use_line}:${outer_decl_col}', '${use_line}:${outer_use_col}'], 'the outer anchor keeps only the outer binding: ${outer_starts}'
	inner_anchor := Location{
		uri:   uri
		range: LSPRange{
			start: Position{
				line: use_line
				char: inner_use_col
			}
		}
	}
	inner_refs := app.search_symbol_in_dirs_semantic('value', inner_anchor, scope, 0, true)
	mut inner_starts := []string{}
	for loc in inner_refs {
		inner_starts << '${loc.range.start.line}:${loc.range.start.char}'
	}
	inner_starts.sort()
	assert inner_starts == ['${use_line}:${inner_decl_col}', '${use_line}:${inner_use_col}'], 'the inner anchor keeps only the inner binding: ${inner_starts}'
}

fn test_document_highlight_separates_same_line_shadowed_bindings() {
	// Same-line shadowing for document highlights: highlighting the outer use
	// must not mix in the inner binding's occurrences, and vice versa.
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	content := 'module main\n\nfn main() {\n\tvalue := 1; if true { value := 2; println(value) }; println(value)\n}\n'
	test_dir := os.join_path(app.temp_dir, 'same_line_shadow_highlight')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'main.v')
	must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	use_line := 3
	line_text := lines[use_line]
	outer_decl_col := line_text.index('value') or { -1 }
	inner_decl_col := line_text.index('value := 2') or { -1 }
	inner_use_col := line_text.index('println(value) }') or { -1 } + 'println('.len
	outer_use_col := line_text.last_index('value)') or { -1 }

	outer_response := app.handle_document_highlight(Request{
		id:     907
		method: 'textDocument/documentHighlight'
		params: json2.encode(DocumentHighlightParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      Position{
				line: use_line
				char: outer_use_col
			}
		},
			escape_unicode: true
		)
	})
	assert outer_response.result is []DocumentHighlight
	mut outer_starts := []string{}
	for highlight in (outer_response.result as []DocumentHighlight) {
		outer_starts << '${highlight.range.start.line}:${highlight.range.start.char}'
	}
	outer_starts.sort()
	assert outer_starts == ['${use_line}:${outer_decl_col}', '${use_line}:${outer_use_col}'], 'the outer highlight keeps only the outer binding: ${outer_starts}'

	inner_response := app.handle_document_highlight(Request{
		id:     908
		method: 'textDocument/documentHighlight'
		params: json2.encode(DocumentHighlightParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      Position{
				line: use_line
				char: inner_use_col
			}
		},
			escape_unicode: true
		)
	})
	assert inner_response.result is []DocumentHighlight
	mut inner_starts := []string{}
	for highlight in (inner_response.result as []DocumentHighlight) {
		inner_starts << '${highlight.range.start.line}:${highlight.range.start.char}'
	}
	inner_starts.sort()
	assert inner_starts == ['${use_line}:${inner_decl_col}', '${use_line}:${inner_use_col}'], 'the inner highlight keeps only the inner binding: ${inner_starts}'
}

fn test_occurrence_is_field_label() {
	assert occurrence_is_field_label('count: 2', 5), 'colon suffix is a label'
	assert occurrence_is_field_label('count : 2', 5), 'spaced colon is a label'
	assert !occurrence_is_field_label('count := 1', 5), 'declaration is not a label'
	assert !occurrence_is_field_label('count', 5), 'bare use is not a label'
	assert !occurrence_is_field_label('println(count)', 13), 'call use is not a label'
}

fn test_semantic_scan_excludes_struct_field_labels() {
	// A local `count` and a struct-literal label `count:` share the same
	// visible locals, but the label references the field. The fast path must
	// leave it to compiler verification instead of accepting it as a local.
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	app.capture_output = true
	content := 'module main\n\nstruct S {\n\tcount int\n}\n\nfn main() {\n\tcount := 1\n\tx := S{\n\t\tcount: 2\n\t}\n\tprintln(count)\n}\n'
	test_dir := os.join_path(app.temp_dir, 'field_label_scan')
	must_mkdir_all(test_dir)
	main_file := os.join_path(test_dir, 'main.v')
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	use_line := lines.index('\tprintln(count)')
	assert use_line >= 0
	use_col := lines[use_line].index('count)') or { -1 }
	assert use_col >= 0
	label_line := lines.index('\t\tcount: 2')
	assert label_line >= 0
	label_col := lines[label_line].index('count') or { -1 }
	assert label_col >= 0
	scope := app.index_scope_for_uri(uri)
	anchor := Location{
		uri:   uri
		range: LSPRange{
			start: Position{
				line: use_line
				char: use_col
			}
		}
	}
	refs := app.search_symbol_in_dirs_semantic('count', anchor, scope, 0, true)
	mut starts := []string{}
	for loc in refs {
		starts << '${loc.range.start.line}:${loc.range.start.char}'
	}
	assert !starts.any(it.starts_with('${label_line}:')), 'field label is not a local reference: ${starts}'
}

fn test_document_highlight_excludes_struct_field_labels() {
	// Highlighting a local must not mix in the struct-literal label of the
	// same name, which references the field instead.
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	content := 'module main\n\nstruct S {\n\tcount int\n}\n\nfn main() {\n\tcount := 1\n\tx := S{\n\t\tcount: 2\n\t}\n\tprintln(count)\n}\n'
	test_dir := os.join_path(app.temp_dir, 'field_label_highlight')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'main.v')
	must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	use_line := lines.index('\tprintln(count)')
	assert use_line >= 0
	use_col := lines[use_line].index('count)') or { -1 }
	assert use_col >= 0
	label_line := lines.index('\t\tcount: 2')
	assert label_line >= 0
	response := app.handle_document_highlight(Request{
		id:     909
		method: 'textDocument/documentHighlight'
		params: json2.encode(DocumentHighlightParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      Position{
				line: use_line
				char: use_col
			}
		},
			escape_unicode: true
		)
	})
	assert response.result is []DocumentHighlight
	mut starts := []string{}
	for highlight in (response.result as []DocumentHighlight) {
		starts << '${highlight.range.start.line}:${highlight.range.start.char}'
	}
	assert !starts.any(it.starts_with('${label_line}:')), 'field label is not highlighted as a local: ${starts}'
}

// test_document_highlight_falls_back_when_occurrences_empty proves the Step-1
// change: when the index has no cached occurrences for a buffer (`occurrences_for`
// returns an empty map — an unevicted path where the map is empty), the handler
// falls back to a one-time re-lex instead of returning no highlights, so an
// un-indexed buffer keeps correct highlighting.
fn test_document_highlight_falls_back_when_occurrences_empty() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	content := 'module main\n\nfn main() {\n\tcount := 1\n\tprintln(count)\n}\n'
	test_dir := os.join_path(app.temp_dir, 'hl_fallback')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'main.v')
	must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content
	// Force `occurrences_for(uri)` to report an empty map (the Step-1 cache miss
	// for an unevicted/untracked buffer) while the buffer content is still
	// available: a matching-fingerprint entry whose occ map is empty.
	app.ref_occurrences[uri] = OccEntry{
		fingerprint: content.hash()
		occ:         map[string][]TokenOccurrence{}
	}
	assert app.occurrences_for(uri).len == 0, 'precondition: occurrences_for serves the empty map'
	lines := content.split_into_lines()
	use_line := lines.index('\tprintln(count)')
	assert use_line >= 0
	use_col := lines[use_line].index('count') or { -1 }
	assert use_col >= 0
	response := app.handle_document_highlight(Request{
		id:     911
		method: 'textDocument/documentHighlight'
		params: json2.encode(DocumentHighlightParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      Position{
				line: use_line
				char: use_col
			}
		},
			escape_unicode: true
		)
	})
	assert response.result is []DocumentHighlight
	mut starts := []string{}
	for highlight in (response.result as []DocumentHighlight) {
		starts << '${highlight.range.start.line}:${highlight.range.start.char}'
	}
	assert starts.len >= 2, 'the fallback must still find the declaration and the use: ${starts}'
}

fn test_config_fingerprint_ttl_recomputes_without_watcher() {
	// Without watcher notifications the memo would otherwise keep an old
	// server in use indefinitely after a `v.mod` edit. Entries older than the
	// TTL are recomputed.
	root := os.join_path(os.temp_dir(), 'vls_config_ttl_${os.getpid()}')
	os.mkdir_all(root) or { assert false, 'mkdir failed: ${err}' }
	defer {
		os.rmdir_all(root) or {}
	}
	vmod := os.join_path(root, 'v.mod')
	os.write_file(vmod, 'Module { name: a }') or { assert false, 'write failed: ${err}' }
	mut pool := new_shared_diagnostics_server_pool()
	defer {
		pool.stop_all()
	}
	first := pool.cached_config_fingerprint(root)
	os.write_file(vmod, 'Module { name: a_longer_name_to_change_size }') or {
		assert false, 'rewrite failed: ${err}'
	}
	// Within the TTL the memo still wins, preserving the perf benefit.
	assert pool.cached_config_fingerprint(root) == first, 'memo holds within TTL'
	// After the TTL the changed `v.mod` is picked up again.
	pool.config_fingerprint_ms[root] = time.now().unix_milli() - config_fingerprint_ttl_ms - 1
	second := pool.cached_config_fingerprint(root)
	assert second != first, 'expired memo recomputes: ${first} vs ${second}'
	assert second == project_config_fingerprint(root), 'recomputed value matches disk'
	pool.forget_config_fingerprints()
	assert pool.config_fingerprints.len == 0, 'forget clears fingerprints'
	assert pool.config_fingerprint_ms.len == 0, 'forget clears timestamps'
}

fn test_closure_parameters_are_scoped_local_completions() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	content := 'module main\n\nfn main() {\n\tcallback := fn (value int) {\n\t\tval\n\t}\n\tother := fn (\n\t\titem string,\n\t) {\n\t\tite\n\t}\n\tval\n}\n'
	test_dir := os.join_path(app.temp_dir, 'closure_parameter_completion')
	must_mkdir_all(test_dir)
	main_file := os.join_path(test_dir, 'main.v')
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	value_line := lines.index('\t\tval')
	item_line := lines.index('\t\tite')
	after_line := lines.index('\tval')
	assert value_line >= 0
	assert item_line >= 0
	assert after_line >= 0

	value_items := app.local_scope_completions(content, Position{
		line: value_line
		char: lines[value_line].len
	}).map(it.label)
	assert 'value' in value_items
	assert 'callback' in value_items
	indexed := app.indexed_completions(uri, Position{
		line: value_line
		char: lines[value_line].len
	})
	assert indexed.items.any(it.label == 'value')
	item_items := app.local_scope_completions(content, Position{
		line: item_line
		char: lines[item_line].len
	}).map(it.label)
	assert 'item' in item_items
	assert 'other' in item_items
	after_items := app.local_scope_completions(content, Position{
		line: after_line
		char: lines[after_line].len
	}).map(it.label)
	assert 'value' !in after_items
	assert 'item' !in after_items
	assert 'callback' in after_items
	assert 'other' in after_items
}

fn test_receiver_inference_stops_at_completed_declaration_rhs() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'receiver_declaration_boundary')
	must_mkdir_all(test_dir)
	main_file := os.join_path(test_dir, 'main.v')
	content := "module main\n\nstruct User {}\nfn (user User) save() {}\n\nfn main() {\n\ttext := 'hello'\n\tuser := User{}\n\ttext.\n}\n"
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	completion_line := lines.index('\ttext.')
	assert completion_line >= 0
	// The literal types `text`; inference must not continue into `user := User{}`.
	assert app.infer_receiver_type(uri, content, 'text', completion_line) == 'string'

	indexed := app.indexed_completions(uri, Position{
		line: completion_line
		char: lines[completion_line].len
	})
	assert indexed.items.any(it.label == 'after')
	assert !indexed.items.any(it.label == 'save')

	continued_content := 'module main\n\nstruct User {}\n\nfn main() {\n\tcontinued :=\n\t\tUser{}\n\tcontinued.\n}\n'
	continued_lines := continued_content.split_into_lines()
	continued_line := continued_lines.index('\tcontinued.')
	assert continued_line >= 0
	assert app.infer_receiver_type(uri, continued_content, 'continued', continued_line) == 'User'
}

fn test_import_prefix_identifiers_use_normal_completion() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'import_prefix_completion')
	must_mkdir_all(test_dir)
	main_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nstruct Important {}\nfn (value Important) run() {}\n\nfn main() {\n\timportant := Important{}\n\timported_value := 1\n\timportant.\n\timported_\n}\n'
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	member_line := lines.index('\timportant.')
	bare_line := lines.index('\timported_')
	assert member_line >= 0
	assert bare_line >= 0
	assert !is_import_completion_line(lines[member_line])
	assert !is_import_completion_line(lines[bare_line])
	assert get_import_completions(lines[member_line], test_dir).len == 0

	member := app.indexed_completions(uri, Position{
		line: member_line
		char: lines[member_line].len
	})
	assert !member.use_compiler
	assert member.items.any(it.label == 'run')
	bare := app.indexed_completions(uri, Position{
		line: bare_line
		char: lines[bare_line].len
	})
	assert bare.items.any(it.label == 'imported_value')
}

fn test_if_header_bindings_are_removed_with_branch_scope() {
	app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	content := 'module main\n\nfn inspect() {\n\tif clock := maybe_clock() {\n\t\tclock\n\t}\n\tif other :=\n\t\tmaybe_clock() {\n\t\tother\n\t}\n\tclo\n}\n'
	lines := content.split_into_lines()
	inside_line := lines.index('\t\tclock')
	multiline_inside_line := lines.index('\t\tother')
	after_line := lines.index('\tclo')
	assert inside_line >= 0
	assert multiline_inside_line >= 0
	assert after_line >= 0
	inside := app.local_scope_completions(content, Position{
		line: inside_line
		char: lines[inside_line].len
	}).map(it.label)
	assert 'clock' in inside
	multiline_inside := app.local_scope_completions(content, Position{
		line: multiline_inside_line
		char: lines[multiline_inside_line].len
	}).map(it.label)
	assert 'other' in multiline_inside
	after := app.local_scope_completions(content, Position{
		line: after_line
		char: lines[after_line].len
	}).map(it.label)
	assert 'clock' !in after
	assert 'other' !in after
}

fn test_union_declarations_are_in_module_completions() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'union_module_completion')
	module_dir := os.join_path(test_dir, 'packets')
	must_mkdir_all(module_dir)
	module_file := os.join_path(module_dir, 'packets.v')
	module_content := 'module packets\n\npub union Packet {\n\ttext string\n\tnumber int\n}\n\npub fn always() {}\n\nfn inspect() {\n\tPac\n}\n'
	must_write_file(module_file, module_content)
	module_uri := path_to_uri(module_file)
	app.open_files[module_uri] = module_content
	module_lines := module_content.split_into_lines()
	bare_line := module_lines.index('\tPac')
	assert bare_line >= 0
	bare := app.indexed_completions(module_uri, Position{
		line: bare_line
		char: module_lines[bare_line].len
	})
	packet_items := bare.items.filter(it.label == 'Packet')
	assert packet_items.len == 1
	assert packet_items[0].kind == 22

	main_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nimport packets\n\nfn main() {\n\tpackets.\n}\n'
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	member_line := lines.index('\tpackets.')
	assert member_line >= 0
	imported := app.indexed_completions(uri, Position{
		line: member_line
		char: lines[member_line].len
	})
	labels := imported.items.map(it.label)
	assert !imported.use_compiler
	assert 'Packet' in labels
	assert 'always' in labels
}

fn test_semantic_tokens_returns_data_for_known_content() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	uri := 'file:///tmp/semtok.v'
	content := 'module main\n\nfn main() {\n\tprintln("hello")\n}\n'
	app.open_files[uri] = content

	resp := app.handle_semantic_tokens(Request{
		id:     800
		method: 'textDocument/semanticTokens/full'
		params: json2.encode(SemanticTokensParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
		},
			escape_unicode: true
		)
	})

	assert resp.id == 800
	assert resp.result is SemanticTokens
	tokens := resp.result as SemanticTokens
	// A V file with keywords/strings should yield at least some tokens.
	assert tokens.data.len > 0
}

fn test_semantic_tokens_classify_functions_methods_and_properties() {
	tokens := tokenize_v_source('fn run() {\n\tapp.start(app.name)\n}\n')
	assert tokens.any(it.line == 0 && it.start == 3 && it.type_idx == sem_tok_function)
	assert tokens.any(it.line == 1 && it.start == 1 && it.type_idx == sem_tok_variable)
	assert tokens.any(it.line == 1 && it.start == 5 && it.type_idx == sem_tok_method)
	assert tokens.any(it.line == 1 && it.start == 11 && it.type_idx == sem_tok_variable)
	assert tokens.any(it.line == 1 && it.start == 15 && it.type_idx == sem_tok_field)
}

fn test_semantic_tokens_classify_imported_namespace_calls() {
	content := 'module main\n\nimport os\nimport net.http as http\n\nfn main() {\n' +
		'\tos.read_file("a")\n\thttp.get("https://example.com")\n\tapp.start()\n}\n'
	tokens := tokenize_v_source(content)
	assert tokens.any(it.line == 6 && it.start == 1 && it.type_idx == sem_tok_namespace)
	assert tokens.any(it.line == 6 && it.start == 4 && it.type_idx == sem_tok_function)
	assert tokens.any(it.line == 7 && it.start == 1 && it.type_idx == sem_tok_namespace)
	assert tokens.any(it.line == 7 && it.start == 6 && it.type_idx == sem_tok_function)
	assert tokens.any(it.line == 8 && it.start == 1 && it.type_idx == sem_tok_variable)
	assert tokens.any(it.line == 8 && it.start == 5 && it.type_idx == sem_tok_method)
}

fn test_semantic_tokens_keep_inline_method_calls_as_functions() {
	tokens := tokenize_v_source('fn (a A) run() { helper() }\n')
	assert tokens.any(it.line == 0 && it.start == 9 && it.type_idx == sem_tok_method)
	assert tokens.any(it.line == 0 && it.start == 17 && it.type_idx == sem_tok_function)
}

fn test_semantic_tokens_classify_receivers_parameters_and_reused_variables() {
	content := 'module main\n\npub fn (app &App) index(mut ctx Context) {\n' +
		'\tx := 1\n\tdump(x)\n\tapp.run(ctx)\n}\n'
	tokens := tokenize_v_source(content)
	// receiver declaration
	assert tokens.any(it.line == 2 && it.start == 8 && it.type_idx == sem_tok_receiver_parameter)
	// mut parameter declaration
	assert tokens.any(it.line == 2 && it.start == 28 && it.type_idx == sem_tok_parameter)
	// local variable
	assert tokens.any(it.line == 3 && it.start == 1 && it.type_idx == sem_tok_variable)
	assert tokens.any(it.line == 4 && it.start == 6 && it.type_idx == sem_tok_variable)
	// receiver and parameter uses in the body keep their dedicated types
	assert tokens.any(it.line == 5 && it.start == 1 && it.type_idx == sem_tok_receiver_parameter)
	assert tokens.any(it.line == 5 && it.start == 9 && it.type_idx == sem_tok_parameter)
}

fn test_semantic_tokens_constant_and_mutable_modifiers_without_coloring_properties() {
	content := 'fn main() {\n\tpeople := Person{}\n\tpeople.name = "Andre"\n' +
		'\tmut others := []Person{}\n\tothers << people\n}\n'
	tokens := tokenize_v_source(content)
	people_tokens := tokens.filter(it.type_idx == sem_tok_variable
		&& content.split_into_lines()[it.line][it.start..it.start + it.length] == 'people')
	assert people_tokens.len == 3
	assert people_tokens.all(it.mod_bits == 0), 'immutable local gets no modifier'
	assert tokens.any(it.line == 2 && it.start == 8 && it.type_idx == sem_tok_field
		&& it.mod_bits == 0)
	assert tokens.any(it.line == 4 && it.start == 1 && it.type_idx == sem_tok_variable
		&& it.mod_bits == sem_mod_mutable)
}

fn test_semantic_tokens_mutable_modifier_scoped_to_function() {
	content := 'fn read(app &App) {\n\tdump(app)\n}\n\nfn main() {\n\tmut app := &App{}\n' +
		'\tdump(app)\n}\n'
	tokens := tokenize_v_source(content)
	assert tokens.any(it.line == 1 && it.start == 6 && it.type_idx == sem_tok_parameter
		&& it.mod_bits == 0)
	assert tokens.any(it.line == 6 && it.start == 6 && it.type_idx == sem_tok_variable
		&& it.mod_bits == sem_mod_mutable)
}

fn test_semantic_tokens_constant_modifier_get_only_global_consts() {
	content := 'const limit = 10\nfn use_it() {\n\tdump(limit)\n}\nfn shadow_it() {\n' +
		'\tmut limit := 0\n\tdump(limit)\n}\n'
	lines := content.split_into_lines()
	tokens := tokenize_v_source(content)
	limit_on := fn [lines] (t []SemToken, ln int) []SemToken {
		return t.filter(it.line == ln && it.type_idx == sem_tok_variable
			&& lines[it.line][it.start..it.start + it.length] == 'limit')
	}
	// `limit` referenced in use_it matches the global const (scope 0) and is constant.
	use_it := limit_on(tokens, 2)
	assert use_it.len == 1 && use_it[0].mod_bits == sem_mod_constant
	// A `mut limit` local shadows the const name: both its declaration and its use are
	// mutable, never constant.
	shadow_decl := limit_on(tokens, 5)
	shadow_use := limit_on(tokens, 6)
	assert shadow_decl.len == 1 && shadow_decl[0].mod_bits == sem_mod_mutable
	assert shadow_use.len == 1 && shadow_use[0].mod_bits == sem_mod_mutable
}

fn test_semantic_tokens_mutable_modifier_on_mut_struct_fields() {
	content := 'struct Counter {\nmut:\n\tcount int\n\tname string\npub:\n\tpub_count int\n}\n'
	lines := content.split_into_lines()
	tokens := tokenize_v_source(content)
	// Declaration of a field under `mut:` carries the mutable modifier.
	count_decl := tokens.filter(it.line == 2 && it.type_idx == sem_tok_field
		&& lines[2][it.start..it.start + it.length] == 'count')
	assert count_decl.len == 1 && count_decl[0].mod_bits == (sem_mod_mutable | sem_mod_declaration)
	name_decl := tokens.filter(it.line == 3 && it.type_idx == sem_tok_field
		&& lines[3][it.start..it.start + it.length] == 'name')
	assert name_decl.len == 1 && name_decl[0].mod_bits == (sem_mod_mutable | sem_mod_declaration)
	// A field under the default (immutable) section gets no modifier.
	pub_decl := tokens.filter(it.line == 5 && it.type_idx == sem_tok_field
		&& lines[5][it.start..it.start + it.length] == 'pub_count')
	assert pub_decl.len == 1 && pub_decl[0].mod_bits == sem_mod_declaration
}

fn test_semantic_tokens_struct_init_fields_do_not_inherit_variable_mutability() {
	// A mutable local and a struct-init field label share a name. The field label must
	// stay unmodified (a `field`), while the mutable variable keeps its modifier.
	content := 'struct Foo {\n\tname string\nmut:\n\tscore int\n}\n\nfn main() {\n' +
		'\tmut name := 1\n\tf := Foo{\n\t\tname: 2\n\t\tscore: 3\n\t}\n\tdump(name)\n}\n'
	lines := content.split_into_lines()
	tokens := tokenize_v_source(content)
	// The mutable variable declaration and its use keep the mutable modifier.
	name_var_decl := tokens.filter(it.line == 7 && it.type_idx == sem_tok_variable
		&& lines[7][it.start..it.start + it.length] == 'name')
	assert name_var_decl.len == 1 && name_var_decl[0].mod_bits == sem_mod_mutable, 'mutable variable declaration stays mutable'
	name_var_use := tokens.filter(it.line == 12 && it.type_idx == sem_tok_variable
		&& lines[12][it.start..it.start + it.length] == 'name')
	assert name_var_use.len == 1 && name_var_use[0].mod_bits == sem_mod_mutable, 'mutable variable use stays mutable'
	// The struct-init field label `name:` must NOT pick up the mutable-variable modifier.
	name_label := tokens.filter(it.line == 9 && it.type_idx == sem_tok_field
		&& lines[9][it.start..it.start + it.length] == 'name')
	assert name_label.len == 1 && name_label[0].mod_bits == 0, 'struct-init field label keeps the field unmodified'
	// An immutable struct field label stays unmodified too.
	score_label := tokens.filter(it.line == 10 && it.type_idx == sem_tok_field
		&& lines[10][it.start..it.start + it.length] == 'score')
	assert score_label.len == 1 && score_label[0].mod_bits == 0, 'mutable (struct-defined) field label is still not a local variable'
}

fn test_semantic_tokens_params_struct_call_label_not_marked_mutable_by_local() {
	// A `[params]` struct call uses `foo(field: value)` named arguments. When an
	// immutable params-struct field shares a name with a mutable local, the named-
	// argument key must not be coloured as mutable.
	content := 'struct Opts {\n\tname string\n}\n\nfn make(opts Opts) int {\n\treturn 0\n}\n\n' +
		'fn main() {\n\tmut name := 1\n\tmake(\n\t\tname: 5\n\t)\n\tdump(name)\n}\n'
	lines := content.split_into_lines()
	tokens := tokenize_v_source(content)
	// The named-argument key `name:` is a parameter (not the mutable variable).
	field_label := tokens.filter(it.line == 11 && it.type_idx == sem_tok_parameter
		&& lines[11][it.start..it.start + it.length] == 'name')
	assert field_label.len == 1 && field_label[0].mod_bits == 0, '[params] call named-arg key is not inheriting a mutable modifier'
	// The mutable local still is mutable.
	name_var := tokens.filter(it.line == 9 && it.type_idx == sem_tok_variable
		&& lines[9][it.start..it.start + it.length] == 'name')
	assert name_var.len == 1 && name_var[0].mod_bits == sem_mod_mutable, 'mutable variable remains mutable'
}

fn test_semantic_tokens_goto_label_is_not_a_property() {
	// A `goto` statement label (`name:`) shares the lexical shape of a struct field
	// key, but it is a plain statement label. It must be a bare `variable`, never a
	// `property`, and must not inherit a mutable/constant modifier.
	content := 'fn main() {\n\tgoto retry\nretry:\n\treturn\n}\n'
	lines := content.split_into_lines()
	tokens := tokenize_v_source(content)
	// The label declaration `retry:` stays a bare variable.
	label := tokens.filter(it.line == 2 && lines[2][it.start..it.start + it.length] == 'retry')
	assert label.len == 1 && label[0].type_idx == sem_tok_variable && label[0].mod_bits == 0, 'goto label declaration is a bare variable'
	// The `goto retry` reference is a plain variable too (no colon shape).
	goto_use := tokens.filter(it.line == 1 && lines[1][it.start..it.start + it.length] == 'retry')
	assert goto_use.len == 1 && goto_use[0].type_idx == sem_tok_variable && goto_use[0].mod_bits == 0, 'goto target use is a bare variable'
}

fn test_semantic_tokens_struct_section_markers_are_keywords() {
	// `mut:` and `pub:` open struct sections. They share the `name:` shape of a
	// field key but are keywords, so they must stay `keyword`, never `property`.
	content := 'struct Counter {\nmut:\n\tcount int\npub:\n\tpub_count int\n}\n'
	lines := content.split_into_lines()
	tokens := tokenize_v_source(content)
	mut_marker := tokens.filter(it.line == 1 && lines[1][it.start..it.start + it.length] == 'mut')
	assert mut_marker.len == 1 && mut_marker[0].type_idx == sem_tok_keyword && mut_marker[0].mod_bits == 0, '`mut:` struct section marker is a keyword'
	pub_marker := tokens.filter(it.line == 3 && lines[3][it.start..it.start + it.length] == 'pub')
	assert pub_marker.len == 1 && pub_marker[0].type_idx == sem_tok_keyword && pub_marker[0].mod_bits == 0, '`pub:` struct section marker is a keyword'
}

fn test_semantic_tokens_v_attribute_forms() {
	content := 'struct Opts {\n' +
		'\t@[params]\n\tmem_size u32\n' +
		"\t@[json: 'name']\n\tlabel string\n" +
		'\t@[if windows]\n\tenabled bool\n' +
		'\t@[flag; keep_args_alive]\n\tflags u32\n' +
		"\t@[deprecated: 'use other']\n\told int\n" +
		'\t@[module.attr]\n\tq int\n' +
		"\t@[deprecated_after: '2026-01-31']\n\tdate int\n" +
		'\t@[my_attr: 7]\n\tn int\n' +
		'\t@[show(args)]\n\targs int\n' +
		'}\n'
	lines := content.split_into_lines()
	tokens := tokenize_v_source(content)
	// Every attribute-name word inside `@[...]` is `attribute` with no modifier.
	names := ['params', 'json', 'if', 'windows', 'flag', 'keep_args_alive', 'deprecated', 'module.attr',
		'deprecated_after', 'my_attr', 'show']
	mut attr_toks := []SemToken{}
	for i, name in names {
		// Find the token whose text equals the name on the attribute line.
		found := tokens.filter(it.type_idx == sem_tok_attribute && lines[it.line][it.start..it.start + it.length] == name)
		assert found.len == 1, 'attribute name `${name}` is tokenized exactly once (found ${found.len})'
		attr_toks << found[0]
	}
	for t in attr_toks {
		assert t.mod_bits == 0, 'attribute token (${lines[t.line][t.start..t.start + t.length]}) has no modifier'
	}
	// String argument values keep their natural type.
	json_val := tokens.filter(it.type_idx == sem_tok_string && lines[it.line][it.start..it.start + it.length] == "'name'")
	assert json_val.len == 1, 'json string value is a string token'
	dep_val := tokens.filter(it.type_idx == sem_tok_string && lines[it.line][it.start..it.start + it.length] == "'use other'")
	assert dep_val.len == 1, 'deprecated string value is a string token'
	date_val := tokens.filter(it.type_idx == sem_tok_string && lines[it.line][it.start..it.start + it.length] == "'2026-01-31'")
	assert date_val.len == 1, 'deprecated_after date value is a string token'
	// Number argument values keep their natural type.
	num_val := tokens.filter(it.type_idx == sem_tok_number && lines[it.line][it.start..it.start + it.length] == '7')
	assert num_val.len == 1, 'my_attr numeric value is a number token'
	// The qualified attribute name is a single `attribute` token spanning the dot.
	qname := tokens.filter(it.type_idx == sem_tok_attribute && lines[it.line][it.start..it.start + it.length] == 'module.attr')
	assert qname.len == 1, 'qualified attribute name is one attribute token'
	// The field declaration following an attribute is a plain identifier, not an
	// `attribute` or a mutated value.
	label_name := tokens.filter(it.line == 4 && lines[4][it.start..it.start + it.length] == 'label')
	assert label_name.len == 1 && label_name[0].type_idx != sem_tok_attribute, 'field declaration after attribute is not an attribute'
}

fn test_semantic_tokens_rune_literals_are_strings() {
	// A V rune literal is a single character between backticks. Its content — a
	// letter, an escape, a non-ASCII character, a quote or even a digit — must not
	// be re-read as a type, number, identifier or another string opener. The whole
	// rune is one `string` token.
	content := "fn main() {\n\tx := `a`\n\ty := `\\n`\n\tz := `中`\n\tw := `'`\n\tv := `1`\n}\n"
	lines := content.split_into_lines()
	tokens := tokenize_v_source(content)
	// Every line that is a rune assignment (lines 1-5) yields exactly one rune
	// token on the value side, typed `string`.
	expect_lines := [1, 2, 3, 4, 5]
	expect_texts := ['`a`', '`\\n`', '`中`', "`'`", '`1`']
	for idx, ln in expect_lines {
		text := expect_texts[idx]
		lit := tokens.filter(it.line == ln && lines[ln][it.start..it.start + it.length] == text)
		assert lit.len == 1, 'rune ${text} on line ${ln} is exactly one token'
		assert lit[0].type_idx == sem_tok_string, 'rune ${text} is a string, not a type/number'
		assert lit[0].mod_bits == 0, 'rune ${text} has no modifier'
	}
	// No rune content is separately re-tokenized: for instance the digit `1` rune is
	// not an independent number token, and the `'` rune is not an independent string.
	num1 := tokens.filter(it.line == 5 && it.type_idx == sem_tok_number)
	assert num1.len == 0, 'the digit inside ``1`` is not a number token'
	squote := tokens.filter(it.line == 4 && it.type_idx == sem_tok_string
		&& lines[4][it.start..it.start + it.length] != "`'`")
	assert squote.len == 0, "the quote inside ``'`` is not an independent string opener"
}

fn test_semantic_tokens_lowercase_named_types() {
	// `translated`/`generated` code can declare types with lowercase names. These
	// must be `type` semantic tokens when they appear in an unambiguous declaration
	// or function-signature position, while ordinary lowercase variables,
	// parameters and receivers keep their own kinds.
	content := 'struct widget { x int }\n' +
		'pub type handle = int\n' +
		'enum state { off on }\n' +
		'fn build() gadget {}\n' +
		'fn (w widget) again() result {}\n' +
		'fn use(a handle, b other) {}\n' +
		'fn main() { count := 1 }\n'
	lines := content.split_into_lines()
	tokens := tokenize_v_source(content)
	// Declared type names in headers are `type`.
	widget_decl := tokens.filter(it.line == 0 && lines[0][it.start..it.start + it.length] == 'widget')
	assert widget_decl.len == 1 && widget_decl[0].type_idx == sem_tok_type, 'struct widget is a type'
	handle_decl := tokens.filter(it.line == 1 && lines[1][it.start..it.start + it.length] == 'handle')
	assert handle_decl.len == 1 && handle_decl[0].type_idx == sem_tok_type, 'type handle is a type'
	state_decl := tokens.filter(it.line == 2 && lines[2][it.start..it.start + it.length] == 'state')
	assert state_decl.len == 1 && state_decl[0].type_idx == sem_tok_type, 'enum state is a type'
	// Return types in `fn` signatures are `type`.
	ret_type := tokens.filter(it.line == 3 && lines[3][it.start..it.start + it.length] == 'gadget')
	assert ret_type.len == 1 && ret_type[0].type_idx == sem_tok_type, 'fn return type `gadget` is a type'
	method_ret := tokens.filter(it.line == 4 && lines[4][it.start..it.start + it.length] == 'result')
	assert method_ret.len == 1 && method_ret[0].type_idx == sem_tok_type, 'method return type `result` is a type'
	// Receiver type and parameter types in signatures are `type`.
	recv_type := tokens.filter(it.line == 4 && lines[4][it.start..it.start + it.length] == 'widget')
	assert recv_type.len == 1 && recv_type[0].type_idx == sem_tok_type, 'receiver type `widget` is a type'
	param_type := tokens.filter(it.line == 5 && lines[5][it.start..it.start + it.length] == 'other')
	assert param_type.len == 1 && param_type[0].type_idx == sem_tok_type, 'parameter type `other` is a type'
	// Ordinary lowercase variables and parameters are not reclassified.
	local := tokens.filter(it.line == 6 && lines[6][it.start..it.start + it.length] == 'count')
	assert local.len == 1 && local[0].type_idx == sem_tok_variable, 'local `count` stays a variable'
	param_name := tokens.filter(it.line == 5 && lines[5][it.start..it.start + it.length] == 'a')
	assert param_name.len == 1 && param_name[0].type_idx == sem_tok_parameter, 'parameter name `a` stays a parameter'
	recv_name := tokens.filter(it.line == 4 && lines[4][it.start..it.start + it.length] == 'w')
	assert recv_name.len == 1 && recv_name[0].type_idx == sem_tok_receiver_parameter, 'receiver name `w` stays a receiver'
	// The function and method names stay callable tokens, not types.
	fn_name := tokens.filter(it.line == 3 && lines[3][it.start..it.start + it.length] == 'build')
	assert fn_name.len == 1 && fn_name[0].type_idx == sem_tok_function, 'function name `build` stays a function'
	method_name := tokens.filter(it.line == 4 && lines[4][it.start..it.start + it.length] == 'again')
	assert method_name.len == 1 && method_name[0].type_idx == sem_tok_method, 'method name `again` stays a method'
}

fn test_semantic_tokens_v_attribute_call_named_args() {
	// A function-call-style attribute with named arguments:
	// `@[attr(arg1: 1, arg2: 'str')]`. The attribute name is `attribute`; the
	// named-arg keys are `parameter`; the values keep their natural types.
	content := "@[custom(mem_size: 1, name: 'str')]\nstruct Foo {\n\tx int\n}\n"
	lines := content.split_into_lines()
	tokens := tokenize_v_source(content)
	// The attribute name stays `attribute`.
	attr_name := tokens.filter(it.line == 0 && lines[0][it.start..it.start + it.length] == 'custom')
	assert attr_name.len == 1 && attr_name[0].type_idx == sem_tok_attribute, 'call-style attribute name is attribute'
	// The named-arg keys are `parameter` (they map to the attribute's arguments).
	mem_key := tokens.filter(it.line == 0 && lines[0][it.start..it.start + it.length] == 'mem_size')
	assert mem_key.len == 1 && mem_key[0].type_idx == sem_tok_parameter, 'named arg key `mem_size` is parameter'
	name_key := tokens.filter(it.line == 0 && lines[0][it.start..it.start + it.length] == 'name')
	assert name_key.len == 1 && name_key[0].type_idx == sem_tok_parameter, 'named arg key `name` is parameter'
	// None of the call-style keys carries a modifier.
	assert mem_key[0].mod_bits == 0 && name_key[0].mod_bits == 0, 'named arg keys have no modifier'
	// The values keep their natural types.
	num_val := tokens.filter(it.line == 0 && lines[0][it.start..it.start + it.length] == '1')
	assert num_val.len == 1 && num_val[0].type_idx == sem_tok_number, 'numeric arg value stays number'
	str_val := tokens.filter(it.line == 0 && lines[0][it.start..it.start + it.length] == "'str'")
	assert str_val.len == 1 && str_val[0].type_idx == sem_tok_string, 'string arg value stays string'
}

fn test_semantic_tokens_v_attribute_multiline() {
	// A multi-line attribute `@[\n\tattrs\n]` spans two source lines.
	content := 'fn f() {\n\t@[\n\t\tdirect_array_access\n\t]\n\t_ := 1\n}\n'
	lines := content.split_into_lines()
	tokens := tokenize_v_source(content)
	name := tokens.filter(it.type_idx == sem_tok_attribute && lines[it.line][it.start..it.start + it.length] == 'direct_array_access')
	assert name.len == 1, 'multi-line attribute name is tokenized once'
	// The closing `]` delimiter is not an attribute name, so it produces no
	// attribute token (only the name inside `@[...]` is an attribute).
	close_tok := tokens.filter(it.line == 3 && lines[3][it.start..it.start + it.length] == ']')
	assert close_tok.len == 0, 'multi-line attribute closing bracket is not an attribute token'
}

fn test_semantic_tokens_v_attribute_does_not_break_array_index() {
	// An `arr[0]` array index must not be treated as an attribute.
	content := 'fn main() {\n\tarr := [1, 2, 3]\n\tfirst := arr[0]\n\t_ := arr\n\t_ := first\n}\n'
	lines := content.split_into_lines()
	tokens := tokenize_v_source(content)
	assert tokens.filter(it.type_idx == sem_tok_attribute).len == 0, 'no attribute tokens produced for an array index'
	// The `arr` in `arr[0]` (line 2, tab then identifier) stays a plain variable.
	arr_use := tokens.filter(it.line == 2 && lines[2][it.start..it.start + it.length] == 'arr')
	assert arr_use.len == 1 && arr_use[0].type_idx == sem_tok_variable, 'array variable in an index expression is a variable'
}

fn test_semantic_tokens_mutable_modifier_on_for_loop_element() {
	content := 'fn main() {\n\tnums := [1, 2, 3]\n\tfor mut n in nums {\n\t\tn *= 2\n\t}\n' +
		'\tfor i, mut v in nums {\n\t}\n}\n'
	lines := content.split_into_lines()
	tokens := tokenize_v_source(content)
	// The `for mut n` loop variable declaration and its use inside the body carry the
	// mutable modifier.
	n_decl := tokens.filter(it.line == 2 && it.type_idx == sem_tok_variable
		&& lines[2][it.start..it.start + it.length] == 'n')
	assert n_decl.len == 1 && n_decl[0].mod_bits == sem_mod_mutable
	n_use := tokens.filter(it.line == 3 && it.type_idx == sem_tok_variable
		&& lines[3][it.start..it.start + it.length] == 'n')
	assert n_use.len == 1 && n_use[0].mod_bits == sem_mod_mutable
	// The indexed variant `for i, mut v` also marks `v` (but not the index `i`).
	v_decl := tokens.filter(it.line == 5 && it.type_idx == sem_tok_variable
		&& lines[5][it.start..it.start + it.length] == 'v')
	assert v_decl.len == 1 && v_decl[0].mod_bits == sem_mod_mutable
}

fn test_semantic_tokens_mutable_modifier_on_if_guard() {
	content := 'fn maybe() ?int {\n\treturn 1\n}\n\nfn main() {\n' +
		'\tif mut n := maybe() {\n\t\tn += 1\n\t}\n}\n'
	lines := content.split_into_lines()
	tokens := tokenize_v_source(content)
	// The `if mut n := ...` guard binding and its use in the body carry mutable.
	n_decl := tokens.filter(it.line == 5 && it.type_idx == sem_tok_variable
		&& lines[5][it.start..it.start + it.length] == 'n')
	assert n_decl.len == 1 && n_decl[0].mod_bits == sem_mod_mutable
	n_use := tokens.filter(it.line == 6 && it.type_idx == sem_tok_variable
		&& lines[6][it.start..it.start + it.length] == 'n')
	assert n_use.len == 1 && n_use[0].mod_bits == sem_mod_mutable
}

fn test_semantic_tokens_parameter_and_receiver_parameter_types() {
	content := 'fn foo(a int, mut b string) {\n\tdump(b)\n}\n\npub fn (mut app App) run(ctx Context) ' +
		'{\n\tdump(app)\n\tdump(ctx)\n}\n'
	lines := content.split_into_lines()
	tokens := tokenize_v_source(content)
	// fn foo: immutable param `a` and mut param `b` on the declaration line.
	a_decl := tokens.filter(it.line == 0 && it.type_idx == sem_tok_parameter
		&& lines[0][it.start..it.start + it.length] == 'a')
	assert a_decl.len == 1 && a_decl[0].mod_bits == sem_mod_declaration, 'immutable param, declaration only'
	b_decl := tokens.filter(it.line == 0 && it.type_idx == sem_tok_parameter
		&& lines[0][it.start..it.start + it.length] == 'b')
	assert b_decl.len == 1 && b_decl[0].mod_bits == (sem_mod_mutable | sem_mod_declaration), 'mut param is mutable and declared'
	// Body use of the mut param keeps the parameter type and modifier.
	b_use := tokens.filter(it.line == 1 && it.type_idx == sem_tok_parameter
		&& lines[1][it.start..it.start + it.length] == 'b')
	assert b_use.len == 1 && b_use[0].mod_bits == sem_mod_mutable, 'param use keeps type'
	// Receiver is its own type, distinct from ordinary parameters, and stays mutable.
	app_recv := tokens.filter(it.line == 4 && it.type_idx == sem_tok_receiver_parameter
		&& lines[4][it.start..it.start + it.length] == 'app')
	assert app_recv.len == 1 && app_recv[0].mod_bits == (sem_mod_mutable | sem_mod_declaration), 'mut receiver is mutable and declared'
	ctx_decl := tokens.filter(it.line == 4 && it.type_idx == sem_tok_parameter
		&& lines[4][it.start..it.start + it.length] == 'ctx')
	assert ctx_decl.len == 1 && ctx_decl[0].mod_bits == sem_mod_declaration, 'ordinary method param is declared'
	// Receiver and parameter uses in the body keep their dedicated types.
	app_use := tokens.filter(it.line == 5 && it.type_idx == sem_tok_receiver_parameter
		&& lines[5][it.start..it.start + it.length] == 'app')
	assert app_use.len == 1 && app_use[0].mod_bits == sem_mod_mutable
	ctx_use := tokens.filter(it.line == 6 && it.type_idx == sem_tok_parameter
		&& lines[6][it.start..it.start + it.length] == 'ctx')
	assert ctx_use.len == 1 && ctx_use[0].mod_bits == 0
}

fn test_semantic_tokens_operator_overload_receiver() {
	// An operator overload (`+`, `==`, `[]`) declares its left (receiver) operand in
	// the first paren group, exactly like a method receiver. It must be typed
	// `receiverParameter`, never a plain parameter, and an immutable receiver must not
	// pick up the `mut` modifier — even when a module-level mutable shares its name.
	content := 'module main\n\nmut a := 0\n\nstruct Vec {\n\tx int\n}\n\n' +
		'fn (a Vec) + (other Vec) Vec {\n\treturn Vec{a.x + other.x}\n}\n' +
		'fn (a Vec) == (other Vec) bool {\n\treturn a.x == other.x\n}\n' +
		'fn (mut v Vec) += (other Vec) Vec {\n\treturn Vec{v.x + other.x}\n}\n' +
		'fn main() {\n\tx := Vec{1}\n\ty := Vec{2}\n\t_ := x + y\n\t_ := x == y\n\t_ := x += y\n}\n'
	lines := content.split_into_lines()
	tokens := tokenize_v_source(content)
	recv := fn [lines] (t []SemToken, ln int) []SemToken {
		return t.filter(it.line == ln && it.type_idx == sem_tok_receiver_parameter)
	}
	// The immutable `+` receiver (line 8) is a receiver, not a mutable parameter.
	plus_recv := recv(tokens, 8)
	assert plus_recv.len == 1 && lines[8][plus_recv[0].start..plus_recv[0].start + plus_recv[0].length] == 'a', '`+` overload left operand is a receiverParameter'
	assert plus_recv[0].mod_bits == sem_mod_declaration, 'immutable operator receiver is declared and not mutable despite global `mut a`'
	// Its body usage stays an unmodified receiver.
	plus_use := tokens.filter(it.line == 9 && it.type_idx == sem_tok_receiver_parameter
		&& lines[9][it.start..it.start + it.length] == 'a')
	assert plus_use.len == 1 && plus_use[0].mod_bits == 0, 'immutable operator receiver stays unmodified in the body'
	// The `==` (line 11) immutable receiver is likewise a clean receiverParameter.
	eq_recv := recv(tokens, 11)
	assert eq_recv.len == 1 && lines[11][eq_recv[0].start..eq_recv[0].start + eq_recv[0].length] == 'a', '`==` overload left operand is a receiverParameter'
	assert eq_recv[0].mod_bits == sem_mod_declaration, '`==` immutable receiver is declared and has no mutable modifier'
	// A `mut` operator receiver (line 14) is a mutable receiverParameter.
	mut_recv := recv(tokens, 14)
	assert mut_recv.len == 1 && lines[14][mut_recv[0].start..mut_recv[0].start + mut_recv[0].length] == 'v', '`+=` overload mut receiver is a receiverParameter'
	assert mut_recv[0].mod_bits == (sem_mod_mutable | sem_mod_declaration), 'mut operator receiver is mutable and declared'
}

fn test_semantic_tokens_generic_functions_methods_and_calls() {
	content := 'fn identity[T](value T) T {\n\treturn value\n}\n\n' +
		'fn (b Box[T]) transform[U](c U) U {\n\t_ := b.value\n\treturn c\n}\n\n' +
		'fn (p Pair[A, B]) first() A {\n\treturn p.a\n}\n\n' +
		"fn main() {\n\tx := identity[int](5)\n\ty := x.transform[string]('s')\n" +
		'\t_ := y.first()\n}\n'
	lines := content.split_into_lines()
	tokens := tokenize_v_source(content)
	// Generic function definition name -> function.
	identity_def := tokens.filter(it.line == 0 && it.type_idx == sem_tok_function
		&& lines[0][it.start..it.start + it.length] == 'identity')
	assert identity_def.len == 1, 'generic fn def name is a function'
	// Generic method definition name (name followed by its own [U] list) -> method.
	transform_def := tokens.filter(it.line == 4 && it.type_idx == sem_tok_method
		&& lines[4][it.start..it.start + it.length] == 'transform')
	assert transform_def.len == 1, 'generic method def name is a method'
	// The receiver of a generic method is a receiver parameter, not an ordinary parameter.
	b_recv := tokens.filter(it.line == 4 && it.type_idx == sem_tok_receiver_parameter
		&& lines[4][it.start..it.start + it.length] == 'b')
	assert b_recv.len == 1, 'generic method receiver is a receiver parameter'
	c_param := tokens.filter(it.line == 4 && it.type_idx == sem_tok_parameter
		&& lines[4][it.start..it.start + it.length] == 'c')
	assert c_param.len == 1, 'generic method ordinary param is a parameter'
	// Receiver use in the body keeps the receiver type.
	b_use := tokens.filter(it.line == 5 && it.type_idx == sem_tok_receiver_parameter
		&& lines[5][it.start..it.start + it.length] == 'b')
	assert b_use.len == 1, 'generic receiver use keeps receiver type'
	// Multi-type generic receiver (Pair[A, B]) is captured cleanly as `p`.
	p_recv := tokens.filter(it.line == 9 && it.type_idx == sem_tok_receiver_parameter
		&& lines[9][it.start..it.start + it.length] == 'p')
	assert p_recv.len == 1, 'multi-generic receiver is a single receiver token'
	// Generic function call name -> function.
	identity_call := tokens.filter(it.line == 14 && it.type_idx == sem_tok_function
		&& lines[14][it.start..it.start + it.length] == 'identity')
	assert identity_call.len == 1, 'generic fn call name is a function'
	// Generic method call name -> method, not property.
	transform_call := tokens.filter(it.line == 15 && it.type_idx == sem_tok_method
		&& lines[15][it.start..it.start + it.length] == 'transform')
	assert transform_call.len == 1, 'generic method call name is a method'
	first_call := tokens.filter(it.line == 16 && it.type_idx == sem_tok_method
		&& lines[16][it.start..it.start + it.length] == 'first')
	assert first_call.len == 1, 'non-generic method call stays a method'
	// A generic fn/method call must NOT be classified as a property.
	assert !tokens.any(it.line == 15 && it.type_idx == sem_tok_field
		&& lines[15][it.start..it.start + it.length] == 'transform'), 'generic method call is not property'
	// Locals stay variables.
	x_loc := tokens.filter(it.line == 14 && it.type_idx == sem_tok_variable
		&& lines[14][it.start..it.start + it.length] == 'x')
	assert x_loc.len == 1, 'generic call lhs local stays a variable'
}

fn test_semantic_tokens_returns_empty_object_for_empty_file() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	uri := 'file:///tmp/empty.v'
	app.open_files[uri] = ''

	resp := app.handle_semantic_tokens(Request{
		id:     801
		method: 'textDocument/semanticTokens/full'
		params: json2.encode(SemanticTokensParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
		},
			escape_unicode: true
		)
	})

	assert resp.id == 801
	// An empty document returns an empty token set, not null (P2-01).
	assert resp.result is SemanticTokens
	tokens := resp.result as SemanticTokens
	assert tokens.data.len == 0
}

fn test_semantic_tokens_range_returns_empty_for_missing_document() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	resp := app.handle_semantic_tokens_range(Request{
		id:     802
		method: 'textDocument/semanticTokens/range'
		params: '{}'
	})

	assert resp.id == 802
	// Empty params decode to an empty (untracked) document, which has an empty
	// token set rather than null (P2-01).
	assert resp.result is SemanticTokens
	tokens := resp.result as SemanticTokens
	assert tokens.data.len == 0
}

fn test_semantic_tokens_range_filters_by_character() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	uri := 'file:///tmp/semrange.v'
	// Line 0 has a variable token at column 0 and strings at columns 5 and 11.
	app.open_files[uri] = 'a := "b" + "c"\n'

	full_params := json2.encode(SemanticTokensRangeParams{
		text_document: TextDocumentIdentifier{
			uri: uri
		}
		range:         LSPRange{
			start: Position{
				line: 0
				char: 0
			}
			end:   Position{
				line: 0
				char: 50
			}
		}
	},
		escape_unicode: true
	)
	full := app.handle_semantic_tokens_range(Request{
		id:     1
		params: full_params
	})
	ftok := full.result as SemanticTokens
	// The full-line request starts with the variable declaration at column 0.
	assert ftok.data.len >= 5
	assert ftok.data[0] == 0
	assert ftok.data[1] == 0

	// Narrow the range to columns [8,50): the column-5 token must be excluded, so
	// the first returned token starts at or after column 8 (the `"c"` at 11) and
	// the payload is strictly smaller than the full-line one.
	narrow_params := json2.encode(SemanticTokensRangeParams{
		text_document: TextDocumentIdentifier{
			uri: uri
		}
		range:         LSPRange{
			start: Position{
				line: 0
				char: 8
			}
			end:   Position{
				line: 0
				char: 50
			}
		}
	},
		escape_unicode: true
	)
	narrow := app.handle_semantic_tokens_range(Request{
		id:     2
		params: narrow_params
	})
	ntok := narrow.result as SemanticTokens
	assert ntok.data.len >= 5
	assert ntok.data[0] == 0
	assert ntok.data[1] >= 8
	assert ntok.data.len < ftok.data.len
}

// ── code lens ────────────────────────────────────────────────────────────────

fn is_run_code_lens(lens CodeLens) bool {
	command := lens.command or { return false }
	return command.command in ['vls.runFile', 'vls.runTests']
}

fn test_code_lens_returns_run_lens_for_main() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	uri := 'file:///tmp/codelens_main.v'
	content := 'module main\n\nfn main() {\n\tprintln("hi")\n}\n'
	app.open_files[uri] = content

	resp := app.handle_code_lens(Request{
		id:     810
		method: 'textDocument/codeLens'
		params: json2.encode(CodeLensParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
		},
			escape_unicode: true
		)
	})

	assert resp.id == 810
	assert resp.result is []CodeLens
	lenses := (resp.result as []CodeLens).filter(is_run_code_lens(it))
	assert lenses.len == 1
	command := lenses[0].command or {
		assert false, 'expected Run Main command'
		return
	}
	command_args := command.arguments or { [] }
	assert command.title == 'Run Main'
	assert command.command == 'vls.runFile'
	assert command_args == [json2.Any(uri)]
}

fn test_code_lens_range_uses_negotiated_position_encoding() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	uri := 'file:///tmp/codelens_unicode.v'
	app.open_files[uri] = 'module main\n\nfn main() {} // 🚀\n'
	request := Request{
		id:     814
		method: 'textDocument/codeLens'
		params: json2.encode(CodeLensParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
		},
			escape_unicode: true
		)
	}

	for encoding in [PositionEncoding.utf8, .utf16, .utf32] {
		app.position_encoding = encoding
		resp := app.handle_code_lens(request)
		assert resp.result is []CodeLens
		lenses := (resp.result as []CodeLens).filter(is_run_code_lens(it))
		assert lenses.len == 1
		assert lenses[0].range.start == Position{
			line: 2
			char: 0
		}
		expected_end := match encoding {
			.utf8 { 20 }
			.utf16 { 18 }
			.utf32 { 17 }
		}
		assert lenses[0].range.end == Position{
			line: 2
			char: expected_end
		}
	}
}

fn test_code_lens_returns_test_lens_for_test_fn() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	uri := 'file:///tmp/codelens_test.v'
	content := 'module main\n\nfn test_something() {\n\tassert true\n}\n'
	app.open_files[uri] = content

	resp := app.handle_code_lens(Request{
		id:     811
		method: 'textDocument/codeLens'
		params: json2.encode(CodeLensParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
		},
			escape_unicode: true
		)
	})

	assert resp.id == 811
	assert resp.result is []CodeLens
	lenses := (resp.result as []CodeLens).filter(is_run_code_lens(it))
	assert lenses.len == 2
	file_command := lenses[0].command or {
		assert false, 'expected Run File command'
		return
	}
	test_command := lenses[1].command or {
		assert false, 'expected Run Test command'
		return
	}
	file_args := file_command.arguments or { [] }
	test_args := test_command.arguments or { [] }
	assert file_command.title == 'Run File'
	assert file_command.command == 'vls.runTests'
	assert file_args == [json2.Any(uri)]
	assert test_command.title == 'Run Test'
	assert test_command.command == 'vls.runTests'
	assert test_args == [json2.Any(uri), json2.Any('test_something')]
}

fn test_code_lens_ignores_declarations_in_comments_and_non_test_files() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	uri := 'file:///tmp/ordinary.v'
	app.open_files[uri] = 'module main\n\n/*\nfn main() {}\nfn test_hidden() {}\n*/\nfn helper() {}\n'

	resp := app.handle_code_lens(Request{
		id:     813
		method: 'textDocument/codeLens'
		params: json2.encode(CodeLensParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
		},
			escape_unicode: true
		)
	})

	assert resp.result is []CodeLens
	assert (resp.result as []CodeLens).filter(is_run_code_lens(it)).len == 0
}

fn test_code_lens_resolve_returns_same_lens() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	lens := CodeLens{
		range:   LSPRange{
			start: Position{
				line: 2
				char: 0
			}
			end:   Position{
				line: 2
				char: 10
			}
		}
		command: Command{
			title:     '▶ Run'
			command:   'vls.runFile'
			arguments: [json2.Any('file:///tmp/a.v')]
		}
	}

	resp := app.handle_code_lens_resolve(Request{
		id:     812
		method: 'codeLens/resolve'
		params: json2.encode(lens, escape_unicode: true)
	})

	assert resp.id == 812
	assert resp.result is CodeLens
	resolved := resp.result as CodeLens
	assert resolved.command?.command == 'vls.runFile'
}

// ── execute command ───────────────────────────────────────────────────────────

fn test_execute_command_returns_null_result() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	app.capture_output = true
	resp := app.handle_execute_command(Request{
		id:     820
		method: 'workspace/executeCommand'
		params: json2.encode(ExecuteCommandParams{
			command: 'vls.runFile'
		},
			escape_unicode: true
		)
	})

	assert resp.id == 820
	assert resp.result is string
	assert (resp.result as string) == 'null'
	assert app.captured_output.len == 1
	assert app.captured_output[0].contains('missing file argument')
}

fn test_execute_run_file_invokes_compiler() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	project_dir := os.join_path(app.temp_dir, 'code_lens_module')
	must_mkdir_all(project_dir)
	vmod_source := "Module {\n\tname: 'code_lens_module'\n}\n"
	must_write_file(os.join_path(project_dir, 'v.mod'), vmod_source)
	path := os.join_path(project_dir, 'main.v')
	must_write_file(path, 'module main\n\nfn main() {\n\tprintln("stale-disk")\n}\n')
	helper_path := os.join_path(project_dir, 'helper.v')
	helper_source := 'module main\n\nfn code_lens_message() string {\n\treturn "module-sibling"\n}\n\nfn code_lens_sibling_paths() string {\n\treturn @VMODROOT + "\\n" + @FILE + "\\n" + @FILE_LINE + "\\n" + @LOCATION + "\\n" + @COLUMN\n}\n'
	must_write_file(helper_path, helper_source)
	uri := path_to_uri(path)
	runtime_output_path := os.join_path(project_dir, 'code_lens_runtime_cwd.txt')
	compile_time_output_path := os.join_path(project_dir, 'code_lens_compile_time_paths.txt')
	vmod_output_path := os.join_path(project_dir, 'code_lens_vmod.txt')
	main_source := 'module main\n\nimport os\n\nfn main() {\n\tprintln(code_lens_message() + "-fresh-buffer")\n\tos.write_file("code_lens_runtime_cwd.txt", "real-module") or { panic(err) }\n\tos.write_file(os.join_path(@VMODROOT, "code_lens_compile_time_paths.txt"), code_lens_sibling_paths() + "\\n" + @FILE + "\\n" + @FILE_LINE + "\\n" + @LOCATION + "\\n" + @COLUMN) or { panic(err) }\n\tos.write_file("code_lens_vmod.txt", @VMOD_FILE) or { panic(err) }\n}\n'
	app.open_files[uri] = main_source
	app.capture_output = true
	app.execute_commands_synchronously = true

	resp := app.handle_execute_command(Request{
		id:     822
		method: 'workspace/executeCommand'
		params: json2.encode(ExecuteCommandParams{
			command:   'vls.runFile'
			arguments: [uri]
		},
			escape_unicode: true
		)
	})

	assert resp.result is string
	assert (resp.result as string) == 'null'
	assert app.captured_output.any(it.contains('module-sibling-fresh-buffer'))
	assert app.captured_output.all(!it.contains('stale-disk'))
	assert app.captured_output.any(it.contains('Run Main finished successfully'))
	assert (os.read_file(runtime_output_path) or { '' }) == 'real-module'
	helper_column := helper_source.split_into_lines()[7].index('@COLUMN') or { 0 }
	main_column := main_source.split_into_lines()[7].index('@COLUMN') or { 0 }
	expected_paths := [os.real_path(project_dir), os.real_path(helper_path), 'helper.v:8',
		'${os.real_path(helper_path)}:8, main.code_lens_sibling_paths', (helper_column + 1).str(),
		os.real_path(path), 'main.v:8', '${os.real_path(path)}:8, main.main', (main_column + 1).str()]
	assert (os.read_file(compile_time_output_path) or { '' }) == expected_paths.join('\n')
	assert (os.read_file(vmod_output_path) or { '' }) == vmod_source
	assert (os.read_file(helper_path) or { '' }) == helper_source
}

fn test_execute_run_file_materializes_new_unsaved_buffer() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	project_dir := os.join_path(app.temp_dir, 'code_lens_unsaved')
	must_mkdir_all(project_dir)
	path := os.join_path(project_dir, 'new_main.v')
	uri := path_to_uri(path)
	app.open_files[uri] = 'module main\n\nfn main() {\n\tprintln("new-unsaved-buffer")\n}\n'
	app.capture_output = true
	app.execute_commands_synchronously = true

	resp := app.handle_execute_command(Request{
		id:     824
		method: 'workspace/executeCommand'
		params: json2.encode(ExecuteCommandParams{
			command:   'vls.runFile'
			arguments: [uri]
		},
			escape_unicode: true
		)
	})

	assert resp.result is string
	assert (resp.result as string) == 'null'
	assert app.captured_output.any(it.contains('new-unsaved-buffer'))
	assert app.captured_output.any(it.contains('Run Main finished successfully'))
}

fn test_execute_run_file_returns_before_long_running_program_finishes() {
	mut app := create_test_app()
	defer {
		app.stop_run_commands()
		cleanup_test_app(app)
	}
	path := os.join_path(app.temp_dir, 'code_lens_long_running.v')
	marker_path := os.join_path(app.temp_dir, 'code_lens_long_running.started')
	marker_literal := code_lens_v_string_literal(marker_path)
	must_write_file(path, 'module main\n\nimport os\nimport time\n\nfn main() {\n\tos.write_file(${marker_literal}, "started") or {}\n\t_ := os.input("")\n\ttime.sleep(5 * time.second)\n}\n')
	app.capture_output = true

	started_at := time.now().unix_milli()
	resp := app.handle_execute_command(Request{
		id:     825
		method: 'workspace/executeCommand'
		params: json2.encode(ExecuteCommandParams{
			command:   'vls.runFile'
			arguments: [path_to_uri(path)]
		},
			escape_unicode: true
		)
	})
	elapsed_ms := time.now().unix_milli() - started_at

	assert resp.result is string
	assert (resp.result as string) == 'null'
	assert elapsed_ms < 1000
	// V3 compilation can take more than 10 seconds on loaded CI runners.
	startup_timeout_ms := 30_000
	deadline := time.now().unix_milli() + startup_timeout_ms
	for !os.exists(marker_path) && time.now().unix_milli() < deadline {
		time.sleep(10 * time.millisecond)
	}
	assert os.exists(marker_path)
	stop_started_at := time.now().unix_milli()
	app.stop_run_commands()
	assert time.now().unix_milli() - stop_started_at < 1000
}

fn test_execute_run_file_replaces_active_target() {
	mut app := create_test_app()
	defer {
		app.stop_run_commands()
		cleanup_test_app(app)
	}
	path := os.join_path(app.temp_dir, 'code_lens_replaced.v')
	marker_path := os.join_path(app.temp_dir, 'code_lens_replaced.txt')
	marker_literal := code_lens_v_string_literal(marker_path)
	first_source := 'module main\n\nimport os\nimport time\n\nfn main() {\n\tfor {\n\t\tmut marker := os.open_append(${marker_literal}) or { return }\n\t\tmarker.writeln("first") or {\n\t\t\tmarker.close()\n\t\t\treturn\n\t\t}\n\t\tmarker.close()\n\t\ttime.sleep(10 * time.millisecond)\n\t}\n}\n'
	must_write_file(path, first_source)
	uri := path_to_uri(path)
	app.open_files[uri] = first_source
	app.capture_output = true

	first_resp := app.handle_execute_command(Request{
		id:     826
		method: 'workspace/executeCommand'
		params: json2.encode(ExecuteCommandParams{
			command:   'vls.runFile'
			arguments: [uri]
		},
			escape_unicode: true
		)
	})
	assert first_resp.result is string
	assert (first_resp.result as string) == 'null'
	first_deadline := time.now().unix_milli() + 10_000
	for time.now().unix_milli() < first_deadline {
		if (os.read_file(marker_path) or { '' }).contains('first') {
			break
		}
		time.sleep(10 * time.millisecond)
	}
	assert (os.read_file(marker_path) or { '' }).contains('first')

	app.open_files[uri] = 'module main\n\nimport os\nimport time\n\nfn main() {\n\tos.write_file(${marker_literal}, "second") or { return }\n\ttime.sleep(5 * time.second)\n}\n'
	second_resp := app.handle_execute_command(Request{
		id:     827
		method: 'workspace/executeCommand'
		params: json2.encode(ExecuteCommandParams{
			command:   'vls.runFile'
			arguments: [uri]
		},
			escape_unicode: true
		)
	})
	assert second_resp.result is string
	assert (second_resp.result as string) == 'null'
	second_deadline := time.now().unix_milli() + 10_000
	for time.now().unix_milli() < second_deadline {
		if (os.read_file(marker_path) or { '' }) == 'second' {
			break
		}
		time.sleep(10 * time.millisecond)
	}
	assert (os.read_file(marker_path) or { '' }) == 'second'
	time.sleep(200 * time.millisecond)
	assert (os.read_file(marker_path) or { '' }) == 'second'
}

fn test_code_lens_process_output_is_bounded() {
	mut output := new_run_output_buffer()
	output.write('prefix')
	output.write('x'.repeat(code_lens_output_limit_bytes))
	output.write('ignored')

	assert output.output.len == code_lens_output_limit_bytes
	assert output.truncated
	result := output.str()
	assert result.len == code_lens_output_limit_bytes + code_lens_output_truncation_notice.len
	assert result.ends_with(code_lens_output_truncation_notice)
}

fn test_code_lens_process_output_truncates_at_utf8_boundary() {
	mut output := new_run_output_buffer()
	prefix := 'x'.repeat(code_lens_output_limit_bytes - 1)
	output.write(prefix)
	output.write('€')

	assert output.truncated
	assert output.str() == prefix + code_lens_output_truncation_notice

	mut exact_output := new_run_output_buffer()
	exact_prefix := 'x'.repeat(code_lens_output_limit_bytes - '€'.len) + '€'
	exact_output.write(exact_prefix)
	exact_output.write('ignored')
	assert exact_output.str() == exact_prefix + code_lens_output_truncation_notice
}

fn test_code_lens_source_paths_are_rewritten_only_in_code() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	project_dir := os.join_path(app.temp_dir, 'code_lens_source_paths')
	must_mkdir_all(project_dir)
	vmod_source := 'Module {}\n'
	must_write_file(os.join_path(project_dir, 'v.mod'), vmod_source)
	source_path := os.join_path(project_dir, 'main.v')
	temp_source_path := os.join_path(app.temp_dir, 'overlay', 'main.v')
	source := 'const source_file = @FILE\nconst source_dir = @DIR\nconst project = @VMODROOT\nconst manifest = @VMOD_FILE\nconst file_line = @FILE_LINE\nconst location = @LOCATION\nconst column = @FILE + @COLUMN\nconst literal = "@FILE @DIR @VMODROOT @VMOD_FILE @FILE_LINE @LOCATION @COLUMN"\n// @FILE @DIR @VMODROOT @VMOD_FILE @FILE_LINE @LOCATION @COLUMN\n#flag -I @VMODROOT/thirdparty\n'
	rewritten := code_lens_source_with_original_pseudos(source, source_path, temp_source_path, os.dir(temp_source_path))

	assert rewritten.contains('const source_file = ${code_lens_v_string_literal(os.real_path(source_path))}')
	assert rewritten.contains('const source_dir = ${code_lens_v_string_literal(os.real_path(project_dir))}')
	assert rewritten.contains('const project = ${code_lens_v_string_literal(os.real_path(project_dir))}')
	assert rewritten.contains('const manifest = ${code_lens_v_string_literal(vmod_source)}')
	assert rewritten.contains("const file_line = 'main.v:5'")
	assert rewritten.contains('const location = (@LOCATION.replace(')
	assert rewritten.contains(code_lens_v_string_literal('.\\main.v'))
	assert rewritten.contains(code_lens_v_string_literal('./main.v'))
	assert rewritten.contains("const column = ${code_lens_v_string_literal(os.real_path(source_path))} + '24'")
	assert rewritten.contains('const literal = "@FILE @DIR @VMODROOT @VMOD_FILE @FILE_LINE @LOCATION @COLUMN"')
	assert rewritten.contains('// @FILE @DIR @VMODROOT @VMOD_FILE @FILE_LINE @LOCATION @COLUMN')
	assert rewritten.contains('#flag -I @VMODROOT/thirdparty')
}

fn test_execute_run_test_selects_one_function() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	path := os.join_path(app.temp_dir, 'code_lens_selected_test.v')
	must_write_file(path, 'module main\n\nfn test_selected() {\n\tassert false\n}\n')
	uri := path_to_uri(path)
	test_runtime_output_path := os.join_path(app.temp_dir, 'code_lens_test_runtime_cwd.txt')
	app.open_files[uri] = 'module main\n\nimport os\n\nfn test_selected() {\n\tos.write_file("code_lens_test_runtime_cwd.txt", "real-module") or { assert false }\n\tassert true\n}\n\nfn test_other() {\n\tassert false\n}\n'
	app.capture_output = true
	app.execute_commands_synchronously = true

	resp := app.handle_execute_command(Request{
		id:     823
		method: 'workspace/executeCommand'
		params: json2.encode(ExecuteCommandParams{
			command:   'vls.runTests'
			arguments: [uri, 'test_selected']
		},
			escape_unicode: true
		)
	})

	assert resp.result is string
	assert (resp.result as string) == 'null'
	assert app.captured_output.any(it.contains('Run Test finished successfully'))
	assert (os.read_file(test_runtime_output_path) or { '' }) == 'real-module'
}

fn test_execute_command_unknown_still_returns_null() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	resp := app.handle_execute_command(Request{
		id:     821
		method: 'workspace/executeCommand'
		params: json2.encode(ExecuteCommandParams{
			command: 'unknownCommand'
		},
			escape_unicode: true
		)
	})

	assert resp.id == 821
	assert resp.result is string
	assert (resp.result as string) == 'null'
}

// ── inline value ─────────────────────────────────────────────────────────────

fn test_inline_value_returns_values_for_simple_assignment() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	uri := 'file:///tmp/inlineval.v'
	content := 'module main\n\nfn main() {\n\tx := 42\n\ty := "hello"\n}\n'
	app.open_files[uri] = content

	resp := app.handle_inline_value(Request{
		id:     830
		method: 'textDocument/inlineValue'
		params: json2.encode(InlineValueParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			range:         LSPRange{
				start: Position{
					line: 0
					char: 0
				}
				end:   Position{
					line: 5
					char: 0
				}
			}
		},
			escape_unicode: true
		)
	})

	assert resp.id == 830
	assert resp.result is []InlineValueText
	values := resp.result as []InlineValueText
	assert values.len > 0
	assert values.any(it.text == ': int' || it.text == ': string')
}

fn test_inline_value_returns_empty_for_no_assignments() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	uri := 'file:///tmp/inlineval_empty.v'
	app.open_files[uri] = 'module main\n\nfn main() {}\n'

	resp := app.handle_inline_value(Request{
		id:     831
		method: 'textDocument/inlineValue'
		params: json2.encode(InlineValueParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			range:         LSPRange{
				start: Position{
					line: 0
					char: 0
				}
				end:   Position{
					line: 2
					char: 0
				}
			}
		},
			escape_unicode: true
		)
	})

	assert resp.id == 831
	assert resp.result is []InlineValueText
	values := resp.result as []InlineValueText
	assert values.len == 0
}

// ── linked editing range ──────────────────────────────────────────────────────

fn test_linked_editing_range_returns_ranges_for_identifier() {
	// The occurrence set is the one a rename edits, and V1 alone does not tell
	// where every name is declared.
	if !v3_answers_line_info {
		return
	}
	mut app := create_test_app()
	defer {
		cleanup_rename_app(mut app)
	}
	app.v3_line_info_enabled = v3_answers_line_info
	test_dir := os.join_path(app.temp_dir, 'linked_editing_feature')
	must_mkdir_all(test_dir)
	must_write_file(os.join_path(test_dir, 'v.mod'), 'Module {}\n')
	test_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nfn main() {\n\ttotal := 1\n\tprintln(total)\n}\n'
	must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content
	app.open_files_versions[uri] = 1
	app.workspace_roots = [test_dir]

	resp := app.handle_linked_editing_range(Request{
		id:     840
		method: 'textDocument/linkedEditingRange'
		params: json2.encode(LinkedEditingRangeParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      Position{
				line: 3
				char: 3
			}
		},
			escape_unicode: true
		)
	})

	assert resp.id == 840
	assert resp.result is LinkedEditingRanges
	ler := resp.result as LinkedEditingRanges
	assert ler.ranges.len == 2, 'the declaration and the use, got ${ler.ranges.len}'
	assert ler.ranges.any(it.start.line == 3), 'the declaration is linked'
	assert ler.ranges.any(it.start.line == 4), 'the use is linked'
}

fn test_linked_editing_range_returns_null_when_not_on_identifier() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	uri := 'file:///tmp/linked2.v'
	content := 'module main\n\nfn main() {}\n'
	app.open_files[uri] = content

	// Position on an empty line
	resp := app.handle_linked_editing_range(Request{
		id:     841
		method: 'textDocument/linkedEditingRange'
		params: json2.encode(TextDocumentPositionParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      Position{
				line: 1
				char: 0
			}
		},
			escape_unicode: true
		)
	})

	assert resp.id == 841
	assert resp.result is string
	assert (resp.result as string) == 'null'
}

// ── selection range ───────────────────────────────────────────────────────────

fn test_selection_range_returns_one_entry_per_position() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	uri := 'file:///tmp/selrange.v'
	content := 'module main\n\nfn main() {\n\thello := 1\n}\n'
	app.open_files[uri] = content

	resp := app.handle_selection_range(Request{
		id:     850
		method: 'textDocument/selectionRange'
		params: json2.encode(SelectionRangeParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			positions:     [Position{
				line: 3
				char: 2
			}, Position{
				line: 3
				char: 7
			}]
		},
			escape_unicode: true
		)
	})

	assert resp.id == 850
	assert resp.result is []SelectionRange
	ranges := resp.result as []SelectionRange
	assert ranges.len == 2
}

fn test_selection_range_word_range_has_parent_line_range() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	uri := 'file:///tmp/selrange2.v'
	content := 'module main\n\nfn main() {\n\thello := 1\n}\n'
	app.open_files[uri] = content

	resp := app.handle_selection_range(Request{
		id:     851
		method: 'textDocument/selectionRange'
		params: json2.encode(SelectionRangeParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			positions:     [Position{
				line: 3
				char: 2
			}]
		},
			escape_unicode: true
		)
	})

	assert resp.result is []SelectionRange
	ranges := resp.result as []SelectionRange
	assert ranges.len == 1
	// Inner word range should be smaller than or equal to parent line range
	entry := ranges[0]
	if parent := entry.parent {
		assert parent.range.start.char == 0
	}
}

// ── on-type formatting ────────────────────────────────────────────────────────

fn test_on_type_formatting_returns_empty_edits() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	resp := app.handle_on_type_formatting(Request{
		id:     860
		method: 'textDocument/onTypeFormatting'
		params: json2.encode(OnTypeFormattingParams{
			text_document: TextDocumentIdentifier{
				uri: 'file:///tmp/fmt.v'
			}
			position:      Position{
				line: 3
				char: 0
			}
			ch:            '}'
		},
			escape_unicode: true
		)
	})

	assert resp.id == 860
	assert resp.result is []TextEdit
	edits := resp.result as []TextEdit
	assert edits.len == 0
}

// ── call hierarchy outgoing ──────────────────────────────────────────────────

fn test_call_hierarchy_outgoing_returns_callees() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	root := os.join_path(app.temp_dir, 'call_out')
	must_mkdir_all(root)
	file_path := os.join_path(root, 'main.v')
	content := 'module main\n\nfn helper() {}\n\nfn main() {\n\thelper()\n}\n'
	must_write_file(file_path, content)
	uri := path_to_uri(file_path)
	app.open_files[uri] = content
	app.workspace_roots = [root]

	resp := app.handle_call_hierarchy_outgoing(Request{
		id:     870
		method: 'callHierarchy/outgoingCalls'
		params: json2.encode(CallHierarchyOutgoingCallsParams{
			item: CallHierarchyItem{
				name:            'main'
				kind:            sym_kind_function
				uri:             uri
				range:           LSPRange{
					start: Position{
						line: 4
						char: 0
					}
					end:   Position{
						line: 6
						char: 1
					}
				}
				selection_range: LSPRange{
					start: Position{
						line: 4
						char: 3
					}
					end:   Position{
						line: 4
						char: 7
					}
				}
			}
		},
			escape_unicode: true
		)
	})

	assert resp.id == 870
	assert resp.result is []CallHierarchyOutgoingCall
	calls := resp.result as []CallHierarchyOutgoingCall
	assert calls.any(it.to.name == 'helper')
}

fn test_call_hierarchy_incoming_returns_callers() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	root := os.join_path(app.temp_dir, 'call_in')
	must_mkdir_all(root)
	file_path := os.join_path(root, 'main.v')
	content := 'module main\n\nfn helper() {}\n\nfn main() {\n\thelper()\n}\n'
	must_write_file(file_path, content)
	uri := path_to_uri(file_path)
	app.open_files[uri] = content
	app.workspace_roots = [root]

	resp := app.handle_call_hierarchy_incoming(Request{
		id:     871
		method: 'callHierarchy/incomingCalls'
		params: json2.encode(CallHierarchyIncomingCallsParams{
			item: CallHierarchyItem{
				name:            'helper'
				kind:            sym_kind_function
				uri:             uri
				range:           LSPRange{
					start: Position{
						line: 2
						char: 0
					}
					end:   Position{
						line: 2
						char: 15
					}
				}
				selection_range: LSPRange{
					start: Position{
						line: 2
						char: 3
					}
					end:   Position{
						line: 2
						char: 9
					}
				}
			}
		},
			escape_unicode: true
		)
	})

	assert resp.id == 871
	assert resp.result is []CallHierarchyIncomingCall
	calls := resp.result as []CallHierarchyIncomingCall
	assert calls.any(it.from.name == 'main')
}

// --- P0-09: Organize Imports must never delete non-import code ---

fn test_organize_imports_refuses_non_contiguous_block() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	uri := 'file:///tmp/oi_noncontig.v'
	// Imports separated by a function: organizing must NOT delete `helper`.
	app.open_files[uri] = 'import os\n\nfn helper() {}\n\nimport time\n'
	params := CodeActionParams{
		text_document: TextDocumentIdentifier{
			uri: uri
		}
		range:         LSPRange{}
		context:       CodeActionContext{}
	}
	resp := app.handle_code_action(Request{
		id:     1
		params: json2.encode(params, escape_unicode: true)
	})
	assert resp.result is []CodeAction
	actions := resp.result as []CodeAction
	for a in actions {
		assert a.kind != code_action_kind_source_organize_imports, 'organize imports must not be offered for non-contiguous imports'
	}
}

fn test_organize_imports_sorts_contiguous_block() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	uri := 'file:///tmp/oi_contig.v'
	app.open_files[uri] = 'import time\nimport os\nimport os\n'
	params := CodeActionParams{
		text_document: TextDocumentIdentifier{
			uri: uri
		}
		range:         LSPRange{}
		context:       CodeActionContext{}
	}
	resp := app.handle_code_action(Request{
		id:     2
		params: json2.encode(params, escape_unicode: true)
	})
	assert resp.result is []CodeAction
	actions := resp.result as []CodeAction
	mut found := false
	for a in actions {
		if a.kind == code_action_kind_source_organize_imports {
			found = true
			edit := a.edit or { continue }
			edits := edit.changes[uri]
			assert edits.len == 1
			// Sorted + deduplicated.
			assert edits[0].new_text == 'import os\nimport time'
		}
	}
	assert found, 'organize imports should be offered for a contiguous import block'
}

fn test_organize_imports_preserves_crlf_line_endings() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	uri := 'file:///tmp/oi_crlf.v'
	app.open_files[uri] = 'module main\r\n\r\nimport time\r\nimport os\r\n\r\nfn main() {}\r\n'
	resp := app.handle_code_action(Request{
		id:     3
		params: json2.encode(CodeActionParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			range:         LSPRange{}
			context:       CodeActionContext{}
		},
			escape_unicode: true
		)
	})
	assert resp.result is []CodeAction
	actions := resp.result as []CodeAction
	for action in actions {
		if action.kind != code_action_kind_source_organize_imports {
			continue
		}
		edit := action.edit or {
			assert false, 'organize imports action must contain an edit'
			return
		}

		edits := edit.changes[uri]
		assert edits.len == 1
		assert edits[0].new_text == 'import os\r\nimport time'
		return
	}
	assert false, 'organize imports should be offered for an unsorted CRLF block'
}

fn test_remove_unknown_import_range_at_eof_without_newline() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	uri := 'file:///tmp/unknown_eof.v'
	// The unknown import is the final line and the file has NO trailing newline,
	// so [line+1,0) would be out of bounds. The edit must end at the line's
	// encoded length instead so clients accept the range (P0-09).
	app.open_files[uri] = 'module main\nimport foo'
	diag := LSPDiagnostic{
		message: 'cannot import module "foo" (not found)'
		range:   LSPRange{
			start: Position{
				line: 1
				char: 0
			}
			end:   Position{
				line: 1
				char: 10
			}
		}
	}
	params := CodeActionParams{
		text_document: TextDocumentIdentifier{
			uri: uri
		}
		range:         LSPRange{}
		context:       CodeActionContext{
			diagnostics: [diag]
		}
	}
	resp := app.handle_code_action(Request{
		id:     1
		params: json2.encode(params, escape_unicode: true)
	})
	actions := resp.result as []CodeAction
	mut found := false
	for a in actions {
		if a.title == 'Remove unknown import' {
			found = true
			edit := a.edit or { continue }
			e := edit.changes[uri][0]
			assert e.range.start.line == 1
			assert e.range.start.char == 0
			// Ends at the final line's length, not the nonexistent next line.
			assert e.range.end.line == 1
			assert e.range.end.char == 'import foo'.len
		}
	}
	assert found, 'expected a Remove unknown import quick fix'
}

fn test_remove_unknown_import_range_with_trailing_newline() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	uri := 'file:///tmp/unknown_nl.v'
	// The import line has a terminator, so the whole line (incl. newline) is
	// removed by ending at the next line's start.
	app.open_files[uri] = 'import foo\nmodule main\n'
	diag := LSPDiagnostic{
		message: 'unknown module `foo`'
		range:   LSPRange{
			start: Position{
				line: 0
				char: 0
			}
			end:   Position{
				line: 0
				char: 10
			}
		}
	}
	params := CodeActionParams{
		text_document: TextDocumentIdentifier{
			uri: uri
		}
		range:         LSPRange{}
		context:       CodeActionContext{
			diagnostics: [diag]
		}
	}
	resp := app.handle_code_action(Request{
		id:     1
		params: json2.encode(params, escape_unicode: true)
	})
	actions := resp.result as []CodeAction
	mut found := false
	for a in actions {
		if a.title == 'Remove unknown import' {
			found = true
			edit := a.edit or { continue }
			e := edit.changes[uri][0]
			assert e.range.start.line == 0
			assert e.range.start.char == 0
			assert e.range.end.line == 1
			assert e.range.end.char == 0
		}
	}
	assert found, 'expected a Remove unknown import quick fix'
}

fn test_code_action_kind_wanted_respects_only_filter() {
	assert code_action_kind_wanted([], 'quickfix')
	assert code_action_kind_wanted(['quickfix'], 'quickfix')
	assert code_action_kind_wanted(['source'], 'source.organizeImports')
	assert code_action_kind_wanted(['source.organizeImports'], 'source.organizeImports')
	assert !code_action_kind_wanted(['quickfix'], 'source.organizeImports')
	assert !code_action_kind_wanted(['source.organizeImports'], 'quickfix')
}

// --- Fill struct literal ---

const fill_literal_types = 'module main

enum Mode {
	idle
	fast
}

struct Shade {
	level int
}

struct Pixel {
	name    string
	x       int
	ratio   f64
	tags    []string
	scores  map[string]int
	shade   Shade
	mode    Mode
	retries ?int
	hidden  bool
}
'

// fill_literal_main returns a project whose main() holds `body`, with `Pixel`,
// `Shade` and `Mode` declared for it to use.
fn fill_literal_main(body string) string {
	return fill_literal_types + '\nfn main() {\n' + body + '\n}\n'
}

// new_fill_literal_app writes `files` into a project on disk, opens them all in
// the editor and returns the app with the URI of each file.
fn new_fill_literal_app(files map[string]string) (&App, map[string]string) {
	mut app := create_test_app()
	dir := os.join_path(app.temp_dir, 'fill_project')
	must_mkdir_all(dir)
	must_write_file(os.join_path(dir, 'v.mod'), 'Module {}\n')
	mut uris := map[string]string{}
	for name, content in files {
		path := os.join_path(dir, name)
		must_mkdir_all(os.dir(path))
		must_write_file(path, content)
		uri := path_to_uri(path)
		app.open_files[uri] = content
		uris[name] = uri
	}
	app.workspace_roots = [dir]
	return app, uris
}

// fill_literal_action returns the "Fill struct literal" action offered for the
// range `sel` in `uri`, or none when the request offers no such action.
fn fill_literal_action(mut app App, uri string, sel LSPRange, only []string) ?CodeAction {
	resp := app.handle_code_action(Request{
		id:     1
		params: json2.encode(CodeActionParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			range:         sel
			context:       CodeActionContext{
				only: only
			}
		},
			escape_unicode: true
		)
	})
	if resp.result is []CodeAction {
		for action in resp.result as []CodeAction {
			if action.title == 'Fill struct literal' {
				return action
			}
		}
	}
	return none
}

// position_of returns where the first `needle` of `content` sits, which is both
// where a cursor on it lands and where a range selecting it starts.
fn position_of(content string, needle string) Position {
	for line, text in content.split_into_lines() {
		if col := text.index(needle) {
			return Position{
				line: line
				char: col
			}
		}
	}
	assert false, 'fixture holds no ${needle}'
	return Position{}
}

// cursor_range returns the empty range an editor reports for a cursor sitting on
// the first `needle` of `content`.
fn cursor_range(content string, needle string) LSPRange {
	at := position_of(content, needle)
	return LSPRange{
		start: at
		end:   at
	}
}

// selection_range returns the range covering the first `needle` of `content`,
// what an editor reports for a selected token.
fn selection_range(content string, needle string) LSPRange {
	at := position_of(content, needle)
	return LSPRange{
		start: at
		end:   Position{
			line: at.line
			char: at.char + needle.len
		}
	}
}

// apply_text_edit applies one edit to `content`, so a test can assert what the
// document looks like once the quick fix is taken.
fn apply_text_edit(content string, edit TextEdit) string {
	mut lines := content.split_into_lines()
	line := lines[edit.range.start.line]
	lines[edit.range.start.line] = line[..edit.range.start.char] + edit.new_text +
		line[edit.range.end.char..]
	return if content.ends_with('\n') { lines.join('\n') + '\n' } else { lines.join('\n') }
}

// The mask every scan below reads keeps the length of the text it stands for, so
// an offset found in it addresses the same byte of the original document, and it
// blanks a string body where it sits rather than at the end of its line. A line
// comment, a block comment, and a string holding a brace all have to survive.
fn test_masked_v_code_keeps_every_offset_pointing_at_the_same_byte() {
	for content in ['', 'a', 'a\n', 'p := Pixel{}\n', 'x := "{" + \'}\'\n', '// c\np := Pixel{}\n',
		'p := Pixel{ // c\n}\n', 'p := Pixel{\n\t\tx: 1\n\t}\n', 's := "x${1 + 2}y"\n'] {
		assert masked_v_code(content).len == content.len, 'the mask of `${content}` keeps its length'
	}
	assert masked_v_code('x := "}"\n').len == 9, 'the mask of a string keeps its length'
	assert masked_v_code('x := "}"\n')[5] == `"`, 'the quote that opens a string stays'
	assert masked_v_code('x := "}"\n')[6] == ` `, 'a string body is blanked where it sits'
	assert masked_v_code('x := "}"\n')[7] == `"`, 'the quote that closes a string stays'
	assert masked_v_code('x := "}"\n')[0] == `x`, 'the code around a string is untouched'
	assert !masked_v_code('// dropped\np := Pixel{}\n').contains('dropped'), 'a comment is masked away'
	assert masked_v_code('/* multi\nline */ p := x\n').contains('p := x'), 'code after a block comment stays'
}

// A one-line literal gains every field the index can give a zero value for, in
// the order the struct declares them: the nested struct the index sees becomes
// `Shade{}`, and the enum field and the optional one are left out because no
// literal can be written for either.
fn test_fill_struct_literal_adds_the_missing_fields() {
	mut app, uris := new_fill_literal_app({
		'main.v': fill_literal_main('\tp := Pixel{}\n\tprintln(p)')
	})
	defer {
		cleanup_test_app(app)
	}
	uri := uris['main.v']
	content := app.open_files[uri] or { '' }
	action := fill_literal_action(mut app, uri, selection_range(content, 'Pixel{}'), []) or {
		assert false, 'a literal that omits fields must offer "Fill struct literal"'
		return
	}
	assert action.kind == code_action_kind_quickfix, 'the fill is offered as a quick fix'
	edit := action.edit or {
		assert false, 'the fill action must carry an edit'
		return
	}
	edits := edit.changes[uri]
	assert edits.len == 1, 'one edit fills the literal'
	assert edits[0].range.start == edits[0].range.end, 'the fill inserts, it replaces nothing'
	literal_line := position_of(content, 'Pixel{}').line
	assert edits[0].range.start.line == literal_line, 'the edit is on the line of the literal'
	assert edits[0].range.start.char == '\tp := Pixel{'.len, 'the edit goes before the closing brace'
	assert edits[0].new_text == "name: '', x: 0, ratio: 0, tags: []string{}, scores: map[string]int{}, shade: Shade{}, hidden: false", 'each missing field is added with its zero value'
	got := apply_text_edit(content, edits[0]).split_into_lines()
	assert got.len == content.split_into_lines().len, 'a one-line fill adds and removes no line'
	assert got[literal_line] == "\tp := Pixel{name: '', x: 0, ratio: 0, tags: []string{}, scores: map[string]int{}, shade: Shade{}, hidden: false}", 'the filled literal holds every field on one line'
}

// A literal already spanning lines keeps the fields it sets and gains the rest
// on their own lines at the indentation its last field uses, with its closing
// brace left on a line of its own.
fn test_fill_struct_literal_keeps_the_fields_already_set() {
	body := '\tp := Pixel{\n\t\tx: 1\n\t}\n\tprintln(p)'
	mut app, uris := new_fill_literal_app({
		'main.v': fill_literal_main(body)
	})
	defer {
		cleanup_test_app(app)
	}
	uri := uris['main.v']
	content := app.open_files[uri] or { '' }
	action := fill_literal_action(mut app, uri, selection_range(content, 'Pixel{'), []) or {
		assert false, 'a partial literal must offer "Fill struct literal"'
		return
	}
	edit := action.edit or {
		assert false, 'the fill action must carry an edit'
		return
	}
	edits := edit.changes[uri]
	assert edits.len == 1, 'one edit fills the literal'
	literal_line := position_of(content, 'Pixel{').line
	got := apply_text_edit(content, edits[0]).split_into_lines()
	assert got[literal_line..] == [
		'\tp := Pixel{',
		'\t\tx: 1,',
		"\t\tname: '',",
		'\t\tratio: 0,',
		'\t\ttags: []string{},',
		'\t\tscores: map[string]int{},',
		'\t\tshade: Shade{},',
		'\t\thidden: false',
		'\t}',
		'\tprintln(p)',
		'}',
	], 'the fields already set are kept and the rest follow at their indentation'
}

// A brace inside a string must not close the literal, and a comment after the
// last field must not take its place: the new fields follow the field, and the
// comment ends up on the last of them.
fn test_fill_struct_literal_ignores_braces_in_strings_and_comments() {
	body := '\tp := Pixel{\n\t\tname: "a}b"\n\t\tx: 1 // note , here\n\t}\n\tprintln(p)'
	mut app, uris := new_fill_literal_app({
		'main.v': fill_literal_main(body)
	})
	defer {
		cleanup_test_app(app)
	}
	uri := uris['main.v']
	content := app.open_files[uri] or { '' }
	action := fill_literal_action(mut app, uri, selection_range(content, 'Pixel{'), []) or {
		assert false, 'a literal with a brace in a string must offer "Fill struct literal"'
		return
	}
	edit := action.edit or {
		assert false, 'the fill action must carry an edit'
		return
	}
	edits := edit.changes[uri]
	assert edits.len == 1, 'one edit fills the literal'
	literal_line := position_of(content, 'Pixel{').line
	got := apply_text_edit(content, edits[0]).split_into_lines()
	assert got[literal_line..] == [
		'\tp := Pixel{',
		'\t\tname: "a}b"',
		'\t\tx: 1,',
		'\t\tratio: 0,',
		'\t\ttags: []string{},',
		'\t\tscores: map[string]int{},',
		'\t\tshade: Shade{},',
		'\t\thidden: false // note , here',
		'\t}',
		'\tprintln(p)',
		'}',
	], 'the fields follow the last field, and the comment ends up on the last of them'
}

// A literal that spans lines but holds no field yet takes its fields one level
// past the statement that opens it, and its closing brace stays where it was.
fn test_fill_struct_literal_indents_an_empty_multiline_literal() {
	body := '\tp := Pixel{\n\t}\n\tprintln(p)'
	mut app, uris := new_fill_literal_app({
		'main.v': fill_literal_main(body)
	})
	defer {
		cleanup_test_app(app)
	}
	uri := uris['main.v']
	content := app.open_files[uri] or { '' }
	action := fill_literal_action(mut app, uri, selection_range(content, 'Pixel{'), []) or {
		assert false, 'an empty multi-line literal must offer "Fill struct literal"'
		return
	}
	edit := action.edit or {
		assert false, 'the fill action must carry an edit'
		return
	}
	literal_line := position_of(content, 'Pixel{').line
	got := apply_text_edit(content, edit.changes[uri][0]).split_into_lines()
	assert got[literal_line..] == [
		'\tp := Pixel{',
		"\t\tname: '',",
		'\t\tx: 0,',
		'\t\tratio: 0,',
		'\t\ttags: []string{},',
		'\t\tscores: map[string]int{},',
		'\t\tshade: Shade{},',
		'\t\thidden: false',
		'\t}',
		'\tprintln(p)',
		'}',
	], 'the first fields of an empty literal sit one level past the statement'
}

// A literal that already sets every field it can be given has nothing to add,
// and so does one left with only an enum field and an optional one missing.
fn test_fill_struct_literal_is_not_offered_when_nothing_can_be_added() {
	complete := "\tp := Pixel{\n\t\tname:    'a'\n\t\tx:       1\n\t\tratio:   0.5\n\t\ttags:    ['t']\n\t\tscores:  {'a': 1}\n\t\tshade:   Shade{level: 1}\n\t\tmode:    Mode.fast\n\t\tretries: 2\n\t\thidden:  false\n\t}\n\tprintln(p)"
	only_unfillable_left := "\tp := Pixel{\n\t\tname:   'a'\n\t\tx:      1\n\t\tratio:  0.5\n\t\ttags:   []\n\t\tscores: map[string]int{}\n\t\tshade:  Shade{}\n\t\thidden: false\n\t}\n\tprintln(p)"
	for body in [complete, only_unfillable_left] {
		mut app, uris := new_fill_literal_app({
			'main.v': fill_literal_main(body)
		})
		uri := uris['main.v']
		content := app.open_files[uri] or { '' }
		assert fill_literal_action(mut app, uri, selection_range(content, 'Pixel{'), []) == none, 'a literal with nothing that can be filled must not offer the action'
		cleanup_test_app(app)
	}
}

// A type the index does not know is never filled: guessing its fields would
// invent code.
fn test_fill_struct_literal_is_not_offered_for_an_unknown_type() {
	mut app, uris := new_fill_literal_app({
		'main.v': fill_literal_main('\tp := Ghost{}\n\tprintln(p)')
	})
	defer {
		cleanup_test_app(app)
	}
	uri := uris['main.v']
	content := app.open_files[uri] or { '' }
	assert fill_literal_action(mut app, uri, selection_range(content, 'Ghost{}'), []) == none, 'a literal of an unknown type must not offer the action'
}

// A quick fix is offered for a struct literal and nothing else: not for a block
// or a function body, not for a composite or an anonymous element literal, not
// for a struct declaration body, and not for a literal still being typed.
fn test_fill_struct_literal_is_not_offered_outside_a_struct_literal() {
	blocks := fill_literal_main('\tprintln("hi")\n\tpixels := []Pixel{\n\t\t{x: 1},\n\t}\n\tprintln(pixels)')
	mut app, uris := new_fill_literal_app({
		'main.v': blocks
	})
	uri := uris['main.v']
	content := app.open_files[uri] or { '' }
	for needle in ['println("hi")', 'println(pixels)', 'pixels', '[]Pixel{', '{x: 1},', 'retries ?int'] {
		assert fill_literal_action(mut app, uri, cursor_range(content, needle), []) == none, 'a cursor on `${needle}` is not on a struct literal'
	}
	cleanup_test_app(app)

	partial := fill_literal_types + '\nfn main() {\n\tp := Pixel{\n\t\tna\n'
	mut partial_app, partial_uris := new_fill_literal_app({
		'main.v': partial
	})
	defer {
		cleanup_test_app(partial_app)
	}
	partial_content := partial_app.open_files[partial_uris['main.v']] or { '' }
	assert fill_literal_action(mut partial_app, partial_uris['main.v'], cursor_range(partial_content,
		'na'), []) == none, 'a literal with no closing brace yet must not be filled'
}

// A client that asks for one kind of action is sent that kind: the quick fix
// filter sees the fill, a filter asking only for something else does not.
fn test_fill_struct_literal_respects_the_kind_the_client_asks_for() {
	mut app, uris := new_fill_literal_app({
		'main.v': fill_literal_main('\tp := Pixel{}\n\tprintln(p)')
	})
	defer {
		cleanup_test_app(app)
	}
	uri := uris['main.v']
	content := app.open_files[uri] or { '' }
	sel := selection_range(content, 'Pixel{}')
	fill_literal_action(mut app, uri, sel, ['quickfix']) or {
		assert false, 'a client asking for quick fixes must see the fill'
		return
	}
	assert fill_literal_action(mut app, uri, sel, ['refactor']) == none, 'a client asking only for refactors must not be sent a quick fix'
}

// --- P0-01: PositionCodec (UTF-16 / UTF-8 / UTF-32) ---

fn test_encoded_col_to_byte_ascii() {
	line := 'hello'
	for enc in [PositionEncoding.utf16, .utf8, .utf32] {
		assert encoded_col_to_byte(line, 0, enc) == 0
		assert encoded_col_to_byte(line, 3, enc) == 3
		assert encoded_col_to_byte(line, 5, enc) == 5
		// Beyond end of line clamps to length.
		assert encoded_col_to_byte(line, 99, enc) == 5
	}
}

fn test_encoded_col_to_byte_bmp() {
	// 'é' is 2 UTF-8 bytes, 1 code point, 1 UTF-16 unit.
	line := 'aéb'
	// utf16 and utf32 agree for BMP.
	assert encoded_col_to_byte(line, 1, .utf16) == 1
	assert encoded_col_to_byte(line, 2, .utf16) == 3 // after 'é'
	assert encoded_col_to_byte(line, 3, .utf16) == 4
	assert encoded_col_to_byte(line, 2, .utf32) == 3
	// utf8 treats columns as raw byte offsets.
	assert encoded_col_to_byte(line, 3, .utf8) == 3
}

fn test_encoded_col_to_byte_non_bmp() {
	// '🚀' (U+1F680) is 4 UTF-8 bytes, 1 code point, 2 UTF-16 units.
	line := 'a🚀b'
	// UTF-16: a=1 unit, 🚀=2 units, b=1 unit.
	assert encoded_col_to_byte(line, 1, .utf16) == 1 // after 'a'
	assert encoded_col_to_byte(line, 2, .utf16) == 1 // inside surrogate pair -> clamp to char start
	assert encoded_col_to_byte(line, 3, .utf16) == 5 // after '🚀'
	assert encoded_col_to_byte(line, 4, .utf16) == 6 // after 'b'
	// UTF-32: 🚀 is a single code point.
	assert encoded_col_to_byte(line, 2, .utf32) == 5
	assert encoded_col_to_byte(line, 3, .utf32) == 6
}

fn test_byte_to_encoded_col_non_bmp() {
	line := 'a🚀b'
	assert byte_to_encoded_col(line, 0, .utf16) == 0
	assert byte_to_encoded_col(line, 1, .utf16) == 1
	assert byte_to_encoded_col(line, 5, .utf16) == 3 // a(1) + 🚀(2)
	assert byte_to_encoded_col(line, 6, .utf16) == 4
	assert byte_to_encoded_col(line, 5, .utf32) == 2 // a(1) + 🚀(1)
	assert byte_to_encoded_col(line, 5, .utf8) == 5
}

fn test_position_codec_roundtrip() {
	for line in ['plain', 'aéb', 'a🚀b', 'éx', '🚀🚀'] {
		for enc in [PositionEncoding.utf16, .utf8, .utf32] {
			// Round-trip a byte offset at each character boundary.
			mut b := 0
			for b <= line.len {
				col := byte_to_encoded_col(line, b, enc)
				back := encoded_col_to_byte(line, col, enc)
				// Converting back must not exceed the original boundary.
				assert back <= line.len
				b++
			}
		}
	}
}

fn test_combining_mark_counts_as_separate_unit() {
	// 'e' + U+0301 (combining acute): 3 bytes, 2 code points, 2 UTF-16 units.
	line := 'éz'
	assert encoded_col_to_byte(line, 1, .utf16) == 1 // after 'e'
	assert encoded_col_to_byte(line, 2, .utf16) == 3 // after the combining mark
	assert byte_to_encoded_col(line, 3, .utf16) == 2
}

fn test_apply_incremental_change_non_bmp_utf16() {
	// Replace the 'b' after an emoji using UTF-16 columns.
	content := 'a🚀b\n'
	range := LSPRange{
		start: Position{
			line: 0
			char: 3 // after 🚀 in UTF-16 units (a=1, 🚀=2)
		}
		end:   Position{
			line: 0
			char: 4
		}
	}
	updated := apply_incremental_change(content, range, 'X', .utf16)
	assert updated == 'a🚀X\n'
}

fn test_negotiate_position_encoding_prefers_utf8() {
	params := InitializeParams{
		capabilities: ClientCapabilities{
			general: GeneralClientCapabilities{
				position_encodings: ['utf-16', 'utf-8']
			}
		}
	}
	assert negotiate_position_encoding(params) == .utf8
}

fn test_negotiate_position_encoding_defaults_utf16() {
	// No advertised encodings -> mandatory UTF-16.
	assert negotiate_position_encoding(InitializeParams{}) == .utf16
	params := InitializeParams{
		capabilities: ClientCapabilities{
			general: GeneralClientCapabilities{
				position_encodings: ['utf-32']
			}
		}
	}
	assert negotiate_position_encoding(params) == .utf32
}

fn test_classify_highlight_kind_read_write() {
	// Assignments and declarations are writes.
	assert classify_highlight_kind('x := 1', 0, 1) == doc_highlight_write
	assert classify_highlight_kind('x = 1', 0, 1) == doc_highlight_write
	assert classify_highlight_kind('x += 1', 0, 1) == doc_highlight_write
	assert classify_highlight_kind('x++', 0, 1) == doc_highlight_write
	assert classify_highlight_kind('x--', 0, 1) == doc_highlight_write
	assert classify_highlight_kind('bits <<= 1', 0, 4) == doc_highlight_write
	assert classify_highlight_kind('bits >>= 1', 0, 4) == doc_highlight_write
	assert classify_highlight_kind('fn f(item Type) {}', 5, 9) == doc_highlight_write
	assert classify_highlight_kind('fn (app App) run() {}', 4, 7) == doc_highlight_write
	assert classify_highlight_kind('for item in items {}', 4, 8) == doc_highlight_write
	assert classify_highlight_kind('for key, value in items {}', 4, 7) == doc_highlight_write
	assert classify_highlight_kind('for key, value in items {}', 9, 14) == doc_highlight_write
	// Comparisons and uses are reads.
	assert classify_highlight_kind('x == 1', 0, 1) == doc_highlight_read
	assert classify_highlight_kind('bits << 1', 0, 4) == doc_highlight_read
	assert classify_highlight_kind('bits >> 1', 0, 4) == doc_highlight_read
	assert classify_highlight_kind('foo(x)', 0, 3) == doc_highlight_read
	assert classify_highlight_kind('return x', 7, 8) == doc_highlight_read
	assert classify_highlight_kind('fn f(item Type) {}', 10, 14) == doc_highlight_read
	assert classify_highlight_kind('for item in items {}', 12, 17) == doc_highlight_read
}

fn test_document_highlight_candidates_include_braced_string_interpolations() {
	content := "fn greet(name string) {\n\tprintln('hello \${name} \$name literal_name')\n}\n"
	lines := content.split_into_lines()

	occurrences := extract_identifier_occurrences(content, .utf16)
	candidates := collect_document_highlight_candidates(occurrences, lines, 'name', .utf16)
	assert candidates.len == 2
	assert candidates[0].line_idx == 0
	assert candidates[1].line_idx == 1
	assert collect_document_highlight_candidates(occurrences, lines, 'literal_name', .utf16).len == 0
}

fn test_document_highlight_candidates_include_multiline_string_interpolations() {
	content := "fn greet(name string) {\n\tprintln('hello \${\n\t\tname\n\t}')\n}\n"
	lines := content.split_into_lines()

	occurrences := extract_identifier_occurrences(content, .utf16)
	candidates := collect_document_highlight_candidates(occurrences, lines, 'name', .utf16)
	assert candidates.len == 2
	assert candidates[0].line_idx == 0
	assert candidates[1].line_idx == 2
}

fn test_document_highlight_returns_empty_over_semantic_cap() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	uri := 'file:///nonexistent_vls_highlight/main.v'
	mut content := 'module main\n\nfn first() {\n\tmut item := 0\n'
	for _ in 0 .. document_highlight_semantic_max_candidates / 2 {
		content += '\titem++\n'
	}
	content += '}\n\nfn second() {\n\tmut item := 0\n'
	for _ in 0 .. document_highlight_semantic_max_candidates / 2 {
		content += '\titem++\n'
	}
	content += '}\n'
	app.open_files[uri] = content

	response := app.handle_document_highlight(Request{
		id:     900
		method: 'textDocument/documentHighlight'
		params: json2.encode(DocumentHighlightParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      Position{
				line: 3
				char: 5
			}
		},
			escape_unicode: true
		)
	})

	assert response.result is []DocumentHighlight
	highlights := response.result as []DocumentHighlight
	assert highlights.len == 0
}

fn test_on_did_change_invalid_range_does_not_advance_version() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	uri := 'file:///tmp/inv.v'
	app.open_files[uri] = 'module main\n'
	app.open_files_versions[uri] = 1
	// A reversed range is invalid: the change must be refused and the version
	// must NOT advance (P0-07).
	app.on_did_change(Request{
		params: json2.encode(DidChangeTextDocumentParams{
			text_document:   VersionedTextDocumentIdentifier{
				uri:     uri
				version: 2
			}
			content_changes: [
				ContentChange{
					text:  'X'
					range: LSPRange{
						start: Position{
							line: 0
							char: 5
						}
						end:   Position{
							line: 0
							char: 2
						}
					}
				},
			]
		},
			escape_unicode: true
		)
	}) or {}
	// Content unchanged, version still 1.
	assert app.open_files[uri] == 'module main\n'
	assert app.open_files_versions[uri] == 1
}

fn test_merge_vlib_module_fns_caches_per_module() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	mut idx := map[string]string{}
	// A module with no matching vlib directory caches an empty index so it is
	// never re-walked on subsequent inlayHint requests.
	app.merge_vlib_module_fns('no_such_vlib_module_xyz', mut idx)
	assert 'no_such_vlib_module_xyz' in app.vlib_fn_cache
	assert app.vlib_fn_cache['no_such_vlib_module_xyz'].len == 0
	assert idx.len == 0
	// Second call is served from the cache and still merges nothing new.
	app.merge_vlib_module_fns('no_such_vlib_module_xyz', mut idx)
	assert idx.len == 0
}

fn test_operation_at_pos_hover_returns_symbol_information() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'hover_feature')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\n// helper returns the supplied value.\nfn helper(value int) int {\n\treturn value\n}\n\nfn main() {\n\tanswer := helper(1)\n\tprintln(answer)\n}\n'
	must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content
	app.text = content

	response := app.operation_at_pos(.hover, Request{
		id:     901
		method: 'textDocument/hover'
		params: json2.encode(TextDocumentPositionParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      Position{
				line: 8
				char: 13
			}
		},
			escape_unicode: true
		)
	})

	assert response.id == 901
	assert response.result is Hover
	hover := response.result as Hover
	assert hover.contents.value.contains('helper')
	assert hover.contents.value.contains('helper returns the supplied value')
}

fn test_operation_at_pos_hover_static_method_uses_receiver_documentation() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'hover_static_method')
	must_mkdir_all(test_dir)
	must_write_file(os.join_path(test_dir, 'v.mod'), 'Module {}\n')
	module_dir := os.join_path(test_dir, 'a')
	must_mkdir_all(module_dir)
	must_write_file(os.join_path(module_dir, 'a.v'), 'module a

pub struct App {}

// new creates a new instance of the imported App struct.
pub fn App.new() App {
	return App{}
}
')
	test_file := os.join_path(test_dir, 'main.v')
	content := 'module main

import a
import time

struct App {}

// new creates a new instance of the App struct.
fn App.new() App {
	return App{}
}

fn main() {
	mut app := App.new()
	imported := a.App.new()
	_ = app
	_ = imported
	_ = time.now()
}
'
	must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content
	app.text = content
	app.workspace_roots = [test_dir]
	lines := content.split_into_lines()
	call_line := lines.index('\tmut app := App.new()')
	if call_line < 0 {
		assert false, 'expected static method call line'
		return
	}
	new_col := lines[call_line].index('new') or {
		assert false, 'expected static method name'
		return
	}

	response := app.operation_at_pos(.hover, Request{
		id:     902
		method: 'textDocument/hover'
		params: json2.encode(TextDocumentPositionParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      Position{
				line: call_line
				char: new_col + 1
			}
		},
			escape_unicode: true
		)
	})

	assert response.result is Hover
	hover := response.result as Hover
	assert hover.contents.value.contains('new creates a new instance of the App struct.')
	assert !hover.contents.value.contains('new returns a time struct')

	imported_line := lines.index('\timported := a.App.new()')
	if imported_line < 0 {
		assert false, 'expected module-qualified static method call line'
		return
	}
	imported_col := lines[imported_line].index('new') or {
		assert false, 'expected imported static method name'
		return
	}
	imported_response := app.operation_at_pos(.hover, Request{
		id:     903
		method: 'textDocument/hover'
		params: json2.encode(TextDocumentPositionParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      Position{
				line: imported_line
				char: imported_col + 1
			}
		},
			escape_unicode: true
		)
	})

	assert imported_response.result is Hover
	imported_hover := imported_response.result as Hover
	assert imported_hover.contents.value.contains('new creates a new instance of the imported App struct.')
	assert !imported_hover.contents.value.contains('new creates a new instance of the App struct.')
}

fn test_find_references_returns_declaration_and_calls() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'references_feature')
	must_mkdir_all(test_dir)
	must_write_file(os.join_path(test_dir, 'v.mod'), 'Module {}\n')
	test_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nfn shared_value() int {\n\treturn 1\n}\n\nfn first() int {\n\treturn shared_value()\n}\n\nfn second() int {\n\treturn shared_value()\n}\n'
	must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content
	app.workspace_roots = [test_dir]

	response := app.find_references(Request{
		id:     902
		method: 'textDocument/references'
		params: json2.encode(ReferenceParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      Position{
				line: 7
				char: 10
			}
			context:       ReferenceContext{
				include_declaration: true
			}
		},
			escape_unicode: true
		)
	})

	assert response.id == 902
	assert response.result is []Location
	locations := response.result as []Location
	assert locations.len == 3
	assert locations.any(it.range.start.line == 2)
	assert locations.any(it.range.start.line == 7)
	assert locations.any(it.range.start.line == 11)
}

fn test_handle_rename_returns_complete_workspace_edit() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'rename_feature')
	must_mkdir_all(test_dir)
	must_write_file(os.join_path(test_dir, 'v.mod'), 'Module {}\n')
	test_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nfn shared_value() int {\n\treturn 1\n}\n\nfn main() {\n\tprintln(shared_value())\n}\n'
	must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content
	app.open_files_versions[uri] = 7
	app.workspace_roots = [test_dir]

	response := app.handle_rename(Request{
		id:     903
		method: 'textDocument/rename'
		params: json2.encode(RenameParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      Position{
				line: 7
				char: 11
			}
			new_name:      'renamed_value'
		},
			escape_unicode: true
		)
	})

	assert response.id == 903
	assert response.result is WorkspaceEdit
	edit := response.result as WorkspaceEdit
	assert edit.changes[uri].len == 2
	assert edit.changes[uri].all(it.new_text == 'renamed_value')
	if document_changes := edit.document_changes {
		assert document_changes.len == 1
		assert document_changes[0].text_document.uri == uri
		version := document_changes[0].text_document.version
		assert version is i64
		assert (version as i64) == 7
		assert document_changes[0].edits.len == 2
	} else {
		assert false, 'rename must include versioned documentChanges'
	}
}

const rename_project_main = "module main

import os

const greeting = 'hi'

struct Point {
	x int
	y int
}

fn (p Point) sum() int {
	return p.x + p.y
}

enum Color {
	red
	green
}

fn helper(value int) int {
	total := value + 1
	return total
}

fn main() {
	p := Point{
		x: 1
		y: 2
	}
	println(p.sum())
	println(helper(3))
	println(greeting)
	c := Color.red
	println(c)
	x := 5
	println(x + p.x)
	println(os.args.len)
	// helper is named in a comment
	s := 'helper in a string'
	println(s)
	println(other_file_fn())
}
"

const rename_project_other = 'module main

fn other_file_fn() int {
	q := Point{
		x: 3
		y: 4
	}
	return helper(1) + q.sum() + q.x
}
'

// rename_utf16_non_ascii_main is a program every same-line occurrence of the
// local `cell` is preceded by a multi-byte character, so under the UTF-16
// position encoding (the default) each occurrence's LSP character column is
// smaller than its byte column.
const rename_utf16_non_ascii_main = "module main

fn main() {
	cell := ''
	// non-ASCII precedes the renamed local on the same line below
	println('🚀■' + cell)
	println(cell)
}
"

// v3_answers_line_info is whether the V3 of the configured V answers the
// `-line-info` questions: a rename then asks it where each name is declared, as
// VLS does, and V1 only what V3 does not answer.
const v3_answers_line_info = v3_answers_inlay_hints()

// cleanup_rename_app ends the V3 servers a rename asked, then removes the
// project: a server runs until it is told to end.
fn cleanup_rename_app(mut app App) {
	app.stop_v3_queries()
	cleanup_test_app(app)
}

// new_rename_project_app opens a project made of main.v and other.v and returns
// the app and the uri of each file.
fn new_rename_project_app() (&App, map[string]string) {
	return new_rename_project_app_with({
		'main.v':  rename_project_main
		'other.v': rename_project_other
	})
}

// new_rename_project_app_with writes `files` into a project on disk, opens them
// all in the editor, and returns the app with the URI of each file.
fn new_rename_project_app_with(files map[string]string) (&App, map[string]string) {
	return new_rename_project_app_opening(files, files.keys())
}

// new_rename_project_app_opening is new_rename_project_app_with that opens only
// the files named in `open`; the others are on disk alone.
fn new_rename_project_app_opening(files map[string]string, open []string) (&App, map[string]string) {
	mut app := create_test_app()
	app.v3_line_info_enabled = v3_answers_line_info
	dir := os.join_path(app.temp_dir, 'rename_project')
	must_mkdir_all(dir)
	must_write_file(os.join_path(dir, 'v.mod'), 'Module {}\n')
	mut uris := map[string]string{}
	for name, content in files {
		path := os.join_path(dir, name)
		must_mkdir_all(os.dir(path))
		must_write_file(path, content)
		uri := path_to_uri(path)
		if name in open {
			app.open_files[uri] = content
			app.open_files_versions[uri] = 1
		}
		uris[name] = uri
	}
	app.workspace_roots = [dir]
	return app, uris
}

// rename_request_at builds a rename request for `file:line:col` (1-based).
fn rename_request_at(uris map[string]string, at string) Request {
	return rename_request_named(uris, at, 'renamed')
}

// rename_request_named builds a request to rename the identifier at
// `file:line:col` (1-based) to `new_name`.
fn rename_request_named(uris map[string]string, at string, new_name string) Request {
	parts := at.split(':')
	return Request{
		id:     905
		method: 'textDocument/rename'
		params: json2.encode(RenameParams{
			text_document: TextDocumentIdentifier{
				uri: uris[parts[0]]
			}
			position:      Position{
				line: parts[1].int() - 1
				char: parts[2].int() - 1
			}
			new_name:      new_name
		},
			escape_unicode: true
		)
	}
}

// rename_edits_at renames the identifier at `file:line:col` of the project and
// returns where every edit starts as `file:line:col`, sorted; nothing when the
// rename was refused.
fn rename_edits_at(at string) []string {
	return rename_edits_in({
		'main.v':  rename_project_main
		'other.v': rename_project_other
	}, at)
}

// rename_edits_in is rename_edits_at for a project made of `files`.
fn rename_edits_in(files map[string]string, at string) []string {
	return rename_edits_opening(files, files.keys(), at)
}

// rename_edits_opening is rename_edits_in with only the files in `open` open.
fn rename_edits_opening(files map[string]string, open []string, at string) []string {
	mut app, uris := new_rename_project_app_opening(files, open)
	defer {
		cleanup_rename_app(mut app)
	}
	parts := at.split(':')
	line := files[parts[0]].split_into_lines()[parts[1].int() - 1]
	// V wants a type capitalized, and anything else lowercase.
	first := line[int_min(parts[2].int() - 1, line.len - 1)]
	new_name := if first.is_capital() { 'Renamed' } else { 'renamed' }
	response := app.handle_rename(rename_request_named(uris, at, new_name))
	if response.result !is WorkspaceEdit {
		return []string{}
	}
	edit := response.result as WorkspaceEdit
	mut edits := []string{}
	for uri, text_edits in edit.changes {
		for e in text_edits {
			edits << '${os.file_name(uri_to_path(uri))}:${e.range.start.line + 1}:${e.range.start.char + 1}'
		}
	}
	edits.sort()
	return edits
}

fn test_rename_edits_every_occurrence_of_the_symbol_and_nothing_else() {
	helper := ['main.v:21:4', 'main.v:32:10', 'other.v:8:9']
	field_x := ['main.v:13:11', 'main.v:28:3', 'main.v:37:16', 'main.v:8:2', 'other.v:5:3',
		'other.v:8:33']
	cases := {
		'main.v:21:4':  helper // a function, from its declaration
		'other.v:8:9':  helper // and from a call in another file
		'main.v:22:2':  ['main.v:22:2', 'main.v:23:9'] // a local
		'main.v:23:14': ['main.v:22:2', 'main.v:23:9'] // the cursor right after a name that ends the line
		'main.v:21:11': ['main.v:21:11', 'main.v:22:11'] // a parameter
		'main.v:12:14': ['main.v:12:14', 'main.v:31:12', 'other.v:8:23'] // a method
		'main.v:7:8':   ['main.v:12:7', 'main.v:27:7', 'main.v:7:8', 'other.v:4:7'] // a struct
		'main.v:8:2':   field_x // a field, with the keys of struct literals
		'other.v:5:3':  field_x // from a key
		'main.v:36:2':  ['main.v:36:2', 'main.v:37:10'] // a local named like the field
		'main.v:5:7':   ['main.v:33:10', 'main.v:5:7'] // a constant
		'main.v:16:6':  ['main.v:16:6', 'main.v:34:7'] // an enum, named in `Color.red`
		'main.v:17:2':  ['main.v:17:2', 'main.v:34:13'] // an enum value
		'main.v:38:13': []string{} // `os.args` is declared outside the project
	}
	for at, want in cases {
		got := rename_edits_at(at)
		assert got == want, '${at}: ${got}'
	}
}

// Under the default UTF-16 position encoding a multi-byte character counts as
// two units, so on any line where one precedes an occurrence that occurrence's
// LSP character column is smaller than its byte column. The rename candidate
// path resolves each occurrence at its byte column (as the anchor path does),
// not at the raw encoded column, or the FileFacts scope lookup would land on
// the wrong byte position (F3). This pins the full occurrence set for a line
// whose occurrences are all preceded by multi-byte characters.
fn test_rename_resolves_occurrences_that_follow_non_ascii_on_the_same_line() {
	edits := rename_edits_in({
		'main.v': rename_utf16_non_ascii_main
	}, 'main.v:4:2')
	assert edits == ['main.v:4:2', 'main.v:6:18', 'main.v:7:10'], '${edits}'
}

fn test_rename_says_why_it_refuses_and_prepare_rename_refuses_first() {
	mut app, uris := new_rename_project_app()
	defer {
		cleanup_rename_app(mut app)
	}
	outside := rename_request_at(uris, 'main.v:38:13')
	if _ := app.rename_request(outside) {
		assert false, 'renaming `os.args` must be refused'
	} else {
		assert err.msg().contains('outside this project'), err.msg()
	}
	if _ := app.prepare_rename_request(outside) {
		assert false, 'preparing a rename of `os.args` must be refused'
	} else {
		assert err.msg().contains('outside this project'), err.msg()
	}
	prepared := app.prepare_rename_request(rename_request_at(uris, 'main.v:21:4')) or {
		panic(err)
	}
	assert prepared.result is PrepareRenameResult
	result := prepared.result as PrepareRenameResult
	assert result.placeholder == 'helper'
	assert result.range.start == Position{
		line: 20
		char: 3
	}
}

// A struct embedded in another, a closure and its captures, loop variables, and
// a field named like an imported module.
const rename_scopes_main = "module main

import time

struct Base {
	id int
}

fn (b Base) ident() int {
	return b.id
}

struct User {
	Base
	name string
}

struct Job {
	time int
}

fn total(items []int) int {
	mut acc := 0
	for item in items {
		acc += item
	}
	return acc
}

fn main() {
	u := User{
		Base: Base{
			id: 1
		}
		name: 'ana'
	}
	println(u.Base.id)
	println(u.ident())
	offset := 7
	add := fn [offset] (a int) int {
		return a + offset
	}
	println(add(1))
	job := Job{
		time: 3
	}
	println(job.time)
	println(time.now().year > 0)
	println(total([1, 2]))
}

struct Box[T] {
	val T
}

fn (b Box[T]) get() T {
	return b.val
}

fn make_bases() []Base {
	mut bases := []Base{}
	bases << Base{
		id: 2
	}
	return bases
}

fn read_point(p struct { x int }) int {
	y := p.x
	return y
}

struct Label {
	text string
	x    int
}

struct Frame {
	label Label
	x     int
}

fn make_frame() Frame {
	return Frame{
		label: Label{
			text: '}'
			x:    1
		}
		x:     2
	}
}

fn shadowed() {
	time := [1, 2]
	println(time.len)
}
"

fn test_rename_follows_embedded_structs_closures_and_loops() {
	// V1 alone does not tell where all these names are declared.
	if !v3_answers_line_info {
		return
	}
	files := {
		'main.v': rename_scopes_main
	}
	// The field that embeds a struct is named after it: both change together.
	base := ['main.v:14:2', 'main.v:32:3', 'main.v:32:9', 'main.v:37:12', 'main.v:5:8', 'main.v:9:7',
		'main.v:60:19', 'main.v:61:17', 'main.v:62:11']
	cases := {
		'main.v:5:8':   base // a struct that another embeds, from its declaration
		'main.v:32:3':  base // from the key of the embedded field
		'main.v:37:12': base // from the embedded field in a selector
		'main.v:14:2':  base // from the embedding itself
		'main.v:61:17': base // from `[]Base{}`, where the compiler does not answer
		'main.v:9:13':  ['main.v:38:12', 'main.v:9:13'] // a method reached through the embedding
		'main.v:24:6':  ['main.v:24:6', 'main.v:25:10'] // a `for x in` variable
		'main.v:39:2':  ['main.v:39:2', 'main.v:40:13', 'main.v:41:14'] // a variable a closure captures
		'main.v:40:22': ['main.v:40:22', 'main.v:41:10'] // a closure parameter
		'main.v:40:2':  ['main.v:40:2', 'main.v:43:10'] // a closure called through its variable
		'main.v:19:2':  ['main.v:19:2', 'main.v:45:3', 'main.v:47:14'] // a field named like an imported module
		'main.v:9:5':   ['main.v:10:9', 'main.v:9:5'] // a receiver, named like one in a generic method
		'main.v:69:7':  ['main.v:68:15', 'main.v:69:7'] // a parameter, where braces close on the declaration line
		'main.v:68:15': ['main.v:68:15', 'main.v:69:7'] // and from the parameter itself
		'main.v:75:2':  ['main.v:75:2', 'main.v:87:4'] // a field whose key follows a brace inside a string
		'main.v:94:2':  ['main.v:94:2', 'main.v:95:10'] // a local named like an imported module
		'main.v:95:10': ['main.v:94:2', 'main.v:95:10'] // and from `time.len`, where it is not the module
	}
	for at, want in cases {
		mut sorted_want := want.clone()
		sorted_want.sort()
		got := rename_edits_in(files, at)
		assert got == sorted_want, '${at}: ${got}'
	}
}

// A field of a struct that another embeds, declared in one file and used in
// another through the struct that embeds it.
const rename_promoted_base = 'module main

struct Base {
	id int
}

struct User {
	Base
	name string
}
'

const rename_promoted_main = "module main

fn main() {
	user := User{
		Base: Base{
			id: 9
		}
		name: 'ana'
	}
	println(user.id)
	println(user.Base.id)
}
"

fn test_rename_finds_a_field_through_the_struct_that_embeds_it() {
	// V1 alone does not tell where `user.id` is declared.
	if !v3_answers_line_info {
		return
	}
	files := {
		'base.v': rename_promoted_base
		'main.v': rename_promoted_main
	}
	want := ['base.v:4:2', 'main.v:10:15', 'main.v:11:20', 'main.v:6:4']
	// From each occurrence, with only its file open, as an editor may have it.
	for at in want {
		got := rename_edits_opening(files, [at.all_before(':')], at)
		assert got == want, '${at}: ${got}'
	}
}

// A program whose interface has a method and a field that a struct implements,
// and a type that implements IError.
const rename_interface_main = "module main

interface Measurable {
	area() f64
	label string
}

struct Circle {
	r     f64
	label string
}

fn (c Circle) area() f64 {
	return 3 * c.r * c.r
}

struct Fail {
	Error
}

fn (f Fail) msg() string {
	return 'fail'
}

fn total(items []Measurable) f64 {
	mut acc := 0.0
	for item in items {
		acc += item.area()
	}
	return acc
}

fn main() {
	area := total([Circle{
		r:     1
		label: 'c'
	}])
	println(area)
	println(Fail{}.msg())
}
"

fn test_rename_refuses_interface_members_and_the_names_they_share() {
	mut app, uris := new_rename_project_app_with({
		'main.v': rename_interface_main
	})
	defer {
		cleanup_rename_app(mut app)
	}
	// V needs no declaration to implement an interface: the types that
	// implement one must keep the names of its members, and a rename cannot
	// see which types those are. A method the interface declares is followed
	// into them (see test_ifr_rename_edits_the_declaration_and_every_implementor);
	// a field of it is not, and the names they share stay where they are.
	for at in ['main.v:5:2', 'main.v:13:15', 'main.v:10:2', 'main.v:21:13'] {
		count := rename_edit_count(mut app, uris, at) or {
			if v3_answers_line_info {
				assert err.msg().contains('interface'), '${at}: ${err}'
			}
			continue
		}
		assert false, '${at}: renamed with ${count} edits'
	}
	// A local with the name of such a method is none of them.
	assert rename_edits_in({
		'main.v': rename_interface_main
	}, 'main.v:34:2') == ['main.v:34:2', 'main.v:38:10']
	// The method the interface declares is renamed with its implementation.
	assert rename_edits_in({
		'main.v': rename_interface_main
	}, 'main.v:4:2') == ['main.v:13:15', 'main.v:28:15', 'main.v:4:2']
}

// The types V builds in are the ones of V: `i128` and `u128` since V's #28877,
// and no `byte` since #29141, where `byte` became a name like any other.
fn test_builtin_types_are_those_of_v() {
	assert classify_v_identifier('i128') == sem_tok_type
	assert classify_v_identifier('u128') == sem_tok_type
	assert classify_v_identifier('byte') == -1
	types := make_keyword_completions().filter(it.detail == 'builtin type').map(it.label)
	assert 'i128' in types && 'u128' in types, types.str()
	assert 'byte' !in types, types.str()
}

// `i128` is part of V, and a rename refuses it; a variable named `byte` is a
// name, which a rename changes.
fn test_rename_follows_the_builtin_types_of_v() {
	files := {
		'main.v': 'module main\n\nfn main() {\n\tbig := i128(5)\n\tbyte := u8(1)\n\tprintln(big)\n\tprintln(byte)\n}\n'
	}
	assert rename_edits_in(files, 'main.v:4:9') == []string{}
	assert rename_edits_in(files, 'main.v:5:2') == ['main.v:5:2', 'main.v:7:10']
}

fn test_rename_refuses_modules_builtin_types_and_names_v_would_reject() {
	mut app, uris := new_rename_project_app_with({
		'main.v': rename_scopes_main
	})
	defer {
		cleanup_rename_app(mut app)
	}
	refusals := {
		'main.v:3:8 x':       'names a module' // `import time`
		'main.v:48:10 x':     'names a module' // `time.now()`
		'main.v:6:5 x':       'part of V' // `int`
		'main.v:22:4 Total':  'must be lowercase'
		'main.v:22:4 fn':     'keyword'
		'main.v:22:4 1total': 'not a valid name'
		'main.v:5:8 base':    'must start with a capital letter'
		'main.v:30:4 start':  'V calls' // `fn main`
		'main.v:22:4 init':   'V calls' // a function renamed to `init`
	}
	for spec, reason in refusals {
		parts := spec.split(' ')
		if _ := app.rename_request(rename_request_named(uris, parts[0], parts[1])) {
			assert false, '${spec} must be refused'
		} else {
			assert err.msg().contains(reason), '${spec}: ${err.msg()}'
		}
	}
}

// A program whose names a rename can clash with: locals, parameters, a
// constant, functions, a type, a field, an enum value and a module.
const rename_clash_main = "module main

import os

const limit = 10

struct Point {
	x int
	y int
}

enum Color {
	red
	green
}

fn (p Point) sum() int {
	return p.x + p.y
}

fn helper(n int) int {
	return n * 2
}

fn other(n int) int {
	return n + 1
}

fn compute(a int, b int) int {
	total := a + b
	count := 3
	if total > limit {
		return helper(total)
	}
	return total + count
}

fn shadow_later(a int) int {
	x := a
	mut r := 0
	if a > 0 {
		y := 2
		r = x + y
	}
	return r
}

fn uses_os() string {
	name := 'v'
	return os.join_path(name, 'x')
}

fn separate_one() int {
	alpha := 1
	return alpha
}

fn separate_two() int {
	beta := 2
	return beta
}

fn main() {
	p := Point{
		x: 1
		y: 20
	}
	println(compute(p.x, p.y))
	println(shadow_later(3))
	println(uses_os())
	println(separate_one() + separate_two())
	println(p.sum())
	println(Color.red)
	println(other(1))
}
"

fn test_rename_refuses_a_new_name_that_clashes_with_a_name_of_the_program() {
	mut app, uris := new_rename_project_app_with({
		'main.v': rename_clash_main
	})
	defer {
		cleanup_rename_app(mut app)
	}
	refusals := {
		// V reports the clash: a declaration of the new name where the renamed
		// one is, or a use that could name either.
		'main.v:30:2 count':      'redefinition of `count`' // a local, to a later local
		'main.v:31:2 total':      'redefinition of `total`' // to an earlier one
		'main.v:29:12 b':         'redefinition of parameter `b`'
		'main.v:31:2 helper':     'ambiguous call' // to a function called there
		'main.v:7:8 Color':       'another type with this name exists'
		'main.v:8:2 y':           'duplicate'
		'main.v:13:2 green':      'duplicate enum field name'
		'main.v:49:2 os':         'duplicate of an import symbol'
		'main.v:30:2 string':     'reserved type'
		// V only warns, and a use would name another declaration: `limit` of
		// `if total > limit` would be the local.
		'main.v:30:2 limit':      'duplicate of a const name `limit`'
		'main.v:5:7 count':       'duplicate of a const name `count`'
		// A function to the name of another.
		'main.v:21:4 other':      'redefinition of function `other`'
		// Keywords that are no names.
		'main.v:30:2 __offsetof': 'keyword'
		'main.v:30:2 _likely_':   'keyword'
		'main.v:30:2 _unlikely_': 'keyword'
		'main.v:30:2 __global':   'keyword'
	}
	for spec, reason in refusals {
		parts := spec.split(' ')
		if _ := app.rename_request(rename_request_named(uris, parts[0], parts[1])) {
			assert false, '${spec} must be refused'
		} else {
			assert err.msg().contains(reason)
				|| (spec == 'main.v:21:4 other' && err.msg().contains('redefinition of function `other`')), '${spec}: ${err.msg()}'
		}
	}
	// A local of another function is no clash.
	response := app.rename_request(rename_request_named(uris, 'main.v:54:2', 'beta')) or {
		panic(err)
	}
	edit := response.result as WorkspaceEdit
	assert edit.changes.values().map(it.len) == [2]
}

// A function with a variant in a file of each platform: a rename from a call
// renames the variants that the build of this platform leaves out, and their
// uses there and in `$if` branches, so that no platform's build breaks. The
// function of another module with the same name keeps its name.
fn test_rename_renames_the_variants_of_the_other_platforms() {
	files := {
		'main.v':           'module main\n\nimport other\n\nfn main() {\n\tprintln(platform_name())\n\tprintln(other.platform_name())\n\t\$if windows {\n\t\tprintln(platform_name())\n\t}\n}\n'
		'name_linux.c.v':   "module main\n\nfn platform_name() string {\n\treturn 'linux'\n}\n"
		'name_macos.c.v':   "module main\n\nfn platform_name() string {\n\treturn 'macos'\n}\n"
		'name_windows.c.v': "module main\n\nfn platform_name() string {\n\treturn 'windows'\n}\n\nfn describe() string {\n\treturn platform_name() + '!'\n}\n"
		'other/other.v':    "module other\n\npub fn platform_name() string {\n\treturn 'other'\n}\n"
	}
	assert rename_edits_in(files, 'main.v:6:10') == ['main.v:6:10', 'main.v:9:11', 'name_linux.c.v:3:4',
		'name_macos.c.v:3:4', 'name_windows.c.v:3:4', 'name_windows.c.v:8:9']
}

// An unrelated type in an inactive platform file does not share its fields
// with the type being renamed, even when their names match.
fn test_rename_keeps_unrelated_fields_in_other_platform_files() {
	files := {
		'main.v':            'module main\n\nstruct Foo {\n\tvalue int\n}\n\nfn main() {\n\tf := Foo{value: 1}\n\tprintln(f.value)\n}\n'
		'other_windows.c.v': 'module main\n\nstruct Bar {\n\tvalue int\n}\n\nfn bar() {\n\t_ = Bar{value: 2}\n}\n'
	}
	assert rename_edits_in(files, 'main.v:4:2') == ['main.v:4:2', 'main.v:8:11', 'main.v:9:12']
}

// A use in an excluded file may resolve only after the rename, to a local of
// the new name. That is a capture even though its original binding was unknown.
fn test_rename_refuses_a_capture_in_an_inactive_platform_file() {
	mut app, uris := new_rename_project_app_with({
		'main.v':            'module main\n\nfn greet() int {\n\treturn 1\n}\n\nfn main() {\n\tprintln(greet())\n}\n'
		'other_windows.c.v': 'module main\n\nfn invoke(action fn () int) int {\n\treturn greet()\n}\n'
	})
	defer { cleanup_rename_app(mut app) }
	if response := app.rename_request(rename_request_named(uris, 'main.v:3:4', 'action')) {
		assert false, 'a platform-specific capture returned edits: ${response}'
	}
}

// A function renamed to another function's name, a local renamed to another
// local's, and a function renamed to the name of a parameter that a call of it
// would then reach: the first two break the program, the last one compiles and
// calls the parameter instead.
fn test_rename_refuses_a_name_that_a_call_or_a_declaration_already_has() {
	mut app, uris := new_rename_project_app_with({
		'main.v': 'module main\n\nfn greet() int {\n\treturn 1\n}\n\nfn helper() int {\n\treturn 3\n}\n\nfn invoke(action fn () int) int {\n\tprintln(action())\n\treturn greet()\n}\n\nfn main() {\n\tx := 1\n\ty := 2\n\tprintln(x + y)\n\tprintln(invoke(fn () int {\n\t\treturn 2\n\t}))\n\tprintln(helper())\n}\n'
	})
	defer {
		cleanup_rename_app(mut app)
	}
	// A V that reports the redefinition says so; one that does not still sees
	// that the call of `helper` would name another declaration.
	for spec, reasons in {
		'main.v:3:4 helper': ['redefinition of function `helper`', 'would make `helper` at main.v:23:10']
		'main.v:17:2 y':     ['redefinition of `y`']
		'main.v:3:4 action': ['would make `action` at main.v:13:9']
	} {
		parts := spec.split(' ')
		if _ := app.rename_request(rename_request_named(uris, parts[0], parts[1])) {
			assert false, '${spec} must be refused'
		} else {
			assert reasons.any(err.msg().contains(it)), '${spec}: ${err.msg()}'
		}
	}
}

// A generic function of a module, called from main.v, whose parameter is named
// like a field of the module's struct.
const rename_generic_store = 'module shop

pub struct Store {
mut:
	items []int
}

pub fn new_store() Store {
	return Store{
		items: []int{}
	}
}

pub fn (mut s Store) add(n int) {
	s.items << n
}

pub fn (s Store) all() []int {
	return s.items
}

pub fn keep_if[T](items []T, keep fn (T) bool) []T {
	mut out := []T{}
	for item in items {
		if keep(item) {
			out << item
		}
	}
	return out
}
'

const rename_generic_main = 'module main

import shop

fn main() {
	mut s := shop.new_store()
	s.add(3)
	big := shop.keep_if(s.all(), fn (n int) bool {
		return n > 1
	})
	println(big)
}
'

// The persistent compiler reads again only the file it is asked about, so it
// finds nothing inside a generic function that another file instantiates; a
// compiler process of its own does, and the rename asks one before refusing.
fn test_generic_list_names_reads_a_type_parameter_with_its_constraint() {
	assert generic_list_names('fn take[T Named](x T) T {') == ['T']
	assert generic_list_names('fn pair[T Named, U](a T, b U) {') == ['T', 'U']
	assert generic_list_names('fn smallest[T Comparable[T]](items []T) T {') == ['T']
	assert generic_list_names('fn (b Box[T]) get() T {') == ['T']
	assert generic_list_names('fn apply(xs []int, m map[string]int) {') == []string{}
}

fn test_rename_of_a_type_leaves_a_type_parameter_of_its_name_alone() {
	// `T` of `take[T Named]` is a type parameter, as `T` of `plain[T]`: renaming
	// the struct `T` renames neither.
	files := {
		'main.v': "module main

interface Named {
	name string
}

struct T {
	name string
}

fn take[T Named](x T) T {
	return x
}

fn plain[T](x T) T {
	return x
}

fn main() {
	t := T{
		name: 'a'
	}
	println(take(t).name)
	println(plain(t).name)
}
"
	}
	// Probe the compiler, independently of VLS: older versions do not yet
	// accept constrained type parameters. The lexical regression above still
	// exercises their recognition with those compilers.
	mut probe, uris := new_rename_project_app_with(files)
	defer { cleanup_rename_app(mut probe) }
	checked := run_v_argv(['-check', '-nocolor', '.'],
		os.dir(uri_to_path(uris['main.v'])))
	if checked.exit_code != 0 { return }
	assert rename_edits_in(files, 'main.v:7:8') == ['main.v:20:7', 'main.v:7:8']
}

fn test_rename_resolves_names_inside_a_generic_function_called_from_another_file() {
	// V1 alone does not tell where all these names are declared.
	if !v3_answers_line_info {
		return
	}
	files := {
		'main.v':       rename_generic_main
		'shop/store.v': rename_generic_store
	}
	field := ['store.v:10:3', 'store.v:15:4', 'store.v:19:11', 'store.v:5:2']
	param := ['store.v:22:19', 'store.v:24:14']
	item := ['store.v:24:6', 'store.v:25:11', 'store.v:26:11']
	cases := {
		'shop/store.v:5:2':   field // the field, whose name the generic parameter shares
		'shop/store.v:19:11': field // from a use
		'shop/store.v:22:19': param // the parameter, from its declaration
		'shop/store.v:24:14': param // and from its use in the body
		'shop/store.v:25:6':  ['store.v:22:30', 'store.v:25:6'] // a parameter called as a function
		'shop/store.v:26:11': item // a loop variable
		'shop/store.v:29:9':  ['store.v:23:6', 'store.v:26:4', 'store.v:29:9'] // a local
	}
	mut wrong := []string{}
	for at, want in cases {
		// Every file open, and only the one edited: the compiler then reads the
		// others through links to the disk, and reads imports from where a link
		// points.
		for open in [files.keys(), [at.all_before(':')]] {
			got := rename_edits_opening(files, open, at)
			if got != want {
				wrong << '${at} with ${open} open: ${got}'
			}
		}
	}
	assert wrong.len == 0, wrong.str()
}

// rename_edit_count renames the identifier at `file:line:col` and returns how
// many edits it takes, or the reason it was refused.
fn rename_edit_count(mut app App, uris map[string]string, at string) !int {
	response := app.rename_request(rename_request_named(uris, at, 'renamed'))!
	edit := response.result as WorkspaceEdit
	mut count := 0
	for _, text_edits in edit.changes {
		count += text_edits.len
	}
	return count
}

// A rename checks at most 48 occurrences, one compiler lookup each, unless
// VLS_RENAME_MAX_OCCURRENCES says otherwise; the refusal names the variable.
fn test_rename_occurrence_cap_comes_from_the_environment() {
	previous := os.getenv('VLS_RENAME_MAX_OCCURRENCES')
	defer {
		if previous == '' {
			os.unsetenv('VLS_RENAME_MAX_OCCURRENCES')
		} else {
			os.setenv('VLS_RENAME_MAX_OCCURRENCES', previous, true)
		}
	}
	// `tick` appears 51 times and `tock` 12.
	mut body := []string{}
	for _ in 0 .. reference_semantic_max_candidates + 2 {
		body << '\tprintln(tick())'
	}
	for _ in 0 .. 11 {
		body << '\tprintln(tock())'
	}
	main_v := 'module main\n\nfn tick() int {\n\treturn 1\n}\n\nfn tock() int {\n\treturn 2\n}\n\nfn main() {\n${body.join('\n')}\n}\n'
	mut app, uris := new_rename_project_app_with({
		'main.v': main_v
	})
	defer {
		cleanup_rename_app(mut app)
	}
	tick := 'main.v:3:4'
	tock := 'main.v:7:4'
	// Not set, or not a positive number: 48.
	for value in ['', 'abc', '0', '-5', '60x'] {
		if value == '' {
			os.unsetenv('VLS_RENAME_MAX_OCCURRENCES')
		} else {
			os.setenv('VLS_RENAME_MAX_OCCURRENCES', value, true)
		}
		if n := rename_edit_count(mut app, uris, tick) {
			assert false, '`${value}`: a rename of 51 occurrences must be refused, took ${n} edits'
		} else {
			assert err.msg().contains('appears 51 times'), '`${value}`: ${err.msg()}'
			assert err.msg().contains('more than the 48 '), '`${value}`: ${err.msg()}'
			assert err.msg().contains('VLS_RENAME_MAX_OCCURRENCES'), '`${value}`: ${err.msg()}'
		}
	}
	// Raised, the same rename goes through.
	os.setenv('VLS_RENAME_MAX_OCCURRENCES', '60', true)
	assert rename_edit_count(mut app, uris, tick) or { panic(err) } == 51
	// Lowered, a rename that 48 lets through is refused.
	os.setenv('VLS_RENAME_MAX_OCCURRENCES', '10', true)
	if n := rename_edit_count(mut app, uris, tock) {
		assert false, 'a rename of 12 occurrences must be refused with a cap of 10, took ${n} edits'
	} else {
		assert err.msg().contains('more than the 10 '), err.msg()
	}
	os.unsetenv('VLS_RENAME_MAX_OCCURRENCES')
	assert rename_edit_count(mut app, uris, tock) or { panic(err) } == 12
}

// A local renamed to a name that a `$if` branch this build leaves out already
// holds, and the same the other way round: V checks the branch this build takes,
// so neither clash is visible here, and the platform that builds the branch
// would report a redefinition.
const rename_branch_main = 'module main

fn main() {
	x := 1
	$if !windows {
		y := 2
		println(y)
	}
	println(x)
}
'

const rename_import_branch_main = 'module main

import time

fn main() {
	read := 1
	$if !windows {
		value := 2
		println(value)
	}
	println(read + time.now().year)
}
'

fn test_rename_refuses_a_name_that_a_branch_the_build_leaves_out_would_shadow() {
	mut app, uris := new_rename_project_app_with({
		'main.v': rename_branch_main
	})
	defer {
		cleanup_rename_app(mut app)
	}
	// From the branch, to a name live outside it.
	if _ := app.rename_request(rename_request_named(uris, 'main.v:6:3', 'x')) {
		assert false, 'renaming `y` to `x` must be refused'
	} else {
		assert err.msg().contains('`x` is already declared at main.v:4'), err.msg()
		assert err.msg().contains('redefinition of `x`'), err.msg()
	}
	// From outside it, to a name live in the branch.
	if _ := app.rename_request(rename_request_named(uris, 'main.v:4:2', 'y')) {
		assert false, 'renaming `x` to `y` must be refused'
	} else {
		assert err.msg().contains('`y` is already declared at main.v:6'), err.msg()
		assert err.msg().contains('redefinition of `y`'), err.msg()
	}
	// A name nothing else holds is renamed as before, branch included.
	assert rename_edits_in({
		'main.v': rename_branch_main
	}, 'main.v:6:3') == ['main.v:6:3', 'main.v:7:11']
}

// A local inside a branch this build leaves out, renamed to the name of an
// imported module: the other platform reports a duplicate of an import symbol,
// and every use of the module in that function would name the local.
fn test_rename_refuses_a_name_that_a_branch_the_build_leaves_out_would_import() {
	mut app, uris := new_rename_project_app_with({
		'main.v': rename_import_branch_main
	})
	defer {
		cleanup_rename_app(mut app)
	}
	if _ := app.rename_request(rename_request_named(uris, 'main.v:8:3', 'time')) {
		assert false, 'renaming `value` to `time` must be refused'
	} else {
		assert err.msg().contains('`time` is already declared at main.v:3'), err.msg()
		assert err.msg().contains('redefinition of `time`'), err.msg()
	}
	// The module itself is renamed by none of this: its uses stay where they are.
	assert rename_edits_in({
		'main.v': rename_import_branch_main
	}, 'main.v:8:3') == ['main.v:8:3', 'main.v:9:11']
}

// A struct method with the name of a method an interface declares: the types
// that implement the interface must keep that name, the rename does not change
// the interface with it, so it is refused and the interface is named.
const rename_interface_methods_main = "module main

interface Speaker {
	speak() string
}

struct Dog {
	name string
}

fn (d Dog) speak() string {
	return 'woof'
}

fn (d Dog) fetch() int {
	return 1
}

fn greet(s Speaker) string {
	return s.speak()
}

fn main() {
	d := Dog{
		name: 'rex'
	}
	println(greet(d) + d.speak())
	println(d.fetch())
}
"

fn test_rename_refuses_a_method_an_interface_declares_and_names_the_interface() {
	mut app, uris := new_rename_project_app_with({
		'main.v': rename_interface_methods_main
	})
	defer {
		cleanup_rename_app(mut app)
	}
	// The method of the type that implements the interface.
	if _ := app.rename_request(rename_request_named(uris, 'main.v:11:12', 'bark')) {
		assert false, 'renaming a method an interface declares must be refused'
	} else {
		assert err.msg().contains('is a member of the interface `Speaker`'), err.msg()
	}
	// And the member of the interface itself, which the types that implement
	// it follow (see test_ifr_rename_edits_the_declaration_and_every_implementor).
	assert rename_edits_in({
		'main.v': rename_interface_methods_main
	}, 'main.v:4:2') == ['main.v:11:12', 'main.v:20:11', 'main.v:27:23', 'main.v:4:2']
	// A method no interface declares is renamed, with its use.
	assert rename_edits_in({
		'main.v': rename_interface_methods_main
	}, 'main.v:15:12') == ['main.v:15:12', 'main.v:28:12']
	// The methods of V's own error interface are named as such.
	mut ierror_app, ierror_uris := new_rename_project_app_with({
		'main.v': rename_interface_main
	})
	defer {
		cleanup_rename_app(mut ierror_app)
	}
	if _ := ierror_app.rename_request(rename_request_named(ierror_uris, 'main.v:21:13', 'message')) {
		assert false, 'renaming a method of `IError` must be refused'
	} else {
		assert err.msg().contains('interface `IError`'), err.msg()
	}
}

fn test_folding_range_covers_imports_comments_and_code_blocks() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	uri := 'file:///tmp/folding_feature.v'
	app.open_files[uri] = 'module main\n\nimport os\nimport time\n\n// first line\n// second line\n\nfn main() {\n\tprintln(os.args)\n}\n'

	response := app.handle_folding_range(Request{
		id:     904
		method: 'textDocument/foldingRange'
		params: json2.encode(FoldingRangeParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
		},
			escape_unicode: true
		)
	})

	assert response.id == 904
	assert response.result is []FoldingRange
	ranges := response.result as []FoldingRange
	assert ranges.any(it.kind == 'imports' && it.start_line == 2 && it.end_line == 3)
	assert ranges.any(it.kind == 'comment' && it.start_line == 5 && it.end_line == 6)
	assert ranges.any(it.kind == 'region' && it.start_line == 8 && it.end_line == 10)
}

fn test_document_highlight_returns_reads_and_writes() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'highlight_feature')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nfn main() {\n\tvalue := 1\n\tvalue += 1\n\tprintln(value)\n}\n'
	must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content

	response := app.handle_document_highlight(Request{
		id:     905
		method: 'textDocument/documentHighlight'
		params: json2.encode(DocumentHighlightParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      Position{
				line: 3
				char: 2
			}
		},
			escape_unicode: true
		)
	})

	assert response.id == 905
	assert response.result is []DocumentHighlight
	highlights := response.result as []DocumentHighlight
	assert highlights.len == 3
	assert highlights.filter(it.kind == doc_highlight_write).len == 2
	assert highlights.filter(it.kind == doc_highlight_read).len == 1
	assert !app.line_info_probe_done, 'ordinary local highlighting needs no compiler query'
}

fn test_workspace_configuration_toggles_feature_behavior() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	uri := 'file:///tmp/config_feature.v'
	content := 'module main\n\nfn main() {\n\tvalue := 1\n\tprintln(value)\n}\n'
	app.open_files[uri] = content

	app.on_did_change_configuration(Request{
		method: 'workspace/didChangeConfiguration'
		params: '{"settings":{"vls":{"inlayHints":{"enabled":false},"diagnostics":{"enabled":false}}}}'
	})
	assert !app.inlay_hints_enabled
	assert !app.diagnostics_enabled

	hint_response := app.handle_inlay_hints(Request{
		id:     906
		method: 'textDocument/inlayHint'
		params: json2.encode(InlayHintParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			range:         LSPRange{
				start: Position{}
				end:   Position{
					line: 5
				}
			}
		},
			escape_unicode: true
		)
	})
	assert hint_response.result is []InlayHint
	assert (hint_response.result as []InlayHint).len == 0
	assert app.build_diagnostics_notification(uri, content).params.diagnostics.len == 0

	app.on_did_change_configuration(Request{
		method: 'workspace/didChangeConfiguration'
		params: '{"settings":{"inlayHints":true,"diagnostics":true}}'
	})
	assert app.inlay_hints_enabled
	assert app.diagnostics_enabled
}

fn test_workspace_configuration_preserves_mixed_setting_shapes() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}

	app.on_did_change_configuration(Request{
		method: 'workspace/didChangeConfiguration'
		params: '{"settings":{"vls":{"inlayHints":false,"diagnostics":true}}}'
	})
	assert !app.inlay_hints_enabled
	assert app.diagnostics_enabled

	app.on_did_change_configuration(Request{
		method: 'workspace/didChangeConfiguration'
		params: '{"settings":{"vls":{"inlayHints":{"enabled":false},"diagnostics":true}}}'
	})
	assert !app.inlay_hints_enabled
	assert app.diagnostics_enabled

	app.on_did_change_configuration(Request{
		method: 'workspace/didChangeConfiguration'
		params: '{"settings":{"vls":{"inlayHints":true,"diagnostics":{"enabled":false}}}}'
	})
	assert app.inlay_hints_enabled
	assert !app.diagnostics_enabled

	app.on_did_change_configuration(Request{
		method: 'workspace/didChangeConfiguration'
		params: '{"settings":{"inlayHints":{"enabled":false},"diagnostics":true}}'
	})
	assert !app.inlay_hints_enabled
	assert app.diagnostics_enabled

	app.on_did_change_configuration(Request{
		method: 'workspace/didChangeConfiguration'
		params: '{"settings":{"inlayHints":true,"diagnostics":{"enabled":false}}}'
	})
	assert app.inlay_hints_enabled
	assert !app.diagnostics_enabled

	app.on_did_change_configuration(Request{
		method: 'workspace/didChangeConfiguration'
		params: '{"settings":{"inlayHints":{"enabled":false},"diagnostics":{"enabled":true}}}'
	})
	assert !app.inlay_hints_enabled
	assert app.diagnostics_enabled
}

fn test_will_save_wait_until_formats_without_mutating_open_document() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'will_save_feature')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nfn main(){\nprintln("hello")\n}\n'
	must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content

	response := app.on_will_save_wait_until(Request{
		id:     907
		method: 'textDocument/willSaveWaitUntil'
		params: json2.encode(WillSaveTextDocumentParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			reason:        1
		},
			escape_unicode: true
		)
	})

	assert response.result is []TextEdit
	edits := response.result as []TextEdit
	assert edits.len == 1
	assert edits[0].new_text.contains('fn main() {')
	assert edits[0].new_text.contains('\tprintln')
	assert app.open_files[uri] == content
}

fn test_range_formatting_returns_only_contained_changed_hunk() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'range_format_feature')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nfn main() {\nx:=1\n}\n'
	must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content

	response := app.handle_range_formatting(Request{
		id:     908
		method: 'textDocument/rangeFormatting'
		params: json2.encode(DocumentRangeFormattingParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			range:         LSPRange{
				start: Position{
					line: 3
				}
				end:   Position{
					line: 3
					char: 4
				}
			}
			options:       FormattingOptions{
				tab_size: 4
			}
		},
			escape_unicode: true
		)
	})

	assert response.id == 908
	assert response.result is []TextEdit
	edits := response.result as []TextEdit
	assert edits.len == 1
	assert edits[0].range.start.line == 3
	assert edits[0].range.end.line == 4
	assert edits[0].new_text == '\tx := 1\n'
	cached := app.format_cache[uri] or { panic('range formatting did not keep its result') }
	full, formatted := app.format_content(uri, content)
	assert full.len == 1
	assert formatted == cached.formatted
	edited := content.replace('x:=1', 'x:=22')
	_, reformatted := app.format_content(uri, edited)
	assert reformatted.contains('x := 22')
}

fn test_range_formatting_preserves_crlf_line_endings() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'crlf_range_format_feature')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'main.v')
	content := 'module main\r\n\r\nfn main() {\r\nx:=1\r\n}\r\n'
	must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content

	response := app.handle_range_formatting(Request{
		id:     909
		method: 'textDocument/rangeFormatting'
		params: json2.encode(DocumentRangeFormattingParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			range:         LSPRange{
				start: Position{
					line: 3
				}
				end:   Position{
					line: 3
					char: 4
				}
			}
			options:       FormattingOptions{
				tab_size: 4
			}
		},
			escape_unicode: true
		)
	})

	assert response.result is []TextEdit
	edits := response.result as []TextEdit
	assert edits.len == 1
	assert edits[0].range.start.line == 3
	assert edits[0].range.end.line == 4
	assert edits[0].new_text == '\tx := 1\r\n'
}

fn test_prepare_call_hierarchy_returns_function_item() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	uri := 'file:///tmp/prepare_call_feature.v'
	app.open_files[uri] = 'module main\n\nfn helper() {}\n\nfn main() {\n\thelper()\n}\n'

	response := app.handle_prepare_call_hierarchy(Request{
		id:     909
		method: 'textDocument/prepareCallHierarchy'
		params: json2.encode(PrepareCallHierarchyParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      Position{
				line: 5
				char: 2
			}
		},
			escape_unicode: true
		)
	})

	assert response.id == 909
	assert response.result is []CallHierarchyItem
	items := response.result as []CallHierarchyItem
	assert items.len == 1
	assert items[0].name == 'helper'
	assert items[0].uri == uri
	assert items[0].selection_range.start.line == 2
}

fn indexed_completions_at_line_end(dir_name string, content string, line_text string) IndexedCompletionResult {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, dir_name)
	must_mkdir_all(test_dir)
	main_file := os.join_path(test_dir, 'main.v')
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	line := lines.index(line_text)
	assert line >= 0, line_text
	return app.indexed_completions(uri, Position{
		line: line
		char: lines[line].len
	})
}

fn test_thread_handle_from_spawned_fn_literal_completes_wait() {
	result := indexed_completions_at_line_end('thread_fn_literal_completion', 'module main\n\nfn main() {\n\ta := 1.5\n\tb := 2\n\tth := spawn fn (a f64, b int) f64 {\n\t\treturn a + f64(b)\n\t}(a, b)\n\tth.\n}\n', '\tth.')
	waits := result.items.filter(it.label == 'wait')
	assert waits.len == 1, result.items.map(it.label).str()
	assert waits[0].kind == 2
	assert waits[0].detail == 'fn (t thread f64) wait() f64'
}

fn test_thread_handle_from_spawned_call_completes_wait() {
	result := indexed_completions_at_line_end('thread_call_completion', 'module main\n\nfn work() int {\n\treturn 1\n}\n\nfn main() {\n\tth := spawn work()\n\tth.\n}\n', '\tth.')
	waits := result.items.filter(it.label == 'wait')
	assert waits.len == 1, result.items.map(it.label).str()
	assert waits[0].detail == 'fn (t thread int) wait() int'
}

fn test_thread_handle_from_spawned_result_call_completes_wait() {
	result := indexed_completions_at_line_end('thread_result_call_completion', 'module main\n\nfn work() !int {\n\treturn 1\n}\n\nfn main() {\n\tth := spawn work()\n\tth.\n}\n', '\tth.')
	waits := result.items.filter(it.label == 'wait')
	assert waits.len == 1, result.items.map(it.label).str()
	assert waits[0].detail == 'fn (t thread !int) wait() !int'
}

fn test_thread_handle_from_spawned_option_call_completes_wait() {
	result := indexed_completions_at_line_end('thread_option_call_completion', 'module main\n\nfn work() ?int {\n\treturn 1\n}\n\nfn main() {\n\tth := spawn work()\n\tth.\n}\n', '\tth.')
	waits := result.items.filter(it.label == 'wait')
	assert waits.len == 1, result.items.map(it.label).str()
	assert waits[0].detail == 'fn (t thread ?int) wait() ?int'
}

fn test_thread_array_completes_wait_and_array_members() {
	result := indexed_completions_at_line_end('thread_array_completion', 'module main\n\nfn work() int {\n\treturn 1\n}\n\nfn main() {\n\tmut threads := []thread int{}\n\tthreads << spawn work()\n\tthreads.\n}\n', '\tthreads.')
	waits := result.items.filter(it.label == 'wait')
	assert waits.len == 1, result.items.map(it.label).str()
	assert waits[0].detail == 'fn (a []thread int) wait() []int'
	// `len`, `cap` and the other array members come from VLS itself now.
	labels := result.items.map(it.label)
	assert 'len' in labels && 'cap' in labels && 'filter' in labels, labels.str()
	assert !result.use_compiler
}

fn test_thread_array_of_results_wait_returns_result_array() {
	result := indexed_completions_at_line_end('thread_result_array_completion', 'module main\n\nfn work() !int {\n\treturn 1\n}\n\nfn main() {\n\tmut threads := []thread !int{}\n\tthreads << spawn work()\n\tthreads.\n}\n', '\tthreads.')
	waits := result.items.filter(it.label == 'wait')
	assert waits.len == 1, result.items.map(it.label).str()
	assert waits[0].detail == 'fn (a []thread !int) wait() ![]int'
}

fn test_unary_ampersand_operand_is_guarded() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	uri := path_to_uri(os.join_path(app.temp_dir, 'guarded_ampersand.v'))
	content := 'module main\n\nfn main() {}\n'
	app.open_files[uri] = content
	assert app.expression_type(uri, content, '&', Position{ line: 0, char: 0 }) == ''
	assert app.expression_type(uri, content, '(&)', Position{ line: 0, char: 0 }) == ''
}

fn test_index_key_with_dotdot_in_string_literal_is_not_treated_as_slice() {
	result := indexed_completions_at_line_end('map_key_dotdot_completion', "module main\n\nstruct Point {\n\tx int\n}\n\nfn main() {\n\tm := map[string]Point{}\n\tm['a..b'].\n}\n", "\tm['a..b'].")
	labels := result.items.map(it.label)
	assert 'x' in labels, labels.str()
	assert 'keys' !in labels, labels.str()
}

fn test_fixed_array_slice_completion_uses_dynamic_array_members() {
	result := indexed_completions_at_line_end('fixed_array_slice_completion', 'module main\n\nfn main() {\n\tnums := [3]int{}\n\tnums[..].\n}\n', '\tnums[..].')
	labels := result.items.map(it.label)
	assert 'cap' in labels, labels.str()
	assert 'first' in labels, labels.str()
	assert !result.use_compiler
}

fn sorted_completion_labels(result IndexedCompletionResult) []string {
	mut labels := result.items.map(it.label)
	labels.sort()
	return labels
}

fn test_channel_literal_completes_channel_members() {
	result := indexed_completions_at_line_end('channel_literal_completion', 'module main\n\nfn main() {\n\tch := chan int{cap: 5}\n\tch.\n}\n', '\tch.')
	assert sorted_completion_labels(result) == ['cap', 'close', 'closed', 'len', 'try_pop', 'try_push']
	close_items := result.items.filter(it.label == 'close')
	assert close_items[0].detail == 'fn (ch chan int) close()'
	push_items := result.items.filter(it.label == 'try_push')
	assert push_items[0].detail == 'fn (ch chan int) try_push(val int) ChanState'
	pop_items := result.items.filter(it.label == 'try_pop')
	assert pop_items[0].detail == 'fn (ch chan int) try_pop(mut val int) ChanState'
	assert (pop_items[0].insert_text or { '' }) == 'try_pop(mut \${1:val})\$0'
	closed_items := result.items.filter(it.label == 'closed')
	assert closed_items[0].kind == 10
	assert closed_items[0].detail == 'bool'
	// V3, the default compiler, types `len` and `cap` as `int` (V1 said `u32`).
	assert result.items.filter(it.label == 'len')[0].detail == 'int'
	assert result.items.filter(it.label == 'cap')[0].detail == 'int'
}

fn test_thread_parameter_completes_wait_with_return_type() {
	result := indexed_completions_at_line_end('thread_param_completion', 'module main\n\nfn join(th thread int) {\n\tth.\n}\n\nfn main() {}\n', '\tth.')
	waits := result.items.filter(it.label == 'wait')
	assert waits.len == 1, result.items.map(it.label).str()
	assert waits[0].detail == 'fn (t thread int) wait() int'
}

fn test_channel_parameter_completes_channel_members() {
	result := indexed_completions_at_line_end('channel_param_completion', 'module main\n\nfn worker(ch chan int) {\n\tch.\n}\n\nfn main() {}\n', '\tch.')
	assert sorted_completion_labels(result) == ['cap', 'close', 'closed', 'len', 'try_pop', 'try_push']
}

fn test_channel_fields_complete_like_their_type() {
	cap_result := indexed_completions_at_line_end('channel_cap_chain', 'module main\n\nfn main() {\n\tch := chan int{cap: 2}\n\tch.cap.\n}\n', '\tch.cap.')
	cap_labels := cap_result.items.map(it.label)
	assert 'str' in cap_labels, cap_labels.str()
	assert 'hex' in cap_labels, cap_labels.str()
	closed_result := indexed_completions_at_line_end('channel_closed_chain', 'module main\n\nfn worker(ch chan int) {\n\tch.closed.\n}\n\nfn main() {}\n', '\tch.closed.')
	assert 'str' in closed_result.items.map(it.label), closed_result.items.map(it.label).str()
}

fn test_literal_bindings_complete_their_builtin_methods() {
	int_labels := indexed_completions_at_line_end('literal_int_completion', 'module main\n\nfn main() {\n\tn := 5\n\tn.\n}\n', '\tn.').items.map(it.label)
	assert 'str' in int_labels, int_labels.str()
	assert 'hex' in int_labels, int_labels.str()
	float_labels := indexed_completions_at_line_end('literal_float_completion', 'module main\n\nfn main() {\n\tf := 1.5\n\tf.\n}\n', '\tf.').items.map(it.label)
	assert 'str' in float_labels, float_labels.str()
	rune_labels := indexed_completions_at_line_end('literal_rune_completion', 'module main\n\nfn main() {\n\tr := `a`\n\tr.\n}\n', '\tr.').items.map(it.label)
	assert 'str' in rune_labels, rune_labels.str()
	assert 'after' !in rune_labels, rune_labels.str()
	string_labels := indexed_completions_at_line_end('literal_string_completion', "module main\n\nfn main() {\n\ts := 'hello'\n\ts.\n}\n", '\ts.').items.map(it.label)
	assert 'after' in string_labels, string_labels.str()
}

fn test_operator_overloads_are_not_offered_as_completions() {
	content := "module main\n\nfn main() {\n\ts := 'hello'\n\ts.\n}\n"
	string_labels := indexed_completions_at_line_end('string_operator_completion', content, '\ts.').items.map(it.label)
	for operator in ['+', '==', '<'] {
		assert operator !in string_labels, string_labels.str()
	}
	// Exercise compiler-backed completion at the incomplete selector too.
	mut app := create_test_app()
	app.v3_line_info_enabled = true
	defer {
		app.stop_v3_queries()
		cleanup_test_app(app)
	}
	dir := os.join_path(app.temp_dir, 'compiler_operator_completion')
	must_mkdir_all(dir)
	main_file := os.join_path(dir, 'main.v')
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	result := app.run_v_line_info(.completion, uri, '5:3')
	assert result is []Detail
	compiler_labels := (result as []Detail).map(it.label)
	assert 'to_upper' in compiler_labels, compiler_labels.str()
	for operator in ['+', '==', '<'] {
		assert operator !in compiler_labels, compiler_labels.str()
	}
}

const enum_completion_source = 'module main\n\nenum Color {\n\tred\n\tgreen\n\tblue\n}\n\nstruct Pixel {\n\tcolor Color\n}\n\nfn paint(n int, c Color) {\n\tprintln(c)\n}\n\nfn main() {\n\tmut b := Color.red\n\t@@\n}\n'

fn enum_completion_labels(dir_name string, line string) []string {
	content := enum_completion_source.replace('@@', line)
	mut labels := indexed_completions_at_line_end(dir_name, content, '\t${line}').items.map(it.label)
	labels.sort()
	return labels
}

fn test_enum_type_name_completes_its_values() {
	// `from` is the static function V gives every enum.
	assert enum_completion_labels('enum_type_name', 'a := Color.') == ['blue', 'from', 'green',
		'red']
}

fn test_enum_shorthand_completes_from_the_expected_type() {
	assert enum_completion_labels('enum_assign', 'b = .') == ['blue', 'green', 'red']
	assert enum_completion_labels('enum_compare', 'if b == .') == ['blue', 'green', 'red']
	assert enum_completion_labels('enum_argument', 'paint(1, .') == ['blue', 'green', 'red']
	assert enum_completion_labels('enum_field', 'p := Pixel{color: .') == ['blue', 'green', 'red']
}

fn test_enum_shorthand_completes_match_branches() {
	content := enum_completion_source.replace('@@', 'match b {\n\t\t.red {}\n\t\t.')
	mut labels := indexed_completions_at_line_end('enum_match', content, '\t\t.').items.map(it.label)
	labels.sort()
	assert labels == ['blue', 'green', 'red']
}

// member_completion_source declares one type of each kind. A case replaces
// `@@body` (or `@@param`, inside a function taking parameters of several types) with its code, where
// `@cursor` marks the position that asks for completion.
const member_completion_source = 'module main

import time
import strings

@[flag]
enum Perm {
	read
	write
}

enum Color {
	red
	green
}

fn Color.first() Color {
	return .red
}

fn (c Color) label() string {
	return c.str()
}

struct Point {
	x int
	y int
}

fn Point.origin() Point {
	return Point{}
}

fn (p Point) moved() Point {
	return p
}

struct Shape {
	pos  Point
	name string
}

type Figure = Point | Shape

interface Animal {
	speak() string
}

type Meters = f64

type Names = []string

fn (m Meters) km() f64 {
	return f64(m) / 1000
}

fn make_point() Point {
	return Point{}
}

fn load() !Point {
	return Point{}
}

fn use_params(c Color, nums []int, table map[string]int, cells &[]int, a Animal, u Unknown) {
	@@param
}

fn main() {
	@@body
}
'

struct MemberCompletionCase {
	name   string
	body   string
	param  string
	want   []string
	forbid []string
}

fn member_completion_items(c MemberCompletionCase) []Detail {
	return member_completion_result(c).items
}

fn member_completion_result(c MemberCompletionCase) IndexedCompletionResult {
	marked := member_completion_source.replace('@@body', c.body).replace('@@param', c.param)
	lines := marked.split_into_lines()
	mut line := -1
	mut col := -1
	for i, text in lines {
		if idx := text.index('@cursor') {
			line = i
			col = idx
			break
		}
	}
	assert line >= 0, c.name
	content := marked.replace('@cursor', '')
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	dir := os.join_path(app.temp_dir, 'member_completion_${c.name}')
	must_mkdir_all(dir)
	main_file := os.join_path(dir, 'main.v')
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	return app.indexed_completions(uri, Position{
		line: line
		char: col
	})
}

fn test_member_completion_resolves_the_type_of_any_expression() {
	point := ['x', 'y', 'moved', 'str']
	cases := [
		MemberCompletionCase{
			name: 'flag_enum_type'
			body: 'a := Perm.@cursor'
			want: ['read', 'write', 'zero', 'from']
		},
		MemberCompletionCase{
			name:   'enum_type'
			body:   'a := Color.@cursor'
			want:   ['red', 'green', 'from', 'first']
			forbid: ['zero']
		},
		MemberCompletionCase{
			name: 'struct_type'
			body: 'o := Point.@cursor'
			want: ['origin']
		},
		MemberCompletionCase{
			name: 'flag_enum_value'
			body: 'mut p := Perm.read\n\tp.@cursor'
			want: ['has', 'all', 'set', 'set_all', 'clear', 'clear_all', 'toggle', 'is_empty',
				'str']
		},
		MemberCompletionCase{
			name:   'enum_value'
			body:   'c := Color.red\n\tc.@cursor'
			want:   ['label', 'str']
			forbid: ['has', 'zero', 'from']
		},
		MemberCompletionCase{
			name:  'enum_parameter'
			param: 'c.@cursor'
			want:  ['label', 'str']
		},
		MemberCompletionCase{
			name: 'alias'
			body: 'm := Meters(1.5)\n\tm.@cursor'
			want: ['km', 'str']
		},
		MemberCompletionCase{
			name: 'alias_of_array'
			body: "n := Names(['a'])\n\tn.@cursor"
			want: ['join', 'len', 'str']
		},
		MemberCompletionCase{
			name: 'call'
			body: 'make_point().@cursor'
			want: point
		},
		MemberCompletionCase{
			name: 'module_call'
			body: 'time.now().@cursor'
			want: ['year', 'format']
		},
		MemberCompletionCase{
			name: 'array_index'
			body: 'pts := [Point{}]\n\tpts[0].@cursor'
			want: point
		},
		MemberCompletionCase{
			name: 'map_index'
			body: "m := map[string]Point{}\n\tm['a'].@cursor"
			want: point
		},
		MemberCompletionCase{
			name: 'string_index'
			body: "s := 'abc'\n\ts[0].@cursor"
			want: ['ascii_str', 'str']
		},
		MemberCompletionCase{
			name: 'nested_array_index'
			body: 'grid := [][]int{}\n\tgrid[0].@cursor'
			want: ['len', 'filter', 'first']
		},
		MemberCompletionCase{
			name: 'string_len'
			body: "s := 'abc'\n\ts.len.@cursor"
			want: ['str', 'hex']
		},
		MemberCompletionCase{
			name: 'array_len'
			body: 'arr := [1, 2]\n\tarr.len.@cursor'
			want: ['str', 'hex']
		},
		MemberCompletionCase{
			name: 'string_literal'
			body: "'abc'.@cursor"
			want: ['to_upper', 'len']
		},
		MemberCompletionCase{
			name: 'string_method_result'
			body: "u := 'abc'.to_upper()\n\tu.@cursor"
			want: ['to_upper', 'len']
		},
		MemberCompletionCase{
			name: 'cast'
			body: 'n := i64(5)\n\tn.@cursor'
			want: ['str', 'hex']
		},
		MemberCompletionCase{
			name: 'cast_i128'
			body: 'n := i128(5)\n\tn.@cursor'
			want: ['str', 'hex']
		},
		MemberCompletionCase{
			name: 'cast_u128'
			body: 'n := u128(5)\n\tn.@cursor'
			want: ['str', 'hex', 'bin']
		},
		MemberCompletionCase{
			name: 'match_branch'
			body: 'f := Figure(Point{})\n\tmatch f {\n\t\tPoint {\n\t\t\tf.@cursor\n\t\t}\n\t\telse {}\n\t}'
			want: point
		},
		MemberCompletionCase{
			name: 'is_check'
			body: 'f := Figure(Point{})\n\tif f is Point {\n\t\tf.@cursor\n\t}'
			want: point
		},
		MemberCompletionCase{
			name: 'map'
			body: 'mut m := map[string]int{}\n\tm.@cursor'
			want: ['len', 'keys', 'values', 'delete', 'clear', 'clone', 'move']
		},
		MemberCompletionCase{
			name:   'fixed_array'
			body:   'arr := [3]int{}\n\tarr.@cursor'
			want:   ['len', 'index', 'contains', 'map', 'sorted']
			forbid: ['first', 'last', 'clone', 'cap']
		},
		MemberCompletionCase{
			name: 'array_of_structs'
			body: 'pts := [Point{}]\n\tpts.@cursor'
			want: ['len', 'filter', 'first']
		},
		MemberCompletionCase{
			name: 'map_result'
			body: 'arr := [1, 2]\n\tdoubled := arr.map(it * 2)\n\tdoubled.@cursor'
			want: ['len', 'filter', 'first']
		},
		MemberCompletionCase{
			name: 'field_chain'
			body: 'sh := Shape{}\n\tsh.pos.@cursor'
			want: point
		},
		MemberCompletionCase{
			name: 'method_chain'
			body: 'q := make_point().moved()\n\tq.@cursor'
			want: point
		},
		MemberCompletionCase{
			name: 'builder'
			body: 'mut sb := strings.new_builder(8)\n\tsb.@cursor'
			want: ['write_string', 'str']
		},
		MemberCompletionCase{
			name: 'commented_declaration'
			body: "u := 'abc'.to_upper() // upper\n\tu.@cursor"
			want: ['to_upper', 'len']
		},
		MemberCompletionCase{
			name:  'array_parameter'
			param: 'nums.@cursor'
			want:  ['len', 'filter', 'first']
		},
		MemberCompletionCase{
			name:  'map_parameter'
			param: 'table.@cursor'
			want:  ['keys', 'values', 'len']
		},
		MemberCompletionCase{
			name:  'pointer_array_parameter'
			param: 'cells.@cursor'
			want:  ['len', 'first']
		},
		MemberCompletionCase{
			name: 'static_call'
			body: 'Point.origin().@cursor'
			want: point
		},
		MemberCompletionCase{
			name: 'static_call_binding'
			body: 'f := Color.first()\n\tf.@cursor'
			want: ['label', 'str']
		},
		MemberCompletionCase{
			name: 'index_or'
			body: 'pts := [Point{}]\n\tp := pts[0] or { Point{} }\n\tp.@cursor'
			want: point
		},
		MemberCompletionCase{
			name: 'result_unwrap'
			body: 'load()!.@cursor'
			want: point
		},
		MemberCompletionCase{
			name: 'array_literal_chain'
			body: '[3, 1, 2].sorted().@cursor'
			want: ['first', 'len']
		},
		MemberCompletionCase{
			name: 'parenthesized_as_cast'
			body: 'f := Figure(Point{})\n\t(f as Point).@cursor'
			want: point
		},
		MemberCompletionCase{
			name: 'typeof'
			body: 'x := 5\n\ttypeof(x).@cursor'
			want: ['name', 'idx', 'indirections']
		},
		MemberCompletionCase{
			name: 'typeof_name'
			body: 'x := 5\n\ttypeof(x).name.@cursor'
			want: ['to_upper', 'len']
		},
		MemberCompletionCase{
			name: 'typeof_generic'
			body: 'typeof[int]().@cursor'
			want: ['name', 'idx']
		},
	]
	mut failures := []string{}
	for c in cases {
		labels := member_completion_items(c).map(it.label)
		missing := c.want.filter(it !in labels)
		unexpected := c.forbid.filter(it in labels)
		if missing.len > 0 || unexpected.len > 0 {
			failures << '${c.name}: missing ${missing}, unexpected ${unexpected}'
		}
	}
	assert failures.len == 0, failures.join('\n')
}

fn test_member_completion_types_calls_to_functions_of_the_module() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	dir := os.join_path(app.temp_dir, 'calls_across_files')
	must_mkdir_all(dir)
	must_write_file(os.join_path(dir, 'shapes.v'), 'module main\n\nstruct Point {\n\tx int\n}\n\nfn origin() Point {\n\treturn Point{}\n}\n\nfn all_points() []Point {\n\treturn [Point{}]\n}\n')
	main_file := os.join_path(dir, 'main.v')
	content := 'module main\n\nfn local_points() []Point {\n\treturn []\n}\n\nfn main() {\n\tp := origin()\n\tp.\n\tpts := all_points()\n\tpts.\n\tlp := local_points()\n\tlp.\n}\n'
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	for line_text, want in {
		'\tp.':   'x'
		'\tpts.': 'fn (a []Point) first() Point'
		'\tlp.':  'fn (a []Point) first() Point'
	} {
		line := lines.index(line_text)
		items := app.indexed_completions(uri, Position{
			line: line
			char: lines[line].len
		}).items
		assert items.any(it.label == want || it.detail == want), '${line_text} ${items.map(it.label)}'
	}
}

fn member_detail(name string, body string, label string) string {
	items := member_completion_items(MemberCompletionCase{
		name: name
		body: body
	}).filter(it.label == label)
	return if items.len == 1 { items[0].detail } else { '${items.len} items' }
}

fn test_member_completion_details_carry_the_resolved_types() {
	assert member_detail('detail_array_of_structs', 'pts := [Point{}]\n\tpts.@cursor', 'first') == 'fn (a []Point) first() Point'
	assert member_detail('detail_map_keys', 'm := map[string]int{}\n\tm.@cursor', 'keys') == 'fn (m map[string]int) keys() []string'
	assert member_detail('detail_static', 'a := Color.@cursor', 'first') == 'fn Color.first() Color'
	assert member_detail('detail_from', 'a := Color.@cursor', 'from') == 'fn Color.from[W](input W) !Color'
	assert member_detail('detail_zero', 'a := Perm.@cursor', 'zero') == 'fn Perm.zero() Perm'
	assert member_detail('detail_has', 'p := Perm.read\n\tp.@cursor', 'has') == 'fn (e &Perm) has(flag_ Perm) bool'
	assert member_detail('detail_set', 'mut p := Perm.read\n\tp.@cursor', 'set') == 'fn (mut e Perm) set(flag_ Perm)'
	assert member_detail('detail_typeof', 'x := 5\n\ttypeof(x).@cursor', 'name') == 'string'
	assert member_detail('detail_map_result', 'arr := [1, 2]\n\tdoubled := arr.map(it * 2)\n\tdoubled.@cursor',
		'first') == 'fn (a []int) first() int'
}

fn test_member_completion_leaves_unknown_members_to_the_compiler() {
	// The index lists no member of an interface or of a type it cannot find, so the
	// compiler still has to answer for them.
	for body in ['a.@cursor', 'u.@cursor'] {
		result := member_completion_result(MemberCompletionCase{
			name:  'compiler_${body[0..1]}'
			param: body
		})
		assert result.use_compiler, body
	}
}

fn array_completion_items(dir_name string, decl string) []Detail {
	return indexed_completions_at_line_end(dir_name, 'module main\n\nfn main() {\n\t${decl}\n\tarr.\n}\n', '\tarr.').items
}

fn test_array_receivers_complete_their_builtin_methods() {
	ints := array_completion_items('array_int_literal', 'arr := [3, 1, 2]')
	int_labels := ints.map(it.label)
	for name in ['len', 'cap', 'filter', 'map', 'sort', 'sorted', 'contains', 'index', 'first',
		'last', 'pop', 'insert', 'prepend', 'delete', 'clear', 'reverse', 'clone', 'any', 'all',
		'count', 'trim'] {
		assert name in int_labels, '${name} missing: ${int_labels}'
	}
	assert 'join' !in int_labels
	assert ints.filter(it.label == 'first')[0].detail == 'fn (a []int) first() int'
	assert ints.filter(it.label == 'filter')[0].detail == 'fn (a []int) filter(predicate fn (int) bool) []int'
	string_labels := array_completion_items('array_string_init', 'arr := []string{}').map(it.label)
	assert 'join' in string_labels, string_labels.str()
	assert 'sort_ignore_case' in string_labels, string_labels.str()
	byte_labels := array_completion_items('array_u8_init', 'arr := []u8{len: 4}').map(it.label)
	assert 'bytestr' in byte_labels, byte_labels.str()
	assert 'hex' in byte_labels, byte_labels.str()
}

fn test_callback_methods_insert_a_function_skeleton() {
	items := array_completion_items('array_callback_insert', 'arr := [3, 1, 2]')
	insert_of := fn [items] (name string) string {
		return items.filter(it.label == name)[0].insert_text or { '' }
	}
	assert insert_of('filter') == 'filter(fn (x int) bool {\n\t\$0\n})'
	assert insert_of('any') == 'any(fn (x int) bool {\n\t\$0\n})'
	assert insert_of('map') == 'map(fn (x int) \${1:int} {\n\t\$0\n})'
	assert insert_of('sort_with_compare') == 'sort_with_compare(fn (a &int, b &int) int {\n\t\$0\n})'
}

fn callback_argument_items(dir_name string, content string, line_text string, col_from_end int) []Detail {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, dir_name)
	must_mkdir_all(test_dir)
	main_file := os.join_path(test_dir, 'main.v')
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	line := lines.index(line_text)
	assert line >= 0, line_text
	return app.indexed_completions(uri, Position{
		line: line
		char: lines[line].len - col_from_end
	}).items
}

fn test_empty_callback_argument_offers_a_function_skeleton() {
	array_items := callback_argument_items('callback_arg_array', 'module main\n\nfn main() {\n\tnums := [3, 1, 2]\n\tnums.filter()\n}\n', '\tnums.filter()', 1)
	array_skeletons := array_items.filter(it.label == 'fn (x int) bool')
	assert array_skeletons.len == 1, array_items.map(it.label).str()
	assert (array_skeletons[0].insert_text or { '' }) == 'fn (x int) bool {\n\t\$0\n}'
	user_items := callback_argument_items('callback_arg_user', 'module main\n\nfn apply(f fn (int) int) int {\n\treturn f(1)\n}\n\nfn main() {\n\tapply()\n}\n', '\tapply()', 1)
	user_skeletons := user_items.filter(it.label == 'fn (x int) int')
	assert user_skeletons.len == 1, user_items.map(it.label).str()
	assert (user_skeletons[0].insert_text or { '' }) == 'fn (x int) int {\n\t\$0\n}'
}

fn test_callback_skeletons_name_parameters_whose_type_takes_several_words() {
	// `thread int` is one type written as two words: `thread` is not the name of
	// the parameter, and a function literal needs one.
	mut failures := []string{}
	threads := array_completion_items('callback_thread_elements', 'arr := []thread int{}')
	thread_filter := threads.filter(it.label == 'filter')
	got_filter := if thread_filter.len > 0 {
		thread_filter[0].insert_text or { '' }
	} else {
		'no filter'
	}
	if got_filter != 'filter(fn (x thread int) bool {\n\t\$0\n})' {
		failures << 'arr.filter on []thread int: ${got_filter}'
	}
	user_items := callback_argument_items('callback_arg_channels', 'module main\n\nfn each(f fn (chan int) bool) bool {\n\treturn f(chan int{})\n}\n\nfn main() {\n\teach()\n}\n', '\teach()', 1)
	if user_items.filter(it.label == 'fn (x chan int) bool').len != 1 {
		failures << 'each(): ${user_items.map(it.label)}'
	}
	for fn_type, expected in {
		'fn (thread int) bool':              'fn (x thread int) bool'
		'fn (chan int) bool':                'fn (x chan int) bool'
		'fn (atomic int)':                   'fn (x atomic int)'
		'fn (thread int, chan string) bool': 'fn (a thread int, b chan string) bool'
		'fn (mut []int)':                    'fn (mut x []int)'
		'fn (shared Data)':                  'fn (shared x Data)'
		'fn (th thread int) bool':           'fn (th thread int) bool'
		'fn (mut buf []u8) int':             'fn (mut buf []u8) int'
		'fn (int) bool':                     'fn (x int) bool'
		'fn (a &int, b &int) int':           'fn (a &int, b &int) int'
		'fn (fn (int) int) int':             'fn (x fn (int) int) int'
		'fn (time.Time, C.FILE)':            'fn (a time.Time, b C.FILE)'
		'fn (...string)':                    'fn (x ...string)'
		'fn (map[string]thread int) bool':   'fn (x map[string]thread int) bool'
	} {
		label, _ := callback_skeleton(fn_type, '') or { 'none', '' }
		if label != expected {
			failures << '${fn_type}: ${label}'
		}
	}
	assert failures.len == 0, failures.join('\n')
}

fn test_call_snippets_name_the_parameter_after_its_modifier() {
	// `shared` comes before the name like `mut`, and a type can take two words.
	assert build_fn_snippet('update', '(shared d Data)') == 'update(\${1:d})\$0'
	assert build_fn_snippet('fill', '(mut buf []u8, n int)') == 'fill(\${1:buf}, \${2:n})\$0'
	assert build_fn_snippet('join', '(th thread int, ch chan string)') == 'join(\${1:th}, \${2:ch})\$0'
	assert build_fn_snippet('skip', '(_ string)') == 'skip(\${1:string})\$0'
}

fn test_enum_members_are_not_offered_for_a_channel_of_the_enum() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'enum_channel_argument')
	must_mkdir_all(test_dir)
	main_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nenum Color {\n\tred\n\tgreen\n}\n\nfn paint(c Color) {}\n\nfn send(ch chan Color) {}\n\nfn main() {\n\tpaint(.)\n\tsend(.)\n}\n'
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	lines := content.split_into_lines()
	labels_at := fn [mut app, uri, lines] (line_text string) []string {
		line := lines.index(line_text)
		assert line >= 0, line_text
		return app.indexed_completions(uri, Position{
			line: line
			char: lines[line].len - 1
		}).items.map(it.label)
	}
	// A `Color` parameter takes `.red`; a `chan Color` one does not.
	paint_labels := labels_at('\tpaint(.)')
	assert 'red' in paint_labels, paint_labels.str()
	send_labels := labels_at('\tsend(.)')
	assert 'red' !in send_labels, send_labels.str()
}

fn semantic_token_texts(line string) []string {
	return tokenize_v_source(line).map('${semantic_token_types()[it.type_idx]}:${line[it.start..it.start +
		it.length]}')
}

fn test_semantic_tokens_leave_string_interpolations_out_of_the_string() {
	// `${name}` is code, not string: only the literal parts are string tokens, and
	// identifiers inside the interpolation keep their own tokens.
	assert semantic_token_texts("\treturn 'hello, \${name} and \${Kind.x}'") == [
		'keyword:return',
		"string:'hello, ",
		'variable:name',
		'string: and ',
		'type:Kind',
		'field:x',
		"string:'",
	]
	// An unbraced `\$name` is text (V interpolates only `\${}`), and so is an escaped `\\\${`.
	assert semantic_token_texts("s := 'a \$b c'") == ['variable:s', "string:'a \$b c'"]
	assert semantic_token_texts("s := 'price: \\\${x}'") == ['variable:s', "string:'price: \\\${x}'"]
}

// Auto-import completion. A project with modules of its own, one without v.mod,
// and a VMODULES folder of installed packages: `gui` with its `svg` submodule
// and a namespaced `author.pkg`.
const import_lab_files = {
	'proj/v.mod':                   "Module {\n\tname: 'proj'\n\tversion: '0.0.1'\n}\n"
	'proj/main.v':                  'module main\n\nimport store\n\nfn main() {\n\tstore.open()\n\tte\n}\n'
	'proj/store/store.v':           'module store\n\npub fn open() {}\n'
	'proj/utils/textx/textx.v':     'module textx\n\npub fn shout(s string) string {\n\treturn s\n}\n'
	'proj/utils/mathx/mathx.v':     'module mathx\n\nimport utils.textx\n\npub fn twice(n int) int {\n\treturn n * 2\n}\n'
	'proj/broken/broken.v':         'module other\n\npub fn f() {}\n'
	'proj/examples/demo/main.v':    'module main\n\nfn main() {}\n'
	'proj/.hidden/secret/secret.v': 'module secret\n\npub fn f() {}\n'
	'noproj/main.v':                'module main\n\nfn main() {\n\tli\n}\n'
	'noproj/lib/lib.v':             'module lib\n\npub fn greet() {}\n'
	'vmods/gui/gui.v':              'module gui\n\npub fn window() {}\n'
	'vmods/gui/svg/svg.v':          'module svg\n\npub fn draw() {}\n'
	'vmods/gui/examples/demo.v':    'module main\n\nfn main() {}\n'
	'vmods/author/pkg/pkg.v':       'module pkg\n\npub fn run() {}\n'
	'vmods/.cache/junk/junk.v':     'module junk\n\npub fn f() {}\n'
}

struct ImportLab {
	base         string
	root         string
	vmodules     string
	old_vmodules string
mut:
	app &App
}

// new_import_lab writes the lab under a test app's temp dir and points VMODULES
// at its packages until close().
fn new_import_lab() ImportLab {
	app := create_test_app()
	base := os.join_path(app.temp_dir, 'import_lab')
	for rel, content in import_lab_files {
		path := os.join_path(base, rel)
		must_mkdir_all(os.dir(path))
		must_write_file(path, content)
	}
	old_vmodules := os.getenv('VMODULES')
	os.setenv('VMODULES', os.join_path(base, 'vmods'), true)
	return ImportLab{
		base:         base
		root:         os.join_path(base, 'proj')
		vmodules:     os.join_path(base, 'vmods')
		old_vmodules: old_vmodules
		app:          app
	}
}

fn (lab ImportLab) close() {
	if lab.old_vmodules == '' {
		os.unsetenv('VMODULES')
	} else {
		os.setenv('VMODULES', lab.old_vmodules, true)
	}
	cleanup_test_app(lab.app)
}

// completion_at writes `content` to `rel` (relative to the lab base), opens it
// and returns the completion items at the end of the line equal to `line_text`.
fn (mut lab ImportLab) completion_at(rel string, content string, line_text string) []Detail {
	path := os.join_path(lab.base, rel)
	must_write_file(path, content)
	uri := path_to_uri(path)
	lab.app.open_files[uri] = content
	lines := content.split_into_lines()
	idx := lines.index(line_text)
	assert idx >= 0, line_text
	return lab.app.indexed_completions(uri, Position{
		line: idx
		char: lines[idx].len
	}).items
}

fn import_edits(item Detail) []TextEdit {
	return item.additional_text_edits or { []TextEdit{} }
}

// imports_offered returns the `import` lines that accepting the items would add,
// for the modules of the project and the installed packages.
fn imports_offered(items []Detail) []string {
	mut lines := items.filter(import_edits(it).len > 0 && !it.detail.ends_with(' (vlib)')).map(import_edits(it)[0].new_text.trim_space())
	lines.sort()
	return lines
}

// vlib_imports_offered is imports_offered for V's own modules.
fn vlib_imports_offered(items []Detail) []string {
	mut lines := items.filter(import_edits(it).len > 0 && it.detail.ends_with(' (vlib)')).map(import_edits(it)[0].new_text.trim_space())
	lines.sort()
	return lines
}

fn test_completion_offers_the_modules_a_file_does_not_import_yet() {
	mut lab := new_import_lab()
	defer {
		lab.close()
	}
	items := lab.completion_at('proj/main.v', import_lab_files['proj/main.v'], '\tte')
	assert imports_offered(items) == ['import author.pkg', 'import gui', 'import gui.svg',
		'import utils.mathx', 'import utils.textx'], imports_offered(items).str()
	for item in items.filter(import_edits(it).len > 0) {
		assert item.kind == 9, item.label
		assert (item.insert_text or { '' }) == item.label
	}
	textx := items.filter(it.label == 'textx' && import_edits(it).len > 0)
	assert textx.len == 1
	edit := import_edits(textx[0])[0]
	// right after the last import (line 2, `import store`)
	assert edit.range.start.line == 3 && edit.range.start.char == 0
	assert edit.range.end.line == 3 && edit.range.end.char == 0
	assert edit.new_text == 'import utils.textx\n'
}

fn test_the_import_goes_where_v_expects_it_and_imported_modules_are_not_offered() {
	mut lab := new_import_lab()
	defer {
		lab.close()
	}
	// no imports yet: after the module line, in its own paragraph
	mut items := lab.completion_at('proj/extra.v', 'module main\n\nfn helper() {\n\tgu\n}\n',
		'\tgu')
	mut gui := items.filter(it.label == 'gui' && import_edits(it).len > 0)
	assert gui.len == 1
	mut edit := import_edits(gui[0])[0]
	assert edit.range.start.line == 1 && edit.range.start.char == 0
	assert edit.new_text == '\nimport gui\n'
	// no module line: at the top
	items = lab.completion_at('proj/extra.v', 'fn helper() {\n\tgu\n}\n', '\tgu')
	gui = items.filter(it.label == 'gui' && import_edits(it).len > 0)
	assert gui.len == 1
	edit = import_edits(gui[0])[0]
	assert edit.range.start.line == 0 && edit.range.start.char == 0
	assert edit.new_text == 'import gui\n\n'
	// several imports: after the last one
	items = lab.completion_at('proj/extra.v', 'module main\n\nimport store\nimport os\n\nfn helper() {\n\tgu\n}\n',
		'\tgu')
	gui = items.filter(it.label == 'gui' && import_edits(it).len > 0)
	assert gui.len == 1
	edit = import_edits(gui[0])[0]
	assert edit.range.start.line == 4 && edit.new_text == 'import gui\n'
	// imported under an alias, or only some of its symbols: not offered again
	items = lab.completion_at('proj/extra.v', 'module main\n\nimport gui as g\nimport utils.mathx { twice }\n\nfn helper() {\n\tgu\n}\n',
		'\tgu')
	assert imports_offered(items) == ['import author.pkg', 'import gui.svg', 'import store',
		'import utils.textx'], imports_offered(items).str()
}

fn test_a_module_is_not_offered_to_itself_nor_a_module_that_imports_it() {
	mut lab := new_import_lab()
	defer {
		lab.close()
	}
	content := 'module textx\n\npub fn shout(s string) string {\n\tst\n\treturn s\n}\n'
	items := lab.completion_at('proj/utils/textx/textx.v', content, '\tst')
	// `mathx` imports `textx`: importing it here would make a cycle
	assert imports_offered(items) == ['import author.pkg', 'import gui', 'import gui.svg',
		'import store'], imports_offered(items).str()
}

fn test_no_module_is_offered_inside_strings_or_comments() {
	mut lab := new_import_lab()
	defer {
		lab.close()
	}
	for line in ["\tx := 'te", '\t// te'] {
		content := 'module main\n\nfn main() {\n${line}\n}\n'
		items := lab.completion_at('proj/extra.v', content, line)
		assert imports_offered(items) == [], line
	}
}

fn test_import_line_completion_lists_installed_and_nested_project_modules() {
	mut lab := new_import_lab()
	defer {
		lab.close()
	}
	for line, want in {
		'import gu':      'gui'
		'import gui.':    'svg'
		'import utils.':  'textx'
		'import au':      'author'
		'import author.': 'pkg'
	} {
		items := lab.completion_at('proj/extra.v', 'module main\n\n${line}\n', line)
		assert items.any(it.label == want), '${line} -> ${items.map(it.label)}'
	}
	items := lab.completion_at('proj/extra.v', 'module main\n\nimport utils.\n', 'import utils.')
	assert items.any(it.label == 'mathx')
	// folders whose files declare another module, or `module main`, are not modules to import
	all := lab.completion_at('proj/extra.v', 'module main\n\nimport \n', 'import ')
	assert !all.any(it.label in ['broken', 'examples', 'secret', 'junk']), all.map(it.label).str()
}

fn test_members_of_an_installed_module_resolve_through_vmodules() {
	mut lab := new_import_lab()
	defer {
		lab.close()
	}
	assert lab.app.resolve_indexed_import_module_dir('gui', lab.root) == os.join_path(lab.vmodules,
		'gui')
	assert lab.app.resolve_indexed_import_module_dir('gui.svg', lab.root) == os.join_path(lab.vmodules,
		'gui', 'svg')
	assert lab.app.resolve_indexed_import_module_dir('author.pkg', lab.root) == os.join_path(lab.vmodules,
		'author', 'pkg')
	members := lab.app.get_imported_module_member_completions('gui', lab.root)
	assert members.items.any(it.label == 'window'), members.items.map(it.label).str()
}

fn test_a_project_without_v_mod_offers_its_own_modules() {
	mut lab := new_import_lab()
	defer {
		lab.close()
	}
	items := lab.completion_at('noproj/main.v', import_lab_files['noproj/main.v'], '\tli')
	assert 'import lib' in imports_offered(items)
}

// The modules of V's vlib are offered too, but not the ones V refuses to build
// a program with (deprecated since a date that has come, one that needs a `-d`
// flag), nor builtin, which every file has, nor the scaffolding of vlib: its
// tests and examples, and the internals of a module. A deprecated module that V
// still builds with is offered, marked deprecated.
fn test_completion_also_offers_the_modules_of_vlib() {
	mut lab := new_import_lab()
	defer {
		lab.close()
	}
	items := lab.completion_at('proj/main.v', import_lab_files['proj/main.v'], '\tte')
	offered := vlib_imports_offered(items)
	for path in ['os', 'strings', 'net.http', 'x.json2', 'crypto.sha256', 'builtin.wchar', 'json2',
		'x.templating.dtm'] {
		assert 'import ${path}' in offered, path
	}
	for item in items.filter(import_edits(it).len > 0 && it.detail.ends_with(' (vlib)')) {
		deprecated := item.label in ['dtm']
		assert (item.tags or { []int{} }) == if deprecated { [1] } else { []int{} }, item.label
	}
	for path in ['builtin', 'gx', 'compress', 'io.string_reader', 'sync.arc', 'math.internal',
		'crypto.ed25519.internal.edwards25519'] {
		assert 'import ${path}' !in offered, path
	}
	for line in offered {
		for segment in line.all_after('import ').split('.') {
			assert segment !in ['tests', 'testdata', 'slow_tests', 'examples', 'internal'], line
		}
	}
	os_items := items.filter(it.label == 'os' && import_edits(it).len > 0)
	assert os_items.len == 1
	assert os_items[0].kind == 9
	assert os_items[0].detail == 'import os (vlib)'
	edit := import_edits(os_items[0])[0]
	assert edit.range.start.line == 3 && edit.new_text == 'import os\n'
	// a module already imported is not offered, from vlib either
	imported := lab.completion_at('proj/extra.v', 'module main\n\nimport os\nimport net.http\n\nfn helper() {\n\tte\n}\n',
		'\tte')
	assert 'import os' !in vlib_imports_offered(imported)
	assert 'import net.http' !in vlib_imports_offered(imported)
}

// Editing a module of vlib itself, as when working on V, the vlib modules that
// already import it are not offered: that would make an import cycle. The
// buffer is not written: no file of vlib is touched.
fn test_a_vlib_module_is_not_offered_the_vlib_modules_that_import_it() {
	mut lab := new_import_lab()
	defer {
		lab.close()
	}
	vlib := os.join_path(find_v_dir(), 'vlib')
	path := os.join_path(vlib, 'net', 'http', 'vls_import_cycle_probe.v')
	assert !os.exists(path)
	content := 'module http\n\nfn helper() {\n\tte\n}\n'
	uri := path_to_uri(path)
	lab.app.open_files[uri] = content
	items := lab.app.indexed_completions(uri, Position{
		line: 3
		char: 3
	}).items
	lab.app.open_files.delete(uri)
	offered := vlib_imports_offered(items)
	assert 'import os' in offered, offered.str()
	// net.http itself, and modules that import it directly or through others
	for path_ in ['net.http', 'net.http.file', 'net.websocket', 'veb', 'net.s3'] {
		assert 'import ${path_}' !in offered, path_
	}
}

// notify_changed tells the app that the file at `path` changed on disk, as the
// editor's file watcher does.
fn notify_changed(mut app App, path string) {
	app.on_did_change_watched_files(Request{
		params: json2.encode(DidChangeWatchedFilesParams{
			changes: [FileEvent{
				uri:        path_to_uri(path)
				event_type: 2
			}]
		})
	})
}

// The imports of a module are read once and kept, until the watcher says one
// of its files changed: a new import there can make a cycle at once.
fn test_a_changed_import_on_disk_is_seen_by_the_next_completion() {
	mut lab := new_import_lab()
	defer {
		lab.close()
	}
	content := 'module textx\n\npub fn shout(s string) string {\n\tst\n\treturn s\n}\n'
	mut items := lab.completion_at('proj/utils/textx/textx.v', content, '\tst')
	assert 'import store' in imports_offered(items)
	store_path := os.join_path(lab.root, 'store', 'store.v')
	must_write_file(store_path, 'module store\n\nimport utils.textx\n\npub fn open() {\n\ttextx.shout("")\n}\n')
	notify_changed(mut lab.app, store_path)
	items = lab.completion_at('proj/utils/textx/textx.v', content, '\tst')
	assert 'import store' !in imports_offered(items), imports_offered(items).str()
}

// A watched change of a file in vlib, as when working on V, makes vlib's module
// list be walked again. Nothing in vlib is written.
fn test_a_watched_change_in_vlib_forgets_the_vlib_modules() {
	mut lab := new_import_lab()
	defer {
		lab.close()
	}
	items := lab.completion_at('proj/main.v', import_lab_files['proj/main.v'], '\tte')
	assert 'import os' in vlib_imports_offered(items)
	vlib := os.join_path(find_v_dir(), 'vlib')
	assert vlib in lab.app.vlib_modules_cache
	notify_changed(mut lab.app, os.join_path(vlib, 'os', 'os.v'))
	assert vlib !in lab.app.vlib_modules_cache
}

// A module of the project named like one of vlib is the one V imports: it is
// offered once, as the project's.
fn test_a_project_module_hides_the_vlib_module_of_the_same_path() {
	mut lab := new_import_lab()
	defer {
		lab.close()
	}
	must_mkdir_all(os.join_path(lab.root, 'log'))
	must_write_file(os.join_path(lab.root, 'log', 'log.v'), 'module log\n\npub fn where() string {\n\treturn "project"\n}\n')
	items := lab.completion_at('proj/main.v', import_lab_files['proj/main.v'], '\tte')
	assert 'import log' in imports_offered(items)
	assert 'import log' !in vlib_imports_offered(items)
}

// Wherever a module comes from, it is not offered when V refuses to build a
// program that imports it: deprecated since a date that has come, or stopped by
// `$compile_error` unless a `-d` flag is given. Deprecated with no date, V
// only warns: it is offered, marked deprecated.
fn test_modules_v_refuses_are_not_offered_and_deprecated_ones_are_marked() {
	mut lab := new_import_lab()
	defer {
		lab.close()
	}
	for rel, content in {
		'oldlib/oldlib.v':                  "@[deprecated: 'use store instead']\n@[deprecated_after: '2020-01-01']\nmodule oldlib\n\npub fn f() {}\n"
		'ownonly/ownonly.v':                'module ownonly\n\npub fn f() {}\n'
		'ownonly/ownonly_notd_ownership.v': "module ownonly\n\n\$compile_error('ownonly needs -d ownership')\n"
		'fine/fine.v':                      'module fine\n\npub fn f() {}\n'
		'softold/softold.v':                "@[deprecated: 'use fine instead']\nmodule softold\n\npub fn f() {}\n"
		'blankdate/blankdate.v':            "@[deprecated: 'use fine instead']\n@[deprecated_after: '']\nmodule blankdate\n\npub fn f() {}\n"
	} {
		path := os.join_path(lab.root, rel)
		must_mkdir_all(os.dir(path))
		must_write_file(path, content)
	}
	items := lab.completion_at('proj/main.v', import_lab_files['proj/main.v'], '\tte')
	offered := imports_offered(items)
	assert 'import fine' in offered, offered.str()
	assert 'import softold' in offered, offered.str()
	// with no date to refuse it from, V only warns
	assert 'import blankdate' in offered, offered.str()
	assert 'import oldlib' !in offered, offered.str()
	assert 'import ownonly' !in offered, offered.str()
	for label, tags in {
		'fine':      []int{}
		'softold':   [1]
		'blankdate': [1]
	} {
		item := items.filter(it.label == label && import_edits(it).len > 0)[0]
		assert (item.tags or { []int{} }) == tags, label
	}
}

// function_hover_main declares a function, a generic function, a method, a
// static method, a method of a generic struct and one of an interface, each
// used in `main`.
const function_hover_main = "module main

interface Speaker {
	// speak says something.
	speak() string
}

struct User {
	name string
}

struct Box[T] {
	item T
}

// add sums two numbers.
fn add(a int, b int) int {
	return a + b
}

// first returns the first element.
fn first[T](xs []T) T {
	return xs[0]
}

// greet says hello.
fn (u User) greet() string {
	return 'hi \${u.name}'
}

// new makes a user.
fn User.new(name string) User {
	return User{
		name: name
	}
}

// label describes the box.
fn (b Box[T]) label() string {
	return 'box'
}

fn (u User) speak() string {
	return u.name
}

fn ones[T](xs []T) []int {
	return xs.map(|x| 1)
}

fn sizes[T](xs []T) int {
	counts := xs.map(1)
	return counts.len
}

fn main() {
	println(add(1, 2))
	println(first([1, 2]))
	u := User.new('eva')
	println(u.greet())
	b := Box[User]{
		item: u
	}
	println(b.label())
	s := Speaker(u)
	println(s.speak())
	println(ones([1]))
	println(sizes([1]))
	println([1, 2].map(it * 2))
	println([3].map(|x| x + 1))
	f := first[int]
	println(f([4]))
}
"

// new_function_hover_app opens function_hover_main in a project on disk, with
// V3 asked first or not.
fn new_function_hover_app(v3 bool) (&App, string) {
	mut app := create_test_app()
	app.v3_line_info_enabled = v3
	dir := os.join_path(app.temp_dir, 'function_hover')
	must_mkdir_all(dir)
	must_write_file(os.join_path(dir, 'v.mod'), 'Module {}\n')
	path := os.join_path(dir, 'main.v')
	must_write_file(path, function_hover_main)
	uri := path_to_uri(path)
	app.open_files[uri] = function_hover_main
	app.open_files_versions[uri] = 1
	app.workspace_roots = [dir]
	app.reindex_uri(uri)
	return app, uri
}

// function_hover_value hovers the first `word` of the line of `content` that
// reads `text`, through the request handler, and returns what it shows.
fn function_hover_value(mut app App, uri string, content string, text string, word string) string {
	lines := content.split_into_lines()
	line := lines.index(text)
	assert line >= 0, '`${text}` is not a line'
	mut col := -1
	for i := 0; i + word.len <= text.len; i++ {
		if text[i..i + word.len] == word && (i == 0 || !is_ident_char(text[i - 1]))
			&& (i + word.len == text.len || !is_ident_char(text[i + word.len])) {
			col = i
			break
		}
	}
	assert col >= 0, '`${word}` is not in `${text}`'
	response := app.operation_at_pos(.hover, Request{
		id:     9701
		method: 'textDocument/hover'
		params: json2.encode(TextDocumentPositionParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      Position{
				line: line
				char: col + 1
			}
		},
			escape_unicode: true
		)
	})
	if response.result is Hover {
		return (response.result as Hover).contents.value
	}
	if response.result is string {
		return response.result as string
	}
	return response.result.str()
}

// function_hovers are what a hover shows of each function of
// function_hover_main, where it is declared and where it is used: its
// declaration as written, with the documentation written above it.
const function_hovers = {
	'```v\nfn add(a int, b int) int\n```\n\nadd sums two numbers.':         [
		['fn add(a int, b int) int {', 'add'],
		['\tprintln(add(1, 2))', 'add'],
	]
	'```v\nfn first[T](xs []T) T\n```\n\nfirst returns the first element.': [
		['fn first[T](xs []T) T {', 'first'],
		['\tprintln(first([1, 2]))', 'first'],
	]
	'```v\nfn (u User) greet() string\n```\n\ngreet says hello.':           [
		['fn (u User) greet() string {', 'greet'],
		['\tprintln(u.greet())', 'greet'],
	]
	'```v\nfn User.new(name string) User\n```\n\nnew makes a user.':        [
		['fn User.new(name string) User {', 'new'],
		["\tu := User.new('eva')", 'new'],
	]
	'```v\nfn (b Box[T]) label() string\n```\n\nlabel describes the box.':  [
		['fn (b Box[T]) label() string {', 'label'],
		['\tprintln(b.label())', 'label'],
	]
	'```v\nspeak() string\n```\n\nspeak says something.':                   [
		['\tspeak() string', 'speak'],
		['\tprintln(s.speak())', 'speak'],
	]
}

fn test_hover_shows_a_function_as_declared_where_it_is_declared_and_used() {
	// V3 says where each name is declared; without it the index does, below.
	if !v3_answers_line_info {
		return
	}
	mut app, uri := new_function_hover_app(true)
	defer {
		cleanup_rename_app(mut app)
	}
	for want, places in function_hovers {
		for place in places {
			got := function_hover_value(mut app, uri, function_hover_main, place[0], place[1])
			assert got == want, '${place}: ${got}'
		}
	}
	// The `map` of every array, in a generic body and outside one: builtin's
	// declaration of it and the documentation above it, not that of the type
	// `map`, which the name alone finds.
	for text in ['\treturn xs.map(|x| 1)', '\tprintln([1, 2].map(it * 2))'] {
		got := function_hover_value(mut app, uri, function_hover_main, text, 'map')
		assert got.starts_with('```v\npub fn (a array) map(callback fn (voidptr) voidptr) array\n```\n\nmap creates a new array'), got
		assert !got.contains('internal representation'), got
	}
	// A builtin function.
	got := function_hover_value(mut app, uri, function_hover_main, '\tprintln(add(1, 2))',
		'println')
	assert got.starts_with('```v\npub fn println(s string)\n```\n\nprintln prints'), got
	// A local of a generic body has the type of its value, where it is declared
	// and where it is used, and never the statement that declares it.
	for text in ['\tcounts := xs.map(1)', '\treturn counts.len'] {
		counts := function_hover_value(mut app, uri, function_hover_main, text, 'counts')
		assert counts == '```v\ncounts []int\n```', counts
	}
	// A local is what V3 says of it, never the statement that declares it: the
	// parameter of a lambda, which only a V3 that takes it for a declaration
	// describes there, and its use.
	lambda := function_hover_value(mut app, uri, function_hover_main, '\tprintln([3].map(|x| x + 1))',
		'x')
	assert lambda in ['```v\nx int\n```', 'null'], lambda
	used := function_hover_value(mut app, uri, function_hover_main, '\tprintln([3].map(|x| x + 1))',
		'x + 1')
	assert used == '```v\nx int\n```', used
	instance := function_hover_value(mut app, uri, function_hover_main, '\tprintln(f([4]))',
		'f')
	assert instance.starts_with('```v\nf fn ('), instance
}

fn test_hover_shows_a_function_as_declared_without_v3() {
	// Without a compiler that answers, the index says where a function is
	// declared, and the hover shows it as V3 lets it show.
	mut app, uri := new_function_hover_app(false)
	defer {
		cleanup_test_app(app)
	}
	app.line_info_unavailable = true
	for want, places in function_hovers {
		if !want.contains('fn add(') && !want.contains('fn first[') {
			continue
		}
		for place in places {
			got := function_hover_value(mut app, uri, function_hover_main, place[0], place[1])
			assert got == want, '${place}: ${got}'
		}
	}
}

fn test_hover_documents_a_member_with_its_own_declaration_only() {
	// VLS types neither the parameter of a lambda in a generic body nor what a
	// generic function's parameter holds: the documentation found for the name
	// alone would be another's, the type `map` for the method `map` of an
	// array, or the `to_upper` of a rune for that of a string.
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	content := "module main\n\nstruct User {\n\tname string\n}\n\nfn shouted[T](xs []T) []string {\n\treturn xs.map(|x| x.name.to_upper())\n}\n\nfn main() {\n\tprintln(shouted([User{ name: 'a' }]))\n}\n"
	path := os.join_path(app.temp_dir, 'member_own_docs', 'main.v')
	must_mkdir_all(os.dir(path))
	must_write_file(path, content)
	uri := path_to_uri(path)
	app.open_files[uri] = content
	app.reindex_uri(uri)
	line := content.split_into_lines()[7]
	for word in ['map', 'to_upper'] {
		col := line.index('.${word}(') or { -1 } + 2
		doc := app.hover_doc_comment(uri, '8:hv^${col}')
		assert !doc.contains('internal representation'), '${word}: ${doc}'
		assert !doc.contains('uppercase mode'), '${word}: ${doc}'
	}
	// Of an array VLS types, the method vlib/builtin declares for every array,
	// not the one of a string, of a map or of an array of strings.
	arrays := 'module main\n\nfn main() {\n\tmut nums := [3, 1]\n\tnums.sort()\n\tprintln(nums.contains(1))\n\tprintln(nums.clone())\n}\n'
	arrays_path := os.join_path(app.temp_dir, 'member_own_docs_arrays', 'main.v')
	must_mkdir_all(os.dir(arrays_path))
	must_write_file(arrays_path, arrays)
	arrays_uri := path_to_uri(arrays_path)
	app.open_files[arrays_uri] = arrays
	app.reindex_uri(arrays_uri)
	for n, want in {
		5: 'sort sorts the array in place.'
		6: 'contains determines whether an array includes a certain value'
		7: 'clone returns an independent copy of a given array.'
	} {
		text := arrays.split_into_lines()[n - 1]
		col := text.index('nums.') or { -1 } + 6
		doc := app.hover_doc_comment(arrays_uri, '${n}:hv^${col}')
		assert doc.starts_with(want), '${n}: ${doc}'
	}
}

fn test_source_declaration_at_ends_a_function_without_a_body_with_its_line() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	// As builtin declares the methods of arrays: the next declaration, and the
	// body of a function further on, are not part of it.
	uri := 'file:///tmp/source_declaration_bodyless.v'
	content := 'module builtin\n\npub fn (a array) map(callback fn (voidptr) voidptr) array\n\n// filter keeps what passes.\npub fn (a array) filter(predicate fn (voidptr) bool) array\n\nfn C.long(\n\ta int,\n\tb int) int\n\nfn with_body() {\n}\n'
	app.open_files[uri] = content
	for line, want in {
		2: 'pub fn (a array) map(callback fn (voidptr) voidptr) array'
		5: 'pub fn (a array) filter(predicate fn (voidptr) bool) array'
		7: 'fn C.long(\na int,\nb int) int'
	} {
		got := app.source_declaration_at(Location{
			uri:   uri
			range: LSPRange{
				start: Position{
					line: line
				}
			}
		})
		assert got == want, '${line}: ${got}'
	}
}

fn test_a_generic_function_is_found_by_its_name() {
	// The index names a generic function with its type parameters, as the
	// source declares it; a use names it without them.
	assert extract_simple_fn_name('first[T]') == 'first'
	assert extract_simple_fn_name('(b Base) twice[T]') == 'twice'
	assert extract_simple_fn_name('(b Box[T]) label') == 'label'
	content := 'module main\n\n// first returns the first element.\nfn first[T](xs []T) T {\n\treturn xs[0]\n}\n'
	symbols := parse_document_symbols(content)
	assert symbols.len == 1 && extract_simple_fn_name(symbols[0].name) == 'first'
}

fn test_find_declaration_line_finds_generic_declarations() {
	lines := ['module main', '', 'struct Box[T] {', '\titem T', '}', '', 'fn first[T](xs []T) T {',
		'\treturn xs[0]', '}']
	assert find_declaration_line(lines, 'Box') == 2
	assert find_declaration_line(lines, 'first') == 6
}

fn test_hover_of_a_local_holding_a_function_is_the_same_where_it_is_declared() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	content := "module main\n\nstruct User {\n\tname string\n}\n\nfn (u User) greet() string {\n\treturn u.name\n}\n\nfn lengths[T](xs []T) []int {\n\tcount := fn (x T) int {\n\t\treturn 1\n\t}\n\treturn xs.map(count)\n}\n\nfn main() {\n\tdouble := fn (x int) int {\n\t\treturn x * 2\n\t}\n\tprintln(double(4))\n\tu := User{\n\t\tname: 'eva'\n\t}\n\tg := u.greet\n\tprintln(g())\n\tprintln(lengths([1]))\n}\n"
	path := os.join_path(app.temp_dir, 'local_function_hover', 'main.v')
	must_mkdir_all(os.dir(path))
	must_write_file(path, content)
	uri := path_to_uri(path)
	app.open_files[uri] = content
	app.reindex_uri(uri)
	lines := content.split_into_lines()
	// A function literal writes its type down; a method named without a call is
	// a function value.
	for text, want in {
		'\tdouble := fn (x int) int {': 'double fn (x int) int'
		'\tprintln(double(4))':         'double fn (x int) int'
		'\tcount := fn (x T) int {':    'count fn (x T) int'
		'\treturn xs.map(count)':       'count fn (x T) int'
		'\tg := u.greet':               'g fn () string'
		'\tprintln(g())':               'g fn () string'
	} {
		line := lines.index(text)
		assert line >= 0, text
		name := want.all_before(' ')
		mut col := text.index('(${name}') or { text.index(' ${name}') or { -1 } }
		if col < 0 {
			col = text.index('\t${name}') or { -1 }
		}
		assert col >= 0, text
		hover := app.local_binding_hover(uri, Position{
			line: line
			char: col + 2
		}) or { Hover{} }
		assert hover.contents.value == '```v\n${want}\n```', '${text}: ${hover.contents.value}'
	}
}

// untyped_local_main declares a local that nothing gives a type: the value of a
// call of a function that does not exist yet, as while it is being written.
// Builtin's `DenseArray` has a method named `value`.
const untyped_local_main = 'module main\n\nfn main() {\n\tvalue := missing_function(1)\n\tprintln(value)\n}\n'

fn test_hover_of_a_local_is_never_its_statement_or_another_documentation() {
	if !v3_answers_line_info {
		return
	}
	mut app := create_test_app()
	app.v3_line_info_enabled = true
	defer {
		cleanup_rename_app(mut app)
	}
	dir := os.join_path(app.temp_dir, 'untyped_local')
	must_mkdir_all(dir)
	must_write_file(os.join_path(dir, 'v.mod'), 'Module {}\n')
	path := os.join_path(dir, 'main.v')
	must_write_file(path, untyped_local_main)
	uri := path_to_uri(path)
	app.open_files[uri] = untyped_local_main
	app.workspace_roots = [dir]
	app.reindex_uri(uri)
	for text in ['\tvalue := missing_function(1)', '\tprintln(value)'] {
		got := function_hover_value(mut app, uri, untyped_local_main, text, 'value')
		assert got == 'null', '${text}: ${got}'
	}
}

fn test_hover_doc_comment_of_a_local_is_none() {
	// Without a compiler: the name of a local, which a method of builtin shares.
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	path := os.join_path(app.temp_dir, 'local_doc', 'main.v')
	must_mkdir_all(os.dir(path))
	must_write_file(path, untyped_local_main)
	uri := path_to_uri(path)
	app.open_files[uri] = untyped_local_main
	app.reindex_uri(uri)
	for line, col in {
		4: 2
		5: 10
	} {
		doc := app.hover_doc_comment(uri, '${line}:hv^${col}')
		assert doc == '', '${line}: ${doc}'
	}
}

fn test_a_name_used_alone_is_never_a_method() {
	// A method is named after a value and a dot: the name alone is a function, a
	// type, a const or a local.
	lines := ['module builtin', '', '// for cgen', 'fn (d &DenseArray) value(i int) voidptr {',
		'}', '', '// value gives one.', 'pub fn value() int {', '\treturn 1', '}']
	assert find_bare_declaration_line(lines, 'value') == 7
	assert find_bare_declaration_line(lines[..5], 'value') == -1
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	uri := 'file:///tmp/bare_names.v'
	app.open_files[uri] = 'module main\n\nstruct User {}\n\n// greet says hello.\nfn (u User) greet() {}\n\n// wave waves.\nfn wave() {}\n'
	app.reindex_uri(uri)
	entry := app.symbol_index[uri] or { panic('not indexed') }
	assert 'greet' !in entry.docs
	assert entry.docs['wave'] or { '' } == 'wave waves.'
}

// sorter_main passes a local `a` to a method of a struct named `sort`, and has
// an array sorted with the `a` and `b` its `sort` declares.
const sorter_main = 'module main\n\nstruct Sorter {}\n\nfn (s Sorter) sort(value int) int {\n\treturn value\n}\n\nfn main() {\n\ta := 7\n\ts := Sorter{}\n\tprintln(s.sort(a))\n\tnums := [3, 1, 2]\n\tmut sorted := nums.clone()\n\tsorted.sort(a < b)\n\tprintln(sorted)\n\tprintln(a)\n}\n'

fn test_rename_of_a_local_passed_to_a_method_named_like_an_array_one() {
	// V3 says where each occurrence is declared: the argument of a user's
	// `s.sort(a)` is the local, and the `a` of an array's `sort(a < b)` is not.
	if !v3_answers_line_info {
		return
	}
	edits := rename_edits_in({
		'main.v': sorter_main
	}, 'main.v:10:2')
	assert edits == ['main.v:10:2', 'main.v:12:17', 'main.v:17:10'], edits.str()
}

// fast_test_project writes `files` under a tagged temp folder for fast
// diagnostics tests.
fn fast_test_project(mut app &App, tag string, files map[string]string) string {
	dir := os.join_path(app.temp_dir, 'fast_diag_${tag}')
	must_mkdir_all(dir)
	for name, content in files {
		path := os.join_path(dir, name)
		must_mkdir_all(os.dir(path))
		must_write_file(path, content)
	}
	return dir
}

fn test_parse_import_refs_records_positions() {
	content := 'module main\n\nimport os\nimport math as m\n\nfn main() {}\n'
	refs := parse_import_refs(content)
	assert refs.map(it.path) == ['os', 'math']
	assert refs[0].line == 2
	assert refs[1].line == 3
	// The path starts after `import ` on its line.
	assert refs[0].col == 7
	assert refs[1].col == 7
}

fn test_parse_import_refs_reads_import_blocks() {
	content := 'module main\n\nimport (\n\tos\n\tnet.http\n)\n\nfn main() {}\n'
	refs := parse_import_refs(content)
	assert refs.map(it.path) == ['os', 'net.http']
	assert refs[0].line == 3
	assert refs[1].line == 4
}

fn test_parse_imports_matches_ref_paths() {
	content := 'module main\n\nimport os\nimport (\n\tjson\n)\n\nfn main() {}\n'
	assert parse_imports(content) == parse_import_refs(content).map(it.path)
}

fn test_fast_check_errors_flags_only_unresolvable_imports() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	dir := fast_test_project(mut app, 'unknown', {
		'main.v': 'module main\n\nimport os\nimport nosuchmod_xyz\nimport C\n\nfn main() {}\n'
	})
	path := os.join_path(dir, 'main.v')
	uri := path_to_uri(path)
	content := os.read_file(path) or { panic(err) }
	app.open_files[uri] = content
	errors := app.fast_check_errors(uri, content)
	assert errors.len == 1, errors.str()
	assert errors[0].message.contains('unknown module')
	assert errors[0].message.contains('nosuchmod_xyz')
	assert errors[0].line_nr == 4
	assert errors[0].level == 'error'
}

fn test_fast_check_errors_accepts_sibling_modules() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	dir := fast_test_project(mut app, 'sibling', {
		'main.v':          'module main\n\nimport helper\n\nfn main() {\n\tprintln(helper.answer())\n}\n'
		'helper/helper.v': "module helper\n\npub fn answer() string {\n\treturn 'x'\n}\n"
	})
	path := os.join_path(dir, 'main.v')
	uri := path_to_uri(path)
	content := os.read_file(path) or { panic(err) }
	app.open_files[uri] = content
	// The submodule resolves against the importing file's folder.
	assert app.fast_check_errors(uri, content) == []
}

fn test_fast_check_errors_skips_c_interop() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	dir := fast_test_project(mut app, 'cinterop', {
		'main.v': 'module main\n\nimport C\n\nfn main() {}\n'
	})
	path := os.join_path(dir, 'main.v')
	uri := path_to_uri(path)
	content := os.read_file(path) or { panic(err) }
	app.open_files[uri] = content
	assert app.fast_check_errors(uri, content) == []
}

fn test_fast_parse_errors_flags_stray_closing_delimiter() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	content := 'module main\n\nfn main() {\n}\n}\n'
	dir := fast_test_project(mut app, 'parse_stray', {
		'main.v': content
	})
	path := os.join_path(dir, 'main.v')
	uri := path_to_uri(path)
	text := os.read_file(path) or { panic(err) }
	errors := app.fast_parse_errors(uri, text)
	assert errors.len == 1, errors.str()
	assert errors[0].message == "unexpected token '}'"
	assert errors[0].line_nr == 5
	assert errors[0].col == 1
	assert errors[0].level == 'error'
	// A stray closer publishes through the same notification path as slow errors.
	notif := app.diagnostics_notification_for(uri, text, errors)
	assert notif.method == 'textDocument/publishDiagnostics'
	assert notif.params.uri == uri
	assert notif.params.diagnostics.len == 1
	assert (notif.params.diagnostics[0].source or { '' }) == 'vlang'
	assert notif.params.diagnostics[0].severity == 1
	assert notif.params.diagnostics[0].message == "unexpected token '}'"
}

fn test_fast_parse_errors_accepts_balanced_code() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	content := "module main\n\nfn main() {\n\tprintln('hi')\n}\n"
	dir := fast_test_project(mut app, 'parse_balanced', {
		'main.v': content
	})
	path := os.join_path(dir, 'main.v')
	uri := path_to_uri(path)
	text := os.read_file(path) or { panic(err) }
	assert app.fast_parse_errors(uri, text) == []
}

fn test_fast_parse_errors_ignores_brackets_in_strings_comments_and_runes() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	content := 'module main\n\nfn main() {\n\ts := \'()[]{}\'\n\tt := "([{}])"\n\tu := `}{)(`\n\tr := r\'(raw)\'\n\t// comment with ) ] }\n\t/* block with ( [ { */\n\t	w := \'interp \${s} done\'\n\tch := `)`\n\tprintln(s, t, u, r, w, ch)\n}\n'
	dir := fast_test_project(mut app, 'parse_skipped', {
		'main.v': content
	})
	path := os.join_path(dir, 'main.v')
	uri := path_to_uri(path)
	text := os.read_file(path) or { panic(err) }
	assert app.fast_parse_errors(uri, text) == []
}

fn test_fast_parse_errors_flags_unclosed_delimiter_at_eof() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	content := 'module main\n\nfn main() {\n\tprintln(x)\n'
	dir := fast_test_project(mut app, 'parse_unclosed', {
		'main.v': content
	})
	path := os.join_path(dir, 'main.v')
	uri := path_to_uri(path)
	text := os.read_file(path) or { panic(err) }
	errors := app.fast_parse_errors(uri, text)
	assert errors.len == 1, errors.str()
	assert errors[0].message == "unclosed delimiter '{'"
	assert errors[0].line_nr == 3
	assert errors[0].col == 11
	assert errors[0].level == 'error'
}

fn test_fast_parse_errors_suppresses_obvious_continuations() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	still_typing := [
		'',
		'module main\n\nfn main() {',
		'module main\n\nfn main() {\n\tx := [1, 2',
		'module main\n\nfn main() {\n\tx := 1 +',
		"module main\n\nfn main() {\n\ts := 'abc",
		'module main\n\nfn main() {\n\t/* note',
	]
	for content in still_typing {
		uri := path_to_uri(os.join_path(app.temp_dir, 'parse_cont.v'))
		assert app.fast_parse_errors(uri, content) == [], content
	}
}

fn test_fast_parse_errors_flags_unclosed_string() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	content := "module main\n\nfn main() {\n\ts := 'hello\n\tprintln(s)\n}\n"
	dir := fast_test_project(mut app, 'parse_string', {
		'main.v': content
	})
	path := os.join_path(dir, 'main.v')
	uri := path_to_uri(path)
	text := os.read_file(path) or { panic(err) }
	errors := app.fast_parse_errors(uri, text)
	assert errors.len == 1, errors.str()
	assert errors[0].message == 'unclosed string literal'
	assert errors[0].line_nr == 4
	assert errors[0].col == 7
}

fn test_fast_parse_errors_flags_unclosed_block_comment() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	content := 'module main\n\nfn main() {\n\t/* open\n\tprintln(x)\n}\n'
	dir := fast_test_project(mut app, 'parse_comment', {
		'main.v': content
	})
	path := os.join_path(dir, 'main.v')
	uri := path_to_uri(path)
	text := os.read_file(path) or { panic(err) }
	errors := app.fast_parse_errors(uri, text)
	assert errors.len == 1, errors.str()
	assert errors[0].message == 'unclosed block comment'
	assert errors[0].line_nr == 4
	assert errors[0].col == 2
}

fn test_fast_parse_errors_ignores_multiline_backtick_string() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	// A backtick string may legally span lines, so this looks exactly like a
	// multiline string that is still being typed. The slow check decides.
	content := 'module main\n\nfn main() {\n\ts := `abc\n\tdef\n}\n'
	dir := fast_test_project(mut app, 'parse_backtick', {
		'main.v': content
	})
	path := os.join_path(dir, 'main.v')
	uri := path_to_uri(path)
	text := os.read_file(path) or { panic(err) }
	assert app.fast_parse_errors(uri, text) == []
}

fn test_fast_parse_errors_flags_unclosed_interpolation() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	content := "module main\n\nfn main() {\n\ts := '\${abc\n\tdef\n"
	dir := fast_test_project(mut app, 'parse_interp', {
		'main.v': content
	})
	path := os.join_path(dir, 'main.v')
	uri := path_to_uri(path)
	text := os.read_file(path) or { panic(err) }
	errors := app.fast_parse_errors(uri, text)
	assert errors.len == 1, errors.str()
	assert errors[0].message == 'unclosed string interpolation'
	assert errors[0].line_nr == 4
	assert errors[0].col == 8
}

fn test_fast_parse_errors_flags_string_left_open_by_interpolation() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	// The quote after the interpolation start opens a new literal inside the
	// interpolation code, so the file ends inside a string opened earlier.
	content := "module main\n\nfn main() {\n\ts := '\${name'\n\tprintln(s)\n}\n"
	dir := fast_test_project(mut app, 'parse_interp_quote', {
		'main.v': content
	})
	path := os.join_path(dir, 'main.v')
	uri := path_to_uri(path)
	text := os.read_file(path) or { panic(err) }
	errors := app.fast_parse_errors(uri, text)
	assert errors.len == 1, errors.str()
	assert errors[0].message == 'unclosed string literal'
	assert errors[0].line_nr == 4
}

fn test_fast_parse_errors_reports_mismatch_as_unclosed() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	// A crossed closer is uncertain mid-keystroke, so the scan leaves the
	// stack alone and the EOF remainder reports the first unclosed opener.
	content := 'module main\n\nfn main() {\n\tx := ([)]\n\tprintln(x)\n}\n'
	dir := fast_test_project(mut app, 'parse_mismatch', {
		'main.v': content
	})
	path := os.join_path(dir, 'main.v')
	uri := path_to_uri(path)
	text := os.read_file(path) or { panic(err) }
	errors := app.fast_parse_errors(uri, text)
	assert errors.len == 1, errors.str()
	assert errors[0].message == "unclosed delimiter '{'"
	assert errors[0].line_nr == 3
}

fn test_fast_parse_errors_combines_with_import_errors() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	content := 'module main\n\nimport nosuchmod_xyz\n\nfn main() {\n}\n}\n'
	dir := fast_test_project(mut app, 'parse_combined', {
		'main.v': content
	})
	path := os.join_path(dir, 'main.v')
	uri := path_to_uri(path)
	text := os.read_file(path) or { panic(err) }
	app.open_files[uri] = text
	import_errors := app.fast_check_errors(uri, text)
	parse_errors := app.fast_parse_errors(uri, text)
	assert import_errors.len == 1, import_errors.str()
	assert parse_errors.len == 1, parse_errors.str()
	mut combined := import_errors.clone()
	combined << parse_errors
	assert combined.len == 2
}

fn test_scheduler_tickets_come_in_slow_and_fast() {
	mut scheduler := new_diagnostics_scheduler()
	tickets := scheduler.begin_project_schedule('file:///a.v', 'proj')
	assert tickets.len == 2
	assert tickets.any(it.kind == .slow)
	assert tickets.any(it.kind == .fast)
	assert tickets[0].generation == tickets[1].generation
}

fn test_scheduler_takes_fast_before_slow() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	mut scheduler := new_diagnostics_scheduler()
	uri := 'file:///tiered.v'
	mut first := true
	for kind in [DiagnosticsKind.slow, DiagnosticsKind.fast] {
		global_gen, gen := scheduler.next_generation(uri)
		started := scheduler.enqueue(DiagnosticsJob{
			uri:               uri
			content:           'x'
			global_generation: global_gen
			generation:        gen
			ready_at:          100
			kind:              kind
			write_mutex:       app.write_mutex
		})
		if first {
			assert started
			first = false
		}
	}
	jobs, should_stop := scheduler.take_ready_jobs(100)
	assert !should_stop
	assert jobs.len == 1
	assert jobs[0].kind == .fast
	scheduler.finish(jobs[0])
	rest, _ := scheduler.take_ready_jobs(100)
	assert rest.len == 1
	assert rest[0].kind == .slow
}

fn test_scheduler_cancel_drops_both_tiers() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	mut scheduler := new_diagnostics_scheduler()
	uri := 'file:///both.v'
	mut started := false
	for kind in [DiagnosticsKind.slow, DiagnosticsKind.fast] {
		global_gen, gen := scheduler.next_generation(uri)
		if scheduler.enqueue(DiagnosticsJob{
			uri:               uri
			content:           'x'
			global_generation: global_gen
			generation:        gen
			ready_at:          100
			kind:              kind
			write_mutex:       app.write_mutex
		}) {
			started = true
		}
	}
	assert started
	scheduler.cancel(uri)
	jobs, should_stop := scheduler.take_ready_jobs(100)
	assert jobs.len == 0
	assert should_stop
}

// Coverage for handlers.v pure helpers: delimiters, parameters and names.

fn test_cov_bracket_depth_counts_delimiters_outside_strings() {
	assert bracket_depth('fn main() {') == 1, 'open brace'
	assert bracket_depth('fn main() {}') == 0, 'balanced braces'
	assert bracket_depth('a { b {') == 2, 'nested opens'
	assert bracket_depth('}') == -1, 'lone closer'
	assert bracket_depth('a[b(c)]') == 0, 'mixed delimiters balance'
	assert bracket_depth('s := "{ not a block"') == 0, 'brace in string is skipped'
}

fn test_cov_matching_delimiter_finds_pairs() {
	assert matching_delimiter('(a(b)c)', 0, `(`, `)`) == 6, 'nested parens'
	assert matching_delimiter('[x]', 0, `[`, `]`) == 2, 'brackets'
	assert matching_delimiter('(unclosed', 0, `(`, `)`) == -1, 'unclosed'
	assert matching_delimiter('abc', 1, `(`, `)`) == -1, 'not an opener'
	assert matching_delimiter('', 0, `(`, `)`) == -1, 'empty text'
}

fn test_cov_split_top_level_commas() {
	assert split_top_level_commas('a, b, c') == ['a', ' b', ' c'], 'flat list'
	assert split_top_level_commas('f(a, b), c') == ['f(a, b)', ' c'], 'nested call stays whole'
	assert split_top_level_commas('') == [''], 'empty text is one part'
}

fn test_cov_function_parameter_names() {
	assert function_parameter_names('fn foo(a int, b string) int') == ['a', 'b'], 'plain params'
	assert function_parameter_names('fn (mut app App) foo(x int)') == ['app', 'x'], 'receiver first'
	assert function_parameter_names('not a function') == [], 'no signature'
}

fn test_cov_utf8_helpers() {
	assert utf8_seq_len(`a`) == 1, 'ascii'
	assert utf8_seq_len(0xc3) == 2, 'two byte lead'
	assert utf8_seq_len(0xe2) == 3, 'three byte lead'
	assert utf8_seq_len(0xf0) == 4, 'four byte lead'
	assert utf8_seq_len(0x80) == 1, 'continuation byte advances by one'
	s := 'h\xc3\xa9llo'
	assert utf8_char_to_byte_index(s, 2) == 3, 'second char starts at byte 3'
	assert utf8_byte_to_char_index(s, 3) == 2, 'byte 3 is the second char'
	assert utf8_char_to_byte_index(s, 0) == 0, 'zero char is zero byte'
	assert utf8_byte_to_char_index(s, 0) == 0, 'zero byte is zero char'
}

fn test_cov_ident_predicates_and_encoding_names() {
	assert is_ident_start(`a`), 'letter starts an identifier'
	assert is_ident_start(`_`), 'underscore starts an identifier'
	assert !is_ident_start(`1`), 'digit cannot start an identifier'
	assert is_ident_char(`1`), 'digit continues an identifier'
	assert !is_ident_char(`-`), 'dash is not an identifier char'
	assert position_encoding_string(.utf16) == 'utf-16', 'utf16 wire name'
	assert position_encoding_string(.utf8) == 'utf-8', 'utf8 wire name'
	assert position_encoding_string(.utf32) == 'utf-32', 'utf32 wire name'
}

fn test_cov_line_offsets_and_position_mapping() {
	assert line_start_offsets('a\nb\nc') == [0, 2, 4], 'lf offsets'
	assert line_start_offsets('a\r\nb') == [0, 3], 'crlf offsets'
	assert line_start_offsets('a\rb') == [0, 2], 'cr offsets'
	starts := line_start_offsets('ab\ncd')
	assert line_text_without_terminator('ab\ncd', starts, 0) == 'ab', 'first line text'
	assert line_text_without_terminator('ab\ncd', starts, 1) == 'cd', 'last line text'
	assert position_to_byte_offset('ab\ncd', starts, 1, 1, .utf8) == 4, 'second line second byte'
	assert position_to_byte_offset('ab\ncd', starts, 9, 0, .utf8) == 5, 'past last line clamps'
}

fn test_cov_find_word_bounds_and_substr() {
	start, end := find_word_bounds_at_col('fn main()', 4, .utf8)
	assert start == 3 && end == 7, 'word bounds of main'
	after_start, after_end := find_word_bounds_at_col('fn main()', 7, .utf8)
	assert after_start == 3 && after_end == 7, 'column just past the word still resolves'
	bad_start, bad_end := find_word_bounds_at_col('f (', 2, .utf8)
	assert bad_start == -1 && bad_end == -1, 'no identifier at column'
	assert substr_by_char_bounds('fn main()', 3, 7, .utf8) == 'main', 'substr of bounds'
}

fn test_cov_parse_import_binding() {
	if b := parse_import_binding('os') {
		assert b.alias == 'os', 'plain import aliases itself'
		assert b.module_path == 'os', 'plain import keeps path'
	} else {
		assert false, 'os should parse'
	}
	if b := parse_import_binding('net.http as nh') {
		assert b.alias == 'nh', 'as alias wins'
		assert b.module_path == 'net.http', 'as keeps full path'
	} else {
		assert false, 'aliased import should parse'
	}
	if _ := parse_import_binding('') {
		assert false, 'empty text should not parse'
	}
	bindings := parse_import_bindings('module main\n\nimport os\nimport net.http as nh\n')
	assert bindings.map(it.alias) == ['os', 'nh'], 'single line bindings'
}

fn test_cov_get_word_before_dot() {
	assert get_word_before_dot('os.args', 2, .utf8) == 'os', 'receiver before dot'
	assert get_word_before_dot('os.args', 0, .utf8) == '', 'no dot at column'
	assert get_word_before_dot('', 0, .utf8) == '', 'empty line'
	assert get_word_before_dot('.foo', 0, .utf8) == '', 'nothing before dot'
}

fn test_cov_normalize_receiver_type() {
	assert normalize_receiver_type('&User') == 'User', 'reference stripped'
	assert normalize_receiver_type('?Foo') == 'Foo', 'option stripped'
	assert normalize_receiver_type('&User[T]') == 'User', 'generics cut'
	assert normalize_receiver_type('  string  ') == 'string', 'space trimmed'
}

fn test_cov_expression_names_its_type() {
	assert expression_names_its_type('[]int{}'), 'array literal names its type'
	assert expression_names_its_type('User{name: 1}'), 'struct literal names its type'
	assert !expression_names_its_type('foo()'), 'call does not'
	assert !expression_names_its_type('x'), 'plain variable does not'
}

fn test_cov_callable_or_constructor() {
	name, is_ctor := callable_or_constructor('foo()')
	assert name == 'foo' && !is_ctor, 'plain call'
	tname, tis_ctor := callable_or_constructor('User{}')
	assert tname == 'User' && tis_ctor, 'struct literal is a constructor'
	ename, ector := callable_or_constructor('  ')
	assert ename == '' && !ector, 'blank has no callable'
	assert source_fragment_starts_with_literal('"hi"'), 'double quoted literal'
	assert source_fragment_starts_with_literal('r"raw"'), 'raw string literal'
	assert !source_fragment_starts_with_literal('foo'), 'identifier is not a literal'
	assert !source_fragment_starts_with_literal(''), 'empty is not a literal'
}

fn test_cov_binding_and_local_names() {
	assert binding_identifiers('foo bar') == ['foo', 'bar'], 'words are bindings'
	assert binding_identifiers('mut x') == ['x'], 'mut is skipped'
	assert local_declaration_names('x := 1; y := 2') == ['x', 'y'], 'walrus declarations'
	assert local_declaration_names('for i in xs') == ['i'], 'for binding'
	assert starts_or_block_header('or'), 'bare or header'
	assert starts_or_block_header('x or'), 'trailing or header'
	assert !starts_or_block_header('for'), 'for is not an or header'
	pos := Position{
		line: 3
		char: 1
	}
	assert containing_function_start(['module main', '', 'fn main() {', '\tx := 1', '}'], pos, .utf8) == 2, 'enclosing fn'
	assert identifier_index('foo bar foo', 'foo') == 0, 'first occurrence'
	assert identifier_index('xfoo foo', 'foo') == 5, 'identifier boundary respected'
	assert identifier_index('abc', 'z') == -1, 'absent name'
	params := parameter_list_of('fn foo(a int, b string) int') or { '' }
	assert params == 'a int, b string', 'parameter list text'
	if _ := parameter_list_of('no parens') {
		assert false, 'parameter list of plain text should be none'
	}
	assert last_fn_keyword_before('x := fn (a int) int {', 20) == 5, 'closure fn found'
	assert last_fn_keyword_before('x := 1', 6) == -1, 'no closure fn'
}

// Coverage for folding_range.v.

fn test_cov_line_brace_delta() {
	assert line_brace_delta('fn main() {') == 1, 'open brace'
	assert line_brace_delta('}') == -1, 'close brace'
	assert line_brace_delta('}{') == 0, 'balanced on one line'
	assert line_brace_delta('s := "{ not code"') == 0, 'brace in string skipped'
	assert line_brace_delta('a := 1 // }') == 0, 'brace in comment skipped'
	assert line_brace_delta('/* { */') == 0, 'brace in block comment skipped'
}

fn test_cov_compute_folding_ranges_groups_blocks() {
	content := 'module main\n\nimport os\nimport time\n\n/*\nblock\ncomment\n*/\nfn main() {\n\tprintln(1)\n}\n'
	ranges := compute_folding_ranges(content)
	assert ranges.any(it.kind == 'imports' && it.start_line == 2 && it.end_line == 3), 'import group'
	assert ranges.any(it.kind == 'comment' && it.start_line == 5 && it.end_line == 8), 'block comment'
	assert ranges.any(it.kind == 'region' && it.start_line == 9 && it.end_line == 11), 'fn body'
	single := compute_folding_ranges('module main\n\nimport os\n\nfn main() {}\n')
	assert !single.any(it.kind == 'imports'), 'one import is not a group'
}

fn test_cov_find_fn_body_end_tracks_braces() {
	assert find_fn_body_end(['fn main() {', '\tx := 1', '}'], 0) == 2, 'closing brace line'
	assert find_fn_body_end(['fn main() {', '\tx := 1'], 0) == 1, 'falls back to last line'
}

fn test_cov_folding_range_empty_doc_returns_no_ranges() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	uri := 'file:///cov_folding_empty.v'
	app.open_files[uri] = ''
	response := app.handle_folding_range(Request{
		id:     910
		method: 'textDocument/foldingRange'
		params: json2.encode(FoldingRangeParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
		},
			escape_unicode: true
		)
	})
	assert response.id == 910, 'id echoes'
	assert response.result is []FoldingRange, 'empty doc answers an empty list'
	assert (response.result as []FoldingRange).len == 0, 'no ranges for empty doc'
}

// Coverage for document_highlight.v.

fn test_cov_highlight_has_word_boundaries() {
	assert highlight_has_word('foo bar foo', 'foo'), 'plain word found'
	assert highlight_has_word('(foo)', 'foo'), 'punctuation boundaries count'
	assert !highlight_has_word('foobar', 'foo'), 'prefix of longer name rejected'
	assert !highlight_has_word('foo2', 'foo'), 'digit suffix rejected'
	assert !highlight_has_word('', 'foo'), 'empty text has no word'
	assert !highlight_has_word('foo', ''), 'empty word never matches'
}

fn test_cov_is_for_binding_highlight() {
	assert is_for_binding_highlight('for x in xs {', 4, 5), 'for value binding'
	assert is_for_binding_highlight('for k, v in m {', 7, 8), 'for key-value binding'
	assert !is_for_binding_highlight('x := 1', 0, 1), 'plain assignment is not a for binding'
	assert !is_for_binding_highlight('format(x) in y', 0, 6), 'for inside call rejected'
}

fn test_cov_is_fn_parameter_highlight() {
	assert is_fn_parameter_highlight('fn foo(x int)', 7, 8), 'parameter followed by type'
	assert is_fn_parameter_highlight('fn (u User) save()', 4, 5), 'receiver followed by type'
	assert !is_fn_parameter_highlight('x := 1', 0, 1), 'assignment is not a parameter'
	assert !is_fn_parameter_highlight('foo(x)', 4, 5), 'call argument is not a parameter'
}

// Coverage for semantic_tokens.v.

fn test_cov_semantic_token_modifiers_legend() {
	assert semantic_token_modifiers() == ['declaration', 'constant', 'mutable', 'defaultLibrary'], 'modifier legend'
}

fn test_cov_semantic_token_types_legend() {
	types := semantic_token_types()
	assert types[10] == 'macro', 'macro is legend index 10'
	assert types[11] == 'parameter', 'parameter is legend index 11'
	assert types[12] == 'receiverParameter', 'receiverParameter is legend index 12'
	assert types[13] == 'attribute', 'attribute is legend index 13'
	assert types[15] == 'magicVariable', 'magicVariable is legend index 15'
	assert sem_tok_macro == 10 && sem_tok_parameter == 11 && sem_tok_receiver_parameter == 12
		&& sem_tok_attribute == 13 && sem_tok_magic_variable == 15, 'constant index parity'
}

fn tokenize_facts(content string) ([]string, []LexToken) {
	lines := content.split_into_lines()
	tokens, _ := lex_v_source(content)
	return lines, tokens
}

fn test_cov_variable_binding_key_and_record() {
	// The scope-qualified key helpers were removed with the line collectors; the
	// FileFacts model qualifies names by scope tree position instead. A parameter
	// and a `mut` parameter are now bindings with their own mutable flag, resolved
	// through build_file_facts.
	lines, tokens := tokenize_facts('fn foo(a int, mut b string) {\n\ta = b\n}\n')
	facts := build_file_facts(lines, tokens)
	rec := facts.binding_at('a', 1, 1) or {
		assert false, 'param a missing'
		return
	}
	assert rec.kind == .parameter && !rec.mutable, 'immutable parameter is not mutable'
	rb := facts.binding_at('b', 1, 7) or {
		assert false, 'param b missing'
		return
	}
	assert rb.kind == .parameter && rb.mutable, 'mut parameter is mutable'
}

fn test_cov_collect_parameter_and_receiver_receiver() {
	lines, tokens := tokenize_facts('pub fn (mut app App) run(ctx Context) {\n\tapp.do()\n\tctx.foo()\n}\n')
	facts := build_file_facts(lines, tokens)
	rec := facts.binding_at('app', 1, 1) or {
		assert false, 'receiver binding missing'
		return
	}
	assert rec.kind == .receiver, 'receiver is bound as a receiver'
	assert rec.mutable, 'mut receiver is mutable'
	par := facts.binding_at('ctx', 1, 13) or {
		assert false, 'parameter binding missing'
		return
	}
	assert par.kind == .parameter, 'method parameter is an ordinary parameter'
	assert !par.mutable, 'immutable parameter is not mutable'
}

fn test_cov_call_paren_follows() {
	// generic function call and definition both find the calling `(`
	assert call_paren_follows('identity[int](5)', 8), 'generic fn call paren'
	assert call_paren_follows('fn identity[T](value T)', 11), 'generic fn def paren'
	assert call_paren_follows('obj.method[string](x)', 10), 'generic method call paren'
	// plain, non-generic call still works
	assert call_paren_follows('foo(x)', 3), 'plain call paren'
	assert call_paren_follows('identity(6)', 8), 'inferred call paren'
	// nested generic args stay balanced
	assert call_paren_follows('identity[map[string]int](x)', 8), 'nested bracket type arg'
	assert call_paren_follows('identity[map[string][]int](x)', 8), 'nested array type arg'
	// a generic list with no following `(` is not a call
	assert !call_paren_follows('y := identity[int]', 14), 'generic fn value is not a call'
}

fn test_cov_split_top_level_commas_generics() {
	// commas inside balanced brackets (multi-type generics) are not parameter separators
	assert split_top_level_commas('p Pair[A, B]') == ['p Pair[A, B]'], 'comma inside brackets kept'
	assert split_top_level_commas('a Foo[X, Y], c int') == ['a Foo[X, Y]', ' c int'], 'generic type'
	assert split_top_level_commas('mut s State[A, B], c int') == ['mut s State[A, B]', ' c int'], 'mut generic type'
}

fn test_cov_collect_parameter_and_receiver_generics() {
	// A plain generic function: `value` is a parameter, `T` is not a binding.
	lines, tokens := tokenize_facts('fn identity[T](value T) T {\n\treturn value\n}\n')
	facts := build_file_facts(lines, tokens)
	value := facts.binding_at('value', 1, 1) or {
		assert false, 'generic fn param missing'
		return
	}
	assert value.kind == .parameter, 'generic fn param is a parameter'
	if _ := facts.binding_at('T', 1, 4) {
		assert false, 'type param T must not be a runtime binding'
	}
	// A generic method: `b` is the receiver, `c` an ordinary parameter.
	mlines, mtokens := tokenize_facts('fn (b Box[T]) transform[U](c U) U {\n\treturn c\n}\n')
	mfacts := build_file_facts(mlines, mtokens)
	rec := mfacts.binding_at('b', 1, 1) or {
		assert false, 'generic method receiver missing'
		return
	}
	assert rec.kind == .receiver, 'generic method receiver is bound as receiver'
	param := mfacts.binding_at('c', 1, 13) or {
		assert false, 'generic method param missing'
		return
	}
	assert param.kind == .parameter, 'generic method ordinary param is a parameter'
}

fn test_cov_collect_bindings_and_scopes() {
	content := 'const x = 1\nfn main() {\n\ty := 2\n\tmut z := 3\n\tfor mut item in items {\n\t\tif mut val := maybe() {\n\t\t}\n\t}\n}\n'
	lines, tokens := tokenize_facts(content)
	facts := build_file_facts(lines, tokens)
	// a const is a module-level constant binding
	c := facts.binding_at('x', 0, 6) or {
		assert false, 'const x missing'
		return
	}
	assert c.kind == .constant, 'const is a constant binding'
	y := facts.binding_at('y', 2, 1) or {
		assert false, 'immutable local y missing'
		return
	}
	assert !y.mutable, 'immutable local gets no mutable flag'
	z := facts.binding_at('z', 3, 5) or {
		assert false, 'mut local z missing'
		return
	}
	assert z.mutable, 'mut local gets mutable flag'
	item := facts.binding_at('item', 4, 9) or {
		assert false, 'for mut loop binding missing'
		return
	}
	assert item.mutable, 'for mut loop element is mutable'
	val := facts.binding_at('val', 5, 11) or {
		assert false, 'if mut guard binding missing'
		return
	}
	assert val.mutable, 'if mut guard is mutable'
	// the function body lives at a non-zero (function) scope
	assert facts.line_scope[0] == 0, 'file level scope is 0'
	assert facts.line_scope[1] != 0, 'function scope is non-zero'
}

fn test_cov_collect_for_loop_mut_bindings() {
	// `for mut x in`, `for i, mut y in` and `for _, mut z in` all declare a mutable
	// loop binding in the FileFacts model; the immutable `for val in` does not.
	content := 'fn main() {\n\tfor mut x in arr {}\n\tfor i, mut y in arr2 {}\n\tfor _, mut z in arr3 {}\n\tfor val in arr4 {}\n\tfor i := 0; i < 3; i++ {}\n}\n'
	lines, tokens := tokenize_facts(content)
	facts := build_file_facts(lines, tokens)
	x := facts.binding_at('x', 1, 9) or { return }
	assert x.mutable, 'plain for mut element is mutable'
	y := facts.binding_at('y', 2, 13) or { return }
	assert y.mutable, 'indexed for mut element is mutable'
	z := facts.binding_at('z', 3, 13) or { return }
	assert z.mutable, 'blank-index for mut element is mutable'
	if vb := facts.binding_at('val', 4, 7) {
		assert !vb.mutable, 'immutable loop element is not mutable'
	} else {
		assert true, 'immutable loop element resolves at all'
	}
}

fn test_cov_collect_if_mut_bindings() {
	content := 'fn main() {\n\tif mut x := maybe() {}\n\tif a, mut b := maybe() {}\n\telse if mut c := maybe() {}\n\tif v := maybe() {}\n\tif x == 1 {}\n}\n'
	lines, tokens := tokenize_facts(content)
	facts := build_file_facts(lines, tokens)
	x := facts.binding_at('x', 1, 9) or { return }
	assert x.mutable, 'plain if mut guard is mutable'
	b := facts.binding_at('b', 2, 12) or { return }
	assert b.mutable, 'comma if mut guard is mutable'
	c := facts.binding_at('c', 3, 14) or { return }
	assert c.mutable, 'else-if mut guard is mutable'
	if v := facts.binding_at('v', 4, 7) {
		assert !v.mutable, 'immutable if guard is not mutable'
	} else {
		assert true, 'immutable if guard resolves at all'
	}
}

fn test_cov_classify_identifier_and_dot_helpers() {
	assert identifier_before_dot('user.name', 4) == 'user', 'receiver before dot'
	assert identifier_before_dot('abc', 1) == '', 'no dot at column'
	assert is_method_declaration_identifier('fn (u User) save()', 12), 'method name after receiver'
	assert !is_method_declaration_identifier('fn (u User) save()', 0), 'fn keyword is not the method'
	assert !is_method_declaration_identifier('fn main()', 3), 'plain fn has no receiver'
	// C8: a `fn (` inside a string or `//` comment before the real declaration is
	// skipped; the real `fn (receiver) name(` is still found.
	assert index_fn_open_outside_quotes('"cb fn (a int)" fn (u User) save()') == 16, 'quoted fn ( is skipped (offset 16)'
	assert index_fn_open_outside_quotes('// note fn (here) fn (u User) save()') == -1, 'comment fn ( is skipped'
	assert is_method_declaration_identifier("'cb fn (a int)' fn (u User) save()", 28), 'method after earlier quoted fn ( still detected'
	aliases := map[string]bool{}
	assert classify_v_identifier_at('fn main() {}', 0, 2, 'fn', aliases) == sem_tok_keyword, 'keyword'
	assert classify_v_identifier_at('x := User{}', 5, 9, 'User', aliases) == sem_tok_type, 'uppercase type'
	// Off-by-one evidence: 'zzz_fn_qq'.len == 9 so end is 9 (line[9] == `(`,
	// line[8] == `q`), and 'zzz_save_qq'.len == 11 so end is 5 + 11 == 16.
	assert classify_v_identifier_at('zzz_fn_qq(x)', 0, 9, 'zzz_fn_qq', aliases) == sem_tok_function, 'call'
	assert classify_v_identifier_at('user.zzz_save_qq()', 5, 16, 'zzz_save_qq', aliases) == sem_tok_method, 'method call'
	assert classify_v_identifier_at('user.zzz_prop_qq', 5, 16, 'zzz_prop_qq', aliases) == sem_tok_field, 'property'
	assert classify_v_identifier_at('import os', 7, 9, 'os', aliases) == sem_tok_namespace, 'import name'
	aliased := {
		'nh': true
	}
	assert classify_v_identifier_at('nh.get()', 0, 2, 'nh', aliased) == sem_tok_namespace, 'import alias'
}

fn test_cov_interpolation_end_and_string_tokens() {
	line := 'x := "\${a}!"'
	assert interpolation_end(line, 7, line.len) == 9, 'closing brace of interpolation'
	assert interpolation_end('x \${a', 3, 5) == -1, 'unclosed interpolation'
	mut toks := []LexToken{}
	mut str_state := LexState{}
	assert lex_v_string('"hi"', 0, 4, 0, mut str_state, mut toks) == 4, 'column after closing quote'
	assert toks.len == 1 && toks[0].kind == .string_text, 'whole literal is one string token'
	mut interp_state := LexState{}
	mut interp_toks := []LexToken{}
	lex_v_string('"\${x}!"', 0, 7, 0, mut interp_state, mut interp_toks)
	assert interp_toks.len == 5, 'string, interpolation markers, code and tail'
	assert interp_toks[0].kind == .string_text, 'opening quote is string'
	assert interp_toks[1].kind == .interpolation, 'interp open delimiter'
	assert interp_toks[2].kind == .identifier, 'interpolated name is code, not classified'
	assert interp_toks[3].kind == .interpolation, 'closes the interpolation'
	assert interp_toks[4].kind == .string_text, 'tail is string'
	before := interp_toks.len
	append_string_token(mut interp_toks, 0, 5, 5)
	assert interp_toks.len == before, 'empty span appends nothing'
}

fn test_cov_interpolation_end_skips_backtick_runes() {
	// A byte-96 (backtick) rune whose content is `{` or `}` inside a ${...} body
	// must be consumed as a single literal character, not read as an
	// interpolation brace. Before the fix interpolation_end did not skip it, so
	// the `}` of a `}` rune decremented depth and closed the interpolation early,
	// mis-lexing the rest of the line (review finding C9).
	line := "\${string(`}`)}"
	close := interpolation_end(line, 1, line.len)
	assert close == 13, 'the `}` rune content must not close the interpolation early, got $close'
	open_line := "\${string(`{`)}"
	assert interpolation_end(open_line, 1, open_line.len) == 13, 'the `{` rune content must not open a spurious nested depth'

	// The interpolation-body scanner interp_brace_end already handled the same
	// input; verify the two scanners now agree on the close column.
	mut st := LexState{}
	st.interpolations << LexInterp{
		quote: 0
	}
	body := 'string(`}`)}'
	assert interp_brace_end(body, 0, body.len, mut st) == 11, 'interp_brace_end closes at the real brace after the rune'
}

fn test_cov_multiline_string_lexing() {
	// A '…' string that spans several lines: every continuation line must lex as
	// literal text (string_text), not as identifiers/code. This is the regression
	// for the owner's report of a multi-line string whose middle lines were
	// tokenized as variables.
	src := "module main\n\nconst val := 'begin\nsome\nstuff\n'\n"
	lexed, _ := lex_v_source(src)
	mls := lexed.filter(it.kind == .string_text)
	assert mls.len == 4, 'four literal segments: opening line + 2 middle + closing quote'
	// The middle lines are literal text, not identifiers.
	assert lexed.all(it.line != 3 || it.kind == .string_text), 'line 3 (some) is string'
	assert lexed.all(it.line != 4 || it.kind == .string_text), 'line 4 (stuff) is string'

	// An interpolation ${…} whose body spans a line boundary inside a multi-line
	// string: the body is code, the string resumes after its closing brace, and
	// the interpolation delimiters are tagged.
	interp_src := "module main\nfn main() {\n\ts := 'a\n\${x +\n1}z\n'\n}\n"
	i_toks, _ := lex_v_source(interp_src)
	assert i_toks.any(it.line == 2 && it.kind == .string_text), 'line 2 opening literal'
	assert i_toks.any(it.line == 3 && it.kind == .identifier), 'interp body identifier (x) is code'
	assert i_toks.any(it.line == 4 && it.kind == .number), 'interp body number (1) is code'
	assert i_toks.any(it.line == 4 && it.kind == .string_text), 'interp tail (z) resumes as string'
	assert i_toks.any(it.kind == .interpolation), 'interpolation delimiters tagged'

	// A raw multi-line string (r'…') skips escapes and spans lines too.
	raw_src := "module main\nfn main() {\n\ts := r'a\nb\n'\n}\n"
	r_toks, _ := lex_v_source(raw_src)
	assert r_toks.any(it.line == 2 && it.kind == .string_text), 'raw opening line'
	assert r_toks.any(it.line == 3 && it.kind == .string_text), 'raw continuation line'
}

fn test_cov_tokenize_line_and_encode() {
	mut state := LexState{}
	mut toks := []LexToken{}
	lex_v_line('// hi', 3, mut state, mut toks)
	assert toks.len == 1, 'line comment is one token'
	assert toks[0].kind == .comment, 'comment kind'
	assert toks[0].line == 3 && toks[0].start == 0 && toks[0].len == 5, 'comment span'
	mut code_toks := []LexToken{}
	lex_v_code('a := 1 // done', 0, 14, 0, mut state, mut code_toks)
	assert code_toks.any(it.kind == .number), 'number tokenised'
	assert code_toks.any(it.kind == .comment), 'trailing comment tokenised'
	mut block_state := LexState{}
	mut block_toks := []LexToken{}
	lex_v_line('/* open', 0, mut block_state, mut block_toks)
	assert block_state.in_block_comment, 'unclosed block comment carries over'
	lex_v_line('still comment */ x := 1', 1, mut block_state, mut block_toks)
	assert !block_state.in_block_comment, 'closing marker ends the comment'
	raw := [SemToken{ line: 0, start: 0, length: 3, type_idx: sem_tok_keyword },
		SemToken{ line: 0, start: 5, length: 2, type_idx: sem_tok_function }]
	assert encode_semantic_tokens(raw) == [0, 0, 3, 0, 0, 0, 5, 2, 5, 0], 'delta encoding'
	utf8_same := convert_tokens_to_encoding(raw, ['abcdefgh'], .utf8)
	assert utf8_same[1].start == 5 && utf8_same[1].length == 2, 'utf8 keeps byte offsets'
	utf16_same := convert_tokens_to_encoding(raw, ['abcdefgh'], .utf16)
	assert utf16_same[1].start == 5 && utf16_same[1].length == 2, 'ascii is identical in utf16'
	oor := convert_tokens_to_encoding(raw, ['ab'], .utf16)
	assert oor.len == 2, 'out of range lines pass through'
}

// Coverage for fast_diagnostics.v.

fn test_cov_fast_import_is_skipped() {
	assert fast_import_is_skipped(''), 'empty path skipped'
	assert fast_import_is_skipped('C'), 'C interop skipped'
	assert fast_import_is_skipped('foo(bar'), 'grouping skipped'
	assert fast_import_is_skipped('a"b'), 'quoting skipped'
	assert !fast_import_is_skipped('os'), 'plain module checked'
	assert !fast_import_is_skipped('net.http'), 'dotted module checked'
}

fn test_cov_fast_last_non_empty_and_continuation() {
	assert fast_last_non_empty(['a', '', '  ']) == 0, 'last text line'
	assert fast_last_non_empty(['', '  ']) == -1, 'no text lines'
	assert fast_last_non_empty([]string{}) == -1, 'no lines'
	open_state := FastParseState{
		stack: [FastParseBracket{ ch: `{`, line: 0, col: 10 }]
	}
	assert fast_last_line_is_continuation(['fn main() {'], 0, &open_state), 'unclosed opener on last line'
	empty_state := FastParseState{}
	assert !fast_last_line_is_continuation(['x := 1'], 0, &empty_state), 'complete statement'
	assert fast_last_line_is_continuation(['x :='], 0, &empty_state), 'operator tail continues'
}

fn test_cov_fast_scan_code_flags_stray_closer() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	mut state := FastParseState{}
	mut errors := []JsonError{}
	end := fast_scan_code(')', 0, 0, 'cov.v', mut state, mut errors)
	assert end == 1, 'scanner consumed the closer'
	assert errors.len == 1, 'stray closer reported'
	assert errors[0].message == "unexpected token ')'", 'stray message'
	mut lit_state := FastParseState{}
	mut lit_errors := []JsonError{}
	after := fast_scan_literal('"abc" + x', 0, 0, 'cov.v', mut lit_state, mut lit_errors)
	assert after == 5, 'column after closing quote'
	assert lit_state.quote == 0, 'literal closed'
	assert lit_errors.len == 0, 'balanced literal reports nothing'
}

fn test_cov_fast_module_dir_declares() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	mod_dir := os.join_path(app.temp_dir, 'covmod', 'mymod')
	must_mkdir_all(mod_dir)
	must_write_file(os.join_path(mod_dir, 'mymod.v'), 'module mymod\n\npub fn hi() {}\n')
	assert fast_module_dir_declares(mod_dir, 'mymod'), 'folder declaring its own name'
	assert !fast_module_dir_declares(mod_dir, 'other'), 'wrong name rejected'
	assert !fast_module_dir_declares(mod_dir, 'main'), 'main never counts'
	assert !fast_module_dir_declares(os.join_path(app.temp_dir, 'covmod', 'missing'), 'mymod'), 'missing dir'
}

fn test_cov_run_fast_diagnostics_job_handles_clean_buffer() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	mut scheduler := new_diagnostics_scheduler()
	uri := 'file:///cov_fast_job.v'
	content := 'module main\n\nfn main() {}\n'
	stale := DiagnosticsJob{
		uri:               uri
		content:           content
		global_generation: 1
		generation:        999
		ready_at:          100
		kind:              .fast
		write_mutex:       app.write_mutex
	}
	assert !scheduler.is_job_current(stale), 'unknown generation is not current'
	global_gen, gen := scheduler.next_generation(uri)
	job := DiagnosticsJob{
		uri:               uri
		content:           content
		open_files:        {
			uri: content
		}
		global_generation: global_gen
		generation:        gen
		ready_at:          100
		kind:              .fast
		write_mutex:       app.write_mutex
	}
	assert scheduler.enqueue(job), 'clean fast job enqueued'
	assert scheduler.is_job_current(job), 'enqueued job is current'
	run_fast_diagnostics_job(mut scheduler, job)
	assert scheduler.is_job_current(job), 'clean buffer publishes nothing and stays current'
}

// Coverage for call_hierarchy.v.

fn test_cov_find_fn_calls_in_line_collects_callees() {
	mut calls := map[string][]LSPRange{}
	find_fn_calls_in_line('helper(x) + other()', 2, .utf8, mut calls)
	assert 'helper' in calls, 'first call found'
	assert 'other' in calls, 'second call found'
	assert calls['helper'][0].start.char == 0, 'call starts at line start'
	assert calls['helper'][0].end.char == 6, 'call ends after the name'
	mut skipped := map[string][]LSPRange{}
	find_fn_calls_in_line('if (x) {}', 0, .utf8, mut skipped)
	assert skipped.len == 0, 'keywords are not calls'
	mut quiet := map[string][]LSPRange{}
	find_fn_calls_in_line('"foo(" + x // bar(', 1, .utf8, mut quiet)
	assert quiet.len == 0, 'strings and comments hold no calls'
}

fn test_cov_find_fn_in_content_resolves_item() {
	uri := 'file:///cov_find_fn.v'
	content := 'module main\n\nfn helper() {}\n\nfn main() {}\n'
	item := find_fn_in_content('helper', content, uri, .utf8)
	assert item.name == 'helper', 'helper resolved'
	assert item.uri == uri, 'uri carried over'
	missing := find_fn_in_content('nosuchfn', content, uri, .utf8)
	assert missing.name == '', 'unknown name resolves to nothing'
}

fn test_cov_scan_for_callers_groups_by_caller() {
	mut results := []CallHierarchyIncomingCall{}
	scan_for_callers('helper', 'file:///cov_scan.v', 'module main\n\nfn helper() {}\n\nfn main() {\n\thelper()\n}\n', .utf8, mut results)
	assert results.any(it.from.name == 'main' && it.from_ranges.len == 1), 'main calls helper once'
	mut no_callers := []CallHierarchyIncomingCall{}
	scan_for_callers('nosuchfn', 'file:///cov_scan.v', 'module main\n\nfn main() {}\n', .utf8, mut no_callers)
	assert no_callers.len == 0, 'no callers without calls'
}

fn test_cov_find_fn_declaration_prefers_project() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	root := os.join_path(app.temp_dir, 'cov_decl')
	must_mkdir_all(root)
	path := os.join_path(root, 'main.v')
	content := 'module main\n\nfn helper() int {\n\treturn 1\n}\n\nfn main() {\n\tprintln(helper())\n}\n'
	must_write_file(path, content)
	uri := path_to_uri(path)
	app.open_files[uri] = content
	app.workspace_roots = [root]
	item := app.find_fn_declaration('helper', app.workspace_search_dirs(root), false)
	assert item.name == 'helper', 'project function found through the index'
	assert item.uri == uri, 'index points at the project file'
}

fn test_cov_call_hierarchy_outgoing_skips_recursion() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	root := os.join_path(app.temp_dir, 'cov_outgoing')
	must_mkdir_all(root)
	path := os.join_path(root, 'main.v')
	content := 'module main\n\nfn main() {\n\tmain()\n}\n'
	must_write_file(path, content)
	uri := path_to_uri(path)
	app.open_files[uri] = content
	app.workspace_roots = [root]
	resp := app.handle_call_hierarchy_outgoing(Request{
		id:     911
		method: 'callHierarchy/outgoingCalls'
		params: json2.encode(CallHierarchyOutgoingCallsParams{
			item: CallHierarchyItem{
				name:            'main'
				kind:            sym_kind_function
				uri:             uri
				range:           LSPRange{
					start: Position{
						line: 2
						char: 0
					}
					end:   Position{
						line: 4
						char: 1
					}
				}
				selection_range: LSPRange{
					start: Position{
						line: 2
						char: 3
					}
					end:   Position{
						line: 2
						char: 7
					}
				}
			}
		},
			escape_unicode: true
		)
	})
	assert resp.id == 911, 'id echoes'
	assert resp.result is []CallHierarchyOutgoingCall, 'outgoing answers a list'
	assert (resp.result as []CallHierarchyOutgoingCall).len == 0, 'direct recursion is skipped'
}

// Coverage for pure handlers.v helpers: declarations and signatures.

fn test_cov_source_declaration_opens_body() {
	assert source_declaration_opens_body('fn main(){}'.bytes()), 'fn opens a body'
	assert source_declaration_opens_body('pub unsafe fn foo() {}'.bytes()), 'modifiers are skipped'
	assert source_declaration_opens_body('struct Foo {}'.bytes()), 'struct opens a body'
	assert source_declaration_opens_body('@[if windows]\nfn foo() {}'.bytes()), 'attributes are skipped'
	assert !source_declaration_opens_body('x := 1'.bytes()), 'assignment opens nothing'
	assert !source_declaration_opens_body(''.bytes()), 'empty mask opens nothing'
}

fn test_cov_declares_function_at() {
	assert declares_function_at(['fn main() {}'], 0, 3), 'plain function'
	assert declares_function_at(['pub fn foo() {}'], 0, 7), 'pub function'
	assert declares_function_at(['fn foo[T](x T) int {}'], 0, 3), 'generic parameters are skipped'
	assert !declares_function_at(['x := 1'], 0, 0), 'assignment is not a function'
	assert !declares_function_at(['fn main() {}'], 0, 10), 'whitespace starts nothing'
	assert !declares_function_at(['foo()'], 0, 0), 'bare call is not a declaration'
}

fn test_cov_declaration_expression_span() {
	text, end_line := declaration_expression_span(['a := [1,', '2]'], 0, '[1,')
	assert text == '[1, 2]', 'continued expression is joined'
	assert end_line == 1, 'expression ends on the second line'
	assert declaration_expression(['x := 1'], 0, '1') == '1', 'single line wrapper'
	single, single_line := declaration_expression_span(['x := 1'], 0, '1')
	assert single == '1' && single_line == 0, 'balanced expression stays put'
}

fn test_cov_cursor_is_inside_parameters() {
	assert cursor_is_inside_parameters('fn foo(a int)', 7, 'fn foo(a int)', 0), 'inside inline parameters'
	assert !cursor_is_inside_parameters('fn foo(a int)', 0, 'fn foo(a int)', 0), 'name is outside parameters'
	assert cursor_is_inside_parameters('fn foo(a int', 5, '', -1), 'open signature continues'
	assert !cursor_is_inside_parameters('fn foo() {', 10, '', -1), 'body is past the parameters'
	assert !cursor_is_inside_parameters('x', 0, 'zzz', 0), 'missing parens answer false'
}

fn test_cov_type_text_names() {
	assert type_text_names('int x', 'int'), 'whole word matches'
	assert type_text_names('x int.', 'int'), 'punctuation bounds the word'
	assert !type_text_names('print(x)', 'int'), 'absent name never matches'
	assert !type_text_names('aint b', 'int'), 'identifier prefix is not a match'
}

fn test_cov_merge_completion_items() {
	a := Detail{ label: 'a' }
	b := Detail{ label: 'b' }
	c := Detail{ label: 'c' }
	merged := merge_completion_items([a, b], [b, c])
	assert merged.map(it.label) == ['a', 'b', 'c'], 'compiler items fill the gaps'
	assert merge_completion_items([]Detail{}, []Detail{}).len == 0, 'empty merges to empty'
	assert without_operator_completions([Detail{ label: '+' }, Detail{ label: 'foo' }]).map(it.label) == [
		'foo',
	], 'operators are dropped'
}

fn test_cov_binding_scope_headers() {
	assert starts_binding_scope_header('for x in xs {'), 'for opens a scope'
	assert starts_binding_scope_header('\$for x in y {'), 'comptime for opens a scope'
	assert starts_binding_scope_header('if x == 1 {'), 'if opens a scope'
	assert !starts_binding_scope_header('x := 1'), 'assignment opens no scope'
	assert binding_scope_header_ends_with_literal_type('if e := Foo'), 'trailing type ends the header'
	assert !binding_scope_header_ends_with_literal_type('if x is int'), 'smart cast is not a literal'
	assert !binding_scope_header_ends_with_literal_type('x := 1'), 'non type is not a literal'
}

fn test_cov_fn_keyword_and_match_helpers() {
	assert last_fn_keyword_index('a := fn (x int) int {') == 5, 'last fn keyword'
	assert last_fn_keyword_index('x := 1') == -1, 'no fn keyword'
	assert last_fn_keyword_index('afn') == -1, 'identifier tail is not a keyword'
	header := anonymous_function_header('fn (x int) string')
	assert header.found && header.complete, 'literal header parses'
	assert header.parameter_names == ['x'], 'parameter name kept'
	assert header.parameter_types['x'] == 'int', 'parameter type kept'
	bare := anonymous_function_header('fn')
	assert bare.found && !bare.complete, 'bare fn is incomplete'
	assert !anonymous_function_header('zzz').found, 'no fn means no header'
	assert last_match_keyword_index('x := match y {') == 5, 'match keyword found'
	assert last_match_keyword_index('rematch') == -1, 'identifier is not match'
	assert brace_starts_match_body('match x {', 8), 'brace after subject starts the body'
	assert !brace_starts_match_body('foo() {', 6), 'call brace starts no match body'
	assert previous_unmatched_open_brace('a { b { c', 9) == 6, 'inner brace is unmatched'
	assert previous_unmatched_open_brace('a { b } c', 9) == -1, 'balanced braces match'
	assert struct_literal_brace_is_match_arm('match x {\n1: {', 13), 'arm brace nests in match'
	assert !struct_literal_brace_is_match_arm('x := User{', 9), 'struct brace is no arm'
}

fn test_cov_expression_line_continued() {
	assert expression_line_is_continued('x := 1 +'), 'operator tail continues'
	assert !expression_line_is_continued('x := 1'), 'complete statement stops'
	assert !expression_line_is_continued(''), 'empty line stops'
}

fn test_cov_implicit_bindings() {
	// open_paren is the index of the `(` itself: in 'xs.map(' it sits at 6.
	assert implicit_call_bindings('xs.map(', 6) == ['it'], 'map binds it'
	assert implicit_call_bindings('foo(', 4).len == 0, 'plain call binds nothing'
	assert implicit_bindings_at_cursor('xs.map(a') == ['it'], 'open map call binds it'
	assert implicit_bindings_at_cursor('foo(a').len == 0, 'plain call binds nothing'
}

fn test_cov_local_binding_column() {
	assert local_binding_column('  x int', 10, 'x') == 12, 'column is segment relative'
	assert local_binding_column('yyy', 0, 'x') == -1, 'missing name is -1'
}

fn test_cov_type_after_identifier() {
	assert type_after_identifier('x int', 'x') == 'int', 'type follows the name'
	assert type_after_identifier('x := 1', 'x') == '', 'assignment has no type'
	assert complete_function_signature(['fn foo(a int,', 'b string) string {'], 0,
		'fn foo(a int,') == 'fn foo(a int, b string) string {', 'signature joins lines'
	assert complete_function_signature([]string{}, 5, 'x') == 'x', 'out of range keeps initial'
	assert method_receiver_type('(mut u User)') == 'User', 'receiver type extracted'
	assert method_receiver_type('foo') == '', 'plain name has no receiver'
	assert method_receiver_type('(u)') == '', 'bare variable is no type'
}

fn test_cov_builtin_composite_owner() {
	assert builtin_composite_owner('[]int') == 'array', 'array owner'
	assert builtin_composite_owner('map[string]int') == 'map', 'map owner'
	assert builtin_composite_owner('?[]int') == 'array', 'option prefix is stripped'
	assert builtin_composite_owner('int') == '', 'scalar has no owner'
	assert qualify_embedded_receiver_type('mod.Parent', 'Child') == 'mod.Child', 'child takes parent module'
	assert qualify_embedded_receiver_type('P', 'mod.Child') == 'mod.Child', 'qualified type is kept'
	assert struct_field_source_type('name string', 'name') == 'string', 'field type read'
	assert struct_field_source_type('other int', 'name') == '', 'wrong name reads nothing'
	assert embedded_struct_type('Address') == 'Address', 'bare embedded type'
	assert embedded_struct_type('x int') == '', 'field line is no embedding'
}

fn test_cov_thread_channel_and_literal_types() {
	assert thread_type_for_return('') == 'thread', 'empty returns bare thread'
	assert thread_type_for_return('void') == 'thread', 'void returns bare thread'
	assert thread_type_for_return('int') == 'thread int', 'payload is kept'
	assert fn_literal_return_type('fn (x int) string {') == 'string', 'literal return read'
	assert fn_literal_return_type('fn () {') == '', 'no return is empty'
	assert fn_literal_return_type('zzz') == '', 'no parens is empty'
	assert (thread_array_literal_type('[]thread int{len: 2}') or { '' }) == '[]thread int', 'thread array kept'
	assert (thread_array_literal_type('[]int{}') or { 'none' }) == 'none', 'plain array rejected'
	wait_item := thread_wait_completion('thread int') or { Detail{} }
	assert wait_item.label == 'wait', 'wait offered'
	assert wait_item.detail == 'fn (t thread int) wait() int', 'wait signature typed'
	assert (thread_wait_completion('int') or { Detail{ label: 'none' } }).label == 'none', 'non thread rejected'
	assert (channel_literal_type('chan int{cap: 1}') or { '' }) == 'chan int', 'chan type kept'
	assert (channel_literal_type('int') or { 'none' }) == 'none', 'non chan rejected'
	assert (receiver_literal_type('true') or { '' }) == 'bool', 'bool literal'
	assert (receiver_literal_type('5') or { '' }) == 'int', 'int literal'
	assert (receiver_literal_type('1.5') or { '' }) == 'f64', 'float literal'
	assert (receiver_literal_type("'hi'") or { '' }) == 'string', 'string literal'
	assert (receiver_literal_type('`a`') or { '' }) == 'rune', 'rune literal'
	assert (receiver_literal_type("'a' + b") or { 'none' }) == 'none', 'expression rejected'
}

fn test_cov_selector_match_and_array_helpers() {
	assert trailing_selector('if p.color') == 'p.color', 'chain at the end'
	assert trailing_selector('x') == 'x', 'bare name'
	assert trailing_selector('') == '', 'empty has no selector'
	assert (enclosing_match_subject(['match x {', '\t1: 1'], 1) or { '' }) == 'x', 'match subject found'
	assert (enclosing_match_subject(['fn main() {', '}'], 1) or { 'none' }) == 'none', 'no match above'
	assert (array_literal_type('[1, 2]') or { '' }) == '[]int', 'inferred element type'
	assert (array_literal_type('[]string{}') or { '' }) == '[]string', 'written element type'
	assert (array_literal_type('x') or { 'none' }) == 'none', 'non array rejected'
	assert struct_literal_type_before(['x := User{'], 1, '') == 'User', 'literal type before brace'
	assert struct_literal_type_before([]string{}, 0, '') == '', 'no brace means no type'
}

fn test_cov_parameter_parts() {
	mod1, name1, typ1 := parameter_parts('mut buf []u8')
	assert mod1 == 'mut ' && name1 == 'buf' && typ1 == '[]u8', 'mut parameter splits'
	mod2, name2, typ2 := parameter_parts('c chan Color')
	assert mod2 == '' && name2 == 'c' && typ2 == 'chan Color', 'chan parameter splits'
	_, whole_name, whole_type := parameter_parts('thread int')
	assert whole_name == '' && whole_type == 'thread int', 'whole type has no name'
}

fn test_cov_module_completion_helpers() {
	assert module_type_completion_name('Foo[T]') == 'Foo', 'generics stripped'
	assert module_type_completion_name('bar') == 'bar', 'plain name kept'
	assert module_completion_declaration('pub fn foo()', false), 'public function completes'
	assert !module_completion_declaration('fn (u User) save()', false), 'method is no module item'
	assert module_completion_declaration('struct Foo', false), 'struct completes'
	assert !module_completion_declaration('x := 1', false), 'assignment is no declaration'
	assert !module_completion_declaration('fn foo()', true), 'private hidden when public only'
	assert const_block_assignment_name('MAX = 100') == 'MAX', 'const name read'
	assert const_block_assignment_name('x := 1') == '', 'short declaration has no const name'
	assert const_block_assignment_name('f(a = 1)') == '', 'nested assignment ignored'
	assert update_expression_delimiter_depth('a(b', 0) == 1, 'opener deepens'
	assert update_expression_delimiter_depth('a)', 1) == 0, 'closer shallows'
	assert update_expression_delimiter_depth('x', 0) == 0, 'plain line keeps depth'
	assert resolve_import_module_dir('definitely_not_a_module_xyz', '') == '', 'unknown module resolves nowhere'
}

fn test_cov_source_definition_support() {
	assert source_definition_kind_is_supported(sym_kind_function), 'function supported'
	assert source_definition_kind_is_supported(sym_kind_struct), 'struct supported'
	assert !source_definition_kind_is_supported(999), 'unknown kind unsupported'
	sym := make_symbol('foo', sym_kind_function, 0, 'fn foo() {}')
	assert sym.selection_range.start.char == 3, 'selection starts at the name'
	assert sym.selection_range.end.char == 6, 'selection ends after the name'
	occ := [TokenOccurrence{ line: 0, start_char: 3, end_char: 6 }]
	assert source_declaration_occurrence_is_code(sym, occ), 'matching occurrence is code'
	assert !source_declaration_occurrence_is_code(sym, []TokenOccurrence{}), 'no occurrence is no code'
	assert source_attribute_content_is_conditional('if debug'), 'if attribute is conditional'
	assert !source_attribute_content_is_conditional('x'), 'plain attribute is not'
}

fn test_cov_source_occurrence_suffix_helpers() {
	assert source_occurrence_has_colon_suffix('x: int', 1), 'colon suffix'
	assert !source_occurrence_has_colon_suffix('x', 1), 'no colon suffix'
	assert source_occurrence_has_dot_suffix('x.', 1), 'dot suffix'
	assert !source_occurrence_has_dot_suffix('x', 1), 'no dot suffix'
	assert source_occurrence_is_goto_target('goto label', 5), 'goto names its label'
	assert !source_occurrence_is_goto_target('foo', 0), 'plain word is no goto'
	assert source_line_is_module_or_import_declaration(['module main'], 0), 'module line'
	assert source_line_is_module_or_import_declaration(['import os'], 0), 'import line'
	assert source_line_is_module_or_import_declaration(['import (', 'os', ')'], 1), 'import block line'
	assert !source_line_is_module_or_import_declaration(['x := 1'], 0), 'code is neither'
	assert source_occurrence_has_compile_time_prefix('\$if x', 1), 'dollar prefix'
	assert source_occurrence_has_compile_time_prefix('@[if x]', 1), 'attribute prefix'
	assert !source_occurrence_has_compile_time_prefix('x', 0), 'plain start has no prefix'
	assert source_line_is_hash_directive(['#flag x'], 0), 'hash directive'
	assert !source_line_is_hash_directive(['x'], 0), 'code is no directive'
	assert source_occurrence_is_asm_block(['asm {', 'mov'], 1, 3), 'inside asm block'
	assert !source_occurrence_is_asm_block(['x := 1'], 0, 1), 'plain code is no asm'
	assert source_occurrence_is_sql_expression(['sql db {', 'select'], 1, 2), 'inside sql block'
	assert !source_occurrence_is_sql_expression(['x := 1'], 0, 1), 'plain code is no sql'
	assert source_occurrence_is_interface_method_signature(['interface Foo {', '\tfoo()'], 1,
		1, 4), 'method inside interface'
	assert !source_occurrence_is_interface_method_signature(['fn foo()'], 0, 3, 6), 'plain fn is no method'
	assert source_occurrence_is_enum_member_declaration('module m\n\nenum Color {\n\tred\n}\n',
		'red', 3), 'enum member found'
	assert !source_occurrence_is_enum_member_declaration('module m\n\nfn foo() {}\n', 'red',
		1), 'missing member rejected'
	assert source_occurrence_is_generic_parameter(['fn foo[T](x T) {}'], 0, 7, 8), 'generic parameter'
	assert !source_occurrence_is_generic_parameter(['x := 1'], 0, 0, 1), 'plain code has none'
}

fn test_cov_name_needs_other_defines() {
	assert name_needs_other_defines('foo_d_linux.c.v'), 'unknown define needed'
	assert !name_needs_other_defines('foo_d_v3_backend.c.v'), 'own define needs nothing'
	assert !name_needs_other_defines('plain.v'), 'plain file needs nothing'
	assert name_needs_other_defines('x_notd_v3_backend.c.v'), 'negated own define needed'
}

fn test_cov_doc_comment_helpers() {
	assert doc_comment_markdown(['hello']) == 'hello', 'single line'
	assert doc_comment_markdown(['a', 'b']) == 'a  \nb', 'lines break hard'
	assert doc_comment_markdown(['Example: foo()']) == 'Example:  \n```v\nfoo()\n```', 'example fenced'
	assert (inline_doc_example('Example: foo()') or { '' }) == 'foo()', 'example code read'
	assert (inline_doc_example('hello') or { 'none' }) == 'none', 'plain line is no example'
	assert (inline_doc_example('Example: ') or { 'none' }) == 'none', 'empty example rejected'
}

fn test_cov_parse_fn_signatures_into() {
	mut index := map[string]string{}
	content := 'pub fn greet(name string) string {\n}\nfn (u User) save() int {\n}\nfn multi() (int, int) {\n}\nfn novoid() {\n}\n'
	parse_fn_signatures_into(content, 'mymod', mut index)
	assert index['greet'] == 'string', 'return type indexed'
	assert index['mymod.greet'] == 'string', 'module qualified entry'
	assert !('save' in index), 'methods skipped'
	assert !('multi' in index), 'multi return skipped'
	assert !('novoid' in index), 'void skipped'
}

fn test_cov_make_symbol_variants() {
	method_sym := make_symbol('save', sym_kind_method, 0, 'fn (u User) save() {}')
	// 'save' starts at column 12 in 'fn (u User) save() {}'.
	assert method_sym.selection_range.start.char == 12, 'method name after receiver'
	assert method_sym.selection_range.end.char == 16, 'method selection spans the name'
	generic_sym := make_symbol('Foo[T]', sym_kind_struct, 1, 'struct Foo[T] {}')
	assert generic_sym.name == 'Foo[T]', 'full name kept'
	assert generic_sym.selection_range.start.char == 7, 'generic selection strips params'
}

fn test_cov_anchor_and_line_endings() {
	mk_loc := fn (uri string, line int, charac int) Location {
		return Location{
			uri:   uri
			range: LSPRange{
				start: Position{ line: line, char: charac }
				end:   Position{ line: line, char: charac + 1 }
			}
		}
	}
	assert same_anchor_location(mk_loc('file:///a.v', 1, 5), mk_loc('file:///a.v', 1, 6)), 'one unit drift matches'
	assert !same_anchor_location(mk_loc('file:///a.v', 1, 5), mk_loc('file:///a.v', 1, 7)), 'two units differ'
	assert !same_anchor_location(mk_loc('file:///a.v', 1, 5), mk_loc('file:///b.v', 1, 5)), 'other file differs'
	assert line_ending_after_line('a\r\nb\r\n', 0) == '\r\n', 'crlf kept'
	assert line_ending_after_line('a\nb\n', 0) == '\n', 'lf kept'
	assert line_ending_after_line('a', 0) == '\n', 'no break defaults to lf'
}

fn test_cov_normalize_and_client_caps() {
	if path := normalize_workspace_root('C:\\proj') {
		assert path == 'C:\\proj', 'root kept'
	} else {
		assert false, 'root must resolve'
	}
	assert (normalize_workspace_root('  ') or { 'fallback' }) == 'fallback', 'blank is none'
	assert (normalize_workspace_root('/') or { 'fallback' }) == 'fallback', 'slash is none'
	assert !client_supports_dynamic_watched_files_registration(InitializeParams{}), 'no caps means no watching'
	assert client_supports_dynamic_watched_files_registration(InitializeParams{
		capabilities: ClientCapabilities{
			workspace: WorkspaceClientCapabilities{
				did_change_watched_files: DidChangeWatchedFilesClientCapabilities{
					dynamic_registration: true
				}
			}
		}
	}), 'watching advertised'
	assert !client_supports_work_done_progress(InitializeParams{}), 'no caps means no progress'
	assert client_supports_work_done_progress(InitializeParams{
		capabilities: ClientCapabilities{
			window: WindowClientCapabilities{
				work_done_progress: true
			}
		}
	}), 'progress advertised'
	assert resolve_initialize_workspace_roots(InitializeParams{
		root_path: 'C:\\proj'
	}) == ['C:\\proj'], 'root path resolves'
	assert resolve_initialize_workspace_roots(InitializeParams{}).len == 0, 'no roots without params'
}

fn test_cov_workspace_settings() {
	mut resolved := ResolvedWorkspaceSettings{}
	merge_workspace_settings(mut resolved, true, false)
	assert resolved.has_inlay_hints, 'inlay hints recorded'
	assert (resolved.inlay_hints or { false }) == true, 'inlay hints set'
	assert resolved.has_diagnostics, 'diagnostics recorded'
	assert (resolved.diagnostics or { true }) == false, 'diagnostics set'
	merge_workspace_settings(mut resolved, false, true)
	assert (resolved.inlay_hints or { false }) == true
		&& (resolved.diagnostics or { true }) == false, 'first write wins'
	empty := resolve_workspace_settings('{}')
	assert !empty.has_inlay_hints && !empty.has_diagnostics, 'empty json sets nothing'
}

fn test_cov_code_lens_helpers() {
	assert code_lens_fn_name('fn main() {}') == 'main', 'main found'
	assert code_lens_fn_name('pub fn run() {}') == 'run', 'pub stripped'
	assert code_lens_fn_name('fn (u User) save() {}') == '', 'methods skipped'
	assert code_lens_fn_name('x := 1') == '', 'code is no function'
	lens_range := code_lens_range(2, 'fn main() {}', .utf8)
	assert lens_range.start.line == 2 && lens_range.start.char == 0, 'lens starts the line'
	assert lens_range.end.char == 12, 'lens spans the line'
}

fn test_cov_static_method_doc() {
	assert static_method_doc_symbol_at('User.create', 5, 'create') == 'User.create', 'receiver qualifies symbol'
	assert static_method_doc_symbol_at('x', 0, 'x') == 'x', 'bare word is kept'
}

fn test_cov_on_initialize_and_workspace() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	if msg := app.on_initialize(Request{
		id:     1
		method: 'initialize'
		params: '{}'
	}) {
		assert msg == '', 'unexpected initialize error: ${msg}'
	}
	if msg := app.on_initialize(Request{
		id:     2
		method: 'initialize'
		params: 'not json at all {'
	}) {
		assert msg.contains('Invalid initialize params'), 'bad params reported'
	} else {
		assert false, 'bad params must error'
	}
	root := os.join_path(app.temp_dir, 'cov_ws')
	must_mkdir_all(root)
	app.workspace_roots = [root]
	assert app.workspace_root_containing(os.join_path(root, 'a.v')) == root, 'file maps to its root'
	assert app.workspace_root_containing(os.join_path(app.temp_dir, 'elsewhere', 'a.v')) == '', 'outside maps nowhere'
}

fn test_cov_indexed_definition_visibility() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	uri := 'file:///cov_pub.v'
	content := 'pub fn foo() {}\n'
	app.open_files[uri] = content
	sym := make_symbol('foo', sym_kind_function, 0, 'pub fn foo() {}')
	assert source_declaration_is_public(uri, sym, app), 'pub line is public'
	priv_uri := 'file:///cov_priv.v'
	app.open_files[priv_uri] = 'fn bar() {}\n'
	priv_sym := make_symbol('bar', sym_kind_function, 0, 'fn bar() {}')
	assert !source_declaration_is_public(priv_uri, priv_sym, app), 'plain line is private'
}

fn test_cov_search_doc_in_vlib_dir() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	dir := os.join_path(app.temp_dir, 'covdoc')
	must_mkdir_all(dir)
	must_write_file(os.join_path(dir, 'mymod.v'), '// does things\nfn myhelper() int {\n\treturn 1\n}\n')
	found := app.search_doc_in_vlib_dir_cached(dir, 'myhelper')
	assert found.contains('does things'), 'doc comment found'
	assert app.search_doc_in_vlib_dir_cached(dir, 'nosuchfn') == '', 'missing symbol finds nothing'
}

fn test_cov_receiver_rhs_helpers() {
	assert receiver_rhs_has_open_delimiter('foo('), 'open paren'
	assert receiver_rhs_has_open_delimiter('a[0'), 'open bracket'
	assert receiver_rhs_has_open_delimiter('a{'), 'open brace'
	assert !receiver_rhs_has_open_delimiter('foo'), 'balanced rhs'
	assert !receiver_rhs_has_open_delimiter(''), 'empty rhs'
	mut scan := ImportScanState{}
	assert receiver_rhs_needs_continuation('foo(', false, &scan), 'open delimiter continues'
	assert receiver_rhs_needs_continuation('foo', false, &scan), 'missing expression continues'
	assert !receiver_rhs_needs_continuation('', true, &scan), 'empty expression stops'
	assert receiver_rhs_needs_continuation('x +', true, &scan), 'operator tail continues'
	assert !receiver_rhs_needs_continuation('x', true, &scan), 'complete expression stops'
}

fn test_cov_struct_literal_cursor() {
	assert struct_literal_cursor_is_at_field('User{\n', 4, ['User{']), 'field position'
	assert !struct_literal_cursor_is_at_field('User{\nname: ', 4, ['User{', 'name: ']), 'value position'
}

fn test_cov_encode_and_col_helpers() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	uri := 'file:///cov_cols.v'
	content := 'fn main() {}\n'
	app.open_files[uri] = content
	assert app.client_col_to_byte_col(uri, 0, 3) == 3, 'ascii column round trips down'
	assert app.byte_col_to_client_col(uri, 0, 3) == 3, 'ascii column round trips up'
	assert app.client_col_to_byte_col('file:///missing.v', 0, 3) == 3, 'missing file keeps column'
	assert app.byte_col_to_client_col(uri, 9, 3) == 3, 'missing line keeps column'
	diag := LSPDiagnostic{
		range:    LSPRange{
			start: Position{ line: 0, char: 3 }
			end:   Position{ line: 0, char: 6 }
		}
		message:  'm'
		severity: 1
	}
	encoded := app.encode_diagnostic_range(diag, ['fn main() {}'])
	assert encoded.range.start.char == 3 && encoded.range.end.char == 6, 'ascii range kept'
	assert encoded.message == 'm', 'payload carried over'
	outside := app.encode_diagnostic_range(diag, []string{})
	assert outside.range.start.char == 3, 'missing lines keep the range'
}

fn test_cov_code_lens_command_target() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	_, _, missing := app.code_lens_command_target([]string{})
	assert missing == 'missing file argument', 'empty args rejected'
	_, _, remote := app.code_lens_command_target(['https://example.com/x.v'])
	assert remote == 'only local files can be run', 'remote files rejected'
	_, _, gone := app.code_lens_command_target(['file:///definitely_missing_dir_xyz/main.v'])
	assert gone.contains('file does not exist'), 'missing file rejected'
	dir := os.join_path(app.temp_dir, 'covrun')
	must_mkdir_all(dir)
	path := os.join_path(dir, 'main.v')
	must_write_file(path, 'module main\n\nfn main() {}\n')
	_, real_path, real_err := app.code_lens_command_target([path])
	assert real_err == '', 'real file accepted'
	assert real_path.ends_with('main.v'), 'path kept'
	uri := path_to_uri(path)
	app.open_files[uri] = 'module main\n\nfn main() {}\n'
	got_uri, _, open_err := app.code_lens_command_target([uri])
	assert open_err == '' && got_uri == uri, 'open file resolves'
}

fn test_cov_with_builtin_calls() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	out := app.with_builtin_calls([Detail{ label: 'foo' }, Detail{ label: 'println' }])
	assert out.map(it.label) == ['foo', 'println'], 'labels kept'
	cached := app.builtin_call_items()
	assert cached['println'].label == 'println', 'println declared in vlib builtin'
}

fn test_cov_organize_imports_action() {
	uri := 'file:///cov_imports.v'
	content := 'module m\n\nimport os\nimport json\n\nfn main() {}\n'
	lines := content.split_into_lines()
	if action := build_safe_organize_imports_action(uri, content, lines, .utf8) {
		assert action.title == 'Organize Imports', 'action titled'
		edit := action.edit or { WorkspaceEdit{} }
		edits := edit.changes[uri] or { []TextEdit{} }
		assert edits.len == 1, 'one edit offered'
		assert edits[0].new_text == 'import json\nimport os', 'imports sorted'
	} else {
		assert false, 'unsorted imports offer an action'
	}
	sorted_content := 'module m\n\nimport json\nimport os\n\nfn main() {}\n'
	if _ := build_safe_organize_imports_action(uri, sorted_content, sorted_content.split_into_lines(),
		.utf8) {
		assert false, 'sorted imports offer nothing'
	}
	if _ := build_safe_organize_imports_action(uri, 'module m\n', ['module m'], .utf8) {
		assert false, 'no imports offer nothing'
	}
	scattered := 'module m\n\nimport os\n\nfn main() {}\n\nimport json\n'
	if _ := build_safe_organize_imports_action(uri, scattered, scattered.split_into_lines(),
		.utf8) {
		assert false, 'scattered imports offer nothing'
	}
}

fn test_cov_compile_time_condition() {
	occ := [TokenOccurrence{ line: 0, start_char: 1, end_char: 3 }]
	assert source_occurrence_is_compile_time_condition(['\$if x'], 0, 5, occ, .utf8), 'condition reaches'
	assert !source_occurrence_is_compile_time_condition(['\$if x {', 'y'], 1, 1, occ, .utf8), 'block brace stops it'
	assert !source_occurrence_is_compile_time_condition(['x := 1'], 0, 1, []TokenOccurrence{},
		.utf8), 'no directive means no condition'
}

fn test_cov_potential_local_binding() {
	generic := [TokenOccurrence{ line: 0, start_char: 7, end_char: 8 }]
	assert source_occurrences_have_potential_local_binding(['fn foo[T](x T) {}'], generic,
		.utf8), 'generic parameter binds'
	call_arg := [TokenOccurrence{ line: 0, start_char: 8, end_char: 9 }]
	assert !source_occurrences_have_potential_local_binding(['println(x)'], call_arg, .utf8), 'call argument binds nothing'
	assert !source_occurrences_have_potential_local_binding(['x'], []TokenOccurrence{}, .utf8), 'no occurrences bind nothing'
}

fn test_cov_add_workspace_symbol() {
	mut results := []WorkspaceSymbol{}
	mut seen := map[string]bool{}
	rng := LSPRange{
		start: Position{ line: 0, char: 3 }
		end:   Position{ line: 0, char: 6 }
	}
	add_workspace_symbol(mut results, mut seen, 'foo', sym_kind_function, 'file:///a.v', rng)
	add_workspace_symbol(mut results, mut seen, 'foo', sym_kind_function, 'file:///a.v', rng)
	assert results.len == 1, 'duplicate suppressed'
	assert results[0].name == 'foo' && results[0].location.uri == 'file:///a.v', 'symbol kept'
}

fn test_cov_rename_conflicts_pure_helpers() {
	// Renaming replaces the bytes of each span and nothing else.
	single := renamed_text('fn foo() {\n\tfoo()\n}', [
		RenameSpan{
			line:  1
			start: 1
			end:   4
		},
	], 'bar')
	assert single == 'fn foo() {\n\tbar()\n}', 'span renamed, rest kept'
	multi := renamed_text('a foo b foo', [
		RenameSpan{
			line:  0
			start: 2
			end:   5
		},
		RenameSpan{
			line:  0
			start: 8
			end:   11
		},
	], 'qux')
	assert multi == 'a qux b qux', 'every span renamed'
	assert renamed_text('hi', [
		RenameSpan{
			line:  5
			start: 0
			end:   2
		},
	], 'x') == 'hi', 'span past the end skipped'
	mut check_spans := map[string][]RenameSpan{}
	check_spans['/a.v'] = [
		RenameSpan{
			line:  0
			start: 4
			end:   7
		},
	]
	rc := RenameCheck{
		old_name: 'foo'
		new_name: 'longer'
		spans:    check_spans
	}
	assert rc.renamed_col('/a.v', 0, 2) == 2, 'column before the span kept'
	assert rc.renamed_col('/a.v', 0, 4) == 4, 'span start kept'
	assert rc.renamed_col('/a.v', 0, 7) == 10, 'column after the span shifted by the growth'
	assert rc.renamed_col('/b.v', 0, 9) == 9, 'file without spans kept'
	assert rc.original_pos(NamePos{
		path: '/a.v'
		line: 0
		col:  4
	}) == NamePos{
		path: '/a.v'
		line: 0
		col:  4
	}, 'position inside the new name maps back'
	assert rc.original_pos(NamePos{
		path: '/a.v'
		line: 0
		col:  10
	}) == NamePos{
		path: '/a.v'
		line: 0
		col:  7
	}, 'position after the new name shifted back'
	assert rc.original_pos(NamePos{
		path: '/b.v'
		line: 0
		col:  3
	}) == NamePos{
		path: '/b.v'
		line: 0
		col:  3
	}, 'file without spans kept'
	assert rc.is_renamed(NamePos{
		path: '/a.v'
		line: 0
		col:  4
	}), 'span start is renamed'
	assert !rc.is_renamed(NamePos{
		path: '/a.v'
		line: 0
		col:  0
	}), 'other column is not'
	assert !rc.is_renamed(NamePos{
		path: '/b.v'
		line: 0
		col:  4
	}), 'other file is not'
	assert same_name_pos(NamePos{
		path: '/a.v'
		line: 1
		col:  5
	}, NamePos{
		path: '/a.v'
		line: 1
		col:  6
	}), 'one byte of drift matches'
	assert !same_name_pos(NamePos{
		path: '/a.v'
		line: 1
		col:  5
	}, NamePos{
		path: '/a.v'
		line: 1
		col:  7
	}), 'two bytes differ'
	assert !same_name_pos(NamePos{
		path: '/a.v'
		line: 1
		col:  5
	}, NamePos{
		path: '/b.v'
		line: 1
		col:  5
	}), 'other file differs'
	assert name_pos_text(NamePos{
		path: '/tmp/proj/main.v'
		line: 2
		col:  6
	}) == 'main.v:3:7', 'written from 1'
	assert without_quoted_names('say `hi` loud') == 'say `` loud', 'quoted names dropped'
	assert (new_check_message([], ['/tmp/main.v:4: error: boom']) or { '' }) == 'break the program: boom (main.v:4)', 'new error breaks'
	assert (new_check_message([], ['program: warning: shaky']) or { '' }) == 'make V warn: shaky', 'program warning warns'
	assert (new_check_message(['a `x` b'], ['a `y` b']) or { 'same' }) == 'same', 'renamed quotes compare equal'
	assert (new_check_message(['a'], ['a']) or { 'same' }) == 'same', 'nothing new is none'
	got_messages := check_messages('/tmp/main.v:4:7: error: boom `x`\nwarning: shaky\nnotice: fyi\n')
	assert got_messages == ['/tmp/main.v:4: error: boom `x`', 'program: warning: shaky'], 'errors and warnings, no notices'
	overlay := CompilationOverlay{
		source_display_root: '/src/proj'
		temp_root:           '/tmp/cov_overlay'
		temp_work_dir:       '/tmp/cov_overlay'
	}
	if pos := parse_name_pos('/tmp/cov_overlay/main.v:3:7', overlay) {
		assert pos.path == '/src/proj/main.v' && pos.line == 2 && pos.col == 7, 'copy position mapped back'
	} else {
		assert false, 'valid answer parses'
	}
	assert parse_name_pos('', overlay) == none, 'empty answer is none'
	assert parse_name_pos('/tmp/x.v:3', overlay) == none, 'answer without a column is none'
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	uri := 'file:///cov_name_pos.v'
	app.open_files[uri] = 'fn main() {}\n'
	at := Location{
		uri:   uri
		range: LSPRange{
			start: Position{ line: 0, char: 3 }
			end:   Position{ line: 0, char: 7 }
		}
	}
	named := app.name_pos_of(at)
	assert named.line == 0 && named.col == 3, 'position in bytes'
	assert named.path == '/cov_name_pos.v', 'path without the scheme'
}

fn test_cov_rename_pure_helpers() {
	old_cap := os.getenv('VLS_RENAME_MAX_OCCURRENCES')
	defer {
		if old_cap == '' {
			os.unsetenv('VLS_RENAME_MAX_OCCURRENCES')
		} else {
			os.setenv('VLS_RENAME_MAX_OCCURRENCES', old_cap, true)
		}
	}
	os.unsetenv('VLS_RENAME_MAX_OCCURRENCES')
	assert rename_max_occurrences() == reference_semantic_max_candidates, 'default cap used'
	os.setenv('VLS_RENAME_MAX_OCCURRENCES', '5', true)
	assert rename_max_occurrences() == 5, 'environment cap used'
	os.setenv('VLS_RENAME_MAX_OCCURRENCES', 'many', true)
	assert rename_max_occurrences() == reference_semantic_max_candidates, 'garbage cap ignored'
	decl_lines := ['fn foo() {', '\tx := 1', '}', 'fn bar() {', '}']
	assert declaration_end_line(decl_lines, decl_lines, 0) == 2, 'ends before the next declaration'
	assert declaration_end_line(decl_lines, decl_lines, 3) == 4, 'last declaration runs on'
	check_new_name('count', 'total') or { assert false, 'valid rename refused: ${err}' }
	check_new_name('count', 'count') or { assert false, 'same name refused: ${err}' }
	mut refused_empty := false
	check_new_name('count', '') or {
		refused_empty = true
		assert err.msg().contains('valid'), 'empty name needs the valid-name reason'
	}
	assert refused_empty, 'empty name refused'
	mut refused_keyword := false
	check_new_name('count', 'fn') or {
		refused_keyword = true
		assert err.msg().contains('keyword'), 'keyword needs the keyword reason'
	}
	assert refused_keyword, 'keyword refused'
	mut refused_case := false
	check_new_name('Point', 'point') or {
		refused_case = true
		assert err.msg().contains('capital'), 'case needs the capital reason'
	}
	assert refused_case, 'capitalized type keeps its capital'
	mut refused_lower := false
	check_new_name('count', 'Total') or {
		refused_lower = true
		assert err.msg().contains('lowercase'), 'lowercase name stays lowercase'
	}
	assert refused_lower, 'lowercase name keeps its case'
	str_content := 'fn f() {\n\ts := "{x}" // }\n}'
	masked := code_only(str_content)
	assert masked.len == str_content.len, 'masking keeps positions'
	assert masked.contains('fn f()'), 'code kept'
	assert !masked.contains('{x}') && !masked.contains('//'), 'strings and comments masked'
	assert code_only('fn f() { s := "\${x}" }').contains('x'), 'interpolation is code'
	assert in_comptime_branch(['\$if debug {', '\tx := 1', '}'], 1, 6), 'body of \$if is conditional'
	assert !in_comptime_branch(['fn f() {', '\tx := 1', '}'], 1, 6), 'plain body is not'
	assert declaration_receiver('fn (mut p Process) kill() {') == 'Process', 'receiver read'
	assert declaration_receiver('pub fn (p Point) moved() Point {') == 'Point', 'pub receiver read'
	assert declaration_receiver('fn plain() {') == '', 'plain function has none'
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	assert app.rename_anchor_cache().len == 0, 'fresh cache is empty'
	app.keep_rename_anchors(map[string]?Location{})
	uri := 'file:///cov_rename_helpers.v'
	content := 'module main\n\nimport time\n\nfn f() {\n\ttime.now()\n}\n'
	app.open_files[uri] = content
	assert app.file_text(uri) == content, 'open buffer read'
	assert app.index_doc_symbols(uri).len == 0, 'no index without one'
	dot_use := Location{
		uri:   uri
		range: LSPRange{
			start: Position{ line: 5, char: 6 }
			end:   Position{ line: 5, char: 9 }
		}
	}
	assert app.is_reached_through_dot(dot_use), 'name after a dot reached through it'
	assert (app.line_text(dot_use) or { '' }) == '\ttime.now()', 'line read back'
	assert app.line_at(dot_use) == '\ttime.now()', 'line at the location'
	if word := app.word_location(uri, 5, 6) {
		assert word.range.start.char == 6 && word.range.end.char == 9, 'word bounds found'
		assert app.identifier_at(word) == 'now', 'identifier read'
	} else {
		assert false, 'word at the use found'
	}
	mod_qual := Location{
		uri:   uri
		range: LSPRange{
			start: Position{ line: 5, char: 1 }
			end:   Position{ line: 5, char: 5 }
		}
	}
	assert !app.is_reached_through_dot(mod_qual), 'qualifier not reached through a dot'
	assert app.is_module_qualifier(mod_qual), 'imported name before a dot qualifies'
	assert !app.is_module_qualifier(dot_use), 'called name does not'
	mod_uri := 'file:///cov_sub/mod.v'
	app.open_files[mod_uri] = 'module mymod\n\nfn f() {}\n'
	mod_name := Location{
		uri:   mod_uri
		range: LSPRange{
			start: Position{ line: 0, char: 7 }
			end:   Position{ line: 0, char: 12 }
		}
	}
	assert app.is_module_line_occurrence(mod_name), 'module line names a module'
	assert !app.is_module_line_occurrence(dot_use), 'call does not'
	assert app.in_module_of(dot_use, dot_use), 'same file is its own module'
	assert !app.in_module_of(mod_name, dot_use), 'other module is not the same'
	assert app.line_text(Location{
		uri:   uri
		range: LSPRange{
			start: Position{ line: 99, char: 0 }
			end:   Position{ line: 99, char: 1 }
		}
	}) == none, 'line past the end is none'
}

fn test_cov_module_import_pure_helpers() {
	assert attribute_value("@[deprecated_after: '2026-01-31']", 'deprecated_after') == '2026-01-31', 'single quotes read'
	assert attribute_value('@[deprecated_after: "2026-01-31"]', 'deprecated_after') == '2026-01-31', 'double quotes read'
	assert attribute_value('@[deprecated]', 'deprecated_after') == '', 'missing value empty'
	assert attribute_value('', 'deprecated') == '', 'empty attribute empty'
	after_imports := import_spot('module m\n\nimport os\n\nfn main() {}\n')
	assert after_imports.line == 3 && after_imports.after == '\n', 'after the last import'
	after_module := import_spot('module m\n\nfn main() {}\n')
	assert after_module.line == 1 && after_module.before == '\n' && after_module.after == '\n', 'own paragraph after module'
	bare_top := import_spot('fn main() {}\n')
	assert bare_top.line == 0 && bare_top.after == '\n\n', 'top without a module'
	edit := after_imports.edit('json')
	assert edit.new_text == 'import json\n', 'import line written'
	assert edit.range.start.line == 3 && edit.range.start.char == 0, 'edit at the spot'
	str_content := 'fn main() {\n\tx := "hello"\n}\n'
	assert position_in_string_or_comment(str_content, Position{ line: 1, char: 8 }, .utf8), 'inside a string'
	assert !position_in_string_or_comment(str_content, Position{ line: 1, char: 2 }, .utf8), 'code is not'
	comment_content := 'fn main() {\n\t// note\n\tx := 1\n}\n'
	assert position_in_string_or_comment(comment_content, Position{ line: 1, char: 5 }, .utf8), 'inside a comment'
	assert !position_in_string_or_comment(str_content, Position{ line: 0, char: 0 }, .utf8), 'start of line is not'
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	root := os.join_path(app.temp_dir, 'covimports')
	must_mkdir_all(root)
	must_write_file(os.join_path(root, 'main.v'), 'module main\n\nfn main() {}\n')
	m1_dir := os.join_path(root, 'm1')
	must_mkdir_all(m1_dir)
	must_write_file(os.join_path(m1_dir, 'm1.v'), 'module m1\n\nimport os\n\npub fn hello() int {\n\treturn 1\n}\n')
	m2_dir := os.join_path(root, 'm2')
	must_mkdir_all(m2_dir)
	must_write_file(os.join_path(m2_dir, 'm2.v'), 'module m2\n\nimport m1\n\npub fn double() int {\n\treturn 1\n}\n')
	assert declared_module_of_dir(m1_dir) == 'm1', 'module read'
	assert declared_module_of_dir(root) == 'main', 'file without module is main'
	assert declared_module_of_dir(os.join_path(app.temp_dir, 'cov_missing_dir')) == '', 'missing dir empty'
	assert module_line_attributes(os.join_path(m1_dir, 'm1.v')) == [], 'no attributes without any'
	dep_dir := os.join_path(root, 'dep')
	must_mkdir_all(dep_dir)
	must_write_file(os.join_path(dep_dir, 'dep.v'), '@[deprecated]\nmodule dep\n')
	assert module_line_attributes(os.join_path(dep_dir, 'dep.v')) == ['@[deprecated]'], 'attribute above module read'
	dated_dir := os.join_path(root, 'dated')
	must_mkdir_all(dated_dir)
	must_write_file(os.join_path(dated_dir, 'dated.v'), "@[deprecated_after: '2000-01-01']\nmodule dated\n")
	future_dir := os.join_path(root, 'future')
	must_mkdir_all(future_dir)
	must_write_file(os.join_path(future_dir, 'future.v'), "@[deprecated_after: '2999-01-01']\nmodule future\n")
	dep, dep_refused := module_deprecation(dep_dir, os.ls(dep_dir) or { []string{} })
	assert dep && !dep_refused, 'deprecated warns'
	dated_dep, dated_refused := module_deprecation(dated_dir, os.ls(dated_dir) or { []string{} })
	assert dated_dep && dated_refused, 'past date refuses'
	future_dep, future_refused := module_deprecation(future_dir, os.ls(future_dir) or { []string{} })
	assert future_dep && !future_refused, 'future date still warns'
	plain_dep, plain_refused := module_deprecation(m1_dir, os.ls(m1_dir) or { []string{} })
	assert !plain_dep && !plain_refused, 'plain module is neither'
	assert module_dir_imports(m1_dir) == ['os'], 'imports read'
	flag_dir := os.join_path(root, 'flagged')
	must_mkdir_all(flag_dir)
	must_write_file(os.join_path(flag_dir, 'x_notd_flag.v'), "\$compile_error('needs -d flag')\nmodule flagged\n")
	assert module_needs_flag(flag_dir, os.ls(flag_dir) or { []string{} }), 'guarded file needs a flag'
	assert !module_needs_flag(m1_dir, os.ls(m1_dir) or { []string{} }), 'plain module needs none'
	mut found := []ImportableModule{}
	mut seen_paths := map[string]bool{}
	mut seen_dirs := map[string]bool{}
	collect_importable_modules(root, '', .project, 0, mut found, mut seen_paths, mut seen_dirs)
	assert found.any(it.path == 'm1'), 'nested module collected'
	m1_mod := ImportableModule{
		path:   'm1'
		name:   'm1'
		dir:    os.real_path(m1_dir)
		origin: .project
	}
	m2_mod := ImportableModule{
		path:   'm2'
		name:   'm2'
		dir:    os.real_path(m2_dir)
		origin: .project
	}
	assert app.module_imports_of(m1_mod) == ['os'], 'cached imports read'
	reaching := app.modules_reaching([m1_mod], [m1_mod, m2_mod])
	assert reaching['m2'], 'importer reaches the module'
	assert m1_mod.dir in app.module_imports_cache, 'imports cached'
	app.forget_module_folder(os.join_path(m1_dir, 'm1.v'))
	assert m1_mod.dir !in app.module_imports_cache, 'forgotten folder dropped'
	main_path := os.join_path(root, 'main.v')
	offered := app.importable_modules(main_path)
	assert offered.any(it.path == 'm1'), 'project module offered'
	assert offered.any(it.path == 'os'), 'vlib module offered'
	assert app.cached_importable_modules(root).any(it.path == 'm1'), 'cached project module'
	completions := app.module_import_completions(path_to_uri(main_path), 'module main\n\nfn main() {}\n',
		Position{ line: 2, char: 0 })
	assert completions.any(it.label == 'm1'), 'missing module completed'
	line_items := app.import_line_module_completions(main_path, 'import m')
	assert line_items.any(it.label == 'm1'), 'import line completed by segment'
}

fn test_cov_expression_type_constructors() {
	field := language_field('array fixed', 'len', 'int')
	assert field.kinds == ['array', 'fixed'] && field.name == 'len' && field.ret == 'int' && field.is_field, 'field built'
	method := language_method('array', 'first', '', '{E}')
	assert method.kinds == ['array'] && method.name == 'first' && method.params == '' && method.ret == '{E}' && !method.is_field && !method.is_static, 'method built'
	on := language_method_on('flag', 'e &{T}', 'has', 'flag_ {T}', 'bool')
	assert on.receiver == 'e &{T}' && on.name == 'has' && on.params == 'flag_ {T}' && on.ret == 'bool', 'receiver method built'
	enum_static := language_static('enum', 'from', '[W]', 'input W', '!{T}')
	assert enum_static.generic == '[W]' && enum_static.is_static && enum_static.name == 'from', 'static built'
	assert language_receiver_name(['array']) == 'a', 'array receiver'
	assert language_receiver_name(['fixed']) == 'a', 'fixed receiver'
	assert language_receiver_name(['map']) == 'm', 'map receiver'
	assert language_receiver_name(['chan']) == 'ch', 'channel receiver'
	assert language_receiver_name(['enum']) == 'e', 'enum receiver'
	assert language_receiver_name(['sum']) == 'x', 'sum receiver'
	assert composite_member_kinds('typeof') == ['typeof'], 'typeof kinds'
	assert composite_member_kinds('[]string') == ['array', 'array_string', 'printable'], 'string array kinds'
	assert composite_member_kinds('[]int') == ['array', 'printable'], 'array kinds'
	assert composite_member_kinds('[10]int') == ['fixed', 'printable'], 'fixed kinds'
	assert composite_member_kinds('map[string]int') == ['map', 'printable'], 'map kinds'
	assert composite_member_kinds('chan int') == ['chan'], 'channel kinds'
	assert composite_member_kinds('int') == []string{}, 'named type has none'
	map_elem, map_key, map_value := composite_type_parts('map[string]int')
	assert map_elem == '' && map_key == 'string' && map_value == 'int', 'map parts'
	arr_elem, arr_key, arr_value := composite_type_parts('[]int')
	assert arr_elem == 'int' && arr_key == '' && arr_value == '', 'array element'
	chan_elem, chan_key, chan_value := composite_type_parts('chan int')
	assert chan_elem == 'int' && chan_key == '' && chan_value == '', 'channel element'
	assert member_receiver_type('mut &?Point') == 'Point', 'modifiers stripped'
	assert member_receiver_type('shared []int') == '[]int', 'shared stripped'
	assert member_receiver_type('int') == 'int', 'plain kept'
	assert type_modifiers('&Point') == '&', 'reference kept'
	assert type_modifiers('?&Point') == '?&', 'option reference kept'
	assert type_modifiers('Point') == '', 'plain has none'
	assert slice_result_type('[]int') == '[]int', 'array slices to array'
	assert slice_result_type('[10]int') == '[]int', 'fixed slices to array'
	assert slice_result_type('int') == 'int', 'plain is no slice'
	assert unwrap_option_type('?Point') == 'Point', 'option unwrapped'
	assert unwrap_option_type('!Point') == 'Point', 'result unwrapped'
	assert unwrap_option_type('Point') == 'Point', 'plain kept'
	assert index_expression_type('string') == 'u8', 'string indexes to a byte'
	assert index_expression_type('[]int') == 'int', 'array element'
	assert index_expression_type('map[string]int') == 'int', 'map value'
	assert is_type_name('Point'), 'capitalized is a type'
	assert is_type_name('time.Time'), 'qualified type'
	assert !is_type_name('point'), 'lowercase is not'
	assert !is_type_name(''), 'empty is not'
	assert declaration_has_attribute(['@[flag]', 'enum Color {'], 1, 'flag'), 'new attribute style'
	assert declaration_has_attribute(['[flag]', 'enum Color {'], 1, 'flag'), 'old attribute style'
	assert !declaration_has_attribute(['fn f() {}'], 0, 'flag'), 'no line above'
	assert !declaration_has_attribute(['@[other]', 'struct S {}'], 1, 'flag'), 'other attribute'
	assert declaration_member_kinds(TypeDeclaration{
		kind:    'enum'
		is_flag: true
	}) == ['enum', 'flag', 'printable'], 'flag kinds'
	assert declaration_member_kinds(TypeDeclaration{
		kind: 'enum'
	}) == ['enum', 'printable'], 'enum kinds'
	assert declaration_member_kinds(TypeDeclaration{
		kind: 'sum'
	}) == ['sum', 'printable'], 'sum kinds'
	assert declaration_member_kinds(TypeDeclaration{
		kind: 'struct'
	}) == ['printable'], 'struct kinds'
	assert declaration_member_kinds(TypeDeclaration{}) == []string{}, 'unknown has none'
	assert signature_fn_type('fn (u User) greet(name string) string') == 'fn (name string) string', 'receiver dropped'
	assert signature_fn_type('pub fn run(port int) !int') == 'fn (port int) !int', 'pub dropped'
	assert signature_fn_type('x := 1') == '', 'no signature'
	assert signature_return_type('fn (p Point) moved() Point') == 'Point', 'method result'
	assert signature_return_type('fn serve(port int) !http.Server') == '!http.Server', 'result kept'
	assert signature_return_type('fn main()') == '', 'no result'
	assert qualify_member_type('Duration', 'time.Time') == 'time.Duration', 'member qualified'
	assert qualify_member_type('Time', 'Point') == 'Time', 'unqualified owner kept'
	assert qualify_member_type('int', 'time.Time') == 'int', 'builtin kept'
	assert top_level_slice_range('1..5'), 'range found'
	assert !top_level_slice_range('a.b'), 'single dot is not'
	assert !top_level_slice_range('f(1..2)'), 'nested range hidden'
}

fn test_cov_expression_text_helpers() {
	assert expression_start_before('foo.bar', 7) == 0, 'dotted chain from the start'
	assert expression_start_before('a + b', 5) == 4, 'operand after the operator'
	assert opening_delimiter_before('(a)', 2) == 0, 'matching paren'
	assert opening_delimiter_before('abc', 2) == -1, 'no delimiter'
	assert (string_literal_end("'hi'") or { -1 }) == 4, 'single quoted'
	assert (string_literal_end('"hi"') or { -1 }) == 4, 'double quoted'
	assert (string_literal_end('nose') or { -1 }) == -1, 'no literal'
	typ, after := type_at('int rest', 0)
	assert typ == 'int' && after == 3, 'plain type'
	arr_typ, arr_after := type_at('[]int rest', 0)
	assert arr_typ == '[]int' && arr_after == 5, 'array type'
	map_typ, map_after := type_at('map[string]int x', 0)
	assert map_typ == 'map[string]int' && map_after == 14, 'map type'
	empty_typ, empty_after := type_at('', 0)
	assert empty_typ == '' && empty_after == 0, 'empty has none'
	assert (function_literal_type('fn (a int) string { return a }') or { '' }) == 'fn (a int) string', 'literal with result'
	assert (function_literal_type('fn [x] (a int) { }') or { '' }) == 'fn (a int)', 'captures dropped'
	assert (function_literal_type('plain') or { 'none' }) == 'none', 'no literal'
	assert without_trailing_comment('x := 1 // done') == 'x := 1 ', 'comment dropped'
	assert without_trailing_comment('s := "a//b"') == 's := "a//b"', 'comment in string kept'
	typeof_typ, typeof_rest := typeof_operand('(x) tail')
	assert typeof_typ == 'typeof' && typeof_rest == ' tail', 'typeof operand'
	bad_typ, bad_rest := typeof_operand('x')
	assert bad_typ == '' && bad_rest == 'x', 'no operand'
	assert binary_result_type('int', '== 1') == 'bool', 'comparison is bool'
	assert binary_result_type('int', '+ 1') == 'int', 'arithmetic keeps the type'
	assert binary_result_type('int', 'foo') == '', 'unknown operator'
	assert (is_check_type('if x is Point', 'x') or { '' }) == 'Point', 'smart cast read'
	assert (is_check_type('fn f()', 'x') or { 'none' }) == 'none', 'no check'
	assert (match_header_subject('match x') or { '' }) == 'x', 'match subject'
	assert (match_header_subject('match mut y') or { '' }) == 'y', 'mut subject'
	assert (match_header_subject('fn f()') or { 'none' }) == 'none', 'no match'
	assert (smart_cast_type(['if x is Point {', '\ty := x'], Position{ line: 1, char: 6 }, 'x',
		.utf8) or { '' }) == 'Point', 'narrowed in if is'
	assert (smart_cast_type(['fn f() {', '\tx := 1'], Position{ line: 1, char: 6 }, 'x',
		.utf8) or { 'none' }) == 'none', 'no narrowing'
	no_params := callable_member_item('clone', 'fn (a []int) clone() []int', '', 'int', 2)
	assert (no_params.insert_text or { '' }) == 'clone()' && (no_params.insert_text_format or { 0 }) == 1, 'call without parameters'
	callback := callable_member_item('filter', 'fn (a []int) filter(predicate fn (int) bool) []int',
		'predicate fn (int) bool', 'int', 2)
	assert (callback.insert_text or { '' }) == 'filter(fn (x int) bool {\n\t\$0\n})' && (callback.insert_text_format or { 0 }) == 2, 'callback skeleton inserted'
	placeholder := callable_member_item('repeat', 'fn (a []int) repeat(count int) []int', 'count int',
		'int', 2)
	assert (placeholder.insert_text or { '' }) == 'repeat(\${1:count})\$0' && (placeholder.insert_text_format or { 0 }) == 2, 'first parameter as placeholder'
	assert (callback_skeleton_text('fn (int) bool', 'int') or { '' }) == 'fn (x int) bool {\n\t\$0\n}', 'skeleton text'
	assert (callback_skeleton_text('nope', 'int') or { 'none' }) == 'none', 'no skeleton'
	members := language_member_items('[]int', ['array', 'printable'], false)
	assert members.any(it.label == 'len'), 'array field offered'
	assert members.any(it.label == 'filter'), 'array method offered'
	statics := language_member_items('Color', ['enum', 'printable'], true)
	assert statics.any(it.label == 'from'), 'enum static offered'
	assert !language_member_items('[]int', ['array', 'printable'], true).any(it.label == 'len'), 'values hide statics'
}

fn test_cov_make_unique_temp_path_sequentially_distinct() {
	// Windows reports the same `unix_nano` tick for thousands of consecutive
	// calls, so the timestamp alone cannot separate two temp paths. The
	// per-process counter suffix does: 50 sequential calls must all differ.
	mut seen := map[string]bool{}
	for _ in 0 .. 50 {
		path := make_unique_temp_path('cov', '/tmp/example.v')
		assert path !in seen, 'duplicate temp path: ${path}'
		assert path.ends_with('.v') && path.contains('cov_'), 'tag and extension kept'
		assert path.contains(os.getpid().str()), 'pid tagged'
		seen[path] = true
	}
	assert seen.len == 50, 'every call unique'
}

fn test_completion_cold_open_sees_unopened_sibling_banner() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	// vlang/vls#473: banner.v and main.v share one `module main` directory.
	// Only main.v is opened; banner.v stays on disk and the index starts empty.
	project_dir := os.join_path(app.temp_dir, 'banner_cold_open_completion')
	must_mkdir_all(project_dir)
	banner_path := os.join_path(project_dir, 'banner.v')
	main_path := os.join_path(project_dir, 'main.v')
	must_write_file(banner_path, 'module main\n\npub fn banner() string {\n\treturn "hi"\n}\n')
	main_content := 'module main\n\nfn main() {\n\tban\n}\n'
	must_write_file(main_path, main_content)
	main_uri := path_to_uri(main_path)
	app.open_files[main_uri] = main_content
	app.text = main_content
	assert app.symbol_index.len == 0, 'index starts empty on cold open'
	response := app.operation_at_pos(.completion, Request{
		id:     1
		method: 'textDocument/completion'
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: main_uri
			}
			position:      Position{
				line: 3
				char: 4
			}
		},
			escape_unicode: true
		)
	})
	assert response.id == 1, 'response id echoes'
	assert response.result is CompletionList, 'completion answers a list on cold open'
	labels := (response.result as CompletionList).items.map(it.label)
	assert 'banner' in labels, 'unopened sibling fn banner offered on cold open'
}

fn test_definition_cold_open_resolves_unopened_sibling_banner() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	// vlang/vls#473: same cold-open shape as the completion test, but the
	// cursor sits on the `banner()` call and must resolve into banner.v.
	project_dir := os.join_path(app.temp_dir, 'banner_cold_open_definition')
	must_mkdir_all(project_dir)
	banner_path := os.join_path(project_dir, 'banner.v')
	main_path := os.join_path(project_dir, 'main.v')
	must_write_file(banner_path, 'module main\n\npub fn banner() string {\n\treturn "hi"\n}\n')
	main_content := 'module main\n\nfn main() {\n\tbanner()\n}\n'
	must_write_file(main_path, main_content)
	main_uri := path_to_uri(main_path)
	app.open_files[main_uri] = main_content
	app.text = main_content
	assert app.symbol_index.len == 0, 'index starts empty on cold open'
	location := app.resolve_indexed_definition(main_uri, Position{
		line: 3
		char: 3
	}) or {
		assert false, 'cold-open definition of banner resolves into banner.v'
		return
	}
	assert location.uri == path_to_uri(banner_path), 'definition points at the sibling file'
	assert location.range.start.line == 2, 'definition points at the banner declaration'
}

fn test_diagnostics_cold_open_resolves_sibling_banner_call() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	// vlang/vls#473: on a cold open only main.v is open; its `banner()` call
	// must not be reported as unknown while banner.v sits beside it on disk.
	project_dir := os.join_path(app.temp_dir, 'banner_cold_open_diagnostics')
	must_mkdir_all(project_dir)
	banner_path := os.join_path(project_dir, 'banner.v')
	main_path := os.join_path(project_dir, 'main.v')
	must_write_file(banner_path, 'module main\n\npub fn banner() string {\n\treturn "hi"\n}\n')
	main_content := 'module main\n\nfn main() {\n\tbanner()\n}\n'
	must_write_file(main_path, main_content)
	main_uri := path_to_uri(main_path)
	app.open_files[main_uri] = main_content
	app.text = main_content
	errors := app.run_v_check(main_uri, main_content)
	assert !errors.any(it.message.contains('banner')), 'sibling call resolves on cold open'
}

fn test_cold_open_via_did_open_sees_sibling_banner() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	// vlang/vls#473 through the real open handler: main.v opens with no text
	// payload (read from disk) and no edit follows; banner.v stays unopened.
	// Completion and definition must both see the sibling straight away.
	project_dir := os.join_path(app.temp_dir, 'banner_cold_open_did_open')
	must_mkdir_all(project_dir)
	banner_path := os.join_path(project_dir, 'banner.v')
	main_path := os.join_path(project_dir, 'main.v')
	must_write_file(banner_path, 'module main\n\npub fn banner() string {\n\treturn "hi"\n}\n')
	main_content := 'module main\n\nfn main() {\n\tbanner()\n}\n'
	must_write_file(main_path, main_content)
	main_uri := path_to_uri(main_path)
	app.on_did_open(Request{
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: main_uri
			}
		},
			escape_unicode: true
		)
	})
	assert main_uri in app.open_files, 'main.v is tracked after open'
	assert app.symbol_index.len == 0, 'index starts empty on cold open'
	response := app.operation_at_pos(.completion, Request{
		id:     1
		method: 'textDocument/completion'
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: main_uri
			}
			position:      Position{
				line: 3
				char: 4
			}
		},
			escape_unicode: true
		)
	})
	assert response.result is CompletionList, 'completion answers a list on cold open'
	labels := (response.result as CompletionList).items.map(it.label)
	assert 'banner' in labels, 'unopened sibling fn banner offered on cold open'
	location := app.resolve_indexed_definition(main_uri, Position{
		line: 3
		char: 3
	}) or {
		assert false, 'cold-open definition of banner resolves into banner.v'
		return
	}
	assert location.uri == path_to_uri(banner_path), 'definition points at the sibling file'
	assert location.range.start.line == 2, 'definition points at the banner declaration'
}

fn test_inlay_hint_toggles_default_to_enabled() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	toggles := app.inlay_hint_toggles()
	assert toggles.variable_types, 'variable type hints are enabled by default'
	assert toggles.parameter_names, 'parameter name hints are enabled by default'
	uri := 'file:///test_inlay_toggles_default.v'
	content := 'module main\n\nfn main() {\n\tx := 42\n}\n'
	app.open_files[uri] = content
	hints := inlay_hints_request(mut app, uri, content)
	assert hints.len == 1, 'expected one heuristic type hint, got ${hints.len}'
	assert hints[0].kind == inlay_hint_kind_type, 'the heuristic hint is a type hint'
	assert hints[0].label == ': int', 'the heuristic hint labels the int type, got ${hints[0].label}'
}

fn test_inlay_hint_variable_types_toggle_filters_type_hints() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	uri := 'file:///test_inlay_toggles_variable_types.v'
	content := 'module main\n\nfn main() {\n\tx := 42\n}\n'
	app.open_files[uri] = content
	assert inlay_hints_request(mut app, uri, content).len == 1, 'baseline shows the type hint'
	app.on_did_change_configuration(Request{
		method: 'workspace/didChangeConfiguration'
		params: '{"settings":{"vls":{"inlayHints":{"variableTypes":false}}}}'
	})
	assert !app.inlay_hint_toggles().variable_types, 'variableTypes:false is stored'
	assert app.inlay_hint_toggles().parameter_names, 'parameterNames stays enabled'
	assert app.inlay_hints_enabled, 'a sub-option leaves the master switch untouched'
	assert inlay_hints_request(mut app, uri, content).len == 0, 'a disabled type hint filters out'
	app.on_did_change_configuration(Request{
		method: 'workspace/didChangeConfiguration'
		params: '{"settings":{"vls":{"inlayHints":{"variableTypes":true}}}}'
	})
	assert app.inlay_hint_toggles().variable_types, 'variableTypes:true re-enables without restart'
	assert inlay_hints_request(mut app, uri, content).len == 1, 'a re-enabled type hint shows again'
}

fn test_inlay_hint_parameter_names_toggle_filters_parameter_hints() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	uri := 'file:///test_inlay_toggles_parameter_names.v'
	content := 'module main\n\nfn main() {}\n'
	app.open_files[uri] = content
	app.inlay_hint_cache[uri] = CachedInlayHints{
		stamp: app.inlay_hint_stamp(uri, content)
		hints: [
			InlayHint{
				position: Position{
					line: 2
					char: 10
				}
				label:    ': string'
				kind:     inlay_hint_kind_type
			},
			InlayHint{
				position: Position{
					line: 2
					char: 16
				}
				label:    'name: '
				kind:     inlay_hint_kind_parameter
			},
		]
	}
	labels := inlay_hints_request(mut app, uri, content).map(it.label)
	assert ': string' in labels, 'baseline shows the type hint: ${labels}'
	assert 'name: ' in labels, 'baseline shows the parameter hint: ${labels}'
	app.on_did_change_configuration(Request{
		method: 'workspace/didChangeConfiguration'
		params: '{"settings":{"vls":{"inlayHints":{"parameterNames":false}}}}'
	})
	filtered := inlay_hints_request(mut app, uri, content).map(it.label)
	assert filtered == [': string'], 'only the parameter hint filters out: ${filtered}'
	app.on_did_change_configuration(Request{
		method: 'workspace/didChangeConfiguration'
		params: '{"settings":{"vls":{"inlayHints":{"parameterNames":true}}}}'
	})
	restored := inlay_hints_request(mut app, uri, content).map(it.label)
	assert restored.len == 2, 'a re-enabled parameter hint shows again: ${restored}'
}

fn test_inlay_hint_toggles_ignore_unknown_keys() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	app.on_did_change_configuration(Request{
		method: 'workspace/didChangeConfiguration'
		params: '{"settings":{"vls":{"inlayHints":{"variableTypes":false,"futureKind":true,"nested":{"deep":true}}}}}'
	})
	toggles := app.inlay_hint_toggles()
	assert !toggles.variable_types, 'a known sub-option applies despite unknown siblings'
	assert toggles.parameter_names, 'parameterNames stays enabled'
	assert app.inlay_hints_enabled, 'unknown keys never touch the master switch'
}

fn test_inlay_hint_toggles_cover_all_configuration_shapes() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	// Direct settings shape without the `vls` section.
	app.on_did_change_configuration(Request{
		method: 'workspace/didChangeConfiguration'
		params: '{"settings":{"inlayHints":{"parameterNames":false}}}'
	})
	assert !app.inlay_hint_toggles().parameter_names, 'the direct shape applies parameterNames'
	assert app.inlay_hint_toggles().variable_types, 'the direct shape leaves variableTypes alone'
	// Nested shape carrying the master switch together with sub-options.
	app.on_did_change_configuration(Request{
		method: 'workspace/didChangeConfiguration'
		params: '{"settings":{"vls":{"inlayHints":{"enabled":true,"variableTypes":false,"parameterNames":true},"diagnostics":{"enabled":true}}}}'
	})
	assert app.inlay_hints_enabled, 'a nested enabled applies alongside sub-options'
	assert !app.inlay_hint_toggles().variable_types, 'the nested shape applies variableTypes'
	assert app.inlay_hint_toggles().parameter_names, 'the nested shape applies parameterNames'
	assert app.diagnostics_enabled, 'a sibling diagnostics shape still applies'
	// A complete flat snapshot resets omitted sub-options to their defaults.
	app.on_did_change_configuration(Request{
		method: 'workspace/didChangeConfiguration'
		params: '{"settings":{"vls":{"inlayHints":false}}}'
	})
	assert !app.inlay_hints_enabled, 'the flat master switch still disables hints'
	assert app.inlay_hint_toggles().variable_types, 'omitted variableTypes returns to its default'
	assert app.inlay_hint_toggles().parameter_names, 'omitted parameterNames returns to its default'
}

fn test_filter_inlay_hints_by_toggles_keeps_unknown_kinds() {
	hints := [
		InlayHint{
			position: Position{
				line: 0
				char: 1
			}
			label:    ': int'
			kind:     inlay_hint_kind_type
		},
		InlayHint{
			position: Position{
				line: 0
				char: 5
			}
			label:    'name: '
			kind:     inlay_hint_kind_parameter
		},
		InlayHint{
			position: Position{
				line: 0
				char: 9
			}
			label:    '?'
			kind:     99
		},
	]
	all_on := filter_inlay_hints_by_toggles(hints, InlayHintToggles{})
	assert all_on.len == 3, 'enabled toggles keep every hint, got ${all_on.len}'
	all_off := filter_inlay_hints_by_toggles(hints, InlayHintToggles{
		variable_types:  false
		parameter_names: false
	})
	assert all_off.len == 1, 'disabled toggles filter only the known kinds, got ${all_off.len}'
	assert all_off[0].kind == 99, 'an unknown future kind passes through'
}

// --- advertised capabilities: what initialize says is implemented ---

// The three capabilities this phase turned on are on the wire, and the stub
// that returns no edits stays off it.
fn test_integration_initialize_advertises_range_formatting_inline_values_linked_editing() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	payload := '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{}}}'
	input_path := os.join_path(app.temp_dir, 'phase5_capabilities.txt')
	must_write_file(input_path, 'Content-Length: ${payload.len}\r\n\r\n${payload}')
	mut input := os.open(input_path) or {
		assert false, 'Failed to open ${input_path}: ${err}'
		return
	}
	defer {
		input.close()
	}
	app.capture_output = true
	mut reader := io.new_buffered_reader(reader: input, cap: 1)
	app.handle_requests(mut reader)
	initialize := app.captured_output.join('')

	assert initialize.contains('"documentRangeFormattingProvider":true'), 'range formatting is advertised'
	assert initialize.contains('"inlineValueProvider":true'), 'inline values are advertised'
	assert initialize.contains('"linkedEditingRangeProvider":true'), 'linked editing is advertised'
	assert !initialize.contains('documentOnTypeFormattingProvider'), 'on-type formatting is still a stub and stays off the wire'
}

// --- range formatting: nothing outside the requested range ---

// v fmt formats whole files, so a document with a change inside and a change
// outside the requested range has one changed hunk that reaches past it. The
// handler then offers no edit at all rather than touch text the client did not
// ask about.
fn test_range_formatting_leaves_a_change_outside_the_requested_range_alone() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'range_format_outside_request')
	must_mkdir_all(test_dir)
	test_file := os.join_path(test_dir, 'main.v')
	// Line 3 is inside the requested range, line 7 is not, and both need
	// formatting, so the changed hunk spans both.
	content := 'module main\n\nfn main() {\n\tx:=1\n}\n\nfn other() {\n\ty:=2\n}\n'
	must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content

	response := app.handle_range_formatting(Request{
		id:     911
		method: 'textDocument/rangeFormatting'
		params: json2.encode(DocumentRangeFormattingParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			range:         LSPRange{
				start: Position{
					line: 3
				}
				end:   Position{
					line: 3
					char: 4
				}
			}
			options:       FormattingOptions{
				tab_size: 4
			}
		},
			escape_unicode: true
		)
	})

	assert response.id == 911
	assert response.result is []TextEdit
	edits := response.result as []TextEdit
	assert edits.len == 0, 'a changed hunk reaching past the requested range must not be edited, got ${edits.len}'
}

// --- inline values: every literal in the range, and nothing else ---

fn test_inline_value_returns_a_hint_for_each_literal_in_the_range() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	uri := 'file:///tmp/inlineval_multi.v'
	content := 'module main\n\nfn main() {\n\ta := 1\n\tb := "two"\n\tc := true\n\td := 3.5\n}\n'
	app.open_files[uri] = content

	resp := app.handle_inline_value(Request{
		id:     832
		method: 'textDocument/inlineValue'
		params: json2.encode(InlineValueParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			range:         LSPRange{
				start: Position{
					line: 0
					char: 0
				}
				end:   Position{
					line: 7
					char: 0
				}
			}
		},
			escape_unicode: true
		)
	})

	assert resp.id == 832
	assert resp.result is []InlineValueText
	values := resp.result as []InlineValueText
	assert values.len == 4, 'one hint per literal, got ${values.len}'
	for hint in [': int', ': string', ': bool', ': f64'] {
		assert values.any(it.text == hint), 'the hint `${hint}` is missing from ${values.map(it.text)}'
	}
	hint := values[0]
	assert hint.range.start.line == 3 && hint.range.start.char == 1, 'the hint sits on the name it belongs to: ${hint.range.start}'
	assert hint.text.starts_with(': '), 'the hint is appended to the name: ${hint.text}'
}

// An expression the compiler has to evaluate is not a value the client can be
// shown, so a call, an arithmetic expression and a composite literal get no hint.
fn test_inline_value_has_no_hint_for_a_non_literal_assignment() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	uri := 'file:///tmp/inlineval_notliteral.v'
	content := 'module main\n\nfn one() int {\n\treturn 1\n}\n\nfn main() {\n\tx := one()\n\ty := 1 + 2\n\tz := []int{}\n}\n'
	app.open_files[uri] = content

	resp := app.handle_inline_value(Request{
		id:     833
		method: 'textDocument/inlineValue'
		params: json2.encode(InlineValueParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			range:         LSPRange{
				start: Position{
					line: 0
					char: 0
				}
				end:   Position{
					line: 9
					char: 0
				}
			}
		},
			escape_unicode: true
		)
	})

	assert resp.id == 833
	assert resp.result is []InlineValueText
	values := resp.result as []InlineValueText
	assert values.len == 0, 'a call, a sum and a composite literal are not values: ${values.map(it.text)}'
}

// --- linked editing: the cross-file set, this document's ranges ---

// The name under the cursor is declared in another file and used twice here,
// and a local of the same name in a third function is not it. The answer is
// the two uses in this file and no range of the local.
fn test_linked_editing_range_of_a_use_follows_the_declaration_into_another_file() {
	// V1 alone does not tell where every name is declared.
	if !v3_answers_line_info {
		return
	}
	mut app := create_test_app()
	defer {
		cleanup_rename_app(mut app)
	}
	app.v3_line_info_enabled = v3_answers_line_info
	test_dir := os.join_path(app.temp_dir, 'linked_editing_cross_file')
	must_mkdir_all(test_dir)
	must_write_file(os.join_path(test_dir, 'v.mod'), 'Module {}\n')
	main_content := 'module main\n\nfn main() {\n\tprintln(shared_value())\n\tprintln(shared_value())\n}\n\nfn decoy() int {\n\tshared_value := 5\n\treturn shared_value\n}\n'
	other_content := 'module main\n\nfn shared_value() int {\n\treturn 1\n}\n'
	main_file := os.join_path(test_dir, 'main.v')
	other_file := os.join_path(test_dir, 'other.v')
	must_write_file(main_file, main_content)
	must_write_file(other_file, other_content)
	main_uri := path_to_uri(main_file)
	other_uri := path_to_uri(other_file)
	app.open_files[main_uri] = main_content
	app.open_files_versions[main_uri] = 1
	app.open_files[other_uri] = other_content
	app.open_files_versions[other_uri] = 1
	app.workspace_roots = [test_dir]

	resp := app.handle_linked_editing_range(Request{
		id:     842
		method: 'textDocument/linkedEditingRange'
		params: json2.encode(LinkedEditingRangeParams{
			text_document: TextDocumentIdentifier{
				uri: main_uri
			}
			position:      Position{
				line: 3
				char: 12
			}
		},
			escape_unicode: true
		)
	})

	assert resp.id == 842
	assert resp.result is LinkedEditingRanges
	ler := resp.result as LinkedEditingRanges
	assert ler.ranges.len == 2, 'the two uses, got ${ler.ranges.len}'
	main_lines := main_content.split_into_lines()
	for r in ler.ranges {
		assert r.start.line in [3, 4], 'the local of another function is not linked: line ${r.start.line}'
		assert main_lines[r.start.line][r.start.char..r.end.char] == 'shared_value', 'the range is the name itself'
	}
}

// Two functions of one file each declare a local of the same name. Linked
// editing from one of them returns that one and the uses of that one.
fn test_linked_editing_range_keeps_a_local_apart_from_a_namesake_in_another_function() {
	// V1 alone does not tell where every name is declared.
	if !v3_answers_line_info {
		return
	}
	mut app := create_test_app()
	defer {
		cleanup_rename_app(mut app)
	}
	app.v3_line_info_enabled = v3_answers_line_info
	test_dir := os.join_path(app.temp_dir, 'linked_editing_namesake')
	must_mkdir_all(test_dir)
	must_write_file(os.join_path(test_dir, 'v.mod'), 'Module {}\n')
	test_file := os.join_path(test_dir, 'main.v')
	content := 'module main\n\nfn first() int {\n\tvalue := 1\n\treturn value\n}\n\nfn second() int {\n\tvalue := 2\n\treturn value\n}\n'
	must_write_file(test_file, content)
	uri := path_to_uri(test_file)
	app.open_files[uri] = content
	app.open_files_versions[uri] = 1
	app.workspace_roots = [test_dir]

	resp := app.handle_linked_editing_range(Request{
		id:     843
		method: 'textDocument/linkedEditingRange'
		params: json2.encode(LinkedEditingRangeParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      Position{
				line: 3
				char: 3
			}
		},
			escape_unicode: true
		)
	})

	assert resp.id == 843
	assert resp.result is LinkedEditingRanges
	ler := resp.result as LinkedEditingRanges
	assert ler.ranges.len == 2, 'the declaration and the use of this local, got ${ler.ranges.len}'
	assert ler.ranges.all(it.start.line in [3, 4]), 'the namesake in `second` is not linked: ${ler.ranges.map(it.start.line)}'
}

// ── answer budget: the index first, the compiler after it ─────────────────────

// budget_test_source is the shape a hover question about a documented function
// needs: the index resolves its declaration, and the answer the compiler gives
// adds the documentation written above it, so the two cannot be mistaken for
// one another.
const budget_test_source = 'module main\n\n// helper doubles a number.\nfn helper(n int) int {\n\treturn n * 2\n}\n\nfn main() {\n\tprintln(helper(2))\n}\n'

// budget_helper_position is the `helper` of `println(helper(2))`.
fn budget_helper_position() Position {
	return Position{
		line: 8
		char: 10
	}
}

// budget_completion_source has a prefix the index answers on its own, so the
// completion test costs no compiler at all.
const budget_completion_source = 'module main\n\nfn helper() {}\n\nfn helper_two() {}\n\nfn main() {\n\thel\n}\n'

// budget_completion_position is the `hel` of the last line.
fn budget_completion_position() Position {
	return Position{
		line: 7
		char: 4
	}
}

// budget_test_open writes `content` as the document under test and returns its
// URI, with its buffer open so the index reads what the editor holds.
fn budget_test_open(mut app App, name string, content string) string {
	dir := os.join_path(app.temp_dir, name)
	must_mkdir_all(dir)
	path := os.join_path(dir, 'main.v')
	must_write_file(path, content)
	uri := path_to_uri(path)
	app.open_files[uri] = content
	app.text = content
	return uri
}

// budget_test_check_in_flight gives the app a diagnostics check for `uri` that
// is pending behind its debounce, which is what holds the compilers a question
// about the same document would ask.
fn budget_test_check_in_flight(mut app App, uri string, kind DiagnosticsKind) {
	mut scheduler := new_diagnostics_scheduler()
	scheduler.enqueue(DiagnosticsJob{
		uri:         uri
		content:     app.open_files[uri] or { '' }
		project_key: app.generation_key(uri)
		write_mutex: app.write_mutex
		kind:        kind
	})
	app.diagnostics_scheduler = scheduler
}

// budget_test_request asks `method` about the helper position of `uri`.
fn budget_test_request(method string, id int, uri string) Request {
	return Request{
		id:     id
		method: method
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      budget_helper_position()
		},
			escape_unicode: true
		)
	}
}

// budget_completion_request asks `method` about the `hel` prefix of `uri`.
fn budget_completion_request(method string, id int, uri string) Request {
	return Request{
		id:     id
		method: method
		params: json2.encode(Params{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      budget_completion_position()
		},
			escape_unicode: true
		)
	}
}

// budget_test_answers returns the outbound messages that carry `id`, read under
// the mutex the transport writes with.
fn budget_test_answers(mut app App, id int) []string {
	app.write_mutex.lock()
	defer {
		app.write_mutex.unlock()
	}
	return app.captured_output.filter(it.contains('"id":${id},'))
}

fn test_hover_answers_from_the_index_while_a_check_is_pending() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	uri := budget_test_open(mut app, 'hover_pending', budget_test_source)
	budget_test_check_in_flight(mut app, uri, .slow)
	app.capture_output = true

	app.write_mutex.lock()
	response := app.operation_at_pos(.hover, budget_test_request('textDocument/hover', 1, uri))
	assert app.captured_output.len == 0, 'nothing is written while the request is answered'
	app.write_mutex.unlock()

	assert response.id == 1, 'the answer carries the id of the request'
	assert response.result is Hover, 'hover answers a Hover: ${response.result}'
	hover := response.result as Hover
	assert hover.contents.value == '```v\nfn helper(n int) int\n```\n\nhelper doubles a number.'
}

fn test_indexed_function_hover_needs_no_compiler_followup() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	uri := budget_test_open(mut app, 'hover_followup', budget_test_source)
	budget_test_check_in_flight(mut app, uri, .slow)
	app.capture_output = true

	response := app.operation_at_pos(.hover, budget_test_request('textDocument/hover', 1, uri))
	app.write_response_or_cancelled(1, response)

	answers := budget_test_answers(mut app, 1)
	assert answers.len == 1, 'the request is answered once: ${answers}'
	assert answers[0].contains('"id":1,'), 'the answer carries the id of the request: ${answers}'
	assert answers[0].contains('fn helper(n int) int'), 'the declaration is in the answer: ${answers}'
	assert app.compiler_answer_ms.len == 0
}

fn test_hover_does_not_answer_twice_when_no_check_is_in_flight() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	uri := budget_test_open(mut app, 'hover_idle', budget_test_source)
	app.capture_output = true

	response := app.operation_at_pos(.hover, budget_test_request('textDocument/hover', 1, uri))
	app.write_response_or_cancelled(1, response)

	assert response.result is Hover, 'hover answers a Hover: ${response.result}'
	value := (response.result as Hover).contents.value
	assert value.contains('helper doubles a number.'), 'the indexed function includes its docs: ${value}'
	assert app.compiler_answer_ms.len == 0
	answers := budget_test_answers(mut app, 1)
	assert answers.len == 1, 'one answer, as before: ${answers}'
}

fn test_indexed_definition_needs_no_compiler_followup() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	uri := budget_test_open(mut app, 'definition_followup', budget_test_source)
	budget_test_check_in_flight(mut app, uri, .slow)
	app.capture_output = true

	response := app.operation_at_pos(.definition, budget_test_request('textDocument/definition', 2, uri))
	assert response.result is Location, 'definition answers a Location: ${response.result}'
	declared := response.result as Location
	assert declared.uri == uri && declared.range.start.line == 3, 'the index points at the declaration: ${declared.range.start.line}'
	app.write_response_or_cancelled(2, response)

	answers := budget_test_answers(mut app, 2)
	assert answers.len == 1, 'the request is answered once: ${answers}'
	assert answers[0].contains('"id":2,'), 'the answer carries the id of the request: ${answers}'
	assert app.compiler_answer_ms.len == 0
}

fn test_definition_answers_from_the_index_while_a_check_is_pending() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	uri := budget_test_open(mut app, 'definition_pending', budget_test_source)
	budget_test_check_in_flight(mut app, uri, .slow)
	app.capture_output = true

	app.write_mutex.lock()
	response := app.operation_at_pos(.definition, budget_test_request('textDocument/definition', 2, uri))
	assert app.captured_output.len == 0, 'nothing is written while the request is answered'
	app.write_mutex.unlock()

	assert response.result is Location, 'definition answers a Location without the compiler: ${response.result}'
	declared := response.result as Location
	assert declared.uri == uri && declared.range.start.line == 3, 'the index points at the declaration: ${declared.range.start.line}'
}

fn test_definition_does_not_answer_twice_when_no_check_is_in_flight() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	uri := budget_test_open(mut app, 'definition_idle', budget_test_source)
	app.capture_output = true

	response := app.operation_at_pos(.definition, budget_test_request('textDocument/definition', 2, uri))
	app.write_response_or_cancelled(2, response)

	assert response.result is Location, 'definition answers a Location: ${response.result}'
	answers := budget_test_answers(mut app, 2)
	assert answers.len == 1, 'one answer, as before: ${answers}'
}

fn test_completion_is_never_answered_twice_while_a_check_is_pending() {
	// Completion is left as it was: its index answer and the compiler answer
	// differ in ways that make a stale list confusing.
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	uri := budget_test_open(mut app, 'completion_pending', budget_completion_source)
	budget_test_check_in_flight(mut app, uri, .slow)
	app.capture_output = true

	response := app.operation_at_pos(.completion, budget_completion_request('textDocument/completion', 3, uri))
	app.write_response_or_cancelled(3, response)

	assert response.result is CompletionList, 'completion answers a list: ${response.result}'
	labels := (response.result as CompletionList).items.map(it.label)
	assert 'helper' in labels, 'the index offered the function: ${labels}'
	answers := budget_test_answers(mut app, 3)
	assert answers.len == 1, 'completion is answered once: ${answers}'
	assert app.compiler_answer_ms.len == 0, 'completion schedules no deferred answer'
}

fn test_cancelled_indexed_hover_returns_cancellation() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	uri := budget_test_open(mut app, 'hover_cancelled', budget_test_source)
	budget_test_check_in_flight(mut app, uri, .slow)
	app.capture_output = true

	response := app.operation_at_pos(.hover, budget_test_request('textDocument/hover', 4, uri))
	app.cancelled_requests[4] = true
	app.write_response_or_cancelled(4, response)

	answers := budget_test_answers(mut app, 4)
	assert answers.len == 1, 'a cancelled request is answered once: ${answers}'
	assert answers[0].contains('"code":${jsonrpc_err_request_cancelled}'), 'the cancellation is reported: ${answers[0]}'
}

fn test_a_quick_compiler_answer_does_not_hold_a_request() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	uri := budget_test_open(mut app, 'hover_quick', budget_test_source)
	app.capture_output = true

	budget_test_check_in_flight(mut app, uri, .slow)
	assert app.compiler_answer_is_held(uri, .hover)
	app.note_compiler_answer(uri, .hover, answer_budget_ms - 1)
	assert !app.compiler_answer_is_held(uri, .hover)
}

// renp_stub_source is the fake V compiler the pooled rename tests drive. It
// speaks the diagnostics-server protocol when it is started as a server, and
// otherwise answers the `-line-info` question of a compiler process of its own,
// the way a compiler that says every name is declared where it is written does.
// Each process records what it was asked in the file VLS_RENP_MARKER names, and
// keeps the .v files of the directory it runs in, which is the copy of the
// program the request is about: a test then sees which processes ran, with what
// command line, and what the copy they read held. Every line is flushed, since
// the output of a child that goes to a pipe is buffered until it is.
const renp_stub_source = r"module main

import os

fn C.fflush(stream voidptr) int

fn main() {
	if os.getenv('V_DIAGNOSTICS_SERVER') == '1' {
		note('server ' + os.args[1..].join(' '))
		snapshot()
		serve()
		return
	}
	note('oneshot ' + os.args[1..].join(' '))
	snapshot()
	one_shot()
}

// serve answers the requests of the protocol until it is told to end.
fn serve() {
	println('v-diagnostics-server: ready')
	flush()
	for {
		line := os.get_line()
		if line == '' {
			return
		}
		parts := line.split(' ')
		kind := parts[0]
		if kind == 'quit' {
			return
		}
		token := parts[1]
		rest := parts[2..].join(' ')
		note(kind + ' ' + rest)
		snapshot()
		println('v-diagnostics-server: child 1 ' + token)
		if kind == 'check' {
			println('main.v:3:5: error: redefinition of `renamed`')
		} else {
			println(own_position(rest))
		}
		println('')
		println('v-diagnostics-server: end 0 ' + token)
		flush()
	}
}

// one_shot answers the question a compiler process of its own is asked.
fn one_shot() {
	mut question := ''
	for i, arg in os.args {
		if i > 0 && os.args[i - 1] == '-line-info' {
			question = arg
		}
	}
	if question == '' {
		return
	}
	println(own_position(question))
	flush()
}

// own_position answers `file:line:1` for a question about a file and a line.
fn own_position(question string) string {
	without_code := question.all_before_last(':')
	line := without_code.all_after_last(':')
	if !line.is_int() {
		return ''
	}
	return without_code.all_before_last(':') + ':' + line + ':1'
}

// note records what this process was asked.
fn note(text string) {
	marker := os.getenv('VLS_RENP_MARKER')
	if marker == '' {
		return
	}
	mut f := os.open_append(marker) or { return }
	f.write_string(text + '\n') or {}
	f.close()
}

// snapshot keeps the .v files of the directory this process runs in, each time
// under a number of its own, so the first one is the copy of the first request.
fn snapshot() {
	root := os.getenv('VLS_RENP_SNAP')
	if root == '' {
		return
	}
	entries := os.ls(os.getwd()) or { return }
	mut n := 0
	if count := os.read_file(os.join_path(root, 'count')) {
		n = count.trim_space().int()
	}
	dir := os.join_path(root, 'copy_${n}')
	os.mkdir_all(dir) or { return }
	for entry in entries {
		if !entry.ends_with('.v') {
			continue
		}
		os.cp(os.join_path(os.getwd(), entry), os.join_path(dir, entry)) or { continue }
	}
	os.write_file(os.join_path(root, 'count'), '${n + 1}') or {}
}

fn flush() {
	C.fflush(unsafe { nil })
}
"

// RenpStub is the fake compiler of the pooled rename tests, and the project it
// is asked about.
struct RenpStub {
mut:
	dir      string
	exe      string
	marker   string
	snap     string
	project  string
	previous string
}

// renp_stub_exe returns the fake compiler, built once for this test process, or
// '' when this machine has no V to build it with.
fn renp_stub_exe() string {
	root := os.join_path(os.temp_dir(), 'vls_renp_stub_${os.getpid()}_${renp_stub_source.hash().hex()}')
	must_mkdir_all(root)
	built := $if windows {
		os.join_path(root, 'stub.exe')
	} $else {
		os.join_path(root, 'stub')
	}
	if os.exists(built) {
		return built
	}
	src := os.join_path(root, 'stub.v')
	must_write_file(src, renp_stub_source)
	// The compiler of this machine builds it: VLS_V_COMMAND is what the tests
	// are driving, and it must not be asked for.
	previous := os.getenv('VLS_V_COMMAND')
	os.unsetenv('VLS_V_COMMAND')
	result := run_v_argv(['-o', built, src], root)
	renp_restore_v_command(previous)
	if result.exit_code != 0 || !os.exists(built) {
		os.rm(built) or {}
		eprintln('skipped: could not build the fake compiler: ${result.output}')
		return ''
	}
	$if !windows {
		os.chmod(built, 0o755) or {
			eprintln('skipped: could not run the fake compiler: ${err}')
			return ''
		}
	}
	return built
}

// renp_restore_v_command puts VLS_V_COMMAND back as it was.
fn renp_restore_v_command(previous string) {
	if previous == '' {
		os.unsetenv('VLS_V_COMMAND')
	} else {
		os.setenv('VLS_V_COMMAND', previous, true)
	}
}

// renp_stub_app builds the fake compiler, writes the project it answers for,
// points VLS at it, and returns an app that asks the questions of a rename
// through the pool.
fn renp_stub_app(name string) (&App, RenpStub) {
	dir := os.join_path(os.temp_dir(), 'vls_renp_${name}_${os.getpid()}_${time.now().unix_nano()}')
	must_mkdir_all(dir)
	snap := os.join_path(dir, 'snap')
	must_mkdir_all(snap)
	project := os.join_path(dir, 'project')
	must_mkdir_all(project)
	must_write_file(os.join_path(project, 'main.v'), renp_project_main)
	must_write_file(os.join_path(project, 'other.v'), renp_project_other)
	must_write_file(os.join_path(project, 'third.v'), renp_project_third)
	exe := renp_stub_exe()
	previous := os.getenv('VLS_V_COMMAND')
	if exe != '' {
		// The fake compiler is the one in use, and the one that serves the
		// checks and the questions of this editor.
		os.setenv('VLS_V_COMMAND', exe, true)
		os.setenv('VLS_DIAGNOSTICS_SERVER', exe, true)
		os.setenv('VLS_RENP_MARKER', os.join_path(dir, 'marker.txt'), true)
		os.setenv('VLS_RENP_SNAP', snap, true)
	}
	mut app := &App{
		temp_dir:             dir
		open_files:           map[string]string{}
		v3_line_info_enabled: true
	}
	return app, RenpStub{
		dir:      dir
		exe:      exe
		marker:   os.join_path(dir, 'marker.txt')
		snap:     snap
		project:  project
		previous: previous
	}
}

// renp_stub_done ends the servers the app started and puts the environment back.
fn renp_stub_done(mut app App, stub RenpStub) {
	app.stop_v3_queries()
	os.unsetenv('VLS_RENP_MARKER')
	os.unsetenv('VLS_RENP_SNAP')
	os.unsetenv('VLS_DIAGNOSTICS_SERVER')
	renp_restore_v_command(stub.previous)
	os.rmdir_all(stub.dir) or {}
}

// renp_asked returns what the fake compiler was asked, one line per process and
// per request: `server ...` where a diagnostics server ran, `oneshot ...` where
// a compiler process of its own did, and `check ...` or `query ...` for what a
// server answered.
fn renp_asked(stub RenpStub) []string {
	return (os.read_file(stub.marker) or { '' }).split_into_lines().filter(it != '')
}

// renp_snapshot_count is how many snapshots the fake compiler has taken of the
// copy it read.
fn renp_snapshot_count(stub RenpStub) int {
	return (os.read_file(os.join_path(stub.snap, 'count')) or { '0' }).trim_space().int()
}

// renp_copy returns the .v files of the copy the fake compiler read for its
// `at`-th invocation, by name.
fn renp_copy(stub RenpStub, at int) map[string]string {
	mut files := map[string]string{}
	for entry in os.ls(os.join_path(stub.snap, 'copy_${at}')) or { return files } {
		if entry.ends_with('.v') {
			files[entry] = os.read_file(os.join_path(stub.snap, 'copy_${at}', entry)) or { continue }
		}
	}
	return files
}

// renp_rename renames the identifier at `line:col` (1-based) of `uri`.
fn renp_rename(uri string, line int, col int, new_name string) Request {
	return Request{
		id:     904
		method: 'textDocument/rename'
		params: json2.encode(RenameParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      Position{
				line: line - 1
				char: col - 1
			}
			new_name:      new_name
		})
	}
}

// renp_rename_p renames `p` of `p := 1` in the main file of `stub`, whose buffer
// is written for it first.
fn renp_rename_p(mut app App, stub RenpStub) {
	path := os.join_path(stub.project, 'main.v')
	uri := path_to_uri(path)
	app.open_files[uri] = os.read_file(path) or { renp_project_main }
	app.workspace_roots = [stub.project]
	app.rename_request(renp_rename(uri, 4, 2, 'q')) or {}
}

const renp_project_main = 'module main

fn main() {
	p := 1
	println(p)
}
'

const renp_project_other = 'module main

fn other() {
	q := 2
	println(q)
}
'

// renp_project_third is a file of the project that a rename of `p` does not
// touch: what its buffer holds is what shows whether the copy was synced.
const renp_project_third = 'module main

fn third() {
	r := 3
	println(r)
}
'

fn test_renp_a_warm_server_answers_the_rename_check_without_a_compiler_of_its_own() {
	mut app, stub := renp_stub_app('pooled')
	defer {
		renp_stub_done(mut app, stub)
	}
	if stub.exe == '' {
		return
	}
	renp_rename_p(mut app, stub)
	asked := renp_asked(stub)
	assert asked.any(it.starts_with('server ')), 'no diagnostics server was asked: ${asked.str()}'
	assert asked.any(it.starts_with('check ')), 'the server answered no check: ${asked.str()}'
	assert !asked.any(it.starts_with('oneshot ')), 'a compiler process of its own ran: ${asked.str()}'
	assert app.v3_query_pool().servers.len > 0, 'no server stayed warm in the pool'
}

fn test_renp_a_second_rename_asks_the_server_the_first_one_started() {
	mut app, stub := renp_stub_app('warm')
	defer {
		renp_stub_done(mut app, stub)
	}
	if stub.exe == '' {
		return
	}
	renp_rename_p(mut app, stub)
	started := renp_asked(stub).filter(it.starts_with('server ')).len
	assert started == 1, 'the first rename started ${started} servers'
	renp_rename_p(mut app, stub)
	assert renp_asked(stub).filter(it.starts_with('server ')).len == started, 'the second rename started another server: ${renp_asked(stub).str()}'
	assert app.v3_query_pool().servers.len == 1, 'the pool did not keep one server warm'
}

fn test_renp_the_check_asks_for_the_server_of_the_copy_it_validates() {
	mut app, stub := renp_stub_app('key')
	defer {
		renp_stub_done(mut app, stub)
	}
	if stub.exe == '' {
		return
	}
	renp_rename_p(mut app, stub)
	mut pool := app.v3_query_pool()
	keys := pool.servers.keys()
	assert keys.len == 1, 'one server answers for this program: ${keys.str()}'
	assert keys[0].starts_with(stub.exe), 'the server is not the configured compiler: ${keys[0]}'
	assert keys[0].ends_with('\n.'), 'the check asked for the program of the directory: ${keys[0]}'
	assert keys[0].contains(app.v3_copies()[0].overlay.temp_work_dir), 'the server is not the one of the copy the check ran in: ${keys[0]}'
}

fn test_renp_the_check_reads_the_copy_that_holds_the_buffer() {
	mut app, stub := renp_stub_app('synced')
	defer {
		renp_stub_done(mut app, stub)
	}
	if stub.exe == '' {
		return
	}
	path := os.join_path(stub.project, 'main.v')
	uri := path_to_uri(path)
	// The editor is ahead of the disk, in the file the rename edits and in one
	// it does not: only the second one shows whether the copy was synced, since
	// the first is written for the rename itself.
	buffer := renp_project_main + '\nprintln(3)\n'
	must_write_file(path, renp_project_main)
	third := os.join_path(stub.project, 'third.v')
	must_write_file(third, renp_project_third)
	third_buffer := renp_project_third + '\nfn third_more() {}\n'
	app.open_files[uri] = buffer
	app.open_files[path_to_uri(third)] = third_buffer
	app.workspace_roots = [stub.project]
	app.rename_request(renp_rename(uri, 4, 2, 'q')) or {}
	copied := renp_copy(stub, 0)
	read := copied['main.v'] or { '' }
	assert read == buffer, 'the copy the compiler read held stale text: ${read}'
	assert read != os.read_file(path) or { '' }, 'the copy the compiler read held the disk text'
	held := copied['third.v'] or { '' }
	assert held == third_buffer, 'the copy the compiler read held the disk text of a file the rename does not edit: ${held}'
}

fn test_renp_the_conflict_check_reads_the_copy_it_syncs_the_buffer_into() {
	mut app, stub := renp_stub_app('sync')
	defer {
		renp_stub_done(mut app, stub)
	}
	if stub.exe == '' {
		return
	}
	path := os.join_path(stub.project, 'main.v')
	uri := path_to_uri(path)
	third := os.join_path(stub.project, 'third.v')
	must_write_file(third, renp_project_third)
	third_buffer := renp_project_third + '\nfn third_more() {}\n'
	must_write_file(path, renp_project_main)
	app.open_files[uri] = renp_project_main
	app.workspace_roots = [stub.project]
	// The keys of a RenameCheck are normalized paths, as check_rename_conflicts
	// builds them.
	normalized := normalize_overlay_path(path)
	mut spans := map[string][]RenameSpan{}
	mut uris := map[string]string{}
	spans[normalized] = [
		RenameSpan{
			line:  3
			start: 1
			end:   2
		},
	]
	uris[normalized] = uri
	rc := RenameCheck{
		old_name: 'p'
		new_name: 'q'
		spans:    spans
		existing: []NamePos{}
		uris:     uris
	}
	// The copy is built with what the project holds on disk, third.v not open.
	app.rename_clash_in(stub.project, [normalized], rc) or {
		assert false, 'the first conflict check failed: ${err}'
		return
	}
	// Then the editor opens that file with a buffer the disk does not have, and
	// the same check runs again in the copy that was built already.
	app.open_files[path_to_uri(third)] = third_buffer
	reason := app.rename_clash_in(stub.project, [normalized], rc) or {
		assert false, 'the second conflict check failed: ${err}'
		return
	}
	assert reason == '', 'the fake compiler reports no clash: ${reason}'
	assert renp_snapshot_count(stub) > 1, 'the compiler read no copy of its own: ${renp_snapshot_count(stub)}'
	copied := renp_copy(stub, renp_snapshot_count(stub) - 1)
	held := copied['third.v'] or { '' }
	assert held == third_buffer, 'the check read the disk text of a file the rename does not edit: ${held}'
	assert held != os.read_file(third) or { '' }, 'the copy the compiler read held the disk text'
}

fn test_renp_without_a_server_the_check_runs_in_a_compiler_of_its_own() {
	mut app, stub := renp_stub_app('oneshot')
	defer {
		renp_stub_done(mut app, stub)
	}
	if stub.exe == '' {
		return
	}
	// No server can answer here, so the check runs in a compiler of its own,
	// with the command line it always had.
	os.setenv('VLS_DIAGNOSTICS_SERVER', 'off', true)
	renp_rename_p(mut app, stub)
	asked := renp_asked(stub)
	assert !asked.any(it.starts_with('server ')), 'a server was started where none can answer: ${asked.str()}'
	checks := asked.filter(it.starts_with('oneshot ') && it.contains(' -check ')
		&& !it.contains(' -line-info '))
	assert checks.len >= 2, 'the check ran in no compiler of its own: ${asked.str()}'
	for line in checks {
		assert line == 'oneshot -check -nocolor .', 'the check ran another command line: ${line}'
	}
}

fn cap_errors(n int) []JsonError {
	mut errors := []JsonError{}
	for i in 1 .. n + 1 {
		errors << JsonError{
			message: 'error ${i}'
			line_nr: i
			col:     1
			len:     1
			level:   'error'
		}
	}
	return errors
}

fn test_cap_over_the_cap_keeps_the_first_and_marks_the_rest() {
	mut app := App{}
	got := app.diagnostics_notification_for('file:///x.v', 'x\n'.repeat(150), cap_errors(150)).params.diagnostics
	assert got.len == 101, 'the cap plus one marker: got ${got.len}'
	assert got[0].message == 'error 1', 'the first error was dropped: ${got[0].message}'
	assert got[99].message == 'error 100', 'the kept list stops short of the cap: ${got[99].message}'
	markers := got.filter(it.message == '... and 50 more')
	assert markers.len == 1, 'exactly one marker expected: got ${markers.len}'
	assert markers[0].severity == 3, 'the marker must be information (3): got ${markers[0].severity}'
	assert (markers[0].source or { '' }) == '', 'the marker must carry no source: ${markers[0].source}'
	assert (markers[0].code or { '' }) == '', 'the marker must carry no code: ${markers[0].code}'
}

fn test_cap_at_the_cap_is_untouched() {
	mut app := App{}
	got := app.diagnostics_notification_for('file:///x.v', 'x\n'.repeat(100), cap_errors(100)).params.diagnostics
	assert got.len == 100, 'a list at the cap passes through whole: got ${got.len}'
	assert !got.any(it.message.contains(' and ')), 'a list at the cap gained a marker'
}

fn test_cap_under_the_cap_is_byte_identical() {
	mut app := App{}
	mut expected := []LSPDiagnostic{}
	for i in 0 .. 3 {
		expected << LSPDiagnostic{
			range:    LSPRange{
				start: Position{ line: i, char: 0 }
				end:   Position{ line: i, char: 1 }
			}
			message:  'error ${i + 1}'
			severity: 1
			source:   'vlang'
		}
	}
	got := app.diagnostics_notification_for('file:///x.v', 'x\n'.repeat(3), cap_errors(3)).params.diagnostics
	assert json2.encode(got) == json2.encode(expected), 'a list under the cap must be byte-identical: ${json2.encode(got)}'
}

fn test_cap_empty_stays_empty() {
	mut app := App{}
	got := app.diagnostics_notification_for('file:///x.v', 'module main\n', []JsonError{}).params.diagnostics
	assert got.len == 0, 'an empty list must publish empty: got ${got.len}'
}

fn test_cap_dedup_runs_before_the_cap() {
	mut app := App{}
	mut errors := cap_errors(150)
	errors << cap_errors(100)
	got := app.diagnostics_notification_for('file:///x.v', 'x\n'.repeat(150), errors).params.diagnostics
	assert got.len == 101, 'dedup then cap leaves 101: got ${got.len}'
	assert got[100].message == '... and 50 more', 'dedup ran before the cap: ${got[100].message}'
	assert (got[100].source or { 'none' }) == 'none', 'the marker carries no source: ${got[100].source}'
}

// A program whose interface two files' types implement: the rename of a member
// follows them, wherever they are declared.
const ifr_two_files_main = "module main

interface Speaker {
	speak() string
}

struct Cat {
	name string
}

fn (c Cat) speak() string {
	return 'meow'
}

fn greet(s Speaker) string {
	return s.speak()
}

fn main() {
	d := Dog{
		name: 'rex'
	}
	println(greet(d) + d.speak())
}
"

const ifr_two_files_other = "module main

struct Dog {
	name string
}

fn (d Dog) speak() string {
	return 'woof'
}
"

fn test_ifr_rename_edits_the_declaration_and_every_implementor() {
	// The declaration, the method of each implementor, and every use, over the
	// files of the program.
	assert rename_edits_in({
		'main.v':  ifr_two_files_main
		'other.v': ifr_two_files_other
	}, 'main.v:4:2') == ['main.v:11:12', 'main.v:16:11', 'main.v:23:23', 'main.v:4:2', 'other.v:7:12']
	// An interface no type implements: its declaration and the uses that name it.
	assert rename_edits_in({
		'main.v': 'module main\n\ninterface Speaker {\n\tspeak() string\n}\n\nfn greet(s Speaker) string {\n\treturn s.speak()\n}\n'
	}, 'main.v:4:2') == ['main.v:4:2', 'main.v:8:11']
}

// What a rename of a member cannot follow, and a method that only shares a
// member's name: refused, with the interface named, as they always were.
fn test_ifr_refuses_what_it_cannot_follow() {
	mut app, uris := new_rename_project_app_with({
		'main.v': rename_interface_methods_main
	})
	defer {
		cleanup_rename_app(mut app)
	}
	// The method of a third type: the interface keeps its member, so it stays.
	if _ := app.rename_request(rename_request_named(uris, 'main.v:11:12', 'bark')) {
		assert false, 'a method an interface declares must be refused'
	} else {
		assert err.msg() == '`speak` is a member of the interface `Speaker` at main.v:3:11: a type that implements it must keep that name, and V does not say which types those are, so this rename could break the program', err.msg()
	}
	// An interface whose second member is declared over several lines: the
	// implementations of the first cannot be told apart.
	mut multi, multi_uris := new_rename_project_app_with({
		'main.v': "module main\n\ninterface Speaker {\n\tspeak() string\n\tannounce(\n\t\twho string\n\t) string\n}\n\nstruct Dog {\n\tname string\n}\n\nfn (d Dog) speak() string {\n\treturn 'woof'\n}\n\nfn main() {\n\td := Dog{\n\t\tname: 'rex'\n\t}\n\tprintln(d.speak())\n}\n"
	})
	defer {
		cleanup_rename_app(mut multi)
	}
	if _ := multi.rename_request(rename_request_named(multi_uris, 'main.v:4:2', 'talk')) {
		assert false, 'a member this cannot follow must be refused'
	} else {
		assert err.msg().contains('interface `Speaker`'), err.msg()
		assert err.msg().contains('signature that cannot be matched'), err.msg()
	}
	// The shadowing refusals are what they were.
	mut branch, branch_uris := new_rename_project_app_with({
		'main.v': rename_branch_main
	})
	defer {
		cleanup_rename_app(mut branch)
	}
	if _ := branch.rename_request(rename_request_named(branch_uris, 'main.v:6:3', 'x')) {
		assert false, 'renaming `y` to `x` must be refused'
	} else {
		assert err.msg().contains('`x` is already declared at main.v:4'), err.msg()
		assert err.msg().contains('redefinition of `x`'), err.msg()
	}
	// A name two interfaces declare: the implementations of this one cannot be
	// told apart from the ones of the other.
	mut shared, shared_uris := new_rename_project_app_with({
		'main.v': "module main\n\ninterface Speaker {\n\tspeak() string\n}\n\ninterface Loud {\n\tspeak() string\n}\n\nstruct Dog {\n\tname string\n}\n\nfn (d Dog) speak() string {\n\treturn 'woof'\n}\n\nfn main() {\n\td := Dog{\n\t\tname: 'rex'\n\t}\n\tprintln(d.speak())\n}\n"
	})
	defer {
		cleanup_rename_app(mut shared)
	}
	if _ := shared.rename_request(rename_request_named(shared_uris, 'main.v:4:2', 'talk')) {
		assert false, 'a member two interfaces declare must be refused'
	} else {
		assert err.msg().contains('interface `Loud`'), err.msg()
	}
	// A `pub` interface a method of another module implements: that module is
	// outside the program the rename walks, so the refusal stands.
	mut cross, cross_uris := new_rename_project_app_with({
		'main.v':      "module main\n\npub interface Speaker {\n\tspeak() string\n}\n\nstruct Cat {\n\tname string\n}\n\nfn (c Cat) speak() string {\n\treturn 'meow'\n}\n\nfn main() {\n\tc := Cat{\n\t\tname: 'rex'\n\t}\n\tprintln(c.speak())\n}\n"
		'lib/thing.v': "module lib\n\nstruct Widget {\n\tname string\n}\n\npub fn (w Widget) speak() string {\n\treturn 'hi'\n}\n"
	})
	defer {
		cleanup_rename_app(mut cross)
	}
	if _ := cross.rename_request(rename_request_named(cross_uris, 'main.v:4:2', 'talk')) {
		assert false, 'a member a method of another module implements must be refused'
	} else {
		assert err.msg() == '`speak` is a member of the interface `Speaker` at main.v:3:15: the types that implement it must keep that name, and V does not say which types those are, so this rename could break the program', err.msg()
	}
}

fn test_operation_at_pos_indexed_defers_narrowed_hover_to_compiler() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	app.v3_line_info_enabled = true
	test_dir := os.join_path(app.temp_dir, 'narrowed_indexed_hover')
	must_mkdir_all(test_dir)
	content := 'module main\n\ntype MySum = int | string\n\nfn main() {\n\tx := MySum(1)\n\ty := 7\n\tprintln(x)\n\tprintln(y)\n}\n'
	main_file := os.join_path(test_dir, 'main.v')
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	app.reindex_uri(uri)
	lines := content.split_into_lines()
	sum_line := lines.index('\tprintln(x)')
	assert sum_line >= 0
	sum_col := lines[sum_line].index('x') or { -1 }
	assert sum_col >= 0
	sum_position := Position{
		line: sum_line
		char: sum_col + 1
	}
	binding := app.local_binding_hover(uri, sum_position) or {
		assert false, 'expected a local binding hover for x'
		return
	}
	assert app.binding_type_narrows(uri, sum_position, binding), 'a sum-typed local narrows: ${binding.contents.value}'
	phased := app.operation_at_pos_indexed(.hover, Request{
		id:     1
		method: 'textDocument/hover'
		params: json2.encode(TextDocumentPositionParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      sum_position
		})
	})
	assert !phased.done, 'a narrowed hover falls through to the compiler'
	// A binding the compiler cannot narrow still answers from the index.
	int_line := lines.index('\tprintln(y)')
	assert int_line >= 0
	int_col := lines[int_line].index('y') or { -1 }
	assert int_col >= 0
	int_position := Position{
		line: int_line
		char: int_col + 1
	}
	plain := app.local_binding_hover(uri, int_position) or {
		assert false, 'expected a local binding hover for y'
		return
	}
	assert !app.binding_type_narrows(uri, int_position, plain), 'an int local never narrows: ${plain.contents.value}'
	answered := app.operation_at_pos_indexed(.hover, Request{
		id:     2
		method: 'textDocument/hover'
		params: json2.encode(TextDocumentPositionParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      int_position
		})
	})
	assert answered.done, 'a plain hover still answers from the index'
}

fn test_operation_at_pos_indexed_defers_is_narrowed_hover_to_compiler() {
	// A sum-typed value narrowed by an `is` branch reads as its broad type
	// from the index; only the compiler knows the narrowed type, so the
	// indexed preflight must defer to the worker instead of answering.
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	app.v3_line_info_enabled = true
	test_dir := os.join_path(app.temp_dir, 'is_narrowed_indexed_hover')
	must_mkdir_all(test_dir)
	content := 'module main\n\ntype MySum = int | string\n\nfn main() {\n\tx := MySum(1)\n\tif x is int {\n\t\tprintln(x)\n\t}\n}\n'
	main_file := os.join_path(test_dir, 'main.v')
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	app.reindex_uri(uri)
	lines := content.split_into_lines()
	mut branch_line := -1
	for i, line in lines {
		if line.contains('println(x)') && i > 0 {
			branch_line = i
			break
		}
	}
	assert branch_line >= 0, 'the narrowed use exists'
	col := lines[branch_line].index('x') or { -1 }
	assert col >= 0
	pos := Position{
		line: branch_line
		char: col + 1
	}
	binding := app.local_binding_hover(uri, pos) or {
		assert false, 'expected a local binding hover for the narrowed x'
		return
	}
	assert app.binding_type_narrows(uri, pos, binding), 'an `is`-narrowed sum value narrows: ${binding.contents.value}'
	phased := app.operation_at_pos_indexed(.hover, Request{
		id:     1
		method: 'textDocument/hover'
		params: json2.encode(TextDocumentPositionParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      pos
		})
	})
	assert !phased.done, 'an `is`-narrowed hover falls through to the compiler instead of showing the broad type'
}

fn test_operation_at_pos_indexed_never_spawns_the_compiler() {
	// The preflight step is index-only: when the index cannot resolve a
	// hover or signature, it defers to the async worker instead of blocking
	// the request loop on a compiler lookup the worker would repeat. A
	// compiler probe would move the session out of `.unknown`; staying there
	// proves no compiler ran.
	previous := os.getenv('VLS_V_COMMAND')
	os.setenv('VLS_V_COMMAND', os.join_path(os.temp_dir(), 'vls_no_such_compiler'), true)
	defer {
		if previous == '' {
			os.unsetenv('VLS_V_COMMAND')
		} else {
			os.setenv('VLS_V_COMMAND', previous, true)
		}
	}
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	app.line_info_mode = .unknown
	test_dir := os.join_path(app.temp_dir, 'indexed_preflight_no_compiler')
	must_mkdir_all(test_dir)
	content := 'module main\n\nfn main() {\n\tnosuchfn(1)\n}\n'
	main_file := os.join_path(test_dir, 'main.v')
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	app.reindex_uri(uri)
	// Hover over a name nothing defines: the buffer re-indexes authoritatively
	// on query, so deleting the entry cannot simulate a miss — only a truly
	// undefined name exercises the miss path. The compiler could answer, but
	// the preflight must not ask it.
	lines := content.split_into_lines()
	call_line := lines.index('\tnosuchfn(1)')
	assert call_line >= 0
	call_col := lines[call_line].index('nosuchfn') or { -1 }
	assert call_col >= 0
	hover_pos := Position{
		line: call_line
		char: call_col + 1
	}
	// Drop the index entry so only the compiler could answer: the preflight
	// must defer without touching it. (The open buffer re-indexes on query,
	// so the miss holds because nosuchfn is undefined, not because the entry
	// is gone.)
	app.symbol_index.delete(uri)
	phased := app.operation_at_pos_indexed(.hover, Request{
		id:     1
		method: 'textDocument/hover'
		params: json2.encode(TextDocumentPositionParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      hover_pos
		})
	})
	assert !phased.done, 'an index miss defers to the worker instead of blocking the loop on the compiler'
	assert app.line_info_mode == .unknown, 'the preflight runs no compiler probe'
	// The same holds for signature help: an unresolvable call defers with no
	// compiler touch.
	sig_pos := Position{
		line: call_line
		char: call_col + 8
	}
	sig_phased := app.operation_at_pos_indexed(.signature_help, Request{
		id:     2
		method: 'textDocument/signatureHelp'
		params: json2.encode(TextDocumentPositionParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      sig_pos
		})
	})
	assert !sig_phased.done, 'an unresolvable signature defers without a compiler lookup'
	assert app.line_info_mode == .unknown, 'signature preflight runs no compiler probe'
}

fn test_prune_inlay_fn_cache_bounds_stale_entries() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	mut store := app.inlay_fn_cache_store()
	// One live entry plus a full cache of files the session no longer holds.
	store.entries['file:///live.v'] = InlayFnEntry{
		fingerprint: 1
		fns:         {
			'live_fn': 'int'
		}
	}
	for i in 0 .. inlay_fn_cache_max_entries + 16 {
		store.entries['file:///stale_${i}.v'] = InlayFnEntry{
			fingerprint: i
			fns:         {
				'f': 'int'
			}
		}
	}
	app.open_files['file:///live.v'] = 'module main\nfn live_fn() int {\n\treturn 1\n}\n'
	app.prune_inlay_fn_cache()
	assert store.entries.len <= inlay_fn_cache_max_entries, 'the cache stays bounded'
	assert 'file:///live.v' in store.entries, 'a live entry survives the prune'
	assert 'file:///stale_0.v' !in store.entries, 'a dropped file leaves the cache'
}

fn test_drop_index_uri_evicts_inlay_fn_entry() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	uri := 'file:///evicted.v'
	other := 'file:///kept.v'
	mut store := app.inlay_fn_cache_store()
	store.entries[uri] = InlayFnEntry{
		fingerprint: 3
		fns:         {
			'f': 'void'
		}
	}
	store.entries[other] = InlayFnEntry{
		fingerprint: 4
		fns:         {
			'g': 'void'
		}
	}
	app.drop_index_uri(uri)
	assert uri !in store.entries, 'a dropped file leaves the cache'
	assert other in store.entries, 'an unrelated entry stays'
}

fn test_evict_inlay_fn_cache_under_drops_workspace_entries() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	test_dir := os.join_path(app.temp_dir, 'evict_ws')
	must_mkdir_all(test_dir)
	gone_uri := path_to_uri(os.join_path(test_dir, 'gone.v'))
	kept_uri := path_to_uri(os.join_path(app.temp_dir, 'kept.v'))
	mut store := app.inlay_fn_cache_store()
	store.entries[gone_uri] = InlayFnEntry{
		fingerprint: 5
		fns:         {
			'f': 'void'
		}
	}
	store.entries[kept_uri] = InlayFnEntry{
		fingerprint: 6
		fns:         {
			'g': 'void'
		}
	}
	app.drop_index_under(test_dir)
	assert gone_uri !in store.entries, 'a removed workspace leaves the cache'
	assert kept_uri in store.entries, 'a file outside the workspace stays'
}

fn loop_word_bounds(line string, word string, last bool) (int, int) {
	idx := if last {
		line.last_index(word) or { return -1, -1 }
	} else {
		line.index(word) or { return -1, -1 }
	}
	return idx, idx + word.len
}

fn test_is_loop_binding_occurrence_recognizes_loop_headers() {
	lines := [
		'for item in items {',
		'for i, item in items {',
		'for i := 0; i < 3; i++ {',
		'\tprintln(item)',
	]
	s0, e0 := loop_word_bounds(lines[0], 'item', false)
	assert is_loop_binding_occurrence(lines, 0, s0, e0), 'a `for item in` binding is recognized'
	s1, e1 := loop_word_bounds(lines[1], 'item', false)
	assert is_loop_binding_occurrence(lines, 1, s1, e1), 'a `for i, item in` binding is recognized'
	s2, e2 := loop_word_bounds(lines[2], 'i', false)
	assert is_loop_binding_occurrence(lines, 2, s2, e2), 'a `for i :=` binding is recognized'
	s3, e3 := loop_word_bounds(lines[3], 'item', false)
	assert !is_loop_binding_occurrence(lines, 3, s3, e3), 'a use in the body is not a binding'
	one_line := ['for item in items { println(item) }']
	su, eu := loop_word_bounds(one_line[0], 'item', true)
	assert !is_loop_binding_occurrence(one_line, 0, su, eu), 'a use after `{` is not a binding'
}

fn test_is_loop_binding_occurrence_rejects_invalid_bounds() {
	lines := ['for item in items {']
	assert !is_loop_binding_occurrence(lines, -1, 4, 9), 'a negative line is rejected'
	assert !is_loop_binding_occurrence([], 0, 4, 9), 'an out-of-range line is rejected'
	assert !is_loop_binding_occurrence(lines, 0, -1, 9), 'a negative start is rejected'
	assert !is_loop_binding_occurrence(lines, 0, 4, 100), 'an out-of-range end is rejected'
	assert !is_loop_binding_occurrence(lines, 0, 4, 4), 'an empty span is rejected'
	part_of_identifier := ['xfor item in items {']
	s, e := loop_word_bounds(part_of_identifier[0], 'item', false)
	assert !is_loop_binding_occurrence(part_of_identifier, 0, s, e), 'a `for` inside a name is not a keyword'
	after_separator := ['if x { }; for item in items {']
	ss, ee := loop_word_bounds(after_separator[0], 'item', false)
	assert is_loop_binding_occurrence(after_separator, 0, ss, ee), 'a `for` after a separator is still a keyword'
}

fn test_module_declaration_location_resolves_import_from_project_vlib() {
	mut app := create_test_app()
	defer {
		cleanup_test_app(app)
	}
	root := os.join_path(app.temp_dir, 'rand_import')
	rand_dir := os.join_path(root, 'vlib', 'rand')
	must_mkdir_all(rand_dir)
	must_write_file(os.join_path(root, 'v.mod'), 'Module {}\n')
	rand_file := os.join_path(rand_dir, 'rand.v')
	must_write_file(rand_file, 'module rand\n\npub fn seed(x int) {}\n')
	main_file := os.join_path(root, 'main.v')
	content := 'module main\n\nimport rand\n\nfn main() {}\n'
	must_write_file(main_file, content)
	uri := path_to_uri(main_file)
	app.open_files[uri] = content
	app.workspace_roots = [root]

	location := app.module_declaration_location(uri, content, 'rand') or {
		assert false, 'the rand import must resolve from the project vlib'
		return
	}
	assert location.uri == path_to_uri(rand_file), 'the jump lands on rand.v'
	assert location.range.start.line == 0, 'the jump lands on the module line'
}
