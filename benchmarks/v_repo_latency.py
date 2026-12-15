#!/usr/bin/env python3
"""Measure validated stdio requests against a V checkout on macOS or Linux."""

import argparse
from pathlib import Path
from statistics import median
from threading import Event, Thread
import subprocess
import sys
import tempfile
import time

from lsp_latency import Client


def definition(result, file="os.c.v"):
    locations = result if isinstance(result, list) else [result]
    return any(loc and loc.get("targetUri", loc.get("uri", "")).endswith(f"/vlib/os/{file}")
               for loc in locations)


def completion(result, name="read_file"):
    items = result.get("items") if isinstance(result, dict) else result
    return any(item["label"] == name for item in items or [])


def scanner(result, name="new_scanner", file="v/scanner/scanner.v"):
    return any(item["name"] == name and
               item["location"]["uri"].endswith(f"/vlib/{file}")
               for item in result or [])


def rss(client):
    output = subprocess.check_output(["ps", "-o", "rss=", "-p", str(client.process.pid)])
    return int(output) / 1024


def sample_rss(client, stop, readings):
    while not stop.wait(0.25):
        try:
            readings.append(rss(client))
        except (subprocess.CalledProcessError, ValueError):
            return  # The process exited between samples.


def run(root, server, samples, cache, memory, vary=False, distinct=False):
    path = root / "vlib/os/path_ops.v"
    source = path.read_text()
    line, text = next((i, s) for i, s in enumerate(source.splitlines()) if "read_file(src)" in s)
    document = {"uri": path.as_uri()}
    location = {"textDocument": document, "position": {
        "line": line, "character": text.index("read_file(src)") + len("read_")}}
    workspace = {"query": "new_scanner"}
    requests = [
        ("textDocument/hover", location, lambda r: r and "fn read_file(" in str(r["contents"])),
        ("textDocument/definition", location, definition),
        ("textDocument/completion", location, completion),
        ("textDocument/documentSymbol", {"textDocument": document},
         lambda r: any(item["name"] == "copy_file" for item in r or [])),
        ("workspace/symbol", workspace, scanner),
    ]
    if distinct:
        write = {"textDocument": document, "position": {
            "line": line, "character": text.index("write_file(dst") + len("write_")}}
        other = {
            "textDocument/hover": (write, lambda r: r and "fn write_file(" in str(r["contents"])),
            "textDocument/definition": (write, lambda r: definition(r, "os.v")),
            "textDocument/completion": (write, lambda r: completion(r, "write_file")),
            "workspace/symbol": ({"query": "copy_file"},
                                 lambda r: scanner(r, "copy_file", "os/path_ops.v")),
        }
    print(server, flush=True)
    client = Client([str(server)], root, sys.stderr, timeout=120,
                    extra_env={"VLS_DIAG_CACHE_DIR": cache})
    readings = []
    stop = Event()
    monitor = Thread(target=sample_rss, args=(client, stop, readings), daemon=True)
    if memory:
        monitor.start()
    try:
        reply = client.request("initialize", {
            "processId": None, "rootUri": root.as_uri(),
            "workspaceFolders": [{"uri": root.as_uri(), "name": "v"}], "capabilities": {}})
        providers = [key for key, value in reply["capabilities"].items()
                     if key.endswith("Provider") and value is not None and value is not False]
        print(f"Advertised providers: {len(providers)}", flush=True)
        client.send("initialized", {})
        client.send("textDocument/didOpen", {"textDocument": {
            **document, "text": source, "languageId": "v", "version": 1}})
        # The first workspace response may be partial while indexing runs.
        start = time.perf_counter()
        while not scanner(client.request("workspace/symbol", workspace)):
            if time.perf_counter() - start > 120:
                raise TimeoutError("new_scanner in vlib/v/scanner/scanner.v was never returned")
            time.sleep(0.1)
        print(f"Workspace target found in {time.perf_counter() - start:.3f} s", flush=True)
        for method, params, valid in requests:
            timings = []
            hits = 0
            # Varying a prefix keeps the target. Different identifiers need
            # separate checks so stale replies cannot count as fast hits.
            alternate = params
            alternate_valid = valid
            if distinct:
                alternate, alternate_valid = other.get(method, (params, valid))
            elif vary and "position" in params:
                pos = params["position"]
                alternate = {**params, "position": {**pos, "character": pos["character"] + 1}}
            elif vary and method == "workspace/symbol":
                alternate = {"query": workspace["query"][:-1]}
            for i in range(samples + 1):
                payload = alternate if i % 2 else params
                start = time.perf_counter()
                result = client.request(method, payload)
                timings.append((time.perf_counter() - start) * 1000)
                hits += bool((alternate_valid if i % 2 else valid)(result))
            current = rss(client)
            readings.append(current)
            print(f"{method:30} first {timings[0]:9.3f} ms  warm p50 {median(timings[1:]):9.3f} ms"
                  f"  correct {hits}/{len(timings)}  RSS {current:.1f} MiB", flush=True)
        # Alternate the actual callee at the same position. Include didChange
        # and require each hover to describe the current unsaved buffer.
        edits = []
        hits = 0
        for i in range(samples):
            name = "real_path" if i % 2 == 0 else "read_file"
            updated = source.replace("read_file(src)", "real_path(src)") if i % 2 == 0 else source
            start = time.perf_counter()
            client.send("textDocument/didChange", {
                "textDocument": {**document, "version": i + 2},
                "contentChanges": [{"text": updated}]})
            result = client.request("textDocument/hover", location)
            edits.append((time.perf_counter() - start) * 1000)
            hits += bool(result and f"fn {name}(" in str(result["contents"]))
        print(f"Edit + hover p50 {median(edits):.3f} ms  correct {hits}/{samples}", flush=True)
        if memory:
            current = rss(client)
            readings.append(current)
            print(f"Highest sampled RSS {max(readings):.1f} MiB, after edits {current:.1f} MiB")
    finally:
        if memory:
            stop.set()
            monitor.join()
        client.close(False)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    parser.add_argument("servers", nargs="+", type=Path)
    parser.add_argument("--samples", type=int, default=10)
    parser.add_argument("--memory", action="store_true",
                        help="Also sample server RSS every 250 ms and after the edit loop")
    variation = parser.add_mutually_exclusive_group()
    variation.add_argument("--distinct", action="store_true",
                           help="Alternate different identifiers and unrelated workspace queries")
    variation.add_argument("--vary", action="store_true",
                           help="Alternate two positions and workspace prefixes between requests")
    args = parser.parse_args()
    if args.samples < 1:
        parser.error("--samples must be positive")
    for binary in args.servers:
        with tempfile.TemporaryDirectory() as directory:
            run(args.root.resolve(), binary.resolve(), args.samples, directory,
                args.memory, args.vary, args.distinct)
