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
		assert it.type_idx == sem_tok_property, 'imported Pt.x is a property'
		assert it.mod_bits & sem_mod_mutable != 0, 'imported Pt.x is mutable'
	}
	// `inner` is a plain (non-mut) field of Wrapper.
	assert toks_inner.len == 1, 'inner appears once'
	assert toks_inner[0].type_idx == sem_tok_property, 'imported Wrapper.inner is a property'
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
	assert t.type_idx == sem_tok_property, 'imported Struct.field is a property on a fresh index'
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
	assert t.type_idx == sem_tok_property, 'pre-indexed Struct.field is a property'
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
	assert t.type_idx == sem_tok_property, 'imported Struct.plain is a property on a fresh index'
	assert t.mod_bits & sem_mod_mutable == 0, 'plain pub Struct.plain carries no mutable on a fresh index'
}
