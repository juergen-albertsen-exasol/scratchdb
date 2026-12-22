## 1. Tests first

- [x] 1.1 `tests/slt/sql-admin/typed_settings.slt` (sql-admin "Typed setting values"): every scenario of the requirement: sizes as bytes with `typeof` and `SHOW`, `memory_limit` against `scratchdb_memory()`, `threads * 2`, a list without a cast (`typeof`, `list_contains`, `len`), the empty list not NULL, the text settings (`TimeZone`, `max_temp_directory_size`, `temp_directory`), NULL of `BIGINT` for `flight_port` and of `VARCHAR` for `data_dir`, old casts, a size compared with text (`type`), `SHOW`/`information_schema.settings` still text; plus a list path holding `'` and `, ` read back exactly
- [x] 1.2 Rewrite the `current_setting` records of sizes in `tests/slt/sql-admin/settings.slt` to bytes (`2097152`, `16777216`, `67108864`, `1610612736`, `10000`, `512`, `0`, `2048`; type letter `I`), keeping the `SHOW` records that test the shown form (sql-admin "Checkpoint threshold setting" via "Typed setting values")
- [x] 1.3 `tests/slt/sql-admin/list_settings.slt`: the "Setting a list" record without `::VARCHAR[]` (sql-admin "List settings"); keep one record with the cast ("Old casts keep working")
- [x] 1.4 `tests/slt/sql-admin/threads_setting.slt` (`SELECT current_setting('THREADS')` as `I`) and `tests/slt/sql-admin/data_dir.slt` (`typeof` still `VARCHAR`): check and adjust type letters
- [x] 1.5 `src/cli/run.zig`: the config file test of `data_dir = ":memory:"` prints `true,8388608` (sql-admin "Config file": "data_dir \":memory:\" is not a path") and the other `checkpoint_threshold` test at line ~734 its byte value
- [x] 1.6 `src/cli/serve.zig`: "The default port" reads `flight_port` as `50051`, a number (sql-admin "Bootstrap settings")
- [x] 1.7 `src/session/session.zig` unit tests that read `current_setting('checkpoint_threshold')` as `'1.0 MiB'`: expect `1048576`

## 2. Typed values in settings

- [x] 2.1 `src/session/settings.zig`: `Setting.sqlKind()` (D1) and `Typed` with `View.typed` (D2), with unit tests for one setting of each kind, NULL bootstrap values and the empty list

## 3. Binder

- [x] 3.1 `src/plan/binder.zig`: `SettingValue` and the new `Env.Settings.value` signature (D3); `currentSetting` folds `text`, `bigint` and `list` (`list_value` of `VARCHAR` constants, the empty list as a cast of `'[]'`), every node with the call's span (D4); update its doc comment
- [x] 3.2 `src/session/session.zig`: `settingValue` converts `Typed` into `SettingValue`; any other implementer of `Env.Settings` (SLT runner, unit tests) adjusted
- [x] 3.3 `zig build focus` and `zig build slt -- sql-admin`, `zig build slt -- memory-management`, `zig build slt -- table-storage/default_values`

## 4. Docs and gate

- [x] 4.1 `README.md`: where it shows `current_setting`, the typed values (sizes in bytes, lists as lists)
- [x] 4.2 `AGENTS.md` Engine notes item 8: `current_setting` folds a typed constant (`View.typed`, `SettingValue`)
- [x] 4.3 `ROADMAP.md`: step 18.4 links the change (status `in progress` while applying)
- [x] 4.4 `zig build fmt`, then `zig build check` once
