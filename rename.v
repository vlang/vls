module main

import os

// A rename edits every occurrence of the symbol under the cursor and nothing
// else, or refuses: an occurrence left behind breaks the program. The
// compiler's go-to-definition (`gd^`) tells which declaration an occurrence
// names, but it gives nothing for a declaration itself or for the key of a
// struct literal, and in `Color.red` it names the value for `Color` as well.

// RenameTarget is the symbol that a rename changes: its name, the position of
// the name in its declaration, and where each implementor of an interface
// member declares its method of that name.
struct RenameTarget {
	symbol       string
	anchor       Location
	implementors ?[]Location
}

// rename_anchor_cache returns where the names that renames asked about are
// declared, while the files are as they were then: prepareRename asks where the
// name at the cursor is declared, and the rename that follows asks it no more.
fn (mut app App) rename_anchor_cache() map[string]?Location {
	if app.rename_anchors_generation != app.open_files_generation {
		app.rename_anchors = map[string]?Location{}
		app.rename_anchors_generation = app.open_files_generation
	}
	return app.rename_anchors.clone()
}

// keep_rename_anchors keeps what a rename found out for the next one, unless a
// file changed meanwhile. A question that got no answer is asked again: the
// compiler may have failed for a moment.
fn (mut app App) keep_rename_anchors(cache map[string]?Location) {
	if app.rename_anchors_generation != app.open_files_generation {
		return
	}
	mut answered := map[string]?Location{}
	for key, value in cache {
		if loc := value {
			answered[key] = loc
		}
	}
	app.rename_anchors = answered.move()
}

// rename_target resolves the declaration that the identifier at the cursor names.
fn (mut app App) rename_target(uri string, line int, ch int, scope IndexScope, mut cache map[string]?Location) !RenameTarget {
	// The cursor may also sit right after the name, where it is after typing it.
	word := app.word_location(uri, line, ch) or {
		return error('there is no symbol to rename here')
	}
	symbol := app.identifier_at(word)
	if symbol == '' || !is_ident_start(symbol[0]) {
		return error('there is no symbol to rename here')
	}
	if symbol in v_keywords || symbol in v_builtins || symbol in v_builtin_types {
		return error('`${symbol}` is part of V and cannot be renamed')
	}
	if app.is_module_line_occurrence(word) {
		return error('`${symbol}` names a module, and modules cannot be renamed here')
	}
	anchor := app.rename_anchor(word, symbol, scope, mut cache) or {
		// `time` in `time.now()`, unless a local of that name hides the module.
		if app.is_module_qualifier(word) {
			return error('`${symbol}` names a module, and modules cannot be renamed here')
		}
		return err
	}
	if !uri_is_in_index_scope(anchor.uri, scope) {
		return error('`${symbol}` is declared in ${os.file_name(uri_to_path(anchor.uri))}, outside this project, so it cannot be renamed here')
	}
	mut implementors := ?[]Location(none)
	if iface := app.enclosing_interface(anchor) {
		implementors = app.interface_implementors(anchor, symbol, iface, scope)!
	} else {
		app.check_interface_member(anchor, symbol, scope)!
	}
	return RenameTarget{
		symbol:       symbol
		anchor:       anchor
		implementors: implementors
	}
}

// rename_anchor finds the declaration that `word`, an occurrence of `symbol`,
// names.
fn (mut app App) rename_anchor(word Location, symbol string, scope IndexScope, mut cache map[string]?Location) !Location {
	// A use: the compiler names its declaration.
	if resolved := app.resolve_symbol_anchor_cached(word.uri, word.range.start.line, word.range.start.char, mut
		cache)
	{
		named := app.declaration_named(resolved, symbol) or {
			return error('could not tell which declaration `${symbol}` names')
		}
		return app.canonical_declaration(named, symbol, mut cache)
	}
	// A function, method, type, field, enum value or constant declared right here.
	if app.is_indexed_declaration(word) {
		return word
	}
	// The key of a struct literal names a field of the literal's struct.
	if field := app.struct_literal_field(word, symbol, mut cache) {
		return app.canonical_declaration(field, symbol, mut cache)
	}
	// A type named where the compiler does not answer.
	if decl := app.module_type_declaration(word, symbol) {
		return decl
	}
	// A local or a parameter declared here: its uses lead back to it.
	if app.uses_lead_back(word, symbol, scope, false, mut cache) {
		return word
	}
	// Last, as it costs a compiler launch per lookup, the same questions to a
	// compiler process of its own, which also sees inside a generic function
	// that another file instantiates (see run_v_line_info_once).
	if resolved := app.resolve_occurrence(word, true, mut cache) {
		named := app.declaration_named(resolved, symbol) or {
			return error('could not tell which declaration `${symbol}` names')
		}
		return app.canonical_declaration(named, symbol, mut cache)
	}
	if app.uses_lead_back(word, symbol, scope, true, mut cache) {
		return word
	}
	return error('could not tell which declaration `${symbol}` names')
}

// uses_lead_back reports whether another occurrence of `symbol` resolves to
// `word`, which is then the declaration of a local or a parameter. With
// `one_shot`, each lookup starts a compiler process of its own.
fn (mut app App) uses_lead_back(word Location, symbol string, scope IndexScope, one_shot bool, mut cache map[string]?Location) bool {
	candidates := app.collect_scoped_symbol_candidates(symbol, scope, word)
	if one_shot && candidates.len > rename_max_occurrences() {
		return false
	}
	if !one_shot {
		app.v3_prefetch_anchors(candidates, mut cache)
	}
	for cand in candidates {
		if same_anchor_location(cand, word) {
			continue
		}
		resolved := app.resolve_occurrence(cand, one_shot, mut cache) or { continue }
		if same_anchor_location(resolved, word) {
			return true
		}
	}
	return false
}

// resolve_occurrence returns the declaration that the occurrence at `loc` names,
// asked to the persistent compiler, or with `one_shot` to a compiler process of
// its own. Both answers are kept in `cache`, apart.
fn (mut app App) resolve_occurrence(loc Location, one_shot bool, mut cache map[string]?Location) ?Location {
	if !one_shot {
		return app.resolve_symbol_anchor_cached(loc.uri, loc.range.start.line, loc.range.start.char, mut
			cache)
	}
	key := 'once:' + anchor_cache_key(loc.uri, loc.range.start.line, loc.range.start.char)
	if key !in cache {
		cache[key] = app.resolve_symbol_anchor_by(loc.uri, loc.range.start.line, loc.range.start.char,
			true)
	}
	if resolved := cache[key] {
		return resolved
	}
	return none
}

