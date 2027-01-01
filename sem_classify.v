// Copyright (c) 2025 Alexander Medvednikov. All rights reserved.
// Use of this source code is governed by a GPL license that can be found in the LICENSE file.
module main

// The local classifier: the second step of semantic tokenization. It turns the
// lexer's token stream into semantic tokens using only this file's facts, with
// no index and no cross-file resolution. The helpers below turn one span into a
// token type and modifier bits.

// Semantic token type indices — must match the order returned by semantic_token_types().
const sem_tok_keyword = 0
const sem_tok_comment = 1
const sem_tok_string = 2
const sem_tok_number = 3
const sem_tok_type = 4 // structs, enums, interfaces; uppercase-named identifiers
const sem_tok_function = 5
const sem_tok_method = 6
const sem_tok_field = 7
const sem_tok_variable = 8
const sem_tok_namespace = 9
const sem_tok_macro = 10
const sem_tok_parameter = 11
const sem_tok_receiver_parameter = 12
const sem_tok_attribute = 13
const sem_tok_enum_member = 14
const sem_tok_magic_variable = 15
const sem_mod_declaration = 1 << 0
const sem_mod_constant = 1 << 1
const sem_mod_mutable = 1 << 2
const sem_mod_default_library = 1 << 3

// ClassifyState carries what the classifier needs while it works: the file's
// parse facts, plus two still-text-only maps. Binding lookups walk the scope
// chain via `facts.binding_at`, so shadowing, block scope and `mut:` scoping
// come from the parsed model rather than name-keyed maps. `member_at` indexes
// struct/enum member declaration positions so a field or enum value declaration
// is classified correctly and a `mut:` field carries the mutable modifier at its
// declaration site.
struct ClassifyState {
	import_aliases map[string]bool
	// goto_label_names holds every identifier that a `goto <name>` in the file
	// names. A `name:` that matches one is a goto label declaration, not a
	// struct-literal field key.
	goto_label_names map[string]bool
	facts            FileFacts
	// member_at maps a member declaration position (see `position_key`) to its
	// facts, so the classifier can recognise a struct field / enum member
	// declaration and its mutability without re-scanning type bodies. The packed
	// integer key keeps the per-identifier lookup allocation free.
	member_at map[i64]MemberFacts
	// top_level_decls is a name index of the declarations that shadow a default
	// library builtin: bare (non-receiver) top-level functions and every type.
	// Built once at state-build time so the per-identifier "does this file
	// declare a top-level `word`?" probe is O(1) instead of a linear scan of
	// `facts.functions` + `facts.types` on every identifier (which made the
	// classify stage O(tokens x declarations) on large files).
	top_level_decls map[string]bool
}

// build_classify_state assembles a ClassifyState from a FileFacts plus the
// still-text facts the classifier needs (import aliases and goto labels).
fn build_classify_state(facts FileFacts, import_aliases map[string]bool, goto_labels map[string]bool) ClassifyState {
	mut member_at := map[i64]MemberFacts{}
	for t in facts.types {
		for mb in t.members {
			member_at[position_key(mb.line, mb.col)] = mb
		}
	}
	for mb in facts.anon_members {
		member_at[position_key(mb.line, mb.col)] = mb
	}
	// Index top-level declaration names once (see `top_level_decls`): a bare
	// top-level function or any type shadowing a builtin name must not carry the
	// `default_library` modifier. Methods (receiver-bound) are excluded, matching
	// `file_declares_top_level`.
	mut top_level_decls := map[string]bool{}
	for f in facts.functions {
		if f.receiver_type == '' {
			top_level_decls[f.name] = true
		}
	}
	for t in facts.types {
		top_level_decls[t.name] = true
	}
	return ClassifyState{
		import_aliases:   import_aliases
		goto_label_names: goto_labels
		facts:            facts
		member_at:        member_at
		top_level_decls:  top_level_decls
	}
}

