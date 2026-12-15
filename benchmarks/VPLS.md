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

## Indexing and interactive latency after compact outlines

The baseline for this comparison is VLS `7e090f6`. Use the same production build flags,
V checkout, compiler and VPLS compatibility change as above. Run both workloads.

```sh
python3 -B benchmarks/v_repo_latency.py --memory /path/to/v /tmp/vpls /tmp/vls /tmp/prior
python3 -B benchmarks/v_repo_latency.py --memory --vary /path/to/v /tmp/vls /tmp/vpls
```

The standard workload repeats identical requests. The second workload alternates the
cursor after `read_` and `read_f` in the same call and searches for `new_scanner` and
`new_scanne`. It checks the same results. Document symbols and the edit loop are unchanged.
The first workspace query for discovery already primes the workspace search.

Large cold scans overlap reads with three outline parsers by default. Setting
`VLS_INDEX_WORKERS` explicitly retains the configured path. A targeted definition
lookup can keep closed files in outline form. Bare completion uses the typed prefix
and guarded declaration names to avoid invoking V for unrelated declarations.

VLS can reuse one successful position response for 100 ms on consecutive identical
requests. Buffer and index revisions, intervening requests and newly available import
results invalidate reuse. Unreported on-disk changes can take that extra interval
to appear. Workspace search refreshes the index before consulting the previous result.
It can rerank a longer query from a complete prefix containing at least three normalized
bytes. A truncated prefix always requires a new scan for a different query.

Times are milliseconds unless marked. Each cell gives two fresh processes under heavy
concurrent load, with VLS and VPLS run in opposite orders. In the first alternating run
the prior VLS measurement was taken separately. All reported processes passed 65/65
checks. These cover five methods and the edit scenario. They do not establish a ranking
across every LSP method or guarantee parity on other projects.

### Identical requests

| Measurement | Previous VLS | VLS | VPLS |
| --- | ---: | ---: | ---: |
| Workspace target (s) | 13.087 / 19.368 | 6.123 / 9.739 | 0.625 / 0.950 |
| First hover | 191.332 / 426.340 | 52.855 / 158.160 | 28.389 / 29.906 |
| Warm hover | 4.006 / 5.419 | 0.064 / 0.052 | 0.043 / 0.048 |
| First definition | 2.729 / 5.258 | 2.517 / 2.674 | 1.409 / 1.688 |
| Warm definition | 2.177 / 2.334 | 0.039 / 0.107 | 0.380 / 0.215 |
| First completion | 1405.236 / 1697.065 | 21.100 / 72.500 | 16.570 / 2.209 |
| Warm completion | 3.065 / 2.947 | 0.153 / 0.198 | 0.379 / 0.186 |
| First document symbols | 0.288 / 0.289 | 0.267 / 0.419 | 1.446 / 1.729 |
| Warm document symbols | 0.093 / 0.061 | 0.075 / 0.096 | 0.311 / 0.186 |
| First workspace symbols | 27.492 / 88.669 | 45.439 / 25.864 | 36.479 / 7.365 |
| Warm workspace symbols | 91.118 / 115.880 | 0.240 / 0.233 | 12.421 / 5.585 |
| Edit + hover | 3.626 / 5.948 | 7.594 / 6.244 | 0.561 / 0.482 |
| Sampled peak RSS (MiB) | 72.6 / 73.9 | 74.2 / 73.7 | 68.5 / 70.6 |

### Alternating positions and prefixes

| Measurement | Previous VLS | VLS | VPLS |
| --- | ---: | ---: | ---: |
| Workspace target (s) | 18.575 / 13.225 | 7.506 / 6.292 | 0.668 / 0.895 |
| Warm hover | 3.731 / 2.369 | 2.877 / 2.694 | 0.151 / 0.035 |
| Warm definition | 5.053 / 1.984 | 1.888 / 2.141 | 0.178 / 0.202 |
| Warm completion | 1732.302 / 779.054 | 9.733 / 2.728 | 0.322 / 0.324 |
| Warm document symbols | 0.104 / 0.085 | 0.085 / 0.084 | 0.447 / 0.341 |
| Warm workspace symbols | 108.661 / 24.970 | 0.669 / 0.568 | 6.681 / 10.353 |
| Edit + hover | 8.069 / 5.645 | 4.480 / 16.894 | 0.566 / 1.453 |
| Sampled peak RSS (MiB) | 72.7 / 74.4 | 73.3 / 74.0 | 82.5 / 83.1 |

The workspace target appeared in about half the previous time. VLS answered repeated
definitions and document symbols faster than VPLS in both standard runs. It also led
on repeated and refined workspace searches. VPLS still found the workspace target
about ten times sooner. First workspace searches and position changes remain expensive.
Edit-to-hover times regressed in both standard runs and varied in the alternating runs.
These timings include scheduling delays and do not isolate the cause of that regression.

## Edits, cursor movement and unrelated identifiers

The baseline here is VLS `fc25693`. Use the same compiler, flags and VPLS compatibility
change described above. The new workload alternates `read_file` and `write_file` in
one expression and alternates workspace searches for `new_scanner` and `copy_file`.
The client verifies the expected signature, destination file, completion label and
workspace location separately for each target. All three modes run the same edit loop.

