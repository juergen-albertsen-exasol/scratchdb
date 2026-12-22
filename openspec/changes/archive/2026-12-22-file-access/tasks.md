## 1. Tests first

- [x] 1.1 `tests/slt/sql-admin/list_settings.slt` (sql-admin "List settings"): setting a list, `SHOW`, `current_setting(...)::VARCHAR[]`, `information_schema.settings`; empty, one string, `ARRAY[...]`, `RESET GLOBAL`; paths made absolute (`testdata`, `/a/./b/../c`, `x, y`); refused values (`1`, `[1]`, `[NULL]`, `['/a' || 'b']`, an empty path, `SET` without `GLOBAL`) leave `[]`; saved across `load`/`restart` (with a quote in a path)
- [x] 1.2 Update `tests/slt/sql-admin/settings.slt` (and any other file listing every setting: `bootstrap_settings.slt`, `threads_setting.slt`, `show_memory_limit.slt`, `users/create_user.slt`) for the two new rows of `SHOW ALL` and `information_schema.settings` (sql-admin "Listing settings")
- [x] 1.3 Config file tests (`src/session/config.zig` and `src/cli/run.zig`, as the existing "Config file" scenarios are tested): arrays over several lines with a comment and a trailing comma, a string as a list of one, relative paths against the file's directory; refused: a nested array, an array not closed, `[1]`, an empty path, `checkpoint_threshold = [1]` now `binding` (sql-admin "Config file": "Arrays", "Arrays the parser refuses", "Invalid values and syntax")
- [x] 1.4 TOML unit tests (`src/types/toml.zig`): arrays of each scalar kind, mixed, empty `[]`, across lines with comments, trailing comma, line numbers of entries after a multi-line array and of errors inside one, nested arrays and inline tables refused, unclosed array; a fuzz seed with an array
- [x] 1.5 `tests/slt/privileges/file_access.slt` (privileges "File access directories"): nothing open by default (read, `read_parquet`, `COPY`, no file written), an open directory, subdirectories but not the parent, reading and writing separate, admins and the local CLI unrestricted, an admin's view, a user's view following the settings (`view "mine": `), `ATTACH` and `LOAD` stay admin-only
- [x] 1.6 `tests/slt/privileges/file_paths.slt` (privileges "Paths under an allowed directory"): `..` cannot climb out, whole components (`testdata/writer`), a missing file inside (`io`) and outside (`permission`), globs (inside, `testdata/*.parquet`, `testdata/writers/../*.parquet`), `COPY` targets (new, `OVERWRITE`, `../escape.csv` not written)
- [x] 1.7 `tests/slt/privileges/database_files.slt` (privileges "Database files stay protected"): table files under an allowed directory refused (`load $__TEST_DIR__/db`, `CHECKPOINT`, a `**` glob), the temporary directory refused for `COPY`, admins read table files
- [x] 1.8 Session unit tests of symbolic links (`src/session/files.zig`, with a temporary directory): a link out of an allowed directory refused and one inside allowed; an allowed directory that is a link (both spellings of the file read); a `COPY ... (OVERWRITE)` target that links out refused and its target unchanged; a missing file behind a directory link out is `outside`; an attached data directory under an allowed directory is `protected`
- [x] 1.9 Remove or rewrite the records of the requirement "Files until file access" (`tests/slt/privileges/checks.slt` or wherever its two scenarios are tested) and the binder message test that names step 18.3

## 2. Settings with list values

- [x] 2.1 `settings.zig`: `file_read_directories` and `file_write_directories` (scope `global`, descriptions, in `Setting.all` by name), `Value.paths`, `Globals` fields, `View` accessors and list text in `View.value`, sources
- [x] 2.2 `parseExpr` for list settings (a string, or `list_value` of strings; the `binding` and `type` failures of D10); `canonical` as list text, `parseText` reading list text back
- [x] 2.3 `Database`: owned copies of the two lists (`putOwned` for lists, freed on change and at `deinit`); saved values restored at opening

## 3. TOML arrays and the config file

- [x] 3.1 `types/toml.zig`: `Value.array`, a cursor over the whole text, arrays across lines (D11); update the module's `//!` comment
- [x] 3.2 `session/config.zig`: list settings from arrays or a string, relative to the file; an array for any other setting is `binding`

## 4. The file-access check

- [x] 4.1 A real-path helper that resolves a missing path through its longest existing ancestor and follows dangling links (`files.realOf`, in `src/session/files.zig`; the glob's fixed directory is `fs.glob.parse(...).dir`), with unit tests
- [x] 4.2 `src/session/files.zig`: `Policy` (allowed directories lexical and real, protected directories) and `check(path, mode)` (D13); referenced from `src/session.zig`'s test block
- [x] 4.3 `binder.Env.Access.files(ctx, who, path, mode)` returning a verdict; `Held.accessFiles` builds the policy once per statement (acting owner's rights for views)
- [x] 4.4 Binder: `parquetFiles` checks fixed directories before expanding and every file after; `bindCopy` checks the target; the three `permission` messages and hints (D12)
- [x] 4.5 `session.zig`: drop `requireAdmin` for `COPY TO`

## 5. Docs

- [x] 5.1 `AGENTS.md`: "Repository layout" (`session/files.zig`), "Engine notes" item 44 (file checks) and item 8 (list settings, TOML arrays); `ARCHITECTURE.md` (modules table, step 18.3 attached)
- [x] 5.2 `README.md`: opening directories to users (`SET GLOBAL file_read_directories = [...]`, the config file form)
- [x] 5.3 `ROADMAP.md`: step 18.3 in progress with the change link; when archiving, done and the "File access" row removed from "Decided"

## 6. Verification

- [x] 6.1 `zig build focus` and `zig build slt -- privileges`, `zig build slt -- sql-admin` while working
- [x] 6.2 `zig build fmt`, then `zig build check` passes
- [x] 6.3 `openspec validate file-access --strict` passes
