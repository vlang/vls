## VLS - V Language Server

Build with: `v -prod .` (or plain `v .` when `-prod` fails for your
toolchain — the server still works, just slower).

Or let the compiler install it for you: `v ls --install` (see `v help ls`
for update and source-build options; the source build also tries `-prod`
first and falls back the same way).

Check the installed version with `vls --version` or `vls version`. Both print `VLS 0.0.3`
and exit without starting the server. LSP `initialize` reports the same version in `serverInfo`.

Place the vls binary in your `PATH`. For example, on Linux you can place it in `/usr/local/bin`. On
Windows, you can place it in a directory that is included in your `PATH`
environment variable.

Otherwise, you can set the path to the vls binary in your editor's settings.

### Finding the V compiler

VLS resolves the V compiler in this order:

1. `VLS_V_COMMAND` when set (a path, a `.bat`/`.cmd` launcher shim, or a bare
   name resolved through `PATH`; on Windows a missing `.exe` suffix is added
   when the `.exe` sibling exists).
2. `v` on `PATH` (with Windows executable-suffix handling).

A `.bat`/`.cmd` shim is unwrapped to the real compiler so `vlib` lookups work.
When no compiler is found, VLS answers with empty results and shows
`vls: the V compiler (v) was not found on PATH`.

Persistent diagnostics cache lives under an OS-appropriate directory
(`%LOCALAPPDATA%\vls\check-diag` on Windows,
`~/Library/Caches/vls/check-diag` on macOS, `$XDG_CACHE_HOME/vls/check-diag`
or `~/.cache/vls/check-diag` elsewhere; `VLS_DIAG_CACHE_DIR` overrides it).

### Installing VLS for your editor

