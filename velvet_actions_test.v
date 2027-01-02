module main

import os

struct VelvetActionTestEdit {
	start int
	end   int
	text  string
}

fn velvet_action_test_app(content string) App {
	uri := 'file:///vls-parity/main.v'
	mut app := App{
		position_encoding: .utf16
	}
	app.open_files[uri] = content
	app.symbol_index[uri] = build_index_entry(content, app.position_encoding, content.hash())
	return app
}

fn velvet_action_test_cursor(content string, needle string) LSPRange {
	offset := content.index(needle) or { panic('missing fixture token: ' + needle) }
	at := byte_offset_to_position(content, offset, .utf16)
	return LSPRange{ start: at, end: at }
}

fn velvet_action_test_find(mut app App, content string, needle string, title string) ?CodeAction {
	actions := app.build_velvet_parity_actions('file:///vls-parity/main.v', content,
		velvet_action_test_cursor(content, needle), [])
	for action in actions {
		if action.title == title {
			return action
		}
	}
	return none
}

fn velvet_action_test_apply(content string, action CodeAction) string {
	edit := action.edit or { panic('missing workspace edit') }
	starts := line_start_offsets(content)
	mut edits := []VelvetActionTestEdit{}
	for one in edit.changes['file:///vls-parity/main.v'] {
		edits << VelvetActionTestEdit{
			start: position_to_byte_offset(content, starts, one.range.start.line,
				one.range.start.char, .utf16)
			end:   position_to_byte_offset(content, starts, one.range.end.line,
				one.range.end.char, .utf16)
			text:  one.new_text
		}
	}
	edits.sort_with_compare(fn (a &VelvetActionTestEdit, b &VelvetActionTestEdit) int {
		return b.start - a.start
	})
	mut result := content
	for one in edits {
		assert one.start >= 0 && one.end >= one.start && one.end <= result.len
		result = result[..one.start] + one.text + result[one.end..]
	}
	return result
}

fn test_velvet_actions_constructor_preserves_fields_and_visibility() {
	content := 'module main\n\npub struct HTTPRequest {\n\tname string\n\tcount int = 2\nmut:\n\tactive bool\n}\n\nfn main() {}\n'
	mut app := velvet_action_test_app(content)
	action := velvet_action_test_find(mut app, content, 'struct HTTPRequest',
		'Generate constructor for HTTPRequest') or { panic('constructor missing') }
	result := velvet_action_test_apply(content, action)
	assert result.contains('pub fn new_http_request(name string, count int, active bool) HTTPRequest')
	assert result.contains('\t\tname: name\n\t\tcount: count\n\t\tactive: active\n')
	assert result.contains('count int = 2'), 'the declaration and its default stay intact'
	assert action.kind == code_action_kind_refactor
}

fn test_velvet_actions_read_inline_field_modifiers() {
	content := 'module main\nstruct Point {\n\tmut x int\n\tpub mut label string\n}\n'
	mut app := velvet_action_test_app(content)
	constructor := velvet_action_test_find(mut app, content, 'struct Point',
		'Generate constructor for Point') or { panic('constructor missing') }
	assert velvet_action_test_apply(content, constructor).contains('fn new_point(x int, label string) Point {\n\treturn Point{\n\t\tx: x\n\t\tlabel: label\n')
	str_action := velvet_action_test_find(mut app, content, 'struct Point',
		'Generate str() for Point') or { panic('str action missing') }
	assert velvet_action_test_apply(content, str_action).contains("return 'Point{x: $" +
		'{value.x}, label: $' + "{value.label}}'")
}

fn test_velvet_actions_constructor_refuses_collision_and_embedding() {
	content := 'module main\nstruct Point {\n\tx int\n}\nfn new_point() Point { return Point{} }\n'
	mut app := velvet_action_test_app(content)
	assert velvet_action_test_find(mut app, content, 'struct Point',
		'Generate constructor for Point') == none
	embedded := 'module main\nstruct Base {}\nstruct Child {\n\tBase\n}\n'
	mut other := velvet_action_test_app(embedded)
	assert velvet_action_test_find(mut other, embedded, 'struct Child',
		'Generate constructor for Child') == none
}

