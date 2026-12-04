## Why

Step 5.2 gave scratchdb dates and naive timestamps, but no instants:
Parquet columns written as UTC timestamps (`isAdjustedToUTC=true`, what
pyarrow, Spark and most current writers produce for zoned data) fail as
soon as a query uses them, text such as `2024-07-01T12:00:00Z` is refused,
and there is no `now()`. Analysts expect to read event times as instants
and see them in their own zone.

This is roadmap step 5.3, the third of the four sub-steps of step 5. Its
dialect was decided with the owner on 2026-12-02, 2026-12-03 and
2026-12-04 (`ROADMAP.md` "Decided" table, the rows marked 5.3); this
change carries the decisions out.

## What Changes

- **A new type, `TIMESTAMP WITH TIME ZONE`** (`TIMESTAMPTZ`): an instant,
  stored as microseconds since 1970-01-01 00:00:00 UTC in an `i64` (Arrow
  `timestamp[us, tz]`), shown in the session's time zone
  (`2024-07-01 14:00:00+02`). Compared, sorted, grouped and joined as
  instants. `DATE`, `TIMESTAMP` and `TIMESTAMPTZ` combine to
  `TIMESTAMPTZ`, local values read in the session's zone, as in
  PostgreSQL and DuckDB.
- **Text with a zone**: `TIMESTAMPTZ '2024-07-01 12:00:00+02'`,
  `'...Z'`, `'... Europe/Berlin'`; text without one is read in the
  session's zone. A zone in plain `TIMESTAMP` or `TIME` text stays a
  `type` error, now with a hint to use `TIMESTAMPTZ` (decided 2026-12-04;
  PostgreSQL and DuckDB drop the offset silently).
- **The session time zone** (decided 2026-12-04): `SET TimeZone =
  'Europe/Berlin'` (also `SET TimeZone TO ...`, `SET TIME ZONE ...`),
  `RESET TimeZone`, `SHOW TimeZone` and `current_setting('TimeZone')`;
  the first setting, on a small settings table that step 11 grows. The
  binary starts with the operating system's zone (`TZ`, else
  `/etc/localtime`, else UTC); the SQL logic tests run in UTC.
- **Time zone names** (decided 2026-12-02 and 2026-12-04): IANA names
  from the system's zoneinfo (`/usr/share/zoneinfo`, or `TZDIR`),
  case-insensitive; `UTC`, `Z`; ISO 8601 offsets with `+` east of UTC
  (`'+02:00'`, `'+0530'`, `'-03'`). No abbreviations as fixed offsets
  and no POSIX rule strings. **Deviation**: PostgreSQL reads `'+02:00'`
  as a POSIX zone west of UTC.
- **Daylight-saving changes** as PostgreSQL and DuckDB do (tested): a
  local time in a gap moves forward by the gap, a repeated one is the
  later instant.
- **`AT TIME ZONE`** and `timezone(zone, x)`: `TIMESTAMP AT TIME ZONE z`
  gives the `TIMESTAMPTZ` of that local time in `z`; `TIMESTAMPTZ AT TIME
  ZONE z` gives the local `TIMESTAMP` in `z`; `AT LOCAL` uses the
  session's zone. The zone may be any `VARCHAR` expression.
- **Arithmetic**: `TIMESTAMPTZ ± INTERVAL` adds months and days on the
  local calendar of the session's zone and the rest as elapsed time, so
  `+ INTERVAL '1 day'` across a daylight-saving change keeps the wall
  clock (as PostgreSQL and DuckDB, tested); `TIMESTAMPTZ - TIMESTAMPTZ` is
  the elapsed time as an `INTERVAL` of days and time (as PostgreSQL,
  tested; DuckDB counts calendar days).
- **Functions**: `EXTRACT`/`date_part` and `date_trunc` over
  `TIMESTAMPTZ` in the session's zone, with the new fields `timezone`,
  `timezone_hour`, `timezone_minute`; `make_timestamptz`; `RANGE` window
  frames over `TIMESTAMPTZ` keys.
- **Clock functions** (decided 2026-12-03): `current_date` (`DATE`),
  `localtimestamp` (`TIMESTAMP`), `current_timestamp` and `now()`
  (`TIMESTAMPTZ`), all the statement's start, the same in every row.
- **Parquet**: `TIMESTAMP` columns adjusted to UTC (every unit) become
  `TIMESTAMPTZ`, with row-group pruning. **BREAKING**: columns annotated
  only with the legacy `TIMESTAMP_MILLIS`/`TIMESTAMP_MICROS` converted
  type, read as `TIMESTAMP` since step 5.2, become `TIMESTAMPTZ` (decided
  2026-12-04). `TIME` columns adjusted to UTC become readable as naive
  `TIME`, the UTC time of day (decided 2026-12-04).
- **No `TIME WITH TIME ZONE`** (decided 2026-12-04): `TIMETZ` stays a
  `binding` error, now with a hint to `TIMESTAMP WITH TIME ZONE`.
- **CLI**: `TIMESTAMPTZ` values in the session's zone in every format,
  JSON as strings.

SQL surface:
- Type names `TIMESTAMP WITH TIME ZONE`, `TIMESTAMPTZ`; typed literal
  `TIMESTAMPTZ '...'` (and `TIMESTAMP WITH TIME ZONE '...'`).
