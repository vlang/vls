module main

import os

// Two-file SAME-module fixture: one file declares a `pub mut:` struct and a
// plain struct (plus a method), the sibling file accesses both through
// constructor-init locals. Because V never imports its own module, this is the
// cross-file case the phase-4 corpus missed: field mutability, plain fields and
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

// sem_same_app is the app-aware phase 4 resolver over a fresh stage-1/2 pass,
// mirroring sem_test_p4_app but self-contained so this test file, which V test
// compiles as its own binary, can run alone.
fn sem_same_app(mut app App, uri string, content string) []SemToken {
	s := stage12_for(content)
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
	assert toks_w[0].type_idx == sem_tok_property, 'sibling pub mut: field a.w is a property'
	assert toks_w[0].mod_bits & sem_mod_mutable != 0, 'sibling pub mut: field a.w carries mutable'
	assert toks_v.len == 1, 'b.v appears once on the use line'
	assert toks_v[0].type_idx == sem_tok_property, 'sibling plain field b.v is a property'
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
	s := stage12_for(content)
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
	assert toks_x[0].type_idx == sem_tok_property, 'chain innermost x is a property'
	assert toks_x[0].mod_bits & sem_mod_mutable != 0, 'chain innermost x carries mutable'
	// `inner` itself is a plain field of `Wrapper`: property, no mutable.
	assert toks_inner.len == 1, 'inner appears once'
	assert toks_inner[0].type_idx == sem_tok_property, 'inner is a property'
	assert toks_inner[0].mod_bits & sem_mod_mutable == 0, 'inner (plain field) has no mutable'
	// `w.plain.label`: a plain non-mut member of the nested struct stays
	// a property without `mutable`.
	assert toks_label.len == 1, 'w.plain.label label appears once'
	assert toks_label[0].type_idx == sem_tok_property, 'chain plain member label is a property'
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
