module main

import json2
import os
import time

fn feature_config_test_project(tag string) (string, string) {
	root := os.join_path(os.temp_dir(), 'vls_feature_config_${tag}_${os.getpid()}_${time.now().unix_nano()}')
	os.mkdir_all(root) or { panic(err) }
	os.write_file(os.join_path(root, 'v.mod'), "Module { name: 'feature_config' }\n") or { panic(err) }
	return root, path_to_uri(os.join_path(root, 'main.v'))
}

fn feature_config_test_app(root string) App {
	return App{
		temp_dir:            root
		workspace_roots:     [root]
		position_encoding:   .utf16
		suppress_lsp_output: true
	}
}

fn test_feature_config_defaults_preserve_features_and_keep_unused_parameters_opt_in() {
	config := merge_config_tiers(EditorSettings{}, VlsProjectFile{}, [])
	assert config.semantic_tokens == 'full'
	assert config.call_hierarchy.incoming && config.call_hierarchy.outgoing
	assert config.code_lens.enabled && config.code_lens.run && config.code_lens.tests
	assert !config.inspections.unused_parameter
	assert config.inspections.unused_variable && config.inspections.unused_import
	assert config.inspections.mut_receiver
	assert config.code_actions.make_public && config.code_actions.implement_interface
	assert config.code_actions.generate_constructor && config.code_actions.extract_interface
	assert config.code_actions.generate_str && config.code_actions.convert_if_to_match
	assert config.code_actions.add_missing_match_arms && config.code_actions.make_mutable
	assert config.code_actions.add_attributes && config.code_actions.remove_unused_imports
	assert config.presentation.implementation_lenses && config.presentation.inheritor_lenses
	assert config.presentation.superinterface_lenses && config.presentation.struct_field_lenses
	assert config.presentation.struct_field_lens_threshold == 0
}

fn test_feature_config_merges_per_field_and_per_root_and_resets_editor_snapshots() {
	first, first_uri := feature_config_test_project('first')
	second, second_uri := feature_config_test_project('second')
	defer {
		os.rmdir_all(first) or {}
		os.rmdir_all(second) or {}
	}
	os.write_file(os.join_path(first, 'vls.json'), '{"semanticTokens":"syntax","callHierarchy":{"incoming":false},"codeLens":{"run":false},"inspections":{"unusedVariable":false},"codeActions":{"makePublic":false},"presentation":{"implementationLenses":false,"structFieldLensThreshold":3}}') or { panic(err) }
	os.write_file(os.join_path(second, 'vls.json'), '{"semanticTokens":"none","callHierarchy":{"outgoing":false},"codeLens":{"tests":false},"inspections":{"unusedImport":false},"codeActions":{"generateStr":false},"presentation":{"structFieldLensThreshold":1}}') or { panic(err) }
	mut app := feature_config_test_app(first)
	app.apply_editor_configuration('{"settings":{"vls":{"semanticTokens":"full","callHierarchy":{"outgoing":true},"codeLens":{"tests":false},"inspections":{"unusedParameter":true},"codeActions":{"extractInterface":false},"presentation":{"inheritorLenses":false,"structFieldLensThreshold":2}}}}')
	a := app.project_config_for_root(first)
	b := app.project_config_for_root(second)
	assert a.semantic_tokens == 'full' && b.semantic_tokens == 'full'
	assert !a.call_hierarchy.incoming && a.call_hierarchy.outgoing
	assert b.call_hierarchy.incoming && b.call_hierarchy.outgoing
	assert !a.code_lens.run && !a.code_lens.tests
	assert b.code_lens.run && !b.code_lens.tests
	assert a.inspections.unused_parameter && !a.inspections.unused_variable
	assert a.inspections.unused_import && b.inspections.unused_variable
	assert b.inspections.unused_parameter && !b.inspections.unused_import
	assert !a.code_actions.make_public && a.code_actions.generate_str
	assert b.code_actions.make_public && !b.code_actions.generate_str
	assert !a.code_actions.extract_interface && !b.code_actions.extract_interface
	assert !a.presentation.implementation_lenses && b.presentation.implementation_lenses
	assert !a.presentation.inheritor_lenses && !b.presentation.inheritor_lenses
	assert a.presentation.struct_field_lens_threshold == 2
	assert b.presentation.struct_field_lens_threshold == 2
	app.apply_editor_configuration('{"settings":{}}')
	first_mode := app.semantic_tokens_mode_for_uri(first_uri)
	second_mode := app.semantic_tokens_mode_for_uri(second_uri)
	first_calls := app.call_hierarchy_options_for_uri(first_uri)
	second_calls := app.call_hierarchy_options_for_uri(second_uri)
	first_lenses := app.code_lens_options_for_uri(first_uri)
	second_lenses := app.code_lens_options_for_uri(second_uri)
	first_inspections := app.inspection_options_for_uri(first_uri)
	second_inspections := app.inspection_options_for_uri(second_uri)
	first_actions := app.code_action_options_for_uri(first_uri)
	second_actions := app.code_action_options_for_uri(second_uri)
	assert first_mode == 'syntax' && second_mode == 'none'
	assert !first_calls.incoming && first_calls.outgoing
	assert second_calls.incoming && !second_calls.outgoing
	assert !first_lenses.run && first_lenses.tests
	assert second_lenses.run && !second_lenses.tests
	assert !first_inspections.unused_parameter && !second_inspections.unused_parameter
	assert !first_inspections.unused_variable && !second_inspections.unused_import
	assert !first_actions.make_public && first_actions.extract_interface
	assert !second_actions.generate_str && second_actions.extract_interface
	reset_a := app.presentation_options_for_uri(first_uri)
	reset_b := app.presentation_options_for_uri(second_uri)
	assert reset_a.inheritor_lenses && reset_b.inheritor_lenses
	assert reset_a.struct_field_lens_threshold == 3
	assert reset_b.struct_field_lens_threshold == 1
}

