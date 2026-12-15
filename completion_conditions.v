// Copyright (c) 2025 Alexander Medvednikov. All rights reserved.
// Use of this source code is governed by a GPL license that can be found in the LICENSE file.
module main

import os
import v.pref

// Bare completions cannot refer to qualified declarations such as C.puts.
// Retain build hints separately so a configuration change needs no reparse.
struct GuardedCompletion {
	label            string
	disabled_on_host bool
}

fn (guard GuardedCompletion) matches(query string, hosted bool) bool {
	if guard.label.contains('.') || (hosted && guard.disabled_on_host) { return false }
	return guard.label == '' || fuzzy_subsequence_matches(query, guard.label)
}

fn (mut app App) default_host_build(uri string) bool {
	return os.getenv('VFLAGS') == '' && os.getenv('VOS') == ''
		&& app.check_defines(uri_to_path(uri)).len == 0
}

// Only exclude simple disjunctions where every term is false. Negations,
// custom defines and compound conditions keep the compiler fallback.
fn disabled_host_branch(line string) bool {
	if !line.starts_with('\$if ') || !line.ends_with('{') { return false }
	for term in line[4..line.len - 1].split('||') {
		name := term.trim_space()
		match name {
			'freestanding', 'syscalls' {}
			'linux', 'windows', 'macos', 'freebsd', 'openbsd', 'netbsd' {
				if pref.os_is_target_of(pref.host_os_name(), name) { return false }
			}
			else { return false }
		}
	}
	return true
}

// Bare completion already includes the unconditional module declarations.
// Consult the compiler if a guarded name could survive the same fuzzy filter.
// A member lookup, unknown name or incomplete index still needs the fallback.
fn (indexed &IndexedCompletionResult) needs_compiler_for_prefix(query string, hosted bool) bool {
	return query == '' || indexed.conditional_labels.len == 0
		|| indexed.conditional_labels.any(it.matches(query, hosted))
		|| !indexed.items.any(fuzzy_subsequence_matches(query, it.label))
}