- Statements `SET TimeZone {= | TO} '<zone>' | DEFAULT`, `SET TIME ZONE
  '<zone>' | LOCAL | DEFAULT`, `RESET TimeZone`, `SHOW TimeZone`; `SET
  GLOBAL TimeZone` and other setting names are refused.
- Operator `AT TIME ZONE`, `AT LOCAL`.
- Functions `timezone`, `make_timestamptz`, `current_setting`,
  `current_date`, `localtimestamp`, `current_timestamp`, `now`; `EXTRACT`
  fields `timezone`, `timezone_hour`, `timezone_minute`.
- No system tables.

## Capabilities

### New Capabilities

- `sql-admin`: the session time zone setting (`SET`/`RESET`/`SHOW
  TimeZone`, `current_setting`), the first requirement of the reference
  capability of the same name; the rest of it comes with step 11.

### Modified Capabilities

- `sql-types`:
  - "SQL type names": `TIMESTAMP WITH TIME ZONE`.
  - "Date and time types": `TIMESTAMPTZ` exists and combines with `DATE`
    and `TIMESTAMP`; `TIMETZ` is refused with a hint.
  - "Date and time text": a zone in `TIMESTAMP` or `TIME` text fails with
    a hint instead of "until step 5.3".
  - Added: "Timestamps with time zone", "Time zone names", "Time zone
    arithmetic".
- `query-execution`:
  - "Date and time functions": `TIMESTAMPTZ` arguments, the zone fields,
    `make_timestamptz`.
  - Added: "AT TIME ZONE", "Clock functions".
- `parquet-reader`:
  - "Parquet type mapping": UTC-adjusted and legacy timestamps become
    `TIMESTAMPTZ`, UTC-adjusted times `TIME`; the unsupported-column
    scenarios move to a `FLOAT16` column.
- `cli-shell`:
  - Added: "Timestamps with time zone in output".

## Non-goals

- `TIME WITH TIME ZONE` (decided).
- Time zone abbreviations (`CET` as a fixed +01, `PST`), POSIX rule
  strings as user zone names, `SET TIME ZONE INTERVAL ...` or a number
  (decided).
- A zone embedded in the binary or shipped with it (decided 2026-12-02):
  without the system's zoneinfo only `UTC`, `Z` and offsets work.
- `current_time` and `localtime` (`TIMETZ` and `TIME` in PostgreSQL),
  precision arguments (`current_timestamp(3)`), `transaction_timestamp`,
  `statement_timestamp`, `clock_timestamp`.
- Three-argument `date_trunc(unit, x, zone)`, `to_char`/`strftime` with
  zone formats, `pg_timezone_names`-style listing of zones (steps 9 and
  11).
- Zoned Hive partition values: `ts=2024-01-01T10:00Z` stays as step 5.2
  reads it.
- Combining a `TIMESTAMP` column of one file with a `TIMESTAMPTZ` column
  of another: refused like every other lossy combination.
- Other settings, `SET GLOBAL`, `SHOW ALL` (step 11).
- `now()` as the transaction's start: there are no transactions until
  step 6, which revisits it.
- Writing `TIMESTAMPTZ` to Parquet (step 7) and over Flight SQL (step 14).

## Impact

- Code:
  - `src/types/`: `SqlType.timestamptz`; a new `timezone.zig` (zone
    names, TZif reader, POSIX footer rules, local ↔ UTC conversion, the
    zone cache); text, casts and value text of the new type, which now
    take the session's zone.
  - `src/sql/`: typed literal `TIMESTAMPTZ`, `AT TIME ZONE`/`AT LOCAL`,
    `SET`/`RESET`/`SHOW` of `TimeZone`, the clock words without
    parentheses.
  - `src/plan/`: types and coercion of the new type, `AT TIME ZONE`, the
    clock functions folded to constants, the session zone in constant
    folding.
  - `src/exec/`: zone-aware casts, arithmetic, `EXTRACT`, `date_trunc`,
    `RANGE` bounds; the scan's conversion of UTC-adjusted columns.
  - `src/parquet/`: type mapping of UTC-adjusted and legacy columns.
  - `src/session/`: session state (the time zone), `SET`/`SHOW`/`RESET`,
    the statement's start time, the zone of a result.
  - `src/cli/`: the default zone from the OS, output in the result's
    zone.
  - `src/slt/`: sessions start in UTC.
- Tests: new `.slt` files under `tests/slt/sql-types/`,
  `tests/slt/query-execution/`, `tests/slt/sql-admin/`,
  `tests/slt/parquet-reader/`; cases ported from PostgreSQL's
  `timestamptz` and `horology` regression tests and DuckDB's
  `test/sql/types/timestamp/` and ICU time zone tests; unit tests of the
  TZif reader and the POSIX rules over embedded zoneinfo fixtures
  (`testdata/zoneinfo/`, public-domain tzdata); fuzz tests of the TZif
  reader and the zone-text parser; a new fixture `zoned.parquet` (with a
  legacy-only column written by rewriting the footer).
- Dependencies: none.
- Docs: `README.md` (types, `SET TimeZone`), `AGENTS.md` (engine notes,
  the `settings` label stays for step 11), `ARCHITECTURE.md` (session
  state, zones), `ROADMAP.md`, `testdata/README.md`.
