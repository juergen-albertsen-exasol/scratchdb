## Why

Three kinds of Parquet data are still out of reach: binary columns (a
`BYTE_ARRAY` without a string annotation, as hashes, images or
serialized blobs are stored) fail as soon as a query uses them; list
columns (`LIST`, which pyarrow, Spark, DuckDB and Polars write for every
array) fail the same way; and files compressed with `LZ4_RAW`, a codec
current writers offer next to Snappy and zstd, cannot be read at all. A
user who points scratchdb at real data meets one of the three soon.
Separately, Linux paths that are not valid UTF-8 leak invalid bytes into
`VARCHAR` values (`filename`, Hive partition columns), the one place where
the engine's text is not valid UTF-8.

This is roadmap step 5.4.1, the first half of step 5.4 (split on
2026-12-04; step 5.4.2 brings files from several writers and TPC-H). Its
dialect was decided with the owner on 2026-12-02 and 2026-12-04
(`ROADMAP.md` "Decided" table, the rows marked 5.4.1); this change carries
the decisions out.

## What Changes

- **A new type, `BYTEA`** (aliases `BLOB`, `VARBINARY` and `BINARY` without a
  length, as in DuckDB): a string of bytes. Stored like `VARCHAR` (string
  views) but a type family of its own, so it does not mix with text
  without a cast. Compared, sorted, grouped and joined byte by byte
  (unsigned), shorter prefixes first, as in PostgreSQL and DuckDB.
- **`BYTEA` text** (decided 2026-12-04): PostgreSQL's hex format. Output
  (CLI, CSV, JSON, `CAST(b AS VARCHAR)`) is `\x` followed by two
  lower-case hex digits per byte (`\xab0161`). Casting a string to `BYTEA`
  reads hex when it starts with `\x`, otherwise takes the string's UTF-8
  bytes (`'abc'::BYTEA`, `'é'::BYTEA`). A quoted literal next to a `BYTEA`
  operand is read the same way (`WHERE b = '\xab01'`). **Deviation**:
  PostgreSQL reads backslash escapes in non-hex input (its escape input
  format); scratchdb takes such text literally.
- **Binary literals** (decided 2026-12-04): `X'AB01'` is a `BYTEA` (SQL
  standard; DuckDB, SQLite, MySQL). **Deviation**: PostgreSQL reads it as
  a `BIT` string.
- **`BYTEA` operations**: `=`, `<>`, `<`, ..., `IN`, `BETWEEN`, `ORDER
  BY`, `GROUP BY`, `DISTINCT`, join keys, `min`/`max`/`count`, `CASE` and
  `coalesce`; `b1 || b2` concatenates; `length(b)` counts bytes.
- **Parquet binary columns**: unannotated `BYTE_ARRAY` and
  `FIXED_LEN_BYTE_ARRAY` become `BYTEA`, with row-group pruning by their
  statistics.
- **List types `T[]`** (`INTEGER[]`, `VARCHAR[][]`): Parquet `LIST`
  columns, in the standard three-level form and the legacy forms the
  format's backward-compatibility rules name, with elements of any
  readable type, nested lists included, become readable. Every row is a
  list, NULL, or the empty list `[]`; elements may be NULL.
- **What lists can do in this step** (step 10 makes them usable): be
  selected and carried through filters on other columns, joins,
  sorts by other columns, CTEs, subqueries, derived tables and the window
  value functions (`lag`, `first_value`, ...); `IS
  [NOT] NULL`, `typeof`, `count`, `CAST(l AS VARCHAR)`, `CASE` and
  `coalesce` over lists of the same type. Comparing, ordering, grouping,
  `DISTINCT`, join keys, `min`/`max` and every function or cast other
  than those fail with category `type` and a message naming the list type
  and saying lists support this from a later step. List literals,
  `make_array`, element access and `UNNEST` are step 10.
- **List text** (decided 2026-12-04): the SQL literal form, `[1, 2,
  NULL]`, `['a', 'b c', NULL, 'it''s']`, `[]`, `[[1], [2, 3]]`: every
  element that is not a number or a boolean is quoted as a SQL string,
  so output pastes back as a list literal of step 10. JSON output writes
  lists as JSON arrays (`[1,null]`), as DuckDB 2.0.1 does (tested).
