// Copyright (c) 2025 Alexander Medvednikov. All rights reserved.
// Use of this source code is governed by a GPL license that can be found in the LICENSE file.
module main

import os
import sync
import time

// Persistent, incremental symbol index (audit Stage 4).
//
// The index parses every project `.v` file once into an IndexEntry and keeps it
// keyed by document URI. Consumers (workspace/document symbols, hover docs, call
// hierarchy) query the index instead of re-walking and re-reading the whole
// workspace on every request. Entries are maintained incrementally: document
// notifications and file-watcher events invalidate a single URI, which is then
// re-parsed lazily on the next query. Open documents are always indexed from
// their in-memory buffer (authoritative), unopened files from disk. A per-entry
// content fingerprint avoids re-parsing files that have not changed.

// IndexEntry is the parsed symbol information for one file.
struct IndexEntry {
	conditional_labels                 []GuardedCompletion
	compact                            bool        @[skip]
	outline                            FileOutline @[skip]
	fingerprint                        int // content.hash(); used to skip re-parsing unchanged files
	module_name                        string
	doc_symbols                        []DocumentSymbol  // hierarchical symbols (as parse_document_symbols returns)
	docs                               map[string]string // simple symbol name -> leading vdoc comment
	module_completions                 []IndexedCompletion
	has_conditional_module_completions bool
	has_conditional_public_completions bool
	conditional_lines                  []CompileTimeCondition // declarations guarded by $if/$else or @[if]
	// member_mutability records which struct fields are declared under a `mut:`
	// / `pub mut:` section, keyed by "Type.field". It also includes the fields of
	// anonymous inline struct/union bodies under their module-qualified synthetic
	// type ("@anon:<module>:<line>:<col>.field"), so a cross-file USE resolves an
	// anon body's members through the same index. It is in-memory only (never
	// serialized) and lets the semantics resolver apply the mutable modifier to a
	// field access without re-scanning the declaring source on each request.
	member_mutability map[string]bool
	// anon_field_types maps "Owner.field" -> the module-qualified synthetic type
	// of an anonymous inline `struct { ... }`/`union { ... }` body, so a USE in
	// another file can type `owner.field` back to the body and resolve its
	// members cross-file. In-memory only (never serialized).
	anon_field_types map[string]string
}

fn (entry IndexEntry) condition_at(line int) CompileTimeCondition {
	if entry.compact {
		for i in 0 .. entry.outline.len() {
			row := entry.outline.row(i)
			if row.line == line { return row.guard }
			if row.line > line { break }
		}
		return .none
	}
	return entry.conditional_lines[line] or { CompileTimeCondition.none }
}

// V's string.is_ascii() rejects tabs and line breaks. These still use one
// unit in every LSP encoding, as do all other seven-bit bytes.
fn source_has_single_unit_bytes(content string) bool {
	for c in content {
		if c >= 128 { return false }
	}
	return true
}

// build_index_entry parses `content` into an IndexEntry. Symbol ranges are
// re-encoded into `enc` so document/workspace symbol positions match the
// negotiated encoding for non-ASCII lines (P0-01).
fn build_index_entry(content string, enc PositionEncoding, fingerprint int) IndexEntry {
	lines := content.split_into_lines()
	// Reuse one masked line scan for symbols and completions, instead of
	// allocating two large arrays for every indexed source file.
	code_lines := mask_source_lines(lines)
	symbols := parse_document_symbols_from_lines(lines, code_lines)
	doc_syms := if enc == .utf8 || source_has_single_unit_bytes(content) {
		symbols
	} else {
		encode_document_symbols(symbols, lines, enc)
	}
	conditional_lines := if content.contains('$') || content.contains('@[') {
		conditional_lines_from_masked(code_lines)
	} else {
		[]CompileTimeCondition{len: lines.len}
	}
	module_completion_index := parse_module_member_completions_from_lines(code_lines, conditional_lines, false)
	mut docs := map[string]string{}
	for sym in doc_syms {
		// A method is documented where its value's type is known, never by its
		// name alone (see find_bare_declaration_line).
		if sym.kind == sym_kind_method {
			continue
		}
		// Each symbol's declaration line is range.start.line; read its vdoc.
		doc := extract_doc_comment(lines, sym.range.start.line)
		if doc != '' {
			simple := extract_simple_fn_name(sym.name)
			if simple != '' && simple !in docs {
				docs[simple] = doc
			}
		}
	}
	mut member_mutability := build_member_mutability(lines, doc_syms)
	// Anonymous inline struct/union body members are not top-level struct
	// fields, so the doc-symbol scan above misses them. Build the facts view once
	// (the single per-file parse — 3b) and fold its anon `member_mut` / `field_type`
	// (qualified synthetic names + their mut status) into the same map, so a
	// cross-file USE of an anon member resolves exactly like a named struct
	// field's.
	lexed, _ := lex_v_source(content)
	facts := build_file_facts(lines, lexed)
	anon := facts_anon_index(facts)
	for k, v in anon.member_mut {
		member_mutability[k] = v
	}
	return IndexEntry{
		fingerprint:                        fingerprint
		module_name:                        indexed_module_name(content)
		doc_symbols:                        doc_syms
		docs:                               docs
		module_completions:                 module_completion_index.items
		conditional_labels:                 module_completion_index.conditional_labels
		has_conditional_module_completions: module_completion_index.has_conditional
		has_conditional_public_completions: module_completion_index.has_conditional_public
		conditional_lines:                  conditional_lines
		member_mutability:                  member_mutability
		anon_field_types:                   anon.field_type
	}
}

// build_member_mutability reports which struct fields are declared under a `mut:`
// / `pub mut:` section, keyed by "Type.field", by scanning each struct symbol's
// fields and the access-label sections preceding them (the same scan
// struct_field_is_public uses). The last access label before a field decides.
fn build_member_mutability(lines []string, doc_syms []DocumentSymbol) map[string]bool {
	mut out := map[string]bool{}
	for sym in doc_syms {
		if sym.kind != sym_kind_struct && sym.kind != sym_kind_interface {
			continue
		}
		struct_name := normalize_receiver_type(sym.name)
		if struct_name == '' {
			continue
		}
		for field in sym.children {
			if field.kind != sym_kind_field {
				continue
			}
			mut is_mutable := false
			for line_idx in sym.range.start.line + 1 .. field.range.start.line + 1 {
				if line_idx < 0 || line_idx >= lines.len {
					continue
				}
				label := lines[line_idx].trim_space()
				if label == 'mut:' || label == 'pub mut:' {
					is_mutable = true
				} else if label == 'pub:' || label == 'private:' || label == '__global:' {
					is_mutable = false
				}
			}
			out['${struct_name}.${field.name}'] = is_mutable
		}
	}
	return out
}

// AnonIndexData carries the cross-file view of anonymous inline struct/union
// bodies: the mutability of each body's inner members and the mapping from an
// anon-typed struct field ("Owner.field") to the body's synthetic type name. It
// is derived from the same facts builder the per-file resolver runs, so the
// synthetic name, member set and mut status agree exactly with what a same-file
// USE reads; a USING file therefore resolves those members through the index
// with the same key. Stored in memory on the IndexEntry, never serialized.
struct AnonIndexData {
mut:
	member_mut map[string]bool   // "<@anon:module:line:col>.<field>" -> mutable
	field_type map[string]string // "Owner.field" -> "<@anon:module:line:col>"
}

// facts_anon_index folds the anonymous inline struct/union bodies already parsed
// into `facts` into the cross-file index view. It reads the same facts builder
// the resolver runs for a file's own declarations, so the synthetic name, member
// set and mut status are exactly what a same-file USE would see. It runs at
// index-build time only, never on the resolve/request path.
fn facts_anon_index(facts FileFacts) AnonIndexData {
	mut data := AnonIndexData{
		member_mut: map[string]bool{}
		field_type: map[string]string{}
	}
	for ty in facts.types {
		if !ty.name.starts_with('@anon:') {
			continue
		}
		for m in ty.members {
			data.member_mut['${ty.name}.${m.name}'] = m.mutable
		}
	}
	for ty in facts.types {
		if ty.name.starts_with('@anon:') {
			continue
		}
		for mb in ty.members {
			if mb.typ.starts_with('@anon:') {
				data.field_type['${ty.name}.${mb.name}'] = mb.typ
			}
		}
	}
	return data
}

// A file without a module declaration belongs to main.
fn indexed_module_name(content string) string {
	name := get_module_name(content)
	return if name == '' { 'main' } else { name }
}

// encode_document_symbols re-encodes the character offsets of `syms` (produced
// as UTF-8 byte offsets by parse_document_symbols) into `enc` units, using
// `lines` for the per-line conversion. Recurses into children (fields, members).
fn encode_document_symbols(syms []DocumentSymbol, lines []string, enc PositionEncoding) []DocumentSymbol {
	if enc == .utf8 {
		return syms // already byte offsets
	}
	mut out := []DocumentSymbol{cap: syms.len}
	for sym in syms {
		out << DocumentSymbol{
			name:            sym.name
			kind:            sym.kind
			tags:            sym.tags
			range:           encode_range_chars(sym.range, lines, enc)
			selection_range: encode_range_chars(sym.selection_range, lines, enc)
			children:        encode_document_symbols(sym.children, lines, enc)
		}
	}
	return out
}

// encode_range_chars converts the byte-offset character fields of `r` into `enc`
// units using the corresponding source lines.
fn encode_range_chars(r LSPRange, lines []string, enc PositionEncoding) LSPRange {
	start_line := if r.start.line >= 0 && r.start.line < lines.len {
		lines[r.start.line]
	} else {
		''
	}
	end_line := if r.end.line >= 0 && r.end.line < lines.len {
		lines[r.end.line]
	} else {
		''
	}
	return LSPRange{
		start: Position{
			line: r.start.line
			char: byte_to_encoded_col(start_line, r.start.char, enc)
		}
		end:   Position{
			line: r.end.line
			char: byte_to_encoded_col(end_line, r.end.char, enc)
		}
	}
}

// Group after bulk changes. Resolve aliases once per distinct directory,
// and sort before grouping so each bucket retains deterministic URI order.
// Callers treat the returned slice as read-only.
fn (mut app App) indexed_uris_in_dir(dir string) []string {
	if app.index_dir_generation != app.index_generation
		|| (app.index_dir_uris.len == 0 && app.symbol_index.len > 0) {
		app.index_dir_uris.clear()
		mut canonical := map[string]string{}
		mut uris := app.symbol_index.keys()
		uris.sort()
		for uri in uris {
			parent := os.dir(uri_to_path(uri))
			if parent !in canonical {
				canonical[parent] = normalized_index_path(parent)
			}
			app.index_dir_uris[canonical[parent]] << uri
		}
		app.index_dir_generation = app.index_generation
	}
	return app.index_dir_uris[normalized_index_path(dir)] or { []string{} }
}

