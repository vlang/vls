module main

import json2
import strconv

// These providers share the editor's negotiated position encoding and the
// existing scope/index helpers. They deliberately leave uncertain expressions
// unannotated instead of manufacturing a type from a name or a literal prefix.
struct PresentationInlineCompletionItem {
	insert_text string @[json: 'insertText']
	range       LSPRange
}

struct PresentationInlineCompletionParams {
	text_document TextDocumentIdentifier @[json: 'textDocument']
	position      Position
}

// Optional fields keep the two LSP InlineValue shapes disjoint on the wire.
struct PresentationInlineValue {
	range                 LSPRange
	text                  ?string
	variable_name         ?string @[json: 'variableName']
	case_sensitive_lookup ?bool   @[json: 'caseSensitiveLookup']
}

struct PresentationInlineValueContext {
	stopped_location LSPRange @[json: 'stoppedLocation']
}

struct PresentationInlineValueParams {
	text_document TextDocumentIdentifier @[json: 'textDocument']
	range         LSPRange
	context       ?PresentationInlineValueContext
}

struct PresentationLensData {
	uri      string
	position Position
	kind     string
}

struct PresentationOptions {
	constant_types              bool = true @[json: 'constantTypes']
	enum_values                 bool = true @[json: 'enumValues']
	range_bounds                bool = true @[json: 'rangeBounds']
	implicit_errors             bool = true @[json: 'implicitErrors']
	anonymous_returns           bool = true @[json: 'anonymousReturns']
	struct_field_names          bool = true @[json: 'structFieldNames']
	struct_field_order          bool = true @[json: 'structFieldOrder']
	reference_lenses            bool = true @[json: 'referenceLenses']
	implementation_lenses       bool = true @[json: 'implementationLenses']
	inheritor_lenses            bool = true @[json: 'inheritorLenses']
	superinterface_lenses       bool = true @[json: 'superinterfaceLenses']
	struct_field_lenses         bool = true @[json: 'structFieldLenses']
	struct_field_lens_threshold int         @[json: 'structFieldLensThreshold']
}

struct PresentationOptionsPatch {
	constant_types              ?bool @[json: 'constantTypes']
	enum_values                 ?bool @[json: 'enumValues']
	range_bounds                ?bool @[json: 'rangeBounds']
	implicit_errors             ?bool @[json: 'implicitErrors']
	anonymous_returns           ?bool @[json: 'anonymousReturns']
	struct_field_names          ?bool @[json: 'structFieldNames']
	struct_field_order          ?bool @[json: 'structFieldOrder']
	reference_lenses            ?bool @[json: 'referenceLenses']
	implementation_lenses       ?bool @[json: 'implementationLenses']
	inheritor_lenses            ?bool @[json: 'inheritorLenses']
	superinterface_lenses       ?bool @[json: 'superinterfaceLenses']
	struct_field_lenses         ?bool @[json: 'structFieldLenses']
	struct_field_lens_threshold ?int  @[json: 'structFieldLensThreshold']
}

fn presentation_options_from_patch(previous PresentationOptions, patch PresentationOptionsPatch) PresentationOptions {
	threshold := patch.struct_field_lens_threshold or { previous.struct_field_lens_threshold }
	return PresentationOptions{
		constant_types:              patch.constant_types or { previous.constant_types }
		enum_values:                 patch.enum_values or { previous.enum_values }
		range_bounds:                patch.range_bounds or { previous.range_bounds }
		implicit_errors:             patch.implicit_errors or { previous.implicit_errors }
		anonymous_returns:           patch.anonymous_returns or { previous.anonymous_returns }
		struct_field_names:          patch.struct_field_names or { previous.struct_field_names }
		struct_field_order:          patch.struct_field_order or { previous.struct_field_order }
		reference_lenses:            patch.reference_lenses or { previous.reference_lenses }
		implementation_lenses:       patch.implementation_lenses or { previous.implementation_lenses }
		inheritor_lenses:            patch.inheritor_lenses or { previous.inheritor_lenses }
		superinterface_lenses:       patch.superinterface_lenses or { previous.superinterface_lenses }
		struct_field_lenses:         patch.struct_field_lenses or { previous.struct_field_lenses }
		struct_field_lens_threshold: if threshold >= 0 {
			threshold
		} else {
			previous.struct_field_lens_threshold
		}
	}
}