fn test_velvet_actions_constructor_checks_sibling_name_collision() {
	content := 'module main\nstruct Point {\n\tx int\n}\n'
	sibling := 'module main\nfn new_point(x int) Point { return Point{x: x} }\n'
	mut app := velvet_action_test_app(content)
	uri := 'file:///vls-parity/other.v'
	app.open_files[uri] = sibling
	app.symbol_index[uri] = build_index_entry(sibling, .utf16, sibling.hash())
	assert velvet_action_test_find(mut app, content, 'struct Point',
		'Generate constructor for Point') == none
}

fn test_velvet_actions_str_generates_fields_and_refuses_existing_method() {
	content := 'module main\nstruct Point {\n\tx int\n\tlabel string\n}\n'
	mut app := velvet_action_test_app(content)
	action := velvet_action_test_find(mut app, content, 'struct Point',
		'Generate str() for Point') or { panic('str action missing') }
	result := velvet_action_test_apply(content, action)
	assert result.contains('pub fn (value Point) str() string')
	assert result.contains("return 'Point{x: $" + '{value.x}, label: $' + "{value.label}}'")
	mut updated := velvet_action_test_app(result)
	assert velvet_action_test_find(mut updated, result, 'struct Point',
		'Generate str() for Point') == none
}

fn test_velvet_actions_str_refuses_self_referential_fields() {
	content := 'module main\nstruct Node {\n\tnext &Node = unsafe { nil }\n}\n'
	mut app := velvet_action_test_app(content)
	assert velvet_action_test_find(mut app, content, 'struct Node',
		'Generate str() for Node') == none
}

fn test_velvet_actions_interface_copies_public_methods_and_mutability() {
	content := 'module main\npub struct Speaker {\nmut:\n\tvolume int\n}\n' +
		'pub fn (s Speaker) speak(prefix string) string { return prefix }\n' +
		'pub fn (mut s Speaker) louder() { s.volume++ }\n' +
		'fn (s Speaker) secret() int { return 1 }\n'
	mut app := velvet_action_test_app(content)
	action := velvet_action_test_find(mut app, content, 'struct Speaker',
		'Extract interface SpeakerInterface') or { panic('interface action missing') }
	result := velvet_action_test_apply(content, action)
	assert result.contains('pub interface SpeakerInterface {\n\tspeak(prefix string) string\nmut:\n\tlouder()\n}')
	assert !result.contains('\tsecret()')
}

fn test_velvet_actions_interface_reads_siblings_and_refuses_foreign_alias() {
	content := 'module main\nstruct Speaker {}\n'
	sibling := 'module main\npub fn (s Speaker) speak() string { return "hello" }\n'
	mut app := velvet_action_test_app(content)
	uri := 'file:///vls-parity/other.v'
	app.open_files[uri] = sibling
	app.symbol_index[uri] = build_index_entry(sibling, .utf16, sibling.hash())
	assert velvet_action_test_find(mut app, content, 'struct Speaker',
		'Extract interface SpeakerInterface') != none
	foreign := 'module main\nimport time as clock\npub fn (s Speaker) at() clock.Time { return clock.now() }\n'
	app.open_files[uri] = foreign
	app.symbol_index[uri] = build_index_entry(foreign, .utf16, foreign.hash())
	assert velvet_action_test_find(mut app, content, 'struct Speaker',
		'Extract interface SpeakerInterface') == none
}

