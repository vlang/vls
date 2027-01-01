// Copyright (c) 2025 Alexander Medvednikov. All rights reserved.
// Use of this source code is governed by a GPL license that can be found in the LICENSE file.
module main

import json2
import net
import os
import strconv
import sync
import time
import io

const vls_version = '0.0.3'

// cli_int parses a numeric CLI argument strictly. V's .int() accepts a leading
// number followed by junk, which would silently turn "12x" into a line number.
fn cli_int(arg string) int {
	return strconv.atoi(arg) or { 0 }
}

// cli_app builds a minimal App for single-file CLI commands. It reuses the
// OS temp directory directly so no per-invocation directory is left behind.
fn cli_app(content string, temp_name string) &App {
	_ = temp_name
	mut app := &App{
		text:                  content
		open_files:            map[string]string{}
		temp_dir:              os.temp_dir()
		diagnostics_scheduler: new_diagnostics_scheduler()
		index_refresh:         new_index_refresh_scheduler()
		v3_line_info_enabled:  true
		suppress_lsp_output:   true
	}
	return app
}

fn json_response_result(result ResponseResult) string {
	content := strip_response_sum_type_tags(json2.encode(result, escape_unicode: true))
	if result is string && (result as string) == 'null' {
		return 'null'
	}
	return content
}

// cancel_session_work signals diagnostics first, then joins the line-info
// workers. A line-info query waits on the ProgramCopy mutex that a diagnostics
// check holds across its compiler run, and polls its own cancel flag only after
// acquiring that mutex; the check in turn stops only when its scheduler job goes
// stale. Setting the flag first therefore cannot release the query, and the
// join waits out the compiler timeout. Every teardown uses this one order.
fn (mut app App) cancel_session_work() {
	app.cancel_all_scheduled_diagnostics()
	app.cancel_all_scheduled_models()
	app.stop_vdocindex_sync()
	app.cancel_and_join_line_info_workers()
}

fn (mut app App) stop_standalone_session() {
	app.cancel_session_work()
	app.stop_run_commands()
	app.stop_diagnostics_servers()
	app.stop_v3_queries()
	app.stop_index_refresh()
}

fn (mut app App) completion_result_at(uri string, position Position) CompletionList {
	params := json2.encode(TextDocumentPositionParams{
		text_document: TextDocumentIdentifier{
			uri: uri
		}
		position:      position
	})
	response := app.operation_at_pos(.completion, Request{
		id:     1
		method: 'textDocument/completion'
		params: params
	})
	if response.result is CompletionList {
		return response.result as CompletionList
	}
	return CompletionList{}
}

fn mcp_install_config() string {
	return json2.encode({
		'mcpServers': json2.Any({
			'vls': json2.Any({
				'command': json2.Any('vls')
				'args':    json2.Any([json2.Any('--mcp')])
			})
		})
	})
}

// App represents the context of the server during its lifetime.
@[heap]
pub struct App {
	cur_mod string = 'main'
	exit    bool   = os.args.contains('exit')
mut:
	text                                        string            // Current file content
	open_files                                  map[string]string // Map of file URI to file content
	open_files_versions                         map[string]i64    // Per-URI document version from the client
	temp_dir                                    string            // Temporary directory for multi-file compilation
	workspace_roots                             []string          // Workspace root directories from initialize
	removed_workspace_roots                     []string          // Roots explicitly removed by the client
	capture_output                              bool              // Test hook: capture outbound transport messages instead of writing
	captured_output                             []string          // Test hook buffer for outbound transport messages
	suppress_lsp_output                         bool
	supports_dynamic_watched_files_registration bool // Client supports dynamic workspace watcher registration
	supports_work_done_progress                 bool // Client supports window/workDoneProgress + $/progress
	supports_completion_snippets                bool
	sent_watched_files_registration             bool   // client/registerCapability watcher registration was sent
	watched_files_registration_id               string // Raw id of the watcher registration request, to match its response
	watched_files_active                        bool   // True once the client acknowledged watcher registration (not rejected)
	inlay_hints_enabled                         bool = true // toggled via workspace/didChangeConfiguration
	diagnostics_enabled                         bool = true // toggled via workspace/didChangeConfiguration
	diag_cache                                  map[string]DiagCacheEntry // Per-URI cached diagnostics
	config_store                                &VlsConfigStore = &VlsConfigStore{} // Per-App config (P1: config leak between TCP clients)
	diag_disk_roots                             map[string]bool                // Program roots whose disk cache merged this session
	file_list_cache                             map[string]FileListEntry       // Per-project .v listings, so a fingerprint does not re-walk the tree
	content_memo                                map[string]ContentMemo         // Per-file content hash with the size, inode and mtime it was read at
	disk_fingerprint_memo                       map[string]DiskFingerprintMemo // Per-root disk fingerprint for inlay-hint stamps
	open_files_generation                       int             // Incremented on every workspace file mutation
	project_generations                         map[string]int  // Per-project-dir revision, for scoped cache invalidation
	cancelled_requests                          map[int]bool    // Request ids cancelled via $/cancelRequest
	cancelled_raw_ids                           map[string]bool // String/raw request ids cancelled via $/cancelRequest
	current_request_raw_id                      string          // Raw JSON id of the request being processed (echoed verbatim)
	position_encoding                           PositionEncoding = .utf16 // Negotiated LSP position encoding (default UTF-16)
	v_compiler_exe                              string // Memoized compiler path; the env and PATH it derives from are session-stable
	v_compiler_exe_cached                       bool
	v_dir                                       string // Memoized V home directory (holds vlib)
	v_dir_cached                                bool
	ownership_support_probed                    bool // Whether the `-ownership` probe has run this session
	ownership_supported                         bool // Whether the compiler accepts `-ownership`
	index_dir_uris                              map[string][]string
	index_dir_generation                        u64
	symbol_index                                map[string]IndexEntry        // Persistent per-URI symbol index (see index.v)
	active_source_files                         map[string]ActiveSourceFiles // Saved build-file selection per directory
	indexed_dirs                                map[string]bool              // Project dirs already walked into the index
	indexed_dir_walk_ms                         map[string]i64               // Last walk time per dir, for watcher-less refresh
	ref_occurrences                             map[string]OccEntry          // Per-URI identifier occurrences for references (see index.v)
	index_skipped_uris                          map[string]bool              // Disk files omitted from the bounded index
	index_incomplete_scopes                     map[string]bool              // Index walks that could not finish
	index_walk_budget                           int // Test seam: file ceiling for one project walk, 0 = index_max_files
	index_walk_byte_budget                      u64 // Test seam: total disk bytes indexed per walk, 0 = platform budget
	vlib_fn_cache                               map[string]map[string]string          // Per-vlib-module fn→return-type index (immutable during a session)
	imported_static_fn_signatures               map[string]ImportedStaticFnSignatures // Per-declaring-file fn→return-type memo, fingerprint-keyed (see expression_types.v)
	vlib_doc_cache                              map[string]map[string]string          // Per-vlib-dir symbol→doc index, built once per directory
	vlib_doc_warm_result                        ?chan VlibDocMap                      // Builtin doc index prepared during initialize
	vlib_doc_warm_dir                           string                      // Directory the warm result belongs to
	expression_type_depth                       int                         // Nesting of expression_type, which a binding's declaration re-enters
	line_info_mode                              LineInfoMode                // How the configured `v` reaches the `-line-info` checker (see interop.v)
	line_info_probe_done                        bool                        // A line-info request completed, so later misses may run async
	line_info_unavailable                       bool                        // The configured compiler definitively refused a one-shot editor query
	inlay_hint_cache                            map[string]CachedInlayHints // Per-URI compiler inlay hints, see compiler_inlay_hints
	inlay_fn_cache                              ?&InlayFnCache              // Per-file fn→return-type cache for inlay hints (see handlers.v)
	open_uris_cache                             map[string]string           // open_files_generation-scoped normalized path → uri map
	open_uris_cache_gen                         int = -1 // open_files_generation at which open_uris_cache was built
	tcp_conn                                    ?&net.TcpConn // Non-nil when serving a TCP client
	is_shutdown                                 bool          // True after shutdown request was acknowledged
	exit_was_requested                          bool          // True when the exit notification was received
	received_initialize                         bool          // True after initialize request was processed
	next_request_id                             int = 1 // Counter for server-initiated request ids
	diagnostics_scheduler                       ?&DiagnosticsScheduler  // Production-only async diagnostics
	index_refresh                               ?&IndexRefreshScheduler // Production-only background index refresh (see index.v)
	diagnostics_servers                         &DiagnosticsServerPool = unsafe { nil } // Compilers answering checks from one process (see diagnostics_server.v)
	v3_line_info_enabled                        bool // Whether V3 answers `-line-info` questions first (see v3_line_info.v); off in tests
	v3_one_shot_unsupported                     bool // The V in use has no V3 that answers `-line-info` in a process of its own
	v3_query_servers                            &DiagnosticsServerPool = unsafe { nil } // V3 servers answering `-line-info` questions
	rename_anchors                              map[string]?Location   // Where the names a rename asked about are declared, for the rename that follows
	rename_anchors_generation                   int                    // open_files_generation when rename_anchors were asked
	overlay_dir                                 string                 // When set, the one directory a compilation overlay is rebuilt in
	program_errors                              map[string][]JsonError // Other open files the last check covered, and their errors
	program_dir_checked                         string                 // The program the last check covered, when it covered one
	diagnostics_cancelled                       fn () bool                         = unsafe { nil } // Whether a newer check made the running one useless
	diagnostics_partial                         fn (uri string, found CheckErrors) = unsafe { nil } // Publishes the errors a check found before its end (see DiagnosticsServer.ask)
	run_command_manager                         ?&RunCommandManager    // Async code-lens process lifecycle
	overlay_cache_store                         ?&OverlayCacheStore    // Shared compilation overlay cache (see interop.v)
	line_info_cancel                            ?&CancelFlag           // Set while a line-info compiler run may be cancelled
	line_info_cancels                           map[string]&CancelFlag // In-flight line-info cancels by raw id (loop thread only)
	// The async line-info workers (see interop.v). The session cancels and
	// joins them before it stops the compiler pools and drops the overlays
	// they compile against and answer through.
	line_info_workers              &sync.WaitGroup = sync.new_waitgroup()
	execute_commands_synchronously bool // Test hook for deterministic command assertions
	write_mutex                    &sync.Mutex = sync.new_mutex() // Serializes worker and request-loop writes
	// What the compiler's answer cost, per document and method: below the budget
	// in answer_budget.v the answer is waited for instead of answered twice.
	compiler_answer_ms                  map[string]i64
	completion_imports_scan             ?CompletionImportsScan
	completion_imports_cache            map[string]ImportableModulesCache
	completion_imports_generation       u64
	importable_modules_cache            map[string]ImportableModulesCache // Modules a file can import, per project root (see module_imports.v)
	vlib_modules_cache                  map[string]ImportableModulesCache // The modules of vlib, per vlib folder
	module_imports_cache                map[string]ModuleImports          // The modules each module imports (see module_imports.v)
	builtin_calls_cache                 map[string]map[string]Detail      // V's builtin functions as completion items, per vlib/builtin folder
	index_generation                    u64 // bumps when any indexed file changes
	struct_field_cache                  map[string]CachedStructFields // see struct_declared_fields
	last_compiler_completion            ?CompilerCompletion
	last_workspace_matches              ?WorkspaceMatches
	last_module_scan                    ?ModuleScan
	last_targeted_scan                  ?TargetedScan
	receiver_scans                      []&ReceiverScan
	buffer_index_updates                u64 // index changes confined to open buffers
	module_completions_cache            map[string]ModuleCompletionsCache // merged per-directory module completions
	definition_cache                    map[string]DefinitionCache        // symbol -> declarations, per scope
	format_cache                        map[string]FormatCacheEntry       // formatter answer by source and compiler
	fuzzy_symbols_cache                 FuzzySymbolsCache                 // prepared fuzzy keys per index generation
	fuzzy_uri_cache                     map[string]FuzzyUriSymbols        // per-file prepared keys by content fingerprint
	semantic_token_snapshots            map[string]SemanticTokenSnapshot
	last_token_source                   ?SemanticTokenSource
	semantic_token_sequence             u64
	sem_doc_cache                       map[string]SemDocCache        // per-document semantic-token cache (full pipeline output)
	sem_cache_request_seq               u64                           // LRU recency for the semantic-token cache
	sem_model_scheduler                 ?&SemModelScheduler           // background per-uri document-model warmer (sem_model.v)
	sem_request_path_builds             u64                           // synchronous document-model cold builds on the request path (observability)
	requests_in_flight                  ?&RequestsInFlight            // live LSP request count the bg workers yield to (sem_model.v)
	sem_range_lexed_lines               u64                           // lines lexed+facts+classified by semanticTokens/range (observability)
	sem_resolve_scheduler               ?&SemModelScheduler           // background app-aware resolve ticket (sem_model.v)
	sem_resolved_cache                  map[string]SemResolved        // published app-aware resolve result, keyed by uri (sem_model.v)
	sem_resolve_requests                map[string]SemResolveRequest  // pending app-aware resolve tickets, keyed by uri (sem_model.v)
	expression_type_memo                map[string]ExpressionTypeMemo // per-uri expression_type memo (sem_resolve.v)
	sem_request_path_resolves           u64 // app-aware resolves on the request path (observability)
	member_facts_cache                  map[string]MemberFactsCacheEntry   // per-uri materialized member facts for compact entries (outline.v)
	app_resolve_ctx_cache               map[string]AppResolveCtxCacheEntry // per-uri memoized resolve context, validated by a dependency signature (sem_resolve.v)
	presentation_options                PresentationOptions
	client_name                         string
	supports_show_document              bool
	supports_code_lens_refresh          bool
	reference_picker_choices            map[string]map[string]Location
	supports_workspace_configuration    bool
	configuration_request_id            string
	configuration_dirty                 bool
	did_request_workspace_configuration bool
	vdoc_index                          &VDocIndexCache = &VDocIndexCache{}
	source_index_cache_stats            PerfCacheStats
}