fn presentation_settings_patch(params_json string) ?PresentationOptionsPatch {
	decoded := json2.decode_standard[json2.Any](params_json) or { return none }
	if decoded !is map[string]json2.Any {
		return none
	}
	settings := mcp_object_field(decoded, 'settings')
	sectioned := mcp_object_field(settings, 'vls')
	mut presentation := mcp_object_field(sectioned, 'presentation')
	if presentation.len == 0 {
		presentation = mcp_object_field(settings, 'presentation')
	}
	if presentation.len > 0 {
		return json2.decode[PresentationOptionsPatch](json2.encode(presentation)) or { return none }
	}
	return none
}

fn (mut app App) update_presentation_options(params_json string) {
	patch := presentation_settings_patch(params_json)
	mut editor := app.config_store.editor_settings()
	editor.presentation = patch
	app.config_store.set_editor_settings(editor)
	app.presentation_options = if options := patch {
		presentation_options_from_patch(PresentationOptions{}, options)
	} else {
		PresentationOptions{}
	}
}

fn presentation_hint_allowed(category string, options PresentationOptions) bool {
	return match category {
		'constantTypes' { options.constant_types }
		'enumValues' { options.enum_values }
		'rangeBounds' { options.range_bounds }
		'implicitErrors' { options.implicit_errors }
		'anonymousReturns' { options.anonymous_returns }
		'structFieldNames' { options.struct_field_names }
		'structFieldOrder' { options.struct_field_order }
		else { true }
	}
}

fn presentation_before(a Position, b Position) bool {
	return a.line < b.line || (a.line == b.line && a.char < b.char)
}

fn presentation_in_range(at Position, rng LSPRange) bool {
	return !presentation_before(at, rng.start) && !presentation_before(rng.end, at)
}

fn presentation_hint(content string, offset int, label string, kind int, tooltip string, category string, enc PositionEncoding) InlayHint {
	return InlayHint{
		position: byte_offset_to_position(content, offset, enc)
		label:    label
		kind:     kind
		tooltip:  tooltip
		data:     HintResolveData{ category: category }
	}
}

// presentation_inlay_hints extends both compiler and fallback answers. Exact
// duplicates are dropped, preserving compiler-provided information first.
fn (mut app App) presentation_inlay_hints(uri string, content string, rng LSPRange, base []InlayHint) []InlayHint {
	if content == '' {
		return base
	}
	mut candidates := base.clone()
	options := app.presentation_options_for_uri(uri)
	constants := presentation_constant_hints(content, app.position_encoding)
	candidates << constants
	candidates << presentation_enum_hints(content, app.position_encoding)
	candidates << app.presentation_expression_hints(uri, content)
	candidates << app.presentation_struct_hints(uri, content)
	mut out := []InlayHint{}
	mut seen := map[string]bool{}
	for hint in candidates {
		if !presentation_in_range(hint.position, rng) {
			continue
		}
		key := '${hint.position.line}:${hint.position.char}:${hint.label}'
		mut category := if data := hint.data { data.category } else { '' }
		if category == '' && constants.any(it.position == hint.position && it.label == hint.label) {
			category = 'constantTypes'
		}
		if !presentation_hint_allowed(category, options) {
			continue
		}
		if key in seen {
			continue
		}
		seen[key] = true
		out << InlayHint{
			...hint
			data: HintResolveData{ uri: uri, position: hint.position, category: category }
		}
	}
	return out
}

fn presentation_literal_type(expression string) string {
	value := expression.trim_space()
	if typ, count := receiver_scalar_literal(value) {
		if count == value.len {
			return typ
		}
	}
	return ''
}