```sh
python3 -B benchmarks/v_repo_latency.py --memory --distinct /path/to/v /tmp/vls /tmp/vpls /tmp/prior
python3 -B benchmarks/v_repo_latency.py --memory --vary /path/to/v /tmp/prior /tmp/vpls /tmp/vls
python3 -B benchmarks/v_repo_latency.py --memory /path/to/v /tmp/vpls /tmp/vls /tmp/prior
```

VLS now keeps a complete module scan across edits and merges current open declarations
with closed-file candidates at lookup time. Directory membership is checked on each
lookup. Within the 100 ms reuse window a hover or jump can follow cursor movement
inside one identifier. Completion still depends on the exact cursor position.

Workspace search checks a 32-bit character mask before reading each name. A child
includes its parent's characters and the separator. Collisions can admit extra candidates
which still have to pass the full subsequence and ranking checks.

The full walk covered 10,683 files. Rows and name buffers occupied 7,235,843 bytes
(6.90 MiB), up from 6.18 MiB. Each cell below shows two fresh processes with the
server order reversed on the second run. Times are milliseconds unless marked.
Each process passed 65/65 workload checks. The machine was under concurrent load.

### Different identifiers and unrelated queries

| Measurement | VLS fc25693 | Updated VLS | VPLS |
| --- | ---: | ---: | ---: |
| Workspace target (s) | 6.126 / 5.414 | 4.474 / 4.058 | 0.486 / 0.576 |
| Warm hover | 2.823 / 3.212 | 1.054 / 1.115 | 0.242 / 0.051 |
| Warm definition | 2.378 / 2.295 | 0.431 / 0.456 | 0.333 / 0.202 |
| First completion | 9.670 / 12.606 | 10.453 / 15.686 | 2.121 / 2.412 |
| Warm completion | 2.742 / 3.511 | 0.643 / 0.570 | 0.340 / 0.226 |
| Warm document symbols | 0.073 / 0.120 | 0.103 / 0.076 | 0.341 / 0.200 |
| Warm workspace search | 71.107 / 20.549 | 5.873 / 5.358 | 11.711 / 10.365 |
| Edit + hover | 9.116 / 7.287 | 1.826 / 1.904 | 0.442 / 0.611 |
| Sampled peak RSS (MiB) | 73.2 / 74.4 | 74.3 / 91.7 | 69.7 / 70.3 |

### Movement within one identifier

| Measurement | VLS fc25693 | Updated VLS | VPLS |
| --- | ---: | ---: | ---: |
| Workspace target (s) | 5.700 / 5.090 | 4.266 / 3.942 | 0.511 / 0.465 |
| Warm hover | 2.591 / 3.433 | 0.068 / 0.068 | 0.191 / 0.138 |
| Warm definition | 2.030 / 1.989 | 0.054 / 0.056 | 0.314 / 0.165 |
| First completion | 89.101 / 90.878 | 10.866 / 11.175 | 2.123 / 1.811 |
| Warm completion | 5.590 / 3.402 | 0.800 / 1.225 | 0.366 / 0.327 |
| Warm document symbols | 0.123 / 0.112 | 0.085 / 0.098 | 0.340 / 0.360 |
| Warm workspace search | 0.519 / 0.551 | 0.618 / 0.570 | 9.924 / 6.613 |
| Edit + hover | 4.863 / 22.539 | 1.908 / 1.913 | 0.793 / 0.737 |
| Sampled peak RSS (MiB) | 75.0 / 73.7 | 70.0 / 61.7 | 84.2 / 79.3 |

### Identical requests

| Measurement | VLS fc25693 | Updated VLS | VPLS |
| --- | ---: | ---: | ---: |
| Workspace target (s) | 5.775 / 4.861 | 4.073 / 3.983 | 0.453 / 0.477 |
| Warm hover | 0.080 / 0.040 | 0.052 / 0.062 | 0.043 / 0.116 |
| Warm definition | 0.070 / 0.038 | 0.062 / 0.089 | 0.179 / 0.266 |
| First completion | 69.188 / 10.634 | 10.271 / 11.139 | 2.758 / 1.336 |
| Warm completion | 0.259 / 0.114 | 0.119 / 0.127 | 0.267 / 0.248 |
| Warm document symbols | 0.106 / 0.065 | 0.085 / 0.083 | 0.306 / 0.312 |
| Warm workspace search | 0.307 / 0.350 | 0.412 / 0.372 | 12.629 / 7.324 |
| Edit + hover | 11.624 / 11.540 | 1.745 / 1.865 | 0.532 / 0.594 |
| Sampled peak RSS (MiB) | 64.3 / 73.1 | 58.6 / 74.2 | 70.0 / 70.5 |

Edits and unrelated workspace searches improved in both orders. The repeated-request
case showed small regressions in workspace search and some sub-millisecond operations.
VPLS remained faster on discovery, edits and moving between different identifiers for
hover, definition and completion. Sampled peak RSS varied from 58.6 to 91.7 MiB for
updated VLS and 69.7 to 84.2 MiB for VPLS. The samples cannot rule out shorter peaks.

