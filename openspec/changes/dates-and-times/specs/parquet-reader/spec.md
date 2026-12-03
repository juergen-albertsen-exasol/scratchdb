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
| `INT32` annotated as `TIME(MILLIS)`, `INT64` annotated as `TIME(MICROS)` or `TIME(NANOS)`, not adjusted to UTC; legacy `TIME_MILLIS`, `TIME_MICROS` without a logical type | `TIME` |
| `INT64` annotated as `TIMESTAMP(MILLIS)`, `TIMESTAMP(MICROS)` or `TIMESTAMP(NANOS)`, not adjusted to UTC; legacy `TIMESTAMP_MILLIS`, `TIMESTAMP_MICROS` without a logical type | `TIMESTAMP` |
| `INT96` (nanoseconds of the day and a Julian day, as Impala, Hive and old Spark write timestamps) | `TIMESTAMP` |

Unsigned integers become the next wider signed type, so every value stays
exact; scratchdb has no unsigned types (see the `sql-types` spec, "SQL type
names"). Times and timestamps in milliseconds become microseconds exactly;
in nanoseconds they are rounded to the nearest microsecond, a half rounding
up to the later instant (decided 2026-12-03; see the `sql-types` spec,
"Date and time text"). `INT96` values count as timestamps without a zone,
as in DuckDB 2.0.1 (tested). So do the legacy converted types, although the
Parquet format defines them as adjusted to UTC; step 5.3 revisits them. A `DATE` or `TIMESTAMP` value
outside the years 1 to 9999, or a `TIME` value outside `00:00:00` to
`24:00:00`, SHALL fail the query that reads it with category `execution`
and a message containing the column name and `out of range` (decided
2026-12-03). Times and timestamps adjusted to UTC (`isAdjustedToUTC=true`)
are not supported until step 5.3 reads them as `TIMESTAMP WITH TIME ZONE`
(decided 2026-12-03; DuckDB 2.0.1 reads them so, tested): a query using
such a column SHALL fail as described next, with a message that also
contains `WITH TIME ZONE`. An `OPTIONAL` column's missing values SHALL be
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
- **WHEN** the query `SELECT d FROM 'testdata/temporal.parquet'` is executed
- **THEN** the result rows are `('2024-01-15')`, `('0001-01-01')`, `(NULL)` in that order

#### Scenario: Unsupported column used
- **WHEN** the query `SELECT ts_utc FROM 'testdata/temporal.parquet'` is executed
- **THEN** an error with category `binding` is returned and its message contains `ts_utc`, `TIMESTAMP` and `WITH TIME ZONE`

#### Scenario: Unsupported column through star
- **WHEN** the query `SELECT * FROM 'testdata/temporal.parquet'` is executed
- **THEN** an error with category `binding` is returned and its message contains `ts_utc`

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

### Requirement: Parquet files from other writers
The system SHALL read the files of `apache/parquet-testing` listed below
(written by parquet-mr, Spark, Impala, Arrow C++ and arrow-rs) with the
values their `*_expect.csv` files or the project's documentation give, for
every column whose type "Parquet type mapping" supports. Columns of other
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
`nulls.snappy`, `page_v2_empty_compressed`, `rle_boolean_encoding` (all
`.parquet`) and the `*_expect.csv` files of the delta files; and the
`.parquet` files at the top level of `bad_data/`.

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
- **WHEN** the query `SELECT * FROM 'testdata/parquet-testing/nulls.snappy.parquet'` is executed
- **THEN** an error with category `binding` is returned and its message contains `b_struct`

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

### Requirement: Combining file schemas
When several files are read as one table, the table's columns SHALL be the
union of the files' columns, matched by name: a file's column matches the
table column of exactly the same name, otherwise the one table column whose
name equals it case-insensitively; if several table columns equal it
case-insensitively, binding SHALL fail with category `binding` and a message
containing both files' paths and the column name. A column SHALL keep the
spelling and position of its first occurrence (files in their read order).
In rows from a file without a column, the column SHALL be NULL. A column's
type SHALL be the common type of its types in the files, for the
combinations that lose no value: two integer types combine to the wider one
(`TINYINT`, `SMALLINT`, `INTEGER`, `BIGINT`); an integer type and a decimal,
or two decimals, combine to the decimal with scale `max(s1, s2)` and
`max(p1 - s1, p2 - s2)` integer digits, where an integer type counts as in
the `sql-types` spec ("Numeric types": `BIGINT` as `DECIMAL(19,0)`), if that
precision is at most 38; `REAL` and `DOUBLE` combine to `DOUBLE`; `DATE`
and `TIMESTAMP` combine to `TIMESTAMP`, a date becoming its midnight; equal
types combine to themselves. Any other combination (a floating-point type
with an integer or a decimal among them), including a column whose type
scratchdb cannot read in one file and can in another, SHALL fail with
category `binding` and a message containing both files' paths and the
column name, before any row is returned. A column of a type scratchdb
cannot read in every file it appears in stays a column that fails only when
a query uses it. Within one file, column names that differ only in case
remain separate columns.

Fixtures for this requirement (in `testdata/`):
- `evolve/2024.parquet`: `id INT32 REQUIRED`, `region STRING`,
  `amount DECIMAL(9,2)` (`INT32`); rows `(1, 'eu', 10.50)`,
  `(2, 'us', 20.00)`.
- `evolve/2025.parquet`: `id INT64 REQUIRED`, `Region STRING`,
  `amount DECIMAL(18,4)` (`INT64`), `currency STRING`; row
  `(3, 'eu', 5.1234, 'EUR')`.
- `clash/1.parquet`: `a INT32`, row `(1)`; `clash/2.parquet`: `a STRING`,
  row `('x')`.
- `ambiguous/1.parquet`: `Amount INT32`, `AMOUNT INT32`, row `(1, 2)`;
  `ambiguous/2.parquet`: `amount INT32`, row `(3)`.
- `widen_time/1.parquet`: `k DATE`, row `(2024-01-15)`;
  `widen_time/2.parquet`: `k TIMESTAMP(MICROS)` (not adjusted to UTC), row
  `(2024-01-16 10:00:00)`.
- `date_int/1.parquet`: `k DATE`, row `(2024-01-15)`;
  `date_int/2.parquet`: `k INT32`, row `(1)`.
- `wide_decimal/1.parquet`: `x DECIMAL(38,0)`, row `(1)`;
  `wide_decimal/2.parquet`: `x DECIMAL(38,10)`, row `(2)`.
- `widen/1.parquet`: `a INT8`, `f FLOAT`, `u UINT64`, row `(1, 0.5, 1)`;
  `widen/2.parquet`: `a INT16`, `f DOUBLE`, `u INT64`, row
  `(300, 2.5, -1)`; `widen/3.parquet`: `a INT32`, row `(70000)`.
- `float_int/1.parquet`: `x FLOAT`, row `(1.5)`; `float_int/2.parquet`:
  `x INT32`, row `(2)`.

#### Scenario: Added, widened and renamed-in-case columns
- **WHEN** the query `SELECT * FROM read_parquet('testdata/evolve/*.parquet')` is executed
- **THEN** the result has columns `id`, `region`, `amount`, `currency` and the rows `(1, 'eu', 10.5000, NULL)`, `(2, 'us', 20.0000, NULL)`, `(3, 'eu', 5.1234, 'EUR')` in that order

#### Scenario: Widened decimal column keeps the larger scale
- **WHEN** the query `SELECT CAST(amount AS VARCHAR) AS a FROM read_parquet('testdata/evolve/*.parquet') WHERE id = 2` is executed
- **THEN** the result is the single row `('20.0000')`

#### Scenario: Incompatible types
- **WHEN** the query `SELECT * FROM read_parquet('testdata/clash/*.parquet')` is executed
- **THEN** an error with category `binding` is returned and its message contains `clash/1.parquet`, `clash/2.parquet` and `a`

#### Scenario: Incompatible types also when the column is not used
- **WHEN** the query `SELECT 1 AS one FROM read_parquet('testdata/clash/*.parquet')` is executed
- **THEN** an error with category `binding` is returned and its message contains `clash/1.parquet` and `clash/2.parquet`

#### Scenario: Ambiguous name across files
- **WHEN** the query `SELECT * FROM read_parquet('testdata/ambiguous/*.parquet')` is executed
- **THEN** an error with category `binding` is returned and its message contains `ambiguous/1.parquet`, `ambiguous/2.parquet` and `amount`

#### Scenario: Decimals that need more than 38 digits
- **WHEN** the query `SELECT * FROM read_parquet('testdata/wide_decimal/*.parquet')` is executed
- **THEN** an error with category `binding` is returned and its message contains `wide_decimal/1.parquet`, `wide_decimal/2.parquet` and `x`

#### Scenario: Small, unsigned and float columns widen
- **WHEN** the query `SELECT a, f, u, typeof(a) AS ta, typeof(f) AS tf, typeof(u) AS tu FROM read_parquet('testdata/widen/*.parquet')` is executed
- **THEN** the rows are `(1, 0.5, 1, 'INTEGER', 'DOUBLE', 'DECIMAL(20,0)')`, `(300, 2.5, -1, 'INTEGER', 'DOUBLE', 'DECIMAL(20,0)')`, `(70000, NULL, NULL, 'INTEGER', 'DOUBLE', 'DECIMAL(20,0)')` in that order

#### Scenario: Dates and timestamps combine
- **WHEN** the queries `SELECT k, typeof(k) FROM read_parquet('testdata/widen_time/*.parquet')` and `SELECT * FROM read_parquet('testdata/date_int/*.parquet')` are executed
- **THEN** the first returns `('2024-01-15 00:00:00', 'TIMESTAMP')`, `('2024-01-16 10:00:00', 'TIMESTAMP')` in that order, and the second fails with category `binding` and a message containing `date_int/1.parquet`, `date_int/2.parquet` and `k`

#### Scenario: Floats and integers do not combine
- **WHEN** the query `SELECT * FROM read_parquet('testdata/float_int/*.parquet')` is executed
- **THEN** an error with category `binding` is returned and its message contains `float_int/1.parquet`, `float_int/2.parquet` and `x`

### Requirement: Row-group pruning
The system SHALL NOT read a row group (or a whole file) when the statistics
in the file's footer prove that no row of it satisfies the query's `WHERE`
condition; results SHALL be the same as when every row group is read.
Statistics SHALL be used for conditions of these forms on a column `c` and
a constant `k`: `c = k`, `c < k`, `c <= k`, `c > k`, `c >= k` (either side),
`c IS NULL`, `c IS NOT NULL`, `c BETWEEN k1 AND k2` (as `c >= k1 AND
c <= k2`), and `c IN (k1, ..., kn)` (skipping when every non-NULL `ki`
would skip as `c = ki`, so a list of only NULLs always skips), where
`c` may be converted only to a wider type of the same order (an integer to
a wider integer, a decimal or a double, a `REAL` to a `DOUBLE`, a `DATE` to
a `TIMESTAMP`); a conjunction (`AND`) SHALL skip a
row group when any of its parts does, a disjunction (`OR`) only when every
branch does. Other conditions (arithmetic or functions on a column, two
columns, `NOT`, `NOT BETWEEN`, `NOT IN`, `IN` with a non-constant item)
SHALL NOT skip row groups. A condition on `filename` of the
forms above SHALL skip whole files. The statistics used SHALL be a column
chunk's `min_value`, `max_value` and `null_count`; the deprecated `min` and
`max` SHALL be used only for `BOOLEAN` columns and for `INT32` and `INT64`
columns without an unsigned annotation (writers wrote them in signed order,
which is wrong for unsigned values); statistics of unsigned columns SHALL be
read as unsigned; a `REAL` or `DOUBLE` bound that is NaN SHALL NOT skip
anything, and -0.0 and +0.0 SHALL count as equal. Statistics of `DATE`,
`TIME` and `TIMESTAMP` columns SHALL be read in the column's unit and
converted as its values are (nanoseconds rounded); a bound outside the
type's range SHALL NOT skip anything. Statistics of `INT96` columns SHALL
NOT be used (their order is undefined in the Parquet format).

Fixtures for this requirement (in `testdata/`): `pruning.parquet`, 2,000 rows
in two row groups of 1,000, uncompressed, with statistics: `n INT64
REQUIRED` 0 to 1999 in order; `s STRING` `'v'` followed by `n` as five digits;
`d DOUBLE` `n * 0.5`; `x DECIMAL(38,10)` (`FIXED_LEN_BYTE_ARRAY`) equal to
`n`; `b BOOLEAN` `n < 1000`; `z INT32` `n` for `n < 1000`, else NULL; `t INT16` `n - 1000`; `u UINT32`
`n + 2147483648`; `ul UINT64` `n + 9223372036854775808`; `f FLOAT`
`n * 0.5`; `dt DATE` `2024-01-01` plus `n` days; `ts TIMESTAMP(MILLIS)` (not
adjusted to UTC) `2024-01-01 00:00:00` plus `n` hours; `tm TIME(MICROS)`
(not adjusted to UTC) `n` seconds after midnight. After
writing, the bytes of every column chunk of the second row group are
overwritten with `0xAB`, so reading any of them fails with category `io`,
while the footer and its statistics are intact. `garbage/good.parquet`
holds `n INT64` with rows `(1)`, `(2)`, `(3)`; `garbage/broken.parquet` has
the same schema and a valid footer, but its column chunk bytes are
overwritten with `0xAB`.

#### Scenario: Comparisons skip a row group
- **WHEN** the queries `SELECT n FROM 'testdata/pruning.parquet' WHERE n < 3` and `SELECT n FROM 'testdata/pruning.parquet' WHERE 3 > n` are executed
- **THEN** each returns `(0)`, `(1)`, `(2)` in that order

#### Scenario: Ranges skip a row group
- **WHEN** the query `SELECT n FROM 'testdata/pruning.parquet' WHERE n >= 5 AND n <= 7` is executed
- **THEN** the result rows are `(5)`, `(6)`, `(7)` in that order

#### Scenario: Every column type skips a row group
- **WHEN** the queries `SELECT n FROM 'testdata/pruning.parquet' WHERE s < 'v00002'`, `... WHERE d <= 0.5`, `... WHERE x = 1`, `... WHERE b = true AND n > 997` and `... WHERE z IS NOT NULL AND n > 997` (all over `'testdata/pruning.parquet'`) are executed
- **THEN** they return `(0)`, `(1)`; `(0)`, `(1)`; `(1)`; `(998)`, `(999)`; and `(998)`, `(999)` respectively

#### Scenario: BETWEEN and IN skip a row group
- **WHEN** the queries `SELECT n FROM 'testdata/pruning.parquet' WHERE n BETWEEN 5 AND 7`, `... WHERE n IN (2, 1)`, `... WHERE n IN (1, NULL)` and `... WHERE n IN (NULL)` (all over `'testdata/pruning.parquet'`) are executed
- **THEN** they return `(5)`, `(6)`, `(7)`; `(1)`, `(2)`; `(1)`; and zero rows respectively

#### Scenario: Negated and partial BETWEEN and IN read every row group
- **WHEN** the queries `SELECT n FROM 'testdata/pruning.parquet' WHERE n NOT BETWEEN 5 AND 1999`, `... WHERE n IN (1, 1500)` and `... WHERE n NOT IN (1000, 1999)` (all over `'testdata/pruning.parquet'`) are executed
- **THEN** each fails with category `io`

#### Scenario: A widened column skips a row group
- **WHEN** the query `SELECT n FROM 'testdata/pruning.parquet' WHERE n < 2.5` is executed
- **THEN** the result rows are `(0)`, `(1)`, `(2)` in that order

#### Scenario: OR skips only when every branch does
- **WHEN** the queries `SELECT n FROM 'testdata/pruning.parquet' WHERE n < 2 OR n > 1000000` and `SELECT n FROM 'testdata/pruning.parquet' WHERE n < 2 OR n = 1500` are executed
- **THEN** the first returns `(0)`, `(1)`, and the second fails with category `io`

#### Scenario: Other conditions read every row group
- **WHEN** the queries `SELECT n FROM 'testdata/pruning.parquet' WHERE n + 0 < 3`, `... WHERE NOT (n >= 3)` and `... WHERE n = 1500` (all over `'testdata/pruning.parquet'`) are executed
- **THEN** each fails with category `io`

#### Scenario: A condition on filename skips files
- **WHEN** the queries `SELECT n FROM read_parquet('testdata/garbage/*.parquet') WHERE filename = 'testdata/garbage/good.parquet'` and `SELECT n FROM read_parquet('testdata/garbage/*.parquet')` are executed
- **THEN** the first returns `(1)`, `(2)`, `(3)` in that order, and the second fails with category `io` and a message containing `broken.parquet`

#### Scenario: Date and time columns skip a row group
- **WHEN** the queries `SELECT n FROM 'testdata/pruning.parquet' WHERE dt < DATE '2024-01-03'`, `... WHERE ts < '2024-01-01 02:00'`, `... WHERE tm <= TIME '00:00:01'`, `... WHERE dt < TIMESTAMP '2024-01-02 12:00'` and `... WHERE dt BETWEEN '2023-12-01' AND '2024-01-02'` (all over `'testdata/pruning.parquet'`) are executed
- **THEN** each returns `(0)`, `(1)` in that order

#### Scenario: Small, unsigned and float columns skip a row group
- **WHEN** the queries `SELECT n FROM 'testdata/pruning.parquet' WHERE t < -998`, `... WHERE u < 2147483650`, `... WHERE ul <= 9223372036854775809` and `... WHERE f <= 0.5` (all over `'testdata/pruning.parquet'`) are executed
- **THEN** each returns `(0)`, `(1)` in that order

### Requirement: Partition value types
A partition column's type SHALL be inferred from its values in all paths,
leaving out NULL values (see "Partition value text") and files whose path
lacks the key:
- `BIGINT` when every value is an integer written as an optional `-`
  followed by `0` or by digits not starting with `0`, within the `BIGINT`
  range;
- `DATE` when every value is a date that exists, written as four digits,
  `-`, two digits, `-`, two digits (`2024-01-15`);
- `TIMESTAMP` when every value is such a date, optionally followed by one
  space or `T` and a time of two-digit hours, minutes and seconds
  (`10:30:00`, optionally with `.` and a fraction, as in `TIMESTAMP` text),
  and at least one value has a time; a value without one is its midnight;
- otherwise `VARCHAR`.
A column without any non-NULL value SHALL be `VARCHAR`. Inference SHALL use
the decoded values. Values SHALL be converted to the column's type exactly
(a `BIGINT` value is the integer written, a `DATE` the date written). This
follows DuckDB 2.0.1 (tested), except that DuckDB makes a column whose
values mix dates with and without a time `VARCHAR`, where scratchdb's
`TIMESTAMP` loses nothing.

Fixtures for this requirement (in `testdata/hive/types/`, each file with the
single column `id INT32` and one row): `int/n=-3/x.parquet` `(2)`,
`int/n=1/x.parquet` `(1)`, `int/n=__HIVE_DEFAULT_PARTITION__/x.parquet`
`(3)`; `zero/m=01/x.parquet` `(1)`, `zero/m=10/x.parquet` `(2)`;
`big/g=1/x.parquet` `(1)`, `big/g=99999999999999999999/x.parquet` `(2)`;
`dec/d=1.5/x.parquet` `(1)`, `dec/d=2/x.parquet` `(2)`;
`date/c=2024-01-15/x.parquet` `(1)`; `nulls/k=__HIVE_DEFAULT_PARTITION__/x.parquet` `(1)`;
`ts/t=2024-01-15 10%3A30%3A00/x.parquet` `(1)`, `ts/t=2024-01-16/x.parquet`
`(2)`; `baddate/c=2024-02-30/x.parquet` `(1)`,
`baddate/c=2024-02-28/x.parquet` `(2)`.

#### Scenario: Integers become BIGINT
- **WHEN** the query `SELECT id, n, n * 2 AS twice FROM 'testdata/hive/types/int/*/*.parquet'` is executed
- **THEN** the result columns are integers and the rows are `(2, -3, -6)`, `(1, 1, 2)`, `(3, NULL, NULL)` in that order

#### Scenario: Leading zeros, large numbers and decimals stay text
- **WHEN** the queries `SELECT m FROM 'testdata/hive/types/zero/*/*.parquet'`, `SELECT g FROM 'testdata/hive/types/big/*/*.parquet'` and `SELECT d FROM 'testdata/hive/types/dec/*/*.parquet'` are executed
- **THEN** each result column is text and they return `('01')`, `('10')`; `('1')`, `('99999999999999999999')`; and `('1.5')`, `('2')`, each in that order

#### Scenario: Dates become DATE
- **WHEN** the queries `SELECT c, typeof(c) FROM 'testdata/hive/types/date/*/*.parquet'` and `SELECT id FROM 'testdata/hive/types/date/*/*.parquet' WHERE c > '2024-01-01'` are executed
- **THEN** the first returns the single row `('2024-01-15', 'DATE')` and the second `(1)`

#### Scenario: Dates with times become TIMESTAMP
- **WHEN** the query `SELECT id, t, typeof(t) FROM 'testdata/hive/types/ts/*/*.parquet' ORDER BY id` is executed
- **THEN** the rows are `(1, '2024-01-15 10:30:00', 'TIMESTAMP')`, `(2, '2024-01-16 00:00:00', 'TIMESTAMP')` in that order

#### Scenario: Dates that do not exist stay text
- **WHEN** the query `SELECT c, typeof(c) FROM 'testdata/hive/types/baddate/*/*.parquet' ORDER BY id` is executed
- **THEN** the rows are `('2024-02-30', 'VARCHAR')`, `('2024-02-28', 'VARCHAR')` in that order

#### Scenario: Only NULL values
- **WHEN** the query `SELECT k, k IS NULL AS missing FROM 'testdata/hive/types/nulls/*/*.parquet'` is executed
- **THEN** the column `k` is text and the result is the single row `(NULL, true)`

#### Scenario: Comparing an integer partition with a number
- **WHEN** the query `SELECT id FROM 'testdata/hive/sales/**/*.parquet' WHERE year > 2024` is executed
- **THEN** the result is the single row `(3)`