// Update the directory map incrementally on a single buffer change. Copy
// just its bucket so a caller already iterating the previous slice can finish.
// Bulk updates and changes to a directory alias still trigger a full rebuild.
fn (mut app App) update_buffer_directory(uri string, was_indexed bool) {
	if app.index_dir_generation + 1 != app.index_generation || app.index_dir_uris.len == 0
		|| uri !in app.open_files {
		return
	}
	dir := normalized_index_path(os.dir(uri_to_path(uri)))
	uris := app.index_dir_uris[dir] or { []string{} }
	if (uri in uris) != was_indexed {
		return
	}
	if uri !in app.symbol_index {
		if was_indexed {
			app.index_dir_uris[dir] = uris.filter(it != uri)
			if app.index_dir_uris[dir].len == 0 {
				app.index_dir_uris.delete(dir)
			}
		}
	} else if !was_indexed {
		mut updated := uris.clone()
		updated << uri
		updated.sort()
		app.index_dir_uris[dir] = updated
	}
	app.index_dir_generation = app.index_generation
}

// index_source_for returns the authoritative content for `uri`: the open buffer
// when the document is open, otherwise the on-disk file. Returns none when the
// file is neither open nor readable.
fn (app &App) index_source_for(uri string) ?string {
	if content := app.open_files[uri] {
		return content
	}
	return os.read_file(uri_to_path(uri)) or { none }
}

// TokenOccurrence is one identifier occurrence in a file, with its position in
// the client's negotiated encoding.
struct TokenOccurrence {
	line       int
	start_char int
	end_char   int
}

fn (p TokenOccurrence) location(uri string) Location {
	return Location{
		uri:   uri
		range: LSPRange{
			start: Position{
				line: p.line
				char: p.start_char
			}
			end:   Position{
				line: p.line
				char: p.end_char
			}
		}
	}
}

// OccEntry caches the identifier occurrences of one file, keyed by content
// fingerprint so unchanged files are not re-tokenized.
struct OccEntry {
	fingerprint int
	occ         map[string][]TokenOccurrence
}

struct OccurrenceInterpolationState {
	quote u8
mut:
	brace_depth int
}

struct OccurrenceScanState {
mut:
	skip_identifiers    bool
	block_comment_depth int
	quote               u8
	raw_string          bool
	interpolations      []OccurrenceInterpolationState
	prev_trailer        int
}

fn add_identifier_occurrence(line_text string, line_idx int, start int, end int, enc PositionEncoding, mut occ map[string][]TokenOccurrence) {
	if start >= end {
		return
	}
	if line_text[start] >= `0` && line_text[start] <= `9` {
		return
	}
	name := line_text[start..end]
	occ[name] << TokenOccurrence{
		line:       line_idx
		start_char: byte_to_encoded_col(line_text, start, enc)
		end_char:   byte_to_encoded_col(line_text, end, enc)
	}
}

// add_attribute_occurrences indexes the identifier-like runs within one
// `LexKind.attribute` token. The lexer folds a qualified attribute name
// (`@[module.attr]`) into a single token, whereas the scanner it replaces
// recorded each part (`module`, `attr`) as its own occurrence; the run-walk
// also skips the `@[`/`]` delimiters, which carry no identifier.
fn add_attribute_occurrences(line_text string, line_idx int, start int, end int, enc PositionEncoding, mut occ map[string][]TokenOccurrence) {
	mut i := start
	for i < end {
		if is_ident_char(line_text[i]) {
			run_start := i
			for i < end && is_ident_char(line_text[i]) {
				i++
			}
			add_identifier_occurrence(line_text, line_idx, run_start, i, enc, mut occ)
		} else {
			i++
		}
	}
}

// scan_literal_identifier_occurrences skips string and rune literal text while
// indexing V string interpolation expressions. It preserves an unterminated
// quote across source lines and returns the byte after the closing quote or the
// end of the line.
fn scan_literal_identifier_occurrences(line_text string, line_idx int, start int, enc PositionEncoding, mut state OccurrenceScanState, mut occ map[string][]TokenOccurrence) int {
	mut col := start
	if state.quote == 0 {
		state.quote = line_text[start]
		col++
	}
	quote := state.quote
	for col < line_text.len {
		if line_text[col] == `\\` && !state.raw_string {
			col += 2
			continue
		}
		if line_text[col] == quote {
			state.quote = 0
			state.raw_string = false
			return col + 1
		}
		if !state.raw_string && line_text[col] == `$` && col + 1 < line_text.len
			&& line_text[col + 1] == `{` {
			state.quote = 0
			state.interpolations << OccurrenceInterpolationState{
				quote: quote
			}
			return scan_code_identifier_occurrences(line_text, line_idx, col + 2, enc, mut state, mut occ)
		}
		col++
	}
	return col
}

// scan_code_identifier_occurrences indexes code between `start` and the end of
// the line. Braced interpolation state is retained across lines, including its
// nested brace depth, and the suspended literal resumes after the matching `}`.
fn scan_code_identifier_occurrences(line_text string, line_idx int, start int, enc PositionEncoding, mut state OccurrenceScanState, mut occ map[string][]TokenOccurrence) int {
	mut col := start
	for col < line_text.len {
		if state.quote != 0 {
			col = scan_literal_identifier_occurrences(line_text, line_idx, col, enc, mut state, mut occ)
			continue
		}
		c := line_text[col]
		if state.block_comment_depth > 0 {
			if col + 1 < line_text.len && c == `/` && line_text[col + 1] == `*` {
				state.block_comment_depth++
				col += 2
				continue
			}
			if col + 1 < line_text.len && c == `*` && line_text[col + 1] == `/` {
				state.block_comment_depth--
				col += 2
				continue
			}
			col++
			continue
		}
		if col + 1 < line_text.len && c == `/` && line_text[col + 1] == `/` {
			return line_text.len
		}
		if col + 1 < line_text.len && c == `/` && line_text[col + 1] == `*` {
			state.block_comment_depth = 1
			col += 2
			continue
		}
		if c in [`r`, `c`] && col + 1 < line_text.len
			&& (line_text[col + 1] == `"` || line_text[col + 1] == `'`) {
			state.raw_string = c == `r`
			col = scan_literal_identifier_occurrences(line_text, line_idx, col + 1, enc, mut state, mut occ)
			continue
		}
		// A lifetime name is an identifier occurrence: rename and references
		// must see it, while the marker itself is not a string quote. Only the
		// current line is scanned, so a `'` opening a continuation line falls
		// back to the previous line's trailing delimiter (`[` or `,` of a
		// multiline generic list) instead of looking like a string opener.
		if c == `'` {
			mut prev_nonspace := previous_nonspace_byte(line_text, col)
			if prev_nonspace == 0 {
				prev_nonspace = state.prev_trailer
			}
			_, life_end := lifetime_at(line_text, col, prev_nonspace)
			if life_end > col {
				if !state.skip_identifiers {
					add_identifier_occurrence(line_text, line_idx, col + 1, life_end, enc, mut occ)
				}
				col = life_end
				continue
			}
		}
		if c == `"` || c == `'` || c == 96 {
			col =
				scan_literal_identifier_occurrences(line_text, line_idx, col, enc, mut state, mut occ)
			continue
		}
		if c == `{` {
			if state.interpolations.len > 0 {
				last := state.interpolations.len - 1
				state.interpolations[last].brace_depth++
			}
			col++
			continue
		}
		if c == `}` && state.interpolations.len > 0 {
			last := state.interpolations.len - 1
			if state.interpolations[last].brace_depth == 0 {
				interpolation := state.interpolations.pop()
				state.quote = interpolation.quote
			} else {
				state.interpolations[last].brace_depth--
			}
			col++
			continue
		}
		if is_ident_char(c) {
			ident_start := col
			col++
			for col < line_text.len && is_ident_char(line_text[col]) {
				col++
			}
			if !state.skip_identifiers {
				add_identifier_occurrence(line_text, line_idx, ident_start, col, enc, mut occ)
			}
			continue
		}
		col++
	}
	return col
}

// lines, but only allocate occurrences and convert columns on candidate lines.
fn extract_declaration_occurrences(lines []string, candidates []DocumentSymbol, enc PositionEncoding) map[string][]TokenOccurrence {
	mut occ := map[string][]TokenOccurrence{}
	mut state := OccurrenceScanState{}
	mut next := 0
	for i, line in lines {
		if next == candidates.len { break }
		state.skip_identifiers = i != candidates[next].selection_range.start.line
		scan_code_identifier_occurrences(line, i, 0, enc, mut state, mut occ)
		trailer := line_trailer_byte(line)
		if trailer >= 0 { state.prev_trailer = trailer }
		for next < candidates.len && candidates[next].selection_range.start.line <= i {
			next++
		}
	}
	return occ
}

// extract_identifier_occurrences returns every identifier occurrence in `content`
// grouped by name, positioned in `enc` units, derived from `lex_v_source`'s
// token stream instead of a hand-rolled scanner. Identifiers and keywords keep
// their full span; lifetime and macro tokens drop their `'`/`$`/`@` sigil;
// attribute names are indexed per identifier-like part. Comment and string
// literal text (including runes) and number literals produce no occurrences.
// This is the reference-index tokenizer: references/rename read candidates from
// here instead of re-walking and re-tokenizing files per request (P1-05).
fn extract_identifier_occurrences(content string, enc PositionEncoding) map[string][]TokenOccurrence {
	lines := content.split_into_lines()
	mut occ := map[string][]TokenOccurrence{}
	tokens, _ := lex_v_source(content)
	for t in tokens {
		// A malformed/unterminated input can lex a token whose line is outside
		// [0, lines.len); degrade gracefully rather than panic (review C12).
		if t.line < 0 || t.line >= lines.len {
			continue
		}
		line_text := lines[t.line]
		tstart := t.start
		tend := t.start + t.len
		match t.kind {
			.identifier, .keyword {
				add_identifier_occurrence(line_text, t.line, tstart, tend, enc, mut occ)
			}
			.lifetime, .macro {
				// Drop the `'` (lifetime) or `$`/`@` (macro) sigil.
				add_identifier_occurrence(line_text, t.line, tstart + 1, tend, enc, mut occ)
			}
			.attribute {
				add_attribute_occurrences(line_text, t.line, tstart, tend, enc, mut occ)
			}
			else {}
		}
	}
	return occ
}

// index_max_occ_entries caps the per-URI occurrence caches. Files nobody has
// open are evicted past the cap and rebuilt on demand, so a references sweep
// over a large workspace cannot pin its token maps in RAM for the session.
const index_max_occ_entries = 512

