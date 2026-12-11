module main

import os

// Phase 4 fixtures for the two follow-up mutability losses:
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
// share one document, so `build_member_mutability` indexes it and the phase 3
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

// sem_param_app is the app-aware phase 4 resolver over a fresh stage-1/2 pass,
// self-contained so this test file compiles and runs as its own binary.
fn sem_param_app(mut app App, uri string, content string) []SemToken {
	s := stage12_for(content)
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
	assert x_param[0].type_idx == sem_tok_property, 'param field p.x is a property'
	assert x_param[0].mod_bits & sem_mod_mutable != 0, 'module-qualified param field p.x is mutable'
	// `q.x` (line 11) via a ctor-local — must still be mutable.
	x_local := sem_param_fields(tokens, content, 10, 'x')
	assert x_local.len == 1, 'q.x appears once at line 11'
	assert x_local[0].type_idx == sem_tok_property, 'ctor-local field q.x is a property'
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
	assert v[0].type_idx == sem_tok_property, 'plain struct field p.v is a property'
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
	assert size[0].type_idx == sem_tok_property, 'interface mut: field s.size is a property'
	assert size[0].mod_bits & sem_mod_mutable != 0, 'interface mut: field s.size carries mutable'
	// `k.label` (line 23) on a plain interface field — a property, no mutable.
	label := sem_param_fields(tokens, content, 22, 'label')
	assert label.len == 1, 'interface plain field k.label appears once at line 23'
	assert label[0].type_idx == sem_tok_property, 'interface plain field k.label is a property'
	assert label[0].mod_bits & sem_mod_mutable == 0, 'interface plain field k.label has no mutable'
}

fn test_semantic_tokens_interface_mut_field_local() {
	content := sem_param_local
	s := stage12_for(content)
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
		assert cnt[0].type_idx == sem_tok_property, 'interface mut: field cnt is a property on line ${line}'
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
