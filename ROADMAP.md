# VLS roadmap — from gopls / rust-analyzer / zls comparison

Decisions (2026-10-08): foundation first, support a V version
range (not lockstep), aim for full gopls-grade refactors last.
See COMPARISON.md for the evidence behind each phase.

## Phase 0 — baselines (current)

Add opt-in timing logs, no behavior change by default.
Set `VLS_PERF_LOG=1` to collect numbers.

- `request method=<m> elapsed_ms=<n>` per position request.
- `diagnostics uri=<u> elapsed_ms=<n>` per diagnostics job.
- Collect p50/p95 on 3 repos (self, small app, vlib-heavy)
  before any Phase 1 change. Record below.

Baselines (`VLS_PERF_LOG=1`, sampler sleeps 8s between
edits; first sample cold, rest warm; loaded box):

- small (16-line file, own project): completion warm 3-112ms,
  diagnostics warm 250-310ms (cold 2184ms)
- medium (main.v, vls project): completion warm 22-140ms,
  diagnostics warm 1528-1625ms (cold 5102ms)
- heavy (handlers.v, vls project): completion warm 63-205ms,
  diagnostics warm 1580-1694ms (cold 5059ms)

Reading: diagnostics cost is project-size dominated — a
one-line edit re-checks the whole program (~1.6s warm for
vls itself). That is the Phase 1 target.

## Phase 1a — done (2026-10-08): fast/slow tiers

Every edit schedules two jobs: fast (index-only unknown-import
check, 150ms debounce) and slow (full compiler check, 800ms
debounce). The slow answer replaces the fast one; a fast error
the slow check drops is cleared by the replacement publish.
Empty fast answers publish nothing, so clean files see zero
extra traffic. New code: fast_diagnostics.v, tiered scheduler.

Measured (`Temp/opencode/vls-sample.py`, fixed harness):

- bad import: fast 0-28ms (`unknown module`, quickfix-ready),
  slow ~1.1s (full compiler errors) right after, every edit.
- clean files: fast finds nothing, slow unchanged
  (small 315-358ms, vls project ~1.5-1.6s).
- Server-mode note: with the diagnostics server on, the first
  check pays ~2s server start + builtin parse; with
  `VLS_DIAGNOSTICS_SERVER=off` the first check was 285ms and
  warm checks identical (~270ms). Server value is unproven
  for small projects; revisit in Phase 1b.

Harness lesson: the first sampler never drained stdout, so the
~4KB pipe filled mid-run and the server blocked mid-write —
whole edits "vanished". Discard any run whose message count
disagrees with the protocol; the sampler now drains
continuously into a file.

## Phase 1b — done (2026-10-08): persistent fingerprint cache

`run_v_check` fingerprints the program (compiler id + sorted
per-file content hashes, buffers winning over disk) before touching
the overlay or the compiler. Identical states reuse the answer from
memory, or from a per-program JSON file under the OS cache dir,
across restarts. New code: diag_cache.v. Two adjacent fixes fell out:
a missing compiler panicked the spawn path (now an ordinary error
result), and the disk save first keyed on a different root than the
load (unified on the program dir).

Measured: reopening this repo unchanged serves diagnostics in ~15ms
from disk instead of ~5s cold (~340x). Clean-file traffic unchanged.

## Phase 1c — done: pooled line-info and fast parse errors

- `run_v_line_info_once` answers from the shared diagnostics-server
  pool first (same copy the slow check uses), with a one-shot fallback.
- Fast tier also reports certain parse errors (stray closers,
  unclosed delimiters/strings/comments at EOF); mid-keystroke
  states stay silent.
- Compiler stubs cover direct answers, automatic launcher fallback,
  and definitive query refusals while diagnostics continue to work.

## Phase 1 — what remains

Of the four items this carried, three are done and were recorded
above: the fast/slow split is Phase 1a, the compat matrix is Phase
1c, and per-request cancellation plus the completion budget are in
the tree — a bounded set of cancelled request ids checked by the
handlers and `call_hierarchy`, `scheduler.cancel`, and tests. What
stands is the one item the fingerprint cache above does not cover:

- **Export-summary cache with importer-only re-check.** The cache
  reuses an answer for a program that has not changed; it does not
  avoid re-checking a program whose *importers* changed exports
  only. That is real incrementality and it is the gap COMPARISON.md
  records against export summaries, Salsa and per-module units.

## Optimization pass (2026-10-10)

Measured on this host: parallelism is NOT the lever (read+hash tops out
at 1.54x with 3 threads and degrades past that, because the OS filter
stack owns the cost). Avoidance is: `os.stat` runs at 109,000 files/s
against 11,000 for read+hash, a 10x lever.

Done:

- Project `.v` listing reused for 2s; dropped by a create/delete
  watcher event or an open file (a new file must not be invisible
  for the TTL — pinned by a test).
- Content hashes gated on (size, inode, mtime); an unchanged file
  is never re-read.
- Open buffers looked up in one map instead of a scan per candidate.
- Job snapshot cloned once per mutation, not twice per URI.
- Disk cache holds one state per program, not one entry per file,
  which also fixes the 2 MiB cap being reached at ~7 files, after
  which saving silently stopped and the cache was dead.
- A waiting slow check is rushed when a compiler request arrives.
- Hover and the definition family answer from the index while a
  check is in flight, then follow up on the same request id.
- Index refresh runs in the background; requests answer from the
  index as it stands.
- Rename's before/after checks go through the warm server.
- The program copy is built and synced at save time, so the check
  after it and the next question both reuse it.
- Hover lists struct fields and enum variants, shows a variant's
  value, and links a declaration in another file.

Measured and dropped: raising the main loop's thread priority on
Windows, as rust-analyzer does. Built both variants and measured
interleaved (128 completion samples per variant, 124-126 hover):
completion p50 56 vs 52ms, p95 102 vs 103ms — noise, and hover,
which is pure main-loop work, showed nothing (p50 3 vs 3). The task
that would have shown a win (a completion spends ~53 of its ~56ms
blocked on the compiler) is exactly the one a thread priority
cannot help, so the code was deleted rather than shipped behind a
flag.

Also not done: splitting the diagnostics worker into
latency/background intents (queue position only; the copy lock is
what actually blocks a hover).

- Fuzzy workspace symbols (trigram index): DONE — per-symbol
  trigram caches in index entries, overlap then match-class
  ranking, case/underscore insensitive, capped per symbol.
- Granular inlay-hint toggles, conservative defaults: DONE —
  `vls.inlayHints.variableTypes` / `.parameterNames`, both
  default on, runtime toggle, no restart.

## Phase 3 — refactors

- Safe rename: DONE — refuses names already live in the
  enclosing scope (locals, parameters, import aliases, outer
  scopes a nested reference would capture) and names that are
  members of an interface, naming the conflict.
- Fill struct literal quickfix: DONE (assists.v) — missing
  fields added with zero values, existing ones untouched;
  skipped for unknown types and complete literals.
- Extract variable / inline variable: DONE (assists.v) — both
  pure text edits with purity gates; inline requires a
  single-assignment local.
- Implement missing interface members: DONE (implement_members.v)
  — offered when exactly one interface of the module is a superset
  of the struct's methods; stubs carry the interface member's
  signature and a zero value for its return type.
- Extract to a new file: DONE (extract_to_file.v) — a selected
  declaration moves into a module of its own, the `import` lands
  via import_spot, and the name collision falls back beside it.
- Structural search and replace: DONE (ssr.v) — a rule written as
  a comment on the line the selection starts on, `pattern ==>>`
  `template`, with `$name` placeholders carrying the text they
  matched. Every match is inside the selection, and the preview is
  the edit set itself. The rule is refused as a whole, naming the
  reason, when any match sits in a `$if`/`$else` branch (where
  `} $else {` closes one branch and opens the next on a line), starts
  inside or spans a `${...}` interpolation, sits inside an `@[...]`
  attribute, or starts where V writes a type — a struct field's type
  (an `@[json: ...]` annotation after it included), a generic
  argument, an annotation, or a return type. An escaped `\${` and a
  backtick string hold text rather than an interpolation, so a match
  there is an ordinary one. The placeholder's own precedence decides
  parentheses in the render, because there is no parser to re-read
  the result with. Deliberately absent: typed wildcards, rules that
  span files, and declaration-shape rewrites.