// occurrences_for returns the identifier occurrences of `uri`, building and
// caching them from the authoritative source (open buffer or disk) and reusing
// the cache while the content fingerprint is unchanged.
fn (mut app App) occurrences_for(uri string) map[string][]TokenOccurrence {
	content := app.index_source_for(uri) or {
		app.ref_occurrences.delete(uri)
		return map[string][]TokenOccurrence{}
	}
	if u64(content.len) > index_max_file_bytes {
		// The gate reindex_uri applies, for the same reason: an occurrence map
		// of a source this large is built without a bound, and the local
		// binding hover builds one per keystroke.
		app.ref_occurrences.delete(uri)
		return map[string][]TokenOccurrence{}
	}
	fp := content.hash()
	if existing := app.ref_occurrences[uri] {
		if existing.fingerprint == fp {
			return existing.occ
		}
	}
	occ := extract_identifier_occurrences(content, app.position_encoding)
	app.ref_occurrences[uri] = OccEntry{
		fingerprint: fp
		occ:         occ
	}
	if app.ref_occurrences.len > index_max_occ_entries {
		app.evict_ref_occurrences()
	}
	return occ
}

// evict_ref_occurrences drops cached occurrence maps for files nobody has
// open until the cache is back under its cap. Open buffers are never evicted:
// hover rebuilds one per keystroke. Evicted files rebuild lazily on the next
// references, rename, or highlight query that needs them.
fn (mut app App) evict_ref_occurrences() {
	for uri in app.ref_occurrences.keys() {
		if app.ref_occurrences.len <= index_max_occ_entries / 2 {
			break
		}
		if uri in app.open_files {
			continue
		}
		app.ref_occurrences.delete(uri)
	}
}

// evict_fuzzy_uri_cache drops per-file prepared fuzzy keys until the cache is
// back under its cap. Open buffers are never evicted: workspace symbol
// queries rebuild evicted files lazily on the next generation change.
fn (mut app App) evict_fuzzy_uri_cache() {
	for uri in app.fuzzy_uri_cache.keys() {
		if app.fuzzy_uri_cache.len <= index_max_occ_entries / 2 {
			break
		}
		if uri in app.open_files {
			continue
		}
		app.fuzzy_uri_cache.delete(uri)
	}
	for uri in app.fuzzy_uri_cache.keys() {
		if app.fuzzy_uri_cache.len <= index_max_occ_entries / 2 {
			break
		}
		app.fuzzy_uri_cache.delete(uri)
	}
}

// drop_index_uri removes all cached index data for `uri`.
fn (mut app App) drop_index_uri(uri string) {
	app.symbol_index.delete(uri)
	app.index_generation++
	app.ref_occurrences.delete(uri)
	app.fuzzy_uri_cache.delete(uri)
	if mut store := app.inlay_fn_cache {
		store.entries.delete(uri)
	}
}

// drop_index_aliases_for_path removes cached URI spellings for the same physical
// file, retaining `keep_uri` when it is the canonical disk key or another open
// buffer still owns the file.
fn (mut app App) drop_index_aliases_for_path(path string, keep_uri string) {
	target_path := normalized_index_path(path)
	// Compute each URI's normalized path once instead of three times.
	mut normalized := map[string]string{}
	for uri in app.symbol_index.keys() {
		normalized[uri] = normalized_index_path(uri_to_path(uri))
	}
	for uri in app.ref_occurrences.keys() {
		if uri !in normalized {
			normalized[uri] = normalized_index_path(uri_to_path(uri))
		}
	}
	for uri in app.index_skipped_uris.keys() {
		if uri !in normalized {
			normalized[uri] = normalized_index_path(uri_to_path(uri))
		}
	}
	for uri, np in normalized {
		if uri == keep_uri || np != target_path {
			continue
		}
		app.symbol_index.delete(uri)
		app.index_generation++
		app.ref_occurrences.delete(uri)
		app.index_skipped_uris.delete(uri)
	}
}

// normalized_index_path returns a stable filesystem key for matching a path
// discovered by a directory walk to an already-open document URI. Resolving the
// real path collapses equivalent URI spellings such as file://localhost/tmp/a.v
// and file:///tmp/a.v. Windows filesystem paths are case-insensitive.
fn normalized_index_path(path string) string {
	mut normalized := os.real_path(path).replace('\\', '/')
	$if windows {
		normalized = normalized.to_lower()
	}
	return normalized
}

// lexical_index_path normalizes separators and case without touching the
// filesystem. Hot paths compare with it first; normalized_index_path
// (real_path) stays the fallback for disagreements caused by symlinks,
// case aliases, or 8.3 short names.
fn lexical_index_path(path string) string {
	mut normalized := path.replace('\\', '/')
	$if windows {
		normalized = normalized.to_lower()
	}
	return normalized
}

// same_index_dir reports whether the directory `path_dir` names the same
// directory as `dir`, whose lexical and canonical forms are `lex_dir` and
// `normalized_dir`. The lexical comparison needs no syscalls and wins in the
// common case; the canonical fallback only runs for symlink, case, or
// 8.3-short-name aliases.
fn same_index_dir(path_dir string, lex_dir string, normalized_dir string) bool {
	if lexical_index_path(path_dir) == lex_dir {
		return true
	}
	return normalized_index_path(path_dir) == normalized_dir
}

// open_index_uris_cached memoizes open_index_uris_by_path for the current
// open-files generation. The map only depends on the open URI set, which
// open_files_generation tracks on every mutation, so it stays exact without
// any TTL. Callers must treat the result as read-only.
fn (mut app App) open_index_uris_cached() map[string]string {
	if app.open_uris_cache_gen == app.open_files_generation {
		return app.open_uris_cache
	}
	mut uris := map[string]string{}
	for uri, _ in app.open_files {
		uris[normalized_index_path(uri_to_path(uri))] = uri
	}
	app.open_uris_cache = uris.clone()
	app.open_uris_cache_gen = app.open_files_generation
	return uris
}

// open_index_uris_by_path maps normalized filesystem paths to the original URI
// supplied by the client. Open buffers are authoritative, so index entries and
// result locations must retain that URI rather than a reconstructed equivalent.
fn (app &App) open_index_uris_by_path() map[string]string {
	mut uris := map[string]string{}
	for uri, _ in app.open_files {
		uris[normalized_index_path(uri_to_path(uri))] = uri
	}
	return uris
}

// index_uri_for_path returns the client's URI when `path` names an open
// document, otherwise it constructs the canonical file URI used for disk files.
fn index_uri_for_path(path string, open_uris_by_path map[string]string) string {
	return open_uris_by_path[normalized_index_path(path)] or { path_to_uri(path) }
}

// path_is_in_removed_workspace reports whether `path` is under a workspace root
// explicitly removed by the client. A currently active root takes precedence,
// allowing a nested folder to be added again under a removed parent.
fn (app &App) path_is_in_removed_workspace(path string) bool {
	return path_is_under_removed_root(path, app.workspace_roots, app.removed_workspace_roots)
}

// path_is_under_removed_root is path_is_in_removed_workspace for a snapshot of
// the roots. The background index worker carries one: the request thread may
// replace the App's root slices at any time, and the worker must not read a
// slice while that happens.
fn path_is_under_removed_root(path string, active_roots []string, removed_roots []string) bool {
	if removed_roots.len == 0 { return false }
	p := path.replace('\\', '/')
	mut active := []string{cap: active_roots.len}
	for root in active_roots {
		active << root.replace('\\', '/')
	}
	mut removed := []string{cap: removed_roots.len}
	for root in removed_roots {
		removed << root.replace('\\', '/')
	}
	for root in active {
		if path_is_within(p, root) {
			return false
		}
	}
	for root in removed {
		if path_is_within(p, root) {
			return true
		}
	}
	return false
}

// reindex_uri (re)parses `uri` from its authoritative source, skipping work when
// the content fingerprint is unchanged. Open buffers are always authoritative.
// Disk-backed entries obey the same file-size and total-entry limits as workspace
// walks, including when this function is reached through file-watcher events.
fn (mut app App) reindex_uri(uri string, symbol_filter ...string) {
	app.index_source_uri(uri, false, symbol_filter[0] or { '' })
}

fn (mut app App) index_source_uri(uri string, outline_only bool, symbol_filter string) {
	if uri !in app.open_files && (source_index_cache_enabled() || source_index_workers() > 1) {
		if open_uri := app.open_index_uris_by_path()[normalized_index_path(uri_to_path(uri))] {
			app.reindex_uri(open_uri)
			return
		}
	}
	mut content := ''
	if open_content := app.open_files[uri] {
		// Open buffers bypass the disk size gate below; apply it here so a
		// huge buffer cannot force an unbounded index build.
		if u64(open_content.len) > index_max_file_bytes {
			app.drop_index_uri(uri)
			app.index_skipped_uris[uri] = true
			return
		}
		content = open_content
		app.index_skipped_uris.delete(uri)
	} else {
		path := uri_to_path(uri)
		if app.path_is_in_removed_workspace(path) {
			app.drop_index_uri(uri)
			app.index_skipped_uris.delete(uri)
			return
		}
		if !os.is_file(path) {
			app.drop_index_uri(uri)
			app.index_skipped_uris.delete(uri)
			return
		}
		if os.file_size(path) > index_max_file_bytes {
			app.drop_index_uri(uri)
			app.index_skipped_uris[uri] = true
			return
		}
		if uri !in app.symbol_index && app.symbol_index.len >= index_max_files {
			app.ref_occurrences.delete(uri)
			app.index_skipped_uris[uri] = true
			return
		}
		content = os.read_file(path) or {
			app.drop_index_uri(uri)
			app.index_skipped_uris[uri] = true
			return
		}
		app.index_skipped_uris.delete(uri)
	}
	// A targeted module walk needn't parse unopened files that cannot contain
	// the requested declaration. A later full walk still indexes these files.
	if symbol_filter != '' && !content.contains(symbol_filter) {
		return
	}
	fp := content.hash()
	if existing := app.symbol_index[uri] {
		if existing.fingerprint == fp && (outline_only || !existing.compact) {
			return
		}
	}
	was_indexed := uri in app.symbol_index
	if uri !in app.open_files && source_index_cache_enabled() {
		entry := source_index_cached_disk_entry_into(uri_to_path(uri), content, app.position_encoding,
			mut app.source_index_cache_stats) or {
			app.drop_index_uri(uri)
			app.index_skipped_uris[uri] = true
			return
		}
		app.symbol_index[uri] = if outline_only { entry.as_outline() } else { entry }
	} else if outline_only && uri !in app.open_files {
		app.symbol_index[uri] = build_outline_entry(content, app.position_encoding, fp)
	} else {
		app.symbol_index[uri] = build_index_entry(content, app.position_encoding, fp)
	}
	app.index_generation++
	if uri in app.open_files { app.buffer_index_updates++ }
	if was_indexed && app.index_dir_generation + 1 == app.index_generation {
		// Promoting an outline or editing a file leaves directory membership intact.
		app.index_dir_generation = app.index_generation
	} else {
		app.update_buffer_directory(uri, was_indexed)
	}
}

// invalidate_index_uri drops a URI's entry so it is re-parsed on next access.
fn (mut app App) invalidate_index_uri(uri string) {
	was_indexed := uri in app.symbol_index
	app.symbol_index.delete(uri)
	app.index_generation++
	if uri in app.open_files { app.buffer_index_updates++ }
	app.update_buffer_directory(uri, was_indexed)
}

