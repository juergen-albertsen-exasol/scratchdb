## ADDED Requirements

### Requirement: AT TIME ZONE
`x AT TIME ZONE zone` and the function `timezone(zone, x)` SHALL convert
between local times and instants, as in PostgreSQL and DuckDB 2.0.1
(tested):
- `x` a `TIMESTAMP`: the local time `x` in `zone`, as a `TIMESTAMP WITH
  TIME ZONE` (a time the zone skips or repeats is made an instant as the
  `sql-types` spec describes, "Timestamps with time zone");
- `x` a `TIMESTAMP WITH TIME ZONE`: the local time of the instant `x` in
  `zone`, as a `TIMESTAMP`;
- `x` a `DATE`: as the `TIMESTAMP` of its midnight, so the result is
  midnight in `zone`, as in DuckDB 2.0.1 (tested); PostgreSQL 18 reads the
  date as an instant in the session's zone instead and gives a `TIMESTAMP`
  (`DATE '2024-07-01' AT TIME ZONE 'Asia/Tokyo'` is `2024-07-01 09:00:00`
  in a UTC session, tested);
- `x` a quoted literal: read as `TIMESTAMP WITH TIME ZONE`, as in
  PostgreSQL 18 (tested); DuckDB 2.0.1 refuses it as ambiguous (tested).
