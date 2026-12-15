#!/usr/bin/env python3
"""Compare validated LSP features on identical projects with VLS and Velvet."""

import argparse
from collections import defaultdict
from collections.abc import Callable
from dataclasses import dataclass
import itertools
import json
import math
import os
from pathlib import Path
import statistics
import tempfile
import time

from lsp_latency import Client


MAIN = """module main

import math
import benchtools

// main is documented at https://example.org/bench
fn main() {
	count := 1
	result := helper0_0(count)
	worker := Worker{}
	println(count + result + int(math.abs(1)) + benchtools.value())
	println(run_worker(worker))
}

fn run_worker(worker Runner) int {
	return worker.work()
}

interface Runner {
	work() int
}
"""

FORMAT_SOURCE = """module main

fn format_me() int {
	return 1+2
}
"""
FORMAT_RESULT = FORMAT_SOURCE.replace("1+2", "1 + 2")


def active_source(files):
    return MAIN + "".join(
        f"\nfn local{i}(input int) int {{\n\treturn input + {i}\n}}\n"
        for i in range(3 * files if files > 1 else 0)
    )


def pos(line, character=0):
    return {"line": line, "character": character}


def span(start, end):
    return {"start": start, "end": end}


def find(source, needle, offset=0):
    index = source.index(needle) + offset
    return position_at(source, index)


def position_at(source, index):
    return pos(source.count("\n", 0, index), index - source.rfind("\n", 0, index) - 1)


def shared_prefix_size(first, second):
    return next((i for i, (a, b) in enumerate(zip(first, second)) if a != b),
                min(len(first), len(second)))


def items(value):
    return (value.get("items") or []) if isinstance(value, dict) else value or []


def location_at(value, uri, line=None):
    locations = value if isinstance(value, list) else [value] if value else []
    for loc in locations:
        target = loc.get("targetUri", loc.get("uri"))
        area = loc.get("targetSelectionRange", loc.get("range", {}))
        if target == uri and (line is None or area.get("start", {}).get("line") == line):
            return True
    return False


def apply_edits(source, edits):
    def offset(position):
        lines = source.splitlines(keepends=True)
        return sum(len(line) for line in lines[:position["line"]]) + position["character"]

    patches = [(offset(e["range"]["start"]), offset(e["range"]["end"]), e["newText"])
               for e in edits]
    for start, end, replacement in sorted(patches, reverse=True):
        source = source[:start] + replacement + source[end:]
    return source


def fixture(root, files, compiler, cache):
    (root / "v.mod").write_text("Module { name: 'lspbench' }\n")
    (root / ".velvet").mkdir()
    (root / ".velvet/config.toml").write_text(
        f"custom_vroot = {json.dumps(str(compiler.parent))}\n"
        f"custom_cache_dir = {json.dumps(str(cache))}\n"
    )
    (root / "benchtools").mkdir()
    (root / "benchtools/value.v").write_text("module benchtools\n\npub fn value() int {\n\treturn 1\n}\n")
    implementation = (
        "\nstruct Worker {\n\tvalue int\n}\n\n"
        "fn (receiver Worker) work() int {\n\treturn receiver.value\n}\n"
    )
    for n in range(files):
        declarations = "".join(
            f"\nfn helper{n}_{i}(input int) int {{\n\treturn input + {i}\n}}\n"
            for i in range(30)
        )
        (root / f"helpers{n}.v").write_text("module main\n" + declarations + (
            implementation if n == 0 else ""
        ))
    (root / "main.v").write_text(active_source(files))
    (root / "formatting.v").write_text(FORMAT_SOURCE)


@dataclass
class Case:
    label: str
    method: str
    params: dict | Callable
    valid: Callable
    provider: str = ""
    servers: tuple = ("vls", "velvet")


