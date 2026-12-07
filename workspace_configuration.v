module main

import json2

struct WorkspaceConfigurationItem {
	section string
}

struct WorkspaceConfigurationParams {
	items []WorkspaceConfigurationItem
}

struct WorkspaceConfigurationResponse {
	result []json2.Any
}

// Configuration is requested only after initialized, and only if the client
// advertised support. A single outstanding request coalesces change signals.
fn (mut app App) request_workspace_configuration() {
	if !app.supports_workspace_configuration { return }
	if app.configuration_request_id != '' {
		app.configuration_dirty = true
		return
	}
	id := app.next_request_id
	app.next_request_id++
	app.configuration_request_id = id.str()
	app.did_request_workspace_configuration = true
	params := WorkspaceConfigurationParams{ items: [WorkspaceConfigurationItem{ section: 'vls' }] }
	app.write_raw_request(id, 'workspace/configuration', json2.encode(params))
}

fn (app &App) configuration_notification_needs_pull(params_json string) bool {
	if !app.supports_workspace_configuration { return false }
	params := json2.decode[map[string]json2.Any](params_json) or { return false }
	settings := params['settings'] or { return true }
	if settings is map[string]json2.Any { return settings.len == 0 }
	return settings is json2.Null
}

fn (mut app App) note_workspace_configuration_response(content string) bool {
	if app.configuration_request_id == '' { return false }
	raw := extract_raw_id(content) or { return false }
	if raw != app.configuration_request_id { return false }
	app.configuration_request_id = ''
	if app.configuration_dirty {
		app.configuration_dirty = false
		app.request_workspace_configuration()
		return true
	}
	if content_has_member(content, 'error') {
		log('VLS: client configuration request failed; retaining current settings')
		return true
	}
	response := json2.decode[WorkspaceConfigurationResponse](content) or { return true }
	if response.result.len != 1 { return true }
	settings := response.result[0]
	if settings is map[string]json2.Any {
		app.apply_received_configuration('{"settings":{"vls":${json2.encode(settings)}}}')
	} else if settings is json2.Null {
		app.apply_received_configuration('{"settings":{"vls":{}}}')
	}
	return true
}

// initializationOptions is a convenient settings source for clients without
// workspace/configuration. Both direct VLS settings and a vls section work.
fn (mut app App) apply_initialization_configuration(params_json string) {
	params := json2.decode[map[string]json2.Any](params_json) or { return }
	options := params['initializationOptions'] or { return }
	if options is map[string]json2.Any {
		app.apply_received_configuration('{"settings":${json2.encode(options)}}')
	}
}
