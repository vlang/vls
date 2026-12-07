// Use of this source code is governed by the GPL license in the LICENSE file.
module main

import json2

struct CallHierarchyFeatureOptions {
	incoming bool = true
	outgoing bool = true
}

struct CallHierarchyFeatureOptionsPatch {
	incoming ?bool
	outgoing ?bool
}

struct CodeLensFeatureOptions {
	enabled bool = true
	run     bool = true
	tests   bool = true
}

struct CodeLensFeatureOptionsPatch {
	enabled ?bool
	run     ?bool
	tests   ?bool
}

// These switches affect the server's supplemental inspections. Compiler
// diagnostics are retained even when a corresponding inspection is disabled.
struct InspectionOptions {
	unused_parameter bool        @[json: 'unusedParameter']
	unused_variable  bool = true @[json: 'unusedVariable']
	unused_import    bool = true @[json: 'unusedImport']
	mut_receiver     bool = true @[json: 'mutReceiver']
}

struct InspectionOptionsPatch {
	unused_parameter ?bool @[json: 'unusedParameter']
	unused_variable  ?bool @[json: 'unusedVariable']
	unused_import    ?bool @[json: 'unusedImport']
	mut_receiver     ?bool @[json: 'mutReceiver']
}

struct CodeActionFeatureOptions {
	make_public            bool = true @[json: 'makePublic']
	implement_interface    bool = true @[json: 'implementInterface']
	generate_constructor   bool = true @[json: 'generateConstructor']
	extract_interface      bool = true @[json: 'extractInterface']
	generate_str           bool = true @[json: 'generateStr']
	convert_if_to_match    bool = true @[json: 'convertIfToMatch']
	add_missing_match_arms bool = true @[json: 'addMissingMatchArms']
	make_mutable           bool = true @[json: 'makeMutable']
	add_attributes         bool = true @[json: 'addAttributes']
	remove_unused_imports  bool = true @[json: 'removeUnusedImports']
}

struct CodeActionFeatureOptionsPatch {
	make_public            ?bool @[json: 'makePublic']
	implement_interface    ?bool @[json: 'implementInterface']
	generate_constructor   ?bool @[json: 'generateConstructor']
	extract_interface      ?bool @[json: 'extractInterface']
	generate_str           ?bool @[json: 'generateStr']
	convert_if_to_match    ?bool @[json: 'convertIfToMatch']
	add_missing_match_arms ?bool @[json: 'addMissingMatchArms']
	make_mutable           ?bool @[json: 'makeMutable']
	add_attributes         ?bool @[json: 'addAttributes']
	remove_unused_imports  ?bool @[json: 'removeUnusedImports']
}

struct FeatureSettingsPatch {
	semantic_tokens ?string @[json: 'semanticTokens']
	call_hierarchy  ?CallHierarchyFeatureOptionsPatch @[json: 'callHierarchy']
	code_lens       ?CodeLensFeatureOptionsPatch      @[json: 'codeLens']
	inspections     ?InspectionOptionsPatch
	code_actions    ?CodeActionFeatureOptionsPatch @[json: 'codeActions']
}

fn call_hierarchy_options_from_patch(previous CallHierarchyFeatureOptions, patch CallHierarchyFeatureOptionsPatch) CallHierarchyFeatureOptions {
	return CallHierarchyFeatureOptions{
		incoming: patch.incoming or { previous.incoming }
		outgoing: patch.outgoing or { previous.outgoing }
	}
}

fn code_lens_options_from_patch(previous CodeLensFeatureOptions, patch CodeLensFeatureOptionsPatch) CodeLensFeatureOptions {
	return CodeLensFeatureOptions{
		enabled: patch.enabled or { previous.enabled }
		run:     patch.run or { previous.run }
		tests:   patch.tests or { previous.tests }
	}
}

