## Why

`TimeZone` and `data_dir` are the only settings today, and only for one
session. A server needs database-wide defaults that survive restarts,
users need to see which settings exist and where their values come from,
and `checkpoint_threshold` is a constant only tests can change. Step
12.2 of `ROADMAP.md` grows the settings into a table of named settings
with `SET GLOBAL`, `SHOW ALL` and saved values. Steps 12.3 (config file),
13 (`memory_limit`) and 15 (`threads`) build on it.

## What Changes

- Every setting has a scope: **session** (`TimeZone`), **global**
  (`checkpoint_threshold`, new) or **bootstrap** (`data_dir`,
  read-only).
- `SET GLOBAL <name> = <value>` changes a global setting, or the
  database-wide value of a session setting. Every session that has not
  `SET` that setting itself uses the new value, open ones included.
  `RESET GLOBAL <name>` returns to the default. `SET` without `GLOBAL`
  on a global setting fails with a hint naming `SET GLOBAL`.
- With a data directory, `SET GLOBAL` and `RESET GLOBAL` are saved
  through the write-ahead log and the catalog file, so the values
  survive restarts. In memory they last until the process ends.
- `SHOW ALL` lists every setting with its value and source.
  `information_schema.settings` holds the same with scope and a
  description.
- `checkpoint_threshold` (default 16 MiB): the size of the write-ahead
  log after which a commit starts a checkpoint. Values are sizes such as
  `'64MiB'`, `'1GB'` or a number of bytes.
- **BREAKING**: `SET GLOBAL TimeZone = ...` now succeeds. Until now it
  failed with "not a global setting".

SQL surface: `SET GLOBAL`, `RESET GLOBAL`, `SHOW ALL`, the setting
`checkpoint_threshold`, the system table `information_schema.settings`.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `sql-admin`: "Session time zone" modified (`SET GLOBAL`, `SHOW ALL`);
  "information_schema" modified (the `settings` table); new requirements
  "Setting scopes", "Listing settings" and "Checkpoint threshold
  setting".
- `persistence`: new requirement "Saved settings".

## Non-goals

- The config file and the sources `config file` and `environment` for
  settings other than `data_dir` (step 12.3).
- `memory_limit` (step 13), `threads` (step 15), extension settings
  (step 23), a setting to verify Parquet page checksums (stays an open
  item).
- `SET LOCAL` (transaction-scoped values) and `SET SESSION` as a
  spelling.
- Settings of the reference that belonged to DataFusion
  (`datafusion.*`) or to the dropped Postgres wire protocol
  (`application_name`, `extra_float_digits`, `pg_port`).

## Impact

- `src/sql/`: `SET GLOBAL` of any name, `RESET GLOBAL`, `SHOW ALL`.
- `src/session/settings.zig`: a table of settings (scope, parse, show,
  description), sizes, session overrides over database-wide values.
- `src/session/session.zig`: the session's effective zone; `SET GLOBAL`
  saved through the main data directory; the checkpoint threshold read
  from the setting.
- `src/session/introspection.zig`: `information_schema.settings`.
- `src/storage/`: the log change `setting` (tag 8), replay, the
  catalog file's `settings`, `Directory.saveSetting`.
- Tests: `tests/slt/sql-admin/settings.slt`, `global_settings.slt`,
  `session_time_zone.slt`, `tests/slt/persistence/` records, and session
  and storage unit tests.
