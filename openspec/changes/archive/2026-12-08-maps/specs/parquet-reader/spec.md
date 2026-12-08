## ADDED Requirements

### Requirement: Parquet map columns
The system SHALL read a Parquet `MAP` column (a group annotated `MAP`, or
with the legacy converted type `MAP_KEY_VALUE`, holding one repeated
group of a `REQUIRED` key and an optional value) whose key and value are
of a type of "Parquet type mapping" as `MAP(K, V)` (see the `sql-types`
spec, "Map values"): a NULL map where the map is NULL, an empty map where
it has no entries, the entries in file order, and NULL values where a
value is NULL. A `REQUIRED` map is never NULL. A map whose key or value
is a list, a struct or a map SHALL stay an unsupported column, with a
message naming `MAP<LIST>`, `MAP<STRUCT>` or `MAP<MAP>`; so SHALL lists of
maps (`LIST<MAP>`) and structs holding maps (`STRUCT<MAP>`). Row-group
pruning SHALL NOT use map columns. The keys of a file are not checked
for uniqueness beyond what the format guarantees (a `REQUIRED` key is
never NULL).

Fixtures for this requirement and the `sql-types` map requirements (in
`testdata/`, Snappy): `maps.parquet`, columns `n INT64 REQUIRED`, `m` a
map of `STRING` to `INT32`, `i` a map of `INT64` to `STRING`, and `mn` a
map of `STRING` to a list of `INT32`, all `OPTIONAL`; rows (`n`, `m`,
`i`, `mn`): `(1, {a: 1, b: NULL}, {1: 'x'}, {k: [1]})`, `(2, NULL, {},
NULL)`, `(3, {}, {2: 'y', -1: "it's"}, {})`, `(4, {c: 3}, NULL, NULL)`.
`maps_long.parquet` (data pages v1) and `maps_long_v2.parquet` (v2):
column `n INT64 REQUIRED` and `m` a map of `STRING` to `INT64` over 5,000
rows in several pages and row groups: row `n` is NULL when `n` is a
multiple of 11, else has the keys `k0` ... `k(n mod 4 - 1)`, key `kj`
holding `n + j`, or NULL when `n + j` is a multiple of 7.

#### Scenario: Map columns
- **WHEN** the query `SELECT n, m, i FROM 'testdata/maps.parquet' ORDER BY n` is executed
- **THEN** the rows are `(1, '{''a''=1, ''b''=NULL}', '{1=''x''}')`, `(2, NULL, '{}')`, `(3, '{}', '{2=''y'', -1=''it''''s''}')`, `(4, '{''c''=3}', NULL)` in that order

#### Scenario: Lookups in filters
- **WHEN** the queries `SELECT n FROM 'testdata/maps.parquet' WHERE m['a'] = 1` and `SELECT n FROM 'testdata/maps.parquet' WHERE cardinality(i) = 0` are executed
- **THEN** the first returns `(1)` and the second `(2)`

#### Scenario: Maps with nested values stay unsupported
- **WHEN** the queries `SELECT mn FROM 'testdata/maps.parquet'` and `SELECT count(*) FROM 'testdata/maps.parquet'` are executed
- **THEN** the first fails with category `binding` and a message containing `mn` and `MAP<LIST>`, and the second returns `(4)`

#### Scenario: Maps over many pages
- **WHEN** the query `SELECT count(m) AS c, sum(cardinality(m)) AS e, count(m['k1']) AS k, sum(m['k2']) AS s FROM 'testdata/maps_long.parquet'` is executed, and the same query over `maps_long_v2.parquet`
- **THEN** both return `(4545, 6817, 1948, 2439026)`, as DuckDB 2.0.1 does (tested)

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
| a `MAP` of keys of type K and values of type V (see "Parquet map columns") | `MAP(K, V)` |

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
annotation on the wrong physical type or length, maps with nested keys or
values, lists of structs or maps, structs holding lists or maps, see
"Parquet struct columns" and "Parquet map columns") SHALL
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

