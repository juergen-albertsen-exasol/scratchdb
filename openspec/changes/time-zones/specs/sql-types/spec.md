## ADDED Requirements

### Requirement: Timestamps with time zone
`TIMESTAMP WITH TIME ZONE` (also `TIMESTAMPTZ`) SHALL hold instants: a
point in time, stored in microseconds since `1970-01-01 00:00:00` UTC,
from `0001-01-01 00:00:00` to `9999-12-31 23:59:59.999999` UTC. A value
keeps no zone of its own: it is shown, cast and taken apart in the
session's time zone (see the `sql-admin` spec, "Session time zone"), as in
PostgreSQL and DuckDB (tested). Within one statement the session's zone
does not change.

Text SHALL become a `TIMESTAMP WITH TIME ZONE` value in typed literals
(`TIMESTAMPTZ '...'`, `TIMESTAMP WITH TIME ZONE '...'`), casts from
`VARCHAR`, and quoted literals adapting to their context. The text is
`TIMESTAMP` text (see "Date and time text"), optionally followed by a
zone:
- `Z` or `z` directly after the time, or after one space;
- an offset directly after the time or after one space: `+` or `-`, then
  hours of two digits, optionally followed by minutes of two digits, with
  or without `:`, and optionally by `:` and seconds of two digits
  (`+02`, `+0530`, `-05:30`, `+00:53:28`); `+` is east of UTC; hours up to
  15, minutes and seconds up to 59;
- after one space, a time zone name (see "Time zone names").
Without a zone the text is a local time in the session's zone. Text that
names a zone without a time (`2024-07-01 Europe/Berlin`) is midnight in
that zone. An unknown zone, an offset out of range, text in another form,
and an instant outside the range SHALL fail with category `type` and a
message containing the text.

A local time SHALL become an instant as PostgreSQL 18 and DuckDB 2.0.1 do
(tested in `Europe/Berlin`): a local time that the zone skips (the hour of
a change to daylight-saving time) moves forward by the length of the gap;
a local time that occurs twice (the hour of a change back) is the later
of the two instants, the one with the smaller offset.

Value text (see the `query-execution` spec, "Value text"): the local time
in the session's zone as `TIMESTAMP` text, then the zone's offset at that
instant as `+` or `-` and two digits of hours, followed by `:` and the
minutes when they are not zero, and `:` and the seconds when they are not
zero (`2024-07-01 14:00:00+02`, `2024-07-01 17:30:00+05:30`,
`1850-01-01 06:10:30-04:56:02`), as PostgreSQL and DuckDB (tested). A
local time outside the years 1 to 9999 (an instant near the range's ends
in a zone that moves it past them) is written with its year as is
(`0000-12-31 19:00:00-05`).

Casts:
- `TIMESTAMP WITH TIME ZONE` to `TIMESTAMP`, `DATE` and `TIME` give its
  local date and time in the session's zone;
- `TIMESTAMP` and `DATE` (midnight) to `TIMESTAMP WITH TIME ZONE` read a
  local time in the session's zone;
- to and from `VARCHAR` as described above; `NULL` gives `NULL`;
- `TIME` to `TIMESTAMP WITH TIME ZONE`, and every cast between it and
  numbers or `BOOLEAN`, SHALL fail with category `type` and a message
  containing both type names.

`min` and `max` SHALL accept `TIMESTAMP WITH TIME ZONE`; `sum` and `avg`
SHALL fail with category `type` as for `TIMESTAMP`.

#### Scenario: Text with and without a zone
- **WHEN** the session's time zone is `UTC` and `SELECT TIMESTAMPTZ '2024-07-01 12:00:00+02' AS a, TIMESTAMPTZ '2024-07-01T12:00:00Z' AS b, TIMESTAMPTZ '2024-07-01 12:00' AS c, TIMESTAMPTZ '2024-07-01 12:00:00.5 -05:30' AS d, CAST('2024-07-01 12:00 Europe/Berlin' AS TIMESTAMPTZ) AS e, TIMESTAMP WITH TIME ZONE '2024-07-01' AS f, timestamptz '2024-07-01 12:00+0530' AS g` is executed
- **THEN** the row is `('2024-07-01 10:00:00+00', '2024-07-01 12:00:00+00', '2024-07-01 12:00:00+00', '2024-07-01 17:30:00.5+00', '2024-07-01 10:00:00+00', '2024-07-01 00:00:00+00', '2024-07-01 06:30:00+00')`

#### Scenario: Shown in the session's time zone
- **WHEN** `SET TimeZone = 'Europe/Berlin'` and then `SELECT TIMESTAMPTZ '2024-07-01 12:00+00' AS a, TIMESTAMPTZ '2024-01-15 12:00+00' AS b, TIMESTAMPTZ '2024-07-01 12:00' AS c` are executed, then `SET TimeZone = 'Asia/Kolkata'` and `SELECT TIMESTAMPTZ '2024-07-01 12:00+00' AS d`, then `SET TimeZone = 'America/New_York'` and `SELECT TIMESTAMPTZ '1850-01-01 12:00 Europe/Berlin' AS e`
- **THEN** the rows are `('2024-07-01 14:00:00+02', '2024-01-15 13:00:00+01', '2024-07-01 12:00:00+02')`, `('2024-07-01 17:30:00+05:30')` and `('1850-01-01 06:10:30-04:56:02')`