// drop_index_under removes indexed symbols and occurrence caches for every file
// whose path is inside `dir_path`, and marks all project dirs for re-walk. Used
// when a workspace folder is removed so its entries do not linger stale. Any
// still-open files are re-indexed from their buffers on the next query.
fn (mut app App) drop_index_under(dir_path string) {
	d := dir_path.replace('\\', '/')
	for uri in app.symbol_index.keys() {
		if path_is_within(uri_to_path(uri).replace('\\', '/'), d) {
			app.symbol_index.delete(uri)
			app.index_generation++
		}
	}
	for uri in app.ref_occurrences.keys() {
		if path_is_within(uri_to_path(uri).replace('\\', '/'), d) {
			app.ref_occurrences.delete(uri)
		}
	}
	for uri in app.index_skipped_uris.keys() {
		if path_is_within(uri_to_path(uri).replace('\\', '/'), d) {
			app.index_skipped_uris.delete(uri)
		}
	}
	app.evict_inlay_fn_cache_under(dir_path)
	// Re-walk on next query (a removed folder must not be re-indexed).
	app.indexed_dirs.clear()
	app.indexed_dir_walk_ms.clear()
	app.index_incomplete_scopes.clear()
}

// Bounds and exclusions for the workspace walk. Without these a stray file
// opened at a large directory (a home dir, /tmp, or the filesystem root) would
// pull the entire tree into the index (audit: "unbounded workspace traversal").
const index_max_files = 20000
const index_max_file_bytes = u64(2 * 1024 * 1024)
// Windows CI uses a limited address space with the TCC/GC runtime; indexing
// tens of thousands of source lines can materialize much more than their disk
// size in symbols, masked text, and completion entries. Bound the *aggregate*
// bytes parsed in each walk, not just individual files. Exceeding this cap is
// an incomplete index: destructive refactors refuse rather than miss usages.
const index_windows_walk_max_bytes = u64(48 * 1024 * 1024)
const index_other_walk_max_bytes = u64(256 * 1024 * 1024)
const index_excluded_dirs = ['.git', '.svn', '.hg', 'node_modules', '.vmodules', 'thirdparty',
	'_build', 'build', 'target', '.cache', 'vls-source-index-v1']

fn source_index_file_name(name string) bool {
	return name.ends_with('.v') || name.ends_with('.vsh')
}

// find_project_root walks up from `dir` looking for a `v.mod` file and returns
// the directory that contains it, or '' if none is found before the filesystem
// root. This models the nearest V project root (audit P1-01).
fn find_project_root(dir string) string {
	mut d := dir
	for d != '' && d != '/' && d != '.' {
		if os.exists(os.join_path(d, 'v.mod')) {
			return d
		}
		parent := os.dir(d)
		if parent == d {
			break
		}
		d = parent
	}
	return ''
}

// project_walk_budget is the file ceiling one project walk uses. It is the
// global cap unless a test lowers it, which is how a genuinely partial walk is
// produced without writing twenty thousand files.
fn (app &App) project_walk_budget() int {
	if app.index_walk_budget > 0 {
		return app.index_walk_budget
	}
	return index_max_files
}

// project_index_byte_budget is the byte ceiling for a project walk. The same
// ceiling applies to synchronous and background refreshes. Tests lower it
// without writing enormous fixtures to reproduce a partial index.
fn (app &App) project_index_byte_budget() u64 {
	if app.index_walk_byte_budget > 0 {
		return app.index_walk_byte_budget
	}
	$if windows {
		return index_windows_walk_max_bytes
	} $else {
		return index_other_walk_max_bytes
	}
}

// collect_v_files recursively gathers `.v` files under `root`, skipping hidden
// and known heavy directories and stopping once `max_files` is reached. It
// returns false when a limit or filesystem error prevents a complete walk, so
// a caller that must know whether the walk was partial learns it here.
fn collect_v_files(root string, max_files int, mut acc []string) bool {
	return collect_v_files_bounded(root, max_files, mut acc)
}

// index_reserve_target is how many index entries a walk should pre-size for,
// clamped to the global file cap. A partial walk reserves what it found, so
// growth toward that cap stays bounded in both cases; 0 means reserve nothing,
// which is also the answer when the index is already at the cap, since no more
// entries can be added however many remain.
fn index_reserve_target(indexed int, found int) int {
	if indexed >= index_max_files || found <= 0 {
		return 0
	}
	mut want := indexed + found
	if want > index_max_files {
		want = index_max_files
	}
	return want
}

// collect_v_files_bounded stops at the caller's file limit, and at four times
// that many directory entries so trees without V files are bounded too.
fn collect_v_files_bounded(root string, max_files int, mut acc []string) bool {
	mut visited := map[string]bool{}
	canonical_root := os.real_path(root).replace('\\', '/')
	mut entries_seen := IndexWalkBudget{}
	return collect_v_files_rec(root, canonical_root, max_files, mut acc, mut visited, mut entries_seen)
}

struct IndexWalkBudget {
	open_uris map[string]string
mut:
	aliases map[string]string
	entries int
}

// collect_v_files_rec is the recursive worker; `visited` holds canonical
// directories and files already seen, so symlink cycles and file aliases cannot
// cause infinite recursion or duplicate index entries. `canonical_root` bounds
// the walk to the workspace: a resolved path that escapes it is skipped.
fn collect_v_files_rec(dir string, canonical_root string, max_files int, mut acc []string, mut visited map[string]bool, mut entries_seen IndexWalkBudget) bool {
	if acc.len >= max_files {
		return false
	}
	real := os.real_path(dir).replace('\\', '/')
	if real in visited {
		return true
	}
	// Containment: os.real_path resolves symlinks, so a symlinked directory whose
	// target lies outside the workspace root is rejected here rather than walked.
	if !path_is_within(real, canonical_root) {
		return true
	}
	visited[real] = true
	entries := os.ls(dir) or { return false }
	for entry in entries {
		if acc.len >= max_files {
			return false
		}
		if entries_seen.entries >= max_files * 4 {
			return false
		}
		entries_seen.entries++
		full := os.join_path(dir, entry)
		if os.is_dir(full) {
			if entry.starts_with('.') || entry in index_excluded_dirs {
				continue
			}
			if !collect_v_files_rec(full, canonical_root, max_files, mut acc, mut visited, mut entries_seen) {
				return false
			}
		} else if source_index_file_name(entry) {
			// Directory containment is not enough: an in-tree file symlink can
			// point outside the workspace. Resolve every candidate and retain it
			// only when its canonical target remains under the canonical root.
			real_file := os.real_path(full).replace('\\', '/')
			if path_is_within(real_file, canonical_root) && real_file !in visited {
				visited[real_file] = true
				// Reuse the canonical containment check to resolve open aliases.
				if entries_seen.open_uris.len > 0 {
					if uri := entries_seen.open_uris[lexical_index_path(real_file)] {
						entries_seen.aliases[full] = uri
					}
				}
				acc << full
			}
		}
	}
	return true
}

// index_refresh_interval_ms bounds how often a directory is re-walked when the
// client provides no file watchers. Without watcher notifications the index would
// otherwise never discover files created after the first walk, nor pick up disk
// edits to unopened files, until the server restarts.
const index_refresh_interval_ms = i64(10_000)

// index_dir_needs_refresh reports whether an already-walked `dir` should be
// re-scanned. Only once the client has actually acknowledged watcher
// registration do we rely on didChangeWatchedFiles and stop re-walking; if the
// client never supported it, or advertised it but rejected the registration
// request, watcher notifications will not arrive, so we keep re-walking on a
// throttled interval to stay fresh.
fn (app &App) index_dir_needs_refresh(dir string) bool {
	if app.watched_files_active {
		return false
	}
	last := app.indexed_dir_walk_ms[dir] or { return true }
	return time.now().unix_milli() - last > index_refresh_interval_ms
}

// reconcile_indexed_dir removes stale entries only after a complete recursive
// walk. A partial walk cannot distinguish deleted files from files it did not
// reach, so reconciling it would incorrectly discard valid indexed symbols.
fn (mut app App) reconcile_indexed_dir(dir string, present map[string]bool, walk_complete bool) {
	if !walk_complete {
		return
	}
	dir_norm := dir.replace('\\', '/')
	for uri in app.symbol_index.keys() {
		if uri in app.open_files || uri in present {
			continue
		}
		if path_is_within(uri_to_path(uri).replace('\\', '/'), dir_norm) {
			app.symbol_index.delete(uri)
			app.index_generation++
			app.ref_occurrences.delete(uri)
			app.fuzzy_uri_cache.delete(uri)
		}
	}
}

// ensure_dirs_indexed makes sure every open buffer and every `.v` file under the
// given project `dirs` has an up-to-date index entry. A dir is walked once and
// then, when no client file watchers are available, re-walked on a throttled
// interval (see index_dir_needs_refresh) so new and changed unopened files are
// still discovered. Unchanged files are skipped via a fingerprint check, so a
// refresh walk only re-parses what actually changed.
fn (mut app App) ensure_dirs_indexed(dirs []string) {
	// Open buffers are authoritative; keep their entries fresh (cheap fingerprint
	// check skips unchanged content).
	for uri, _ in app.open_files {
		app.reindex_uri(uri)
	}
	open_uris_by_path := app.open_index_uris_cached()
	for dir in dirs {
		if dir == '' || dir == '/' || app.path_is_in_removed_workspace(dir) || !os.is_dir(dir) {
			continue
		}
		if dir in app.indexed_dirs && !app.index_dir_needs_refresh(dir) {
			continue
		}
		if source_index_workers() > 1 || source_index_cache_enabled() {
			mut result := app.run_recursive_index_refresh(app.index_refresh_job(dir))
			app.merge_index_refresh(mut result)
			continue
		}
		mut files := []string{}
		scope := 'recursive:${dir}'
		app.index_incomplete_scopes.delete(scope)
		walk_complete := collect_v_files(dir, app.project_walk_budget(), mut files)
		if !walk_complete {
			app.index_incomplete_scopes[scope] = true
		}
		// Pre-size once: inserting thousands of entries one by one would
		// otherwise double the backing store repeatedly, and a late doubling
		// can fail under a fragmented heap (GC_alloc_large abort on big trees).
		// A partial walk reserves what it found, so growth toward the global
		// cap stays bounded in both cases.
		target := index_reserve_target(app.symbol_index.len, files.len)
		if target > 0 {
			app.symbol_index.reserve(u32(target))
		}
		mut present := map[string]bool{}
		for f in files {
			present[index_uri_for_path(f, open_uris_by_path)] = true
		}
		// Reconcile the existing index against what is actually on disk: drop
		// entries for non-open files under `dir` that the walk no longer found.
		// Without client watchers there is no delete notification, so a removed
		// unopened file would otherwise linger in symbol/hover/call results. A
		// partial walk must retain old entries it may simply not have reached.
		app.reconcile_indexed_dir(dir, present, walk_complete)
		mut bytes_seen := u64(0)
		byte_budget := app.project_index_byte_budget()
		for f in files {
			uri := index_uri_for_path(f, open_uris_by_path)
			if uri in app.open_files {
				continue
			}
			// Account for unchanged files as well: an incremental re-walk must
			// not keep a larger index than a fresh walk would be allowed to build.
			size := os.file_size(f)
			if size <= index_max_file_bytes {
				if size > byte_budget - bytes_seen {
					app.drop_index_uri(uri)
					app.index_skipped_uris[uri] = true
					app.index_incomplete_scopes[scope] = true
					continue
				}
				bytes_seen += size
			}
			if uri !in app.symbol_index && app.symbol_index.len >= index_max_files {
				app.index_incomplete_scopes[scope] = true
				break
			}
			app.index_source_uri(uri, true, '')
		}
		app.indexed_dirs[dir] = true
		app.indexed_dir_walk_ms[dir] = time.now().unix_milli()
	}
}

