module main

import json2
import os
import time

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
	return t.type == sem_tok_property && (t.mods & sem_mod_mutable) != 0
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