// rename_max_occurrences is how many occurrences a rename checks, one compiler
// lookup each, before it refuses: VLS_RENAME_MAX_OCCURRENCES when it holds a
// positive number, and reference_semantic_max_candidates otherwise.
fn rename_max_occurrences() int {
	from_env := os.getenv('VLS_RENAME_MAX_OCCURRENCES').trim_space()
	n := from_env.int()
	return if n > 0 && n.str() == from_env { n } else { reference_semantic_max_candidates }
}

// rename_locations returns every occurrence of `target` in `scope`. It refuses
// when an occurrence cannot be told apart from the target. For a member of an
// interface it returns the occurrences of each implementor's method of that
// name as well: the interface cannot keep its member while they change.
fn (mut app App) rename_locations(target RenameTarget, scope IndexScope, request_id int, mut cache map[string]?Location) ![]Location {
	candidates := app.collect_scoped_symbol_candidates(target.symbol, scope, target.anchor)
	max_occurrences := rename_max_occurrences()
	if candidates.len > max_occurrences {
		return error('`${target.symbol}` appears ${candidates.len} times in this project, more than the ${max_occurrences} a rename checks (VLS_RENAME_MAX_OCCURRENCES sets that number)')
	}
	mut locations := []Location{}
	mut unresolved := []Location{}
	mut other_declarations := []Location{}
	target_is_local := !app.is_indexed_declaration(target.anchor)
	app.v3_prefetch_anchors(candidates.filter(!same_anchor_location(it, target.anchor)),
		mut cache)
	for cand in candidates {
		if request_id in app.cancelled_requests {
			return error('the rename was cancelled')
		}
		if same_anchor_location(cand, target.anchor) {
			locations << cand
			continue
		}
		if resolved := app.resolve_symbol_anchor_cached(cand.uri, cand.range.start.line, cand.range.start.char, mut
			cache)
		{
			named, is_target := app.declaration_resolved(resolved, target, mut cache)
			// A use in a file of another platform names the variant of the target
			// there, which is renamed with it.
			if is_target || (!target_is_local
				&& app.is_indexed_declaration(named)
				&& app.is_other_build_variant(named, target.anchor)) {
				locations << cand
			} else {
				other_declarations << named
			}
			continue
		}
		unresolved << cand
	}
	target_is_type := app.index_doc_symbols(target.anchor.uri).any(it.kind in type_declaration_kinds
		&& same_anchor_location(Location{ uri: target.anchor.uri, range: it.selection_range }, target.anchor))
	mut unknown := []Location{}
	for cand in unresolved {
		// A declaration of the target's name, in its module, that this build
		// leaves out: the same function or type for another platform, renamed with
		// it so that no platform's build breaks.
		if !target_is_local && app.is_indexed_declaration(cand)
			&& app.is_other_build_variant(cand, target.anchor) {
			locations << cand
			continue
		}
		// The declaration of another symbol with the same name, or a module: in
		// front of a dot too, unless the target is a local, which V lets have the
		// name of an imported module.
		if other_declarations.any(same_anchor_location(it, cand)) || app.is_indexed_declaration(cand)
			|| app.is_module_line_occurrence(cand)
			|| (!target_is_local && app.is_module_qualifier(cand)) {
			continue
		}
		if target_is_type {
			if decl := app.module_type_declaration(cand, target.symbol) {
				if same_anchor_location(decl, target.anchor) {
					locations << cand
				}
				continue
			}
		}
		if field := app.struct_literal_field(cand, target.symbol, mut cache) {
			if same_anchor_location(app.canonical_declaration(field, target.symbol, mut cache),
				target.anchor) || app.is_other_build_variant(field, target.anchor)
			{
				locations << cand
			}
			continue
		}
		unknown << cand
	}
	// What is still unknown goes to a compiler process of its own, which also
	// sees inside a generic function that another file instantiates. That costs
	// a launch each, so the last occurrences go first: a use names its local or
	// parameter, whose declaration then needs no launch.
	mut still_unknown := []Location{}
	for i := unknown.len - 1; i >= 0; i-- {
		cand := unknown[i]
		if request_id in app.cancelled_requests {
			return error('the rename was cancelled')
		}
		if other_declarations.any(same_anchor_location(it, cand)) {
			continue
		}
		resolved := app.resolve_occurrence(cand, true, mut cache) or {
			still_unknown.prepend(cand)
			continue
		}
		named, is_target := app.declaration_resolved(resolved, target, mut cache)
		// A use in a file of another platform names the variant of the target
		// there, which is renamed with it.
		if is_target || (!target_is_local && app.is_indexed_declaration(named)
			&& app.is_other_build_variant(named, target.anchor)) {
			locations << cand
		} else {
			other_declarations << named
		}
	}
	for cand in still_unknown {
		if other_declarations.any(same_anchor_location(it, cand)) {
			continue
		}
		// A use of the target's name, in its module, in code that this build
		// leaves out: it names the target, or its variant for another platform
		// that is renamed with it.
		if !target_is_local && app.is_other_build_use(cand, target) {
			locations << cand
			continue
		}
		return error('`${target.symbol}` at ${os.file_name(uri_to_path(cand.uri))}:${cand.range.start.line + 1}:${cand.range.start.char + 1} could not be resolved, and renaming around it could break the program')
	}
	// A member of an interface: the method each implementor declares is renamed
	// with the member, and their occurrences are walked the same way.
	if implementors := target.implementors {
		for method in implementors {
			each := RenameTarget{
				symbol: target.symbol
				anchor: method
			}
			locations << app.rename_locations(each, scope, request_id, mut cache)!
		}
	}
	return locations
}

// declaration_resolved returns the declaration that an occurrence resolved to
// `resolved` names, and whether that is the target.
fn (mut app App) declaration_resolved(resolved Location, target RenameTarget, mut cache map[string]?Location) (Location, bool) {
	named := app.declaration_named(resolved, target.symbol) or { resolved }
	return named, same_anchor_location(app.canonical_declaration(named, target.symbol, mut cache),
		target.anchor)
}

// collect_scoped_symbol_candidates returns the occurrences of `symbol` that may name the
// declaration at `anchor`. A local or a parameter is seen only inside its
// function and only where the resolver binds the name to the same declaration,
// so the enclosing function's FileFacts scope walk narrows it (not a blanket
// line range), following closures and loop variables through their captures.
fn (mut app App) collect_scoped_symbol_candidates(symbol string, scope IndexScope, anchor Location) []Location {
	if app.is_indexed_declaration(anchor) {
		return app.collect_semantic_candidates(symbol, scope)
	}
	if !uri_is_in_index_scope(anchor.uri, scope) {
		return []Location{}
	}
	positions := app.occurrences_for(anchor.uri)[symbol] or { return []Location{} }
	content := app.open_files[anchor.uri] or {
		os.read_file(uri_to_path(anchor.uri)) or { return positions.map(it.location(anchor.uri)) }
	}
	// The FileFacts model scopes a local to the anchor's function. When its
	// cache is cold (or otherwise cannot answer) a local anchor must still never
	// fall back to a blanket all-files scan: a local may only be referenced
	// inside its own file, and scanning every file would pollute its reference
	// set with same-named identifiers in unrelated files (and could trip the
	// semantic verification budget). `positions` already holds this file's
	// occurrences, so degrade to exactly those.
	kept := app.scoped_candidates_from_facts(symbol, anchor.uri, content, positions, anchor) or {
		return positions.map(it.location(anchor.uri))
	}
	return kept.map(it.location(anchor.uri))
}

