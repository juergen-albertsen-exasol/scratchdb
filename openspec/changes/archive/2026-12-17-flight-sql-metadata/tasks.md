## 1. Tests first

- [x] 1.1 SQL logic test `tests/slt/sql-admin/information_schema_keys.slt` (sql-admin "information_schema": Keys are listed, A table without keys; also attached catalogs, quoted names, and the information_schema table list in `introspection.slt`)
- [x] 1.2 Server test "catalog metadata" (flight-sql "Catalog metadata"): Catalogs, Attached catalogs, Schemas, Schema pattern, User tables and views, System tables, A pattern ending in the escape character, Table name pattern, Table schemas, A view that no longer binds, Unknown table, Table types, Ticket from GetFlightInfo
- [x] 1.3 Server test "metadata follows DDL and the own transaction": Metadata follows DDL, Uncommitted DDL of the own session
- [x] 1.4 Server test "type information": All types, One type code
- [x] 1.5 Server test "keys": Single-column primary key, Composite primary key without a schema, No primary key, Foreign keys
- [x] 1.6 Update "server information and unsupported commands" (A command of a later step: only `CommandStatementIngest`)
- [x] 1.7 Compat: call `metadata(conn)` in `tests/compat/adbc_test.py` and `tests/compat/FlightJdbcTest.java`

## 2. Wire

- [x] 2.1 `flight.zig`: `CommandGetDbSchemas`, `CommandGetTables`, `CommandGetPrimaryKeys` (also exported and imported keys), `CommandGetCrossReference`, `CommandGetXdbcTypeInfo` (decode and encode; absent and empty strings told apart), round-trip tests and fuzz seeds

## 3. SQL

- [x] 3.1 `introspection.zig`: `table_constraints` and `key_column_usage` with generated names (D6)

## 4. Server

- [x] 4.1 `server/metadata.zig`: result schemas of every metadata command, queries over `information_schema` (D1), table schemas (D3), type info table (D7), arrays in batches of at most 2,048 rows
- [x] 4.2 `flight_sql.zig`: `GetFlightInfo` and `DoGet` of the metadata commands (D2)

## 5. Docs and verification

- [x] 5.1 `zig build compat` passes (ADBC and JDBC metadata)
- [x] 5.2 `AGENTS.md` engine notes and client protocol notes, `ARCHITECTURE.md`, `README.md`, `ROADMAP.md` (step 16.4, the `rowcount` question per D8)
- [x] 5.3 `zig build check` passes and `openspec validate flight-sql-metadata --strict` passes
