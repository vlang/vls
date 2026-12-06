# VLS and Velvet latency

Both servers were built with `v -prod` and driven over stdio on an Apple M5 Max running
macOS 27.2 (26B123). The VLS baseline was `4537975`. Velvet was
[`ac6a458` on main](https://codeberg.org/DaZhi-the-Revelator/velvet/commit/ac6a458)
with its tree-sitter submodule at `c402390`. The installed compiler, V 0.5.2
(`93c6188`), built both VLS binaries and served as the runtime compiler for all three
binaries. Velvet's source failed to compile with `93c6188`, so its production build used the
V revision documented in Velvet's README,
`7647ce1`, with its period bootstrap from `vlang/vc` at `7eb8c54`. No Velvet source
changes were applied.

Build each VLS checkout at its repository root and build Velvet at its checkout root.
Set the executable and checkout paths in the commands for your local toolchains.

```sh
# VLS baseline checkout and optimized checkout, respectively
v -prod -o /tmp/vls-before .
v -prod -o /tmp/vls-after .

# Velvet checkout, after git submodule update --init --recursive
velvet_cflags="-Wno-misleading-indentation -Wno-jump-misses-init"
velvet_cflags="$velvet_cflags -Wno-error=jump-misses-init -Wno-typedef-redefinition"
VEXE=/path/to/v-7647ce1/v /path/to/v-7647ce1/v -prod -no-parallel \
  -cflags "$velvet_cflags" -o /tmp/velvet-prod src/cli

# From the optimized VLS checkout
python3 -B benchmarks/velvet_latency.py \
  --server vls /tmp/vls-before --server vls /tmp/vls-after \
  --server velvet /tmp/velvet-prod --compiler /path/to/v-93c6188/v \
  --files 1 40 --samples 6 --runs 3 --edits 1 --timeout 5 --output /tmp/velvet-results.json
```

Every process received the same generated V sources for its fixture. The small and large
fixtures contain 30 and 1,200 sibling functions, respectively. The larger active buffer
contains 120 additional functions. Each run uses a fresh workspace, project cache, and
server process. The OS disk cache and compiler tools are shared across runs. Server order
alternates across iterations. First completion includes indexing work after initialize.
Other first requests can benefit from work the earlier cases performed. Post-edit times
include sending one incremental change followed by the request. Save diagnostics include the
incremental change, disk write, save notification, debounce, and the first matching publish.

Timings are wall-clock milliseconds, shown as p50 / p95. Each steady-state row has up to
18 samples. Startup and post-edit rows have up to three samples, so their p95 is the maximum.
Each row requires the fixture's expected response. For example, the harness applies format
and rename edits in memory, checks target positions for navigation, and waits for the expected
diagnostic and its clearing publication. The JSON output includes samples and failure reasons.

## Findings

On the 40-file fixture, VLS's median warm hover fell from 25.019 ms to 0.679 ms.
The indexed hover uses the resolved declaration for its signature and documentation, including
declarations without docs. Velvet took 0.185 ms warm. After an edit, VLS took 1.836 ms and
Velvet took 5.596 ms.

Local document highlights fell from 159.554 ms to 0.475 ms warm. VLS now invokes the compiler
for highlights only when a candidate needs it. After an edit, VLS took 1.115 ms and Velvet
took 4.253 ms. Local references and rename collect candidates inside the declaring function,
so occurrences in other files cannot consume their verification budget.

Repeated formatting fell from 26.538 ms to 0.076 ms warm. Full, range, and save-time
formatting share one bounded formatter result for identical source. The first request and
requests for changed source still invoke `v fmt`.

VLS had faster first completion on both fixtures. The 40-file medians were 9.110 ms and
1,044.779 ms. VLS also published the tested diagnostics faster on save. The unsaved syntax
and type errors passed validation on VLS. Velvet produced the expected errors after save.

Velvet remained faster at rename and inlay hints. On the larger fixture, warm local rename
took 959.345 ms in VLS and 0.366 ms in Velvet. VLS validates the project before and after a
rename with the compiler. The larger fixture's VLS rename p95 rose from 1,177.388 ms to
1,681.417 ms, and median rename immediately after an edit rose from 1,562.776 ms to
1,762.139 ms. Inlay hints immediately after an edit took 171.970 ms in VLS and 17.315 ms
in Velvet. VLS used the macOS one-shot compiler path for these benchmarks.

## Result notation

`Unsupported` means the benchmark skipped a method absent from the server. `No valid reply`
means the reply did not match the fixture, the request timed out, or a workflow prerequisite
never became visible. A dash means no measurement was applicable or collected for that phase.

- VLS returned a declaration location for the type-definition and implementation scenarios.
  The expected targets were the inferred struct and the interface implementor, respectively.
- Velvet exited with SIGSEGV on selection range. The crash report showed recursive JSON
  serialization. The benchmark restarted the process to continue. The first request that
  follows can include startup and document reopening work.
- Velvet returned no callers, callees, supertypes, or subtypes for the hierarchy follow-ups
  in this fixture. Preparing the hierarchy items succeeded.
- The workspace-folder case checks the first workspace-symbol response after the notification.
  Neither server included the new folder's symbol in that response.
- The two code action responses have different shapes. VLS returns the organize-imports edit
  immediately. Velvet supplies a command, whose actual apply-edit request has its own row.
- The inline-value case checks the variable's source location. VLS returns type text and
  Velvet returns a lookup for the debugger.

## 1 sibling file

### Startup and first request

| Operation | VLS before | VLS after | Velvet |
| --- | ---: | ---: | ---: |
| initialize | 5.073 / 5.224 | 5.318 / 166.864 | 5.424 / 6.102 |
| completion | 0.984 / 1.093 | 1.101 / 1.449 | 723.521 / 747.852 |
| imported member completion | 13.376 / 13.396 | 12.100 / 13.227 | 4.556 / 5.461 |
| hover | 17.661 / 17.871 | 0.766 / 0.781 | 0.213 / 0.243 |
| definition | 0.295 / 0.298 | 0.217 / 0.229 | 0.713 / 0.788 |
| declaration | 0.247 / 0.742 | 0.204 / 0.207 | Unsupported |
| signature help | 0.306 / 0.421 | 0.339 / 0.346 | 0.099 / 0.111 |
| references | 92.517 / 93.667 | 87.096 / 97.339 | 175.626 / 181.682 |
| cross-file references | 0.570 / 0.602 | 0.542 / 0.560 | 243.678 / 250.679 |
| prepare rename | 187.236 / 187.677 | 170.533 / 190.142 | 0.154 / 0.160 |
| rename | 601.002 / 612.072 | 586.370 / 663.951 | 0.300 / 0.319 |
| cross-file rename | 697.302 / 698.692 | 646.985 / 768.710 | 62.480 / 65.652 |
| document highlights | 93.296 / 94.145 | 0.230 / 0.234 | 0.181 / 0.218 |
| linked editing | 0.311 / 0.332 | 0.146 / 0.147 | No valid reply |
| linked receiver | 185.926 / 187.768 | 179.165 / 202.365 | 0.121 / 0.164 |
| document symbols | 0.142 / 0.159 | 0.117 / 0.127 | 0.132 / 0.133 |
| workspace symbols | 0.241 / 0.253 | 0.210 / 0.605 | 1.544 / 1.603 |
| inlay hints | 89.301 / 94.084 | 86.808 / 103.002 | 1.342 / 1.363 |
| semantic tokens full | 0.217 / 0.228 | 0.200 / 0.226 | 0.419 / 0.421 |
| semantic tokens range | 0.121 / 0.143 | 0.128 / 0.158 | 0.212 / 0.232 |
| folding ranges | 0.064 / 0.085 | 0.057 / 0.059 | 0.112 / 0.112 |
| selection ranges | 0.069 / 0.072 | 0.046 / 0.083 | Crash |
| document links | 0.183 / 0.186 | 0.166 / 0.215 | Unsupported |
| code actions | 0.085 / 0.393 | 0.096 / 0.103 | 738.707 / 767.300 |
| code lens | 0.053 / 0.057 | 0.043 / 0.067 | 0.324 / 0.342 |
| code lens resolve | 0.058 / 0.085 | 0.035 / 0.058 | 0.066 / 0.094 |
| inline values | 0.068 / 0.080 | 0.051 / 0.072 | 0.225 / 0.245 |
| prepare call hierarchy | 0.065 / 0.082 | 0.059 / 0.064 | 0.236 / 0.293 |
| incoming calls | 0.340 / 0.394 | 0.289 / 0.341 | No valid reply |
| outgoing calls | 0.236 / 0.298 | 0.267 / 0.269 | No valid reply |
| formatting | 2302.325 / 2329.818 | 2214.632 / 2339.063 | 2722.145 / 2725.919 |
| range formatting | 19.856 / 19.948 | 0.294 / 0.294 | 20.678 / 22.238 |
| format on save | 18.489 / 19.845 | 0.073 / 0.075 | Unsupported |
| document diagnostic pull | 0.131 / 0.238 | 0.050 / 0.057 | 0.166 / 0.176 |
| unchanged diagnostic pull | 0.066 / 0.069 | 0.033 / 0.045 | Unsupported |
| workspace diagnostic pull | 0.129 / 0.148 | 0.109 / 0.113 | 0.071 / 0.072 |
| type definition | No valid reply | No valid reply | 0.298 / 0.300 |
| implementation | No valid reply | No valid reply | 0.172 / 0.182 |
| completion resolve | Unsupported | Unsupported | 0.116 / 0.124 |
| inlay hint resolve | Unsupported | Unsupported | 0.062 / 0.062 |
| workspace symbol resolve | Unsupported | Unsupported | 0.054 / 0.057 |
| semantic tokens delta | Unsupported | Unsupported | 0.249 / 0.276 |
| inline completion | Unsupported | Unsupported | No valid reply |
| prepare type hierarchy | Unsupported | Unsupported | 0.118 / 0.151 |
| type hierarchy supertypes | Unsupported | Unsupported | No valid reply |
| type hierarchy subtypes | Unsupported | Unsupported | No valid reply |

### Steady-state requests

| Operation | VLS before | VLS after | Velvet |
| --- | ---: | ---: | ---: |
| completion | 0.921 / 1.225 | 0.828 / 1.319 | 17.796 / 21.406 |
| imported member completion | 1.244 / 3.313 | 1.211 / 2.788 | 2.220 / 3.185 |
| hover | 15.980 / 20.617 | 0.260 / 0.326 | 0.109 / 0.182 |
| definition | 0.247 / 0.365 | 0.186 / 0.246 | 0.672 / 0.784 |
| declaration | 0.210 / 0.279 | 0.219 / 0.324 | Unsupported |
| signature help | 0.206 / 0.328 | 0.236 / 0.325 | 0.082 / 0.110 |
| references | 88.344 / 109.289 | 90.824 / 96.823 | 166.328 / 207.527 |
| cross-file references | 0.605 / 0.715 | 0.607 / 0.712 | 222.267 / 267.294 |
| prepare rename | 0.103 / 0.170 | 0.097 / 0.302 | 0.109 / 0.139 |
| rename | 498.605 / 608.515 | 501.332 / 578.705 | 0.253 / 0.303 |
| cross-file rename | 506.837 / 616.374 | 509.009 / 569.374 | 60.125 / 72.936 |
| document highlights | 89.681 / 104.201 | 0.231 / 0.697 | 0.146 / 0.189 |
| linked editing | 0.286 / 0.742 | 0.141 / 0.499 | No valid reply |
| linked receiver | 0.269 / 0.654 | 0.201 / 0.302 | 0.097 / 0.121 |
| document symbols | 0.073 / 0.102 | 0.068 / 0.495 | 0.107 / 0.171 |
| workspace symbols | 0.208 / 0.289 | 0.228 / 0.658 | 1.432 / 1.721 |
| inlay hints | 0.336 / 0.449 | 0.397 / 0.734 | 0.165 / 0.213 |
| semantic tokens full | 0.116 / 0.206 | 0.123 / 0.187 | 0.194 / 0.228 |
| semantic tokens range | 0.106 / 0.143 | 0.112 / 0.176 | 0.160 / 0.187 |
| folding ranges | 0.042 / 0.073 | 0.044 / 0.091 | 0.083 / 0.114 |
| selection ranges | 0.044 / 0.060 | 0.046 / 0.079 | Crash |
| document links | 0.137 / 0.525 | 0.156 / 0.187 | Unsupported |
| code actions | 0.058 / 0.143 | 0.061 / 0.166 | 0.129 / 0.200 |
| code lens | 0.043 / 0.072 | 0.044 / 0.377 | 0.220 / 0.268 |
| code lens resolve | 0.042 / 0.070 | 0.046 / 0.091 | 0.036 / 0.091 |
| inline values | 0.052 / 0.079 | 0.052 / 0.113 | 0.131 / 0.168 |
| prepare call hierarchy | 0.051 / 0.074 | 0.049 / 0.109 | 0.095 / 0.150 |
| incoming calls | 0.226 / 0.669 | 0.231 / 0.318 | No valid reply |
| outgoing calls | 0.202 / 0.664 | 0.215 / 0.289 | No valid reply |
| formatting | 20.308 / 25.680 | 0.049 / 0.082 | 19.950 / 24.397 |
| range formatting | 20.116 / 24.466 | 0.056 / 0.076 | 18.399 / 36.112 |
| format on save | 20.246 / 24.198 | 0.042 / 0.068 | Unsupported |
| document diagnostic pull | 0.117 / 0.171 | 0.036 / 0.053 | 0.126 / 0.179 |
| unchanged diagnostic pull | 0.052 / 0.097 | 0.030 / 0.056 | Unsupported |
| workspace diagnostic pull | 0.124 / 0.167 | 0.089 / 0.323 | 0.051 / 0.079 |
| type definition | No valid reply | No valid reply | 0.126 / 0.158 |
| implementation | No valid reply | No valid reply | 0.134 / 0.175 |
| completion resolve | Unsupported | Unsupported | 0.085 / 0.167 |
| inlay hint resolve | Unsupported | Unsupported | 0.035 / 0.054 |
| workspace symbol resolve | Unsupported | Unsupported | 0.035 / 0.063 |
| semantic tokens delta | Unsupported | Unsupported | 0.181 / 0.243 |
| prepare type hierarchy | Unsupported | Unsupported | 0.089 / 0.111 |

### After edits, file events, and commands

| Operation | VLS before | VLS after | Velvet |
| --- | ---: | ---: | ---: |
| edit + completion | 1.109 / 1.144 | 1.216 / 1.273 | 17.591 / 20.853 |
| edit + imported member completion | 1.294 / 2.738 | 2.857 / 3.297 | 3.195 / 7.114 |
| edit + hover | 16.470 / 17.094 | 0.391 / 0.436 | 0.924 / 0.990 |
| edit + definition | 0.356 / 0.360 | 0.334 / 0.378 | 1.274 / 1.485 |
| edit + declaration | 0.268 / 0.378 | 0.303 / 0.307 | — |
| edit + signature help | 0.284 / 0.285 | 0.349 / 0.356 | 0.716 / 0.774 |
| edit + references | 88.882 / 90.950 | 90.728 / 99.939 | 185.271 / 193.702 |
| edit + cross-file references | 0.709 / 0.800 | 0.776 / 0.801 | 254.225 / 274.553 |
| edit + prepare rename | 177.251 / 181.154 | 186.921 / 208.657 | 0.922 / 1.031 |
| edit + rename | 803.731 / 817.188 | 835.863 / 888.095 | 0.899 / 1.128 |
| edit + cross-file rename | 710.754 / 722.257 | 728.007 / 733.918 | 77.608 / 85.322 |
| edit + document highlights | 91.119 / 93.916 | 0.372 / 0.399 | 0.964 / 1.332 |
| edit + linked editing | 281.003 / 286.704 | 282.503 / 284.384 | — |
| edit + linked receiver | 194.533 / 194.541 | 190.411 / 196.570 | 0.826 / 0.859 |
| edit + document symbols | 0.222 / 0.251 | 0.240 / 0.258 | 1.072 / 1.084 |
| edit + inlay hints | 97.070 / 101.426 | 96.221 / 101.828 | 2.684 / 2.905 |
| edit + semantic tokens full | 0.286 / 0.478 | 0.288 / 0.346 | 2.878 / 2.926 |
| edit + semantic tokens range | 0.217 / 0.621 | 0.192 / 0.201 | 1.800 / 1.910 |
| edit + folding ranges | 0.123 / 0.159 | 0.149 / 0.228 | 0.735 / 0.885 |
| edit + selection ranges | 0.111 / 0.119 | 0.104 / 0.112 | — |
| edit + document links | 0.230 / 0.234 | 0.244 / 0.245 | — |
| edit + code actions | 0.105 / 0.142 | 0.143 / 0.166 | 0.783 / 0.917 |
| edit + code lens | 0.090 / 0.090 | 0.105 / 0.123 | 0.911 / 1.141 |
| edit + inline values | 0.093 / 0.126 | 0.126 / 0.175 | 1.823 / 1.838 |
| edit + prepare call hierarchy | 0.091 / 0.097 | 0.119 / 0.199 | 0.771 / 0.796 |
| edit + syntax diagnostic | 0.432 / 0.755 | 1.470 / 1.589 | No valid reply |
| edit + syntax recovery | 0.251 / 0.339 | 0.344 / 0.402 | — |
| edit + type diagnostic | 7.055 / 7.229 | 7.145 / 7.931 | No valid reply |
| edit + type diagnostic pull | 0.070 / 0.074 | 0.084 / 0.091 | — |
| edit + type recovery | 0.334 / 0.360 | 0.327 / 0.353 | — |
| save + syntax diagnostic | 0.312 / 0.564 | 0.275 / 0.278 | 435.576 / 459.406 |
| save + syntax recovery | 0.715 / 0.736 | 0.668 / 0.697 | 574.400 / 715.240 |
| save + type diagnostic | 0.713 / 0.822 | 0.641 / 0.868 | 501.584 / 600.037 |
| save + type diagnostic pull | 0.054 / 0.072 | 0.407 / 0.463 | 0.124 / 0.182 |
| save + type recovery | 0.585 / 0.701 | 0.510 / 0.974 | 580.074 / 684.946 |
| watched file create | 0.317 / 0.773 | 0.307 / 0.606 | No valid reply |
| watched file rename | 0.348 / 0.762 | 0.353 / 0.689 | No valid reply |
| watched file delete | 0.219 / 0.294 | 0.211 / 0.270 | No valid reply |
| open + document symbols | 0.097 / 0.118 | 0.103 / 0.105 | No valid reply |
| close + disk symbols | 0.833 / 1.196 | 0.857 / 0.875 | No valid reply |
| execute run main | 512.902 / 528.434 | 545.252 / 604.278 | — |
| will rename import | Unsupported | Unsupported | 0.178 / 0.252 |
| add workspace folder | No valid reply | No valid reply | No valid reply |
| remove workspace folder | No valid reply | No valid reply | No valid reply |
| edit + type definition | — | — | 0.943 / 0.970 |
| edit + implementation | — | — | 0.700 / 0.728 |
| edit + prepare type hierarchy | — | — | 0.689 / 0.832 |
| execute sort imports | — | — | 0.097 / 0.140 |
| didCreateFiles | — | — | No valid reply |
| didRenameFiles | — | — | No valid reply |
| didDeleteFiles | — | — | No valid reply |

## 40 sibling files

### Startup and first request

| Operation | VLS before | VLS after | Velvet |
| --- | ---: | ---: | ---: |
| initialize | 6.668 / 8.005 | 6.097 / 6.697 | 8.217 / 10.550 |
| completion | 9.751 / 12.442 | 9.110 / 10.058 | 1044.779 / 1429.215 |
| imported member completion | 17.410 / 22.347 | 15.361 / 16.888 | 22.553 / 64.483 |
| hover | 26.009 / 31.370 | 1.088 / 1.190 | 2.188 / 2.400 |
| definition | 0.663 / 0.775 | 0.995 / 1.112 | 3.230 / 8.059 |
| declaration | 0.610 / 1.564 | 0.471 / 0.569 | Unsupported |
| signature help | 0.952 / 1.004 | 0.787 / 0.975 | 0.182 / 0.274 |
| references | 165.787 / 183.167 | 158.520 / 161.837 | 259.464 / 327.960 |
| cross-file references | 2.326 / 2.409 | 3.304 / 3.575 | 323.089 / 447.228 |
| prepare rename | 331.022 / 345.117 | 307.416 / 327.346 | 0.147 / 0.243 |
| rename | 1195.057 / 1348.838 | 991.421 / 1094.808 | 0.300 / 0.557 |
| cross-file rename | 1333.206 / 1770.545 | 1077.652 / 1372.407 | 92.259 / 127.514 |
| document highlights | 165.434 / 204.573 | 0.415 / 0.681 | 0.242 / 0.345 |
| linked editing | 1.569 / 2.166 | 0.530 / 0.907 | No valid reply |
| linked receiver | 317.823 / 409.258 | 260.772 / 353.002 | 0.195 / 0.383 |
| document symbols | 0.583 / 0.645 | 0.485 / 0.550 | 0.785 / 1.173 |
| workspace symbols | 0.579 / 0.592 | 0.491 / 0.587 | 71.521 / 108.242 |
| inlay hints | 165.158 / 205.814 | 134.679 / 171.528 | 14.391 / 17.446 |
| semantic tokens full | 1.846 / 1.966 | 1.550 / 1.714 | 324.351 / 412.353 |
| semantic tokens range | 1.389 / 1.581 | 1.095 / 1.358 | 1.888 / 2.394 |
| folding ranges | 0.224 / 0.244 | 0.178 / 0.233 | 0.599 / 0.930 |
| selection ranges | 0.089 / 0.095 | 0.075 / 0.099 | Crash |
| document links | 1.403 / 1.758 | 1.113 / 1.340 | Unsupported |
| code actions | 0.175 / 0.194 | 0.124 / 0.130 | 1210.751 / 1539.814 |
| code lens | 0.210 / 0.240 | 0.172 / 0.179 | 0.966 / 1.869 |
| code lens resolve | 0.102 / 0.108 | 0.066 / 0.074 | 0.143 / 0.187 |
| inline values | 0.140 / 0.159 | 0.105 / 0.119 | 0.672 / 2.747 |
| prepare call hierarchy | 0.322 / 0.383 | 0.224 / 0.270 | 0.244 / 2.684 |
| incoming calls | 3.677 / 4.637 | 2.912 / 3.341 | No valid reply |
| outgoing calls | 0.619 / 0.688 | 0.508 / 0.530 | No valid reply |
| formatting | 3397.461 / 3681.811 | 2462.509 / 3072.604 | 3549.234 / 3737.265 |
| range formatting | 30.805 / 33.660 | 0.167 / 0.181 | 30.132 / 32.492 |
| format on save | 27.372 / 33.481 | 0.081 / 0.086 | Unsupported |
| document diagnostic pull | 0.476 / 0.517 | 0.259 / 0.282 | 0.190 / 0.207 |
| unchanged diagnostic pull | 0.132 / 0.210 | 0.082 / 0.119 | Unsupported |
| workspace diagnostic pull | 0.377 / 0.413 | 0.278 / 0.328 | 0.064 / 0.100 |
| type definition | No valid reply | No valid reply | 1.651 / 2.299 |
| implementation | No valid reply | No valid reply | 0.333 / 0.460 |
| completion resolve | Unsupported | Unsupported | 0.242 / 0.261 |
| inlay hint resolve | Unsupported | Unsupported | 0.130 / 0.250 |
| workspace symbol resolve | Unsupported | Unsupported | 0.127 / 0.415 |
| semantic tokens delta | Unsupported | Unsupported | 2.590 / 3.516 |
| inline completion | Unsupported | Unsupported | No valid reply |
| prepare type hierarchy | Unsupported | Unsupported | 0.167 / 0.278 |
| type hierarchy supertypes | Unsupported | Unsupported | No valid reply |
| type hierarchy subtypes | Unsupported | Unsupported | No valid reply |

### Steady-state requests

| Operation | VLS before | VLS after | Velvet |
| --- | ---: | ---: | ---: |
| completion | 2.487 / 3.580 | 1.991 / 4.923 | 39.667 / 103.048 |
| imported member completion | 2.404 / 5.522 | 2.399 / 7.964 | 4.505 / 7.083 |
| hover | 25.019 / 29.118 | 0.679 / 1.450 | 0.185 / 0.356 |
| definition | 0.695 / 0.826 | 0.516 / 1.234 | 2.381 / 3.052 |
| declaration | 0.561 / 0.830 | 0.531 / 1.132 | Unsupported |
| signature help | 0.668 / 0.930 | 0.602 / 1.319 | 0.141 / 0.325 |
| references | 162.114 / 183.202 | 144.381 / 238.080 | 241.715 / 648.904 |
| cross-file references | 2.193 / 2.696 | 2.272 / 4.025 | 329.108 / 670.682 |
| prepare rename | 0.367 / 0.600 | 0.343 / 1.278 | 0.167 / 1.841 |
| rename | 1037.234 / 1177.388 | 959.345 / 1681.417 | 0.366 / 2.570 |
| cross-file rename | 1021.699 / 1125.428 | 944.203 / 1571.687 | 92.101 / 181.708 |
| document highlights | 159.554 / 177.596 | 0.475 / 0.952 | 0.222 / 7.504 |
| linked editing | 1.861 / 5.007 | 0.580 / 6.015 | No valid reply |
| linked receiver | 1.178 / 1.337 | 0.243 / 0.444 | 0.149 / 1.806 |
| document symbols | 0.415 / 0.569 | 0.416 / 0.665 | 0.705 / 9.184 |
| workspace symbols | 0.480 / 0.671 | 0.457 / 1.240 | 64.307 / 171.174 |
| inlay hints | 1.930 / 2.290 | 1.984 / 4.409 | 0.676 / 7.686 |
| semantic tokens full | 1.598 / 1.930 | 1.515 / 2.571 | 2.374 / 6.890 |
| semantic tokens range | 1.332 / 1.713 | 1.242 / 2.120 | 1.075 / 1.733 |
| folding ranges | 0.199 / 0.241 | 0.200 / 0.323 | 0.586 / 0.864 |
| selection ranges | 0.076 / 0.116 | 0.090 / 0.240 | Crash |
| document links | 1.297 / 1.459 | 1.292 / 1.969 | Unsupported |
| code actions | 0.136 / 0.272 | 0.121 / 0.540 | 0.921 / 1.348 |
| code lens | 0.190 / 0.273 | 0.161 / 0.361 | 0.692 / 0.966 |
| code lens resolve | 0.081 / 0.196 | 0.070 / 0.223 | 0.078 / 0.120 |
| inline values | 0.108 / 0.170 | 0.101 / 0.175 | 0.532 / 0.709 |
| prepare call hierarchy | 0.258 / 0.317 | 0.245 / 0.409 | 0.181 / 0.292 |
| incoming calls | 3.595 / 4.497 | 3.519 / 5.828 | No valid reply |
| outgoing calls | 0.600 / 1.138 | 0.579 / 1.070 | No valid reply |
| formatting | 26.538 / 30.911 | 0.076 / 2.608 | 29.587 / 43.222 |
| range formatting | 25.823 / 31.894 | 0.069 / 10.491 | 27.392 / 90.676 |
| format on save | 25.846 / 33.680 | 0.063 / 0.144 | Unsupported |
| document diagnostic pull | 0.384 / 0.477 | 0.268 / 0.492 | 0.193 / 10.777 |
| unchanged diagnostic pull | 0.123 / 0.271 | 0.091 / 0.221 | Unsupported |
| workspace diagnostic pull | 0.348 / 0.490 | 0.297 / 0.579 | 0.083 / 8.155 |
| type definition | No valid reply | No valid reply | 0.203 / 0.455 |
| implementation | No valid reply | No valid reply | 0.199 / 0.325 |
| completion resolve | Unsupported | Unsupported | 0.152 / 1.063 |
| inlay hint resolve | Unsupported | Unsupported | 0.073 / 0.151 |
| workspace symbol resolve | Unsupported | Unsupported | 0.106 / 0.242 |
| semantic tokens delta | Unsupported | Unsupported | 2.249 / 11.509 |
| prepare type hierarchy | Unsupported | Unsupported | 0.160 / 0.226 |

### After edits, file events, and commands

| Operation | VLS before | VLS after | Velvet |
| --- | ---: | ---: | ---: |
| edit + completion | 3.046 / 3.821 | 3.612 / 4.337 | 42.683 / 43.807 |
| edit + imported member completion | 4.335 / 4.751 | 2.872 / 8.190 | 8.861 / 9.305 |
| edit + hover | 19.645 / 24.884 | 1.836 / 2.396 | 5.596 / 5.822 |
| edit + definition | 1.150 / 1.288 | 1.386 / 1.829 | 6.154 / 6.493 |
| edit + declaration | 1.224 / 1.526 | 1.499 / 2.203 | — |
| edit + signature help | 1.104 / 1.507 | 1.665 / 2.327 | 5.119 / 5.303 |
| edit + references | 155.898 / 168.094 | 164.331 / 232.625 | 223.135 / 224.498 |
| edit + cross-file references | 3.540 / 4.429 | 3.696 / 4.583 | 270.532 / 318.263 |
| edit + prepare rename | 333.263 / 337.366 | 332.867 / 535.827 | 5.124 / 8.953 |
| edit + rename | 1562.776 / 1573.440 | 1762.139 / 2257.490 | 3.937 / 11.940 |
| edit + cross-file rename | 1394.439 / 1667.334 | 1507.919 / 1973.027 | 77.093 / 94.744 |
| edit + document highlights | 180.512 / 211.651 | 1.115 / 3.130 | 4.253 / 4.748 |
| edit + linked editing | 543.861 / 656.244 | 497.875 / 851.121 | — |
| edit + linked receiver | 366.606 / 415.301 | 339.051 / 514.234 | 3.677 / 4.239 |
| edit + document symbols | 1.406 / 1.518 | 1.308 / 1.487 | 9.751 / 11.001 |
| edit + inlay hints | 181.145 / 215.954 | 171.970 / 261.149 | 17.315 / 17.856 |
| edit + semantic tokens full | 2.272 / 2.276 | 1.823 / 2.916 | 287.292 / 329.487 |
| edit + semantic tokens range | 1.783 / 2.308 | 1.636 / 2.404 | 11.670 / 13.732 |
| edit + folding ranges | 0.289 / 0.432 | 0.294 / 0.999 | 3.983 / 4.886 |
| edit + selection ranges | 0.233 / 0.275 | 0.202 / 1.141 | — |
| edit + document links | 1.694 / 1.984 | 1.552 / 2.645 | — |
| edit + code actions | 0.252 / 0.409 | 0.329 / 0.435 | 4.072 / 4.827 |
| edit + code lens | 0.412 / 0.436 | 0.439 / 0.527 | 3.960 / 5.064 |
| edit + inline values | 0.304 / 0.430 | 0.345 / 0.574 | 11.022 / 13.079 |
| edit + prepare call hierarchy | 0.515 / 0.759 | 0.540 / 1.563 | 4.058 / 4.495 |
| edit + syntax diagnostic | 0.723 / 1.131 | 0.699 / 1.029 | No valid reply |
| edit + syntax recovery | 0.660 / 0.809 | 0.655 / 1.100 | — |
| edit + type diagnostic | 11.485 / 15.124 | 11.496 / 24.675 | No valid reply |
| edit + type diagnostic pull | 0.109 / 0.113 | 0.095 / 0.690 | — |
| edit + type recovery | 0.677 / 1.025 | 0.648 / 1.378 | — |
| save + syntax diagnostic | 1.260 / 1.746 | 0.523 / 1.603 | 499.189 / 500.229 |
| save + syntax recovery | 1.248 / 1.656 | 1.232 / 3.139 | 841.548 / 870.619 |
| save + type diagnostic | 4.447 / 5.757 | 4.087 / 8.755 | 742.746 / 784.611 |
| save + type diagnostic pull | 0.096 / 0.106 | 0.079 / 4.311 | 0.760 / 0.980 |
| save + type recovery | 1.176 / 1.422 | 1.428 / 4.499 | 808.380 / 883.275 |
| watched file create | 0.646 / 1.357 | 0.732 / 1.777 | No valid reply |
| watched file rename | 0.696 / 0.946 | 0.842 / 2.940 | No valid reply |
| watched file delete | 0.457 / 0.622 | 0.606 / 1.314 | No valid reply |
| open + document symbols | 0.174 / 0.277 | 0.224 / 0.628 | No valid reply |
| close + disk symbols | 2.076 / 4.139 | 1.838 / 3.062 | No valid reply |
| execute run main | 795.963 / 880.648 | 771.153 / 1037.768 | — |
| will rename import | Unsupported | Unsupported | 0.240 / 0.294 |
| add workspace folder | No valid reply | No valid reply | No valid reply |
| remove workspace folder | No valid reply | No valid reply | No valid reply |
| edit + type definition | — | — | 5.622 / 6.076 |
| edit + implementation | — | — | 4.916 / 8.909 |
| edit + prepare type hierarchy | — | — | 3.622 / 4.275 |
| execute sort imports | — | — | 0.264 / 0.426 |
| didCreateFiles | — | — | No valid reply |
| didRenameFiles | — | — | No valid reply |
| didDeleteFiles | — | — | No valid reply |