fn presentation_constant_hints(content string, enc PositionEncoding) []InlayHint {
	lines := content.split_into_lines()
	code := masked_v_code(content).split_into_lines()
	starts := line_start_offsets(content)
	mut hints := []InlayHint{}
	mut in_group := false
	for line, raw in lines {
		line_start := starts[line]
		trimmed := code[line].trim_space().trim_string_left('pub ')
		if trimmed == 'const (' {
			in_group = true
			continue
		}
		if in_group && trimmed == ')' {
			in_group = false
			continue
		}
		if !in_group && !trimmed.starts_with('const ') {
			continue
		}
		assignment := code[line].index('=') or { continue }
		name := code[line][..assignment].trim_space().trim_string_left('pub ')
			.trim_string_left('const ').trim_space()
		if !is_valid_v_identifier_name(name) {
			continue
		}
		// Read the original RHS to retain literal text, stopping at comments
		// using the same scanner that protects strings from comment markers.
		comment := assist_comment_offset(raw[assignment + 1..])
		end := if comment >= 0 { assignment + 1 + comment } else { raw.len }
		typ := presentation_literal_type(raw[assignment + 1..end])
		if typ == '' {
			continue
		}
		column := identifier_index(code[line][..assignment], name)
		if column >= 0 {
			hints << presentation_hint(content, line_start + column + name.len,
				': ${typ}', inlay_hint_kind_type, 'Inferred type of constant `${name}`.', 'constantTypes', enc)
		}
	}
	return hints
}

// Enum values are reported only while every preceding explicit value is a
// known integer. An unknown expression suppresses subsequent inferred values
// until another known expression establishes the sequence again. A flag enum
// counts bit positions; the displayed value is its mask, as in native hover.
fn presentation_enum_hints(content string, enc PositionEncoding) []InlayHint {
	lines := content.split_into_lines()
	code := source_code_lines(content)
	starts := line_start_offsets(content)
	mut hints := []InlayHint{}
	for symbol in parse_document_symbols_from_lines(lines, code) {
		if symbol.kind != sym_kind_enum {
			continue
		}
		line := symbol.range.start.line
		flag := native_hover_type_has_attribute(content, starts[line], 'flag')
		mut next := i64(0)
		mut known := true
		mut values := map[string]i64{}
		for member in symbol.children {
			member_line := member.range.start.line
			text := code[member_line]
			if assignment := text.index('=') {
				value := text[assignment + 1..].trim_space()
				if number := native_hover_integer(value, values, symbol.name.all_before('[')) {
					next = number
					known = true
				} else {
					known = false
				}
			} else if known && (!flag || (next >= 0 && next < 64)) {
				display := if flag { (u64(1) << u32(next)).str() } else { next.str() }
				name_end := member.selection_range.end.char
				hints << presentation_hint(content, starts[member_line] + name_end,
					' = ${display}', inlay_hint_kind_type,
					'Implicit numeric value of `${symbol.name}.${member.name}`.', 'enumValues', enc)
			}
			if known {
				values[member.name] = next
			}
			if next == max_i64 {
				known = false
			} else if known {
				next++
			}
		}
	}
	return hints
}

fn (mut app App) presentation_expression_hints(uri string, content string) []InlayHint {
	masked := masked_v_code(content)
	mut hints := []InlayHint{}
	mut i := 0
	for i < masked.len {
		if i + 1 < masked.len && masked[i..i + 2] == '..' {
			inclusive := i + 2 < masked.len && masked[i + 2] == `.`
			width := if inclusive { 3 } else { 2 }
			// The `..base` struct-update syntax and variadic `...values`
			// have no lower bound and are not ranges.
			if presentation_range_context(masked, i, width) {
				hints << presentation_hint(content, i + width,
					if inclusive { ' <= ' } else { ' < ' }, inlay_hint_kind_parameter,
					if inclusive {
						'The upper bound is included.'
					} else {
						'The upper bound is excluded.'
					},
					'rangeBounds', app.position_encoding)
			}
			i += width
			continue
		}
		if i + 2 <= masked.len && masked[i..i + 2] == 'or'
			&& (i == 0 || !is_ident_char(masked[i - 1]))
			&& (i + 2 == masked.len || !is_ident_char(masked[i + 2])) {
			mut brace := i + 2
			for brace < masked.len && masked[brace].is_space() {
				brace++
			}
			if brace < masked.len && masked[brace] == `{` {
				hints << presentation_hint(content, brace + 1, ' err: IError',
					inlay_hint_kind_type, 'The error branch makes `err` available as an IError.',
					'implicitErrors', app.position_encoding)
			}
		}
		if i + 2 <= masked.len && masked[i..i + 2] == 'fn'
			&& (i == 0 || !is_ident_char(masked[i - 1])) {
			if hint := app.presentation_anonymous_return_hint(uri, content, masked, i) {
				hints << hint
			}
		}
		i++
	}
	return hints
}