fn test_feature_config_accepts_direct_settings_and_ignores_invalid_modes_and_thresholds() {
	root, uri := feature_config_test_project('invalid')
	defer { os.rmdir_all(root) or {} }
	os.write_file(os.join_path(root, 'vls.json'), '{"semanticTokens":"syntax","presentation":{"structFieldLensThreshold":4}}') or { panic(err) }
	mut app := feature_config_test_app(root)
	app.apply_editor_configuration('{"settings":{"semanticTokens":"bogus","callHierarchy":{"incoming":false},"codeLens":{"enabled":false},"presentation":{"structFieldLensThreshold":-1}}}')
	config := app.project_config_for_root(root)
	assert config.semantic_tokens == 'syntax'
	assert config.presentation.struct_field_lens_threshold == 4
	assert !config.call_hierarchy.incoming && config.call_hierarchy.outgoing
	assert !config.code_lens.enabled && config.code_lens.run
	app.apply_editor_configuration('{"settings":{"semanticTokens":"syntax","vls":{"semanticTokens":"none","codeLens":{"run":false}}}}')
	mode := app.semantic_tokens_mode_for_uri(uri)
	lenses := app.code_lens_options_for_uri(uri)
	assert mode == 'none'
	assert lenses.enabled && !lenses.run && lenses.tests
	invalid := merge_config_tiers(EditorSettings{ semantic_tokens: 'NONE' },
		VlsProjectFile{ semantic_tokens: 'invalid' }, [])
	assert invalid.semantic_tokens == 'full'
}

fn test_feature_config_inspection_changes_invalidate_diagnostics_without_hiding_compiler_switch() {
	root, uri := feature_config_test_project('diagnostics')
	defer { os.rmdir_all(root) or {} }
	mut app := feature_config_test_app(root)
	app.apply_editor_configuration('{"settings":{}}')
	app.diag_cache[uri] = DiagCacheEntry{ fingerprint: 'old-inspections' }
	app.apply_editor_configuration('{"settings":{"inspections":{"unusedParameter":true,"unusedVariable":false,"unusedImport":false,"mutReceiver":false}}}')
	assert uri !in app.diag_cache
	options := app.inspection_options_for_uri(uri)
	assert options.unused_parameter
	assert !options.unused_variable && !options.unused_import && !options.mut_receiver
	assert app.diagnostics_enabled
	app.diag_cache[uri] = DiagCacheEntry{ fingerprint: 'opt-in-inspections' }
	app.apply_editor_configuration('{"settings":{}}')
	assert uri !in app.diag_cache
	defaults := app.inspection_options_for_uri(uri)
	assert !defaults.unused_parameter && defaults.unused_variable
	assert defaults.unused_import && defaults.mut_receiver
}

fn test_feature_config_signatures_distinguish_each_feature_group() {
	defaults := VlsProjectConfig{}
	variants := [
		VlsProjectConfig{ semantic_tokens: 'none' },
		VlsProjectConfig{ call_hierarchy: CallHierarchyFeatureOptions{ incoming: false } },
		VlsProjectConfig{ code_lens: CodeLensFeatureOptions{ run: false } },
		VlsProjectConfig{ inspections: InspectionOptions{ unused_parameter: true } },
		VlsProjectConfig{ code_actions: CodeActionFeatureOptions{ make_public: false } },
		VlsProjectConfig{ presentation: PresentationOptions{ struct_field_lens_threshold: 10 } },
	]
	mut signatures := map[string]bool{}
	for config in variants {
		signature := config_signature(config)
		assert signature != config_signature(defaults)
		assert signature !in signatures
		signatures[signature] = true
	}
}

