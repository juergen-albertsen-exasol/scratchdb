## Why

scratchdb reads Parquet files and holds tables in memory, but nothing it
computes can leave the process except as a result set. Step 9 of
`ROADMAP.md` adds `COPY ... TO`: a table or query result written to one
local Parquet, CSV or JSON file. It is the first thing scratchdb writes to
disk, and its Parquet writer (with our own Snappy encoder, decided
2026-12-02) is the one step 10.2 builds persistent tables on.

## What Changes

- **`COPY <table> TO '<path>' [[WITH] (<options>)]`** and **`COPY (<query>)
  TO '<path>' [[WITH] (<options>)]`**. `<table>` is a table or view name,
  optionally qualified. The statement returns one row with one `BIGINT`
  column `count`, the number of rows written, as `INSERT` does.
- **Options** `FORMAT parquet|csv|json`, `OVERWRITE [boolean]`, `HEADER
  [boolean]` and `DELIMITER '<char>'`, as the reference specifies: each at
  most once, names and words case-insensitive, unknown options and invalid
  values `binding` errors that name them.
- **Format** from `FORMAT`, else from the extension (`.parquet`, `.csv`,
  `.json`/`.jsonl`/`.ndjson`, case-insensitive).
- **Parquet writer** (our own): every SQL type except lists, columns
  `OPTIONAL`, `PLAIN` encoding, data pages v1, Snappy compression (our own
  encoder), row groups of up to 122,880 rows with min/max and null-count
  statistics, so scratchdb prunes row groups of the files it writes. Files
  are read back by DuckDB and pyarrow (new conformance suite `export`).
- **CSV writer:** RFC 4180 style, header line unless `HEADER false`, NULL as
  an empty field, an empty string as `""`, values as their value text.
- **JSON writer:** newline-delimited objects keyed by column name; a NULL
  leaves its key out; numbers and booleans bare, lists as arrays, other
  values as strings of their value text.
- **Existing targets:** an existing file is an `io` error unless
  `OVERWRITE`; a directory is an `io` error; a missing parent directory is
  an `io` error (none are created); a path ending in `/` is a `binding`
  error.
- **Atomic:** the file is written under a temporary name in the target's
  directory and moved into place when complete; a failing `COPY` leaves the
  file system as it was.
- **Transactions:** `COPY` reads the snapshot of the transaction it runs
  in; the file is written at once and `ROLLBACK` does not remove it.
- SLT label `copy` becomes supported.

Adapted from the reference (reasons in `design.md`): `count` is `BIGINT`
(scratchdb has no unsigned types, decided 2026-12-03); list columns cannot
be written to Parquet yet (`type` error, until step 11); the `DESCRIBE`
scenarios wait for step 12 and do not pin the nullability column.

## Capabilities

### New Capabilities
- `data-export`: `COPY ... TO` with Parquet, CSV and JSON writers, options,
  overwrite protection and atomic writes (from `openspec/reference/data-export/`).

### Modified Capabilities
None. (`COPY` is a new statement; `query-execution`'s statement list is not
enumerated in a requirement.)

## SQL surface

- Statement: `COPY { <name> | ( <query> ) } TO '<path>' [ [WITH] ( <option> [, ...] ) ]`
- Options: `FORMAT`, `OVERWRITE`, `HEADER`, `DELIMITER`.
- No functions, settings or system tables.

## Non-goals

- `COPY ... FROM` and reading CSV or JSON files (later steps).
- Writing several files (`PARTITION_BY`, `PER_THREAD_OUTPUT`), globs or
  directories as targets.
- Compression and encoding options (`COMPRESSION`, `ROW_GROUP_SIZE`,
  dictionary encoding): step 19 chooses encodings; a zstd encoder is the
  open question of step 18.
- Writing list columns to Parquet (step 11, with nested types).
- Remote targets (`s3://`, step 24), restricting which paths may be
  written (step 20), encrypted Parquet.
- Marking Parquet columns `REQUIRED` from `NOT NULL` information.

## Impact

- `src/sql/`: `ast.Copy`, parser (`COPY` is not reserved).
- `src/plan/binder.zig`: `bindCopy` (options, format, target checks, the
  query).
- `src/parquet/`: `thrift` writer, Snappy encoder, `writer.zig` (pages,
  levels, statistics, footer).
- `src/types/`: CSV fields and JSON strings shared by the CLI and `COPY`.
- `src/fs/`: atomic file creation (`fs/output.zig`).
- `src/exec/copy.zig`: the sink that feeds the three writers.
- `src/session/session.zig`: runs `COPY` in the statement's transaction.
- `scripts/conformance.py`: suite `export` (DuckDB and pyarrow read our
  files).
- No new dependency.