struct ShallowIndexFilter {
	symbol       string
	active_files map[string]bool
}

// ensure_dir_shallow_indexed indexes the `.v` files directly in `dir` (no
// recursion). A V module occupies a single directory, so this is all that is
// needed for same-module lookups such as completion, and it is cheap enough to
// run on a keystroke. New files are always picked up; when the client provides
// no file watchers, already-indexed siblings are also refreshed on a throttled
// interval (fingerprint check skips unchanged content) and entries for files
// deleted from `dir` are reconciled out — otherwise a stale or removed unopened
// sibling would keep contributing completions until restart.
fn (mut app App) ensure_dir_shallow_indexed(dir string, filters ...ShallowIndexFilter) {
	if dir == '' || dir == '/' || app.path_is_in_removed_workspace(dir) || !os.is_dir(dir) {
		return
	}
	scope := 'shallow:${dir}'
	filter := filters[0] or { ShallowIndexFilter{} }
	app.index_incomplete_scopes.delete(scope)
	refresh := app.index_dir_needs_refresh(dir)
	// One real_path per walk for the link-containment fallback. Everything
	// else below is lexical: os.join_path(dir, entry) is trivially inside
	// `dir`, so only symlinks (which can point outside the module scope)
	// pay for canonicalization.
	canonical_dir := os.real_path(dir).replace('\\', '/')
	// Open buffers shadow their disk names. Match them lexically (no
	// real_path per file); a directly contained symlink that aliases an
	// open buffer still resolves through the canonical lookup below, which
	// is built lazily so the common walk never pays for it.
	mut open_lexical := map[string]string{}
	for uri, _ in app.open_files {
		open_path := uri_to_path(uri)
		open_lexical[lexical_index_path(open_path)] = uri
		// A parent directory alias (not just a symlink leaf) can make the walk
		// see the same file under a different spelling. Index the canonical
		// key too so that spelling still resolves to the open buffer.
		open_lexical[normalized_index_path(open_path)] = uri
	}
	mut open_uris_by_path := map[string]string{}
	mut open_uris_loaded := false
	mut present := map[string]bool{}
	mut entries := os.ls(dir) or {
		app.index_incomplete_scopes[scope] = true
		return
	}
	entries.sort()
	mut scan_complete := true
	mut bytes_seen := u64(0)
	byte_budget := app.project_index_byte_budget()
	for entry in entries {
		if !source_index_file_name(entry) {
			continue
		}
		full := os.join_path(dir, entry)
		lex := lexical_index_path(full)
		mut uri := ''
		if lex in open_lexical {
			uri = open_lexical[lex]
		} else {
			// The parent directory may itself be an alias: the walk then sees
			// the file under a different spelling than the open buffer. The
			// walk resolved canonical_dir once, so joining the entry onto it
			// finds the buffer without a per-file real_path.
			canonical_candidate := lexical_index_path(os.join_path(canonical_dir, entry))
			if canonical_candidate in open_lexical {
				uri = open_lexical[canonical_candidate]
			} else if os.is_link(full) {
				// Resolve link candidates so a directly contained link cannot
				// pull an external source into this loose-module scope, and so
				// a link aliasing an open buffer maps to the client's URI.
				// Existence and readability are enforced later by reindex_uri,
				// which already validates every file it indexes.
				if !path_is_within(lexical_index_path(os.real_path(full)), canonical_dir) {
					continue
				}
				if !open_uris_loaded {
					open_uris_by_path = app.open_index_uris_cached()
					open_uris_loaded = true
				}
				uri = index_uri_for_path(full, open_uris_by_path)
			} else {
				uri = path_to_uri(full)
			}
		}
		present[uri] = true
		if uri in app.open_files {
			continue
		}
		is_indexed := uri in app.symbol_index
		if !is_indexed && filter.active_files.len > 0 && entry !in filter.active_files {
			continue
		}
		size := os.file_size(full)
		if size <= index_max_file_bytes {
			if size > byte_budget - bytes_seen {
				app.drop_index_uri(uri)
				app.index_skipped_uris[uri] = true
				app.index_incomplete_scopes[scope] = true
				scan_complete = false
				continue
			}
			bytes_seen += size
		}
		if is_indexed {
			// Already indexed: on a throttled refresh re-read from disk so external
			// edits to unopened siblings are picked up (fingerprint skips no-ops).
			compact := app.symbol_index[uri].compact
			promote := compact && filter.symbol == ''
				&& (filter.active_files.len == 0 || entry in filter.active_files)
			if refresh || promote {
				app.index_source_uri(uri, compact && !promote, '')
			}
			continue
		}
		if app.symbol_index.len >= index_max_files {
			app.index_incomplete_scopes[scope] = true
			scan_complete = false
			break
		}
		app.reindex_uri(uri, filter.symbol)
	}
	if (refresh || !app.watched_files_active) && scan_complete {
		// Reconcile deletions: drop non-open entries for files that were directly
		// in `dir` (shallow, not recursive) but the walk no longer found. When
		// no client file watchers are active there is no delete notification,
		// so without this a removed sibling would linger until the next
		// throttled refresh and keep contributing completions past its
		// deletion. Creation needs no such help: unknown URIs are indexed on
		// every walk regardless of the throttle.
		dir_norm := dir.replace('\\', '/').trim_right('/')
		for uri in app.indexed_uris_in_dir(dir) {
			if uri in app.open_files || uri in present {
				continue
			}
			if os.dir(uri_to_path(uri)).replace('\\', '/').trim_right('/') == dir_norm {
				app.symbol_index.delete(uri)
				app.index_generation++
				app.ref_occurrences.delete(uri)
				app.fuzzy_uri_cache.delete(uri)
			}
		}
		for uri in app.index_skipped_uris.keys() {
			if uri in present {
				continue
			}
			// An oversized/unsaved open buffer is not on disk, so it is never
			// in `present`; deleting it here would lose the skipped marker and
			// make completeness wrongly report true (P1: rename oversize marker).
			if uri in app.open_files {
				continue
			}
			if os.dir(uri_to_path(uri)).replace('\\', '/').trim_right('/') == dir_norm {
				app.index_skipped_uris.delete(uri)
			}
		}
	}
	if refresh {
		app.indexed_dir_walk_ms[dir] = time.now().unix_milli()
	}
}

// IndexScope identifies the project or loose module relevant to one source file.
// Recursive scopes are project/workspace roots; shallow scopes are loose-file
// module directories.
struct IndexScope {
	dir       string
	recursive bool
}

// index_scope_for_uri returns the narrowest configured project scope containing
// `uri`. A nested v.mod inside an active workspace root wins; a v.mod outside a
// configured root does not expand that root. Loose and explicitly removed files
// are limited to their immediate directory.
fn (app &App) index_scope_for_uri(uri string) IndexScope {
	path := uri_to_path(uri).replace('\\', '/')
	dir := os.dir(path).replace('\\', '/')
	if dir == '' || dir == '/' {
		return IndexScope{}
	}
	if app.path_is_in_removed_workspace(path) {
		return IndexScope{
			dir: dir
		}
	}
	mut workspace_root := ''
	for root in app.workspace_roots {
		root_norm := root.replace('\\', '/')
		if path_is_within(path, root_norm) && root_norm.len > workspace_root.len {
			workspace_root = root_norm
		}
	}
	project_root := find_project_root(dir).replace('\\', '/')
	if project_root != '' && project_root != '/'
		&& (workspace_root == '' || path_is_within(project_root, workspace_root)) {
		return IndexScope{
			dir:       project_root
			recursive: true
		}
	}
	if workspace_root != '' {
		return IndexScope{
			dir:       workspace_root
			recursive: true
		}
	}
	return IndexScope{
		dir: dir
	}
}

// path_is_in_index_scope reports whether a file belongs to `scope`.
fn path_is_in_index_scope(path string, scope IndexScope) bool {
	if scope.dir == '' {
		return false
	}
	p := path.replace('\\', '/')
	if scope.recursive {
		return path_is_within(p, scope.dir.replace('\\', '/'))
	}
	return normalized_index_path(os.dir(p)) == normalized_index_path(scope.dir)
}

fn uri_is_in_index_scope(uri string, scope IndexScope) bool {
	return path_is_in_index_scope(uri_to_path(uri), scope)
}

// A read request must not pay for the refresh it finds due. A hover, a
// workspace/symbol, a reference or a prepareRename used to walk the workspace
// on the request thread; they now answer from the index as it stands and leave
// the rebuild to one background worker. The worker walks and parses, but it
// never writes the shared index: a request handler may be reading it, and V
// maps are not safe to read while another thread inserts. Its result is merged
// by the request thread at a point where nothing else is reading the index
// (apply_index_refresh_results), which is the same split the diagnostics worker
// uses when it publishes through the scheduler's mutex.

// IndexRefreshJob is one directory a read request found stale, carrying the
// state the refresh needs. That state is snapshotted on the request thread,
// because the worker must reach the index only through this job: the index it
// rebuilds is the one the request handlers read.
struct IndexRefreshJob {
	dir               string
	indexed_count     int             // entries the index held, for the total entry cap
	fingerprints      map[string]int  // uri -> fingerprint of the entry held
	open_uris         map[string]bool // open buffers, which the request thread indexes
	open_uris_by_path map[string]string
	byte_budget       u64 // maximum source bytes one refresh can retain
	workspace_roots   []string
	removed_roots     []string
	generation        int // open/disk mutation counter when the walk was requested
	started_ms        i64
	position_encoding PositionEncoding
	walk_budget       int
	parse_workers     int = 1
	cache_directory   string
	parser_version    string
}