// Active files with full entries also need a searchable outline.
struct FuzzyUriSymbols {
	fingerprint int
	outline     FileOutline
}

// Keep only the stable traversal order across workspace queries.
struct FuzzySymbolsCache {
	generation u64
	uris       []string
}

// FormatCacheEntry is a formatter answer for one source/compiler pair.
struct FormatCacheEntry {
	compiler  string
	input     string
	formatted string
}

// DefinitionCandidate is one declaration a definition lookup may select.
struct DefinitionCandidate {
	uri string
	sym DocumentSymbol
}

// DefinitionCache is a per-scope symbol lookup, rebuilt when the index changes.
struct DefinitionCache {
	open_uris  []string
	generation u64
	by_symbol  map[string][]DefinitionCandidate
}

// ModuleCompletionsCache is one directory's merged completion list, valid
// while the index generation that built it has not changed.
struct ModuleCompletionsCache {
	generation u64
	result     IndexedModuleCompletionResult
}

struct JsonError {
	path            string
	message         string
	line_nr         int
	col             int
	len             int
	level           string // 'error', 'warning', 'notice', or '' — populated by the V compiler
	error_code      string // stable agent diagnostic code, when available
	doc_url         string // documentation link, when available
	context_snippet string
	explanation     string
	suggested_fix   string
}

struct JsonVarAC {
	details []Detail
}

// DiagCacheEntry stores a cached diagnostic result for one file. The
// fingerprint covers the program's contents and the compiler (see
// diag_cache.v): only an identical state reuses the errors.
struct DiagCacheEntry {
	fingerprint     string
	errors          []JsonError
	published_items ?[]LSPDiagnostic // exact last push; only set in scheduler's shared cache
}

// Keep runtime-derived settings behind functions. Function-call module constants can crash V3's
// parallel constant precomputation while compiling VLS.
// find_v_dir resolves the V home directory, meaning the directory that holds `vlib`.
fn find_v_dir() string {
	return find_v_dir_from_exe(resolve_v_compiler_exe())
}

// v_compiler_exe returns the session's compiler path, resolved once. The
// environment and PATH it derives from do not change mid-session, while the
// uncached form searches PATH and stats wrappers on every call.
fn (mut app App) v_compiler_exe() string {
	if app.v_compiler_exe_cached {
		return app.v_compiler_exe
	}
	app.v_compiler_exe = resolve_v_compiler_exe()
	app.v_compiler_exe_cached = true
	return app.v_compiler_exe
}

// v_dir returns the session's V home directory, resolved once. Request paths
// call it dozens of times per completion and hover; the uncached form walks
// up from the compiler executable on every call.
fn (mut app App) v_dir() string {
	if app.v_dir_cached {
		return app.v_dir
	}
	app.v_dir = find_v_dir_from_exe(app.v_compiler_exe())
	app.v_dir_cached = true
	return app.v_dir
}

// find_v_dir_from_exe locates the directory holding `vlib` for a given compiler
// executable. Trusting the executable's own directory is not enough: V's Windows
// launcher is a `.bat` wrapper in `.bin/` that forwards to the real `v.exe` one
// level up, so the executable's directory has no `vlib` at all. Every vlib lookup
// then silently resolves to nothing, which empties import completions and breaks
// hover and go-to-definition for vlib symbols. Walk up until a directory that
// actually contains `vlib` is found, so both layouts work.
fn find_v_dir_from_exe(v_exe string) string {
	if v_exe == 'v' || !os.is_file(v_exe) {
		return ''
	}
	mut dir := os.parent_dir(os.real_path(v_exe))
	// A V checkout nests vlib directly under its root, so the root is at or above
	// the executable. The bound stops a pathological layout from walking to the
	// filesystem root one component at a time.
	for _ in 0 .. 8 {
		if os.is_dir(os.join_path(dir, 'vlib')) {
			return dir
		}
		parent := os.parent_dir(dir)
		// Only absolute ancestors are safe to search. In particular, a Windows
		// drive-relative path would search that drive's current directory instead.
		if parent == dir || !os.is_abs_path(parent) {
			break
		}
		dir = parent
	}
	return ''
}

// logging_enabled gates all diagnostic logging. Logging is OFF by default:
// the old behavior wrote every received/sent JSON payload (which can contain
// full source text and secrets) to stderr AND re-opened/appended/closed a
// shared unrotated file on every one of the ~160 call sites (P1-13). Set the
// VLS_LOG environment variable to any non-empty value to enable logging to
// ${TMPDIR}/vls_out.txt for debugging.
fn logging_is_enabled() bool {
	return os.getenv('VLS_LOG') != ''
}

fn current_log_file_path() string {
	return os.join_path(os.temp_dir(), 'vls_out.txt')
}

fn log(s string) {
	if !logging_is_enabled() {
		return
	}
	eprintln(s)
	mut output := os.open_append(current_log_file_path()) or { return }
	output.writeln(s) or {
		output.close()
		return
	}
	output.close()
}

// StdinBufferedReader reads standard input through its raw descriptor so streaming
// clients are not blocked by the full-buffer behaviour of C fread. It deliberately
// stays concrete instead of passing through io.Reader: optimized musl builds can
// omit the custom interface dispatch entry and panic before the first LSP message.
struct StdinBufferedReader {
	fd int
mut:
	buf           []u8
	offset        int
	len           int
	end_of_stream bool
}

fn (mut reader StdinBufferedReader) fill_buffer() !bool {
	if reader.end_of_stream {
		return false
	}
	data, bytes_read := os.fd_read(reader.fd, reader.buf.len)
	if bytes_read < 0 {
		return error('failed to read from stdin')
	}
	if bytes_read == 0 {
		reader.end_of_stream = true
		reader.offset = 0
		reader.len = 0
		return false
	}
	reader.offset = 0
	reader.len = copy(mut reader.buf, data.bytes())
	if reader.len != bytes_read {
		return error('failed to buffer stdin')
	}
	return true
}

fn (mut reader StdinBufferedReader) read(mut buffer []u8) !int {
	if buffer.len == 0 {
		return 0
	}
	if reader.offset >= reader.len {
		if !reader.fill_buffer()! {
			return io.Eof{}
		}
	}
	bytes_read := copy(mut buffer, reader.buf[reader.offset..reader.len])
	reader.offset += bytes_read
	return bytes_read
}

fn (mut reader StdinBufferedReader) read_line(config io.BufferedReadLineConfig) !string {
	if reader.end_of_stream && reader.offset >= reader.len {
		return io.Eof{}
	}
	mut line := []u8{}
	for {
		if reader.offset >= reader.len {
			if !reader.fill_buffer()! {
				if line.len == 0 {
					return io.Eof{}
				}
				return line.bytestr()
			}
		}
		mut i := reader.offset
		for ; i < reader.len; i++ {
			if reader.buf[i] != config.delim {
				continue
			}
			mut end := i
			if config.delim == `\n` {
				if i > reader.offset && reader.buf[i - 1] == `\r` {
					end--
				} else if i == reader.offset && line.len > 0 && line.last() == `\r` {
					line.delete_last()
				}
			}
			line << reader.buf[reader.offset..end]
			reader.offset = i + 1
			return line.bytestr()
		}
		line << reader.buf[reader.offset..i]
		reader.offset = i
	}
	return io.Eof{}
}

fn new_stdin_buffered_reader_for_fd(fd int, cap int) &StdinBufferedReader {
	return &StdinBufferedReader{
		fd:  fd
		buf: []u8{len: cap}
	}
}

// new_stdin_buffered_reader creates the streaming reader used by stdio mode.
fn new_stdin_buffered_reader() &StdinBufferedReader {
	return new_stdin_buffered_reader_for_fd(0, transport_buffer_cap)
}

fn is_version_request(args []string) bool {
	return args.len == 2 && args[1] in ['--version', 'version']
}

fn main() {
	// A version query must finish without opening a transport or requiring V.
	if is_version_request(os.args) {
		println('VLS ${vls_version}')
		return
	}
	if code := run_maintenance_command(os.args) {
		exit(code)
	}

	log('VLS started. Reading from stdin...')

	// Check for --port PORT argument to start as a TCP multi-client server.
	// TCP binds to loopback (127.0.0.1) by default; binding to any other
	// interface requires the explicit --unsafe-allow-remote opt-in because the
	// transport is unauthenticated (P0-06).
	args := os.args
	mut port := ''
	mut host := '127.0.0.1'
	mut allow_remote := false
	for i, arg in args {
		match arg {
			'--port' {
				if i + 1 < args.len {
					port = args[i + 1]
				}
			}
			'--host' {
				if i + 1 < args.len {
					host = args[i + 1]
				}
			}
			'--unsafe-allow-remote' {
				allow_remote = true
			}
			else {}
		}
	}
	if port != '' {
		run_tcp_server(host, port, allow_remote)
		return
	}
	// MCP mode uses newline-delimited JSON-RPC over stdio.
	if os.args.contains('--mcp') {
		run_mcp_mode()
		return
	}
	if os.args.len >= 2 && os.args[1] == 'mcp' && os.args.len >= 3 && os.args[2] == 'install' {
		println(mcp_install_config())
		return
	}
	// `vls check <file>` runs a single-file compile check and prints JSON diagnostics.
	if os.args.len >= 3 && os.args[1] == 'check' {
		path := os.real_path(os.args[2])
		content := os.read_file(path) or {
			eprintln('cannot read ${path}: ${err}')
			exit(1)
			return
		}
		mut app := cli_app(content, 'vls_check_${os.getpid()}')
		defer {
			app.stop_standalone_session()
		}
		uri := path_to_uri(path)
		app.open_files[uri] = content
		notification := app.build_diagnostics_notification(uri, content)
		println(json2.encode(notification))
		return
	}
	if os.args.len >= 5 && os.args[1] == 'hover' {
		path := os.real_path(os.args[2])
		line := cli_int(os.args[3])
		col := cli_int(os.args[4])
		content := os.read_file(path) or {
			eprintln('cannot read ${path}: ${err}')
			exit(1)
			return
		}
		mut app := cli_app(content, 'vls_hover_${os.getpid()}')
		defer {
			app.stop_standalone_session()
		}
		uri := path_to_uri(path)
		app.open_files[uri] = content
		hover := app.hover_at(uri, Position{ line: line, char: col })
		if h := hover {
			println(json2.encode(h))
		} else {
			println('null')
		}
		return
	}
	if os.args.len >= 5 && os.args[1] == 'definition' {
		path := os.real_path(os.args[2])
		line := cli_int(os.args[3])
		col := cli_int(os.args[4])
		content := os.read_file(path) or {
			eprintln('cannot read ${path}: ${err}')
			exit(1)
			return
		}
		mut app := cli_app(content, 'vls_def_${os.getpid()}')
		defer {
			app.stop_standalone_session()
		}
		uri := path_to_uri(path)
		app.open_files[uri] = content
		app.reindex_uri(uri)
		if loc := app.resolve_indexed_definition(uri, Position{ line: line, char: col }) {
			println(json2.encode(loc))
		} else {
			println('null')
		}
		return
	}
	if os.args.len >= 5 && os.args[1] == 'references' {
		path := os.real_path(os.args[2])
		line := cli_int(os.args[3])
		col := cli_int(os.args[4])
		content := os.read_file(path) or {
			eprintln('cannot read ${path}: ${err}')
			exit(1)
			return
		}
		mut app := cli_app(content, 'vls_refs_${os.getpid()}')
		defer {
			app.stop_standalone_session()
		}
		uri := path_to_uri(path)
		app.open_files[uri] = content
		params := json2.encode(ReferenceParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      Position{
				line: line
				char: col
			}
			context:       ReferenceContext{}
		})
		resp := app.find_references(Request{
			id:     1
			method: 'textDocument/references'
			params: params
		})
		println(json_response_result(resp.result))
		return
	}
	if os.args.len >= 3 && os.args[1] == 'symbols' {
		path := os.real_path(os.args[2])
		content := os.read_file(path) or {
			eprintln('cannot read ${path}: ${err}')
			exit(1)
			return
		}
		mut app := cli_app(content, 'vls_symbols_${os.getpid()}')
		defer {
			app.stop_standalone_session()
		}
		uri := path_to_uri(path)
		app.open_files[uri] = content
		app.reindex_uri(uri)
		if entry := app.symbol_index[uri] {
			println(json2.encode(entry.symbols()))
		} else {
			println('[]')
		}
		return
	}
	if os.args.len >= 5 && os.args[1] == 'completion' {
		path := os.real_path(os.args[2])
		line := cli_int(os.args[3])
		col := cli_int(os.args[4])
		content := os.read_file(path) or {
			eprintln('cannot read ${path}: ${err}')
			exit(1)
			return
		}
		mut app := cli_app(content, 'vls_completion_${os.getpid()}')
		defer {
			app.stop_standalone_session()
		}
		uri := path_to_uri(path)
		app.open_files[uri] = content
		app.reindex_uri(uri)
		result := app.completion_result_at(uri, Position{
			line: line
			char: col
		})
		println(json2.encode(result.items))
		return
	}
	if os.args.len >= 6 && os.args[1] == 'rename' {
		path := os.real_path(os.args[2])
		line := cli_int(os.args[3])
		col := cli_int(os.args[4])
		new_name := os.args[5]
		content := os.read_file(path) or {
			eprintln('cannot read ${path}: ${err}')
			exit(1)
			return
		}
		mut app := cli_app(content, 'vls_rename_${os.getpid()}')
		defer {
			app.stop_standalone_session()
		}
		uri := path_to_uri(path)
		app.open_files[uri] = content
		params := json2.encode(RenameParams{
			text_document: TextDocumentIdentifier{
				uri: uri
			}
			position:      Position{
				line: line
				char: col
			}
			new_name:      new_name
		})
		resp := app.rename_request(Request{
			id:     1
			method: 'textDocument/rename'
			params: params
		}) or {
			app.stop_standalone_session()
			eprintln('rename failed: ${err.msg()}')
			exit(1)
			return
		}
		println(json_response_result(resp.result))
		return
	}

	// Stdio mode (default).
	temp_dir := os.join_path(os.temp_dir(), 'vls_${os.getpid()}')
	os.mkdir_all(temp_dir) or {
		eprintln('Failed to create temp directory: ${err}')
		return
	}
	mut app := &App{
		text:                  ''
		open_files:            map[string]string{}
		temp_dir:              temp_dir
		diagnostics_scheduler: new_diagnostics_scheduler()
		overlay_cache_store:   new_overlay_cache_store()
		line_info_cancels:     map[string]&CancelFlag{}
		index_refresh:         new_index_refresh_scheduler()
		v3_line_info_enabled:  true
		requests_in_flight:    new_requests_in_flight()
		sem_model_scheduler:   new_sem_model_scheduler()
		sem_resolve_scheduler: new_sem_model_scheduler()
		expression_type_memo:  map[string]ExpressionTypeMemo{}
		sem_resolved_cache:    map[string]SemResolved{}
		sem_resolve_requests:  map[string]SemResolveRequest{}
	}
	// Share the live-request gate with both schedulers so their background
	// workers can yield to an active request (Step 2). The App always installs
	// the gate (the field is set just above), so unwrap it once here.
	shared_inflight := app.requests_in_flight or { unsafe { nil } }
	if mut s := app.sem_model_scheduler {
		s.inflight = shared_inflight
	}
	if mut s := app.sem_resolve_scheduler {
		s.inflight = shared_inflight
	}
	// Begin indexing vlib documentation while the client sends initialize:
	// the first hover then answers from the prepared map, not a full walk.
	app.start_vlib_doc_warm()
	// Build the vfmt tool in the compiler's tool cache on a worker. The first
	// Format Document otherwise pays a one-time tool build (~2.8 s here); a
	// real request reuses the cache entry this prepares.
	spawn warm_vfmt_tool()
	// os.File.read uses C fread, which waits for the entire buffer on an open
	// pipe. LSP clients keep stdin open, so use the raw descriptor-backed pipe
	// reader to consume each request as soon as it arrives.
	mut reader := new_stdin_buffered_reader()
	app.handle_requests(mut reader)
	log('VLS exiting.')
	os.rmdir_all(temp_dir) or {
		$if debug {
			log('Failed to clean up temp directory: ${err}')
		}
	}
	// LSP spec §3.5: exit after proper shutdown → 0; exit without shutdown → 1.
	if app.exit_was_requested && !app.is_shutdown {
		exit(1)
	}
}

