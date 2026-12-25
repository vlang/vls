// Copyright (c) 2025 Alexander Medvednikov. All rights reserved.
// Use of this source code is governed by a GPL license that can be found in the LICENSE file.
module main

import os
import strings

// The resolver: the step that turns the classifier's guesses into definite
// answers. It upgrades only the tokens the classifier marked provisional, using
// a module table built from this file's own parse facts. It never consults the
// compiler or the index: a symbol a sibling or imported file defines is out of
// scope here, and an answer the resolver cannot give leaves the heuristic kind
// in place. Spans are never changed — resolution corrects only type_idx/
// mod_bits.

enum SymbolClass {
	typ
	function
	method
	field
	variable
	constant
	global
	enum_member
}

struct SemSymbol {
	class     SymbolClass
	mutable   bool
	is_global bool
}

// ModuleTable is the resolve view over a single file's declarations. It is built
// from FileFacts and answers "is this an unambiguous symbol of the file's own
// module" with no host state.
struct ModuleTable {
mut:
	types     map[string]TypeKind
	functions map[string]bool
	constants map[string]bool
	globals   map[string]bool
	// methods indexes function facts that carry a receiver, by receiver type.
	methods map[string]map[string]bool
	// members indexes member facts (fields and enum values) by owning type name.
	members map[string]map[string]MemberFacts
}

// SemResolver holds the file's module table plus the token context resolution
// needs. When resolving a file on its own it never touches the index, so no IO
// or compiler runs on the request path. It deliberately does not own a
// FileFacts reference: facts are short-lived, so the caller passes them into
// the correction pass.
struct SemResolver {
	table ModuleTable
	lines []string
mut:
	bare_memo   map[string]SemSymbol
	member_memo map[string]SemSymbol
	// imported_bare holds the bare targeted-import names (keyed WITHOUT a module
	// alias) for this file, built in resolve_local from the app resolve context.
	// It lets a bare symbol pulled in by `import a { X }` resolve to its real
	// class. File-local symbols always win (checked first in resolve_bare). The
	// file-only path never populates it, so it stays empty there.
	imported_bare map[string]SemSymbol
}

// build_module_table folds a FileFacts into the resolver's symbol tables.
fn build_module_table(facts &FileFacts) ModuleTable {
	mut t := ModuleTable{
		types:     map[string]TypeKind{}
		functions: map[string]bool{}
		constants: map[string]bool{}
		globals:   map[string]bool{}
		methods:   map[string]map[string]bool{}
		members:   map[string]map[string]MemberFacts{}
	}
	for ty in facts.types {
		t.types[ty.name] = ty.kind
		if ty.name !in t.members {
			t.members[ty.name] = map[string]MemberFacts{}
		}
		for mb in ty.members {
			t.members[ty.name][mb.name] = mb
		}
	}
	for f in facts.functions {
		if f.receiver_type != '' {
			if f.receiver_type !in t.methods {
				t.methods[f.receiver_type] = map[string]bool{}
			}
			t.methods[f.receiver_type][f.name] = true
		} else {
			t.functions[f.name] = true
		}
	}
	for name, b in facts.constants {
		if b.kind == .constant {
			t.constants[name] = true
		}
	}
	for name, b in facts.globals {
		if b.kind == .global {
			t.globals[name] = true
		}
	}
	return t
}

// new_resolver builds a resolver from its module table and the file's lines.
fn new_resolver(table ModuleTable, lines []string) SemResolver {
	return SemResolver{
		table:         table
		lines:         lines
		bare_memo:     map[string]SemSymbol{}
		member_memo:   map[string]SemSymbol{}
		imported_bare: map[string]SemSymbol{}
	}
}

// resolve_bare answers what a bare (unqualified) identifier in this file's own
// module is. It consults the file's module table first (file-local symbols
// shadow any imported name — V's rule), then the bare targeted-import names this
// file pulls in. It never invents an answer: an unknown name yields none.
fn (mut r SemResolver) resolve_bare(name string) ?SemSymbol {
	if name in r.bare_memo {
		return r.bare_memo[name]
	}
	mut info := SemSymbol{}
	mut found := true
	if name in r.table.types {
		info = SemSymbol{
			class: .typ
		}
	} else if name in r.table.constants {
		info = SemSymbol{
			class: .constant
		}
	} else if name in r.table.globals {
		info = SemSymbol{
			class:     .global
			mutable:   true
			is_global: true
		}
	} else if name in r.table.functions {
		info = SemSymbol{
			class: .function
		}
	} else if name in r.imported_bare {
		// A bare targeted-import name (`import a { X }`), checked only after the
		// file's own table so a file-local symbol shadows an imported one. The
		// class is the module completion's class, keyed without an alias.
		info = r.imported_bare[name]
	} else {
		found = false
	}
	if found {
		r.bare_memo[name] = info
		return info
	}
	return none
}

// resolve_member answers what `name` is on a receiver known to be `owner_type`.
// An unresolved owner type leaves the provisional kind in place.
fn (mut r SemResolver) resolve_member(owner_type string, name string) ?SemSymbol {
	key := '${owner_type}.${name}'
	if key in r.member_memo {
		return r.member_memo[key]
	}
	base := owner_type.all_after('&').all_before('[').all_after('.')
	mut info := SemSymbol{}
	mut found := true
	if m := r.table.members[base][name] {
		if m.kind == .enum_value {
			// An enum value member resolves to the enumMember kind at every use
			// (`Color.red`, `c := Color.red`, `is Color.red`), whichever token
			// class the classifier guessed for the member name.
			info = SemSymbol{
				class: .enum_member
			}
		} else {
			info = SemSymbol{
				class:   .field
				mutable: m.mutable
			}
		}
	} else if base in r.table.methods && name in r.table.methods[base] {
		info = SemSymbol{
			class: .method
		}
	} else {
		found = false
	}
	if found {
		r.member_memo[key] = info
		return info
	}
	return none
}