// IndexRefreshResult is what one refresh walk decided. Nothing in it refers to
// the App, so the request thread can merge it after the worker has stopped.
struct IndexRefreshResult {
mut:
	dir             string
	started_ms      i64
	generation      int
	entries         map[string]IndexEntry // built from the content the walk read
	deletions       []string              // indexed uris whose file the walk no longer found
	skipped         []string              // files left out of the bounded index
	reindexed       int                   // files this walk parsed
	skipped_files   int                   // files whose fingerprint was unchanged
	incomplete      bool
	walk_ms         i64
	source_states   map[string]SourceIndexSourceState
	cache_hits      int
	cache_stores    int
	cache_evictions int
	parse_workers   int = 1
}

// IndexRefreshScheduler owns the single background index worker. It mirrors
// DiagnosticsScheduler: one worker at a time, a done channel the worker closes,
// and a stop that joins it.
@[heap]
struct IndexRefreshScheduler {
mut:
	mutex   sync.Mutex
	pending []IndexRefreshJob
	// outstanding holds every directory with a refresh queued, running, or
	// finished and awaiting its merge. A directory leaves it when the request
	// thread merges the refresh's result, which is what makes a directory's
	// refresh happen once per stale generation however many requests asked.
	outstanding    map[string]bool
	results        []IndexRefreshResult
	worker_running bool
	worker_started bool
	worker_done    chan bool
	// wake carries one token per batch of finished refreshes to the request
	// thread, which is otherwise blocked reading the client: see
	// wait_for_next_message. It is buffered so a worker that finishes while the
	// request thread is busy leaves the notification for the next wait.
	wake            chan bool = chan bool{cap: 1}
	stopped         bool
	workers_started u64
	refreshes       u64
	reindexed_files u64
	skipped_files   u64
}

fn new_index_refresh_scheduler() &IndexRefreshScheduler {
	return &IndexRefreshScheduler{
		outstanding: map[string]bool{}
	}
}

// enqueue records a job and reports whether the caller must start the single
// background worker. A directory that is outstanding is not queued again, so a
// burst of requests coalesces into one refresh, and the one worker ends when
// the queue runs dry instead of lingering.
fn (mut scheduler IndexRefreshScheduler) enqueue(job IndexRefreshJob) bool {
	scheduler.mutex.lock()
	defer {
		scheduler.mutex.unlock()
	}
	if scheduler.stopped || scheduler.outstanding[job.dir] {
		return false
	}
	scheduler.outstanding[job.dir] = true
	scheduler.pending << job
	should_start := !scheduler.worker_running
	if should_start {
		scheduler.worker_started = true
		scheduler.worker_done = chan bool{}
		scheduler.workers_started++
	}
	scheduler.worker_running = true
	return should_start
}

// is_outstanding reports whether a refresh of `dir` is already queued, running,
// or finished and awaiting its merge. The request thread asks first, so a burst
// of requests builds one job snapshot instead of one per request.
fn (mut scheduler IndexRefreshScheduler) is_outstanding(dir string) bool {
	scheduler.mutex.lock()
	defer {
		scheduler.mutex.unlock()
	}
	return scheduler.outstanding[dir]
}

// take_next_job removes the scope to refresh next, and reports that there is
// none by stopping the worker, exactly as the diagnostics scheduler does.
fn (mut scheduler IndexRefreshScheduler) take_next_job() ?IndexRefreshJob {
	scheduler.mutex.lock()
	defer {
		scheduler.mutex.unlock()
	}
	if scheduler.pending.len == 0 {
		scheduler.worker_running = false
		return none
	}
	job := scheduler.pending[0]
	scheduler.pending.delete(0)
	return job
}

// publish_result records a finished refresh, which the request thread merges.
fn (mut scheduler IndexRefreshScheduler) publish_result(result IndexRefreshResult) {
	scheduler.mutex.lock()
	defer {
		scheduler.mutex.unlock()
	}
	scheduler.results << result
	scheduler.refreshes++
	scheduler.reindexed_files += u64(result.reindexed)
	scheduler.skipped_files += u64(result.skipped_files)
	// Wake the request thread so it merges this result even when the client
	// sends nothing else: an idle session must not keep a finished walk unmerged.
	scheduler.wake.try_push(true)
}

// take_results hands the finished refreshes over, clears them, and releases the
// directories they covered so a later request can refresh them again.
fn (mut scheduler IndexRefreshScheduler) take_results() []IndexRefreshResult {
	scheduler.mutex.lock()
	defer {
		scheduler.mutex.unlock()
	}
	if scheduler.results.len == 0 {
		return []IndexRefreshResult{}
	}
	for result in scheduler.results {
		scheduler.outstanding.delete(result.dir)
	}
	finished := scheduler.results.clone()
	scheduler.results = []IndexRefreshResult{}
	return finished
}

// stop_and_wait joins the background index worker, so the process cannot exit
// while a refresh is still reading files. A refresh that is still queued is not
// dropped: the worker drains it before it ends, so what the index is left with
// does not depend on when the shutdown happened to arrive. This is
// DiagnosticsScheduler's stop_and_wait for the index worker; the diagnostics one
// is untouched.
fn (mut scheduler IndexRefreshScheduler) stop_and_wait() {
	scheduler.mutex.lock()
	scheduler.stopped = true
	started := scheduler.worker_started
	done := scheduler.worker_done
	scheduler.mutex.unlock()
	if started {
		_ := <-done or { false }
	}
}

// ensure_indexed_for_request is what a read request calls instead of
// ensure_dirs_indexed. It answers from the index as it stands: not one directory
// is listed on the request thread, and the refresh of whatever is stale is left
// to the background worker, whose result a later request merges.
fn (mut app App) ensure_indexed_for_request(dirs []string) {
	app.ensure_indexed_for_request_skipping(dirs, '')
}

// ensure_indexed_for_request_skipping is ensure_indexed_for_request with one
// open buffer left alone: `skip_uri` keeps its entry as the edit left it.
//
// A request that reads the edited text itself — semantic tokens lexes and
// parses the buffer it is about to classify — does not need the edit's index
// entry: neither the sibling facts nor the imported-module facts it folds read
// the requesting file, and the entry the edit dropped would only be rebuilt from
// the same bytes a second time on the request thread. The entry stays dropped,
// so the next request that does read it (a cross-file lookup) builds it then.
fn (mut app App) ensure_indexed_for_request_skipping(dirs []string, skip_uri string) {
	// Open buffers are authoritative, and didOpen/didChange invalidate their
	// entry, so refresh them here. That is one fingerprint comparison per open
	// file: no directory walk, and no parse of unchanged content.
	for uri, _ in app.open_files {
		if uri == skip_uri {
			continue
		}
		app.reindex_uri(uri)
	}
	// A refresh that already finished is merged before this request answers, so
	// the request after the one that scheduled it sees what it asked for.
	app.apply_index_refresh_results()
	app.schedule_index_refresh(app.stale_index_dirs(dirs))
}

// stale_index_dirs returns the project directories a read request needs indexed:
// those that were never walked, or whose throttle has expired because the client
// has no file watchers (see index_dir_needs_refresh).
fn (mut app App) stale_index_dirs(dirs []string) []string {
	mut stale := []string{}
	for dir in dirs {
		if dir == '' || dir == '/' || app.path_is_in_removed_workspace(dir) || !os.is_dir(dir) {
			continue
		}
		if dir in app.indexed_dirs && !app.index_dir_needs_refresh(dir) {
			continue
		}
		stale << dir
	}
	return stale
}

// schedule_index_refresh queues `dirs` for the single background worker. Without
// a scheduler — every App built by a test, and none other — the refresh runs on
// the request thread instead, which is what these paths did before.
fn (mut app App) schedule_index_refresh(dirs []string) {
	if dirs.len == 0 {
		return
	}
	if mut scheduler := app.index_refresh {
		for dir in dirs {
			if scheduler.is_outstanding(dir) {
				continue
			}
			job := app.index_refresh_job(dir)
			if scheduler.enqueue(job) {
				spawn run_index_refresh_worker(mut app, mut scheduler)
			}
		}
		return
	}
	app.ensure_dirs_indexed(dirs)
}

// index_refresh_job snapshots the index state a refresh of `dir` needs. It runs
// on the request thread, so the snapshot is consistent.
fn (app &App) index_refresh_job(dir string) IndexRefreshJob {
	mut fingerprints := map[string]int{}
	for uri, entry in app.symbol_index {
		fingerprints[uri] = entry.fingerprint
	}
	mut open_uris := map[string]bool{}
	for uri, _ in app.open_files {
		open_uris[uri] = true
	}
	return IndexRefreshJob{
		dir:               dir
		indexed_count:     app.symbol_index.len
		fingerprints:      fingerprints
		open_uris:         open_uris
		open_uris_by_path: app.open_index_uris_by_path()
		byte_budget:       app.project_index_byte_budget()
		workspace_roots:   app.workspace_roots.clone()
		removed_roots:     app.removed_workspace_roots.clone()
		generation:        app.open_files_generation
		started_ms:        time.now().unix_milli()
		position_encoding: app.position_encoding
		walk_budget:       app.project_walk_budget()
		parse_workers:     source_index_workers()
		cache_directory:   if source_index_cache_enabled() {
			source_index_cache_base_dir()
		} else {
			''
		}
		parser_version:    if source_index_cache_enabled() {
			source_index_parser_version()
		} else {
			''
		}
	}
}

// run_index_refresh_worker is the single background index worker. It refreshes
// one directory at a time and returns once the queue is empty, so a burst of
// requests costs one thread that ends with the work.
fn run_index_refresh_worker(mut app App, mut scheduler IndexRefreshScheduler) {
	scheduler.mutex.lock()
	done := scheduler.worker_done
	scheduler.mutex.unlock()
	defer {
		done.close()
	}
	for {
		if job := scheduler.take_next_job() {
			scheduler.publish_result(app.run_recursive_index_refresh(job))
			continue
		}
		return
	}
}

