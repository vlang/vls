module main

import json2
import os
import time

// Resolver fixture tests. Each fixture is a single-file module: the resolver
// operates only on a file's own declarations, so a fixture is self-contained and
// needs no compiler. The assertions read type_idx/mod_bits exactly as the
// encoder would; spans are covered separately.

// sem_test_resolve is the file-only resolution pipeline used by the fixtures:
// lex, build facts, classify, then correct provisional tokens from the file's
// own module table. It lives in _test scope (the caller-visible
// `resolve_file_tokens` wrapper was removed from production), so the production
// build never compiles it and no "unused function" notice is emitted.
fn sem_test_resolve(content string) []SemToken {
	s := build_stage_local(content)
	mut r := new_resolver(build_module_table(&s.facts), s.lines)
	return r.correct(&s.facts, s.local, s.lines)
}

// sem_r_find returns every token of `name` on `line` in `tokens`.
fn sem_r_find(tokens []SemToken, lines []string, line int, name string) []SemToken {
	l := if line < lines.len { lines[line] } else { '' }
	return tokens.filter(it.line == line && l[it.start..it.start + it.length] == name)
}

// A type conversion `Type(...)` where Type is a lowercase-named file type
// resolves as `type`, not as a `function` call.
fn test_resolver_type_conversion_call() {
	content := 'struct widget { x int }\n' +
		'fn build() { w := widget{5}\n\tz := widget(w) }\n'
	lines := content.split_into_lines()
	without := tokenize_v_source(content)
	with := sem_test_resolve(content)
	// The conversion `widget(w)` on line 2 must be `type`, not `function`.
	conv := sem_r_find(with, lines, 2, 'widget')
	assert conv.len == 1, 'one widget on line 2, got ${conv.len}'
	assert conv[0].type_idx == sem_tok_type, 'type conversion `widget(` resolves as type'
	base := sem_r_find(without, lines, 2, 'widget')
	assert base.len == 1 && base[0].type_idx == sem_tok_function, 'baseline conversion is a function'
}

// A bare reference to a file function (as a value, without a call) is promoted
// from a `variable` to a `function`.
fn test_resolver_bare_function_reference() {
	content := 'fn helper() {}\n' +
		'fn main() { f := helper }\n'
	lines := content.split_into_lines()
	tokens := sem_test_resolve(content)
	use := sem_r_find(tokens, lines, 1, 'helper')
	assert use.len == 1, 'one helper use, got ${use.len}'
	assert use[0].type_idx == sem_tok_function, 'bare `helper` reference is a function'
}

// resolve_bare treats a file const as a constant and a file global as a global,
// from the file's own module table alone.
fn test_resolver_bare_const_and_global() {
	content := 'const MaxValue = 10\n' +
		'__global counter int\n' +
		'fn main() {}\n'
	lines := content.split_into_lines()
	lexed, _ := lex_v_source(content)
	facts := build_file_facts(lines, lexed)
	mut r := new_resolver(build_module_table(&facts), lines)
	const_info := r.resolve_bare('MaxValue') or {
		assert false, 'MaxValue not resolved'
		SemSymbol{}
	}
	assert const_info.class == .constant, 'MaxValue resolves as a constant'
	global_info := r.resolve_bare('counter') or {
		assert false, 'counter not resolved'
		SemSymbol{}
	}
	assert global_info.class == .global, 'counter resolves as a global'
	assert global_info.mutable, 'a file global is mutable'
	unknown := r.resolve_bare('not_a_symbol')
	assert unknown == none, 'an unknown name resolves to none'
}

// A bare call to an unresolved name — a stdlib, imported or sibling function the
// file's own module table does not know — keeps the heuristic `function` kind. It
// must not be demoted to a `type` just because the fallback SemSymbol{} defaults
// to class `.typ` (contract sem_resolve.v:8-13): only a real resolved `.typ`
// answer demotes.
fn test_resolver_unresolved_bare_call_keeps_function() {
	content := "fn main() { println('x') }\n"
	lines := content.split_into_lines()
	without := tokenize_v_source(content)
	with := sem_test_resolve(content)
	// Baseline: `println(` is a function call.
	base := sem_r_find(without, lines, 0, 'println')
	assert base.len == 1 && base[0].type_idx == sem_tok_function, 'baseline println is a function'
	// `println` is not in the file's module table, so resolution must leave the
	// heuristic kind in place instead of demoting it to a type.
	use := sem_r_find(with, lines, 0, 'println')
	assert use.len == 1, 'one println token, got ${use.len}'
	assert use[0].type_idx == sem_tok_function, 'unresolved bare call keeps the function kind'
}

// A bare call to a lowercase-named declared type still demotes to `type`: the
// resolver has a real `.typ` answer for it. This complements the unresolved-call
// test above and guards the `.typ`-only demotion path.
fn test_resolver_unresolved_call_keeps_function_but_type_demotes() {
	content := 'struct widget { x int }\n' +
		'fn main() { w := widget{5}\n\t_ = widget(w)\n\tunknown_call(w) }\n'
	lines := content.split_into_lines()
	without := tokenize_v_source(content)
	with := sem_test_resolve(content)
	// `widget(w)` is a type conversion: resolves as `type`.
	conv := sem_r_find(with, lines, 2, 'widget')
	assert conv.len == 1 && conv[0].type_idx == sem_tok_type, 'widget(w) demotes to type'
	base := sem_r_find(without, lines, 2, 'widget')
	assert base.len == 1 && base[0].type_idx == sem_tok_function, 'baseline widget(w) is a function'
	// `unknown_call(w)` is not declared anywhere, so it stays a function.
	uc := sem_r_find(with, lines, 3, 'unknown_call')
	assert uc.len == 1 && uc[0].type_idx == sem_tok_function, 'unresolved bare call stays a function'
}

// A reference to a file const keeps its `variable` kind and gains the constant
// modifier through the classifier's bound path.
fn test_resolver_const_reference_stable() {
	content := 'const MaxValue = 10\n' +
		'fn main() { n := MaxValue }\n'
	lines := content.split_into_lines()
	a := tokenize_v_source(content)
	b := sem_test_resolve(content)
	// The resolver must not change a bound const reference's span or kind.
	use_a := sem_r_find(a, lines, 1, 'MaxValue')
	use_b := sem_r_find(b, lines, 1, 'MaxValue')
	assert use_a.len == use_b.len && use_a.len == 1, 'one MaxValue reference each pass'
	assert use_a[0].type_idx == use_b[0].type_idx, 'resolver keeps the const kind stable'
	assert use_a[0].mod_bits == use_b[0].mod_bits, 'resolver keeps the const modifier stable'
}

// A reference to a file global keeps its modifier through the resolve pass.
fn test_resolver_global_reference_stable() {
	content := '__global counter int\n' +
		'fn main() { counter++ }\n'
	lines := content.split_into_lines()
	a := tokenize_v_source(content)
	b := sem_test_resolve(content)
	use_a := sem_r_find(a, lines, 1, 'counter')
	use_b := sem_r_find(b, lines, 1, 'counter')
	assert use_a.len == 1 && use_b.len == 1, 'one counter reference each pass'
	assert use_b[0].mod_bits & sem_mod_mutable != 0, 'global use carries the mutable modifier'
	assert use_a[0].mod_bits == use_b[0].mod_bits, 'resolver keeps the global modifier stable'
}

// A method call on a receiver typed as a file struct stays a `method` (the
// heuristic already said method, and the module table confirms it).
fn test_resolver_method_call_keeps_method() {
	content := 'struct Vec2 { x int\n y int }\n' +
		'fn (v Vec2) mag() int { return 0 }\n' +
		'fn main() { p := Vec2{0, 0}\n\tq := p.mag() }\n'
	lines := content.split_into_lines()
	tokens := sem_test_resolve(content)
	use := sem_r_find(tokens, lines, 4, 'mag')
	assert use.len == 1, 'one mag() call, got ${use.len}'
	assert use[0].type_idx == sem_tok_method, 'method call `p.mag()` stays a method'
}

// A callable field `.callback(...)`, where `callback` is a file struct field,
// resolves as a `property` and not a `method`.
fn test_resolver_callable_field_is_property() {
	content := 'struct Handler { callback fn () }\n' +
		'fn main() { h := Handler{}\n\th.callback() }\n'
	lines := content.split_into_lines()
	without := tokenize_v_source(content)
	with := sem_test_resolve(content)
	use := sem_r_find(with, lines, 2, 'callback')
	assert use.len == 1, 'one callback() call, got ${use.len}'
	assert use[0].type_idx == sem_tok_field, 'callable field `.callback()` is a field'
	base := sem_r_find(without, lines, 2, 'callback')
	assert base.len == 1 && base[0].type_idx == sem_tok_method, 'baseline callback() is a method'
}

// A method reference without a call (`.method` as a value) is promoted from a
// `property` to a `method`.
fn test_resolver_method_reference_is_method() {
	content := 'struct Vec2 { x int\n y int }\n' +
		'fn (v Vec2) mag() int { return 0 }\n' +
		'fn main() { p := Vec2{0, 0}\n\tq := p.mag }\n'
	lines := content.split_into_lines()
	without := tokenize_v_source(content)
	with := sem_test_resolve(content)
	use := sem_r_find(with, lines, 4, 'mag')
	assert use.len == 1, 'one mag reference, got ${use.len}'
	assert use[0].type_idx == sem_tok_method, 'method reference `.mag` is a method'
	base := sem_r_find(without, lines, 4, 'mag')
	assert base.len == 1 && base[0].type_idx == sem_tok_field, 'baseline `.mag` is a field'
}

// A field access on a receiver typed as a file struct is a `property`. The
// classifier already gives `.x` (no call parens) a `property`, so the resolver
// keeps it stable. (The analogous callable-field and method-reference swaps are
// covered above; `mut:` field mutability is an app-aware concern.)
fn test_resolver_field_access_is_property() {
	content := 'struct Vec2 { mut:\n\tx int\n}\n' +
		'fn (v Vec2) set() { v.x = 1 }\n'
	lines := content.split_into_lines()
	tokens := sem_test_resolve(content)
	use := sem_r_find(tokens, lines, 3, 'x')
	assert use.len == 1, 'one x access, got ${use.len}'
	assert use[0].type_idx == sem_tok_field, 'field access `.x` is a field'
}

// The resolver never re-spans: token positions and lengths are byte-identical
// to the resolver-free tokenizer for the same content.
fn test_resolver_preserves_spans() {
	content := 'const Accel = 2\n' +
		'struct Body { cb fn () }\n' +
		'fn (b Body) vel() {}\n' +
		'fn main() { x := Accel\n\ty := b.vel() }\n'
	a := tokenize_v_source(content)
	b := sem_test_resolve(content)
	assert a.len == b.len, 'same token count, got ${a.len} vs ${b.len}'
	for i in 0 .. a.len {
		assert a[i].line == b[i].line, 'line ${i}'
		assert a[i].start == b[i].start, 'start ${i}'
		assert a[i].length == b[i].length, 'length ${i}'
	}
}

// ============================================================================
// Merged from sem_resolve_arg_mut_test.v
// ============================================================================
// Bug 2 (follow-up fix): a `mut:` field accessed on an
// IMMUTABLE `:=` local becomes a function-call ARGUMENT (`f := new_fixture()`
// then `uses(mut f.app, f.main_uri)`). The bare receiver's binding type is
// mis-derived by the facts builder as the constructor *function name*
// (`new_fixture`, not `Path`), so when that becomes the resolver's `owner` a
// call to `resolve_member_app` finds no member and the field's declared `mut:`
// mutability is silently dropped (k7:m0) even though the `mut` argument and the
// `mut:` field should stay mutable.
//
// Root cause fixed here lives in the resolver (sem_resolve.v, `correct_app`):
// the member branch trusted a non-empty `receiver_type_of` result without
// checking that it actually resolves a member, so an immutable local whose
// `:=` initializer was a function call never fell through to the index-aware
// `expression_type` path that derives the real struct type. The branch now falls
// back to that path when the binding-derived owner resolves nothing, so a `mut:`
// field access on such a local is deterministic and honors the field's declared
// mutability in every indexed state.
const sem_arg_mut_source = 'module main

import os

struct Rokkit {
mut:
	app  &App
	root string
}

fn mk_rokkit(root string) Rokkit {
	mut f := Rokkit{
		app:  &App{
			text:       ""
			open_files: map[string]string{}
		}
		root: root
	}
	return f
}

fn run_app(mut app App, uri string, content string) []SemToken {
	s := build_stage_local(content)
	return resolve_local(mut app, uri, content, "full", &s)
}

fn harm(title string) {
	f := mk_rokkit(os.join_path(os.vtmp_dir(), title))
	tokens := run_app(mut f.app, f.root, title)
	println(tokens)
}
'

// Line layout (0-based): `module main`=0; (blank)=1; `import os`=2;
// `struct Rokkit {`=4; `mut:`=5; `app  &App`=6; `root string`=7; `}`=8;
// `fn mk_rokkit`=10; `mut f := Rokkit{`=11; `app:  &App{`=12;
// `}`=15; `root: root`=16; `return f`=18; `}`=19; `fn run_app`=21;
// `fn harm`=26; `f := mk_rokkit(...)`=27;
// `tokens := run_app(mut f.app, f.root, ...)`=28.
const sem_arg_mut_use_line = 28

// Untyped copy of a decoded LSP token, scoped to this file.
struct ArgDecoded {
mut:
	line   int
	start  int
	length int
	type   int
	mods   int
}

fn sem_arg_mut_directory(label string) string {
	return os.join_path(os.temp_dir(),
		'vls_argmut_${os.getpid()}_${label}_${time.now().unix_nano()}')
}

// sem_arg_mut_app returns an App shaped like a real server so the internal
// pipeline and the real handler run over the same document and index state.
fn sem_arg_mut_app(root string) App {
	return App{
		temp_dir:            root
		workspace_roots:     [root]
		position_encoding:   .utf16
		suppress_lsp_output: true
		open_files:          map[string]string{}
		symbol_index:        map[string]IndexEntry{}
	}
}

// sem_arg_mut_write writes the source to disk in `root` and returns its URI.
fn sem_arg_mut_write(root string, source string) string {
	os.mkdir_all(root) or { panic('mkdir root: ${err}') }
	main_uri := path_to_uri(os.join_path(root, 'main.v'))
	os.write_file(os.join_path(root, 'main.v'), source) or { panic('write main.v: ${err}') }
	return main_uri
}

// sem_arg_mut_seed_project_scope indexes unrelated sibling files into the same
// directory, reproducing the "project-scope" state that used to flip the answer.
fn sem_arg_mut_seed_project_scope(mut app App, root string) {
	for i in 0 .. 8 {
		sib := 'module main\n\ntype Tag${i} = int\n\nstruct Zap${i} {\npub mut:\n\ta int\n\tb string\n}\n'
		sib_uri := path_to_uri(os.join_path(root, 'extra${i}.v'))
		os.write_file(os.join_path(root, 'extra${i}.v'), sib) or { panic('write sib: ${err}') }
		app.symbol_index[sib_uri] = build_index_entry(sib, app.position_encoding, sib.hash())
	}
}

// sem_arg_mut_dict types decoded tokens on `line` into member -> (type, mods).
fn sem_arg_mut_dict(decoded []ArgDecoded, line int, content string) map[string]ArgDecoded {
	lines := content.split_into_lines()
	mut m := map[string]ArgDecoded{}
	if line < 0 || line >= lines.len {
		return m
	}
	line_txt := lines[line]
	for t in decoded {
		if t.line != line {
			continue
		}
		if t.start < 0 || t.start + t.length > line_txt.len {
			continue
		}
		w := line_txt[t.start..t.start + t.length]
		m[w] = t
	}
	return m
}

fn sem_arg_mut_is_property_mutable(t ArgDecoded) bool {
	return t.type == sem_tok_field && (t.mods & sem_mod_mutable) != 0
}

// A per-state parameter for the "isolated vs project-scope" comparison.
struct ArgState {
	label         string
	with_siblings bool
}

// The internal pipeline must mark the `mut:` fields mutable on the immutable
// `:=` local `f` in an arg context, identically in the isolated (no siblings)
// and project-scope (extra indexed siblings folded) states.
fn test_semantic_tokens_arg_mut_internal_pipeline_both_states() {
	states := [ArgState{ label: 'isolated' }, ArgState{ label: 'project', with_siblings: true }]
	for st in states {
		root := sem_arg_mut_directory(st.label)
		defer { os.rmdir_all(root) or {} }
		mut app := sem_arg_mut_app(root)
		main_uri := sem_arg_mut_write(root, sem_arg_mut_source)
		if st.with_siblings {
			sem_arg_mut_seed_project_scope(mut app, root)
		}
		app.open_files[main_uri] = sem_arg_mut_source

		tokens := app.semantic_tokens_for(main_uri, sem_arg_mut_source, 'full')
		d := sem_arg_mut_dict_of(tokens, sem_arg_mut_use_line, sem_arg_mut_source)
		assert d['app'].type_idx == sem_tok_field, '${st.label}: arg field app is a field'
		assert d['app'].mod_bits & sem_mod_mutable != 0, '${st.label}: arg field app is mutable (k7:m4)'
		assert d['root'].type_idx == sem_tok_field, '${st.label}: arg field root is a field'
		assert d['root'].mod_bits & sem_mod_mutable != 0, '${st.label}: arg field root is mutable (k7:m4)'
	}
}

// sem_arg_mut_dict_of maps decoded SemTokens on a line into member -> decoded.
fn sem_arg_mut_dict_of(tokens []SemToken, line int, content string) map[string]SemToken {
	lines := content.split_into_lines()
	mut m := map[string]SemToken{}
	if line < 0 || line >= lines.len {
		return m
	}
	line_txt := lines[line]
	for t in tokens {
		if t.line != line {
			continue
		}
		end := t.start + t.length
		if end <= line_txt.len {
			w := line_txt[t.start..end]
			m[w] = t
		}
	}
	return m
}

