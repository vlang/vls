// Copyright (c) 2025 Alexander Medvednikov. All rights reserved.
// Use of this source code is governed by a GPL license that can be found in the LICENSE file.
module main

// Stage 3 of the semantic-token pipeline: the resolver (semantic-tokens
// architecture section 6). It upgrades only the provisional tokens the stage 2
// classifier marked, using this file's own module table built from FileFacts.
// No compiler and no index are consulted: a symbol a sibling or imported file
// defines is out of scope until phase 4, and an answer the resolver does not
// have leaves the heuristic kind in place. Spans are never changed — resolution
// corrects only type_idx/mod_bits.

enum SymbolClass {
	typ
	function
	method
	property
	variable
	constant
	global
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
// needs. In phase 3 it never touches the index, so no IO or compiler runs on
// the request path. It deliberately does not own a FileFacts reference: facts
// are short-lived, so the caller passes them into the correction pass.
struct SemResolver {
	table ModuleTable
	lines []string
mut:
	bare_memo   map[string]SemSymbol
	member_memo map[string]SemSymbol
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
		table:       table
		lines:       lines
		bare_memo:   map[string]SemSymbol{}
		member_memo: map[string]SemSymbol{}
	}
}

// resolve_bare answers what a bare (unqualified) identifier in this file's own
// module is. It never invents an answer: an unknown name yields none.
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
			// In V a modifiable enum value renders as a method reference.
			info = SemSymbol{
				class: .method
			}
		} else {
			info = SemSymbol{
				class:   .property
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
// receiver at `line`, from the file's own bindings (parameters, receivers and
// constructor-init locals carry a `typ`). Unknown when ''.
fn receiver_type_of(facts &FileFacts, receiver string, line int) string {
	if receiver == '' {
		return ''
	}
	if bind := facts.binding_at(receiver, line, 0) {
		if bind.typ != '' {
			return bind.typ
		}
	}
	return ''
}

// resolve_file_tokens is the stage 3 pipeline: lex, build facts, classify, then
// correct only the provisional tokens from the file's own module table. It is
// the request-path entry point used by the handlers; `tokenize_v_source` stays
// the resolution-free facade so resolution never runs on the corpus baseline.
fn resolve_file_tokens(content string) []SemToken {
	lines := content.split_into_lines()
	lexed, _ := lex_v_source(content)
	mut import_aliases := map[string]bool{}
	for alias, _ in parse_import_aliases(content) {
		import_aliases[alias] = true
	}
	facts := build_file_facts(lines, lexed)
	mut state := build_classify_state(facts, import_aliases, facts.labels)
	tokens := classify_v_tokens(lines, lexed, mut state)
	mut r := new_resolver(build_module_table(&facts), lines)
	return r.correct(&facts, tokens, lines)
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
			// conversion or constructor, so it falls to `type`.
			info := r.resolve_bare(word) or { SemSymbol{} }
			if info.class == .typ {
				t.type_idx = sem_tok_type
			}
		} else if tok.type_idx == sem_tok_method || tok.type_idx == sem_tok_property {
			// A member access `.name` / `.name(`. Type the receiver and correct
			// method<>property from the owner's members.
			receiver := r.receiver_word(tok, line_txt)
			owner := receiver_type_of(facts, receiver, tok.line)
			if owner != '' {
				info := r.resolve_member(owner, word) or { SemSymbol{} }
				if tok.type_idx == sem_tok_method && info.class == .property {
					t.type_idx = sem_tok_property
				} else if tok.type_idx == sem_tok_property && info.class == .method {
					t.type_idx = sem_tok_method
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
		// variable that carries the constant modifier (section 7).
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