// scoped_candidates_from_facts keeps the `symbol` occurrences that the FileFacts
// resolver binds to the same declaration the anchor names, optionally narrowed
// to the single FunctionFacts extent that contains the anchor (its
// start_line..end_line, correct even for inline-struct params such as
// `read_point(p struct { x int })`). Two occurrences reference the same local
// exactly when their column-aware scope resolution yields the same binding.
fn (mut app App) scoped_candidates_from_facts(symbol string, uri string, content string, positions []TokenOccurrence, anchor Location) ?[]TokenOccurrence {
	lines := content.split_into_lines()
	// Read the facts model warm-only. On a cold cache this returns none and the
	// caller falls back to the cheap index/text path; a rename request must never
	// force a full-document build on its own path (see facts_cached).
	facts := app.facts_cached(uri, content) or { return none }
	anchor_line := anchor.range.start.line
	if anchor_line < 0 || anchor_line >= lines.len {
		return none
	}
	// The function extent that holds the anchor, if FileFacts records one.
	mut first := -1
	mut last := -1
	for f in facts.functions {
		if f.start_line <= anchor_line && anchor_line <= f.end_line {
			first = f.start_line
			last = f.end_line
			break
		}
	}
	anchor_byte_col := encoded_col_to_byte(lines[anchor_line], anchor.range.start.char, app.position_encoding)
	anchor_binding := facts.binding_at(symbol, anchor_line, anchor_byte_col) or { return none }
	mut out := []TokenOccurrence{}
	for p in positions {
		if first >= 0 && (p.line < first || p.line > last) {
			continue
		}
		// Guard a lexer-derived occurrence whose line is outside [0, lines.len);
		// a malformed input must degrade, not panic (review C12).
		if p.line < 0 || p.line >= lines.len {
			continue
		}
		b := facts.binding_at(symbol, p.line, encoded_col_to_byte(lines[p.line], p.start_char, app.position_encoding)) or { continue }
		if b.decl_line == anchor_binding.decl_line && b.decl_col == anchor_binding.decl_col {
			out << p
		}
	}
	return out
}

// enclosing_fn_lines returns the lines where the function whose declaration or
// body holds `loc` starts and ends.
fn (mut app App) enclosing_fn_lines(loc Location) ?(int, int) {
	content := app.open_files[loc.uri] or { os.read_file(uri_to_path(loc.uri)) or { return none } }
	lines := content.split_into_lines()
	code := source_code_lines(content)
	for s in app.index_doc_symbols(loc.uri) {
		if s.kind != sym_kind_function && s.kind != sym_kind_method {
			continue
		}
		first := s.range.start.line
		if first > loc.range.start.line || first >= code.len {
			continue
		}
		last := declaration_end_line(lines, code, first)
		if loc.range.start.line <= last {
			return first, last
		}
	}
	return none
}

// What starts a declaration at the top level of a file.
const top_level_starts = ['fn ', 'pub fn ', 'struct ', 'pub struct ', 'union ', 'pub union ', 'enum ',
	'pub enum ', 'interface ', 'pub interface ', 'type ', 'pub type ', 'const ', 'pub const ',
	'__global', 'pub __global', '@[', 'module ', 'import ', '$if ', '#']

// declaration_end_line returns the last line of the declaration that starts on
// line `first`: the one before the next line that starts a declaration at the
// top level, with every brace closed, or the last line of the file. The brace
// that first closes a block would not do, since the declaration line may hold a
// pair of its own, as `fn f(p struct { x int }) int {` does. A function taken
// for shorter than it is would leave uses of its locals out of a rename; one
// taken for longer only has more occurrences checked. `code` holds `lines`
// without their strings and comments.
fn declaration_end_line(lines []string, code []string, first int) int {
	mut depth := 0
	for i in first .. code.len {
		if i > first && depth == 0 && i < lines.len && top_level_starts.any(lines[i].starts_with(it)) {
			return i - 1
		}
		for c in code[i] {
			if c == `{` {
				depth++
			} else if c == `}` {
				depth--
			}
		}
	}
	return code.len - 1
}

// Names that V calls by itself: a rename from or to one of them compiles and
// changes what the program does.
const implicit_fn_names = ['main', 'init', 'cleanup', 'testsuite_begin', 'testsuite_end']
const implicit_method_names = ['str', 'next', 'free']

// check_implicit_name refuses a rename of a function or method from or to a
// name that V calls by itself.
fn (mut app App) check_implicit_name(target RenameTarget, new_name string) ! {
	mut kind := 0
	for s in app.index_doc_symbols(target.anchor.uri) {
		if same_anchor_location(Location{ uri: target.anchor.uri, range: s.selection_range },
			target.anchor)
		{
			kind = s.kind
			break
		}
	}
	names := match kind {
		sym_kind_function { implicit_fn_names }
		sym_kind_method { implicit_method_names }
		else { return }
	}
	is_test_file := uri_to_path(target.anchor.uri).ends_with('_test.v')
	for name in [target.symbol, new_name] {
		if name in names || (kind == sym_kind_function && is_test_file && name.starts_with('test_')) {
			return error('V calls `${name}` by itself, so this rename would change what the program does')
		}
	}
}

// The methods of `IError`: a type that has them is an error, and V passes it
// around and prints it through them.
const ierror_method_names = ['msg', 'code']

// InterfaceDeclaration is an interface, and where its own name is declared.
struct InterfaceDeclaration {
	name  string
	where Location
	first int // the line its declaration starts on, where its body follows
}

// InterfaceMember is a method or field that an interface declares, and the
// interface that declares it.
struct InterfaceMember {
	member string
	iface  InterfaceDeclaration
}

