// Persistent diagnostics cache: a check is reused whenever the program it
// ran on and the compiler it ran with are unchanged, within the session
// and across restarts. The fingerprint covers file contents (editor
// buffers win over disk), so an identical state never pays for a check
// twice; anything the fingerprint does not cover falls back to a check.
module main

import json2
import os
import time

// diag_disk_cache_version versions the on-disk format. Version 2 stores one
// state per program instead of one entry per file: a 40-file program's
// fingerprints no longer reach the byte cap, which used to make the cache
// silently stop writing entirely. Version 3 fingerprints the code rather
// than the bytes, so an entry written before it can never match again and
// is dropped rather than kept as dead weight.
const diag_disk_cache_version = 3
// diag_disk_cache_max_bytes bounds one program's cache file; a larger state
// is neither loaded nor written.
const diag_disk_cache_max_bytes = 4 * 1024 * 1024
// project_files_ttl_ms is how long a directory listing is reused. A create or
// a delete drops it at once; a change does not, because the content memo
// gates on size, inode and mtime.
const project_files_ttl_ms = 2000

// ContentMemo is a file's content hash with the metadata it was read at.
// Rehashing is skipped while the three move together, which is the common
// case between two edits in a large project.
struct ContentMemo {
	valid bool
	hash  int
	len   int
	inode u64
	size  i64
	mtime i64
}

// FileListEntry is one project's `.v` file list, with the time it was taken.
struct FileListEntry {
	files    []string
	at_ms    i64
	complete bool
	valid    bool
}

// DiskFingerprintMemo is a root's disk fingerprint with the index generation
// and the time it was taken. Any mutation the session knows about (edits,
// saves, watcher events) bumps the generation, so a memo from the same
// generation is current. Only an external edit no watcher reports can slip
// through, and only for disk_fingerprint_ttl_ms, inside the index's own
// refresh interval for unwatched files.
struct DiskFingerprintMemo {
mut:
	fp         string
	at_ms      i64
	generation u64
}

// disk_fingerprint_ttl_ms bounds how long a disk fingerprint is trusted
// without a generation change. It matches project_files_ttl_ms: a create or a
// delete the watchers report bumps the generation at once, so the TTL only
// covers silent external edits.
const disk_fingerprint_ttl_ms = i64(2000)

// compiler_fingerprint identifies the compiler a check ran with: its path,
// size and modification time. A compiler upgrade changes the binary, so
// cached diagnostics never survive one.
fn compiler_fingerprint() string {
	exe := resolve_v_compiler_exe()
	info := os.stat(exe) or { return exe }
	return '${exe}:${info.size}:${info.mtime}'
}

// forget_project_files drops the cached listing of every project, which a
// file appearing or disappearing under a watched directory invalidates.
fn (mut app App) forget_project_files() {
	app.file_list_cache.clear()
}

// forget_project_files_in drops only the cached listings of projects that
// contain `path`. A create/delete under one root cannot change another root's
// listing, and re-walking every project on each watcher event was expensive in
// multi-root workspaces.
fn (mut app App) forget_project_files_in(path string) {
	for root in app.file_list_cache.keys() {
		if path_is_within(path, root) {
			app.file_list_cache.delete(root)
		}
	}
}

// cached_project_files returns the project's `.v` files, walking at most once
// per `project_files_ttl_ms`. The listing is the expensive half of the
// fingerprint on a large tree, and it does not change between two edits.
fn (mut app App) cached_project_files(root string) ([]string, bool) {
	now := time.now().unix_milli()
	if cached := app.file_list_cache[root] {
		if cached.valid && now - cached.at_ms < project_files_ttl_ms {
			return cached.files, cached.complete
		}
	}
	mut files := []string{}
	complete := collect_v_files_bounded(root, project_disk_max_files, mut files)
	files.sort()
	app.file_list_cache[root] = FileListEntry{
		files:    files.clone()
		at_ms:    now
		complete: complete
		valid:    true
	}
	return files, complete
}