// The real `handle_semantic_tokens` handler must encode the same mutability in
// both the isolated and project-scope states, and must not leak a `declaration`
// modifier onto the member-use line.
fn test_semantic_tokens_arg_mut_real_handler_both_states() {
	states := [ArgState{ label: 'isolated' }, ArgState{ label: 'project', with_siblings: true }]
	for st in states {
		root := sem_arg_mut_directory(st.label)
		defer { os.rmdir_all(root) or {} }
		mut app := sem_arg_mut_app(root)
		main_uri := sem_arg_mut_write(root, sem_arg_mut_source)
		if st.with_siblings {
			sem_arg_mut_seed_project_scope(mut app, root)
		}
		app.open_files[main_uri] = sem_arg_mut_source

		resp := app.handle_semantic_tokens(Request{
			id:     601
			method: 'textDocument/semanticTokens/full'
			params: json2.encode(SemanticTokensParams{
				text_document: TextDocumentIdentifier{ uri: main_uri }
			},
				escape_unicode: true
			)
		})
		assert resp.id == 601
		assert resp.result is SemanticTokens
		tokens := resp.result as SemanticTokens
		assert tokens.data.len > 0, '${st.label}: full handler returns tokens'

		decoded := sem_arg_mut_decode(tokens.data)
		d := sem_arg_mut_dict(decoded, sem_arg_mut_use_line, sem_arg_mut_source)
		assert sem_arg_mut_is_property_mutable(d['app']), '${st.label}: handler arg field app is mutable (k7:m4)'
		assert sem_arg_mut_is_property_mutable(d['root']), '${st.label}: handler arg field root is mutable (k7:m4)'

		// No declaration modifier leaks onto the member-use line.
		for t in decoded {
			if t.line == sem_arg_mut_use_line {
				assert t.mods & sem_mod_declaration == 0, '${st.label}: no declaration leaks onto member-use'
			}
		}
	}
}

// sem_arg_mut_decode expands the delta-encoded LSP token array into absolute
// (line, start, length, type, mod) tuples.
fn sem_arg_mut_decode(data []int) []ArgDecoded {
	mut out := []ArgDecoded{}
	mut line := 0
	mut start := 0
	for i := 0; i + 4 < data.len; i += 5 {
		line += data[i]
		start = if data[i] == 0 { start + data[i + 1] } else { data[i + 1] }
		out << ArgDecoded{
			line:   line
			start:  start
			length: data[i + 2]
			type:   data[i + 3]
			mods:   data[i + 4]
		}
	}
	return out
}

// ============================================================================
// Merged from sem_resolve_enum_test.v
// ============================================================================
// Regression test for the sem-tok classification bug reported against
// dreamer-lib/miniaudio/device.v: enum values whose enums are declared in a
// SIBLING FILE of the same module (miniaudio.c.v) were highlighted as `field`
// instead of `enumMember`.
//
// device.v uses bare shorthand enum values (`.playback`, `.capture`, `.u8`,
// `.success`) with no explicit type prefix. The enums that own them
// (ma_device_type, ma_format, ma_result) are declared in miniaudio.c.v, so the
// current file's FileFacts (and thus its module table) cannot answer them. The
// resolver must consult the cross-file enum-owner/enum-members maps folded from
// the sibling entry in resolve_local's app resolve context.

const resm_enum_miniaudio_c = 'module miniaudio

pub type Result = ma_result
pub type DeviceType = ma_device_type

enum ma_result {
	success
	error
}

enum ma_device_type {
	playback
	capture
}

enum ma_format {
	u8
	s16
	f32
}

pub struct MADevice {
pub mut:
	type ma_device_type
}
'

const resm_enum_device = 'module miniaudio

pub struct Device {
	MADevice
}

pub fn (d &Device) run() ! {
	result := C.ma_device_init()
	if result != .success {
		return
	}
	match d.type {
		.playback {}
		.capture {}
		else {}
	}
	format := ma_format.u8
	match format {
		.u8 {}
		.s16 {}
		else {}
	}
}
'

fn resm_enum_word(t SemToken, content string) string {
	lines := content.split_into_lines()
	if t.line < 0 || t.line >= lines.len || t.length <= 0 {
		return ''
	}
	line := lines[t.line]
	end := t.start + t.length
	if t.start < 0 || end > line.len {
		return ''
	}
	return line[t.start..end]
}

fn test_sem_tok_cross_file_enum_value_classification() {
	root := os.join_path(os.temp_dir(), 'vls_resm_enum_${os.getpid()}')
	os.mkdir_all(root) or { panic(err) }
	defer {
		os.rmdir_all(root) or {}
	}
	os.write_file(os.join_path(root, 'v.mod'), "Module { name: 'resm' }\n") or { panic(err) }
	mut app := &App{
		text:       ''
		open_files: map[string]string{}
	}
	c_uri := path_to_uri(os.join_path(root, 'miniaudio_c.v'))
	os.write_file(os.join_path(root, 'miniaudio_c.v'), resm_enum_miniaudio_c) or { panic(err) }
	app.symbol_index[c_uri] = build_index_entry(resm_enum_miniaudio_c, app.position_encoding,
		resm_enum_miniaudio_c.hash())

	content := resm_enum_device
	device_uri := path_to_uri(os.join_path(root, 'device.v'))
	os.write_file(os.join_path(root, 'device.v'), content) or { panic(err) }
	s := build_stage_local(content)
	tokens := resolve_local(mut app, device_uri, content, 'full', &s)

	mut by_word := map[string]int{}
	for t in tokens {
		w := resm_enum_word(t, content)
		if w != '' && t.type_idx == sem_tok_enum_member {
			by_word[w] = t.type_idx
		}
	}
	// `success` resolves via the bare-shorthand owner; `playback`/`capture`
	// via the multi-line match subject; `u8` via a match subject; the qualified
	// `ma_format.u8` in the source resolves `u8` as enumMember through the
	// owner's members. Every word must land on sem_tok_enum_member (never field).
	for name in ['success', 'playback', 'capture', 'u8'] {
		assert name in by_word, '${name} should classify as enumMember, missing'
	}
}

// ============================================================================
// Merged from sem_resolve_import_test.v
// ============================================================================
// Three-file fixture: an imported module spread across three source files (two
// in the imported module plus the importer), proving that the app-aware resolver
// resolves a type, function, const, `pub __global` and a `pub mut:` field across
// module boundaries without ever running a compiler.
//
// The resolver reads only the in-memory index, so the fixture indexes the two
// module files with build_index_entry (the same call the server's indexer
// makes) and resolves the importer's tokens against them.

// sem_test_p4_baseline is the file-only pipeline (lex, facts, classify,
// module-table correct) used as the latency baseline against the app-aware
// resolver. It is test-only, so the production build never compiles it and emits
// no "unused function" notice.
fn sem_test_p4_baseline(content string) []SemToken {
	s := build_stage_local(content)
	mut r := new_resolver(build_module_table(&s.facts), s.lines)
	return r.correct(&s.facts, s.local, s.lines)
}

// sem_test_p4_app is the app-aware resolver used by the latency gate:
// resolve_local over a fresh lex/facts/classify pass. Test-only, mirroring the
// former resolve_tokens_app wrapper without placing request-path code in
// production.
fn sem_test_p4_app(mut app App, uri string, content string, mode string) []SemToken {
	s := build_stage_local(content)
	return resolve_local(mut app, uri, content, mode, &s)
}

fn sem_tok_p4_dir_for(label string) string {
	return os.join_path(os.temp_dir(), 'vls_p4_${os.getpid()}_${label}')
}

const sem_tok_p4_geom = 'module geom

pub struct Point {
pub mut:
	x int
	y int
}

pub const magic = 42

__global (
	pub counter int
)

pub fn make(x int, y int) Point {
	return Point{x, y}
}

pub fn (p &Point) area() int {
	return p.x * p.y
}
'

const sem_tok_p4_sibling = 'module geom

pub struct Rect {
pub mut:
	width  int
	height int
}

pub fn (r &Rect) area() int {
	return r.width * r.height
}

pub fn describe(p Point) int {
	return p.x
}
'

const sem_tok_p4_main = 'module main

import geom as g

fn main() {
	p := g.make(3, 4)
	d := g.describe(p)
	q := g.Point{x: p.x, y: p.y}
	z := q.x
	rt := g.Rect{width: 2, height: 3}
	zz := rt.area()
	g.counter++
	println(g.magic)
}
'

// sem_tok_p4_index writes a v.mod project, indexes the two `geom` module files
// and returns (main_uri). The module files live under `root/geom/` so the
// import `geom` resolves to them; they are indexed into the in-memory index,
// which is all the resolver consults.
struct SemTokP4Fixture {
mut:
	app      &App
	root     string
	main_uri string
}

fn sem_tok_p4_new(root string) SemTokP4Fixture {
	mut f := SemTokP4Fixture{
		app:  &App{
			text:       ''
			open_files: map[string]string{}
		}
		root: root
	}
	os.mkdir_all(root) or { panic('mkdir root: ${err}') }
	os.write_file(os.join_path(root, 'v.mod'), "Module { name: 'semtok_p4' }\n") or {
		panic('write v.mod: ${err}')
	}
	geom_dir := os.join_path(root, 'geom')
	os.mkdir_all(geom_dir) or { panic('mkdir geom: ${err}') }
	geom_uri := path_to_uri(os.join_path(geom_dir, 'geom.v'))
	sibling_uri := path_to_uri(os.join_path(geom_dir, 'sibling.v'))
	f.main_uri = path_to_uri(os.join_path(root, 'main.v'))
	// The imported module files are written to disk too: `build_app_resolve_ctx`
	// now shallow-indexes each imported module dir (as a real request does), and
	// `ensure_dir_shallow_indexed` reads the module's `.v` files from disk the
	// same way the server does. The injection below stays so the "pre-indexed"
	// branch is also covered; the disk files keep the shallow walk consistent.
	os.write_file(os.join_path(geom_dir, 'geom.v'), sem_tok_p4_geom) or { panic('write geom.v: ${err}') }
	os.write_file(os.join_path(geom_dir, 'sibling.v'), sem_tok_p4_sibling) or { panic('write sibling.v: ${err}') }
	f.app.symbol_index[geom_uri] = build_index_entry(sem_tok_p4_geom, f.app.position_encoding,
		sem_tok_p4_geom.hash())
	f.app.symbol_index[sibling_uri] = build_index_entry(sem_tok_p4_sibling, f.app.position_encoding,
		sem_tok_p4_sibling.hash())
	return f
}

fn sem_tok_p4_word(t SemToken, content string) string {
	lines := content.split_into_lines()
	if t.line < 0 || t.line >= lines.len {
		return ''
	}
	line := lines[t.line]
	end := t.start + t.length
	if end > line.len {
		return ''
	}
	return line[t.start..end]
}

fn test_semantic_tokens_p4_imported_module_symbols() {
	root := sem_tok_p4_dir_for('imports')
	f := sem_tok_p4_new(root)
	defer {
		os.rmdir_all(root) or {}
	}
	content := sem_tok_p4_main
	tokens := sem_test_p4_app(mut f.app, f.main_uri, content, 'full')
	mut by_word := map[string][]SemToken{}
	for t in tokens {
		w := sem_tok_p4_word(t, content)
		if w != '' {
			by_word[w] << t
		}
	}
	// Imported function call.
	assert by_word['make'][0].type_idx == sem_tok_function, 'imported fn make'
	// Imported const: demoted to a variable carrying the constant modifier.
	m := by_word['magic'][0]
	assert m.mod_bits & sem_mod_constant != 0, 'imported const magic carries constant'
	assert m.type_idx == sem_tok_variable, 'imported const magic is a variable'
	// Imported pub __global: mutable.
	c := by_word['counter'][0]
	assert c.mod_bits & sem_mod_mutable != 0, 'pub __global counter is mutable'
	assert c.type_idx == sem_tok_variable
	// Imported type reference (the `Point` in `g.Point{...}`).
	assert by_word['Point'][0].type_idx == sem_tok_type, 'imported type Point'
	// `describe` lives in the imported module's *sibling* file (sibling.v);
	// proving it resolves means module members are merged across files.
	assert by_word['describe'][0].type_idx == sem_tok_function, 'sibling-file fn describe resolves'
	// A field of the imported type is a mutable property across files.
	mut found_mut_x := false
	for t in by_word['x'] {
		if t.mod_bits & sem_mod_mutable != 0 {
			found_mut_x = true
		}
	}
	assert found_mut_x, 'imported Point.x is a mutable field'
}

fn test_semantic_tokens_p4_field_mutability_across_files() {
	root := sem_tok_p4_dir_for('fieldmut')
	f := sem_tok_p4_new(root)
	defer {
		os.rmdir_all(root) or {}
	}
	content := sem_tok_p4_main
	tokens := sem_test_p4_app(mut f.app, f.main_uri, content, 'full')
	mut found_mutable_x := false
	mut found_x := false
	for t in tokens {
		if sem_tok_p4_word(t, content) != 'x' {
			continue
		}
		found_x = true
		if t.mod_bits & sem_mod_mutable != 0 {
			found_mutable_x = true
		}
	}
	assert found_x, 'p.x / q field token exists in main.v'
	assert found_mutable_x, 'a field of imported Point resolves as mutable pub-mut'
}

fn test_semantic_tokens_p4_sibling_graph_coercion() {
	root := sem_tok_p4_dir_for('sibling')
	f := sem_tok_p4_new(root)
	defer {
		os.rmdir_all(root) or {}
	}
	// `Rect` and its `area` method live in sibling.v; the importer (main) names
	// them through the `geom as g` alias. Proving `rt.area()` resolves as a
	// method means the sibling file's type graph is visible cross-module.
	content := sem_tok_p4_main
	tokens := sem_test_p4_app(mut f.app, f.main_uri, content, 'full')
	mut by_word := map[string][]SemToken{}
	for t in tokens {
		w := sem_tok_p4_word(t, content)
		if w != '' {
			by_word[w] << t
		}
	}
	assert by_word['Rect'][0].type_idx == sem_tok_type, 'sibling-file type Rect resolves'
	mut found_method_area := false
	for t in by_word['area'] {
		if t.type_idx == sem_tok_method {
			found_method_area = true
		}
	}
	assert found_method_area, 'sibling-file method area resolves on a Rect receiver'
}

// sem_tok_p4_median_ms returns the median of `elapsed` (microseconds) as
// milliseconds, used to judge the per-request latency budget (target p50 ≤ 2 ms,
// baseline ~0.2 ms; see the semantic-tokens architecture report §8/§9).
fn sem_tok_p4_median_ms(elapsed []i64) f64 {
	if elapsed.len == 0 {
		return 0.0
	}
	mut sorted := elapsed.clone()
	sorted.sort()
	return f64(sorted[sorted.len / 2]) / 1000.0
}

// test_semantic_tokens_p4_latency_budget measures warm per-request time for the
// pure baseline (`sem_test_p4_baseline`) and the app-aware resolver
// (`sem_test_p4_app`) over the same importer source, and asserts the app-aware
// p50 stays within budget. It prints the figures so the "latency measured +
// reported" requirement is met from a committed test.
fn test_semantic_tokens_p4_latency_budget() {
	root := sem_tok_p4_dir_for('latency')
	f := sem_tok_p4_new(root)
	defer {
		os.rmdir_all(root) or {}
	}
	content := sem_tok_p4_main
	runs := 40
	// Warm both paths once so the first-request cache/warm-up cost is excluded.
	_ := sem_test_p4_baseline(content)
	_ = sem_test_p4_app(mut f.app, f.main_uri, content, 'full')
	mut baseline_us := []i64{}
	mut app_us := []i64{}
	for _ in 0 .. runs {
		sw := time.new_stopwatch()
		_ = sem_test_p4_baseline(content)
		baseline_us << sw.elapsed().microseconds()

		sw2 := time.new_stopwatch()
		_ = sem_test_p4_app(mut f.app, f.main_uri, content, 'full')
		app_us << sw2.elapsed().microseconds()
	}
	p50_base := sem_tok_p4_median_ms(baseline_us)
	p50_app := sem_tok_p4_median_ms(app_us)
	println('semantic-token resolve latency: file-only p50=${p50_base:.2} ms, ' +
		'app-aware p50=${p50_app:.2} ms (budget ≤ 2 ms)')
	assert p50_app <= 2.0, 'resolve app p50 ${p50_app:.2} ms exceeds the 2 ms budget'
}

// Chained / nested member access across a module boundary. The owner hits this
// through a module-typed struct: `w.inner.x` where `w` is a local of the
// imported `a.Wrapper`. The innermost member `x` must resolve as a mutable
// property from the concrete chain type `Pt`, the same as the single-level
// `q.x`.
const sem_chain_module = 'module a

pub struct Pt {
pub mut:
	x int
}

pub struct Wrapper {
pub:
	inner Pt
}
'

const sem_chain_main = 'module main

import a

fn f() int {
	w := a.Wrapper{inner: a.Pt{x: 1}}
	q := a.Pt{x: 1}
	return w.inner.x + q.x
}
'

fn sem_chain_import_app(mut app App, uri string, content string) []SemToken {
	s := build_stage_local(content)
	return resolve_local(mut app, uri, content, 'full', &s)
}