fn presentation_range_context(masked string, offset int, width int) bool {
	mut end := offset + width
	for end < masked.len && masked[end].is_space() {
		end++
	}
	if end >= masked.len || masked[end] in [`,`, `)`, `}`, `]`] {
		return false
	}
	// A bracketed slice or a for-in expression supplies the range context.
	// This excludes variadic parameter types/calls and struct-update spreads.
	mut line_start := offset
	for line_start > 0 && masked[line_start - 1] !in [`\n`, `;`] {
		line_start--
	}
	prefix := masked[line_start..offset]
	if prefix.contains('for ') && prefix.contains(' in ') {
		return true
	}
	mut square_depth := 0
	for c in prefix {
		if c == `[` {
			square_depth++
		} else if c == `]` {
			square_depth--
		}
	}
	return square_depth > 0
}

fn (mut app App) presentation_anonymous_return_hint(uri string, content string, masked string, start int) ?InlayHint {
	mut open := start + 2
	for open < masked.len && masked[open].is_space() {
		open++
	}
	if open < masked.len && masked[open] == `[` {
		capture_end := matching_delimiter(masked, open, `[`, `]`)
		if capture_end < 0 {
			return none
		}
		open = capture_end + 1
		for open < masked.len && masked[open].is_space() {
			open++
		}
	}
	if open >= masked.len || masked[open] != `(` {
		return none
	}
	close := matching_delimiter(masked, open, `(`, `)`)
	if close < 0 {
		return none
	}
	mut brace := close + 1
	for brace < masked.len && masked[brace].is_space() {
		brace++
	}
	if brace >= masked.len || masked[brace] != `{` {
		return none // an explicitly written return type needs no hint
	}
	end := matching_delimiter(masked, brace, `{`, `}`)
	if end < 0 {
		return none
	}
	body := masked[brace + 1..end].trim_space()
	if !body.starts_with('return ') || body.contains('{') || body.contains(';') {
		return none
	}
	return_offset := brace + 1 + (masked[brace + 1..end].index('return') or { return none })
	expression := content[return_offset + 'return'.len..end].trim_space()
	if expression.contains('\n') || expression.contains('\r') {
		return none
	}
	mut typ := presentation_literal_type(expression)
	if typ == '' {
		at := byte_offset_to_position(content, end, app.position_encoding)
		typ = app.expression_type(uri, content, expression, at)
	}
	if typ == '' || typ == 'void' {
		return none
	}
	return presentation_hint(content, close + 1, ' ${typ}', inlay_hint_kind_type,
		'Return type inferred from the anonymous function’s single return expression.',
		'anonymousReturns', app.position_encoding)
}

struct PresentationFieldEntry {
	start int
	end   int
}

fn presentation_field_entries(masked string, start int, end int) []PresentationFieldEntry {
	mut entries := []PresentationFieldEntry{}
	mut beginning := start
	mut depth := 0
	for i in start .. end {
		match masked[i] {
			`(`, `[`, `{` { depth++ }
			`)`, `]`, `}` { depth-- }
			`,`, `\n` {
				if depth == 0 {
					entries << PresentationFieldEntry{ start: beginning, end: i }
					beginning = i + 1
				}
			}
			else {}
		}
	}
	entries << PresentationFieldEntry{ start: beginning, end: end }
	return entries
}