fn test_velvet_actions_module_refactors_ignore_standalone_script_declarations() {
	content := 'module main\nstruct Speaker {\n\tvolume int\n}\n' +
		'pub fn (s Speaker) local_method() int { return s.volume }\n'
	mut app := velvet_action_test_app(content)
	for uri, text in {
		'file:///vls-parity/other.v':   'module main\npub fn (s Speaker) module_method() {}\n'
		'file:///vls-parity/build.vsh': 'struct Speaker {}\n' +
			'pub fn (s Speaker) script_method() {}\n' +
			'pub fn (s Speaker) str() string { return "script" }\n' +
			'fn new_speaker() Speaker { return Speaker{} }\n'
	} {
		app.open_files[uri] = text
		app.symbol_index[uri] = build_index_entry(text, .utf16, text.hash())
	}
	action := velvet_action_test_find(mut app, content, 'struct Speaker',
		'Extract interface SpeakerInterface') or { panic('interface action missing') }
	result := velvet_action_test_apply(content, action)
	assert result.contains('\tlocal_method() int\n')
	assert result.contains('\tmodule_method()\n')
	assert !result.contains('\tscript_method()')
	assert !result.contains('\tstr() string')
	constructor := velvet_action_test_find(mut app, content, 'struct Speaker',
		'Generate constructor for Speaker')
	assert constructor != none, 'a standalone script must not collide with a module constructor'
	str_action := velvet_action_test_find(mut app, content, 'struct Speaker', 'Generate str() for Speaker')
	assert str_action != none, 'a standalone script must not supply a module method'
}

fn test_velvet_actions_script_refactors_only_use_the_current_script() {
	uri := 'file:///vls-parity/build.vsh'
	content := 'struct Speaker {\n\tvolume int\n}\n' +
		'pub fn (s Speaker) local_method() int { return s.volume }\n'
	module_source := 'module main\nstruct Speaker {}\n' +
		'pub fn (s Speaker) module_method() {}\n' +
		'fn new_speaker() Speaker { return Speaker{} }\n'
	mut app := velvet_action_test_app(module_source)
	for other, text in {
		uri:                             content
		'file:///vls-parity/deploy.vsh': 'struct Speaker {}\n' +
			'pub fn (s Speaker) other_script_method() {}\n' +
			'pub fn (s Speaker) str() string { return "other script" }\n'
	} {
		app.open_files[other] = text
		app.symbol_index[other] = build_index_entry(text, .utf16, text.hash())
	}
	actions := app.build_velvet_parity_actions(uri, content,
		velvet_action_test_cursor(content, 'struct Speaker'), [])
	titles := actions.map(it.title)
	assert 'Generate constructor for Speaker' in titles
	assert 'Generate str() for Speaker' in titles
	mut interface_text := ''
	for action in actions {
		if action.title == 'Extract interface SpeakerInterface' {
			edit := action.edit or { panic('missing interface edit') }
			interface_text = edit.changes[uri].map(it.new_text).join('')
		}
	}
	assert interface_text.contains('\tlocal_method() int\n')
	assert !interface_text.contains('module_method')
	assert !interface_text.contains('other_script_method')
	assert !interface_text.contains('\tstr() string')

	// Filtering neighboring files must retain actual declarations in this script.
	updated := content + 'fn new_speaker() Speaker { return Speaker{} }\n' +
		'pub fn (s Speaker) str() string { return "local script" }\n'
	app.open_files[uri] = updated
	updated_actions := app.build_velvet_parity_actions(uri, updated,
		velvet_action_test_cursor(updated, 'struct Speaker'), [])
	updated_titles := updated_actions.map(it.title)
	assert 'Generate constructor for Speaker' !in updated_titles
	assert 'Generate str() for Speaker' !in updated_titles
}

fn test_velvet_actions_attributes_are_idempotent_and_use_crlf() {
	content := 'module main\r\n@[heap]\r\nstruct Point {\r\n\tx int\r\n}\r\n'
	mut app := velvet_action_test_app(content)
	assert velvet_action_test_find(mut app, content, 'struct Point', 'Add @[heap]') == none
	action := velvet_action_test_find(mut app, content, 'struct Point', 'Add @[soa]') or {
		panic('soa action missing')
	}
	result := velvet_action_test_apply(content, action)
	assert result.contains('@[heap]\r\n@[soa]\r\nstruct Point')
	mut updated := velvet_action_test_app(result)
	assert velvet_action_test_find(mut updated, result, 'struct Point', 'Add @[soa]') == none
}

