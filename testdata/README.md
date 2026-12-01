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
| `unknown_encoding.parquet` | as `people.parquet` | as `people.parquet` | the bytes of `people_uncompressed.parquet` with the encoding of the `name` column's data page header rewritten from `PLAIN` to `ALP` (10), one byte |
| `encodings.parquet` | `n INT64 REQUIRED` and 28 `OPTIONAL` columns in seven stems (`i` INT32, `l` INT64, `d` DOUBLE, `s` STRING, `b` BOOLEAN, `x` DECIMAL(38,10) as FIXED_LEN_BYTE_ARRAY(16), `y` DECIMAL(9,2) as INT32), each stem once `PLAIN` and once per encoding its suffix names: `_dict` dictionary, `_delta` `DELTA_BINARY_PACKED`, `_dlba` `DELTA_LENGTH_BYTE_ARRAY`, `_dba` `DELTA_BYTE_ARRAY`, `_bss` `BYTE_STREAM_SPLIT`, `_rle` `RLE`; plus `r_dict STRING` | 1,000 rows, `n` 0–999; columns of one stem hold the same values (formulas in the `parquet-reader` spec, "Parquet encodings and codecs") | row groups of 600 rows, pages of about 4 KiB, no statistics |
| `encodings_v2.parquet` | as `encodings.parquet` | as `encodings.parquet` | as `encodings.parquet`, data page v2 and zstd |
| `dictionary_fallback.parquet` | `n INT64 REQUIRED, s STRING REQUIRED` | 3,000 rows: `n` 0–2999, `s` `'unique string number <n>'` | `s` dictionary-encoded with a dictionary page limit of 2 KiB, so the chunk's later pages fall back to `PLAIN` |
| `types.parquet` | `b BOOLEAN, i INT32, l INT64, d DOUBLE, s STRING, d1 DECIMAL(5,2)` (INT32), `d2 DECIMAL(18,4)` (INT64), `d3 DECIMAL(38,10)` (FIXED_LEN_BYTE_ARRAY(16)) | minimum values, maximum values, all NULL (see the `parquet-reader` spec) | defaults |
| `events.parquet` | `id INT64 REQUIRED, ts TIMESTAMP(MICROS)` | `(1, 2024-01-01 00:00:00)`, `(2, NULL)` | defaults |
| `bad_utf8.parquet` | `s STRING` | `'ok'`, bytes `ff fe` (invalid UTF-8) | defaults |
| `many_rows.parquet` | `n INT64 REQUIRED, s STRING` | `n` 0–4999; `s` NULL where `n % 7 = 0`, else `'value <n>'` plus `' with a long tail'` where `n % 3 = 0` | row groups of 3,000 rows, pages of about 1 KiB |
| `sales/part-0.parquet` | `region STRING, amount INT32` | `('eu',10)`, `('us',20)` | defaults |
| `sales/part-1.parquet` | as `part-0` | `('eu',5)` | defaults |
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

Left out on purpose: encrypted files, files with only nested, timestamp or
`INT96` columns, LZ4 and Brotli files, the tiny-pages files, and
`bad_data/variants/` (a logical type the reader does not map).

| File (`data/` in the source) | Writer (`created_by`; — if none) | Covers |
|---|---|---|
| `alltypes_plain.parquet`, `alltypes_plain.snappy.parquet`, `alltypes_dictionary.parquet` | Impala | `PLAIN_DICTIONARY` dictionary pages, `BIT_PACKED` repetition-level encoding, uncompressed and Snappy |
| `byte_stream_split.zstd.parquet` | Arrow C++ | `BYTE_STREAM_SPLIT` `DOUBLE` (`f64`) and `FLOAT` (`f32`, Z4), zstd |
| `byte_stream_split_extended.gzip.parquet` | Arrow C++ | `BYTE_STREAM_SPLIT` and `PLAIN` columns side by side for every physical type, gzip |
| `concatenated_gzip_members.parquet` | — | one page of several gzip members (`UINT_64`, readable in SQL after Z4) |
| `datapage_v2.snappy.parquet` | parquet-mr | data page v2, Snappy, dictionary and `RLE` booleans |
| `datapage_v2_empty_datapage.snappy.parquet` | parquet-mr | a v2 page whose compressed section is empty (`FLOAT`, Z4) |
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