// is_loopback_host reports whether `host` refers to the local machine only.
fn is_loopback_host(host string) bool {
	return host in ['127.0.0.1', '::1', 'localhost', '']
}

// tcp_bind_address joins a host and port using the bracketed representation
// required for IPv6 literals.
fn tcp_bind_address(host string, port string) string {
	mut bind_host := if host == '' { '127.0.0.1' } else { host }
	if bind_host.contains(':') && !(bind_host.starts_with('[') && bind_host.ends_with(']')) {
		bind_host = '[${bind_host}]'
	}
	return '${bind_host}:${port}'
}

// run_tcp_server listens on the given host/port and spawns a goroutine for each
// incoming client connection.  Each client gets its own App instance so all
// state is fully isolated.  Non-loopback binds require an explicit opt-in
// because the transport has no authentication or TLS (P0-06).
fn run_tcp_server(host string, port string, allow_remote bool) {
	if !is_loopback_host(host) && !allow_remote {
		msg :=
			'VLS: refusing to bind TCP to non-loopback host "${host}" without --unsafe-allow-remote. ' + 'The TCP transport is unauthenticated and unencrypted; exposing it on a network is unsafe.'
		log(msg)
		eprintln(msg)
		return
	}
	addr := tcp_bind_address(host, port)
	log('VLS TCP server starting on ${addr}...')
	mut listener := net.listen_tcp(.ip, addr) or {
		log('Failed to start TCP listener on ${addr}: ${err}')
		return
	}
	log('VLS TCP server listening on ${addr}')
	for {
		mut conn := listener.accept() or {
			log('TCP accept error: ${err}')
			continue
		}
		spawn handle_tcp_client(mut conn)
	}
}

// handle_tcp_client creates a fresh App instance for the newly accepted TCP
// connection and drives the LSP request loop until the client disconnects.
fn handle_tcp_client(mut conn net.TcpConn) {
	log('New TCP client connected')
	temp_dir := os.join_path(os.temp_dir(), 'vls_${os.getpid()}_${time.now().unix_nano()}')
	os.mkdir_all(temp_dir) or {
		log('Failed to create temp directory for TCP client: ${err}')
		conn.close() or {}
		return
	}
	mut app := &App{
		text:                  ''
		open_files:            map[string]string{}
		temp_dir:              temp_dir
		tcp_conn:              &conn
		diagnostics_scheduler: new_diagnostics_scheduler()
		overlay_cache_store:   new_overlay_cache_store()
		line_info_cancels:     map[string]&CancelFlag{}
		index_refresh:         new_index_refresh_scheduler()
		v3_line_info_enabled:  true
	}
	mut reader := io.new_buffered_reader(reader: conn, cap: transport_buffer_cap)
	app.handle_requests(mut reader)
	// The request loop already joined the async line-info workers before it
	// returned, but joining here as well keeps the TCP teardown explicit: if
	// the client disconnects mid-compile, no worker may outlive the session
	// and write through the snapshot's `tcp_conn` pointer after it closes.
	app.cancel_and_join_line_info_workers()
	log('TCP client disconnected')
	os.rmdir_all(temp_dir) or {
		$if debug {
			log('Failed to clean up TCP client temp directory: ${err}')
		}
	}
	conn.close() or {}
}

// write_data sends raw data to the client — either via the TCP connection when
// in multi-client mode, or to stdout in stdio mode.
fn (mut app App) write_data(data string) {
	app.write_mutex.lock()
	defer {
		app.write_mutex.unlock()
	}
	if app.suppress_lsp_output {
		return
	}
	if app.capture_output {
		app.captured_output << data
		return
	}
	if mut conn := app.tcp_conn {
		conn.write_string(data) or { log('TCP write error: ${err}') }
	} else {
		print(data)
		flush_stdout()
	}
}

// send_framed prepends the CRLF-delimited Content-Length header required by LSP.
fn (mut app App) send_framed(content string) {
	header := 'Content-Length: ${content.len}\r\n\r\n'
	full_message := '${header}${content}'
	// Building the log string copies the entire response body; skip it when
	// logging is off (the default) so a large response is copied only once.
	if logging_is_enabled() {
		log('SEND: ${full_message}')
	}
	app.write_data(full_message)
}

// Transport framing limits (P0-11). These bound how much memory an untrusted
// client (local or over TCP) can force the server to allocate.
const transport_buffer_cap = 64 * 1024 // buffered reader capacity
const max_content_length = 64 * 1024 * 1024 // 64 MiB max JSON-RPC body
const max_header_bytes = 64 * 1024 // total header section size cap
const max_charset = 'utf-8' // LSP content is always UTF-8

// incoming_message_queue is how many messages the reading thread keeps ready.
const incoming_message_queue = 256

// IncomingMessage is a message the client sent, or the end of what it sends.
struct IncomingMessage {
	content string
	// eof is set when the client closed the stream, and failure when reading
	// failed otherwise: either ends the session.
	eof     bool
	failure string
	// is_request is set for a message with an id, and method is its method.
	// raw_id, the has_id flag and the decoded body are computed on the reader
	// thread so the request loop can reuse those results instead of repeating
	// those three operations on every payload.
	is_request  bool
	method      Method
	raw_id      string
	body        ?RequestBody
	received_ms i64 // after reading the frame, when VLS_PERF_LOG is enabled
mut:
	// bypasses counts the requests that went ahead of this one while it
	// waited, so fairness can bound them: see next_incoming_index.
	bypasses int
}

// IncomingReader borrows the session reader until its reading thread joins.
@[heap]
struct IncomingReader[T] {
mut:
	reader &T
}

fn run_incoming_reader[T](mut borrowed IncomingReader[T], incoming chan IncomingMessage) {
	read_incoming_messages(mut borrowed.reader, incoming)
}

// read_incoming_messages reads the messages of the client into `incoming`, up to
// the end of the stream or the first failure, which it sends too.
fn read_incoming_messages[T](mut reader T, incoming chan IncomingMessage) {
	trace := os.getenv('VLS_PERF_LOG') != ''
	for {
		content := read_request(mut reader) or {
			incoming <- IncomingMessage{
				eof:     err is io.Eof
				failure: if err is io.Eof { '' } else { err.msg() }
			} or {}
			return
		}
		// A full-buffer change can be large. Determining that its id is
		// absent already requires scanning the entire frame.
		raw_id := extract_raw_id(content)
		mut message := IncomingMessage{
			content:     content
			is_request:  raw_id != none
			raw_id:      raw_id or { '' }
			received_ms: if trace { time.now().unix_milli() } else { i64(0) }
		}
		if body := json2.decode[RequestBody](content) {
			message.body = body
			message.method = Method.from_string(body.method)
		}
		incoming <- message or { return }
		// Exit ends the stream even if a TCP peer keeps its socket open. Do not
		// borrow the caller's reader for another blocking read after this message.
		if message.method == .exit && !message.is_request {
			return
		}
	}
}

// next_incoming_index returns the index in `pending`, the messages that arrived
// and wait, of the one to handle now: the first, unless it is a request that may
// ask the compiler, and a request that never does follows it with only such
// requests between them; that one goes first. After a change an editor asks at
// once for the semantic tokens and for the hover or the highlights at the
// cursor: the tokens take no time, and a question to the compiler can take a
// whole check. A notification, the end of the stream and any other request keep
// their place, so no request moves past a change it came after. An interactive
// request goes before a background one only max_background_bypasses times, so a
// steady stream of them cannot starve it.
fn next_incoming_index(mut pending []IncomingMessage) int {
	if pending.len < 2 || !pending[0].is_request || !method_may_ask_compiler(pending[0].method) {
		return 0
	}
	for i in 1 .. pending.len {
		message := pending[i]
		if !message.is_request || message.eof || message.failure != '' {
			break
		}
		if method_never_asks_compiler(message.method) {
			return i
		}
		if !method_may_ask_compiler(message.method) {
			break
		}
		// A whole-file answer (hints, reference counts, hierarchies) can keep
		// the compiler busy for seconds; what the user is doing right now
		// goes first when both are already queued.
		if method_is_background_check(pending[0].method)
			&& method_is_interactive_check(message.method) {
			// A steady stream of interactive requests must not starve the
			// background one: after a bounded number of bypasses it goes.
			if pending[0].bypasses >= max_background_bypasses {
				return 0
			}
			pending[0].bypasses++
			return i
		}
	}
	return 0
}

// max_background_bypasses bounds how many interactive requests may go ahead
// of one queued background check, so a references or inlay-hint request is
// served even while hover, completion, or navigation requests keep arriving.
const max_background_bypasses = 8

// method_is_interactive_check reports whether a compiler-backed request
// answers the user's current action: typing, pointing, or navigating.
fn method_is_interactive_check(method Method) bool {
	return method in [.completion, .hover, .signature_help, .definition, .declaration,
		.type_definition, .implementation, .prepare_rename, .rename, .formatting, .range_formatting,
		.will_save_wait_until]
}

// method_is_background_check reports whether a compiler-backed request can be
// recomputed later without the user waiting on it: whole-file hints, reference
// lists and hierarchy levels.
fn method_is_background_check(method Method) bool {
	return method in [.inlay_hint, .references, .document_highlight, .callhierarchy_prepare,
		.callhierarchy_incoming, .callhierarchy_outgoing]
}

// method_may_ask_compiler reports whether a request of `method` may wait for the
// compiler, or for `v fmt`.
fn method_may_ask_compiler(method Method) bool {
	return method in [.definition, .declaration, .type_definition, .implementation, .completion,
		.signature_help, .hover, .references, .rename, .prepare_rename, .formatting, .range_formatting,
		.will_save_wait_until, .inlay_hint, .document_highlight, .callhierarchy_prepare,
		.callhierarchy_incoming, .callhierarchy_outgoing]
}

// method_never_asks_compiler reports whether a request of `method` is answered
// from the text and the index alone.
fn method_never_asks_compiler(method Method) bool {
	return method in [.semantic_tokens, .semantic_tokens_range, .semantic_tokens_delta,
		.document_symbols, .folding_range, .selection_range, .code_action]
}