// run_recursive_index_refresh is ensure_dirs_indexed for one directory, with the
// writes collected into a result instead of applied. It reads the filesystem and
// parses, and it touches no App state.
fn (mut app App) run_recursive_index_refresh(job IndexRefreshJob) IndexRefreshResult {
	mut result := IndexRefreshResult{
		dir:        job.dir
		started_ms: job.started_ms
		generation: job.generation
		walk_ms:    time.now().unix_milli()
	}
	mut files := []string{}
	mut visited := map[string]bool{}
	mut walk := IndexWalkBudget{ open_uris: job.open_uris_by_path }
	limit := if job.walk_budget > 0 { job.walk_budget } else { index_max_files }
	root := os.real_path(job.dir).replace('\\', '/')
	walk_complete := collect_v_files_rec(job.dir, root, limit, mut files, mut visited, mut walk)
	result.incomplete = !walk_complete
	mut entries := map[string]IndexEntry{}
	if job.fingerprints.len <= job.open_uris.len && job.parse_workers == 1 && job.cache_directory == '' {
		entries.reserve(u32(files.len + job.open_uris.len))
	}
	// Reconcile before the file loop, while `walk_complete` still says whether
	// every file of the directory was seen: an incomplete walk could simply not
	// have reached a file that is still there (see reconcile_indexed_dir).
	if walk_complete && job.fingerprints.keys().any(it !in job.open_uris) {
		mut present := map[string]bool{}
		for f in files {
			uri := walk.aliases[f] or { path_to_uri(f) }
			if uri in job.fingerprints {
				present[uri] = true
			}
		}
		dir_norm := job.dir.replace('\\', '/')
		for uri, _ in job.fingerprints {
			if uri in present || uri in job.open_uris {
				continue
			}
			if path_is_within(uri_to_path(uri).replace('\\', '/'), dir_norm) {
				result.deletions << uri
			}
		}
	}
	if job.parse_workers > 1 || job.cache_directory != '' {
		run_source_index_pipeline(job, files, mut result)
		return result
	}
	// Only a cold walk can decide eligibility before reading fingerprints.
	// Charge files in walk order, then let workers overlap I/O and parsing.
	mut pool := OutlinePool{}
	if files.len >= 512 && job.fingerprints.keys().all(it in job.open_uris)
		&& os.getenv('VLS_INDEX_WORKERS') == '' {
		result.parse_workers = 3
		pool.start(result.parse_workers, job.position_encoding)
	}
	mut bytes_seen := u64(0)
	mut submitted := 0
	for path in files {
		uri := walk.aliases[path] or { path_to_uri(path) }
		if uri in job.open_uris { continue }
		if path_is_under_removed_root(path, job.workspace_roots, job.removed_roots) {
			result.deletions << uri
			continue
		}
		info := os.stat(path) or {
			result.deletions << uri
			continue
		}
		if info.get_filetype() != .regular {
			result.deletions << uri
			continue
		}
		if info.size > index_max_file_bytes {
			result.skipped << uri
			continue
		}
		if info.size > job.byte_budget - bytes_seen {
			result.skipped << uri
			result.incomplete = true
			continue
		}
		bytes_seen += info.size
		if uri !in job.fingerprints && job.indexed_count + submitted >= index_max_files {
			result.incomplete = true
			result.skipped << uri
			break
		}
		if pool.workers.len > 0 {
			pool.pending << OutlineInput{uri, path, info.size}
			submitted++
			if pool.pending.len == outline_batch_size {
				pool.submit(mut result, mut entries)
			}
			continue
		}
		content := source_index_read_exact(path, info.size) or {
			result.skipped << uri
			continue
		}
		fingerprint := content.hash()
		if previous := job.fingerprints[uri] {
			if previous == fingerprint {
				result.skipped_files++
				continue
			}
		}
		entries[uri] = build_outline_entry(content, job.position_encoding, fingerprint)
		result.reindexed++
		if uri !in job.fingerprints { submitted++ }
	}
	pool.finish(mut result, mut entries)
	result.entries = entries.move()
	return result
}

// apply_index_refresh_results merges the refreshes the background worker
// finished. It runs on the request thread, where no other thread is reading the
// index, which is why the worker never writes the index itself.
fn (mut app App) apply_index_refresh_results() {
	mut scheduler := app.index_refresh or { return }
	mut merged := false
	for mut result in scheduler.take_results() {
		app.merge_index_refresh(mut result)
		merged = true
	}
	if merged {
		// Lenses resolved before this walk merged read as "Find references";
		// ask the editor to resolve them again now that the index can answer.
		// One refresh per merged batch is enough.
		app.request_code_lens_refresh()
	}
}

fn (mut app App) merge_index_refresh(mut result IndexRefreshResult) {
	dir := result.dir
	scope := 'recursive:${dir}'
	if dir == '' || dir == '/' || app.path_is_in_removed_workspace(dir) {
		// A root removed while the refresh ran: nothing it found belongs here.
		return
	}
	// An open-buffer edit or watcher event can update the live index after
	// this worker read the filesystem. The worker's snapshot must never put
	// an older symbol back or resurrect a file deleted by a watcher. Reject
	// the entire stale walk and force the next request to refresh the scope;
	// destructive requests will synchronously rebuild before editing.
	if result.generation != app.open_files_generation {
		app.indexed_dirs.delete(dir)
		app.indexed_dir_walk_ms.delete(dir)
		app.index_incomplete_scopes[scope] = true
		return
	}
	if !os.is_dir(dir) {
		// The folder vanished during the walk, so the walk found nothing in it,
		// which is what a complete walk of it would have recorded.
		result.incomplete = true
	}
	// On the first uncached walk the worker already owns a complete map
	// except for open buffers. Transfer it without copying every row.
	if result.entries.len > 0 && result.source_states.len == 0
		&& app.symbol_index.len <= app.open_files.len
		&& app.symbol_index.keys().all(it in app.open_files) {
		app.index_generation += u64(result.entries.len)
		for uri, entry in app.symbol_index {
			result.entries[uri] = entry
		}
		app.symbol_index = result.entries.move()
	} else if result.entries.len > 0 {
		// Pre-size once, for the same reason ensure_dirs_indexed does.
		app.symbol_index.reserve(u32(index_reserve_target(app.symbol_index.len, result.entries.len)))
	}
	open_paths := if result.source_states.len > 0 {
		app.open_index_uris_by_path()
	} else {
		map[string]string{}
	}
	mut stale_sources := false
	for uri, entry in result.entries {
		if uri in app.open_files {
			continue // the request thread indexes open buffers itself
		}
		if state := result.source_states[uri] {
			if state.path in open_paths { continue }
			if !source_index_state_is_current(state) {
				app.drop_index_uri(uri)
				result.incomplete = true
				stale_sources = true
				continue
			}
		}
		app.symbol_index[uri] = entry
		app.index_generation++
	}
	for uri in result.skipped {
		if uri in app.open_files {
			continue
		}
		app.drop_index_uri(uri)
		app.index_skipped_uris[uri] = true
	}
	for uri in result.deletions {
		if uri in app.open_files {
			continue
		}
		app.drop_index_uri(uri)
		app.index_skipped_uris.delete(uri)
	}
	app.indexed_dirs[dir] = true
	if result.walk_ms > 0 {
		// As in the synchronous walk, throttle from completion. A long
		// initial scan must not immediately queue a second full walk.
		app.indexed_dir_walk_ms[dir] = time.now().unix_milli()
	}
	if stale_sources {
		app.indexed_dirs.delete(dir)
		app.indexed_dir_walk_ms.delete(dir)
	}
	if result.incomplete {
		app.index_incomplete_scopes[scope] = true
	} else {
		app.index_incomplete_scopes.delete(scope)
	}
	app.source_index_cache_stats.hits += result.cache_hits
	app.source_index_cache_stats.misses += result.reindexed
	app.source_index_cache_stats.stores += result.cache_stores
	app.source_index_cache_stats.evictions += result.cache_evictions
	if os.getenv('VLS_PERF_LOG') != '' {
		elapsed_ms := time.now().unix_milli() - result.started_ms
		bypass_tag := if app.source_index_cache_stats.bypass_alarm(source_index_cache_enabled(),
			perf_cache_bypass_min_misses)
		{
			' alarm=source_index_cache_bypass'
		} else {
			''
		}
		app.send_log_message('index-refresh scope=${scope} indexed=${result.reindexed} cache_hits=${result.cache_hits} workers=${result.parse_workers} skipped=${result.skipped_files} deleted=${result.deletions.len} elapsed_ms=${elapsed_ms}${bypass_tag}',
			4)
	}
}

// stop_index_refresh joins the index and auto-import workers before shutdown,
// so the session releases them after their file reads finish.
fn (mut app App) stop_index_refresh() {
	if scan := app.completion_imports_scan {
		_ := <-scan.result or { []ImportableModule{} }
		app.completion_imports_scan = none
	}
	if mut scheduler := app.index_refresh {
		scheduler.stop_and_wait()
	}
}

// index_scope_key names a scope the way the index already stores it: a
// recursive walk of a project root and a shallow walk of a loose module
// directory are different scopes, even for the same directory.
fn index_scope_key(scope IndexScope) string {
	kind := if scope.recursive { 'recursive' } else { 'shallow' }
	return '${kind}:${scope.dir}'
}

// ensure_index_scope indexes only the project/module relevant to a request, on
// the thread that asked. A destructive request (rename, linked editing) must
// not answer before its own scope is indexed; a read request uses
// ensure_index_scope_for_request instead.
fn (mut app App) ensure_index_scope(scope IndexScope) {
	if scope.dir == '' || scope.dir == '/' {
		return
	}
	if scope.recursive {
		app.ensure_dirs_indexed([scope.dir])
		return
	}
	app.ensure_shallow_scope_indexed(scope)
}

// ensure_shallow_scope_indexed indexes the open buffers of `scope` and the
// directory itself, shallowly: a V module occupies one directory, so this is
// all a same-module lookup needs and it costs one listing.
fn (mut app App) ensure_shallow_scope_indexed(scope IndexScope) {
	app.ensure_shallow_scope_indexed_skipping(scope, '')
}

// ensure_shallow_scope_indexed_skipping is ensure_shallow_scope_indexed without
// refreshing `skip_uri`, for a request that reads that buffer itself.
fn (mut app App) ensure_shallow_scope_indexed_skipping(scope IndexScope, skip_uri string) {
	for uri, _ in app.open_files {
		if uri == skip_uri {
			continue
		}
		if uri_is_in_index_scope(uri, scope) {
			app.reindex_uri(uri)
		}
	}
	app.ensure_dir_shallow_indexed(scope.dir)
}

// ensure_index_scope_for_request is the read-request answer to
// ensure_index_scope: the open buffers are refreshed (a fingerprint check per
// open file, no walk), and the scope's walk is left to the background worker.
// A shallow scope stays on the request thread, because it has always been the
// cost of one directory listing.
fn (mut app App) ensure_index_scope_for_request(scope IndexScope) {
	app.ensure_index_scope_for_request_skipping(scope, '')
}

// ensure_index_scope_for_request_skipping is ensure_index_scope_for_request
// that leaves `skip_uri`'s own entry as the edit left it. See
// `ensure_indexed_for_request_skipping` for why a request that reads the buffer
// itself does not need the edit's index entry.
fn (mut app App) ensure_index_scope_for_request_skipping(scope IndexScope, skip_uri string) {
	if scope.dir == '' || scope.dir == '/' {
		return
	}
	if scope.recursive {
		app.ensure_indexed_for_request_skipping([scope.dir], skip_uri)
		return
	}
	app.ensure_shallow_scope_indexed_skipping(scope, skip_uri)
}

// index_is_complete_for_scope reports whether every source relevant to a
// destructive operation in `scope` was indexed.
fn (app &App) index_is_complete_for_scope(scope IndexScope) bool {
	if scope.dir == '' {
		return false
	}
	if index_scope_key(scope) in app.index_incomplete_scopes {
		return false
	}
	for uri, _ in app.index_skipped_uris {
		// An unsaved buffer has no file on disk, so "is there a file" would
		// read a skipped open buffer as indexed and a destructive operation
		// would proceed over references it never saw.
		if uri_is_in_index_scope(uri, scope)
			&& ((uri in app.open_files) || os.is_file(uri_to_path(uri))) {
			return false
		}
	}
	return true
}