// classify_v_tokens turns the lexical token stream into semantic tokens using
// only this file's facts. It never re-lexes text — spans come from the LexTokens
// — and never asks the compiler or the index anything.
fn classify_v_tokens(lines []string, lexed []LexToken, mut state ClassifyState) []SemToken {
	mut tokens := []SemToken{cap: lexed.len}
	// Attribute bookkeeping re-derived from the stream: `@[`/`[`/`]` delimiters
	// mark the attribute depth, punct parens inside it (and outside any
	// interpolation body) mark the argument list, exactly as the old scanner
	// tracked them while lexing.
	mut attribute_depth := 0
	mut attribute_parens := 0
	mut interpolation_depth := 0
	// Open-delimiter stack for the enclosing expression, used to tell a
	// struct-literal field key (`Foo{ name: x }`, inside `{ ... }`) from a
	// `[params]`-stack call named-arg key (`Foo(name: x)`, inside `( ... )`).
	// It is balanced across the whole token stream (not per line), mirrors how
	// attribute_parens/interpolation_depth are tracked, and is independent of
	// the `@[...]` attribute bookkeeping (which uses .attribute tokens).
	//
	// `open_struct` runs in lockstep with `opens`: it records, for each open
	// delimiter, whether a `{` opens a struct/composite literal body (`User{`)
	// rather than a function-body / control-flow brace (`fn ...() {`, `if c {`,
	// `for {`). The field-label/binding logic uses it to tell a struct-literal
	// field key from a statement-level goto label (see the `.identifier` branch).
	mut opens := []u8{}
	mut open_struct := []bool{}
	for t in lexed {
		line := lines[t.line]
		end := t.start + t.len
		match t.kind {
			.identifier, .keyword {
				word := line[t.start..end]
				mut tok_type := classify_v_identifier_at(line, t.start, end, word, state.import_aliases)
				// A reserved keyword reused as an enum value (`enum State { type for }`)
				// lexes as a keyword. At a use site the member follows a dot (`State.for`)
				// or is the shorthand `.for`; conceptually it is a member, so a dotted
				// keyword is offered to the resolver as a provisional member candidate
				// (field) rather than frozen as a keyword. Non-dotted keywords stay
				// keywords (except an enum-body declaration, which the facts builder
				// marks as a member and the member branch below upgrades to enumMember).
				is_dotted_keyword_member := tok_type == sem_tok_keyword && dotted_member_use(line, t.start)
				if is_dotted_keyword_member {
					tok_type = sem_tok_field
				}
				// A `name:` occurrence is either a struct-literal field key (`Foo{ name: x }`,
				// the named arguments of a `[params]`-struct call) or a `goto` statement label
				// (`name:`). A goto label is the target of a `goto <name>` elsewhere in the
				// file. Neither is a local binding: a field key is a field, a goto label is
				// a bare variable, and both must not inherit the token type or modifier of a
				// same-named mutable/parameter/receiver binding.
				is_field_label := occurrence_is_field_label(line, end) && word !in v_keywords
				// A `{` that opens a struct/composite literal (it follows a type
				// name) marks every `name:` inside its body as a struct-field key,
				// never as a goto label. The goto-label set is collected
				// file-globally and unqualified, so without this guard a struct
				// field key that merely shares a name with some `goto <name>`
				// elsewhere would be wrongly re-highlighted as a goto label.
				innermost_is_struct_literal := opens.len > 0 && opens.last() == `{`
					&& (open_struct[opens.len - 1] || false)
				is_goto_label := is_field_label && word in state.goto_label_names
					&& !innermost_is_struct_literal
				// The binding in scope for this occurrence, used to decide parameter,
				// receiver, mutable and constant annotations from the FileFacts model.
				// Field/goto labels never resolve to a binding.
				bound := state.facts.binding_at(word, t.line, t.start)
				bound_ok := bound != none
				// A struct/enum member declaration at this position (fields, enum
				// values, and method signatures declared inside a type body).
				member := state.member_at[position_key(t.line, t.start)] or { MemberFacts{} }
				is_member_decl := member.name != ''
				// A token is provisional when the classifier answered it by heuristic
				// rather than by a binding, member declaration or field/goto label. Only
				// such tokens are offered to the resolver, which may correct them.
				provisional := !is_field_label && !is_goto_label && !bound_ok && !is_member_decl
					&& tok_type in [sem_tok_type, sem_tok_function, sem_tok_method, sem_tok_field,
						sem_tok_variable]
				if is_goto_label {
					// A goto label declaration stays a plain `variable` with no binding
					// annotations (it is not a struct field).
				} else if is_member_decl && member.kind == .enum_value {
					// An enum value declaration (`enum Color { red }`) is highlighted
					// as an enumMember, whatever the lexical kind of its name (a plain
					// member like `red`, or a reserved keyword reused as a member like
					// `enum State { type }`). It keeps the `declaration` modifier that
					// flows from `is_decl_position`.
					tok_type = sem_tok_enum_member
				} else if is_member_decl && member.kind == .field {
					// A struct/interface field declaration (`struct S { f int }`)
					// is highlighted as a field, keeping the <declaration> modifier.
					// An EMBEDDED type reference (`struct Child { Base }`) is a
					// type name at a type-position — highlighted as `type`, not a
					// value field — while still carrying the `declaration` modifier
					// that flows from `is_decl_position`.
					tok_type = if member.embedded { sem_tok_type } else { sem_tok_field }
				} else if is_field_label {
					// A `name:` key is either a struct-literal key (`Foo{ name: x }`,
					// inside `{ ... }`) or a `[params]`-call named-arg key
					// (`Foo(name: x)`, inside `( ... )`), decided by the innermost
					// open delimiter. A struct-literal key names a field of the
					// literal's type; a named-arg key maps to the struct's parameter.
					tok_type = if opens.len > 0 && opens.last() == `(` {
						sem_tok_parameter
					} else {
						sem_tok_field
					}
				} else if bound_ok {
					bind := bound or { Binding{} }
					// A name that is also an import alias / module read as `namespace`
					// in classify_v_identifier_at, because `import a { ... }` registers
					// `a` as a bare verbatim module name. A binding in scope (a
					// magic bare-call param `a`/`b`/`it`, a guard `v`, or any
					// shadowing local or parameter) out-scopes the file-level alias,
					// so such a use is a variable, not a namespace. Dropping it back
					// to `variable` re-enters the receiver/parameter/magic/mutable
					// handling below.
					if tok_type == sem_tok_namespace {
						tok_type = sem_tok_variable
					}
					// A receiver/parameter binding identifies the token as that
					// kind wherever it appears in its scope. The local heuristic
					// answers `variable` (usual) or `type`. `variable` is upgraded
					// for every parameter/receiver. `type` is only upgraded for an
					// anonymous/function-typed signature's own parameters (marked
					// `anon`), whose name the heuristic reads as a type because it
					// sits inside a nested `fn (...)` paren group. Real functions'
					// return-tuple types are bound too (a pre-existing quirk), but
					// they are never `anon`, so they keep reading as `type`.
					if bind.kind == .receiver && tok_type == sem_tok_variable {
						tok_type = sem_tok_receiver_parameter
					} else if bind.kind == .parameter && tok_type == sem_tok_variable {
						tok_type = sem_tok_parameter
					} else if bind.kind == .parameter && bind.anon && tok_type == sem_tok_type {
						tok_type = sem_tok_parameter
					}
				}
				if tok_type >= 0 {
					mut mod_bits := 0
					// A field label or goto label has no scope-keyed binding, so it never
					// matches a mutable variable, parameter or receiver — its mutability is
					// decided by the struct definition or the label itself. Keep it unmodified
					// unless the token is a member declaration under a `mut:` section.
					if !is_field_label && !is_goto_label
						&& (tok_type == sem_tok_variable || tok_type == sem_tok_field
							|| tok_type == sem_tok_parameter || tok_type == sem_tok_receiver_parameter) {
						// A binding in scope (local, parameter, receiver, global) decides its
						// own mutability; `mut:` struct fields are members, resolved by the
						// member facts and applied only at their declaration site.
						if bound_ok {
							db := bound or { Binding{} }
							if (db.kind == .local || db.kind == .global || db.kind == .parameter
								|| db.kind == .receiver) && db.mutable {
								mod_bits |= sem_mod_mutable
							}
						} else if is_member_decl && member.mutable {
							// A field declared under a `mut:` section is mutable at its
							// declaration, but never leaks to file scope.
							mod_bits |= sem_mod_mutable
						}
					}
					// constant is global-only. A mutable local that shadows a global const
					// name is mutable, not constant.
					if tok_type == sem_tok_variable && !is_field_label && mod_bits & sem_mod_mutable == 0
						&& bound_ok {
						c := bound or { Binding{} }
						if c.kind == .constant {
							mod_bits |= sem_mod_constant
						}
					}
					// Builtin types and functions come from the default library
					// unless they are user declarations shadowing the builtin
					// name or used as a member (after a `.`). A file that declares
					// a top-level function/type of the same name owns that name:
					// both its declaration and the uses of the user binding must
					// not be annotated default_library. Only genuine unscoped
					// builtin uses (`x := free` with no user `fn free`) keep it.
					if previous_nonspace_byte(line, t.start) != `.`
						&& !(word in state.top_level_decls)
						&& ((tok_type == sem_tok_type && word in v_builtin_types)
							|| (tok_type == sem_tok_function && word in v_builtins)) {
						mod_bits |= sem_mod_default_library
					}
					// A binding FactBuilder synthesized — an implicit `it`/`a`/`b`
					// for a bare higher-order method call (`filter(it...)`,
					// `sort(a > b)`), the `index` of an array `init:` field, or
					// `err` in an `or`/guard `else` — is a read-only,
					// source-never-declared (and always predefined-named)
					// variable. Promote it to a dedicated `magicVariable` token
					// type so clients can tell it from a source-written variable.
					// An `if x := ...` guard's `x` is user-typed, so it is NOT a
					// magic variable.
					if bound_ok && (tok_type == sem_tok_variable || tok_type == sem_tok_parameter
						|| tok_type == sem_tok_receiver_parameter)
						&& mod_bits & sem_mod_mutable == 0 {
						db_read := bound or { Binding{} }
						if db_read.magic {
							tok_type = sem_tok_magic_variable
						}
					}
					// `declaration` marks a declaration site: fn/method name at its
					// signature, receiver/parameter names, struct fields, enum members,
					// const/global names and type names. The facts builder records each
					// such position (and no reference/use site, nor a struct-literal
					// field key), so a token at one of those positions carries it. An
					// anonymous function literal's return type is never a real
					// declaration (it is not even a named fn), so it is exempt even if
					// a stray decl position was recorded for it.
					if state.facts.is_decl_position(t.line, t.start)
						&& !is_anon_fn_return_type(lines[t.line], t.start) {
						mod_bits |= sem_mod_declaration
					}
					tokens << SemToken{
						line:        t.line
						start:       t.start
						length:      t.len
						type_idx:    tok_type
						mod_bits:    mod_bits
						provisional: provisional
					}
				}
			}
			.number {
				tokens << SemToken{
					line:     t.line
					start:    t.start
					length:   t.len
					type_idx: sem_tok_number
				}
			}
			.macro {
				// A compile-time construct: `$name` always, `@name` only when
				// the lexer folded a known `@`-comptime variable. An `@`-comptime
				// variable is also a default-library constant.
				tokens << SemToken{
					line:     t.line
					start:    t.start
					length:   t.len
					type_idx: sem_tok_macro
					mod_bits: if line[t.start] == `@` {
						sem_mod_constant | sem_mod_default_library
					} else {
						0
					}
				}
			}
			.string_text, .rune {
				tokens << SemToken{
					line:     t.line
					start:    t.start
					length:   t.len
					type_idx: sem_tok_string
				}
			}
			.comment {
				tokens << SemToken{
					line:     t.line
					start:    t.start
					length:   t.len
					type_idx: sem_tok_comment
				}
			}
			.interpolation {
				// `${` … `}` delimit the interpolated code: not tokens, but they
				// bracket the body, so a `(` inside it must not count towards
				// the enclosing attribute's argument list.
				if line[t.start] == `$` {
					interpolation_depth++
				} else {
					interpolation_depth--
				}
			}
			.lifetime {
				// Type syntax, never highlighted on its own.
			}
			.punct {
				if attribute_depth > 0 && interpolation_depth == 0 {
					if line[t.start] == `(` {
						attribute_parens++
					} else if line[t.start] == `)` && attribute_parens > 0 {
						attribute_parens--
					}
				}
				// Track the enclosing `{ ... }` / `( ... )` for the struct-literal
				// vs `[params]`-call distinction. Attribute bodies (`@[...]`) use
				// `.attribute` tokens for `[`/`]` and their own argument parens
				// (`attribute_parens`); skip those so an attribute arg list does
				// not pollute the expression opener stack. A `)` / `}` with no
				// matching opener is simply ignored (e.g. array/compact index
				// brackets and unbalanced snippets), so the stack stays balanced.
				if attribute_depth == 0 && interpolation_depth == 0 {
					match line[t.start] {
						`{`, `(` {
							opens << line[t.start]
							// Mark a `{` that opens a struct/composite literal body
							// (`User{`, `&pkg.Type{`) so its `name:` keys are not
							// mistaken for goto labels. `(` openers are never a
							// struct literal.
							open_struct << (line[t.start] == `{`
								&& opener_is_struct_literal(line, t.start))
						}
						`}`, `)` {
							if opens.len > 0 {
								_ = opens.pop()
								_ = open_struct.pop()
							}
						}
						else {}
					}
				}
			}
			.attribute {
				first := line[t.start]
				// The `@[` opener, the nested `[`/`]` delimiters and the named-arg
				// values are not attribute names: they only drive the depth
				// bookkeeping so the enclosing attribute stays open while the
				// real name (and any `parameter` named-arg keys) are classified.
				// Only the actual attribute name inside `@[...]` renders as an
				// `attribute` semantic token — never the `@`, the brackets or the
				// argument values.
				if first == `@` {
					attribute_depth = 1
				} else if first == `[` {
					attribute_depth++
				} else if first == `]` {
					attribute_depth--
				} else if attribute_parens > 0 && occurrence_is_field_label(line, end) {
					// A `name:` key inside a function-call-style argument list
					// (`@[attr(name: 1, other: 'x')]`) is a named argument, so it
					// is a parameter — just like `[params]`-call named-arg keys.
					tokens << SemToken{
						line:     t.line
						start:    t.start
						length:   t.len
						type_idx: sem_tok_parameter
					}
				} else {
					tokens << SemToken{
						line:     t.line
						start:    t.start
						length:   t.len
						type_idx: sem_tok_attribute
					}
				}
			}
		}
	}
	return tokens
}

