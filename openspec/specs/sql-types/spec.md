# sql-types Specification

## Purpose
The SQL types users see and their names: the names `typeof()` and error
messages report, the names and aliases `CAST` and `::` accept, and the
numeric types (`TINYINT`, `SMALLINT`, `INTEGER`, `BIGINT`, `REAL`, `DOUBLE`,
`DECIMAL(p,s)`) with their ranges and common types. scratchdb has no
unsigned types. Dates and times, time zones, binary data and lists join with
steps 5.2 to 5.4 (their target behavior is in
`openspec/reference/sql-types/`).
## Requirements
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
| binary strings | `BYTEA` |
| dates | `DATE` |
| times of day | `TIME` |
| timestamps without time zone | `TIMESTAMP` |
| instants (timestamps with time zone) | `TIMESTAMP WITH TIME ZONE` |
| intervals | `INTERVAL` |
| universally unique identifiers | `UUID` |
| lists of element type T | `T[]` (`INTEGER[]`, `VARCHAR[][]`) |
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

#### Scenario: Binary strings and lists
- **WHEN** `SELECT typeof(X'AB'), typeof(i), typeof(nn), typeof(bb) FROM 'testdata/lists.parquet' LIMIT 1` is executed
- **THEN** the row is `('BYTEA', 'INTEGER[]', 'BIGINT[][]', 'BYTEA[]')`

#### Scenario: UUID type name
- **WHEN** `SELECT typeof(CAST('a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11' AS UUID)), typeof('a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11'::uuid), typeof(u) FROM 'testdata/uuid.parquet' LIMIT 1` is executed
- **THEN** the row is `('UUID', 'UUID', 'UUID')`

#### Scenario: Type names in error messages
- **WHEN** `SELECT CAST(1 AS TINYINT) + x FROM (VALUES ('a')) AS t(x)` is executed
- **THEN** an error with category `type` is returned and its message contains `TINYINT` and `VARCHAR`

#### Scenario: No unsigned types
- **WHEN** `SELECT CAST(1 AS UBIGINT)` is executed
- **THEN** an error with category `binding` is returned and its message contains `UBIGINT`

### Requirement: typeof function
`typeof(expr)` SHALL return the SQL type name of `expr` as a `VARCHAR`. It
SHALL accept exactly one argument of any type, and SHALL return the name also
when `expr` is NULL. Its name SHALL match case-insensitively.

#### Scenario: typeof of a NULL value
- **WHEN** `SELECT typeof(x), TYPEOF(x) FROM (VALUES (CAST(NULL AS SMALLINT))) AS t(x)` is executed
- **THEN** the row is `('SMALLINT', 'SMALLINT')`

#### Scenario: Wrong number of arguments
- **WHEN** `SELECT typeof(1, 2)` is executed
- **THEN** an error with category `binding` is returned and its message contains `typeof`

### Requirement: Numeric types
The numeric types SHALL be:

| Type | Values | Names in `CAST` |
|---|---|---|
| `TINYINT` | integers from -128 to 127 | `TINYINT`, `INT1` |
| `SMALLINT` | integers from -32768 to 32767 | `SMALLINT`, `INT2` |
| `INTEGER` | 32-bit integers | `INTEGER`, `INT`, `INT4` |
| `BIGINT` | 64-bit integers | `BIGINT`, `INT8` |
| `REAL` | IEEE 754 single precision | `REAL`, `FLOAT4`, `FLOAT(p)` for 1 ≤ p ≤ 24 |
| `DOUBLE` | IEEE 754 double precision | `DOUBLE`, `DOUBLE PRECISION`, `FLOAT8`, `FLOAT`, `FLOAT(p)` for 25 ≤ p ≤ 53 |
| `DECIMAL(p,s)` | exact decimals, 1 ≤ p ≤ 38, 0 ≤ s ≤ p | `DECIMAL`, `NUMERIC` |

`FLOAT(p)` follows PostgreSQL and DuckDB (tested); another `p` SHALL fail
with category `type` and a message containing `FLOAT`. Plain `FLOAT` is
`DOUBLE`, as in PostgreSQL and the SQL standard (DuckDB reads it as `REAL`,
tested).

The common type of two numeric types (for `CASE` branches, `coalesce`,
`nullif`, `VALUES` columns, `IN` lists, comparison operands and combined file
schemas) SHALL be:
- of two integer types, the wider one (`TINYINT` with `SMALLINT` is
  `SMALLINT`), as in PostgreSQL and DuckDB (tested);
- of an integer type and a `DECIMAL`, the decimal rule of "Arithmetic",
  where `TINYINT` counts as `DECIMAL(3,0)`, `SMALLINT` as `DECIMAL(5,0)`,
  `INTEGER` as `DECIMAL(10,0)` and `BIGINT` as `DECIMAL(19,0)`;
- of two `REAL`s, `REAL`;
- of `REAL` and any other numeric type, `DOUBLE`, as in PostgreSQL and
  ClickHouse (tested; DuckDB gives `REAL` for `REAL` with an integer or a
  decimal); so `CAST(1.1 AS REAL) = 1.1` is false, because the `REAL`
  nearest to 1.1 is not the `DOUBLE` nearest to 1.1;
- of `DOUBLE` and any numeric type, `DOUBLE`.

Values of every numeric type SHALL be compared, sorted, grouped, made
distinct, joined on, and used as window keys (including `RANGE` frames with
offsets) by their numeric value, as the other numeric types are.

#### Scenario: Common types
- **WHEN** `SELECT typeof(CASE WHEN true THEN CAST(1 AS TINYINT) ELSE CAST(2 AS SMALLINT) END) AS a, typeof(coalesce(CAST(1 AS SMALLINT), 2)) AS b, typeof(coalesce(CAST(1 AS REAL), CAST(2 AS REAL))) AS c, typeof(coalesce(CAST(1 AS REAL), 2)) AS d, typeof(coalesce(CAST(1 AS TINYINT), 2.5)) AS e` is executed
- **THEN** the row is `('SMALLINT', 'BIGINT', 'REAL', 'DOUBLE', 'DECIMAL(4,1)')`

#### Scenario: REAL compares with a decimal as DOUBLE
- **WHEN** `SELECT CAST(1.1 AS REAL) = 1.1 AS a, CAST(1.5 AS REAL) = 1.5 AS b, CAST(CAST(1.1 AS REAL) AS DOUBLE) AS c` is executed
- **THEN** the row is `(false, true, 1.100000023841858)`

#### Scenario: Mixed integer VALUES column
- **WHEN** `SELECT typeof(x) AS t, x FROM (VALUES (CAST(1 AS TINYINT)), (CAST(300 AS SMALLINT)), (NULL)) AS v(x) ORDER BY x` is executed
- **THEN** the rows are `('SMALLINT', 1)`, `('SMALLINT', 300)`, `('SMALLINT', NULL)` in that order

#### Scenario: FLOAT with a precision
- **WHEN** `SELECT typeof(CAST(1 AS FLOAT(24))) AS a, typeof(CAST(1 AS FLOAT(25))) AS b, typeof(CAST(1 AS FLOAT)) AS c, typeof(CAST(1 AS FLOAT4)) AS d, typeof(CAST(1 AS INT1)) AS e, typeof(CAST(1 AS INT2)) AS f` is executed, and then `SELECT CAST(1 AS FLOAT(54))`
- **THEN** the row is `('REAL', 'DOUBLE', 'DOUBLE', 'REAL', 'TINYINT', 'SMALLINT')`, and the second fails with category `type` and a message containing `FLOAT`

#### Scenario: Small types in every operator
- **WHEN** `SELECT t, count(*) AS n, max(r) AS hi FROM (VALUES (CAST(2 AS TINYINT), CAST(0.5 AS REAL)), (CAST(1 AS TINYINT), CAST(1.5 AS REAL)), (CAST(2 AS TINYINT), CAST(-1 AS REAL)), (NULL, NULL)) AS v(t, r) GROUP BY t ORDER BY t DESC` is executed
- **THEN** the rows are `(2, 2, 0.5)`, `(1, 1, 1.5)`, `(NULL, 1, NULL)` in that order

#### Scenario: Joins and DISTINCT over small types
- **WHEN** `SELECT DISTINCT a.s FROM (VALUES (CAST(1 AS SMALLINT)), (CAST(2 AS SMALLINT)), (CAST(2 AS SMALLINT))) AS a(s) JOIN (VALUES (CAST(2 AS TINYINT)), (CAST(3 AS TINYINT))) AS b(t) ON a.s = b.t` is executed
- **THEN** the result is the single row `(2)`

#### Scenario: RANGE frames over REAL keys
- **WHEN** `SELECT r, sum(r) OVER (ORDER BY r RANGE BETWEEN 1 PRECEDING AND CURRENT ROW) AS s FROM (VALUES (CAST(0.5 AS REAL)), (CAST(1.0 AS REAL)), (CAST(2.5 AS REAL))) AS v(r) ORDER BY r` is executed
- **THEN** the rows are `(0.5, 0.5)`, `(1.0, 1.5)`, `(2.5, 2.5)` in that order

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

### Requirement: Interval type
An `INTERVAL` SHALL hold three signed parts, kept apart (decided
2026-12-03, as PostgreSQL and DuckDB; tested in DuckDB 2.0.1): months
(32-bit), days (32-bit) and microseconds (64-bit). `INTERVAL '40 days'`
stays 40 days and `INTERVAL '25 hours'` stays 25 hours; only "Interval
literals" turn years into months and weeks into days. A part beyond its
range SHALL fail with category `type` in text and casts, and with category
`execution` and a message containing `overflow` in arithmetic.

Intervals SHALL be compared, sorted, grouped, made distinct and joined on
by their length, counting a month as 30 days and a day as 24 hours, as
PostgreSQL and DuckDB do: `INTERVAL '1 month' = INTERVAL '30 days'` and
`INTERVAL '1 day' = INTERVAL '24 hours'` are true. Of several equal
intervals in one group or `DISTINCT` result, which one is returned is
unspecified.

Value text (decided 2026-12-03, DuckDB's style, tested): the years (months
divided by 12, truncated toward zero), the remaining months and the days,
each as `N year`/`N years`, `N month`/`N months`, `N day`/`N days` (singular
only for 1 and -1) and only when not zero, separated by spaces; then, when
the microseconds are not zero or nothing was written, the time as
`[-]HH:MM:SS` with hours of two or more digits and the fraction of a second
as in `TIME` text. PostgreSQL writes `mons` and `-1 days` instead.

Casts: `VARCHAR` to `INTERVAL` reads the unit text of "Interval
literals"; `INTERVAL` to `VARCHAR` gives the value text; casts between
`INTERVAL` and any type other than `VARCHAR` SHALL fail with category `type`
and a message containing both type names.

#### Scenario: Interval text
- **WHEN** `SELECT INTERVAL '14 months' AS a, INTERVAL '-14 months' AS b, INTERVAL '1 month -2 days -03:00:00' AS c, INTERVAL '0 days' AS d, INTERVAL '100 hours 0.5 seconds' AS e, INTERVAL '1 day' AS f, INTERVAL '-1 day' AS g, INTERVAL '-1 hour' AS h` is executed
- **THEN** the row is `('1 year 2 months', '-1 year -2 months', '1 month -2 days -03:00:00', '00:00:00', '100:00:00.5', '1 day', '-1 day', '-01:00:00')`

#### Scenario: Parts are kept apart
- **WHEN** `SELECT INTERVAL '40 days' AS a, INTERVAL '25 hours' AS b, CAST(INTERVAL '1 month 40 days 25 hours' AS VARCHAR) AS c` is executed
- **THEN** the row is `('40 days', '25:00:00', '1 month 40 days 25:00:00')`

#### Scenario: Intervals compare by length
- **WHEN** `SELECT INTERVAL '1 month' = INTERVAL '30 days' AS a, INTERVAL '1 day' = INTERVAL '24 hours' AS b, INTERVAL '1 month' < INTERVAL '31 days' AS c, INTERVAL '-1 day' < INTERVAL '0 days' AS d, INTERVAL '1 year' > INTERVAL '359 days' AS e, INTERVAL '1 year' = INTERVAL '360 days' AS f` is executed
- **THEN** the row is `(true, true, true, true, true, true)`

#### Scenario: Equal intervals group together
- **WHEN** `SELECT count(DISTINCT i) AS a, count(*) AS n FROM (VALUES (INTERVAL '1 month'), (INTERVAL '30 days'), (INTERVAL '720 hours'), (INTERVAL '1 day')) AS t(i)`, `SELECT i FROM (VALUES (INTERVAL '2 days'), (INTERVAL '1 month'), (INTERVAL '-1 hour'), (NULL)) AS t(i) ORDER BY i` and `SELECT a.i FROM (VALUES (INTERVAL '1 day')) AS a(i) JOIN (VALUES (INTERVAL '24 hours')) AS b(j) ON a.i = b.j` are executed
- **THEN** the first returns `(2, 4)`; the second `('-01:00:00')`, `('2 days')`, `('1 month')`, `(NULL)` in that order; and the third `('1 day')`

