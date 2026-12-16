// Standalone LSP smoke test for the vls server binary.
//
// It boots the real binary over stdio and drives the session every editor
// performs: initialize -> initialized -> textDocument/didOpen ->
// textDocument/publishDiagnostics -> textDocument/hover ->
// textDocument/didChange -> shutdown -> exit. Any protocol violation, any
// unexpected frame, or a non-zero exit code fails loudly.
//
// Run it (needs V on PATH so the child finds the V compiler):
//
//	v run smoke/ -- ./vls(.exe)
//
// The binary path may also come from VLS_SMOKE_VLS. When VLS_SMOKE_V is set,
// the child resolves its compiler from VLS_V_COMMAND pointing at it; otherwise
// the child inherits PATH.
module main

import json2
import os
import time

const diag_deadline_ms = 180000
const resp_deadline_ms = 60000
const exit_deadline_ms = 10000

struct SmokeConn {
mut:
	child &os.Process
	buf   string
}

fn fail(mut conn SmokeConn, msg string) {
	eprintln('SMOKE FAIL: ${msg}')
	tail := conn.buf
	if tail.len > 2000 {
		eprintln('--- trailing stdout ---')
		eprintln(tail[tail.len - 2000..])
	}
	eprintln('--- trailing stderr ---')
	eprintln(conn.child.stderr_read())
	conn.child.signal_kill()
	conn.child.wait()
	conn.child.close()
	exit(1)
}

fn send(mut conn SmokeConn, body string) {
	conn.child.stdin_write('Content-Length: ${body.len}\r\n\r\n${body}')
}

// next_frame returns the next LSP body, waiting up to deadline_ms. Frames
// that do not match are left to read_frame_matching; this one just frames.
fn read_frame(mut conn SmokeConn, deadline_ms int) string {
	start := time.now().unix_milli()
	for {
		if idx := conn.buf.index('\r\n\r\n') {
			header := conn.buf[..idx]
			body_start := idx + 4
			for line in header.split_into_lines() {
				lower := line.to_lower()
				if lower.starts_with('content-length:') {
					want := lower.all_after(':').trim_space().int()
					if want < 0 || want > 64 * 1024 * 1024 {
						fail(mut conn, 'absurd Content-Length ${want}')
					}
					if conn.buf.len >= body_start + want {
						body := conn.buf[body_start..body_start + want]
						conn.buf = conn.buf[body_start + want..]
						return body
					}
					break
				}
			}
		}
		if time.now().unix_milli() - start > deadline_ms {
			fail(mut conn, 'timed out waiting for a frame')
		}
		time.sleep(20 * time.millisecond)
		chunk := conn.child.stdout_read()
		if chunk == '' {
			continue
		}
		conn.buf += chunk
	}
	return ''
}

// read_frame_matching consumes frames until `want` returns true for one, or
// the deadline passes. Server-to-client requests (registerCapability and
// workDoneProgress/create) are skipped: the smoke answers none of them.
fn read_frame_matching(mut conn SmokeConn, deadline_ms int, want fn (string) bool) string {
	start := time.now().unix_milli()
	for {
		left := deadline_ms - int(time.now().unix_milli() - start)
		if left <= 0 {
			fail(mut conn, 'timed out waiting for a matching frame')
		}
		body := read_frame(mut conn, left)
		if want(body) {
			return body
		}
	}
	return ''
}

// RpcMessage is the subset of a JSON-RPC envelope the smoke needs to tell a
// response apart from a server-to-client request.
struct RpcMessage {
	id     int
	method string
}

// is_response_with_id reports whether body is a JSON-RPC response carrying
// exactly id. Server-to-client requests carry an id too, so require an empty
// method: a request with id 1 must never pass for the initialize response.
// This client only sends integer ids, so a frame with a string id cannot be
// an answer to it and is skipped.
fn is_response_with_id(body string, id int) bool {
	msg := json2.decode[RpcMessage](body) or { return false }
	return msg.id == id && msg.method == ''
}

// wait_for_exit waits at most deadline_ms for the child to end after exit, then
// reaps it and returns its code. Without the bound a server that acknowledges
// shutdown but never exits would hang the smoke until the CI step timeout.
fn wait_for_exit(mut conn SmokeConn, deadline_ms int) int {
	start := time.now().unix_milli()
	for conn.child.is_alive() {
		if time.now().unix_milli() - start > deadline_ms {
			conn.child.signal_kill()
			conn.child.wait()
			conn.child.close()
			eprintln('SMOKE FAIL: server still running ${deadline_ms} ms after exit')
			exit(1)
		}
		time.sleep(20 * time.millisecond)
	}
	// On Unix the is_alive poll reaps the child; on Windows it does not, so
	// wait reaps it here. wait is a no-op once the status is final.
	conn.child.wait()
	code := conn.child.code
	conn.child.close()
	return code
}

