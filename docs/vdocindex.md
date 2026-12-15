# VDocIndex documentation

VLS can enrich hover and completion documentation with a local JSON export from
[VDocIndex](https://codeberg.org/DaZhi-the-Revelator/vdocindex). Native documentation remains
available when an export is missing, malformed, too large, or does not uniquely match a symbol.
You can also opt into running VDocIndex in the background from editor settings or the environment.

## Create an export

Install VDocIndex following its own build instructions. To download or update its standard-library
index and export the result, run it explicitly:

```sh
vdocindex --all --json > /absolute/path/vdocindex.json
```

To export an existing cache without checking the network, use:

```sh
vdocindex --all --json --local-cache-only > /absolute/path/vdocindex.json
```

Include installed packages and additional local module roots with:

```sh
vdocindex --all --json --local-cache-only --packages \
  --pkg-dir /path/to/project/modules --pkg-dir /path/to/project/vendor \
  > /absolute/path/vdocindex.json
```

VDocIndex's offline mode needs an existing standard-library cache, or at least one package source.
Keep stderr separate from stdout: only the JSON array belongs in the export. Check the process exit
status before replacing an export in use. An online fallback message from some VDocIndex versions
may make stdout invalid JSON; a subsequent offline export produces the JSON alone.

For standard-library entries only, the `data/json/_index.json` file beside the VDocIndex executable
is also a compatible input. Pointing VLS at that file lets a separate VDocIndex refresh update the
documentation without another export step.

## Configure a local export

Set the following editor settings, or put the inner `vdocindex` object in a project's `vls.json`:

```json
{
  "vls": {
    "vdocindex": {
      "enable": true,
      "path": "/absolute/path/vdocindex.json",
      "replace": false,
      "packages": true
    }
  }
}
```

The same settings work in `initializationOptions`. Relative paths resolve against the document's
project root (the nearest `v.mod`), or its directory when no project root exists.

`replace: false` appends a VDocIndex section after native documentation. `replace: true` uses the
matched entry's documentation and signature. `packages: false` ignores entries marked as packages.
Deprecation messages also set completion's standard deprecated flag and tag.

Editor settings take precedence over project settings. An explicit `enable: false` disables the
integration even when a lower configuration tier enables it. With no editor or project override,
`VLS_VDOCINDEX_PATH=/absolute/path/vdocindex.json` enables the integration for that export.

## Run VDocIndex automatically

To have VLS load and refresh documentation in the background, configure an executable in editor
settings or `initializationOptions`:

```json
{
  "vls": {
    "vdocindex": {
      "enable": true,
      "executable": "vdocindex",
      "max_age_days": 0,
      "packages": true,
      "package_dirs": ["modules", "vendor"],
      "replace": false
    }
  }
}
```

An executable name is resolved on `PATH`; an absolute path is also accepted. Relative paths
containing a directory separator resolve against the project root. Setting
`VLS_VDOCINDEX_EXECUTABLE=vdocindex` is an alternative opt-in. A project's `vls.json` cannot enable
an executable by itself. With the environment opt-in, project settings can customize package
directories, cache age and presentation, or disable the integration. When `path` is set, the local
export takes precedence over the executable.

`max_age_days: 0` is the default and always passes `--local-cache-only`: VDocIndex uses its existing
standard-library cache and local package files. Set a positive number to allow an online refresh
when `data/.last_sync` beside the executable is absent, invalid or older than that many days.
A fresh timestamp still performs a local-only load to populate VLS's memory cache.

With `packages: true`, VLS passes `--packages` for VDocIndex's standard package roots and passes one
separate `--pkg-dir` argument for each existing extra directory. The project's `modules` and
`vendor` directories are included automatically. Relative `package_dirs` resolve against the
project root, a leading `~/` expands to the home directory, and duplicate roots are removed.
With `packages: false`, no package scanning arguments are passed and package entries are ignored.

VLS starts the load after initialization and also schedules it on demand if a request arrives
first. Hover and completion return available documentation immediately while a load runs. One
full-index export supplies all modules, so a new module lookup does not start another process.
Successful snapshots are refreshed on the next request after one minute; failed attempts also
wait one minute before retrying and retain the previous successful snapshot. Updating settings
cancels obsolete workers, and server shutdown cancels outstanding work.

Arguments are passed directly to the executable, without a shell. The process has a 15-second
deadline for local-only loads or a five-minute deadline when an online refresh is allowed.
`timeout_ms` can override that deadline between 100 and 300,000 milliseconds. Stdout is limited
to 16 MiB; stderr progress is drained separately and never parsed as JSON. At most two generated
snapshots or in-progress jobs are retained. A missing executable or failed refresh leaves native
documentation available.

## Matching, caching and limits

Documentation is matched to a resolved declaration by exact module, symbol kind, name, receiver
type, and source path when the export includes one. Import aliases are resolved before lookup.
Locals, parameters, comments, strings, fields and ambiguous matches keep native documentation.
The integration does not borrow documentation from a same-name symbol in a different module or
from another method receiver.

The shared cache retains at most two export files and sixteen project configurations. Each export
must be a JSON array of at most 50,000 entries and 16 MiB. Individual descriptions larger than
32 KiB are ignored. File metadata is checked at most four times per second; a full read at least
every ten seconds also detects rewrites that preserve size and coarse modification time.
Project settings are reread after one second. Invalid or deleted exports remove cached entries
when the next refresh occurs. Hover ranges and completion edits, insertion text and resolve data
are preserved.

The file-reader mode does not run VDocIndex. The executable mode uses full-index background
refreshes and logs failures; it does not display VDocIndex's per-module download percentages in
the editor. VDocIndex owns its own on-disk cache and network behavior when online refresh is
enabled. VLS does not delete that cache.
