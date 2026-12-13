module main

import os
import strings
import time

// Semantic-token characterization corpus.
//
// The refactor of semantic_tokens.v is split into phases, and every phase that
// moves code must prove it did not change a single token. This file provides
// that proof over a corpus of real V sources instead of a handful of fixtures:
//
//   - `test_semantic_token_corpus_invariants` always runs and checks the
//     structural properties every token stream must satisfy.
//   - `test_semantic_token_corpus_snapshot` compares the token stream against
//     an out-of-repository golden file when `SEM_TOK_SNAPSHOT` points at one,
//     and writes it when `SEM_TOK_SNAPSHOT_OUT` points at a path that does not
//     exist yet. With neither variable set it does nothing, so the suite never
//     depends on a file outside the checkout.
//
// `SEM_TOK_SNAPSHOT_SKIP` names files (`;`-separated, relative to the corpus
// root) that are tokenized and invariant-checked but not compared against the
// golden. It exists for one case: a refactor phase that physically moves code
// out of a file necessarily changes that file's own token block, and the file
// being refactored is the code under test rather than a test input. Every
// other corpus file must still match byte for byte.
//
// The golden files live outside the repository on purpose: a snapshot of the
// repository's own sources must not become repository data, or every unrelated
// edit would rewrite it.

// sem_corpus_root is the directory the corpus walks. It can be overridden with
// `SEM_TOK_CORPUS` for a fixture directory outside the checkout.
fn sem_corpus_root() string {
	override := os.getenv('SEM_TOK_CORPUS')
	return if override != '' { override } else { os.getwd() }
}

// sem_corpus_v_files collects every `.v` file under `dir`, sorted, skipping the
// VCS and build-output directories. Sorting keeps the snapshot byte-stable
// across machines and filesystems.
fn sem_corpus_v_files(dir string) []string {
	mut files := []string{}
	sem_collect_v_files(dir, mut files)
	files.sort()
	return files
}

fn sem_collect_v_files(dir string, mut files []string) {
	names := os.ls(dir) or { return }
	for name in names {
		if name == '.git' || name == 'bin' || name == '.vls' {
			continue
		}
		path := os.join_path(dir, name)
		if os.is_dir(path) {
			sem_collect_v_files(path, mut files)
		} else if name.ends_with('.v') {
			files << path
		}
	}
}

// sem_corpus_blocks tokenizes every corpus file into `relative path -> token
// block`, where a token block is one `line start length type mods` row per
// token joined by newlines (empty when the file has no tokens). Offsets are
// bytes, exactly as the tokenizer produces them, so the rendering is
// encoding-neutral.
//
// With `SEM_TOK_PROFILE=1` every file's elapsed milliseconds are printed, so a
// pathological input can be found instead of guessed at.
fn sem_corpus_blocks(files []string, root string) map[string]string {
	prefix := root.replace('\\', '/').trim_right('/') + '/'
	profile := os.getenv('SEM_TOK_PROFILE')
	mut blocks := map[string]string{}
	for path in files {
		content := os.read_file(path) or { continue }
		rel := path.replace('\\', '/').replace(prefix, '')
		sw := time.new_stopwatch()
		if profile != '' {
			mut f0 := os.open_append(profile) or { continue }
			f0.writeln('start\t${content.len}\t${rel}') or {}
			f0.close()
		}
		mut rows := []string{}
		for tok in tokenize_v_source(content) {
			rows << '${tok.line} ${tok.start} ${tok.length} ${tok.type_idx} ${tok.mod_bits}'
		}
		if profile != '' {
			entry := 'done\t${sw.elapsed().milliseconds()}\t${rows.len}\t${rel}'
			println(entry)
			// Append and flush so the data survives a kill: the pathological
			// file is the last one written, and a buffered dump would be lost.
			mut f := os.open_append(profile) or { continue }
			f.writeln(entry) or {}
			f.close()
		}
		blocks[rel] = rows.join('\n')
	}
	return blocks
}

// sem_render_blocks writes the blocks as `FILE <path>` headers in sorted order,
// so the rendering is byte-stable across machines and filesystems.
fn sem_render_blocks(blocks map[string]string) string {
	mut paths := blocks.keys()
	paths.sort()
	mut sb := strings.new_builder(1 << 16)
	for rel in paths {
		sb.writeln('FILE ${rel}')
		block := blocks[rel]
		if block != '' {
			sb.writeln(block)
		}
	}
	return sb.str()
}

// sem_parse_blocks splits a rendered snapshot back into `path -> token block`.
fn sem_parse_blocks(text string) map[string]string {
	mut blocks := map[string]string{}
	mut current := ''
	mut body := []string{}
	for line in text.split_into_lines() {
		if line.starts_with('FILE ') {
			if current != '' {
				blocks[current] = body.join('\n')
			}
			current = line[5..]
			body = []string{}
		} else if current != '' && line != '' {
			body << line
		}
	}
	if current != '' {
		blocks[current] = body.join('\n')
	}
	return blocks
}