fn read_request[T](mut reader T) !string {
	mut len := -1
	mut header_error := ''
	mut header_bytes := 0
	for {
		line := reader.read_line() or {
			if err is io.Eof {
				return err
			}
			$if debug {
				log('read_request: error reading header line: ${err}')
			}
			return err
		}
		header_bytes += line.len + 2 // account for the stripped CRLF
		if header_bytes > max_header_bytes {
			return error('invalid header: header section exceeds ${max_header_bytes} bytes')
		}
		trimmed_line := line.trim_space()
		if trimmed_line == '' {
			break
		}
		log('line=${line}')
		lower := trimmed_line.to_lower()
		if lower.starts_with('content-length:') {
			len_str := trimmed_line.all_after(':').trim_space()
			parsed_len := parse_content_length_header(len_str) or {
				header_error = 'invalid header: invalid Content-Length'
				continue
			}
			if parsed_len > max_content_length {
				header_error = 'invalid header: Content-Length ${parsed_len} exceeds maximum ${max_content_length}'
				continue
			}
			if len != -1 && len != parsed_len {
				header_error = 'invalid header: conflicting Content-Length headers'
				continue
			}
			len = parsed_len
			continue
		}
		if lower.starts_with('content-type:') {
			// LSP content is always UTF-8. Reject any explicitly declared
			// non-UTF-8 charset instead of silently misdecoding bytes.
			if charset_is_unsupported(trimmed_line.all_after(':')) {
				header_error = 'invalid header: unsupported charset (only ${max_charset} is allowed)'
				continue
			}
			continue
		}
	}
	// Surface a header error before doing anything else, so a malformed
	// Content-Length can never silently desynchronize the stream.
	if header_error != '' {
		return error(header_error)
	}
	if len < 0 {
		return ''
	}
	mut buf := []u8{len: len}
	mut total_bytes_read := 0
	for total_bytes_read < len {
		bytes_read_now := reader.read(mut buf[total_bytes_read..]) or {
			log('read_request: error reading content body: ${err}')
			return err
		}
		if bytes_read_now == 0 && total_bytes_read < len {
			log('read_request: got EOF before reading full content body.')
			return io.Eof{}
		}
		total_bytes_read += bytes_read_now
	}
	return buf.bytestr()
}

// charset_is_unsupported reports whether a Content-Type header value declares a
// charset other than UTF-8. LSP §3 mandates UTF-8 for all message content; the
// historical `utf8` spelling is also accepted.
fn charset_is_unsupported(content_type string) bool {
	parameters := split_mime_parameters(content_type)
	for parameter in parameters[1..] {
		eq := parameter.index('=') or { continue }
		if parameter[..eq].trim_space().to_lower() != 'charset' {
			continue
		}
		charset := unquote_mime_parameter(parameter[eq + 1..]).to_lower()
		if charset != 'utf-8' && charset != 'utf8' {
			return true
		}
	}
	return false
}

// split_mime_parameters separates a media type and its parameters without
// treating semicolons inside a quoted-string as delimiters.
fn split_mime_parameters(content_type string) []string {
	mut parameters := []string{}
	mut start := 0
	mut quoted := false
	mut escaped := false
	for i, ch in content_type {
		if escaped {
			escaped = false
			continue
		}
		if quoted && ch == `\\` {
			escaped = true
			continue
		}
		if ch == `"` {
			quoted = !quoted
			continue
		}
		if ch == `;` && !quoted {
			parameters << content_type[start..i].trim_space()
			start = i + 1
		}
	}
	parameters << content_type[start..].trim_space()
	return parameters
}

// unquote_mime_parameter parses a MIME quoted-string parameter value, including
// quoted-pair escapes. Malformed quoted values remain invalid charset values.
fn unquote_mime_parameter(raw string) string {
	value := raw.trim_space()
	if value.len < 2 || value[0] != `"` || value[value.len - 1] != `"` {
		return value
	}
	mut decoded := []u8{cap: value.len - 2}
	mut escaped := false
	for ch in value[1..value.len - 1] {
		if escaped {
			decoded << ch
			escaped = false
			continue
		}
		if ch == `\\` {
			escaped = true
			continue
		}
		decoded << ch
	}
	if escaped {
		return value
	}
	return decoded.bytestr()
}

fn parse_content_length_header(s string) !int {
	t := s.trim_space()
	if t == '' {
		return error('empty Content-Length')
	}
	for ch in t {
		if !ch.is_digit() {
			return error('non-numeric Content-Length')
		}
	}
	// Guard against overflow of the 32-bit int parse before using the value.
	if t.len > 18 {
		return error('Content-Length too large')
	}
	n := strconv.parse_int(t, 10, 64) or { return error('invalid Content-Length') }
	if n < 0 || n > max_content_length {
		return error('Content-Length out of range')
	}
	return int(n)
}

// wait_for_next_message blocks until the client sends a message or a finished
// background index refresh is ready. A refresh is merged on this thread, which
// is the only thread that writes the index, and the CodeLens refresh that
// follows is sent from here too. It returns none when it merged a refresh, so
// the request loop simply waits again.
fn (mut app App) wait_for_next_message(incoming chan IncomingMessage, index_wake chan bool) ?IncomingMessage {
	select {
		message := <-incoming {
			return message
		}
		_ := <-index_wake {
			app.apply_index_refresh_results()
			return none
		}
	}
	return none
}

