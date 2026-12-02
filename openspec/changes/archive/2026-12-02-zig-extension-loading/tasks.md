## 1. Boundary, wrapper and test extensions

- [x] 1.1 `src/extension.zig`, `src/extension/abi.zig` (design D1, D4): symbol names, `Status`, `ScalarFn`, `HostApi`, `Context`, `ArrowSchema`/`ArrowArray` as in the Arrow C Data Interface; unit test that the extern structs have the C Data Interface's sizes and field offsets
- [x] 1.2 `build.zig` (D2): build id (`-Dbuild-id`, git commit, `-dirty`, `<version>-dev` fallback; plain version for `zig build dist`) in `build_options` as `build_id`; the `scratchdb-extension` module with its own options module; unit test in `root.zig` that `build_id` starts with `version`
- [x] 1.3 `src/extension/wrapper.zig` (D5): `declare`, `Loader.scalar`, `Call`, `Column.strings()`, `Builder` (Utf8View result, host allocator, `release`); unit tests of `Builder` and `strings()` over hand-built `ArrowArray`s (inline and long views, NULLs, non-zero `offset`), with `std.testing.allocator` behind a fake host table
- [x] 1.4 `tests/extensions/hello.zig`, `clash.zig`, `failing_init.zig`, `no_entry.zig` (D6); `build.zig`: the libraries (`hello`, `hello_copy`, `hello_other_build` with build id `0.0.0-other`, `clash`, `failing_init`, `no_entry`), the `.sdbx` directory, `zig build test-extensions` installing it to `zig-out/test-extensions/`
- [x] 1.5 SLT runner: `--extension-dir <dir>` and the `__EXTENSION_DIR__` substitution, failing a record that uses it without a directory (unit tests in `src/slt/`); `zig build slt` passes the directory

## 2. Tests from the spec (first, failing)

- [x] 2.1 `tests/slt/extensions/load_extension_file.slt`: "Load and call a function", "Keyword in any letter case", "Function unknown before LOAD", "LOAD by name is not supported yet"
- [x] 2.2 `tests/slt/extensions/functions_from_extensions.slt`: every scenario of "Functions from extensions"
- [x] 2.3 `tests/slt/extensions/build_id_check.slt`: "Extension of another build" (message checked with a regex for `0.0.0-other`; the running id through the `-dev` or version pattern)
- [x] 2.4 `tests/slt/extensions/load_failures.slt`: every scenario of "Load failures"
- [x] 2.5 `tests/slt/extensions/function_name_conflicts.slt`: both scenarios of "Function name conflicts"
- [x] 2.6 `tests/slt/extensions/repeated_loads.slt`: "Loading the same file again"
- [x] 2.7 `tests/extensions/scope_test.zig` in `zig build unit`: "Every session of the database sees the function", "Another database does not see the function" through `scratchdb.Database`/`Session`
- [x] 2.8 `build.zig` run step in `zig build unit`, working directory the `.sdbx` directory: "The CLI prints nothing for LOAD" (`LOAD 'hello.sdbx'`, expected stdout exactly `g\n"Hello, x!"\n`, exit code 0)

## 3. Parser

- [x] 3.1 `ast.Statement.load` and parsing `LOAD '<path>'` (any letter case), the syntax error for `LOAD` without a string literal (D3); parser unit tests; `LOAD 'x'` and `LOAD x` as fuzz seed inputs of the parser fuzz test

## 4. Registry and binding

- [x] 4.1 `plan/functions.zig` (D1): `ExternalFunction`, `Registry` (append, case-insensitive lookup); the binder's built-in name list as one exported list (scalar functions, `typeof`, aggregate names); unit tests
- [x] 4.2 `binder.Env.functions`; `Binder.call` falls back to the registry; argument checks and messages as for `upper` (`type` for a non-`VARCHAR` argument, `binding` for the count); `bound.Expr.Kind.external_call`; `markColumns` and other walkers handle it; unit tests with a registry holding a fake function

## 5. Execution

- [x] 5.1 `exec/external.zig` (D4): export of flat and constant `VARCHAR` vectors to `ArrowArray` (views rewritten, one variadic buffer per long string, sizes buffer, no-op `release`); unit tests that decode the exported array back
- [x] 5.2 Import of the result: length, format, `offset`, buffer index and bounds checks (`execution`, `returned an invalid result`), copy into a `Vector`, `release` called; the `failed` status as `execution` `function <name> failed: <message>`; unit tests with fake `ScalarFn`s (valid, wrong length, bad buffer index, failing)
- [x] 5.3 `eval.zig` dispatches `external_call`, evaluating arguments for the selected rows only

## 6. Loader

- [x] 6.1 `session/extensions.zig` (D3): path resolution through `std.Io`, `dlopen(RTLD_NOW | RTLD_LOCAL)` with `dlerror` text, repeat detection by handle, build-id symbol read (max 64 bytes), entry symbol, `HostApi` implementation (accounting allocator, `set_error`), pending registrations with validation, commit or roll back and `dlclose`; compiled only with `builtin.link_libc`, else the `execution` error (check that macOS native builds report `link_libc`)
- [x] 6.2 `Database` owns the loaded handles and the `Registry`; `deinit` frees them and closes the handles; `Session.execute` runs `LOAD` and returns a result without columns
- [x] 6.3 `cli/output.zig` (D7): nothing written for a result without columns, in every format; unit test per format
- [x] 6.4 `zig build slt -- extensions` and `zig build unit` pass

## 7. CI

- [x] 7.1 `.github/workflows/ci.yml` (D8): nightly/on-demand job `extensions-linux` (release build for `x86_64-linux-gnu.2.28`, `LOAD` in `debian:10` via Docker, output compared), and the same check as the last step of `check-macos`; locally, the Linux part checked with Podman on `aarch64-linux-gnu.2.28` (native in Podman's VM), not under x86 emulation
- [x] 7.2 Trigger the workflow by hand after pushing and confirm both checks pass
  - Run 46897066878 on the branch `ci/zig-extension-loading` (2026-12-02):
    `check`, `check-macos`, `extensions-linux` (`LOAD` in `debian:10`) and
    `fuzz` (5K) all passed.

## 8. Docs

- [x] 8.1 `AGENTS.md`: repository layout (`src/extension/`, `tests/extensions/`, import direction), capability list (`extensions`), build section (`zig build test-extensions`, `-Dbuild-id`), CI paragraph (the nightly extension job), engine notes (`LOAD` flow, the `dlopen` pitfalls: absolute paths, `RTLD_NOW`, `std.DynLib`'s `unreachable`); module `//!` doc comments
- [x] 8.2 `openspec/config.yaml`: `extensions` in the capability naming rule
- [x] 8.3 `tests/slt/README.md` (if it documents runner options): `--extension-dir` and `__EXTENSION_DIR__`
- [x] 8.4 `README.md`: a short "Extensions" section (`LOAD '<path>'`, build-id lock, how to build one with `scratchdb-extension`)
- [x] 8.5 `ROADMAP.md` (when archiving): Z2d done with the archive link, next step marked; remove the "Z2d behavior" row and drop `Z2d` from the "For step" lists of the extension rows; record the Z9 note (registry synchronization)
- [x] 8.6 Record in `design.md` anything implementation changed; resolve the open question (`--version` and the build id)

## 9. Verification

- [x] 9.1 `zig build check` passes
- [x] 9.2 `openspec validate zig-extension-loading --strict` passes