### Requirement: Parquet list columns
The system SHALL read a Parquet `LIST` column whose elements are of a
type of "Parquet type mapping", or are themselves such lists, as `T[]`: a NULL
list where the list is NULL, the empty list `[]` where it has no
elements, and NULL elements where an element is NULL (see the `sql-types`
spec, "List values"). The system SHALL read the standard three-level form
(`<repetition> group <name> (LIST) { repeated group list { <repetition>
<element> } }`, whatever the names of the middle group and the element)
and the legacy forms of the Parquet format's backward-compatibility
rules whose elements are not structs: a `LIST` group whose repeated child
is a primitive field (the elements, `REQUIRED`), and a repeated primitive
field without a `LIST` annotation (a `REQUIRED` list of `REQUIRED`
elements). A `REQUIRED` list or element is never NULL. A list whose
elements are structs or maps, also through a repeated group with several
fields or one named `array` or `<name>_tuple`, SHALL stay an unsupported
column (see "Parquet type mapping"), with a message naming `LIST<STRUCT>`
or `LIST<MAP>`; a `MAP` column is read as a map (see "Parquet map
columns").

Fixtures for this requirement (in `testdata/`): `lists.parquet` (see the
`sql-types` spec, "List values"); `lists_legacy.parquet`, columns `n INT64
REQUIRED`, `two` an `OPTIONAL` `LIST` group whose repeated child is
`INT32`, and `bare` a repeated `INT32` without annotation; rows `(1, [1,
2], [1, 2])`, `(2, [], [])`, `(3, NULL, [3])`; `lists_unsupported.parquet`,
columns `n INT64 REQUIRED`, `ls` a list of structs `{a INT32}`, `m` a map
of `STRING` to `INT32`, and `l` a list of `INT32`; row `(1, [{a: 1}], {'k':
1}, [1])`.

#### Scenario: Every element type
- **WHEN** the query `SELECT n, i, s, nn, d, bb, r FROM 'testdata/lists.parquet'` is executed
- **THEN** the result rows are `(1, '[1, 2, 3]', '[''a'', ''b c'']', '[[1], [2, 3]]', '[''2024-01-15'', ''2024-02-29'']', '[''\xab'', ''\x'']', '[1]')`, `(2, '[]', '[]', '[]', '[]', '[]', '[]')`, `(3, NULL, NULL, NULL, NULL, NULL, '[2, 3]')`, `(4, '[NULL, -5]', '[NULL, ''it''''s'', '''']', '[NULL, [], [NULL]]', '[NULL]', '[NULL]', '[4]')` in that order (list text as in the `sql-types` spec, "List text")

#### Scenario: Legacy list forms
- **WHEN** the query `SELECT n, two, bare, typeof(two), typeof(bare) FROM 'testdata/lists_legacy.parquet'` is executed
- **THEN** the result rows are `(1, '[1, 2]', '[1, 2]', 'INTEGER[]', 'INTEGER[]')`, `(2, '[]', '[]', 'INTEGER[]', 'INTEGER[]')`, `(3, NULL, '[3]', 'INTEGER[]', 'INTEGER[]')` in that order

#### Scenario: Lists of structs stay unsupported
- **WHEN** the queries `SELECT ls FROM 'testdata/lists_unsupported.parquet'`, `SELECT m FROM 'testdata/lists_unsupported.parquet'` and `SELECT n, l FROM 'testdata/lists_unsupported.parquet'` are executed
- **THEN** the first fails with category `binding` and a message containing `ls` and `LIST<STRUCT>`, the second returns `('{''k''=1}')`, and the third returns `(1, '[1]')`

#### Scenario: Counting NULL lists
- **WHEN** the query `SELECT count(*) FROM 'testdata/lists_long.parquet' WHERE l IS NULL` is executed
- **THEN** the result is the single row `(455)`