// call_paren_follows reports whether the identifier ending at `word_end` is invoked as a
// call — i.e. it is followed (optionally after a balanced generic list `[...]` and
// whitespace) by an opening `(`. Returns false when nothing but whitespace/non-paren chars
// follow, so a bare function reference (`f := identity[int]`) is not a call.
fn call_paren_follows(line string, word_end int) bool {
	mut i := word_end
	for i < line.len && (line[i] == ` ` || line[i] == `\t`) {
		i++
	}
	if i < line.len && line[i] == `[` {
		// Skip a balanced [ ... ] (across nested brackets and string literal type args).
		mut depth := 0
		for i < line.len {
			c := line[i]
			if c == `'` || c == `"` {
				quote := c
				i++
				for i < line.len && line[i] != quote {
					if line[i] == `\\` {
						i++
					}
					i++
				}
			} else if c == `[` {
				depth++
			} else if c == `]` {
				depth--
				if depth == 0 {
					i++
					break
				}
			}
			i++
		}
		for i < line.len && (line[i] == ` ` || line[i] == `\t`) {
			i++
		}
	}
	return i < line.len && line[i] == `(`
}

// targeted_import_item reports whether `start` (on an import statement) is the
// name of an imported symbol inside a `{ ... }` targeted-import group, rather
// than the module alias that precedes the group. A `{` in `line[..start]` means
// the word is inside the braces, so it is the real imported item (or its
// rename) and must keep its own class instead of the blanket `namespace` the
// module alias gets. The module alias appears before the `{`, so its prefix
// still contains no `{` and stays `namespace`.
fn targeted_import_item(line string, start int) bool {
	return line[..start].contains('{')
}

