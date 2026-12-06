// Copyright (c) 2025 Alexander Medvednikov. All rights reserved.
// Use of this source code is governed by a GPL license that can be found in the LICENSE file.
module main

// Stage 2a: file facts. These are today's line-based binding and scope
// collectors; phase 2 replaces them with a FileFacts scope tree.

// collect_goto_label_names returns the set of identifiers that appear as the
// target of a `goto <name>` in `lines`. A statement label `name:` is only ever
// declared for a `goto` that targets it, so matching a `name:` key against this
// set reliably tells a goto label apart from a struct-literal field key.
fn collect_goto_label_names(lines []string) map[string]bool {
	mut names := map[string]bool{}
	for line in lines {
		mut i := 0
		for i < line.len {
			if i + 4 <= line.len && line[i..i + 4] == 'goto'
				&& (i == 0 || !is_ident_char(line[i - 1])) {
				// Skip whitespace between `goto` and its target label.
				mut j := i + 4
				for j < line.len && (line[j] == ` ` || line[j] == `\t`) {
					j++
				}
				if j < line.len && is_ident_start(line[j]) {
					mut k := j
					for k < line.len && is_ident_char(line[k]) {
						k++
					}
					names[line[j..k]] = true
					i = k
					continue
				}
			}
			i++
		}
	}
	return names
}

// collect_bindings_and_scopes walks `lines` and returns binding-key maps —
// (scope 0) in `constant`, mutable bindings (`mut :=' locals, `mut` parameters and struct
// fields under a `mut:` section) in `mutable`, ordinary `parameter` bindings, and the
// `receiver_parameter` bindings — together with the per-line function scope. It is a
// line-based heuristic, not a full parser.
fn collect_bindings_and_scopes(lines []string) (map[string]bool, map[string]bool, map[string]bool, map[string]bool, []int) {
	mut constant := map[string]bool{}
	mut mutable := map[string]bool{}
	mut parameter := map[string]bool{}
	mut receiver_parameter := map[string]bool{}
	mut line_scopes := []int{cap: lines.len}
	mut in_const_block := false
	mut variable_scope := 0
	mut next_scope := 1
	mut brace_depth := 0
	mut function_base_depth := 0
	mut function_body_started := false
	mut struct_scan := StructScanState{}
	for raw_line in lines {
		line := raw_line.all_before('//').trim_space()
		stripped := if line.starts_with('pub ') { line[4..] } else { line }
		if stripped.starts_with('fn ') {
			variable_scope = next_scope
			next_scope++
			function_base_depth = brace_depth
			function_body_started = false
		}
		line_scopes << variable_scope
		if line == '' {
			continue
		}
		if line == 'const (' {
			in_const_block = true
			continue
		}
		if in_const_block {
			if line == ')' {
				in_const_block = false
				continue
			}
			if eq := line.index('=') {
				// consts are only legal at module level, so their scope is always 0.
				record_binding(line[..eq].trim_space(), 0, mut constant)
			}
			continue
		}
		if line.starts_with('const ') {
			if eq := line.index('=') {
				record_binding(line[6..eq].trim_space(), 0, mut constant)
			}
		}
		if assign := line.index(' := ') {
			lhs := line[..assign].trim_space()
			// Only `mut` bindings are tracked for the mutable modifier; immutable
			// `:=` locals get no modifier.
			if lhs.starts_with('mut ') {
				names := lhs[4..]
				for name in names.split(',') {
					fields := name.fields()
					if fields.len > 0 {
						record_binding(fields.last(), variable_scope, mut mutable)
					}
				}
			}
		}
		collect_parameter_and_receiver_bindings(line, variable_scope, mut mutable, mut parameter,
			mut receiver_parameter)
		collect_for_loop_mut_bindings(line, variable_scope, mut mutable)
		collect_if_mut_bindings(line, variable_scope, mut mutable)
		collect_struct_mut_fields(line, mut struct_scan, mut mutable)
		if variable_scope != 0 {
			if line.contains('{') {
				function_body_started = true
			}
			brace_depth += line.count('{') - line.count('}')
			if function_body_started && brace_depth <= function_base_depth {
				variable_scope = 0
				function_body_started = false
			}
		} else {
			brace_depth += line.count('{') - line.count('}')
		}
	}
	return constant, mutable, parameter, receiver_parameter, line_scopes
}

// StructScanState carries the line-scan state for recognising struct fields under a
// `mut:` section. Kept as a struct so it can be passed by `mut`.
struct StructScanState {
mut:
	in_mut_section      bool
	struct_depth        int
	struct_body_started bool
}

