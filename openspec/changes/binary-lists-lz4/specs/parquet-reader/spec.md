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
SQL NULL. Binary columns are `BYTEA` as in DuckDB 2.0.1 (tested), where they are
`BLOB`; their values are not checked for UTF-8. A column of any other type
(for example `FLOAT16`, `UUID`, `JSON`, `ENUM`, an integer annotation on
the wrong physical type, structs, maps, lists of structs or maps) SHALL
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

#### Scenario: Binary columns in conditions
- **WHEN** the query `SELECT n FROM 'testdata/binary.parquet' WHERE b = 'abc' OR f = X'00000001'` is executed
- **THEN** the result rows are `(2)`, `(3)` in that order

### Requirement: Parquet encodings and codecs
The system SHALL read, in files with any number of row groups and any number
of pages per column chunk:

- data pages of format version 1 and version 2, including pages without
  values and version 2 pages whose compressed section is empty;
- definition and repetition levels in the `RLE`/bit-packed hybrid
  encoding, for flat columns and for list columns of any depth (see
  "Parquet list columns"), with a row's values in one page or, in pages
  of version 1, spread over several;
- the value encodings `PLAIN`; `PLAIN_DICTIONARY` and `RLE_DICTIONARY`
  (with the column chunk's dictionary page, also when the chunk's later
  pages switch to another encoding); `RLE` for `BOOLEAN`;
  `DELTA_BINARY_PACKED` for `INT32` and `INT64`; `DELTA_LENGTH_BYTE_ARRAY`
  for `BYTE_ARRAY`; `DELTA_BYTE_ARRAY` for `BYTE_ARRAY` and
  `FIXED_LEN_BYTE_ARRAY`; `BYTE_STREAM_SPLIT` for `INT32`, `INT64`,
  `DOUBLE` and `FIXED_LEN_BYTE_ARRAY`; each for every column type of
  "Parquet type mapping" stored in those physical types, list elements
  included;
- pages that are uncompressed or compressed with Snappy, gzip, zstd or
  `LZ4_RAW` (LZ4 blocks without framing), including gzip pages of several
  members and zstd pages of several frames. `LZ4_RAW` is read by
  scratchdb's own decoder (decided 2026-12-02).

Page checksums (CRC32) SHALL be ignored. A file that needs anything else to
answer the query (the deprecated `BIT_PACKED` level encoding, an encoding the
reader does not know such as `ALP`, an encoding used for a physical type it
does not apply to, or another compression codec: Brotli, the deprecated
Hadoop-framed `LZ4`, or LZO) SHALL fail with category `io` and a message containing the
file path and the name of the encoding, page type or codec.

Fixtures for this requirement (in `testdata/`):
- `people_uncompressed.parquet`: as `people.parquet`, uncompressed.
- `many_rows.parquet`: columns `n INT64 REQUIRED` with values 0 to 4999 in
  order and `s STRING`, which is NULL where `n` is a multiple of 7 and
  otherwise `'value '` followed by `n` and, where `n` is a multiple of 3,
  `' with a long tail'`; written in row groups of 3,000 rows with pages of
  about 1 KiB, Snappy.
- `people_dictionary.parquet`: as `people.parquet`, dictionary-encoded.
- `people_gzip.parquet`, `people_zstd.parquet`: as `people.parquet`,
  compressed with gzip and zstd.
- `people_brotli.parquet`: as `people.parquet`, compressed with Brotli.
- `people_lz4.parquet`: as `people.parquet`, compressed with `LZ4_RAW`.
- `lists_long.parquet`: columns `n INT64 REQUIRED` with values 0 to 4999
  in order and `l` a list of `INT64` (list and elements `OPTIONAL`), NULL
  where `n` is a multiple of 11 and otherwise the `n % 7` values `n`,
  `n + 1`, ... (the empty list where `n % 7 = 0`); row groups of 3,000
  rows, pages of about 1 KiB, data page v1, Snappy.