## Phase 4 — build / config UX: DONE

`defines` reaches the check path (editor settings > project
`vls.json` > `VLS_DEFINES`), so code behind `$if flag` is checked
without starting the editor with `VFLAGS=-d flag`. Defines are
salted into the diagnostics fingerprint so a cached answer never
survives a change of defines. `v fmt`, hover and completion run
without them, as before. `vls.json` is cached per project root,
dropped on a watched change, and drops that project's cached
diagnostics.

## Phase 5 — finish or drop stubs: DONE

Advertised now they are implemented and tested: range formatting
(emits a hunk only inside the requested range), inline values
(type of a `:=` literal). Linked editing was same-line text
matching — replaced with the occurrence set a rename would edit,
across files, and advertised. On-type formatting stays
unadvertised by design (would run `v fmt` per keystroke);
file-operation hooks and willSave remain unadvertised no-ops.

## Phase 6 — lifetime syntax and ownership mode (2026-11-30)

Compiler audit: both installed compilers report V 0.5.2 (`74b400b`).
Their parser consumes `^a` lifetime annotations (`consume_lifetime_type_param`
in `vlib/v/parser/parser.v`); a `.lifetime` token and `'a` spelling are not
in either checkout. The fixture from the brief (`read['a]()`) does not
compile on them. VLS therefore accepts **both** `^a` and `'a` so it keeps
working across versions instead of locking to one revision.

One shared helper (`vsyntax.v`) decides where an apostrophe is a lifetime
and where it is a string. It is used by every scanner that masks source:
index, completion, fast diagnostics, assists and the fingerprint sketch.
`^` stays XOR outside type positions. New tests: `lifetime_test.v`

Ownership is opt-in via editor settings, `vls.json`, or `VLS_OWNERSHIP`.
The check passes the real `-ownership` flag and salts the fingerprint, so
ownership results never share a cache entry with normal checks.

## Phase 7 — hover latency: measured fix (2026-11-30)

Baseline (`python benchmarks/lsp_latency.py --only v --vls ./vls.exe --files
1 10 --samples 8 --edits 2 --runs 1`, this host):

- hover p50/p95: 434.52/749.80 ms (1 sibling), 235.17/362.63 ms (10)
- edit + hover p50/p95: 359.81/444.17 ms, 211.16/237.45 ms

Root cause: `find_doc_comment_for_symbol` called
`search_doc_in_vlib_dir`, which walks and re-reads **every** `.v` file in
`vlib/builtin` on every hover, on the request thread. The answer was
usually empty. A per-directory symbol/doc index (`vlib_doc_cache`) is now
built once and reused; the uncached form remains for tests.

After (same harness, samples 10):

- hover p50/p95: 4.73/115.78 ms (1), 4.60/74.86 ms (10). The cold sample
  that builds the index is the p95; warm hover is ~4.6 ms.
- edit + hover p50/p95: 4.54/4.67 ms, 3.81/3.96 ms
- completion p50/p95: 6.09/16.99 ms, 3.56/5.37 ms
- definition p50/p95: 1.49/21.08 ms, 1.88/3.23 ms

With 30 samples (so the single cold build is not the p95):

- hover p50/p95: 3.89/6.14 ms (1 sibling), 3.92/11.63 ms (10)
- completion p50/p95: 4.85/17.67 ms, 3.94/8.54 ms
- definition p50/p95: 1.21/2.09 ms, 1.67/2.72 ms

Every interactive target is now met except cold completion (~52-103 ms),
which does an index scan and compiler query on an uninitialized server.

A focused probe measured warm hover 95-131 ms before and 5.3-5.5 ms after.
No compiler work was moved onto the request loop; the win is pure avoidance.

## Phase 8 — background vlib doc warm-up (2026-11-30)

The vlib doc index was built on the first hover, which still cost about
75 ms when that request arrived before the build finished. The builtin
index is now prepared on one worker at process start, before initialize,
and the finished map is adopted by the next hover. Nothing is added to the
request loop; vlib is immutable during a session.