## Batched cold indexing and single-line hover headers

The default cold walk now sends batches of 16 file paths and sizes to three workers for
workspaces with at least 512 files. Workers read one file at a time and pack declarations
directly into outline rows. The coordinator accounts for file and byte limits in walk order.
Single-line hover signatures reuse the mask of the first line.

These runs compare VLS `04f4520`, the batched implementation and VPLS `72b8708` on the same
V checkout and compiler as above. Each workload used `--memory` and two fresh processes per
server, reversing server order for the second run. All 18 processes passed 65/65 checks.
Times are milliseconds unless marked. Warm rows and edit latency are per-process medians.
The machine was under varying concurrent load. The full index test found 10,683 files and
7,235,843 bytes of outline rows and names, unchanged from the previous test.

### Different identifiers and unrelated queries

| Measurement | VLS 04f4520 | Updated VLS | VPLS |
| --- | ---: | ---: | ---: |
| Workspace target (s) | 4.574 / 5.273 | 4.018 / 3.307 | 0.617 / 0.615 |
| Warm hover | 1.330 / 1.000 | 0.915 / 0.994 | 0.186 / 0.241 |
| Warm definition | 0.462 / 0.380 | 0.499 / 0.668 | 0.162 / 0.332 |
| First completion | 10.395 / 11.225 | 19.372 / 10.401 | 2.527 / 1.955 |
| Warm completion | 0.894 / 1.118 | 0.828 / 1.030 | 0.394 / 0.335 |
| Warm document symbols | 0.129 / 0.174 | 0.071 / 0.113 | 0.250 / 0.267 |
| Warm workspace search | 5.624 / 6.329 | 5.742 / 6.080 | 7.528 / 7.594 |
| Edit + hover | 2.000 / 3.499 | 1.308 / 1.293 | 0.442 / 3.842 |
| Sampled peak RSS (MiB) | 74.5 / 74.4 | 75.3 / 73.2 | 83.1 / 69.4 |

### Movement within one identifier

| Measurement | VLS 04f4520 | Updated VLS | VPLS |
| --- | ---: | ---: | ---: |
| Workspace target (s) | 5.067 / 2.920 | 3.905 / 2.246 | 0.824 / 0.394 |
| Warm hover | 0.058 / 0.051 | 0.085 / 0.061 | 0.220 / 0.142 |
| Warm definition | 0.058 / 0.050 | 0.091 / 0.062 | 0.214 / 0.166 |
| First completion | 17.954 / 10.396 | 14.421 / 9.068 | 2.840 / 1.302 |
| Warm completion | 1.448 / 0.766 | 1.982 / 0.649 | 0.579 / 0.216 |
| Warm document symbols | 0.117 / 0.065 | 0.268 / 0.117 | 0.260 / 0.186 |
| Warm workspace search | 1.203 / 0.675 | 0.982 / 0.971 | 6.748 / 6.206 |
| Edit + hover | 1.978 / 1.847 | 1.584 / 1.448 | 0.505 / 0.393 |
| Sampled peak RSS (MiB) | 71.3 / 74.3 | 75.1 / 91.3 | 69.3 / 81.4 |

### Identical requests

| Measurement | VLS 04f4520 | Updated VLS | VPLS |
| --- | ---: | ---: | ---: |
| Workspace target (s) | 5.606 / 2.694 | 3.930 / 1.855 | 0.754 / 0.505 |
| Warm hover | 0.238 / 0.067 | 0.064 / 0.073 | 0.834 / 0.230 |
| Warm definition | 0.084 / 0.047 | 0.042 / 0.055 | 0.584 / 0.350 |
| First completion | 12.845 / 16.180 | 11.941 / 9.016 | 1.209 / 1.617 |
| Warm completion | 0.760 / 0.088 | 0.115 / 0.125 | 0.368 / 0.381 |
| Warm document symbols | 0.126 / 0.112 | 0.096 / 0.085 | 0.308 / 0.332 |
| Warm workspace search | 0.295 / 0.224 | 0.311 / 0.232 | 18.287 / 10.081 |
| Edit + hover | 2.482 / 1.863 | 1.454 / 1.917 | 0.746 / 0.407 |
| Sampled peak RSS (MiB) | 73.8 / 90.9 | 75.2 / 112.7 | 82.8 / 84.0 |

The median time to find the workspace target across six processes fell from 4.82 to
3.61 seconds. VPLS took 0.62 seconds. The median of the six edit-to-hover medians fell
from 1.99 to 1.45 ms. VPLS took 0.47 ms. VLS won all six workspace search comparisons
against VPLS. Definitions across different identifiers regressed in both runs against
the previous VLS build. VPLS also retained a lead on first completion in all six runs.
Median sampled peak RSS was 74.35 MiB before, 75.25 MiB after and 82.1 MiB for VPLS.
The highest sample increased from 90.9 to 112.7 MiB for VLS, versus 84.0 MiB for VPLS.