#### Scenario: Instants compare as instants
- **WHEN** `SELECT TIMESTAMPTZ '2024-07-01 12:00+02' = TIMESTAMPTZ '2024-07-01 10:00Z' AS a, count(DISTINCT x) AS b, min(x) AS c, max(x) AS d FROM (VALUES (TIMESTAMPTZ '2024-07-01 12:00+02'), (TIMESTAMPTZ '2024-07-01 10:00Z'), (TIMESTAMPTZ '2024-07-01 06:00-04'), (TIMESTAMPTZ '2024-07-01 10:00:01Z'), (NULL)) AS t(x)` is executed in a session whose time zone is `UTC`
- **THEN** the row is `(true, 2, '2024-07-01 10:00:00+00', '2024-07-01 10:00:01+00')`

#### Scenario: Every operator
- **WHEN** the session's time zone is `UTC` and `SELECT a.x, count(*) AS n FROM (VALUES (TIMESTAMPTZ '2024-07-01 12:00+02'), (TIMESTAMPTZ '2024-07-01 10:00Z'), (TIMESTAMPTZ '2024-07-02 00:00Z'), (NULL)) AS a(x) JOIN (VALUES (TIMESTAMPTZ '2024-07-01 06:00-04'), (TIMESTAMPTZ '2024-07-02 02:00+02')) AS b(y) ON a.x = b.y GROUP BY a.x ORDER BY a.x DESC` is executed
- **THEN** the rows are `('2024-07-02 00:00:00+00', 1)`, `('2024-07-01 10:00:00+00', 2)` in that order

#### Scenario: Casts in the session's time zone
- **WHEN** `SET TimeZone = 'America/New_York'` and then `SELECT CAST(TIMESTAMPTZ '2024-07-01 02:00+00' AS DATE) AS a, CAST(TIMESTAMPTZ '2024-07-01 02:00+00' AS TIME) AS b, CAST(TIMESTAMPTZ '2024-07-01 02:00+00' AS TIMESTAMP) AS c, CAST(TIMESTAMP '2024-07-01 12:00' AS TIMESTAMPTZ) AS d, CAST(DATE '2024-07-01' AS TIMESTAMPTZ) AS e, CAST(TIMESTAMPTZ '2024-07-01 02:00+00' AS VARCHAR) AS f, CAST(CAST(NULL AS TIMESTAMPTZ) AS DATE) AS g` are executed
- **THEN** the row is `('2024-06-30', '22:00:00', '2024-06-30 22:00:00', '2024-07-01 12:00:00-04', '2024-07-01 00:00:00-04', '2024-06-30 22:00:00-04', NULL)`

#### Scenario: Daylight-saving changes
- **WHEN** `SET TimeZone = 'Europe/Berlin'` and then `SELECT TIMESTAMPTZ '2024-03-31 02:30' AS a, TIMESTAMPTZ '2024-10-27 02:30' AS b, TIMESTAMPTZ '2024-10-27 02:30+02' AS c, CAST(TIMESTAMP '2024-03-31 02:30' AS TIMESTAMPTZ) AS d, CAST(TIMESTAMPTZ '2024-10-27 00:30+00' AS TIMESTAMP) AS e` are executed
- **THEN** the row is `('2024-03-31 03:30:00+02', '2024-10-27 02:30:00+01', '2024-10-27 02:30:00+02', '2024-03-31 03:30:00+02', '2024-10-27 02:30:00')`

#### Scenario: Invalid text
- **WHEN** `SELECT TIMESTAMPTZ '2024-07-01 12:00+16'`, `SELECT TIMESTAMPTZ '2024-07-01 12:00 Mars/Olympus'`, `SELECT TIMESTAMPTZ 'now'`, `SELECT TIMESTAMPTZ '2024-07-01 12:00+02 Europe/Berlin'` and `SELECT TIMESTAMPTZ '0001-01-01 00:00:00+01'` are executed
- **THEN** each fails with category `type` and a message containing its text (`2024-07-01 12:00+16`, `Mars/Olympus`, `now`, `2024-07-01 12:00+02 Europe/Berlin`, `0001-01-01 00:00:00+01`)

#### Scenario: Local times beyond the years 1 to 9999
- **WHEN** `SET TimeZone = '-05:00'` and then `SELECT TIMESTAMPTZ '0001-01-01 00:00:00+00'` are executed
- **THEN** the result is `('0000-12-31 19:00:00-05')`

#### Scenario: Refused casts and aggregates
- **WHEN** `SELECT CAST(TIME '10:00' AS TIMESTAMPTZ)`, `SELECT CAST(TIMESTAMPTZ '2024-07-01 00:00+00' AS BIGINT)`, `SELECT CAST(1 AS TIMESTAMPTZ)` and `SELECT sum(x) FROM (VALUES (TIMESTAMPTZ '2024-07-01 00:00+00')) AS t(x)` are executed
- **THEN** each fails with category `type`, with messages containing `TIME` and `TIMESTAMP WITH TIME ZONE`; `TIMESTAMP WITH TIME ZONE` and `BIGINT`; `BIGINT` and `TIMESTAMP WITH TIME ZONE`; and `sum` and `TIMESTAMP WITH TIME ZONE` respectively