// index_is_complete reports whether every discovered disk source was indexed.
// Non-destructive queries may use a partial bounded index. An oversized buffer
// still open counts as not indexed, as it does for a scope: no file may exist
// for it, so the file test alone would miss it.
fn (app &App) index_is_complete() bool {
	if app.index_incomplete_scopes.len > 0 {
		return false
	}
	for uri, _ in app.index_skipped_uris {
		if (uri in app.open_files) || os.is_file(uri_to_path(uri)) {
			return false
		}
	}
	return true
}

// query_module_fn_completions returns free-function completion items from the
// indexed files in `dir` that belong to `module_name`, excluding `exclude_uri`
// and test files. A V module occupies a single directory, so the results are
// constrained to `dir` as well as the module name: without that, distinct
// directories that share a common module name (e.g. `main`) would leak
// completions from unrelated indexed projects into each other. The index must
// already cover the relevant files.
fn (app &App) query_module_fn_completions(module_name string, exclude_uri string, dir string) []Detail {
	// A .vsh script is a standalone program, not another file in this module.
	// Its own declarations are completed directly from the current document.
	if exclude_uri.ends_with('.vsh') { return []Detail{} }
	d := dir.replace('\\', '/').trim_right('/')
	mut items := []Detail{}
	mut uris := app.symbol_index.keys()
	uris.sort()
	for uri in uris {
		if uri == exclude_uri || uri.ends_with('_test.v') || uri.ends_with('.vsh') {
			continue
		}
		if d != '' && os.dir(uri_to_path(uri)).replace('\\', '/').trim_right('/') != d {
			continue
		}
		entry := app.symbol_index[uri] or { continue }
		if module_name != '' && entry.module_name != module_name {
			continue
		}
		// Free functions are the kind-3 subset of the module completions;
		// filtering at query time avoids storing a duplicated item list
		// per file in the index.
		for item in app.completion_entries(uri, entry) {
			if item.kind == 3 {
				items << item.to_detail()
			}
		}
	}
	return items
}

// index_query_dirs returns the project directories to index: the configured
// workspace roots plus the nearest `v.mod` root of each open file. A loose file
// with no project root contributes only its own (already indexed) buffer, so an
// arbitrary parent directory is never recursively walked (P1-01).
fn (app &App) index_query_dirs() []string {
	mut seen := map[string]bool{}
	mut dirs := []string{}
	for root in app.workspace_roots {
		if root != '' && root != '/' && root !in seen {
			seen[root] = true
			dirs << root
		}
	}
	for uri, _ in app.open_files {
		open_path := uri_to_path(uri).replace('\\', '/')
		mut covered := false
		for workspace_root in app.workspace_roots {
			if path_is_within(open_path, workspace_root.replace('\\', '/')) {
				covered = true
				break
			}
		}
		if covered || app.path_is_in_removed_workspace(open_path) {
			continue
		}
		root := find_project_root(os.dir(open_path))
		if root != '' && root != '/' && root !in seen {
			seen[root] = true
			dirs << root
		}
	}
	dirs.sort()
	return dirs
}

// ensure_loose_file_dirs_shallow_indexed shallow-indexes the directory of every
// open file that no recursive project walk covers — a multi-file module opened
// with no `v.mod` and no workspace root. Its sibling `.v` files must be indexed
// so references and rename see every occurrence (a partial rename would leave
// the module uncompilable), but the parent may be an arbitrary directory (a home
// dir, `/tmp`), so it is indexed shallowly rather than walked recursively
// (P1-01). Files already covered by index_query_dirs are skipped.
fn (mut app App) ensure_loose_file_dirs_shallow_indexed() {
	query_dirs := app.index_query_dirs()
	mut done := map[string]bool{}
	for uri, _ in app.open_files {
		dir := os.dir(uri_to_path(uri)).replace('\\', '/')
		if dir == '' || dir == '/' || dir in done {
			continue
		}
		done[dir] = true
		mut covered := false
		for qd in query_dirs {
			if path_is_within(dir, qd.replace('\\', '/')) {
				covered = true
				break
			}
		}
		if !covered {
			if app.path_is_in_removed_workspace(dir) {
				continue
			}
			app.ensure_dir_shallow_indexed(dir)
		}
	}
}

// query_workspace_symbols returns indexed symbols matching `query`,
// ranked by exact/prefix/word-boundary/substring/subsequence preference and
// trigram overlap within each class (see fuzzy_index.v). An empty query lists every indexed
// symbol, including struct fields and enum members as `Parent.child`. The
// index must already be populated.
fn (mut app App) query_workspace_symbols(query string) []WorkspaceSymbol {
	if app.fuzzy_symbols_cache.generation != app.index_generation
		|| app.fuzzy_symbols_cache.uris.len != app.symbol_index.len {
		mut uris := app.symbol_index.keys()
		uris.sort()
		app.fuzzy_symbols_cache = FuzzySymbolsCache{app.index_generation, uris}
	}
	mut results := []WorkspaceSymbol{cap: workspace_symbol_budget}
	mut seen := map[string]bool{}
	nq := fuzzy_normalize(query)
	letters := outline_letters(nq)
	query_tris := fuzzy_trigrams(nq)
	mut ranked := []FuzzyRankedSymbol{cap: workspace_symbol_budget}
	for uri in app.fuzzy_symbols_cache.uris {
		entry := app.symbol_index[uri] or { continue }
		outline := app.search_outline(uri, entry)
		mut parent_idx := 0
		for i in 0 .. outline.len() {
			row := outline.row(i)
			child := row.child()
			if !child { parent_idx = i }
			if row.letters & letters != letters { continue }
			raw := outline.name(i)
			mut offset := 0
			mut parent := ''
			if child {
				parent = outline.name(parent_idx)
				offset = outline_match_offset(parent, nq, 0)
				if offset < nq.len && nq[offset] == `.` { offset++ }
			}
			if outline_match_offset(raw, nq, offset) != nq.len { continue }
			name := if child { '${parent}.${raw}' } else { raw.clone() }
			if query == '' {
				add_workspace_symbol(mut results, mut seen, name, int(row.kind), uri, row.selection())
				if results.len >= workspace_symbol_budget { return results }
				continue
			}
			fuzzy_rank_prepared(mut ranked, name, fuzzy_normalize(name), uri, int(row.kind),
				row.selection(), nq, query_tris, nq.len >= 3)
			if ranked.len >= workspace_symbol_budget * 2 {
				trim_ranked_symbols(mut ranked)
			}
		}
	}
	ranked.sort_with_compare(fuzzy_rank_compare)
	for r in ranked {
		if results.len >= workspace_symbol_budget { break }
		add_workspace_symbol(mut results, mut seen, r.name, r.kind, r.uri, r.sel)
	}
	return results
}

// The rank comparator ends with the same identity fields as add_workspace_symbol.
// Deduplicate before keeping the best batch so repeated hits cannot crowd out
// distinct results. Later batches can still displace any retained match.
fn trim_ranked_symbols(mut ranked []FuzzyRankedSymbol) {
	ranked.sort_with_compare(fuzzy_rank_compare)
	mut kept := 0
	for item in ranked {
		if kept > 0 {
			previous := ranked[kept - 1]
			if fuzzy_rank_compare(&previous, &item) == 0 { continue }
		}
		ranked[kept] = item
		kept++
		if kept == workspace_symbol_budget { break }
	}
	ranked.trim(kept)
}

// find_indexed_doc_in_scope returns the vdoc comment for `name`. When
// `preferred_dir` is set (for a qualified imported symbol), only that module
// directory is searched. Otherwise the current module is preferred and the
// fallback is limited to `scope_root`.
fn (app &App) find_indexed_doc_in_scope(name string, cur_dir string, scope_root string, preferred_dir string) string {
	cd := cur_dir.replace('\\', '/').trim_right('/')
	pd := preferred_dir.replace('\\', '/').trim_right('/')
	mut uris := app.symbol_index.keys().filter(!it.ends_with('.vsh'))
	uris.sort()
	mut uri_dirs := map[string]string{}
	for uri in uris {
		uri_dirs[uri] = os.dir(uri_to_path(uri)).replace('\\', '/').trim_right('/')
	}
	if pd != '' {
		for uri in uris {
			if uri_dirs[uri] != pd {
				continue
			}
			entry := app.symbol_index[uri] or { continue }
			if doc := app.entry_doc(entry, uri, name) {
				if doc != '' {
					return doc
				}
			}
		}
		return ''
	}
	// Pass 1: the current module directory (where a same-module symbol lives).
	if cd != '' {
		for uri in uris {
			if uri_dirs[uri] != cd {
				continue
			}
			entry := app.symbol_index[uri] or { continue }
			if doc := app.entry_doc(entry, uri, name) {
				if doc != '' {
					return doc
				}
			}
		}
	}
	// Pass 2: elsewhere within the same project subtree (imported sibling module).
	sr := scope_root.replace('\\', '/').trim_right('/')
	if sr == '' {
		return ''
	}
	for uri in uris {
		p := uri_to_path(uri).replace('\\', '/')
		if !path_is_within(p, sr) || uri_dirs[uri] == cd {
			continue
		}
		entry := app.symbol_index[uri] or { continue }
		if doc := app.entry_doc(entry, uri, name) {
			if doc != '' {
				return doc
			}
		}
	}
	return ''
}

// uri_within_any reports whether `uri`'s path lies within any of `dirs`.
fn uri_within_any(uri string, dirs []string) bool {
	p := uri_to_path(uri).replace('\\', '/')
	for d in dirs {
		if path_is_within(p, d.replace('\\', '/')) {
			return true
		}
	}
	return false
}

// find_indexed_fn returns the (uri, symbol) of the first indexed function or
// method whose simple name matches `name`. `_test.v` declarations are skipped
// unless `include_tests` is set, so call hierarchy from production code never
// resolves into a same-named test helper just because of URI ordering; a query
// originating in a test file passes include_tests so its own helpers resolve.
// When `dirs` is non-empty the search is confined to files within those
// directories, so a same-named function in an unrelated indexed root is not
// returned (P1-04) — the global index can span multiple workspace roots.
fn (app &App) find_indexed_fn(name string, include_tests bool, dirs []string) ?(string, DocumentSymbol) {
	mut uris := app.symbol_index.keys().filter(!it.ends_with('.vsh'))
	uris.sort()
	for uri in uris {
		if !include_tests && uri.ends_with('_test.v') {
			continue
		}
		if dirs.len > 0 && !uri_within_any(uri, dirs) {
			continue
		}
		entry := app.symbol_index[uri] or { continue }
		for sym in entry.symbols() {
			if sym.kind != sym_kind_function && sym.kind != sym_kind_method {
				continue
			}
			if extract_simple_fn_name(sym.name) == name {
				return uri, sym
			}
		}
	}
	return none
}