// check_interface_member refuses a rename of a method or a field with the name
// of one that an interface declares: V needs no declaration to implement an
// interface, so the types that implement it must keep that name, and a rename
// cannot see which types those are. The rename does not change the interface
// with it, so it is refused, and the interface that declares the member is
// named. A member declared inside an interface is not this case: the rename
// follows it into the types that implement it (see interface_implementors).
fn (mut app App) check_interface_member(anchor Location, symbol string, scope IndexScope) ! {
	kind := app.indexed_declaration_kind(anchor)
	if kind !in [sym_kind_method, sym_kind_field] {
		return
	}
	if member := app.interface_member_owner(symbol, scope) {
		return error('`${symbol}` is a member of the interface `${member.iface.name}` at ${name_pos_text(app.name_pos_of(member.iface.where))}: a type that implements it must keep that name, and V does not say which types those are, so this rename could break the program')
	}
	if kind == sym_kind_method && symbol in ierror_method_names {
		return error('`${symbol}` is a member of the interface `IError` that V declares itself: a type that has them is an error, and V passes it around and prints it through them, so this rename could break the program')
	}
}

// interface_implementors returns where the program declares each method named
// `symbol`, a member of `iface`: the methods the rename edits with it, since a
// type that has the method implements the interface. V matches an interface by
// shape, so the interface cannot keep its member while those methods change.
//
// What cannot be followed is refused. A field member: an implementor declares it
// as a field of its own, where the uses that name it are the uses of that field
// alone, so the rename would edit code that has nothing to do with the
// interface. A body this cannot read, or a name another interface declares too:
// the types that implement the member cannot be told apart from the ones that
// implement something else. A method of a `pub` interface that another module
// declares: that module is outside the program the rename walks, so the methods
// this finds say nothing about the ones it cannot see, and the refusal the
// interface member always had stands.
fn (mut app App) interface_implementors(anchor Location, symbol string, iface InterfaceDeclaration, scope IndexScope) ![]Location {
	start := '`${symbol}` is a member of the interface `${iface.name}` at ${name_pos_text(app.name_pos_of(iface.where))}'
	body_first, body := app.interface_body(iface)
	mut at := anchor.range.start.line - body_first
	if at < 0 || at >= body.len {
		at = 0
	}
	for line in body {
		if interface_member_form(line) == .unreadable {
			return error('${start}: it declares a member with a signature that cannot be matched, so the types that implement it cannot be told apart, and this rename could break the program')
		}
	}
	// Only a method is followed: an implementor declares a field member as a
	// field of its own, and the uses that name it are the uses of that field.
	if interface_member_form(body[at]) != .method {
		return error('${start}: the types that implement it must keep that name, and V does not say which types those are, so this rename could break the program')
	}
	for other in app.interface_members(scope) {
		if other.member != symbol || same_anchor_location(other.iface.where, iface.where) {
			continue
		}
		return error('${start}: the interface `${other.iface.name}` declares a member of that name too, so the types that implement it cannot be told apart, and this rename could break the program')
	}
	methods := app.interface_method_declarations(symbol, scope)
	if app.line_at(iface.where).trim_left(' \t').starts_with('pub ') {
		for method in methods {
			if !app.in_module_of(method, iface.where) {
				return error('${start}: the types that implement it must keep that name, and V does not say which types those are, so this rename could break the program')
			}
		}
	}
	return methods
}

// interface_body returns the line the body of `iface` starts on and its lines,
// between the one its name is on and the one its closing brace is on, with
// their comments and the text of their strings taken out.
fn (mut app App) interface_body(iface InterfaceDeclaration) (int, []string) {
	content := app.file_text(iface.where.uri)
	lines := content.split_into_lines()
	code := source_code_lines(content)
	last := declaration_end_line(lines, code, iface.first)
	mut body := []string{}
	for i in iface.first + 1 .. int_min(last + 1, code.len) {
		if code[i].trim_space().starts_with('}') {
			break
		}
		body << code[i]
	}
	return iface.first + 1, body
}

// What a line of an interface body declares.
enum InterfaceMemberForm {
	method     // `name(...) ret`
	field      // `name Type`
	embedded   // `Name`, an interface this one extends
	section    // `mut:`, the line that opens one
	blank      // nothing
	unreadable // what this cannot read
}

// interface_member_form reads what `line`, one line of an interface body,
// declares.
fn interface_member_form(line string) InterfaceMemberForm {
	mut rest := line.trim_space()
	if rest == '' {
		return .blank
	}
	if rest.starts_with('pub ') {
		rest = rest['pub '.len..].trim_left(' \t')
	}
	if rest.starts_with('mut:') || rest.starts_with('__global:') {
		return .section
	}
	mut end := 0
	for end < rest.len && is_ident_char(rest[end]) {
		end++
	}
	if end == 0 {
		return .unreadable
	}
	if rest[0].is_capital() {
		return .embedded
	}
	after := rest[end..].trim_left(' \t')
	if !after.starts_with('(') {
		return .field
	}
	// The signature has to close on the line it opens on: one that does not
	// cannot be read as a member at all.
	open := end + (rest.len - end - after.len)
	if matching_delimiter(rest, open, `(`, `)`) < 0 {
		return .unreadable
	}
	return .method
}

// interface_method_declarations returns where the files of `scope` declare each
// method named `member`.
fn (mut app App) interface_method_declarations(member string, scope IndexScope) []Location {
	mut found := []Location{}
	mut uris := app.symbol_index.keys()
	uris.sort()
	for uri in uris {
		if !uri_is_in_index_scope(uri, scope) {
			continue
		}
		for s in app.index_doc_symbols(uri) {
			if s.kind != sym_kind_method || extract_simple_fn_name(s.name) != member {
				continue
			}
			found << Location{
				uri:   uri
				range: s.selection_range
			}
		}
	}
	return found
}

// indexed_declaration_kind is the kind of the declaration of the index whose
// name is at `loc`, the field of a struct included, or 0 when there is none.
fn (mut app App) indexed_declaration_kind(loc Location) int {
	for s in app.index_doc_symbols(loc.uri) {
		if same_anchor_location(Location{ uri: loc.uri, range: s.selection_range }, loc) {
			return s.kind
		}
		for child in s.children {
			if same_anchor_location(Location{ uri: loc.uri, range: child.selection_range }, loc) {
				return child.kind
			}
		}
	}
	return 0
}

// enclosing_interface returns the interface whose body holds `loc`: where the
// name of one of its members is, which the index does not list.
fn (mut app App) enclosing_interface(loc Location) ?InterfaceDeclaration {
	content := app.file_text(loc.uri)
	lines := content.split_into_lines()
	code := source_code_lines(content)
	for s in app.index_doc_symbols(loc.uri) {
		if s.kind != sym_kind_interface {
			continue
		}
		first := s.range.start.line
		if loc.range.start.line > first && loc.range.start.line <= declaration_end_line(lines, code, first) {
			return InterfaceDeclaration{
				name:  s.name
				where: Location{
					uri:   loc.uri
					range: s.selection_range
				}
				first: first
			}
		}
	}
	return none
}