### Requirement: Time zone names
The system SHALL accept these time zone names wherever a zone is named
(`SET TimeZone`, `AT TIME ZONE`, `timezone`, `make_timestamptz`, and
`TIMESTAMP WITH TIME ZONE` text) (decided 2026-12-02 and 2026-12-04):
- the names of the operating system's time zone database: the files under
  its zoneinfo directory (the environment variable `TZDIR` of the process
  if set, else `/usr/share/zoneinfo`) that are time zone files (TZif),
  named by their path relative to that directory (`Europe/Berlin`,
  `America/Argentina/Buenos_Aires`, `UTC`, `Etc/GMT-2`, and `CET` or
  `EST5EDT` where the database has such files). Names SHALL match
  case-insensitively, an exact spelling first, and are shown in the
  database's spelling (`europe/berlin` is shown as `Europe/Berlin`). The
  rules (offsets and daylight-saving changes, past and future) are the
  database's; nothing about zones is built into the binary, so operating
  system updates keep them current;
- `UTC` and `Z` in any case, shown as `UTC`, also without a time zone
  database;
- ISO 8601 offsets: `+` or `-`, then two digits of hours (up to 15),
  optionally followed by two digits of minutes (up to 59), with or without
  `:` (`+02`, `+0200`, `-05:30`), also without a time zone database. `+`
  SHALL mean east of UTC, so `'+02:00'` is two hours ahead of UTC. Shown as
  `+hh:mm`.

Not accepted (unknown) SHALL be: abbreviations as fixed offsets (`PST`)
unless the database has a file of that name, POSIX rule strings
(`UTC+2`, `CET-1CEST`), names with an empty, `.` or `..` component, a
leading `/`, or characters other than letters, digits, `_`, `+`, `-` and
`/`, and anything else. In expressions an unknown name SHALL fail with
category `execution`, in `SET TimeZone` with category `binding`, each
with a message containing the name and `time zone`; without a time zone
database the message SHALL also say that the operating system's time zone
database was not found, naming the directory.

PostgreSQL 18 (tested) reads `'+02:00'` and `'UTC+2'` as POSIX zones, where
`+` means west of UTC (12:00 UTC `AT TIME ZONE '+02:00'` is 10:00), and
abbreviations such as `CET` as fixed offsets; DuckDB 2.0.1 (tested)
returns NULL for `AT TIME ZONE '+02:00'`, refuses `SET TimeZone =
'+02:00'` and reads `'UTC+2'` as east. scratchdb deviates from both: ISO
offsets read as everywhere else in ISO 8601 text.

#### Scenario: Names match case-insensitively
- **WHEN** `SET TimeZone = 'europe/berlin'`, then `SHOW TimeZone` and `SELECT TIMESTAMPTZ '2024-07-01 12:00+00'` are executed
- **THEN** `SHOW` returns `('TimeZone', 'Europe/Berlin')` and the query `('2024-07-01 14:00:00+02')`

#### Scenario: Offsets are east of UTC
- **WHEN** `SELECT x AT TIME ZONE '+02:00' AS a, x AT TIME ZONE '+0200' AS b, x AT TIME ZONE '-03' AS c, x AT TIME ZONE 'Z' AS d, x AT TIME ZONE 'utc' AS e, x AT TIME ZONE 'Etc/GMT-2' AS f, x AT TIME ZONE 'CET' AS g FROM (VALUES (TIMESTAMPTZ '2024-07-01 12:00+00')) AS t(x)` is executed
- **THEN** the row is `('2024-07-01 14:00:00', '2024-07-01 14:00:00', '2024-07-01 09:00:00', '2024-07-01 12:00:00', '2024-07-01 12:00:00', '2024-07-01 14:00:00', '2024-07-01 14:00:00')`

#### Scenario: Unknown names
- **WHEN** `SELECT TIMESTAMPTZ '2024-07-01 12:00+00' AT TIME ZONE z FROM (VALUES ('UTC+2')) AS t(z)`, `SELECT TIMESTAMPTZ '2024-07-01 12:00+00' AT TIME ZONE 'Mars/Olympus'`, `SELECT TIMESTAMPTZ '2024-07-01 12:00+00' AT TIME ZONE '../zoneinfo/UTC'`, `SELECT TIMESTAMPTZ '2024-07-01 12:00+00' AT TIME ZONE 'PST'` and `SELECT TIMESTAMPTZ '2024-07-01 12:00+00' AT TIME ZONE '+16:00'` are executed
- **THEN** each fails with category `execution` and a message containing `time zone` and the name (`UTC+2`, `Mars/Olympus`, `../zoneinfo/UTC`, `PST`, `+16:00`)

#### Scenario: Without a time zone database
- **WHEN** a database whose zoneinfo directory does not exist runs `SELECT TIMESTAMPTZ '2024-07-01 12:00+00' AT TIME ZONE '+02:00'`, `SELECT TIMESTAMPTZ '2024-07-01 12:00+00' AT TIME ZONE 'UTC'` and `SELECT TIMESTAMPTZ '2024-07-01 12:00+00' AT TIME ZONE 'Europe/Berlin'`
- **THEN** the first two return `('2024-07-01 14:00:00')` and `('2024-07-01 12:00:00')`, and the third fails with category `execution` and a message containing `Europe/Berlin` and the directory