// receiver_type_of resolves the declared type of an identifier used as a member
// receiver at byte column `col` on `line`, from the file's own bindings
// (parameters, receivers and constructor-init locals carry a `typ`). The column
// makes the lookup scope-aware, so a same-line inner binding corrects a
// receiver where an outer one would not. Unknown when ''.
fn receiver_type_of(facts &FileFacts, receiver string, line int, col int) string {
	if receiver == '' {
		return ''
	}
	if bind := facts.binding_at(receiver, line, col) {
		if bind.typ != '' {
			return bind.typ
		}
	}
	return ''
}

// file_member_chain_owner resolves the owner type of a dotted member chain
// (`o.x`) from the file's own facts: the first element types as a binding, then
// each `.name` resolves as a field of the running owner via its declared type.
// When a field's declared type is an anonymous inline struct/union, its
// synthetic `@anon:...` name is carried forward, so a deeper member (`o.x.a`)
// resolves `a` inside that nameless body. Returns '' when any step finds no
// file-local owner. Only anon-typed fields carry a declared type in the facts
// (named fields leave `MemberFacts.typ` empty), so this resolves exactly the
// anon-chain case without perturbing the index-driven path for named types.
fn file_member_chain_owner(facts &FileFacts, chain string, line int, col int) string {
	mut parts := chain.split('.')
	if parts.len == 0 {
		return ''
	}
	mut owner := receiver_type_of(facts, parts[0], line, col)
	for i in 1 .. parts.len {
		if owner == '' {
			return ''
		}
		owner = file_field_declared_type(facts, owner, parts[i])
	}
	return owner
}

// file_field_declared_type returns the declared type of the field `name` on the
// file-local type `owner`, or '' when not found. The type is the member's
// `MemberFacts.typ`, which is only filled for anonymous inline struct/union
// field types (their `@anon:...` synthetic name).
fn file_field_declared_type(facts &FileFacts, owner string, name string) string {
	for t in facts.types {
		if t.name != owner {
			continue
		}
		for m in t.members {
			if m.name == name {
				return m.typ
			}
		}
	}
	return ''
}

// ctx_member_chain_owner types a dotted member chain (`b.st`) whose final owner
// is an anonymous body in an imported module: it walks each field through
// ctx.anon_field_types ("Owner.field" -> synthetic "@anon:...") and carries the
// synthetic name forward, so `b.st.val` resolves `val` inside the body. Mirrors
// file_member_chain_owner (which reads the using file's own facts) for the
// imported case. Returns '' when any step is not a known anon-typed field.
fn ctx_member_chain_owner(ctx &AppResolveCtx, facts &FileFacts, chain string, line int, col int) string {
	mut parts := chain.split('.')
	if parts.len < 2 {
		return ''
	}
	mut owner := receiver_type_of(facts, parts[0], line, col)
	if owner == '' {
		return ''
	}
	for i in 1 .. parts.len {
		owner = ctx.anon_field_types['${member_receiver_base(owner)}.${parts[i]}'] or { return '' }
	}
	return owner
}

// correct walks the classified tokens and upgrades provisional ones from the
// module table. Non-provisional tokens pass through untouched.
fn (mut r SemResolver) correct(facts &FileFacts, tokens []SemToken, lines []string) []SemToken {
	if tokens.len == 0 {
		return tokens
	}
	mut out := []SemToken{cap: tokens.len}
	for tok in tokens {
		if !tok.provisional {
			out << tok
			continue
		}
		line_txt := if tok.line < lines.len { lines[tok.line] } else { '' }
		word := token_word(tok, line_txt)
		mut t := tok
		if tok.type_idx == sem_tok_variable || tok.type_idx == sem_tok_type {
			// A bare name (no leading dot). Promote a type/function, or add the
			// constant/global modifier.
			r.correct_bare(mut t, word)
		} else if tok.type_idx == sem_tok_function && bare_call_before(line_txt, tok) {
			// A bare call `Name(` where Name is a declared type is a type
			// conversion or constructor, so it falls to `type`. Only a real
			// `.typ` answer (resolve_bare returning none leaves the provisional
			// kind in place, per the contract on lines 8-13) demotes the call.
			if info := r.resolve_bare(word) {
				if info.class == .typ {
					t.type_idx = sem_tok_type
				}
			}
		} else if tok.type_idx == sem_tok_method || tok.type_idx == sem_tok_field {
			// A member access `.name` / `.name(`. Type the receiver and correct
			// method<>field from the owner's members.
			receiver := r.receiver_word(tok, line_txt)
			mut owner := receiver_type_of(facts, receiver, tok.line, tok.start)
			// An enum value receiver is often the bare type name (`Color.red`,
			// `State.for`), which is not a binding with a `typ`. Fall back to the
			// file's own known types so a directly-named enum receiver resolves
			// without the index.
			if owner == '' && receiver in r.table.types {
				owner = receiver
			}
			// A bare shorthand `.red` has no receiver. The file-local table alone
			// infers its owner when exactly one file enum declares the member;
			// the app-aware (index/match) union uses the wider module set.
			if owner == '' && receiver == '' {
				owner = r.file_local_enum_owner(word)
			}
			if owner != '' {
				info := r.resolve_member(owner, word) or { SemSymbol{} }
				if tok.type_idx == sem_tok_method && info.class == .field {
					t.type_idx = sem_tok_field
				} else if tok.type_idx == sem_tok_field && info.class == .method {
					t.type_idx = sem_tok_method
				} else if info.class == .enum_member {
					// An enum value use (`Color.red`) resolves to enumMember from
					// any heuristic start (field, method, or — for a reserved
					// keyword member like `State.for` — keyword).
					t.type_idx = sem_tok_enum_member
				}
				if info.mutable {
					t.mod_bits |= sem_mod_mutable
				}
			}
		}
		out << t
	}
	return out
}

// ---------------------------------------------------------------------------
// App-aware resolution. This extends the file-local resolver with answers that
// live outside the file's own module table: imported module symbols
// (`alias.name`) and receiver types the in-memory index can type (via
// `expression_type`), including field mutability. It never forces a compiler:
// an answer the index does not hold (use_compiler) is left to the heuristic.
// The file-local pipeline is unchanged, so the no-IO resolve path still holds.

