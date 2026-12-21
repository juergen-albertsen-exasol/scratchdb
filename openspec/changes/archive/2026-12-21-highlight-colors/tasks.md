## 1. Colors

- [x] 1.1 Tests first (`src/sql/highlight.zig`): type names as class `type` in any case and in place of names; `ARRAY`, `MAP`, `ZONE` stay keywords
- [x] 1.2 `highlight.Class.type` and the list of type names (design D2)
- [x] 1.3 Tests first (`src/cli/editor.zig`): the expected screens of every scenario with the new codes, and scenario "Type names"
- [x] 1.4 `colorOf` with the new codes (D1)
- [x] 1.5 Try the shell by hand on a pseudo-terminal

## 2. Docs

- [x] 2.1 `README.md` (the colors), `ROADMAP.md` (step 17.4's row names the change)

## 3. Verification

- [x] 3.1 `zig build check` passes
- [x] 3.2 `openspec validate highlight-colors --strict` passes