fn test_semantic_tokens_import_chain_nested_mut_field() {
	root := sem_tok_p4_dir_for('chained')
	mut f := SemTokP4Fixture{
		app:  &App{
			text:       ''
			open_files: map[string]string{}
		}
		root: root
	}
	os.mkdir_all(root) or { panic('mkdir root: ${err}') }
	os.write_file(os.join_path(root, 'v.mod'), "Module { name: 'semtok_chain' }\n") or {
		panic('write v.mod: ${err}')
	}
	a_dir := os.join_path(root, 'a')
	os.mkdir_all(a_dir) or { panic('mkdir a: ${err}') }
	a_uri := path_to_uri(os.join_path(a_dir, 'a.v'))
	// Write the module file to disk too: the chain type walk resolves the
	// field's type through the indexed type members, which read indexed
	// source from disk like the completion path does.
	os.write_file(os.join_path(a_dir, 'a.v'), sem_chain_module) or { panic('write a.v: ${err}') }
	f.main_uri = path_to_uri(os.join_path(root, 'main.v'))
	f.app.symbol_index[a_uri] = build_index_entry(sem_chain_module, f.app.position_encoding,
		sem_chain_module.hash())
	defer {
		os.rmdir_all(root) or {}
	}
	content := sem_chain_main
	tokens := sem_chain_import_app(mut f.app, f.main_uri, content)
	// Member-use line: `return w.inner.x + q.x` (index 7).
	res_line := 7
	mut toks_x := []SemToken{}
	mut toks_inner := []SemToken{}
	for t in tokens {
		if t.line != res_line {
			continue
		}
		w := sem_tok_p4_word(t, content)
		match w {
			'x' { toks_x << t }
			'inner' { toks_inner << t }
			else {}
		}
	}
	// `w.inner.x` and `q.x` both resolve to the same mutable `Pt.x`.
	assert toks_x.len == 2, 'x appears twice (chained and single-level), got ${toks_x.len}'
	for it in toks_x {
		assert it.type_idx == sem_tok_field, 'imported Pt.x is a field'
		assert it.mod_bits & sem_mod_mutable != 0, 'imported Pt.x is mutable'
	}
	// `inner` is a plain (non-mut) field of Wrapper.
	assert toks_inner.len == 1, 'inner appears once'
	assert toks_inner[0].type_idx == sem_tok_field, 'imported Wrapper.inner is a field'
	assert toks_inner[0].mod_bits & sem_mod_mutable == 0, 'plain Wrapper.inner has no mutable'
	// No `declaration` leaks onto the member-use line.
	for t in tokens {
		if t.line == res_line {
			assert t.mod_bits & sem_mod_declaration == 0, 'no declaration leaks onto import chain use'
		}
	}
}

// --- Unindexed imported module (first-request) mutability ------------------
//
// The app-aware resolver reads imported-module member facts from the in-memory
// index via `build_app_resolve_ctx`. On a real server the imported module may
// not have been background-indexed by the time the semantic-tokens request
// arrives, so the resolver must shallow-index the imported module's directory
// on demand (the primary fix in `build_app_resolve_ctx`) before folding its
// `member_mutability`. These fixtures deliberately do NOT pre-inject the
// imported file into `symbol_index`: the file is only written to disk and must
// be picked up by `ensure_dir_shallow_indexed` during resolve.

// sem_unindexed_mut_module is the owner's repro: a `pub mut` struct field that
// is assigned through a module-qualified struct value.
const sem_unindexed_mut_module = 'module a

pub struct Struct {
pub mut:
	field int
}
'

// sem_unindexed_main assigns the imported `pub mut` field on line 4
// (`s.field = 20`).
const sem_unindexed_mut_main = 'module main

import a

fn main() {
	mut s := a.Struct{}
	s.field = 20
}
'

// sem_unindexed_plain_module is the controlled non-mut case: `plain` lives
// under `pub:` (not `pub mut:`), so it must stay `property` without `mutable`.
const sem_unindexed_plain_module = 'module a

pub struct Struct {
pub:
	plain int
}
'

const sem_unindexed_plain_main = 'module main

import a

fn main() {
	mut s := a.Struct{}
	s.plain = 20
}
'

// sem_unindexed_import_app resolves the importer through the app-aware
// resolver exactly as `sem_chain_import_app` does, so the primary fix's
// `ensure_dir_shallow_indexed` runs inside `build_app_resolve_ctx`.
fn sem_unindexed_import_app(mut app App, uri string, content string) []SemToken {
	s := build_stage_local(content)
	return resolve_local(mut app, uri, content, 'full', &s)
}

// sem_unindexed_new writes a v.mod project, an imported module `a`, and the
// importer `main` to disk, returning the fixture. When `pre_index` is set the
// imported `a.v` is additionally injected into `symbol_index` (the pre-indexed
// controlled case); otherwise it is left for the resolver's shallow index to
// discover on demand.
fn sem_unindexed_new(root string, module_a string, main_source string, pre_index bool) SemTokP4Fixture {
	mut f := SemTokP4Fixture{
		app:  &App{
			text:       ''
			open_files: map[string]string{}
		}
		root: root
	}
	os.mkdir_all(root) or { panic('mkdir root: ${err}') }
	os.write_file(os.join_path(root, 'v.mod'), "Module { name: 'semtok_unindexed' }\n") or {
		panic('write v.mod: ${err}')
	}
	a_dir := os.join_path(root, 'a')
	os.mkdir_all(a_dir) or { panic('mkdir a: ${err}') }
	os.write_file(os.join_path(a_dir, 'a.v'), module_a) or { panic('write a.v: ${err}') }
	f.main_uri = path_to_uri(os.join_path(root, 'main.v'))
	os.write_file(os.join_path(root, 'main.v'), main_source) or { panic('write main.v: ${err}') }
	if pre_index {
		f.app.symbol_index[path_to_uri(os.join_path(a_dir, 'a.v'))] = build_index_entry(module_a,
			f.app.position_encoding, module_a.hash())
	}
	return f
}

fn test_semantic_tokens_import_unindexed_mut_field() {
	root := sem_tok_p4_dir_for('unindexed-mut')
	// Imported module `a` is on disk but NOT pre-indexed: the shallow-index
	// during resolve is what makes `Struct.field`'s mutability visible.
	f := sem_unindexed_new(root, sem_unindexed_mut_module, sem_unindexed_mut_main, false)
	defer {
		os.rmdir_all(root) or {}
	}
	content := sem_unindexed_mut_main
	tokens := sem_unindexed_import_app(mut f.app, f.main_uri, content)
	res_line := 6 // `s.field = 20`
	mut toks_field := []SemToken{}
	for t in tokens {
		if t.line == res_line && sem_tok_p4_word(t, content) == 'field' {
			toks_field << t
		}
	}
	assert toks_field.len == 1, 'imported Struct.field token exists, got ${toks_field.len}'
	t := toks_field[0]
	assert t.type_idx == sem_tok_field, 'imported Struct.field is a property on a fresh index'
	assert t.mod_bits & sem_mod_mutable != 0, 'imported PubMut Struct.field is mutable on a fresh index'
	for tok in tokens {
		if tok.line == res_line {
			assert tok.mod_bits & sem_mod_declaration == 0, 'no declaration leaks onto unindexed import use'
		}
	}
}

fn test_semantic_tokens_import_preindexed_mut_field_still() {
	root := sem_tok_p4_dir_for('preindexed-mut')
	// Controlled: when the imported module is already indexed, mutability
	// must still resolve — the primary fix's guard must not drop it.
	f := sem_unindexed_new(root, sem_unindexed_mut_module, sem_unindexed_mut_main, true)
	defer {
		os.rmdir_all(root) or {}
	}
	content := sem_unindexed_mut_main
	tokens := sem_unindexed_import_app(mut f.app, f.main_uri, content)
	res_line := 6
	mut toks_field := []SemToken{}
	for t in tokens {
		if t.line == res_line && sem_tok_p4_word(t, content) == 'field' {
			toks_field << t
		}
	}
	assert toks_field.len == 1, 'pre-indexed Struct.field token exists, got ${toks_field.len}'
	t := toks_field[0]
	assert t.type_idx == sem_tok_field, 'pre-indexed Struct.field is a field'
	assert t.mod_bits & sem_mod_mutable != 0, 'pre-indexed PubMut Struct.field stays mutable'
}

fn test_semantic_tokens_import_unindexed_plain_field_no_mutable() {
	root := sem_tok_p4_dir_for('unindexed-plain')
	// Controlled: a plain `pub:` (non-mut) imported field must stay `property`
	// without `mutable`, even when discovered through the shallow index.
	f := sem_unindexed_new(root, sem_unindexed_plain_module, sem_unindexed_plain_main, false)
	defer {
		os.rmdir_all(root) or {}
	}
	content := sem_unindexed_plain_main
	tokens := sem_unindexed_import_app(mut f.app, f.main_uri, content)
	res_line := 6 // `s.plain = 20`
	mut toks_plain := []SemToken{}
	for t in tokens {
		if t.line == res_line && sem_tok_p4_word(t, content) == 'plain' {
			toks_plain << t
		}
	}
	assert toks_plain.len == 1, 'imported Struct.plain token exists, got ${toks_plain.len}'
	t := toks_plain[0]
	assert t.type_idx == sem_tok_field, 'imported Struct.plain is a property on a fresh index'
	assert t.mod_bits & sem_mod_mutable == 0, 'plain pub Struct.plain carries no mutable on a fresh index'
}

// ---------------------------------------------------------------------------
// Cross-file anonymous inline struct/union member USE resolution (Plan 6).
// ---------------------------------------------------------------------------
//
// The fixtures below resolve a USE like `o.x.a` where the anon body owner
// (`Outer`) and the USE live in DIFFERENT files of the same module, or in an
// imported module. Both files are indexed with build_index_entry (the same call
// the server's indexer makes), so anon members fold into the index under their
// module-qualified `@anon:<module>:<line>:<col>` name and the resolver answers
// them cross-file with no IO or compiler.

const sem_xanon_modules_mod_v3 = 'module v3

pub struct GeoBox {
pub mut:
	inner struct {
		q int
	}
}
'

const sem_xanon_dot_com = 'module main

import v3

fn use(g v3.GeoBox) int {
	return g.inner.q
}
'

fn sem_xanon_same_module_owner() string {
	// A multi-line anonymous body keeps `mut:` on its own line at the anon
	// body's inner depth, so both the per-file facts builder and the index's
	// member-mutability scan mark `m` mutable the same way.
	return 'module main

struct Outer {
	x struct {
		a int
		mut:
		m int
	}
}
'
}

fn sem_xanon_same_module_use() string {
	return 'module main

fn use(o Outer) int {
	return o.x.a + o.x.m
}
'
}

// sem_xanon_dir_for returns a per-test temp directory for a `module main` /
// `module v3` project.
fn sem_xanon_dir_for(label string) string {
	return os.join_path(os.temp_dir(), 'vls_xanon_${os.getpid()}_${label}')
}

// sem_xanon_same_module resolves `use_content` (module main) against the indexed
// sibling `owner_content` (also module main, same directory) and returns the
// tokens. Both files are written to disk (so the request-path sibling/active
// scans see them) and pre-indexed into the in-memory index exactly as the server
// does.
fn sem_xanon_same_module(owner_content string, use_content string) ([]SemToken, string) {
	root := sem_xanon_dir_for('same')
	os.mkdir_all(root) or { panic('mkdir: ${err}') }
	os.write_file(os.join_path(root, 'owner.v'), owner_content) or { panic('write owner.v: ${err}') }
	use_uri := path_to_uri(os.join_path(root, 'use.v'))
	os.write_file(os.join_path(root, 'use.v'), use_content) or { panic('write use.v: ${err}') }
	mut app := &App{}
	app.symbol_index[path_to_uri(os.join_path(root, 'owner.v'))] = build_index_entry(owner_content,
		app.position_encoding, owner_content.hash())
	s := build_stage_local(use_content)
	return resolve_local(mut app, use_uri, use_content, 'full', &s), root
}

// A USE of an anon body's member in a SAME-MODULE sibling file resolves: `o.x.a`
// is `field` and `o.x.m` (declared under `mut:`) carries `sem_mod_mutable`, both
// from the sibling file's indexed anon-body members, not the using file's own
// facts.
fn test_cross_file_same_module_anon_member_use_resolves() {
	owner := sem_xanon_same_module_owner()
	use := sem_xanon_same_module_use()
	tokens, root := sem_xanon_same_module(owner, use)
	defer {
		os.rmdir_all(root) or {}
	}
	lines := use.split_into_lines()
	// `return o.x.a + o.x.m` is line 3 (0-based).
	res_line := 3
	mut a_toks := []SemToken{}
	mut m_toks := []SemToken{}
	for t in tokens {
		if t.line != res_line {
			continue
		}
		w := sem_tok_p4_word(t, use)
		if w == 'a' {
			a_toks << t
		} else if w == 'm' {
			m_toks << t
		}
	}
	assert lines.len == 5, 'use.v line count, got ${lines.len}'
	assert a_toks.len == 1, 'one o.x.a use, got ${a_toks.len}: ${tokens}'
	assert m_toks.len == 1, 'one o.x.m use, got ${m_toks.len}: ${tokens}'
	assert a_toks[0].type_idx == sem_tok_field, 'o.x.a is field'
	assert a_toks[0].mod_bits & sem_mod_declaration == 0, 'o.x.a use is not a declaration'
	assert m_toks[0].type_idx == sem_tok_field, 'o.x.m is field'
	assert m_toks[0].mod_bits & sem_mod_mutable != 0, 'o.x.m carries sem_mod_mutable'
	assert m_toks[0].mod_bits & sem_mod_declaration == 0, 'o.x.m use is not a declaration'
}

// An anonymous UNION body member resolves cross-module (owner in an imported
// module, USE in the importer): `g.inner.q` is `field` via the qualified
// `@anon:v3:...` name.
fn test_cross_file_imported_module_anon_union_use_resolves() {
	root := sem_xanon_dir_for('imported-union')
	defer {
		os.rmdir_all(root) or {}
	}
	os.mkdir_all(root) or { panic('mkdir root: ${err}') }
	os.write_file(os.join_path(root, 'v.mod'), "Module { name: 'semtok_xanon' }\n") or {
		panic('write v.mod: ${err}')
	}
	mod_dir := os.join_path(root, 'v3')
	os.mkdir_all(mod_dir) or { panic('mkdir v3: ${err}') }
	mod_uri := path_to_uri(os.join_path(mod_dir, 'v3.v'))
	os.write_file(os.join_path(mod_dir, 'v3.v'), sem_xanon_modules_mod_v3) or { panic('write v3.v: ${err}') }
	main_uri := path_to_uri(os.join_path(root, 'main.v'))
	os.write_file(os.join_path(root, 'main.v'), sem_xanon_dot_com) or { panic('write main.v: ${err}') }
	mut app := &App{}
	app.symbol_index[mod_uri] = build_index_entry(sem_xanon_modules_mod_v3, app.position_encoding,
		sem_xanon_modules_mod_v3.hash())
	content := sem_xanon_dot_com
	s := build_stage_local(content)
	tokens := resolve_local(mut app, main_uri, content, 'full', &s)
	q_line := 5 // `return g.inner.q`
	mut q_toks := []SemToken{}
	for t in tokens {
		if t.line == q_line && sem_tok_p4_word(t, content) == 'q' {
			q_toks << t
		}
	}
	assert q_toks.len == 1, 'imported anon union q use, got ${q_toks.len}: ${tokens}'
	assert q_toks[0].type_idx == sem_tok_field, 'imported anon union q is field'
}

// No-collision regression: two files whose anon body sits at the SAME
// `<line>:<col>` but in DIFFERENT modules must index under different qualified
// synthetic names, so a member in one file's body does not satisfy a lookup in
// the other's. Without the module qualifier both would be `@anon:<line>:<col>`
// and collide.
fn test_cross_file_anon_same_position_no_collision() {
	f_a := 'module alpha

struct Owner { x struct { onlyInAlpha int } }
'
	f_b := 'module main

struct Owner { x struct { onlyInMain int } }
'
	// Both anon `struct` keywords sit on line 1 at the SAME byte column
	// (`x struct {`), yet the two files disambiguate by module.
	mut app_a := &App{}
	entry_a := build_index_entry(f_a, app_a.position_encoding, f_a.hash())
	mut app_b := &App{}
	entry_b := build_index_entry(f_b, app_b.position_encoding, f_b.hash())
	mut alpha_key := ''
	for k, _ in entry_a.member_mutability {
		if k.contains('onlyInAlpha') {
			alpha_key = k
		}
	}
	mut main_key := ''
	for k, _ in entry_b.member_mutability {
		if k.contains('onlyInMain') {
			main_key = k
		}
	}
	assert alpha_key.starts_with('@anon:alpha:'), 'alpha key is module-qualified: ${alpha_key}'
	assert main_key.starts_with('@anon:main:'), 'main key is module-qualified: ${main_key}'
	assert alpha_key != main_key, 'same-position anon bodies collide: ${alpha_key} == ${main_key}'
	// The two bodies really are at the same line:col; only the module differs.
	assert alpha_key.all_after('@anon:') != main_key.all_after('@anon:')
	// The base (dropping `.field`) has no `.`: it survives member_receiver_base.
	assert !alpha_key.all_before_last('.').contains('.'), 'qualified base carries no dot'
}

// NegAssertion lock-in: the module-qualified synthetic name still contains the
// `@anon` marker, so the existing client-visible leak guard (no token text
// contains `@anon`) keeps holding for a cross-file same-module resolve.
fn test_cross_file_anon_blocked_from_tokens() {
	owner := sem_xanon_same_module_owner()
	use := sem_xanon_same_module_use()
	tokens, root := sem_xanon_same_module(owner, use)
	defer {
		os.rmdir_all(root) or {}
	}
	for t in tokens {
		lines := use.split_into_lines()
		if t.line < 0 || t.line >= lines.len {
			continue
		}
		word := lines[t.line][t.start..t.start + t.length]
		assert !word.contains('@anon'), 'synthetic name leaked to a client-visible token: "${word}"'
	}
}

