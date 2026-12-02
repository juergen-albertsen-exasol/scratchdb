## Why

Dynamically loaded extensions are how scratchdb stays small while still
reaching domains, external systems and heavy third-party code (AGENTS.md
"Core or extension"). Z3 and Z4 are about to build the function and type
registries that extensions will plug into (Z5b); before they take shape,
Z2d proves the loading mechanism end to end on both release targets: the C
boundary, the build-id lock, batches through the Arrow C Data Interface,
and the Zig wrapper extension authors write against. The behavior decisions
are already made (ROADMAP.md, "Z2d behavior" and the extension rows under
"Decided"); this change specifies and builds them.

## What Changes

- New statement `LOAD '<path>'`: loads an extension file into the database.
  The path is taken as written (relative to the working directory, no suffix
  added); extension files use the suffix `.sdbx` by convention. `LOAD`
  returns no columns and no rows; the CLI prints nothing for it.
- `LOAD` is database-wide: every session of the database sees what it
  registered. Loading the same file again is a no-op. There is no `UNLOAD`.
- A loaded extension can register scalar functions, callable like built-in
  ones (`SELECT hello('world')`). In Z2d the boundary carries `VARCHAR`
  arguments and results only; other types come with Z5b.
- An extension whose build id differs from the running binary's is refused
  with an error naming both ids, before any of its code runs. The build id
  is the version for release builds (`0.2.0`) and version plus git commit
  for other builds (`0.0.0-dev-9f2eff0`, `-dirty` for uncommitted changes).
- A function name that already exists (built in, or from another extension)
  makes `LOAD` fail, and nothing of that extension is registered.
- An error an extension function reports becomes an `execution` error that
  names the function.
- `LOAD <name>` (without quotes) is a syntax error that points to the quoted
  path form; loading by name comes with Z5b.
- `LOAD` is always allowed in Z2d (only the CLI exists); the
  `allow_extension_loading` setting comes with Z5.
- New Zig module `scratchdb-extension` in this repository's `build.zig.zon`:
  the C boundary (host function table, Arrow C Data Interface structs) and an
  idiomatic Zig wrapper over it.
- Test-only extensions built from `tests/extensions/` (`hello.sdbx` and
  variants for the failure cases); none is shipped.
- A nightly CI job loads `hello.sdbx` into a release build on Linux x86_64
  inside a `debian:10` container (glibc 2.28); macOS arm64 is covered by the
  nightly macOS gate, whose SQL logic tests load the test extensions.

SQL surface: the statement `LOAD '<path>'`; functions registered by loaded
extensions. No settings, no system tables in this change.

## Non-goals

- `LOAD <name>`, `extension_directory`, `scratchdb_extensions()`,
  `startup_extensions`, `allow_extension_loading` (Z5, Z5b).
- Extension points other than scalar functions; argument and result types
  other than `VARCHAR`; overloading by argument types (Z5b).
- `INSTALL`, repositories, signatures (after step 8).
- `UNLOAD` (decided: never).
- A stable ABI: extensions are locked to one build.
- Windows (`LoadLibrary`) and Linux arm64 (later platform steps).
- Shipping any extension.
- Running extensions in the static musl build: there `LOAD` fails with an
  error saying the build cannot load extensions.

## Capabilities

### New Capabilities

- `extensions`: loading extension files with `LOAD '<path>'`, the build-id
  check, scope and repeat loads, failures and their categories, and calling
  scalar functions an extension registers.

### Modified Capabilities

None. (The CLI's behavior for `LOAD` is specified in `extensions`.)

## Impact

- `src/sql/`: `LOAD` statement in AST and parser.
- `src/extension/` (new) and `src/extension.zig`: the C boundary and the Zig
  wrapper; also the root of the `scratchdb-extension` module.
- `src/plan/`: function lookup falls back to the database's registry of
  extension functions; a bound call to an extension function.
- `src/exec/`: calling an extension function: vectors to Arrow C Data
  Interface arrays and back.
- `src/session/`: the extension loader (`std.DynLib`, i.e. `dlopen`), the
  build-id check, the host function table, the registry in `Database`.
- `src/cli/`: no output for results without columns.
- `src/slt/`: the runner replaces `__EXTENSION_DIR__` in SQL with the
  directory of the built test extensions.
- `build.zig`: build id option, the `scratchdb-extension` module, the test
  extensions, a `zig build test-extensions` step; `zig build slt` depends on
  them.
- `.github/workflows/ci.yml`: a nightly job for Linux x86_64 with glibc
  2.28 in `debian:10` (no new action).
- Docs: AGENTS.md (layout, capability list, build steps, engine notes),
  `openspec/config.yaml` (capability naming), README.md, ROADMAP.md.
- Dependencies: none. `std.DynLib` is Zig's standard library; loading uses
  the system's `dlopen`, which the glibc and macOS builds already link.
