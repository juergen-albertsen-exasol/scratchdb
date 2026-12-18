# Test fixtures

Small, checked-in fixtures. Every file is written by `scripts/fixtures.py`
(pyarrow, pinned in the script's header): run `zig build fixtures` (needs
[`uv`](https://docs.astral.sh/uv/)) and commit the result. Data equality
matters, byte equality does not: a new pyarrow version may write different
bytes.

Unless a row says otherwise, files are written with `PLAIN` encoding (no
dictionary), data page v1 and Snappy compression, one row group, and decimals
of up to 18 digits stored as `INT32`/`INT64`.

| File | Schema | Rows | Written with |
|---|---|---|---|
| `people.parquet` | `id INT32 REQUIRED, name STRING, age INT32` | `(1,'alice',34)`, `(2,'bob',NULL)`, `(3,'carol',27)` | defaults |
| `empty.parquet` | as `people.parquet` | none (one row group of 0 rows) | defaults |
| `upper_ext.PARQUET` | as `people.parquet` | as `people.parquet` | defaults; upper-case extension |
| `people_uncompressed.parquet` | as `people.parquet` | as `people.parquet` | uncompressed |
| `people_dictionary.parquet` | as `people.parquet` | as `people.parquet` | dictionary encoding (`RLE_DICTIONARY`) |
| `people_brotli.parquet` | as `people.parquet` | as `people.parquet` | Brotli |
| `people_gzip.parquet` | as `people.parquet` | as `people.parquet` | gzip |
| `people_zstd.parquet` | as `people.parquet` | as `people.parquet` | zstd |
| `people_lz4.parquet` | as `people.parquet` | as `people.parquet` | `LZ4_RAW` (pyarrow's `lz4`) |
| `unknown_encoding.parquet` | as `people.parquet` | as `people.parquet` | the bytes of `people_uncompressed.parquet` with the encoding of the `name` column's data page header rewritten from `PLAIN` to `ALP` (10), one byte |
| `encodings.parquet` | `n INT64 REQUIRED` and 28 `OPTIONAL` columns in seven stems (`i` INT32, `l` INT64, `d` DOUBLE, `s` STRING, `b` BOOLEAN, `x` DECIMAL(38,10) as FIXED_LEN_BYTE_ARRAY(16), `y` DECIMAL(9,2) as INT32), each stem once `PLAIN` and once per encoding its suffix names: `_dict` dictionary, `_delta` `DELTA_BINARY_PACKED`, `_dlba` `DELTA_LENGTH_BYTE_ARRAY`, `_dba` `DELTA_BYTE_ARRAY`, `_bss` `BYTE_STREAM_SPLIT`, `_rle` `RLE`; plus `r_dict STRING` | 1,000 rows, `n` 0–999; columns of one stem hold the same values (formulas in the `parquet-reader` spec, "Parquet encodings and codecs") | row groups of 600 rows, pages of about 4 KiB, no statistics |
| `encodings_v2.parquet` | as `encodings.parquet` | as `encodings.parquet` | as `encodings.parquet`, data page v2 and zstd |
| `dictionary_fallback.parquet` | `n INT64 REQUIRED, s STRING REQUIRED` | 3,000 rows: `n` 0–2999, `s` `'unique string number <n>'` | `s` dictionary-encoded with a dictionary page limit of 2 KiB, so the chunk's later pages fall back to `PLAIN` |
| `types.parquet` | `b BOOLEAN, i INT32, l INT64, d DOUBLE, s STRING, d1 DECIMAL(5,2)` (INT32), `d2 DECIMAL(18,4)` (INT64), `d3 DECIMAL(38,10)` (FIXED_LEN_BYTE_ARRAY(16)) | minimum values, maximum values, all NULL (see the `parquet-reader` spec) | defaults |
| `nan.parquet` | `id INT32, d DOUBLE` | `(1, 1.5)`, `(2, NaN)`, `(3, NULL)` | defaults; the statistics of `d` leave NaN out (min = max = 1.5) |
| `events.parquet` | `id INT64 REQUIRED, ts TIMESTAMP(MICROS)` (not adjusted to UTC) | `(1, 2024-01-01 00:00:00)`, `(2, NULL)` | defaults |
| `temporal.parquet` | `d DATE, t_ms TIME(MILLIS), t_us TIME(MICROS), t_ns TIME(NANOS), ts_ms TIMESTAMP(MILLIS), ts_us TIMESTAMP(MICROS), ts_ns TIMESTAMP(NANOS)` (not adjusted to UTC), `ts_utc TIMESTAMP(MICROS)` (adjusted to UTC) | the two rows of the `parquet-reader` spec ("Parquet type mapping": range edges, nanoseconds that round, `1969-12-31 23:59:59.999999500`), all NULL | defaults; written from raw integers |
| `temporal_range.parquet` | `d DATE, ts TIMESTAMP(MICROS)` | `(2024-01-01, 2024-01-01 00:00:00)`, `(10000-01-01, one microsecond before 0001-01-01)` | defaults; values outside the years 1 to 9999 |
| `zoned.parquet` | `ts TIMESTAMP(MICROS)`, `ts_ms TIMESTAMP(MILLIS)`, `ts_ns TIMESTAMP(NANOS)`, `t_utc TIME(MICROS)`, all adjusted to UTC; `legacy_ms`, `legacy_us` `INT64` with only the converted types `TIMESTAMP_MILLIS`/`TIMESTAMP_MICROS`; `h FLOAT16` | the two rows of the `parquet-reader` spec ("Parquet type mapping"), all NULL | written by pyarrow with every timestamp in UTC, then the footer rewritten (`rewrite_footer`): `legacy_*` lose their `logicalType`, `t_utc` gets `isAdjustedToUTC = true` |
| `zoned_pruning.parquet` | `ts TIMESTAMP(MICROS)` adjusted to UTC | `2024-01-01 00:00:00`, `2024-07-01 00:00:00` (UTC) | row groups of one row, statistics; the second row group's bytes overwritten with `0xAB` |
| `zones_mixed/a.parquet`, `zones_mixed/b.parquet` | `ts TIMESTAMP(MICROS)`, not adjusted to UTC in `a`, adjusted in `b` | `2024-01-01 00:00:00` | defaults |
| `bad_utf8.parquet` | `s STRING` | `'ok'`, bytes `ff fe` (invalid UTF-8) | defaults |
| `many_rows.parquet` | `n INT64 REQUIRED, s STRING` | `n` 0–4999; `s` NULL where `n % 7 = 0`, else `'value <n>'` plus `' with a long tail'` where `n % 3 = 0` | row groups of 3,000 rows, pages of about 1 KiB |
| `sales/part-0.parquet` | `region STRING, amount INT32` | `('eu',10)`, `('us',20)` | defaults |
| `sales/part-1.parquet` | as `part-0` | `('eu',5)` | defaults |
| `glob/…` | `f STRING` | one row holding the file's label: `a.parquet` `'a'`, `b.parquet` `'b'`, `9.parquet` `'9'`, `10.parquet` `'10'`, `C.PARQUET` `'C'`, `.hidden.parquet` `'hidden'`, `_tmp/t.parquet` `'tmp'`, `.dir/d.parquet` `'dot dir'`, `special/[x].parquet` `'brackets'`, `sub/s.parquet` `'s'`, `sub/deep/x.parquet` `'x'` | defaults; a tree for glob rules (`.`/`_` names, classes, `**`, case) |
| `evolve/2024.parquet` | `id INT32 REQUIRED, region STRING, amount DECIMAL(9,2)` | `(1,'eu',10.50)`, `(2,'us',20.00)` | defaults |
| `evolve/2025.parquet` | `id INT64 REQUIRED, Region STRING, amount DECIMAL(18,4), currency STRING` | `(3,'eu',5.1234,'EUR')` | defaults; schema evolution against `2024` |
| `clash/1.parquet`, `clash/2.parquet` | `a INT32`; `a STRING` | `(1)`; `('x')` | defaults; incompatible types |
| `ambiguous/1.parquet`, `ambiguous/2.parquet` | `Amount INT32, AMOUNT INT32`; `amount INT32` | `(1,2)`; `(3)` | defaults; ambiguous case-insensitive match |
| `wide_decimal/1.parquet`, `wide_decimal/2.parquet` | `x DECIMAL(38,0)`; `x DECIMAL(38,10)` | `(1)`; `(2)` | defaults; combined decimal over 38 digits |
| `numeric.parquet` | `t INT8, s INT16, ut UINT8, us UINT16, ui UINT32` (each INT32 with its integer annotation), `ul UINT64` (INT64), `f FLOAT` | minimum values, maximum values (`f`: `-3.4028235e38`, `1.1`), all NULL (see the `parquet-reader` spec) | defaults |
| `widen/1.parquet`, `widen/2.parquet`, `widen/3.parquet` | `a INT8, f FLOAT, u UINT64`; `a INT16, f DOUBLE, u INT64`; `a INT32` | `(1,0.5,1)`; `(300,2.5,-1)`; `(70000)` | defaults; integer, float and unsigned widening across files |
| `float_int/1.parquet`, `float_int/2.parquet` | `x FLOAT`; `x INT32` | `(1.5)`; `(2)` | defaults; a float and an integer do not combine |
| `widen_time/1.parquet`, `widen_time/2.parquet` | `k DATE`; `k TIMESTAMP(MICROS)` | `(2024-01-15)`; `(2024-01-16 10:00:00)` | defaults; a date and a timestamp combine to `TIMESTAMP` |
| `date_int/1.parquet`, `date_int/2.parquet` | `k DATE`; `k INT32` | `(2024-01-15)`; `(1)` | defaults; a date and an integer do not combine |
| `filename_column.parquet` | `filename STRING` | `('inside')` | defaults |
| `pruning.parquet` | `n INT64 REQUIRED, s STRING, d DOUBLE, x DECIMAL(38,10)` (FIXED_LEN_BYTE_ARRAY(16)), `b BOOLEAN, z INT32, t INT16, u UINT32, ul UINT64, f FLOAT, dt DATE, ts TIMESTAMP(MILLIS), tm TIME(MICROS), bin BYTE_ARRAY` (no annotation) | 2,000 rows: `n` 0–1999, `s` `'v'` and `n` in five digits, `d` `n * 0.5`, `x` `n`, `b` `n < 1000`, `z` `n` below 1000, else NULL, `t` `n - 1000`, `u` `n + 2147483648`, `ul` `n + 9223372036854775808`, `f` `n * 0.5`, `dt` `2024-01-01` plus `n` days, `ts` `2024-01-01 00:00:00` plus `n` hours, `tm` `n` seconds after midnight, `bin` `n` as two bytes, big-endian (pyarrow writes no deprecated `min`/`max` for `u` and `ul`, and `-0.0` as the minimum of `f` in the first row group) | uncompressed, row groups of 1,000, statistics; then every column chunk of the second row group overwritten with `0xAB` (footer intact), so reading it fails |
| `garbage/good.parquet` | `n INT64` | `(1)`, `(2)`, `(3)` | statistics |
| `garbage/broken.parquet` | `n INT64` | `(4)`, `(5)`, `(6)` before damage | statistics; its column chunk overwritten with `0xAB` (footer intact) |
| `hive/sales/year=…/region=…/part-0.parquet` | `id INT32, amount INT64` | `year=2024/region=eu` `(1,10)`, `year=2024/region=us` `(2,20)`, `year=2025/region=eu` `(3,30)`, `year=__HIVE_DEFAULT_PARTITION__/region=us` `(4,40)` | defaults; Hive partition directories, one NULL partition |
| `hive/mixed/…` | `id INT32` | `other/c` `(3)`, `region=us/year=2026/d` `(4)`, `year=2024/region=eu/a` `(1)`, `year=2025/b` `(2)` | defaults; paths with different keys in different orders |
| `hive/clash/year=2024/x.parquet`, `hive/clash/year=2025/x.parquet` | `id INT32, YEAR INT32`; `id INT32, year STRING` | `(1,1999)`; `(2,'x')` | defaults; file columns named like the partition key |
| `hive/fname/filename=p/x.parquet`, `hive/repeat/a=1/a=2/x.parquet`, `hive/case/YEAR=2/x.parquet`, `hive/case/Year=1/x.parquet`, `hive/odd/=1/x.parquet`, `hive/odd/k=a=b/x.parquet` | `id INT32` | `(1)`, except `case/YEAR=2` and `odd/k=a=b` `(2)` | defaults; a `filename` key, a repeated key, keys in other letter case, directories that are not partitions |
| `hive/types/…` | `id INT32` | `int/n=-3` `(2)`, `int/n=1` `(1)`, `int/n=__HIVE_DEFAULT_PARTITION__` `(3)`; `zero/m=01` `(1)`, `zero/m=10` `(2)`; `big/g=1` `(1)`, `big/g=99999999999999999999` `(2)`; `dec/d=1.5` `(1)`, `dec/d=2` `(2)`; `date/c=2024-01-15` `(1)`; `ts/t=2024-01-15 10%3A30%3A00` `(1)`, `ts/t=2024-01-16` `(2)`; `baddate/c=2024-02-30` `(1)`, `baddate/c=2024-02-28` `(2)`; `nulls/k=__HIVE_DEFAULT_PARTITION__` `(1)` (each `<dir>/x.parquet`) | defaults; partition value type inference |
| `hive/text/v=…/x.parquet`, `hive/key/my%20key=1/x.parquet` | `id INT32` | `v=a%2Fb%20c` `(1)`, `v=%C3%A4` `(2)`, `v=a%zz` `(3)`, `v=a+b` `(4)`, `v=%FF` `(5)`, `v=` `(6)`, `v=NULL` `(7)`; `key/…` `(1)` | defaults; escapes, empty value, the text `NULL`, an escaped key |
| `hive/garbage/year=2024/good.parquet`, `hive/garbage/year=2025/broken.parquet`, `hive/garbage/nokey/broken.parquet` | `n INT64` | `(1)`, `(2)`, `(3)`; `(4)`, `(5)`, `(6)` before damage (both `broken`) | statistics; both `broken.parquet` with their column chunk overwritten with `0xAB` (footer intact) |
| `binary.parquet` | `n INT64 REQUIRED, b BYTE_ARRAY, f FIXED_LEN_BYTE_ARRAY(4), raw BYTE_ARRAY` (no annotations) | `(1, 00ff, deadbeef, fffe)`, `(2, empty, 00000001, NULL)`, `(3, 'abc', 'abcd', NULL)`, `(4, NULL, NULL, NULL)` | defaults; `raw` is not UTF-8 |
| `lists.parquet` | `n INT64 REQUIRED`; `i` list of `INT32`, `s` of `STRING`, `nn` of lists of `INT64`, `d` of `DATE`, `bb` of `BYTE_ARRAY`, lists and elements `OPTIONAL`; `r` list of `INT32`, list and elements `REQUIRED` | the four rows of the `sql-types` spec ("List values") | defaults (three-level lists, `list`/`element`) |
| `structs.parquet` | `n INT64 REQUIRED`; `p` `OPTIONAL` struct `{x INT32, y STRING}` (fields `OPTIONAL`); `q` `REQUIRED` struct `{a INT64 REQUIRED, inner OPTIONAL struct {d DATE OPTIONAL}}`; `sl` `OPTIONAL` struct `{l list of INT32}` | the four rows of the `parquet-reader` spec ("Parquet struct columns") | defaults |
| `structs_long.parquet`, `structs_long_v2.parquet` | `n INT64 REQUIRED` 0..4999; `p` `OPTIONAL` struct `{x INT64, y STRING}`: NULL where `n % 11 = 0`, `x` NULL where `n % 7 = 0`, else `n`; `y` `'v' || (n % 13)` | 5,000 rows | row groups of 3,000 rows, pages of 1 KiB; the second data pages v2 and zstd |
| `maps.parquet` | `n INT64 REQUIRED`; `m` map `STRING` → `INT32`; `i` map `INT64` → `STRING`; `mn` map `STRING` → list of `INT32` (all `OPTIONAL`) | the four rows of the `parquet-reader` spec ("Parquet map columns") | defaults |
| `maps_long.parquet`, `maps_long_v2.parquet` | `n INT64 REQUIRED` 0..4999; `m` map `STRING` → `INT64`: NULL where `n % 11 = 0`, else keys `k0` .. `k(n % 4 - 1)`, `kj` holding `n + j` (NULL where `(n + j) % 7 = 0`) | 5,000 rows | row groups of 3,000 rows, pages of 1 KiB; the second data pages v2 and zstd |
| `lists_long.parquet` | `n INT64 REQUIRED`, `l` list of `INT64` | `n` 0–4999; `l` NULL where `n % 11 = 0`, else the `n % 7` values `n`, `n + 1`, … | row groups of 3,000 rows, pages of about 1 KiB |
| `lists_long_v2.parquet`, `lists_long_lz4.parquet` | as `lists_long.parquet` | as `lists_long.parquet` | as `lists_long.parquet`; data page v2 and zstd, and `LZ4_RAW` |
| `lists_legacy.parquet` | `n INT64 REQUIRED`; `two` an `OPTIONAL` `LIST` group whose repeated child is `INT32`; `bare` a repeated `INT32` without annotation | `(1, [1, 2], [1, 2])`, `(2, [], [])`, `(3, NULL, [3])` | written as three-level lists with `REQUIRED` elements, then the footer rewritten (`lists_legacy_footer`): the middle groups removed, the leaves made `REPEATED`, `path_in_schema` updated (the levels stay the same) |
| `lists_unsupported.parquet` | `n INT64 REQUIRED`, `ls` list of struct `{a INT32}`, `m` map `STRING` → `INT32`, `l` list of `INT32` | `(1, [{a: 1}], {'k': 1}, [1])` | defaults |
| `list_widen/1.parquet`, `list_widen/2.parquet` | `l` list of `INT32`; `l` list of `INT64` | `([1, NULL])`; `([9223372036854775807])` | defaults; list elements widen across files |
| `list_clash/1.parquet`, `list_clash/2.parquet` | `l` list of `INT32`; `l INT32` | `([1])`; `(1)` | defaults; a list and a scalar do not combine |
| `uuid.parquet` | `n INT64 REQUIRED`, `u FIXED_LEN_BYTE_ARRAY(16)` annotated as `UUID` | `(1, a0eebc99-…)`, `(2, 00000000-…)`, `(3, ffffffff-…)`, `(4, NULL)`, `(5, a0eebc99-…)` (see the `parquet-reader` spec) | defaults; pyarrow's `pa.uuid()` |
| `interval.parquet` | `n INT64 REQUIRED`, `iv FIXED_LEN_BYTE_ARRAY(12)` with the converted type `INTERVAL` | (months, days, ms) `(1, 1, 2, 3000)`, `(2, 0, 0, 0)`, `(3, 14, 0, 86400000)`, `(4, 0, 0, 4294967295)`, `(5, NULL)` | written as `fixed_size_binary(12)`, then the footer rewritten (`interval_footer`): converted type 21 added |
| `interval_range.parquet` | as `interval.parquet` | `(1, 1, 0, 0)`, `(2, 2147483648, 0, 0)` (a month count beyond `INTEGER`) | as `interval.parquet` |
| `brotli_long.parquet` | as `many_rows.parquet` | as `many_rows.parquet` | as `many_rows.parquet`, Brotli at level 11 (static dictionary, context modeling, long back-references) |
| `people_lzo.parquet` | as `people.parquet` | as `people.parquet` | the bytes of `people_uncompressed.parquet` with the `name` column chunk's codec rewritten to LZO (3) in the footer (`lzo_footer`) |
| `brotli_damaged.parquet` | as `people.parquet` | — | the bytes of `people_brotli.parquet` with every page's compressed bytes after the first overwritten with `0xAB` (`damage_pages`; headers intact) |
| `lz4_damaged.parquet` | as `parquet-testing/hadoop_lz4_compressed_larger.parquet` | — | that file with the middle third of its column chunk overwritten with `0xAB` (`damage_middle`) |
| `not_parquet.parquet` | plain text | — | raw bytes |
| `corrupt.parquet` | `PAR1` magic at both ends around a truncated footer | — | raw bytes |

## `parquet-testing/`

Files from [`apache/parquet-testing`](https://github.com/apache/parquet-testing),
the Parquet project's shared test files, at commit
`0e00127a431f83388d38eebb22cf644d06e86a15` (2026-11-16). They are licensed
under the Apache License 2.0 (`parquet-testing/LICENSE.txt`); they are test
data only and not part of the binary. They were copied by hand, once:

```sh
git init pt && cd pt
git remote add origin https://github.com/apache/parquet-testing.git
git fetch --depth 1 origin 0e00127a431f83388d38eebb22cf644d06e86a15
git checkout FETCH_HEAD
# then copy the files below from data/ and bad_data/, and LICENSE.txt
```

Left out on purpose: encrypted files, files with only nested or timestamp
columns, Brotli files, the tiny-pages files, and `bad_data/variants/` (a
logical type the reader does not map). The LZ4 and list files were added at
the same commit in step 5.4.1, the files for the `LZ4` codec, `UUID` and
`INT96` in step 7.

| File (`data/` in the source) | Writer (`created_by`; — if none) | Covers |
|---|---|---|
| `alltypes_plain.parquet`, `alltypes_plain.snappy.parquet`, `alltypes_dictionary.parquet` | Impala | `PLAIN_DICTIONARY` dictionary pages, `BIT_PACKED` repetition-level encoding, uncompressed and Snappy |
| `byte_stream_split.zstd.parquet` | Arrow C++ | `BYTE_STREAM_SPLIT` `DOUBLE` (`f64`) and `FLOAT` (`f32`, step 5.1), zstd |
| `byte_stream_split_extended.gzip.parquet` | Arrow C++ | `BYTE_STREAM_SPLIT` and `PLAIN` columns side by side for every physical type, gzip |
| `concatenated_gzip_members.parquet` | — | one page of several gzip members (`UINT_64`, readable in SQL after step 5.1) |
| `datapage_v2.snappy.parquet` | parquet-mr | data page v2, Snappy, dictionary and `RLE` booleans |
| `datapage_v2_empty_datapage.snappy.parquet` | parquet-mr | a v2 page whose compressed section is empty (`FLOAT`, step 5.1) |
| `delta_binary_packed.parquet` + `_expect.csv` | parquet-mr | `DELTA_BINARY_PACKED` with bit widths 0 to 64 |
| `delta_length_byte_array.parquet` | — | `DELTA_LENGTH_BYTE_ARRAY` |
| `delta_byte_array.parquet` + `_expect.csv` | parquet-mr | `DELTA_BYTE_ARRAY` |
| `delta_encoding_optional_column.parquet` + `_expect.csv`, `delta_encoding_required_column.parquet` + `_expect.csv` | parquet-mr | delta encodings in optional and required columns |
| `dict-page-offset-zero.parquet` | old parquet-mr | `dictionary_page_offset` of 0 |
| `empty_data_pages_v1.parquet`, `empty_data_pages_v2.parquet` | Arrow C++ | data pages without values |
| `fixed_length_decimal.parquet`, `fixed_length_decimal_legacy.parquet`, `int32_decimal.parquet`, `int64_decimal.parquet` | Spark | decimals in each physical type |
| `int32_with_null_pages.parquet` | parquet-mr | pages of only NULLs |
| `nation.dict-malformed.parquet` | old parquet-mr | truncated data page metadata (PARQUET-816) |
| `nulls.snappy.parquet` | parquet-mr | a struct column (unsupported type) |
| `page_v2_empty_compressed.parquet` | Arrow C++ | a v2 zstd page that decompresses to zero bytes |
| `rle_boolean_encoding.parquet` | — | `RLE` booleans, gzip |
| `lz4_raw_compressed.parquet`, `lz4_raw_compressed_larger.parquet` | Arrow C++ | `LZ4_RAW` pages, small and 10,000 strings |
| `hadoop_lz4_compressed.parquet` | Arrow C++ | the deprecated `LZ4` codec in Hadoop's framing |
| `hadoop_lz4_compressed_larger.parquet` | Arrow C++ | the deprecated `LZ4` codec in Hadoop's framing, 10,000 UUID strings in several blocks |
| `non_hadoop_lz4_compressed.parquet` | Arrow C++ (old) | the deprecated `LZ4` codec as one raw LZ4 block (no framing) |
| `int32_with_uuid_logical_type.parquet` | — | the `UUID` logical type on an `INT32` column (unsupported) |
| `int96_from_spark.parquet` | Spark | `INT96` timestamps, one beyond the year 9999 |
| `list_columns.parquet` | Arrow C++ | three-level lists (`list`/`item`) of `INT64` and `STRING` with NULL lists and elements |
| `nested_lists.snappy.parquet` | parquet-mr | lists of lists of lists of `STRING` |
| `null_list.parquet` | Arrow C++ | an empty list of `INT32` with the `UNKNOWN` (always NULL) logical type (unsupported) |
| `old_list_structure.parquet` | parquet-mr | a legacy two-level list of lists (`array` groups) |
| `repeated_primitive_no_list.parquet` | — | repeated primitives without `LIST`, also inside a struct (unsupported) |
| `repeated_no_annotation.parquet` | — | a repeated group of two fields inside a struct (unsupported) |

| File (`bad_data/` in the source) | Damage (from the source's README) |
|---|---|
| `PARQUET-1481.parquet` | a corrupted schema Thrift value |
| `ARROW-RS-GH-6229-DICTHEADER.parquet` | a negative number of values in a dictionary page header |
| `ARROW-RS-GH-6229-LEVELS.parquet` | a page with too few repetition levels |
| `ARROW-RS-GH-11261-FLBA-DICT.parquet` | dictionary values written as `BYTE_ARRAY` for a `FIXED_LEN_BYTE_ARRAY` column |
| `ARROW-GH-41321.parquet` | fewer decoded levels than the page header's `num_values` |
| `ARROW-GH-41317.parquet` | columns of different sizes |
| `ARROW-GH-43605.parquet` | a dictionary index page with `RLE` bit width 0 |
| `ARROW-GH-45185.parquet` | repetition levels that start with 1 |
| `ARROW-GH-47662.parquet` | NULLs in a required column |

## `writers/`

Files written by other Parquet writers, for the `parquet-reader` spec's
"Parquet files from other writers". `scripts/writers.py` writes them; it is
a `uv` script with exact versions (pyarrow 26.0.1, DuckDB 2.0.1, Polars
2.2.0, DataFusion 55.0.0 with arrow-rs, pyspark 4.3.0 with parquet-java,
pandas 2.3.3) and needs a JDK for Spark, so `zig build fixtures` does not
run it. The files are checked in and rewritten only on purpose:

```sh
export PATH="/opt/homebrew/opt/openjdk/bin:$PATH"   # if java is the macOS stub
uv run scripts/writers.py testdata/writers
```

Every file but `duckdb_extra` holds the same 50 rows (`id` 0–49; the other
columns NULL where `id % 7 = 3`; formulas in the spec and the script):
`id, b, i8, i16, i32, i64, f32, f64, dec DECIMAL(9,2), decw DECIMAL(30,4),
s, bin, d, ts` (no zone), `tstz` (UTC), `t TIME` (not in Spark's files) and
`l BIGINT[]`. One row group each unless the row says otherwise.

| File | Writer | Written with |
|---|---|---|
| `duckdb_snappy.parquet` | DuckDB 2.0.1 | defaults (Snappy) |
| `duckdb_brotli.parquet` | DuckDB 2.0.1 | `COMPRESSION brotli` |
| `duckdb_v2.parquet` | DuckDB 2.0.1 | `PARQUET_VERSION v2`: data page v2, delta encodings, `BYTE_STREAM_SPLIT` |
| `duckdb_extra.parquet` | DuckDB 2.0.1 | `id`, `u UUID` (the MD5 digest of `id`'s text), `iv INTERVAL` (`id` months, `id * 3` days, `id * 1001` ms); Parquet `UUID` and `INTERVAL` columns |
| `polars_zstd.parquet` | Polars 2.2.0 | defaults (zstd) |
| `polars_brotli.parquet` | Polars 2.2.0 | Brotli |
| `polars_lz4.parquet` | Polars 2.2.0 | `lz4`, written as `LZ4_RAW` |
| `polars_small_groups.parquet` | Polars 2.2.0 | row groups of 8 rows (7 in all), pages of 64 bytes, zstd, statistics |
| `arrowrs_snappy.parquet` | arrow-rs (DataFusion 55.0.0) | Snappy |
| `arrowrs_brotli.parquet` | arrow-rs (DataFusion 55.0.0) | Brotli |
| `arrowrs_lz4.parquet` | arrow-rs (DataFusion 55.0.0) | the deprecated `LZ4` codec, Hadoop framing |
| `spark_snappy.parquet` | Spark 4.3.0 | defaults: Snappy, `ts` and `tstz` as `INT96` |
| `spark_lz4.parquet` | Spark 4.3.0 | the deprecated `LZ4` codec, Hadoop framing |
| `spark_millis.parquet` | Spark 4.3.0 | `ts` and `tstz` as `TIMESTAMP(MILLIS)` adjusted to UTC |
| `spark_legacy.parquet` | Spark 4.3.0 | `writeLegacyFormat`: `PLAIN_DICTIONARY`, two-level lists, decimals as `FIXED_LEN_BYTE_ARRAY` |

## `brotli/`

Test vectors of the Brotli decoder (`src/parquet/brotli.zig`), from
[`google/brotli`](https://github.com/google/brotli) `tests/testdata/` at
commit `717514a67b3f8abf53365d4471a102a60fff8ef5`, under the MIT license
(`brotli/LICENSE`); test data only, not part of the binary. Only the
compressed files are kept: the unit tests check each output's length and
SHA-256, listed in the test. Copied by hand, once:

```sh
git init br && cd br
git remote add origin https://github.com/google/brotli.git
git fetch --depth 1 origin 717514a67b3f8abf53365d4471a102a60fff8ef5
git checkout FETCH_HEAD
# then copy the files below from tests/testdata/, and LICENSE
```

The files: `empty.compressed` and its variants `.00` to `.16` (padding,
metadata and uncompressed meta-blocks, window sizes), `x.compressed` and
`.00` to `.03`, and the `.compressed` files of `xyzzy`, `10x10y`, `64x`,
`zeros`, `backward65536`, `quickfox`, `quickfox_repeated`, `ukkonooa`,
`zerosukkanooa`, `monkey`, `cp852-utf8`, `cp1251-utf16le`,
`random_org_10k.bin` and `alice29.txt` (long back-references, context
modeling, dictionary words with transforms). The same commit's
`c/common/dictionary.bin.br` is embedded in the binary as
`src/parquet/brotli_dictionary.bin.br` (see the decoder's doc comment).

## Time zone files

`zoneinfo/` is a small zoneinfo directory for the unit tests of the TZif
reader (`src/types/timezone.zig`), embedded through `unit_fixtures` in
`build.zig`. `zig build fixtures` writes it too (it needs `zic`, which macOS
and Linux distributions ship):

| File | What |
|---|---|
| `UTC`, `Europe/Berlin`, `America/New_York`, `Asia/Kolkata` | copies of the system's `/usr/share/zoneinfo` files (tz database, public domain) |
| `Test/Slim` | `zoneinfo-src/test.zi` compiled by `zic -b slim`: a Berlin-like zone whose transitions end in 1996, so later instants need the footer's POSIX rule |
| `Test/NoFooter` | the same zone compiled by `zic -b fat`, cut to its 32-bit block and marked version 1: no 64-bit data, no footer |

## Arrow IPC streams and Flight messages

Written by `arrow_fixtures` in `scripts/fixtures.py` (pyarrow) for the unit
tests of `src/wire/` (the Arrow IPC reader and the Flight protobuf
decoders), embedded through `unit_fixtures` in `build.zig`:

| File | What |
|---|---|
| `arrow/scalars.arrows` | an IPC stream of one batch with every scalar type of the flight-sql spec's table (`null`, `bool`, `int8` to `int64`, `float`/`double`, `decimal128(5,2)`, `utf8`, `binary`, `date32`, `time64[us]`, `timestamp[us]` with and without the zone `Europe/Berlin`, `month_day_nano`, `arrow.uuid`): a row of values (`true`, `-1`, `300`, `2`, `1`, `0.5`, `1.5`, `1.25`, `x`, `00 ff`, 2024-01-02, 01:02:03.5, 2024-01-02 03:04:05, (1, 2, 3000000000), `00112233-4455-6677-8899-aabbccddeeff`) and a row of NULLs |
| `arrow/nested.arrows` | two batches (2 rows, 1 row) of `list<utf8>`, `fixed_size_list<int32>[2]`, `struct<k: int64, v: utf8>` and `map<utf8, int64>`, with NULL rows, NULL elements and empty lists |
| `arrow/sql_info.arrows` | the shape of a `GetSqlInfo` result: `info_name: uint32` and the dense union Flight SQL fixes, holding a string, a bool and an `int32_bitmask` value |
| `flight/flight_info.bin`, `descriptor.bin`, `ticket.bin`, `action.bin` | protobuf bytes of a `FlightInfo` (schema `id int64, name utf8`, a command descriptor, one endpoint with the ticket `t0000000000000001`, 2 records, -1 bytes), that `FlightDescriptor`, that `Ticket` and the `Action` `CloseSession`, as pyarrow's Flight serializes them |

## `tls/`

TLS test certificates and keys (change `tls-serve`, design D8) for the
`server` spec's "TLS", the `cli-shell` spec's client mode over TLS and
`zig build compat`. `scripts/certs.py` writes them (it needs `uv`; run by
hand and commit the result, as new keys change every file):

```sh
uv run scripts/certs.py testdata/tls
```

These keys are public test material: never use them for anything else.
Certificates are valid from 2026-01-01 to 2126-01-01 unless said otherwise;
server certificates name DNS `localhost` and IP `127.0.0.1`.

| File | What |
|---|---|
| `ca.pem`, `ca.key` | the test root `scratchdb test CA` (P-256) |
| `intermediate.pem` | `scratchdb test intermediate` (P-256), issued by the root |
| `server-ec.pem`, `server-ec.key` | a server pair, P-256, the key in SEC 1 form (`EC PRIVATE KEY`) |
| `server-rsa.pem`, `server-rsa.key` | a server pair, RSA 2048, the key in PKCS #8 |
| `server-rsa-pkcs1.key` | `server-rsa.key` in PKCS #1 form (`RSA PRIVATE KEY`), which `serve` refuses |
| `server-ed25519.pem`, `server-ed25519.key` | a server pair, Ed25519 |
| `server-chain.pem`, `server-chain.key` | a server certificate issued by the intermediate, followed by the intermediate |
| `wronghost.pem`, `wronghost.key` | a server pair for DNS `db.example` only |
| `expired.pem`, `expired.key` | a server pair valid from 2000-01-01 to 2001-01-01 |
| `other-ec.key` | a P-256 key of no certificate |
| `p521.pem`, `p521.key` | a P-521 server pair, which `serve` refuses |
| `encrypted.key` | `server-ec.key` as encrypted PKCS #8 (password `scratchdb`) |
| `long-chain.pem` | `server-ec.pem` followed by distinct CA certificates until the chain passes 16,000 bytes of DER |