// ---------------------------------------------------------------------------
// Targeted (symbol) imports — a bare name pulled in by `import util { Widget }`
// must resolve to its real class (type / function / constant) instead of
// staying the provisional heuristic kind or demoting to a variable. An `as`
// rename (`import util { Widget as W }`) types the bare `W` from the module's
// exported `Widget`; the group form flows through the same path. File-local
// symbols shadow same-named imports (V's rule). No IO or compiler runs on the
// resolve path; the imported module is indexed in-memory exactly as the server
// does.
// ---------------------------------------------------------------------------

// sem_targeted_dir returns a per-test temp dir for a targeted-import fixture.
fn sem_targeted_dir(label string) string {
	return os.join_path(os.temp_dir(), 'vls_target_${os.getpid()}_${label}')
}

// sem_targeted_index writes each `module_name -> source` under `root/<name>/`
// and indexes it, returning the fixture with `main_uri` set to `root/main.v`.
// The importer `main.v` need not be written to disk: the resolve path reads the
// facts/index, and the imported modules' directories are all that
// `build_app_resolve_ctx` walks.
fn sem_targeted_index(root string, modules map[string]string, vmod string) SemTokP4Fixture {
	mut f := SemTokP4Fixture{
		app:  &App{
			text:       ''
			open_files: map[string]string{}
		}
		root: root
	}
	os.mkdir_all(root) or { panic('mkdir root: ${err}') }
	os.write_file(os.join_path(root, 'v.mod'), vmod) or { panic('write v.mod: ${err}') }
	for module_name, src in modules {
		mod_dir := os.join_path(root, module_name)
		os.mkdir_all(mod_dir) or { panic('mkdir ${module_name}: ${err}') }
		os.write_file(os.join_path(mod_dir, module_name + '.v'), src) or {
			panic('write ${module_name}.v: ${err}')
		}
		f.app.symbol_index[path_to_uri(os.join_path(mod_dir, module_name + '.v'))] = build_index_entry(src,
			f.app.position_encoding, src.hash())
	}
	f.main_uri = path_to_uri(os.join_path(root, 'main.v'))
	return f
}

// sem_targeted_resolve resolves `main_src` (module main) through the app-aware
// resolve_local against the fixture's indexed modules.
fn sem_targeted_resolve(mut f SemTokP4Fixture, main_src string) []SemToken {
	s := build_stage_local(main_src)
	return resolve_local(mut f.app, f.main_uri, main_src, 'full', &s)
}

// sem_tok_p4_word_at returns every `name` token on `line` in `tokens`.
fn sem_tok_p4_word_at(tokens []SemToken, content string, line int, name string) []SemToken {
	lines := content.split_into_lines()
	mut out := []SemToken{}
	for t in tokens {
		if t.line != line {
			continue
		}
		if t.start < 0 || t.start + t.length > lines[t.line].len {
			continue
		}
		if lines[t.line][t.start..t.start + t.length] == name {
			out << t
		}
	}
	return out
}

const sem_targeted_util = 'module util

pub struct Widget {
pub:
	val int
pub mut:
	count int
}

pub fn (w Widget) area() int {
	return w.val
}

pub fn greet(name string) string {
	return name
}

pub const MaxItems = 10

__global (
	pub counters int
)
'

// Targeted TYPE: `import util { Widget }` then `w := Widget{}`. The bare `Widget`
// must stay a `type` (never demoted to `variable`), and `w` is a `variable`.
fn test_targeted_import_type() {
	root := sem_targeted_dir('type')
	mut f := sem_targeted_index(root, {
		'util': sem_targeted_util
	}, "Module { name: 'starget_type' }\n")
	defer {
		os.rmdir_all(root) or {}
	}
	content := 'module main

import util { Widget }

fn main() {
	w := Widget{}
	_ = w
}
'
	tokens := sem_targeted_resolve(mut f, content)
	lines := content.split_into_lines()
	// `Widget{}` use on line 5.
	wd := sem_tok_p4_word_at(tokens, content, 5, 'Widget')
	assert wd.len == 1, 'Widget{} use on line 5, got ${wd.len}'
	assert wd[0].type_idx == sem_tok_type, 'targeted Widget use is a type'
	// The `w` on line 6 (the bare use) is a variable.
	w_use := sem_tok_p4_word_at(tokens, content, 6, 'w')
	assert w_use.len == 1 && w_use[0].type_idx == sem_tok_variable, 'w use is a variable'
}

// Targeted FUNCTION: `import util { greet }`; the bare `greet()` call resolves to
// `sem_tok_function`.
fn test_targeted_import_function() {
	root := sem_targeted_dir('fn')
	mut f := sem_targeted_index(root, {
		'util': sem_targeted_util
	}, "Module { name: 'starget_fn' }\n")
	defer {
		os.rmdir_all(root) or {}
	}
	content := 'module main

import util { greet }

fn main() {
	s := greet("hi")
	_ = s
}
'
	tokens := sem_targeted_resolve(mut f, content)
	lines := content.split_into_lines()
	gt := sem_tok_p4_word_at(tokens, content, 5, 'greet')
	assert gt.len == 1, 'greet() use on line 5, got ${gt.len}'
	assert gt[0].type_idx == sem_tok_function, 'targeted greet() is a function'
}

// Targeted CONST: `import util { MaxItems }`; a bare `MaxItems` use is a variable
// carrying the constant modifier, not the provisional uppercase `type`.
fn test_targeted_import_const() {
	root := sem_targeted_dir('const')
	mut f := sem_targeted_index(root, {
		'util': sem_targeted_util
	}, "Module { name: 'starget_const' }\n")
	defer {
		os.rmdir_all(root) or {}
	}
	content := 'module main

import util { MaxItems }

fn main() {
	x := MaxItems
	_ = x
}
'
	tokens := sem_targeted_resolve(mut f, content)
	lines := content.split_into_lines()
	mi := sem_tok_p4_word_at(tokens, content, 5, 'MaxItems')
	assert mi.len == 1, 'MaxItems use on line 5, got ${mi.len}'
	assert mi[0].type_idx == sem_tok_variable, 'targeted const MaxItems is a variable'
	assert mi[0].mod_bits & sem_mod_constant != 0, 'targeted const MaxItems carries the constant modifier'
}

// Renamed targeted: `import util { Widget as W }`; the bare `W` use types from
// the module's exported `Widget`.
fn test_targeted_import_renamed() {
	root := sem_targeted_dir('renamed')
	mut f := sem_targeted_index(root, {
		'util': sem_targeted_util
	}, "Module { name: 'starget_renamed' }\n")
	defer {
		os.rmdir_all(root) or {}
	}
	content := 'module main

import util { Widget as W }

fn main() {
	_ = W{}
}
'
	tokens := sem_targeted_resolve(mut f, content)
	lines := content.split_into_lines()
	w_toks := sem_tok_p4_word_at(tokens, content, 5, 'W')
	assert w_toks.len == 1, 'W{} use on line 5, got ${w_toks.len}'
	assert w_toks[0].type_idx == sem_tok_type, 'renamed targeted W use is a type'
}

// Targeted TYPE with a mut assignment regression: `import util { Widget }` then
// `w := Widget{count: 1}`, `w.count = 5`. The plain (unrenamed) targeted import
// must keep carrying `sem_mod_mutable` on the mutable field access it already
// resolved (Issue 1 sanity that Fix B does not disturb the working plain path).
fn test_targeted_import_type_mutable_regression() {
	root := sem_targeted_dir('typemut')
	mut f := sem_targeted_index(root, {
		'util': sem_targeted_util
	}, "Module { name: 'starget_typemut' }\n")
	defer {
		os.rmdir_all(root) or {}
	}
	content := 'module main

import util { Widget }

fn main() {
	w := Widget{ count: 1 }
	w.count = 5
}
'
	tokens := sem_targeted_resolve(mut f, content)
	lines := content.split_into_lines()
	// `Widget{}` use on line 5 is a type.
	wd := sem_tok_p4_word_at(tokens, content, 5, 'Widget')
	assert wd.len == 1 && wd[0].type_idx == sem_tok_type, 'targeted Widget use is a type'
	// `count` on the assignment line 6 is a mutable field (plain path kept m4).
	cnt := sem_tok_p4_word_at(tokens, content, 6, 'count')
	assert cnt.len == 1, 'count assignment token on line 6, got ${cnt.len}'
	assert cnt[0].type_idx == sem_tok_field, 'plain targeted count is a field'
	assert cnt[0].mod_bits & sem_mod_mutable != 0, 'plain targeted mutable count carries sem_mod_mutable'
}

// Renamed targeted TYPE with a mutable field access: `import util { Widget as W }`,
// then `w := W{count: 1}`, `w.count = 5`. This is the exact Issue 2 case: `w` is
// typed `W`, whose member facts live under the real `Widget.count`, so the
// mutable modifier was dropped. Fix B maps `W` -> `Widget` and restores it.
fn test_targeted_import_renamed_mutable() {
	root := sem_targeted_dir('renamedmut')
	mut f := sem_targeted_index(root, {
		'util': sem_targeted_util
	}, "Module { name: 'starget_renamedmut' }\n")
	defer {
		os.rmdir_all(root) or {}
	}
	content := 'module main

import util { Widget as W }

fn main() {
	w := W{ count: 1 }
	w.count = 5
}
'
	tokens := sem_targeted_resolve(mut f, content)
	lines := content.split_into_lines()
	// `W{}` use on line 5 is a type.
	wt := sem_tok_p4_word_at(tokens, content, 5, 'W')
	assert wt.len == 1 && wt[0].type_idx == sem_tok_type, 'renamed targeted W use is a type'
	// `count` on the assignment line 6 is a MUTABLE field (Issue 2 regression).
	cnt := sem_tok_p4_word_at(tokens, content, 6, 'count')
	assert cnt.len == 1, 'renamed count assignment token on line 6, got ${cnt.len}'
	assert cnt[0].type_idx == sem_tok_field, 'renamed targeted mutable count is a field'
	assert cnt[0].mod_bits & sem_mod_mutable != 0, 'renamed targeted mutable count carries sem_mod_mutable'
}

// Plan 9 broadening: NON-TYPE targeted-import kinds resolve to the right class
// and modifiers. `import util { greet, MaxItems, counters }` (counters a `pub
// __global`) must resolve `greet(...)` to a function, the bare `MaxItems` to a
// constant variable, and the `counters` global to a mutable variable. This
// proves Fix A's "fall through to provisional heuristic" generalizes past types.
fn test_targeted_import_nontype_kinds() {
	root := sem_targeted_dir('nontype')
	mut f := sem_targeted_index(root, {
		'util': sem_targeted_util
	}, "Module { name: 'starget_nontype' }\n")
	defer {
		os.rmdir_all(root) or {}
	}
	content := 'module main

import util { greet, MaxItems, counters }

fn main() {
	g := greet("hi")
	m := MaxItems
	counters++
	_ = g
	_ = m
}
'
	tokens := sem_targeted_resolve(mut f, content)
	lines := content.split_into_lines()
	// `greet("hi")` call on line 5 is a function.
	gr := sem_tok_p4_word_at(tokens, content, 5, 'greet')
	assert gr.len == 1 && gr[0].type_idx == sem_tok_function, 'targeted greet() is a function, got ${gr[0].type_idx}'
	// Bare `MaxItems` on line 6 is a constant variable.
	mi := sem_tok_p4_word_at(tokens, content, 6, 'MaxItems')
	assert mi.len == 1 && mi[0].type_idx == sem_tok_variable, 'targeted const MaxItems is a variable, got ${mi[0].type_idx}'
	assert mi[0].mod_bits & sem_mod_constant != 0, 'targeted const MaxItems carries the constant modifier'
	// `counters` (pub __global) on line 7 is a mutable variable.
	ct := sem_tok_p4_word_at(tokens, content, 7, 'counters')
	assert ct.len == 1 && ct[0].type_idx == sem_tok_variable, 'targeted global counters is a variable, got ${ct[0].type_idx}'
	assert ct[0].mod_bits & sem_mod_mutable != 0, 'targeted global counters carries the mutable modifier'
}

// Plan 9 broadening, renamed: `import util { greet as say, MaxItems as Mi,
// counters as Cnt }` — every renamed non-type use resolves to its class with
// the const/mutable modifiers, never to a spurious `type`. This proves Fix B's
// alias -> real-name projection and Fix A's provisional kinds generalize to a
// renamed function / const / global.
fn test_targeted_import_renamed_nontype_kinds() {
	root := sem_targeted_dir('renamednontype')
	mut f := sem_targeted_index(root, {
		'util': sem_targeted_util
	}, "Module { name: 'starget_renamednontype' }\n")
	defer {
		os.rmdir_all(root) or {}
	}
	content := 'module main

import util { greet as say, MaxItems as Mi, counters as Cnt }

fn main() {
	g := say("hi")
	m := Mi
	Cnt++
	_ = g
	_ = m
}
'
	tokens := sem_targeted_resolve(mut f, content)
	lines := content.split_into_lines()
	// `say("hi")` call on line 5 is a function.
	sy := sem_tok_p4_word_at(tokens, content, 5, 'say')
	assert sy.len == 1 && sy[0].type_idx == sem_tok_function, 'renamed targeted say() is a function, got ${sy[0].type_idx}'
	// Bare `Mi` on line 6 is a constant variable (never a type).
	mi := sem_tok_p4_word_at(tokens, content, 6, 'Mi')
	assert mi.len == 1 && mi[0].type_idx == sem_tok_variable, 'renamed targeted const Mi is a variable, got ${mi[0].type_idx}'
	assert mi[0].mod_bits & sem_mod_constant != 0, 'renamed targeted const Mi carries the constant modifier'
	assert mi[0].mod_bits & sem_mod_mutable == 0, 'renamed targeted const Mi is not mutable'
	// `Cnt` (pub __global) on line 7 is a mutable variable.
	ct := sem_tok_p4_word_at(tokens, content, 7, 'Cnt')
	assert ct.len == 1 && ct[0].type_idx == sem_tok_variable, 'renamed targeted global Cnt is a variable, got ${ct[0].type_idx}'
	assert ct[0].mod_bits & sem_mod_mutable != 0, 'renamed targeted global Cnt carries the mutable modifier'
}

// Group form: two modules each with a targeted import, inline on a single line.
// Both bare names resolve to `function`.
fn test_targeted_import_group_inline() {
	alpha := 'module alpha

pub fn join_path(a string, b string) string {
	return a + b
}
'
	beta := 'module beta

pub fn sin(x f64) f64 {
	return x
}
'
	root := sem_targeted_dir('group')
	mut f := sem_targeted_index(root, {
		'alpha': alpha
		'beta':  beta
	}, "Module { name: 'starget_group' }\n")
	defer {
		os.rmdir_all(root) or {}
	}
	content := 'module main

import ( alpha { join_path } beta { sin } )

fn main() {
	j := join_path("a", "b")
	s := sin(1.0)
	_ = j
	_ = s
}
'
	tokens := sem_targeted_resolve(mut f, content)
	lines := content.split_into_lines()
	jp := sem_tok_p4_word_at(tokens, content, 5, 'join_path')
	assert jp.len == 1, 'group target join_path use, got ${jp.len}'
	assert jp[0].type_idx == sem_tok_function, 'group targeted join_path is a function'
	sn := sem_tok_p4_word_at(tokens, content, 6, 'sin')
	assert sn.len == 1, 'group target sin use, got ${sn.len}'
	assert sn[0].type_idx == sem_tok_function, 'group targeted sin is a function'
}

// Local shadowing: a file-local `fn Widget()` shadows an imported `Widget`.
// The local `Widget()` call must stay `function` (the module table wins over the
// imported bare name).
fn test_targeted_import_does_not_shadow_local() {
	root := sem_targeted_dir('shadow')
	mut f := sem_targeted_index(root, {
		'util': sem_targeted_util
	}, "Module { name: 'starget_shadow' }\n")
	defer {
		os.rmdir_all(root) or {}
	}
	content := 'module main

import util { Widget }

fn Widget() {}

fn main() {
	Widget()
}
'
	tokens := sem_targeted_resolve(mut f, content)
	lines := content.split_into_lines()
	// The `Widget()` call on line 7 is the file-local function.
	wd := sem_tok_p4_word_at(tokens, content, 7, 'Widget')
	assert wd.len == 1, 'local Widget() call on line 7, got ${wd.len}'
	assert wd[0].type_idx == sem_tok_function, 'file-local Widget shadows the imported Widget (stays function)'
}

// Regression: a full-module import used qualified still resolves via
// `alias.name` (the qualified path is untouched by targeted imports).
fn test_targeted_regression_qualified_reference() {
	root := sem_targeted_dir('qualified')
	mut f := sem_targeted_index(root, {
		'util': sem_targeted_util
	}, "Module { name: 'starget_qualified' }\n")
	defer {
		os.rmdir_all(root) or {}
	}
	content := 'module main

import util

fn main() {
	_ = util.Widget{}
	_ = util.greet
	_ = util.MaxItems
}
'
	tokens := sem_targeted_resolve(mut f, content)
	lines := content.split_into_lines()
	wd := sem_tok_p4_word_at(tokens, content, 5, 'Widget')
	assert wd.len == 1 && wd[0].type_idx == sem_tok_type, 'qualified util.Widget is a type'
	gr := sem_tok_p4_word_at(tokens, content, 6, 'greet')
	assert gr.len == 1 && gr[0].type_idx == sem_tok_function, 'qualified util.greet is a function'
	mi := sem_tok_p4_word_at(tokens, content, 7, 'MaxItems')
	assert mi.len == 1 && mi[0].type_idx == sem_tok_variable && mi[0].mod_bits & sem_mod_constant != 0, 'qualified util.MaxItems is a constant variable'
}

