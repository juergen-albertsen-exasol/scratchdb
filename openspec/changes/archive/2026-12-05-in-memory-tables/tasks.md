## 1. Tests from the spec scenarios

Every file starts with `# spec: openspec/specs/<capability>/spec.md — <Requirement>`.
The existing files in `tests/slt/table-storage/` lose their `onlyif tables`
lines and are adapted to the scenarios below.

- [x] 1.1 `tests/slt/table-storage/create_table.slt` ("Create a table"). Scenarios:
  - "Columns and types" (the `DESCRIBE` records stay `onlyif introspection`);
  - "Empty table";
  - "Name already exists";
  - "IF NOT EXISTS and OR REPLACE";
  - "Both IF NOT EXISTS and OR REPLACE";
  - "Unknown type";
  - "Column named twice";
  - "Key over an unknown column";
  - "Two primary keys";
  - "Unsupported column definitions".

  Also cover: `NULL` as a column constraint; constraints in any order (`UNIQUE NOT NULL DEFAULT 1`); every type family as a column type (one row each, read back with `typeof`), `UUID`, `BYTEA`, `INTERVAL` and `TIMESTAMP WITH TIME ZONE` included.
- [x] 1.2 `tests/slt/table-storage/table_names.slt` ("Table names"). Scenarios:
  - "Case-insensitive names keep their spelling";
  - "Alias, column list and joins";
  - "A CTE hides a table";
  - "Unknown table".

  Also cover: a table in a scalar, `IN`, `EXISTS` and correlated subquery; a table in `LATERAL`, a set operation, a window query and a `GROUP BY` query; a table joined with a Parquet file; `t.*` and `EXCLUDE` over a table.
- [x] 1.3 `tests/slt/table-storage/insert.slt` ("Insert rows"). Scenarios:
  - "Insert values with defaults";
  - "Column list in another order";
  - "DEFAULT in VALUES and DEFAULT VALUES";
  - "Insert from a query";
  - "Query without rows";
  - "Unknown table";
  - "Unknown or repeated column";
  - "Wrong number of values".

  Also cover: an insert of more than one batch (the 3,000 rows of `'testdata/dictionary_fallback.parquet'` and a second insert of 3 rows, `count(*)` and `sum` checked, so a partly filled segment is copied); one-row inserts repeated 3,000 times are left to the corpus; `INSERT ... WITH ... SELECT ... ORDER BY ... LIMIT`; strings longer than 12 bytes and list values read back after the source statement ended.
- [x] 1.4 `tests/slt/table-storage/conversions_on_insert.slt` ("Conversions on insert"). Scenarios:
  - "Numbers convert in either direction";
  - "Out of range";
  - "Anything into VARCHAR";
  - "Literals adapt, expressions do not";
  - "Timestamps into dates";
  - "Booleans and numbers do not mix";
  - "Each VALUES row converts on its own".

  Also cover: `TIMESTAMP` into `TIMESTAMP WITH TIME ZONE` under `SET TimeZone = 'Asia/Tokyo'`; a run-time out-of-range value (`INSERT INTO t (ti) SELECT x * 100 FROM 'testdata/people.parquet'`-style, failing with `execution`); `UUID` and `BYTEA` into `VARCHAR`; a `VARCHAR` expression into `UUID` failing with `type`.
- [x] 1.5 `tests/slt/table-storage/default_values.slt` ("Default values"). Scenarios:
  - "Expressions as defaults";
  - "Constraints after a default";
  - "Evaluated at insert";
  - "Clock defaults";
  - "Forbidden default expressions";
  - "Default of the wrong type".

  Also cover: a window call as a default (`binding`); `DEFAULT 'abc'` for an `INTEGER` column (`type` at `CREATE TABLE`); a default used by `INSERT ... SELECT` with a column list.