- **`LZ4_RAW` Parquet pages**, decoded by our own LZ4 block decoder
  (decided 2026-12-02). The deprecated Hadoop-framed `LZ4` codec stays
  unsupported.
- **Paths that are not valid UTF-8** (decided 2026-12-04): `filename` and
  Hive partition keys and values replace each invalid UTF-8 sequence with
  U+FFFD (`region=M\xFCnchen` gives `'M�nchen'`), so `VARCHAR` values are
  valid UTF-8 everywhere. Possible only on Linux.
- **Error message changes**: a binary column in a query was a `binding`
  error naming `BYTE_ARRAY`; a list column one naming `LIST`. Both now
  read. Lists of structs or maps remain unsupported, with messages naming
  `LIST<STRUCT>` or `LIST<MAP>`.

## SQL surface

- Types `BYTEA` (`BLOB`, `VARBINARY`, `BINARY`) and `T[]` (a name
  `typeof` and messages report; `T[]` in `CAST` is step 10).
- Literal `X'...'`; casts `VARCHAR` ↔ `BYTEA`, list → `VARCHAR`.
- Operator `||` and function `length` over `BYTEA`.
- No new statements, settings or system tables.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `sql-types`: "SQL type names" gains `BYTEA` and `T[]`; new
  requirements "Binary strings", "Binary string text" and "List values".
- `query-execution`: "Literals and their types" (`X'...'`), "Literals
  adapt to their context" (to `BYTEA`), "Casts" (`VARCHAR` ↔ `BYTEA`,
  list → `VARCHAR`), "String functions" (`length` and `||` over
  `BYTEA`), "Value text" (`BYTEA`, lists).
- `parquet-reader`: "Parquet type mapping" (binary columns, list
  columns), "Parquet encodings and codecs" (`LZ4_RAW`, repetition
  levels), "Row-group pruning" (`BYTEA` statistics), "Source file
  column" and "Partition value text" (invalid UTF-8 replaced).
- `cli-shell`: "Output formats" (`BYTEA` and lists in `table`, `csv` and
  `json`).

## Non-goals

- List literals, `make_array`, `array_agg`, list functions, element
  access, `UNNEST`, comparisons and grouping of lists, `T[]` in `CAST`:
  step 10.
- Structs and maps (also as list elements): step 10.
- `encode`/`decode`, `hex`, `sha256` and other functions over `BYTEA`:
  the function library of step 9.
- `BYTEA` and lists at the extension boundary: extension functions keep
  taking and returning `VARCHAR`; the type registry opens in step 19.
- Writing any of these (`COPY TO`): step 7.
- The Hadoop-framed `LZ4` codec, Brotli (an extension, step 19), LZO.
- Files from several writers and TPC-H at SF1: step 5.4.2.
- Flight SQL transfer of lists and `BYTEA`: step 14.

## Impact

- `src/types/`: `SqlType.bytea` and `SqlType.list` (element types interned
  in the database's type registry), `Value` gains bytes and lists, value
  text, casts.
- `src/exec/vector.zig`: a list layout (Arrow `ListView`: offsets and
  sizes per row over a child vector); `get`/`set`, gather and row copies
  in sort, join, hash tables, window and CTE buffers handle it.
- `src/sql/`: the `X'...'` token.
- `src/plan/binder.zig`: type checks that refuse list operations, `BYTEA`
  context for literals, schema combination of list columns.
- `src/parquet/`: schema mapping of binary and list columns, repetition
  and nested definition levels, list assembly; `lz4.zig` (new decoder);
  `codec.zig`.
- `src/plan/partition.zig`, `src/plan/` (filename): UTF-8 replacement.
- `src/cli/output.zig`: JSON arrays for lists.
- Fixtures: new Parquet fixtures from `scripts/fixtures.py`; chosen files
  of `apache/parquet-testing` (LZ4_RAW, lists, binary) in
  `testdata/parquet-testing/`.
- No new dependency.
