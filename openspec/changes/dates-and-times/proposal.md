## Why

Almost every analytical dataset has a date or a timestamp, and scratchdb has
neither. A Parquet column of dates or timestamps fails as soon as a query
touches it (`events.parquet`'s `ts`, Impala's `INT96` `timestamp_col`), SQL
has no `DATE '2024-01-01'`, and "orders of the last 30 days" cannot be
written. Partition directories such as `day=2024-01-15` are read as text.

This is roadmap step 5.2, the second of the four sub-steps of step 5. Its
dialect was decided with the owner on 2026-12-03 (fourteen decisions,
`ROADMAP.md` "Decided" table); this change carries them out.

## What Changes

- **Four new types**, stored in Arrow's layouts:
  - `DATE`: days since 1970-01-01 in an `i32` (Arrow `date32`);
  - `TIME`: microseconds since midnight in an `i64` (Arrow `time64[us]`),
    from `00:00:00` to `24:00:00`;
  - `TIMESTAMP`: microseconds since 1970-01-01 00:00:00 in an `i64` (Arrow
    `timestamp[us]`, no zone);
  - `INTERVAL`: months (`i32`), days (`i32`) and microseconds (`i64`) kept
    apart (decided 2026-12-03, as PostgreSQL and DuckDB), compared as if
    normalized with 1 month = 30 days and 1 day = 24 hours, so
    `INTERVAL '1 month' = INTERVAL '30 days'`.
  - `DATE` and `TIMESTAMP` hold the years 1 to 9999 (decided). There is no
    `infinity`/`-infinity` (decided). One precision, microseconds; digits
    beyond it are rounded half away from zero (decided).
  - They work wherever the other types work: comparison, sorting,
    `DISTINCT`, grouping, join keys, `IN` lists, `CASE`, `coalesce`,
    `min`/`max`, window keys. `DATE` and `TIMESTAMP` combine to
    `TIMESTAMP`; `TIME` and `INTERVAL` combine only with themselves.
- **Literals and text** (decided): `DATE '2024-01-15'`, `TIME '10:30:00'`,
  `TIMESTAMP '2024-01-15 10:30:00.5'`, and quoted strings next to a date
  adapt to it (`WHERE d >= '2024-01-01'`). Text is read in ISO forms only
  (`YYYY-M-D`, a time after ` ` or `T`); a zone offset or `Z` in
  `TIMESTAMP` text is an error until step 5.3.
- **Interval literals** (decided): `INTERVAL '1 year 2 months 3 days
  04:05:06.5'`, `INTERVAL '3' DAY` and `INTERVAL 3 DAY` /
  `INTERVAL (n * 2) HOUR`. Intervals print as `1 year 2 months 1 day
  04:30:00`.
- **Arithmetic** (decided): `date ± integer` is `DATE`; `date - date` is
  `BIGINT` days; `date ± interval` and `timestamp ± interval` are
  `TIMESTAMP`, adding months clamps to the month's last day;
  `timestamp - timestamp` is `INTERVAL`; `date + time` is `TIMESTAMP`;
  `time ± interval` wraps around midnight; `time - time` is `INTERVAL`;
  intervals add, subtract, negate, and multiply and divide by numbers.
  Leaving the range is an `execution` error.
- **Casts** between text and every new type, `DATE` ↔ `TIMESTAMP`, and
  `TIMESTAMP` → `TIME`. Numbers do not cast to or from them.
- **Functions** (decided): `EXTRACT(field FROM x)` and `date_part('field',
  x)`, `date_trunc('unit', x)`, `make_date`, `make_time`,
  `make_timestamp`. Aggregates: `min`/`max` over every new type, `sum` and
  `avg` over `INTERVAL`.
- **Window frames**: `RANGE` with an `INTERVAL` offset over `DATE`,
  `TIMESTAMP`, `TIME` and `INTERVAL` keys (`RANGE BETWEEN INTERVAL '7 days'
  PRECEDING AND CURRENT ROW`).
- **Parquet** (decided): `DATE`, `TIME` and naive `TIMESTAMP` columns of
  every unit (milliseconds, microseconds, nanoseconds rounded), legacy
  `TIMESTAMP_MILLIS`/`TIMESTAMP_MICROS` and `INT96` become readable, with
  row-group pruning from their statistics (not for `INT96`). Timestamps and
  times marked as UTC (`isAdjustedToUTC=true`) stay unsupported until step
  5.3. A value outside the years 1 to 9999 is an `execution` error naming
  the column.
- **Hive partitions**: values `2024-01-15` become `DATE`, values with a
  time `TIMESTAMP` (announced by the parquet-reader spec since step 2.4).
  **BREAKING**: such partition columns were `VARCHAR`.
- **CLI**: JSON output writes the new types as JSON strings.

