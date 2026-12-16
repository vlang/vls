// Copyright (c) 2026 Alexander Medvednikov. All rights reserved.
// Use of this source code is governed by a GPL license that can be found in the LICENSE file.
module main

import strings

// Closed workspace files keep one name buffer and a pointer-free row per
// declaration. VLS symbols occupy one line. Fields and enum members immediately
// follow their parent, so neither child lists nor a parent ID are needed.
struct OutlineRow[T] {
	letters  u32
	name_end T
	line     T
	start    T
	end      T
	width    T
	kind     u8
	guard    CompileTimeCondition
}

struct FileOutline {
	names string
	rows  []OutlineRow[u16]
	wide  []OutlineRow[int]
}

fn (row OutlineRow[int]) child() bool {
	return row.kind == sym_kind_field || row.kind == sym_kind_enum_member
}

fn (row OutlineRow[int]) selection() LSPRange {
	return LSPRange{
		start: Position{row.line, row.start}
		end:   Position{row.line, row.end}
	}
}

fn (outline &FileOutline) len() int {
	return outline.rows.len + outline.wide.len
}

@[inline]
fn (outline &FileOutline) row(i int) OutlineRow[int] {
	if outline.wide.len > 0 { return outline.wide[i] }
	r := outline.rows[i]
	return OutlineRow[int]{r.letters, int(r.name_end), int(r.line), int(r.start), int(r.end), int(r.width), r.kind, r.guard}
}

@[inline]
fn (outline &FileOutline) name(i int) string {
	start := if i == 0 { 0 } else { outline.row(i - 1).name_end }
	// Only used while scanning the immutable buffer. Clone escaping names.
	return outline.names.substr_unsafe(start, outline.row(i).name_end)
}

// A collision only admits an extra candidate. ASCII upper- and lowercase
// share their low five bits, so this can reject rows before slicing names.
fn outline_letters(name string) u32 {
	mut bits := u32(0)
	for c in name {
		bits |= u32(1) << (c & 31)
	}
	return bits
}

fn outline_row[T](sym DocumentSymbol, guards []CompileTimeCondition, parent_letters u32, mut names strings.Builder) OutlineRow[T] {
	names.write_string(sym.name)
	line := sym.range.start.line
	return OutlineRow[T]{
		letters:  parent_letters | outline_letters(sym.name)
		name_end: T(names.len)
		line:     T(line)
		start:    T(sym.selection_range.start.char)
		end:      T(sym.selection_range.end.char)
		width:    T(sym.range.end.char)
		kind:     u8(sym.kind)
		guard:    guards[line] or { CompileTimeCondition.none }
	}
}

fn fits_narrow_row(sym DocumentSymbol) bool {
	return sym.range.start.line <= 65535 && sym.range.end.char <= 65535
		&& sym.selection_range.start.char <= 65535 && sym.selection_range.end.char <= 65535
}

fn file_outline(symbols []DocumentSymbol, guards []CompileTimeCondition) FileOutline {
	mut narrow := true
	mut count := symbols.len
	mut size := 0
	for sym in symbols {
		size += sym.name.len
		narrow = narrow && fits_narrow_row(sym)
		count += sym.children.len
		for child in sym.children {
			size += child.name.len
			narrow = narrow && fits_narrow_row(child)
		}
	}
	mut names := strings.new_builder(size)
	if narrow && size <= 65535 {
		rows := outline_rows[u16](symbols, guards, count, mut names)
		return FileOutline{ names: names.str(), rows: rows }
	}
	wide := outline_rows[int](symbols, guards, count, mut names)
	return FileOutline{ names: names.str(), wide: wide }
}

fn outline_rows[T](symbols []DocumentSymbol, guards []CompileTimeCondition, count int, mut names strings.Builder) []OutlineRow[T] {
	mut rows := []OutlineRow[T]{cap: count}
	for sym in symbols {
		parent := outline_row[T](sym, guards, 0, mut names)
		rows << parent
		for child in sym.children {
			rows << outline_row[T](child, guards, parent.letters | outline_letters('.'), mut names)
		}
	}
	return rows
}

