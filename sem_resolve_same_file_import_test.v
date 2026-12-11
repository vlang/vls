module main

import json2
import os
import time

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
	return a.type == sem_tok_property && (a.mods & sem_mod_mutable) != 0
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
	assert p.type == sem_tok_property, 'plain same-dir field is a property'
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
