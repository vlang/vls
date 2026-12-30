// Copyright (c) 2026 Alexander Medvednikov. All rights reserved.
// Use of this source code is governed by a GPL license that can be found in the LICENSE file.
module main

import crypto.sha256
import json2
import os
import os.filelock
import time

$if !windows {
	#include <sys/file.h>
}

fn C.flock(int, int) int

const source_index_cache_version = 2
const source_index_cache_max_record_bytes = 4 * 1024 * 1024
const source_index_cache_max_files = 4096
const source_index_cache_max_bytes = u64(128 * 1024 * 1024)

struct SourceIndexDiskCache {
	format         string
	version        int
	parser_version string
	root           string
	source_path    string
	encoding       string
	source_hash    string
	source_size    int
	entry          IndexEntry
}

struct SourceIndexCacheFile {
	path     string
	size     u64
	modified i64
}

// One coordinator holds the writer lock. Readers only see immutable records
// published by rename; a busy/unavailable cache never delays source parsing.
struct SourceIndexCacheWriter {
mut:
	directory    string
	lock_file    os.File
	windows_lock filelock.FileLock
	locked       bool
	files        []SourceIndexCacheFile
	bytes        u64
	max_files    int = source_index_cache_max_files
	max_bytes    u64 = source_index_cache_max_bytes
	stores       int
	evictions    int
}

fn source_index_workers() int {
	raw := os.getenv('VLS_INDEX_WORKERS').trim_space()
	if raw == '' || !raw.bytes().all(it.is_digit()) { return 1 }
	digits := raw.trim_left('0')
	if digits.len > 1 { return 8 }
	workers := digits.int()
	return int_min(8, int_max(1, workers))
}

fn source_index_cache_enabled() bool {
	return os.getenv('VLS_INDEX_CACHE_DIR').trim_space() != ''
}

// The namespace is always dedicated and flat. A default location is returned
// for maintenance tools even when disk caching has not been enabled.
fn source_index_cache_base_dir() string {
	configured := os.getenv('VLS_INDEX_CACHE_DIR').trim_space()
	base := if configured != '' { configured } else { os.join_path(os.cache_dir(), 'vls') }
	return os.join_path(os.abs_path(base), 'vls-source-index-v1')
}

fn source_index_parser_version() string {
	executable := os.executable()
	info := os.stat(executable) or { return '${vls_version}/source-index-${source_index_cache_version}' }
	return '${vls_version}/source-index-${source_index_cache_version}/${info.size}/${info.mtime}'
}

fn source_index_root_for(path string, scope string) string {
	project := find_project_root(os.dir(path))
	root := if project != '' {
		project
	} else if scope != '' {
		scope
	} else {
		os.dir(path)
	}
	return normalized_index_path(root)
}

fn source_index_cache_record(root string, path string, content string, encoding PositionEncoding, entry IndexEntry, parser_versions ...string) SourceIndexDiskCache {
	// Production callers pass the immutable job identity. Standalone callers
	// can use the current executable identity without duplicating the envelope.
	parser_version := if parser_versions.len > 0 {
		parser_versions[0]
	} else {
		source_index_parser_version()
	}
	return SourceIndexDiskCache{
		format:         'vls-source-index'
		version:        source_index_cache_version
		parser_version: parser_version
		root:           normalized_index_path(root)
		source_path:    normalized_index_path(path)
		encoding:       position_encoding_string(encoding)
		source_hash:    sha256.hexhash(content)
		source_size:    content.len
		entry:          entry
	}
}

fn source_index_cache_record_path(directory string, record SourceIndexDiskCache) string {
	identity := '${record.version}\x00${record.parser_version}\x00${record.root}\x00${record.source_path}\x00${record.encoding}\x00${record.source_hash}'
	return os.join_path(directory, 'source_${sha256.hexhash(identity)}.json')
}

fn source_index_cache_name(name string) bool {
	if !name.starts_with('source_') || !name.ends_with('.json') || name.len != 76 { return false }
	return name[7..71].bytes().all(it.is_hex_digit())
}

fn source_index_read_bounded(path string, limit u64) ?string {
	info := os.stat(path) or { return none }
	if info.get_filetype() != .regular || info.size < 0 || u64(info.size) > limit { return none }
	return source_index_read_exact(path, info.size)
}

// The coordinator has already checked this size against its byte budget.
// Reject files that grew or shrank between the size check and the read.
fn source_index_read_exact(path string, size u64) ?string {
	mut file := os.open(path) or { return none }
	defer { file.close() }
	bytes := file.read_bytes(int(size) + 1)
	if bytes.len != int(size) { return none }
	return bytes.bytestr()
}

fn source_index_cache_envelope_valid(record SourceIndexDiskCache) bool {
	return record.format == 'vls-source-index' && record.version == source_index_cache_version
		&& record.parser_version != '' && os.is_abs_path(record.root) && os.is_abs_path(record.source_path)
		&& path_is_within(record.source_path, record.root)
		&& record.encoding in ['utf-8', 'utf-16', 'utf-32']
		&& record.source_hash.len == 64 && record.source_hash.bytes().all(it.is_hex_digit())
		&& record.source_size >= 0 && u64(record.source_size) <= index_max_file_bytes
}