// handle_requests is the main request handler loop for both stdio and TCP modes.
fn (mut app App) handle_requests[T](mut reader T) {
	mut previous := ?PositionReply(none)
	// The messages are read on a thread of their own, so that the ones that
	// already arrived can be told apart: see next_incoming_index.
	incoming := chan IncomingMessage{cap: incoming_message_queue}
	// The thread joins before this session returns, so the borrowed reader's
	// address remains valid even when its caller owns it on the stack.
	mut borrowed := &IncomingReader[T]{
		reader: unsafe { &reader }
	}
	reading := spawn run_incoming_reader(mut borrowed, incoming)
	defer {
		incoming.close()
		reading.wait()
		// An async line-info worker compiles against a cached overlay and
		// answers through this session's transport, so both outlive the
		// request that scheduled them and are joined before the session
		// stops them. Diagnostics is signalled first so a check holding the
		// shared program lock releases it before the join (see
		// cancel_session_work).
		app.cancel_session_work()
		app.stop_run_commands()
		// A deferred answer asks through the pooled compilers and writes on the
		// transport, so both outlive the request that scheduled it and are joined
		// before the session stops them.
		// However the session ends, its compilers end, and the files they
		// checked go: no other session uses them.
		app.stop_diagnostics_servers()
		app.stop_v3_queries()
		// A background refresh must not still be walking the workspace after
		// the session it was indexing for is gone.
		app.stop_index_refresh()
		// Session overlays are temp dirs no later session uses; drop them only
		// after the workers and compiler pools above have stopped.
		app.drop_all_overlays()
	}
	mut pending := []IncomingMessage{}
	// A session without a background index scheduler (tests) waits on a
	// channel nobody sends to, so its wait is only the incoming messages.
	mut index_wake := chan bool{}
	if mut scheduler := app.index_refresh {
		index_wake = scheduler.wake
	}
	for {
		// Reset the per-request raw id so a stale id can never leak into an
		// error response emitted before a new message is fully read.
		app.current_request_raw_id = ''
		if pending.len == 0 {
			if message := app.wait_for_next_message(incoming, index_wake) {
				if incoming.closed && incoming.len == 0 {
					break
				}
				pending << message
			} else {
				// A finished refresh was merged: wait again, nothing to dispatch.
				continue
			}
		}
		// Dispatch a bounded batch even when the client keeps the queue full.
		for pending.len < incoming_message_queue {
			select {
				next := <-incoming {
					pending << next
				}
				else {
					break
				}
			}
		}
		index := next_incoming_index(mut pending)
		message := pending[index]
		pending.delete(index)
		if message.failure != '' || message.eof {
			if message.eof {
				log('Client closed connection. Exiting.')
				break
			}
			if message.failure.starts_with('invalid header:') {
				// The frame body was not consumed, so the stream is now
				// desynchronized: the unread body would be misread as the next
				// header. Report the error, then close the connection rather than
				// attempting to resynchronize (P0-11).
				app.write_error_response(make_parse_error_response(message.failure))
				break
			}
			$if debug {
				log('Error reading request: ${message.failure}')
			}
			break
		}
		content := message.content
		if content.len == 0 {
			continue
		}
		// Interpolating the body copies the whole payload; do it only when
		// somebody actually reads the log.
		if logging_is_enabled() {
			log('\n\nRECV: ${content}')
		}
		// The reader thread already scanned the id and decoded the body; doing
		// either again here duplicated the cost of every full-text payload.
		has_id := message.is_request
		// Preserve the exact id (numeric or string) so responses echo it
		// verbatim; string ids would otherwise collapse to 0 (P0-02).
		app.current_request_raw_id = message.raw_id
		// Decode the body WITHOUT the id field first: json2 aborts the whole
		// decode on a string value in an int field, which would otherwise make
		// every string-id request undecodable. The numeric id is derived from
		// the raw id (0 for non-numeric ids), while the exact id is echoed via
		// the raw id. Decoding first also keeps malformed JSON (e.g. an id of
		// `12x`) on the Parse Error (-32700) path: only valid JSON with a
		// disallowed id type (object, array, boolean) or a mistyped member
		// (e.g. a numeric `method`) is an Invalid Request (-32600). json2
		// fails both cases, so a generic syntax decode tells them apart.
		mut body := RequestBody{}
		if decoded := message.body {
			body = decoded
		} else {
			body = json2.decode[RequestBody](content) or {
				if _ := json2.decode[json2.Any](content) {
					// Valid JSON but not a valid Request object.
					if app.current_request_raw_id != '' && !raw_id_is_valid(app.current_request_raw_id) {
						app.current_request_raw_id = 'null'
						app.write_error_response(make_invalid_request_error_response(0, 'Request id must be a string, number, or null'))
					} else {
						if app.current_request_raw_id == '' {
							app.current_request_raw_id = 'null'
						}
						app.write_error_response(make_invalid_request_error_response(raw_id_to_int(app.current_request_raw_id), 'Invalid request: ${err.msg()}'))
					}
					continue
				}
				if logging_is_enabled() {
					log('Failed to decode JSON request: ${err.msg()}. Content: "${content}"')
				}
				app.current_request_raw_id = 'null'
				app.write_error_response(make_parse_error_response(err.msg()))
				continue
			}
		}
		// JSON-RPC ids may only be a string, number, or null (an absent raw id).
		// A present id of any other type (object, array, boolean) is an Invalid
		// Request: respond with a null id — the id could not be validly
		// determined — rather than dispatching and echoing a bogus id (P0-02).
		if app.current_request_raw_id != '' && !raw_id_is_valid(app.current_request_raw_id) {
			app.current_request_raw_id = 'null'
			app.write_error_response(make_invalid_request_error_response(0, 'Request id must be a string, number, or null'))
			continue
		}
		// A message with an id + result/error but no method is a response to a
		// server-initiated request (progress create, capability registration).
		// Classify and record it only after the typed decode above validated the
		// complete JSON payload, so malformed acknowledgements cannot activate
		// capabilities or disappear without a parse error (P0-02).
		if body.method == '' && is_client_response_message(content) {
			app.note_server_request_response(content)
			if logging_is_enabled() {
				log('Consumed client response to a server-initiated request: ${content}')
			}
			continue
		}
		lsp_request := Request{
			id:      raw_id_to_int(app.current_request_raw_id)
			method:  body.method
			jsonrpc: body.jsonrpc
			params:  body.params
		}
		if logging_is_enabled() {
			log('\n\nRECV (pretty): ${content}')
		}
		method := Method.from_string(lsp_request.method)
		// log() returns early when logging is off, but the interpolation above
		// would still run on every request. Skip building the string at all.
		if logging_is_enabled() {
			log('method="${method}" request.method="${lsp_request.method}" ${method == .completion}')
		}
		// Enforce request/notification direction (P0-03): a message with an id
		// sent to a notification-only method is an InvalidRequest; a message
		// without an id sent to a request-only method is dropped rather than
		// processed into a response with a bogus id.
		if has_id && method_is_notification_only(method) {
			app.write_error_response(make_invalid_request_error_response(lsp_request.id, 'Method ${lsp_request.method} is a notification and cannot be sent as a request'))
			continue
		}
		if !has_id && method_requires_response(method) {
			log('Dropping notification-shaped message for request-only method ${lsp_request.method}')
			continue
		}
		// Reap finished async line-info workers before deciding cancellation:
		// a worker that already answered consumed its request, so its
		// $/cancelRequest entry is dropped here and a later request reusing
		// the id is not treated as cancelled. The worker itself answers
		// through a snapshot with private cancellation maps and cannot drop
		// the session's entry.
		if app.line_info_cancels.len > 0 {
			app.purge_finished_line_info()
		}
		if method_requires_response(method) && app.request_is_cancelled(lsp_request.id) {
			app.write_error_response(make_cancelled_error_response(lsp_request.id))
			app.consume_cancelled_request(lsp_request.id, app.current_request_raw_id)
			continue
		}
		// After shutdown, reject all requests except exit.
		if app.is_shutdown && method != .exit {
			if has_id {
				app.write_error_response(make_server_shutdown_error_response(lsp_request.id))
			}
			continue
		}
		// Before initialize, reject all requests (except initialize and exit).
		// Per LSP §3.5, the server MUST respond with ServerNotInitialized (-32002)
		// to any request received before the initialize handshake completes.
		if !app.received_initialize && method != .initialize && method != .exit {
			if has_id {
				app.write_error_response(make_server_not_initialized_error_response(lsp_request.id))
			}
			continue
		}
		if has_id {
			if err_msg := validate_request_params(method, lsp_request.params) {
				app.write_error_response(make_invalid_params_error_response(lsp_request.id, err_msg))
				continue
			}
		} else if method != .did_change {
			// The didChange branch validates while decoding changes, which may
			// contain the complete document on every keystroke.
			if err_msg := validate_notification_params(method, lsp_request.params) {
				log('Invalid notification params for ${lsp_request.method}: ${err_msg}')
				continue
			}
		}
		if prior := previous {
			if answer := prior.reuse(app, method, lsp_request) {
				app.write_response_or_cancelled(lsp_request.id, answer)
				continue
			}
			previous = none
		}
		// Mark this request in-flight so the background sem-model/resolve
		// builders yield to its handler instead of inflating its latency (Step
		// 2). `async_held` stays true when an async line-info worker runs the
		// handler off-loop; the leave then happens in the worker, not here.
		mut async_held := false
		app.request_in_flight_enter()
		match method {
			.completion, .signature_help, .definition, .hover, .declaration {
				started_ms := if message.received_ms > 0 { time.now().unix_milli() } else { i64(0) }
				phased := app.operation_at_pos_indexed(method, lsp_request)
				if phased.done {
					previous = app.position_reply(method, lsp_request, phased.resp)
					app.write_response_or_cancelled(lsp_request.id, phased.resp)
				} else if app.should_dispatch_async_line_info() {
					// A cold probe can take longer than all the following
					// buffer updates. Keep it off the editor's request loop.
					async_held = app.dispatch_async_line_info(method, lsp_request, phased.completion)
				} else {
					resp := app.finish_line_info_request(method, lsp_request, phased.completion)
					app.write_response_or_cancelled(lsp_request.id, resp)
				}
				if message.received_ms > 0 {
					elapsed_ms := time.now().unix_milli() - started_ms
					queue_ms := started_ms - message.received_ms
					path := if phased.done { 'index' } else { 'fallback' }
					app.send_log_message('request loop method=${method.str()} elapsed_ms=${elapsed_ms} ' +
						'queue_ms=${queue_ms} path=${path} id=${message.raw_id}', 4)
				}
			}
			.references {
				resp := app.find_references(lsp_request)
				app.write_response_or_cancelled(lsp_request.id, resp)
			}
			.type_definition {
				app.write_response_or_cancelled(lsp_request.id, app.handle_type_definition(lsp_request))
			}
			.implementation {
				app.write_response_or_cancelled(lsp_request.id, app.handle_implementation(lsp_request))
			}
			.typehierarchy_prepare {
				app.write_response_or_cancelled(lsp_request.id, app.handle_prepare_type_hierarchy(lsp_request))
			}
			.typehierarchy_supertypes {
				app.write_response_or_cancelled(lsp_request.id, app.handle_type_hierarchy_supertypes(lsp_request))
			}
			.typehierarchy_subtypes {
				app.write_response_or_cancelled(lsp_request.id, app.handle_type_hierarchy_subtypes(lsp_request))
			}
			.completion_resolve {
				app.write_response_or_cancelled(lsp_request.id, app.handle_completion_resolve(lsp_request))
			}
			.workspace_symbol_resolve {
				app.write_response_or_cancelled(lsp_request.id, app.handle_workspace_symbol_resolve(lsp_request))
			}
			.inlay_hint_resolve {
				app.write_response_or_cancelled(lsp_request.id, app.handle_inlay_hint_resolve(lsp_request))
			}
			.inline_completion {
				app.write_response_or_cancelled(lsp_request.id, app.handle_inline_completion(lsp_request))
			}
			.semantic_tokens_delta {
				app.write_response_or_cancelled(lsp_request.id, app.handle_semantic_tokens_delta(lsp_request))
			}
			.rename {
				resp := app.rename_request(lsp_request) or {
					app.write_error_response(make_request_failed_error_response(lsp_request.id,
						'Cannot rename: ${err.msg()}'))
					app.request_in_flight_leave()
					continue
				}
				app.write_response_or_cancelled(lsp_request.id, resp)
			}
			.prepare_rename {
				resp := app.prepare_rename_request(lsp_request) or {
					app.write_error_response(make_request_failed_error_response(lsp_request.id,
						'Cannot rename: ${err.msg()}'))
					app.request_in_flight_leave()
					continue
				}
				app.write_response_or_cancelled(lsp_request.id, resp)
			}
			.workspace_symbol {
				resp := app.handle_workspace_symbol(lsp_request)
				app.write_response_or_cancelled(lsp_request.id, resp)
			}
			.formatting {
				resp := app.handle_formatting(lsp_request)
				app.write_response_or_cancelled(lsp_request.id, resp)
			}
			.document_symbols {
				resp := app.handle_document_symbols(lsp_request)
				app.write_response_or_cancelled(lsp_request.id, resp)
			}
			.inlay_hint, .document_highlight {
				// Editors request these on cursor movement. A compiler check
				// already in progress must let an indexed jump go through.
				if app.should_dispatch_async_line_info() {
					async_held = app.dispatch_async_line_info(method, lsp_request, none)
				} else {
					resp := app.finish_line_info_request(method, lsp_request, none)
					app.write_response_or_cancelled(lsp_request.id, resp)
				}
			}
			.did_change {
				params := decode_document_change(lsp_request.params) or {
					log('Invalid notification params for ${lsp_request.method}: ${err.msg()}')
					app.request_in_flight_leave()
					continue
				}
				notification := app.apply_document_changes(params) or {
					app.request_in_flight_leave()
					continue
				}
				app.write_notification(notification)
			}
			.initialize {
				// Reject double-initialize per LSP spec.
				if app.received_initialize {
					app.write_error_response(make_server_already_initialized_error_response(lsp_request.id))
					app.request_in_flight_leave()
					continue
				}
				if err_msg := app.on_initialize(lsp_request) {
					app.write_error_response(make_invalid_params_error_response(lsp_request.id, err_msg))
					app.request_in_flight_leave()
					continue
				}
				// Return all supported capabilities, matching the LSP spec and what is implemented.
				response := Response{
					id:     lsp_request.id
					result: Capabilities{
						capabilities: Capability{
							// On-type formatting remains unadvertised until it can
							// produce useful edits. File operations are implemented.
							text_document_sync:                 TextDocumentSyncOptions{
								open_close:           true
								change:               2 // Incremental
								save:                 SaveOptions{
									include_text: true
								}
								will_save:            false
								will_save_wait_until: true
							}
							completion_provider:                CompletionProvider{
								trigger_characters: ['.']
								resolve_provider:   true
							}
							signature_help_provider:            SignatureHelpOptions{
								trigger_characters: ['(', ',', '{']
							}
							definition_provider:                true
							declaration_provider:               true
							type_definition_provider:           true
							implementation_provider:            true
							hover_provider:                     true
							references_provider:                true
							rename_provider:                    RenameOptions{
								prepare_provider: true
							}
							document_formatting_provider:       true
							document_symbol_provider:           true
							workspace_symbol_provider:          ResolveProviderOptions{ resolve_provider: true }
							inlay_hint_provider:                ResolveProviderOptions{ resolve_provider: true }
							code_action_provider:               true
							execute_command_provider:           ExecuteCommandOptions{
								commands: ['vls.runFile', 'vls.runTests', 'vls.generateTest',
									'vls.showReferences', 'vls.pickReferences',
									'vls.showImplementations', 'vls.showFields', 'vls.showInheritors',
									'vls.showSuperinterfaces']
							}
							code_lens_provider:                 CodeLensOptions{ resolve_provider: true }
							// A paused debugger receives scoped variable lookups;
							// linked editing follows the rename occurrence set.
							inline_value_provider:              true
							linked_editing_range_provider:      true
							semantic_tokens_provider:           SemanticTokensOptions{
								legend: SemanticTokensLegend{
									token_types:     semantic_token_types()
									token_modifiers: semantic_token_modifiers()
								}
								full:   SemanticTokensFullOptions{ delta: true }
								range:  true
							}
							folding_range_provider:             true
							call_hierarchy_provider:            true
							type_hierarchy_provider:            true
							inline_completion_provider:         true
							document_highlight_provider:        true
							selection_range_provider:           true
							// Both document and workspace diagnostic pulls are supported.
							diagnostic_provider:                DiagnosticOptions{
								inter_file_dependencies: false
								workspace_diagnostics:   true
							}
							// Range formatting is advertised: `v fmt` only formats whole
							// files, so the handler formats the document and returns the
							// changed hunk only when it lies entirely inside the requested
							// range, and no edit at all otherwise.
							document_range_formatting_provider: true
							// Imports link to the module they name, and a URL in a doc
							// comment is clickable as written.
							document_link_provider:             DocumentLinkOptions{}
							position_encoding:                  position_encoding_string(app.position_encoding)
							workspace:                          WorkspaceCapability{
								file_operations:   v_file_operations_capability()
								workspace_folders: WorkspaceFoldersServerCapability{
									supported:            true
									change_notifications: true
								}
							}
						}
						server_info:  ServerInfo{
							name:    'vls'
							version: vls_version
						}
					}
				}
				app.write_response(response)
				app.received_initialize = true
				// Surface a clearly actionable message if the V compiler is not
				// available, instead of silently returning empty diagnostics,
				// completion, and navigation for every request (P1-03).
				if !compiler_is_available() {
					app.send_show_message('vls: the V compiler (`v`) was not found on PATH. Diagnostics, completion, and navigation will not work until `v` is installed and on PATH.', 1)
				}
			}
			.did_open {
				if !app.on_did_open(lsp_request) {
					params := json2.decode[DidOpenTextDocumentParams](lsp_request.params) or {
						app.request_in_flight_leave()
						continue
					}
					uri := params.text_document.uri
					if doc_content := app.open_files[uri] {
						app.write_notification(app.build_diagnostics_notification(uri, doc_content))
					}
				}
				// Prewarming is optional. Without a worker this would walk the
				// workspace synchronously before answering the first request.
				if app.open_files.len == 1 && app.index_refresh != none {
					app.ensure_indexed_for_request(app.index_query_dirs())
				}
			}
			.did_close {
				app.on_did_close(lsp_request)
				// Clear published diagnostics for the closed document (P0-07 item 9).
				if params := json2.decode[DidCloseTextDocumentParams](lsp_request.params) {
					app.write_notification(Notification{
						method: 'textDocument/publishDiagnostics'
						params: PublishDiagnosticsParams{
							uri:         params.text_document.uri
							diagnostics: []
						}
					})
				}
			}
			.did_save {
				notification := app.on_did_save(lsp_request) or {
					app.request_in_flight_leave()
					continue
				}
				app.write_notification(notification)
			}
			.will_save_wait_until {
				resp := app.on_will_save_wait_until(lsp_request)
				app.write_response_or_cancelled(lsp_request.id, resp)
			}
			.initialized {
				log('Received initialized notification.')
				app.on_initialized(lsp_request)
			}
			.set_trace {
				log('Received and ignored method: ${lsp_request.method}')
			}
			.cancel_request {
				app.on_cancel_request(lsp_request)
			}
			.shutdown {
				app.accept_shutdown(lsp_request.id)
			}
			.exit {
				log('Received exit notification. Terminating.')
				// A client that exits without shutting down first would otherwise
				// leave the persistent compilers running. Cancel the checks and
				// join the line-info workers in the same order as every other
				// teardown: a worker waiting on the shared program lock cannot
				// poll its flag until the check holding that lock stops.
				app.cancel_session_work()
				app.stop_diagnostics_servers()
				app.stop_v3_queries()
				app.stop_index_refresh()
				app.exit_was_requested = true
				break
			}
			.code_action {
				resp := app.handle_code_action(lsp_request)
				app.write_response_or_cancelled(lsp_request.id, resp)
			}
			.semantic_tokens {
				resp := app.handle_semantic_tokens(lsp_request)
				app.write_response_or_cancelled(lsp_request.id, resp)
			}
			.folding_range {
				resp := app.handle_folding_range(lsp_request)
				app.write_response_or_cancelled(lsp_request.id, resp)
			}
			.callhierarchy_prepare {
				resp := app.handle_prepare_call_hierarchy(lsp_request)
				app.write_response_or_cancelled(lsp_request.id, resp)
			}
			.callhierarchy_incoming {
				resp := app.handle_call_hierarchy_incoming(lsp_request)
				app.write_response_or_cancelled(lsp_request.id, resp)
			}
			.callhierarchy_outgoing {
				resp := app.handle_call_hierarchy_outgoing(lsp_request)
				app.write_response_or_cancelled(lsp_request.id, resp)
			}
			.workspace_did_change_configuration {
				app.on_did_change_configuration(lsp_request)
			}
			.workspace_did_change_workspace_folders {
				app.on_did_change_workspace_folders(lsp_request)
			}
			.selection_range {
				resp := app.handle_selection_range(lsp_request)
				app.write_response_or_cancelled(lsp_request.id, resp)
			}
			.semantic_tokens_range {
				resp := app.handle_semantic_tokens_range(lsp_request)
				app.write_response_or_cancelled(lsp_request.id, resp)
			}
			.range_formatting {
				resp := app.handle_range_formatting(lsp_request)
				app.write_response_or_cancelled(lsp_request.id, resp)
			}
			.document_link {
				resp := app.handle_document_link(lsp_request)
				app.write_response_or_cancelled(lsp_request.id, resp)
			}
			.diagnostic {
				resp := app.handle_pull_diagnostic(lsp_request)
				app.write_response_or_cancelled(lsp_request.id, resp)
			}
			.workspace_diagnostic {
				resp := app.handle_workspace_diagnostic(lsp_request)
				app.write_response_or_cancelled(lsp_request.id, resp)
			}
			.did_change_watched_files {
				app.on_did_change_watched_files(lsp_request)
			}
			.code_lens {
				resp := app.handle_code_lens(lsp_request)
				app.write_response_or_cancelled(lsp_request.id, resp)
			}
			.code_lens_resolve {
				resp := app.handle_code_lens_resolve(lsp_request)
				app.write_response_or_cancelled(lsp_request.id, resp)
			}
			.execute_command {
				resp := app.handle_execute_command(lsp_request)
				app.write_response_or_cancelled(lsp_request.id, resp)
			}
			.inline_value {
				resp := app.handle_presentation_inline_value(lsp_request)
				app.write_response_or_cancelled(lsp_request.id, resp)
			}
			.linked_editing_range {
				resp := app.handle_linked_editing_range(lsp_request)
				app.write_response_or_cancelled(lsp_request.id, resp)
			}
			.will_rename_files {
				app.write_response_or_cancelled(lsp_request.id, app.handle_will_rename_files(lsp_request))
			}
			.did_create_files, .did_rename_files, .did_delete_files {
				app.on_did_file_operations(method, lsp_request)
			}
			.will_create_files, .will_delete_files {
				// Creating and deleting files require no preparatory text edits.
				app.write_response(Response{
					id:     lsp_request.id
					result: 'null'
				})
			}
			.on_type_formatting {
				resp := app.handle_on_type_formatting(lsp_request)
				app.write_response_or_cancelled(lsp_request.id, resp)
			}
			else {
				log('UNKNOWN method ${lsp_request.method}')
				if has_id {
					if method == .unknown {
						app.write_error_response(make_method_not_found_error_response(lsp_request.id, lsp_request.method))
					} else {
						app.write_error_response(make_internal_error_response(lsp_request.id, 'Unhandled request dispatch for known method: ${lsp_request.method}'))
					}
				}
			}
		}
		if !async_held {
			app.request_in_flight_leave()
		}
	}
}