// AppResolveCtx is the server-state a resolution pass may read. It is built
// from the in-memory index and already-open files only, so building it does not
// read from disk or run a compiler.
struct AppResolveCtx {
mut:
	// import_symbols maps "alias.name" -> symbol class from each imported
	// module's public completions.
	import_symbols map[string]SemSymbol
	// member_mutability records whether each struct field (of any indexed
	// type) sits under a `mut:` / `pub mut:` section, keyed by "Type.field".
	// Presence of a key already means the name is a field of that type.
	member_mutability map[string]bool
	// anon_field_types maps an inheriting real type's anon-typed field
	// ("Owner.field") to the field body's module-qualified synthetic type name
	// ("@anon:module:line:col"), for imported modules. A member access chained
	// through such a field (`b.st.val`) types `st` to the synthetic name so the
	// final member's mutability resolves inside the anonymous body.
	anon_field_types map[string]string
	// type_methods records which names are methods on an indexed type, keyed
	// by "Type.name", so a receiver's method call resolves without the index's
	// disk-walking member lookup.
	type_methods map[string]bool
	// enum_owner maps an enum member name to its owning enum type name for
	// enums declared OUTSIDE the current document (a sibling file of the same
	// module, or an imported module). A bare shorthand enum use (`.playback`,
	// `.success`) whose enum lives in another file resolves through it, exactly
	// as FileFacts-local enums do through the module table. A member name that
	// several folded enums declare is ambiguous and records no owner. The
	// current file's own enums are never recorded here; the file-local module
	// table answers them and remains the single same-file source.
	enum_owner map[string]string
	// enum_members records each enum-member of a cross-file (sibling-module or
	// imported) enum, keyed by "Type.member". It lets a receiver whose type is
	// such an enum resolve `owner.name` to the enumMember class even though the
	// owner is not in the current document's module table. Presence means `name`
	// is a real enum member of `Type` (the index records every member).
	enum_members map[string]bool
	// targeted_alias maps a renamed targeted-import bare name to the module's
	// real export name (`Widget as W` -> `W` -> `Widget`). A member access on a
	// value bound to the alias (`w := W{}` then `w.count`) types the receiver as
	// the alias `W`, but the member-mutability and method facts are keyed by the
	// real export `Widget`. resolve_member_app falls back through this map so
	// the mutable modifier and method calls still resolve for a renamed import.
	targeted_alias map[string]string
}

// AppResolveCtxCacheEntry memoizes one requesting document's resolve context
// together with the dependency signature it was built from. A context is a pure
// function of the indexed entries it folds, so the signature — their content
// fingerprints plus the requesting document's module name and import bindings —
// decides whether a stored context is still valid.
struct AppResolveCtxCacheEntry {
mut:
	signature string
	ctx       AppResolveCtx
}

// app_resolve_ctx_cache_max bounds the memoized contexts. Only the documents
// being queried need one, so a small window covers a normal session, and
// clearing the whole map keeps a long one bounded.
const app_resolve_ctx_cache_max = 16

// merged_import_paths merges the two import sources the context folds: the
// line-based `alias -> module path` map, and the lexer-accurate facts, whose
// aliases (inline group imports, targeted names) the line scanner misses.
fn merged_import_paths(import_paths map[string]string, import_facts map[string]ImportFact) map[string]string {
	mut iter_paths := map[string]string{}
	for k, v in import_paths {
		iter_paths[k] = v
	}
	for alias, fact in import_facts {
		if alias !in iter_paths {
			iter_paths[alias] = fact.module_path
		}
	}
	return iter_paths
}

// dir_fingerprint_signature renders one indexed directory's (uri, fingerprint)
// pairs in URI order, leaving `skip_uri` out. Two equal strings prove that every
// entry the fold can read from that directory still holds the same content. The
// entry's compactness is part of the key: a config change can rebuild an entry
// with identical content but a reduced (compact) symbol set, and the fold reads
// more than the compact form carries.
fn (mut app App) dir_fingerprint_signature(dir string, skip_uri string) string {
	uris := app.indexed_uris_in_dir(dir)
	mut sig := strings.new_builder(uris.len * 24)
	for u in uris {
		if u == skip_uri {
			continue
		}
		entry := app.symbol_index[u] or { continue }
		sig.write_string(u)
		sig.write_u8(`@`)
		sig.write_decimal(i64(entry.fingerprint))
		sig.write_u8(if entry.compact { `c` } else { `f` })
		sig.write_u8(`;`)
	}
	return sig.str()
}

// app_resolve_ctx_signature renders everything build_app_resolve_ctx depends on:
// the requesting document's module name, its import bindings (alias -> module
// path, resolved module directory, targeted names) and the content fingerprint
// of every indexed entry the fold reads. `dirs` holds the module directories
// already resolved for the caller, so the resolution is not repeated here.
fn (mut app App) app_resolve_ctx_signature(uri string, work_dir string, iter_paths map[string]string, dirs map[string]string, import_facts map[string]ImportFact, module_name string) string {
	mut sig := strings.new_builder(512)
	sig.write_string(module_name)
	sig.write_u8(`|`)
	mut aliases := iter_paths.keys()
	aliases.sort()
	for alias in aliases {
		sig.write_string(alias)
		sig.write_u8(`=`)
		sig.write_string(iter_paths[alias])
		sig.write_u8(`=`)
		sig.write_string(dirs[alias])
		if fact := import_facts[alias] {
			sig.write_u8(`[`)
			for name in fact.names {
				sig.write_string(name)
				sig.write_u8(`,`)
			}
			mut renamed := fact.renamed.keys()
			renamed.sort()
			for from in renamed {
				sig.write_string(from)
				sig.write_u8(`:`)
				sig.write_string(fact.renamed[from])
				sig.write_u8(`,`)
			}
			sig.write_u8(`]`)
		}
		sig.write_u8(`;`)
	}
	if module_name != '' {
		sig.write_string(app.dir_fingerprint_signature(work_dir, uri))
	}
	for alias in aliases {
		dir := dirs[alias]
		if dir == '' {
			continue
		}
		sig.write_string(dir)
		sig.write_u8(`:`)
		sig.write_string(app.dir_fingerprint_signature(dir, ''))
	}
	return sig.str()
}

