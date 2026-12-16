# Editor setup

Build with `v .`, then put `vls` on the editor's `PATH` or use an absolute binary path.
VLS uses standard input/output with no arguments. Put V on `PATH` too, or set
`VLS_V_COMMAND=/absolute/path/to/v`. Open the folder containing `v.mod` as your project.

## Timing a slow jump

Start VLS with `VLS_PERF_LOG=1` in its environment, then check the editor's LSP log for
`request loop method=textDocument/definition`. The `queue_ms` value shows how long the request
waited inside VLS. For `path=index`, `elapsed_ms` includes sending the answer. For `path=fallback`,
look for `worker method=textDocument/definition` with the same `id` for the background lookup time.
If you see no worker line, the request loop handled the fallback itself. These timings exclude
the editor's key handling and opening the destination file.

## Neovim

For Neovim 0.11+, use the native [LSP configuration API][nvim-lsp] in `init.lua`:

```lua
vim.filetype.add({ extension = { v = 'v', vv = 'v', vsh = 'v' } })
vim.lsp.config('vls', {
  cmd = { 'vls' },
  filetypes = { 'v' },
  root_markers = { 'v.mod', '.git' },
  settings = { vls = { inlayHints = true } },
})
vim.lsp.enable('vls')

vim.api.nvim_create_autocmd('LspAttach', {
  callback = function(event)
    local client = vim.lsp.get_client_by_id(event.data.client_id)
    if not client or client.name ~= 'vls' then return end
    vim.lsp.inlay_hint.enable(true, { bufnr = event.buf })
    vim.keymap.set('n', '<leader>cl', vim.lsp.codelens.run, { buffer = event.buf })
    vim.api.nvim_create_autocmd({ 'BufEnter', 'CursorHold', 'InsertLeave' }, {
      buffer = event.buf,
      callback = function() vim.lsp.codelens.refresh({ bufnr = event.buf }) end,
    })
    vim.lsp.codelens.refresh({ bufnr = event.buf })
  end,
})
```

Use `vim.lsp.buf.format({ async = false })` for formatting, optionally from a buffer-local
`BufWritePre` callback. Navigation lenses use the command mappings below; run/test lenses
execute on the server.

## Zed

Install **V (Vlang)**. The [lv37/zed-v extension][zed-v] registers the adapter name `v`.
Select this repository's binary explicitly so a downloaded VLS fork is not chosen instead:

```json
{
  "languages": {
    "V": {
      "language_servers": ["v"],
      "formatter": "language_server",
      "format_on_save": "on"
    }
  },
  "lsp": {
    "v": {
      "binary": { "path": "/absolute/path/to/vls", "arguments": [] },
      "settings": { "vls": { "inlayHints": true } }
    }
  }
}
```

