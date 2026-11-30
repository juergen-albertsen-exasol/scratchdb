## Why

scratchdb can read Parquet files and hold tables in memory, but it cannot write
results anywhere except to the client. Exporting query results to a file is the
missing half of "Parquet in, Parquet out", and agents need it to hand results to
other tools. DataFusion's own `COPY ... TO` is reachable today without a spec:
it silently overwrites files, leaves partial files behind when a query fails,
writes Parquet into a file named `.csv`, and uses DataFusion-specific syntax
(`STORED AS`, `OPTIONS ('format.has_header' 'false')`).

## What Changes

- New statement `COPY <table> TO '<path>' [[WITH] (<option>, ...)]` and
  `COPY (<query>) TO '<path>' [[WITH] (<option>, ...)]`, writing exactly one
  Parquet, CSV or JSON (newline-delimited) file.
- Options: `FORMAT parquet|csv|json`, `OVERWRITE [boolean]`, and for CSV
  `HEADER [boolean]` (default true) and `DELIMITER '<char>'` (default `,`).
- Format comes from the extension (`.parquet`, `.csv`, `.json`, `.jsonl`,
  `.ndjson`) or `FORMAT`; contradicting both is an error.
- An existing target is an error unless `OVERWRITE` is given; a missing parent
  directory is an error (not created); a directory target is an error.
- The write is atomic: a failing `COPY` leaves no file behind and leaves an
  overwritten target unchanged.
- `COPY` returns one row with a `count` column, like `INSERT`.
- DataFusion's `COPY` syntax (`STORED AS`, `PARTITIONED BY`, raw
  `OPTIONS (...)`) is no longer accepted. It was never specified, so this is not
  a breaking change of specified behavior.

SQL surface: the `COPY ... TO` statement. No new functions, settings or system
tables.

## Capabilities

### New Capabilities
- `data-export`: writing a table or query result to a local Parquet, CSV or JSON
  file with `COPY ... TO`: syntax, options, format selection, overwrite and
  atomicity rules, result, errors.

### Modified Capabilities

None.

## Non-goals

- Writing directories of files, partitioned output (`PARTITIONED BY`), or
  object storage targets (step 6).
- Parquet writer options (compression, row group size), CSV options beyond
  `HEADER` and `DELIMITER` (quote, escape, NULL string), JSON arrays.
- `COPY ... FROM` (importing into a table).
- Restricting which paths may be written; that is decided in step 3 (file access
  over the Postgres wire protocol) and step 4 (permissions).
- `~` expansion or environment variables in paths.

## Impact

- `crates/core`: a new `copy.rs` module (statement parsing, target checks,
  building and running DataFusion's copy plan, atomic rename); `session.rs`
  routes `COPY` statements to it.
- `crates/core/tests/slt.rs`: enable `__TEST_DIR__` substitution so SQL logic
  tests can write into a per-file temporary directory.
- No new crate dependencies.