fn request_content_has_id(content string) bool {
	return extract_raw_id(content) != none
}

// raw_id_to_int converts a raw JSON id token to an int for internal use. String
// ids (and absent ids) collapse to 0; the exact id is preserved separately via
// the raw id and echoed verbatim in responses. Only canonical integers map to
// their value: anything else (floats, malformed numbers) collapses to 0 so two
// different wire ids can never share one internal id through lenient parsing.
fn raw_id_to_int(raw string) int {
	if raw == '' || raw == 'null' || raw.starts_with('"') {
		return 0
	}
	if !raw_is_canonical_int(raw) {
		return 0
	}
	return strconv.atoi(raw) or { 0 }
}

// raw_is_canonical_int reports whether `raw` is an optional `-` followed by one
// or more ASCII digits and nothing else.
fn raw_is_canonical_int(raw string) bool {
	if raw == '' {
		return false
	}
	mut i := 0
	if raw[0] == `-` {
		if raw.len == 1 {
			return false
		}
		i = 1
	}
	for ; i < raw.len; i++ {
		if raw[i] < `0` || raw[i] > `9` {
			return false
		}
	}
	return true
}

// raw_is_json_number reports whether `raw` has the shape of a JSON number
// (optional `-`, digits, optional fraction and exponent), so float ids stay
// valid requests even though they collapse to 0 internally.
fn raw_is_json_number(raw string) bool {
	mut i := 0
	if i < raw.len && raw[i] == `-` {
		i++
	}
	if i >= raw.len {
		return false
	}
	if raw[i] == `0` {
		i++
	} else if raw[i] >= `1` && raw[i] <= `9` {
		for i < raw.len && raw[i] >= `0` && raw[i] <= `9` {
			i++
		}
	} else {
		return false
	}
	if i < raw.len && raw[i] == `.` {
		i++
		if i >= raw.len || raw[i] < `0` || raw[i] > `9` {
			return false
		}
		for i < raw.len && raw[i] >= `0` && raw[i] <= `9` {
			i++
		}
	}
	if i < raw.len && (raw[i] == `e` || raw[i] == `E`) {
		i++
		if i < raw.len && (raw[i] == `+` || raw[i] == `-`) {
			i++
		}
		if i >= raw.len || raw[i] < `0` || raw[i] > `9` {
			return false
		}
		for i < raw.len && raw[i] >= `0` && raw[i] <= `9` {
			i++
		}
	}
	return i == raw.len
}

// raw_id_is_valid reports whether a raw JSON id token is a legal JSON-RPC id: a
// string, a number, or null. Objects, arrays, and booleans are rejected. An
// absent id is represented by an empty token and is handled by the caller.
// Numbers accept the full JSON number shape so float ids stay valid (they
// collapse to 0 internally); trailing garbage such as `12x` is rejected.
fn raw_id_is_valid(raw string) bool {
	if raw == '' || raw == 'null' || raw[0] == `"` {
		return true
	}
	return raw_is_canonical_int(raw) || raw_is_json_number(raw)
}

// json_is_ws reports whether a byte is JSON insignificant whitespace.
fn json_is_ws(c u8) bool {
	return c == ` ` || c == `\t` || c == `\n` || c == `\r`
}

// read_json_string_token reads a JSON string starting at `content[i]` (which
// must be a double quote) and returns the decoded key text plus the index just
// past the closing quote.
fn read_json_string_token(content string, start int) (string, int) {
	mut i := start + 1 // past opening quote
	mut sb := []u8{}
	for i < content.len {
		c := content[i]
		if c == `\\` && i + 1 < content.len {
			nxt := content[i + 1]
			if nxt == `u` {
				// `\uXXXX` unicode escape (with surrogate-pair support). Decode to a
				// codepoint and append its UTF-8 bytes so an escaped member name like
				// `id` decodes to `id` rather than a literal `u...` — otherwise
				// extract_raw_id would miss the `id` key (JSON permits escaped keys).
				if cp, adv := decode_json_unicode_escape(content, i) {
					sb << utf32_to_str(u32(cp)).bytes()
					i += adv
					continue
				}
			}
			esc := match nxt {
				`n` { u8(`\n`) }
				`t` { u8(`\t`) }
				`r` { u8(`\r`) }
				`b` { u8(0x08) }
				`f` { u8(0x0c) }
				else { nxt }
			}
			// `\"`, `\\`, `\/`, and any other: keep the char verbatim
			sb << esc
			i += 2
			continue
		}
		if c == `"` {
			return sb.bytestr(), i + 1
		}
		sb << c
		i++
	}
	return sb.bytestr(), i
}

// decode_json_unicode_escape decodes a `\uXXXX` escape (and a following low
// surrogate for astral codepoints) starting at `content[i]` (the backslash).
// Returns the Unicode codepoint and the number of bytes consumed, or none when
// the escape is malformed or a high surrogate is unpaired.
fn decode_json_unicode_escape(content string, i int) ?(int, int) {
	if i + 6 > content.len {
		return none
	}
	hi := hex4_to_int(content[i + 2..i + 6]) or { return none }
	if hi >= 0xD800 && hi <= 0xDBFF {
		// High surrogate: must be followed by a `\uXXXX` low surrogate.
		if i + 12 <= content.len && content[i + 6] == `\\` && content[i + 7] == `u` {
			lo := hex4_to_int(content[i + 8..i + 12]) or { return none }
			if lo >= 0xDC00 && lo <= 0xDFFF {
				return 0x10000 + int(u32(hi - 0xD800) << 10) + (lo - 0xDC00), 12
			}
		}
		return none
	}
	return hi, 6
}

// hex4_to_int parses exactly four hexadecimal digits into an int, or none.
fn hex4_to_int(s string) ?int {
	if s.len != 4 {
		return none
	}
	mut v := 0
	for c in s {
		d := if c >= `0` && c <= `9` {
			int(c - `0`)
		} else if c >= `a` && c <= `f` {
			int(c - `a`) + 10
		} else if c >= `A` && c <= `F` {
			int(c - `A`) + 10
		} else {
			return none
		}
		v = v * 16 + d
	}
	return v
}

// skip_json_value returns the index just past a complete JSON value beginning at
// `content[i]` (object, array, string, number, or keyword).
fn skip_json_value(content string, start int) int {
	mut i := start
	n := content.len
	if i >= n {
		return i
	}
	c := content[i]
	if c == `"` {
		_, next := read_json_string_token(content, i)
		return next
	}
	if c == `{` || c == `[` {
		mut depth := 0
		for i < n {
			ch := content[i]
			if ch == `"` {
				_, next := read_json_string_token(content, i)
				i = next
				continue
			}
			if ch == `{` || ch == `[` {
				depth++
			} else if ch == `}` || ch == `]` {
				depth--
				if depth == 0 {
					return i + 1
				}
			}
			i++
		}
		return i
	}
	// number / true / false / null
	for i < n && content[i] != `,` && content[i] != `}` && content[i] != `]`
		&& !json_is_ws(content[i]) {
		i++
	}
	return i
}

// extract_raw_id returns the raw JSON representation of the top-level `id`
// member (e.g. `5`, `"abc"`, or `null`), preserving its exact type so it can be
// echoed verbatim in the response. Returns none ONLY when `id` is absent: a
// present JSON null yields the literal token `null` so the message is treated as
// a request (JSON-RPC permits null ids) and answered with `"id":null`, rather
// than being misclassified as a notification. This is how the server supports
// numeric, string, and null request/cancellation IDs (P0-02) even though the
// typed decoder collapses string ids to 0.
fn extract_raw_id(content string) ?string {
	mut i := content.index('{') or { return none }
	i++
	n := content.len
	for i < n {
		for i < n && (json_is_ws(content[i]) || content[i] == `,`) {
			i++
		}
		if i >= n || content[i] == `}` {
			break
		}
		if content[i] != `"` {
			break
		}
		key, after_key := read_json_string_token(content, i)
		i = after_key
		for i < n && json_is_ws(content[i]) {
			i++
		}
		if i >= n || content[i] != `:` {
			break
		}
		i++
		for i < n && json_is_ws(content[i]) {
			i++
		}
		if key == 'id' {
			// A present null id is returned as the literal `null` (not none) so it
			// is distinguished from an absent id and treated as a request.
			end := skip_json_value(content, i)
			return content[i..end].trim_space()
		}
		i = skip_json_value(content, i)
	}
	return none
}

// content_has_member reports whether the top-level JSON object declares `member`.
fn content_has_member(content string, member string) bool {
	mut i := content.index('{') or { return false }
	i++
	n := content.len
	for i < n {
		for i < n && (json_is_ws(content[i]) || content[i] == `,`) {
			i++
		}
		if i >= n || content[i] == `}` {
			break
		}
		if content[i] != `"` {
			break
		}
		key, after_key := read_json_string_token(content, i)
		i = after_key
		for i < n && json_is_ws(content[i]) {
			i++
		}
		if i >= n || content[i] != `:` {
			break
		}
		i++
		for i < n && json_is_ws(content[i]) {
			i++
		}
		if key == member {
			return true
		}
		i = skip_json_value(content, i)
	}
	return false
}

// is_client_response_message reports whether an inbound message is a response to
// a server-initiated request: it carries an `id` and a `result` or `error`
// member but no `method`. Such messages must be consumed, not dispatched as
// method calls (P0-02).
fn is_client_response_message(content string) bool {
	if content_has_member(content, 'method') {
		return false
	}
	// Detect the id through the escape-decoding parser (request_content_has_id),
	// not a raw `"id"` substring: a response whose id key is unicode-escaped
	// (e.g. {"id":1,"result":null}) must still be recognized and consumed, not
	// dispatched as an empty method (P0-02).
	has_id := request_content_has_id(content)
	return has_id && (content_has_member(content, 'result') || content_has_member(content, 'error'))
}

// note_server_request_response inspects a client's response to a server-initiated
// request. When it is the reply to our watched-files registration, a success
// confirms watchers are active so the timed index refresh can stand down; an
// error (the client rejected registration) or a mismatched id leaves the
// watcher-less refresh fallback on, since no watcher notifications will arrive.
fn (mut app App) note_server_request_response(content string) {
	if app.note_workspace_configuration_response(content) { return }
	if app.note_reference_picker_response(content) { return }
	if app.watched_files_registration_id == '' || app.watched_files_active {
		return
	}
	raw := extract_raw_id(content) or { return }
	if raw != app.watched_files_registration_id {
		return
	}
	if content_has_member(content, 'error') {
		log('VLS: client rejected watched-files registration; keeping timed index refresh')
		return
	}
	app.watched_files_active = true
	log('VLS: watched-files registration acknowledged; watcher events drive index freshness')
}

// inject_raw_id rewrites the first `"id":<value>` in an encoded response so the
// response echoes the request's id with its original type. For numeric ids this
// is a no-op; for string ids it replaces the placeholder `0` written by the
// typed encoder with the quoted string.
fn inject_raw_id(encoded string, raw_id string) string {
	if raw_id == '' {
		return encoded
	}
	key := '"id":'
	idx := encoded.index(key) or { return encoded }
	val_start := idx + key.len
	mut val_end := val_start
	for val_end < encoded.len && encoded[val_end] != `,` && encoded[val_end] != `}` {
		val_end++
	}
	// Numeric ids are the common case and the encoder already wrote them
	// correctly; avoid concatenating a whole copy of the response for a no-op.
	if encoded[val_start..val_end] == raw_id {
		return encoded
	}
	return encoded[..val_start] + raw_id + encoded[val_end..]
}

fn (mut app App) write_response(response Response) {
	content := inject_raw_id(encode_response_payload(response), app.current_request_raw_id)
	app.send_framed(content)
}

fn encode_response_payload(response Response) string {
	mut content := json2.encode(response, escape_unicode: true)
	content = strip_response_sum_type_tags(content)
	if response.result is string {
		if (response.result as string) == 'null' {
			return content.replace('"result":"null"', '"result":null')
		}
	}
	return content
}

// strip_response_sum_type_tags removes V's non-standard `_type` sum-type
// discriminator members from an encoded result payload. LSP/JSON-RPC responses
// must not expose them. This strips the tag for EVERY result variant — including
// array-of-struct variants and any future type — rather than a hardcoded list,
// so a newly added result type can never leak a `_type` field (P1-10). The tag
// value is always a bare V struct name (identifier characters only), so scanning
// to its closing quote is unambiguous.
fn strip_response_sum_type_tags(content string) string {
	needle := '"_type":"'
	if !content.contains(needle) {
		return content
	}
	mut sb := []u8{cap: content.len}
	mut i := 0
	for i < content.len {
		if content[i] == `"` && matches_needle_at(content, i, needle) {
			mut j := i + needle.len
			for j < content.len && content[j] != `"` {
				j++
			}
			member_end := if j < content.len { j + 1 } else { j } // just past closing quote
			if i > 0 && content[i - 1] == `,` {
				// The separating comma was already emitted; drop it.
				sb.delete_last()
				i = member_end
			} else if member_end < content.len && content[member_end] == `,` {
				i = member_end + 1
			} else {
				i = member_end
			}
			continue
		}
		sb << content[i]
		i++
	}
	return sb.bytestr()
}

