## MODIFIED Requirements

### Requirement: Parquet type mapping
The system SHALL map Parquet column types to SQL types as follows; the
physical type and its logical (or legacy converted) type annotation decide:

| Parquet | SQL type |
|---|---|
| `BOOLEAN` | `BOOLEAN` |
| `INT32` annotated as signed 8-bit integer (`INTEGER(8,true)`, legacy `INT_8`) | `TINYINT` |
| `INT32` annotated as signed 16-bit integer (`INTEGER(16,true)`, legacy `INT_16`) | `SMALLINT` |
| `INT32` without annotation, or annotated as signed 32-bit integer | `INTEGER` |
| `INT64` without annotation, or annotated as signed 64-bit integer | `BIGINT` |
| `INT32` annotated as unsigned 8-bit integer (`INTEGER(8,false)`, legacy `UINT_8`) | `SMALLINT` |
| `INT32` annotated as unsigned 16-bit integer (`INTEGER(16,false)`, legacy `UINT_16`) | `INTEGER` |
| `INT32` annotated as unsigned 32-bit integer (`INTEGER(32,false)`, legacy `UINT_32`) | `BIGINT` |
| `INT64` annotated as unsigned 64-bit integer (`INTEGER(64,false)`, legacy `UINT_64`) | `DECIMAL(20,0)` |
| `FLOAT` | `REAL` |
| `DOUBLE` | `DOUBLE` |
| `BYTE_ARRAY` annotated as string (`STRING`, legacy `UTF8`) | `VARCHAR` |
| `DECIMAL(p,s)` on `INT32`, `INT64` or `FIXED_LEN_BYTE_ARRAY`, `p` ≤ 38 | `DECIMAL(p,s)` |
| `INT32` annotated as `DATE` | `DATE` |
| `INT32` annotated as `TIME(MILLIS)`, `INT64` annotated as `TIME(MICROS)` or `TIME(NANOS)`, adjusted to UTC or not; legacy `TIME_MILLIS`, `TIME_MICROS` without a logical type | `TIME` |
| `INT64` annotated as `TIMESTAMP(MILLIS)`, `TIMESTAMP(MICROS)` or `TIMESTAMP(NANOS)`, not adjusted to UTC | `TIMESTAMP` |
| `INT64` annotated as `TIMESTAMP(MILLIS)`, `TIMESTAMP(MICROS)` or `TIMESTAMP(NANOS)`, adjusted to UTC; legacy `TIMESTAMP_MILLIS`, `TIMESTAMP_MICROS` without a logical type | `TIMESTAMP WITH TIME ZONE` |
| `INT96` (nanoseconds of the day and a Julian day, as Impala, Hive and old Spark write timestamps) | `TIMESTAMP` |

