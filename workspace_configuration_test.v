module main

fn test_parity_workspace_configuration_pulls_once_and_applies_response() {
	mut app := App{ capture_output: true, supports_workspace_configuration: true, next_request_id: 40 }
	app.on_initialized(Request{})
	assert app.captured_output.len == 1
	assert app.captured_output[0].contains('"method":"workspace/configuration"')
	assert app.captured_output[0].contains('"section":"vls"')
	app.on_initialized(Request{})
	assert app.captured_output.len == 1
	app.note_server_request_response('{"jsonrpc":"2.0","id":40,"result":[{"inlayHints":false,"diagnostics":false}]}')
	assert !app.inlay_hints_enabled
	assert !app.diagnostics_enabled
	assert app.configuration_request_id == ''
	app.on_did_change_configuration(Request{ params: '{"settings":null}' })
	assert app.configuration_request_id == '41'
	app.note_server_request_response('{"jsonrpc":"2.0","id":41,"result":[{"inlayHints":true,"diagnostics":true}]}')
	assert app.inlay_hints_enabled
	assert app.diagnostics_enabled
}

fn test_parity_workspace_configuration_preserves_explicit_newer_settings() {
	mut app := App{ capture_output: true, supports_workspace_configuration: true, next_request_id: 60 }
	app.request_workspace_configuration()
	app.on_did_change_configuration(Request{ params: '{"settings":{"vls":{"inlayHints":false}}}' })
	assert app.configuration_request_id == ''
	app.note_server_request_response('{"jsonrpc":"2.0","id":60,"result":[{"inlayHints":true}]}')
	assert !app.inlay_hints_enabled
	app.request_workspace_configuration()
	app.note_server_request_response('{"jsonrpc":"2.0","id":61,"error":{"code":-32601,"message":"unsupported"}}')
	assert app.configuration_request_id == ''
	assert !app.inlay_hints_enabled
}

fn test_parity_workspace_configuration_requires_client_capability() {
	mut app := App{ capture_output: true }
	app.request_workspace_configuration()
	assert app.captured_output.len == 0
	assert !app.configuration_notification_needs_pull('{"settings":null}')
	app.apply_initialization_configuration('{"initializationOptions":{"inlayHints":false,"presentation":{"enumValues":false}}}')
	assert !app.inlay_hints_enabled
	assert !app.presentation_options.enum_values
	app.apply_initialization_configuration('{"initializationOptions":{"vls":{"inlayHints":true}}}')
	assert app.inlay_hints_enabled
}

fn test_parity_workspace_configuration_repulls_changes_and_clears_removed_settings() {
	mut app := App{ capture_output: true, supports_workspace_configuration: true, next_request_id: 70 }
	app.apply_received_configuration('{"settings":{"vls":{"inlayHints":{"enabled":false,"variableTypes":false,"parameterNames":false}}}}')
	app.request_workspace_configuration()
	app.on_did_change_configuration(Request{ params: '{"settings":{}}' })
	assert app.configuration_dirty
	app.note_server_request_response('{"jsonrpc":"2.0","id":70,"result":[{"inlayHints":true}]}')
	assert !app.inlay_hints_enabled
	assert app.configuration_request_id == '71'
	assert !app.configuration_dirty
	app.note_server_request_response('{"jsonrpc":"2.0","id":71,"result":[null]}')
	assert app.inlay_hints_enabled
	assert app.inlay_hint_toggles().variable_types
	assert app.inlay_hint_toggles().parameter_names
	assert app.configuration_request_id == ''
}
