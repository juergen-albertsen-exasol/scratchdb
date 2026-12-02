## Context

Built-in scalar functions are a fixed table in `Binder.call`
(`src/plan/binder.zig`) and a `bound.Function` enum evaluated in
`exec/eval.zig` (`call`). There is no function registry, no statement other
than queries (`ast.Statement` has only `query`), and `Database` holds only
the accounting allocator and `io`. Vectors already use Arrow's layout:
validity bitmaps in `u64` words (LSB first, as Arrow), fixed-width values,
and 16-byte string views, which differ from Arrow's `Utf8View` only for
strings longer than 12 bytes (a pointer where Arrow has buffer index and
offset).

Linux builds link glibc 2.28 dynamically and macOS builds link libSystem,
so `dlopen` is available on both release targets (ROADMAP "Platforms",
"Linux release builds").

All behavior decisions were made on 2026-12-01 and 2026-12-02 and are
recorded below (from `ROADMAP.md`; the rows are removed there when this
change is archived).

## Behavior decisions

Taken from ROADMAP.md: "Z2d behavior" (1)–(7), "Extension ABI", "Loading
extensions", "Extension scope", "Extension trust", "Extension points grow
with the engine". In short:

1. `LOAD '<path>'` is specified and shipped in Z2d under the capability
   `extensions`; the "hello" extension is test-only. `LOAD name`,
   `extension_directory`, the extension settings and `scratchdb_extensions()`
   come with Z5b. (PostgreSQL `LOAD 'file'` for superusers; DuckDB 2.0.1
   `LOAD 'path'` and `LOAD name`, tested; SQLite `load_extension('path')`,
   off by default. Rejected: hidden behind a build option until Z5b; a
   visible `LOAD` without a spec.)
2. One suffix on every platform, `.sdbx`; the path is taken as written, no
   suffix is added (DuckDB `.duckdb_extension` everywhere, tested;
   PostgreSQL `.so`/`.dylib`, tested; SQLite adds the platform suffix,
   documentation. Rejected: platform suffixes; `.scratchdb_extension`,
   `.scratchext`, `.sdext`; `.sdb`, used by SQL Anywhere and Windows).
3. Build id: the version for release builds, version plus git commit
   otherwise (`0.2.0-dev-9f2eff0`, `-dirty` for uncommitted changes); the
   platform is not part of it, the OS refuses libraries of another
   architecture (DuckDB: version for releases, commit for development
   builds; PostgreSQL `PG_MODULE_MAGIC`: major version and build constants;
   SQLite: none; documentation. Rejected: always version plus commit; a hash
   of the host API, which misses changed meanings; a random id per build).
4. A function name that already exists, built in or from another extension,
   fails `LOAD`, and nothing of that extension is registered; overloading by
   argument types is for Z5b (DuckDB 2.0.1 lets a macro named `upper`
   replace the built-in, tested; PostgreSQL resolves `pg_catalog` first;
   SQLite replaces. Rejected: built-in wins silently; extension wins).
5. The `scratchdb-extension` Zig package lives in this repository as a
   module of our `build.zig.zon`, so boundary, wrapper and build id change
   in one commit; the test extensions use it like an outside author would
   (DuckDB keeps its C extension header in the main repository plus a
   template repository; PostgreSQL and SQLite ship headers with the main
   source. Rejected: a repository of its own).
6. A nightly CI job builds `scratchdb` and `hello.sdbx` and runs `LOAD` on
   each tested target: Linux x86_64 in a `debian:10` container (glibc 2.28)
   and macOS arm64, on matching runners, no emulation, no new action.
7. `LOAD` is always allowed in Z2d (only the CLI exists, where the decided
   default is on); Z5 adds `allow_extension_loading`, Z9 turns it off by
   default for `serve`.
8. The boundary is the C ABI (`extern struct`, `callconv(.c)`), batches
   cross as Arrow C Data Interface structs, every host service comes
   through a function table, no ABI stability is promised: an extension of
   another build is refused with an error, not a crash.
9. `LOAD` is database-wide; loading again is a no-op; there is no `UNLOAD`.

## Goals / Non-Goals

**Goals:**
- The whole path once, end to end, on both release targets: file → `dlopen`
  → build-id check → init through the host table → registry → binder →
  vectors exported as Arrow arrays → extension → Arrow array imported back.