// collect_struct_mut_fields tracks the parser flags needed to recognise fields under a
// `mut:` section and records each so-declared field (scope 0) in `mutable`.
fn collect_struct_mut_fields(line string, mut s StructScanState, mut mutable map[string]bool) {
	stripped := if line.starts_with('pub ') { line[4..] } else { line }
	if stripped.starts_with('struct ') {
		s.in_mut_section = false
		s.struct_depth = 0
		s.struct_body_started = false
		// A struct header may already open its body on the same line.
		if line.contains('{') {
			s.struct_body_started = true
			s.struct_depth = 1
		}
		return
	}
	if s.struct_depth == 0 && !s.struct_body_started {
		return
	}
	if line == 'mut:' {
		s.in_mut_section = true
		return
	}
	if line == 'pub mut:' || line == 'pub:' {
		s.in_mut_section = line == 'pub mut:'
		return
	}
	if s.in_mut_section {
		// Fields in a `mut:` section are declared as `name Type` (no colon). Skip
		// blank/brace keys, and skip the `mut:` markers already returned above.
		line_fields := line.fields()
		if line_fields.len > 0 {
			name := line_fields[0]
			// The opening line of a nested struct (or the struct's own closing brace
			// overlay) is not a field of the enclosing one, so only record plain names.
			if name != 'mut' && name != 'struct' && name != '{' && name != '}' {
				record_binding(name, 0, mut mutable)
			}
		}
	}
	s.struct_depth += line.count('{') - line.count('}')
	if s.struct_body_started && s.struct_depth <= 0 {
		s.in_mut_section = false
		s.struct_body_started = false
	}
}

// collect_parameter_and_receiver_bindings scans a `fn` / `pub fn` declaration line and
// records each parameter name in `parameter` and the method's receiver (the first paren
// group, when the line is a method) in `receiver_parameter`. `mut`-declared names are
// also recorded in `mutable`.
fn collect_parameter_and_receiver_bindings(line string, variable_scope int, mut mutable map[string]bool,
	mut parameter map[string]bool, mut receiver_parameter map[string]bool) {
	stripped := if line.starts_with('pub fn ') {
		line[7..]
	} else if line.starts_with('fn ') {
		line[3..]
	} else {
		return
	}
	mut search_start := 0
	mut group_idx := 0
	for search_start < stripped.len {
		open_offset := stripped[search_start..].index('(') or { return }
		open := search_start + open_offset
		close_offset := stripped[open + 1..].index(')') or { return }
		close := open + 1 + close_offset
		// A method's first paren group is the receiver when a method-name token followed
		// by another `(` appears after it.
		is_receiver := group_idx == 0 && is_method_receiver_group(stripped, close)
		for raw_parameter in split_top_level_commas(stripped[open + 1..close]) {
			parts := raw_parameter.trim_space().fields()
			if parts.len < 2 {
				continue
			}
			// The name is the word after an optional `mut` / `shared` prefix, else words[0].
			is_mut := parts[0] == 'mut'
			name := if is_mut && parts.len > 1 { parts[1] } else { parts[0] }
			if is_receiver {
				record_binding(name, variable_scope, mut receiver_parameter)
			} else {
				record_binding(name, variable_scope, mut parameter)
			}
			// Only `mut` bindings are tracked for the mutable modifier.
			if is_mut && 1 < parts.len - 1 {
				record_binding(name, variable_scope, mut mutable)
			}
		}
		search_start = close + 1
		group_idx++
	}
}

fn variable_binding_key(variable_scope int, name string) string {
	return '${variable_scope}:${name}'
}

// collect_for_loop_mut_bindings recognises a `for ... in ...` loop whose element
// binding is declared mutable (`for mut x in arr`, `for _, mut x in arr`,
// `for i, mut x in arr`) and records the loop variable in `mutable`.
fn collect_for_loop_mut_bindings(line string, variable_scope int, mut mutable map[string]bool) {
	stripped := if line.starts_with('for ') { line[3..] } else { return }
	in_pos := stripped.index(' in ') or { return }
	head := stripped[..in_pos].trim_space()
	head_words := head.fields()
	for i, w in head_words {
		if w == 'mut' && i + 1 < head_words.len {
			record_binding(head_words[i + 1], variable_scope, mut mutable)
		}
	}
}

// collect_if_mut_bindings recognises an if-guard with a mutable short declaration
// (`if mut x := expr`, `if a, mut b := expr`, and the `else if` forms), and records the
// mutable binding(s) in `mutable`.
fn collect_if_mut_bindings(line string, variable_scope int, mut mutable map[string]bool) {
	if !line.starts_with('if ') && !line.starts_with('else if ') {
		return
	}
	eq := line.index(' := ') or { return }
	prefix := if line.starts_with('else if ') { 8 } else { 3 }
	lhs := line[prefix..eq].trim_space()
	lhs_words := lhs.fields()
	for i, w in lhs_words {
		if w == 'mut' && i + 1 < lhs_words.len {
			record_binding(lhs_words[i + 1], variable_scope, mut mutable)
		}
	}
}

fn record_binding(name string, variable_scope int, mut bindings map[string]bool) {
	if name == '' || name == '_' {
		return
	}
	bindings[variable_binding_key(variable_scope, name)] = true
}