fn test_velvet_actions_flag_refuses_explicit_values() {
	content := 'module main\nenum Access {\n\tread\n\twrite\n}\n'
	mut app := velvet_action_test_app(content)
	action := velvet_action_test_find(mut app, content, 'enum Access', 'Add @[flag]') or {
		panic('flag action missing')
	}
	assert velvet_action_test_apply(content, action).contains('@[flag]\nenum Access')
	assigned := content.replace('read\n', 'read = 4\n')
	mut other := velvet_action_test_app(assigned)
	assert velvet_action_test_find(mut other, assigned, 'enum Access', 'Add @[flag]') == none
}

fn test_velvet_actions_make_public_ignores_comments_locals_and_exported() {
	content := 'module main\n// fn fake() {}\nfn answer() int { return 42 }\n'
	mut app := velvet_action_test_app(content)
	action := velvet_action_test_find(mut app, content, 'fn answer', 'Make declaration public') or {
		panic('public action missing')
	}
	assert velvet_action_test_apply(content, action).contains('pub fn answer()')
	assert velvet_action_test_find(mut app, content, '// fn fake', 'Make declaration public') == none
	exported := content.replace('fn answer', 'pub fn answer')
	mut other := velvet_action_test_app(exported)
	assert velvet_action_test_find(mut other, exported, 'pub fn answer',
		'Make declaration public') == none
}

fn test_velvet_actions_make_mutable_uses_the_visible_binding() {
	content := 'module main\nfn main() {\n\tx := 1\n\tif true {\n\t\tx := 2\n\t\tx = 3\n\t}\n\tprintln(x)\n}\n'
	mut app := velvet_action_test_app(content)
	action := velvet_action_test_find(mut app, content, 'x = 3', 'Make x mutable') or {
		panic('mutable action missing')
	}
	result := velvet_action_test_apply(content, action)
	assert result.contains('\tx := 1\n')
	assert result.contains('\t\tmut x := 2\n')
}

fn test_velvet_actions_make_mutable_refuses_fields_parameters_and_already_mutable() {
	content := 'module main\nfn use(x int) {\n\tmut y := 2\n\ty++\n\tprintln(x)\n}\n'
	mut app := velvet_action_test_app(content)
	assert velvet_action_test_find(mut app, content, 'y++', 'Make y mutable') == none
	assert velvet_action_test_find(mut app, content, 'x)', 'Make x mutable') == none
}

fn test_velvet_actions_make_mutable_ignores_words_in_commented_out_code() {
	// Commenting out a block leaves the cursor on words that have no code
	// under them: the comment-stripped line is shorter than the raw one, and
	// used to be sliced past its end.
	content := 'module main\nfn main() {\n// ab := 1\n// ab = 2\n\t// x = 3 // note\n}\n'
	mut app := velvet_action_test_app(content)
	assert velvet_action_test_find(mut app, content, 'ab := 1', 'Make ab mutable') == none
	assert velvet_action_test_find(mut app, content, 'ab = 2', 'Make ab mutable') == none
	assert velvet_action_test_find(mut app, content, 'note', 'Make note mutable') == none
}

fn test_velvet_actions_if_to_match_preserves_branch_bodies() {
	content := "module main\nfn answer(x int) string {\n\tif x == 1 {\n\t\treturn 'one'\n\t} else if x == 2 {\n\t\t// keep this\n\t\treturn 'two'\n\t} else {\n\t\treturn 'other'\n\t}\n}\n"
	mut app := velvet_action_test_app(content)
	action := velvet_action_test_find(mut app, content, 'if x', 'Convert if/else to match') or {
		panic('if-to-match action missing')
	}
	result := velvet_action_test_apply(content, action)
	assert result.contains('match x {')
	assert result.contains("1 {\n\t\treturn 'one'\n\t}")
	assert result.contains("2 {\n\t\t// keep this\n\t\treturn 'two'\n\t}")
	assert result.contains("else {\n\t\treturn 'other'\n\t}")
}