fn (mut app App) presentation_struct_hints(uri string, content string) []InlayHint {
	masked := masked_v_code(content)
	mut hints := []InlayHint{}
	// Resolving a type walks and sorts the whole symbol index, and one file
	// repeats the same few literal types: resolve each type once per request.
	mut fields_cache := map[string][]StructDeclaredField{}
	for i, c in masked {
		if c != `{` {
			continue
		}
		span := span_for_brace(masked, i) or { continue }
		fields := fields_cache[span.type_name] or {
			resolved := app.struct_declared_fields(uri, content, span.type_name)
			fields_cache[span.type_name] = resolved
			resolved
		}
		if fields.len == 0 {
			continue
		}
		mut index := 0
		mut previous_order := -1
		for entry in presentation_field_entries(masked, i + 1, span.close_offset) {
			// The original source retains string-only positional values which
			// the masked scanner intentionally turns into spaces.
			raw := content[entry.start..entry.end]
			text := raw.trim_space()
			if text == '' || text.starts_with('//') || text.starts_with('/*') {
				continue
			}
			at := entry.start + raw.len - raw.trim_left(' \t\r\n').len
			code := masked[entry.start..entry.end].trim_space()
			if code.starts_with('..') {
				break
			}
			if colon := code.index(':') {
				name := code[..colon].trim_space()
				order := fields.map(it.name).index(name)
				if order >= 0 && order < previous_order {
					hints << presentation_hint(content, at, '#${order + 1} ',
						inlay_hint_kind_parameter,
						'`${name}` is field ${order + 1} in `${span.type_name}` declaration order.',
						'structFieldOrder', app.position_encoding)
				}
				previous_order = order
			} else if index < fields.len {
				field := fields[index]
				hints << presentation_hint(content, at, '${field.name}: ',
					inlay_hint_kind_parameter, 'Positional field `${field.name} ${field.declared_type}`.',
					'structFieldNames', app.position_encoding)
			}
			index++
		}
	}
	return hints
}

fn (mut app App) handle_inlay_hint_resolve(request Request) Response {
	hint := json2.decode[InlayHint](request.params) or {
		return Response{ id: request.id, result: 'null' }
	}
	mut tooltip := hint.tooltip or { '' }
	if tooltip == '' {
		tooltip = if hint.kind == inlay_hint_kind_parameter {
			'Parameter or field name: ${hint.label.trim_space()}'
		} else {
			'Inferred type: ${hint.label.trim_space().trim_string_left(': ')}'
		}
	}
	if data := hint.data {
		if hover := app.hover_at(data.uri, data.position) {
			if hover.contents.value != '' && !tooltip.contains(hover.contents.value) {
				tooltip += '\n\n' + hover.contents.value
			}
		}
	}
	return Response{ id: request.id, result: InlayHint{ ...hint, tooltip: tooltip } }
}

// Inline completion offers local names already visible at the cursor. It does
// not send source to a model or invent a whole expression. Returning suffix
// edits avoids duplicating the prefix or an existing remainder of the token.
fn (mut app App) handle_inline_completion(request Request) Response {
	params := json2.decode[PresentationInlineCompletionParams](request.params) or {
		return Response{ id: request.id, result: []PresentationInlineCompletionItem{} }
	}
	content := app.index_source_for(params.text_document.uri) or { '' }
	return Response{
		id:     request.id
		result: app.presentation_inline_completions(content, params.position)
	}
}