// diag_code_sketch returns `content` with its comments blanked and every
// newline one of them held kept in its place. Nothing else is touched, so a
// string's body — and any interpolation inside it — is still code to the
// fingerprint.
//
// Comment bytes become spaces of the same length, so the columns of the code
// around them do not move: lengthening `/*x*/` into `/*longer*/` on a line
// changes the sketch (the spaces grow with it) and forces a fresh check
// instead of reusing column positions the longer comment shifted.
fn diag_code_sketch(content string) string {
	mut out := []u8{cap: content.len}
	mut quote := u8(0)
	mut raw_string := false
	mut line_comment := false
	mut block_comment := 0
	mut i := 0
	for i < content.len {
		c := content[i]
		if line_comment {
			// The line's break is kept: it is the one part of a comment whose
			// position every line below depends on. Every other byte becomes
			// a space, so the columns of the code after the comment do not
			// move when the comment's words change.
			if c == `\n` {
				line_comment = false
				out << c
			} else {
				out << ` `
			}
			i++
			continue
		}
		if block_comment > 0 {
			if c == `*` && i + 1 < content.len && content[i + 1] == `/` {
				block_comment--
				out << ` `
				out << ` `
				i += 2
				continue
			}
			if c == `\n` {
				out << c
			} else {
				out << ` `
			}
			i++
			continue
		}
		if quote != 0 {
			out << c
			if !raw_string && c == `\n` {
				// A V string does not span lines, so an unterminated one ends here.
				quote = 0
			} else if !raw_string && c == `\\` && i + 1 < content.len {
				out << content[i + 1]
				i++
			} else if c == quote {
				quote = 0
			}
			i++
			continue
		}
		if c == `/` && i + 1 < content.len && content[i + 1] == `/` {
			line_comment = true
			out << ` `
			out << ` `
			i += 2
			continue
		}
		if c == `/` && i + 1 < content.len && content[i + 1] == `*` {
			block_comment = 1
			out << ` `
			out << ` `
			i += 2
			continue
		}
		// `r'...'` and `r"..."` are raw: no escape is a literal in one.
		if c == `r` && i + 1 < content.len && (content[i + 1] == `"` || content[i + 1] == `'`)
			&& (i == 0 || !is_ident_char(content[i - 1])) {
			quote = content[i + 1]
			raw_string = true
			out << c
			out << content[i + 1]
			i += 2
			continue
		}
		// A lifetime's apostrophe is not a string quote; treating it as one
		// would hide a trailing comment from the fingerprint sketch.
		if c == `'` {
			_, life_end := lifetime_at(content, i, previous_nonspace_byte(content, i))
			if life_end > i {
				for k in i .. life_end {
					out << content[k]
				}
				i = life_end
				continue
			}
		}
		if c == `"` || c == `'` || c == 96 {
			quote = c
			raw_string = c == 96
			out << c
			i++
			continue
		}
		out << c
		i++
	}
	return out.bytestr()
}

// diag_content_hash is what the fingerprint hashes, so a file's identity to
// the cache is its code rather than its bytes.
fn diag_content_hash(content string) int {
	return diag_code_sketch(content).hash()
}

// program_content_fingerprint is what the `.v` files under `root` hold:
// their paths and content hashes, with the editor's open buffers winning
// over disk. It shares the walk bounds and exclusions of the workspace
// index; an incomplete walk salts the fingerprint so it never matches.
//
// Three things keep it off the critical path on a large tree: the listing is
// cached, the open buffers are looked up in one map instead of a scan per
// candidate file, and an unchanged file on disk is not re-read — its size,
// inode and mtime gate the hash.
fn (mut app App) program_content_fingerprint(root string) string {
	if root == '' || !os.is_dir(root) {
		return 'noroot:${time.now().unix_nano()}'
	}
	files, mut complete := app.cached_project_files(root)
	mut open_by_path := map[string]string{}
	for uri, content in app.open_files {
		open_by_path[normalize_overlay_path(uri_to_path(uri))] = content
	}
	mut parts := []string{cap: files.len}
	mut bytes_read := u64(0)
	for path in files {
		if open_content := open_by_path[normalize_overlay_path(path)] {
			if u64(open_content.len) > index_max_file_bytes
				|| u64(open_content.len) > project_disk_max_bytes - bytes_read {
				complete = false
				continue
			}
			bytes_read += u64(open_content.len)
			parts << '${path}:${diag_content_hash(open_content)}'
			continue
		}
		key := normalize_overlay_path(path)
		if memo := app.content_memo[key] {
			if memo.valid {
				info := os.stat(path) or {
					app.content_memo.delete(key)
					complete = false
					continue
				}
				if memo.size == info.size && memo.mtime == info.mtime
					&& memo.inode == info.inode {
					if u64(memo.len) > index_max_file_bytes
						|| u64(memo.len) > project_disk_max_bytes - bytes_read {
						complete = false
						continue
					}
					bytes_read += u64(memo.len)
					parts << '${path}:${memo.hash}'
					continue
				}
			}
		}
		content := os.read_file(path) or {
			complete = false
			continue
		}
		if u64(content.len) > index_max_file_bytes
			|| u64(content.len) > project_disk_max_bytes - bytes_read {
			complete = false
			continue
		}
		info := os.stat(path) or {
			complete = false
			continue
		}
		bytes_read += u64(content.len)
		hash := diag_content_hash(content)
		app.content_memo[key] = ContentMemo{
			valid: true
			hash:  hash
			len:   content.len
			inode: info.inode
			size:  info.size
			mtime: info.mtime
		}
		parts << '${path}:${hash}'
	}
	// Open buffers that are not on disk yet (a new unsaved `new.v`) never
	// appear in the walk above, so without this their edits leave the
	// fingerprint unchanged and a check reuses diagnostics for older code.
	// Only in-scope `.v` buffers join the fingerprint, in a stable order.
	mut seen := map[string]bool{}
	for path in files {
		seen[normalize_overlay_path(path)] = true
	}
	mut extra := []string{}
	for open_path, _ in open_by_path {
		if open_path in seen {
			continue
		}
		if !open_path.ends_with('.v') {
			continue
		}
		if !path_is_within(open_path, normalize_overlay_path(root)) {
			continue
		}
		extra << open_path
	}
	extra.sort()
	for open_path in extra {
		open_content := open_by_path[open_path]
		if u64(open_content.len) > index_max_file_bytes
			|| u64(open_content.len) > project_disk_max_bytes - bytes_read {
			complete = false
			continue
		}
		bytes_read += u64(open_content.len)
		parts << '${open_path}:${diag_content_hash(open_content)}'
	}
	if !complete {
		parts << 'incomplete:${time.now().unix_nano()}'
	}
	return parts.join('\n')
}

