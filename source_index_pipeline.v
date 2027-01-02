// Copyright (c) 2026 Alexander Medvednikov. All rights reserved.
// Use of this source code is governed by a GPL license that can be found in the LICENSE file.
module main

import crypto.sha256
import os

// Parser tasks own immutable source snapshots. Only the coordinator reads App
// state or publishes entries; workers return values through bounded channels.
struct SourceIndexParseTask {
	uri             string
	path            string
	root            string
	content         string
	encoding        PositionEncoding
	cache_directory string
	parser_version  string
}

struct SourceIndexParseResult {
	uri       string
	record    SourceIndexDiskCache
	cache_hit bool
}

struct SourceIndexSourceState {
	path string
	hash string
	size int
}

struct SourceIndexParsePool {
	tasks   chan SourceIndexParseTask
	results chan SourceIndexParseResult
	workers []thread
}

fn new_source_index_parse_pool(count int, parser fn (SourceIndexParseTask) SourceIndexParseResult) SourceIndexParsePool {
	workers_count := int_min(8, int_max(1, count))
	tasks := chan SourceIndexParseTask{cap: workers_count}
	results := chan SourceIndexParseResult{cap: workers_count}
	mut workers := []thread{cap: workers_count}
	for _ in 0 .. workers_count {
		workers << spawn source_index_parse_worker(tasks, results, parser)
	}
	return SourceIndexParsePool{ tasks: tasks, results: results, workers: workers }
}

fn source_index_parse_worker(tasks chan SourceIndexParseTask, results chan SourceIndexParseResult, parser fn (SourceIndexParseTask) SourceIndexParseResult) {
	for {
		task := <-tasks or { return }
		results <- parser(task)
	}
}

fn (pool SourceIndexParsePool) close() {
	pool.tasks.close()
	pool.workers.wait()
	pool.results.close()
}

fn source_index_parse(task SourceIndexParseTask) SourceIndexParseResult {
	fingerprint := task.content.hash()
	expected := source_index_cache_record(task.root, task.path, task.content, task.encoding,
		IndexEntry{ fingerprint: fingerprint }, task.parser_version)
	if entry := source_index_cache_load(task.cache_directory, expected) {
		return SourceIndexParseResult{ uri: task.uri, record: SourceIndexDiskCache{ ...expected, entry: entry }, cache_hit: true }
	}
	entry := build_index_entry(task.content, task.encoding, fingerprint)
	return SourceIndexParseResult{ uri: task.uri, record: SourceIndexDiskCache{ ...expected, entry: entry } }
}

fn source_index_parse_into(task SourceIndexParseTask, mut stats PerfCacheStats) SourceIndexParseResult {
	fingerprint := task.content.hash()
	expected := source_index_cache_record(task.root, task.path, task.content, task.encoding,
		IndexEntry{ fingerprint: fingerprint }, task.parser_version)
	if entry := source_index_cache_load_tracked(task.cache_directory, expected, mut stats) {
		return SourceIndexParseResult{ uri: task.uri, record: SourceIndexDiskCache{ ...expected, entry: entry }, cache_hit: true }
	}
	entry := build_index_entry(task.content, task.encoding, fingerprint)
	return SourceIndexParseResult{ uri: task.uri, record: SourceIndexDiskCache{ ...expected, entry: entry } }
}

fn source_index_state(record SourceIndexDiskCache) SourceIndexSourceState {
	return SourceIndexSourceState{ path: record.source_path, hash: record.source_hash, size: record.source_size }
}

fn source_index_state_is_current(state SourceIndexSourceState) bool {
	content := source_index_read_bounded(state.path, index_max_file_bytes) or { return false }
	return content.len == state.size && sha256.hexhash(content) == state.hash
}