// module_completion_symbol maps an indexed public-completion item's kind to a
// resolver symbol class. V top-level declarations are types, functions, consts
// or (`__global`) globals; kind 6 is therefore a global.
fn module_completion_symbol(item IndexedCompletion) SemSymbol {
	match item.kind {
		21 { // CompletionItemKind.Constant
			return SemSymbol{ class: .constant }
		}
		6 { // CompletionItemKind.Variable -> __global
			return SemSymbol{
				class:     .global
				mutable:   true
				is_global: true
			}
		}
		22, 13, 8, 7 { // Struct / Enum / Interface / Class
			return SemSymbol{ class: .typ }
		}
		else {
			return SemSymbol{ class: .function }
		}
	}
}

// build_app_resolve_ctx collects the imported-module symbol tables and the field
// mutability facts the resolver may use, without IO: only indexed entries that
// already live in-memory are consulted. It also folds the current document's own
// module's sibling files, so a same-module (import-free) field or method that a
// sibling file declares resolves cross-file exactly like an imported one does.
//
// Targeted (symbol) imports are folded too: `import_facts` carries each alias's
// `ImportFact{ names, renamed }` (from `handle_import`), and every name that is a
// real export of that module is registered again keyed WITHOUT the alias — a bare
// `X` from `import a { X as Y }` becomes `import_symbols['Y']` with the class of
// the module's exported `X`, so a bare targeted use resolves like a qualified one.
//
// Interface data fields under a `mut:` section are folded too: the
// document-symbol parser emits interface field children and
// `build_member_mutability` indexes both struct and interface fields, so an
// interface field read cross-file resolves to `field` + `mutable` exactly
// like a struct's would.
fn build_app_resolve_ctx(mut app App, uri string, import_paths map[string]string, import_facts map[string]ImportFact, module_name string) AppResolveCtx {
	work_dir := os.dir(uri_to_path(uri))
	iter_paths := merged_import_paths(import_paths, import_facts)
	mut dirs := map[string]string{}
	for alias, module_path in iter_paths {
		dirs[alias] = app.resolve_indexed_import_module_dir(module_path, work_dir)
	}
	// The context is memoized per requesting document and validated by a
	// dependency signature, so repeated requests against the same indexed
	// content never re-fold the same sibling and imported-module facts. The
	// requesting document's own entry is left out of both the fold and the
	// signature: the file-local module table already answers its own members,
	// so including it would only make every keystroke in the edited buffer
	// invalidate the context for that buffer.
	signature := app.app_resolve_ctx_signature(uri, work_dir, iter_paths, dirs, import_facts,
		module_name)
	if cached := app.app_resolve_ctx_cache[uri] {
		if cached.signature == signature {
			return cached.ctx
		}
	}
	mut ctx := AppResolveCtx{}
	// Same-module siblings: this file lives in its module's directory, so the
	// module's other files are the indexed entries of that directory that belong
	// to the same module and are active build sources. `indexed_uris_in_dir`
	// reads only the in-memory index and `active_indexed_source_file_names` is
	// the existing, cached active-source set the request path already uses
	// elsewhere, so no new disk walk or compile happens here. The current
	// document is skipped: its members are answered by the file-local module
	// table, and skipping it keeps the context independent of the buffer being
	// edited.
	if module_name != '' {
		sibling_uris := app.indexed_uris_in_dir(work_dir)
		if sibling_uris.len > 0 {
			cur_name := os.file_name(uri_to_path(uri))
			active_test_name := if cur_name.ends_with('_test.v') { cur_name } else { '' }
			active_names := app.active_indexed_source_file_names(work_dir, active_test_name)
			for indexed_uri in sibling_uris {
				if indexed_uri == uri {
					continue
				}
				entry := app.symbol_index[indexed_uri] or { continue }
				if entry.module_name != module_name {
					continue
				}
				if os.file_name(uri_to_path(indexed_uri)) !in active_names {
					continue
				}
				fold_member_facts(mut ctx, app.member_facts(indexed_uri, entry))
			}
		}
	}
	// Imports: `iter_paths` merges both import sources (see
	// `merged_import_paths`) and `dirs` holds each alias's module directory,
	// resolved once above for the dependency signature.
	for alias, module_path in iter_paths {
		dir := dirs[alias]
		// This alias's module exports by label, collected so a bare targeted name
		// is confirmed against a real export (V rejects a targeted import that
		// names a non-export at compile time) and typed from that export's class.
		// It is populated in BOTH branches: a subdir module (`a/`) and a
		// same-directory sibling file declaring `module a` (`imported.v`, no
		// `a/` dir), so the shared targeted-import registration below runs for
		// each path.
		mut export_symbols := map[string]SemSymbol{}
		if dir == '' {
			// No module directory. V also accepts an import satisfied by a
			// same-directory file whose name differs from its module name
			// (`imported.v` declaring `module a`): there is no `a/` dir so
			// `resolve_indexed_import_module_dir` resolves to ''. Fall back to
			// the current document's directory and fold the indexed sibling(s)
			// whose module name matches `module_path`, exactly as the subdir path
			// below does, so a targeted `import a { No, boo }` (qualified `a.boo`,
			// bare `boo`/`No`) resolves to the real class. The directory is
			// shallow-indexed first so a sibling not yet indexed in this session
			// is picked up by its real on-disk path; the scan is throttled by
			// `index_dir_needs_refresh` and never runs a compiler.
			mut sibling_uris := app.indexed_uris_in_dir(work_dir)
			if sibling_uris.len == 0 {
				app.ensure_dir_shallow_indexed(work_dir)
				sibling_uris = app.indexed_uris_in_dir(work_dir)
			}
			for indexed_uri in sibling_uris {
				entry := app.symbol_index[indexed_uri] or { continue }
				if entry.module_name != module_path {
					continue
				}
				for item in entry.module_completions {
					if item.label != '' {
						sym := module_completion_symbol(item)
						ctx.import_symbols['${alias}.${item.label}'] = sym
						if item.label !in export_symbols {
							export_symbols[item.label] = sym
						}
					}
				}
				fold_member_facts(mut ctx, app.member_facts(indexed_uri, entry))
			}
		} else {
			// Ensure the imported module is shallowly indexed so its
			// `member_mutability` facts are present even on a fresh session whose
			// module has not been background-indexed yet. Guard on the in-memory
			// index so the cache-fast path (already-indexed module) pays nothing:
			// `ensure_dir_shallow_indexed` is throttled by `index_dir_needs_refresh`
			// but still lists the dir, which we skip entirely when the module's
			// dir is already in the index. It never runs a compiler and fingerprints
			// unchanged files, so a first-request miss stays on the request thread.
			// The dir scan is computed once and reused, so an already-indexed module
			// costs exactly one `indexed_uris_in_dir` pass, the same as before.
			mut dir_uris := app.indexed_uris_in_dir(dir)
			if dir_uris.len == 0 {
				app.ensure_dir_shallow_indexed(dir)
				dir_uris = app.indexed_uris_in_dir(dir)
			}
			for indexed_uri in dir_uris {
				entry := app.symbol_index[indexed_uri] or { continue }
				for item in entry.module_completions {
					if item.label != '' {
						sym := module_completion_symbol(item)
						ctx.import_symbols['${alias}.${item.label}'] = sym
						if item.label !in export_symbols {
							export_symbols[item.label] = sym
						}
					}
				}
				fold_member_facts(mut ctx, app.member_facts(indexed_uri, entry))
			}
		}
		// Targeted (symbol) import names: register each bare name (keyed WITHOUT
		// the alias) so a bare use resolves. A rename `B as C` maps the bare
		// local `C` to the module's exported `B` for its class. Only a name that
		// is a real export of this module is promoted; an unknown one is never
		// invented, so the heuristic kind stands.
		if fact := import_facts[alias] {
			for name in fact.names {
				export := if renamed := fact.renamed[name] {
					renamed
				} else {
					name
				}
				if sym := export_symbols[export] {
					ctx.import_symbols[name] = sym
					// A renamed targeted import binds the local bare `name` to
					// the module's real export `export`. Members of the alias are
					// keyed by the real export name in the mutability/method
					// facts, so record the alias -> export projection for
					// `resolve_member_app` to fall back to when the receiver's
					// type is the alias and the alias is not a member key.
					if fact.renamed[name] != '' {
						ctx.targeted_alias[name] = export
					}
				}
			}
		}
	}
	if app.app_resolve_ctx_cache.len >= app_resolve_ctx_cache_max {
		app.app_resolve_ctx_cache.clear()
	}
	app.app_resolve_ctx_cache[uri] = AppResolveCtxCacheEntry{
		signature: signature
		ctx:       ctx
	}
	return ctx
}