fn smoke_main() {
	// `v run` passes a `--` separator through on some toolchains; skip it.
	mut argi := 1
	for argi < os.args.len && os.args[argi] == '--' {
		argi++
	}
	mut bin := if argi < os.args.len { os.args[argi] } else { os.getenv('VLS_SMOKE_VLS') }
	if bin == '' {
		eprintln('usage: v run smoke/ -- <vls-binary>')
		exit(2)
	}
	$if windows {
		if !os.is_file(bin) && os.is_file(bin + '.exe') {
			bin += '.exe'
		}
	}
	if !os.exists(bin) {
		eprintln('smoke: no such vls binary: ${bin}')
		exit(2)
	}
	work := os.join_path(os.temp_dir(), 'vls_smoke_${os.getpid()}')
	os.mkdir_all(work) or {
		eprintln('smoke: cannot mkdir ${work}: ${err}')
		exit(2)
	}
	defer {
		os.rmdir_all(work) or {}
	}
	main_v := os.join_path(work, 'main.v')
	os.write_file(main_v, "module main\n\nfn main() {\n\tprintln('hi')\n}\n") or {
		eprintln('smoke: cannot write fixture: ${err}')
		exit(2)
	}
	mut root_uri := 'file://' + work.replace('\\', '/')
	if !root_uri.starts_with('file:///') {
		root_uri = 'file:///' + root_uri.all_after('file://')
	}
	doc_uri := root_uri + '/main.v'

	mut child := os.new_process(bin)
	child.set_redirect_stdio()
	// The child resolves its V compiler from VLS_V_COMMAND; the smoke's own
	// environment is inherited, so setting it there applies VLS_SMOKE_V.
	if smoke_v := os.getenv_opt('VLS_SMOKE_V') {
		os.setenv('VLS_V_COMMAND', smoke_v, true)
	}
	child.run()
	mut conn := SmokeConn{
		child: child
	}

	// 1. initialize: the server must answer with its capabilities and name.
	send(mut conn, '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"processId":null,"rootUri":"${root_uri}","capabilities":{}}}')
	init := read_frame_matching(mut conn, resp_deadline_ms, fn (body string) bool {
		return is_response_with_id(body, 1)
	})
	if !init.contains('"serverInfo"') || !init.contains('"vls"') {
		fail(mut conn, 'initialize answered without serverInfo/vls: ${init}')
	}
	if !init.contains('"textDocumentSync"') {
		fail(mut conn, 'initialize answered without textDocumentSync: ${init}')
	}
	println('smoke: initialize ok')

	// 2. initialized, then didOpen: the server must publish diagnostics.
	send(mut conn, '{"jsonrpc":"2.0","method":"initialized","params":{}}')
	open_text := "module main\\n\\nfn main() {\\n\\tprintln('hi')\\n}\\n"
	send(mut conn, '{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"${doc_uri}","languageId":"v","version":1,"text":"${open_text}"}}}')
	diag := read_frame_matching(mut conn, diag_deadline_ms, fn [doc_uri] (body string) bool {
		return body.contains('"method":"textDocument/publishDiagnostics"')
			&& body.contains(doc_uri)
	})
	if !diag.contains('"diagnostics"') {
		fail(mut conn, 'publishDiagnostics had no diagnostics array: ${diag}')
	}
	println('smoke: didOpen/publishDiagnostics ok')

	// 3. hover over `println`: any well-formed answer proves the request path.
	send(mut conn, '{"jsonrpc":"2.0","id":2,"method":"textDocument/hover","params":{"textDocument":{"uri":"${doc_uri}"},"position":{"line":3,"character":6}}}')
	hover := read_frame_matching(mut conn, resp_deadline_ms, fn (body string) bool {
		return is_response_with_id(body, 2)
	})
	if !hover.contains('"result"') {
		fail(mut conn, 'hover answered without a result: ${hover}')
	}
	println('smoke: hover ok')

	// 4. didChange, then a clean shutdown: result null and exit code 0.
	changed := "module main\\n\\nfn main() {\\n\\tprintln('hello')\\n}\\n"
	send(mut conn, '{"jsonrpc":"2.0","method":"textDocument/didChange","params":{"textDocument":{"uri":"${doc_uri}","version":2},"contentChanges":[{"text":"${changed}"}]}}')
	send(mut conn, '{"jsonrpc":"2.0","id":3,"method":"shutdown","params":null}')
	down := read_frame_matching(mut conn, resp_deadline_ms, fn (body string) bool {
		return is_response_with_id(body, 3)
	})
	if !down.contains('"result":null') {
		fail(mut conn, 'shutdown answered without null result: ${down}')
	}
	send(mut conn, '{"jsonrpc":"2.0","method":"exit","params":null}')
	code := wait_for_exit(mut conn, exit_deadline_ms)
	if code != 0 {
		eprintln('SMOKE FAIL: exit code ${code} after clean shutdown')
		exit(1)
	}
	println('smoke: shutdown+exit ok (code 0)')
	println('SMOKE PASS')
}

fn main() {
	smoke_main()
}