fn inspection_options_from_patch(previous InspectionOptions, patch InspectionOptionsPatch) InspectionOptions {
	return InspectionOptions{
		unused_parameter: patch.unused_parameter or { previous.unused_parameter }
		unused_variable:  patch.unused_variable or { previous.unused_variable }
		unused_import:    patch.unused_import or { previous.unused_import }
		mut_receiver:     patch.mut_receiver or { previous.mut_receiver }
	}
}

fn code_action_options_from_patch(previous CodeActionFeatureOptions, patch CodeActionFeatureOptionsPatch) CodeActionFeatureOptions {
	return CodeActionFeatureOptions{
		make_public:            patch.make_public or { previous.make_public }
		implement_interface:    patch.implement_interface or { previous.implement_interface }
		generate_constructor:   patch.generate_constructor or { previous.generate_constructor }
		extract_interface:      patch.extract_interface or { previous.extract_interface }
		generate_str:           patch.generate_str or { previous.generate_str }
		convert_if_to_match:    patch.convert_if_to_match or { previous.convert_if_to_match }
		add_missing_match_arms: patch.add_missing_match_arms or { previous.add_missing_match_arms }
		make_mutable:           patch.make_mutable or { previous.make_mutable }
		add_attributes:         patch.add_attributes or { previous.add_attributes }
		remove_unused_imports:  patch.remove_unused_imports or { previous.remove_unused_imports }
	}
}

// Treat an unrecognized mode as absent so it cannot accidentally turn tokens
// off or hide a valid setting in the next configuration tier.
fn valid_semantic_tokens_mode(value string) ?string {
	if value in ['full', 'syntax', 'none'] {
		return value
	}
	return none
}

// Both editor payload shapes are accepted. A sectioned key wins over a direct
// key; nested options are then merged per field with the project configuration.
fn feature_settings_patch(params_json string) FeatureSettingsPatch {
	decoded := json2.decode_standard[json2.Any](params_json) or { return FeatureSettingsPatch{} }
	if decoded !is map[string]json2.Any {
		return FeatureSettingsPatch{}
	}
	mut settings := mcp_object_field(decoded, 'settings')
	sectioned := mcp_object_field(settings, 'vls')
	for key, value in sectioned {
		settings[key] = value
	}
	return json2.decode[FeatureSettingsPatch](json2.encode(settings)) or { FeatureSettingsPatch{} }
}

fn apply_feature_config_patch(mut config VlsProjectConfig, patch FeatureSettingsPatch) {
	if raw_mode := patch.semantic_tokens {
		if mode := valid_semantic_tokens_mode(raw_mode) {
			config.semantic_tokens = mode
		}
	}
	if options := patch.call_hierarchy {
		config.call_hierarchy = call_hierarchy_options_from_patch(config.call_hierarchy, options)
	}
	if options := patch.code_lens {
		config.code_lens = code_lens_options_from_patch(config.code_lens, options)
	}
	if options := patch.inspections {
		config.inspections = inspection_options_from_patch(config.inspections, options)
	}
	if options := patch.code_actions {
		config.code_actions = code_action_options_from_patch(config.code_actions, options)
	}
}

fn (mut app App) semantic_tokens_mode_for_uri(uri string) string {
	return app.project_config_for_path(uri_to_path(uri)).semantic_tokens
}

fn (mut app App) call_hierarchy_options_for_uri(uri string) CallHierarchyFeatureOptions {
	return app.project_config_for_path(uri_to_path(uri)).call_hierarchy
}

fn (mut app App) code_lens_options_for_uri(uri string) CodeLensFeatureOptions {
	return app.project_config_for_path(uri_to_path(uri)).code_lens
}

fn (mut app App) inspection_options_for_uri(uri string) InspectionOptions {
	return app.project_config_for_path(uri_to_path(uri)).inspections
}

fn (mut app App) code_action_options_for_uri(uri string) CodeActionFeatureOptions {
	return app.project_config_for_path(uri_to_path(uri)).code_actions
}