Restart the server and confirm its binary path in Zed's LSP log. For another V extension,
use its adapter name in both places. See [Zed's settings][zed-settings] for binary overrides.
`formatter: "language_server"` uses LSP formatting; `vls -` is not a formatter command.

## CLion and other IntelliJ IDEs

Install [LSP4IJ][lsp4ij] and a V syntax/file-type plugin if desired. Add a **User-defined
language server** in LSP4IJ's settings:

| Setting | Value |
| --- | --- |
| Name | VLS |
| Command | Absolute path to `vls` |
| Transport | Standard input/output |
| File mappings | V language, or `*.v`, `*.vv`, `*.vsh` |
| Language ID | `v` |
| Environment, if needed | `VLS_V_COMMAND=/absolute/path/to/v` |

Use `vls.json` for project settings or send a `vls` configuration object from the client.
Open a V file and inspect the LSP console if the server does not attach. Standard reference
and implementation actions work independently of custom navigation-lens command mappings.

## Helix

Helix defines the V language and grammar. Override its server in
`~/.config/helix/languages.toml`:

```toml
[language-server.vls]
command = "vls"

[language-server.vls.config.vls]
inlayHints = true

[[language]]
name = "v"
language-servers = ["vls"]
roots = ["v.mod", ".git"]
auto-format = true
```

If needed, add `environment = { VLS_V_COMMAND = "/absolute/path/to/v" }` directly to the
`[language-server.vls]` table. Run `hx --health v` to inspect server detection. See the
[Helix reference][helix-languages] for project overrides. Optional UI features depend on
the installed client version; completion, navigation and formatting use the same protocol.

## Emacs

Install a V major mode such as `v-mode`, then configure Eglot:

```elisp
(require 'eglot)
(add-to-list 'eglot-server-programs '(v-mode . ("vls")))
(add-hook 'v-mode-hook #'eglot-ensure)
```

Use `M-x eglot-reconnect` after changing the command. See the [Eglot manual][eglot-config]
for `eglot-workspace-configuration`. Alternatively, with `lsp-mode`:

```elisp
(with-eval-after-load 'lsp-mode
  (lsp-register-client
   (make-lsp-client :new-connection (lsp-stdio-connection '("vls"))
                    :major-modes '(v-mode)
                    :server-id 'vls)))
(add-hook 'v-mode-hook #'lsp-deferred)
```

Use one LSP client per V buffer. Debugger inline values also require a debug adapter and
a paused stack frame; VLS does not run a debugger itself.

## VS Code and Sublime Text

The [README](README.md#installing-vls-for-your-editor) covers both clients. In VS Code,
set `v.vls.command` to the binary and `v.executablePath` to V if their paths are not detected.
In Sublime, install the **V** syntax and **LSP** packages, then add a server with
`"command": ["vls"]` and `"selector": "source.v"` to its server configurations.

Click a reference count or **Find references** to open the locations. Sublime Text LSP
2.10 and later open their native reference picker for a counted lens, or jump directly
to a single result. VS Code opens a list of choices through the language client. An
extension can use the mapping below to open VS Code's inline Peek References view.

## Kate

1. Build VLS with `v .` and place the resulting `vls` binary in your `PATH`.
2. Open `Settings > Configure Kate... > LSP Client > User Server Settings`.
3. Add this to your settings file:

```json
{
    "servers": {
        "v": {
            "command": ["vls"],
            "highlightingModeRegex": "^V$"
        }
    }
}
```

or alternatively if the `vls` binary is NOT in your `PATH`:

```json
{
    "servers": {
        "v": {
            "command": ["/absolute/path/to/vls"],
            "highlightingModeRegex": "^V$"
        }
    }
}
```

4. When you first open a V source file, approve starting the LSP when Kate asks. VLS will
   start and be added to the allowed servers list.

#### Post-Installation

To configure VLS go to `LSP Client > More Options > ...`

If you wish to temporarily disable the LSP you have two options:

- Turn on `LSP Client > Suspend All` to suspend every LSP, including VLS.

- Under `LSP Client > Allowed & Blocked Servers`, disable the VLS binary's entry.

## Presentation settings

The existing `inlayHints` master switch and `inlayHints.variableTypes` /
`inlayHints.parameterNames` switches still apply. Additional controls live in
`vls.presentation` in editor settings, or `presentation` in the project's `vls.json`:

```json
{
  "presentation": {
    "constantTypes": true,
    "enumValues": true,
    "rangeBounds": true,
    "implicitErrors": true,
    "anonymousReturns": true,
    "structFieldNames": true,
    "structFieldOrder": true,
    "referenceLenses": true,
    "implementationLenses": true,
    "structFieldLenses": true
  }
}
```

The field-count lens counts declared fields; it is not an ABI memory-size estimate.
Inline completion suggests visible local identifiers. Debugger inline values ask the
client to look up live variables; VLS does not execute code to obtain those values.

## Custom navigation lenses

VLS displays counts when it can compute them from a small, ready index. When opening a
dependency or when a lookup needs more work, the lens shows **Find references** and starts
the full search on click. In VS Code, clicking a lens with a count of two or more opens
the inline References view with source previews. The generic navigation command jumps
directly to a single result or shows a location picker for multiple results in clients
that support `window.showDocument`. Clients can also map the following commands to their own UI.

| Command | Result |
| --- | --- |
| `vls.showReferences` | Reference locations excluding the declaration |
| `vls.showImplementations` | Matching implementation/type locations |
| `vls.showFields` | Locations of a struct's declared fields |
| `vls.showInheritors` | Subinterface locations |
| `vls.showSuperinterfaces` | Satisfied interface locations |

Each command accepts three strings: `[documentUri, line, character]`. Positions are
zero-based, in the encoding negotiated for the LSP session. `workspace/executeCommand`
returns an array of LSP `Location` objects. The client must display that array in its
navigation list; returning locations alone cannot open an editor-specific picker.

### Neovim navigation-lens mapping

```lua
for _, name in ipairs({
  'vls.showReferences', 'vls.showImplementations', 'vls.showFields',
  'vls.showInheritors', 'vls.showSuperinterfaces',
}) do
  vim.lsp.commands[name] = function(command, context)
    local client = vim.lsp.get_client_by_id(context.client_id)
    if not client then return end
    client:request('workspace/executeCommand', {
      command = command.command,
      arguments = command.arguments,
    }, function(err, locations)
      if err then
        vim.notify(err.message, vim.log.levels.ERROR)
        return
      end
      local items = vim.lsp.util.locations_to_items(
        locations or {}, client.offset_encoding
      )
      vim.fn.setqflist({}, ' ', { title = command.title, items = items })
      vim.cmd.copen()
    end, context.bufnr)
  end
end
```

### VS Code extension mapping

An extension using `vscode-languageclient` can pass this middleware in its language client
options to customize lenses that use the generic navigation commands. Here, `client` is the
extension's language client instance.

```typescript
import * as vscode from 'vscode';
import type { Middleware, Location as LspLocation } from 'vscode-languageclient/node';

const middleware: Middleware = {
  async executeCommand(command, args, next) {
    if (command !== 'vls.pickReferences' && command !== 'vls.showReferences') {
      return next(command, args);
    }
    const [uri, line, character] = args ?? [];
    const locations = await client.sendRequest<LspLocation[]>('workspace/executeCommand', {
      command: 'vls.showReferences', arguments: args,
    });
    if (locations.length === 0) {
      return vscode.window.showInformationMessage('No references found.');
    }
    return vscode.commands.executeCommand(
      'editor.action.showReferences',
      client.protocol2CodeConverter.asUri(uri),
      new vscode.Position(Number(line), Number(character)),
      locations.map(location => client.protocol2CodeConverter.asLocation(location)),
    );
  },
};
```

Map the same request and result through other clients' command hooks. Disable the
corresponding lens switches if the client has no mapping and the annotations are unwanted.

[nvim-lsp]: https://neovim.io/doc/user/lsp.html
[zed-v]: https://github.com/lv37/zed-v
[zed-settings]: https://zed.dev/docs/configuring-languages
[lsp4ij]: https://github.com/redhat-developer/lsp4ij/blob/main/docs/UserDefinedLanguageServer.md
[helix-languages]: https://docs.helix-editor.com/languages.html
[eglot-config]: https://www.gnu.org/software/emacs/manual/html_mono/eglot.html