// NegAssertion: a targeted name that is NOT an export of the imported module
// gets no bogus promotion. `import util { notreal }` (where `util` exports no
// `notreal`) must leave the bare `notreal` a `variable`, not turn it into a
// function or type.
fn test_targeted_import_non_export_not_promoted() {
	root := sem_targeted_dir('negexport')
	mut f := sem_targeted_index(root, {
		'util': sem_targeted_util
	}, "Module { name: 'starget_neg' }\n")
	defer {
		os.rmdir_all(root) or {}
	}
	content := 'module main

import util { notreal }

fn main() {
	n := notreal
	_ = n
}
'
	tokens := sem_targeted_resolve(mut f, content)
	lines := content.split_into_lines()
	nr := sem_tok_p4_word_at(tokens, content, 5, 'notreal')
	assert nr.len == 1, 'notreal use on line 5, got ${nr.len}'
	// It is not an export, so no class is known: it keeps the heuristic
	// `variable` kind and carries no spurious modifier.
	assert nr[0].type_idx == sem_tok_variable, 'non-export targeted name stays a variable'
	assert nr[0].mod_bits & sem_mod_constant == 0, 'non-export targeted name has no constant modifier'
}

// ---------------------------------------------------------------------------
// Module-qualified names used WITHOUT a call paren re-confirmed through
// the app-aware resolver. The classifier now provisionally emits
// `sem_tok_type` for a no-paren alias-qualified name; the resolver's
// `resolve_qualified` must still demote an uncalled function to `function` and
// re-apply the const / global modifiers, so a classify-only improvement never
// regresses the resolved output. The fixture reuses the indexed `geom` module
// (make fn, magic const,
// ---------------------------------------------------------------------------

// sem_tok_p4_uncalled_main names a function, const and global through the `as g`
// alias WITHOUT calling any of them.
const sem_tok_p4_uncalled_main = 'module main

import geom as g

fn main() {
	f := g.make
	c := g.magic
	g.counter++
	_ = f
	_ = c
}
'

fn test_semantic_tokens_p4_uncalled_qualified_names_resolved() {
	root := sem_tok_p4_dir_for('uncalled')
	f := sem_tok_p4_new(root)
	defer {
		os.rmdir_all(root) or {}
	}
	content := sem_tok_p4_uncalled_main
	tokens := sem_test_p4_app(mut f.app, f.main_uri, content, 'full')
	mut by_word := map[string][]SemToken{}
	for t in tokens {
		w := sem_tok_p4_word(t, content)
		if w != '' {
			by_word[w] << t
		}
	}
	// An uncalled module-qualified FUNCTION (`f := g.make`) resolves to a
	// function, not to the provisional type and never to a field.
	make_toks := by_word['make']
	assert make_toks.len >= 1, 'uncalled g.make token present, got ${make_toks.len}'
	assert make_toks[0].type_idx == sem_tok_function, 'uncalled g.make is a function, got ${make_toks[0].type_idx}'
	assert make_toks[0].type_idx != sem_tok_field, 'uncalled g.make must not be a field'
	// An uncalled module-qualified CONST (`c := g.magic`) is a variable with the
	// constant modifier (never a field).
	magic_toks := by_word['magic']
	assert magic_toks.len >= 1, 'uncalled g.magic token present, got ${magic_toks.len}'
	m := magic_toks[0]
	assert m.mod_bits & sem_mod_constant != 0, 'uncalled g.magic carries constant'
	assert m.type_idx == sem_tok_variable, 'uncalled g.magic is a variable'
	assert m.type_idx != sem_tok_field, 'uncalled g.magic must not be a field'
	// An uncalled module-qualified GLOBAL (`g.counter++`) is a mutable variable.
	counter_toks := by_word['counter']
	assert counter_toks.len >= 1, 'uncalled g.counter token present, got ${counter_toks.len}'
	c := counter_toks[0]
	assert c.mod_bits & sem_mod_mutable != 0, 'uncalled g.counter is mutable'
	assert c.type_idx == sem_tok_variable, 'uncalled g.counter is a variable'
	assert c.type_idx != sem_tok_field, 'uncalled g.counter must not be a field'
}

// ---------------------------------------------------------------------------
// Plan 10: an imported method referenced WITHOUT a call (`f := w.area`) must
// resolve to `sem_tok_method`, not fall back to the heuristic `field`. The fix
// is the keying of `type_methods` in `fold_member_facts`: the method branch
// previously keyed by the whole receiver declaration `w Widget` (via
// `member_receiver_base(name[1..close])`), so `resolve_member_app`'s
// `type_methods['Widget.area']` lookup missed and the working field->method
// demotion was starved. Using `method_receiver_type` keys the fact by the bare
// receiver type `Widget`.
// ---------------------------------------------------------------------------

// The exact failing case: a targeted-import method bound to a name without a
// call. `w : Widget` (a file-local value of the imported type) and `w.area` in
// value position must be a `method`, not a `field`.
fn test_targeted_import_method_without_call() {
	root := sem_targeted_dir('method_uncalled')
	mut f := sem_targeted_index(root, {
		'util': sem_targeted_util
	}, "Module { name: 'starget_meth_uncalled' }\n")
	defer {
		os.rmdir_all(root) or {}
	}
	content := 'module main

import util { Widget }

fn main() {
	w := Widget{count: 1}
	f := w.area
	_ = f
}
'
	tokens := sem_targeted_resolve(mut f, content)
	lines := content.split_into_lines()
	// `area` on line 6 (`f := w.area`) is the uncalled method reference.
	ar := sem_tok_p4_word_at(tokens, content, 6, 'area')
	assert ar.len == 1, 'one w.area reference on line 6, got ${ar.len}'
	assert ar[0].type_idx == sem_tok_method, 'imported method w.area (no call) is a method, got ${ar[0].type_idx}'
	assert ar[0].type_idx != sem_tok_field, 'imported method w.area (no call) must not be a field'
}

// Renamed targeted import: `Widget as W` types the receiver `W`, which is not a
// member-mutability or method key. The alias fallback in `resolve_member_app`
// projects `W` -> `Widget` so the now-correctly-keyed fact is found.
fn test_targeted_import_renamed_method_without_call() {
	root := sem_targeted_dir('renamed_method_uncalled')
	mut f := sem_targeted_index(root, {
		'util': sem_targeted_util
	}, "Module { name: 'starget_renamed_meth' }\n")
	defer {
		os.rmdir_all(root) or {}
	}
	content := 'module main

import util { Widget as W }

fn main() {
	w := W{count: 1}
	f := w.area
	_ = f
}
'
	tokens := sem_targeted_resolve(mut f, content)
	lines := content.split_into_lines()
	ar := sem_tok_p4_word_at(tokens, content, 6, 'area')
	assert ar.len == 1, 'one renamed w.area reference on line 6, got ${ar.len}'
	assert ar[0].type_idx == sem_tok_method, 'renamed-import method w.area (no call) is a method, got ${ar[0].type_idx}'
	assert ar[0].type_idx != sem_tok_field, 'renamed-import method w.area (no call) must not be a field'
}

// Regression: a called method `w.area()` stays a method (the call-paren
// heuristic already emits `method` and the resolver must not demote it).
fn test_targeted_import_method_called_still_method() {
	root := sem_targeted_dir('method_called')
	mut f := sem_targeted_index(root, {
		'util': sem_targeted_util
	}, "Module { name: 'starget_meth_called' }\n")
	defer {
		os.rmdir_all(root) or {}
	}
	content := 'module main

import util { Widget }

fn main() {
	w := Widget{count: 1}
	a := w.area()
	_ = a
}
'
	tokens := sem_targeted_resolve(mut f, content)
	lines := content.split_into_lines()
	ar := sem_tok_p4_word_at(tokens, content, 6, 'area')
	assert ar.len == 1, 'one w.area() call on line 6, got ${ar.len}'
	assert ar[0].type_idx == sem_tok_method, 'called imported method w.area() is a method, got ${ar[0].type_idx}'
}

// A targeted imported FUNCTION with and without a call both read `sem_tok_function`
// (guards the already-correct bare function-without-call path).
fn test_targeted_import_function_without_call() {
	root := sem_targeted_dir('fn_uncalled')
	mut f := sem_targeted_index(root, {
		'util': sem_targeted_util
	}, "Module { name: 'starget_fn_uncalled' }\n")
	defer {
		os.rmdir_all(root) or {}
	}
	content := 'module main

import util { greet }

fn main() {
	f := greet
	g := greet()
	_ = f
	_ = g
}
'
	tokens := sem_targeted_resolve(mut f, content)
	lines := content.split_into_lines()
	// `greet` on line 5 is the uncalled value; on line 6 it carries the call.
	fn_un := sem_tok_p4_word_at(tokens, content, 5, 'greet')
	assert fn_un.len == 1, 'one uncalled greet on line 5, got ${fn_un.len}'
	assert fn_un[0].type_idx == sem_tok_function, 'imported greet (no call) is a function, got ${fn_un[0].type_idx}'
	fn_ca := sem_tok_p4_word_at(tokens, content, 6, 'greet')
	assert fn_ca.len == 1, 'one called greet on line 6, got ${fn_ca.len}'
	assert fn_ca[0].type_idx == sem_tok_function, 'imported greet() is a function, got ${fn_ca[0].type_idx}'
}

// Qualified (non-targeted) imported method without a call: `w : util.Widget` and
// `w.area` in value position must be a `method`. The receiver resolves to the
// qualified path and the corrected key makes the lookup hit.
fn test_qualified_import_method_without_call() {
	root := sem_targeted_dir('qualified_method_uncalled')
	mut f := sem_targeted_index(root, {
		'util': sem_targeted_util
	}, "Module { name: 'starget_qual_meth' }\n")
	defer {
		os.rmdir_all(root) or {}
	}
	content := 'module main

import util

fn main() {
	w := util.Widget{count: 1}
	f := w.area
	_ = f
}
'
	tokens := sem_targeted_resolve(mut f, content)
	lines := content.split_into_lines()
	ar := sem_tok_p4_word_at(tokens, content, 6, 'area')
	assert ar.len == 1, 'one qualified w.area reference on line 6, got ${ar.len}'
	assert ar[0].type_idx == sem_tok_method, 'qualified imported method w.area (no call) is a method, got ${ar[0].type_idx}'
	assert ar[0].type_idx != sem_tok_field, 'qualified imported method w.area (no call) must not be a field'
}

// ---------------------------------------------------------------------------
// Plan 11: mutability of a member of an imported anonymous inline struct.
// `import util { No }` where `No.st` is a `pub` anon `struct { pub mut: val }`:
// the USE `b.st.val` must resolve `val` as `field` + `sem_mod_mutable`. Before
// the fix the anon body of an imported module was invisible to the file-local
// chain owner walk, so `val` fell back to `field`/`m0`.
// ---------------------------------------------------------------------------

// sem_p11_anon_mod is the owner's `No` shape: a `pub` anon body field whose
// inner member `val` is declared under `pub mut:`.
const sem_p11_anon_mod = 'module util

pub struct No {
pub:
	value int
	foo   string
	st    struct {
	pub mut:
		val int
	}
}
'

fn test_targeted_import_anon_member_mutable() {
	root := sem_targeted_dir('anon_mut')
	mut f := sem_targeted_index(root, {
		'util': sem_p11_anon_mod
	}, "Module { name: 'starget_anonmut' }\n")
	defer {
		os.rmdir_all(root) or {}
	}
	content := 'module main

import util { No }

fn foo(b No) int {
	return b.st.val
}
'
	tokens := sem_targeted_resolve(mut f, content)
	// `b.st.val` is on line 5.
	val := sem_tok_p4_word_at(tokens, content, 5, 'val')
	assert val.len == 1, 'b.st.val use on line 5, got ${val.len}: ${tokens}'
	assert val[0].type_idx == sem_tok_field, 'imported anon val is a field, got ${val[0].type_idx}'
	assert val[0].mod_bits & sem_mod_mutable != 0, 'imported anon pub mut val carries sem_mod_mutable'
}

// Qualified owner: a receiver declared as `mod.No` (not the bare targeted `No`).
// The anon-field key is `No.st`, so the chain owner is normalized through
// member_receiver_base before the anon_field_types lookup.
fn test_qualified_import_anon_member_mutable() {
	root := sem_targeted_dir('anon_qual')
	mut f := sem_targeted_index(root, {
		'util': sem_p11_anon_mod
	}, "Module { name: 'starget_anonqual' }\n")
	defer {
		os.rmdir_all(root) or {}
	}
	content := 'module main

import util

fn foo(b util.No) int {
	return b.st.val
}
'
	tokens := sem_targeted_resolve(mut f, content)
	// `b.st.val` on line 5 (qualified receiver `util.No`).
	val := sem_tok_p4_word_at(tokens, content, 5, 'val')
	assert val.len == 1, 'qualified b.st.val use on line 5, got ${val.len}: ${tokens}'
	assert val[0].type_idx == sem_tok_field, 'qualified imported anon val is a field, got ${val[0].type_idx}'
	assert val[0].mod_bits & sem_mod_mutable != 0, 'qualified imported anon pub mut val carries sem_mod_mutable'
}

// Non-mutable anon member must stay non-mutable: `a` is not under `mut:` inside
// the anon body, so it carries no `sem_mod_mutable` (the fix must not over-apply).
fn test_targeted_import_anon_member_non_mutable() {
	anon_plain := 'module util

pub struct No {
pub:
	st struct {
		a int
	}
}
'
	root := sem_targeted_dir('anon_plain')
	mut f := sem_targeted_index(root, {
		'util': anon_plain
	}, "Module { name: 'starget_anonplain' }\n")
	defer {
		os.rmdir_all(root) or {}
	}
	content := 'module main

import util { No }

fn foo(b No) int {
	return b.st.a
}
'
	tokens := sem_targeted_resolve(mut f, content)
	st := sem_tok_p4_word_at(tokens, content, 5, 'st')
	assert st.len == 1, 'one b.st reference on line 5, got ${st.len}'
	assert st[0].type_idx == sem_tok_field, 'imported anon st is a field'
	assert st[0].mod_bits & sem_mod_mutable == 0, 'plain anon st carries no mutable'
	a := sem_tok_p4_word_at(tokens, content, 5, 'a')
	assert a.len == 1, 'one b.st.a use on line 5, got ${a.len}'
	assert a[0].type_idx == sem_tok_field, 'imported non-mut anon a is a field'
	assert a[0].mod_bits & sem_mod_mutable == 0, 'non-mut anon a carries no mutable'
}

// Plan 10/9 regression: an imported function referenced WITHOUT a call (owner's
// `boo`) must keep reading `sem_tok_function` through both the qualified
// (`a.boo`) and bare (`boo`) forms, never a field or variable. Guards that the
// Plan 11 anon-chain fallback does not perturb these refs.
fn test_imported_function_refs_boo_stay_function() {
	boo_mod := 'module a

pub fn boo() int {
	return 1
}
'
	root := sem_targeted_dir('boo')
	mut f := sem_targeted_index(root, {
		'a': boo_mod
	}, "Module { name: 'starget_boo' }\n")
	defer {
		os.rmdir_all(root) or {}
	}
	content := 'module main

import a { boo }

fn main() {
	func := a.boo
	func2 := boo
	_ = func
	_ = func2
}
'
	tokens := sem_targeted_resolve(mut f, content)
	// `a.boo` on line 5 is a function reference (no call).
	aq := sem_tok_p4_word_at(tokens, content, 5, 'boo')
	assert aq.len == 1, 'one a.boo ref on line 5, got ${aq.len}'
	assert aq[0].type_idx == sem_tok_function, 'qualified a.boo ref is a function, got ${aq[0].type_idx}'
	assert aq[0].type_idx != sem_tok_field, 'qualified a.boo ref must not be a field'
	// bare `boo` on line 6 (`func2 := boo`) is a function reference.
	bq := sem_tok_p4_word_at(tokens, content, 6, 'boo')
	assert bq.len == 1, 'one bare boo ref on line 6, got ${bq.len}'
	assert bq[0].type_idx == sem_tok_function, 'bare boo ref is a function, got ${bq[0].type_idx}'
	assert bq[0].type_idx != sem_tok_variable, 'bare boo ref must not be a variable'
}

// ---------------------------------------------------------------------------
// Plan 12: same-directory cross-module import export symbols. A `module main`
// file imports a SAME-DIRECTORY sibling declaring a different module name
// (`imported.v` declares `module a`, no `a/` subdir). On the buggy branch the
// `dir == ''` fallback in `build_app_resolve_ctx` never populated
// `ctx.import_symbols` / `export_symbols`, so an exported `boo` stayed the
// heuristic `variable`/`type` and a targeted `import a { No, boo }` never
// promoted it. The fix folds the sibling's exports exactly as a subdir module
// would; this test locks the resulting classifications.
// ---------------------------------------------------------------------------

// sem_p12_samedir_imported mirrors the owner's `imported.v`: a same-directory
// sibling declaring `module a` (no `a/` subdir). It exports a function, two
// structs and the `No` type the importer targets.
const sem_p12_samedir_imported = 'module a

struct Inner {
pub mut:
	field int
}

pub struct Struct {
pub:
	value int
}

pub struct No {
pub:
	value int
}

pub fn boo() int {
	return 1
}
'

// sem_p12_samedir_resolve writes `imported.v` (module a) as a SAME-DIRECTORY
// sibling of `main.v` (module main, no `a/` subdir), indexes the sibling and
// resolves `main_src` with the app-aware resolver, returning the tokens
// and the temp root for cleanup.
fn sem_p12_samedir_resolve(main_src string) ([]SemToken, string) {
	dir := sem_tok_p4_dir_for('p12same')
	os.mkdir_all(dir) or { panic('mkdir p12same: ${err}') }
	os.write_file(os.join_path(dir, 'v.mod'), "Module { name: 'semtok_p12_same' }\n") or {
		panic('write v.mod: ${err}')
	}
	os.write_file(os.join_path(dir, 'imported.v'), sem_p12_samedir_imported) or {
		panic('write imported.v: ${err}')
	}
	main_uri := path_to_uri(os.join_path(dir, 'main.v'))
	mut app := &App{
		text:       ''
		open_files: map[string]string{}
	}
	app.symbol_index[path_to_uri(os.join_path(dir, 'imported.v'))] = build_index_entry(sem_p12_samedir_imported, app.position_encoding, sem_p12_samedir_imported.hash())
	s := build_stage_local(main_src)
	return resolve_local(mut app, main_uri, main_src, 'full', &s), dir
}