fn (app &App) presentation_inline_completions(content string, position Position) []PresentationInlineCompletionItem {
	lines := content.split_into_lines()
	if position.line < 0 || position.line >= lines.len || position.char < 0 {
		return []PresentationInlineCompletionItem{}
	}
	raw := lines[position.line]
	column := encoded_col_to_byte(raw, position.char, app.position_encoding)
	if byte_to_encoded_col(raw, column, app.position_encoding) != position.char {
		return []PresentationInlineCompletionItem{}
	}
	mut start := column
	for start > 0 && is_ident_char(raw[start - 1]) {
		start--
	}
	if start == column || previous_nonspace_byte(raw, start) == int(`.`) {
		return []PresentationInlineCompletionItem{}
	}
	prefix := raw[start..column]
	if !is_valid_v_identifier_name(prefix) {
		return []PresentationInlineCompletionItem{}
	}
	// A token may continue after the cursor, so inspect the masked line too.
	code := masked_v_code(content).split_into_lines()[position.line]
	if start + prefix.len > code.len || code[start..column] != prefix {
		return []PresentationInlineCompletionItem{}
	}
	mut end := column
	for end < raw.len && is_ident_char(raw[end]) {
		end++
	}
	mut names := []string{}
	for binding in app.local_scope_bindings(content, position) {
		if binding.name.starts_with(prefix) && binding.name != prefix && binding.name !in names
			&& binding.name != raw[start..end] {
			names << binding.name
		}
	}
	names.sort()
	mut items := []PresentationInlineCompletionItem{}
	for name in names {
		if items.len == 20 {
			break
		}
		items << PresentationInlineCompletionItem{
			insert_text: name[prefix.len..]
			range:       LSPRange{
				start: position
				end:   Position{ line: position.line, char: byte_to_encoded_col(raw, end, app.position_encoding) }
			}
		}
	}
	return items
}

fn (mut app App) handle_presentation_inline_value(request Request) Response {
	params := json2.decode[PresentationInlineValueParams](request.params) or {
		return Response{ id: request.id, result: []PresentationInlineValue{} }
	}
	content := app.index_source_for(params.text_document.uri) or { '' }
	if context := params.context {
		return Response{
			id:     request.id
			result: app.presentation_debug_values(content, params.range, context.stopped_location.end)
		}
	}
	// Older clients omit debug context. Preserve their existing type-text
	// result, correcting its byte columns for the negotiated encoding.
	legacy := app.handle_inline_value(request)
	mut values := []PresentationInlineValue{}
	if legacy.result is []InlineValueText {
		lines := content.split_into_lines()
		for value in legacy.result as []InlineValueText {
			values << PresentationInlineValue{
				range: encode_range_chars(value.range, lines, app.position_encoding)
				text:  value.text
			}
		}
	}
	return Response{ id: request.id, result: values }
}

fn (app &App) presentation_debug_values(content string, rng LSPRange, stopped Position) []PresentationInlineValue {
	lines := content.split_into_lines()
	if stopped.line < 0 || stopped.line >= lines.len || stopped.char < 0 {
		return []PresentationInlineValue{}
	}
	bindings := app.local_scope_bindings_in_lines(lines, stopped)
	occurrences := extract_identifier_occurrences(content, app.position_encoding)
	mut values := []PresentationInlineValue{}
	mut seen := map[string]bool{}
	for index := bindings.len - 1; index >= 0; index-- {
		binding := bindings[index]
		if binding.name == '_' || binding.name in seen {
			continue
		}
		seen[binding.name] = true
		mut found := false
		mut chosen := LSPRange{}
		if binding.column < 0 {
			if parameter := presentation_parameter_range(content, binding, app.position_encoding) {
				if presentation_in_range(parameter.start, rng)
					&& !presentation_before(stopped, parameter.end) {
					values << PresentationInlineValue{
						range:                 parameter
						variable_name:         binding.name
						case_sensitive_lookup: true
					}
					continue
				}
			}
		}
		for occurrence in occurrences[binding.name] or { []TokenOccurrence{} } {
			position := Position{ line: occurrence.line, char: occurrence.start_char }
			end := Position{ line: occurrence.line, char: occurrence.end_char }
			if !presentation_in_range(position, rng) || presentation_before(stopped, end)
				|| occurrence.line < binding.line {
				continue
			}
			byte := encoded_col_to_byte(lines[occurrence.line], occurrence.start_char,
				app.position_encoding)
			if byte > 0 && lines[occurrence.line][byte - 1] == `.` {
				continue
			}
			// Prefer the declaration. A parameter has no cached column; the
			// first same-named token on its signature is its declaration.
			if occurrence.line == binding.line && binding.column >= 0 && byte == binding.column {
				chosen = LSPRange{ start: position, end: end }
				found = true
				break
			}
			visible := app.local_scope_bindings_in_lines(lines, end)
			mut same := false
			for candidate := visible.len - 1; candidate >= 0; candidate-- {
				if visible[candidate].name == binding.name {
					same = visible[candidate].line == binding.line
						&& visible[candidate].column == binding.column
					break
				}
			}
			if same {
				chosen = LSPRange{ start: position, end: end }
				found = true
			}
		}
		if found {
			values << PresentationInlineValue{
				range:                 chosen
				variable_name:         binding.name
				case_sensitive_lookup: true
			}
		}
	}
	return values
}