// interface_member_owner returns the interface of `scope` that declares
// `member` as one of its methods or fields.
fn (mut app App) interface_member_owner(member string, scope IndexScope) ?InterfaceMember {
	for found in app.interface_members(scope) {
		if found.member == member {
			return found
		}
	}
	return none
}

// interface_members returns the methods and fields that the interfaces of
// `scope` declare, each with the interface that declares it.
fn (mut app App) interface_members(scope IndexScope) []InterfaceMember {
	mut members := []InterfaceMember{}
	mut uris := app.symbol_index.keys()
	uris.sort()
	for uri in uris {
		if !uri_is_in_index_scope(uri, scope)
			|| !app.index_doc_symbols(uri).any(it.kind == sym_kind_interface) {
			continue
		}
		content := app.file_text(uri)
		lines := content.split_into_lines()
		code := source_code_lines(content)
		for s in app.index_doc_symbols(uri) {
			if s.kind != sym_kind_interface {
				continue
			}
			iface := InterfaceDeclaration{
				name:  s.name
				where: Location{
					uri:   uri
					range: s.selection_range
				}
				first: s.range.start.line
			}
			first := s.range.start.line
			last := declaration_end_line(lines, code, first)
			for i in first + 1 .. last + 1 {
				if i >= code.len {
					break
				}
				member := code[i].trim_space()
				mut end := 0
				for end < member.len && is_ident_char(member[end]) {
					end++
				}
				// An embedded interface is a type, capitalized; `mut:` opens a section.
				name := member[..end]
				if name != '' && !name[0].is_capital() && !member[end..].starts_with(':') {
					members << InterfaceMember{
						member: name
						iface:  iface
					}
				}
			}
		}
	}
	return members
}

const type_declaration_kinds = [sym_kind_struct, sym_kind_enum, sym_kind_interface, sym_kind_class]

// module_type_declaration returns the declaration of the type that `word`
// names, found by the name alone. The compiler does not answer for every place
// a type is written, as `[]Point{}`, `map[string]Point{}` or `decode[Point](s)`,
// but in V a capitalized name that is not reached through a dot is the type its
// module declares under that name, unless a generic parameter around it has the
// name. That module is the directory of the file; a name declared twice there,
// as in files for different platforms, is left alone.
fn (mut app App) module_type_declaration(word Location, symbol string) ?Location {
	if symbol == '' || !symbol[0].is_capital() || app.is_reached_through_dot(word)
		|| app.is_generic_parameter(word, symbol) {
		return none
	}
	dir := os.dir(uri_to_path(word.uri))
	mut found := []Location{}
	for uri, entry in app.symbol_index {
		if os.dir(uri_to_path(uri)) != dir {
			continue
		}
		for s in entry.symbols() {
			if s.name == symbol && s.kind in type_declaration_kinds {
				found << Location{
					uri:   uri
					range: s.selection_range
				}
			}
		}
	}
	return if found.len == 1 { found[0] } else { none }
}

// is_reached_through_dot reports whether a dot comes right before `loc`, as in
// `mod.Point` or `user.Base`.
fn (app &App) is_reached_through_dot(loc Location) bool {
	content := app.open_files[loc.uri] or { os.read_file(uri_to_path(loc.uri)) or { return false } }
	lines := content.split_into_lines()
	if loc.range.start.line < 0 || loc.range.start.line >= lines.len {
		return false
	}
	col := app.client_col_to_byte_col(loc.uri, loc.range.start.line, loc.range.start.char)
	return col > 0 && lines[loc.range.start.line][col - 1] == `.`
}

// is_generic_parameter reports whether a function or type declared around `loc`
// has a generic parameter named `symbol`, as `T` in `fn show[T](x T)`.
fn (mut app App) is_generic_parameter(loc Location, symbol string) bool {
	content := app.open_files[loc.uri] or { os.read_file(uri_to_path(loc.uri)) or { return false } }
	lines := content.split_into_lines()
	code := source_code_lines(content)
	for s in app.index_doc_symbols(loc.uri) {
		first := s.range.start.line
		if first > loc.range.start.line || first >= lines.len {
			continue
		}
		last := declaration_end_line(lines, code, first)
		if loc.range.start.line <= last && symbol in generic_list_names(lines[first]) {
			return true
		}
	}
	return false
}

// generic_list_names returns the capitalized names between square brackets in a
// declaration line: `T` and `U` in `fn pair[T, U](a T, b U)`, `T` in
// `fn (b Box[T]) get() T`, and with a constraint, `T` in `fn take[T Named](x T)`.
fn generic_list_names(header string) []string {
	mut names := []string{}
	mut i := 0
	for i < header.len {
		if header[i] != `[` {
			i++
			continue
		}
		end := header.index_after(']', i) or { break }
		for part in header[i + 1..end].split(',') {
			words := part.fields()
			if words.len == 0 {
				continue
			}
			mut name := words[0]
			// Lifetime parameters (`'a`) are generic parameters too, so a
			// rename of one must reach its references but not a string literal.
			life_name, life_end := leading_lifetime(name)
			if life_end > 0 {
				if life_name.len > 0 && life_name.bytes().all(is_ident_char(it)) {
					names << life_name
				}
				continue
			}
			if name[0].is_capital() && name.bytes().all(is_ident_char(it)) {
				names << name
			}
		}
		i = end + 1
	}
	return names
}

// canonical_declaration follows the compiler from a declaration to the one it
// stands for, if any: a struct embedded in another is also a field named after
// it, and a name in the capture list of a closure is the variable it captures.
// Both names must change together.
fn (mut app App) canonical_declaration(loc Location, symbol string, mut cache map[string]?Location) Location {
	// A top-level function declared here has no other declaration to name: the
	// compiler's gd^ on it returns this same place or nothing, so asking would
	// spend a compiler process only to come back here. Methods and fields can
	// canonicalize to an interface member, so they keep the general path.
	if app.is_top_level_function_declaration(loc, symbol) {
		return loc
	}
	mut current := loc
	for _ in 0 .. 4 {
		next := app.resolve_symbol_anchor_cached(current.uri, current.range.start.line, current.range.start.char, mut
			cache) or { break }
		named := app.declaration_named(next, symbol) or { break }
		if same_anchor_location(named, current) {
			break
		}
		current = named
	}
	return current
}

// is_top_level_function_declaration reports whether `loc` is a top-level
// function of the index with the given name. Such a declaration is already
// canonical: unlike a method or a field, it cannot resolve to an interface
// member, so a compiler lookup there cannot change the anchor.
fn (mut app App) is_top_level_function_declaration(loc Location, symbol string) bool {
	for s in app.index_doc_symbols(loc.uri) {
		if s.kind != sym_kind_function || s.name != symbol {
			continue
		}
		if same_anchor_location(Location{ uri: loc.uri, range: s.selection_range }, loc) {
			return true
		}
	}
	return false
}