// The same-directory sibling (`imported.v` module a, no `a/` subdir) supplies
// the imported exports, so `boo` reads `sem_tok_function` on the import line,
// as an uncalled `a.boo` and as a bare `boo`, and `No` stays a `type` as a
// targeted import and a param type.
fn test_same_dir_import_exports_resolve() {
	src := 'module main

import a { No, boo }

fn foo(x No) int {
	func := a.boo
	func2 := boo
	_ = func
	_ = func2
	return 1
}
'
	tokens, dir := sem_p12_samedir_resolve(src)
	defer {
		os.rmdir_all(dir) or {}
	}
	// `boo` on the import line (line 2) is a function.
	imp := sem_tok_p4_word_at(tokens, src, 2, 'boo')
	assert imp.len == 1, 'import-line boo token, got ${imp.len}: ${tokens}'
	assert imp[0].type_idx == sem_tok_function, 'import-line boo is a function, got ${imp[0].type_idx}'
	// `a.boo` on line 5, uncalled, is a function.
	aq := sem_tok_p4_word_at(tokens, src, 5, 'boo')
	assert aq.len == 1, 'one same-dir a.boo ref on line 5, got ${aq.len}'
	assert aq[0].type_idx == sem_tok_function, 'same-dir a.boo is a function, got ${aq[0].type_idx}'
	// bare `boo` on line 6, uncalled, is a function.
	bq := sem_tok_p4_word_at(tokens, src, 6, 'boo')
	assert bq.len == 1, 'one same-dir bare boo ref on line 6, got ${bq.len}'
	assert bq[0].type_idx == sem_tok_function, 'same-dir bare boo is a function, got ${bq[0].type_idx}'
	// `No` on the import line (line 2) and as a param type (line 4) stay a type.
	no_imp := sem_tok_p4_word_at(tokens, src, 2, 'No')
	assert no_imp.len == 1, 'import-line No token, got ${no_imp.len}'
	assert no_imp[0].type_idx == sem_tok_type, 'import-line No is a type, got ${no_imp[0].type_idx}'
	no_param := sem_tok_p4_word_at(tokens, src, 4, 'No')
	assert no_param.len == 1, 'param No token, got ${no_param.len}'
	assert no_param[0].type_idx == sem_tok_type, 'param No stays a type, got ${no_param[0].type_idx}'
}

// ============================================================================
// Merged from sem_resolve_loop_mut_test.v
// ============================================================================
// Bug 1 (follow-up fix): a `mut:` field accessed on an
// IMMUTABLE for-loop variable drops its `mutable` modifier while `:=` locals,
// `mut` locals and function params keep it. This is a same-file local
// struct-field access (no import / cross-module involvement).
//
// Root cause fixed here lives in the fact builder (sem_facts_punct.v): for the
// element variable of a `for t in [Box{}] {` loop, `add_control_flow_bindings`
// stopped its backward scan at the struct-literal `{` inside the array literal
// before it reached `for`, so the loop variable was never bound at all; and
// even when it was bound (a plain `for t in someList`), it carried no `typ` the
// way a `:=` local does. Both are now aligned with `:=`-local handling: the
// backward scan walks past balanced literal braces, and the element binding
// inherits the loop's element type, so `t.v` resolves to `Box.v` and honors the
// field's declared `mut:` mutability exactly like `x := Box{}; _ = x.v`.
const sem_loop_mut_source = 'module main

struct Box {
mut:
	v int
}

fn consume() {
	for t in [Box{}] {
		_ = t.v
	}
	mut m := Box{}
	_ = m.v
	a := Box{}
	_ = a.v
}
'

// Line layout (0-based): `module main`=0; `struct Box {`=2; `mut:`=3; `v int`=4;
// `}`=5; `fn consume() {`=7; `for t in [Box{}] {`=8; `_ = t.v`=9; `mut m := Box{}`=11;
// `_ = m.v`=12; `a := Box{}`=13; `_ = a.v`=14.

const sem_loop_mut_loop_line = 9
const sem_loop_mut_mut_line = 12
const sem_loop_mut_assign_line = 14

// MutDecoded is one decoded semantic token from the real handler's delta array,
// scoped to this file so the suite stays self-contained.
struct MutDecoded {
mut:
	line   int
	start  int
	length int
	type   int
	mods   int
}

fn sem_loop_mut_directory(label string) string {
	return os.join_path(os.temp_dir(), 'vls_loopmut_${os.getpid()}_${label}_${time.now().unix_nano()}')
}

// sem_loop_mut_app returns an App shaped like a real server so both the internal
// `semantic_tokens_for` pipeline and the real `handle_semantic_tokens` handler
// are exercised over the same document.
fn sem_loop_mut_app(root string) App {
	return App{
		temp_dir:            root
		workspace_roots:     [root]
		position_encoding:   .utf16
		suppress_lsp_output: true
	}
}

// sem_loop_mut_write writes the Bug-1 source to disk in `root` with a v.mod and
// returns the main URI.
fn sem_loop_mut_write(root string, source string) string {
	os.mkdir_all(root) or { panic('mkdir root: ${err}') }
	os.write_file(os.join_path(root, 'v.mod'), "Module { name: 'vls_playground' }\n") or {
		panic('write v.mod: ${err}')
	}
	os.write_file(os.join_path(root, 'main.v'), source) or { panic('write main.v: ${err}') }
	return path_to_uri(os.join_path(root, 'main.v'))
}

// sem_loop_mut_decode expands the delta-encoded LSP token array into absolute
// (line, start, type, mod) tuples.
fn sem_loop_mut_decode(data []int) []MutDecoded {
	mut out := []MutDecoded{}
	mut line := 0
	mut start := 0
	for i := 0; i + 4 < data.len; i += 5 {
		line += data[i]
		start = if data[i] == 0 { start + data[i + 1] } else { data[i + 1] }
		out << MutDecoded{
			line:   line
			start:  start
			length: data[i + 2]
			type:   data[i + 3]
			mods:   data[i + 4]
		}
	}
	return out
}

// sem_loop_mut_dict types the decoded tokens on `line` into word -> tokens.
fn sem_loop_mut_dict(decoded []MutDecoded, line int, content string) map[string][]MutDecoded {
	lines := content.split_into_lines()
	mut m := map[string][]MutDecoded{}
	if line < 0 || line >= lines.len {
		return m
	}
	line_txt := lines[line]
	for t in decoded {
		if t.line != line {
			continue
		}
		if t.start < 0 || t.start + t.length > line_txt.len {
			continue
		}
		w := line_txt[t.start..t.start + t.length]
		m[w] << t
	}
	return m
}

fn sem_loop_mut_is_property_mutable(t MutDecoded) bool {
	return t.type == sem_tok_field && (t.mods & sem_mod_mutable) != 0
}

// Internal path: the cache-aware `semantic_tokens_for` pipeline must mark the
// `mut: v` field mutable on an immutable for-loop variable (`t.v`, line 9),
// exactly like the `:=` local (`a.v`, line 14) and the `mut` local (`m.v`,
// line 12).
fn test_semantic_tokens_loop_mut_field_internal_pipeline() {
	root := sem_loop_mut_directory('internal')
	defer { os.rmdir_all(root) or {} }
	mut app := sem_loop_mut_app(root)
	main_uri := sem_loop_mut_write(root, sem_loop_mut_source)
	app.open_files[main_uri] = sem_loop_mut_source

	tokens := app.semantic_tokens_for(main_uri, sem_loop_mut_source, 'full')

	// Loop-var field on line 9.
	loop_toks := sem_loop_mut_v_token(tokens, 9, sem_loop_mut_source)
	assert loop_toks.len == 1, 'loop-var field v on line 9 exists'
	assert loop_toks[0].type_idx == sem_tok_field, 'loop-var t.v is a field'
	assert loop_toks[0].mod_bits & sem_mod_mutable != 0, 'loop-var t.v is mutable (k7:m4)'

	// `mut` local control on line 12.
	mut_toks := sem_loop_mut_v_token(tokens, 12, sem_loop_mut_source)
	assert mut_toks.len == 1, 'mut-local field v on line 12 exists'
	assert mut_toks[0].type_idx == sem_tok_field, 'mut-local m.v is a field'
	assert mut_toks[0].mod_bits & sem_mod_mutable != 0, 'mut-local m.v is mutable (k7:m4)'

	// `:=` local control on line 14.
	assign_toks := sem_loop_mut_v_token(tokens, 14, sem_loop_mut_source)
	assert assign_toks.len == 1, ':= local field v on line 14 exists'
	assert assign_toks[0].type_idx == sem_tok_field, ':= local a.v is a field'
	assert assign_toks[0].mod_bits & sem_mod_mutable != 0, ':= local a.v is mutable (k7:m4)'
}

// sem_loop_mut_v_token returns the raw tokens whose word is `v` on `line`.
fn sem_loop_mut_v_token(tokens []SemToken, line int, content string) []SemToken {
	lines := content.split_into_lines()
	if line < 0 || line >= lines.len {
		return []
	}
	line_txt := lines[line]
	mut out := []SemToken{}
	for t in tokens {
		if t.line != line {
			continue
		}
		end := t.start + t.length
		if end <= line_txt.len && line_txt[t.start..end] == 'v' {
			out << t
		}
	}
	return out
}

// Real handler path: `handle_semantic_tokens` must encode the same mutability
// for the loop-variable field as for the `:=` local and `mut` local controls,
// and must not leak a `declaration` modifier onto the member-use lines.
fn test_semantic_tokens_loop_mut_field_real_handler() {
	root := sem_loop_mut_directory('handler')
	defer { os.rmdir_all(root) or {} }
	mut app := sem_loop_mut_app(root)
	main_uri := sem_loop_mut_write(root, sem_loop_mut_source)
	app.open_files[main_uri] = sem_loop_mut_source

	resp := app.handle_semantic_tokens(Request{
		id:     601
		method: 'textDocument/semanticTokens/full'
		params: json2.encode(SemanticTokensParams{
			text_document: TextDocumentIdentifier{ uri: main_uri }
		},
			escape_unicode: true
		)
	})
	assert resp.id == 601
	assert resp.result is SemanticTokens
	tokens := resp.result as SemanticTokens
	assert tokens.data.len > 0, 'full handler returns tokens'

	decoded := sem_loop_mut_decode(tokens.data)

	// Loop-var field on line 9.
	words9 := sem_loop_mut_dict(decoded, sem_loop_mut_loop_line, sem_loop_mut_source)
	assert words9['v'].len == 1, 'handler loop-var field v on line 9 exists'
	assert sem_loop_mut_is_property_mutable(words9['v'][0]), 'handler loop-var t.v is property+mutable (k7:m4)'

	// `mut` local control on line 12.
	words12 := sem_loop_mut_dict(decoded, sem_loop_mut_mut_line, sem_loop_mut_source)
	assert words12['v'].len == 1, 'handler mut-local field v on line 12 exists'
	assert sem_loop_mut_is_property_mutable(words12['v'][0]), 'handler mut-local m.v is property+mutable (k7:m4)'

	// `:=` local control on line 14.
	words14 := sem_loop_mut_dict(decoded, sem_loop_mut_assign_line, sem_loop_mut_source)
	assert words14['v'].len == 1, 'handler := local field v on line 14 exists'
	assert sem_loop_mut_is_property_mutable(words14['v'][0]), 'handler := local a.v is property+mutable (k7:m4)'

	// No declaration modifier leaks onto the member-use lines.
	for t in decoded {
		if t.line in [sem_loop_mut_loop_line, sem_loop_mut_mut_line, sem_loop_mut_assign_line] {
			assert t.mods & sem_mod_declaration == 0, 'no declaration leaks onto loop/member use'
		}
	}
}

// ============================================================================
// Merged from sem_resolve_param_interface_test.v
// ============================================================================
// App-aware fixtures for the two follow-up mutability losses:
//
//  1. A `pub mut:` struct field read through a MODULE-QUALIFIED parameter loses
//     `mutable` (the param binding stored only the qualifier, `geom`, rather
//     than the full `geom.Pt` type). The same field via a ctor-local stays
//     mutable. Both must carry `sem_mod_mutable`.
//  2. An INTERFACE `mut:` field was never indexed (the document-symbol parser
//     emitted no interface children and the mutability builder skipped
//     interfaces), so an imported interface field resolved without `mutable`.
//     It must resolve as `property` + `sem_mod_mutable`, cross-module and in
//     the same file. Plain (non-mut) struct/interface fields stay `property`
//     without `mutable`, and no `declaration` leaks onto any use site.
//
// The resolver reads only the in-memory index, so the fixture indexes the
// `geom` module file and resolves the importer's tokens against it.

const sem_param_module = 'module geom

pub struct Pt {
pub mut:
	x int
}

pub struct Plain {
	v int
}

pub interface Store {
mut:
	size int
}

pub interface Keep {
	label string
}
'

const sem_param_importer = 'module main

import geom

fn use(p geom.Pt) int {
	return p.x
}

fn local() int {
	q := geom.Pt{x: 1}
	return q.x
}

fn plain(p geom.Plain) int {
	return p.v
}

fn store(s geom.Store) int {
	return s.size
}

fn keep(k geom.Keep) string {
	return k.label
}
'

// sem_param_local is the same-file interface case: the interface and its use
// share one document, so `build_member_mutability` indexes it and the file-local
// table resolves the field.
const sem_param_local = 'module main

interface Local {
mut:
	cnt int
}

fn inc() int {
	l := Local{}
	return l.cnt
}

fn other() int {
	v := Local{}
	return v.cnt
}
'

// sem_param_app is the app-aware resolver over a fresh lex/facts/classify pass,
// self-contained so this test file compiles and runs as its own binary.
fn sem_param_app(mut app App, uri string, content string) []SemToken {
	s := build_stage_local(content)
	return resolve_local(mut app, uri, content, 'full', &s)
}

fn sem_param_dir_for(label string) string {
	return os.join_path(os.temp_dir(), 'vls_param_${os.getpid()}_${label}')
}

// SemParamFixture holds the app, the importer URI and the local-only content.
struct SemParamFixture {
mut:
	app      &App
	root     string
	main_uri string
}

// sem_param_new writes a v.mod project, indexes the `geom` module file and
// returns a fixture whose main_uri points at the importer (main.v).
fn sem_param_new(root string) SemParamFixture {
	mut f := SemParamFixture{
		app:  &App{
			text:       ''
			open_files: map[string]string{}
		}
		root: root
	}
	os.mkdir_all(root) or { panic('mkdir root: ${err}') }
	os.write_file(os.join_path(root, 'v.mod'), "Module { name: 'semtok_param' }\n") or {
		panic('write v.mod: ${err}')
	}
	geom_dir := os.join_path(root, 'geom')
	os.mkdir_all(geom_dir) or { panic('mkdir geom: ${err}') }
	geom_uri := path_to_uri(os.join_path(geom_dir, 'geom.v'))
	os.write_file(os.join_path(geom_dir, 'geom.v'), sem_param_module) or {
		panic('write geom.v: ${err}')
	}
	f.main_uri = path_to_uri(os.join_path(root, 'main.v'))
	f.app.symbol_index[geom_uri] = build_index_entry(sem_param_module,
		f.app.position_encoding, sem_param_module.hash())
	return f
}

// sem_param_word returns the source text of token `t` within `content`.
fn sem_param_word(t SemToken, content string) string {
	lines := content.split_into_lines()
	if t.line < 0 || t.line >= lines.len {
		return ''
	}
	line := lines[t.line]
	end := t.start + t.length
	if end > line.len {
		return ''
	}
	return line[t.start..end]
}

// field_tokens collects the member tokens named `name` on its line, clarifying
// which access (imported-param / ctor-local / plain) they belong to.
fn sem_param_fields(tokens []SemToken, content string, line int, name string) []SemToken {
	mut out := []SemToken{}
	for t in tokens {
		if t.line != line {
			continue
		}
		if sem_param_word(t, content) == name {
			out << t
		}
	}
	return out
}

fn test_semantic_tokens_param_module_qualified_field_mutable() {
	root := sem_param_dir_for('param')
	f := sem_param_new(root)
	defer {
		os.rmdir_all(root) or {}
	}
	content := sem_param_importer
	tokens := sem_param_app(mut f.app, f.main_uri, content)
	// `p.x` (line 5) via a module-qualified parameter — must be mutable.
	x_param := sem_param_fields(tokens, content, 5, 'x')
	assert x_param.len == 1, 'p.x appears once at line 5'
	assert x_param[0].type_idx == sem_tok_field, 'param field p.x is a field'
	assert x_param[0].mod_bits & sem_mod_mutable != 0, 'module-qualified param field p.x is mutable'
	// `q.x` (line 11) via a ctor-local — must still be mutable.
	x_local := sem_param_fields(tokens, content, 10, 'x')
	assert x_local.len == 1, 'q.x appears once at line 11'
	assert x_local[0].type_idx == sem_tok_field, 'ctor-local field q.x is a field'
	assert x_local[0].mod_bits & sem_mod_mutable != 0, 'ctor-local field q.x is mutable'
}