- `lists_long_v2.parquet`: as `lists_long.parquet`, data page v2, zstd.
- `lists_long_lz4.parquet`: as `lists_long.parquet`, compressed with
  `LZ4_RAW`.
- `unknown_encoding.parquet`: as `people_uncompressed.parquet`, with the
  encoding of the `name` column's data page changed to `ALP` (10).
- `encodings.parquet`: 1,000 rows in row groups of 600 rows and pages of
  about 4 KiB, data page v1, Snappy. Column `n INT64 REQUIRED` holds 0 to
  999 in order; every other column is `OPTIONAL`, written `PLAIN` when its
  name has no suffix, and otherwise with the encoding its suffix names
  (`_dict` dictionary, `_delta` `DELTA_BINARY_PACKED`, `_dlba`
  `DELTA_LENGTH_BYTE_ARRAY`, `_dba` `DELTA_BYTE_ARRAY`, `_bss`
  `BYTE_STREAM_SPLIT`, `_rle` `RLE`). Columns with the same stem hold the
  same values:
  - `i`, `i_delta`, `i_bss`, `i_dict` (`INT32`): NULL where `n % 11 = 0`;
    -2147483648 for `n = 1`, 2147483647 for `n = 2`; otherwise
    `(n * 7919) % 20011 - 10005`.
  - `l`, `l_delta`, `l_bss`, `l_dict` (`INT64`): NULL where `n % 13 = 0`;
    -9223372036854775808 for `n = 1`, 9223372036854775807 for `n = 2`;
    otherwise `((n * 7919) % 20011 - 10005) * 1000000007`.
  - `d`, `d_bss`, `d_dict` (`DOUBLE`): NULL where `n % 17 = 0`, otherwise
    `n * 0.25 - 100`.
  - `s`, `s_dlba`, `s_dba`, `s_dict` (`STRING`): NULL where `n % 7 = 0`;
    `''` for `n = 4`; otherwise `'customer-'`, then `n / 3` (integer
    division) as five digits with leading zeros, then `''`, `'-x'` or
    `'-with a tail beyond twelve bytes'` for `n % 3` = 0, 1 or 2.
  - `r_dict` (`STRING`): NULL where `n % 5 = 0`, otherwise `'eu'`, `'us'`
    or `'apac'` for `n % 3` = 0, 1 or 2.
  - `b`, `b_rle` (`BOOLEAN`): NULL where `n % 5 = 0`, otherwise
    `n % 3 = 0`.
  - `x`, `x_bss`, `x_dba`, `x_dict` (`DECIMAL(38,10)`,
    `FIXED_LEN_BYTE_ARRAY`): NULL where `i` is NULL;
    ∓9999999999999999999999999999.9999999999 for `n` = 1, 2; otherwise
    `i * 123456789.0123456789`.
  - `y`, `y_delta`, `y_bss`, `y_dict` (`DECIMAL(9,2)`, `INT32`): NULL where
    `i` is NULL; ∓9999999.99 for `n` = 1, 2; otherwise `i / 100`.
- `encodings_v2.parquet`: as `encodings.parquet`, data page v2, zstd.
- `dictionary_fallback.parquet`: columns `n INT64 REQUIRED` (0 to 2999,
  `PLAIN`) and `s STRING REQUIRED` (`'unique string number '` followed by
  `n`), one row group, `s` dictionary-encoded with a dictionary page limit
  of 2 KiB, so its later pages fall back to `PLAIN`; Snappy.

#### Scenario: Uncompressed pages
- **WHEN** the query `SELECT id, name, age FROM 'testdata/people_uncompressed.parquet'` is executed
- **THEN** the result rows are `(1, 'alice', 34)`, `(2, 'bob', NULL)`, `(3, 'carol', 27)` in that order

