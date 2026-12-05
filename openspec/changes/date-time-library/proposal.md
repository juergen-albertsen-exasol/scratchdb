## Why

Date questions in reports are mostly "how many months between", "how old",
"the last day of the month" and "which weekday". Today they need
arithmetic on `date_part` results. This is step 6.7.4, the last part of
step 6.7.

## What Changes

- **`date_diff(unit, start, end)`** (also `datediff`): the number of unit
  boundaries from `start` to `end` (`BIGINT`), DuckDB's definition
  (tested): `date_diff('month', DATE '2024-01-31', DATE '2024-02-01')` is
  1. Units are those of `date_trunc`; `week` counts whole weeks of seven
  days, as in DuckDB. PostgreSQL has no `date_diff`; Snowflake's and SQL
  Server's `datediff` count boundaries the same way (from documentation).
- **`age(end, start)`** and **`age(x)`** (from today's midnight): an
  `INTERVAL` of years, months and days, then the time, PostgreSQL's
  definition (tested; DuckDB gives the same results, tested):
  `age(TIMESTAMP '2024-03-31 10:00', TIMESTAMP '2023-01-31 12:00')` is `1
  year 1 month 30 days 22:00:00`.
- **`date_add(x, interval)`**: the same as `x + interval` (DuckDB, tested).
  DuckDB's `date_sub` (a difference, not a subtraction) is left out.
- **`last_day(x)`**: the last day of the month (`DATE`), as in DuckDB,
  MySQL and Snowflake (from documentation for the last two).
- **`dayname(x)`, `monthname(x)`**: English names (`'Monday'`,
  `'January'`), as in DuckDB and MySQL. PostgreSQL uses `to_char`, whose
  patterns stay an open question (`ROADMAP.md`).
- **`epoch(x)`**: `date_part('epoch', x)`; DuckDB returns `DOUBLE`, here it
  keeps `date_part`'s `DECIMAL(24,6)`.
- **`to_timestamp(seconds)`**: the instant that many seconds after
  1970-01-01 00:00:00 UTC (`TIMESTAMP WITH TIME ZONE`), as in PostgreSQL
  and DuckDB (tested).
- **`make_interval(years, months, weeks, days, hours, mins, secs)`**, every
  argument optional from the right (PostgreSQL's positional form, tested).
  PostgreSQL's named arguments (`make_interval(days => 10)`) are left out:
  there are no named arguments yet. DuckDB has no `make_interval`.

## Capabilities

### New Capabilities

### Modified Capabilities

- `query-execution`: new requirements "Date differences and ages", "Days
  and month names" and "Epoch conversions and interval construction".

## Impact

- `src/plan/bound.zig`, `src/plan/functions.zig`, `src/plan/binder.zig`
  (signatures; `date_add` bound as `+`, `epoch` as `date_part`),
  `src/types/datetime.zig` (`age`, boundary counting), `src/exec/eval.zig`.
- New SQL logic tests; no new dependency.
