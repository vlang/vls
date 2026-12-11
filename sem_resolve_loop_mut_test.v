module main

import json2
import os
import time

// Bug 1 (follow-up on feat/sem-tok item 11): a `mut:` field accessed on an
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
	return t.type == sem_tok_property && (t.mods & sem_mod_mutable) != 0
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
	assert loop_toks[0].type_idx == sem_tok_property, 'loop-var t.v is a property'
	assert loop_toks[0].mod_bits & sem_mod_mutable != 0, 'loop-var t.v is mutable (k7:m4)'

	// `mut` local control on line 12.
	mut_toks := sem_loop_mut_v_token(tokens, 12, sem_loop_mut_source)
	assert mut_toks.len == 1, 'mut-local field v on line 12 exists'
	assert mut_toks[0].type_idx == sem_tok_property, 'mut-local m.v is a property'
	assert mut_toks[0].mod_bits & sem_mod_mutable != 0, 'mut-local m.v is mutable (k7:m4)'

	// `:=` local control on line 14.
	assign_toks := sem_loop_mut_v_token(tokens, 14, sem_loop_mut_source)
	assert assign_toks.len == 1, ':= local field v on line 14 exists'
	assert assign_toks[0].type_idx == sem_tok_property, ':= local a.v is a property'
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