fn feature_config_test_token_types(data []int) []int {
	mut types := []int{}
	for i := 0; i + 4 < data.len; i += 5 {
		types << data[i + 3]
	}
	return types
}

fn feature_config_test_apply_token_delta(previous []int, edits []SemanticTokensEdit) []int {
	mut current := previous.clone()
	for i := edits.len - 1; i >= 0; i-- {
		edit := edits[i]
		mut updated := current[..edit.start].clone()
		updated << edit.data
		updated << current[edit.start + edit.delete_count..]
		current = updated.clone()
	}
	return current
}

fn test_feature_config_semantic_handlers_apply_full_syntax_none_and_mode_change_deltas() {
	root, uri := feature_config_test_project('tokens')
	defer { os.rmdir_all(root) or {} }
	content := "module main\n// visible comment\nstruct Point {\n\tvalue int\n}\nfn main() {\n\tpoint := Point{value: 7}\n\ttext := '😀'\n\tprintln(point.value)\n\tprintln(@FILE)\n}\n"
	mut app := feature_config_test_app(root)
	app.open_files[uri] = content
	full_request := Request{
		id:     401
		params: json2.encode(SemanticTokensParams{ text_document: TextDocumentIdentifier{ uri: uri } })
	}
	range_request := Request{
		id:     402
		params: json2.encode(SemanticTokensRangeParams{
			text_document: TextDocumentIdentifier{ uri: uri }
			range:         LSPRange{ end: Position{ line: content.count('\n') } }
		})
	}
	legend := semantic_token_types()
	full_response := app.handle_semantic_tokens(full_request)
	assert full_response.id == 401
	full := full_response.result as SemanticTokens
	full_types := feature_config_test_token_types(full.data)
	assert sem_tok_type in full_types
	assert sem_tok_function in full_types
	assert sem_tok_property in full_types
	app.apply_editor_configuration('{"settings":{"semanticTokens":"syntax"}}')
	syntax_delta_response := app.handle_semantic_tokens_delta(Request{
		params: json2.encode(SemanticTokensDeltaParams{
			text_document:      TextDocumentIdentifier{ uri: uri }
			previous_result_id: full.result_id or { panic('full tokens need a result id') }
		})
	})
	syntax_delta := syntax_delta_response.result as SemanticTokensDelta
	syntax_response := app.handle_semantic_tokens(full_request)
	syntax := syntax_response.result as SemanticTokens
	syntax_range_response := app.handle_semantic_tokens_range(range_request)
	syntax_range := syntax_range_response.result as SemanticTokens
	assert syntax.data.len > 0 && syntax.data.len < full.data.len
	assert feature_config_test_apply_token_delta(full.data, syntax_delta.edits) == syntax.data
	assert syntax_range.data == syntax.data
	types := feature_config_test_token_types(syntax.data)
	allowed := [sem_tok_keyword, sem_tok_comment, sem_tok_string, sem_tok_number, sem_tok_macro]
	assert types.all(it in allowed)
	for expected in allowed {
		assert expected in types
	}
	assert semantic_token_types() == legend
	app.apply_editor_configuration('{"settings":{"semanticTokens":"none"}}')
	none_delta_response := app.handle_semantic_tokens_delta(Request{
		params: json2.encode(SemanticTokensDeltaParams{
			text_document:      TextDocumentIdentifier{ uri: uri }
			previous_result_id: syntax.result_id or { panic('syntax tokens need a result id') }
		})
	})
	none_delta := none_delta_response.result as SemanticTokensDelta
	assert feature_config_test_apply_token_delta(syntax.data, none_delta.edits).len == 0
	none_full := app.handle_semantic_tokens(full_request).result as SemanticTokens
	none_range := app.handle_semantic_tokens_range(range_request).result as SemanticTokens
	assert none_full.data.len == 0 && none_range.data.len == 0
	assert none_full.result_id != none
	app.apply_editor_configuration('{"settings":{}}')
	restored := app.handle_semantic_tokens(full_request).result as SemanticTokens
	assert restored.data == full.data
	assert semantic_token_types() == legend
}

