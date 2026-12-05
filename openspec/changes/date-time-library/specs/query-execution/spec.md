## ADDED Requirements

### Requirement: Date differences and ages
`date_diff(unit, start, end)` (also spelled `datediff`) SHALL return, as
`BIGINT`, how many boundaries of `unit` lie between `start` and `end`:
the difference of the two values' positions on the unit's scale, negative
when `end` is earlier. For `year`, `quarter`, `month`, `decade`, `century`
and `millennium` the position is the calendar's count of that unit (so
`DATE '2024-01-31'` and `DATE '2024-02-01'` are one month apart); for
`day`, `hour`, `minute`, `second`, `millisecond` and `microsecond` the
number of whole units since 1970-01-01 00:00:00 (rounded down); `week`
SHALL be the number of days divided by 7, rounded toward zero. `unit`
SHALL be a constant naming one of these units, singular or plural, case
ignored (category `binding` otherwise). `start` and `end` SHALL be
`DATE`, `TIMESTAMP` or `TIMESTAMP WITH TIME ZONE` values, combined into
one type (a `DATE` as its midnight; a `TIMESTAMP WITH TIME ZONE` as its
local time in the session's time zone); other types SHALL fail with
category `type`. This is DuckDB 2.0.1's definition (tested); PostgreSQL 18
has no `date_diff`.

`age(end, start)` SHALL return the `INTERVAL` from `start` to `end` in
years and months, days, and time: field by field differences (years,
months, days, hours, minutes, seconds, microseconds), with negative
fields borrowing from the next larger one, a day borrowing the length of
the month of the earlier value's month (of `start` when `end` is later).
When `end` is earlier, the result is the negated age from `end` to
`start`. `age(x)` SHALL be `age` from the current date's midnight in the
session's time zone. Arguments SHALL be `DATE`, `TIMESTAMP` or `TIMESTAMP
WITH TIME ZONE` (local times in the session's zone). This is PostgreSQL
18's definition (tested); DuckDB 2.0.1 gives the same results (tested).

`date_add(x, i)` SHALL be the same as `x + i` (see "Date and time
arithmetic"), as in DuckDB.

#### Scenario: Boundaries between two values
- **WHEN** `SELECT date_diff('month', DATE '2024-01-31', DATE '2024-02-01'), datediff('day', TIMESTAMP '2024-01-01 23:00', TIMESTAMP '2024-01-02 01:00'), date_diff('YEARS', DATE '2024-12-31', DATE '2023-01-01'), date_diff('week', DATE '2024-01-01', DATE '2024-01-15'), date_diff('week', DATE '2024-01-06', DATE '2024-01-08'), date_diff('hour', TIMESTAMP '2024-01-01 10:59', TIMESTAMP '2024-01-01 11:00'), date_diff('quarter', DATE '2024-03-31', TIMESTAMP '2024-04-01 12:00'), date_diff('second', TIMESTAMP '2024-01-01 00:00:00.9', TIMESTAMP '2024-01-01 00:00:01.1')` is executed
- **THEN** the row is `(1, 1, -1, 2, 0, 1, 1, 1)`

#### Scenario: Invalid date_diff calls
- **WHEN** `SELECT date_diff('dow', DATE '2024-01-01', DATE '2024-01-02')`, `SELECT date_diff(u, DATE '2024-01-01', DATE '2024-01-02') FROM (VALUES ('day')) AS t(u)` or `SELECT date_diff('day', TIME '10:00', TIME '11:00')` is executed
- **THEN** the first two fail with category `binding` and the last with category `type`

#### Scenario: Ages
- **WHEN** `SELECT age(TIMESTAMP '2024-03-31 10:00', TIMESTAMP '2023-01-31 12:00'), age(DATE '2024-02-29', DATE '2024-01-31'), age(TIMESTAMP '2023-01-01', TIMESTAMP '2024-03-15'), age(CAST(NULL AS DATE), DATE '2024-01-01')` is executed
- **THEN** the row is `(1 year 1 month 30 days 22:00:00, 29 days, -1 year -2 months -14 days, NULL)`

#### Scenario: Age from today and date_add
- **WHEN** `SELECT age(current_date) = INTERVAL '0 days', age(current_date - 1) = INTERVAL '1 day', date_add(DATE '2024-01-31', INTERVAL '1 month')` is executed
- **THEN** the row is `(true, true, 2024-02-29 00:00:00)`

### Requirement: Days and month names
`last_day(x)` SHALL return the last day of `x`'s month as a `DATE`;
`dayname(x)` and `monthname(x)` SHALL return the English name of `x`'s
day of the week (`'Monday'` ... `'Sunday'`) and month (`'January'` ...
`'December'`) as `VARCHAR`. `x` SHALL be a `DATE`, a `TIMESTAMP` or a
`TIMESTAMP WITH TIME ZONE` (its local date in the session's time zone);
other types SHALL fail with category `type`. A NULL argument SHALL give
NULL. DuckDB 2.0.1 has these functions (tested); PostgreSQL 18 has none of
them.

#### Scenario: Month ends and names
- **WHEN** `SELECT last_day(DATE '2024-02-10'), last_day(TIMESTAMP '2023-02-10 12:00'), last_day(DATE '2024-12-31'), dayname(DATE '2024-01-01'), monthname(TIMESTAMP '2024-09-30 23:59'), dayname(NULL)` is executed
- **THEN** the row is `(2024-02-29, 2023-02-28, 2024-12-31, 'Monday', 'September', NULL)`

#### Scenario: Names of a time zone's local date
- **WHEN** `SET TIME ZONE 'Europe/Berlin'` and then `SELECT dayname(TIMESTAMPTZ '2024-01-07 23:30:00+00')` are executed
- **THEN** the row is `('Monday')`

#### Scenario: Not a date
- **WHEN** `SELECT last_day(TIME '10:00')` or `SELECT monthname(1)` is executed
- **THEN** each fails with category `type`

### Requirement: Epoch conversions and interval construction
`epoch(x)` SHALL be `date_part('epoch', x)`. `to_timestamp(s)` SHALL
return the `TIMESTAMP WITH TIME ZONE` `s` seconds after 1970-01-01
00:00:00 UTC; `s` SHALL be numeric (rounded to microseconds), and a result
outside the years 1 to 9999 SHALL fail with category `execution`.
`make_interval(years, months, weeks, days, hours, mins, secs)` SHALL
return the `INTERVAL` of `years × 12 + months` months, `weeks × 7 + days`
days and `hours`, `mins` and `secs` as its time; every argument SHALL be
optional from the right (0 when left out), the first six integers and
`secs` numeric (rounded to microseconds). A part that does not fit SHALL
fail with category `execution`. These follow PostgreSQL 18 (tested), whose
`make_interval` also takes named arguments, which are not supported. A
NULL argument SHALL give NULL.

#### Scenario: Epochs both ways
- **WHEN** `SELECT epoch(TIMESTAMP '2024-01-01 00:00:01.5'), to_timestamp(1700000000.5), to_timestamp(0) = TIMESTAMPTZ '1970-01-01 00:00:00+00', typeof(to_timestamp(1))` is executed with the session's time zone UTC
- **THEN** the row is `(1704067201.500000, 2023-11-14 22:13:20.5+00, true, 'TIMESTAMP WITH TIME ZONE')`

#### Scenario: Out of range
- **WHEN** `SELECT to_timestamp(1e15)` is executed
- **THEN** it fails with category `execution`

#### Scenario: Building intervals
- **WHEN** `SELECT make_interval(1, 2, 3, 4, 5, 6, 7.5), make_interval(0, 0, 0, 10), make_interval(), make_interval(1, NULL)` is executed
- **THEN** the row is `(1 year 2 months 25 days 05:06:07.5, 10 days, 00:00:00, NULL)`
- **WHEN** `SELECT make_interval(300000000)` is executed
- **THEN** it fails with category `execution`