// matches_needle_at reports whether `needle` occurs in `s` starting at `i`.
fn matches_needle_at(s string, i int, needle string) bool {
	if i + needle.len > s.len {
		return false
	}
	for k in 0 .. needle.len {
		if s[i + k] != needle[k] {
			return false
		}
	}
	return true
}

// framed_notification encodes and frames a notification without touching any
// session or scheduler state. Callers that hold a lock can prepare the bytes
// first and keep only the socket write inside the critical section.
fn framed_notification(notification Notification) string {
	content := json2.encode(notification, escape_unicode: true)
	header := 'Content-Length: ${content.len}\r\n\r\n'
	full_message := '${header}${content}'
	if logging_is_enabled() {
		log('SEND: ${full_message}')
	}
	return full_message
}

fn (mut app App) write_notification(notification Notification) {
	app.write_data(framed_notification(notification))
}

fn (mut app App) accept_shutdown(id int) {
	log('Received shutdown request.')
	// Line-info workers share the compiler pools stopped below. A worker that
	// already registered a pool operation can hold the program-copy lock while
	// pool teardown waits on it, and only this loop can set the flag it polls.
	// Cancel diagnostics before joining so the check holding that lock stops
	// first (see cancel_session_work).
	app.cancel_session_work()
	app.stop_run_commands()
	app.stop_diagnostics_servers()
	app.stop_v3_queries()
	app.stop_index_refresh()
	app.is_shutdown = true
	app.write_response(Response{
		id:     id
		result: 'null'
	})
}

fn (mut app App) write_error_response(response ErrorResponse) {
	// Parse errors have a null id per spec; never echo a (possibly stale) raw id
	// for those. Other errors echo the request's id verbatim.
	mut content := encode_error_response_payload(response)
	if response.error.code != jsonrpc_err_parse_error {
		content = inject_raw_id(content, app.current_request_raw_id)
	}
	app.send_framed(content)
}

fn encode_error_response_payload(response ErrorResponse) string {
	content := json2.encode(response, escape_unicode: true)
	if response.error.code == jsonrpc_err_parse_error {
		return content.replace('"id":0', '"id":null')
	}
	return content
}

fn v_error_to_lsp_diagnostic(e JsonError) LSPDiagnostic {
	// LSP is 0-indexed, the V parser is 1-indexed. LSP positions must be
	// non-negative, so clamp values the compiler may report as 0/negative
	// instead of emitting invalid negative positions (P1-09).
	start_line := if e.line_nr - 1 > 0 { e.line_nr - 1 } else { 0 }
	start_char := if e.col - 1 > 0 { e.col - 1 } else { 0 }
	len := if e.len > 0 { e.len } else { 0 }
	end_char := start_char + len
	severity := match e.level {
		'warning' { 2 }
		'notice' { 3 }
		'hint' { 4 }
		else { 1 }
	}

	// default to Error

	code, tags := derive_diagnostic_code_and_tags(e.message)
	agent_code := if e.error_code != '' {
		e.error_code
	} else {
		agent_error_code_for_message(e.message)
	}
	diagnostic_code := if agent_code != '' { agent_code } else { code or { '' } }
	mut diagnostic_code_opt := ?string(none)
	if diagnostic_code != '' {
		diagnostic_code_opt = diagnostic_code
	}
	mut code_description_opt := ?CodeDescription(none)
	if e.doc_url != '' {
		code_description_opt = CodeDescription{ href: e.doc_url }
	}
	return LSPDiagnostic{
		message:          e.message
		severity:         severity
		source:           'vlang'
		code:             diagnostic_code_opt
		code_description: code_description_opt
		tags:             tags
		range:            LSPRange{
			start: Position{
				line: start_line
				char: start_char
			}
			end:   Position{
				line: start_line
				char: end_char
			}
		}
	}
}

// agent_error_code_for_message maps a V compiler diagnostic message to the stable
// agent diagnostic code used by the compiler's `-agent-errors` output.
fn agent_error_code_for_message(message string) string {
	low := message.to_lower()
	if low.contains('undefined variable') {
		return 'E_CHECK_UNDEFINED_VAR'
	}
	if low.contains('undefined function') || low.contains('undefined ident') {
		return 'E_CHECK_UNDEFINED_IDENT'
	}
	if low.contains('unknown type') {
		return 'E_CHECK_UNKNOWN_TYPE'
	}
	if low.contains('mismatched types') || low.contains('cannot use') {
		return 'E_CHECK_TYPE_MISMATCH'
	}
	if low.contains('expected') && low.contains('type') {
		return 'E_PARSER_EXPECTED_TYPE'
	}
	if low.contains('expected') {
		return 'E_PARSER_EXPECTED'
	}
	if low.contains('unused') {
		return 'E_CHECK_UNUSED'
	}
	return ''
}

// derive_diagnostic_code_and_tags maps a V compiler error message to an optional
// LSP diagnostic code string and an optional list of DiagnosticTag values.
fn derive_diagnostic_code_and_tags(message string) (?string, ?[]int) {
	msg := message.to_lower()
	if msg.contains('unused variable') || msg.contains('declared and not used') {
		return 'unused_variable', [1] // tag 1 = unnecessary
	}
	if msg.contains('unused import') {
		return 'unused_import', [1]
	}
	if msg.contains('deprecated') {
		return 'deprecated', [2] // tag 2 = deprecated
	}
	if msg.contains('undefined') {
		return 'undefined', none
	}
	if msg.contains('type mismatch') || msg.contains('cannot convert') {
		return 'type_mismatch', none
	}
	if msg.contains('unknown module') {
		return 'unknown_module', none
	}
	return none, none
}

fn method_requires_response(method Method) bool {
	return match method {
		.initialize, .completion, .signature_help, .definition, .hover, .declaration,
		.type_definition, .implementation, .references, .rename, .prepare_rename,
		.workspace_symbol, .formatting, .document_symbols, .inlay_hint, .shutdown, .code_action,
		.semantic_tokens, .folding_range, .callhierarchy_prepare, .callhierarchy_incoming,
		.callhierarchy_outgoing, .document_highlight, .selection_range, .semantic_tokens_range,
		.range_formatting, .document_link, .code_lens, .code_lens_resolve, .execute_command,
		.inline_value, .linked_editing_range, .will_create_files, .will_rename_files,
		.will_delete_files, .on_type_formatting, .diagnostic, .workspace_diagnostic {
			true
		}
		.completion_resolve, .workspace_symbol_resolve, .inlay_hint_resolve,
		.semantic_tokens_delta, .typehierarchy_prepare, .typehierarchy_supertypes,
		.typehierarchy_subtypes, .inline_completion {
			true
		}
		else {
			false
		}
	}
}

// method_is_notification_only reports whether `method` is a client→server
// notification that must never receive a response (LSP method contract). `exit`
// is deliberately excluded so the shutdown/exit lifecycle stays robust
// regardless of whether a client mistakenly attaches an id.
fn method_is_notification_only(method Method) bool {
	return match method {
		.initialized, .did_open, .did_change, .did_close, .did_save, .did_change_watched_files,
		.workspace_did_change_configuration, .workspace_did_change_workspace_folders, .set_trace,
		.cancel_request, .will_save, .did_create_files, .did_rename_files, .did_delete_files {
			true
		}
		else {
			false
		}
	}
}

// request_is_cancelled reports whether the request currently being processed was
// cancelled. When its raw id is available, every id type is matched by that
// exact token so numeric values are never narrowed into a colliding int.
fn (app &App) request_is_cancelled(id int) bool {
	raw := app.current_request_raw_id
	if raw != '' {
		return raw in app.cancelled_raw_ids
	}
	return id in app.cancelled_requests
}

// make_request_failed_error_response tells the client why a valid request could
// not be done, such as a rename that would break the program.
fn make_request_failed_error_response(id int, message string) ErrorResponse {
	return ErrorResponse{
		id:    id
		error: ResponseError{
			code:    jsonrpc_err_request_failed
			message: message
		}
	}
}

fn make_invalid_request_error_response(id int, message string) ErrorResponse {
	msg := if message != '' { message } else { 'Invalid request' }
	return ErrorResponse{
		id:    id
		error: ResponseError{
			code:    jsonrpc_err_invalid_request
			message: msg
		}
	}
}

fn make_server_not_initialized_error_response(id int) ErrorResponse {
	return ErrorResponse{
		id:    id
		error: ResponseError{
			code:    jsonrpc_err_server_not_initialized
			message: 'Server not yet initialized'
		}
	}
}

fn make_server_already_initialized_error_response(id int) ErrorResponse {
	return ErrorResponse{
		id:    id
		error: ResponseError{
			code:    jsonrpc_err_invalid_request
			message: 'Server already initialized'
		}
	}
}

fn make_server_shutdown_error_response(id int) ErrorResponse {
	return ErrorResponse{
		id:    id
		error: ResponseError{
			code:    jsonrpc_err_invalid_request
			message: 'Server has been shut down'
		}
	}
}

fn make_cancelled_error_response(id int) ErrorResponse {
	return ErrorResponse{
		id:    id
		error: ResponseError{
			code:    jsonrpc_err_request_cancelled
			message: 'Request cancelled'
		}
	}
}

fn make_parse_error_response(message string) ErrorResponse {
	msg := if message != '' { message } else { 'Invalid JSON' }
	return ErrorResponse{
		id:    0
		error: ResponseError{
			code:    jsonrpc_err_parse_error
			message: msg
		}
	}
}

fn make_method_not_found_error_response(id int, method string) ErrorResponse {
	return ErrorResponse{
		id:    id
		error: ResponseError{
			code:    jsonrpc_err_method_not_found
			message: 'Method not found: ${method}'
		}
	}
}

fn make_invalid_params_error_response(id int, message string) ErrorResponse {
	msg := if message != '' { message } else { 'Invalid params' }
	return ErrorResponse{
		id:    id
		error: ResponseError{
			code:    jsonrpc_err_invalid_params
			message: msg
		}
	}
}

fn make_internal_error_response(id int, message string) ErrorResponse {
	msg := if message != '' { message } else { 'Internal error' }
	return ErrorResponse{
		id:    id
		error: ResponseError{
			code:    jsonrpc_err_internal_error
			message: msg
		}
	}
}

fn validate_request_params(method Method, params_json string) ?string {
	if error := validate_parity_request_params(method, params_json) {
		return error
	}
	match method {
		.initialize {
			params := json2.decode[InitializeParams](params_json) or {
				return 'Invalid initialize params: ${err.msg()}'
			}
			if folders := params.workspace_folders {
				for folder in folders {
					if folder.uri.trim_space() == '' {
						return 'Invalid initialize params: workspaceFolders[i].uri is required'
					}
				}
			}
		}
		.completion, .signature_help, .definition, .hover, .declaration, .type_definition,
		.implementation, .prepare_rename, .document_highlight {
			params := json2.decode[TextDocumentPositionParams](params_json) or {
				return 'Invalid textDocument/position params: ${err.msg()}'
			}
			if params.text_document.uri == '' {
				return 'Missing textDocument.uri'
			}
		}
		.references {
			params := json2.decode[ReferenceParams](params_json) or {
				return 'Invalid references params: ${err.msg()}'
			}
			if params.text_document.uri == '' {
				return 'Missing textDocument.uri'
			}
		}
		.rename {
			params := json2.decode[RenameParams](params_json) or {
				return 'Invalid rename params: ${err.msg()}'
			}
			if params.text_document.uri == '' {
				return 'Missing textDocument.uri'
			}
			if !is_valid_v_identifier_name(params.new_name) {
				return 'Invalid newName'
			}
			// Renaming to a V keyword or builtin would produce uncompilable code.
			if params.new_name in v_keywords || params.new_name in v_builtins {
				return 'newName `${params.new_name}` is a reserved V keyword or builtin'
			}
		}
		.workspace_symbol {
			json2.decode[WorkspaceSymbolParams](params_json) or {
				return 'Invalid workspace/symbol params: ${err.msg()}'
			}
		}
		.formatting {
			params := json2.decode[DocumentFormattingParams](params_json) or {
				return 'Invalid formatting params: ${err.msg()}'
			}
			if params.text_document.uri == '' {
				return 'Missing textDocument.uri'
			}
		}
		.document_symbols {
			params := json2.decode[DocumentSymbolParams](params_json) or {
				return 'Invalid documentSymbol params: ${err.msg()}'
			}
			if params.text_document.uri == '' {
				return 'Missing textDocument.uri'
			}
		}
		.inlay_hint {
			params := json2.decode[InlayHintParams](params_json) or {
				return 'Invalid inlayHint params: ${err.msg()}'
			}
			if params.text_document.uri == '' {
				return 'Missing textDocument.uri'
			}
		}
		.code_action {
			params := json2.decode[CodeActionParams](params_json) or {
				return 'Invalid codeAction params: ${err.msg()}'
			}
			if params.text_document.uri == '' {
				return 'Missing textDocument.uri'
			}
		}
		.semantic_tokens {
			params := json2.decode[SemanticTokensParams](params_json) or {
				return 'Invalid semanticTokens/full params: ${err.msg()}'
			}
			if params.text_document.uri == '' {
				return 'Missing textDocument.uri'
			}
		}
		.folding_range {
			params := json2.decode[FoldingRangeParams](params_json) or {
				return 'Invalid foldingRange params: ${err.msg()}'
			}
			if params.text_document.uri == '' {
				return 'Missing textDocument.uri'
			}
		}
		.callhierarchy_prepare {
			params := json2.decode[PrepareCallHierarchyParams](params_json) or {
				return 'Invalid prepareCallHierarchy params: ${err.msg()}'
			}
			if params.text_document.uri == '' {
				return 'Missing textDocument.uri'
			}
		}
		.callhierarchy_incoming {
			params := json2.decode[CallHierarchyIncomingCallsParams](params_json) or {
				return 'Invalid incomingCalls params: ${err.msg()}'
			}
			if params.item.uri == '' {
				return 'Missing item.uri'
			}
		}
		.callhierarchy_outgoing {
			params := json2.decode[CallHierarchyOutgoingCallsParams](params_json) or {
				return 'Invalid outgoingCalls params: ${err.msg()}'
			}
			if params.item.uri == '' {
				return 'Missing item.uri'
			}
		}
		.selection_range {
			params := json2.decode[SelectionRangeParams](params_json) or {
				return 'Invalid selectionRange params: ${err.msg()}'
			}
			if params.text_document.uri == '' {
				return 'Missing textDocument.uri'
			}
		}
		.semantic_tokens_range {
			params := json2.decode[SemanticTokensRangeParams](params_json) or {
				return 'Invalid semanticTokens/range params: ${err.msg()}'
			}
			if params.text_document.uri == '' {
				return 'Missing textDocument.uri'
			}
		}
		.range_formatting {
			params := json2.decode[DocumentRangeFormattingParams](params_json) or {
				return 'Invalid rangeFormatting params: ${err.msg()}'
			}
			if params.text_document.uri == '' {
				return 'Missing textDocument.uri'
			}
		}
		.document_link {
			params := json2.decode[DocumentLinkParams](params_json) or {
				return 'Invalid documentLink params: ${err.msg()}'
			}
			if params.text_document.uri == '' {
				return 'Missing textDocument.uri'
			}
		}
		.diagnostic {
			params := json2.decode[DocumentDiagnosticParams](params_json) or {
				return 'Invalid textDocument/diagnostic params: ${err.msg()}'
			}
			if params.text_document.uri == '' {
				return 'Missing textDocument.uri'
			}
		}
		.workspace_diagnostic {
			params := json2.decode[WorkspaceDiagnosticParams](params_json) or {
				return 'Invalid workspace/diagnostic params: ${err.msg()}'
			}
		}
		.linked_editing_range {
			params := json2.decode[TextDocumentPositionParams](params_json) or {
				return 'Invalid linkedEditingRange params: ${err.msg()}'
			}
			if params.text_document.uri == '' {
				return 'Missing textDocument.uri'
			}
		}
		.inline_value {
			params := json2.decode[InlineValueParams](params_json) or {
				return 'Invalid inlineValue params: ${err.msg()}'
			}
			if params.text_document.uri == '' {
				return 'Missing textDocument.uri'
			}
		}
		.code_lens {
			params := json2.decode[CodeLensParams](params_json) or {
				return 'Invalid codeLens params: ${err.msg()}'
			}
			if params.text_document.uri == '' {
				return 'Missing textDocument.uri'
			}
		}
		.code_lens_resolve {
			json2.decode[CodeLens](params_json) or {
				return 'Invalid codeLens/resolve params: ${err.msg()}'
			}
		}
		.execute_command {
			json2.decode[ExecuteCommandParams](params_json) or {
				return 'Invalid executeCommand params: ${err.msg()}'
			}
		}
		.on_type_formatting {
			params := json2.decode[OnTypeFormattingParams](params_json) or {
				return 'Invalid onTypeFormatting params: ${err.msg()}'
			}
			if params.text_document.uri == '' {
				return 'Missing textDocument.uri'
			}
		}
		else {}
	}
	return none
}