fn classify_v_identifier_at(line string, start int, end int, word string, import_aliases map[string]bool) int {
	prefix := line[..start].trim_space()
	if prefix == 'module' || prefix == 'import'
		|| (prefix.starts_with('import ') && !targeted_import_item(line, start)) {
		return sem_tok_namespace
	}
	if word in import_aliases {
		return sem_tok_namespace
	}
	mut prev := start - 1
	for prev >= 0 && (line[prev] == ` ` || line[prev] == `\t`) {
		prev--
	}
	// A dotted member use (`receiver.name`, `.name`) is decided by the
	// receiver's own members, never by a builtin name that the bare-name
	// classification further down would otherwise claim first. So route any
	// word that follows a real member-access dot into the resolver's member
	// path (field/method) before consulting `classify_v_identifier`. This lets
	// a struct/interface field named after a builtin type or function
	// (`x.int`, `e.bool`, `f.print`) be the field it is. A range-operator dot
	// is not a member access, so a range bound is never routed here.
	member_dot := prev >= 0 && line[prev] == `.` && !is_range_operator_dot(line, prev)
	if member_dot {
		if call_paren_follows(line, end) {
			receiver := identifier_before_dot(line, prev)
			if receiver in import_aliases {
				return sem_tok_function
			}
			return sem_tok_method
		}
		receiver := identifier_before_dot(line, prev)
		if receiver in import_aliases {
			return sem_tok_type
		}
		return sem_tok_field
	}
	// A method declaration — `fn (receiver Type) name()` — is a method even when
	// its name collides with a V builtin function or type (e.g. `free`, `copy`,
	// `error`, `string`). The builtin kind it would otherwise get below applies
	// only to bare uses, never to a receiver-owner declaration, so decide the
	// declaration position before consulting `classify_v_identifier`.
	if is_method_declaration_identifier(line, start) {
		return sem_tok_method
	}
	base_type := classify_v_identifier(word)
	if base_type >= 0 {
		return base_type
	}
	if call_paren_follows(line, end) {
		return sem_tok_function
	}
	// A lowercase-named type (produced by `translated`/`generated` code) in an
	// unambiguous declaration or function-signature position is a `type`. Ordinary
	// lowercase variables, parameters, receivers and callable names are not, so this
	// only fires for a word the grammar makes a type.
	if classify_lowercase_type_at(line, start, end, word) == sem_tok_type {
		return sem_tok_type
	}
	return sem_tok_variable
}