#### Scenario: Future daylight-saving changes
- **WHEN** `SET TimeZone = 'Europe/Berlin'` and then `SELECT TIMESTAMPTZ '2060-07-01 12:00+00' AS a, TIMESTAMPTZ '2060-01-01 12:00+00' AS b` are executed
- **THEN** the row is `('2060-07-01 14:00:00+02', '2060-01-01 13:00:00+01')`

### Requirement: Time zone arithmetic
`TIMESTAMP WITH TIME ZONE` SHALL take part in arithmetic as follows (as
PostgreSQL 18, tested):
- `tstz + interval`, `interval + tstz` and `tstz - interval` SHALL give
  `TIMESTAMP WITH TIME ZONE`: the interval's months and then its days are
  added on the local calendar of the session's time zone (months clamping
  to the month's last day as for `TIMESTAMP`, the local result made an
  instant as "Timestamps with time zone" describes), then its
  microseconds as elapsed time. So `+ INTERVAL '1 day'` across a change to
  daylight-saving time keeps the wall-clock time, and `+ INTERVAL '24
  hours'` does not (PostgreSQL and DuckDB 2.0.1, tested).
- `tstz - tstz` SHALL give the elapsed time as an `INTERVAL` of whole days
  of 24 hours and the remaining microseconds, both with the sign of the
  difference, as `TIMESTAMP - TIMESTAMP`; PostgreSQL 18 gives the same
  (tested); DuckDB 2.0.1 counts local calendar days instead (`1 day` where
  PostgreSQL gives `23:00:00`, tested).
- A `DATE` or `TIMESTAMP` operand next to a `TIMESTAMP WITH TIME ZONE`
  in `-` SHALL become one (their common type).
- Any other operator or operand type (`tstz + 1`, `tstz * 2`, `tstz +
  tstz`) SHALL fail with category `type` and a message containing the
  operator and both types. A result outside the range SHALL fail with
  category `execution` and a message containing the expression and `out of
  range`.

`RANGE` window frames (see the `query-execution` spec, "Window frames")
SHALL accept `TIMESTAMP WITH TIME ZONE` keys with `INTERVAL` offsets, the
bounds computed by this addition and subtraction.

#### Scenario: Calendar parts keep the wall clock
- **WHEN** `SET TimeZone = 'America/New_York'` and then `SELECT TIMESTAMPTZ '2024-03-09 12:00' + INTERVAL '1 day' AS a, TIMESTAMPTZ '2024-03-09 12:00' + INTERVAL '24 hours' AS b, TIMESTAMPTZ '2024-01-31 12:00' + INTERVAL '1 month' AS c, TIMESTAMPTZ '2024-03-10 12:00' - INTERVAL '1 day' AS d, INTERVAL '1 day 1 hour' + TIMESTAMPTZ '2024-03-09 12:00' AS e, typeof(TIMESTAMPTZ '2024-03-09 12:00' + INTERVAL '1 day') AS f` are executed
- **THEN** the row is `('2024-03-10 12:00:00-04', '2024-03-10 13:00:00-04', '2024-02-29 12:00:00-05', '2024-03-09 12:00:00-05', '2024-03-10 13:00:00-04', 'TIMESTAMP WITH TIME ZONE')`

#### Scenario: Differences are elapsed time
- **WHEN** `SET TimeZone = 'America/New_York'` and then `SELECT TIMESTAMPTZ '2024-03-10 12:00' - TIMESTAMPTZ '2024-03-09 12:00' AS a, TIMESTAMPTZ '2024-03-10 12:00' - TIMESTAMPTZ '2024-03-08 13:00' AS b, TIMESTAMPTZ '2024-03-08 13:00' - TIMESTAMPTZ '2024-03-10 12:00' AS c, TIMESTAMPTZ '2024-03-10 12:00' - TIMESTAMP '2024-03-10 00:00' AS d, TIMESTAMPTZ '2024-03-10 12:00' - CAST(NULL AS TIMESTAMPTZ) AS e` are executed
- **THEN** the row is `('23:00:00', '1 day 22:00:00', '-1 day -22:00:00', '11:00:00', NULL)`

#### Scenario: Arithmetic errors
- **WHEN** `SELECT TIMESTAMPTZ '2024-07-01 00:00+00' + 1`, `SELECT TIMESTAMPTZ '2024-07-01 00:00+00' + TIMESTAMPTZ '2024-07-01 00:00+00'` and `SELECT TIMESTAMPTZ '9999-12-31 00:00+00' + INTERVAL '1 day'` are executed in a session whose time zone is `UTC`
- **THEN** the first two fail with category `type` and messages containing `+` and `TIMESTAMP WITH TIME ZONE`, and the third with category `execution` and a message containing `out of range`

#### Scenario: RANGE frames over instants
- **WHEN** the session's time zone is `UTC` and `SELECT x, count(*) OVER (ORDER BY x RANGE BETWEEN INTERVAL '1 day' PRECEDING AND CURRENT ROW) AS n FROM (VALUES (TIMESTAMPTZ '2024-01-01 00:00Z'), (TIMESTAMPTZ '2024-01-01 12:00Z'), (TIMESTAMPTZ '2024-01-02 06:00Z')) AS t(x) ORDER BY x` is executed
- **THEN** the rows are `('2024-01-01 00:00:00+00', 1)`, `('2024-01-01 12:00:00+00', 2)`, `('2024-01-02 06:00:00+00', 2)` in that order