// is_module_line_occurrence reports whether `loc` is part of the module name in
// a `module` or `import` line, as `util` in `import util { Settings }`: a module,
// which is not what a rename of a symbol with the same name changes.
fn (app &App) is_module_line_occurrence(loc Location) bool {
	text := app.line_text(loc) or { return false }
	trimmed := text.trim_left(' \t')
	if !trimmed.starts_with('module ') && !trimmed.starts_with('import ') {
		return false
	}
	col := app.client_col_to_byte_col(loc.uri, loc.range.start.line, loc.range.start.char)
	brace := text.index('{') or { text.len }
	return col < brace
}

// is_module_qualifier reports whether `loc` is a name the file imports a module
// as, in front of a dot, as `time` in `time.now()`. It may also be a local of
// that name, which V lets hide the module.
fn (app &App) is_module_qualifier(loc Location) bool {
	text := app.line_text(loc) or { return false }
	col := app.client_col_to_byte_col(loc.uri, loc.range.start.line, loc.range.start.char)
	mut end := col
	for end < text.len && is_ident_char(text[end]) {
		end++
	}
	if end == col || end >= text.len || text[end] != `.` || (col > 0 && text[col - 1] == `.`) {
		return false
	}
	content := app.open_files[loc.uri] or { os.read_file(uri_to_path(loc.uri)) or { return false } }
	return text[col..end] in parse_import_aliases(content)
}

// line_text returns the line of `loc`, as the editor holds it.
fn (app &App) line_text(loc Location) ?string {
	content := app.open_files[loc.uri] or { os.read_file(uri_to_path(loc.uri)) or { return none } }
	lines := content.split_into_lines()
	if loc.range.start.line < 0 || loc.range.start.line >= lines.len {
		return none
	}
	return lines[loc.range.start.line]
}

// code_only returns `content` with the text of its strings and its comments
// turned into spaces, lines and positions unchanged, so that a brace in a string
// or a comment is not taken for one of the code. What a string interpolates
// with `${}` is code, and stays.
fn code_only(content string) string {
	mut out := content.bytes()
	mut i := 0
	mut quote := u8(0)
	mut raw := false
	mut block_depth := 0
	// For each open `${`: the quote of its string, and the braces open inside it.
	mut open_quotes := []u8{}
	mut open_braces := []int{}
	for i < content.len {
		c := content[i]
		next := if i + 1 < content.len { content[i + 1] } else { u8(0) }
		if block_depth > 0 {
			if (c == `*` && next == `/`) || (c == `/` && next == `*`) {
				block_depth += if c == `/` { 1 } else { -1 }
				out[i] = ` `
				out[i + 1] = ` `
				i += 2
				continue
			}
			if c != `\n` {
				out[i] = ` `
			}
			i++
			continue
		}
		if quote != 0 {
			if !raw && c == `\\` && next != 0 {
				out[i] = ` `
				if next != `\n` {
					out[i + 1] = ` `
				}
				i += 2
				continue
			}
			if !raw && quote != `\`` && c == `$` && next == `{` {
				open_quotes << quote
				open_braces << 0
				quote = 0
				out[i] = ` `
				out[i + 1] = ` `
				i += 2
				continue
			}
			if c == quote {
				quote = 0
				raw = false
			}
			if c != `\n` {
				out[i] = ` `
			}
			i++
			continue
		}
		if c == `/` && next == `/` {
			for i < content.len && content[i] != `\n` {
				out[i] = ` `
				i++
			}
			continue
		}
		if c == `/` && next == `*` {
			block_depth = 1
			out[i] = ` `
			out[i + 1] = ` `
			i += 2
			continue
		}
		if open_quotes.len > 0 && c == `}` && open_braces.last() == 0 {
			// the end of a `${}`: back inside its string
			open_braces.pop()
			quote = open_quotes.pop()
			out[i] = ` `
			i++
			continue
		}
		if open_quotes.len > 0 && c == `{` {
			open_braces[open_braces.len - 1]++
		} else if open_quotes.len > 0 && c == `}` {
			open_braces[open_braces.len - 1]--
		}
		if c == `'` {
			// A lifetime annotation is type syntax, not a string opener:
			// masking `&'a T` as a string would also blank the braces
			// around it and corrupt the backward brace search below.
			_, life_end := lifetime_at(content, i, previous_nonspace_byte(content, i))
			if life_end > i {
				i = life_end
				continue
			}
		}
		if c == `'` || c == `"` || c == `\`` {
			quote = c
			raw = i > 0 && content[i - 1] == `r` && (i < 2 || !is_ident_char(content[i - 2]))
			out[i] = ` `
		}
		i++
	}
	return out.bytestr()
}

// check_new_name refuses a name that V would not accept in place of `old`: not
// an identifier, a keyword, or a name whose case does not fit what `old` is,
// since types are capitalized and everything else is lowercase.
fn check_new_name(old string, new string) ! {
	if new == '' || !is_ident_start(new[0]) || !new.bytes().all(is_ident_char(it)) {
		return error('`${new}` is not a valid name')
	}
	if new in v_keywords {
		return error('`${new}` is a keyword of V')
	}
	if new == old {
		return
	}
	if old[0].is_capital() && !new[0].is_capital() {
		return error('`${new}` must start with a capital letter, as `${old}` does')
	}
	if !old.bytes().any(it.is_capital()) && new.bytes().any(it.is_capital()) {
		return error('`${new}` must be lowercase, as `${old}` is')
	}
}

// declaration_named returns `loc` when it declares `symbol`. In `Color.red` the
// compiler names the value for both identifiers; the declaration that `Color`
// names is then the enum that the value belongs to.
fn (mut app App) declaration_named(loc Location, symbol string) ?Location {
	if app.identifier_at(loc) == symbol {
		return loc
	}
	for s in app.index_doc_symbols(loc.uri) {
		if s.name != symbol {
			continue
		}
		for child in s.children {
			if same_anchor_location(Location{ uri: loc.uri, range: child.selection_range }, loc) {
				return Location{
					uri:   loc.uri
					range: s.selection_range
				}
			}
		}
	}
	return none
}

// is_indexed_declaration reports whether `loc` is the name in a declaration of
// the index: a function, method, type, field, enum value or constant.
fn (mut app App) is_indexed_declaration(loc Location) bool {
	for s in app.index_doc_symbols(loc.uri) {
		if same_anchor_location(Location{ uri: loc.uri, range: s.selection_range }, loc) {
			return true
		}
		for child in s.children {
			if same_anchor_location(Location{ uri: loc.uri, range: child.selection_range }, loc) {
				return true
			}
		}
	}
	return false
}

