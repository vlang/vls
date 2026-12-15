# Feature settings

Put these settings in a project's `vls.json`, next to its nearest `v.mod`, or in the editor's
VLS settings. Editor settings override project values one field at a time. A later complete
editor settings snapshot that omits a value removes that override. Other workspace roots
retain their own project settings.

The same objects work in `initializationOptions`, in a `vls` section, and in the configuration
returned by the client. The example shows defaults; it is not necessary to copy every key.

```json
{
  "semanticTokens": "full",
  "callHierarchy": { "incoming": true, "outgoing": true },
  "codeLens": { "enabled": true, "run": true, "tests": true },
  "presentation": {
    "referenceLenses": true,
    "implementationLenses": true,
    "inheritorLenses": true,
    "superinterfaceLenses": true,
    "structFieldLenses": true,
    "structFieldLensThreshold": 0
  },
  "inspections": {
    "unusedParameter": false,
    "unusedVariable": true,
    "unusedImport": true,
    "mutReceiver": true
  },
  "codeActions": {
    "makePublic": true,
    "implementInterface": true,
    "generateConstructor": true,
    "extractInterface": true,
    "generateStr": true,
    "convertIfToMatch": true,
    "addMissingMatchArms": true,
    "makeMutable": true,
    "addAttributes": true,
    "removeUnusedImports": true
  }
}
```

## Tokens and navigation

`semanticTokens` accepts `full`, `syntax`, or `none`. Full mode includes source-based
classifications for types, functions, methods, properties, variables, and namespaces. Syntax
mode retains keywords, comments, strings, numbers, and compile-time macro tokens, using the
same token legend. None returns no semantic tokens. Invalid mode strings are ignored, leaving
the lower configuration tier in effect.

`callHierarchy.incoming` and `callHierarchy.outgoing` independently control the corresponding
queries. Disabling one direction preserves the other.

`codeLens.enabled` controls every lens. `run` controls main-function run lenses; `tests`
controls both test-file and individual-test run lenses. These switches affect the offered
lenses, not the availability of the commands through other editor UI.

The presentation lens categories are independent. `implementationLenses` covers concrete
implementations of interfaces. `inheritorLenses` covers subinterfaces, while
`superinterfaceLenses` covers parent interfaces and interfaces satisfied by a struct.
`structFieldLensThreshold` is the minimum number of declared fields for a field-count lens.
Its default of zero keeps the existing behavior of showing one for every struct. A negative
threshold is ignored. The lens must also be enabled by `structFieldLenses` and the master
`codeLens.enabled` switch.

## Inspections and actions

The inspection flags control supplemental server checks. Turning one off does not hide
diagnostics reported by the V compiler. `unusedParameter` is opt-in; the remaining checks
are enabled by default. The server combines eligible supplemental findings with compiler
reports and avoids duplicating equivalent findings.

The action switches control whether a supported action is offered. They do not broaden an
action's supported source forms or remove its existing ambiguity checks. `addAttributes`
covers the `@[heap]`, `@[soa]`, and `@[flag]` assists. `removeUnusedImports` covers whole
unused imports and unused selective import names. `implementInterface` controls generation
of missing interface members; `extractInterface` creates an interface from public methods.

See [the schema](../vls.schema.json) for types and defaults, and
[feature details](../FEATURES.md) for behavior and source-analysis limits.