## MODIFIED Requirements

### Requirement: SQL type names
The system SHALL use these SQL type names wherever it reports a type to
users (`typeof()`, error messages):

| Values | Name |
|---|---|
| booleans | `BOOLEAN` |
| 8/16/32/64-bit signed integers | `TINYINT`, `SMALLINT`, `INTEGER`, `BIGINT` |
| 32/64-bit floating point | `REAL`, `DOUBLE` |
| decimals with precision p and scale s | `DECIMAL(p,s)` |
| character strings (any internal representation) | `VARCHAR` |
| dates | `DATE` |
| times of day | `TIME` |
| timestamps without time zone | `TIMESTAMP` |
| instants (timestamps with time zone) | `TIMESTAMP WITH TIME ZONE` |
| intervals | `INTERVAL` |
| the NULL literal | `NULL` |

There SHALL be no unsigned integer types (decided 2026-12-03, as in
PostgreSQL, SQLite and Snowflake; DuckDB has `UTINYINT` to `UBIGINT`,
ClickHouse `UInt8` to `UInt64`, MySQL `INT UNSIGNED`, from documentation and
tested in DuckDB 2.0.1). Unsigned values read from files become the next
wider signed type (see the `parquet-reader` spec, "Parquet type mapping").
This deviates from the reference spec, which named `TINYINT UNSIGNED` to
`BIGINT UNSIGNED`.

#### Scenario: Numeric types
- **WHEN** `SELECT typeof(CAST(1 AS TINYINT)), typeof(CAST(1 AS SMALLINT)), typeof(CAST(1 AS INTEGER)), typeof(1), typeof(CAST(1 AS REAL)), typeof(1.5), typeof(CAST(1 AS DECIMAL(10,2)))` is executed
- **THEN** the row is `('TINYINT', 'SMALLINT', 'INTEGER', 'BIGINT', 'REAL', 'DECIMAL(2,1)', 'DECIMAL(10,2)')`

#### Scenario: Other scalar types
- **WHEN** `SELECT typeof(true), typeof('a'), typeof(NULL), typeof(CAST(1 AS DOUBLE))` is executed
- **THEN** the row is `('BOOLEAN', 'VARCHAR', 'NULL', 'DOUBLE')`

#### Scenario: Date and time types
- **WHEN** `SELECT typeof(DATE '2024-01-01'), typeof(TIME '10:30:00'), typeof(TIMESTAMP '2024-01-01 00:00:00'), typeof(INTERVAL '1 day'), typeof(CAST('2024-01-01' AS DATETIME))` is executed
- **THEN** the row is `('DATE', 'TIME', 'TIMESTAMP', 'INTERVAL', 'TIMESTAMP')`

#### Scenario: Timestamps with time zone
- **WHEN** `SELECT typeof(TIMESTAMPTZ '2024-01-01 00:00:00+00'), typeof(CAST('2024-01-01' AS TIMESTAMP WITH TIME ZONE)), typeof(now())` is executed
- **THEN** the row is `('TIMESTAMP WITH TIME ZONE', 'TIMESTAMP WITH TIME ZONE', 'TIMESTAMP WITH TIME ZONE')`

#### Scenario: Strings read from Parquet
- **WHEN** `SELECT typeof(name) FROM 'testdata/people.parquet' LIMIT 1` is executed
- **THEN** the result is `'VARCHAR'`

#### Scenario: Type names in error messages
- **WHEN** `SELECT CAST(1 AS TINYINT) + x FROM (VALUES ('a')) AS t(x)` is executed
- **THEN** an error with category `type` is returned and its message contains `TINYINT` and `VARCHAR`

#### Scenario: No unsigned types
- **WHEN** `SELECT CAST(1 AS UBIGINT)` is executed
- **THEN** an error with category `binding` is returned and its message contains `UBIGINT`

### Requirement: Date and time types
The date and time types SHALL be:

| Type | Values | Names in `CAST` |
|---|---|---|
| `DATE` | dates of the proleptic Gregorian calendar from `0001-01-01` to `9999-12-31` | `DATE` |
| `TIME` | times of day from `00:00:00` to `24:00:00`, in microseconds | `TIME`, `TIME WITHOUT TIME ZONE` |
| `TIMESTAMP` | a date and a time of day without a time zone, from `0001-01-01 00:00:00` to `9999-12-31 23:59:59.999999`, in microseconds | `TIMESTAMP`, `TIMESTAMP WITHOUT TIME ZONE`, `DATETIME` |
| `TIMESTAMP WITH TIME ZONE` | an instant, from `0001-01-01 00:00:00` to `9999-12-31 23:59:59.999999` UTC, in microseconds; see "Timestamps with time zone" | `TIMESTAMP WITH TIME ZONE`, `TIMESTAMPTZ` |
| `INTERVAL` | see "Interval type" | `INTERVAL` |

The years 1 to 9999 are the SQL standard's range, as in Snowflake and
Oracle (decided 2026-12-03); PostgreSQL goes from 4713 BC to 294276 AD (or
5874897 AD for dates) and DuckDB 2.0.1 accepts `0001-12-31 (BC)` and
`10000-01-01` (tested). There SHALL be no `infinity` or `-infinity` values
(decided 2026-12-03; PostgreSQL and DuckDB have them). A value outside the
range SHALL be an error wherever it would arise: in text as described in
"Date and time text", in arithmetic as described in "Date and time
arithmetic", and in files as the `parquet-reader` spec describes.
`TIME '24:00:00'` exists, as in PostgreSQL and DuckDB (tested); no time is
later.

