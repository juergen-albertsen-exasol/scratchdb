## 1. Tests first

- [ ] 1.1 `tests/slt/sql-admin/settings.slt`: "Setting scopes" (global setting, without GLOBAL, back to the default, unknown and read-only), "Listing settings" (SHOW ALL, sources and scopes, described), "Checkpoint threshold setting" (sizes, invalid sizes)
- [ ] 1.2 `tests/slt/sql-admin/global_settings.slt`: the pending `settings` records rewritten for our settings; "A database-wide zone" with `session` lines; `session_time_zone.slt` updated (`SET GLOBAL TimeZone` succeeds, `SHOW ALL` supported)
- [ ] 1.3 `tests/slt/persistence/saved_settings.slt` (`load`/`restart`): "A saved setting survives a restart", "Checkpoints keep saved settings, RESET GLOBAL drops them", "The threshold starts checkpoints"
- [ ] 1.4 Session test: "Global values are per database" (two databases); storage tests: a `setting` change round-trips through the log and the catalog file
- [ ] 1.5 Parser tests: `SET GLOBAL` of any name, `RESET GLOBAL`, `SHOW ALL`; `settings` label supported; pending records without `onlyif settings`

## 2. Parser

- [ ] 2.1 `SET GLOBAL` of any name; `RESET GLOBAL name` (`ast.SettingName.global`); `SHOW ALL` (`ast.ShowList.Kind.all`) (D1, D3)

## 3. Settings

- [ ] 3.1 `settings.zig`: the setting table (scope, parse, show, description), sizes, session overrides, `Globals` (D1, D2)
- [ ] 3.2 Session: effective zone (`Session.timeZone`), `SET`/`RESET` [GLOBAL], `SHOW`, `current_setting`; checkpoint threshold from the setting (D1, D5)
- [ ] 3.3 `information_schema.settings` and `SHOW ALL` (D3)

## 4. Storage

- [ ] 4.1 Change tag `setting` (8): encoding, replay, `Directory.settings`, `Directory.saveSetting`; catalog file `settings`; `Database.openDirectory` restores `globals` (D4)

## 5. Docs

- [ ] 5.1 `AGENTS.md` (engine notes, labels), `ARCHITECTURE.md`, `README.md`, `ROADMAP.md` (persisted settings row captured)

## 6. Verification

- [ ] 6.1 `zig build check` passes
- [ ] 6.2 `openspec validate settings --strict` passes