// fold_member_facts copies an indexed entry's field-mutability and method facts
// into the resolve context, without IO. member_mutability is the single per-file
// source of field mutability (built once in build_index_entry: every struct and
// interface field, mutable or not, plus the anon fold), so it is copied wholesale
// rather than re-derived from the doc_symbols children.
fn fold_member_facts(mut ctx AppResolveCtx, view MemberFactsView) {
	// member_mutability is the single per-file source of field mutability (3c):
	// build_member_mutability plus the anon fold already record every struct and
	// interface field, mutable or not, so a straight copy needs no re-derivation
	// from the doc_symbols children (the copy below and a child re-scan used to
	// both walk the same symbols and disagree on nothing but cost).
	for k, v in view.member_mutability {
		ctx.member_mutability[k] = v
	}
	for k, v in view.anon_field_types {
		ctx.anon_field_types[k] = v
	}
	// Fold enum members declared in this entry into the cross-file enum-owner
	// and enum-members maps. The current document's file is never folded here
	// (build_app_resolve_ctx only folds siblings and imported modules), so the
	// same-file module table stays the sole owner for the current document's own
	// enums; the keys are only for members a sibling's (or imported module's)
	// `sym_kind_enum` declares.
	for sym in view.doc_symbols {
		if sym.kind != sym_kind_enum {
			continue
		}
		for child in sym.children {
			if child.kind != sym_kind_enum_member {
				continue
			}
			ctx.enum_members['${sym.name}.${child.name}'] = true
			if child.name in ctx.enum_owner && ctx.enum_owner[child.name] != sym.name {
				// The member name is ambiguous across two or more folded enums;
				// a bare shorthand use cannot be resolved to one owner.
				ctx.enum_owner.delete(child.name)
			} else {
				ctx.enum_owner[child.name] = sym.name
			}
		}
	}
	// Method symbols are named `(recv &Type) name`; recover the receiver's bare
	// type and the method name, and record it as a known method on that type.
	for sym in view.doc_symbols {
		if sym.kind != sym_kind_method {
			continue
		}
		name := sym.name
		if name.starts_with('(') {
			if close := name.index(')') {
				if space := name.index_after(' ', close + 1) {
					base := method_receiver_type(name)
					method_name := name[space + 1..].trim_space()
					if base != '' && method_name != '' {
						ctx.type_methods['${base}.${method_name}'] = true
					}
				}
			}
		}
	}
}

// member_receiver_base reduces a receiver/owner type to the bare struct name
// used as the member_mutability and module-table key (strip `&`, `[]` and any
// `module.` qualifier).
fn member_receiver_base(owner_type string) string {
	return owner_type.all_after('&').all_before('[').all_after('.')
}

// resolve_qualified answers an imported-module reference `alias.name`.
fn (r &SemResolver) resolve_qualified(ctx &AppResolveCtx, alias string, name string) ?SemSymbol {
	return ctx.import_symbols['${alias}.${name}'] or { none }
}

// apply_bare_info writes the class-derived token kind/modifiers for a bare name.
fn apply_bare_info(mut t SemToken, info SemSymbol) {
	if info.class == .typ {
		t.type_idx = sem_tok_type
	} else if info.class == .function {
		t.type_idx = sem_tok_function
	} else if info.class == .constant {
		t.type_idx = sem_tok_variable
		t.mod_bits |= sem_mod_constant
	} else if info.class == .global {
		t.type_idx = sem_tok_variable
		t.mod_bits |= sem_mod_mutable
	}
}