A precision parameter (`TIMESTAMP(3)`, `TIME(0)`, `TIMESTAMPTZ(3)`, `TIMESTAMP(3) WITH TIME ZONE`) SHALL fail with category
`type` and a message containing the type name: values always have
microsecond precision (PostgreSQL and DuckDB accept the parameter and round
to it, tested in DuckDB). `TIME WITH TIME ZONE` and `TIMETZ` SHALL fail with category `binding`, a
message containing `TIME ZONE` and a hint containing `TIMESTAMP WITH TIME
ZONE`: scratchdb has no such type (decided 2026-12-04). PostgreSQL has it
but its documentation advises against it; DuckDB 2.0.1 has it (tested);
Snowflake, BigQuery, ClickHouse and Exasol have none (from documentation).

The common type of `DATE` and `TIMESTAMP` (for `CASE` branches,
`coalesce`, `nullif`, `VALUES` columns, `IN` lists, comparison operands and
combined file schemas) SHALL be `TIMESTAMP`, a `DATE` becoming midnight of
its day, as in PostgreSQL and DuckDB (tested). The common type of
`TIMESTAMP WITH TIME ZONE` and `DATE` or `TIMESTAMP` SHALL be `TIMESTAMP
WITH TIME ZONE`, the `DATE` or `TIMESTAMP` read as a local time in the
session's time zone (see "Timestamps with time zone"), as in PostgreSQL
and DuckDB (tested), except in combined file schemas, where the
combination fails (see the `parquet-reader` spec, "Combining file
schemas"). `TIME` and `INTERVAL` SHALL
combine only with themselves. Combining one of the five types with a
number, a `VARCHAR` value or a `BOOLEAN`, or `TIME` with `DATE`, SHALL fail
with category `type` and a message containing both type names (quoted
literals adapt instead, see the `query-execution` spec, "Literals adapt to
their context").

Values of `DATE`, `TIME`, `TIMESTAMP` and `TIMESTAMP WITH TIME ZONE` SHALL
be compared, sorted, grouped, made distinct, joined on and used as window
keys in chronological order; `TIMESTAMP WITH TIME ZONE` values as
instants, whatever zone their text named.

#### Scenario: Range edges
- **WHEN** `SELECT DATE '0001-01-01' AS a, DATE '9999-12-31' AS b, TIMESTAMP '9999-12-31 23:59:59.999999' AS c, TIME '24:00:00' AS d, TIME '00:00:00' AS e` is executed
- **THEN** the row is `('0001-01-01', '9999-12-31', '9999-12-31 23:59:59.999999', '24:00:00', '00:00:00')`

#### Scenario: No values outside the range
- **WHEN** `SELECT DATE '10000-01-01'`, `SELECT DATE '0000-12-31'`, `SELECT DATE 'infinity'`, `SELECT TIMESTAMP '-infinity'` and `SELECT TIME '24:00:00.000001'` are executed
- **THEN** each fails with category `type`, with messages containing `10000-01-01`, `0000-12-31`, `infinity`, `-infinity` and `24:00:00.000001` respectively

#### Scenario: DATE and TIMESTAMP combine
- **WHEN** `SELECT typeof(coalesce(DATE '2024-01-15', TIMESTAMP '2024-01-15 10:00')) AS a, coalesce(NULL, DATE '2024-01-15', TIMESTAMP '2024-01-16 10:00') AS b, DATE '2024-01-15' = TIMESTAMP '2024-01-15 00:00:00' AS c, DATE '2024-01-15' < TIMESTAMP '2024-01-15 00:00:01' AS d, typeof(x) AS e FROM (VALUES (DATE '2024-01-15'), (TIMESTAMP '2024-01-15 10:00')) AS t(x) LIMIT 1` is executed
- **THEN** the row is `('TIMESTAMP', '2024-01-15 00:00:00', true, true, 'TIMESTAMP')`

#### Scenario: Other types do not combine
- **WHEN** `SELECT DATE '2024-01-15' = TIME '10:00'`, `SELECT coalesce(DATE '2024-01-15', 1)` and `SELECT CASE WHEN true THEN INTERVAL '1 day' ELSE TIME '10:00' END` are executed
- **THEN** each fails with category `type`, with messages containing `DATE` and `TIME`; `DATE` and `BIGINT`; and `INTERVAL` and `TIME` respectively

#### Scenario: Dates in every operator
- **WHEN** `SELECT d, count(*) AS n, max(ts) AS last FROM (VALUES (DATE '2024-01-02', TIMESTAMP '2024-01-02 10:00'), (DATE '2024-01-01', TIMESTAMP '2024-01-01 09:00'), (DATE '2024-01-02', TIMESTAMP '2024-01-02 08:30'), (NULL, NULL)) AS v(d, ts) GROUP BY d ORDER BY d DESC` is executed
- **THEN** the rows are `('2024-01-02', 2, '2024-01-02 10:00:00')`, `('2024-01-01', 1, '2024-01-01 09:00:00')`, `(NULL, 1, NULL)` in that order

#### Scenario: Joins and DISTINCT over dates and times
- **WHEN** `SELECT DISTINCT a.d FROM (VALUES (DATE '2024-01-01'), (DATE '2024-01-02'), (DATE '2024-01-02')) AS a(d) JOIN (VALUES (TIMESTAMP '2024-01-02 00:00'), (TIMESTAMP '2024-01-03 00:00')) AS b(t) ON a.d = b.t` and `SELECT t FROM (VALUES (TIME '10:00'), (TIME '09:59:59.5'), (TIME '24:00'), (NULL)) AS v(t) ORDER BY t` are executed
- **THEN** the first returns the single row `('2024-01-02')`, and the second `('09:59:59.5')`, `('10:00:00')`, `('24:00:00')`, `(NULL)` in that order

#### Scenario: Refused type names
- **WHEN** `SELECT CAST('10:00' AS TIME(3))`, `SELECT CAST('2024-01-15' AS TIMESTAMP(0))`, `SELECT CAST('2024-01-15' AS TIMESTAMPTZ(3))`, `SELECT CAST('10:00' AS TIME WITH TIME ZONE)` and `SELECT CAST('10:00' AS TIMETZ)` are executed
- **THEN** the first three fail with category `type` and messages containing `TIME`, `TIMESTAMP` and `TIMESTAMP WITH TIME ZONE` respectively, and the last two with category `binding`, a message containing `TIME ZONE` and a hint containing `TIMESTAMP WITH TIME ZONE`

#### Scenario: Timestamps with time zone combine with dates and timestamps
- **WHEN** `SET TimeZone = 'Europe/Berlin'` and then `SELECT typeof(coalesce(DATE '2024-07-01', TIMESTAMPTZ '2024-07-01 00:00:00+00')) AS a, coalesce(DATE '2024-07-01', TIMESTAMPTZ '2024-07-01 00:00:00+00') AS b, TIMESTAMPTZ '2024-07-01 12:00:00+02' = TIMESTAMP '2024-07-01 12:00:00' AS c, DATE '2024-07-01' < TIMESTAMPTZ '2024-06-30 23:00:00+00' AS d, typeof(x) AS e FROM (VALUES (TIMESTAMP '2024-07-01 10:00'), (TIMESTAMPTZ '2024-07-01 10:00+00')) AS t(x) LIMIT 1` are executed
- **THEN** the row is `('TIMESTAMP WITH TIME ZONE', '2024-07-01 00:00:00+02', true, true, 'TIMESTAMP WITH TIME ZONE')`

### Requirement: Date and time text
Text SHALL become a `DATE`, `TIME` or `TIMESTAMP` value in typed literals
(`DATE '2024-01-15'`, `TIME '10:30'`, `TIMESTAMP '2024-01-15 10:30'`, the
keyword in any case), casts from `VARCHAR`, and quoted literals adapting to
their context, in ISO forms only, as DuckDB 2.0.1 (tested; decided
2026-12-03):
- a date is a year of four digits, `-`, a month and `-`, a day, month and
  day of one or two digits (`2024-01-05`, `2024-1-5`);
- a time is hours, `:`, minutes, and optionally `:` and seconds, each of
  one or two digits, the seconds optionally followed by `.` and one or more
  digits (`7:05`, `10:30:00.250`); hours go up to 23 (or 24 with zero
  minutes and seconds), minutes and seconds up to 59;
- `TIMESTAMP` text is a date, optionally followed by one space or `T` and a
  time; a date alone means midnight;
- `DATE` text is a date, optionally followed by a time as in `TIMESTAMP`
  text, which is checked and dropped;
- `TIME` text is a time;
- surrounding whitespace is ignored.
The date SHALL exist (`2024-02-29` does, `2023-02-29` and `2024-04-31` do
not). Digits beyond microseconds SHALL be rounded to the nearest
microsecond, a half rounding up (decided 2026-12-03, as PostgreSQL; DuckDB
2.0.1 truncates, tested); rounding may carry into the next second, day or
year. Text in any other form (`01/05/2024`, `20240105`, `January 5, 2024`,
`now`, `infinity`), an impossible date or time, and a result outside the
type's range SHALL fail with category `type` and a message containing the
text; PostgreSQL also reads other forms, depending on its `DateStyle`
setting. A time zone after the time (`Z`, `+02`, `-05:30`, `+0200`,
`Europe/Berlin`) in `TIMESTAMP`, `DATE` or `TIME` text SHALL fail with
category `type`, a message containing `time zone` (case insensitive) and a
hint containing `TIMESTAMPTZ`, so that no instant silently loses its zone
(decided 2026-12-03 and 2026-12-04). PostgreSQL 18 and DuckDB 2.0.1 drop
the zone of `TIMESTAMP` text (tested: `TIMESTAMP '2024-01-01 12:00:00+05'`
is `2024-01-01 12:00:00`); MySQL 8.0.19 and later convert it to the
session's zone (from documentation). `TIMESTAMP WITH TIME ZONE` text takes
a zone (see "Timestamps with time zone").

The words `DATE`, `TIME`, `TIMESTAMP` and `INTERVAL` SHALL stay usable as
names: they start a literal only when a quoted string (or, for `INTERVAL`,
a form of "Interval literals") follows.

Value text (see the `query-execution` spec, "Value text"): a `DATE` is
`YYYY-MM-DD` (four-digit year with leading zeros); a `TIME` is `HH:MM:SS`,
followed by `.` and the fraction of a second without trailing zeros when it
is not zero (`10:00:01.5`); a `TIMESTAMP` is its date, a space and its time.

Casts (in addition to text, which reads and writes the forms above):
`DATE` to `TIMESTAMP` gives midnight; `TIMESTAMP` to `DATE` drops the time;
`TIMESTAMP` to `TIME` gives the time of day; `NULL` gives `NULL`. `DATE` to
`TIME`, `TIME` to `DATE` or `TIMESTAMP`, and every cast between these types
and numbers or `BOOLEAN` SHALL fail with category `type` and a message
containing both type names, as in PostgreSQL.

#### Scenario: Accepted forms
- **WHEN** `SELECT DATE '2024-1-5' AS a, DATE ' 2024-01-05 10:30 ' AS b, TIMESTAMP '2024-01-05' AS c, TIMESTAMP '2024-01-05T10:30' AS d, TIMESTAMP '2024-01-05 10:30:00.250' AS e, TIME '7:05' AS f, date '2024-02-29' AS g` is executed
- **THEN** the row is `('2024-01-05', '2024-01-05', '2024-01-05 00:00:00', '2024-01-05 10:30:00', '2024-01-05 10:30:00.25', '07:05:00', '2024-02-29')`

#### Scenario: Digits beyond microseconds are rounded
- **WHEN** `SELECT TIMESTAMP '2024-01-01 12:00:00.9999995' AS a, TIMESTAMP '2024-12-31 23:59:59.9999999' AS b, TIME '10:00:00.0000004' AS c, TIME '23:59:59.9999999' AS d, TIMESTAMP '2024-01-01 00:00:00.1234565' AS e` is executed
- **THEN** the row is `('2024-01-01 12:00:01', '2025-01-01 00:00:00', '10:00:00', '24:00:00', '2024-01-01 00:00:00.123457')`

#### Scenario: Invalid text
- **WHEN** `SELECT DATE '2023-02-29'`, `SELECT DATE '2024-04-31'`, `SELECT DATE '01/05/2024'`, `SELECT DATE '20240105'`, `SELECT TIME '25:00'`, `SELECT TIMESTAMP '2024-01-01 10:60'`, `SELECT CAST('now' AS TIMESTAMP)`, `SELECT TIMESTAMP '9999-12-31 23:59:59.9999999'` and `SELECT CAST('2024-01-05' AS TIME)` are executed
- **THEN** each fails with category `type` and a message containing its text (`2023-02-29`, `2024-04-31`, `01/05/2024`, `20240105`, `25:00`, `2024-01-01 10:60`, `now`, `9999-12-31 23:59:59.9999999`, `2024-01-05`)

#### Scenario: Time zones in TIMESTAMP and TIME text
- **WHEN** `SELECT TIMESTAMP '2024-01-01 12:00:00+02'`, `SELECT TIMESTAMP '2024-01-01T12:00:00Z'`, `SELECT CAST('2024-01-01 12:00-05:30' AS TIMESTAMP)`, `SELECT TIMESTAMP '2024-01-01 12:00 Europe/Berlin'` and `SELECT TIME '10:00Z'` are executed
- **THEN** each fails with category `type`, a message containing `time zone` (case-insensitive) and a hint containing `TIMESTAMPTZ`

#### Scenario: The keywords stay names
- **WHEN** `SELECT date, time, timestamp, interval FROM (VALUES (1, 2, 3, 4)) AS t(date, time, timestamp, interval)` is executed
- **THEN** the row is `(1, 2, 3, 4)`

#### Scenario: Value text
- **WHEN** `SELECT CAST(DATE '0099-01-05' AS VARCHAR) AS a, 'at ' || TIMESTAMP '2024-01-05 07:08:09.010' AS b, CAST(TIME '00:00:00.000001' AS VARCHAR) AS c, CAST(TIMESTAMP '2024-01-05 00:00' AS VARCHAR) AS d` is executed
- **THEN** the row is `('0099-01-05', 'at 2024-01-05 07:08:09.01', '00:00:00.000001', '2024-01-05 00:00:00')`

#### Scenario: Casts between date and time types
- **WHEN** `SELECT CAST(TIMESTAMP '2024-01-05 23:59:59' AS DATE) AS a, CAST(DATE '2024-01-05' AS TIMESTAMP) AS b, CAST(TIMESTAMP '2024-01-05 10:30:00.5' AS TIME) AS c, CAST(' 2024-01-05 ' AS DATE) AS d, '10:30'::TIME AS e, CAST(CAST(NULL AS DATE) AS TIMESTAMP) AS f` is executed
- **THEN** the row is `('2024-01-05', '2024-01-05 00:00:00', '10:30:00.5', '2024-01-05', '10:30:00', NULL)`

#### Scenario: Refused casts
- **WHEN** `SELECT CAST(20240105 AS DATE)`, `SELECT CAST(DATE '2024-01-05' AS TIME)`, `SELECT CAST(TIME '10:00' AS TIMESTAMP)` and `SELECT CAST(TIMESTAMP '2024-01-05 10:00' AS DOUBLE)` are executed
- **THEN** each fails with category `type`, with messages containing `BIGINT` and `DATE`; `DATE` and `TIME`; `TIME` and `TIMESTAMP`; and `TIMESTAMP` and `DOUBLE` respectively