// conditional_file_markers are the parts of a file name that make V build the
// file only for some platforms, architectures, backends or defines (see
// v.pref.file_has_incompatible_target_suffix and get_v_files_from_dir_for_target).
const conditional_file_markers = ['_windows.', '_linux.', '_macos.', '_darwin.', '_nix.', '_bsd.',
	'_freebsd.', '_openbsd.', '_netbsd.', '_dragonfly.', '_android.', '_termux.', '_ios.', '_solaris.',
	'_qnx.', '_haiku.', '_serenity.', '_vinix.', '_plan9.', '_default.', '_d_', '_notd_', '.js.v',
	'.wasm.v', '.native.v', '_amd64.', '.amd64.', '_x64.', '.x64.', '_x86_64.', '.x86_64.', '_arm64.',
	'.arm64.', '_aarch64.', '.aarch64.', '_x86.', '.x86.', '_i386.', '.i386.', '_arm32.', '.arm32.',
	'_rv64.', '.rv64.', '_riscv64.', '.riscv64.', '_rv32.', '.rv32.', '_riscv32.', '.riscv32.',
	'_ppc64le.', '.ppc64le.', '_s390x.', '.s390x.', '_loongarch64.', '.loongarch64.', '_sparc64.',
	'.sparc64.', '_wasm32.', '.wasm32.']

// is_other_build_variant reports whether `loc`, a declaration that V does not
// resolve, is the declaration at `anchor` for another build: in code that V
// builds only for some platforms, architectures, backends or defines, in the
// same module, and of the same kind and owning type for a member.
fn (mut app App) is_other_build_variant(loc Location, anchor Location) bool {
	if !app.in_conditional_code(loc) || !app.in_module_of(loc, anchor) {
		return false
	}
	kind := app.declaration_kind(loc) or { return false }
	anchor_kind := app.declaration_kind(anchor) or { return false }
	if kind != anchor_kind {
		return false
	}
	if kind in [sym_kind_field, sym_kind_enum_member] {
		owner := app.declaration_owner(loc) or { return false }
		anchor_owner := app.declaration_owner(anchor) or { return false }
		return owner == anchor_owner
	}
	return declaration_receiver(app.line_at(loc)) == declaration_receiver(app.line_at(anchor))
}

// declaration_owner names the enclosing type of a field or enum value. Its
// kind is included because a struct and an enum do not share member variants.
fn (mut app App) declaration_owner(loc Location) ?string {
	for s in app.index_doc_symbols(loc.uri) {
		for child in s.children {
			if same_anchor_location(Location{ uri: loc.uri, range: child.selection_range }, loc) {
				return '${s.kind}:${s.name}'
			}
		}
	}
	return none
}

// is_other_build_use reports whether `loc`, an occurrence of the name of
// `target` that V does not resolve, is a use of it in code that V builds only
// for some platforms, architectures, backends or defines, in the module of the
// target: not a member or a name of another module, and not a local of its
// function with that name.
fn (mut app App) is_other_build_use(loc Location, target RenameTarget) bool {
	if !app.in_conditional_code(loc) || !app.in_module_of(loc, target.anchor) {
		return false
	}
	// An unresolved member needs its owning type; a bare name alone cannot
	// distinguish a field key or enum value from one of another type.
	if app.indexed_declaration_kind(target.anchor) in [sym_kind_method, sym_kind_field,
		sym_kind_enum_member] {
		return false
	}
	line := app.line_at(loc)
	col := app.client_col_to_byte_col(loc.uri, loc.range.start.line, loc.range.start.char)
	end := int_min(col + target.symbol.len, line.len)
	if line[end..].trim_left(' \t').starts_with(':') {
		return false
	}
	if col > 0 && col <= line.len && line[col - 1] == `.` {
		return false
	}
	return !app.declares_local_named(loc, target.symbol)
}

// in_conditional_code reports whether V builds the occurrence `loc` only for
// some platforms, architectures, backends or defines: it is in a file whose
// name says so, or in a `$if` or `$else` branch.
fn (mut app App) in_conditional_code(loc Location) bool {
	name := os.file_name(uri_to_path(loc.uri))
	if conditional_file_markers.any(name.contains(it)) {
		return true
	}
	lines := source_code_lines(app.file_text(loc.uri))
	return in_comptime_branch(lines, loc.range.start.line, loc.range.start.char)
}

// in_comptime_branch reports whether the column `col` of the line `line` of
// `lines`, code without its comments and the text of its strings, is inside
// the braces of a `$if` or `$else` branch.
fn in_comptime_branch(lines []string, line int, col int) bool {
	return comptime_branch_chain(lines, line, col).len > 0
}

// comptime_branch_chain returns the lines of the `$if` and `$else` blocks that
// hold the column `col` of the line `line` of `code`, code without its comments
// and the text of its strings, outermost first, and empty when it is outside
// any of them. Two positions in the same file chain are inside the same branch,
// whatever the platform that builds it: V compiles the branch this build takes,
// and nothing of the other one.
fn comptime_branch_chain(code []string, line int, col int) []int {
	mut opened := []int{}
	mut branches := []bool{}
	for i, text in code {
		if i > line {
			break
		}
		end := if i == line { int_min(col, text.len) } else { text.len }
		mut head_start := 0
		for j in 0 .. end {
			match text[j] {
				`{` {
					head := text[head_start..j]
					opened << i
					branches << (head.contains('\$if') || head.contains('\$else'))
					head_start = j + 1
				}
				`}` {
					if opened.len > 0 {
						opened.pop()
						branches.pop()
					}
					head_start = j + 1
				}
				`;` {
					head_start = j + 1
				}
				else {}
			}
		}
	}
	mut chain := []int{}
	for k, is_branch in branches {
		if is_branch {
			chain << opened[k]
		}
	}
	return chain
}

// in_module_of reports whether `loc` is in a file of the module whose file
// holds `anchor`: the same directory and the same `module` line.
fn (mut app App) in_module_of(loc Location, anchor Location) bool {
	path := uri_to_path(loc.uri)
	anchor_path := uri_to_path(anchor.uri)
	if os.dir(path) != os.dir(anchor_path) {
		return false
	}
	return get_module_name(app.file_text(loc.uri)) == get_module_name(app.file_text(anchor.uri))
}

// declaration_kind is the symbol kind of the indexed declaration at `loc`.
fn (mut app App) declaration_kind(loc Location) ?int {
	for s in app.index_doc_symbols(loc.uri) {
		if same_anchor_location(Location{ uri: loc.uri, range: s.selection_range }, loc) {
			return s.kind
		}
		for child in s.children {
			if same_anchor_location(Location{ uri: loc.uri, range: child.selection_range }, loc) {
				return child.kind
			}
		}
	}
	return none
}