#### Scenario: Interval casts
- **WHEN** `SELECT CAST('1 day 2 hours' AS INTERVAL) AS a, CAST(INTERVAL '90 minutes' AS VARCHAR) AS b, CAST(NULL AS INTERVAL) AS c` is executed, and then `SELECT CAST(1 AS INTERVAL)`, `SELECT CAST(INTERVAL '1 day' AS BIGINT)` and `SELECT CAST('2147483648 days' AS INTERVAL)`
- **THEN** the row is `('1 day 02:00:00', '01:30:00', NULL)`; the next two fail with category `type` and messages containing `BIGINT` and `INTERVAL`, and the last with category `type` and a message containing `2147483648 days`

### Requirement: Interval literals
An interval SHALL be written in these forms (decided 2026-12-03):
- **Unit text**, `INTERVAL '<text>'`, also read by casts from `VARCHAR`:
  a sequence of a signed number (with an optional fraction) followed by a
  unit, and optionally a time `[-]H:MM[:SS[.f]]`; a number alone means
  seconds. Units, in any case: `microsecond(s)`, `us`, `millisecond(s)`,
  `ms`, `second(s)`, `sec(s)`, `s`, `minute(s)`, `min(s)`, `m`, `hour(s)`,
  `hr(s)`, `h`, `day(s)`, `d`, `week(s)`, `w`, `month(s)`, `mon(s)`,
  `year(s)`, `yr(s)`, `y`, `decade(s)`, `century`, `centuries`,
  `millennium`, `millennia`. The same as PostgreSQL, DuckDB and Snowflake,
  less PostgreSQL's ISO 8601 form (`P1Y2M3DT4H`), which DuckDB 2.0.1 also
  refuses (tested), and the suffix `ago`.
- **Standard unit**, `INTERVAL '<number>' <unit>`, as PostgreSQL and
  DuckDB: the text is a signed number with an optional fraction.
- **Expression and unit**, `INTERVAL <number> <unit>` and `INTERVAL
  (<expression>) <unit>`, as DuckDB and MySQL: the expression is any
  numeric expression (columns included); NULL gives NULL.
In the last two forms the unit is one of `YEAR`, `QUARTER`, `MONTH`,
`WEEK`, `DAY`, `HOUR`, `MINUTE`, `SECOND`, `MILLISECOND`, `MICROSECOND` or
their plurals, in any case; qualifiers such as `YEAR TO MONTH` are not
accepted (DuckDB refuses them too, tested).

A year SHALL be 12 months, a quarter 3 months, a week 7 days, a decade 10
years, a century 100 years, a millennium 1000 years. Fractions SHALL carry
down as PostgreSQL carries them: a fraction of a month into days at 30
days per month, a fraction of a day into microseconds at 24 hours per day,
and the microseconds rounded to the nearest whole, a half away from zero
(`INTERVAL '1.5' HOUR` is 1 hour 30 minutes, as in PostgreSQL; DuckDB 2.0.1
gives 1 hour, tested). Parts written more than once add up.

Text in another form, an unknown unit and a part beyond its range SHALL
fail with category `type` and a message containing the text. After
`INTERVAL <number>` or `INTERVAL (<expression>)`, a word that is not a
unit SHALL fail with category `syntax`; after a quoted text such a word is
the column's alias (`SELECT INTERVAL '1 day' d`), as in DuckDB 2.0.1
(tested). An expression that is not numeric SHALL fail with category
`type` and a message containing its type and `INTERVAL`.

#### Scenario: Unit text
- **WHEN** `SELECT INTERVAL '1 year 2 months 3 days 04:05:06.5' AS a, INTERVAL '1 mon 2 hrs 3 mins 4 secs' AS b, INTERVAL '2 weeks' AS c, INTERVAL '1 decade' AS d, INTERVAL '1:30' AS e, INTERVAL '5' AS f, INTERVAL '-1:30' AS g, INTERVAL '1 millisecond 1 microsecond' AS h, INTERVAL '1 DAY 1 day' AS i` is executed
- **THEN** the row is `('1 year 2 months 3 days 04:05:06.5', '1 month 02:03:04', '14 days', '10 years', '01:30:00', '00:00:05', '-01:30:00', '00:00:00.001001', '2 days')`

#### Scenario: Fractions carry down
- **WHEN** `SELECT INTERVAL '1.5 years' AS a, INTERVAL '1.5 months' AS b, INTERVAL '1.5 days' AS c, INTERVAL '0.0000005 seconds' AS d, INTERVAL '-0.0000005 seconds' AS e` is executed
- **THEN** the row is `('1 year 6 months', '1 month 15 days', '1 day 12:00:00', '00:00:00.000001', '-00:00:00.000001')`

#### Scenario: Standard unit
- **WHEN** `SELECT INTERVAL '3' DAY AS a, INTERVAL '90' MINUTE AS b, INTERVAL '1.5' HOUR AS c, INTERVAL '-2' years AS d, INTERVAL '1' QUARTER AS e` is executed
- **THEN** the row is `('3 days', '01:30:00', '01:30:00', '-2 years', '3 months')`

#### Scenario: Expression and unit
- **WHEN** `SELECT n, INTERVAL 3 DAY AS a, INTERVAL (n * 2) HOUR AS b, INTERVAL 1.5 DAY AS c FROM (VALUES (1), (NULL)) AS t(n) ORDER BY n` is executed
- **THEN** the rows are `(1, '3 days', '02:00:00', '1 day 12:00:00')`, `(NULL, '3 days', NULL, '1 day 12:00:00')` in that order

#### Scenario: Invalid intervals
- **WHEN** `SELECT INTERVAL '1 fortnight'`, `SELECT INTERVAL 'P1D'`, `SELECT INTERVAL 'abc' DAY`, `SELECT INTERVAL '2147483648 days'`, `SELECT INTERVAL 1 FORTNIGHT` and `SELECT INTERVAL (true) DAY` are executed
- **THEN** the first four fail with category `type` and messages containing `1 fortnight`, `P1D`, `abc` and `2147483648 days`; the fifth with category `syntax`; the last with category `type` and a message containing `BOOLEAN` and `INTERVAL`

### Requirement: Date and time arithmetic
The operators `+` and `-` (and `*`, `/` for intervals) SHALL apply to the
date and time types with these result types (decided 2026-12-03 for
`date - date` and `date + interval`; the rest as PostgreSQL, and DuckDB
where it has the operator, tested):

| Expression | Result |
|---|---|
| `DATE + integer`, `integer + DATE`, `DATE - integer` | `DATE` |
| `DATE - DATE` | `BIGINT`, the number of days |
| `DATE + INTERVAL`, `INTERVAL + DATE`, `DATE - INTERVAL` | `TIMESTAMP` |
| `DATE + TIME`, `TIME + DATE` | `TIMESTAMP` |
| `TIMESTAMP + INTERVAL`, `INTERVAL + TIMESTAMP`, `TIMESTAMP - INTERVAL` | `TIMESTAMP` |
| `TIMESTAMP - TIMESTAMP` (a `DATE` operand widening to `TIMESTAMP`) | `INTERVAL` |
| `TIME + INTERVAL`, `INTERVAL + TIME`, `TIME - INTERVAL` | `TIME` |
| `TIME - TIME` | `INTERVAL` |
| `INTERVAL + INTERVAL`, `INTERVAL - INTERVAL`, `- INTERVAL` | `INTERVAL` |
| `INTERVAL * number`, `number * INTERVAL`, `INTERVAL / number` | `INTERVAL` |

"Integer" is any integer type; "number" any numeric type. Other
combinations SHALL fail with category `type` and a message containing the
operator and both type names. A quoted literal next to a `DATE`,
`TIMESTAMP` or `TIME` operand of `+` or `-` SHALL be read as an `INTERVAL`
(`ts + '1 day'`); next to an `INTERVAL`, as an `INTERVAL`; NULL operands
give NULL.

Adding an interval SHALL add its months first, keeping the day of the
month unless the month is shorter, in which case the result is its last
day; then its days; then its microseconds. Subtracting adds the negated
interval. `TIMESTAMP - TIMESTAMP` SHALL give whole days of 24 hours and
the remaining microseconds, both with the sign of the difference, and no
months. `TIME ± INTERVAL` SHALL use only the interval's microseconds and
wrap around midnight (`TIME '10:00' + INTERVAL '15 hours'` is `01:00:00`).
`TIME - TIME` gives microseconds only. `DATE + TIME` with `TIME
'24:00:00'` is midnight of the next day.

Multiplying or dividing an interval by a number SHALL multiply or divide
each part and carry fractions down as in "Interval literals" (`INTERVAL '1
month' * 1.5` is 1 month 15 days).

A `DATE` or `TIMESTAMP` result outside the years 1 to 9999 SHALL fail with
category `execution` and a message containing `out of range`; an interval
part beyond its range SHALL fail with category `execution` and a message
containing `overflow`; dividing an interval by zero SHALL fail with
category `execution` and a message containing `division by zero`.

#### Scenario: Days
- **WHEN** `SELECT DATE '2024-02-28' + 1 AS a, 2 + DATE '2024-12-31' AS b, DATE '2024-03-01' - 1 AS c, DATE '2024-03-01' - DATE '2024-01-01' AS d, typeof(DATE '2024-03-01' - DATE '2024-01-01') AS t, DATE '2024-01-01' + CAST(3 AS TINYINT) AS e` is executed
- **THEN** the row is `('2024-02-29', '2025-01-02', '2024-02-29', 60, 'BIGINT', '2024-01-04')`

#### Scenario: Months keep the day where they can
- **WHEN** `SELECT DATE '2024-01-31' + INTERVAL '1 month' AS a, DATE '2023-01-31' + INTERVAL '1 month' AS b, DATE '2024-03-31' - INTERVAL '1 month' AS c, TIMESTAMP '2024-01-31 10:00' + INTERVAL '1 month 1 day' AS d, typeof(DATE '2024-01-31' + INTERVAL '1 month') AS t, INTERVAL '1 year' + DATE '2024-02-29' AS e` is executed
- **THEN** the row is `('2024-02-29 00:00:00', '2023-02-28 00:00:00', '2024-02-29 00:00:00', '2024-03-01 10:00:00', 'TIMESTAMP', '2025-02-28 00:00:00')`

#### Scenario: Differences of timestamps
- **WHEN** `SELECT TIMESTAMP '2024-01-02 01:00' - TIMESTAMP '2024-01-01 00:00' AS a, TIMESTAMP '2024-01-01 00:00' - TIMESTAMP '2024-01-02 01:00:00.5' AS b, TIMESTAMP '2024-03-01 00:00' - DATE '2024-01-01' AS c, typeof(TIMESTAMP '2024-03-01 00:00' - DATE '2024-01-01') AS t` is executed
- **THEN** the row is `('1 day 01:00:00', '-1 day -01:00:00.5', '60 days', 'INTERVAL')`

#### Scenario: Times wrap around midnight
- **WHEN** `SELECT TIME '10:00' + INTERVAL '1 day 15 hours' AS a, TIME '10:00' - INTERVAL '11 hours' AS b, TIME '10:00' - TIME '11:30' AS c, DATE '2024-01-05' + TIME '10:30' AS d, TIME '24:00' + DATE '2024-01-05' AS e` is executed
- **THEN** the row is `('01:00:00', '23:00:00', '-01:30:00', '2024-01-05 10:30:00', '2024-01-06 00:00:00')`

#### Scenario: Interval arithmetic
- **WHEN** `SELECT INTERVAL '1 day' + INTERVAL '1 hour' AS a, -INTERVAL '1 month 1 day' AS b, INTERVAL '1 month' * 1.5 AS c, INTERVAL '1 day' / 3 AS d, 2 * INTERVAL '1 hour 30 minutes' AS e, INTERVAL '1 month' - INTERVAL '1 day' AS f, INTERVAL '1 month' / 0.5 AS g` is executed
- **THEN** the row is `('1 day 01:00:00', '-1 month -1 day', '1 month 15 days', '08:00:00', '03:00:00', '1 month -1 day', '2 months')`

#### Scenario: Quoted literals are intervals
- **WHEN** `SELECT TIMESTAMP '2024-01-01 10:00' + '1 day' AS a, DATE '2024-01-01' - '1 hour' AS b, TIME '10:00' + '30 minutes' AS c, INTERVAL '1 day' + '1 hour' AS d` is executed
- **THEN** the row is `('2024-01-02 10:00:00', '2023-12-31 23:00:00', '10:30:00', '1 day 01:00:00')`

#### Scenario: NULL operands
- **WHEN** `SELECT DATE '2024-01-01' + CAST(NULL AS INTEGER) AS a, CAST(NULL AS DATE) - DATE '2024-01-01' AS b, INTERVAL '1 day' * NULL AS c, CAST(NULL AS TIMESTAMP) + INTERVAL '1 day' AS d` is executed
- **THEN** the row is `(NULL, NULL, NULL, NULL)`

#### Scenario: Results out of range
- **WHEN** `SELECT DATE '9999-12-31' + 1`, `SELECT TIMESTAMP '0001-01-01 00:00' - INTERVAL '1 second'`, `SELECT DATE '2024-01-01' + 2147483647`, `SELECT DATE '9999-12-01' + INTERVAL '1 month'`, `SELECT INTERVAL '2147483647 months' + INTERVAL '1 month'` and `SELECT INTERVAL '1 day' / 0` are executed
- **THEN** the first four fail with category `execution` and a message containing `out of range`, the fifth with category `execution` and a message containing `overflow`, and the last with category `execution` and a message containing `division by zero` (case-insensitive)