def feature_cases(root, source):
    uri = (root / "main.v").as_uri()
    declaration = (root / "helpers0.v").as_uri()
    doc = {"textDocument": {"uri": uri}}
    full = span(pos(0), pos(source.count("\n")))
    call = {**doc, "position": find(MAIN, "helper0_0", 4)}
    local = {**doc, "position": find(MAIN, "println(count", len("println(co"))}
    main_item = {"name": "main", "kind": 12, "uri": uri, "range": span(
        find(MAIN, "fn main"), find(MAIN, "\n}\n", 2)),
        "selectionRange": span(find(MAIN, "fn main", 3), find(MAIN, "fn main", 7))}
    helper_item = {"name": "helper0_0", "kind": 12, "uri": declaration,
                   "range": span(pos(2), pos(4, 1)), "selectionRange": span(pos(2, 3), pos(2, 12))}
    fmt_doc = {"textDocument": {"uri": (root / "formatting.v").as_uri()},
               "options": {"tabSize": 4, "insertSpaces": False}}
    completion = {**call, "position": find(MAIN, "helper0_0", len("helper0_0")),
                  "context": {"triggerKind": 1}}
    helpers = (root / "helpers0.v").read_text()
    helper_doc = {"textDocument": {"uri": declaration}}
    receiver = {**helper_doc, "position": find(helpers, "(receiver", 3)}
    runner_item = {"name": "Runner", "kind": 11, "uri": uri,
                   "range": span(pos(18), pos(20, 1)), "selectionRange": span(pos(18, 10), pos(18, 16))}
    worker_item = {"name": "Worker", "kind": 23, "uri": declaration,
                   "range": span(pos(122), pos(124, 1)), "selectionRange": span(pos(122, 7), pos(122, 13))}

    def completion_has_helper(value):
        return any(x["label"] == "helper0_0" for x in items(value))

    def formats(value):
        return bool(value) and apply_edits(FORMAT_SOURCE, value) == FORMAT_RESULT

    def completes_current_local(value):
        # This cursor is inside the already complete identifier `count`.
        # Omitting a suggestion that would leave the document unchanged is valid.
        if value is None or value == [] or (isinstance(value, dict) and value.get("items") == []):
            return True
        return any(x.get("insertText") == "unt" for x in items(value))

    def from_response(suffix, params, select):
        return lambda client: select(client.request("textDocument/" + suffix, params))

    hints = {**doc, "range": full}
    lenses = from_response("codeLens", doc, lambda v: v[0])
    tokens = from_response("semanticTokens/full", doc, lambda v: {
        **doc, "previousResultId": v.get("resultId") or v["resultID"],
    })
    main_call_item = from_response("prepareCallHierarchy", {
        **doc, "position": main_item["selectionRange"]["start"],
    }, lambda v: {"item": v[0]})
    helper_call_item = from_response("prepareCallHierarchy", {
        **helper_doc, "position": helper_item["selectionRange"]["start"],
    }, lambda v: {"item": v[0]})
    runner_type_item = from_response("prepareTypeHierarchy", {
        **doc, "position": runner_item["selectionRange"]["start"],
    }, lambda v: {"item": v[0]})
    worker_type_item = from_response("prepareTypeHierarchy", {
        **helper_doc, "position": worker_item["selectionRange"]["start"],
    }, lambda v: {"item": v[0]})

    def method(label, suffix, params, valid, provider="", servers=("vls", "velvet")):
        return Case(label, "textDocument/" + suffix, params, valid, provider, servers)

    cases = [
        method("completion", "completion", completion, completion_has_helper, "completionProvider"),
        method("imported member completion", "completion",
               {**doc, "position": find(MAIN, "math.abs", len("math.abs")),
                "context": {"triggerKind": 1}},
               lambda v: any(x["label"] == "abs" for x in items(v)), "completionProvider"),
        method("hover", "hover", call, lambda v: v and "helper0_0" in str(v.get("contents")),
               "hoverProvider"),
        method("definition", "definition", call, lambda v: location_at(v, declaration, 2),
               "definitionProvider"),
        method("declaration", "declaration", call, lambda v: location_at(v, declaration, 2),
               "declarationProvider"),
        method("type definition", "typeDefinition", {**doc, "position": find(MAIN, "run_worker(worker", 13)},
               lambda v: location_at(v, declaration, 122), "typeDefinitionProvider"),
        method("implementation", "implementation", {**doc, "position": find(MAIN, "interface Runner", 12)},
               lambda v: location_at(v, declaration, 122), "implementationProvider"),
        method("signature help", "signatureHelp", {**doc, "position": find(MAIN, "helper0_0(", 10)},
               lambda v: v and any("helper0_0" in s["label"] for s in v.get("signatures", [])),
               "signatureHelpProvider"),
        method("references", "references", {**local, "context": {"includeDeclaration": False}},
               lambda v: location_at(v, uri, 8) and location_at(v, uri, 10), "referencesProvider"),
        method("cross-file references", "references", {**call, "context": {"includeDeclaration": False}},
               lambda v: location_at(v, uri, 8), "referencesProvider"),
        method("prepare rename", "prepareRename", local, lambda v: v and (
            v.get("placeholder") == "count" or v.get("start", {}).get("line") == 10), "renameProvider"),
        method("rename", "rename", {**local, "newName": "bench_count"},
               lambda v: v and apply_edits(source, v.get("changes", {}).get(uri, [])) ==
               source.replace("count", "bench_count"), "renameProvider"),
        method("cross-file rename", "rename", {**call, "newName": "bench_helper"},
               lambda v: v and all(any(e.get("newText") == "bench_helper" for e in
                                      v.get("changes", {}).get(target, []))
                                   for target in (uri, declaration)), "renameProvider"),
        method("document highlights", "documentHighlight", local, lambda v: v and len(v) >= 2,
               "documentHighlightProvider"),
        method("linked editing", "linkedEditingRange", local, lambda v: v and len(v.get("ranges", [])) >= 2,
               "linkedEditingRangeProvider"),
        method("linked receiver", "linkedEditingRange", receiver,
               lambda v: v and len(v.get("ranges", [])) >= 2, "linkedEditingRangeProvider"),
        method("document symbols", "documentSymbol", doc, lambda v: v and any(
            x["name"] == "main" for x in v), "documentSymbolProvider"),
        Case("workspace symbols", "workspace/symbol", {"query": "helper0_0"},
             lambda v: v and any(x["name"].split(".")[-1] == "helper0_0" for x in v),
             "workspaceSymbolProvider"),
        method("inlay hints", "inlayHint", {**doc, "range": full}, lambda v: v and any(
            "int" in str(x["label"]) and x["position"]["line"] == 7 for x in v), "inlayHintProvider"),
        method("semantic tokens full", "semanticTokens/full", doc,
               lambda v: v and len(v.get("data", [])) >= 5, "semanticTokensProvider"),
        method("semantic tokens range", "semanticTokens/range", {**doc, "range": span(pos(6), pos(11))},
               lambda v: v and len(v.get("data", [])) >= 5, "semanticTokensProvider"),
        method("folding ranges", "foldingRange", doc, lambda v: v and any(
            x["startLine"] == 6 and x["endLine"] >= 11 for x in v), "foldingRangeProvider"),
        method("selection ranges", "selectionRange", {**doc, "positions": [local["position"]]},
               lambda v: v and v[0].get("parent"), "selectionRangeProvider"),
        method("document links", "documentLink", doc,
               lambda v: v and any(x.get("target") == "https://example.org/bench" for x in v),
               "documentLinkProvider", ("vls",)),
        method("code actions", "codeAction", {**doc, "range": full, "context": {
            "diagnostics": [], "only": ["source.organizeImports"]}},
            lambda v: v and any(x.get("kind") == "source.organizeImports" for x in v),
            "codeActionProvider"),
        method("code lens", "codeLens", doc, lambda v: v and any(
            x.get("command", {}).get("command") for x in v), "codeLensProvider"),
        Case("code lens resolve", "codeLens/resolve", lenses,
             lambda v: v and v.get("command", {}).get("command")),
        Case("completion resolve", "completionItem/resolve",
             from_response("completion", completion, lambda v: next(
                 x for x in items(v) if x["label"] == "helper0_0")),
             lambda v: v and v.get("label") == "helper0_0"),
        Case("inlay hint resolve", "inlayHint/resolve",
             from_response("inlayHint", hints, lambda v: v[0]),
             lambda v: v and "label" in v),
        Case("workspace symbol resolve", "workspaceSymbol/resolve",
             lambda client: client.request("workspace/symbol", {"query": "helper0_0"})[0],
             lambda v: v and location_at(v["location"], declaration, 2)),
        method("semantic tokens delta", "semanticTokens/full/delta", tokens,
               lambda v: v and "resultId" in v and isinstance(v.get("edits", []), list)),
        method("inline values", "inlineValue", {**doc, "range": full, "context": {
            "frameId": 1, "stoppedLocation": span(pos(11), pos(11, 10))}},
            lambda v: v and any(x["range"]["start"]["line"] == 7 for x in v)),
        method("inline completion", "inlineCompletion", {**local, "context": {"triggerKind": 1}},
               completes_current_local),
        method("prepare call hierarchy", "prepareCallHierarchy",
               {**doc, "position": main_item["selectionRange"]["start"]},
               lambda v: v and any(x["name"] == "main" for x in v), "callHierarchyProvider"),
        Case("incoming calls", "callHierarchy/incomingCalls", helper_call_item,
             lambda v: v and any(x["from"]["name"] == "main" for x in v), "callHierarchyProvider"),
        Case("outgoing calls", "callHierarchy/outgoingCalls", main_call_item,
             lambda v: v and any(x["to"]["name"] == "helper0_0" for x in v), "callHierarchyProvider"),
        method("prepare type hierarchy", "prepareTypeHierarchy",
               {**doc, "position": find(MAIN, "interface Runner", 12)},
               lambda v: v and any(x["name"] == "Runner" for x in v), "typeHierarchyProvider"),
        Case("type hierarchy supertypes", "typeHierarchy/supertypes", worker_type_item,
             lambda v: v and any(x["name"] == "Runner" for x in v), "typeHierarchyProvider"),
        Case("type hierarchy subtypes", "typeHierarchy/subtypes", runner_type_item,
             lambda v: v and any(x["name"] == "Worker" for x in v), "typeHierarchyProvider"),
        method("formatting", "formatting", fmt_doc, formats, "documentFormattingProvider"),
        method("range formatting", "rangeFormatting", {**fmt_doc, "range": span(pos(3), pos(3, 11))},
               formats, "documentRangeFormattingProvider"),
        method("format on save", "willSaveWaitUntil", {**fmt_doc, "reason": 1}, formats,
               servers=("vls",)),
        method("document diagnostic pull", "diagnostic", doc,
               lambda v: v and v.get("kind") == "full" and isinstance(v.get("items"), list),
               "diagnosticProvider"),
        method("unchanged diagnostic pull", "diagnostic", from_response(
            "diagnostic", doc, lambda v: {**doc, "previousResultId": v["resultId"]}),
            lambda v: v and v.get("kind") == "unchanged", servers=("vls",)),
        Case("workspace diagnostic pull", "workspace/diagnostic", {"previousResultIds": []},
             lambda v: any(x.get("uri") == uri for x in items(v))),
    ]
    return cases


