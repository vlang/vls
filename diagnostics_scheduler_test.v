module main

import os
import sync
import time

fn test_diagnostics_partial_publication_uses_editor_inspections_for_every_open_file() {
	root := os.join_path(os.temp_dir(), 'vls_partial_config_${os.getpid()}_${time.now().unix_nano()}')
	os.mkdir_all(root) or { panic(err) }
	defer { os.rmdir_all(root) or {} }
	os.write_file(os.join_path(root, 'v.mod'), "Module { name: 'partial_config' }\n") or { panic(err) }
	os.write_file(os.join_path(root, 'vls.json'), '{"inspections":{"unusedImport":true}}') or { panic(err) }
	uri := path_to_uri(os.join_path(root, 'main.v'))
	sibling := path_to_uri(os.join_path(root, 'other.v'))
	source := 'module main\nimport os\nfn work() {}\n'
	sibling_source := source.replace('fn work()', 'fn other()')
	mut store := &VlsConfigStore{}
	store.set_editor_settings(EditorSettings{
		inspections: InspectionOptionsPatch{ unused_import: false }
	})
	mut scheduler := new_diagnostics_scheduler()
	global_generation, generation := scheduler.next_generation(uri)
	job := DiagnosticsJob{
		uri:               uri
		content:           source
		version:           i64(7)
		config_store:      store
		position_encoding: .utf16
		write_mutex:       sync.new_mutex()
		global_generation: global_generation
		generation:        generation
		open_files:        {
			uri:     source
			sibling: sibling_source
		}
	}
	found := CheckErrors{
		program: {
			sibling: []JsonError{}
		}
	}
	// The editor override must reach both the job's primary file and sibling
	// files, even though the project's own setting enables this inspection.
	scheduler.publish_partial(job, uri, found)
	primary_disabled := scheduler.diag_cache_entry(uri) or { panic('primary partial not published') }
	sibling_disabled := scheduler.diag_cache_entry(sibling) or { panic('sibling partial not published') }
	primary_disabled_items := primary_disabled.published_items or { panic('primary payload missing') }
	sibling_disabled_items := sibling_disabled.published_items or { panic('sibling payload missing') }
	assert primary_disabled_items.len == 0
	assert sibling_disabled_items.len == 0
	// Removing the editor override restores the project tier on the same
	// shared store. Neither branch may retain a detached/default config store.
	store.set_editor_settings(EditorSettings{})
	scheduler.publish_partial(job, uri, found)
	primary_enabled := scheduler.diag_cache_entry(uri) or { panic('primary partial not republished') }
	sibling_enabled := scheduler.diag_cache_entry(sibling) or { panic('sibling partial not republished') }
	primary_enabled_items := primary_enabled.published_items or { panic('primary payload missing') }
	sibling_enabled_items := sibling_enabled.published_items or { panic('sibling payload missing') }
	assert primary_enabled_items.len == 1
	assert sibling_enabled_items.len == 1
	assert primary_enabled_items[0].code or { '' } == 'unused_import'
	assert sibling_enabled_items[0].code or { '' } == 'unused_import'
}