fn source_index_cache_file_is_owned(path string) bool {
	if !source_index_cache_name(os.file_name(path)) || os.is_link(path) { return false }
	raw := source_index_read_bounded(path, source_index_cache_max_record_bytes) or { return false }
	record := json2.decode[SourceIndexDiskCache](raw) or { return false }
	return source_index_cache_envelope_valid(record)
		&& os.file_name(source_index_cache_record_path(os.dir(path), record)) == os.file_name(path)
}

fn source_index_cache_load_tracked(directory string, expected SourceIndexDiskCache, mut stats PerfCacheStats) ?IndexEntry {
	if entry := source_index_cache_load(directory, expected) {
		stats.hits++
		return entry
	}
	stats.misses++
	return none
}

fn source_index_cache_load(directory string, expected SourceIndexDiskCache) ?IndexEntry {
	if directory == '' || os.is_link(directory) { return none }
	path := source_index_cache_record_path(directory, expected)
	if os.is_link(path) { return none }
	raw := source_index_read_bounded(path, source_index_cache_max_record_bytes) or { return none }
	record := json2.decode[SourceIndexDiskCache](raw) or { return none }
	if !source_index_cache_envelope_valid(record)
		|| record.version != expected.version || record.parser_version != expected.parser_version
		|| record.root != expected.root || record.source_path != expected.source_path
		|| record.encoding != expected.encoding || record.source_hash != expected.source_hash
		|| record.source_size != expected.source_size || record.entry.fingerprint != expected.entry.fingerprint {
		return none
	}
	return record.entry
}

fn source_index_cache_writer(directory string) SourceIndexCacheWriter {
	mut writer := SourceIndexCacheWriter{ directory: directory }
	if directory == '' || os.is_link(directory) { return writer }
	os.mkdir_all(directory) or { return writer }
	lock_path := os.join_path(directory, '.writer.lock')
	if os.is_link(lock_path) { return writer }
	writer.lock_file = os.open_file(lock_path, 'a', 0o600) or { return writer }
	$if windows {
		writer.lock_file.close()
		writer.windows_lock = filelock.new_file(lock_path)
		writer.locked = writer.windows_lock.try_acquire()
	} $else {
		writer.locked = C.flock(writer.lock_file.fd, C.LOCK_EX | C.LOCK_NB) == 0
		if !writer.locked { writer.lock_file.close() }
	}
	if !writer.locked { return writer }
	entries := os.ls(directory) or {
		writer.close()
		return writer
	}
	if entries.len > source_index_cache_max_files * 2 + 16 {
		writer.close()
		return writer
	}
	for name in entries {
		if !source_index_cache_name(name) { continue }
		path := os.join_path(directory, name)
		if os.is_link(path) { continue }
		info := os.stat(path) or { continue }
		if info.get_filetype() != .regular { continue }
		writer.files << SourceIndexCacheFile{ path: path, size: u64(info.size), modified: info.mtime }
		writer.bytes += u64(info.size)
	}
	writer.files.sort(a.modified < b.modified)
	return writer
}

fn (mut writer SourceIndexCacheWriter) close() {
	if !writer.locked { return }
	$if windows {
		writer.windows_lock.release()
	} $else {
		C.flock(writer.lock_file.fd, C.LOCK_UN)
		writer.lock_file.close()
	}
	writer.locked = false
}

fn (mut writer SourceIndexCacheWriter) store(record SourceIndexDiskCache) bool {
	if !writer.locked || !source_index_cache_envelope_valid(record) { return false }
	path := source_index_cache_record_path(writer.directory, record)
	if os.exists(path) || os.is_link(path) { return source_index_cache_file_is_owned(path) }
	raw := json2.encode(record)
	if raw.len > source_index_cache_max_record_bytes || u64(raw.len) > writer.max_bytes {
		return false
	}
	// Count every matching regular file, but remove only validated VLS records.
	// Unrecognized/corrupt files may consume the budget; they are never deleted.
	for writer.files.len >= writer.max_files || writer.bytes + u64(raw.len) > writer.max_bytes {
		mut removed := false
		for index, candidate in writer.files {
			if !source_index_cache_file_is_owned(candidate.path) { continue }
			os.rm(candidate.path) or { continue }
			writer.bytes -= candidate.size
			writer.files.delete(index)
			writer.evictions++
			removed = true
			break
		}
		if !removed { return false }
	}
	// Content-addressed filenames avoid replacing a valid record. A rename on
	// the same filesystem publishes the complete JSON or leaves the old state.
	temporary := '${path}.tmp_${os.getpid()}_${time.now().unix_nano()}'
	os.write_file(temporary, raw) or { return false }
	defer { os.rm(temporary) or {} }
	os.rename(temporary, path) or { return false }
	writer.files << SourceIndexCacheFile{ path: path, size: u64(raw.len), modified: time.now().unix() }
	writer.bytes += u64(raw.len)
	writer.stores++
	return true
}

fn (writer &SourceIndexCacheWriter) telemetry() PerfCacheStats {
	return PerfCacheStats{
		stores:    writer.stores
		evictions: writer.evictions
	}
}
