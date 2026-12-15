module main

import json2

fn test_source_inspections_find_unused_bindings_and_preserve_defaults() {
	source := 'module main\nimport os\nfn greet(name string) {\n\tkept := 1\n\tforgotten := 2\n\tprintln(kept)\n}\n'
	defaults := source_inspections(source, InspectionOptions{})
	assert defaults.filter(it.kind == 'unused_import').map(it.name) == ['os']
	assert defaults.filter(it.kind == 'unused_variable').map(it.name) == ['forgotten']
	assert defaults.filter(it.kind == 'unused_parameter').len == 0
	enabled := source_inspections(source, InspectionOptions{ unused_parameter: true })
	assert enabled.filter(it.kind == 'unused_parameter').map(it.name) == ['name']
	for report in enabled {
		assert report.start >= 0 && report.end <= source.len && report.end > report.start
		assert source[report.start..report.end].contains(report.name)
	}
}

fn test_source_inspections_keep_interpolated_opaque_and_intentionally_unused_names() {
	source := 'module main\nfn greet(name string, _reserved int) {\n\tvalue := 1\n\tprintln("\${name}")\n\tprintln("value")\n}\nfn test_hook(ignored int) {}\n'
	reports := source_inspections(source, InspectionOptions{ unused_parameter: true })
	assert reports.len == 0
	assert source_inspections('module main\nfn uncertain(name string) {\n\t\$if linux { println(1) }\n}\n',
		InspectionOptions{ unused_parameter: true }).len == 0
	assert source_inspections('module main\nfn incomplete(name string) {\n',
		InspectionOptions{ unused_parameter: true }).len == 0
}

fn test_source_inspections_handle_multiple_locals_and_used_import_aliases() {
	source := 'module main\nimport math as numbers { abs }\nfn work() {\n\tone, two := pair()\n\t_ignored := 3\n\tprintln(one)\n\tprintln(abs(-1))\n}\n'
	reports := source_inspections(source, InspectionOptions{})
	assert reports.filter(it.kind == 'unused_import').len == 0
	assert reports.filter(it.kind == 'unused_variable').map(it.name) == ['two']
	assert source_inspections('module main\nimport math as numbers\nfn work() { println(numbers.abs(-1)) }\n',
		InspectionOptions{}).len == 0
	selective := source_inspections('module main\nimport math { abs, max }\nfn work() { println(abs(-1)) }\n',
		InspectionOptions{})
	assert selective.len == 1
	assert selective[0].kind == 'unused_import'
	assert selective[0].name == 'max'
}

fn test_source_inspections_receiver_writes_and_indirect_mutations_suppress_warning() {
	for body in ['r.value = 2', 'r.inner.value += 2', 'r.values[0] = 2', 'r.inner.values[0].value++',
		'r.values << 2', 'r.update()', 'update(mut r)', 'update(mut r.values)', 'C.update(&r)',
		'unsafe { pointer := &r }', 'return r.values[r.advance()]', 'r.index, _ = pair()'] {
		assert inspection_receiver_may_mutate(body, 'r'), body
	}
	assert !inspection_receiver_may_mutate('return r.value', 'r')
	assert !inspection_receiver_may_mutate('println(r.values[0])', 'r')
	source := 'module main\nstruct Counter {\nmut:\n\tvalue int\n}\nfn (mut c Counter) read() int { return c.value }\n'
	reports := source_inspections(source, InspectionOptions{})
	assert reports.len == 1
	assert reports[0].kind == 'unnecessary_mut_receiver'
	assert reports[0].name == 'c'
	assert source[reports[0].start..reports[0].end] == 'c'
	assert source_inspections(source, InspectionOptions{ mut_receiver: false }).len == 0
	interpolation := 'module main\nstruct Counter {}\nfn (mut c Counter) render() { println("\${c.update()}") }\n'
	assert source_inspections(interpolation, InspectionOptions{}).len == 0
}

