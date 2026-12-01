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
| `types.parquet` | `b BOOLEAN, i INT32, l INT64, d DOUBLE, s STRING, d1 DECIMAL(5,2)` (INT32), `d2 DECIMAL(18,4)` (INT64), `d3 DECIMAL(38,10)` (FIXED_LEN_BYTE_ARRAY(16)) | minimum values, maximum values, all NULL (see the `parquet-reader` spec) | defaults |
| `events.parquet` | `id INT64 REQUIRED, ts TIMESTAMP(MICROS)` | `(1, 2024-01-01 00:00:00)`, `(2, NULL)` | defaults |
| `bad_utf8.parquet` | `s STRING` | `'ok'`, bytes `ff fe` (invalid UTF-8) | defaults |
| `many_rows.parquet` | `n INT64 REQUIRED, s STRING` | `n` 0–4999; `s` NULL where `n % 7 = 0`, else `'value <n>'` plus `' with a long tail'` where `n % 3 = 0` | row groups of 3,000 rows, pages of about 1 KiB |
| `sales/part-0.parquet` | `region STRING, amount INT32` | `('eu',10)`, `('us',20)` | defaults |
| `sales/part-1.parquet` | as `part-0` | `('eu',5)` | defaults |
| `not_parquet.parquet` | plain text | — | raw bytes |
| `corrupt.parquet` | `PAR1` magic at both ends around a truncated footer | — | raw bytes |