// resolve_member_app answers `name` on a receiver of `owner`, first from the
// file's own module table and then from the in-memory index. Because it reads
// only already-indexed entries, it never walks the disk or runs a compiler.
fn (mut r SemResolver) resolve_member_app(ctx &AppResolveCtx, owner string, name string) ?SemSymbol {
	if info := r.resolve_member(owner, name) {
		return info
	}
	base := member_receiver_base(owner)
	if base == '' {
		return none
	}
	// A field of an indexed type carries its mutability; presence means the
	// name is a real field (the index records every field, mutable or not).
	key := '${base}.${name}'
	if key in ctx.member_mutability {
		return SemSymbol{
			class:   .field
			mutable: ctx.member_mutability[key]
		}
	}
	// An enum member of a cross-file enum (sibling or imported module): the
	// owner is not in the current document's module table, but the folded
	// enum-members map records every member under "Type.member".
	if key in ctx.enum_members {
		return SemSymbol{
			class: .enum_member
		}
	}
	if ctx.type_methods['${base}.${name}'] {
		return SemSymbol{
			class: .method
		}
	}
	// The receiver type can be a renamed targeted-import alias (`Widget as W`),
	// which is not a member-mutability or method key (a modern value bound to it
	// types the receiver as `W`, while the facts are keyed by the real `Widget`).
	// Fall back through the alias -> real-name projection so a field's mutable
	// modifier and a method call still resolve for the renamed import.
	if real := ctx.targeted_alias[base] {
		if real != '' {
			fkey := '${real}.${name}'
			if fkey in ctx.member_mutability {
				return SemSymbol{
					class:   .field
					mutable: ctx.member_mutability[fkey]
				}
			}
			if fkey in ctx.enum_members {
				return SemSymbol{
					class: .enum_member
				}
			}
			if ctx.type_methods['${real}.${name}'] {
				return SemSymbol{
					class: .method
				}
			}
		}
	}
	return none
}

// file_local_enum_owner returns the owning enum type name of a shorthand enum
// value use (`word` is `.red`'s member text) when exactly one file-local enum
// declares `word` as an enum_value. It needs no app or index, so the file-only
// path can use it. Returns '' when none or more than one file-local enum
// declares the member (ambiguous).
fn (r &SemResolver) file_local_enum_owner(word string) string {
	mut owner := ''
	mut count := 0
	for type_name, kind in r.table.types {
		if kind != .enum_ {
			continue
		}
		if m := r.table.members[type_name][word] {
			if m.kind == .enum_value {
				owner = type_name
				count++
			}
		}
	}
	return if count == 1 { owner } else { '' }
}

// shorthand_enum_owner infers the owning enum type of a bare shorthand enum
// value use (`match c { .red {} }`) where the receiver word is empty. It prefers
// the file-local module table (exactly one file enum declares the member), then
// the enclosing match subject's type, then the index-aware expected-type
// context, then the cross-file enum-owner map folded from sibling and imported
// enums. It never runs IO or a compiler: all helpers read the in-memory index
// and the file's own facts. Returns '' when the owner cannot be inferred.
fn (mut r SemResolver) shorthand_enum_owner(ctx &AppResolveCtx, mut app App, uri string, content string, lines []string, word string, tok SemToken) string {
	// File-local table first: cheap, correct for a same-file enum, and already
	// used by the local `correct` path.
	if r.file_local_enum_owner(word) != '' {
		return r.file_local_enum_owner(word)
	}
	// Enclosing `match <subject> {` subject type on the token's line.
	match_kw := lines[tok.line].index('match ') or { -1 }
	if match_kw >= 0 {
		open := lines[tok.line].index('{') or { -1 }
		if match_kw < open && open < tok.start {
			subject := lines[tok.line][match_kw + 'match '.len..open].trim_space()
			if subject != '' {
				match_type := app.expression_type(uri, content, subject, Position{
					line: tok.line
					char: tok.start
				})
				if match_type != '' {
					base := member_receiver_base(match_type)
					if base in r.table.types && r.table.types[base] == .enum_ {
						if m := r.table.members[base][word] {
							if m.kind == .enum_value {
								return base
							}
						}
					}
				}
			}
		}
	}
	// Index-aware expected-type context (cross-module/imported enums), no IO.
	line := lines[tok.line]
	before := line[..tok.start].trim_right(' \t')
	if expected := app.expected_enum_type(uri, content, lines, Position{
		line: tok.line
		char: tok.start
	}, before) {
		base := member_receiver_base(expected)
		if base in r.table.types && r.table.types[base] == .enum_ {
			if m := r.table.members[base][word] {
				if m.kind == .enum_value {
					return base
				}
			}
		}
	}
	// Cross-file fallback: the member's enum is declared in a sibling file of
	// the same module (or an imported module), so it is neither in the current
	// file's module table nor reachable through a match/expected context. The
	// resolve context folds those enums by member name; a unique owner commits,
	// an ambiguous name (several folded enums declare it) resolves to none.
	if owner := ctx.enum_owner[word] {
		if owner != '' {
			return owner
		}
	}
	return ''
}

// StageLocal is the text-derived output a document cache can reuse: the split
// lines, the FileFacts built from them, and the local (unresolved) token
// stream. It depends only on the text, so when the index moves (a sibling-file
// edit) resolution can re-run without re-lexing. It is the local, pre-resolution
// layer of the document model.
struct StageLocal {
mut:
	lines []string
	facts FileFacts
	// import_aliases is the alias -> module path map for `content`, parsed once
	// in build_stage_local and reused by resolution so the expensive line
	// scanner is not run twice for the same document. It is carried by the
	// document cache (SemDocCache keys this struct by the content fingerprint),
	// so no global state is involved.
	import_aliases map[string]string
	local          []SemToken
}

