## 1. Tests first

- [ ] 1.1 SLT `tests/slt/memory-management/temp_file_cap.slt`: every scenario of "Cap on temporary files"
- [ ] 1.2 Zig tests: `spill.zig` (growth, truncation and closing counted; failure beyond the limit; a percentage resolved at creation), `disk_space.zig` (free space of a file in the temporary directory), `settings.zig` (parsing and showing sizes and percentages)

## 2. Implementation

- [ ] 2.1 `fs/disk_space.zig`: `available` for Linux and macOS (D3)
- [ ] 2.2 `spill.zig`: `Cap`, `Spill.usage`/`cap`, `TempFile.open`, `grow`, counting in `truncate`/`close`, `formatBytes`; `Partitions.add` grows (D2, D4)
- [ ] 2.3 `sort.zig`: files through `open`, runs grow (D2)
- [ ] 2.4 `settings.zig`, `session.zig`, `database.zig`: the setting, the counter, `spillOf` (D1)

## 3. Docs

- [ ] 3.1 `AGENTS.md` (engine notes, layout of `src/fs/`), `ARCHITECTURE.md` (memory section, modules), `README.md` (settings), `ROADMAP.md` (13.6 done; step 13 done) — `ROADMAP.md` when archiving

## 4. Verification

- [ ] 4.1 `zig build check` passes
- [ ] 4.2 `openspec validate temp-file-cap --strict` passes