Unsigned integers become the next wider signed type, so every value stays
exact; scratchdb has no unsigned types (see the `sql-types` spec, "SQL type
names"). Times and timestamps in milliseconds become microseconds exactly;
in nanoseconds they are rounded to the nearest microsecond, a half rounding
up to the later instant (decided 2026-12-03; see the `sql-types` spec,
"Date and time text"). `INT96` values count as timestamps without a zone,
as in DuckDB 2.0.1 (tested). Timestamps adjusted to UTC
(`isAdjustedToUTC=true`) are instants, as in DuckDB 2.0.1 (tested). So
are the legacy converted types `TIMESTAMP_MILLIS` and `TIMESTAMP_MICROS`,
which the Parquet format defines as adjusted to UTC and pyarrow writes
only for UTC timestamps (tested), so that old and new files of the same
data read alike (decided 2026-12-04; DuckDB reads them as `TIMESTAMP`, from
its reader's source, not tested). **BREAKING** against step 5.2, which
read them as `TIMESTAMP`. Times adjusted to UTC become `TIME`, the time of
day in UTC: scratchdb has no `TIME WITH TIME ZONE` (decided 2026-12-04). A
`DATE`, `TIMESTAMP` or `TIMESTAMP WITH TIME ZONE` value (the latter in
UTC) outside the years 1 to 9999, or a `TIME` value outside `00:00:00` to
`24:00:00`, SHALL fail the query that reads it with category `execution`
and a message containing the column name and `out of range` (decided
2026-12-03). Row-group pruning (see "Row-group pruning") SHALL use the
statistics of `TIMESTAMP WITH TIME ZONE` columns as instants, including
against `TIMESTAMP` and `DATE` constants, which are read in the session's
time zone. An `OPTIONAL` column's missing values SHALL be
SQL NULL. A column of any other type (for example `FLOAT16`, an integer
annotation on the wrong physical type, unannotated `BYTE_ARRAY`, lists,
structs, maps) SHALL NOT
make the file unreadable: a query that uses such a column, including through
`*`, SHALL fail with category `binding` and a message containing the column
name and its Parquet type; queries that do not use it SHALL succeed. String
values SHALL be valid UTF-8, otherwise reading fails with category `io` and a
message containing the column name and `UTF-8`.

Fixtures for this requirement (in `testdata/`, `PLAIN`, Snappy):
- `types.parquet`: columns `b BOOLEAN`, `i INT32`, `l INT64`, `d DOUBLE`,
  `s STRING`, `d1 DECIMAL(5,2)` stored as `INT32`, `d2 DECIMAL(18,4)` stored
  as `INT64`, `d3 DECIMAL(38,10)` stored as `FIXED_LEN_BYTE_ARRAY`, all
  `OPTIONAL`; rows
  `(true, -2147483648, -9223372036854775808, -1.5, '', -999.99, -12345678901234.5678, -1234567890123456789012345678.0123456789)`,
  `(false, 2147483647, 9223372036854775807, 2.25, 'a string longer than twelve bytes', 123.45, 0.0001, 0.0000000001)`,
  and a row of NULLs in every column.
- `events.parquet`: columns `id INT64 REQUIRED`, `ts TIMESTAMP(MICROS)`
  (not adjusted to UTC); rows `(1, 2024-01-01 00:00:00)`, `(2, NULL)`.
- `temporal.parquet`: columns `d DATE`, `t_ms TIME(MILLIS)`, `t_us
  TIME(MICROS)`, `t_ns TIME(NANOS)`, `ts_ms TIMESTAMP(MILLIS)`, `ts_us
  TIMESTAMP(MICROS)`, `ts_ns TIMESTAMP(NANOS)`, all not adjusted to UTC,
  and `ts_utc TIMESTAMP(MICROS)` adjusted to UTC, all `OPTIONAL`; rows
  `(2024-01-15, 10:00:01.5, 10:00:01.5, 10:00:01.500000500,
  2024-01-15 10:00:00.123, 2024-01-15 10:00:00.123456,
  2024-01-15 10:00:00.123456789, 2024-01-15 10:00:00)`,
  `(0001-01-01, 00:00:00, 23:59:59.999999, 23:59:59.999999500,
  9999-12-31 23:59:59.999, 0001-01-01 00:00:00,
  1969-12-31 23:59:59.999999500, 2024-01-15 11:00:00)` and a row of NULLs
  in every column.
- `zoned.parquet`: columns `ts TIMESTAMP(MICROS)`, `ts_ms
  TIMESTAMP(MILLIS)`, `ts_ns TIMESTAMP(NANOS)` and `t_utc TIME(MICROS)`,
  all adjusted to UTC; `legacy_ms` and `legacy_us`, `INT64` annotated only
  with the legacy converted types `TIMESTAMP_MILLIS` and
  `TIMESTAMP_MICROS`; and `h FLOAT16`; all `OPTIONAL`; rows (UTC)
  `(2024-07-01 12:00:00.123456, 2024-07-01 12:00:00.123,
  2024-07-01 12:00:00.123456789, 10:00:01.5, 2024-07-01 12:00:00.123,
  2024-07-01 12:00:00.123456, 1.5)`, `(0001-01-01 00:00:00,
  9999-12-31 23:59:59.999, 1969-12-31 23:59:59.999999500, 23:59:59.999999,
  1970-01-01 00:00:00, 1969-12-31 23:59:59, -2.0)` and a row of NULLs in
  every column.
- `zoned_pruning.parquet`: column `ts TIMESTAMP(MICROS)` adjusted to UTC,
  rows `2024-01-01 00:00:00` and `2024-07-01 00:00:00` (UTC) in row groups
  of one row each, the second row group's bytes overwritten (readable
  statistics, unreadable data).
- `zones_mixed/a.parquet`: column `ts TIMESTAMP(MICROS)` not adjusted to
  UTC; `zones_mixed/b.parquet`: column `ts TIMESTAMP(MICROS)` adjusted to
  UTC; one row each.
- `temporal_range.parquet`: columns `d DATE`, `ts TIMESTAMP(MICROS)` (not
  adjusted to UTC); rows `(2024-01-01, 2024-01-01 00:00:00)` and
  `(10000-01-01, one microsecond before 0001-01-01 00:00:00)`.
- `bad_utf8.parquet`: column `s STRING` whose second value is the bytes
  `0xff 0xfe` (not UTF-8).
- `numeric.parquet`: columns `t INT8`, `s INT16`, `ut UINT8`, `us UINT16`,
  `ui UINT32`, `ul UINT64` (each `INT32`, or `INT64` for `ul`, with its
  integer annotation) and `f FLOAT`, all `OPTIONAL`; rows
  `(-128, -32768, 0, 0, 0, 0, -3.4028235e38)`,
  `(127, 32767, 255, 65535, 4294967295, 18446744073709551615, 1.1)` and a
  row of NULLs in every column.

#### Scenario: Every supported type
- **WHEN** the query `SELECT b, i, l, d, s, d1, d2, d3 FROM 'testdata/types.parquet'` is executed
- **THEN** the result rows are `(true, -2147483648, -9223372036854775808, -1.5, '', -999.99, -12345678901234.5678, -1234567890123456789012345678.0123456789)`, `(false, 2147483647, 9223372036854775807, 2.25, 'a string longer than twelve bytes', 123.45, 0.0001, 0.0000000001)`, `(NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL)` in that order

#### Scenario: Integer columns keep their width
- **WHEN** the query `SELECT i * 2 AS twice FROM 'testdata/types.parquet' WHERE NOT b` is executed
- **THEN** the result is the single row `(4294967294)`, computed in 64-bit integer arithmetic as for every integer expression

#### Scenario: Decimal columns keep precision and scale
- **WHEN** the query `SELECT d1 * 2 AS d12, CAST(d2 AS VARCHAR) AS d2s FROM 'testdata/types.parquet' WHERE NOT b` is executed
- **THEN** the result is the single row `(246.90, '0.0001')`

#### Scenario: Unsupported column not used
- **WHEN** the session's time zone is `UTC` and the query `SELECT ts FROM 'testdata/zoned.parquet'` is executed
- **THEN** the result rows are `('2024-07-01 12:00:00.123456+00')`, `('0001-01-01 00:00:00+00')`, `(NULL)` in that order

#### Scenario: Unsupported column used
- **WHEN** the query `SELECT h FROM 'testdata/zoned.parquet'` is executed
- **THEN** an error with category `binding` is returned and its message contains `h` and `FLOAT16`

#### Scenario: Unsupported column through star
- **WHEN** the query `SELECT * FROM 'testdata/zoned.parquet'` is executed
- **THEN** an error with category `binding` is returned and its message contains `h`

#### Scenario: Timestamp columns
- **WHEN** the query `SELECT id, ts, typeof(ts) FROM 'testdata/events.parquet'` is executed
- **THEN** the result rows are `(1, '2024-01-01 00:00:00', 'TIMESTAMP')`, `(2, NULL, 'TIMESTAMP')` in that order

#### Scenario: Date and time columns of every unit
- **WHEN** the queries `SELECT d, t_ms, t_us, t_ns, ts_ms, ts_us, ts_ns FROM 'testdata/temporal.parquet'` and `SELECT typeof(d), typeof(t_ms), typeof(t_ns), typeof(ts_ms), typeof(ts_ns) FROM 'testdata/temporal.parquet' LIMIT 1` are executed
- **THEN** the first returns `('2024-01-15', '10:00:01.5', '10:00:01.5', '10:00:01.500001', '2024-01-15 10:00:00.123', '2024-01-15 10:00:00.123456', '2024-01-15 10:00:00.123457')`, `('0001-01-01', '00:00:00', '23:59:59.999999', '24:00:00', '9999-12-31 23:59:59.999', '0001-01-01 00:00:00', '1970-01-01 00:00:00')`, `(NULL, NULL, NULL, NULL, NULL, NULL, NULL)` in that order, and the second `('DATE', 'TIME', 'TIME', 'TIMESTAMP', 'TIMESTAMP')`

#### Scenario: Values outside the range
- **WHEN** the queries `SELECT d FROM 'testdata/temporal_range.parquet'`, `SELECT ts FROM 'testdata/temporal_range.parquet'` and `SELECT count(*) FROM 'testdata/temporal_range.parquet'` are executed
- **THEN** the first two fail with category `execution` and messages containing `d` and `out of range`, and `ts` and `out of range`; the third returns `(2)`

#### Scenario: Invalid UTF-8 in a string column
- **WHEN** the query `SELECT s FROM 'testdata/bad_utf8.parquet'` is executed
- **THEN** an error with category `io` is returned and its message contains `s` and `UTF-8`

#### Scenario: Small, unsigned and float columns
- **WHEN** the query `SELECT t, s, ut, us, ui, ul, f FROM 'testdata/numeric.parquet'` is executed
- **THEN** the result rows are `(-128, -32768, 0, 0, 0, 0, -3.4028235e+38)`, `(127, 32767, 255, 65535, 4294967295, 18446744073709551615, 1.1)`, `(NULL, NULL, NULL, NULL, NULL, NULL, NULL)` in that order

#### Scenario: Types of small, unsigned and float columns
- **WHEN** the query `SELECT typeof(t), typeof(s), typeof(ut), typeof(us), typeof(ui), typeof(ul), typeof(f) FROM 'testdata/numeric.parquet' LIMIT 1` is executed
- **THEN** the row is `('TINYINT', 'SMALLINT', 'SMALLINT', 'INTEGER', 'BIGINT', 'DECIMAL(20,0)', 'REAL')`

#### Scenario: Unsigned values compute exactly
- **WHEN** the query `SELECT ul + 1 AS a, ui * 2 AS b FROM 'testdata/numeric.parquet' WHERE t = 127` is executed
- **THEN** the result is the single row `(18446744073709551616, 8589934590)`

#### Scenario: Timestamps adjusted to UTC
- **WHEN** the session's time zone is `UTC` and the queries `SELECT ts, ts_ms, ts_ns, t_utc FROM 'testdata/zoned.parquet'`, `SELECT typeof(ts), typeof(ts_ms), typeof(ts_ns), typeof(t_utc) FROM 'testdata/zoned.parquet' LIMIT 1` and `SELECT ts_utc FROM 'testdata/temporal.parquet'` are executed
- **THEN** the first returns `('2024-07-01 12:00:00.123456+00', '2024-07-01 12:00:00.123+00', '2024-07-01 12:00:00.123457+00', '10:00:01.5')`, `('0001-01-01 00:00:00+00', '9999-12-31 23:59:59.999+00', '1970-01-01 00:00:00+00', '23:59:59.999999')`, `(NULL, NULL, NULL, NULL)` in that order; the second `('TIMESTAMP WITH TIME ZONE', 'TIMESTAMP WITH TIME ZONE', 'TIMESTAMP WITH TIME ZONE', 'TIME')`; the third `('2024-01-15 10:00:00+00')`, `('2024-01-15 11:00:00+00')`, `(NULL)` in that order

#### Scenario: Instants shown in the session's time zone
- **WHEN** `SET TimeZone = 'Europe/Berlin'` and then `SELECT ts FROM 'testdata/zoned.parquet' WHERE ts > TIMESTAMP '2024-07-01 14:00:00'` are executed
- **THEN** the result is the single row `('2024-07-01 14:00:00.123456+02')`

#### Scenario: Legacy timestamps are instants
- **WHEN** the session's time zone is `UTC` and the query `SELECT legacy_ms, legacy_us, typeof(legacy_ms), typeof(legacy_us) FROM 'testdata/zoned.parquet'` is executed
- **THEN** the rows are `('2024-07-01 12:00:00.123+00', '2024-07-01 12:00:00.123456+00', 'TIMESTAMP WITH TIME ZONE', 'TIMESTAMP WITH TIME ZONE')`, `('1970-01-01 00:00:00+00', '1969-12-31 23:59:59+00', 'TIMESTAMP WITH TIME ZONE', 'TIMESTAMP WITH TIME ZONE')`, `(NULL, NULL, 'TIMESTAMP WITH TIME ZONE', 'TIMESTAMP WITH TIME ZONE')` in that order

#### Scenario: Pruning over instants
- **WHEN** `SET TimeZone = 'Europe/Berlin'` and then `SELECT ts FROM 'testdata/zoned_pruning.parquet' WHERE ts < TIMESTAMPTZ '2024-03-01 00:00:00+00'` and `SELECT count(*) FROM 'testdata/zoned_pruning.parquet' WHERE ts <= TIMESTAMP '2024-01-01 01:00:00'` are executed
- **THEN** the first returns `('2024-01-01 01:00:00+01')` and the second `(1)`, neither reading the second row group

#### Scenario: Naive and zoned timestamps do not combine
- **WHEN** the query `SELECT * FROM 'testdata/zones_mixed/*.parquet'` is executed
- **THEN** an error with category `binding` is returned and its message contains `zones_mixed/a.parquet`, `zones_mixed/b.parquet` and `ts`