// declaration_receiver returns the type of the receiver of the method that
// `line` declares, `Process` for `fn (mut p Process) kill() {`, or '' for a
// line that declares no method.
fn declaration_receiver(line string) string {
	mut rest := line.trim_space()
	if rest.starts_with('pub ') {
		rest = rest['pub '.len..].trim_space()
	}
	if !rest.starts_with('fn (') {
		return ''
	}
	fields := rest['fn ('.len..].all_before(')').fields()
	return if fields.len == 0 { '' } else { fields.last().trim_left('&') }
}

// declares_local_named reports whether the function around `loc` declares a
// parameter or a local named `name`, which V does not resolve for `loc` in
// code that this build leaves out.
fn (mut app App) declares_local_named(loc Location, name string) bool {
	first, last := app.enclosing_fn_lines(loc) or { return false }
	lines := source_code_lines(app.file_text(loc.uri))
	for i in first .. int_min(last + 1, lines.len) {
		text := lines[i]
		mut from := 0
		for {
			at := text.index_after(name, from) or { break }
			from = at + name.len
			if (at > 0 && is_ident_char(text[at - 1]))
				|| (from < text.len && is_ident_char(text[from])) {
				continue
			}
			before := text[..at].trim_space()
			after := text[from..].trim_space()
			// A parameter of its signature, a `:=`, or a variable of a `for`.
			if (i == first && (before.ends_with('(') || before.ends_with(','))
				&& after.len > 0 && is_ident_start(after[0]))
				|| after.starts_with(':=') || (after.starts_with(',') && text[from..].contains(':='))
				|| before.ends_with('for') || before.ends_with('mut')
				|| (before.ends_with(',') && after.starts_with('in ')) {
				return true
			}
		}
	}
	return false
}

// file_text is what the editor holds of the file at `uri`, or what is on disk.
fn (mut app App) file_text(uri string) string {
	return app.open_files[uri] or { os.read_file(uri_to_path(uri)) or { '' } }
}

// line_at is the line of `loc` in what the editor holds of its file.
fn (mut app App) line_at(loc Location) string {
	lines := app.file_text(loc.uri).split_into_lines()
	return if loc.range.start.line >= 0 && loc.range.start.line < lines.len {
		lines[loc.range.start.line]
	} else {
		''
	}
}

// index_doc_symbols returns the declarations that the index holds for `uri`.
fn (mut app App) index_doc_symbols(uri string) []DocumentSymbol {
	if entry := app.symbol_index[uri] {
		return entry.symbols()
	}
	return []DocumentSymbol{}
}

// struct_literal_field returns the field that `word` names when it is the key
// of a struct literal, as `x` in `Point{ x: 1 }`: the field `symbol` of the
// struct the literal builds.
fn (mut app App) struct_literal_field(word Location, symbol string, mut cache map[string]?Location) ?Location {
	content := app.open_files[word.uri] or { os.read_file(uri_to_path(word.uri)) or { return none } }
	lines := content.split_into_lines()
	line := word.range.start.line
	if line < 0 || line >= lines.len {
		return none
	}
	col := app.client_col_to_byte_col(word.uri, line, word.range.start.char)
	if col < 0 || col + symbol.len > lines[line].len {
		return none
	}
	after := lines[line][col + symbol.len..].trim_left(' \t')
	if !after.starts_with(':') || after.starts_with(':=') {
		return none
	}
	// The `{` that opens the literal, and the type right before it.
	starts := line_start_offsets(content)
	// Braces in strings and comments are not the literal's.
	code := code_only(content)
	mut pos := starts[line] + col - 1
	mut depth := 0
	for pos >= 0 {
		c := code[pos]
		if c == `}` {
			depth++
		} else if c == `{` {
			if depth == 0 {
				break
			}
			depth--
		}
		pos--
	}
	mut end := pos
	for end > 0 && code[end - 1] in [` `, `\t`] {
		end--
	}
	if end > 0 && code[end - 1] == `]` {
		// The arguments of a generic struct, `Box[int]{`.
		mut brackets := 0
		for end > 0 {
			end--
			if code[end] == `]` {
				brackets++
			} else if code[end] == `[` {
				brackets--
				if brackets == 0 {
					break
				}
			}
		}
	}
	mut begin := end
	for begin > 0 && (code[begin - 1].is_alnum() || code[begin - 1] == `_`) {
		begin--
	}
	if pos < 0 || begin >= end || !code[begin].is_capital() {
		return none
	}
	mut type_line := line
	for type_line > 0 && starts[type_line] > begin {
		type_line--
	}
	type_col := byte_to_encoded_col(lines[type_line], begin - starts[type_line], app.position_encoding)
	type_word := Location{
		uri:   word.uri
		range: LSPRange{ start: Position{ line: type_line, char: type_col } }
	}
	struct_decl := app.resolve_symbol_anchor_cached(word.uri, type_line, type_col, mut cache) or {
		// A unique module type can still be identified in an inactive branch.
		app.module_type_declaration(type_word, code[begin..end]) or { return none }
	}
	for s in app.index_doc_symbols(struct_decl.uri) {
		if !same_anchor_location(Location{ uri: struct_decl.uri, range: s.selection_range }, struct_decl) {
			continue
		}
		for child in s.children {
			if child.name == symbol {
				return Location{
					uri:   struct_decl.uri
					range: child.selection_range
				}
			}
		}
	}
	return none
}

// word_location returns where the identifier at `line`, `ch` of `uri` starts and ends.
fn (app &App) word_location(uri string, line int, ch int) ?Location {
	content := app.open_files[uri] or { os.read_file(uri_to_path(uri)) or { return none } }
	lines := content.split_into_lines()
	if line < 0 || line >= lines.len {
		return none
	}
	if ch < 0 {
		return none
	}
	start, end := find_word_bounds_at_col(lines[line], ch, app.position_encoding)
	if start < 0 || end <= start {
		return none
	}
	return Location{
		uri:   uri
		range: LSPRange{
			start: Position{
				line: line
				char: start
			}
			end:   Position{
				line: line
				char: end
			}
		}
	}
}

// identifier_at returns the identifier that starts at `loc`. The compiler can
// report a column one unit before it.
fn (app &App) identifier_at(loc Location) string {
	for delta in [0, 1] {
		if word := app.word_location(loc.uri, loc.range.start.line, loc.range.start.char + delta) {
			content := app.open_files[loc.uri] or {
				os.read_file(uri_to_path(loc.uri)) or { return '' }
			}
			lines := content.split_into_lines()
			return substr_by_char_bounds(lines[word.range.start.line], word.range.start.char,
				word.range.end.char, app.position_encoding)
		}
	}
	return ''
}
