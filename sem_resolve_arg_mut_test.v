module main

import json2
import os
import time

// Bug 2 (follow-up on feat/sem-tok item 12): a `mut:` field accessed on an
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
	s := stage12_for(content)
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
	return t.type == sem_tok_property && (t.mods & sem_mod_mutable) != 0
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
		assert d['app'].type_idx == sem_tok_property, '${st.label}: arg field app is a property'
		assert d['app'].mod_bits & sem_mod_mutable != 0, '${st.label}: arg field app is mutable (k7:m4)'
		assert d['root'].type_idx == sem_tok_property, '${st.label}: arg field root is a property'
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