## ADDED Requirements

### Requirement: Parquet struct columns
The system SHALL read a Parquet group column without a `LIST` or `MAP`
annotation (a struct; `REQUIRED` or `OPTIONAL`, not repeated) whose
fields are of a type of "Parquet type mapping" or are themselves such
structs, as `STRUCT(...)` with the fields' names (spelling kept) and
types in schema order (see the `sql-types` spec, "Struct values"): a NULL
struct where the group is NULL (its definition level below the group's),
and NULL fields where a field is NULL. A `REQUIRED` struct or field is
never NULL. A struct holding a list or a map, a struct with a field of
an unsupported type, and a list of structs SHALL stay unsupported
columns, with messages naming `STRUCT<LIST>`, `STRUCT<MAP>`,
`STRUCT<...>` around the field's type, or `LIST<STRUCT>`. Files of a file
set SHALL combine struct columns only when their types are the same;
row-group pruning SHALL NOT use struct columns, nor a filter on their
fields.

Fixture for this requirement and the `sql-types` struct requirements (in
`testdata/`, Snappy): `structs.parquet`, columns `n INT64 REQUIRED`, `p`
an `OPTIONAL` struct `{x INT32 OPTIONAL, y STRING OPTIONAL}`, `q` a
`REQUIRED` struct `{a INT64 REQUIRED, inner OPTIONAL struct {d DATE
OPTIONAL}}`, and `sl` an `OPTIONAL` struct `{l list of INT32}`; rows
(`n`, `p`, `q`, `sl`): `(1, {x: 1, y: 'a'}, {a: 10, inner: {d:
2024-01-15}}, {l: [1]})`, `(2, NULL, {a: 20, inner: NULL}, NULL)`, `(3,
{x: NULL, y: NULL}, {a: 30, inner: {d: NULL}}, {l: NULL})`, `(4, {x: -4,
y: "it's"}, {a: 40, inner: {d: 2024-02-29}}, {l: []})`.

#### Scenario: Struct columns
- **WHEN** the query `SELECT n, p, q FROM 'testdata/structs.parquet' ORDER BY n` is executed
- **THEN** the rows are `(1, '{''x'': 1, ''y'': ''a''}', '{''a'': 10, ''inner'': {''d'': ''2024-01-15''}}')`, `(2, NULL, '{''a'': 20, ''inner'': NULL}')`, `(3, '{''x'': NULL, ''y'': NULL}', '{''a'': 30, ''inner'': {''d'': NULL}}')`, `(4, '{''x'': -4, ''y'': ''it''''s''}', '{''a'': 40, ''inner'': {''d'': ''2024-02-29''}}')` in that order

#### Scenario: Filters on fields
- **WHEN** the queries `SELECT n FROM 'testdata/structs.parquet' WHERE p.x > 0` and `SELECT n FROM 'testdata/structs.parquet' WHERE q.inner IS NULL` are executed
- **THEN** the first returns `(1)` and the second `(2)`

#### Scenario: Structs holding lists stay unsupported
- **WHEN** the queries `SELECT sl FROM 'testdata/structs.parquet'` and `SELECT count(*) FROM 'testdata/structs.parquet'` are executed
- **THEN** the first fails with category `binding` and a message containing `sl` and `STRUCT<LIST>`, and the second returns `(4)`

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
| `BYTE_ARRAY` or `FIXED_LEN_BYTE_ARRAY` without annotation | `BYTEA` |
| `DECIMAL(p,s)` on `INT32`, `INT64` or `FIXED_LEN_BYTE_ARRAY`, `p` ≤ 38 | `DECIMAL(p,s)` |
| `INT32` annotated as `DATE` | `DATE` |
| `INT32` annotated as `TIME(MILLIS)`, `INT64` annotated as `TIME(MICROS)` or `TIME(NANOS)`, adjusted to UTC or not; legacy `TIME_MILLIS`, `TIME_MICROS` without a logical type | `TIME` |
| `INT64` annotated as `TIMESTAMP(MILLIS)`, `TIMESTAMP(MICROS)` or `TIMESTAMP(NANOS)`, not adjusted to UTC | `TIMESTAMP` |
| `INT64` annotated as `TIMESTAMP(MILLIS)`, `TIMESTAMP(MICROS)` or `TIMESTAMP(NANOS)`, adjusted to UTC; legacy `TIMESTAMP_MILLIS`, `TIMESTAMP_MICROS` without a logical type | `TIMESTAMP WITH TIME ZONE` |
| `INT96` (nanoseconds of the day and a Julian day, as Impala, Hive and old Spark write timestamps) | `TIMESTAMP` |
| `FIXED_LEN_BYTE_ARRAY(16)` annotated as `UUID` | `UUID` |
| `FIXED_LEN_BYTE_ARRAY(12)` annotated with the converted type `INTERVAL` (months, days and milliseconds, each an unsigned 32-bit little-endian integer) | `INTERVAL` |
| a `LIST` of elements of type T (see "Parquet list columns") | `T[]` |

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
SQL NULL. A `UUID` column's 16 bytes are the UUID's bytes in order, so
the value text is their hexadecimal digits (see the `sql-types` spec,
"UUID type"), as DuckDB 2.0.1 reads them (tested). An `INTERVAL` column's
milliseconds become microseconds exactly; its months and days are kept
apart (see the `sql-types` spec, "Interval type"), as DuckDB 2.0.1 reads
them (tested). A month or day count above 2,147,483,647, which an
`INTERVAL` cannot hold, SHALL fail the query that reads it with category
`execution` and a message containing the column name and `out of range`.
Binary columns are `BYTEA` as in DuckDB 2.0.1 (tested), where they are
`BLOB`; their values are not checked for UTF-8. A column of any other type
(for example `FLOAT16`, `JSON`, `ENUM`, an integer, `UUID` or `INTERVAL`
annotation on the wrong physical type or length, maps, lists of structs or maps,
structs holding lists or maps, see "Parquet struct columns") SHALL
NOT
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
- `binary.parquet`: columns `n INT64 REQUIRED`, `b BYTE_ARRAY` and `f
  FIXED_LEN_BYTE_ARRAY(4)`, both without annotation and `OPTIONAL`; rows
  `(1, 0x00ff, 0xdeadbeef)`, `(2, empty, 0x00000001)`, `(3, 0x616263,
  0x61626364)`, `(4, NULL, NULL)`; the bytes `0xff 0xfe` (not UTF-8) are
  the first value of a second `BYTE_ARRAY` column `raw` (`OPTIONAL`), whose
  other values are NULL.
- `numeric.parquet`: columns `t INT8`, `s INT16`, `ut UINT8`, `us UINT16`,
  `ui UINT32`, `ul UINT64` (each `INT32`, or `INT64` for `ul`, with its
  integer annotation) and `f FLOAT`, all `OPTIONAL`; rows
  `(-128, -32768, 0, 0, 0, 0, -3.4028235e38)`,
  `(127, 32767, 255, 65535, 4294967295, 18446744073709551615, 1.1)` and a
  row of NULLs in every column.
- `uuid.parquet`: columns `n INT64 REQUIRED` and `u` (`OPTIONAL`
  `FIXED_LEN_BYTE_ARRAY(16)` annotated as `UUID`); rows `(1,
  a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11)`, `(2,
  00000000-0000-0000-0000-000000000000)`, `(3,
  ffffffff-ffff-ffff-ffff-ffffffffffff)`, `(4, NULL)`, `(5,
  a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11)`.
- `interval.parquet`: columns `n INT64 REQUIRED` and `iv` (`OPTIONAL`
  `FIXED_LEN_BYTE_ARRAY(12)` with the converted type `INTERVAL`); rows (as
  months, days, milliseconds) `(1, 1, 2, 3000)`, `(2, 0, 0, 0)`, `(3, 14,
  0, 86400000)`, `(4, 0, 0, 4294967295)`, `(5, NULL)`.
- `interval_range.parquet`: as `interval.parquet` with the rows `(1, 1,
  0, 0)` and `(2, 2147483648, 0, 0)`.
- `testdata/writers/duckdb_extra.parquet` (see "Parquet files from other
  writers"): `UUID` and `INTERVAL` columns written by DuckDB.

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

#### Scenario: Binary columns
- **WHEN** the queries `SELECT n, b, f FROM 'testdata/binary.parquet'` and `SELECT typeof(b), typeof(f), raw FROM 'testdata/binary.parquet' WHERE n = 1` are executed
- **THEN** the first returns `(1, '\x00ff', '\xdeadbeef')`, `(2, '\x', '\x00000001')`, `(3, '\x616263', '\x61626364')`, `(4, NULL, NULL)` in that order, and the second `('BYTEA', 'BYTEA', '\xfffe')`

#### Scenario: UUID columns
- **WHEN** the queries `SELECT n, u, typeof(u) FROM 'testdata/uuid.parquet'` and `SELECT u, count(*) AS c FROM 'testdata/uuid.parquet' GROUP BY u ORDER BY u` are executed
- **THEN** the first returns `(1, 'a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11', 'UUID')`, `(2, '00000000-0000-0000-0000-000000000000', 'UUID')`, `(3, 'ffffffff-ffff-ffff-ffff-ffffffffffff', 'UUID')`, `(4, NULL, 'UUID')`, `(5, 'a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11', 'UUID')` in that order, and the second `('00000000-0000-0000-0000-000000000000', 1)`, `('a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11', 2)`, `('ffffffff-ffff-ffff-ffff-ffffffffffff', 1)`, `(NULL, 1)` in that order

#### Scenario: UUID columns in conditions
- **WHEN** the query `SELECT n FROM 'testdata/uuid.parquet' WHERE u = 'A0EEBC99-9C0B-4EF8-BB6D-6BB9BD380A11' OR u > 'f0000000-0000-0000-0000-000000000000'` is executed
- **THEN** the result rows are `(1)`, `(3)`, `(5)` in that order

#### Scenario: UUID annotation on the wrong physical type
- **WHEN** the query `SELECT int32_uuid FROM 'testdata/parquet-testing/int32_with_uuid_logical_type.parquet'` is executed
- **THEN** an error with category `binding` is returned and its message contains `int32_uuid` and `UUID`

#### Scenario: Interval columns
- **WHEN** the queries `SELECT n, iv, typeof(iv) FROM 'testdata/interval.parquet'` and `SELECT n FROM 'testdata/interval.parquet' WHERE iv > INTERVAL '1 month' ORDER BY iv` are executed
- **THEN** the first returns `(1, '1 month 2 days 00:00:03', 'INTERVAL')`, `(2, '00:00:00', 'INTERVAL')`, `(3, '1 year 2 months 24:00:00', 'INTERVAL')`, `(4, '1193:02:47.295', 'INTERVAL')`, `(5, NULL, 'INTERVAL')` in that order, and the second `(1)`, `(4)`, `(3)` in that order

#### Scenario: Interval parts beyond the range
- **WHEN** the queries `SELECT iv FROM 'testdata/interval_range.parquet'` and `SELECT count(*) FROM 'testdata/interval_range.parquet'` are executed
- **THEN** the first fails with category `execution` and a message containing `iv` and `out of range`; the second returns `(2)`

#### Scenario: UUID and interval columns from DuckDB
- **WHEN** the queries `SELECT id, u, iv FROM 'testdata/writers/duckdb_extra.parquet' WHERE id IN (0, 1, 3, 49) ORDER BY id` and `SELECT count(u), count(DISTINCT u), min(u), max(u), count(iv), max(iv) FROM 'testdata/writers/duckdb_extra.parquet'` are executed
- **THEN** the first returns `(0, 'cfcd2084-95d5-65ef-66e7-dff9f98764da', '00:00:00')`, `(1, 'c4ca4238-a0b9-2382-0dcc-509a6f75849b', '1 month 3 days 00:00:01.001')`, `(3, NULL, NULL)`, `(49, 'f457c545-a9de-d88f-18ec-ee47145a72c0', '4 years 1 month 147 days 00:00:49.049')` in that order, and the second `(43, 43, '02e74f10-e032-7ad8-68d1-38f2b4fdd6f0', 'f7177163-c833-dff4-b38f-c8d2872f1ec6', 43, '4 years 1 month 147 days 00:00:49.049')`

#### Scenario: Binary columns in conditions
- **WHEN** the query `SELECT n FROM 'testdata/binary.parquet' WHERE b = 'abc' OR f = X'00000001'` is executed
- **THEN** the result rows are `(2)`, `(3)` in that order

### Requirement: Parquet files from other writers
The system SHALL read the files of `apache/parquet-testing` listed below
(written by parquet-mr, Spark, Impala, Arrow C++ and arrow-rs) with the
values their `*_expect.csv` files or the project's documentation give, and
the files of `testdata/writers/` (written by DuckDB, Polars, arrow-rs and
Spark) with the values they were written with, for every column whose type
"Parquet type mapping" supports. Columns of other
types fail on use with category `binding`, as for any file. A damaged file
SHALL either return correct rows or fail with category `io` (or `binding`
for an unsupported column type), and SHALL never end the process.

Fixtures for this requirement are copies of `apache/parquet-testing` files in
`testdata/parquet-testing/` (origin, commit and licence in
`testdata/README.md`): from `data/`, `alltypes_dictionary`, `alltypes_plain`,
`alltypes_plain.snappy`, `byte_stream_split.zstd`,
`byte_stream_split_extended.gzip`, `concatenated_gzip_members`,
`datapage_v2.snappy`, `datapage_v2_empty_datapage.snappy`,
`delta_binary_packed`, `delta_byte_array`, `delta_encoding_optional_column`,
`delta_encoding_required_column`, `delta_length_byte_array`,
`dict-page-offset-zero`, `empty_data_pages_v1`, `empty_data_pages_v2`,
`fixed_length_decimal`, `fixed_length_decimal_legacy`, `int32_decimal`,
`int32_with_null_pages`, `int64_decimal`, `nation.dict-malformed`,
`nulls.snappy`, `page_v2_empty_compressed`, `rle_boolean_encoding`,
`hadoop_lz4_compressed`, `hadoop_lz4_compressed_larger`,
`non_hadoop_lz4_compressed`, `int32_with_uuid_logical_type`,
`int96_from_spark` (all `.parquet`) and the `*_expect.csv` files of the
delta files; and the `.parquet` files at the top level of `bad_data/`.

The files of `testdata/writers/` are written once by `scripts/writers.py`
(pyarrow 26.0.1, DuckDB 2.0.1, Polars 2.2.0, DataFusion 55.0.0 with
arrow-rs, pyspark 4.3.0 with parquet-java; Spark's session time zone UTC)
and checked in. Each holds the same 50 rows: `id` 0 to 49, and, NULL where
`id % 7 = 3` and otherwise computed from `id` (`i`): `b BOOLEAN` (`i` even),
`i8 TINYINT` (`i % 100 - 50`), `i16 SMALLINT` (`i * 300 - 7000`), `i32
INTEGER` (`i * 100000 - 2000000`), `i64 BIGINT` (`i * 10^12 - 10^13`),
`f32 REAL` (`i / 4`), `f64 DOUBLE` (`i / 8`), `dec DECIMAL(9,2)` (`(i *
1234 - 30000) / 100`), `decw DECIMAL(30,4)` (`(i * 10^20 + 1) / 10^4`), `s
VARCHAR` (`'str'`, `i % 5`, then `i % 20` times `x`), `bin BYTEA` (the
bytes `i`, 0, 255), `d DATE` (2020-01-01 plus `i * 37` days), `ts`
(2021-03-04 05:06:07 plus `i * 12345` seconds and `i * 17`
microseconds, without time zone), `tstz` (2021-03-04 05:06:07 UTC plus `i
* 5` hours, adjusted to UTC), `t TIME` (`i % 24` hours, `i % 60` minutes,
`i * 7 % 60` seconds, `i` milliseconds; not in Spark's files, Spark has no
time type) and `l BIGINT[]` (the empty list where `i % 5 = 0`, otherwise
the first `i % 3 + 1` of `i`, NULL, `i + 1`). The files:
- `duckdb_snappy` (DuckDB's default), `duckdb_brotli`, `duckdb_v2`
  (DuckDB's `PARQUET_VERSION v2`: data page v2, `DELTA_BINARY_PACKED`,
  `DELTA_LENGTH_BYTE_ARRAY`, `BYTE_STREAM_SPLIT`), and `duckdb_extra`:
  `id`, and, NULL where `id % 7 = 3`, `u UUID` (the MD5 digest of `id`'s
  text as a UUID) and `iv INTERVAL` (`id` months, `id * 3` days and `id *
  1001` milliseconds);
- `polars_zstd` (Polars's default), `polars_brotli`, `polars_lz4` (written
  as `LZ4_RAW`), `polars_small_groups` (row groups of 8 rows, pages of 64
  bytes: 7 row groups);
- `arrowrs_snappy`, `arrowrs_brotli`, `arrowrs_lz4` (the deprecated `LZ4`
  codec, Hadoop framing);
- `spark_snappy` (Spark's default: `ts` and `tstz` as `INT96`),
  `spark_lz4` (`LZ4`, Hadoop framing), `spark_millis` (`ts` and `tstz` as
  `TIMESTAMP(MILLIS)` adjusted to UTC, truncated to milliseconds),
  `spark_legacy` (Spark's `writeLegacyFormat`: `PLAIN_DICTIONARY`,
  two-level lists, decimals as `FIXED_LEN_BYTE_ARRAY`).

#### Scenario: The same values from every writer
- **WHEN** the session's time zone is `UTC` and, for each file of `testdata/writers/` except `duckdb_extra.parquet`, the query `SELECT count(*), count(b), sum(CASE WHEN b THEN 1 ELSE 0 END), sum(i8), sum(i16), sum(i32), sum(i64), sum(f32), sum(f64), sum(dec), sum(decw), min(s), max(s), sum(length(s)), sum(length(bin)), min(d), max(d), CAST(min(ts) AS VARCHAR), CAST(max(ts) AS VARCHAR), count(l), sum(length(CAST(l AS VARCHAR))) FROM <file>` is executed
- **THEN** each returns `(50, 43, 22, -1093, 16100, 19700000, 627000000000000, 264.25, 132.125, 143.38, 10570000000000000000.0043, 'str0', 'str4xxxxxxxxxxxxxxxxxxx', 529, 129, '2020-01-01', '2024-12-18', '2021-03-04 05:06:07', '2021-03-11 05:07:52.000833', 43, 335)`, except `spark_millis.parquet`, whose two timestamp texts are `'2021-03-04 05:06:07+00'` and `'2021-03-11 05:07:52+00'`

#### Scenario: Rows from a writer's file
- **WHEN** the session's time zone is `UTC` and the query `SELECT id, b, i8, f32, dec, decw, s, bin, d, ts, tstz, t, l FROM <file> WHERE id IN (0, 3, 49) ORDER BY id` is executed for `testdata/writers/duckdb_snappy.parquet`, `polars_zstd.parquet` and `arrowrs_lz4.parquet`
- **THEN** each returns `(0, true, -50, 0.0, -300.00, 0.0001, 'str0', '\x0000ff', '2020-01-01', '2021-03-04 05:06:07', '2021-03-04 05:06:07+00', '00:00:00', '[]')`, `(3, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL)`, `(49, false, -1, 12.25, 304.66, 490000000000000000.0001, 'str4xxxxxxxxx', '\x3100ff', '2024-12-18', '2021-03-11 05:07:52.000833', '2021-03-14 10:06:07+00', '01:49:43.049', '[49, NULL]')` in that order

#### Scenario: Spark's timestamps
- **WHEN** the session's time zone is `UTC` and the queries `SELECT id, ts, tstz, typeof(ts), typeof(tstz) FROM 'testdata/writers/spark_snappy.parquet' WHERE id IN (1, 49) ORDER BY id` and the same over `spark_millis.parquet` are executed
- **THEN** the first returns `(1, '2021-03-04 08:31:52.000017', '2021-03-04 10:06:07', 'TIMESTAMP', 'TIMESTAMP')`, `(49, '2021-03-11 05:07:52.000833', '2021-03-14 10:06:07', 'TIMESTAMP', 'TIMESTAMP')` in that order (`INT96`), and the second `(1, '2021-03-04 08:31:52+00', '2021-03-04 10:06:07+00', 'TIMESTAMP WITH TIME ZONE', 'TIMESTAMP WITH TIME ZONE')`, `(49, '2021-03-11 05:07:52+00', '2021-03-14 10:06:07+00', 'TIMESTAMP WITH TIME ZONE', 'TIMESTAMP WITH TIME ZONE')` in that order

#### Scenario: Pruning with Polars's statistics
- **WHEN** the query `SELECT count(*), sum(id) FROM 'testdata/writers/polars_small_groups.parquet' WHERE i32 > 1500000 OR s = 'str3'` is executed
- **THEN** the result is `(12, 512)`, as DuckDB 2.0.1 returns (tested)

#### Scenario: INT96 timestamps beyond the range from Spark
- **WHEN** the queries `SELECT a FROM 'testdata/parquet-testing/int96_from_spark.parquet'` and `SELECT count(*) FROM 'testdata/parquet-testing/int96_from_spark.parquet'` are executed
- **THEN** the first fails with category `execution` and a message containing `a` and `out of range` (a value in the year 290000; DuckDB 2.0.1 fails too, tested), and the second returns `(6)`

#### Scenario: Delta-encoded integers from parquet-mr
- **WHEN** the query `SELECT bitwidth0, bitwidth1, bitwidth63, bitwidth64, int_value FROM 'testdata/parquet-testing/delta_binary_packed.parquet' WHERE int_value = -2070986743 OR int_value = 697406929` is executed
- **THEN** the result rows are `(6374628540732951412, 0, 0, 0, -2070986743)`, `(6374628540732951412, -104, 5110441496851123501, -204551969942868992, 697406929)` in that order

#### Scenario: Delta-encoded strings from parquet-mr
- **WHEN** the queries `SELECT FRUIT FROM 'testdata/parquet-testing/delta_length_byte_array.parquet' WHERE FRUIT = 'apple_banana_mango0' OR FRUIT = 'apple_banana_mango998001'` and `SELECT c_customer_id, c_salutation, c_login, c_email_address FROM 'testdata/parquet-testing/delta_byte_array.parquet' WHERE c_customer_id = 'AAAAAAAAIODAAAAA' OR c_customer_id = 'AAAAAAAABAAAAAAA'` are executed
- **THEN** the first returns `('apple_banana_mango0')`, `('apple_banana_mango998001')` and the second `('AAAAAAAAIODAAAAA', 'Sir', NULL, 'Mark.Bailey@rg9qCNVJ0s7qeY.com')`, `('AAAAAAAABAAAAAAA', 'Mr.', NULL, 'Javier.Lewis@VFAxlnZEvOx.org')`, each in that order

#### Scenario: Delta encodings in optional and required columns
- **WHEN** the queries `SELECT c_customer_sk, c_birth_year, c_first_name, c_email_address FROM 'testdata/parquet-testing/delta_encoding_optional_column.parquet' WHERE c_customer_sk = 100 OR c_customer_sk = 1` and `SELECT "c_customer_sk:", "c_birth_year:", "c_first_name:" FROM 'testdata/parquet-testing/delta_encoding_required_column.parquet' WHERE "c_customer_sk:" = 100 OR "c_customer_sk:" = 1` are executed
- **THEN** the first returns `(100, 1958, 'Jeannette', 'Jeannette.Johnson@8BvSqgp.com')`, `(1, 1936, 'Javier', 'Javier.Lewis@VFAxlnZEvOx.org')` and the second `(100, 1958, 'Jeannette')`, `(1, 1936, 'Javier')`, each in that order

#### Scenario: Byte-stream-split columns agree with plain ones
- **WHEN** the query `SELECT double_plain, int32_plain, int64_plain, decimal_plain FROM 'testdata/parquet-testing/byte_stream_split_extended.gzip.parquet' WHERE double_byte_stream_split <> double_plain OR int32_byte_stream_split <> int32_plain OR int64_byte_stream_split <> int64_plain OR decimal_byte_stream_split <> decimal_plain OR int32_plain = 24191 OR int32_plain = 10300` is executed
- **THEN** the result rows are `(9.82038858616854, 24191, 293650000000, 1003.858)`, `(8.225037940357872, 10300, 836245000000, 1079.493)` in that order

#### Scenario: Byte-stream-split doubles with zstd
- **WHEN** the query `SELECT f64 FROM 'testdata/parquet-testing/byte_stream_split.zstd.parquet' WHERE f64 > 2.3 OR f64 < -2.5` is executed
- **THEN** the result rows are `(-2.659172237996741)`, `(-2.7396771671895563)`, `(2.4124536795437486)`, `(-2.655619092974933)`, `(2.6962240525635797)`, `(-2.5591846663440965)`, `(-3.0461430547999266)` in that order

#### Scenario: RLE-encoded booleans with gzip
- **WHEN** the query `SELECT datatype_boolean FROM 'testdata/parquet-testing/rle_boolean_encoding.parquet'` is executed
- **THEN** the result has 68 rows, 36 `true`, 26 `false` and 6 NULL, beginning with `(true)`, `(false)`, `(NULL)`, `(true)`, `(true)`, `(false)`, `(false)`, `(true)`

#### Scenario: Impala files with dictionary encoding
- **WHEN** the query `SELECT id, bool_col, tinyint_col, int_col, bigint_col, double_col FROM 'testdata/parquet-testing/alltypes_plain.parquet'` is executed
- **THEN** the result rows are `(4, true, 0, 0, 0, 0.0)`, `(5, false, 1, 1, 10, 10.1)`, `(6, true, 0, 0, 0, 0.0)`, `(7, false, 1, 1, 10, 10.1)`, `(2, true, 0, 0, 0, 0.0)`, `(3, false, 1, 1, 10, 10.1)`, `(0, true, 0, 0, 0, 0.0)`, `(1, false, 1, 1, 10, 10.1)` in that order, and the same query over `alltypes_dictionary.parquet` returns `(0, true, 0, 0, 0, 0.0)`, `(1, false, 1, 1, 10, 10.1)`

#### Scenario: Data page version 2 from parquet-mr
- **WHEN** the query `SELECT a, b, c, d FROM 'testdata/parquet-testing/datapage_v2.snappy.parquet'` is executed
- **THEN** the result rows are `('abc', 1, 2.0, true)`, `('abc', 2, 3.0, true)`, `('abc', 3, 4.0, true)`, `(NULL, 4, 5.0, false)`, `('abc', 5, 2.0, true)` in that order

#### Scenario: Empty pages
- **WHEN** the queries `SELECT int64 FROM 'testdata/parquet-testing/empty_data_pages_v1.parquet'`, the same over `empty_data_pages_v2.parquet`, and `SELECT integer_column FROM 'testdata/parquet-testing/page_v2_empty_compressed.parquet'` are executed
- **THEN** the first two each return `(1)`, `(2)`, `(3)` in that order, and the third returns 10 rows, each `(NULL)`

#### Scenario: Pages of only NULLs
- **WHEN** the query `SELECT int32_field FROM 'testdata/parquet-testing/int32_with_null_pages.parquet' WHERE int32_field = -2136906554 OR int32_field = 2145722375` is executed
- **THEN** the result has two rows, `(-2136906554)` and `(2145722375)`, in file order

#### Scenario: Dictionary page offset of zero
- **WHEN** the query `SELECT l_partkey FROM 'testdata/parquet-testing/dict-page-offset-zero.parquet'` is executed
- **THEN** the result has 39 rows, each `(1552)`

#### Scenario: Decimals from Spark
- **WHEN** the query `SELECT value FROM 'testdata/parquet-testing/int32_decimal.parquet' WHERE value = 1 OR value = 24` and the same over `int64_decimal.parquet`, `fixed_length_decimal.parquet` and `fixed_length_decimal_legacy.parquet` are executed
- **THEN** each returns `(1.00)`, `(24.00)` in that order

#### Scenario: Truncated data page metadata from an old writer
- **WHEN** the query `SELECT nation_key, region_key FROM 'testdata/parquet-testing/nation.dict-malformed.parquet' WHERE nation_key = 0 OR nation_key = 24` is executed
- **THEN** the result rows are `(0, 0)`, `(24, 1)` in that order

#### Scenario: Struct column from another writer
- **WHEN** the query `SELECT b_struct, typeof(b_struct) AS t FROM 'testdata/parquet-testing/nulls.snappy.parquet' LIMIT 2` is executed
- **THEN** the result rows are `('{''b_c_int'': NULL}', 'STRUCT(b_c_int INTEGER)')` twice

#### Scenario: Corrupt file metadata from another writer
- **WHEN** the query `SELECT * FROM 'testdata/parquet-testing/bad_data/PARQUET-1481.parquet'` is executed
- **THEN** an error with category `io` is returned and its message contains `PARQUET-1481.parquet`

#### Scenario: Damaged files never end the process
- **WHEN** every column of a supported type in every file under `testdata/parquet-testing/bad_data/` is queried on its own (`SELECT <column> FROM '<file>'`)
- **THEN** each query returns rows or fails with category `io`, and the session stays usable for the next query

#### Scenario: Float columns from Impala and Arrow C++
- **WHEN** the queries `SELECT id, float_col FROM 'testdata/parquet-testing/alltypes_plain.parquet' WHERE id IN (0, 1)`, `SELECT count(*), min(f32), max(f32) FROM 'testdata/parquet-testing/byte_stream_split.zstd.parquet'` and `SELECT count(*), sum(CASE WHEN float_plain <> float_byte_stream_split THEN 1 ELSE 0 END), min(float_plain), max(float_plain) FROM 'testdata/parquet-testing/byte_stream_split_extended.gzip.parquet'` are executed
- **THEN** the first returns `(0, 0.0)`, `(1, 1.1)` in that order, the second `(300, -2.7725928, 2.3831449)`, and the third `(200, 0, 7.4333415, 12.905067)`

#### Scenario: INT96 timestamps from Impala
- **WHEN** the queries `SELECT id, timestamp_col FROM 'testdata/parquet-testing/alltypes_plain.parquet' WHERE id IN (0, 1, 7)` and `SELECT id, timestamp_col, typeof(timestamp_col) FROM 'testdata/parquet-testing/alltypes_dictionary.parquet'` are executed
- **THEN** the first returns `(7, '2009-04-01 00:01:00')`, `(0, '2009-01-01 00:00:00')`, `(1, '2009-01-01 00:01:00')` in that order, and the second `(0, '2009-01-01 00:00:00', 'TIMESTAMP')`, `(1, '2009-01-01 00:01:00', 'TIMESTAMP')` in that order

#### Scenario: Unsigned 64-bit column in concatenated gzip members
- **WHEN** the query `SELECT count(*), min(long_col), max(long_col), typeof(max(long_col)) FROM 'testdata/parquet-testing/concatenated_gzip_members.parquet'` is executed
- **THEN** the row is `(513, 1, 513, 'DECIMAL(20,0)')`
