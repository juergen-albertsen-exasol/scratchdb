## Context

The Flight SQL server (`src/server/`) answers handshakes, statement and
prepared queries, updates and `GetSqlInfo`; the metadata commands are
`UNIMPLEMENTED`. `information_schema` (`session/introspection.zig`)
already lists catalogs, schemas, tables, views and columns as SQL sees
them, attached catalogs and the session's own uncommitted changes
included. Keys are not listed anywhere in SQL yet. `GetSqlInfo` builds
its Arrow arrays directly and uses the command itself as its ticket.

The reference requirements "Catalog metadata", "Type information" and
"Keys" were written before attached catalogs existed and assumed a
`pg_catalog` schema, which `ROADMAP.md` has since dropped. The owner
asked for this change to be proposed and implemented on the agent's
assumptions; each decision below records which one was taken, with the
comparison, so the owner can revisit it.

## Goals / Non-Goals

**Goals:** the three reference requirements, adapted; keys through SQL
first; ADBC's and JDBC's metadata scenarios in `zig build compat`.

**Non-Goals:** see the proposal (no `pg_catalog`, no nested types in type
info, no foreign keys, no Flight SQL field metadata, no new `GetSqlInfo`
values).

## Decisions

### D1. Metadata is SQL over `information_schema`, run in the token's session

Each command becomes a query over `information_schema`, run with
`Session.execute` under the entry's `call_lock`, and its rows are copied
into Arrow arrays of the schema the protocol fixes. So the Flight calls
show exactly what SQL shows (principle "everything through SQL":
interfaces add presentation only), including attached catalogs and the
session's own uncommitted DDL, and need no catalog walking of their own.

```sql
-- GetTables(catalog, schema pattern, table pattern)
SELECT table_catalog, table_schema, table_name,
       CASE WHEN table_schema = 'information_schema' THEN 'SYSTEM TABLE'
            WHEN table_type = 'BASE TABLE' THEN 'TABLE' ELSE table_type END
FROM information_schema.tables
WHERE table_catalog = '<catalog>' AND table_schema LIKE '<pattern>' AND table_name LIKE '<pattern>'
ORDER BY 1, 2, 3
```

Filters are added only when present. Values are written as string
literals with `'` doubled; patterns go to `LIKE`, whose default escape
`\` and case-sensitive matching are exactly the protocol's pattern rules.
A catalog filter is an equality, so `""` matches nothing on its own. The
table types filter is applied to the rows afterwards in Zig (a short
list).

Alternatives: walking `Catalog` snapshots in the server (duplicates
`introspection.zig` and its transaction view, and `server` would reach
into `exec`); parameters instead of literals (the prepared path is heavier
and literals with `'` doubled are safe, since our strings have no
backslash escapes).

### D2. The ticket is the command; rows are read at `DoGet`

As for `GetSqlInfo`, `GetFlightInfo` answers the fixed schema with
`total_records` -1 and the descriptor's command as the ticket; `DoGet`
decodes it and runs the queries then. Nothing is held per token, a ticket
can be redeemed again, and metadata follows DDL between the two calls,
which the reference allows ("at the time of the call"). Rows are sent in
batches of at most 2,048.

### D3. Table schemas bind `SELECT * FROM <object>`

For `include_schema`, each listed object is opened with `Session.open`
of `SELECT * FROM "<catalog>"."<schema>"."<name>"` (bound, never run; the
`Query` is released at once), and its columns go through
`results.fields`, so the schema equals what a query over Flight SQL
returns, time zone of `TIMESTAMP WITH TIME ZONE` included. Nullability
comes from one query over `information_schema.columns` with the same
filters (`is_nullable = 'NO'`). A view whose query no longer binds gets a
schema without fields, as `information_schema.columns` lists no columns
for it. This costs one bind per listed object; metadata calls are rare
and lists short.

### D4. Attached catalogs are listed (the reference: only `scratchdb`)

`GetCatalogs` returns every catalog of `information_schema.catalogs`,
ordered by name as the protocol asks, and the catalog filter matches any
of them. The reference's single row predates `ATTACH` (step 10.2.3);
hiding attached catalogs would make Flight show less than SQL. DuckDB's
ADBC driver and its `information_schema` list attached databases as
catalogs; PostgreSQL has one catalog per database (from documentation).

### D5. The empty catalog matches nothing (the reference: matches `scratchdb`)

The Flight SQL protocol says "an empty string retrieves those without a
catalog"; every object here has one. This is also recorded under "Client
protocol notes" in `AGENTS.md`. Clients that mean "any" omit the field
(ADBC, JDBC with `null`).

### D6. Key names are generated as DuckDB does (the reference: NULL)

Keys become visible in SQL through `information_schema.table_constraints`
and `key_column_usage` (standard tables; PostgreSQL and DuckDB have both),
which need a constraint name to join on. Constraints cannot be named in
`CREATE TABLE` yet, so the name is generated: table, key columns, and
`_pkey`/`_key` (`orders_id_pkey`), as DuckDB does (tested locally with
DuckDB). PostgreSQL names a primary key `<table>_pkey` and a unique key
`<table>_<columns>_key`; DuckDB's form is used for both kinds so they read
alike. `GetPrimaryKeys` reports that name as `key_name`. `NOT NULL` is no
row of `table_constraints` (DuckDB lists it as `CHECK`, PostgreSQL does
not list it); names may repeat across tables, so joins match table too.

### D7. Type info: 16 scalar types, `UUID` added as BINARY

The table is built in Zig from a constant list (no SQL: it is protocol
presentation of fixed facts). `UUID` (sent as `FixedSizeBinary(16)` with
the `arrow.uuid` extension) is listed with XDBC `BINARY` (-2). Lists,
arrays/`VECTOR`, structs and maps have no XDBC code (the protocol's
`XdbcDataType` stops at the JDBC scalar codes) and are left out, as are
extension types. Further columns: `literal_prefix`/`literal_suffix` `'`
for `VARCHAR` and the date/time types, `X'`/`'` for `BYTEA`; `searchable`
3 (full) for `VARCHAR`, 2 (basic) otherwise; `unsigned_attribute` false
for numbers, NULL otherwise; `num_prec_radix` 10 for exact and 2 for
floating numbers; `sql_data_type` 9 (`DATETIME`) with `datetime_subcode`
1/2/3 for `DATE`/`TIME`/`TIMESTAMP` (ODBC's codes); `column_size` the
precision (digits, bits for floats, characters of the text form for
dates and times, 16 bytes for `UUID`).

### D8. ADBC's `rowcount` for DML run as a query: keep `total_records` as the rows sent

The open question assigned to this step. `FlightInfo.total_records` stays
the number of rows `DoGet` sends (one `count` row for DML), as the
protocol defines it; ADBC's `executemany` and JDBC's `executeUpdate` read
correct counts through updates. Reporting the count there would make
`total_records` disagree with the rows a client receives. The question is
removed from `ROADMAP.md`'s open questions with this reference.

## Risks / Trade-offs

- A metadata call in a session runs SQL in that session: inside an open
  transaction it sees its changes (intended), and a failing query (a bad
  pattern such as a trailing `\`) fails the call with `INVALID_ARGUMENT`
  and the SQL message, leaving the session usable.
- Each `include_schema` row binds a query: thousands of views cost
  thousands of binds per call. Acceptable for now.