// sem_token_stream_invariant returns an empty string when `tokens` satisfies
// every structural invariant of a semantic token stream, or a description of
// the first violation otherwise.
fn sem_token_stream_invariant(content string, tokens []SemToken) string {
	lines := content.split_into_lines()
	// Hoisted out of the token loop: allocating the legend per token would cost
	// more than the tokenization itself on a large corpus.
	type_count := semantic_token_types().len
	allowed_mods := sem_mod_constant | sem_mod_mutable | sem_mod_default_library | sem_mod_declaration |
		sem_mod_synthetic
	mut prev_line := -1
	mut prev_end := -1
	for tok in tokens {
		if tok.line < 0 || tok.line >= lines.len {
			return 'line ${tok.line} outside 0..${lines.len - 1}'
		}
		if tok.length <= 0 {
			return 'line ${tok.line} col ${tok.start} has non-positive length ${tok.length}'
		}
		if tok.start < 0 || tok.start + tok.length > lines[tok.line].len {
			return 'line ${tok.line} span ${tok.start}+${tok.length} outside line of ${lines[tok.line].len}'
		}
		if tok.line == prev_line && tok.start < prev_end {
			return 'line ${tok.line} span ${tok.start}+${tok.length} overlaps the previous token ending at ${prev_end}'
		}
		if tok.line < prev_line {
			return 'line ${tok.line} appears after line ${prev_line}: tokens are not sorted'
		}
		if tok.type_idx < 0 || tok.type_idx >= type_count {
			return 'line ${tok.line} col ${tok.start} has unknown type index ${tok.type_idx}'
		}
		// Only advertised modifier bits may ever be set. `declaration` joins the
		// mask as soon as the refactor starts emitting it.
		if tok.mod_bits & ~allowed_mods != 0 {
			return 'line ${tok.line} col ${tok.start} has unexpected modifier bits ${tok.mod_bits}'
		}
		prev_line = tok.line
		prev_end = tok.start + tok.length
	}
	return ''
}

// sem_snapshot_skip reads the `;`-separated corpus-relative paths excluded from
// the golden comparison. An empty value means nothing is skipped.
fn sem_snapshot_skip() map[string]bool {
	mut skipped := map[string]bool{}
	for entry in os.getenv('SEM_TOK_SNAPSHOT_SKIP').split(';') {
		name := entry.trim_space().replace('\\', '/')
		if name != '' {
			skipped[name] = true
		}
	}
	return skipped
}

// test_semantic_token_corpus_invariants runs the tokenizer over the corpus and
// asserts the invariants of the resulting streams. It needs no golden file, so
// it is a permanent regression net for every refactor phase.
fn test_semantic_token_corpus_invariants() {
	if os.getenv('SEM_TOK_PROFILE') != '' {
		// Profiling runs the snapshot pass alone so its per-file timings are
		// the only thing measured.
		return
	}
	files := sem_corpus_v_files(sem_corpus_root())
	if files.len == 0 {
		// Not running from a source checkout; nothing to characterize.
		return
	}
	mut checked := 0
	for path in files {
		content := os.read_file(path) or { continue }
		problem := sem_token_stream_invariant(content, tokenize_v_source(content))
		assert problem == '', '${path.replace('\\', '/')}: ${problem}'
		checked++
	}
	assert checked > 0
}

// test_semantic_token_corpus_snapshot compares the corpus token stream with an
// out-of-repository golden file, or creates that file when the output variable
// names a path that does not exist yet. Without either variable the test is a
// no-op, so the normal suite stays self-contained.
//
// Only files recorded in the golden are compared. A file added to the corpus
// after the snapshot was taken cannot make the test fail: a refactor that adds
// source files is normal, and the snapshot exists to prove that files which
// already existed kept their exact tokens. A file that disappears is an error,
// because then the golden can no longer say what it covered.
fn test_semantic_token_corpus_snapshot() {
	out_path := os.getenv('SEM_TOK_SNAPSHOT_OUT')
	golden_path := os.getenv('SEM_TOK_SNAPSHOT')
	if out_path == '' && golden_path == '' && os.getenv('SEM_TOK_PROFILE') == '' {
		return
	}
	root := sem_corpus_root()
	files := sem_corpus_v_files(root)
	assert files.len > 0, 'no .v files found under ${root}'
	actual := sem_corpus_blocks(files, root)
	if os.getenv('SEM_TOK_PROFILE') != '' {
		// Profiling only needs the per-file timings the pass just recorded.
		return
	}
	if out_path != '' && !os.exists(out_path) {
		os.write_file(out_path, sem_render_blocks(actual)) or {
			assert false, 'cannot write ${out_path}: ${err.msg()}'
		}
		return
	}
	path := if golden_path != '' { golden_path } else { out_path }
	expected := sem_parse_blocks(os.read_file(path) or {
		assert false, 'cannot read golden ${path}: ${err.msg()}'
	})
	assert expected.len > 0, 'golden ${path} records no files'
	skipped := sem_snapshot_skip()
	mut missing := []string{}
	mut changed := []string{}
	for rel, want in expected {
		if rel in skipped {
			continue
		}
		got := actual[rel] or {
			missing << rel
			continue
		}
		if got != want {
			changed << rel
		}
	}
	assert missing.len == 0, 'corpus files vanished from the golden: ${missing}'
	if changed.len > 0 {
		mut detail := []string{}
		for rel in changed {
			detail << sem_first_block_difference(expected[rel], actual[rel], rel)
		}
		assert false, '${changed.len} corpus file(s) changed token output: ${detail.join('; ')}'
	}
}

// sem_first_block_difference describes the first differing token row of two
// token blocks, so a failure names one token instead of dumping megabytes.
fn sem_first_block_difference(want string, got string, rel string) string {
	want_lines := want.split_into_lines()
	got_lines := got.split_into_lines()
	for i, want_line in want_lines {
		if i >= got_lines.len {
			return '${rel}: lost token row ${i} `${want_line}`'
		}
		if want_line != got_lines[i] {
			return '${rel}: row ${i} golden `${want_line}` vs actual `${got_lines[i]}`'
		}
	}
	return '${rel}: gained ${got_lines.len - want_lines.len} token row(s)'
}