#### Scenario: Operators that do not exist
- **WHEN** `SELECT DATE '2024-01-01' + DATE '2024-01-02'`, `SELECT DATE '2024-01-01' + 1.5`, `SELECT TIME '10:00' * 2` and `SELECT INTERVAL '1 day' - DATE '2024-01-01'` are executed
- **THEN** each fails with category `type`, with messages containing `+` and `DATE`; `DATE` and `DECIMAL(2,1)`; `*` and `TIME`; and `-`, `INTERVAL` and `DATE` respectively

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

### Requirement: Binary strings
`BYTEA` SHALL hold a string of bytes (any length, any byte values),
written `BYTEA` or with the aliases `BLOB`, `VARBINARY` and `BINARY` (as
in DuckDB 2.0.1, tested); `BINARY(n)` and `VARBINARY(n)` with a length
SHALL fail with category `binding` and a message containing the name.
`BYTEA` is a type family of its own: it SHALL NOT combine with `VARCHAR`
or any other typed value without a cast (category `type`, a message
containing both type names and the hint `CAST`), while a quoted literal or
`NULL` next to a `BYTEA` takes the type `BYTEA` (see the
`query-execution` spec, "Literals adapt to their context"). `BYTEA`
values SHALL compare byte by byte as unsigned numbers, a value that is a
prefix of another ordering first (`X''` < `X'00'` < `X'0001'` < `X'80'`
< `X'FF'`), as in PostgreSQL 18 and DuckDB 2.0.1 (tested), with the usual
NULL rules; so they work in comparisons, `IN`, `BETWEEN`, `ORDER BY`,
`GROUP BY`, `DISTINCT`, join keys, `CASE`, `coalesce`, `nullif`, `count`,
`min` and `max`. `b1 || b2` SHALL concatenate two `BYTEA` values into a
`BYTEA`, and `length(b)` SHALL return the number of bytes as `BIGINT`
(PostgreSQL's `length(bytea)`); both return NULL for a NULL operand.

#### Scenario: Binary type names
- **WHEN** `SELECT typeof(CAST('a' AS BYTEA)), typeof(CAST('a' AS BLOB)), typeof(CAST('a' AS VARBINARY)), typeof('a'::binary)` is executed, and then `SELECT CAST('a' AS BINARY(4))`
- **THEN** the row is `('BYTEA', 'BYTEA', 'BYTEA', 'BYTEA')`, and the second fails with category `binding` and a message containing `BINARY`

#### Scenario: Unsigned byte order
- **WHEN** `SELECT b FROM (VALUES (X'FF'), (X'00'), (X''), (X'0001'), (NULL), (X'80')) AS t(b) ORDER BY b` is executed
- **THEN** the rows are `('\x')`, `('\x00')`, `('\x0001')`, `('\x80')`, `('\xff')`, `(NULL)` in that order

#### Scenario: Grouping, joining and aggregating binary values
- **WHEN** `SELECT b, count(*) AS c FROM (VALUES (X'01'), ('\x01'), (X'02')) AS t(b) GROUP BY b ORDER BY b`, `SELECT k FROM (VALUES (X'01', 1), (X'02', 2)) AS a(b, k) JOIN (VALUES (X'02')) AS c(b) USING (b)` and `SELECT min(b) AS lo, max(b) AS hi, count(b) AS n FROM (VALUES (X'80'), (X'7F'), (NULL)) AS t(b)` are executed
- **THEN** they return `('\x01', 2)`, `('\x02', 1)` in that order; `(2)`; and `('\x7f', '\x80', 2)`

#### Scenario: Concatenation and length
- **WHEN** `SELECT X'01' || X'02' AS a, X'01' || '\x02' AS b, length(X'0102') AS c, length(X'') AS d, X'01' || NULL AS e, 'id: ' || X'AB' AS f` is executed
- **THEN** the row is `('\x0102', '\x0102', 2, 0, NULL, '\x69643a20ab')`: the literal `'id: '` next to a `BYTEA` is a `BYTEA` of its bytes

#### Scenario: Binary values and text do not mix
- **WHEN** `SELECT b = s FROM (VALUES (X'61', 'a')) AS t(b, s)`, `SELECT X'01' = 1` and `SELECT upper(X'01')` are executed
- **THEN** the first fails with category `type` and a message containing `BYTEA`, `VARCHAR` and `CAST`; the second with category `type` and a message containing `BYTEA` and `BIGINT`; the third with category `type`

### Requirement: Binary string text
A `BYTEA` value's text SHALL be PostgreSQL's hex format (decided
2026-12-04; PostgreSQL 18's default `bytea_output = hex`, tested): `\x`
followed by two lower-case hexadecimal digits per byte (`\xab0161`; the
empty value is `\x`). Text SHALL convert to `BYTEA` (in `CAST`, `::` and
for a quoted literal next to a `BYTEA`) as follows: text that starts with
`\x` is hexadecimal, two digits per byte in either case, with nothing else
after the `\x`; any other text is its UTF-8 bytes, taken as written
(surrounding whitespace and backslashes included). Text that starts with
`\x` but has an odd number of digits or a character that is not a
hexadecimal digit SHALL fail with category `type` and a message
containing the text. **Deviation**: PostgreSQL reads non-hex text in its
escape input format, where a backslash starts an octal escape; DuckDB
2.0.1 reads `\xAB` escapes anywhere and refuses non-ASCII characters
(both tested). Rejected for the output: DuckDB's form (`\xAB\x01a`,
printable ASCII as itself) and PostgreSQL's older escape output format
(`\253\001a`).

#### Scenario: BYTEA as text
- **WHEN** `SELECT CAST(X'AB0161' AS VARCHAR) AS a, CAST(X'' AS VARCHAR) AS b, 'v=' || CAST(X'0F' AS VARCHAR) AS c` is executed
- **THEN** the row is `('\xab0161', '\x', 'v=\x0f')`

#### Scenario: Text to BYTEA
- **WHEN** `SELECT CAST('\xAB01' AS BYTEA) AS a, CAST('\x' AS BYTEA) AS b, CAST('abc' AS BYTEA) AS c, CAST('é' AS BYTEA) AS d, CAST(' \xab' AS BYTEA) AS e, CAST(CAST(NULL AS VARCHAR) AS BYTEA) AS f` is executed
- **THEN** the row is `('\xab01', '\x', '\x616263', '\xc3a9', '\x205c786162', NULL)`

#### Scenario: Invalid hexadecimal text
- **WHEN** `SELECT CAST('\xabc' AS BYTEA)` and `SELECT X'01' = '\xzz'` are executed
- **THEN** each fails with category `type`, with messages containing `\xabc` and `\xzz` respectively

### Requirement: List values
A list type `T[]` SHALL hold, per row, NULL or a list of zero or more
elements of type `T`, each of which may be NULL; `T` may itself be a list
type. Lists come from Parquet files (see the `parquet-reader` spec,
"Parquet list columns"), list literals and functions (see "List
literals"), casts, list columns of tables and `array_agg`. List values
SHALL be selected (also through `*`), carried through filters, joins,
sorts, `LIMIT`, CTEs, derived tables, subqueries (scalar subqueries
included), `LATERAL`, and the window functions; `IS [NOT] NULL`,
`typeof`, `count(l)`, `CASE`, `coalesce`, casts (see "List type names
and casts"), comparisons and keys (see "List comparison and ordering")
SHALL accept them. Arithmetic on lists and `||` with a list operand SHALL
fail with category `type` and a message containing the list type's name;
`||` of lists comes with step 11.3.

Fixture for this requirement and "List text" (in `testdata/`, Snappy):
`lists.parquet`, columns `n INT64 REQUIRED`; `i` list of `INT32`, `s`
list of `STRING`, `nn` list of lists of `INT64`, `d` list of `DATE`, `bb`
list of `BYTE_ARRAY` (no annotation), each list and element `OPTIONAL`;
and `r` list of `INT32`, list and elements `REQUIRED`; rows (`n`, `i`,
`s`, `nn`, `d`, `bb`, `r`):
`(1, [1, 2, 3], ['a', 'b c'], [[1], [2, 3]], [2024-01-15, 2024-02-29], [0xab, empty], [1])`,
`(2, [], [], [], [], [], [])`,
`(3, NULL, NULL, NULL, NULL, NULL, [2, 3])`,
`(4, [NULL, -5], [NULL, "it's", ''], [NULL, [], [NULL]], [NULL], [NULL], [4])`.

#### Scenario: Lists through filters and sorts
- **WHEN** `SELECT n, i FROM 'testdata/lists.parquet' WHERE n > 1 ORDER BY n DESC` is executed
- **THEN** the rows are `(4, '[NULL, -5]')`, `(3, NULL)`, `(2, '[]')` in that order

#### Scenario: Lists through joins and CTEs
- **WHEN** `WITH t AS MATERIALIZED (SELECT n, s FROM 'testdata/lists.parquet') SELECT a.n, b.s FROM t AS a JOIN t AS b ON a.n = b.n + 1 ORDER BY a.n` is executed
- **THEN** the rows are `(2, '[''a'', ''b c'']')`, `(3, '[]')`, `(4, NULL)` in that order, i.e. the texts `['a', 'b c']`, `[]` and NULL

#### Scenario: Lists through windows and subqueries
- **WHEN** `SELECT n, lag(nn) OVER (ORDER BY n) AS p FROM 'testdata/lists.parquet' ORDER BY n` and `SELECT (SELECT r FROM 'testdata/lists.parquet' WHERE n = 3) AS r` are executed
- **THEN** the first returns `(1, NULL)`, `(2, '[[1], [2, 3]]')`, `(3, '[]')`, `(4, NULL)` in that order, and the second `('[2, 3]')`

#### Scenario: NULL lists, counting and conditionals
- **WHEN** `SELECT count(i) AS c, count(*) AS a, sum(CASE WHEN i IS NULL THEN 1 ELSE 0 END) AS z FROM 'testdata/lists.parquet'` and `SELECT n, coalesce(i, r) AS l FROM 'testdata/lists.parquet' ORDER BY n` are executed
- **THEN** the first returns `(3, 4, 1)`, and the second `(1, '[1, 2, 3]')`, `(2, '[]')`, `(3, '[2, 3]')`, `(4, '[NULL, -5]')` in that order

#### Scenario: Refused list operations
- **WHEN** each of `SELECT i || 'x' FROM 'testdata/lists.parquet'`, `SELECT i + 1 FROM 'testdata/lists.parquet'` and `SELECT CAST(i AS INTEGER) FROM 'testdata/lists.parquet'` is executed
- **THEN** each fails with category `type` and a message containing `INTEGER[]`

#### Scenario: List types combine only with list types
- **WHEN** `SELECT coalesce(i, n) FROM 'testdata/lists.parquet'` and `SELECT coalesce(i, nn) FROM 'testdata/lists.parquet'` are executed
- **THEN** both fail with category `type`; the first message contains `INTEGER[]` and `BIGINT`, the second `INTEGER[]` and `BIGINT[][]`

### Requirement: List text
The text of a list value SHALL be its SQL literal form (decided
2026-12-04), in `CAST(l AS VARCHAR)` and in every interface's text
output: `[`, the elements separated by `, `, `]`; the empty list is
`[]`; a NULL element is `NULL`; a number or boolean element is its value
text; a nested list is its list text; any other element (`VARCHAR`,
`BYTEA`, dates, times, intervals) is its value text as a quoted SQL
string, with `'` doubled (`['a', 'it''s']`, `['\xab']`,
`['2024-01-15']`). So output reads back as a list literal of step 11, and
the string `'NULL'` never looks like NULL. ClickHouse quotes strings in
arrays the same way (from documentation). Rejected: DuckDB 2.0.1's
`[a, b c, NULL, 'it\'s']`, quoting only where needed, and PostgreSQL's
`{a,"b c",NULL,it's}` (both tested).

#### Scenario: Lists as text
- **WHEN** `SELECT CAST(i AS VARCHAR) AS i, CAST(s AS VARCHAR) AS s, CAST(nn AS VARCHAR) AS nn, CAST(d AS VARCHAR) AS d, CAST(bb AS VARCHAR) AS bb FROM 'testdata/lists.parquet' WHERE n = 1 OR n = 4 ORDER BY n` is executed
- **THEN** the rows are `('[1, 2, 3]', '[''a'', ''b c'']', '[[1], [2, 3]]', '[''2024-01-15'', ''2024-02-29'']', '[''\xab'', ''\x'']')` and `('[NULL, -5]', '[NULL, ''it''''s'', '''']', '[NULL, [], [NULL]]', '[NULL]', '[NULL]')` in that order, i.e. the texts `[1, 2, 3]`, `['a', 'b c']`, `[[1], [2, 3]]`, `['2024-01-15', '2024-02-29']`, `['\xab', '\x']` and `[NULL, -5]`, `[NULL, 'it''s', '']`, `[NULL, [], [NULL]]`, `[NULL]`, `[NULL]`

#### Scenario: Empty and NULL lists as text
- **WHEN** `SELECT CAST(i AS VARCHAR) AS a, typeof(CAST(i AS VARCHAR)) AS t FROM 'testdata/lists.parquet' WHERE n = 2 OR n = 3 ORDER BY n` is executed
- **THEN** the rows are `('[]', 'VARCHAR')` and `(NULL, 'VARCHAR')` in that order

### Requirement: UUID type
`UUID` SHALL hold a 128-bit universally unique identifier (any 16 bytes;
the version and variant bits are not checked), written `UUID` in `CAST`
and `::`, as in PostgreSQL 18 and DuckDB 2.0.1 (tested) and ClickHouse
(from documentation). `UUID` is a type family of its own: it SHALL NOT
combine with `VARCHAR`, `BYTEA` or any other typed value without a cast
(category `type`, a message containing both type names and the hint
`CAST`), as in PostgreSQL 18 (tested; DuckDB 2.0.1 compares a `UUID` with
a typed `VARCHAR`), while a quoted literal or `NULL` next to a `UUID` takes
the type `UUID` (see the `query-execution` spec, "Literals adapt to their
context"). `UUID` values SHALL compare as their 16 bytes, byte by byte as
unsigned numbers, which is the order of their text, as in PostgreSQL 18
and DuckDB 2.0.1 (tested), with the usual NULL rules; so they work in
comparisons, `IN`, `BETWEEN`, `ORDER BY`, `GROUP BY`, `DISTINCT`, join
keys, `CASE`, `coalesce`, `nullif`, `count` (also `count(DISTINCT ...)`),
`min` and `max` (`min` and `max` as in DuckDB 2.0.1; PostgreSQL 18 has
none for `uuid`, both tested). Casts: `VARCHAR` to `UUID` reads "UUID
text"; `UUID` to `VARCHAR` gives the value text; casts between `UUID` and
any other type (`BYTEA` included, as in PostgreSQL 18, tested) SHALL fail
with category `type` and a message containing both type names. `||` with
a `VARCHAR` operand uses the value text (see the `query-execution` spec,
"Literals adapt to their context"). Arithmetic and other functions on
`UUID` values fail with category `type`.

#### Scenario: Comparing and sorting UUIDs
- **WHEN** `SELECT u FROM (VALUES (CAST('ffffffff-ffff-ffff-ffff-ffffffffffff' AS UUID)), ('80000000-0000-0000-0000-000000000000'), (NULL), ('7fffffff-ffff-ffff-ffff-ffffffffffff'), ('00000000-0000-0000-0000-000000000000')) AS t(u) ORDER BY u` is executed
- **THEN** the rows are `('00000000-0000-0000-0000-000000000000')`, `('7fffffff-ffff-ffff-ffff-ffffffffffff')`, `('80000000-0000-0000-0000-000000000000')`, `('ffffffff-ffff-ffff-ffff-ffffffffffff')`, `(NULL)` in that order

#### Scenario: Literals adapt to UUID
- **WHEN** `SELECT u = 'A0EEBC99-9C0B-4EF8-BB6D-6BB9BD380A11' AS a, u < 'b0000000-0000-0000-0000-000000000000' AS b, u IN ('a0eebc999c0b4ef8bb6d6bb9bd380a11', NULL) AS c, u = NULL AS d, coalesce(NULL, u) AS e FROM (VALUES (CAST('a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11' AS UUID))) AS t(u)` is executed
- **THEN** the row is `(true, true, true, NULL, 'a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11')`

#### Scenario: Grouping, joining and aggregating UUIDs
- **WHEN** `SELECT u, count(*) AS c FROM (VALUES (CAST('a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11' AS UUID)), ('A0EEBC99-9C0B-4EF8-BB6D-6BB9BD380A11'), ('00000000-0000-0000-0000-000000000001')) AS t(u) GROUP BY u ORDER BY u`, `SELECT k FROM (VALUES (CAST('00000000-0000-0000-0000-000000000001' AS UUID), 1), ('00000000-0000-0000-0000-000000000002', 2)) AS a(u, k) JOIN (VALUES (CAST('00000000-0000-0000-0000-000000000002' AS UUID))) AS b(u) USING (u)` and `SELECT min(u) AS lo, max(u) AS hi, count(u) AS n, count(DISTINCT u) AS d FROM 'testdata/uuid.parquet'` are executed
- **THEN** they return `('00000000-0000-0000-0000-000000000001', 1)`, `('a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11', 2)` in that order; `(2)`; and `('00000000-0000-0000-0000-000000000000', 'ffffffff-ffff-ffff-ffff-ffffffffffff', 4, 3)`

#### Scenario: UUID casts
- **WHEN** `SELECT CAST(CAST('A0EEBC99-9C0B-4EF8-BB6D-6BB9BD380A11' AS UUID) AS VARCHAR) AS a, CAST(CAST(NULL AS VARCHAR) AS UUID) AS b, 'id: ' || CAST('a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11' AS UUID) AS c` is executed, and then `SELECT CAST(1 AS UUID)`, `SELECT CAST(CAST('a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11' AS UUID) AS BYTEA)` and `SELECT CAST(X'00' AS UUID)`
- **THEN** the row is `('a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11', NULL, 'id: a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11')`; the next three fail with category `type` and messages containing `BIGINT` and `UUID`, `UUID` and `BYTEA`, and `BYTEA` and `UUID`

#### Scenario: UUIDs and other types do not mix
- **WHEN** `SELECT u = s FROM (VALUES (CAST('a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11' AS UUID), 'a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11')) AS t(u, s)`, `SELECT CAST('a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11' AS UUID) = 1`, `SELECT CAST('a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11' AS UUID) + 1` and `SELECT upper(CAST('a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11' AS UUID))` are executed
- **THEN** the first fails with category `type` and a message containing `UUID`, `VARCHAR` and `CAST`; the second with category `type` and a message containing `UUID` and `BIGINT`; the third and fourth with category `type`

### Requirement: UUID text
A `UUID` value's text SHALL be its 32 hexadecimal digits in lower case,
grouped 8-4-4-4-12 by hyphens (`a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11`), as
PostgreSQL 18 and DuckDB 2.0.1 write it (tested). Text SHALL convert to
`UUID` (in `CAST`, `::` and for a quoted literal next to a `UUID`) when it
is 32 hexadecimal digits in either case, optionally with a hyphen after
any group of four digits except the last and optionally enclosed in
braces (`{...}`), as PostgreSQL 18 accepts (tested; DuckDB 2.0.1 accepts
these too, and also hyphens anywhere else, as in `'-a0eebc99...'`, tested).
Anything else, including surrounding whitespace (refused by both, tested),
SHALL fail with category
`type` and a message containing the text and `UUID`. **Deviation**: casts
from `VARCHAR` to the other types ignore surrounding whitespace (see the
`query-execution` spec, "Casts"); for `UUID` it is refused, as in
PostgreSQL and DuckDB.

#### Scenario: Accepted spellings
- **WHEN** `SELECT CAST('A0EEBC99-9C0B-4EF8-BB6D-6BB9BD380A11' AS UUID) AS a, CAST('{a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11}' AS UUID) AS b, CAST('a0eebc999c0b4ef8bb6d6bb9bd380a11' AS UUID) AS c, CAST('a0ee-bc99-9c0b-4ef8-bb6d-6bb9-bd38-0a11' AS UUID) AS d` is executed
- **THEN** the row is `('a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11', 'a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11', 'a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11', 'a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11')`

#### Scenario: Invalid UUID text
- **WHEN** `SELECT CAST(' a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11' AS UUID)`, `SELECT CAST('a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a1' AS UUID)`, `SELECT CAST('a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11-' AS UUID)`, `SELECT CAST('{a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11' AS UUID)`, `SELECT CAST('g0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11' AS UUID)`, `SELECT CAST('a0eeb-c99-9c0b-4ef8-bb6d-6bb9bd380a11' AS UUID)` and `SELECT u = 'zz' FROM 'testdata/uuid.parquet'` are executed
- **THEN** each fails with category `type` and a message containing `UUID`, the first six also containing their text and the last `zz`

### Requirement: List literals
The system SHALL build list values from `[e1, e2, ...]`, `ARRAY[e1, e2,
...]`, `list_value(e1, e2, ...)` and `make_array(e1, e2, ...)`, all with
the same meaning: a list of the values of the expressions, in order,
evaluated per row. The element type SHALL be the common type of the
elements as for the columns of `VALUES` (a quoted literal adapts to the
other elements; elements that are all quoted literals give `VARCHAR`);
elements without a common type SHALL fail with category `type` and a
message containing both types. `[]`, `ARRAY[]`, `list_value()` and lists
of only NULLs SHALL have the type `NULL[]`, which combines with every
list type (`NULL[]` with `T[]` is `T[]`). Two list types SHALL combine to
the list of their element types' common type (`INTEGER[]` and
`BIGINT[]` give `BIGINT[]`), recursively; a list type and a type that is
no list SHALL NOT combine. `array` SHALL stay usable as a name; it starts
a literal only right before `[`.

#### Scenario: Literal forms
- **WHEN** `SELECT [1, 2, 3] AS a, ARRAY[1, 2] AS b, list_value('x', NULL) AS c, make_array(1.5, 2) AS d, [[1], [], NULL] AS e, typeof([1, 2]) AS t, typeof(['a', 'b']) AS u, typeof([[1.5]]) AS v` is executed
- **THEN** the row is `('[1, 2, 3]', '[1, 2]', '[''x'', NULL]', '[1.5, 2.0]', '[[1], [], NULL]', 'BIGINT[]', 'VARCHAR[]', 'DECIMAL(2,1)[][]')`

#### Scenario: Empty lists and NULL elements
- **WHEN** `SELECT typeof([]) AS a, typeof([NULL]) AS b, [] AS c, typeof(coalesce(NULL, [], [1])) AS d, typeof([[], [1]]) AS e` is executed
- **THEN** the row is `('NULL[]', 'NULL[]', '[]', 'BIGINT[]', 'BIGINT[][]')`

#### Scenario: Elements from columns
- **WHEN** `SELECT n, [n, n * 10] AS l, [s, ['z']] AS m FROM 'testdata/lists.parquet' WHERE n < 3 ORDER BY n` is executed
- **THEN** the rows are `(1, '[1, 10]', '[[''a'', ''b c''], [''z'']]')` and `(2, '[2, 20]', '[[], [''z'']]')` in that order

#### Scenario: Elements of different types
- **WHEN** `SELECT [1, 2.5] AS a, typeof([1, 2.5]) AS t` and `SELECT [1, '2'] AS b` are executed
- **THEN** the first returns `('[1.0, 2.5]', 'DECIMAL(20,1)[]')` and the second `('[1, 2]')`

#### Scenario: Elements without a common type
- **WHEN** `SELECT [1, DATE '2024-01-01']` and `SELECT [1, 'a']` are executed
- **THEN** both fail with category `type`; the first message contains `BIGINT` and `DATE`, the second `a`

#### Scenario: array stays a name
- **WHEN** `SELECT array FROM (VALUES (7)) AS t(array)` is executed
- **THEN** the result is the single row `(7)`

### Requirement: List type names and casts
A type name followed by one or more `[]` SHALL name a list type (`INTEGER[]`,
`VARCHAR[][]`) wherever a type name is accepted (`CAST`, `::`, column
types of `CREATE TABLE`). `CAST` SHALL convert: a list to another list
type when its element type converts, element by element (recursively),
failing as the element conversion fails (category `type`); `VARCHAR` text to a list type;
a list to `VARCHAR` (see "List text"); NULL to any list type. Other
conversions to or from list types SHALL fail with category `type`.

List text SHALL be read as written by "List text": `[`, elements separated
by `,`, `]`, blanks around elements ignored; an element is `NULL` in any
case (unquoted), a quoted SQL string with `''` for a quote, a nested list
`[...]`, or unquoted text up to the next `,` or `]`, trimmed. Each
element's text SHALL be converted from `VARCHAR` to the element type.
Text that is not of this form, or an element that does not convert,
SHALL fail with category `type` and a message containing the list type or
the element, as failed casts of other types do; a quoted literal
(`CAST('[1, 2' AS INTEGER[])`, or a quoted literal where a list is
expected, as in a comparison with a list or a list column of `INSERT`) is
checked when the statement is bound, text from data when it is
converted.

#### Scenario: Casts between list types
- **WHEN** `SELECT CAST([1, 2] AS DOUBLE[]) AS a, typeof([1, 2]::INTEGER[]) AS b, CAST([['1'], NULL] AS INTEGER[][]) AS c, CAST(NULL AS VARCHAR[]) IS NULL AS d, CAST(i AS BIGINT[]) AS e FROM 'testdata/lists.parquet' WHERE n = 4` is executed
- **THEN** the row is `('[1.0, 2.0]', 'INTEGER[]', '[[1], NULL]', true, '[NULL, -5]')`

#### Scenario: Element conversion fails
- **WHEN** `SELECT CAST(['1', 'x'] AS INTEGER[])` and `SELECT CAST([300] AS TINYINT[])` are executed
- **THEN** both fail with category `type`; the first message contains `x`

#### Scenario: Text to lists
- **WHEN** `SELECT CAST('[1, NULL, -3]' AS INTEGER[]) AS a, CAST('[''it''''s'', null, b c , '''']' AS VARCHAR[]) AS b, CAST('[[1], [], NULL]' AS BIGINT[][]) AS c, CAST(' [ ] ' AS DATE[]) AS d, CAST('[2024-01-15]' AS DATE[]) AS e` is executed
- **THEN** the row is `('[1, NULL, -3]', '[''it''''s'', NULL, ''b c'', '''']', '[[1], [], NULL]', '[]', '[''2024-01-15'']')`

#### Scenario: Malformed list text
- **WHEN** `SELECT CAST('[1, 2' AS INTEGER[])`, `SELECT CAST('1, 2' AS INTEGER[])`, `SELECT CAST('[1, x]' AS INTEGER[])` and `SELECT n FROM 'testdata/lists.parquet' WHERE r = '[2, 3'` are executed
- **THEN** each fails with category `type` and a message containing `INTEGER[]` or the element `x`

#### Scenario: Malformed list text from data
- **WHEN** `SELECT CAST(x AS INTEGER[]) FROM (VALUES ('[1]'), ('[1, 2')) AS t(x)` is executed
- **THEN** an error with category `type` is returned and its message contains `INTEGER[]`

#### Scenario: Round trip through text
- **WHEN** `SELECT CAST(CAST(s AS VARCHAR) AS VARCHAR[]) = s AS same FROM 'testdata/lists.parquet' WHERE n = 4` is executed
- **THEN** the result is the single row `(true)`

#### Scenario: Conversions that do not exist
- **WHEN** `SELECT CAST([1] AS INTEGER)`, `SELECT CAST(1 AS INTEGER[])` and `SELECT CAST([DATE '2024-01-01'] AS INTEGER[])` are executed
- **THEN** each fails with category `type` and a message containing `[]`

### Requirement: List element access
`l[i]` SHALL be the `i`-th element of the list `l` (1-based); a negative
`i` SHALL count from the end (`-1` is the last element); `0`, a position
beyond either end, a NULL position and a NULL list SHALL give NULL. The
result type SHALL be the element type; `i` SHALL be an integer (else
category `type`). `l[a:b]` SHALL be the list of the elements from
position `a` to position `b`, both included, with the same numbering;
`l[a:]` and `l[:b]` SHALL leave out a bound (the start or end of the
list); bounds beyond the list SHALL be clipped; `a` after `b` SHALL give
`[]`; a NULL bound or a NULL list SHALL give NULL. A subscript SHALL apply
to any operand (`l[1][2]`, `(expr)[1]`, `f(x)[2]`) and bind tighter than
`::`. A subscript of a value that is not a list SHALL fail with category
`type` and a message containing its type. This follows DuckDB (tested);
PostgreSQL reads negative positions as array bounds (from documentation).

#### Scenario: Elements by position
- **WHEN** `SELECT [10, 20, 30][1] AS a, [10, 20, 30][-1] AS b, [10, 20, 30][0] AS c, [10, 20, 30][4] AS d, [10, 20, 30][-4] AS e, [10, 20, 30][NULL] AS f, CAST(NULL AS INTEGER[])[1] AS g, [[1, 2], [3]][1][2] AS h, typeof([[1, 2]][1]) AS t` is executed
- **THEN** the row is `(10, 30, NULL, NULL, NULL, NULL, NULL, 2, 'BIGINT[]')`

#### Scenario: Elements of columns
- **WHEN** `SELECT n, i[2] AS a, s[2] AS b, nn[-1] AS c FROM 'testdata/lists.parquet' ORDER BY n` is executed
- **THEN** the rows are `(1, 2, 'b c', '[2, 3]')`, `(2, NULL, NULL, NULL)`, `(3, NULL, NULL, NULL)`, `(4, -5, 'it''s', '[NULL]')` in that order

#### Scenario: Slices
- **WHEN** `SELECT [1, 2, 3, 4][2:3] AS a, [1, 2, 3, 4][2:] AS b, [1, 2, 3, 4][:2] AS c, [1, 2, 3, 4][-2:] AS d, [1, 2, 3, 4][0:10] AS e, [1, 2, 3, 4][3:2] AS f, [1, 2, 3, 4][NULL:2] AS g, ([1, 2, 3])[2:2] AS h` is executed
- **THEN** the row is `('[2, 3]', '[2, 3, 4]', '[1, 2]', '[3, 4]', '[1, 2, 3, 4]', '[]', NULL, '[2]')`

#### Scenario: Subscripts of other values
- **WHEN** `SELECT 'abc'[1]` and `SELECT [1, 2]['a']` are executed
- **THEN** both fail with category `type`; the first message contains `VARCHAR`

### Requirement: List comparison and ordering
Lists of types with a common type SHALL compare (`=`, `<>`, `<`, `<=`,
`>`, `>=`, `IN`, `BETWEEN`, `nullif`, `greatest`, `least`) element by
element: the first unequal pair of elements decides; a list that is a
prefix of the other comes first; NULL elements SHALL be equal to each
other and greater than every value. A comparison with a NULL list SHALL be
NULL. The same order SHALL hold for `ORDER BY` (with `DESC`, `NULLS
FIRST`/`LAST` applying to NULL lists), and the same equality for `GROUP
BY`, `DISTINCT`, `DISTINCT ON`, `UNION`, `INTERSECT`, `EXCEPT`, join
keys, `PARTITION BY` and a window's `ORDER BY`, `count(DISTINCT l)` and
correlated subqueries that reference a list. `min(l)` and `max(l)` SHALL
give the least and greatest list of a group in this order (NULL lists
ignored). PostgreSQL arrays and DuckDB lists order the same way.

#### Scenario: Comparing lists
- **WHEN** `SELECT [1, 2] = [1, 2] AS a, [1, 2] < [1, 3] AS b, [1, 2] < [1, 2, 0] AS c, [1, NULL] = [1, NULL] AS d, [1, 2] < [1, NULL] AS e, [] < [NULL] AS f, [1, 2] = [1.0, 2.0] AS g, [1, 2] IN ([3], [1, 2]) AS h, [2] BETWEEN [1] AND [3] AS i, CAST(NULL AS INTEGER[]) = [1] AS j, greatest([1, 2], [1, 3]) AS k` is executed
- **THEN** the row is `(true, true, true, true, true, true, true, true, true, NULL, '[1, 3]')`

#### Scenario: Ordering lists
- **WHEN** `SELECT l FROM (VALUES ([1, NULL]), ([1, 2]), ([1]), ([]), (NULL), ([0, 5])) AS t(l) ORDER BY l` and the same with `ORDER BY l DESC NULLS LAST` are executed
- **THEN** the first returns `[]`, `[0, 5]`, `[1]`, `[1, 2]`, `[1, NULL]`, NULL in that order, and the second `[1, NULL]`, `[1, 2]`, `[1]`, `[0, 5]`, `[]`, NULL

#### Scenario: Grouping and distinct lists
- **WHEN** `SELECT l, count(*) AS c FROM (VALUES ([1, NULL]), ([1, NULL]), ([1]), (NULL), (NULL)) AS t(l) GROUP BY l ORDER BY l` and `SELECT count(DISTINCT l) AS d FROM (VALUES ([1]), ([1]), ([2]), (NULL)) AS t(l)` are executed
- **THEN** the first returns `('[1]', 1)`, `('[1, NULL]', 2)`, `(NULL, 2)` in that order, and the second `(2)`

#### Scenario: Lists as keys of joins, set operations and windows
- **WHEN** `SELECT a.n, b.n FROM 'testdata/lists.parquet' AS a JOIN 'testdata/lists.parquet' AS b ON a.d = b.d ORDER BY a.n`, `SELECT r FROM 'testdata/lists.parquet' INTERSECT SELECT [2, 3] ORDER BY 1`, `SELECT DISTINCT s FROM 'testdata/lists.parquet' ORDER BY s` and `SELECT n, row_number() OVER (PARTITION BY i = [] ORDER BY s DESC) AS r FROM 'testdata/lists.parquet' ORDER BY n` are executed
- **THEN** the first returns `(1, 1)`, `(2, 2)`, `(4, 4)` in that order, the second `('[2, 3]')`, the third `[]`, `['a', 'b c']`, `[NULL, 'it''s', '']`, NULL in that order, and the fourth `(1, 2)`, `(2, 1)`, `(3, 1)`, `(4, 1)`

#### Scenario: Minimum and maximum of lists
- **WHEN** `SELECT min(i) AS a, max(i) AS b, min(nn) AS c, max(s) AS d FROM 'testdata/lists.parquet'` is executed
- **THEN** the row is `('[]', '[NULL, -5]', '[]', '[NULL, ''it''''s'', '''']')`

#### Scenario: Lists in correlated subqueries
- **WHEN** `SELECT n, (SELECT count(*) FROM 'testdata/lists.parquet' AS b WHERE b.r >= a.r) AS c FROM 'testdata/lists.parquet' AS a ORDER BY n` is executed
- **THEN** the rows are `(1, 3)`, `(2, 4)`, `(3, 2)`, `(4, 1)` in that order

### Requirement: Struct values
A struct type `STRUCT(f1 T1, f2 T2, ...)` SHALL hold, per row, NULL or a
value with one value (possibly NULL) for each of its fields, in their
declared order; field types may be any type, lists and structs included.
A struct type SHALL have at least one field, and field names SHALL be
unique, compared ASCII case-insensitively (their spelling is kept).
Structs come from Parquet files (see the `parquet-reader` spec, "Parquet
struct columns"), struct literals (see "Struct literals"), casts, struct
columns of tables, and list elements. Struct values SHALL be selected
(also through `*`), carried through filters, joins, sorts, `LIMIT`,
CTEs, derived tables, subqueries, `LATERAL`, the window functions,
`array_agg`, lists and tables (written by `INSERT`, kept in a data
directory and its checkpoints); `IS [NOT] NULL` (true only for a NULL
struct, not for one whose fields are all NULL, as in DuckDB; PostgreSQL
tests every field), `typeof`, `count(s)`, `CASE`, `coalesce`, casts and
comparisons SHALL accept them. Arithmetic on structs, `||` with a struct
operand and string functions of structs SHALL fail with category `type`
and a message containing the struct type's name. `COPY ... TO` a
Parquet file SHALL fail with category `type` for a struct column, as for
a list column; CSV writes its text (see "Struct text"), JSON an object
of its fields.

The name of a struct type SHALL be `STRUCT(` followed by the fields as
`name TYPE` separated by `, ` and `)`; a field name that is not a plain
lower-case name (letters, digits, `_`, not starting with a digit) is
written in double quotes with `"` doubled: `STRUCT(a INTEGER, "x y"
VARCHAR)`.

#### Scenario: Structs through queries
- **WHEN** `SELECT n, p FROM 'testdata/structs.parquet' WHERE n > 1 ORDER BY n DESC` and `WITH t AS MATERIALIZED (SELECT n, q FROM 'testdata/structs.parquet') SELECT a.n, b.q FROM t AS a JOIN t AS b ON a.n = b.n + 1 ORDER BY a.n` are executed
- **THEN** the first returns `(4, '{''x'': -4, ''y'': ''it''''s''}')`, `(3, '{''x'': NULL, ''y'': NULL}')`, `(2, NULL)` in that order, and the second `(2, '{''a'': 10, ''inner'': {''d'': ''2024-01-15''}}')`, `(3, '{''a'': 20, ''inner'': NULL}')`, `(4, '{''a'': 30, ''inner'': {''d'': NULL}}')`

#### Scenario: NULL structs and NULL fields
- **WHEN** `SELECT count(p) AS c, count(*) FILTER (WHERE p IS NULL) AS z, count(*) FILTER (WHERE p.x IS NULL) AS fx FROM 'testdata/structs.parquet'` and `SELECT {'a': NULL} IS NULL AS a, CAST(NULL AS STRUCT(a INTEGER)) IS NULL AS b` are executed
- **THEN** the first returns `(3, 1, 2)` and the second `(false, true)`

#### Scenario: Structs in windows, lists and aggregates
- **WHEN** `SELECT n, lag(p) OVER (ORDER BY n) AS l FROM 'testdata/structs.parquet' WHERE n < 3 ORDER BY n`, `SELECT array_agg(p ORDER BY n) AS a FROM 'testdata/structs.parquet' WHERE n < 3` and `SELECT [{'a': 1}, NULL, {'a': 2}][3].a AS b` are executed
- **THEN** they return `(1, NULL)`, `(2, '{''x'': 1, ''y'': ''a''}')`; `('[{''x'': 1, ''y'': ''a''}, NULL]')`; and `(2)`

#### Scenario: Refused struct operations
- **WHEN** each of `SELECT p + 1 FROM 'testdata/structs.parquet'`, `SELECT p || 'x' FROM 'testdata/structs.parquet'` and `SELECT upper(p) FROM 'testdata/structs.parquet'` is executed
- **THEN** each fails with category `type` and a message containing `STRUCT(x INTEGER, y VARCHAR)`

#### Scenario: Struct type names
- **WHEN** `SELECT typeof(p) AS a, typeof(q) AS b, typeof({'x y': 1, 'A': [1]}) AS c FROM 'testdata/structs.parquet' LIMIT 1` is executed
- **THEN** the row is `('STRUCT(x INTEGER, y VARCHAR)', 'STRUCT(a BIGINT, inner STRUCT(d DATE))', 'STRUCT("x y" BIGINT, "A" BIGINT[])')`

#### Scenario: Structs in tables
- **WHEN** `CREATE TABLE t (id INTEGER, s STRUCT(a INTEGER, b VARCHAR[]))`, `INSERT INTO t VALUES (1, {'a': 1, 'b': ['x']}), (2, NULL), (3, {'b': NULL, 'a': 3})` and `SELECT id, s, s.b[1] AS b FROM t ORDER BY id` are executed
- **THEN** the rows are `(1, '{''a'': 1, ''b'': [''x'']}', 'x')`, `(2, NULL, NULL)`, `(3, '{''a'': 3, ''b'': NULL}', NULL)` in that order

#### Scenario: Structs survive a restart
- **WHEN** a table with a column `s STRUCT(a INTEGER, b STRUCT(c VARCHAR))` gets the rows `{'a': 1, 'b': {'c': 'x'}}`, `NULL` and `{'a': NULL, 'b': NULL}` in a data directory, and the database is opened again, once before and once after `CHECKPOINT`
- **THEN** `SELECT s FROM t` returns the three values unchanged both times

### Requirement: Struct literals
The system SHALL build struct values from:

- `{key: value, ...}`: each key a quoted string or a name (as written,
  quotes removed), each value an expression; the fields in the order
  written (as in DuckDB);
- `struct_pack(name := value, ...)`: the same, with names only;
- `ROW(v1, v2, ...)` (and `row(...)`): fields named `f1`, `f2`, ... as
  PostgreSQL names the fields of an anonymous record (DuckDB 2.0.1 makes
  an unnamed `TUPLE` instead, tested).

Each field's type SHALL be its value's type; a quoted literal is
`VARCHAR` and `NULL` is of type `NULL`. `{}`, `struct_pack()`, `ROW()`
and duplicate field names (compared case-insensitively) SHALL fail with
category `binding`. `row` SHALL stay usable as a name; it starts a
literal only right before `(`, and `{` starts a literal anywhere an
expression starts.

#### Scenario: Literal forms
- **WHEN** `SELECT {'a': 1, 'b': 'x'} AS s, {a: 1.5, "B": NULL} AS t, struct_pack(k := [1], m := {'n': true}) AS u, ROW(1, 'x') AS r, typeof(ROW(1, 'x')) AS tr, typeof({'a': NULL}) AS tn` is executed
- **THEN** the row is `('{''a'': 1, ''b'': ''x''}', '{''a'': 1.5, ''B'': NULL}', '{''k'': [1], ''m'': {''n'': true}}', '{''f1'': 1, ''f2'': ''x''}', 'STRUCT(f1 BIGINT, f2 VARCHAR)', 'STRUCT(a NULL)')`

#### Scenario: Fields from columns
- **WHEN** `SELECT {'n': n, 'xs': [p.x, n]} AS s FROM 'testdata/structs.parquet' WHERE n < 3 ORDER BY n` is executed
- **THEN** the rows are `('{''n'': 1, ''xs'': [1, 1]}')` and `('{''n'': 2, ''xs'': [NULL, 2]}')` in that order

#### Scenario: Malformed literals
- **WHEN** `SELECT {}`, `SELECT {'a': 1, 'A': 2}`, `SELECT struct_pack(a := 1, a := 2)` and `SELECT ROW()` are executed
- **THEN** each fails with category `binding` (or `syntax` for `{}` and `ROW()`)

#### Scenario: row as a name
- **WHEN** `SELECT row FROM (VALUES (7)) AS t(row)` is executed
- **THEN** the result is the single row `(7)`

### Requirement: Struct field access
The system SHALL return, for `s.name`, `s['name']` (a string literal) and
`struct_extract(s, 'name')`, the field `name` of the struct `s` (matched ASCII
case-insensitively, an exact spelling first), NULL when `s` is NULL; the
result type is the field's type. A name in a column reference SHALL be
resolved as a column first: `a.b.c` is the column `c` of table `b` of
schema `a` when there is one, else the field `c` of column `b` of table
`a`, else the field `c` of the field `b` of the column `a`, and so on
(the longest prefix that names a column wins, as in DuckDB). `(expr).name`
SHALL access a field of any expression. A field that does not exist SHALL
fail with category `binding` and a message containing the name and the
struct's field names; `.name` or `['name']` after a value that is not a
struct SHALL fail with category `type` (or `binding`, when the name could
also be a column that does not exist). A subscript with a non-constant
string SHALL fail with category `binding`.

#### Scenario: Field access forms
- **WHEN** `SELECT n, p.x AS a, p['y'] AS b, struct_extract(q, 'inner').d AS c, t.q.inner.d AS d, (q).A AS e FROM 'testdata/structs.parquet' AS t ORDER BY n` is executed
- **THEN** the rows are `(1, 1, 'a', '2024-01-15', '2024-01-15', 10)`, `(2, NULL, NULL, NULL, NULL, 20)`, `(3, NULL, NULL, NULL, NULL, 30)` and `(4, -4, 'it''s', '2024-02-29', '2024-02-29', 40)` in that order

#### Scenario: Columns win over fields
- **WHEN** `SELECT s.a FROM (SELECT {'a': 1} AS s, 2 AS a) AS s` is executed
- **THEN** the result is the single row `(2)`

#### Scenario: Missing fields and non-structs
- **WHEN** `SELECT p.z FROM 'testdata/structs.parquet'`, `SELECT ({'a': 1}).b`, `SELECT n['x'] FROM 'testdata/structs.parquet'` and `SELECT p[y] FROM 'testdata/structs.parquet' AS t, (VALUES ('x')) AS v(y)` are executed
- **THEN** the first fails with category `binding` and a message containing `z`, `x` and `y`; the second with category `binding` and a message containing `b`; the third with category `type`; the fourth with category `binding`

### Requirement: Struct text
The text of a struct value SHALL be `{`, its fields as `'name': value`
separated by `, `, then `}`: the name as a quoted SQL string with `'`
doubled, the value as an element in "List text" (`NULL`, numbers,
booleans, lists and structs as their text, every other value as a quoted
SQL string). So output reads back as a struct literal. This is DuckDB
2.0.1's form except that DuckDB leaves strings unquoted (tested);
PostgreSQL writes `(1,x)` (from documentation).

#### Scenario: Structs as text
- **WHEN** `SELECT CAST({'a': 1, 'b': 'it''s', 'c': [DATE '2024-01-15'], 'd': {'e': NULL}, 'x y': true} AS VARCHAR) AS t` is executed
- **THEN** the result is the text `{'a': 1, 'b': 'it''s', 'c': ['2024-01-15'], 'd': {'e': NULL}, 'x y': true}`

### Requirement: Struct type names and casts
`STRUCT(name TYPE, ...)` SHALL name a struct type wherever a type name is
accepted (`CAST`, `::`, column types of `CREATE TABLE`), with field names
as names or quoted names and any type, `[]` after it naming a list of
structs. `CAST` SHALL convert: a struct to another struct type whose
field names are the same set (compared case-insensitively), field by
field by name, into the target's order (as in DuckDB), failing as the
field conversion fails; `VARCHAR` text to a struct type; a struct to
`VARCHAR` (see "Struct text"); NULL to any struct type. Other conversions
to or from struct types SHALL fail with category `type`.

Struct text SHALL be read as "Struct text" writes it: `{`, fields `key:
value` separated by `,`, `}`, blanks ignored; a key is a quoted string or
unquoted text up to `:`; a value as an element of list text (`NULL`, a
quoted string, a list, a struct `{...}`, or unquoted text up to the next
`,` or `}`). Fields SHALL be matched by name; fields the text lacks are
NULL (as in DuckDB); a key that is no field, a repeated key, or text not
of this form SHALL fail with category `type`.

#### Scenario: Casts between struct types
- **WHEN** `SELECT CAST({'a': 1, 'b': 2} AS STRUCT(b DOUBLE, a VARCHAR)) AS s, typeof({'a': 1}::STRUCT(a INTEGER)) AS t, CAST(NULL AS STRUCT(a DATE)) IS NULL AS u` is executed
- **THEN** the row is `('{''b'': 2.0, ''a'': ''1''}', 'STRUCT(a INTEGER)', true)`

#### Scenario: Text to structs
- **WHEN** `SELECT CAST('{''a'': 1, ''b'': ''it''''s''}' AS STRUCT(a INTEGER, b VARCHAR)) AS s, CAST('{a: 2}' AS STRUCT(a INTEGER, b VARCHAR)) AS t, CAST('{x: {y: [1, 2]}}' AS STRUCT(x STRUCT(y INTEGER[]))) AS u` is executed
- **THEN** the row is `('{''a'': 1, ''b'': ''it''''s''}', '{''a'': 2, ''b'': NULL}', '{''x'': {''y'': [1, 2]}}')`

#### Scenario: Conversions that fail
- **WHEN** `SELECT CAST({'a': 1} AS STRUCT(b INTEGER))`, `SELECT CAST({'a': 'x'} AS STRUCT(a INTEGER))`, `SELECT CAST('{c: 1}' AS STRUCT(a INTEGER))`, `SELECT CAST('{a: 1' AS STRUCT(a INTEGER))` and `SELECT CAST({'a': 1} AS INTEGER)` are executed
- **THEN** each fails with category `type`

#### Scenario: Round trip through text
- **WHEN** `SELECT CAST(CAST(q AS VARCHAR) AS STRUCT(a BIGINT, inner STRUCT(d DATE))) = q AS same FROM 'testdata/structs.parquet' WHERE n = 1` is executed
- **THEN** the result is the single row `(true)`

### Requirement: Struct comparison and ordering
Two struct types SHALL combine (common type, comparisons, `CASE`,
`coalesce`, `VALUES` columns, `UNION`, list elements) when they have the
same field names in the same order (compared case-insensitively; the
left operand's spelling wins) and each pair of field types combines; the
result is the struct of the fields' common types. A quoted literal next to
a struct SHALL be read as struct text. Structs SHALL compare (`=`, `<>`,
`<`, `<=`, `>`, `>=`, `IN`, `BETWEEN`) field by field in declared order:
the first unequal pair decides; NULL fields SHALL be equal to each other
and greater than every value, as list elements are. A comparison with a
NULL struct SHALL be NULL. The same order SHALL hold for `ORDER BY`, and
the same equality for `GROUP BY`, `DISTINCT`, set operations, join keys,
`PARTITION BY` and `min`/`max`. Struct types that do not combine SHALL
fail with category `type` and a message containing both types. DuckDB
orders structs the same way (tested); it also compares structs with
different field names, which is refused here.

#### Scenario: Comparing structs
- **WHEN** `SELECT {'a': 1} = {'a': 1} AS a, {'a': 1, 'b': NULL} < {'a': 1, 'b': 2} AS b, {'a': 2} > {'a': 1} AS c, {'a': 1} = {'A': 1.0} AS d, {'a': 1} IN ({'a': 2}, {'a': 1}) AS e, CAST(NULL AS STRUCT(a INTEGER)) = {'a': 1} AS f, {'a': 1} = '{a: 1}' AS g, typeof(coalesce({'a': 1}, {'a': 2.5})) AS h` is executed
- **THEN** the row is `(true, false, true, true, true, NULL, true, 'STRUCT(a DECIMAL(20,1))')`

#### Scenario: Ordering and grouping structs
- **WHEN** `SELECT s, count(*) AS c FROM (VALUES ({'a': 2}), ({'a': NULL}), ({'a': 1}), (NULL), ({'a': 1})) AS t(s) GROUP BY s ORDER BY s` is executed
- **THEN** the rows are `('{''a'': 1}', 2)`, `('{''a'': 2}', 1)`, `('{''a'': NULL}', 1)`, `(NULL, 1)` in that order

#### Scenario: Structs that do not combine
- **WHEN** `SELECT {'a': 1} = {'b': 1}` and `SELECT coalesce({'a': 1}, {'a': 'x', 'b': 2})` are executed
- **THEN** both fail with category `type`

### Requirement: Map values
A map type `MAP(K, V)` SHALL hold, per row, NULL or a sequence of
entries, each a key of type `K` and a value (possibly NULL) of type `V`,
in the order they were inserted; keys SHALL be non-NULL and unique (no
two keys equal under `=`). Key and value types may be any type, lists,
structs and maps included. Maps come from Parquet files (see the
`parquet-reader` spec, "Parquet map columns"), construction (see "Map
construction"), casts, map columns of tables, list elements and struct
fields. Map values SHALL be selected (also through `*`), carried through
filters, joins, sorts, `LIMIT`, CTEs, derived tables, subqueries,
`LATERAL`, the window functions, `array_agg`, lists, structs and tables
(written by `INSERT`, kept in a data directory and its checkpoints);
`IS [NOT] NULL` (true only for a NULL map, not an empty one), `typeof`,
`count(m)`, `CASE`, `coalesce`, casts and comparisons SHALL accept them.
Arithmetic on maps, `||` with a map operand, string functions, `len`,
field access (`m.a`) and `unnest` of a map SHALL fail with category
`type` and a message containing the map type's name. `COPY ... TO` a
Parquet file SHALL fail with category `type` for a map column; CSV writes
its text (see "Map text"), JSON an object whose names are the keys'
value text, as DuckDB 2.0.1 writes it (tested).

The name of a map type SHALL be `MAP(K, V)` with the key and value types'
names. The type of `MAP {}` and `map()` SHALL be `MAP(NULL, NULL)`, as
in DuckDB 2.0.1 (tested).

#### Scenario: Maps through queries
- **WHEN** `SELECT n, m FROM 'testdata/maps.parquet' WHERE m IS NOT NULL ORDER BY n DESC` and `WITH t AS MATERIALIZED (SELECT n, i FROM 'testdata/maps.parquet') SELECT a.n, b.i FROM t AS a JOIN t AS b ON a.n = b.n + 1 ORDER BY a.n` are executed
- **THEN** the first returns `(4, '{''c''=3}')`, `(3, '{}')`, `(1, '{''a''=1, ''b''=NULL}')` in that order, and the second `(2, '{1=''x''}')`, `(3, '{}')`, `(4, '{2=''y'', -1=''it''''s''}')`

#### Scenario: NULL maps and empty maps
- **WHEN** `SELECT count(m) AS c, count(*) FILTER (WHERE cardinality(m) = 0) AS e, count(*) FILTER (WHERE m IS NULL) AS z FROM 'testdata/maps.parquet'` is executed
- **THEN** the result is `(3, 1, 1)`

#### Scenario: Maps in windows, lists and aggregates
- **WHEN** `SELECT n, lag(i) OVER (ORDER BY n) AS l FROM 'testdata/maps.parquet' WHERE n < 3 ORDER BY n`, `SELECT array_agg(i ORDER BY n) AS a FROM 'testdata/maps.parquet' WHERE n < 3` and `SELECT [MAP {'a': 1}, NULL][1]['a'] AS b, {'m': MAP {1: 2}}.m[1] AS c` are executed
- **THEN** they return `(1, NULL)`, `(2, '{1=''x''}')`; `('[{1=''x''}, {}]')`; and `(1, 2)`

#### Scenario: Refused map operations
- **WHEN** each of `SELECT m + 1 FROM 'testdata/maps.parquet'`, `SELECT m || 'x' FROM 'testdata/maps.parquet'`, `SELECT upper(m) FROM 'testdata/maps.parquet'`, `SELECT len(m) FROM 'testdata/maps.parquet'`, `SELECT m.a FROM 'testdata/maps.parquet'` and `SELECT unnest(m) FROM 'testdata/maps.parquet'` is executed
- **THEN** each fails with category `type` and a message containing `MAP(VARCHAR, INTEGER)`

#### Scenario: Map type names
- **WHEN** `SELECT typeof(m) AS a, typeof(i) AS b, typeof(MAP {'a': [1]}) AS c, typeof(map()) AS d FROM 'testdata/maps.parquet' LIMIT 1` is executed
- **THEN** the row is `('MAP(VARCHAR, INTEGER)', 'MAP(BIGINT, VARCHAR)', 'MAP(VARCHAR, BIGINT[])', 'MAP(NULL, NULL)')`

#### Scenario: Maps in tables
- **WHEN** `CREATE TABLE t (id INTEGER, m MAP(VARCHAR, INTEGER[]))`, `INSERT INTO t VALUES (1, MAP {'a': [1]}), (2, NULL), (3, MAP {})` and `SELECT id, m, m['a'] AS a FROM t ORDER BY id` are executed
- **THEN** the rows are `(1, '{''a''=[1]}', '[1]')`, `(2, NULL, NULL)`, `(3, '{}', NULL)` in that order

#### Scenario: Maps survive a restart
- **WHEN** a table with a column `m MAP(VARCHAR, STRUCT(c INTEGER))` gets the rows `MAP {'x': {'c': 1}, 'y': NULL}`, `NULL` and `MAP {}` in a data directory, and the database is opened again, once before and once after `CHECKPOINT`
- **THEN** `SELECT m FROM t` returns the three values unchanged both times

### Requirement: Map construction
The system SHALL build map values from:

- `MAP {key: value, ...}` (`MAP` right before `{`), keys and values any
  expressions; `MAP {}` the empty map;
- `map(keys, values)`, two lists of equal length, entry `i` made of their
  `i`-th elements; `map()` the empty map;
- `map_from_entries(entries)`, a list of structs of two fields (key and
  value by position, whatever their names), as in DuckDB 2.0.1 (tested).

The key type SHALL be the common type of the keys and the value type the
common type of the values, as for list elements (see "List literals"); a
quoted literal is `VARCHAR`. A NULL key SHALL fail with category
`execution` and a message containing `NULL`; a key equal to an earlier
key with category `execution` and a message containing `unique`; key
and value lists of different lengths with category `execution`. A NULL
argument of `map` or `map_from_entries` SHALL give NULL (DuckDB 2.0.1
gives NULL for `map` and fails for `map_from_entries(NULL)`, tested). An
argument of `map` that is not a list, or of `map_from_entries` that is
not a list of two-field structs, SHALL fail with category `type`. `map`
stays usable as a name; `MAP` starts a literal only right before `{`.

#### Scenario: Construction forms
- **WHEN** `SELECT MAP {'a': 1, 'b': 2} AS a, map(['x', 'y'], [1.5, NULL]) AS b, MAP {} AS c, map() AS d, map_from_entries([{'k': 1, 'v': 'x'}, {'k': 2, 'v': NULL}]) AS e, MAP {1: 'a', 2.5: 'b'} AS f, typeof(MAP {1: 'a', 2.5: 'b'}) AS g` is executed
- **THEN** the row is `('{''a''=1, ''b''=2}', '{''x''=1.5, ''y''=NULL}', '{}', '{}', '{1=''x'', 2=NULL}', '{1.0=''a'', 2.5=''b''}', 'MAP(DECIMAL(20,1), VARCHAR)')`

#### Scenario: Maps from columns
- **WHEN** `SELECT n, map(['n'], [n]) AS m FROM 'testdata/maps.parquet' WHERE n < 3 ORDER BY n` is executed
- **THEN** the rows are `(1, '{''n''=1}')` and `(2, '{''n''=2}')` in that order

#### Scenario: NULL arguments
- **WHEN** `SELECT map(NULL, [1]) IS NULL AS a, map(['a'], NULL) IS NULL AS b, map_from_entries(NULL) IS NULL AS c` is executed
- **THEN** the row is `(true, true, true)`

#### Scenario: Broken key rules
- **WHEN** each of `SELECT MAP {NULL: 1}`, `SELECT map(['a', NULL], [1, 2])`, `SELECT MAP {'a': 1, 'a': 2}`, `SELECT map(['a'], [1, 2])` and `SELECT map_from_entries([{'k': NULL, 'v': 1}])` is executed
- **THEN** each fails with category `execution`

#### Scenario: Wrong arguments
- **WHEN** `SELECT map([1], 'x')`, `SELECT map_from_entries([1])` and `SELECT map(['a'])` are executed
- **THEN** the first two fail with category `type` and the third with category `binding`

#### Scenario: map as a name
- **WHEN** `SELECT map FROM (VALUES (7)) AS t(map)` is executed
- **THEN** the result is the single row `(7)`

### Requirement: Map lookup and functions
The system SHALL return, for `m[k]` and `map_extract_value(m, k)`, the
value of the entry of `m` whose key equals `k`, NULL when there is none,
when `m` is NULL or when `k` is NULL, as DuckDB 2.0.1 does (tested); `k`
SHALL be compared with the keys as `=` compares them (a quoted literal
adapts to the key type; types that do not combine fail with category
`type`). The system SHALL provide `map_keys(m)` and `map_values(m)`, the
keys and the values as lists in entry order; `map_entries(m)`, the
entries as a list of `STRUCT(key K, value V)`; `map_contains(m, k)`,
whether a key equals `k` (NULL when `m` or `k` is NULL); and
`cardinality(m)`, the number of entries (`BIGINT`). Each returns NULL for
a NULL map. Other arguments than a map SHALL fail with category `type`.

#### Scenario: Lookups and functions
- **WHEN** `SELECT n, m['a'] AS a, map_extract_value(i, 2) AS b, m['zz'] AS c, map_keys(m) AS k, map_values(m) AS v, cardinality(m) AS e, map_contains(i, -1) AS d FROM 'testdata/maps.parquet' ORDER BY n` is executed
- **THEN** the rows are `(1, 1, NULL, NULL, '[''a'', ''b'']', '[1, NULL]', 2, false)`, `(2, NULL, NULL, NULL, NULL, NULL, NULL, false)`, `(3, NULL, 'y', NULL, '[]', '[]', 0, true)`, `(4, NULL, NULL, NULL, '[''c'']', '[3]', 1, NULL)` in that order

#### Scenario: Entries and NULL keys
- **WHEN** `SELECT map_entries(MAP {'a': 1}) AS e, typeof(map_entries(MAP {'a': 1})) AS t, (MAP {'a': 1})[NULL] AS u, map_contains(MAP {'a': 1}, NULL) AS w` is executed
- **THEN** the row is `('[{''key'': ''a'', ''value'': 1}]', 'STRUCT(key VARCHAR, value BIGINT)[]', NULL, NULL)`

#### Scenario: Key types
- **WHEN** `SELECT (MAP {1: 'x'})['1'] AS a, (MAP {1: 'x'})[1.0] AS b` and `SELECT (MAP {'a': 1})[1]` are executed
- **THEN** the first returns `('x', 'x')`; the second fails with category `type`

### Requirement: Map text
The text of a map value SHALL be `{`, its entries as `key=value`
separated by `, `, then `}`, the key and the value written as elements in
"List text" (`NULL`, numbers, booleans, lists, structs and maps as their
text, every other value as a quoted SQL string). DuckDB 2.0.1 writes the
same form with strings unquoted (`{a=1}`, tested).

#### Scenario: Maps as text
- **WHEN** `SELECT CAST(MAP {'a': [1, NULL], 'it''s': NULL} AS VARCHAR) AS t, CAST(MAP {DATE '2024-01-15': {'x': 'y'}} AS VARCHAR) AS u, CAST(map() AS VARCHAR) AS v` is executed
- **THEN** the row is `('{''a''=[1, NULL], ''it''''s''=NULL}', '{''2024-01-15''={''x'': ''y''}}', '{}')`

### Requirement: Map type names and casts
`MAP(K, V)` SHALL name a map type wherever a type name is accepted
(`CAST`, `::`, column types of `CREATE TABLE`), `[]` after it naming a
list of maps. `CAST` SHALL convert: a map to another map type, key by key
and value by value, failing as their conversion fails and, when
converted keys become equal, with category `execution` and a message
containing `unique`; `VARCHAR` text to a map type; a map to `VARCHAR`
(see "Map text"); NULL to any map type. Other conversions to or from map
types SHALL fail with category `type`.

Map text SHALL be read as "Map text" writes it: `{`, entries `key=value`
separated by `,`, `}`, blanks ignored; keys and values as elements of
list text (`NULL`, a quoted string, a list, a struct, a map, or unquoted
text up to the next `=`, `,` or `}`). Text not of this form, or a key or
value that does not convert, SHALL fail with category `type`; a `NULL`
key or a repeated key with category `execution`, as in "Map
construction".

#### Scenario: Casts between map types
- **WHEN** `SELECT CAST(MAP {'a': 1} AS MAP(VARCHAR, DOUBLE)) AS a, typeof(CAST(NULL AS MAP(INTEGER, VARCHAR[]))) AS b, CAST(MAP {1: 'x'} AS MAP(VARCHAR, VARCHAR)) AS c` is executed
- **THEN** the row is `('{''a''=1.0}', 'MAP(INTEGER, VARCHAR[])', '{''1''=''x''}')`

#### Scenario: Text to maps
- **WHEN** `SELECT CAST('{a=1, ''b c''=NULL}' AS MAP(VARCHAR, INTEGER)) AS a, CAST('{}' AS MAP(INTEGER, INTEGER)) AS b, CAST('{1=[1, 2]}' AS MAP(INTEGER, INTEGER[])) AS c` is executed
- **THEN** the row is `('{''a''=1, ''b c''=NULL}', '{}', '{1=[1, 2]}')`

#### Scenario: Conversions that fail
- **WHEN** `SELECT CAST(MAP {1.4: 'a', 1.2: 'b'} AS MAP(INTEGER, VARCHAR))`, `SELECT CAST('{a=1, a=2}' AS MAP(VARCHAR, INTEGER))`, `SELECT CAST('{NULL=1}' AS MAP(VARCHAR, INTEGER))`, `SELECT CAST('{a=x}' AS MAP(VARCHAR, INTEGER))`, `SELECT CAST('{a=1' AS MAP(VARCHAR, INTEGER))`, `SELECT CAST(MAP {'a': 1} AS INTEGER)` and `SELECT CAST([1] AS MAP(INTEGER, INTEGER))` are executed
- **THEN** the first three fail with category `execution` and the others with category `type`

#### Scenario: Round trip through text
- **WHEN** `SELECT CAST(CAST(i AS VARCHAR) AS MAP(BIGINT, VARCHAR)) = i AS same FROM 'testdata/maps.parquet' WHERE n = 3` is executed
- **THEN** the result is the single row `(true)`

### Requirement: Map comparison and ordering
Two map types SHALL combine (common type, comparisons, `CASE`,
`coalesce`, `VALUES` columns, `UNION`, list elements) when their key
types combine and their value types combine; the result is the map of
the common types. A quoted literal next to a map SHALL be read as map
text. Maps SHALL compare (`=`, `<>`, `<`, `<=`, `>`, `>=`, `IN`,
`BETWEEN`) as lists of their entries in insertion order, each entry by
key, then value (NULL values equal to each other and greater than every
value), so two maps with the same entries in another order are not equal,
as in DuckDB 2.0.1 (tested); PostgreSQL has no map type (its `hstore`
compares as a set, from documentation). A comparison with a NULL map
SHALL be NULL. The same order SHALL hold for `ORDER BY`, and the same
equality for `GROUP BY`, `DISTINCT`, set operations, join keys,
`PARTITION BY` and `min`/`max`. Map types that do not combine, and a map
compared with a list, SHALL fail with category `type`.

#### Scenario: Comparing maps
- **WHEN** `SELECT MAP {'a': 1} = MAP {'a': 1.0} AS a, MAP {'a': 1, 'b': 2} = MAP {'b': 2, 'a': 1} AS b, MAP {'a': 1} < MAP {'b': 1} AS c, MAP {'a': 1} < MAP {'a': 1, 'b': 0} AS d, MAP {} < MAP {'a': 1} AS e, CAST(NULL AS MAP(VARCHAR, INTEGER)) = MAP {'a': 1} AS f, MAP {'a': 1} IN (MAP {'a': 2}, MAP {'a': 1}) AS g, typeof(coalesce(MAP {'a': 1}, MAP {'b': 2.5})) AS h` is executed
- **THEN** the row is `(true, false, true, true, true, NULL, true, 'MAP(VARCHAR, DECIMAL(20,1))')`

#### Scenario: Ordering and grouping maps
- **WHEN** `SELECT m, count(*) AS c FROM (VALUES (MAP {'b': 1}), (MAP {'a': 2}), (NULL), (MAP {'a': 1, 'b': 0}), (MAP {'a': 2})) AS t(m) GROUP BY m ORDER BY m` is executed
- **THEN** the rows are `('{''a''=1, ''b''=0}', 1)`, `('{''a''=2}', 2)`, `('{''b''=1}', 1)`, `(NULL, 1)` in that order

#### Scenario: Maps that do not combine
- **WHEN** `SELECT MAP {'a': 1} = MAP {1: 1}` and `SELECT MAP {'a': 1} = ['a']` are executed
- **THEN** both fail with category `type`

### Requirement: Array values
An array type `T[n]` SHALL hold, per row, NULL or exactly `n` elements
of type `T`, each of which may be NULL; `n` runs from 1 to 100,000, and
`T` may be any type, lists, structs, maps and arrays included. Arrays
come from casts (see "Array type names and casts"), `array_value`, and
array columns of tables. Array values SHALL be selected, carried through
filters, joins, sorts, `LIMIT`, CTEs, subqueries and the window
functions, written by `INSERT` and `UPDATE`, and kept in a data directory
and its checkpoints; `IS [NOT] NULL`, `typeof`, `count`, `CASE`,
`coalesce`, casts and comparisons SHALL accept them. Arithmetic on arrays
SHALL fail with category `type` and a message containing the array
type's name. `COPY ... TO` a Parquet file SHALL fail with category
`type` for an array column; CSV and JSON write it as a list.

`array_value(x, ...)` SHALL return an array of the arguments' common type
whose size is the number of arguments.

#### Scenario: Arrays in tables
- **WHEN** `CREATE TABLE e (id INTEGER, v REAL[3])`, `INSERT INTO e VALUES (1, [1, 0, 0]), (2, [0, 1, 0]), (3, [1, 1, 0]), (4, NULL)` and `SELECT id, v, typeof(v) AS t FROM e ORDER BY id` are executed
- **THEN** the rows are `(1, '[1.0, 0.0, 0.0]', 'REAL[3]')`, `(2, '[0.0, 1.0, 0.0]', 'REAL[3]')`, `(3, '[1.0, 1.0, 0.0]', 'REAL[3]')`, `(4, NULL, 'REAL[3]')` in that order

#### Scenario: Wrong lengths are refused
- **WHEN** `INSERT INTO e VALUES (5, [1, 2])` is executed on that table
- **THEN** it fails with category `type` and a message containing `REAL[3]`, and the table keeps its four rows

#### Scenario: Array constructor
- **WHEN** `SELECT array_value(1, 2.5) AS a, typeof(array_value(1, 2.5)) AS t, array_value('x') AS b` is executed
- **THEN** the row is `('[1.0, 2.5]', 'DECIMAL(20,1)[2]', '[''x'']')`

#### Scenario: Refused array operations
- **WHEN** `SELECT v + 1 FROM e` is executed
- **THEN** it fails with category `type` and a message containing `REAL[3]`

#### Scenario: Arrays survive a restart
- **WHEN** a table with a column `v REAL[2]` gets the rows `[1.5, NULL]` and `NULL` in a data directory, and the database is opened again, once before and once after `CHECKPOINT`
- **THEN** `SELECT v, typeof(v) FROM t` returns `('[1.5, NULL]', 'REAL[2]')` and `(NULL, 'REAL[2]')` both times

### Requirement: Array type names and casts
A type name followed by `[n]` SHALL name an array type wherever a type
name is accepted; suffixes combine from the inside out (`INTEGER[2][]` is
a list of `INTEGER[2]` arrays, `INTEGER[][2]` an array of two lists).
`VECTOR(n)` SHALL name `REAL[n]`. A size outside 1 to 100,000 SHALL fail
with category `type`.

`CAST` SHALL convert a list, or list text, to an array type when it has
exactly `n` elements, each element converted; other lengths SHALL fail
with category `type` and a message containing the array type and the
length. It SHALL convert an array to a list type, to `VARCHAR` (list
text) and to an array type of the same size whose element type it
converts to; an array to an array of another size SHALL fail with
category `type`. Assigning a list to an array column (`INSERT`, `UPDATE`)
SHALL convert it the same way.

#### Scenario: Array type names
- **WHEN** `SELECT typeof([1, 2]::INTEGER[2]) AS a, typeof(CAST(NULL AS VARCHAR[2][])) AS b, typeof(CAST(NULL AS INTEGER[][3])) AS c, typeof(CAST(NULL AS VECTOR(4))) AS d` is executed
- **THEN** the row is `('INTEGER[2]', 'VARCHAR[2][]', 'INTEGER[][3]', 'REAL[4]')`

#### Scenario: Invalid sizes
- **WHEN** `SELECT CAST(NULL AS INTEGER[0])` and `SELECT CAST(NULL AS VECTOR(100001))` are executed
- **THEN** both fail with category `type`

#### Scenario: Casts to and from arrays
- **WHEN** `SELECT CAST('[1, 2]' AS INTEGER[2]) AS a, CAST([1, 2]::INTEGER[2] AS VARCHAR) AS b, [1, 2]::INTEGER[2]::BIGINT[] AS c, [1, 2]::INTEGER[2]::DOUBLE[2] AS d, typeof([1, 2]::INTEGER[2]::DOUBLE[2]) AS t` is executed
- **THEN** the row is `('[1, 2]', '[1, 2]', '[1, 2]', '[1.0, 2.0]', 'DOUBLE[2]')`

#### Scenario: Lengths that do not match
- **WHEN** `SELECT [1, 2]::INTEGER[3]`, `SELECT CAST('[1, 2, 3]' AS INTEGER[2])`, `SELECT CAST(x AS INTEGER[2]) FROM (VALUES ([1, 2]), ([1])) AS t(x)` and `SELECT CAST([1, 2]::INTEGER[2] AS INTEGER[3])` are executed
- **THEN** each fails with category `type`; the first three messages contain `INTEGER[`

### Requirement: Arrays as lists
The system SHALL let element access, slices, `len`, `array_length`,
`cardinality`, `unnest`, `||` and the list functions take an array as the
list it holds,
with the results they give for that list (a slice or `||` of an array is
a list). Arrays SHALL compare, sort and group as lists. Two arrays of the
same size SHALL combine to an array of their common element type; arrays
of different sizes, or an array and a list, SHALL combine to a list of
the common element type.

#### Scenario: List operations on arrays
- **WHEN** `SELECT len(a) AS n, a[2] AS x, a[2:] AS s, typeof(a[2:]) AS t, list_sum(a) AS m, a || [4] AS c, list_contains(a, 3) AS h FROM (SELECT [1, 2, 3]::INTEGER[3] AS a) AS q` and `SELECT unnest([5, 6]::INTEGER[2]) AS u` are executed
- **THEN** the first returns `(3, 2, '[2, 3]', 'INTEGER[]', 6, '[1, 2, 3, 4]', true)`, the second `(5)`, `(6)`

#### Scenario: Comparison and common types
- **WHEN** `SELECT [1, 2]::INTEGER[2] = [1, 2] AS a, [1, 2]::INTEGER[2] < [1, 3]::BIGINT[2] AS b, typeof(coalesce([1, 2]::INTEGER[2], [3, 4]::BIGINT[2])) AS c, typeof(coalesce([1, 2]::INTEGER[2], [3, 4, 5])) AS d, typeof(coalesce([1, 2]::INTEGER[2], [3, 4, 5]::INTEGER[3])) AS f` is executed
- **THEN** the row is `(true, true, 'BIGINT[2]', 'BIGINT[]', 'INTEGER[]')`

#### Scenario: Grouping arrays
- **WHEN** `SELECT v, count(*) AS c FROM (VALUES ([1, 2]::INTEGER[2]), ([1, 2]::INTEGER[2]), ([2, 1]::INTEGER[2])) AS t(v) GROUP BY v ORDER BY v` is executed
- **THEN** the rows are `('[1, 2]', 2)`, `('[2, 1]', 1)` in that order

### Requirement: Vector distance functions
The system SHALL provide, for two arrays of the same size whose element
types are numeric:

- `array_distance(a, b)`: the Euclidean distance;
- `array_inner_product(a, b)`, alias `array_dot_product`: the sum of the
  element products;
- `array_negative_inner_product(a, b)`, alias
  `array_negative_dot_product`: its negation;
- `array_cosine_similarity(a, b)`: the inner product divided by the
  product of the Euclidean norms;
- `array_cosine_distance(a, b)`: one minus the cosine similarity.

The result SHALL be `REAL` when both arrays have `REAL` elements, else
`DOUBLE`. A list argument SHALL be converted to the other argument's
array type (failing as that cast fails); two list arguments, non-numeric
elements and arrays of different sizes SHALL fail with category `type`.
A NULL argument SHALL give NULL; a NULL element SHALL fail with category
`execution`. The cosine of a zero vector SHALL be NaN, and an overflow
infinity, as in DuckDB 2.0.1 (tested).

#### Scenario: Distances
- **WHEN** `SELECT array_distance(a, b) AS d, array_inner_product(a, b) AS i, array_dot_product(a, b) AS j, array_negative_inner_product(a, b) AS n, array_cosine_similarity(a, b) AS s, array_cosine_distance(a, b) AS c, typeof(array_distance(a, b)) AS t FROM (SELECT [1, 2, 3]::DOUBLE[3] AS a, [1, 2, 4]::DOUBLE[3] AS b) AS q` is executed
- **THEN** the row is `(1.0, 17.0, 17.0, -17.0, 0.9914601339836673, 0.00853986601633272, 'DOUBLE')`

#### Scenario: REAL arrays and list arguments
- **WHEN** `SELECT array_cosine_similarity([1, 2, 3]::REAL[3], [1, 2, 4]::REAL[3]) AS s, typeof(array_cosine_similarity([1, 2, 3]::REAL[3], [1, 2, 4]::REAL[3])) AS t, array_distance(v, [0, 0, 0]) AS d, array_distance([0, 0]::INTEGER[2], [3, 4]::INTEGER[2]) AS e FROM e WHERE id = 3` is executed on the table of "Array values"
- **THEN** the row is `(0.99146014, 'REAL', 1.4142135, 5.0)`

#### Scenario: NULLs and degenerate vectors
- **WHEN** `SELECT array_distance([1, 2]::REAL[2], NULL) IS NULL AS a, array_cosine_similarity([0, 0]::REAL[2], [1, 2]::REAL[2]) AS b` is executed
- **THEN** the row is `(true, NaN)`

#### Scenario: Refused arguments
- **WHEN** `SELECT array_distance([1, NULL]::REAL[2], [1, 2]::REAL[2])`, `SELECT array_distance([1, 2]::REAL[2], [1, 2, 3]::REAL[3])`, `SELECT array_distance([1, 2], [3, 4])`, `SELECT array_distance(['a']::VARCHAR[1], ['b']::VARCHAR[1])` and `SELECT array_distance([1, 2]::REAL[2], [1, 2, 3])` are executed
- **THEN** the first fails with category `execution`, the second, third and fourth with category `type`, and the fifth with category `type` and a message containing `REAL[2]`

### Requirement: Nearest-neighbour search
`ORDER BY` a distance function `LIMIT k` SHALL return the `k` rows
nearest to the query vector (rows whose distance is NULL last), keeping
only `k` rows while it reads its input.

#### Scenario: Nearest rows
- **WHEN** `SELECT id FROM e ORDER BY array_distance(v, [0.9, 0.1, 0]) LIMIT 2` and `SELECT id FROM e ORDER BY array_cosine_distance(v, [1, 1, 0]::REAL[3]) LIMIT 1` are executed on the table of "Array values"
- **THEN** the first returns `(1)`, `(3)` in that order, and the second `(3)`