#### Scenario: Several row groups and pages
- **WHEN** the query `SELECT n, s FROM 'testdata/many_rows.parquet' WHERE n % 1000 = 0 OR n = 2047 OR n = 2048 OR n = 2999 OR n = 3000 OR n = 4999` is executed
- **THEN** the result rows are `(0, NULL)`, `(1000, 'value 1000')`, `(2000, 'value 2000')`, `(2047, 'value 2047')`, `(2048, 'value 2048')`, `(2999, 'value 2999')`, `(3000, 'value 3000 with a long tail')`, `(4000, 'value 4000')`, `(4999, 'value 4999')` in that order

#### Scenario: NULLs land on the right rows across pages
- **WHEN** the query `SELECT n FROM 'testdata/many_rows.parquet' WHERE (s IS NULL) <> (n % 7 = 0)` is executed
- **THEN** the result has zero rows

#### Scenario: Dictionary encoding
- **WHEN** the query `SELECT id, name, age FROM 'testdata/people_dictionary.parquet'` is executed
- **THEN** the result rows are `(1, 'alice', 34)`, `(2, 'bob', NULL)`, `(3, 'carol', 27)` in that order

#### Scenario: Dictionary encoding of every type over several pages
- **WHEN** the query `SELECT n, i_dict, l_dict, d_dict, s_dict, r_dict, x_dict, y_dict FROM 'testdata/encodings.parquet' WHERE n = 1 OR n = 3 OR n = 5 OR n = 999` is executed
- **THEN** the result rows are `(1, -2147483648, -9223372036854775808, -99.75, 'customer-00000-x', 'us', -9999999999999999999999999999.9999999999, -9999999.99)`, `(3, -6259, -6259000043813, -99.25, 'customer-00001', 'eu', -772716042428.2716042351, -62.59)`, `(5, 9579, 9579000067053, -98.75, 'customer-00001-with a tail beyond twelve bytes', NULL, 1182592581949.2592581831, 95.79)`, `(999, -3269, -3269000022883, 149.75, 'customer-00333', 'eu', -403580243281.3580243241, -32.69)` in that order

#### Scenario: Dictionary chunk that falls back to plain pages
- **WHEN** the query `SELECT n FROM 'testdata/dictionary_fallback.parquet' WHERE s <> 'unique string number ' || CAST(n AS VARCHAR)` is executed
- **THEN** the result has zero rows, and `SELECT s FROM 'testdata/dictionary_fallback.parquet' WHERE n = 0 OR n = 2999` returns `('unique string number 0')`, `('unique string number 2999')` in that order

#### Scenario: Delta-encoded integers and decimals
- **WHEN** the query `SELECT n, i_delta, l_delta, y_delta FROM 'testdata/encodings.parquet' WHERE n <= 3 OR n = 999` is executed
- **THEN** the result rows are `(0, NULL, NULL, NULL)`, `(1, -2147483648, -9223372036854775808, -9999999.99)`, `(2, 2147483647, 9223372036854775807, 9999999.99)`, `(3, -6259, -6259000043813, -62.59)`, `(999, -3269, -3269000022883, -32.69)` in that order

#### Scenario: Delta-encoded strings and fixed-length decimals
- **WHEN** the query `SELECT n, s_dlba, s_dba, x_dba FROM 'testdata/encodings.parquet' WHERE (n >= 1 AND n <= 4) OR n = 7 OR n = 999` is executed
- **THEN** the result rows are `(1, 'customer-00000-x', 'customer-00000-x', -9999999999999999999999999999.9999999999)`, `(2, 'customer-00000-with a tail beyond twelve bytes', 'customer-00000-with a tail beyond twelve bytes', 9999999999999999999999999999.9999999999)`, `(3, 'customer-00001', 'customer-00001', -772716042428.2716042351)`, `(4, '', '', 204938269760.4938269740)`, `(7, NULL, NULL, 667407401400.7407401334)`, `(999, 'customer-00333', 'customer-00333', -403580243281.3580243241)` in that order

