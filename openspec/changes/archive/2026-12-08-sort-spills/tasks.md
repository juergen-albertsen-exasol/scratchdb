## 1. Tests first

- [x] 1.1 SLT `tests/slt/memory-management/sort_spills.slt`: "Sort spills under a small limit", "Several columns, strings and NULLs", "Lists are sorted across runs", "DISTINCT ON over a spilled sort", "Export of a spilled sort" (`$__TEST_DIR__`), "An empty input does not spill", "Spilling turned off", "Other operators still count"
- [x] 1.2 SLT `queries_at_the_limit.slt`: the sort record that expected `resources` now expects `1` (moved to `sort_spills.slt`)
- [x] 1.3 SLT `tests/slt/memory-management/temp_directory.slt`: "Set, shown and reset", "Turned off", "Not a string"
- [x] 1.4 SLT `sql-admin/settings.slt`: "SHOW ALL" (`temp_directory` set first), "Sources and scopes", "The temporary directory's row"
- [x] 1.5 Zig tests (`src/session/session.zig`): "Default in memory" (`TMPDIR` injected), "Default with a data directory", "Created when needed", "Unusable directory", "A failure while spilling leaves nothing behind" (directory listed empty), saved across a restart and from the config file (relative to the file)
- [x] 1.6 Zig tests (`src/exec/sort.zig`, design D10): spilled sort equals the in-memory sort for every test type and both NULL placements, lists and structs; top-N with spills for every `keep` of the existing test; hidden columns; `stop` during the merge; multi-pass merge (fan-in 2); refusal and retry; no file names left in the directory
- [x] 1.7 Zig tests (`src/exec/spill.zig`): a file created, its name gone at once, written and read back at offsets; a directory created with parents; an unusable directory fails

## 2. Shared pieces

- [x] 2.1 `git mv src/storage/encoding.zig src/exec/encoding.zig`; `storage` imports `exec.encoding`; doc comment names both users; runs skip the CRC (D4)
- [x] 2.2 `src/exec/spill.zig`: `TempFile` (create, unlink, positional write and read, close), directory creation with the `io` error (D3)
- [x] 2.3 `pipeline.Env.spill` with the gauge (`available`, `refused`) (D7)

## 3. The sort

- [x] 3.1 Budget and spilling of runs; top-N switching to cut runs (D5, D6)
- [x] 3.2 Refusal and retry (D5)
- [x] 3.3 The k-way merge with the in-memory last run, `stop`, top-N end; multi-pass with two files (D6)

## 4. The setting

- [x] 4.1 `settings.zig`: `temp_directory` (global, string, absolute, `''`), its default from `data_dir` or `TMPDIR` (D2)
- [x] 4.2 `session.zig`: `Env.spill` from the setting and the accounting allocator; config file paths relative to the file

## 5. Docs

- [x] 5.1 `AGENTS.md` (engine notes: the sort's spills, `encoding.zig` in `exec`; layout of `src/exec/` and `src/storage/`), `ARCHITECTURE.md` (memory section, modules), `README.md` (temporary files), `ROADMAP.md` (13.2 done, 13.3 next)
  - `ROADMAP.md` is left for archiving, where the step gets its archive link (the owner edits it in parallel).

## 6. Verification

- [x] 6.1 `zig build check` passes
- [x] 6.2 `openspec validate sort-spills --strict` passes