// build_stage_local runs lex, facts-build and classify over `content` and
// returns the StageLocal the resolver and the document cache reuse. It is the
// text-only part of the resolver; correctness depends on nothing the index
// knows, so the cache can hold it across index-generation changes. It computes
// the file-local (pre-resolution) layer of the pipeline.
fn build_stage_local(content string) StageLocal {
	lines := content.split_into_lines()
	lexed, _ := lex_v_lines(lines)
	mut import_aliases := map[string]bool{}
	import_items := parse_import_aliases(content)
	for alias, _ in import_items {
		import_aliases[alias] = true
	}
	facts := build_file_facts(lines, lexed)
	mut state := build_classify_state(facts, import_aliases, facts.labels)
	local := classify_v_tokens(lines, lexed, mut state)
	return StageLocal{
		lines:          lines
		facts:          facts
		import_aliases: import_items
		local:          local
	}
}

// resolve_local runs the full correction pass over a document's file-local
// model: it corrects provisional tokens from the file's own module table plus
// imported-module and index answers. Mode 'none' yields nothing.
fn resolve_local(mut app App, uri string, content string, mode string, s &StageLocal) []SemToken {
	if mode == 'none' {
		return []SemToken{}
	}
	mut ctx := build_app_resolve_ctx(mut app, uri, s.import_aliases, s.facts.imports,
		indexed_module_name(content))
	mod_table := build_module_table(&s.facts)
	mut r := new_resolver(mod_table, s.lines)
	// Fold the bare targeted-import names from the resolve context into the
	// resolver so both the local `correct_bare` and the app-aware `correct_app`
	// bare paths type them. Bare keys never contain a dot; qualified `alias.`
	// keys always do, so a no-dot key is unambiguously a bare targeted name.
	for key, sym in ctx.import_symbols {
		if !key.contains('.') {
			r.imported_bare[key] = sym
		}
	}
	return r.correct_app(mut app, uri, content, &ctx, &s.facts, s.local, s.lines)
}

// file_local_correct runs only the cheap, file-local correction pass over a
// document's file-local model: it types member receivers and bare names from
// the file's own module table, with no index, app-aware `expression_type`, or
// IO. This is what `handle_semantic_tokens` serves synchronously when a
// background app-aware resolve is scheduled, so the app-aware pass never blocks
// the request; the resolver here writes nothing to App maps, so it is safe on
// the request thread.
fn (mut app App) file_local_correct(_uri string, _content string, s &StageLocal) []SemToken {
	mod_table := build_module_table(&s.facts)
	mut r := new_resolver(mod_table, s.lines)
	return r.correct(&s.facts, s.local, s.lines)
}