#### Scenario: Byte-stream-split values
- **WHEN** the query `SELECT n, d_bss, i_bss, l_bss, x_bss, y_bss FROM 'testdata/encodings.parquet' WHERE n = 1 OR n = 2 OR n = 17 OR n = 999` is executed
- **THEN** the result rows are `(1, -99.75, -2147483648, -9223372036854775808, -9999999999999999999999999999.9999999999, -9999999.99)`, `(2, -99.5, 2147483647, 9223372036854775807, 9999999999999999999999999999.9999999999, 9999999.99)`, `(17, NULL, 4552, 4552000031864, 561975303584.1975303528, 45.52)`, `(999, 149.75, -3269, -3269000022883, -403580243281.3580243241, -32.69)` in that order

#### Scenario: RLE-encoded booleans
- **WHEN** the query `SELECT n, b_rle FROM 'testdata/encodings.parquet' WHERE n >= 1 AND n <= 5` is executed
- **THEN** the result rows are `(1, false)`, `(2, false)`, `(3, true)`, `(4, false)`, `(5, NULL)` in that order

#### Scenario: Every encoding agrees with PLAIN
- **WHEN** the query `SELECT n FROM 'testdata/encodings.parquet' WHERE i_delta <> i OR i_bss <> i OR i_dict <> i OR l_delta <> l OR l_bss <> l OR l_dict <> l OR d_bss <> d OR d_dict <> d OR s_dlba <> s OR s_dba <> s OR s_dict <> s OR b_rle <> b OR x_bss <> x OR x_dba <> x OR x_dict <> x OR y_delta <> y OR y_bss <> y OR y_dict <> y OR (i IS NULL) <> (i_delta IS NULL OR i_bss IS NULL OR i_dict IS NULL OR x_bss IS NULL OR x_dba IS NULL OR x_dict IS NULL OR y_delta IS NULL OR y_bss IS NULL OR y_dict IS NULL) OR (l IS NULL) <> (l_delta IS NULL OR l_bss IS NULL OR l_dict IS NULL) OR (d IS NULL) <> (d_bss IS NULL OR d_dict IS NULL) OR (s IS NULL) <> (s_dlba IS NULL OR s_dba IS NULL OR s_dict IS NULL) OR (b IS NULL) <> (b_rle IS NULL)` is executed
- **THEN** the result has zero rows

#### Scenario: Data page version 2 with zstd
- **WHEN** the queries of the scenarios "Dictionary encoding of every type over several pages", "Delta-encoded integers and decimals", "Delta-encoded strings and fixed-length decimals", "Byte-stream-split values", "RLE-encoded booleans" and "Every encoding agrees with PLAIN" are executed with `testdata/encodings_v2.parquet` in place of `testdata/encodings.parquet`
- **THEN** each returns the same rows as over `testdata/encodings.parquet`

#### Scenario: Gzip and zstd pages
- **WHEN** the queries `SELECT id, name, age FROM 'testdata/people_gzip.parquet'` and `SELECT id, name, age FROM 'testdata/people_zstd.parquet'` are executed
- **THEN** each returns the rows `(1, 'alice', 34)`, `(2, 'bob', NULL)`, `(3, 'carol', 27)` in that order

#### Scenario: Unsupported encoding
- **WHEN** the query `SELECT name FROM 'testdata/unknown_encoding.parquet'` is executed
- **THEN** an error with category `io` is returned and its message contains `unknown_encoding.parquet` and `ALP`

#### Scenario: Unsupported encoding in a column the query does not use
- **WHEN** the query `SELECT id, age FROM 'testdata/unknown_encoding.parquet'` is executed
- **THEN** the result rows are `(1, 34)`, `(2, NULL)`, `(3, 27)` in that order

#### Scenario: Unsupported codec
- **WHEN** the query `SELECT name FROM 'testdata/people_brotli.parquet'` is executed
- **THEN** an error with category `io` is returned and its message contains `people_brotli.parquet` and `BROTLI`