// vls_cache_dir is the OS-appropriate base for VLS persistent caches:
// `%LOCALAPPDATA%\vls` on Windows, `~/Library/Caches/vls` on macOS, and
// `$XDG_CACHE_HOME/vls` (or `~/.cache/vls`) elsewhere. `os.cache_dir()` alone
// is XDG-based on every platform, so without this the Windows and macOS
// caches land in `~/.cache` instead of their conventional homes.
fn vls_cache_dir() string {
	$if windows {
		local := os.getenv('LOCALAPPDATA').trim_space()
		if local != '' {
			return os.join_path(local, 'vls')
		}
		home := os.home_dir().trim_space()
		if home != '' {
			return os.join_path(home, 'AppData', 'Local', 'vls')
		}
		return os.join_path(os.cache_dir(), 'vls')
	} $else $if macos {
		home := os.home_dir().trim_space()
		if home != '' {
			return os.join_path(home, 'Library', 'Caches', 'vls')
		}
		return os.join_path(os.cache_dir(), 'vls')
	} $else {
		return os.join_path(os.cache_dir(), 'vls')
	}
}

// diag_cache_base_dir holds one cache file per program. Tests point it
// elsewhere with VLS_DIAG_CACHE_DIR.
fn diag_cache_base_dir() string {
	override := os.getenv('VLS_DIAG_CACHE_DIR')
	if override != '' {
		return override
	}
	return os.join_path(vls_cache_dir(), 'check-diag')
}

fn diag_cache_file(program_root string) string {
	return os.join_path(diag_cache_base_dir(), 'prog_${program_root.hash().hex()}.json')
}

// DiagDiskState is one checked state of a program: the fingerprint it was
// checked at, and the errors of each file the check answered for.
struct DiagDiskState {
	fingerprint string
	files       map[string][]JsonError
}

// DiagDiskCache is the on-disk format: a version, the compiler that wrote it,
// and the program's last checked state. One state instead of one entry per
// file keeps the file small, so a 200-file project no longer outgrows the
// byte cap and silently stops being cached.
struct DiagDiskCache {
	version  int
	compiler string
	state    DiagDiskState
}

// load_diag_disk_cache reads the program's stored state; anything unreadable,
// oversized, versioned otherwise, or written by another compiler is dropped.
fn load_diag_disk_cache(program_root string) ?DiagDiskState {
	if program_root == '' {
		return none
	}
	raw := os.read_file(diag_cache_file(program_root)) or { return none }
	if raw.len > diag_disk_cache_max_bytes {
		return none
	}
	stored := json2.decode[DiagDiskCache](raw) or { return none }
	if stored.version != diag_disk_cache_version || stored.compiler != compiler_fingerprint() {
		return none
	}
	if stored.state.fingerprint == '' {
		return none
	}
	return stored.state
}

// save_diag_disk_entry records one file result into the program's stored
// state, keeping the files of the same check together and dropping the
// results of a state that has been superseded. Writes are best effort: a
// cache must never fail a check.
fn save_diag_disk_entry(program_root string, path string, entry DiagCacheEntry) {
	if program_root == '' {
		return
	}
	file := diag_cache_file(program_root)
	mut state := load_diag_disk_cache(program_root) or {
		DiagDiskState{
			fingerprint: entry.fingerprint
			files:       map[string][]JsonError{}
		}
	}
	mut state_files := map[string][]JsonError{}
	if state.fingerprint == entry.fingerprint {
		state_files = state.files.clone()
	}
	state_files[path] = entry.errors
	encoded := json2.encode(DiagDiskCache{
		version:  diag_disk_cache_version
		compiler: compiler_fingerprint()
		state:    DiagDiskState{
			fingerprint: entry.fingerprint
			files:       state_files
		}
	})
	if encoded.len > diag_disk_cache_max_bytes {
		return
	}
	os.mkdir_all(os.dir(file)) or { return }
	os.write_file(file, encoded) or {}
}

// ensure_diag_disk_cache merges the program's stored state into the session
// cache once; later lookups hit memory. Only a state matching the
// fingerprint of this check is merged, so a reused answer always describes
// the same bytes.
fn (mut app App) ensure_diag_disk_cache(program_root string, fingerprint string) {
	if program_root == '' || program_root in app.diag_disk_roots {
		return
	}
	app.diag_disk_roots[program_root] = true
	state := load_diag_disk_cache(program_root) or { return }
	if state.fingerprint != fingerprint {
		return
	}
	for path, errors in state.files {
		if path !in app.diag_cache {
			app.diag_cache[path] = DiagCacheEntry{
				fingerprint: state.fingerprint
				errors:      errors
			}
		}
	}
}
