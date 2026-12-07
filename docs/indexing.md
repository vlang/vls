# Optional parallel indexing and persistent source cache

VLS can parse independent source files in parallel and reuse parsed source-index entries across
sessions. Both features are opt-in. Without these options, serial parsing and in-memory indexing
remain the default.

## Enable the features

Set environment variables before starting the language server:

```sh
export VLS_INDEX_WORKERS=4
export VLS_INDEX_CACHE_DIR=/absolute/path/to/cache
vls
```

In PowerShell:

```powershell
$env:VLS_INDEX_WORKERS = '4'
$env:VLS_INDEX_CACHE_DIR = 'C:\path\to\cache'
vls
```

| Variable | Default | Behavior |
| --- | --- | --- |
| `VLS_INDEX_WORKERS` | `1` | Parser workers per project walk; capped at eight. |
| `VLS_INDEX_CACHE_DIR` | Unset | Enables persistence in a dedicated cache subdirectory. |

Unset, empty, zero or invalid worker counts select one worker. Counts above eight select eight.
The options are independent: parallel parsing works without persistence, and persistence works
with one parser worker. More workers can increase peak memory use. Choose a count appropriate for
the machine and workload; this feature does not imply a measured speedup for every project.

The namespace is `<VLS_INDEX_CACHE_DIR>/vls-source-index-v1`. It is flat and contains
content-addressed JSON records plus a writer-lock sidecar. The namespace is excluded from source
walks. Restart VLS to change its environment configuration.

## What runs in parallel

The existing refresh coordinator discovers files, applies workspace/file/byte bounds, and reads
authoritative source snapshots. It submits at most one file per worker in each batch. Workers
independently parse those immutable snapshots, or decode matching cached entries, and return
results through bounded channels. Every worker is joined before its walk completes.

Workers do not mutate `App`, the live symbol index, open buffers or workspace configuration.
The coordinator collects results; the request thread publishes a completed background refresh.
The request thread also publishes synchronous walks used by operations requiring a complete
index. Encoding, worker count, cache settings, workspace roots and walk limits are captured in
the refresh job before parsing starts.

Adding a new workspace folder performs its initial bounded walk before the next request, so its
symbols are immediately visible. Routine refreshes of existing folders remain asynchronous.

Parallel parsing applies to recursive project walks, including initial indexing and refreshes.
Targeted single-file and shallow-module lookups retain their existing scheduling and can reuse
the persistent cache. Existing source-file, project-byte and total-entry limits still apply.
A partial walk remains incomplete, so features requiring complete references continue to refuse
incomplete results.

Both recursive and shallow discovery include `.v` and `.vsh` sources, and file watching registers
both extensions. `.vv` files are not added to unopened-file discovery. Scripts remain standalone
program scopes: workspace symbols can show their declarations, but unrelated scripts do not
contribute module completions or type relationships to each other or to ordinary module files.

## What is persisted

Each record contains one file's document symbols, leading documentation, module completion items
and conditional-declaration metadata. It does not contain a compiler program, compiler type
table, compiler diagnostics or an editable syntax tree. The separate diagnostics cache continues
to serve compiler checks.

A record is identified by all of the following:

- The source-index format version and parser identity.
- The canonical project root and canonical source-file path.
- The negotiated LSP position encoding.
- A SHA-256 fingerprint of the complete source text, plus its byte size.

Parser identity includes the VLS version, source-index schema version and executable build
metadata. A rebuild or schema change invalidates prior records. A cache miss, invalid record or
unavailable cache falls back to normal source parsing.

Source content is read and fingerprinted before a cache lookup. This detects same-sized edits
even when modification time was preserved. A different project, path, position encoding or parser
version cannot reuse another entry. The envelope is checked again after decoding; its stored
fingerprint must agree with the current source.

Open buffers always take precedence. They are parsed from memory and never persisted as disk
entries. Alternative URI spellings for the same physical file are matched to the open buffer.
Before a parallel or cached background result is published, its source bytes are checked again.
A file edited or deleted during refresh is rejected and the scope is scheduled for another
refresh. Existing generation checks also reject results superseded by editor/watcher events or
workspace removal.

Old content-addressed records may remain until eviction or cleanup. They do not add files to a
project or resurrect deleted symbols: current filesystem discovery and source bytes determine
which entries can be used.

## Bounds and publication

The cache accepts records up to 4 MiB and retains at most 4,096 records or 128 MiB per namespace.
The existing 2 MiB source-file limit applies before parsing. The coordinator evicts the oldest
verified records when necessary. Corrupt, unrelated and unrecognized files are never evicted.
If those files consume the budget, new persistence is skipped and indexing still works.

Only one writer holds a namespace's operating-system lock at a time. A busy writer lock does not
block indexing: the other process continues with reads and parsing. Writes use a temporary file
in the same directory followed by an atomic rename to the immutable, content-addressed name.
Readers therefore see a complete old record, a complete new record, or a cache miss. The writer
lock is released when the walk completes; its sidecar remains for future processes.

The cache rejects a symlink namespace and symlink records. A cache error never prevents source
parsing. Filesystem space and permissions still determine whether persistence can be used.

## Inspect and clear the cache

With the same environment as the language server, run:

```sh
vls doctor --json
vls clear-cache --json
```

`doctor` reports whether source caching is enabled, the namespace directory, and the verified
record count and bytes. It does not create a cache. `clear-cache` handles the diagnostics and
source-index namespaces separately. It removes only recognized regular records, nonrecursively;
unrecognized files, nested directories, symlinks and the writer-lock sidecar remain untouched.
Run it while VLS is stopped if no new records should be written during cleanup.

When the opt-in variable is unset, these tools also recognize the default source-index namespace
under the platform cache directory. That lookup does not enable persistence. Clearing files does
not invalidate an already running server's in-memory index; restarting starts a fresh session.

With performance logging enabled, recursive refresh logs include parsed-file count, persistent
cache hits and parser-worker count. These counters help distinguish a cold parse from a cache
reuse without making elapsed-time guarantees.

This adds parallel parsing and persistence to VLS's existing source-symbol index. It does not
replace that index with a compiler-backed syntax-tree architecture.