// correct_app mirrors correct but additionally types receivers with
// `expression_type` (falling back to the file-local binding type) and resolves
// imported `alias.name` references from the index. Non-provisional tokens and
// anything the index cannot answer pass through unchanged.
fn (mut r SemResolver) correct_app(mut app App, uri string, content string, ctx &AppResolveCtx, facts &FileFacts, tokens []SemToken, lines []string) []SemToken {
	if tokens.len == 0 {
		return tokens
	}
	mut out := []SemToken{cap: tokens.len}
	for tok in tokens {
		if !tok.provisional {
			out << tok
			continue
		}
		line_txt := if tok.line < lines.len { lines[tok.line] } else { '' }
		word := token_word(tok, line_txt)
		mut t := tok
		if tok.type_idx == sem_tok_variable || tok.type_idx == sem_tok_type {
			// A bare name. A leading `alias.` makes it an imported symbol;
			// otherwise correct as a file-local name.
			qualifier := r.receiver_word(tok, line_txt)
			if qualifier != '' {
				if info := r.resolve_qualified(ctx, qualifier, word) {
					apply_bare_info(mut t, info)
					out << t
					continue
				}
			} else {
				r.correct_bare(mut t, word)
			}
		} else if tok.type_idx == sem_tok_function {
			qualifier := r.receiver_word(tok, line_txt)
			if qualifier != '' {
				if info := r.resolve_qualified(ctx, qualifier, word) {
					apply_bare_info(mut t, info)
					out << t
					continue
				}
			}
			if bare_call_before(line_txt, tok) {
				// `Name(` where Name is a declared type is a conversion/ctor.
				// Only a real `.typ` answer demotes; an unresolved bare call
				// (e.g. a stdlib/imported/sibling function) keeps its heuristic
				// `function` kind (contract, lines 8-13).
				if info := r.resolve_bare(word) {
					if info.class == .typ {
						t.type_idx = sem_tok_type
					}
				}
			}
		} else if tok.type_idx == sem_tok_method || tok.type_idx == sem_tok_field {
			receiver := r.receiver_word(tok, line_txt)
			// A module-qualified member reference `alias.name` resolves against
			// the imported module, whatever the heuristic called the member.
			if receiver != '' {
				if info := r.resolve_qualified(ctx, receiver, word) {
					apply_bare_info(mut t, info)
					out << t
					continue
				}
			}
			mut owner := receiver_type_of(facts, receiver, tok.line, tok.start)
			// An enum value receiver is often the bare type name (`Color.red`,
			// `State.for`), which is not a binding with a `typ`. Fall back to the
			// file's own known types so a directly-named enum receiver resolves
			// without a full expression scan.
			if owner == '' && receiver in r.table.types {
				owner = receiver
			}
			// An imported symbol used as a receiver (`Ba.value` for
			// `import a { Ba }`) is neither a file-local binding nor in the file's
			// own module table. Its members are folded into the resolve context
			// under the import's module (`ctx.enum_members['Ba.value']`, and
			// `member_mutability['Ba.field']` for fields), so treat a
			// module-qualified receiver that is a known imported TYPE as the member
			// owner: its enum members resolve to enumMember and its fields carry
			// the correct mutability.
			if owner == '' && receiver != '' {
				if qual := ctx.import_symbols[receiver] {
					if qual.class == .typ {
						owner = receiver
					}
				}
			}
			// A bare shorthand `.red` has no receiver word. Its owner is inferred
			// from context: the enclosing match-subject type, or a file-local enum
			// that declares the member. This is the app-aware analogue of
			// `expected_enum_type` / `indexed_enum_members` but from the file's own
			// module table plus the in-memory index only — no IO or compiler.
			if owner == '' && receiver == '' {
				owner = r.shorthand_enum_owner(ctx, mut app, uri, content, lines, word, tok)
			}
			// Resolve the member against `owner` when the file-local binding type
			// names a real member. The binding's `typ` can be mis-derived when a
			// `:=` local is initialized by a function call (`f := new_fixture()`):
			// the facts builder may type it as the bare function name, so
			// `resolve_member_app` finds no member and the mutable-on-member
			// answer is silently dropped. Fall back to the index-aware
			// `expression_type` owner whenever the first owner resolves nothing,
			// so a `mut:` field access on such a local stays deterministic.

			// Helper set only when a member answer is actually known.
			mut member_known := false
			mut info := SemSymbol{}
			if owner != '' {
				if it := r.resolve_member_app(ctx, owner, word) {
					info = it
					member_known = true
				}
			}
			if !member_known {
				// A chain receiver (`w.inner.x`) is not a bare binding: `inner`
				// is a field of `w`, so typing the bare `receiver` returns ''.
				// Extract the full member chain on the token's line and type
				// that instead, so `owner` is the concrete type of the whole
				// expression (`Pt` for `w.inner`), which resolves the field
				// and its mutability. For a single-level receiver (`q.x`) the
				// full expression is just `q` and behaves as before. The same
				// path also repairs the binding-typ mis-derivation above.
				receiver_expr := member_expression_at_cursor(line_txt, tok.start,
					app.position_encoding)
				// Fast path: a simple receiver that is a file-local binding is
				// typed from the already-parsed `facts` (the parse step) instead of
				// re-scanning the source. `expression_type` -> `operand_type` ->
				// `local_scope_bindings_in_lines` re-splits and re-scans the whole
				// file for every provisional member token, a significant cost on
				// the resolve path. We
				// commit to the facts answer only when its binding `typ` resolves
				// a real member; a binding whose `typ` is mis-derived (a `:=`
				// local initialized by a function call carries the function name,
				// not its return type) resolves nothing, so we fall through to
				// `expression_type` exactly as before, which repairs that
				// mis-derivation. Committing only on a real member keeps this a
				// pure optimization. A chain receiver (`w.inner.x`) never names a
				// binding and always falls through unchanged.
				if bind := facts.binding_at(receiver_expr, tok.line, tok.start) {
					if bind.typ != '' {
						if it := r.resolve_member_app(ctx, bind.typ, word) {
							owner = bind.typ
							info = it
							member_known = true
						}
					}
				}
				if !member_known {
					owner = app.memoized_expression_type(uri, content, lines, tok.line, tok.start)
					if owner != '' {
						if it := r.resolve_member_app(ctx, owner, word) {
							info = it
							member_known = true
						}
					}
				}
				if !member_known {
					// The index-aware expression_type above cannot type a receiver
					// whose last field is an anonymous inline struct/union in this
					// file (`o.x` where `x struct { a int }`): the nameless body
					// has no indexed type. Resolve such a chain from the file's
					// own facts, which type `x` back to its synthetic `@anon:...`
					// name, and answer `a`/`m` from the synthetic type's members.
					// Named field chains leave MemberFacts.typ empty, so they fall
					// through to the index path (unchanged behavior).
					if receiver_expr.contains('.') {
						mut own := file_member_chain_owner(facts, receiver_expr, tok.line, tok.start)
						if own == '' {
							own = ctx_member_chain_owner(ctx, facts, receiver_expr, tok.line, tok.start)
						}
						if own != '' {
							if it := r.resolve_member_app(ctx, own, word) {
								info = it
								member_known = true
							}
						}
					}
				}
			}
			if member_known {
				if tok.type_idx == sem_tok_method && info.class == .field {
					t.type_idx = sem_tok_field
				} else if tok.type_idx == sem_tok_field && info.class == .method {
					t.type_idx = sem_tok_method
				} else if info.class == .enum_member {
					// An enum value use (`Color.red`, `State.for`, or the shorthand
					// `.red`) resolves to enumMember from any heuristic start.
					t.type_idx = sem_tok_enum_member
				}
				if info.mutable {
					t.mod_bits |= sem_mod_mutable
				}
			}
		}
		out << t
	}
	return out
}

// correct_bare applies a bare-name promotion or modifier to a provisional token.
fn (r &SemResolver) correct_bare(mut t SemToken, word string) {
	info := r.resolve_bare(word) or { return }
	if info.class == .typ {
		t.type_idx = sem_tok_type
	} else if info.class == .function {
		t.type_idx = sem_tok_function
	} else if info.class == .constant {
		// A const the uppercase heuristic called a `type` demotes to a
		// variable that carries the constant modifier.
		t.type_idx = sem_tok_variable
		t.mod_bits |= sem_mod_constant
	} else if info.class == .global {
		t.type_idx = sem_tok_variable
		t.mod_bits |= sem_mod_mutable
	}
}

// token_word returns the source text of the token on its line.
fn token_word(tok SemToken, line string) string {
	if line.len == 0 {
		return ''
	}
	end := tok.start + tok.length
	if end > line.len {
		return ''
	}
	return line[tok.start..end]
}

// bare_call_before reports whether `tok` is a `name(` call (not preceded by a
// dot), i.e. the mirrored condition of the classifier's method detection.
fn bare_call_before(line string, tok SemToken) bool {
	if tok.start <= 0 {
		return true
	}
	mut prev := tok.start - 1
	for prev >= 0 && line[prev] == ` ` {
		prev--
	}
	return prev < 0 || line[prev] != `.`
}

// receiver_word returns the identifier immediately before the `.` that precedes
// the member token at `tok`, or '' when there is none.
fn (r &SemResolver) receiver_word(tok SemToken, line string) string {
	if tok.start <= 0 {
		return ''
	}
	mut dot := tok.start - 1
	for dot >= 0 && line[dot] == ` ` {
		dot--
	}
	if dot < 0 || line[dot] != `.` {
		return ''
	}
	mut start := dot
	for start > 0 && is_ident_char(line[start - 1]) {
		start--
	}
	return line[start..dot]
}
