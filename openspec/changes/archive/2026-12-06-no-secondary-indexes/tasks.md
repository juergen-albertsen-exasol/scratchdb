## 1. Tests from the spec scenarios

- [x] 1.1 `tests/slt/table-storage/no_secondary_indexes.slt` ("No secondary indexes"). Scenarios:
  - "CREATE INDEX is refused" (message and hint, the table unchanged);
  - "Every form of index statement is refused".
- [x] 1.2 Parser unit tests in `src/sql/parser.zig`: the message, its position at `INDEX` or `UNIQUE`, and the hint; `CREATE UNIQUE` alone and `CREATE OR REPLACE VIEW` keep their messages.

## 2. Implementation

- [x] 2.1 `noIndexes` in `src/sql/parser.zig`, called from `createTable` and `dropTable` before `laterObject` (design D1).

## 3. Docs and verification

- [x] 3.1 The reason for `CREATE INDEX` in `tests/conformance/sqlite/known-failures.txt` says it is permanent.
- [x] 3.2 `ROADMAP.md`: the "No secondary indexes" row points to this change for the error.
- [x] 3.3 `zig build check`.