- A Zig wrapper that makes writing an extension feel like writing Zig.
- Every failure mode a user can hit is a categorized error, never a crash
  of the host (a crash *inside* extension code cannot be prevented).

**Non-Goals:**
- See the proposal. In particular: types other than `VARCHAR` across the
  boundary, other extension points, settings, `scratchdb_extensions()`.

## Decisions

### D1. Modules and directories

- `src/extension.zig` with `src/extension/` (new directory; imports: std
  only): the `scratchdb-extension` package.
  - `extension/abi.zig`: the C boundary, shared by host and extensions:
    symbol names, `HostApi`, `ScalarFn`, `Status`, `ArrowSchema`,
    `ArrowArray` (the Arrow C Data Interface structs, verbatim).
  - `extension/wrapper.zig` (re-exported by `src/extension.zig`): the
    idiomatic Zig layer for extension authors (D5).
- `build.zig` exposes it as `b.addModule("scratchdb-extension", ...)` with
  its own options module carrying the build id, so another package depends
  on `scratchdb` in its `build.zig.zon` and imports `scratchdb-extension`.
- Host side, following the existing import direction
  (`extension` is a leaf like `types`):
  - `plan/functions.zig`: `ExternalFunction` (name, argument and result
    types, `abi.ScalarFn`, user data, the extension's path for messages)
    and `Registry` (append-only list, lookup by lower-case name). The
    binder gets `*const Registry` through `binder.Env`.
  - `exec/external.zig`: calling an external function on a batch (D4).
  - `session/extensions.zig`: the loader (D3), the `HostApi` implementation,
    and the per-`Database` state: loaded libraries and the `Registry`.

Rejected: putting the boundary types in `types` (they are not SQL types, and
the extension package must not drag the engine along); a separate
repository (decision 5).

### D2. Build id

`build.zig` computes the build id once per invocation:
`-Dbuild-id=<id>` if given; otherwise `<version>-dev-<commit>` from
`git rev-parse --short=7 HEAD`, plus `-dirty` when
`git status --porcelain` prints anything; `<version>-dev` when git or the
repository is missing (e.g. a package fetched by another project).
`zig build dist` uses the plain version (release builds). The id goes into
the existing `build_options` (as `build_id`, next to `version`) and into the
wrapper's own options module, so the binary and every extension built in the
same `zig build` invocation agree.

The extension records its id as an exported, NUL-terminated data symbol
`scratchdb_extension_build_id`. The host reads it with `dlsym` before it
calls anything in the library (reading at most 64 bytes up to the NUL;
anything else counts as a mismatch). This deviates from the decided
`scratchdb_extension_init(host_api, build_id)` signature, where the
extension would compare: calling a function of a library built against
another ABI is exactly the crash the check exists to prevent, so the
comparison happens in the host, and `init` takes only the host table.

Mismatch message: `cannot load "<path>": it was built for scratchdb
<their id>, this is scratchdb <our id>` with the hint `rebuild the extension
with this scratchdb build`. `scratchdb --version` is unchanged (see Open
Questions).

### D3. Loading

`Session.execute` dispatches `ast.Statement.load` (parser: `LOAD` followed
by a string literal; `LOAD` followed by anything else is a syntax error
`LOAD takes the extension file's path in single quotes, e.g. LOAD
'hello.sdbx'`) to `session/extensions.zig`:

1. Resolve the path to an absolute one through `std.Io` (`realpath`), which
   also reports a missing file (`io`, `could not read "<path>": file not
   found`, as for Parquet). Absolute is required: `dlopen` searches the
   library path, not the working directory, for a name without a slash, so
   `LOAD 'hello.sdbx'` would otherwise miss `./hello.sdbx`.
2. `std.c.dlopen(path, RTLD_NOW | RTLD_LOCAL)`. `NOW` makes unresolved
   symbols fail here, not in the middle of a query; `LOCAL` keeps two
   extensions' symbols apart. Failure: `io`, `cannot load "<path>": <dlerror
   text>`. `std.DynLib` is not used: it opens with `LAZY` and its `close`
   ends in `unreachable` when `dlclose` fails.
3. If the handle is one this `Database` already holds, `dlclose` it (to
   balance the reference count) and return: a no-op. The dynamic linker
   returns the same handle for the same file under any spelling, which
   gives decision 9's identity without comparing paths.
4. `dlsym` the build id (D2), then `scratchdb_extension_init`; a missing
   symbol is `io`, `"<path>" is not a scratchdb extension: it has no
   <symbol>`.
5. Call `init(&host_api)`. Registrations go into a pending list; each is
   validated as it arrives: name `[A-Za-z_][A-Za-z0-9_]*`, argument and
   result formats supported (Z2d: `"vu"`, Arrow `Utf8View`), no conflict
   (case-insensitive) with a built-in name, the registry, or the pending
   list. Built-in names come from one list in the binder, which includes
   the aggregate names Z3 will add and `typeof`. A rejected registration
   returns an error status to the extension and is remembered.
6. After `init` returns: the first remembered rejection wins
   (`binding`, `cannot load "<path>": function "upper" already exists
   (built in)` or `(from "<other path>")`); else an error status from
   `init` gives `execution`, `cannot load "<path>": <its message>`. In both
   cases the pending list is dropped and the handle closed. Otherwise the
   pending functions are appended to the registry and the handle is kept.

The loader is compiled only when the target links libc
(`builtin.link_libc`); otherwise `LOAD` fails with `execution`, `this
scratchdb build cannot load extensions` (the static musl build). Not in the
spec: no tested build lacks libc.

Each `Database` holds its own `dlopen` reference and calls `init` with its
own host context, so two databases in one process have separate registries
(the SLT runner creates one per file). `Database.deinit` drops the registry
and `dlclose`s its handles; this is not an `UNLOAD`, since nothing of that
database can point into the library any more.

Memory: the registry, names and handle list are allocated with the
database's accounting allocator and freed in `Database.deinit`.

Error categories: everything about the file (missing, not a library, not an
extension, wrong build) is `io`, like a file that is not Parquet; a name
conflict is `binding`, like other name errors; a failure the extension
reports is `execution`.

### D4. The host table and calls across the boundary

```zig
// abi.zig (sketch; all extern / callconv(.c))
pub const Status = enum(c_int) { ok = 0, failed = 1 };
pub const ScalarFn = *const fn (
    data: ?*anyopaque, call: *Context, args: [*]const ArrowArray,
    arg_count: u32, rows: i64, out: *ArrowArray,
) callconv(.c) Status;
pub const HostApi = extern struct {
    host: *anyopaque,                         // the loading database
    register_scalar: *const fn (host, name: [*:0]const u8,
        arg_formats: [*]const [*:0]const u8, arg_count: u32,
        result_format: [*:0]const u8, f: ScalarFn, data: ?*anyopaque) callconv(.c) Status,
    alloc: *const fn (host, len: usize, alignment: u32) callconv(.c) ?[*]u8,
    free: *const fn (host, ptr: [*]u8, len: usize, alignment: u32) callconv(.c) void,
    set_error: *const fn (ctx: *Context, msg: [*]const u8, len: usize) callconv(.c) void,
};
```

`Context` is opaque to the extension; the host's error message buffer during
`init` and during each call. `alloc`/`free` go to the database's accounting
allocator, so extension memory counts against `memory_limit` once Z8
enforces it.

Calling an external function (`exec/external.zig`), per batch:
- Each argument is evaluated as usual, then exported as an `ArrowArray`
  allocated in the batch arena: a constant vector is expanded to `rows`
  values (Arrow has no constant vectors); the validity words are passed as
  they are (same bit order); `null_count` is counted. String views are
  copied (16 bytes each, no string bytes): an inline view stays as it is; a
  long view gets buffer index *i* (counting long strings) and offset 0, and
  its pointer becomes variadic data buffer *i*, with its length in the
  trailing sizes buffer. So no string byte is copied, at the cost of one
  data buffer per long string. `release` is a host function that does
  nothing (the batch arena frees everything).
- The result array must have `length == rows` and the registered format;
  `offset` is honoured; every long view's buffer index and
  `offset + length` are checked against the buffer count and sizes. A
  violation is `execution`, `function hello returned an invalid result:
  <what>`. Values are copied into a `Vector` in the batch arena
  (`Vector.set` copies long strings), then `out.release(out)` is called.
- A `failed` status: `execution`, `function hello failed: <message>`; the
  statement fails with no partial result, as any execution error.

Cost: O(rows) per argument and result, no per-byte copy on the way in, one
copy of long result strings on the way out. Acceptable for Z2d; Z5b can
let the result buffers live as long as the batch instead.

Rejected: changing `StringView` to Arrow's buffer index and offset now
(touches every string producer; Z9's Flight SQL export decides that);
copying all long strings into one data buffer (copies bytes for nothing);
`Utf8` (`"u"`) at the boundary (offsets + bytes: copies every string).

### D5. The Zig wrapper

The wrapper hides the C boundary; an extension reads like this:

```zig
const ext = @import("scratchdb-extension");
comptime { ext.declare(init); } // exports the build id and the C entry point

fn init(loader: *ext.Loader) ext.Error!void {
    try loader.scalar("hello", &.{.varchar}, .varchar, hello);
}

fn hello(call: *ext.Call, args: []const ext.Column, out: *ext.Builder) ext.Error!void {
    const names = args[0].strings();
    for (0..call.rows) |i| {
        const name = names.get(i) orelse { try out.appendNull(); continue; };
        if (name.len == 0) return call.fail("name must not be empty", .{});
        try out.appendFmt("Hello, {s}!", .{name});
    }
}
```

`ext.declare` exports `scratchdb_extension_build_id` and
`scratchdb_extension_init`, which wraps `init`'s error union into `Status`
and the message into `set_error`. `loader.scalar` builds the formats from
`ext.Type` (only `.varchar` in Z2d) and a C trampoline per function at
comptime. `ext.Builder` builds the result `ArrowArray` with the host
allocator (`call.allocator()` is a `std.mem.Allocator` over `alloc`/`free`)
and a `release` that frees it. Exact names may change during
implementation; the example in `tests/extensions/hello.zig` is the
reference.

### D6. Test extensions and the build

`tests/extensions/` (new directory, not under `src/`; test-only):

| File | Built as | Behavior |
|---|---|---|
| `hello.zig` | `hello.sdbx`, `hello_copy.sdbx` (two library artifacts, so the copy is a different file and soname), `hello_other_build.sdbx` (with a wrapper module whose build id is `0.0.0-other`) | `hello(VARCHAR) -> VARCHAR` |
| `clash.zig` | `clash.sdbx` | registers `bye`, then `upper` |
| `failing_init.zig` | `failing_init.sdbx` | `init` fails with `refused on purpose` |
| `no_entry.zig` | `no_entry.sdbx` | a shared library exporting one unrelated C function, without the wrapper |
| `scope_test.zig` | test executable in `zig build unit` | the two-session and two-database scenarios through the library API |

Each is `b.addLibrary(.{ .linkage = .dynamic })` for the build's target and
mode; a `WriteFiles` step copies the emitted libraries under their `.sdbx`
names into one directory. `zig build test-extensions` installs that
directory to `zig-out/test-extensions/` (for the CI job and by-hand
tries). The SLT run gets it with `--extension-dir <dir>`; the runner
replaces `__EXTENSION_DIR__` in every SQL text with it (DuckDB's
sqllogictest runner substitutes `__TEST_DIR__` and `__BUILD_DIRECTORY__`
the same way; documentation). A record that uses the placeholder when the
runner was given no directory fails with a message saying so.
`scope_test.zig` gets the directory through an options module. The CLI
scenario is a run step in `zig build unit` whose working directory is that
directory, so it also covers `LOAD 'hello.sdbx'` without a slash (D3 step 1).

Rejected: fixed paths under `zig-out/` in `.slt` files (`--prefix` moves
them); committing built libraries to `testdata/` (binaries per platform,
and they would carry a stale build id).

### D7. CLI output

`cli/output.zig` writes nothing for a result without columns, in every
format. Nothing else produces such a result today.

### D8. CI

A nightly (and on-demand) job `extensions-linux` on `ubuntu-24.04`:
`zig build test-extensions install -Dtarget=x86_64-linux-gnu.2.28
-Doptimize=small`, then `docker run --rm -v "$PWD/zig-out:/x:ro"
debian:10 /x/bin/scratchdb -c "LOAD '/x/test-extensions/hello.sdbx';
SELECT hello('world') AS g" --format csv` and a comparison with the
expected output. The `check-macos` job gets the same check as a last step,
natively with `-Doptimize=small`, so both targets load in a stripped
release build. No new action: Docker is on the runner; the job is gated by
the existing `changed` job.

## Risks / Trade-offs

- [A bug or panic inside an extension ends the process] → Inherent to
  native extensions (decided "Extension trust"); the host checks everything
  it receives, so a bad *result* is an error, not a crash.
- [The build id changes with every commit, so every extension must be
  rebuilt for every development build] → Intended (decision 3); releases
  use the plain version, and `-Dbuild-id` exists for deliberate overrides.
- [`git` is run on every `zig build` invocation] → Two short commands;
  without git the id falls back to `<version>-dev`.
- [The registry is unsynchronized] → Only the single-threaded CLI exists in
  Z2d. Z9 brings concurrent sessions and must make `LOAD` and binding safe
  (the registry is append-only, which makes that simple); noted for Z9.
- [One variadic buffer per long string makes wide Arrow arrays] → Only
  inside one call; an extension sees a valid `Utf8View` array. Revisit with
  Z9's Arrow export.
- [`dlclose` at `Database.deinit` while an extension keeps threads] → Our
  wrapper starts none; Z5b documents that extensions must not outlive their
  database's reference.

## What implementation changed

- **Host context with every call (changes D4's sketch).** `HostApi` has no
  `host` field; instead every call gets a `Context { api, host }`, and every
  host function takes the `*Context`: `init(ctx)`, `ScalarFn(data, ctx,
  ...)`, `register_scalar(ctx, ...)`, `alloc(ctx, ...)`, `set_error(ctx,
  ...)`. Reason: two databases that load the same file get the same
  `dlopen` handle, so the library's globals are shared; an extension that
  stored the host table from `init` in a global would send the first
  database's calls to the second database's allocator. With the context
  passed in, the wrapper keeps no state at all. `init` therefore takes the
  context (which carries the table), still not the build id (D2).
- **`release` before the context ends.** The host calls a result array's
  `release` right after copying it, inside the call, so the wrapper's
  `release` uses the call's context to free (documented in `abi.zig`).
- **Allocator during calls.** `alloc`/`free` during a call go to the batch
  arena (which the accounting allocator backs), so what an extension
  forgets to free is reclaimed with the batch; during `init` they go to the
  accounting allocator directly.
- **Rejection categories.** A name conflict or an invalid name is
  `binding`; an unsupported Arrow format is `type`; registering one name
  twice in one extension is `binding`. A rejected registration wins over
  `init`'s own status and message.
- **One data buffer per result.** The wrapper's `Builder` puts every long
  result string into one variadic buffer (`n_buffers` 4, or 3 without long
  strings); the host accepts any number of buffers and checks each view's
  buffer index and bounds.
- **Spec correction.** "The CLI prints nothing for LOAD" expected
  `Hello, x!` unquoted in CSV output; CSV quotes a value containing a comma
  (RFC 4180, cli-shell spec), so the expected line is `"Hello, x!"`.
- **CLI separators.** `scratchdb -c` printed a blank line before every
  result after the first; it now prints it only between results that print
  something, and the shell prints no blank line after `LOAD`.
- **`LOAD` of an executable.** Linux `dlopen` refuses it ("cannot
  dynamically load executable", `io`); macOS opens it, and it then fails as
  "not a scratchdb extension".
- **Local Linux check.** Docker Hub was not reachable from the Podman VM, so
  the aarch64 glibc 2.28 release build was checked in the cached
  `debian:12` image (all failure messages and a successful `LOAD`); glibc
  2.28 itself is checked by the CI job on x86_64.

## Resolved questions

- `scratchdb --version` stays as it is (`scratchdb 0.0.0`), without the
  build id (decided 2026-12-02 by the owner): the mismatch error names both
  ids, and Z5's `version()` can expose the build id through SQL. PostgreSQL
  likewise prints only its version (`postgres (PostgreSQL) 18.7`, tested);
  DuckDB 2.0.1 adds the commit (`v2.0.1 (Cyanoptera) 8d78114e90`, tested),
  SQLite 3.54 the date and source hash (tested).