fn test_semantic_tokens_param_plain_struct_field_not_mutable() {
	root := sem_param_dir_for('plain')
	f := sem_param_new(root)
	defer {
		os.rmdir_all(root) or {}
	}
	content := sem_param_importer
	tokens := sem_param_app(mut f.app, f.main_uri, content)
	// `p.v` (line 15) on a plain struct must be a property with no mutable.
	v := sem_param_fields(tokens, content, 14, 'v')
	assert v.len == 1, 'plain field p.v appears once at line 15'
	assert v[0].type_idx == sem_tok_field, 'plain struct field p.v is a field'
	assert v[0].mod_bits & sem_mod_mutable == 0, 'plain struct field p.v has no mutable'
}

fn test_semantic_tokens_interface_mut_field_cross_module() {
	root := sem_param_dir_for('iface')
	f := sem_param_new(root)
	defer {
		os.rmdir_all(root) or {}
	}
	content := sem_param_importer
	tokens := sem_param_app(mut f.app, f.main_uri, content)
	// `s.size` (line 19) on an imported interface's `mut:` field — mutable.
	size := sem_param_fields(tokens, content, 18, 'size')
	assert size.len == 1, 'interface mut: field s.size appears once at line 19'
	assert size[0].type_idx == sem_tok_field, 'interface mut: field s.size is a field'
	assert size[0].mod_bits & sem_mod_mutable != 0, 'interface mut: field s.size carries mutable'
	// `k.label` (line 23) on a plain interface field — a property, no mutable.
	label := sem_param_fields(tokens, content, 22, 'label')
	assert label.len == 1, 'interface plain field k.label appears once at line 23'
	assert label[0].type_idx == sem_tok_field, 'interface plain field k.label is a field'
	assert label[0].mod_bits & sem_mod_mutable == 0, 'interface plain field k.label has no mutable'
}

fn test_semantic_tokens_interface_mut_field_local() {
	content := sem_param_local
	s := build_stage_local(content)
	mut app := &App{
		text:       ''
		open_files: map[string]string{}
	}
	uri := path_to_uri('local.v')
	tokens := sem_param_app(mut app, uri, content)
	// `l.cnt` (line 10) and `v.cnt` (line 15) on a same-file interface `mut:`
	// field — both mutable properties.
	for line in [9, 14] {
		cnt := sem_param_fields(tokens, content, line, 'cnt')
		assert cnt.len == 1, 'interface mut: field cnt appears once at line ${line}'
		assert cnt[0].type_idx == sem_tok_field, 'interface mut: field cnt is a property on line ${line}'
		assert cnt[0].mod_bits & sem_mod_mutable != 0, 'same-file interface mut: field cnt is mutable on line ${line}'
	}
}

fn test_semantic_tokens_param_no_declaration_on_use() {
	root := sem_param_dir_for('nodecl')
	f := sem_param_new(root)
	defer {
		os.rmdir_all(root) or {}
	}
	content := sem_param_importer
	tokens := sem_param_app(mut f.app, f.main_uri, content)
	// Every member-use line (6, 11, 15, 19, 23) must carry no `declaration`.
	for line in [5, 10, 14, 18, 22] {
		for t in tokens {
			if t.line == line {
				assert t.mod_bits & sem_mod_declaration == 0, 'no declaration leaks onto line ${line}'
			}
		}
	}
}

// ============================================================================
// Merged from sem_resolve_same_file_import_test.v
// ============================================================================
// Same-directory imported-module fixture — the owner's real layout. A V module
// whose name does not match the file name (`imported.v` declares `module a`)
// sits in the SAME directory as the importer (`main.v` imports `a`), with no
// `a/` subdirectory. V accepts this (the files compile together with `v .`),
// but `resolve_indexed_import_module_dir` only returns a dir for a real module
// directory (root/a, root/vlib/a, work_dir/a), so on a resolver whose module
// dir resolves to '' the import's `member_mutability` was never folded and the
// fields lost their `mutable` modifier.
//
// These tests drive the REAL `handle_semantic_tokens` / `_range` / `_delta`
// handlers, with imported.v NOT pre-injected into the symbol index: the
// same-directory sibling is discovered and indexed through the real on-disk
// shallow-index path during resolve, exactly as a fresh session does.

const sem_same_file_imported = 'module a

struct Inner {
pub mut:
	x string
}

pub struct Struct {
pub mut:
	field int
	inner Inner
}
'

const sem_same_file_main = 'module main

import a

fn main() {
	mut s := a.Struct{}
	s.field = 20
	s.inner.x = "string"
}
'

// sem_same_file_plain_imported is the controlled non-mut case: `plain` sits
// under `pub:` (not `pub mut:`), so it must stay property without mutable.
const sem_same_file_plain_imported = 'module a

pub struct Struct {
pub:
	plain int
}
'

const sem_same_file_plain_main = 'module main

import a

fn main() {
	mut s := a.Struct{}
	s.plain = 20
}
'

// sem_same_file_directory returns a per-run temp directory for a labelled
// same-directory fixture.
fn sem_same_file_directory(label string) string {
	return os.join_path(os.temp_dir(), 'vls_samefile_${os.getpid()}_${label}_${time.now().unix_nano()}')
}

// sem_same_file_app returns an App shaped like a real server whose workspace
// root is `root`, so the real handlers' index-scope and shallow-index paths see
// a normal project.
fn sem_same_file_app(root string) App {
	return App{
		temp_dir:            root
		workspace_roots:     [root]
		position_encoding:   .utf16
		suppress_lsp_output: true
	}
}

// sem_same_file_write writes the importer and the same-directory sibling(s) to
// disk in `root` with `v.mod`, returning the main URI. Nothing is injected into
// `symbol_index`: the imported file is only discoverable through the real
// on-disk shallow-index path.
fn sem_same_file_write(root string, imported_sources []string, imported_names []string, main_source string) string {
	os.mkdir_all(root) or { panic('mkdir root: ${err}') }
	os.write_file(os.join_path(root, 'v.mod'), "Module { name: 'vls_playground' }\n") or {
		panic('write v.mod: ${err}')
	}
	for i, src in imported_sources {
		name := if i < imported_names.len { imported_names[i] } else { 'imported.v' }
		os.write_file(os.join_path(root, name), src) or { panic('write ${name}: ${err}') }
	}
	os.write_file(os.join_path(root, 'main.v'), main_source) or { panic('write main.v: ${err}') }
	return path_to_uri(os.join_path(root, 'main.v'))
}

// SemDecoded is one decoded semantic token from the LSP delta encoding.
struct SemDecoded {
mut:
	line   int
	start  int
	length int
	type   int
	mods   int
}

// sem_same_file_decode expands the delta-encoded LSP token array into absolute
// (line, start, type, mod) tuples.
fn sem_same_file_decode(data []int) []SemDecoded {
	mut out := []SemDecoded{}
	mut line := 0
	mut start := 0
	for i := 0; i + 4 < data.len; i += 5 {
		line += data[i]
		start = if data[i] == 0 { start + data[i + 1] } else { data[i + 1] }
		out << SemDecoded{
			line:   line
			start:  start
			length: data[i + 2]
			type:   data[i + 3]
			mods:   data[i + 4]
		}
	}
	return out
}

// sem_same_file_words types the decoded tokens on `line` into word -> tokens.
fn sem_same_file_words(decoded []SemDecoded, line int, content string) map[string][]SemDecoded {
	lines := content.split_into_lines()
	mut m := map[string][]SemDecoded{}
	if line < 0 || line >= lines.len {
		return m
	}
	line_txt := lines[line]
	for t in decoded {
		if t.line != line {
			continue
		}
		if t.start < 0 || t.start + t.length > line_txt.len {
			continue
		}
		w := line_txt[t.start..t.start + t.length]
		m[w] << t
	}
	return m
}

fn (a &SemDecoded) is_property_mutable() bool {
	return a.type == sem_tok_field && (a.mods & sem_mod_mutable) != 0
}

// The owner's exact layout through the real full handler: s.field, s.inner and
// `x` all resolve property + mutable (k7:m4).
fn test_semantic_tokens_same_dir_import_member_mutability_full() {
	root := sem_same_file_directory('owner')
	defer { os.rmdir_all(root) or {} }
	mut app := sem_same_file_app(root)
	main_uri := sem_same_file_write(root, [sem_same_file_imported], ['imported.v'],
		sem_same_file_main)
	app.open_files[main_uri] = sem_same_file_main

	resp := app.handle_semantic_tokens(Request{
		id:     501
		method: 'textDocument/semanticTokens/full'
		params: json2.encode(SemanticTokensParams{
			text_document: TextDocumentIdentifier{ uri: main_uri }
		},
			escape_unicode: true
		)
	})
	assert resp.id == 501
	assert resp.result is SemanticTokens
	tokens := resp.result as SemanticTokens
	assert tokens.data.len > 0, 'full handler returns tokens'

	decoded := sem_same_file_decode(tokens.data)
	// s.field = 20 is line 6; s.inner.x = "string" is line 7.
	words6 := sem_same_file_words(decoded, 6, sem_same_file_main)
	words7 := sem_same_file_words(decoded, 7, sem_same_file_main)

	assert words6['field'].len == 1, 'field appears once on line 6'
	assert words6['field'][0].is_property_mutable(), 'same-dir imported Struct.field is property+mutable'

	assert words7['inner'].len == 1, 'inner appears once on line 7'
	assert words7['inner'][0].is_property_mutable(), 'same-dir imported Struct.inner is property+mutable'

	assert words7['x'].len == 1, 'x appears once on line 7'
	assert words7['x'][0].is_property_mutable(), 'chain member x (of Inner) is property+mutable'

	// No declaration modifier leaks onto any member-use token.
	for t in decoded {
		if t.line == 6 || t.line == 7 {
			assert t.mods & sem_mod_declaration == 0, 'no declaration leaks onto member use'
		}
	}
}

// The range and delta handlers must mirror the full set: property+mutable for
// s.field / s.inner / x.
fn test_semantic_tokens_same_dir_import_range_and_delta_mirror() {
	root := sem_same_file_directory('range')
	defer { os.rmdir_all(root) or {} }
	mut app := sem_same_file_app(root)
	main_uri := sem_same_file_write(root, [sem_same_file_imported], ['imported.v'],
		sem_same_file_main)
	app.open_files[main_uri] = sem_same_file_main

	full_resp := app.handle_semantic_tokens(Request{
		id:     502
		method: 'textDocument/semanticTokens/full'
		params: json2.encode(SemanticTokensParams{
			text_document: TextDocumentIdentifier{ uri: main_uri }
		},
			escape_unicode: true
		)
	})
	assert full_resp.result is SemanticTokens
	full := full_resp.result as SemanticTokens
	full_decoded := sem_same_file_decode(full.data)

	range_resp := app.handle_semantic_tokens_range(Request{
		id:     503
		method: 'textDocument/semanticTokens/range'
		params: json2.encode(SemanticTokensRangeParams{
			text_document: TextDocumentIdentifier{ uri: main_uri }
			range:         LSPRange{
				start: Position{ line: 5, char: 0 }
				end:   Position{ line: 8, char: 0 }
			}
		},
			escape_unicode: true
		)
	})
	assert range_resp.result is SemanticTokens
	range_tok := range_resp.result as SemanticTokens
	range_decoded := sem_same_file_decode(range_tok.data)
	for line in [6, 7] {
		range_words := sem_same_file_words(range_decoded, line, sem_same_file_main)
		for word in (if line == 6 { ['field'] } else { ['inner', 'x'] }) {
			assert range_words[word].len == 1, 'range handler keeps ${word} on line ${line}'
			assert range_words[word][0].is_property_mutable(), 'range ${word} is property+mutable'
		}
	}

	// Delta against the full result id must be empty (unchanged document).
	delta_resp := app.handle_semantic_tokens_delta(Request{
		id:     504
		method: 'textDocument/semanticTokens/full/delta'
		params: json2.encode(SemanticTokensDeltaParams{
			text_document:      TextDocumentIdentifier{ uri: main_uri }
			previous_result_id: full.result_id or { panic('full needs a result id') }
		},
			escape_unicode: true
		)
	})
	assert delta_resp.result is SemanticTokensDelta
	delta := delta_resp.result as SemanticTokensDelta
	assert delta.edits.len == 0, 'delta against the same result id is empty'
	// The encoded full data already reflected mutability; a second identical full
	// request (the delta handler's fallback) returns the same mutability.
	assert full_decoded.any(it.line == 6 || it.line == 7), 'full decoded has member-use lines'
}

// Controlled: a plain `pub:` field in a same-directory imported module stays
// property without mutable.
fn test_semantic_tokens_same_dir_import_plain_field_no_mutable() {
	root := sem_same_file_directory('plain')
	defer { os.rmdir_all(root) or {} }
	mut app := sem_same_file_app(root)
	main_uri := sem_same_file_write(root, [sem_same_file_plain_imported], ['imported.v'],
		sem_same_file_plain_main)
	app.open_files[main_uri] = sem_same_file_plain_main

	resp := app.handle_semantic_tokens(Request{
		id:     505
		method: 'textDocument/semanticTokens/full'
		params: json2.encode(SemanticTokensParams{
			text_document: TextDocumentIdentifier{ uri: main_uri }
		},
			escape_unicode: true
		)
	})
	assert resp.result is SemanticTokens
	tokens := resp.result as SemanticTokens
	decoded := sem_same_file_decode(tokens.data)
	// `s.plain = 20` on line 6.
	words := sem_same_file_words(decoded, 6, sem_same_file_plain_main)
	assert words['plain'].len == 1, 'plain field token exists'
	p := words['plain'][0]
	assert p.type == sem_tok_field, 'plain same-dir field is a field'
	assert p.mods & sem_mod_mutable == 0, 'plain pub: field carries no mutable'
}

// Controlled: a same-directory file whose module name does NOT match the import
// must not fold into that import's member facts (module-name mismatch is not a
// false match).
fn test_semantic_tokens_same_dir_mismatched_module_not_folded() {
	root := sem_same_file_directory('mismatch')
	defer { os.rmdir_all(root) or {} }
	mut app := sem_same_file_app(root)
	// imported.v declares module `b`, but main imports `a`; the resolver must
	// not fold `b`'s Struct members as if they belonged to module `a`.
	b_source := 'module b

pub struct Struct {
pub mut:
	field int
}
'
	main_source := 'module main

import a

fn main() {
	mut s := a.Struct{}
	s.field = 20
}
'
	main_uri := sem_same_file_write(root, [b_source], ['imported.v'], main_source)
	app.open_files[main_uri] = main_source

	resp := app.handle_semantic_tokens(Request{
		id:     506
		method: 'textDocument/semanticTokens/full'
		params: json2.encode(SemanticTokensParams{
			text_document: TextDocumentIdentifier{ uri: main_uri }
		},
			escape_unicode: true
		)
	})
	assert resp.result is SemanticTokens
	tokens := resp.result as SemanticTokens
	decoded := sem_same_file_decode(tokens.data)
	words := sem_same_file_words(decoded, 6, main_source)
	// The mismatched module `b`'s Struct members must not be folded for `a`, so
	// `field` must not carry `mutable` (the import `a` resolves to nothing).
	f := words['field'][0]
	assert f.mods & sem_mod_mutable == 0, 'mismatched-module Struct.field must not be folded as mutable'
}

// Regression guard: the standard root/a/a.v layout (a real module directory)
// must keep resolving a cross-module `pub mut:` field as mutable. This is the
// layout b5682f5 / 68eba90 already covered and must not regress.
fn test_semantic_tokens_module_dir_layout_still_mutable() {
	root := sem_same_file_directory('moduledir')
	defer { os.rmdir_all(root) or {} }
	mut app := sem_same_file_app(root)
	os.mkdir_all(os.join_path(root, 'a')) or { panic('mkdir a: ${err}') }
	a_dir := os.join_path(root, 'a')
	os.write_file(os.join_path(root, 'v.mod'), "Module { name: 'vls_playground' }\n") or {
		panic('write v.mod: ${err}')
	}
	a_source := 'module a

pub struct Struct {
pub mut:
	field int
}
'
	os.write_file(os.join_path(a_dir, 'a.v'), a_source) or { panic('write a.v: ${err}') }
	main_source := 'module main

import a

fn main() {
	mut s := a.Struct{}
	s.field = 20
}
'
	main_uri := path_to_uri(os.join_path(root, 'main.v'))
	os.write_file(uri_to_path(main_uri), main_source) or { panic('write main.v: ${err}') }
	app.open_files[main_uri] = main_source

	resp := app.handle_semantic_tokens(Request{
		id:     507
		method: 'textDocument/semanticTokens/full'
		params: json2.encode(SemanticTokensParams{
			text_document: TextDocumentIdentifier{ uri: main_uri }
		},
			escape_unicode: true
		)
	})
	assert resp.result is SemanticTokens
	tokens := resp.result as SemanticTokens
	decoded := sem_same_file_decode(tokens.data)
	words := sem_same_file_words(decoded, 6, main_source)
	assert words['field'].len == 1, 'module-dir Struct.field token exists'
	assert words['field'][0].is_property_mutable(), 'standard root/a/a.v cross-module field stays mutable'
}

// ============================================================================
// Merged from sem_resolve_same_module_test.v
// ============================================================================
// Two-file SAME-module fixture: one file declares a `pub mut:` struct and a
// plain struct (plus a method), the sibling file accesses both through
// constructor-init locals. Because V never imports its own module, this is the
// cross-file case the app-aware path covers: field mutability, plain fields and
// methods declared in a sibling file must still resolve, from the in-memory
// index alone, without an `import` or a compiler.
//
// The resolver reads only indexed entries, so the fixture indexes both module
// files with build_index_entry (the same call the server's indexer makes) and,
// like the real server, also writes them under a module directory so the
// active-source filter can see them, then resolves the sibling's tokens.

const sem_same_mut = 'module geom

pub struct Mut {
pub mut:
	w int
}

pub struct Imm {
	v int
}

pub fn (m Mut) double() int {
	return m.w * 2
}
'

const sem_same_use = 'module geom