`zone` is any `VARCHAR` expression (a constant or, for example, a column),
named as in the `sql-types` spec, "Time zone names"; a quoted literal
adapts to `VARCHAR`. `x AT LOCAL` SHALL be `x AT TIME ZONE` the session's
zone (the SQL standard's form, PostgreSQL 17 and later). A NULL `x` or
`zone` SHALL give NULL. An `x` of another type (`TIME` among them) or a
`zone` that is not `VARCHAR` SHALL fail with category `type` and a message
containing `AT TIME ZONE` (or `timezone`) and the type.

`AT TIME ZONE` and `AT LOCAL` SHALL bind more tightly than every binary
operator and less tightly than `::` and unary minus, as in PostgreSQL. The
word `AT` starts the operator only when `TIME ZONE` or `LOCAL` follows it;
otherwise it stays a name, so `SELECT x at FROM t` keeps naming a column
`at`.

#### Scenario: Both directions
- **WHEN** the session's time zone is `UTC` and `SELECT TIMESTAMP '2024-07-01 12:00' AT TIME ZONE 'Europe/Berlin' AS a, TIMESTAMPTZ '2024-07-01 12:00+00' AT TIME ZONE 'Europe/Berlin' AS b, typeof(TIMESTAMP '2024-07-01 12:00' AT TIME ZONE 'UTC') AS c, typeof(TIMESTAMPTZ '2024-07-01 12:00+00' AT TIME ZONE 'UTC') AS d, timezone('America/New_York', TIMESTAMPTZ '2024-07-01 12:00+00') AS e, DATE '2024-07-01' AT TIME ZONE 'Asia/Tokyo' AS f, '2024-07-01 12:00+02' AT TIME ZONE 'UTC' AS g` is executed
- **THEN** the row is `('2024-07-01 10:00:00+00', '2024-07-01 14:00:00', 'TIMESTAMP WITH TIME ZONE', 'TIMESTAMP', '2024-07-01 08:00:00', '2024-06-30 15:00:00+00', '2024-07-01 10:00:00')`

#### Scenario: AT LOCAL
- **WHEN** `SET TimeZone = 'Europe/Berlin'` and then `SELECT TIMESTAMPTZ '2024-07-01 12:00+00' AT LOCAL AS a, TIMESTAMP '2024-07-01 12:00' AT LOCAL AS b` are executed
- **THEN** the row is `('2024-07-01 14:00:00', '2024-07-01 12:00:00+02')`

#### Scenario: Zones per row and NULLs
- **WHEN** the session's time zone is `UTC` and `SELECT x AT TIME ZONE z AS l FROM (VALUES (TIMESTAMPTZ '2024-07-01 12:00+00', 'Europe/Berlin'), (TIMESTAMPTZ '2024-07-01 12:00+00', 'america/new_york'), (TIMESTAMPTZ '2024-07-01 12:00+00', NULL), (NULL, 'UTC')) AS t(x, z)` is executed
- **THEN** the rows are `('2024-07-01 14:00:00')`, `('2024-07-01 08:00:00')`, `(NULL)`, `(NULL)` in that order

#### Scenario: Daylight-saving changes through AT TIME ZONE
- **WHEN** the session's time zone is `UTC` and `SELECT TIMESTAMP '2024-03-31 02:30' AT TIME ZONE 'Europe/Berlin' AS a, TIMESTAMP '2024-10-27 02:30' AT TIME ZONE 'Europe/Berlin' AS b` is executed
- **THEN** the row is `('2024-03-31 01:30:00+00', '2024-10-27 01:30:00+00')`

#### Scenario: Precedence
- **WHEN** the session's time zone is `UTC` and `SELECT TIMESTAMPTZ '2024-07-01 12:00+00' AT TIME ZONE 'Europe/Berlin' + INTERVAL '1 hour' AS a, x at FROM (VALUES (1)) AS t(x)` is executed
- **THEN** the columns are named `a` and `at`, and the row is `('2024-07-01 15:00:00', 1)`

#### Scenario: AT TIME ZONE errors
- **WHEN** `SELECT TIME '10:00' AT TIME ZONE 'UTC'`, `SELECT TIMESTAMP '2024-07-01 12:00' AT TIME ZONE 2` and `SELECT timezone('Mars/Olympus', TIMESTAMP '2024-07-01 12:00')` are executed
- **THEN** the first two fail with category `type` and messages containing `AT TIME ZONE` and `TIME`, and `AT TIME ZONE` and `BIGINT`; the third with category `execution` and a message containing `Mars/Olympus`

### Requirement: Clock functions
The system SHALL provide the clock functions of PostgreSQL and DuckDB
(decided 2026-12-03):

| Function | Type | Value |
|---|---|---|
| `current_timestamp`, `now()` | `TIMESTAMP WITH TIME ZONE` | the instant the statement started |
| `localtimestamp` | `TIMESTAMP` | that instant's local time in the session's time zone |
| `current_date` | `DATE` | that instant's local date in the session's time zone |

The instant SHALL be read from the operating system's clock once per
statement, in microseconds, so every use in a statement (every row, every
subquery) sees the same value. There are no transactions yet; step 6
revisits whether it becomes the transaction's start, as in PostgreSQL and
DuckDB. `current_timestamp`, `localtimestamp` and `current_date` are
written without parentheses, as in the SQL standard, `now` with empty
parentheses; names match case-insensitively. A column, alias or CTE
column of the same name SHALL take precedence over `current_date`,
`current_timestamp` and `localtimestamp`, as in DuckDB 2.0.1 (tested;
PostgreSQL reserves the words). `now` with arguments SHALL fail with
category `binding` and a message containing `now`.

#### Scenario: Types of the clock functions
- **WHEN** `SELECT typeof(current_timestamp), typeof(now()), typeof(localtimestamp), typeof(current_date), typeof(CURRENT_TIMESTAMP)` is executed
- **THEN** the row is `('TIMESTAMP WITH TIME ZONE', 'TIMESTAMP WITH TIME ZONE', 'TIMESTAMP', 'DATE', 'TIMESTAMP WITH TIME ZONE')`

#### Scenario: One instant per statement
- **WHEN** `SELECT count(DISTINCT now()) AS a, min(now() = current_timestamp) AS b, min(CAST(now() AS DATE) = current_date) AS c, min(localtimestamp = CAST(now() AS TIMESTAMP)) AS d, min((SELECT now()) = now()) AS e FROM (VALUES (1), (2), (3)) AS t(x)` is executed
- **THEN** the row is `(1, true, true, true, true)`

#### Scenario: The clock is read
- **WHEN** `SELECT now() > TIMESTAMPTZ '2026-01-01 00:00:00+00' AND now() < TIMESTAMPTZ '2200-01-01 00:00:00+00'` is executed
- **THEN** the result is `(true)`

#### Scenario: Local values follow the session's time zone
- **WHEN** `SET TimeZone = '+14:00'` and `SELECT localtimestamp - (now() AT TIME ZONE 'UTC') AS a`, then `SET TimeZone = '-12:00'` and the same query are executed
- **THEN** the first returns `('14:00:00')` and the second `('-12:00:00')`

#### Scenario: Columns take precedence
- **WHEN** `SELECT current_date, current_timestamp FROM (VALUES (1, 2)) AS t(current_date, current_timestamp)` and `SELECT now(1)` are executed
- **THEN** the first returns `(1, 2)`; the second fails with category `binding` and a message containing `now`

## MODIFIED Requirements

### Requirement: Date and time functions
The system SHALL provide these functions over the date and time types of
the `sql-types` spec (decided 2026-12-03; the rest of the date and time
library comes with step 9; the clock functions are in "Clock
functions"). Their names SHALL match case-insensitively, a NULL argument SHALL
give NULL, and an argument of another type SHALL fail with category `type`
and a message containing the function name and the type.

`EXTRACT(field FROM x)` and `date_part('field', x)` SHALL return the field
of `x`, a `DATE`, `TIMESTAMP`, `TIMESTAMP WITH TIME ZONE`, `TIME` or
`INTERVAL`. The field is a name in
`EXTRACT` and a constant `VARCHAR` in `date_part`, matched
case-insensitively, singular or plural:

| Field | Value | Type |
|---|---|---|
| `millennium`, `century`, `decade` | `DATE`/`TIMESTAMP`: the millennium and century counted from 1 (2001 is the first year of the 21st century), the year divided by 10; `INTERVAL`: years divided by 1000, 100, 10 | `BIGINT` |
| `year`, `quarter`, `month`, `day` | the date's parts, the quarter 1 to 4; `INTERVAL`: months / 12, (months mod 12) / 3 + 1, months mod 12, days | `BIGINT` |
| `isoyear`, `week` | the ISO 8601 week-numbering year and week (1 to 53, weeks start on Monday) | `BIGINT` |
| `dow`, `isodow`, `doy` | the day of the week, 0 (Sunday) to 6; 1 (Monday) to 7; the day of the year, 1 to 366 | `BIGINT` |
| `hour`, `minute` | the time's parts (`TIME '24:00'` has hour 24); `INTERVAL`: the microseconds' whole hours, and their minutes 0 to 59 | `BIGINT` |
| `second` | the seconds including their fraction | `DECIMAL(8,6)` |
| `millisecond` | the seconds times 1000, including the fraction | `DECIMAL(8,3)` |
| `microsecond` | the seconds times 1,000,000 | `BIGINT` |
| `timezone`, `timezone_hour`, `timezone_minute` | `TIMESTAMP WITH TIME ZONE` only: the offset of the session's zone at the instant in seconds east of UTC, its whole hours, and its remaining minutes, both with the offset's sign (as PostgreSQL, tested) | `BIGINT` |
| `epoch` | the seconds since `1970-01-01 00:00:00` (`DATE`: from its midnight; `TIMESTAMP WITH TIME ZONE`: since that instant in UTC, whatever the session's zone), since midnight (`TIME`), or the interval's length counting a year as 365.25 days and the remaining months as 30 days (as PostgreSQL) | `DECIMAL(24,6)` |

A `TIMESTAMP WITH TIME ZONE` has the fields of its local time in the
session's time zone (as PostgreSQL and DuckDB 2.0.1, tested), except
`epoch`. A `DATE` has the time fields of its midnight (all 0). Interval fields keep
the sign of their part (`EXTRACT(hour FROM INTERVAL '-25 hours')` is -25).
`TIME` SHALL have only `hour`, `minute`, `second`, `millisecond`,
`microsecond` and `epoch`, and `INTERVAL` no `isoyear`, `week`, `dow`,
`isodow` or `doy`, and only `TIMESTAMP WITH TIME ZONE` has `timezone`,
`timezone_hour` and `timezone_minute`: another field, or an unknown one, SHALL fail with
category `binding` and a message containing the field (and the type, for a
known field). PostgreSQL returns `numeric` from `EXTRACT` and `double
precision` from `date_part`; DuckDB 2.0.1 returns `BIGINT` from both, the
`second` without its fraction, and `epoch` as `DOUBLE` (tested). scratchdb
gives both functions the types above: integers where the value is whole,
exact decimals where it is not.

`date_trunc('unit', x)` SHALL return `x`, a `DATE` or `TIMESTAMP`, as a
`TIMESTAMP` with every part smaller than the unit set to its start: units
`millennium`, `century`, `decade`, `year`, `quarter`, `month`, `week` (its
Monday), `day`, `hour`, `minute`, `second`, `millisecond`, `microsecond`,
matched as fields are. A century starts with its year 1 (`date_trunc
('century', DATE '2024-05-06')` is `2001-01-01 00:00:00`, as PostgreSQL;
DuckDB 2.0.1 gives `2000-01-01`, tested), and so does a millennium. As in
PostgreSQL and DuckDB, a `DATE` gives a `TIMESTAMP`. A `TIMESTAMP WITH
TIME ZONE` is truncated as a local time in the session's time zone and
gives a `TIMESTAMP WITH TIME ZONE`, the truncated local time made an
instant as the `sql-types` spec describes ("Timestamps with time zone"),
as in PostgreSQL and DuckDB 2.0.1 (tested).

The field of `date_part` and the unit of `date_trunc` SHALL be constant;
another expression SHALL fail with category `binding` and a message
containing the function name and `constant`. An unknown unit SHALL fail
with category `binding` and a message containing it.

`make_date(year, month, day)` SHALL return a `DATE`, `make_time(hour,
minute, second)` a `TIME` and `make_timestamp(year, month, day, hour,
minute, second)` a `TIMESTAMP`, as in PostgreSQL and DuckDB; every argument
but `second` is an integer, `second` a number whose fraction is rounded to
microseconds. A date or time that does not exist, or is outside the type's
range, SHALL fail with category `execution` and a message containing the
function name. `make_timestamptz(year, month, day, hour, minute, second
[, zone])` SHALL return the `TIMESTAMP WITH TIME ZONE` of that local time
in `zone` (a `VARCHAR`, see the `sql-types` spec, "Time zone names"), or
in the session's zone without one, as in PostgreSQL and DuckDB; an unknown
zone SHALL fail as "Time zone names" describes.

#### Scenario: Calendar fields
- **WHEN** `SELECT d, EXTRACT(YEAR FROM d) AS y, EXTRACT(quarter FROM d) AS q, extract(month FROM d) AS m, EXTRACT(DAY FROM d) AS dd, EXTRACT(dow FROM d) AS dow, EXTRACT(isodow FROM d) AS isodow, EXTRACT(doy FROM d) AS doy, EXTRACT(week FROM d) AS w, EXTRACT(isoyear FROM d) AS iy, typeof(EXTRACT(year FROM d)) AS t FROM (VALUES (DATE '2024-12-29'), (DATE '2024-12-30'), (NULL)) AS t(d) ORDER BY d` is executed
- **THEN** the rows are `('2024-12-29', 2024, 4, 12, 29, 0, 7, 364, 52, 2024, 'BIGINT')`, `('2024-12-30', 2024, 4, 12, 30, 1, 1, 365, 1, 2025, 'BIGINT')`, `(NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, 'BIGINT')` in that order

#### Scenario: Time fields
- **WHEN** `SELECT EXTRACT(hour FROM ts) AS h, EXTRACT(minute FROM ts) AS mi, EXTRACT(second FROM ts) AS s, EXTRACT(millisecond FROM ts) AS ms, EXTRACT(microseconds FROM ts) AS us, EXTRACT(epoch FROM ts) AS e, typeof(EXTRACT(second FROM ts)) AS ts_type, typeof(EXTRACT(epoch FROM ts)) AS e_type FROM (VALUES (TIMESTAMP '2024-01-01 10:20:30.5')) AS t(ts)` is executed
- **THEN** the row is `(10, 20, 30.500000, 30500.000, 30500000, 1704104430.500000, 'DECIMAL(8,6)', 'DECIMAL(24,6)')`

#### Scenario: Centuries, dates and epochs
- **WHEN** `SELECT EXTRACT(century FROM DATE '2000-12-31') AS a, EXTRACT(centuries FROM DATE '2001-01-01') AS b, EXTRACT(millennium FROM DATE '2024-01-01') AS c, EXTRACT(decade FROM DATE '2024-01-01') AS d, EXTRACT(hour FROM DATE '2024-01-01') AS e, EXTRACT(epoch FROM DATE '1969-12-31') AS f` is executed
- **THEN** the row is `(20, 21, 3, 202, 0, -86400.000000)`

#### Scenario: Fields of times and intervals
- **WHEN** `SELECT EXTRACT(hour FROM TIME '24:00:00') AS a, EXTRACT(second FROM TIME '10:00:01.25') AS b, EXTRACT(epoch FROM TIME '01:00:00') AS c, EXTRACT(year FROM INTERVAL '14 months') AS d, EXTRACT(month FROM INTERVAL '14 months') AS e, EXTRACT(day FROM INTERVAL '40 days') AS f, EXTRACT(hour FROM INTERVAL '-25 hours') AS g, EXTRACT(epoch FROM INTERVAL '1 month 1 day') AS h, EXTRACT(epoch FROM INTERVAL '1 year') AS i, EXTRACT(quarter FROM INTERVAL '14 months') AS j` is executed
- **THEN** the row is `(24, 1.250000, 3600.000000, 1, 2, 40, -25, 2678400.000000, 31557600.000000, 1)`

#### Scenario: date_part
- **WHEN** `SELECT date_part('year', DATE '2024-05-06') AS a, date_part('DOW', TIMESTAMP '2024-05-06 10:00') AS b, typeof(date_part('second', TIME '10:00')) AS c, DATE_PART('days', INTERVAL '3 days') AS d` is executed
- **THEN** the row is `(2024, 1, 'DECIMAL(8,6)', 3)`

#### Scenario: date_trunc
- **WHEN** `SELECT date_trunc('month', DATE '2024-05-06') AS a, date_trunc('hour', TIMESTAMP '2024-05-06 10:30:15') AS b, date_trunc('week', DATE '2024-05-08') AS c, date_trunc('quarter', TIMESTAMP '2024-05-06 10:30') AS d, date_trunc('YEAR', DATE '2024-05-06') AS e, date_trunc('decade', DATE '2024-05-06') AS f, date_trunc('century', DATE '2024-05-06') AS g, date_trunc('millisecond', TIMESTAMP '2024-05-06 10:30:15.123456') AS h, typeof(date_trunc('day', DATE '2024-05-06')) AS t, date_trunc('day', CAST(NULL AS DATE)) AS n` is executed
- **THEN** the row is `('2024-05-01 00:00:00', '2024-05-06 10:00:00', '2024-05-06 00:00:00', '2024-04-01 00:00:00', '2024-01-01 00:00:00', '2020-01-01 00:00:00', '2001-01-01 00:00:00', '2024-05-06 10:30:15.123', 'TIMESTAMP', NULL)`

#### Scenario: make_date, make_time and make_timestamp
- **WHEN** `SELECT make_date(2024, 2, 29) AS a, make_time(1, 2, 3.25) AS b, make_timestamp(2024, 2, 3, 4, 5, 6.5) AS c, make_date(2024, NULL, 1) AS d, make_time(24, 0, 0) AS e, MAKE_TIMESTAMP(2024, 1, 1, 0, 0, 59.0000005) AS f` is executed
- **THEN** the row is `('2024-02-29', '01:02:03.25', '2024-02-03 04:05:06.5', NULL, '24:00:00', '2024-01-01 00:00:59.000001')`

#### Scenario: Function errors
- **WHEN** `SELECT EXTRACT(fortnight FROM DATE '2024-01-01')`, `SELECT EXTRACT(dow FROM TIME '10:00')`, `SELECT EXTRACT(week FROM INTERVAL '1 day')`, `SELECT EXTRACT(year FROM 1)`, `SELECT date_part(f, DATE '2024-01-01') FROM (VALUES ('year')) AS t(f)`, `SELECT date_trunc('fortnight', DATE '2024-01-01')`, `SELECT date_trunc('hour', TIME '10:00')`, `SELECT make_date(2024, 2, 30)`, `SELECT make_time(25, 0, 0)` and `SELECT make_date(10000, 1, 1)` are executed
- **THEN** the first fails with category `binding` and a message containing `fortnight`; the second and third with category `binding` and messages containing `dow` and `TIME`, and `week` and `INTERVAL`; the fourth with category `type` and a message containing `BIGINT`; the fifth with category `binding` and a message containing `date_part` and `constant`; the sixth with category `binding` and a message containing `fortnight`; the seventh with category `type` and a message containing `date_trunc` and `TIME`; and the last three with category `execution` and messages containing `make_date`, `make_time` and `make_date` respectively

#### Scenario: Fields of timestamps with time zone
- **WHEN** `SET TimeZone = 'America/New_York'` and then `SELECT EXTRACT(hour FROM x) AS a, EXTRACT(day FROM x) AS b, EXTRACT(timezone FROM x) AS c, EXTRACT(timezone_hour FROM x) AS d, EXTRACT(timezone_minute FROM x) AS e, EXTRACT(epoch FROM x) AS f, date_part('timezone', TIMESTAMPTZ '2024-01-01 12:00+00') AS g FROM (VALUES (TIMESTAMPTZ '2024-07-01 02:00+00')) AS t(x)` are executed, then `SET TimeZone = 'Asia/Kolkata'` and `SELECT EXTRACT(timezone_hour FROM TIMESTAMPTZ '2024-07-01 00:00+00') AS h, EXTRACT(timezone_minute FROM TIMESTAMPTZ '2024-07-01 00:00+00') AS i, EXTRACT(epoch FROM TIMESTAMPTZ '2024-07-01 02:00+00') AS j`
- **THEN** the rows are `(22, 30, -14400, -4, 0, 1719799200.000000, -18000)` and `(5, 30, 1719799200.000000)`

#### Scenario: date_trunc of timestamps with time zone
- **WHEN** `SET TimeZone = 'America/New_York'` and then `SELECT date_trunc('day', TIMESTAMPTZ '2024-07-01 02:00+00') AS a, date_trunc('month', TIMESTAMPTZ '2024-03-15 12:00') AS b, date_trunc('hour', TIMESTAMPTZ '2024-11-03 01:30-05') AS c, typeof(date_trunc('day', TIMESTAMPTZ '2024-07-01 02:00+00')) AS d` are executed
- **THEN** the row is `('2024-06-30 00:00:00-04', '2024-03-01 00:00:00-05', '2024-11-03 01:00:00-05', 'TIMESTAMP WITH TIME ZONE')`

#### Scenario: make_timestamptz
- **WHEN** `SET TimeZone = 'UTC'` and then `SELECT make_timestamptz(2024, 7, 1, 12, 0, 0) AS a, make_timestamptz(2024, 7, 1, 12, 0, 0.5, 'Europe/Berlin') AS b, make_timestamptz(2024, 7, 1, 12, 0, 0, NULL) AS c, typeof(make_timestamptz(2024, 7, 1, 12, 0, 0)) AS d` are executed
- **THEN** the row is `('2024-07-01 12:00:00+00', '2024-07-01 10:00:00.5+00', NULL, 'TIMESTAMP WITH TIME ZONE')`

#### Scenario: Zone fields of other types
- **WHEN** `SELECT EXTRACT(timezone FROM TIMESTAMP '2024-07-01 12:00')` and `SELECT make_timestamptz(2024, 7, 1, 12, 0, 0, 'Mars/Olympus')` are executed
- **THEN** the first fails with category `binding` and a message containing `timezone` and `TIMESTAMP`, the second with category `execution` and a message containing `Mars/Olympus`