fn presentation_parameter_range(content string, binding LocalBinding, enc PositionEncoding) ?LSPRange {
	starts := line_start_offsets(content)
	if binding.line < 0 || binding.line >= starts.len {
		return none
	}
	start := starts[binding.line]
	masked := masked_v_code(content)
	brace := masked[start..].index('{') or { return none }
	header := masked[start..start + brace]
	fn_at := last_fn_keyword_index(header)
	if fn_at < 0 {
		return none
	}
	mut depth := 0
	mut i := fn_at + 2
	for i < header.len {
		if header[i] == `(` {
			depth++
		} else if header[i] == `)` {
			depth--
		}
		if depth > 0 && is_ident_char(header[i]) {
			beginning := i
			for i < header.len && is_ident_char(header[i]) {
				i++
			}
			if header[beginning..i] == binding.name {
				return LSPRange{
					start: byte_offset_to_position(content, start + beginning, enc)
					end:   byte_offset_to_position(content, start + i, enc)
				}
			}
			continue
		}
		i++
	}
	return none
}

fn (mut app App) presentation_code_lenses(uri string, content string) []CodeLens {
	if !app.code_lens_options_for_uri(uri).enabled {
		return []CodeLens{}
	}
	lines := content.split_into_lines()
	symbols := encode_document_symbols(parse_document_symbols(content), lines, app.position_encoding)
	options := app.presentation_options_for_uri(uri)
	mut lenses := []CodeLens{}
	for symbol in symbols {
		if symbol.kind !in [sym_kind_function, sym_kind_method, sym_kind_struct, sym_kind_interface,
			sym_kind_enum, sym_kind_constant] {
			continue
		}
		if options.reference_lenses {
			range := reference_lens_range(symbol)
			lenses << CodeLens{
				range: range
				data:  json2.encode(PresentationLensData{
					uri:      uri
					position: range.start
					kind:     'references'
				})
			}
		}
		if symbol.kind == sym_kind_interface && options.implementation_lenses {
			lenses << CodeLens{
				range: symbol.selection_range
				data:  json2.encode(PresentationLensData{
					uri:      uri
					position: symbol.selection_range.start
					kind:     'implementations'
				})
			}
		}
		if symbol.kind in [sym_kind_struct, sym_kind_interface] {
			kinds := if symbol.kind == sym_kind_interface {
				['inheritors', 'superinterfaces']
			} else {
				['superinterfaces']
			}
			for kind in kinds {
				if (kind == 'inheritors' && !options.inheritor_lenses)
					|| (kind == 'superinterfaces' && !options.superinterface_lenses) {
					continue
				}
				lenses << CodeLens{
					range: symbol.selection_range
					data:  json2.encode(PresentationLensData{
						uri:      uri
						position: symbol.selection_range.start
						kind:     kind
					})
				}
			}
		}
		if symbol.kind == sym_kind_struct && options.struct_field_lenses {
			fields := symbol.children.filter(it.kind == sym_kind_field)
			if fields.len < options.struct_field_lens_threshold {
				continue
			}
			lenses << CodeLens{
				range:   symbol.selection_range
				command: Command{
					title:     '${fields.len} fields'
					command:   'vls.showFields'
					arguments: [json2.Any(uri), json2.Any(symbol.selection_range.start.line.str()),
						json2.Any(symbol.selection_range.start.char.str())]
				}
			}
		}
	}
	return lenses
}