// is_range_operator_dot reports whether the dot at byte `dot_idx` is the second
// (or third) dot of a `..` / `...` range operator rather than a member-access
// dot. A member access always has a receiver between its dot and the previous
// dot, so a dot immediately preceded by another dot can never be one. The
// identifier that follows such a dot is a range bound (or struct-update /
// variadic spread value), never a field.
fn is_range_operator_dot(line string, dot_idx int) bool {
	return dot_idx > 0 && line[dot_idx] == `.` && line[dot_idx - 1] == `.`
}

// dotted_member_use reports whether the word starting at byte `start` on `line`
// follows a member-access dot (`State.for`, `.for`), i.e. the byte before it is
// a `.` that is not part of a `..` / `...` range operator. Used to route a
// reserved keyword reused as an enum value into the resolver's member path.
fn dotted_member_use(line string, start int) bool {
	if start <= 0 {
		return false
	}
	mut i := start - 1
	for i >= 0 && (line[i] == ` ` || line[i] == `\t`) {
		i--
	}
	if i < 0 || line[i] != `.` {
		return false
	}
	return !is_range_operator_dot(line, i)
}

// is_anon_fn_return_type reports whether the word starting at byte `start` on
// `line` is the return type of an anonymous function literal that opened earlier
// on the same line (`foo := fn [..] (params) Type {` or an anon fn that is a
// parameter type `cb fn () Type `). It returns false for a real `fn name(...)`
// declaration header. The classifier uses it to exempt anon-fn return types from
// the `declaration` modifier.
fn is_anon_fn_return_type(line string, word_start int) bool {
	// Scan back from the word for a `fn` keyword that is not the line's own
	// declaration header. Stop at a line-start statement keyword.
	mut i := word_start - 1
	mut depth := 0
	for i >= 0 {
		c := line[i]
		if c == `)` {
			depth++
			i--
			continue
		}
		if c == `(` {
			if depth > 0 {
				depth--
			}
			i--
			continue
		}
		if c == `f` && i >= 2 && line[i - 1] == `n` && (i - 2 < 0 || !is_ident_char(line[i - 2])) {
			// A `fn` immediately followed by `[` or `(` on the same line is an
			// anonymous literal (a real `fn name(` has the name, not `(`).
			mut j := i + 2
			for j < line.len && (line[j] == ` ` || line[j] == `\t`) {
				j++
			}
			if j < line.len && (line[j] == `[` || line[j] == `(`) {
				return true
			}
			return false
		}
		// A statement start keyword on the same line ends the scan (the fn we
		// saw below it was a declaration header, not an anon literal).
		if c == `{` || c == `;` {
			return false
		}
		i--
	}
	return false
}