Focused probe with a one-second settle: first hover 74.8 ms before,
5.2 ms after. Benchmark with 30 samples (p50/p95, ms):

- first completion: 52.27/103.28 → 27.11/46.54
- hover: 3.89/6.14 → 3.90/5.66 (1 sibling), 3.92/11.63 → 4.48/6.20 (10)
- completion: 4.85/17.67 → 3.77/6.68, 3.94/8.54 → 3.77/5.48

A 10-sample run that hovers immediately still shows one ~90 ms cold sample;
the worker has not finished by then. Real editors wait longer before the
first hover. All steady-state interactive targets remain met.

## Phase 9 — large-project indexing (2026-11-30)

The 100-sibling fixture (3000 declarations) still showed linear scaling:
completion p50 14.12 ms, p95 31.07 ms; first completion 167 ms.

Two changes, each A/B measured against the previous binary on this host:

- `build_index_entry` masked and split every file twice (once for symbols
  and completions, again for `$if` guards). Conditional lines now derive from
  the already-masked lines: first completion 97.54 → 91.48 ms (40 files),
  149.54 → 141.20 ms (100 files).
- The merged module completion list was rebuilt and concatenated from every
  sibling on every completion. It is now cached per directory, module and
  active test variant, keyed by an index generation that bumps on every
  index mutation. A/B on the 100-file fixture (20 samples): completion p50
  13.54 → 11.97 ms, p95 29.63 → 19.31 ms; first completion ~145 ms.
  Hover and definition are unchanged, as expected.

A regression test edits an indexed file and checks that stale completion
items do not survive. Full suite: 27 passed, 1 skipped, 28 total.

## Phase 10 — definition symbol lookup (2026-11-30)

`find_indexed_source_definition` walked every symbol of every file in the
scope for each definition and hover request. A per-scope symbol -> candidate
map, keyed by directory, module, test variant and index generation, now
answers in constant time after the first build.

A/B on the 100-file fixture (25 samples): definition p50/p95 15.57/34.15 ms
-> 7.09/10.73 ms; hover p50 24.63 -> 10.31 ms in the same round. Earlier
rounds measured definition p95 14.04 -> 8.32 ms. A test moves a declaration
and verifies the cached location is not served.

Both caches introduced here and in Phase 9 are keyed by scopes rather than
requests, so they stay bounded by the number of directories/modules and are
atomically replaced when the index generation changes.

## Phase 11 — skip redundant completion walks (2026-11-30)

`collect_module_completions` re-listed the directory and re-indexed open
buffers before checking its merged-list cache. Watcher events and the
background refresh both call `reindex_uri`, which bumps the generation, so
a valid cache means none of that work is needed. The cache check now runs
first. A/B on the 100-file fixture: completion p50/p95 9.31/16.54 ms ->
3.50/7.18 ms (confirming round), 9.38/13.75 -> 3.86/7.26 ms (first round).
Hover and definition are unchanged. Full suite: 27 passed, 1 skipped.

Attempted and reverted: caching `find_indexed_doc_in_scope` per generation.
Two A/B rounds showed no consistent gain (hover p95 13.27 vs 15.41 ms in
one round, 20.14 vs 15.54 ms in the next), so the extra cache and its
invalidation were removed rather than shipped without evidence.

## Phase 12 — broad LSP operation audit (2026-12-01)

Measured 16 LSP operations with a dedicated stdio harness over 12-15
samples on a 100-file / 3000-declaration project. Warm p50 before this
change (ms): completion 6.1, hover 15.1, definition 19.2, signatureHelp
15.4, documentSymbol 0.2, workspaceSymbol 54.6, semanticTokens 0.2,
inlayHint 29.3, documentHighlight 11.0, references 27.5, prepareRename
0.8, foldingRange 0.2, codeLens 0.2, selectionRange 0.2,
**formatting 161.5**, callHierarchy 0.2.

