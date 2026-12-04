## 1. Tests from the spec scenarios

- [ ] 1.1 Fixtures: `testdata/zoneinfo/` (copies of `UTC`, `Europe/Berlin`, `America/New_York`, `Asia/Kolkata`; `Test/Slim` from `testdata/zoneinfo-src/` by `zic -b slim`; a version 1 `Test/NoFooter`), described in `testdata/README.md` with how to regenerate; add them to `unit_fixtures` in `build.zig` (design D11)
- [ ] 1.2 Fixtures in `scripts/fixtures.py`: a Thrift compact footer decoder/encoder; `zoned.parquet` (legacy columns without `logicalType`, `t_utc` with `isAdjustedToUTC = true`, `h FLOAT16`), `zoned_pruning.parquet` (second row group damaged), `zones_mixed/{a,b}.parquet`; run `zig build fixtures`, check the footers with pyarrow, describe them in `testdata/README.md` (design D11)
- [ ] 1.3 `tests/slt/sql-types/type_names.slt`: scenario "Timestamps with time zone" (sql-types "SQL type names")
- [ ] 1.4 `tests/slt/sql-types/date_time_types.slt`: "Refused type names" updated, "Timestamps with time zone combine with dates and timestamps" (sql-types "Date and time types")
- [ ] 1.5 `tests/slt/sql-types/date_time_text.slt`: "Time zones in TIMESTAMP and TIME text" with the hint (replaces "Time zones are refused until step 5.3")
- [ ] 1.6 `tests/slt/sql-types/timestamps_with_time_zone.slt`: "Text with and without a zone", "Shown in the session's time zone", "Instants compare as instants", "Every operator", "Casts in the session's time zone", "Daylight-saving changes", "Invalid text", "Local times beyond the years 1 to 9999", "Refused casts and aggregates"
- [ ] 1.7 `tests/slt/sql-types/time_zone_names.slt`: "Names match case-insensitively", "Offsets are east of UTC", "Unknown names", "Future daylight-saving changes"; "Without a time zone database" as a Zig test in `src/session/session.zig` (a database whose zoneinfo directory does not exist)
- [ ] 1.8 `tests/slt/sql-types/time_zone_arithmetic.slt`: "Calendar parts keep the wall clock", "Differences are elapsed time", "Arithmetic errors", "RANGE frames over instants"
- [ ] 1.9 `tests/slt/sql-admin/session_time_zone.slt`: "Set and show the time zone", "Other spellings", "Back to the default", "Setting errors"; "Settings are per session" as a Zig test in `src/session/session.zig` (two sessions of one database); "Default from the operating system" as binary checks in `build.zig` (`TZ` = `Asia/Tokyo`, `:Asia/Tokyo`, `/usr/share/zoneinfo/Asia/Tokyo`) and a unit test of `localZoneName` with injected `/etc/localtime` and `/etc/timezone` paths for the fallback to `UTC`
- [ ] 1.10 `tests/slt/query-execution/date_time_functions.slt`: "Fields of timestamps with time zone", "date_trunc of timestamps with time zone", "make_timestamptz", "Zone fields of other types"
- [ ] 1.11 `tests/slt/query-execution/at_time_zone.slt`: "Both directions", "AT LOCAL", "Zones per row and NULLs", "Daylight-saving changes through AT TIME ZONE", "Precedence", "AT TIME ZONE errors"
- [ ] 1.12 `tests/slt/query-execution/clock_functions.slt`: "Types of the clock functions", "One instant per statement", "The clock is read", "Local values follow the session's time zone", "Columns take precedence"
- [ ] 1.13 `tests/slt/parquet-reader/type_mapping.slt`: the unsupported-column scenarios on `zoned.parquet`'s `h`, "Timestamps adjusted to UTC", "Instants shown in the session's time zone", "Legacy timestamps are instants", "Pruning over instants", "Naive and zoned timestamps do not combine"
- [ ] 1.14 `src/cli/run.zig` tests: "JSON and CSV output", "Table output" (cli-shell "Timestamps with time zone in output"); binary check in `build.zig` for "The operating system's zone" (`TZ=America/New_York`)
- [ ] 1.15 Port cases from PostgreSQL's `timestamptz` and `horology` regression tests and DuckDB's `test/sql/types/timestamp/` and ICU time zone tests into the files above (or `tests/slt/sql-types/timestamptz_ported.slt`), adapted to the decided deviations (ISO offset sign, no `TIMETZ`, no abbreviations), each with its source in a comment
- [ ] 1.16 Run `zig build slt` and confirm the new records fail for the expected reasons before implementing

## 2. Zones (`src/types/timezone.zig`)

- [ ] 2.1 `Zone`, `Rules`, `Offset`; `offsetAt`, `toLocal`, `toUtc` (gap and overlap rules), `name`; unit tests over the embedded fixtures, including the 2024 Berlin gap and overlap and New York's 1850 local mean time (design D2)
- [ ] 2.2 POSIX footer rules (`Mm.w.d`, `Jn`, `n`, `/time` beyond 24 h or negative, `<...>` names); unit tests with `Test/Slim` (instants after the last transition) and with footer strings of real zones
- [ ] 2.3 TZif reader for versions 1 to 4 with every count and index checked before allocating; unit tests of truncated and inconsistent files (each an error, never a panic); fuzz tests of the reader and the footer parser seeded with the fixtures
- [ ] 2.4 `Zones`: name validation, `UTC`/`Z` and ISO offsets, exact and case-insensitive lookup (directory walk once, TZif magic check), cache owned by the database's allocator, mutex, messages for unknown names and a missing directory; unit tests against `testdata/zoneinfo` (design D3)
- [ ] 2.5 `Cursor` for runs of nearby instants; unit test that it gives the same results as `offsetAt` across transitions

