## 1. Tests first

- [x] 1.1 Server test "bulk ingest: create" (flight-sql "Bulk ingest"): Create a table from an Arrow schema, Nested and other types, Empty stream, Large ingest
- [x] 1.2 Server test "bulk ingest: modes": Create fails when the table exists, Append by name, Append fails when the table is missing, Replace a table, Replace creates a missing table, Replace fails when the table is missing and may not be created, Create or append
- [x] 1.3 Server test "bulk ingest: errors": Unknown column on append, Failed cast on append, Constraint violation leaves the table unchanged, NULL into a NOT NULL column, Unsupported Arrow type, Values out of range, A map with a repeated key, Ingest into a system schema, Ingest over a view, Temporary table, Transaction id, Unspecified table definition options
- [x] 1.4 Server test "bulk ingest: targets": Ingest into another schema, Ingest into an attached catalog, Names keep their spelling, Ingest in an open transaction
- [x] 1.5 Server test "bulk ingest under the memory limit": Failed replace keeps the old table
- [x] 1.6 Update "server information and unsupported commands": All information (nine values), DoPut with another command
- [x] 1.7 Unit tests of `server/ingest.zig`: the SQL type of every Arrow type, malformed buffers refused, a fuzz test over mutated batches with seeds
- [x] 1.8 Compat: call `ingest(conn)` in `tests/compat/adbc_test.py`, with the nested table

## 2. Wire

- [x] 2.1 `flight.zig`: `CommandStatementIngest` (decode and encode, table definition options), round-trip test
- [x] 2.2 `arrow.zig`: `LargeUtf8`, `LargeBinary`, `LargeList` (read and write), test

## 3. Session

- [x] 3.1 `session/ingest.zig`: request types (`Column`, `Reader`, `Batch`, options), the stream version, the generated statements' text
- [x] 3.2 `Session.ingest`: `RunMode.ingest`, the generated statements (D4), `Held` resolving the stream

## 4. Server

- [x] 4.1 `server/ingest.zig`: fields to SQL types interned in `db.lists` (D1, D6), validation (D5), readers
- [x] 4.2 `flight_sql.zig`: `DoPut` with `CommandStatementIngest`; `sql_info.zig`: ids 10 and 11 (D8)

## 5. Docs and verification

- [x] 5.1 `zig build compat` passes (ADBC ingest)
- [x] 5.2 `AGENTS.md` (engine notes, client protocol notes, layout), `ARCHITECTURE.md`, `README.md`, `ROADMAP.md` (step 16.5; the open question of streamed `DoPut` bodies, D7)
- [x] 5.3 `zig build check` passes and `openspec validate bulk-ingest --strict` passes