#### Scenario: LZ4_RAW pages
- **WHEN** the queries `SELECT id, name, age FROM 'testdata/people_lz4.parquet'` and `SELECT count(*), count(l) FROM 'testdata/lists_long_lz4.parquet'` are executed
- **THEN** the first returns `(1, 'alice', 34)`, `(2, 'bob', NULL)`, `(3, 'carol', 27)` in that order, and the second `(5000, 4545)`

#### Scenario: Lists over many pages and row groups
- **WHEN** for each of `testdata/lists_long.parquet`, `testdata/lists_long_v2.parquet` and `testdata/lists_long_lz4.parquet` the queries `SELECT n, l FROM <file> WHERE n IN (0, 1, 6, 13, 2999, 3000, 4999)` and `SELECT count(*) FROM <file> WHERE (l IS NULL) <> (n % 11 = 0) OR CAST(l AS VARCHAR) <> <the expected text of l>` (the text built from `n` with `CASE n % 7` and `||`) are executed
- **THEN** the first returns `(0, NULL)`, `(1, '[1]')`, `(6, '[6, 7, 8, 9, 10, 11]')`, `(13, '[13, 14, 15, 16, 17, 18]')`, `(2999, '[2999, 3000, 3001]')`, `(3000, '[3000, 3001, 3002, 3003]')`, `(4999, '[4999]')` in that order, and the second `(0)`

#### Scenario: The Hadoop-framed LZ4 codec
- **WHEN** the query `SELECT * FROM 'testdata/parquet-testing/hadoop_lz4_compressed.parquet'` is executed
- **THEN** an error with category `io` is returned and its message contains `hadoop_lz4_compressed.parquet` and `LZ4`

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
and `TIMESTAMP` combine to `TIMESTAMP`, a date becoming its midnight; two
list types combine to the list of their element types' combination, by
these rules; equal types combine to themselves (a `BYTE_ARRAY` and a
`FIXED_LEN_BYTE_ARRAY` binary column are both `BYTEA`). Any other combination (a floating-point type
with an integer or a decimal among them), including a column whose type
scratchdb cannot read in one file and can in another, SHALL fail with
category `binding` and a message containing both files' paths and the
column name, before any row is returned. A column of a type scratchdb
cannot read in every file it appears in stays a column that fails only when
a query uses it. Within one file, column names that differ only in case
remain separate columns.

Fixtures for this requirement (in `testdata/`):
- `list_widen/1.parquet`: `l` a list of `INT32`, row `([1, NULL])`;
  `list_widen/2.parquet`: `l` a list of `INT64`, row
  `([9223372036854775807])`.
- `list_clash/1.parquet`: `l` a list of `INT32`, row `([1])`;
  `list_clash/2.parquet`: `l INT32`, row `(1)`.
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

#### Scenario: List columns widen their elements
- **WHEN** the query `SELECT l, typeof(l) FROM 'testdata/list_widen/*.parquet' ORDER BY filename` is executed
- **THEN** the result rows are `('[1, NULL]', 'BIGINT[]')`, `('[9223372036854775807]', 'BIGINT[]')` in that order

#### Scenario: A list and a scalar do not combine
- **WHEN** the query `SELECT * FROM 'testdata/list_clash/*.parquet'` is executed
- **THEN** an error with category `binding` is returned and its message contains `list_clash/1.parquet`, `list_clash/2.parquet` and `l`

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
type's range SHALL NOT skip anything. Statistics of `BYTEA` columns SHALL
compare byte by byte as unsigned numbers, as `BYTEA` values do. Statistics
of `INT96` columns SHALL NOT be used (their order is undefined in the
Parquet format), nor those of list columns (they describe the elements, not
the lists).