fn f() int {
	a := Mut{w: 1}
	b := Imm{v: 2}
	return a.w + b.v + a.double()
}
'

// sem_same_app is the app-aware resolver over a fresh lex/facts/classify pass,
// mirroring sem_test_p4_app but self-contained so this test file, which V test
// compiles as its own binary, can run alone.
fn sem_same_app(mut app App, uri string, content string) []SemToken {
	s := build_stage_local(content)
	return resolve_local(mut app, uri, content, 'full', &s)
}

// sem_same_dir_for returns a per-run temp directory for a labelled fixture.
fn sem_same_dir_for(label string) string {
	return os.join_path(os.temp_dir(), 'vls_same_${os.getpid()}_${label}')
}

// SemSameFixture holds the app and the sibling URI for a same-module fixture.
struct SemSameFixture {
mut:
	app      &App
	root     string
	main_uri string
}

// sem_same_new writes and indexes the two same-module files and returns a
// fixture whose main_uri points at the sibling (use.v) to resolve.
fn sem_same_new(root string) SemSameFixture {
	mut f := SemSameFixture{
		app:  &App{
			text:       ''
			open_files: map[string]string{}
		}
		root: root
	}
	os.mkdir_all(root) or { panic('mkdir root: ${err}') }
	os.write_file(os.join_path(root, 'v.mod'), "Module { name: 'sem_same' }\n") or {
		panic('write v.mod: ${err}')
	}
	mut_uri := path_to_uri(os.join_path(root, 'mut.v'))
	use_uri := path_to_uri(os.join_path(root, 'use.v'))
	// The server indexes files it has read from disk; write them so the
	// active-source filter and the resolver both see every same-module sibling.
	os.write_file(os.join_path(root, 'mut.v'), sem_same_mut) or { panic('write mut.v: ${err}') }
	os.write_file(os.join_path(root, 'use.v'), sem_same_use) or { panic('write use.v: ${err}') }
	f.main_uri = use_uri
	f.app.symbol_index[mut_uri] = build_index_entry(sem_same_mut, f.app.position_encoding,
		sem_same_mut.hash())
	f.app.symbol_index[use_uri] = build_index_entry(sem_same_use, f.app.position_encoding,
		sem_same_use.hash())
	return f
}

// sem_same_word returns the source text of token `t` within `content`.
fn sem_same_word(t SemToken, content string) string {
	lines := content.split_into_lines()
	if t.line < 0 || t.line >= lines.len {
		return ''
	}
	line := lines[t.line]
	end := t.start + t.length
	if end > line.len {
		return ''
	}
	return line[t.start..end]
}

fn test_semantic_tokens_same_module_sibling_field_mutability() {
	root := sem_same_dir_for('samesibling')
	f := sem_same_new(root)
	defer {
		os.rmdir_all(root) or {}
	}
	content := sem_same_use
	tokens := sem_same_app(mut f.app, f.main_uri, content)
	// The field access line: `return a.w + b.v + a.double()` (index 5).
	res_line := 5
	mut toks_w := []SemToken{}
	mut toks_v := []SemToken{}
	mut toks_double := []SemToken{}
	for t in tokens {
		if t.line != res_line {
			continue
		}
		w := sem_same_word(t, content)
		match w {
			'w' { toks_w << t }
			'v' { toks_v << t }
			'double' { toks_double << t }
			else {}
		}
	}
	assert toks_w.len == 1, 'a.w appears once on the use line'
	assert toks_w[0].type_idx == sem_tok_field, 'sibling pub mut: field a.w is a field'
	assert toks_w[0].mod_bits & sem_mod_mutable != 0, 'sibling pub mut: field a.w carries mutable'
	assert toks_v.len == 1, 'b.v appears once on the use line'
	assert toks_v[0].type_idx == sem_tok_field, 'sibling plain field b.v is a field'
	assert toks_v[0].mod_bits & sem_mod_mutable == 0, 'sibling plain field b.v has no mutable'
	assert toks_double.len == 1, 'a.double() appears once on the use line'
	assert toks_double[0].type_idx == sem_tok_method, 'sibling-file method double resolves as method'
	// No `declaration` modifier leaks onto any use site on that line.
	for t in tokens {
		if t.line == res_line {
			assert t.mod_bits & sem_mod_declaration == 0, 'no declaration leaks onto a use site'
		}
	}
}

fn test_semantic_tokens_same_module_literal_key_unmodified() {
	root := sem_same_dir_for('samelit')
	f := sem_same_new(root)
	defer {
		os.rmdir_all(root) or {}
	}
	content := sem_same_use
	tokens := sem_same_app(mut f.app, f.main_uri, content)
	// The struct-literal key lines `a := Mut{w: 1}` (index 3) and
	// `b := Imm{v: 2}` (index 4). Literal keys are not `.` member accesses, so
	// they must not gain `mutable` (nor any `declaration`).
	for t in tokens {
		if t.line != 3 && t.line != 4 {
			continue
		}
		assert t.mod_bits & sem_mod_mutable == 0, 'literal key on line ${t.line} stays unmodified'
		assert t.mod_bits & sem_mod_declaration == 0, 'literal key has no declaration modifier'
	}
}

// Chained / nested member access fixture: `w.inner.x` where `inner` is a
// field whose type (`Pt`) carries a `pub mut:` field `x`. The mutability of
// the innermost member must resolve from the concrete type of the whole
// receiver chain, not from a bare binding lookup. `inner` itself is a plain
// (non-mut) field of `Wrapper`, so it must stay a property without `mutable`;
// the plain nested `w.plain.label` must likewise carry no `mutable`.
const sem_chain_mut = 'module geom

pub struct Pt {
pub mut:
	x int
}

pub struct Inner {
pub:
	label string
}

pub struct Wrapper {
pub:
	inner Pt
	plain Inner
}
'

const sem_chain_use = 'module geom

fn chain() int {
	w := Wrapper{inner: Pt{x: 1}, plain: Inner{label: "p"}}
	return w.inner.x + w.plain.label.len
}
'

// sem_chain_app resolves the chained-access fixture over the in-memory index,
// reusing the same single-module setup as sem_same_new but for the chain files.
fn sem_chain_app(mut app App, uri string, content string) []SemToken {
	s := build_stage_local(content)
	return resolve_local(mut app, uri, content, 'full', &s)
}

fn test_semantic_tokens_chain_nested_mut_field() {
	root := sem_chain_dir_for('chain')
	mut f := SemSameFixture{
		app:  &App{
			text:       ''
			open_files: map[string]string{}
		}
		root: root
	}
	os.mkdir_all(root) or { panic('mkdir root: ${err}') }
	os.write_file(os.join_path(root, 'v.mod'), "Module { name: 'sem_chain' }\n") or {
		panic('write v.mod: ${err}')
	}
	mut_uri := path_to_uri(os.join_path(root, 'types.v'))
	use_uri := path_to_uri(os.join_path(root, 'use.v'))
	os.write_file(os.join_path(root, 'types.v'), sem_chain_mut) or { panic('write types.v: ${err}') }
	os.write_file(os.join_path(root, 'use.v'), sem_chain_use) or { panic('write use.v: ${err}') }
	f.main_uri = use_uri
	f.app.symbol_index[mut_uri] = build_index_entry(sem_chain_mut, f.app.position_encoding,
		sem_chain_mut.hash())
	f.app.symbol_index[use_uri] = build_index_entry(sem_chain_use, f.app.position_encoding,
		sem_chain_use.hash())
	defer {
		os.rmdir_all(root) or {}
	}
	content := sem_chain_use
	tokens := sem_chain_app(mut f.app, f.main_uri, content)
	// The chain use line: `return w.inner.x + w.plain.label.len` (index 4).
	res_line := 4
	mut toks_inner := []SemToken{}
	mut toks_x := []SemToken{}
	mut toks_label := []SemToken{}
	for t in tokens {
		if t.line != res_line {
			continue
		}
		w := sem_same_word(t, content)
		match w {
			'inner' { toks_inner << t }
			'x' { toks_x << t }
			'label' { toks_label << t }
			else {}
		}
	}
	// `w.inner.x`: the innermost `x` resolves from the chain type `Pt`.
	assert toks_x.len == 1, 'w.inner.x x appears once, got ${toks_x.len}'
	assert toks_x[0].type_idx == sem_tok_field, 'chain innermost x is a field'
	assert toks_x[0].mod_bits & sem_mod_mutable != 0, 'chain innermost x carries mutable'
	// `inner` itself is a plain field of `Wrapper`: property, no mutable.
	assert toks_inner.len == 1, 'inner appears once'
	assert toks_inner[0].type_idx == sem_tok_field, 'inner is a field'
	assert toks_inner[0].mod_bits & sem_mod_mutable == 0, 'inner (plain field) has no mutable'
	// `w.plain.label`: a plain non-mut member of the nested struct stays
	// a property without `mutable`.
	assert toks_label.len == 1, 'w.plain.label label appears once'
	assert toks_label[0].type_idx == sem_tok_field, 'chain plain member label is a field'
	assert toks_label[0].mod_bits & sem_mod_mutable == 0, 'plain nested member has no mutable'
	// No `declaration` leaks onto the use line.
	for t in tokens {
		if t.line == res_line {
			assert t.mod_bits & sem_mod_declaration == 0, 'no declaration leaks onto chain use'
		}
	}
}

fn sem_chain_dir_for(label string) string {
	return os.join_path(os.temp_dir(), 'vls_chain_${os.getpid()}_${label}')
}

// ============================================================================
// Merged from sem_resolve_static_method_ctor_mut_test.v
// ============================================================================
// A `:=` local whose RHS is a QUALIFIED STATIC-METHOD call
// (`m.DeviceConfig.new()`) must keep the owner's type, so a `mut:` field assigned
// on it stays mutable. Before the fix, operand_type could not resolve the return
// type of `alias.Type.method(...)`, so `mut cfg := ma.DeviceConfig.new(...)` left
// cfg's binding type '' and `cfg.data_callback = 1` lost its `mod_mutable`
// (k7:m0) even though both DeviceConfig.data_callback and IDeviceConfig.data_callback
// are declared mutable. The literal `m.DeviceConfig{}` and the explicit conversion
// `m.IDeviceConfig(cfg)` controls already typed correctly and must not regress.
//
// These tests drive the REAL `handle_semantic_tokens` full handler against a real
// module directory (`root/m/m.v`), exactly like a fresh session.

const ctor_owner = 'module m

pub struct DeviceConfig {
pub mut:
	data_callback int
}

pub fn DeviceConfig.new() DeviceConfig {
	return DeviceConfig{}
}

pub interface IDeviceConfig {
mut:
	data_callback int
}
'

const ctor_main = 'module main

import m

fn main() {
	mut cfg := m.DeviceConfig.new()
	cfg.data_callback = 1
	mut lit := m.DeviceConfig{}
	lit.data_callback = 1
	mut i := m.IDeviceConfig(cfg)
	i.data_callback = 1
}
'

fn ctor_directory(label string) string {
	return os.join_path(os.temp_dir(), 'vls_ctor_${os.getpid()}_${label}_${time.now().unix_nano()}')
}

fn ctor_app(root string) App {
	return App{
		temp_dir:            root
		workspace_roots:     [root]
		position_encoding:   .utf16
		suppress_lsp_output: true
	}
}

// ctor_write lays out root/m/m.v plus root/main.v and returns the main URI. The
// imported module is indexed through the real on-disk shallow-index path.
fn ctor_write(root string) string {
	os.mkdir_all(os.join_path(root, 'm')) or { panic('mkdir m: ${err}') }
	os.write_file(os.join_path(root, 'v.mod'), "Module { name: 'vls_playground' }\n") or {
		panic('write v.mod: ${err}')
	}
	os.write_file(os.join_path(root, 'm', 'm.v'), ctor_owner) or { panic('write m.v: ${err}') }
	os.write_file(os.join_path(root, 'main.v'), ctor_main) or { panic('write main.v: ${err}') }
	return path_to_uri(os.join_path(root, 'main.v'))
}

// CtorDecoded is one decoded semantic token from the LSP delta encoding, scoped
// to this file so the suite stays self-contained.
struct CtorDecoded {
mut:
	line   int
	start  int
	length int
	type   int
	mods   int
}

// ctor_decode expands the delta-encoded LSP token array into absolute
// (line, start, type, mod) tuples.
fn ctor_decode(data []int) []CtorDecoded {
	mut out := []CtorDecoded{}
	mut line := 0
	mut start := 0
	for i := 0; i + 4 < data.len; i += 5 {
		line += data[i]
		start = if data[i] == 0 { start + data[i + 1] } else { data[i + 1] }
		out << CtorDecoded{
			line:   line
			start:  start
			length: data[i + 2]
			type:   data[i + 3]
			mods:   data[i + 4]
		}
	}
	return out
}

fn (t CtorDecoded) is_property_mutable() bool {
	return t.type == sem_tok_field && (t.mods & sem_mod_mutable) != 0
}

// ctor_words types the decoded tokens on `line` into word -> tokens.
fn ctor_words(decoded []CtorDecoded, line int, content string) map[string][]CtorDecoded {
	lines := content.split_into_lines()
	mut m := map[string][]CtorDecoded{}
	if line < 0 || line >= lines.len {
		return m
	}
	line_txt := lines[line]
	for t in decoded {
		if t.line != line {
			continue
		}
		if t.start < 0 || t.start + t.length > line_txt.len {
			continue
		}
		w := line_txt[t.start..t.start + t.length]
		m[w] << t
	}
	return m
}

// The static-method-ctor local `cfg` keeps `m.DeviceConfig`: its data_callback
// resolves property+mutable (k7:m4), matching the literal and conversion controls.
fn test_semantic_tokens_static_method_ctor_mut() {
	root := ctor_directory('new')
	defer { os.rmdir_all(root) or {} }
	mut app := ctor_app(root)
	main_uri := ctor_write(root)
	app.open_files[main_uri] = ctor_main

	resp := app.handle_semantic_tokens(Request{
		id:     601
		method: 'textDocument/semanticTokens/full'
		params: json2.encode(SemanticTokensParams{
			text_document: TextDocumentIdentifier{ uri: main_uri }
		},
			escape_unicode: true
		)
	})
	assert resp.id == 601
	assert resp.result is SemanticTokens
	tokens := resp.result as SemanticTokens
	assert tokens.data.len > 0, 'full handler returns tokens'

	decoded := ctor_decode(tokens.data)
	// cfg.data_callback is line 6, lit.data_callback line 8, i.data_callback line 10.
	mut ok := true
	for line, word in {
		6:  'data_callback'
		8:  'data_callback'
		10: 'data_callback'
	} {
		words := ctor_words(decoded, line, ctor_main)
		if words[word].len != 1 || !words[word][0].is_property_mutable() {
			ok = false
		}
	}
	assert ok, 'static-method-ctor, literal, and conversion data_callback are all property+mutable'
}

// sem_tok_p4_static is an imported module declaring a public static function
// `Point.origin()`, so `imported_static_function_return_type` can resolve a
// `g.Point.origin()` call through the in-memory index.
const sem_tok_p4_static = 'module geom

pub struct Point {
pub mut:
	x int
	y int
}

pub fn Point.origin() Point {
	return Point{}
}
'

// test_imported_static_function_return_type_memo_no_reparse proves the parsed
// fn→return-type signatures of a declaring file are memoized by content
// fingerprint, so a repeated static call into an already-parsed imported module
// does NOT re-parse the file. After the first call memoizes the signatures, we
// corrupt the cached return type; the second call must serve the corrupted value
// unchanged, which can only happen if it hit the memo instead of re-parsing the
// file (a re-parse would recompute the real return type and overwrite the
// sentinel).
fn test_imported_static_function_return_type_memo_no_reparse() {
	root := sem_tok_p4_dir_for('imported_static')
	defer {
		os.rmdir_all(root) or {}
	}
	mut f := &App{
		text:       ''
		open_files: map[string]string{}
	}
	os.mkdir_all(root) or { panic('mkdir root: ${err}') }
	os.write_file(os.join_path(root, 'v.mod'), "Module { name: 'sem_tok_p4_static' }\n") or {
		panic('write v.mod: ${err}')
	}
	geom_dir := os.join_path(root, 'geom')
	os.mkdir_all(geom_dir) or { panic('mkdir geom: ${err}') }
	geom_path := os.join_path(geom_dir, 'geom.v')
	os.write_file(geom_path, sem_tok_p4_static) or { panic('write geom.v: ${err}') }
	geom_uri := path_to_uri(geom_path)
	f.symbol_index[geom_uri] = build_index_entry(sem_tok_p4_static, f.position_encoding,
		sem_tok_p4_static.hash())
	main_uri := path_to_uri(os.join_path(root, 'main.v'))
	main_content := 'module main\n\nimport geom as g\n\nfn main() {\n\tp := g.Point.origin()\n}\n'
	// First call parses `geom.v` and memoizes its signatures.
	r1 := f.imported_static_function_return_type(main_uri, main_content, 'g', 'Point', 'origin')
	assert r1 == 'g.Point', 'static method resolves: ${r1}'
	// The memo now holds the parsed signatures for the declaring file.
	assert geom_uri in f.imported_static_fn_signatures, 'signatures memoized after first call'
	// Corrupt the cached by_name map. If the second call re-parsed the file it
	// would recompute the real return type and overwrite the sentinel; keeping
	// it proves the memo was hit and the file was NOT re-parsed on the repeat.
	mut cached := f.imported_static_fn_signatures[geom_uri]
	cached.by_name['Point.origin'] = 'sentinel_marker'
	f.imported_static_fn_signatures[geom_uri] = cached
	r2 := f.imported_static_function_return_type(main_uri, main_content, 'g', 'Point', 'origin')
	assert r2 == 'sentinel_marker', 'second call served from memo, no re-parse (got ${r2})'
}
