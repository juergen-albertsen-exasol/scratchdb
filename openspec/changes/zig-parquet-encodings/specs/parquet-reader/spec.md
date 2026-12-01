## MODIFIED Requirements

### Requirement: Parquet encodings and codecs
The system SHALL read, in files with any number of row groups and any number
of pages per column chunk:

- data pages of format version 1 and version 2, including pages without
  values and version 2 pages whose compressed section is empty;
- definition levels in the `RLE`/bit-packed hybrid encoding;
- the value encodings `PLAIN`; `PLAIN_DICTIONARY` and `RLE_DICTIONARY`
  (with the column chunk's dictionary page, also when the chunk's later
  pages switch to another encoding); `RLE` for `BOOLEAN`;
  `DELTA_BINARY_PACKED` for `INT32` and `INT64`; `DELTA_LENGTH_BYTE_ARRAY`
  for `BYTE_ARRAY`; `DELTA_BYTE_ARRAY` for `BYTE_ARRAY` and
  `FIXED_LEN_BYTE_ARRAY`; `BYTE_STREAM_SPLIT` for `INT32`, `INT64`,
  `DOUBLE` and `FIXED_LEN_BYTE_ARRAY`; each for every column type of
  "Parquet type mapping" stored in those physical types;
- pages that are uncompressed or compressed with Snappy, gzip or zstd,
  including gzip pages of several members and zstd pages of several frames.

Page checksums (CRC32) SHALL be ignored. A file that needs anything else to
answer the query (the deprecated `BIT_PACKED` level encoding, an encoding the
reader does not know such as `ALP`, an encoding used for a physical type it
does not apply to, or another compression codec such as Brotli, LZ4,
LZ4_RAW or LZO) SHALL fail with category `io` and a message containing the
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

## ADDED Requirements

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
