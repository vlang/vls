module main

import os

fn test_outline_pool_drains_partial_batch_and_skips_changed_files() {
	root := make_unique_temp_path('vls_batch', '/project')
	os.mkdir_all(root) or { panic(err) }
	defer { os.rmdir_all(root) or {} }
	path := os.join_path(root, 'file.v')
	content := 'module sample\npub fn example() {}\n'
	os.write_file(path, content) or { panic(err) }
	empty := os.join_path(root, 'empty.v')
	os.write_file(empty, '') or { panic(err) }
	assert source_index_read_exact(empty, 0)? == ''

	mut pool := OutlinePool{}
	mut result := IndexRefreshResult{}
	mut entries := map[string]IndexEntry{}
	pool.start(2, .utf16)
	count := 6 * outline_batch_size
	for i in 0 .. count {
		pool.pending << OutlineInput{i.str(), path, u64(content.len)}
		if pool.pending.len == outline_batch_size {
			pool.submit(mut result, mut entries)
		}
	}
	pool.pending << OutlineInput{'grew', path, u64(content.len - 1)}
	pool.pending << OutlineInput{'shrank', path, u64(content.len + 1)}
	pool.pending << OutlineInput{'gone', path + '.missing', 0}
	pool.finish(mut result, mut entries)
	assert pool.in_flight == 0
	assert result.reindexed == count
	assert entries.len == count
	assert result.skipped == ['grew', 'shrank', 'gone']
	for i in 0 .. count {
		entry := entries[i.str()] or { panic('missing entry ${i}') }
		assert entry.fingerprint == content.hash()
		assert entry.symbols()[0].name == 'example'
	}
}

fn test_outline_header_masks_braces_and_preserves_multiline_signatures() {
	for header in ['pub fn run[T](v T) T', 'fn run(/* { */ arg int)', "fn run(arg string /* '}' */)"] {
		content := '\t' + header + ' { return }   \n'
		assert source_declaration_at_line(content, content.split_into_lines(), 0) == header
	}
	multi := 'fn run(\n x int,\n y int\n) int { return x + y }'
	assert source_declaration_at_line(multi, multi.split_into_lines(), 0) == 'fn run(\nx int,\ny int\n) int'
}