// These slices borrow the worker's immutable source only until file_outline
// copies declaration names. Record ASCII while splitting so positions in
// ordinary files need no second tree of re-encoded symbols.
fn outline_source_lines(content string) ([]string, bool) {
	mut lines := []string{cap: content.len / 40 + 1}
	mut ascii := true
	mut start := 0
	for i := 0; i < content.len; i++ {
		c := content[i]
		if c >= 128 { ascii = false }
		if c != `\n` && c != `\r` { continue }
		lines << content.substr_unsafe(start, i)
		if c == `\r` && i + 1 < content.len && content[i + 1] == `\n` { i++ }
		start = i + 1
	}
	if start < content.len { lines << content.substr_unsafe(start, content.len) }
	return lines, ascii
}

fn build_outline_entry(content string, enc PositionEncoding, fingerprint int) IndexEntry {
	lines, ascii := outline_source_lines(content)
	masked := mask_source_lines(lines)
	declarations := scan_declarations(masked)
	guards := if content.contains('\$') || content.contains('@[') {
		conditional_lines_from_masked(masked)
	} else {
		[]CompileTimeCondition{}
	}
	mut name_bytes := 0
	mut narrow := true
	for decl in declarations {
		name_bytes += decl.name.len
		if decl.line > 65535 || lines[decl.line].len > 65535 { narrow = false }
	}
	mut names := strings.new_builder(name_bytes)
	encoding := if ascii { PositionEncoding.utf8 } else { enc }
	outline := if narrow && name_bytes <= 65535 {
		rows := declaration_rows[u16](declarations, lines, guards, encoding, mut names)
		FileOutline{ names: names.str(), rows: rows }
	} else {
		rows := declaration_rows[int](declarations, lines, guards, encoding, mut names)
		FileOutline{ names: names.str(), wide: rows }
	}
	return IndexEntry{
		fingerprint: fingerprint
		module_name: indexed_module_name(content)
		compact:     true
		outline:     outline
	}
}

// Materialize only one declaration at a time. Indexing closed files does
// not need arrays of children or a second tree for encoded positions.
fn declaration_rows[T](declarations []SourceDeclaration, lines []string, guards []CompileTimeCondition,
	enc PositionEncoding, mut names strings.Builder) []OutlineRow[T] {
	mut rows := []OutlineRow[T]{cap: declarations.len}
	mut parent := u32(0)
	for decl in declarations {
		raw := make_symbol(decl.name, decl.kind, decl.line, lines[decl.line])
		sym := if enc == .utf8 {
			raw
		} else {
			DocumentSymbol{
				...raw
				range:           encode_range_chars(raw.range, lines, enc)
				selection_range: encode_range_chars(raw.selection_range, lines, enc)
			}
		}
		child := decl.kind in [sym_kind_field, sym_kind_enum_member]
		row := outline_row[T](sym, guards, if child { parent } else { u32(0) }, mut names)
		rows << row
		if !child { parent = row.letters | outline_letters('.') }
	}
	return rows
}

fn (entry &IndexEntry) symbols() []DocumentSymbol {
	if !entry.compact {
		return entry.doc_symbols
	}
	mut symbols := []DocumentSymbol{}
	for i in 0 .. entry.outline.len() {
		row := entry.outline.row(i)
		sym := DocumentSymbol{
			name:            entry.outline.name(i).clone()
			kind:            int(row.kind)
			range:           LSPRange{Position{row.line, 0}, Position{row.line, row.width}}
			selection_range: row.selection()
		}
		if row.child() {
			symbols[symbols.len - 1].children << sym
		} else {
			symbols << sym
		}
	}
	return symbols
}

// Only read a closed file when its outline contains the requested declaration.
// A changed file must never supply a comment from an outdated line number.
fn (app &App) entry_doc(entry IndexEntry, uri string, name string) ?string {
	if !entry.compact {
		return entry.docs[name] or { none }
	}
	for i in 0 .. entry.outline.len() {
		row := entry.outline.row(i)
		if row.child() || row.kind == sym_kind_method
			|| extract_simple_fn_name(entry.outline.name(i)) != name {
			continue
		}
		source := app.index_source_for(uri) or { return none }
		if source.hash() != entry.fingerprint { return none }
		doc := extract_doc_comment(source.split_into_lines(), row.line)
		if doc != '' { return doc }
	}
	return none
}