def benchmark(command, server, root, args, log):
    cache = root.parent / "velvet-cache"
    cache.mkdir()
    fixture(root, args.files_current, args.compiler, cache)
    env = {"PATH": str(args.compiler.parent) + os.pathsep + os.environ["PATH"],
           "VEXE": str(args.compiler), "VLS_V_COMMAND": str(args.compiler),
           "VMODULES": str(root.parent / "vmodules")}
    (root.parent / "vmodules").mkdir()
    source = active_source(args.files_current)
    helpers = (root / "helpers0.v").read_text()
    cases = feature_cases(root, source)
    timings = defaultdict(list)
    outcomes = defaultdict(list)
    crashed = set()

    def record(label, start):
        timings[label].append((time.perf_counter_ns() - start) / 1e6)

    def query(case, label=None, started=None):
        nonlocal client, capabilities
        label = label or case.label
        if case.label in crashed:
            return None
        if (server not in case.servers or
                (case.provider and capabilities.get(case.provider) in (None, False))):
            outcomes[label].append("unsupported")
            return None
        try:
            params = case.params(client) if callable(case.params) else case.params
            start = started if started is not None else time.perf_counter_ns()
            value = client.request(case.method, params)
            duration = (time.perf_counter_ns() - start) / 1e6
            if not case.valid(value):
                outcomes[label].append(f"unexpected: {str(value)[:450]}")
                return None
            timings[label].append(duration)
            return value
        except (RuntimeError, TimeoutError, ValueError, TypeError, LookupError, StopIteration) as error:
            outcomes[label].append(str(error))
            return None
        except (EOFError, BrokenPipeError):
            client.close(False)
            outcomes[label].append(f"server exited during {case.method} ({client.process.returncode})")
            crashed.add(case.label)
            client = launch()
            capabilities = initialize()
            open_file("main.v", current, version)
            open_file("helpers0.v", helpers)
            open_file("formatting.v", FORMAT_SOURCE)
            return None

    def open_file(name, source, revision=1):
        client.send("textDocument/didOpen", {"textDocument": {
            "uri": (root / name).as_uri(), "languageId": "v", "version": revision, "text": source,
        }})

    def launch():
        return Client(command, root, log, extra_env=env, timeout=args.timeout)

    def initialize():
        result = client.request("initialize", {
            "processId": os.getpid(), "rootUri": root.as_uri(), "rootPath": str(root),
            "workspaceFolders": [{"uri": root.as_uri(), "name": root.name}],
            "capabilities": {"textDocument": {"publishDiagnostics": {"versionSupport": True}}},
        })
        client.send("initialized", {})
        return result["capabilities"]

    main = root / "main.v"
    version = 1
    current = source

    def change(updated, save=False):
        nonlocal version, current
        version += 1
        start = shared_prefix_size(current, updated)
        suffix = shared_prefix_size(current[start:][::-1], updated[start:][::-1])
        params = {
            "textDocument": {"uri": main.as_uri(), "version": version},
            "contentChanges": [{
                "range": span(position_at(current, start), position_at(current, len(current) - suffix)),
                "text": updated[start:len(updated) - suffix],
            }],
        }
        started = time.perf_counter_ns()
        client.send("textDocument/didChange", params)
        current = updated
        if save:
            main.write_text(updated)
            client.send("textDocument/didSave", {
                "textDocument": {"uri": main.as_uri()}, "text": updated,
            })
        return started

    def diagnostic(label, source, check, save=False):
        start = change(source, save)

        def matches(message):
            if message.get("method") != "textDocument/publishDiagnostics":
                return False
            p = message["params"]
            reported = p.get("version")
            return (p["uri"] == main.as_uri() and (not reported or reported == version)
                    and check(p["diagnostics"]))

        try:
            client.wait_for(matches)
            record(label, start)
            return True
        except TimeoutError as error:
            outcomes[label].append(str(error))
            return False

    def workspace_event(label, event, params, name, expected_uri):
        start = time.perf_counter_ns()
        client.send(event, params)
        found = client.request("workspace/symbol", {"query": name})
        uris = [entry["location"]["uri"] for entry in found or []
                if entry["name"].split(".")[-1] == name]
        if uris == ([expected_uri] if expected_uri else []):
            record(label, start)
            return True
        else:
            outcomes[label].append(f"unexpected workspace symbol locations: {uris}")
            return False

    def file_events(iteration, use_watcher):
        name = f"watched_symbol_{iteration}"
        added = root / f"{name}.v"
        moved = root / f"{name}_moved.v"
        added.write_text(f"module main\n\nfn {name}() {{}}\n")
        created = {"uri": added.as_uri()}
        deleted = {"uri": moved.as_uri()}
        if use_watcher:
            watch = "workspace/didChangeWatchedFiles"
            workspace_event("watched file create", watch, {"changes": [{**created, "type": 1}]},
                            name, added.as_uri())
            added.rename(moved)
            renamed = workspace_event("watched file rename", watch, {"changes": [
                {**deleted, "type": 1}, {**created, "type": 3}]}, name, moved.as_uri())
            moved.unlink()
            if renamed:
                workspace_event("watched file delete", watch, {"changes": [{**deleted, "type": 3}]},
                                name, None)
            else:
                client.send(watch, {"changes": [{**deleted, "type": 3}]})
                outcomes["watched file delete"].append("renamed symbol was never visible")
        else:
            workspace_event("didCreateFiles", "workspace/didCreateFiles", {"files": [created]},
                            name, added.as_uri())
            added.rename(moved)
            renamed = workspace_event("didRenameFiles", "workspace/didRenameFiles", {"files": [{
                "oldUri": added.as_uri(), "newUri": moved.as_uri()}]}, name, moved.as_uri())
            moved.unlink()
            if renamed:
                workspace_event("didDeleteFiles", "workspace/didDeleteFiles", {"files": [deleted]},
                                name, None)
            else:
                client.send("workspace/didDeleteFiles", {"files": [deleted]})
                outcomes["didDeleteFiles"].append("renamed symbol was never visible")

    def execute_command():
        uri = main.as_uri()
        if server == "vls":
            started = time.perf_counter_ns()
            label = "execute run main"
            client.sequence += 1
            client.send("workspace/executeCommand", {"command": "vls.runFile", "arguments": [uri]},
                        client.sequence)
            def completed(message):
                return message.get("method") == "window/showMessage" and (
                    message["params"].get("message") == "vls: Run Main finished successfully.")
        else:
            label = "execute sort imports"
            actions = client.request("textDocument/codeAction", {"textDocument": {"uri": uri},
                "range": span(pos(0), pos(4)), "context": {
                    "diagnostics": [], "only": ["source.organizeImports"]}})
            command = next((x["command"] for x in actions if x.get("command")), None)
            if not command:
                outcomes[label].append("no organize-imports command")
                return
            started = time.perf_counter_ns()
            client.sequence += 1
            client.send("workspace/executeCommand", command, client.sequence)
            def completed(message):
                if message.get("method") != "workspace/applyEdit":
                    return False
                edits = message["params"]["edit"]["changes"].get(uri, [])
                return "import benchtools\nimport math" in apply_edits(source, edits)
        try:
            client.wait_for(completed)
            record(label, started)
        except TimeoutError as error:
            outcomes[label].append(str(error))

    def workspace_folders():
        sibling = root.parent / "second-root"
        sibling.mkdir()
        (sibling / "v.mod").write_text("Module { name: 'second' }\n")
        path = sibling / "found.v"
        path.write_text("module second\n\npub fn second_root_symbol() {}\n")
        folder = {"uri": sibling.as_uri(), "name": "second"}
        event = "workspace/didChangeWorkspaceFolders"
        added = workspace_event("add workspace folder", event,
                                {"event": {"added": [folder], "removed": []}},
                                "second_root_symbol", path.as_uri())
        if added:
            workspace_event("remove workspace folder", event,
                            {"event": {"added": [], "removed": [folder]}}, "second_root_symbol", None)
        else:
            client.send(event, {"event": {"added": [], "removed": [folder]}})
            outcomes["remove workspace folder"].append("added folder's symbol was never visible")

    def document_lifecycle():
        params = {"textDocument": {"uri": (root / "formatting.v").as_uri()}}
        client.send("textDocument/didClose", params)
        client.request("textDocument/documentSymbol", params)
        started = time.perf_counter_ns()
        open_file("formatting.v", FORMAT_SOURCE.replace("format_me", "unsaved_format_me"))
        symbols = client.request("textDocument/documentSymbol", params)
        if symbols and any(x["name"] == "unsaved_format_me" for x in symbols):
            record("open + document symbols", started)
        else:
            outcomes["open + document symbols"].append(f"unexpected symbols: {symbols}")
        started = time.perf_counter_ns()
        client.send("textDocument/didClose", params)
        symbols = client.request("textDocument/documentSymbol", params)
        if symbols and any(x["name"] == "format_me" for x in symbols):
            record("close + disk symbols", started)
        else:
            outcomes["close + disk symbols"].append(f"unexpected symbols: {symbols}")

    start = time.perf_counter_ns()
    client = launch()
    try:
        capabilities = initialize()
        record("initialize", start)
        open_file("main.v", source)
        query(cases[0], "first completion")
        open_file("helpers0.v", helpers)
        open_file("formatting.v", FORMAT_SOURCE)
        for case in cases[1:]:
            query(case, "first " + case.label)
        for _ in range(args.samples):
            for case in cases:
                if timings["first " + case.label]:
                    query(case)

        for edit in range(args.edits):
            for case in cases:
                if (not timings[case.label] or not case.method.startswith("textDocument/")
                        or callable(case.params) or "format" in case.label or "diagnostic" in case.label):
                    continue
                start = change(source.replace("count := 1", f"count := {2 + version % 8}"))
                query(case, "edit + " + case.label, started=start)

            for saved in (False, True):
                prefix = "save + " if saved else "edit + "
                missing = f"missing_{edit}_{int(saved)}"
                line = find(MAIN, "helper0_0")["line"]

                def type_error(diags):
                    return any(d["severity"] == 1 and missing in d["message"]
                               and d["range"]["start"]["line"] == line for d in diags)

                for kind, broken, expected in (
                    ("syntax", source + "}\n", lambda d: any(
                        x["severity"] == 1 and x["range"]["start"]["line"] == source.count("\n")
                        for x in d)),
                    ("type", source.replace("helper0_0(count)", f"helper0_0({missing})"), type_error),
                ):
                    label = prefix + kind + " diagnostic"
                    if not outcomes[label] and diagnostic(label, broken, expected, save=saved):
                        if kind == "type":
                            query(Case(prefix + "type diagnostic pull", "textDocument/diagnostic",
                                       {"textDocument": {"uri": main.as_uri()}},
                                       lambda v: v and expected(v.get("items", []))))
                        diagnostic(prefix + kind + " recovery", source,
                                   lambda d: all(x.get("severity") != 1 for x in d), save=saved)
                    else:
                        change(source, save=saved)
        query(Case("will rename import", "workspace/willRenameFiles", {"files": [{
            "oldUri": (root / "benchtools/value.v").as_uri(),
            "newUri": (root / "renamed/value.v").as_uri(),
        }]}, lambda v: v and "import renamed" in apply_edits(
            source, v.get("changes", {}).get(main.as_uri(), []))))
        for i in range(args.samples):
            file_events(i, True)
            file_events(i + args.samples, False)
        workspace_folders()
        document_lifecycle()
        execute_command()
        return timings, outcomes
    finally:
        client.close(True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--server", nargs=2, metavar=("KIND", "BINARY"),
                        action="append", required=True)
    parser.add_argument("--compiler", type=lambda p: Path(p).resolve(), required=True)
    parser.add_argument("--files", type=int, nargs="+", default=[1, 40])
    parser.add_argument("--samples", type=int, default=15)
    parser.add_argument("--runs", type=int, default=3)
    parser.add_argument("--edits", type=int, default=2)
    parser.add_argument("--timeout", type=float, default=10)
    parser.add_argument("--output", type=Path)
    args = parser.parse_args()
    if any(kind not in ("vls", "velvet") for kind, _ in args.server):
        parser.error("--server KIND must be vls or velvet")
    if min(*args.files, args.samples, args.runs, args.timeout) <= 0 or args.edits < 0:
        parser.error("files, samples, runs and timeout must be positive; edits can be zero")

    report = {}
    for files in args.files:
        print(f"\n{files} sibling files with {30 * files} functions", flush=True)
        args.files_current = files
        records = [(kind, binary, defaultdict(list), defaultdict(list))
                   for kind, binary in args.server]
        for run in range(args.runs):
            for kind, binary, all_timings, all_outcomes in records[::1 if run % 2 == 0 else -1]:
                print(f"  Run {run + 1} {binary}", flush=True)
                with tempfile.TemporaryDirectory(prefix="vls-velvet-") as directory:
                    root = Path(directory).resolve() / "project"
                    root.mkdir()
                    with tempfile.TemporaryFile() as log:
                        try:
                            timings, outcomes = benchmark([str(Path(binary).resolve())], kind, root, args, log)
                        except Exception:
                            log.seek(0)
                            print(log.read().decode(errors="replace")[-8000:])
                            raise
                for label, durations in timings.items():
                    all_timings[label].extend(durations)
                for label, statuses in outcomes.items():
                    all_outcomes[label].extend(statuses)
        print(f"{'Operation':<42}" + "".join(f"{Path(row[1]).name:>25}" for row in records))
        for label in dict.fromkeys(itertools.chain.from_iterable(
            itertools.chain(durations, statuses) for _, _, durations, statuses in records
        )):
            print(f"{label:<42}", end="")
            for _, _, durations, statuses in records:
                data = sorted(durations.get(label, []))
                if data:
                    val = f"{statistics.median(data):.3f} / {data[math.ceil(len(data)*0.95)-1]:.3f}"
                    if statuses.get(label):
                        val += " *"
                else:
                    val = "unsupported" if statuses.get(label) == ["unsupported"] * args.runs else "—"
                print(f"{val:>25}", end="")
            print()
        report[files] = [{"binary": binary, "timings": timings, "outcomes": outcomes}
                         for _, binary, timings, outcomes in records]
    if args.output:
        args.output.write_text(json.dumps(report, indent=2) + "\n")


if __name__ == "__main__":
    main()