fn test_feature_config_call_hierarchy_handlers_toggle_directions_independently() {
	root, uri := feature_config_test_project('calls')
	defer { os.rmdir_all(root) or {} }
	content := 'module main\nfn callee() {}\nfn caller() {\n\tcallee()\n}\n'
	os.write_file(uri_to_path(uri), content) or { panic(err) }
	mut app := feature_config_test_app(root)
	app.open_files[uri] = content
	prepare_request := Request{
		params: json2.encode(PrepareCallHierarchyParams{
			text_document: TextDocumentIdentifier{ uri: uri }
			position:      Position{ line: 2, char: 4 }
		})
	}
	prepared := app.handle_prepare_call_hierarchy(prepare_request).result as []CallHierarchyItem
	assert prepared.len == 1 && prepared[0].name == 'caller'
	callee := find_fn_in_content('callee', content, uri, .utf16)
	incoming_request := Request{
		params: json2.encode(CallHierarchyIncomingCallsParams{ item: callee })
	}
	outgoing_request := Request{
		params: json2.encode(CallHierarchyOutgoingCallsParams{ item: prepared[0] })
	}
	app.apply_editor_configuration('{"settings":{"callHierarchy":{"incoming":false}}}')
	incoming_off := app.handle_call_hierarchy_incoming(incoming_request).result as []CallHierarchyIncomingCall
	outgoing_on := app.handle_call_hierarchy_outgoing(outgoing_request).result as []CallHierarchyOutgoingCall
	prepared_outgoing := app.handle_prepare_call_hierarchy(prepare_request).result as []CallHierarchyItem
	assert incoming_off.len == 0
	assert outgoing_on.len == 1 && outgoing_on[0].to.name == 'callee'
	assert prepared_outgoing.len == 1
	app.apply_editor_configuration('{"settings":{"callHierarchy":{"outgoing":false}}}')
	incoming_on := app.handle_call_hierarchy_incoming(incoming_request).result as []CallHierarchyIncomingCall
	outgoing_off := app.handle_call_hierarchy_outgoing(outgoing_request).result as []CallHierarchyOutgoingCall
	prepared_incoming := app.handle_prepare_call_hierarchy(prepare_request).result as []CallHierarchyItem
	callers := incoming_on.filter(it.from.name == 'caller')
	assert callers.len == 1
	assert callers[0].from_ranges == [LSPRange{
		start: Position{ line: 3, char: 1 }
		end:   Position{ line: 3, char: 7 }
	}]
	assert outgoing_off.len == 0
	assert prepared_incoming.len == 1
	app.apply_editor_configuration('{"settings":{"callHierarchy":{"incoming":false,"outgoing":false}}}')
	prepared_off := app.handle_prepare_call_hierarchy(prepare_request).result as []CallHierarchyItem
	assert prepared_off.len == 0
}

fn feature_config_test_lens_commands(lenses []CodeLens) []string {
	mut commands := []string{}
	for lens in lenses {
		if command := lens.command {
			commands << command.command
		}
	}
	return commands
}

fn test_feature_config_code_lens_handler_has_independent_run_test_and_master_switches() {
	root, _ := feature_config_test_project('lenses')
	defer { os.rmdir_all(root) or {} }
	uri := path_to_uri(os.join_path(root, 'main_test.v'))
	mut app := feature_config_test_app(root)
	app.open_files[uri] = 'module main\nfn main() {}\nfn test_one() {}\n'
	request := Request{ params: json2.encode(CodeLensParams{ text_document: TextDocumentIdentifier{ uri: uri } }) }
	baseline := app.handle_code_lens(request).result as []CodeLens
	commands := feature_config_test_lens_commands(baseline)
	assert commands == ['vls.runFile', 'vls.runTests', 'vls.runTests']
	app.apply_editor_configuration('{"settings":{"codeLens":{"run":false}}}')
	run_off := app.handle_code_lens(request).result as []CodeLens
	assert feature_config_test_lens_commands(run_off) == ['vls.runTests', 'vls.runTests']
	assert run_off.any(it.data != none)
	app.apply_editor_configuration('{"settings":{"codeLens":{"tests":false}}}')
	tests_off := app.handle_code_lens(request).result as []CodeLens
	assert feature_config_test_lens_commands(tests_off) == ['vls.runFile']
	assert tests_off.any(it.data != none)
	app.apply_editor_configuration('{"settings":{"codeLens":{"enabled":false}}}')
	all_off := app.handle_code_lens(request).result as []CodeLens
	assert all_off.len == 0
	app.apply_editor_configuration('{"settings":{}}')
	restored := app.handle_code_lens(request).result as []CodeLens
	assert feature_config_test_lens_commands(restored) == commands
}