// classify_lowercase_type_at reports whether `word` at `line[start..end]` is a lowercase
// type name (as emitted by `translated`/`generated` code) in an unambiguous declaration or
// function-signature position, returning `sem_tok_type`, or -1 otherwise. A plain lowercase
// identifier — a variable, parameter, receiver or callable name — yields -1.
fn classify_lowercase_type_at(line string, start int, end int, word string) int {
	if word == '_' || word in v_keywords || word in v_builtins || word in v_builtin_types {
		return -1
	}
	n := line.len
	mut p := 0
	for p < n && (line[p] == ` ` || line[p] == `\t`) {
		p++
	}
	if line[p..].starts_with('pub ') {
		p += 4
		for p < n && (line[p] == ` ` || line[p] == `\t`) {
			p++
		}
	}
	// Type-declaration headers: `struct foo`, `type foo`, `enum foo`, `interface foo`.
	for kw in ['struct ', 'type ', 'enum ', 'interface '] {
		if line[p..].starts_with(kw) {
			mut ws := p + kw.len
			for ws < n && (line[ws] == ` ` || line[ws] == `\t`) {
				ws++
			}
			mut w_end := ws
			for w_end < n && is_ident_char(line[w_end]) {
				w_end++
			}
			if ws == start && w_end == end {
				return sem_tok_type
			}
			return -1
		}
	}
	// Function signatures only: `fn` / `pub fn`.
	if !line[p..].starts_with('fn ') {
		return -1
	}
	return classify_fn_signature_type(line, p + 3, start, end)
}