- [x] 1.6 `tests/slt/table-storage/constraints.slt` ("Constraints are enforced"). Scenarios:
  - "NOT NULL";
  - "NOT NULL with a NULL default";
  - "Duplicate primary key against existing rows";
  - "Duplicate key within one insert";
  - "Primary key implies NOT NULL";
  - "Composite unique key with NULLs";
  - "Composite primary key";
  - "Keys compare as GROUP BY does".

  Also cover: a duplicate found in a later batch of one insert (3,000 distinct keys then one repeated); two keys on one table (`PRIMARY KEY` and `UNIQUE`), each violated once; after a failed insert, the same keys insert successfully (the index rolled back).
- [x] 1.7 `tests/slt/table-storage/atomic_statements.slt` ("Atomic statements"). Scenarios:
  - "Evaluation error inserts nothing";
  - "Failure in a later batch inserts nothing";
  - "Failed CREATE TABLE AS leaves no table";
  - "Failed OR REPLACE keeps the old table".

  The header comment says that "Concurrent inserts lose nothing" comes with step 8.3.
- [x] 1.8 `tests/slt/table-storage/snapshot_reads.slt` ("Snapshot reads"). Scenario "Insert from the same table"; also a self-insert over more than one segment (3,000 rows doubled). The header comment says that "Insert during a scan" comes with step 8.3.
- [x] 1.9 `tests/slt/table-storage/create_table_as.slt` ("Create a table from a query"). Scenarios:
  - "Table from a Parquet file" (the `information_schema` record stays `onlyif introspection`);
  - "Expression column names carry over";
  - "NULL columns become VARCHAR";
  - "List columns are copied";
  - "Empty query";
  - "Duplicate column names";
  - "IF NOT EXISTS keeps the table".

  Also cover: `CREATE OR REPLACE TABLE t AS SELECT * FROM t` (reads the old version); the new table has no constraints (`INSERT` of NULLs and duplicates works).