// A batch contains at most one task per worker. Draining the whole batch before
// submitting another bounds both queued source bytes and completed entries.
fn source_index_finish_batch(pool SourceIndexParsePool, tasks []SourceIndexParseTask, mut result IndexRefreshResult, mut writer SourceIndexCacheWriter) {
	for task in tasks { pool.tasks <- task }
	for _ in 0 .. tasks.len {
		parsed := <-pool.results or { return }
		result.entries[parsed.uri] = parsed.record.entry.as_outline()
		result.source_states[parsed.uri] = source_index_state(parsed.record)
		if parsed.cache_hit {
			result.cache_hits++
		} else {
			result.reindexed++
			writer.store(parsed.record)
		}
	}
}

fn run_source_index_pipeline(job IndexRefreshJob, files []string, mut result IndexRefreshResult) {
	workers := int_min(8, int_max(1, job.parse_workers))
	pool := new_source_index_parse_pool(workers, source_index_parse)
	defer { pool.close() }
	mut writer := source_index_cache_writer(job.cache_directory)
	defer { writer.close() }
	result.parse_workers = workers
	mut pending := []SourceIndexParseTask{cap: workers}
	mut roots := map[string]string{}
	mut bytes_seen := u64(0)
	for path in files {
		uri := index_uri_for_path(path, job.open_uris_by_path)
		if uri in job.open_uris { continue }
		if path_is_under_removed_root(path, job.workspace_roots, job.removed_roots) || !os.is_file(path) {
			result.deletions << uri
			continue
		}
		size := os.file_size(path)
		if size > index_max_file_bytes {
			result.skipped << uri
			continue
		}
		if size > job.byte_budget - bytes_seen {
			result.skipped << uri
			result.incomplete = true
			continue
		}
		bytes_seen += size
		content := source_index_read_bounded(path, index_max_file_bytes) or {
			result.skipped << uri
			continue
		}
		if u64(content.len) != size {
			result.skipped << uri
			result.incomplete = true
			continue
		}
		if previous := job.fingerprints[uri] {
			if previous == content.hash() {
				result.skipped_files++
				continue
			}
		}
		if uri !in job.fingerprints && job.indexed_count + result.entries.len + pending.len >= index_max_files {
			result.skipped << uri
			result.incomplete = true
			break
		}
		directory := os.dir(path)
		if directory !in roots { roots[directory] = source_index_root_for(path, job.dir) }
		pending << SourceIndexParseTask{
			uri:             uri
			path:            normalized_index_path(path)
			root:            roots[directory]
			content:         content
			encoding:        job.position_encoding
			cache_directory: job.cache_directory
			parser_version:  job.parser_version
		}
		if pending.len == workers {
			source_index_finish_batch(pool, pending, mut result, mut writer)
			pending.clear()
		}
	}
	if pending.len > 0 { source_index_finish_batch(pool, pending, mut result, mut writer) }
	writer_stats := writer.telemetry()
	result.cache_stores += writer_stats.stores
	result.cache_evictions += writer_stats.evictions
}

// Single-file and shallow-module refreshes can reuse the same persistent cache.
// Open-buffer callers bypass this function before reaching disk-cache code.
fn source_index_cached_disk_entry_into(path string, content string, encoding PositionEncoding, mut stats PerfCacheStats) ?IndexEntry {
	directory := source_index_cache_base_dir()
	parsed := source_index_parse_into(SourceIndexParseTask{
		uri:             path_to_uri(path)
		path:            normalized_index_path(path)
		root:            source_index_root_for(path, '')
		content:         content
		encoding:        encoding
		cache_directory: directory
		parser_version:  source_index_parser_version()
	}, mut stats)
	if !source_index_state_is_current(source_index_state(parsed.record)) { return none }
	if !parsed.cache_hit {
		mut writer := source_index_cache_writer(directory)
		writer.store(parsed.record)
		writer_stats := writer.telemetry()
		stats.stores += writer_stats.stores
		stats.evictions += writer_stats.evictions
		writer.close()
	}
	return parsed.record.entry
}
