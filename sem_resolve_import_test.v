module main

import os
import time

// Phase 4 three-file fixture: an imported module spread across three source
// files (two in the imported module plus the importer), proving that the
// app-aware resolver resolves a type, function, const, `pub __global` and a
// `pub mut:` field across module boundaries without ever running a compiler.
//
// The resolver reads only the in-memory index, so the fixture indexes the two
// module files with build_index_entry (the same call the server's indexer
// makes) and resolves the importer's tokens against them.

// sem_test_p4_baseline is the pure stage 3 pipeline (lex, facts, classify,
// module-table correct) used as the latency baseline for the phase 4 budget. It
// is test-only, so the production build never compiles it and emits no
// "unused function" notice.
fn sem_test_p4_baseline(content string) []SemToken {
	s := stage12_for(content)
	mut r := new_resolver(build_module_table(&s.facts), s.lines)
	return r.correct(&s.facts, s.local, s.lines)
}

// sem_test_p4_app is the app-aware phase 4 resolver used by the latency gate:
// resolve_local over a fresh stage-1/2 pass. Test-only, mirroring the former
// resolve_tokens_app wrapper without placing request-path code in production.
fn sem_test_p4_app(mut app App, uri string, content string, mode string) []SemToken {
	s := stage12_for(content)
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
// (`sem_test_p4_app`) over the same importer source, and asserts
// the resolver keeps the Phase 4 p50 within budget. It prints the figures so
// the gate's "latency measured + reported" requirement is met from a committed
// test.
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
	println('semantic-tokens phase 4 latency: pure p50=${p50_base:.2} ms, ' +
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
	s := stage12_for(content)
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
// The Phase 4 resolver reads imported-module member facts from the in-memory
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

// sem_unindexed_import_app resolves the importer through the app-aware phase 4
// resolver exactly as `sem_chain_import_app` does, so the primary fix's
// `ensure_dir_shallow_indexed` runs inside `build_app_resolve_ctx`.
fn sem_unindexed_import_app(mut app App, uri string, content string) []SemToken {
	s := stage12_for(content)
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
	s := stage12_for(use_content)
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
	s := stage12_for(content)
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
	s := stage12_for(main_src)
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
// Plan 8: module-qualified names used WITHOUT a call paren re-confirmed through
// the app-aware (phase-4) resolver. The classifier now provisionally emits
// `sem_tok_type` for a no-paren alias-qualified name; phase-4 `resolve_qualified`
// must still demote an uncalled function to `function` and re-apply the const /
// global modifiers, so a classify-only improvement never regresses the resolved
// output. The fixture reuses the indexed `geom` module (make fn, magic const,
// counter global, Point/Rect structs) from `sem_tok_p4_new`.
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
// resolves `main_src` with the app-aware phase-4 resolver, returning the tokens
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
	s := stage12_for(main_src)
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