SQL surface:
- Type names `DATE`, `TIME` (`TIME WITHOUT TIME ZONE`), `TIMESTAMP`
  (`TIMESTAMP WITHOUT TIME ZONE`, `DATETIME`), `INTERVAL` in `CAST` and
  `::`; typed literals `DATE '...'`, `TIME '...'`, `TIMESTAMP '...'`,
  `INTERVAL ...`.
- Functions `EXTRACT`, `date_part`, `date_trunc`, `make_date`,
  `make_time`, `make_timestamp`; `sum`/`avg` accept `INTERVAL`.
- No new statements, settings or system tables.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `sql-types`:
  - "SQL type names": rows for `DATE`, `TIME`, `TIMESTAMP`, `INTERVAL`.
  - Added: "Date and time types", "Date and time text", "Interval type",
    "Interval literals", "Date and time arithmetic".
- `query-execution`:
  - Added: "Date and time functions".
  - "Literals and their types", "Literals adapt to their context",
    "Casts", "Value text", "Arithmetic": the new types.
  - "Aggregate functions": `min`/`max` over the new types, `sum`/`avg`
    over `INTERVAL`.
  - "Window frames": `RANGE` offsets over dates, times and intervals.
- `parquet-reader`:
  - "Parquet type mapping": date, time and timestamp columns; `ts` of
    `events.parquet` becomes readable, so the unsupported-column scenarios
    move to a UTC-adjusted column.
  - "Parquet files from other writers": `INT96` timestamps of
    `alltypes_plain`.
  - "Combining file schemas": `DATE` and `TIMESTAMP` combine.
  - "Row-group pruning": statistics of the new columns.
  - "Partition value types": `DATE` and `TIMESTAMP` inference.
- `cli-shell`:
  - "Output formats": JSON strings for the new types, alignment.

## Non-goals

- `TIMESTAMP WITH TIME ZONE`, `TIME WITH TIME ZONE`, the session time
  zone, `current_date`, `localtimestamp`, `current_timestamp`, `now()`
  (step 5.3, decided).
- `infinity` and `-infinity`, years outside 1 to 9999 (decided).
- A nanosecond timestamp type (decided).
- Precision parameters `TIMESTAMP(p)` and `TIME(p)`: refused.
- ISO 8601 interval text (`P1Y2M`), `YEAR TO MONTH`-style interval
  qualifiers (decided).
- Non-ISO date text, formatting and parsing functions (`strftime`,
  `strptime`, `to_char`), `age`, `date_diff`, `date_add`,
  `justify_*`, `generate_series` over dates, `date_trunc` of intervals and
  times (step 9).
- Casts between numbers and the new types (`CAST(20240115 AS DATE)`,
  epoch numbers): `make_date`, `EXTRACT(epoch ...)` and step 9's
  `to_timestamp` cover them.
- `sum`/`avg` over `DATE`, `TIME` or `TIMESTAMP`.
- Writing the new types to Parquet (`COPY`, step 7) and sending them over
  Flight SQL (step 14).

## Impact

- Code:
  - `src/types/`: `SqlType` gets `date`, `time`, `timestamp`, `interval`;
    `Physical` and `Value` get an interval layout; new files for calendar
    math, date/time text and intervals; casts, value text, common types;
    the registry's new names.
  - `src/sql/`: typed literals, `INTERVAL` forms, `EXTRACT(... FROM ...)`.
  - `src/plan/`: result types of the operators and functions, literal
    adaptation, `RANGE` offset types, partition type inference.
  - `src/exec/`: interval vectors, compare/hash/sort of intervals, the
    arithmetic and function kernels, aggregates over intervals, `RANGE`
    bounds over temporal keys, the scan's conversion of the new Parquet
    columns, pruning.
  - `src/parquet/`: type mapping, `INT96`, statistics of the new columns.
  - `src/cli/`: JSON output.
- Tests:
  - New `.slt` files under `tests/slt/sql-types/`,
    `tests/slt/query-execution/`, `tests/slt/parquet-reader/`, and cases
    ported from PostgreSQL's `date`, `time`, `timestamp`, `interval`
    regression tests and DuckDB's `test/sql/types/{date,time,timestamp,
    interval}`.
  - The `onlyif types` records that use only dates
    (`sql-types/type_names.slt`, `data-export/copy_to_file.slt`) lose that
    label.
  - New fixtures: `temporal.parquet`, `temporal_range.parquet`, new columns
    in `pruning.parquet`, Hive directories `hive/types/ts/` and
    `hive/types/baddate/`.
  - Unit tests for calendar math, text, intervals; fuzz tests for the
    date/time and interval parsers.
- Dependencies: none.
- Docs: `README.md` (types), `AGENTS.md` (engine notes, the `types`
  label), `ARCHITECTURE.md` (vector layouts), `ROADMAP.md`,
  `testdata/README.md`.
