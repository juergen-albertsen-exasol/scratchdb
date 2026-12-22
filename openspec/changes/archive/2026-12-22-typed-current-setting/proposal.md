## Why

`current_setting(name)` returns every setting as `VARCHAR`. Since step
18.3 brought the first list settings (`file_read_directories`,
`file_write_directories`), reading one as a list takes a cast
(`current_setting('file_read_directories')::VARCHAR[]`), and numbers
need one too (`CAST(current_setting('threads') AS INTEGER)`); sizes can
only be compared as text such as `'16.0 MiB'`. Step 18.4 (asked for
2026-12-22) makes `current_setting` return each setting in its own type,
so settings can be used in expressions without casts.

## What Changes

- `current_setting(name)` returns the setting's own type (decided
  2026-12-22):
  - `memory_limit` and `checkpoint_threshold`: `BIGINT`, the number of
    bytes (`SHOW` keeps `'16.0 MiB'`);
  - `threads` and `flight_port`: `BIGINT`;
  - `file_read_directories` and `file_write_directories`: `VARCHAR[]`
    (the empty list `[]` when empty, never NULL);
  - `max_temp_directory_size`: `VARCHAR`, the text `SHOW` gives, because
    the value may be a percentage (`'90% of available disk space'`);
  - `TimeZone`, `data_dir`, `config_file`, `temp_directory`, `listen`,
    `tls_cert` and `tls_key`: `VARCHAR`, as now.
  A setting without a value (`data_dir` in memory, `flight_port` without
  a server) gives a NULL of its type.
- `SHOW`, `SHOW ALL` and `information_schema.settings` are unchanged:
  every value is text there.
- **BREAKING**: expressions that use `current_setting` of a size or a
  number as text change meaning or fail, e.g.
  `current_setting('checkpoint_threshold') = '8.0 MiB'` (now a comparison
  of a `BIGINT` with text that is no number: a `type` error), and
  `current_setting('threads') || 'x'`. Casts written for the old type
  (`CAST(current_setting('threads') AS INTEGER)`,
  `current_setting('file_read_directories')::VARCHAR[]`) keep working.

How other databases do it: DuckDB returns the setting's input type
(`threads` `BIGINT`, `allowed_directories` `VARCHAR[]`, booleans
`BOOLEAN`), but sizes as text (`memory_limit` → `'38.3 GiB'`), tested
with DuckDB 2.0.1; PostgreSQL returns text for every setting (from
documentation).

## Capabilities

### New Capabilities

None.

### Modified Capabilities
- `sql-admin`: a new requirement "Typed setting values" gives the type of
  each setting's `current_setting`; "Session time zone", "Bootstrap
  settings", "List settings" and "Config file" no longer say that
  `current_setting` returns text for every setting, and their scenarios
  read the typed values.

## SQL surface

No new statement, function or setting: the result type of the existing
function `current_setting` changes.

## Non-goals

- PostgreSQL's two-argument `current_setting(name, missing_ok)`.
- Typed values in `SHOW` or `information_schema.settings` (they stay
  text, so every row of `settings` has one column type).
- A `BIGINT` form of `max_temp_directory_size` (a percentage has no
  fixed byte count).
- New settings or setting types (booleans arrive with the first boolean
  setting).

## Impact

- `src/plan/binder.zig` (`currentSetting`, `Env.Settings`),
  `src/session/settings.zig` (a typed value per setting),
  `src/session/session.zig` (`settingValue`).
- SQL logic tests in `tests/slt/sql-admin/` and
  `tests/slt/memory-management/` that read `current_setting` of sizes,
  and CLI and server tests that print it (`src/cli/run.zig`,
  `src/cli/serve.zig`).
- No dependency.