fn decode_document_change(params_json string) !DidChangeTextDocumentParams {
	params := json2.decode[DidChangeTextDocumentParams](params_json) or {
		return error('Invalid didChange params: ${err.msg()}')
	}
	if params.text_document.uri == '' {
		return error('Missing textDocument.uri')
	}
	return params
}

fn validate_notification_params(method Method, params_json string) ?string {
	if error := validate_file_operation_params(method, params_json) {
		return error
	}
	match method {
		.did_open {
			params := json2.decode[DidOpenTextDocumentParams](params_json) or {
				return 'Invalid didOpen params: ${err.msg()}'
			}
			if params.text_document.uri == '' {
				return 'Missing textDocument.uri'
			}
		}
		.did_change {
			decode_document_change(params_json) or { return err.msg() }
		}
		.did_close {
			params := json2.decode[DidCloseTextDocumentParams](params_json) or {
				return 'Invalid didClose params: ${err.msg()}'
			}
			if params.text_document.uri == '' {
				return 'Missing textDocument.uri'
			}
		}
		.did_save {
			params := json2.decode[DidSaveTextDocumentParams](params_json) or {
				return 'Invalid didSave params: ${err.msg()}'
			}
			if params.text_document.uri == '' {
				return 'Missing textDocument.uri'
			}
		}
		.did_change_watched_files {
			params := json2.decode[DidChangeWatchedFilesParams](params_json) or {
				return 'Invalid didChangeWatchedFiles params: ${err.msg()}'
			}
			for change in params.changes {
				if change.uri == '' {
					return 'Missing changes[i].uri'
				}
			}
		}
		.workspace_did_change_configuration {} // Multiple client shapes are supported.
		.workspace_did_change_workspace_folders {} // Decoded in the handler.
		.initialized, .set_trace, .cancel_request, .exit {}
		else {}
	}
	return none
}

fn is_valid_v_identifier_name(name string) bool {
	t := name.trim_space()
	if t == '' {
		return false
	}
	first := t[0]
	if !is_ident_start(first) {
		return false
	}
	for ch in t {
		if !is_ident_char(ch) {
			return false
		}
	}
	return true
}

// write_raw_notification sends an arbitrary JSON-RPC notification to the client.
// params_json must already be a valid JSON value (object or array).
fn (mut app App) write_raw_notification(method string, params_json string) {
	app.send_framed('{"jsonrpc":"2.0","method":"${method}","params":${params_json}}')
}

// write_raw_request sends an arbitrary JSON-RPC request from the server to the client.
fn (mut app App) write_raw_request(id int, method string, params_json string) {
	app.send_framed('{"jsonrpc":"2.0","id":${id},"method":"${method}","params":${params_json}}')
}

// write_raw_request_without_params sends a request whose LSP method takes no
// params, such as workspace/codeLens/refresh.
fn (mut app App) write_raw_request_without_params(id int, method string) {
	app.send_framed('{"jsonrpc":"2.0","id":${id},"method":"${method}"}')
}

// request_code_lens_refresh asks the client to re-request and re-resolve its
// CodeLens. Reference-lens counts resolve lazily, so a lens answered before the
// background index walk merged would keep its "Find references" fallback for
// the session without this.
fn (mut app App) request_code_lens_refresh() {
	if !app.supports_code_lens_refresh {
		return
	}
	app.write_raw_request_without_params(app.next_request_id, 'workspace/codeLens/refresh')
	app.next_request_id++
}

// send_show_message pushes a window/showMessage notification to the client.
// level: 1=Error, 2=Warning, 3=Info, 4=Log.
fn (mut app App) send_show_message(msg string, level int) {
	params := ShowMessageParams{
		type_:   level
		message: msg
	}
	app.write_raw_notification('window/showMessage', json2.encode(params, escape_unicode: true))
}

// send_log_message pushes a window/logMessage notification to the client.
// level: 1=Error, 2=Warning, 3=Info, 4=Log.
fn (mut app App) send_log_message(msg string, level int) {
	params := LogMessageParams{
		type_:   level
		message: msg
	}
	app.write_raw_notification('window/logMessage', json2.encode(params, escape_unicode: true))
}

// begin_progress sends window/workDoneProgress/create to the client and then
// emits a $/progress begin notification.  Returns the token string so the
// caller can later call report_progress / end_progress with the same token.
fn (mut app App) begin_progress(title string) string {
	if !app.supports_work_done_progress {
		return ''
	}
	token := 'vls-${app.next_request_id}'
	app.next_request_id++
	// Ask the client to create the progress UI.
	create_params := ProgressCreateParams{
		token: token
	}
	app.write_raw_request(app.next_request_id, 'window/workDoneProgress/create', json2.encode(create_params,
		escape_unicode: true
	))
	app.next_request_id++
	// Send the begin payload.
	begin := WorkDoneProgressBegin{
		title: title
	}
	progress_json := '{"token":"${token}","value":${json2.encode(begin, escape_unicode: true)}}'
	app.write_raw_notification('\$/progress', progress_json)
	return token
}

// report_progress sends a $/progress report notification for an active token.
fn (mut app App) report_progress(token string, message string, percentage int) {
	if token == '' || !app.supports_work_done_progress {
		return
	}
	report := WorkDoneProgressReport{
		message:    message
		percentage: percentage
	}
	progress_json := '{"token":"${token}","value":${json2.encode(report, escape_unicode: true)}}'
	app.write_raw_notification('\$/progress', progress_json)
}

// end_progress sends a $/progress end notification to finish a progress sequence.
fn (mut app App) end_progress(token string, message string) {
	if token == '' || !app.supports_work_done_progress {
		return
	}
	end := WorkDoneProgressEnd{
		message: message
	}
	progress_json := '{"token":"${token}","value":${json2.encode(end, escape_unicode: true)}}'
	app.write_raw_notification('\$/progress', progress_json)
}

// on_initialized handles the initialized notification by registering dynamic
// file-watcher capabilities with the client.
fn (mut app App) on_initialized(_ Request) {
	if !app.did_request_workspace_configuration {
		app.request_workspace_configuration()
	}
	// Starting the walk before didOpen would discard the entire first
	// snapshot as soon as the client sends its first buffer.
	if app.open_files.len > 0 && app.index_refresh != none {
		app.ensure_indexed_for_request(app.index_query_dirs())
	}
	if !app.supports_dynamic_watched_files_registration {
		log('VLS: client does not support dynamic watched-files registration; skipping watcher registration')
		return
	}
	if app.sent_watched_files_registration {
		log('VLS: dynamic watched-files registration already sent; skipping duplicate')
		return
	}
	reg_id := app.next_request_id
	reg := RegisterCapabilityRequest{
		id:     reg_id
		params: WatcherRegistrationParams{
			registrations: [
				WatcherRegistration{
					id:               'vls-file-watcher'
					method:           'workspace/didChangeWatchedFiles'
					register_options: WatcherRegisterOptions{
						watchers: [
							FileSystemWatcher{
								glob_pattern: '**/*.v'
							},
							FileSystemWatcher{
								glob_pattern: '**/*.vsh'
							},
						]
					}
				},
			]
		}
	}
	app.next_request_id++
	app.send_framed(json2.encode(reg, escape_unicode: true))
	app.sent_watched_files_registration = true
	app.watched_files_registration_id = reg_id.str()
}

// write_response_or_cancelled sends a cancelled error if the request was
// cancelled while being processed; otherwise it sends the normal response.
fn (mut app App) write_response_or_cancelled(id int, response Response) {
	app.write_response_for(id, app.current_request_raw_id, response)
}

// write_response_for sends `response` for the request whose numeric id is `id`
// and whose raw JSON id is `raw_id`, or a cancelled error for it.
fn (mut app App) write_response_for(id int, raw_id string, response Response) {
	if app.consume_cancelled_request(id, raw_id) {
		app.send_framed(inject_raw_id(encode_error_response_payload(make_cancelled_error_response(id)),
			raw_id))
		return
	}
	// Defensive: catch response/request id mismatches caused by programming errors.
	if response.id != id {
		app.send_framed(inject_raw_id(encode_error_response_payload(make_internal_error_response(id,
			'Response id mismatch: expected ${id}, got ${response.id}')), raw_id))
		return
	}
	app.send_framed(inject_raw_id(encode_response_payload(response), raw_id))
}

fn (mut app App) consume_cancelled_request(id int, raw_id string) bool {
	mut was_cancelled := false
	if raw_id != '' {
		// Consume every request by its exact raw id when it is available.
		if raw_id in app.cancelled_raw_ids {
			app.cancelled_raw_ids.delete(raw_id)
			was_cancelled = true
		}
		return was_cancelled
	}
	if id in app.cancelled_requests {
		app.cancelled_requests.delete(id)
		was_cancelled = true
	}
	return was_cancelled
}

// generation_key returns the cache-invalidation scope for `uri`: its enclosing
// `v.mod` project root, or its immediate directory when the file belongs to no
// project. Keying on the project root (not just `os.dir`) means editing one
// module invalidates diagnostics for sibling modules in the same project that
// import it — otherwise an importer keyed on its own directory would reuse
// diagnostics computed against the imported module's old API (P1-06).
fn (app &App) generation_key(uri string) string {
	mut cache := map[string]string{}
	return app.generation_key_cached(uri, mut cache)
}

// generation_key_cached is the same lookup with an explicit per-notification
// cache. A watcher batch asks for the same handful of project keys many times;
// each uncached lookup walks every ancestor directory checking for v.mod, plus
// a program_root lookup, so the cache removes two stats per ancestor level.
fn (app &App) generation_key_cached(uri string, mut cache map[string]string) string {
	if uri in cache {
		return cache[uri]
	}
	path := uri_to_path(uri)
	root := find_project_root(os.dir(path))
	key := if root != '' {
		root
	} else {
		// Without a v.mod, the project is the program the file belongs to,
		// whose directory also holds the local modules it imports.
		app.program_root(path)
	}
	cache[uri] = key
	return key
}

// bump_generation records a mutation to `uri`, advancing both the global counter
// and the per-project revision. Diagnostic caching keys off the per-project
// revision so that editing one file invalidates cached diagnostics for the whole
// owning project (covering cross-module imports), not every open document (P1-06).
fn (mut app App) bump_generation(uri string) {
	app.bump_generation_for_key(app.generation_key(uri))
}

// bump_generation_for_key advances the same revision when the caller already
// resolved the project key, as the watcher notification does.
fn (mut app App) bump_generation_for_key(key string) {
	app.open_files_generation++
	app.project_generations[key] = app.project_generations[key] + 1
}

// project_generation returns the current revision for the project that owns `uri`.
fn (app &App) project_generation(uri string) int {
	return app.project_generations[app.generation_key(uri)]
}