// classify_fn_signature_type classifies a lowercase word inside a `fn` signature declared
// on `line` (`sig_start` is just past `fn `): a receiver/parameter type, or the return type
// between the closing `)` of the signature and the body. A callable name is never a type.
fn classify_fn_signature_type(line string, sig_start int, start int, end int) int {
	n := line.len
	mut groups := []ByteSpan{}
	mut i := sig_start
	for i < n {
		if line[i] == `(` {
			open := i
			mut depth := 0
			mut j := open
			for j < n {
				if line[j] == `(` {
					depth++
				} else if line[j] == `)` {
					depth--
					if depth == 0 {
						break
					}
				}
				j++
			}
			if j < n {
				groups << ByteSpan{
					start: open
					end:   j
				}
				i = j + 1
				continue
			}
		}
		i++
	}
	if groups.len == 0 {
		return -1
	}
	last_close := groups[groups.len - 1].end
	mut body_open := last_close + 1
	for body_open < n && line[body_open] != `{` {
		body_open++
	}
	if body_open >= n {
		body_open = n
	}
	for g in groups {
		g_open := g.start
		g_close := g.end
		if start > g_open && end <= g_close {
			if is_signature_type_word(line, g_open, g_close, start, end) {
				return sem_tok_type
			}
			return -1
		}
	}
	if start >= last_close + 1 && end <= body_open {
		// A return type is the non-callable word ahead of the body. A word followed by
		// `(` would be the method's name / a bound function, not the return type.
		mut q := end
		for q < body_open && (line[q] == ` ` || line[q] == `\t`) {
			q++
		}
		if !(q < body_open && line[q] == `(`) {
			return sem_tok_type
		}
	}
	return -1
}

// is_signature_type_word reports whether the word at `[start, end)` inside the paren group
// `line[open..close]` is a type (not the parameter/receiver name, nor an anonymous `_`).
fn is_signature_type_word(line string, open int, close int, start int, end int) bool {
	name_spans := param_name_spans(line, open, close)
	for ns in name_spans {
		if ns.start == start && ns.end == end {
			return false
		}
	}
	return true
}

// param_name_spans returns the [start, end) byte spans of every parameter/receiver name in
// the paren group `line[open..close]`, i.e. the first identifier of each comma-separated
// parameter, after any `mut`/`shared`/`atomic` modifier and ignoring anonymous `_`.
fn param_name_spans(line string, open int, close int) []ByteSpan {
	mut names := []ByteSpan{}
	mut at_segment_start := true
	mut i := open + 1
	for i < close {
		c := line[i]
		if c == `,` {
			at_segment_start = true
			i++
			continue
		}
		if at_segment_start {
			if c == ` ` || c == `\t` {
				i++
				continue
			}
			if is_ident_start(c) {
				w_start := i
				for i < close && is_ident_char(line[i]) {
					i++
				}
				w := line[w_start..i]
				if w in ['mut', 'shared', 'atomic'] {
					at_segment_start = true // skip the modifier, the name follows
					continue
				}
				if w != '_' {
					names << ByteSpan{
						start: w_start
						end:   i
					}
				}
				at_segment_start = false
				continue
			}
			// A type sigil (`&`, `?`, `!`, `[`, `*`) opens this segment's type
			// before its name, as the return tuple `(&Foo, int)` does. Skip the
			// sigil and keep looking for the segment's first identifier. Without
			// this advance the loop never terminates on such a segment, which
			// hangs tokenization of any `fn` signature that has one.
			i++
			continue
		}
		i++
	}
	return names
}

// find_matching_paren returns the column of the `)` that matches the `(` at
// `open` on the same line, or -1 when none. Parenthesised sub-groups and string
// literals inside the group are skipped, so a function-typed receiver like
// `fn (cb fn (n int) int) name(...)` is not cut short at the nested `)`.
fn find_matching_paren(line string, open int) int {
	if open < 0 || open >= line.len || line[open] != `(` {
		return -1
	}
	mut depth := 0
	mut i := open
	for i < line.len {
		c := line[i]
		if c == `\\` && i + 1 < line.len {
			i += 2
			continue
		}
		if c == `'` || c == `"` || c == 96 {
			q := c
			i++
			for i < line.len && line[i] != q {
				if line[i] == `\\` {
					i++
				}
				i++
			}
			i++
			continue
		}
		if c == `(` {
			depth++
		} else if c == `)` {
			if depth == 1 {
				return i
			}
			depth--
		}
		i++
	}
	return -1
}