## 3. Type, text and values

- [ ] 3.1 `SqlType.timestamptz` (name, `family`, `commonType`, physical `i64`), registry names `TIMESTAMP WITH TIME ZONE`/`TIMESTAMPTZ`, refusal of `TIME WITH TIME ZONE`/`TIMETZ` with the hint, precision parameters refused (design D1)
- [ ] 3.2 `datetime`: parse a timestamp with its zone part (`Z`, offsets with optional seconds, names); `TIMESTAMP`/`DATE`/`TIME` text with a zone fails with the `TIMESTAMPTZ` hint; `writeTimestampTz`; unit tests; extend the date/time parser fuzz test with zoned inputs (design D6)
- [ ] 3.3 `value.convert`, `writeText`, `toText` take a `Zone`; `castable` and `convert` for the new pairs; update every call site (binder, eval, scan, prune, aggregate, subquery, pipeline, CLI, SLT runner)
- [ ] 3.4 File schemas: the lossless-widening check refuses `TIMESTAMPTZ` with `DATE` or `TIMESTAMP` (design D1)

## 4. Session, settings and statements

- [ ] 4.1 `Database.init(backing, io, Options)` with `zoneinfo_dir` and `time_zone`, the database's `Zones` and default zone; update every caller (design D4)
- [ ] 4.2 `Session.settings` with the time zone; `session/settings.zig`: `SET`, `RESET`, `SHOW` and `current_setting` by name, errors as specified (design D4, D8)
- [ ] 4.3 Parser: `SET [GLOBAL] name {= | TO} {expr | DEFAULT}`, `SET TIME ZONE {expr | LOCAL | DEFAULT}`, `RESET name`, `SHOW name`; `SHOW ALL`, `SHOW TABLES` and other `SET GLOBAL` stay "not supported yet"; parser unit tests (design D7)
- [ ] 4.4 The statement's start and zone: read once in `Session.execute`, passed in `binder.Env`, `pipeline.Env`, `eval.Context`; `Result.time_zone` (design D5)
- [ ] 4.5 `session/local_zone.zig`: `TZ`, `/etc/localtime`, `/etc/timezone`, `UTC`; `TZDIR`; used by `cli.run` (design D4)

## 5. Binding and execution

- [ ] 5.1 Parser: `TIMESTAMPTZ '...'` and `TIMESTAMP WITH TIME ZONE '...'` literals; `AT TIME ZONE`/`AT LOCAL` with PostgreSQL's precedence, `AT` still an alias otherwise (design D7)
- [ ] 5.2 Binder: literals, literal adaptation, casts and common types with `TIMESTAMPTZ`; constant folding in the statement's zone (design D8)
- [ ] 5.3 Clock words as constants when no column matches; `now()`; `current_setting` (design D5, D8)
- [ ] 5.4 `at_time_zone`/`timezone`: binding (constant zones resolved), per-row zones in eval with a per-batch map (design D8, D9)
- [ ] 5.5 Casts in eval: typed loops for `TIMESTAMPTZ` ↔ `TIMESTAMP`/`DATE`/`TIME` with a `Cursor`; `VARCHAR` both ways (design D6)
- [ ] 5.6 Arithmetic: `tstz ± interval`, `interval + tstz`, `tstz - tstz`, mixed operands cast; fixed-offset fast path (design D9)
- [ ] 5.7 `EXTRACT`/`date_part` (local fields, `epoch`, zone fields), `date_trunc`, `make_timestamptz` (design D8, D9)
- [ ] 5.8 `RANGE` frames over `TIMESTAMPTZ` keys with zone-aware bounds (design D9)
- [ ] 5.9 `min`/`max` over `TIMESTAMPTZ`; `sum`/`avg` refused

## 6. Parquet and output

- [ ] 6.1 `mapType`: UTC-adjusted timestamps and legacy converted timestamps to `TIMESTAMPTZ`, UTC-adjusted times to `TIME`; unit tests in `metadata.zig` updated (design D10)
- [ ] 6.2 Pruning with `TIMESTAMPTZ` statistics and constants (design D10)
- [ ] 6.3 CLI output (table, CSV, JSON) and the SLT runner show values in the result's zone

## 7. Documentation

- [ ] 7.1 `README.md`: `TIMESTAMP WITH TIME ZONE`, `SET TimeZone`, `AT TIME ZONE`, clock functions
- [ ] 7.2 `AGENTS.md`: engine notes (statement zone and start, settings statements, zones cache), pitfalls found while implementing
- [ ] 7.3 `ARCHITECTURE.md`: session state, `types/timezone.zig`, where zones are read
- [ ] 7.4 `ROADMAP.md`: step 5.3 done with the archive link, 5.4 next; remove the 5.3 rows from "Decided"

## 8. Verification

- [ ] 8.1 `zig build check` passes
- [ ] 8.2 `openspec validate time-zones --strict` passes
- [ ] 8.3 Record in `design.md` anything implementation changed, before archiving