// Reject nonmatches before allocating a qualified or normalized string. All
// fuzzy match classes require a subsequence of the underscore-free spelling.
fn outline_match_offset(text string, needle string, offset int) int {
	mut matched := offset
	for c in text {
		if matched == needle.len { break }
		if c == `_` { continue }
		lower := if c >= `A` && c <= `Z` { c + 32 } else { c }
		if lower == needle[matched] { matched++ }
	}
	return matched
}

fn (mut app App) search_outline(uri string, entry IndexEntry) FileOutline {
	if entry.compact { return entry.outline }
	if cached := app.fuzzy_uri_cache[uri] {
		if cached.fingerprint == entry.fingerprint { return cached.outline }
	}
	if app.fuzzy_uri_cache.len >= index_max_occ_entries { app.evict_fuzzy_uri_cache() }
	outline := file_outline(entry.doc_symbols, entry.conditional_lines)
	app.fuzzy_uri_cache[uri] = FuzzyUriSymbols{entry.fingerprint, outline}
	return outline
}

// Persistent cache records hold full parser output. Discard its cold fields
// before the coordinator keeps a batch of closed files.
fn (entry &IndexEntry) as_outline() IndexEntry {
	return IndexEntry{
		fingerprint: entry.fingerprint
		module_name: entry.module_name
		compact:     true
		outline:     file_outline(entry.doc_symbols, entry.conditional_lines)
	}
}

// Direct module queries can run before a shallow walk materializes completions.
fn (app &App) completion_entries(uri string, entry IndexEntry) []IndexedCompletion {
	if !entry.compact { return entry.module_completions }
	content := app.index_source_for(uri) or { return [] }
	if content.hash() != entry.fingerprint { return [] }
	lines := source_code_lines(content)
	return parse_module_member_completions_from_lines(lines, conditional_lines_from_masked(lines),
		false).items
}

// MemberFactsView is the field-mutability, anon-field-type, and symbol material
// that member/interface resolution needs. It is populated for a full IndexEntry
// directly and materialized from source for a compact outline entry, mirroring
// completion_entries so a compact entry never drops these facts on the resolve
// path.
struct MemberFactsView {
	member_mutability map[string]bool
	anon_field_types  map[string]string
	doc_symbols       []DocumentSymbol
}

// MemberFactsCacheEntry is one cached materialization of a compact entry's
// member facts. The content fingerprint is stored alongside so member_facts
// can serve a cached view only while the live index entry still matches it;
// any file edit re-keys the cache and the view is rebuilt once.
struct MemberFactsCacheEntry {
	fingerprint int
	view        MemberFactsView
}

// member_facts materializes the member facts an indexed entry holds. A compact
// outline entry stores only the outline, so its member_mutability / anon map /
// doc_symbols are rebuilt from source on demand (guarded by the fingerprint so
// a changed file never shadows the entry). The compact rebuild is memoized per
// (uri, fingerprint): building it does a full re-parse (lex, facts, anon index)
// that `build_app_resolve_ctx` used to repeat for every sibling and imported
// file on every request, so the same unchanged file no longer pays it more than
// once per content fingerprint. A full entry is returned as-is.
fn (mut app App) member_facts(uri string, entry IndexEntry) MemberFactsView {
	if !entry.compact {
		return MemberFactsView{
			member_mutability: entry.member_mutability
			anon_field_types:  entry.anon_field_types
			doc_symbols:       entry.doc_symbols
		}
	}
	if cached := app.member_facts_cache[uri] {
		if cached.fingerprint == entry.fingerprint {
			return cached.view
		}
	}
	content := app.index_source_for(uri) or {
		return MemberFactsView{}
	}
	if content.hash() != entry.fingerprint {
		return MemberFactsView{}
	}
	lines := content.split_into_lines()
	syms := entry.symbols()
	mut member_mutability := build_member_mutability(lines, syms)
	lexed, _ := lex_v_source(content)
	facts := build_file_facts(lines, lexed)
	anon := facts_anon_index(facts)
	for k, v in anon.member_mut {
		member_mutability[k] = v
	}
	view := MemberFactsView{
		member_mutability: member_mutability
		anon_field_types:  anon.field_type
		doc_symbols:       syms
	}
	app.member_facts_cache[uri] = MemberFactsCacheEntry{
		fingerprint: entry.fingerprint
		view:        view
	}
	return view
}
