# VLS and VPLS on the V repository

The [VPLS benchmark suite](https://github.com/plos-clan/vpls/tree/72b8708/bench)
measures components of VPLS. I could not find the workload or VLS revision behind the
reported 70× speed and 30× memory differences. This is an independent comparison.

## Reproduction

Build each server at its own repository root with `v -prod -cc clang .` and save the binaries
outside the checkouts. From the updated VLS checkout run the following command.

```sh
python3 -B benchmarks/v_repo_latency.py /path/to/v /tmp/before /tmp/after /tmp/vpls
```

The run used an Apple M5 Max under heavy concurrent load, V 0.5.3 (`837e39b`), V sources
`ffdf5c541d`, VLS `5a0902e` and VPLS `72b8708`. The compiler required two compatibility
changes. Both VLS builds supply fallback values on three discarded channel reads. The VPLS
build omits `parts[last] = T{}` immediately before `parts.delete_last()` in
`modules/sequence/sequence.v` because the compiler rejected a zero-initialized reference.
That change could affect how long VPLS retains references.

Each fresh process opens `vlib/os/path_ops.v`. The timer for workspace discovery starts at
the first workspace query. The client polls every 100 ms until it sees `new_scanner` in
`vlib/v/scanner/scanner.v`. This avoids counting empty or partial replies as fast hits.
It does not prove that either server has finished indexing every file.

The client times one initial request and ten repetitions per method over stdio. It checks
the hover signature, definition file and completion label for `read_file`, the document
symbol `copy_file`, and the workspace target above. Finally it alternates the call between
`real_path` and `read_file` in ten unsaved edits and checks the hover after each change.
RSS is sampled with `ps` on the server process after each group. It excludes child processes
and can miss short peaks. Results vary with background work, OS caches and machine load.

## Measurements

Each cell shows two fresh processes, with the second comparison run in reverse order.
The first set was collected during development, with the servers run at different times.
The reverse run used all three binaries consecutively. Times are milliseconds unless marked.
Warm and edit rows give the median within each process.

| Measurement | VLS before | VLS after | VPLS |
| --- | ---: | ---: | ---: |
| Workspace target (s) | 45.66 / 48.86 | 41.98 / 44.94 | 1.30 / 1.41 |
| First completion | 3281 / 2548 | 2036 / 2115 | 3.40 / 2.51 |
| Warm completion | 1452 / 1260 | 3.65 / 4.32 | 0.38 / 0.38 |
| Warm hover | 10.63 / 6.69 | 11.07 / 3.33 | 0.04 / 0.92 |
| Warm definition | 5.46 / 6.70 | 4.98 / 2.59 | 0.38 / 0.29 |
| Warm document symbols | 0.09 / 0.09 | 0.15 / 0.19 | 0.30 / 0.27 |
| Warm workspace symbols | 264 / 220 | 78 / 85 | 21 / 17 |
| Edit + hover | 1023 / 874 | 34.13 / 19.57 | 0.36 / 0.67 |
| Highest sampled RSS (MiB) | 1177 / 1231 | 640 / 644 | 81.5 / 81.5 |
| Checks passed per process | 54/65 | 65/65 | 65/65 |

Baseline completion failed every check. Unrelated entries filled the result budget before
the requested function appeared. The updated server filters merged completions before the
limit and reuses the last compiler supplement for the same position and unchanged revisions.
That reuse does not extend to the first query or an edited buffer. A single edit now updates
one directory bucket. Workspace search retains compact declarations and computes trigram
overlap only for matches. Warm document symbols were slower in both runs, and warm hover
varied substantially with machine load.

VPLS was over 1000× faster on the baseline repeated completion request, which also failed
the correctness check. Its memory advantage was about 14–15× over the baseline and about
8× over the updated VLS. These measurements do not establish an overall speed multiplier.
VLS still spends considerable time indexing the workspace and waiting on the compiler.

With empty client capabilities VLS advertised 28 top-level provider fields and VPLS 22.
For example, VLS advertised code actions and code lenses, while VPLS advertised document
colors and on-type formatting. The counts depend on capability negotiation. The checks above
cover five methods and one edit scenario. They cannot verify a separate assertion suite.

## Compact workspace outlines

Run the comparison with periodic memory sampling enabled. The middle binary uses
the compact workspace index. The first binary is the earlier optimized VLS at
`48df65f`, labeled "VLS after" in the table above.

```sh
python3 -B benchmarks/v_repo_latency.py --memory /path/to/v /tmp/prior /tmp/vls /tmp/vpls
VLS_VLANG_V_REPO=/path/to/v VTEST_ONLY_FN=test_large_vlang_v_workspace_from_env \
  v -stats test index_test.v
```

The memory run samples RSS every 250 ms, after each group and after the last edit.
Use the same compiler, build flags and VPLS compatibility change described above.
The second command independently checks the index against a full file walk and
counts name bytes and allocated row capacity. That count excludes paths, maps,
allocator overhead, active files and temporary parser data.

VLS follows the [VPLS symbol catalog][catalog]
by storing each closed file's names together and selecting row widths per file.
Rows use 16-bit offsets unless a name boundary or source position requires 32 bits.
VLS stores child rows immediately after their parent and retains the compile-time guard.
Search borrows names from these buffers, allocates matches and bounds ranked batches.
Open files and modules requested by a shallow scan retain richer completion data.
VLS keeps its existing file-count and source-byte limits. VPLS separately budgets
12 MiB for its symbol catalog and can rescan uncached files.

[catalog]: https://github.com/plos-clan/vpls/blob/72b8708/modules/server/symbol.v

The full walk indexed 10,683 files. Names and rows occupied 6,477,139 bytes
(6.18 MiB). The workspace search for `Preferences` populated no additional
per-file search cache for those outlines.

Each cell shows two fresh processes. The first prior VLS run was collected separately,
then compact VLS and VPLS ran consecutively. The reverse run used all three servers
consecutively under heavy system load.

| Measurement | Prior VLS | Compact VLS | VPLS |
| --- | ---: | ---: | ---: |
| Highest sampled RSS (MiB) | 703.9 / 550.4 | 74.1 / 74.4 | 69.8 / 82.9 |
| RSS after edits (MiB) | 703.9 / 550.4 | 63.1 / 64.8 | 69.8 / 82.9 |
| Workspace target (s) | 38.38 / 54.89 | 18.86 / 17.62 | 1.33 / 1.29 |
| Warm workspace symbols (ms) | 79 / 49 | 158 / 139 | 49 / 21 |
| Edit + hover (ms) | 22.6 / 44.7 | 12.2 / 12.7 | 0.45 / 0.43 |
| Checks passed per process | 65/65 | 65/65 | 65/65 |

Sampled memory fell by 86–89% and was comparable to VPLS for this workload. Repeated
workspace searches became slower as they now scan packed names without keeping normalized
copies. The results do not measure long sessions with many active modules or documents.