- [x] 1.10 `tests/slt/table-storage/drop_table.slt` ("Drop a table"). Scenarios: "Drop and re-query", "Drop unknown table", "Name free again".
- [x] 1.11 `query-execution`: in `tests/slt/query-execution/`, add "A table as table reference" to the file covering "Execute SQL queries without tables" and run "Constraint violation" in `categorized_errors.slt` (drop its `onlyif tables`).
- [x] 1.12 Labels (design D10): add `schemas` and `views` (step 8.2) to `known_labels` in `src/slt/runner.zig`; relabel the records in `tests/slt/catalog/*.slt`, `tests/slt/data-export/copy_to_file.slt` and `tests/slt/memory-management/*.slt` so every scenario runs whole or not at all once `tables` is supported; gate the whole "ROLLBACK undoes nothing" scenario in `transaction_statements.slt` with `transactions`.
- [x] 1.13 Unit tests: the parser for every new statement form and its errors (with fuzz seed inputs for the new statements added to the parser's fuzz test); `GroupTable.truncate` (insert, rehash, truncate, look up: removed keys gone, earlier keys found); reference counts of versions and segments (a statement holding a version keeps it alive across `DROP TABLE`; everything freed afterwards, checked by `std.testing.allocator`).

## 2. Parser

- [x] 2.1 `ast.CreateTable`, `ast.ColumnDef`, `ast.TableKey`, `ast.Insert`, `ast.DropTable` and the three statement kinds (design D1).
- [x] 2.2 `CREATE [OR REPLACE] TABLE [IF NOT EXISTS] name (...)` and `... AS query`: column definitions, constraints in any order, `DEFAULT` parsed above `NOT`/`IS`/`LIKE`/`IN`/`BETWEEN`, table keys, the `syntax` errors of D1.
- [x] 2.3 `INSERT INTO name [(cols)] VALUES ... | query | DEFAULT VALUES`, `DEFAULT` as a `VALUES` item; `DROP TABLE [IF EXISTS] name`.

## 3. Storage and execution

- [x] 3.1 `src/exec/table.zig`: `Catalog`, `Table`, `Version`, `Segment` with reference counts, creating, replacing and dropping (design D2); `Database.tables`, freed in `Database.deinit`.
- [x] 3.2 `GroupTable.truncate` in `exec/hash.zig` and the key index of D8.
- [x] 3.3 The table scan: `bound.Source.table`, pushed segment by segment in `pipeline.runQuery` (design D3), with a test that the segment's vectors are unchanged after a filter and a projection ran over them.
- [x] 3.4 `src/exec/insert.zig`: the insert sink (copy into segments with the copy-on-write of the last segment, NOT NULL, keys, rollback on error) and `Built` (design D7).

## 4. Binder and session

- [x] 4.1 `binder.Env.tables` and table references in `FROM` (CTE first, then table, then the error), holding the bound version (design D4).
- [x] 4.2 `assignConversion` (design D6) with its `type` error and hint.
- [x] 4.3 `bindCreateTable` with defaults checked (design D5) and the `AS query` columns (`NULL` to `VARCHAR`, duplicate names).
- [x] 4.4 `bindInsert`: column list, `VALUES` rows bound against the target types, `DEFAULT`, `DEFAULT VALUES`, defaults re-bound from their text, the count checks.
- [x] 4.5 Session dispatch (design D9): the three statements, publishing, `count` results, versions released after every statement.
- [x] 4.6 Add `tables` to `SessionEngine.supported` in `src/slt.zig`; remove the `onlyif tables` lines that are left; `zig build test` passes.

## 5. SQLite corpus (design D11)

- [x] 5.1 `scratchdb-slt --dialect sqlite`: engine conditions, value-per-line comparison with type-letter formatting, MD5 hashing and the hash threshold, labels after the sort mode ignored; unit tests in `src/slt/` for each (a small corpus-style file with a hashed result, an `onlyif mysql` record, a `skipif sqlite` record, an `R` column).
- [x] 5.2 `scripts/conformance.py`: the `sqlite` suite (pinned commit and SHA-256 of the mirror's tarball, unpacked under `zig-out/conformance/sqlite/`), `--slt` and `--file`, per-file failure counts, `Outcome.failures`, the count rules for `known-failures.txt`; `build.zig` builds `scratchdb-slt` for `zig build conformance` and passes it.
- [x] 5.3 Run the suite; write `tests/conformance/sqlite/known-failures.txt` with each file's count and a reason per group of files; measure the run time on the Mac and record it in design D11. If the nightly CI run would grow by more than 30 minutes, stop and ask the owner which files the nightly run takes (note it here).
- [x] 5.4 Look through the failures for bugs in what this change built (as opposed to missing features such as `CREATE INDEX`) and fix them with a `.slt` record each.

## 6. Documentation

- [x] 6.1 `ARCHITECTURE.md`: `exec/table.zig` and `exec/insert.zig` in the module table, a "Tables" section, the new statements in "How a statement runs", "Where the planned parts attach" for steps 8.2, 8.3, 10.2 and 13 (design D12).
- [x] 6.2 `AGENTS.md`: "Engine notes" for the new statements, the catalog and the insert path; the `onlyif` label list (`tables` done; `schemas`, `views` for 8.2); "Conformance suites" for `sqlite`; "Repository layout" text for `src/exec/` mentions tables.
- [x] 6.3 `README.md`: tables (`CREATE TABLE`, `INSERT`, `CREATE TABLE AS` from a Parquet file, `DROP TABLE`) with an example.
- [x] 6.4 `ROADMAP.md` (the `in progress` link is set at proposal): step 8.1 `in progress` with a link to this change (at proposal); when archiving, remove the "Decided" rows this change holds (table layout, table name case, `DEFAULT` expressions, all-`NULL` columns; the list-columns row keeps its step-11 part), and move the step-8 conformance row's 8.1 part into the archive.
- [x] 6.5 Record in this `design.md` whatever the implementation changed or revealed; after archiving, fix the Purpose of `openspec/specs/table-storage/spec.md` and remove "but no stored tables yet" from the Purpose of `openspec/specs/query-execution/spec.md`.

## 7. Verification

- [x] 7.1 `zig build check` passes.
- [x] 7.2 `openspec validate in-memory-tables --strict` passes.