const navigation_lens_max_index_files = 64

// Editors resolve visible lenses without user input. Use small, ready scopes
// for counts so inspecting an imported file never triggers a recursive walk on
// the request loop. The command still runs the full lookup when clicked.
fn (mut app App) navigation_lens_index(uri string) ?[]string {
	if app.workspace_roots.len > 0 && app.workspace_root_containing(uri_to_path(uri)) == '' {
		return none
	}
	scope := app.index_scope_for_uri(uri)
	app.ensure_index_scope_for_request(scope)
	if (scope.recursive && (scope.dir !in app.indexed_dirs || app.index_dir_needs_refresh(scope.dir)))
		|| !app.index_is_complete_for_scope(scope) {
		return none
	}
	mut uris := []string{}
	for indexed_uri, _ in app.symbol_index {
		if uri_is_in_index_scope(indexed_uri, scope) {
			if uris.len == navigation_lens_max_index_files {
				return none
			}
			uris << indexed_uri
		}
	}
	uris.sort()
	return uris
}

fn (mut app App) resolve_presentation_code_lens(lens CodeLens) CodeLens {
	data_text := lens.data or { return lens }
	data := json2.decode[PresentationLensData](data_text) or { return lens }
	if data.kind !in ['references', 'implementations', 'inheritors', 'superinterfaces'] || data.uri == '' {
		return lens
	}
	if data.kind == 'references' {
		matches := if uris := app.navigation_lens_index(data.uri) {
			app.reference_lens_matches(data, lens.range, uris)
		} else {
			none
		}
		return CodeLens{
			...lens
			command: app.reference_lens_command(data, matches)
		}
	}
	command := match data.kind {
		'inheritors' { 'vls.showInheritors' }
		'superinterfaces' { 'vls.showSuperinterfaces' }
		else { 'vls.showImplementations' }
	}
	args := [data.uri, data.position.line.str(), data.position.char.str()]
	title := if _ := app.navigation_lens_index(data.uri) {
		locations := app.presentation_lens_locations(command, args)
		'${locations.len} ${data.kind}'
	} else {
		'Find ${data.kind}'
	}
	return CodeLens{
		...lens
		command: Command{
			title:     title
			command:   command
			arguments: args.map(json2.Any(it))
		}
	}
}

fn (mut app App) presentation_lens_locations(command string, arguments []string) []Location {
	if arguments.len != 3 {
		return []Location{}
	}
	line := strconv.atoi(arguments[1]) or { return []Location{} }
	character := strconv.atoi(arguments[2]) or { return []Location{} }
	if line < 0 || character < 0 {
		return []Location{}
	}
	position := Position{ line: line, char: character }
	uri := arguments[0]
	if command == 'vls.showReferences' {
		response := app.find_references(Request{
			params: json2.encode(ReferenceParams{
				text_document: TextDocumentIdentifier{ uri: uri }
				position:      position
				context:       ReferenceContext{ include_declaration: false }
			})
		})
		if response.result is []Location {
			return response.result as []Location
		}
	} else if command == 'vls.showFields' {
		mut locations := []Location{}
		for symbol in app.index_doc_symbols(uri) {
			if symbol.kind == sym_kind_struct && symbol.selection_range.start == position {
				for field in symbol.children {
					if field.kind == sym_kind_field {
						locations << Location{ uri: uri, range: field.selection_range }
					}
				}
			}
		}
		return locations
	} else if command == 'vls.showImplementations' {
		return app.implementation_locations_at(uri, position)
	} else if command in ['vls.showInheritors', 'vls.showSuperinterfaces'] {
		return app.interface_hierarchy_locations(uri, position, command == 'vls.showSuperinterfaces')
	}
	return []Location{}
}
