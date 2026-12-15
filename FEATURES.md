# Language and editor features

This describes the server behavior added while closing the functional gaps identified against
Velvet. These features use VLS's existing source index, compiler integration and unsaved buffers.

## Navigation

`textDocument/typeDefinition` resolves the type of a value, field, parameter or other supported
expression. Named aliases retain their own destination; pointers, option/result wrappers,
containers and generic instances lead to the appropriate named declaration.

`textDocument/implementation` checks interface member types, method signatures and mutability.
It navigates from interfaces to concrete implementations and from concrete types or methods back
to matching interfaces. Equally named methods with incompatible signatures are excluded.

`textDocument/prepareTypeHierarchy`, `typeHierarchy/supertypes` and `typeHierarchy/subtypes`
describe structural interface relations and sum-type membership. Ambiguous and conditional
declarations are omitted. Generic relationships that cannot be established safely are also omitted.
Analysis is bounded to 1,000 candidate types; exceeding the budget is reported in the client log.

Workspace symbol search ranks exact matches, prefixes, camel/snake word-boundary matches,
substrings and longer subsequences. For example, `hR` finds `HttpRequest` and `http_request`.
Names with the same match class and score prefer shorter spellings.

## Hints and lenses

In addition to variable types and parameter names, inlay hints include constant types, implicit
enum values, range bounds, implicit `err` types, known anonymous-function return types, positional
struct field names, and field-order guidance. Hints respect the requested range and negotiated
position encoding. `inlayHint/resolve` adds explanations and available documentation.

The `presentation` object in editor settings or `vls.json` controls these additions:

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
    "inheritorLenses": true,
    "superinterfaceLenses": true,
    "structFieldLenses": true,
    "structFieldLensThreshold": 0
  }
}
```

Editor settings override individual project values. Removing a setting restores the lower tier.
Project settings remain separate across workspace roots. Each lens category has its own switch.
[Feature settings](docs/feature-settings.md) also cover master/run/test lens switches, the minimum
field count, independent call-hierarchy directions, semantic-token modes, inspections and actions.

Reference, implementation and hierarchy counts resolve lazily against the current index.
Navigation commands return `Location[]`.
[Editor command mappings](EDITORS.md#custom-navigation-lenses) show those locations in a picker.
The struct lens counts declared fields, not ABI bytes.

Enum hints stop after an initializer whose value is unknown, until an explicit numeric initializer
restores a known sequence. Anonymous-function hints omit complex or unresolved return bodies.

## Completion, inline values and semantic tokens

`completionItem/resolve` adds documentation while preserving insertion text, snippets and import
edits. `workspaceSymbol/resolve` preserves the complete location already supplied by symbol search.
[VDocIndex](docs/vdocindex.md) can enrich hover and completion with external documentation.
Hover also explains documented built-in attributes inside `@[...]` and legacy attribute brackets.
Native type hover includes interface members and known enum/flag values. Signature help includes
remaining/current fields of supported typed struct literals, while nested function calls retain
their own parameter help.

`textDocument/inlineCompletion` proposes visible local names at incomplete identifier prefixes.
It does not offer a duplicate suffix when the complete identifier is already present.

When an editor supplies a paused debugger context, `textDocument/inlineValue` returns variable
lookups for visible locals and parameters. The editor/debug adapter evaluates their runtime values.
Clients without debugger context retain the existing type-text fallback.

Semantic tokens include compile-time `macro` tokens such as `$if`, `$for` and `@FILE`, plus the
`defaultLibrary` modifier for recognized builtins. Full responses include a result ID.
`textDocument/semanticTokens/full/delta` returns a splice or a full fallback for an unknown/stale
ID. The session retains bounded per-document snapshots and drops them when documents close.

## Code actions

The additions include constructor generation, extraction of interfaces from public methods,
generation of scalar-field `str()` methods, simple if/else equality chains converted to match,
missing enum match arms, local mutability, public visibility, and heap/soa/flag attributes.
Unused-import actions handle whole imports and individual selective names, preserving other
bindings and comments. Live source uses are checked before offering a removal.

Generated match arms contain explicit TODO panic scaffolds. They need application-specific bodies.
Constructor and interface generation omit generic or embedded-field cases that need more type
analysis. `str()` generation omits recursive or unsupported field types. If-to-match conversion
requires a complete equality chain and refuses duplicate/equivalent cases or uncertain literals.
Actions honor `context.only` and preserve source text outside their edits.

## Workspace and configuration

All six file-operation lifecycle methods are registered. Create/delete preparation returns no
additional text edits. Their completion notifications, and rename notifications, update the index
and invalidate affected caches while retaining editor-owned unsaved text.

Before a whole module directory moves within one project, `workspace/willRenameFiles` offers
import-path and module-declaration edits. Moving all V files of a module together is supported too.
Existing aliases and selective-import bindings are retained, including qualified uses. Open-file
edits carry document versions. A filename-only rename does not change the module's import path.
Partial module moves, cross-project moves and incomplete indexes decline import rewrites.

Multi-root initialization and added workspace folders schedule indexing. A client advertising
`workspace.configuration` receives a `workspace/configuration` request after initialization.
Subsequent empty change notifications fetch a fresh snapshot; explicit settings supersede older
pending responses. `initializationOptions` accepts direct settings or a `vls` section.

Compiler-confirmed duplicate declarations gain same-file `relatedInformation` links to matching
declarations. Links use exact declaration identity, including method receiver types; uncertain
matches retain the original diagnostic without an added link.

Supplemental inspections cover unused parameters, locals, imports and mutable receivers whose
bodies have no observed field mutations. Parameter inspection is opt-in. The checks use live,
complete source and preserve compiler reports; equivalent compiler warnings are not duplicated.
Compiler errors, compile-time expansion, unresolved bodies and opaque mutations suppress these
additional checks. Comments and strings can conservatively count as uses. Receiver warnings do
not establish whether an interface contract requires mutability.

Workspace indexing and file watching include `.vsh` scripts. Scripts keep independent declaration
scopes, so a sibling script or regular module cannot supply their unqualified names. `.vv` files
work when opened, including diagnostics and run commands; they are not part of startup discovery.

## Protocol and distribution boundaries

Standard linked editing operates on matching identifier ranges. Opposite interpolation delimiters
have different text, so VLS does not return them as linked-editing ranges.

The repository's GPL license and existing compiler integration remain in place. Editor setup is
documented for VS Code, Sublime, Neovim, Zed, CLion/LSP4IJ, Helix, Emacs and Kate. This repository
does not publish separate editor extensions, and a documented client configuration is not a claim
that every editor UI has been manually tested.

VLS keeps its bounded incremental source index. Optional parallel parsing and persistent disk
entries are configured with `VLS_INDEX_WORKERS` and `VLS_INDEX_CACHE_DIR`; see
[indexing and cache settings](docs/indexing.md). The cache checks source content, parser version,
project identity and position encoding before reuse. Open editor buffers bypass disk entries.
This uses VLS's source-index representation rather than Velvet's PSI stubs; equivalent performance
on all projects has not been established.