- [Sublime Text](#sublime-text)

- [VS Code](#vs-code)

- [Zed](#zed)

[Other editor?](EDITORS.md)

### Sublime Text

1. Build VLS with `v .` and place the resulting `vls` binary in your `PATH`.
2. In Sublime Text, open `Package Control: Install Package` from the Command Palette and install
   both `V` (for the `source.v` syntax) and `LSP`.
3. Open `Preferences > Package Settings > LSP > Server Configurations` and add this to
   `Packages/User/LanguageServers.sublime-settings`:

```json
{
  "vls": {
    "enabled": true,
    "command": ["vls"],
    "selector": "source.v"
  }
}
```

If `vls` is not in Sublime Text's `PATH`, replace it with the absolute path to the binary. If the
V compiler is not in that `PATH` either, use absolute paths and add `VLS_V_COMMAND`:

```json
{
  "vls": {
    "enabled": true,
    "command": ["/absolute/path/to/vls"],
    "selector": "source.v",
    "env": {
      "VLS_V_COMMAND": "/absolute/path/to/v"
    }
  }
}
```

Open a folder containing a V project, then open a `.v` file. The Sublime status bar should show
that VLS has started. Use `Tools > Developer > Show Scope Name` to confirm that the file's base
scope is `source.v` if the server does not start.

### VS Code

Install the
[V extension](https://marketplace.visualstudio.com/items?itemName=vlanguage.vscode-vlang)
from the Visual Studio Marketplace. Its source and build instructions are in
[vlang/vscode-vlang](https://github.com/vlang/vscode-vlang).

Build VLS with `v .` and make the `vls` binary available in VS Code's `PATH`, or set
`v.vls.command` to its path. Set `v.executablePath` if the V compiler is not on that `PATH`.

The extension includes `V: Build`, `V: Run`, and `V: Test` in the Command Palette and in
`Tasks: Run Task`. Runnable CodeLens actions show their output in a task terminal. Test tasks
also visualize line coverage; set `v.vls.coverage.enabled` to `false` to turn that off.

### Code behind a compile-time flag

V compiles the code inside `$if flag ? { ... }` only when the program is built with `-d flag`.
VLS runs the compiler without defines, so that code used to get no errors, and hover and
go-to-definition found little or nothing in it. It now checks that code when the flag is given.

Set `vls.defines` in the editor's settings for VLS, naming the flag the code uses:

```json
"vls.defines": ["-d", "flag"]
```

The joined spelling, `["-dflag"]`, is accepted too. To keep the flag with the project rather than
in the editor, put a `vls.json` in the folder that holds the nearest `v.mod`:

```json
{ "defines": ["-d", "flag"] }
```

A `vls.json` may also set `inlayHints`, `diagnostics` and `coverageDirectory`. The settings
the editor sends win over the project's file, and the file over `VLS_DEFINES` in the environment,
which also works for an editor with no settings of its own. The nearest `vls.json` is read when a
file of its project is opened, so its switches apply before the first check rather than after it.
The keys the file accepts are listed in [`vls.schema.json`](vls.schema.json). The defines reach
the checks only: `v fmt`, hover, go-to-definition and completion run without them. The code inside
`$if !flag ? { ... }` is then the one left unchecked.

### Ownership checking

VLS accepts both lifetime spellings when reading V source: the compiler's
current `^a` form and the newer `'a` form. Single-quoted strings, string
interpolation and the `^` XOR operator keep their usual meaning; lifetimes are
recognised only where a type can begin.

Ownership checking is opt-in. Set `ownership` to `true` in `vls.json`, send
`vls.ownership` from the editor, or set `VLS_OWNERSHIP=1`. Editor settings win
over the project file, which wins over the environment. When enabled, compiler
checks receive the real `-ownership` flag. Its diagnostics use a separate cache
identity, so they never mix with normal compilation results.

```json
{ "ownership": true }
```

With `VLS_PERF_LOG=1`, VLS sends the detected compiler version and whether
ownership is enabled to the client's LSP log panel (`window/logMessage`) once
at initialize. Ownership needs a compiler with `-ownership` support; otherwise
checks report that a newer V is needed.

### Generating tests for untested functions

A coverage recording is what tells VLS which functions a test run never entered. Record one, then
point the project at it:

```sh
v -no-skip-unused -coverage vcov/ test ./
```

```json
{ "coverageDirectory": "vcov" }
```

`coverageDirectory` may also be sent by the editor as `vls.coverageDirectory`, which wins over the
file. With it set, a `.v` file whose functions were never entered offers a code action per
function: `Generate test for 'foo'`. The action runs `v cover --write-tests`, which appends one
`test_foo()` beside the source with a zero-value call and a `// TODO:` line. It is a starting
point, not a test: the generator cannot know what the function should return.

`-no-skip-unused` belongs with the recording. Without it a function nothing calls is dropped from
the build, so its coverage cannot be reported at all.

### Features

VLS provides completion and completion resolve, hover documentation, definition and type
navigation, signature help, references, rename, call and type hierarchies, formatting, semantic
tokens with delta updates, diagnostics, and workspace symbol search.

Editor presentation includes configurable inlay hints, debugger variable lookups, local-name inline
completion, reference and implementation lenses, interface hierarchy lenses, and struct field
counts. Code actions generate constructors, interfaces and `str()` methods, fill enum match arms,
convert supported if/else chains to match, and assist with imports, visibility and mutability.

Workspace file notifications keep the index and unsaved buffers current. Moving a whole module
within its project offers versioned import and module-declaration edits while preserving aliases.
Optional [VDocIndex documentation](docs/vdocindex.md) augments native hover and completion.

For large projects, [index settings](docs/indexing.md) describe optional parallel parsing and a
persistent source-index cache. Both are opt-in, and open editor buffers remain authoritative.

See [feature details and limits](FEATURES.md) and [editor setup](EDITORS.md), including command
mappings for navigation lenses. Some features require corresponding support in the editor.
The [feature settings guide](docs/feature-settings.md) lists per-project and editor switches.

#### Instant errors

![image](https://github.com/user-attachments/assets/a842e103-b3c2-427f-956f-fffff07970dc)

#### Go to definition

https://github.com/user-attachments/assets/fb4ee6ff-4765-46b7-a21e-267691253d8e

#### Autocomplete for module functions

![image](https://github.com/user-attachments/assets/0d4e1849-2e6c-47f8-9a45-322fe25d9bef)

#### Information about function parameters

![image](https://github.com/user-attachments/assets/46cc391b-fcdc-4083-ab62-97edd815ddd9)

#### Autocomplete for struct fields and methods

![image](https://github.com/user-attachments/assets/478bfd20-201a-476f-88cd-583fad52d6cc)

### Maintenance commands

```sh
vls init [directory]          # Create vls.json without replacing an existing file
vls doctor [directory]       # Check compiler, configuration and cache setup
vls clear-cache              # Remove recognized diagnostic and source-index cache entries
vls check-updates            # Compare this version with the latest GitHub release
```

These commands accept `--json` for machine-readable output and `--help` for usage.
`clear-cache` preserves unrelated files and does not clear a running session's in-memory caches.
`check-updates` reports release versions. It does not install anything or compare unreleased
commits.

### Zed

Use a V language extension with an LSP server registration. See the
[Zed setup instructions](EDITORS.md#zed) for the supported extension workflow and configuration.
VLS formatting is exposed through LSP; the server is not a stdin-to-stdout formatter command.