fn test_velvet_actions_if_to_match_refuses_side_effects_and_nonexhaustive_chains() {
	for condition in ['next() == 1', 'x == next()', 'x > 1', 'x == 1 && ready', 'x == 1 || x == 2'] {
		content := 'module main\nfn main() {\n\tif ' + condition + ' { println(1) } else { println(2) }\n}\n'
		mut app := velvet_action_test_app(content)
		assert velvet_action_test_find(mut app, content, 'if ', 'Convert if/else to match') == none
	}
	content := 'module main\nfn main() {\n\tx := 1\n\tif x == 1 { println(1) }\n}\n'
	mut app := velvet_action_test_app(content)
	assert velvet_action_test_find(mut app, content, 'if x', 'Convert if/else to match') == none
}

fn test_velvet_actions_missing_enum_arms_respects_grouped_cases() {
	content := 'module main\nenum Color {\n\tred\n\tgreen\n\tblue\n}\n' +
		'fn name(c Color) string {\n\treturn match c {\n\t\t.red, .green { "warm" }\n\t}\n}\n'
	mut app := velvet_action_test_app(content)
	action := velvet_action_test_find(mut app, content, 'match c', 'Add missing match arms') or {
		panic('missing-arms action missing')
	}
	result := velvet_action_test_apply(content, action)
	assert result.contains('.blue {\n')
	assert result.contains("panic('TODO: handle Color.blue')")
	assert result.count('.red') == 1
}

fn test_velvet_actions_if_to_match_refuses_equivalent_duplicate_cases() {
	for values in [['10', '0xa'], ["'a'", '"a"'], ['.red', 'Color.red']] {
		content := 'module main\nfn main() {\n\tif x == ' + values[0] +
			' { println(1) } else if x == ' + values[1] +
			' { println(2) } else { println(3) }\n}\n'
		mut app := velvet_action_test_app(content)
		assert velvet_action_test_find(mut app, content, 'if x', 'Convert if/else to match') == none
	}
}

fn test_velvet_actions_missing_arms_refuses_else_and_unknown_labels() {
	for branch in ['else { "other" }', '.unknown { "other" }'] {
		content := 'module main\nenum Color {\n\tred\n\tblue\n}\n' +
			'fn name(c Color) string {\n\treturn match c {\n\t\t.red { "red" }\n\t\t' +
			branch + '\n\t}\n}\n'
		mut app := velvet_action_test_app(content)
		assert velvet_action_test_find(mut app, content, 'match c', 'Add missing match arms') == none
	}
}

fn test_velvet_actions_respects_kind_filters_and_conditional_declarations() {
	content := 'module main\nstruct Point {\n\tx int\n}\n'
	mut app := velvet_action_test_app(content)
	actions := app.build_velvet_parity_actions('file:///vls-parity/main.v', content,
		velvet_action_test_cursor(content, 'struct Point'), ['source'])
	assert actions.len == 0
	quick := app.build_velvet_parity_actions('file:///vls-parity/main.v', content,
		velvet_action_test_cursor(content, 'struct Point'), ['quickfix'])
	assert quick.len == 0
	conditional := 'module main\n$if linux {\n\tstruct Point {\n\t\tx int\n\t}\n}\n'
	mut other := velvet_action_test_app(conditional)
	assert other.build_velvet_parity_actions('file:///vls-parity/main.v', conditional,
		velvet_action_test_cursor(conditional, 'struct Point'), []).len == 0
}