Formatting spawned a `v fmt` compiler process on every request. Its answer
is pure in the source and compiler, so it is now cached by source hash plus
compiler fingerprint, bounded to 64 entries, and range formatting shares
the same result. A/B (100 files, 12 samples): formatting p50 101.5 ->
2.2 ms, p95 872.9 -> 126.9 ms. A second round measured p50 108.5 ->
2.1 ms. A regression test checks reuse and invalidation on edit.

Also tried and reverted: a per-generation flat workspace-symbol list.
Two A/B rounds gave p50 40.7->44.5 then 44.3->50.8 ms, so it was removed
rather than shipped. The remaining p95 spikes (inlay hints, prepare
rename, cold formatting) are one-time compiler/format warm-ups.

## Phase 13 — inlay-hint disk stamp (2026-12-01)

Clients without registered file watchers make `inlay_hint_stamp` call
`project_disk_fingerprint`, which opened and hashed every project file on
every request. It now reuses the same metadata-gated `content_memo` the
diagnostics fingerprint uses, so unchanged files are never re-read. The
standalone free function remains for callers without a session.

A/B at 100 files (15 samples): inlay hint p50 19.2 -> 13.1 ms. Full
suite: 27 passed, 1 skipped, 28 total.

## Phase 14 — prepared fuzzy keys (2026-12-01)

Workspace symbol search recomputed `to_lower`, underscore removal and
trigrams for every declaration on every query. Those keys are now prepared
once per index generation alongside the flat candidate list. Scoring then
only compares the query with cached keys. A/B at 100 files:
p50 41.5 -> 32.7 ms and 43.0 -> 32.3 ms in two rounds. A test edits a
symbol and verifies the prepared cache is rebuilt. Full suite:
27 passed, 1 skipped, 28 total.

## Phase 15 — Windows overlay hard links (2026-12-01)

On Windows, `os.symlink` needs elevation. The overlay linker tried it for every
untracked project file and fell back to copying each one, so the first compiler
query in a 100-file project copied 100 files before `v` even started. Hard links
work without elevation and are already used elsewhere in the overlay, with
write-through prevented by `own_overlay_dirs`. Untracked files now use hard
links on Windows; directories keep the symlink/copy path. A/B at 100 files:
first inlay hint 508-517 -> 380-388 ms (~25%). One-time compiler process
startup and rename's second declaration lookup remain; the latter is inherent
to rename semantics and cached after the first call.

## Phase 16 — canonical anchors from the index (2026-12-01)

Rename asked the compiler for the canonical declaration of every resolved
anchor. For a top-level function that query cannot name another declaration:
gd^ on a plain `fn` returns the same place or nothing, so a whole compiler
process was spent only to keep the anchor it already had. The index knows a
direct `sym_kind_function` symbol is already canonical, so that case now
returns the anchor directly. Methods and fields keep the general path since
they can canonicalize to an interface member. A/B at 100 files: first
prepareRename 644/606 -> 322/332 ms (~50%). A test covers both paths.

## Phase 17 — vfmt tool warm (2026-12-01)

On a machine whose V tool cache is cold, the first Format Document paid a
one-time `vfmt` tool build (~2.8 s) before any formatting happened. VLS now
builds that cache entry on a detached worker at startup; a real request reuses
it. A/B with a fresh `VTOOLS_CACHE_DIR` per run: first format with a 4 s delay
3100 -> 90 ms, with a 2 s delay 3203 -> 1008 ms, with a 300 ms delay
3037 -> 2674 ms. The benefit grows with the time the worker has to finish.
Full suite: 27 passed, 1 skipped, 28 total.

## Phase 18 — PR 560 review follow-ups (2026-12-02)

Addressed the later review comments: lifetime context now crosses line breaks
so a multiline generic declaration's `'a` is not read as a string opener;
with `VLS_PERF_LOG=1` the client's LSP log panel reports the detected
compiler version and the effective ownership switch (all config tiers, not
just editor changes); added a test that a watcherless client still refreshes
completions from disk on a cache hit. Removed four unused helpers the PR
introduced, which had produced compiler notices on the Windows build. The two
remaining notices are pre-existing, intentional `mut` captures needed by the
cancellation closure. Full suite: 27 passed, 1 skipped, 28 total.

Still open: export-summary cache with importer-only re-check (Phase 1).