fn test_source_inspections_share_a_report_budget_across_categories() {
	mut names := []string{}
	mut params := []string{}
	for index in 0 .. 150 {
		names << 'unused_${index}'
		params << 'param_${index} int'
	}
	locals := 'module main\nimport os\nfn work() {\n\t' + names.join(', ') + ' := many_values()\n}\n'
	local_reports := source_inspections(locals, InspectionOptions{})
	assert local_reports.len == max_published_diagnostics
	assert local_reports[0].kind == 'unused_import'
	assert local_reports.filter(it.kind == 'unused_variable').len == max_published_diagnostics - 1
	parameters := 'module main\nimport os\nfn work(' + params.join(', ') + ') {}\n'
	param_reports := source_inspections(parameters, InspectionOptions{ unused_parameter: true })
	assert param_reports.len == max_published_diagnostics
	assert param_reports.filter(it.kind == 'unused_parameter').len == max_published_diagnostics - 1
}

fn test_source_inspections_publish_utf16_ranges_and_standard_unnecessary_tag() {
	uri := path_to_uri(make_unique_temp_path('inspection_encoding', ''))
	source := 'module main\nfn sample(/*🚀*/ missing int) {}\n'
	mut app := App{
		open_files:        {
			uri: source
		}
		position_encoding: .utf16
	}
	app.apply_editor_configuration('{"settings":{"vls":{"inspections":{"unusedParameter":true}}}}')
	result := app.supplement_source_inspections(uri, source, [])
	assert result.len == 1
	assert result[0].range.start == Position{ line: 1, char: 17 }
	assert result[0].range.end == Position{ line: 1, char: 24 }
	assert result[0].code or { '' } == 'unused_parameter'
	assert result[0].source or { '' } == 'vls'
	assert result[0].tags or { []int{} } == [1]
}

fn test_source_inspections_keep_compiler_diagnostics_and_deduplicate_warnings() {
	uri := path_to_uri(make_unique_temp_path('inspection_compiler', ''))
	source := 'module main\nfn work() {\n\tforgotten := 2\n}\n'
	mut app := App{
		open_files: {
			uri: source
		}
	}
	compiler := [LSPDiagnostic{
		range:    LSPRange{ start: Position{ line: 2, char: 1 }, end: Position{ line: 2, char: 10 } }
		message:  'unused variable: `forgotten`'
		severity: 2
		source:   'vlang'
	}]
	assert app.supplement_source_inspections(uri, source, compiler) == compiler
	app.apply_editor_configuration('{"settings":{"vls":{"inspections":{"unusedParameter":false,"unusedVariable":false,"unusedImport":false,"mutReceiver":false}}}}')
	assert app.supplement_source_inspections(uri, source, compiler) == compiler
	assert app.supplement_source_inspections(uri, source, []).len == 0
	app.apply_editor_configuration('{"settings":{"vls":{}}}')
	errors := [LSPDiagnostic{ message: 'invalid expression', severity: 1 }]
	assert app.supplement_source_inspections(uri, source, errors) == errors
	app.open_files.delete(uri)
	assert app.supplement_source_inspections(uri, source, []).len == 0
}

fn test_source_inspections_run_through_diagnostic_publication() {
	uri := path_to_uri(make_unique_temp_path('inspection_publish', ''))
	source := 'module main\nimport os\nfn main() {}\n'
	mut app := App{
		open_files:          {
			uri: source
		}
		open_files_versions: {
			uri: i64(4)
		}
	}
	notification := app.diagnostics_notification_for(uri, source, [])
	assert notification.method == 'textDocument/publishDiagnostics'
	params := json2.decode[PublishDiagnosticsParams](json2.encode(notification.params)) or { panic(err) }
	assert params.uri == uri
	assert params.version or { i64(0) } == 4
	assert params.diagnostics.len == 1
	assert params.diagnostics[0].code or { '' } == 'unused_import'
}