// opener_is_struct_literal reports whether the `{` at byte column `col` of
// `line` opens a struct/composite literal body (`User{`, `pkg.Type{`, `&User{`,
// `[]Pixel{`) rather than a function-body or control-flow brace (`fn ...() {`,
// `if c {`, `for {`, `else {`). It mirrors the struct_literal_type_before
// convention: the brace is preceded by an identifier chain whose final segment
// starts with a capital (V's type-name convention). Classification uses it so a
// struct-field key inside the literal is never read as a statement-level goto
// label, which was possible because the goto-label set is file-global and
// unqualified.
fn opener_is_struct_literal(line string, col int) bool {
	if col <= 0 || col >= line.len || line[col] != `{` {
		return false
	}
	mut txt := line[..col].trim_right(' \t')
	if txt.len > 0 && txt[txt.len - 1] == `&` {
		txt = txt[..txt.len - 1].trim_right(' \t')
	}
	name := trailing_selector(txt)
	if name == '' {
		return false
	}
	short := name.all_after_last('.')
	return short.len > 0 && short[0].is_capital()
}

// index_fn_open_outside_quotes returns the byte index of the first `fn (` on
// `line` that appears OUTSIDE a string/rune literal and OUTSIDE a `//` line
// comment, or -1 when there is none. is_method_declaration_identifier used to
// take `line.index('fn (')`, the first literal match regardless of quoting, so a
// string or comment containing `fn (` before the real method declaration shifted
// the offset and mis-detected the method (a method named after a builtin was
// then read as a bare `function` with `default_library`). Scanning quote/comment
// aware keeps the offset on the real declaration. Quote handling mirrors
// find_matching_paren: double-quoted, single-quoted and backtick literals.
fn index_fn_open_outside_quotes(line string) int {
	mut i := 0
	for i < line.len {
		c := line[i]
		if c == `\\` && i + 1 < line.len {
			i += 2
			continue
		}
		if c == `'` || c == `"` || c == 96 {
			q := c
			mut j := i + 1
			for j < line.len && line[j] != q {
				if line[j] == `\\` {
					j++
				}
				j++
			}
			i = j + 1
			continue
		}
		// Nothing after a `//` comment on the line is code.
		if c == `/` && i + 1 < line.len && line[i + 1] == `/` {
			return -1
		}
		if c == `f` && i + 3 < line.len && line[i + 1] == `n` && line[i + 2] == ` `
			&& line[i + 3] == `(` {
			return i
		}
		i++
	}
	return -1
}

fn is_method_declaration_identifier(line string, start int) bool {
	fn_offset := index_fn_open_outside_quotes(line)
	if fn_offset < 0 {
		return false
	}
	receiver_open := fn_offset + 3
	receiver_close := find_matching_paren(line, receiver_open)
	if receiver_close < 0 {
		return false
	}
	mut name_start := receiver_close + 1
	for name_start < line.len && (line[name_start] == ` ` || line[name_start] == `\t`) {
		name_start++
	}
	if start != name_start {
		return false
	}
	// A method declaration's name is always followed by its own `(...)` parameter
	// list. A function type `fn (params) ReturnType` also reads as `fn (...)` then
	// an identifier — but that identifier is the RETURN type, never followed by a
	// `(`. Requiring the opening paren distinguishes a real method declaration
	// from a function type's return type, so e.g. `cb fn (a int) customt` keeps
	// `customt` as a type instead of misclassifying it as a method.
	mut name_end := name_start
	for name_end < line.len && is_ident_char(line[name_end]) {
		name_end++
	}
	return call_paren_follows(line, name_end)
}

fn identifier_before_dot(line string, dot int) string {
	if dot <= 0 || dot > line.len || line[dot] != `.` {
		return ''
	}
	mut start := dot
	for start > 0 && is_ident_char(line[start - 1]) {
		start--
	}
	return line[start..dot]
}

// classify_v_identifier returns the semantic token type index for an identifier,
// or -1 when no special highlighting is needed.
fn classify_v_identifier(word string) int {
	if word in v_keywords {
		return sem_tok_keyword
	}
	if word in v_builtins {
		return sem_tok_function
	}
	if word in v_builtin_types {
		return sem_tok_type
	}
	// V naming convention: types start with an uppercase letter.
	if word != '' && is_up_alpha_byte(word[0]) {
		return sem_tok_type
	}
	return -1
}