Fixtures for this requirement (in `testdata/`): `pruning.parquet`, 2,000 rows
in two row groups of 1,000, uncompressed, with statistics: `n INT64
REQUIRED` 0 to 1999 in order; `s STRING` `'v'` followed by `n` as five digits;
`d DOUBLE` `n * 0.5`; `x DECIMAL(38,10)` (`FIXED_LEN_BYTE_ARRAY`) equal to
`n`; `b BOOLEAN` `n < 1000`; `z INT32` `n` for `n < 1000`, else NULL; `t INT16` `n - 1000`; `u UINT32`
`n + 2147483648`; `ul UINT64` `n + 9223372036854775808`; `f FLOAT`
`n * 0.5`; `dt DATE` `2024-01-01` plus `n` days; `ts TIMESTAMP(MILLIS)` (not
adjusted to UTC) `2024-01-01 00:00:00` plus `n` hours; `tm TIME(MICROS)`
(not adjusted to UTC) `n` seconds after midnight; `bin BYTE_ARRAY`
(no annotation) `n` as two bytes, big-endian. After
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

#### Scenario: Binary columns skip a row group
- **WHEN** the queries `SELECT n FROM 'testdata/pruning.parquet' WHERE bin < X'0002'` and `... WHERE bin BETWEEN '\x0001' AND '\x0002'` (over `'testdata/pruning.parquet'`) are executed
- **THEN** they return `(0)`, `(1)`; and `(1)`, `(2)` respectively

## ADDED Requirements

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
fields or one named `array` or `<name>_tuple`, and a `MAP` column SHALL
stay unsupported columns (see "Parquet type mapping"), with messages
naming `LIST<STRUCT>`, `LIST<MAP>` or `MAP`.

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

#### Scenario: Lists of structs and maps stay unsupported
- **WHEN** the queries `SELECT ls FROM 'testdata/lists_unsupported.parquet'`, `SELECT m FROM 'testdata/lists_unsupported.parquet'` and `SELECT n, l FROM 'testdata/lists_unsupported.parquet'` are executed
- **THEN** the first fails with category `binding` and a message containing `ls` and `LIST<STRUCT>`, the second with category `binding` and a message containing `m` and `MAP`, and the third returns `(1, '[1]')`

#### Scenario: Counting NULL lists
- **WHEN** the query `SELECT count(*) FROM 'testdata/lists_long.parquet' WHERE l IS NULL` is executed
- **THEN** the result is the single row `(455)`

### Requirement: Paths that are not valid UTF-8
The system SHALL replace invalid UTF-8 in paths (possible on Linux;
macOS file systems refuse such names): the `filename` column (see
"Source file column") and Hive partition keys and values (see "Partition
value text", after `%` decoding) replace each maximal invalid
subsequence by U+FFFD (`�`), as Unicode recommends and Rust's
`to_string_lossy` does, so `VARCHAR` values are valid UTF-8 (decided
2026-12-04). The query SHALL NOT fail because of such a path, and the
file SHALL still be read. A `%` escape whose decoded bytes are not valid
UTF-8 keeps its text as written (see "Partition value text"), so it never
needs a replacement. DuckDB 2.0.1 fails the query on a partition value
that is not valid UTF-8 (tested); ClickHouse passes such bytes through in
`_path` and `_file` (from documentation).

#### Scenario: A partition directory that is not UTF-8
- **WHEN** on Linux the directories `<tmp>/t/region=M\xFCnchen/` and `<tmp>/t/k\xFF=1/` (where `\xFC` and `\xFF` are single bytes) each hold a copy of `testdata/glob/a.parquet` (column `f`, row `('a')`), and the queries `SELECT f, region, filename FROM '<tmp>/t/region=*/*.parquet'` and `SELECT * FROM '<tmp>/t/k*/*.parquet'` are executed
- **THEN** the first returns `('a', 'M�nchen', '<tmp>/t/region=M�nchen/a.parquet')` and the second has the columns `f` and `k�` and the row `('a', 1)`