// Type-check the transformed programs, not just their edit text. This guards
// against generated signatures or match branches that look right but are not V.
fn test_velvet_actions_generated_programs_typecheck() {
	fixtures := [
		['module main\nstruct Point {\n\tx int\n\tlabel string\n}\nfn main() {}\n', 'struct Point',
			'Generate constructor for Point'],
		['module main\nstruct Point {\n\tx int\n\tlabel string\n}\nfn main() {}\n', 'struct Point',
			'Generate str() for Point'],
		['module main\nstruct Speaker {}\npub fn (s Speaker) speak() string { return "hi" }\nfn main() {}\n',
			'struct Speaker', 'Extract interface SpeakerInterface'],
		['module main\nfn answer(x int) int {\n\tif x == 1 { return 1 } else if x == 2 { return 2 } else { return 0 }\n}\nfn main() {}\n',
			'if x', 'Convert if/else to match'],
		['module main\nenum Color {\n\tred\n\tblue\n}\nfn name(c Color) string {\n\treturn match c {\n\t\t.red { "red" }\n\t}\n}\nfn main() {}\n',
			'match c', 'Add missing match arms'],
		['module main\nstruct Point {\n\tx int\n}\nfn main() {}\n', 'struct Point', 'Add @[heap]'],
		['module main\nstruct Point {\n\tx int\n}\nfn main() {}\n', 'struct Point', 'Add @[soa]'],
		['module main\nenum Access {\n\tread\n\twrite\n}\nfn main() {}\n', 'enum Access', 'Add @[flag]'],
		['module main\nfn answer() int { return 42 }\nfn main() {}\n', 'fn answer',
			'Make declaration public'],
		['module main\nfn main() {\n\tx := 1\n\tx++\n\tprintln(x)\n}\n', 'x++', 'Make x mutable'],
	]
	dir := os.join_path(os.temp_dir(), 'vls_velvet_action_check_' + os.getpid().str())
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	file := os.join_path(dir, 'main.v')
	for fixture in fixtures {
		mut app := velvet_action_test_app(fixture[0])
		action := velvet_action_test_find(mut app, fixture[0], fixture[1], fixture[2]) or {
			panic('missing action: ' + fixture[2])
		}
		transformed := velvet_action_test_apply(fixture[0], action)
		os.write_file(file, transformed) or { panic(err) }
		mut process := os.new_process(@VEXE)
		process.set_args(['-check', file])
		process.set_redirect_stdio()
		process.run()
		process.wait()
		output := process.stdout_slurp() + process.stderr_slurp()
		code := process.code
		process.close()
		assert code == 0, fixture[2] + '\n' + output + '\n' + transformed
	}
}

fn test_velvet_actions_each_new_group_can_be_disabled_without_changing_defaults() {
	fixtures := [
		['generateConstructor', 'module main\nstruct Point {\n\tx int\n}\n', 'struct Point',
			'Generate constructor for Point'],
		['generateStr', 'module main\nstruct Point {\n\tx int\n}\n', 'struct Point',
			'Generate str() for Point'],
		['extractInterface',
			'module main\nstruct Speaker {}\npub fn (s Speaker) speak() string { return "hi" }\n',
			'struct Speaker', 'Extract interface SpeakerInterface'],
		['convertIfToMatch',
			'module main\nfn answer(x int) int {\n\tif x == 1 { return 1 } else { return 0 }\n}\n',
			'if x', 'Convert if/else to match'],
		['addMissingMatchArms',
			'module main\nenum Color {\n\tred\n\tblue\n}\nfn name(c Color) string {\n\treturn match c {\n\t\t.red { "red" }\n\t}\n}\n',
			'match c', 'Add missing match arms'],
		['makePublic', 'module main\nfn answer() int { return 1 }\n', 'fn answer',
			'Make declaration public'],
		['makeMutable', 'module main\nfn main() {\n\tx := 1\n\tx++\n}\n', 'x++', 'Make x mutable'],
		['addAttributes', 'module main\nstruct Point {\n\tx int\n}\n', 'struct Point', 'Add @[heap]'],
	]
	for fixture in fixtures {
		mut app := velvet_action_test_app(fixture[1])
		baseline := velvet_action_test_find(mut app, fixture[1], fixture[2], fixture[3])
		assert baseline != none, fixture[0]
		app.apply_editor_configuration('{"settings":{"codeActions":{"${fixture[0]}":false}}}')
		disabled := velvet_action_test_find(mut app, fixture[1], fixture[2], fixture[3])
		assert disabled == none, fixture[0]
		app.apply_editor_configuration('{"settings":{}}')
		restored := velvet_action_test_find(mut app, fixture[1], fixture[2], fixture[3])
		assert restored != none, fixture[0]
	}
}
