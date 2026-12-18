## Context

Step 16.5 of `ROADMAP.md`. The reference requirement "Bulk ingest"
(`openspec/reference/flight-sql/spec.md`) was written before the engine
had struct, map and fixed-size array types, before `ATTACH`, and with a
Postgres catalog in mind. The server already receives a `DoPut`'s whole
body (design D4 of flight-sql-prepared-statements), reads Arrow IPC
schemas and record batches (`wire/arrow.zig`), and turns Arrow values
into SQL values for parameters (`server/params.zig`, scalars only). The
session runs `CREATE TABLE`, `DROP TABLE` and `INSERT ... SELECT` with
every check ingest needs: name resolution, casts, defaults, `NOT NULL`,
keys, streaming loads into `loads/` with a data directory.

The owner asked on 2026-12-18 for this step to be proposed and applied
on the agent's recommendations; D1 and D2 are those recommendations,
D3 to D9 follow from the code.

## Goals / Non-Goals

**Goals:** the four ADBC modes; every Arrow type with a SQL type, nested
ones included; the same checks and errors as `INSERT`; all or nothing.

**Non-Goals:** reading the request as it arrives (see D7), temporary
tables, Flight SQL transaction ids, dictionary-encoded or view-typed
fields.

## Decisions

### D1. Nested Arrow types become the engine's nested types

`List` and `LargeList` become lists (`T[]`), `FixedSizeList(n)` arrays
(`T[n]`, sizes 1 to 100,000 as `CREATE TABLE` allows), `Struct` structs
with the Arrow field names, `Map` maps. The reference refused structs and
maps because the engine it was written for had none.

How others do it (from documentation): DuckDB's ADBC driver ingests
through its Arrow scan, so lists, structs, maps and fixed-size lists
become `LIST`, `STRUCT`, `MAP` and `ARRAY` columns; PostgreSQL's ADBC
driver writes lists as arrays and refuses structs and maps (Postgres has
no anonymous composite type); Snowflake loads nested values as
`VARIANT`/`OBJECT`/`ARRAY`.

Rejected: lists only (as PostgreSQL), or no nested types (as the
reference): the engine has the types, and Polars and pandas frames carry
them.

`LargeUtf8`, `LargeBinary` and `LargeList` (64-bit offsets) are added to
the Arrow reader: Polars exports strings as `large_string`, so without
them a Polars frame cannot be ingested. View types (`Utf8View`,
`ListView`) and dictionaries stay unsupported.

### D2. Any catalog SQL reaches

The target catalog may be unset or empty (the main catalog), `scratchdb`,
or an attached catalog. The reference allowed only `scratchdb` because
there were no attached catalogs; SQL writes to them, so ingest does too.
A catalog that does not exist is the `binding` error `CREATE TABLE`
gives (`catalog "other" does not exist`).

### D3. Names as quoted SQL names

The reference said names are "used exactly as given, with case
significant". The engine matches names ASCII case-insensitively and
keeps their spelling (`CREATE TABLE "Mixed Case"` and a later `"mixed
case"` name the same table), so ingest names behave as quoted names do:
a created table keeps the given spelling, an existing table is found as
SQL finds it. A table name of `""` is a `binding` error (`the table name
is empty`); an empty schema or catalog means the default, since ADBC
leaves them empty when not set.

`pg_catalog` does not exist (no Postgres catalog emulation), so ingest
into it is `schema "pg_catalog" does not exist`.

### D4. Ingest runs as generated SQL over a stream table

`Session.ingest` (`session/ingest.zig`) takes a request: target names,
the two options, the columns (name, SQL type, not null) and the batches
(per column a `Reader`: `get(ctx, row) Value`). It runs under the
database lock in the statement machinery of `runStatement` (`RunMode
.ingest`), so it is one statement: its own transaction and commit
without an open one, a mark and restore inside one.

1. The server has already mapped the fields to SQL types, interning
   nested ones in the database's `types.ListTypes` (`db.lists`, which
   has a mutex of its own), so no intermediate shape is needed. (The
   proposal had the session intern `Shape`s under the lock; interning
   needs no database lock, so the simpler form won in implementation.)
2. The batches are copied into a `Version` of fresh segments in the
   database's accounting allocator (`Segment.create`, `Vector.set`,
   which copies strings, lists and structs), so the stream counts
   against `memory_limit`; running out is the usual `resources` failure.
3. It decides by looking the target up (`resolveName`, then
   `Schema.find`) and runs generated statements through `parse` and
   `runInTransaction` in the same transaction:
   - exists and `FAIL`: `CREATE TABLE <target> (...)`, which fails with
     `already exists` (or the view's message);
   - exists and `APPEND`: the insert only;
   - exists and `REPLACE`: `DROP TABLE <target>` (a view fails here
     with `DROP TABLE`'s message), then create and insert;
   - missing and `FAIL`: the insert only, which fails with `does not
     exist` (or the schema's or catalog's message);
   - missing and `CREATE`: create and insert.
   `CREATE TABLE` names every column with its type as
   `information_schema` writes it (`introspection.typeName`, which
   quotes struct field names) and `NOT NULL` for non-nullable fields.
   The insert is `INSERT INTO <target> (<fields>) SELECT * FROM
   "ingest stream"`; names are quoted with `"` doubled.
4. `Held.find` resolves the unqualified name `ingest stream` to the
   stream's version while `Session.stream` is set (only during step 3;
   targets are always written with catalog and schema, so they never
   reach it), as a system table: no table object, nothing retained.

So `INSERT` does the work: casts by assignment rules, defaults, `NOT
NULL`, keys against held and stored rows, and with a data directory
rows beyond 122,880 go to a load file (step 10.2.4). Its count is the
answer.

Rejected: a new bound source kind that reads Arrow arrays directly
(saves the copy into segments, but adds a source to the binder, the
pipeline and the parallel scan, which tables already have); converting
rows into `ParameterValue`s and running a prepared `INSERT` per row
(1,000,000 statements); SQL text with literals (parsing and binding
megabytes of text).

### D5. Arrow values are validated before anything reads them

The Arrow reader checks flatbuffer offsets and that buffers lie in the
body, not their contents. `server/ingest.zig` walks every column of
every batch first (`Column.check`): buffer sizes for the length, offsets
non-decreasing and within the child, child lengths, every valid value in
range (dates, times, timestamps, decimal digits within the precision,
UTF-8), and for maps that no key is NULL or repeats (compared by
`types.value.order`). A failure is a `type` error naming the field (a
map's keys: `execution`, as `MAP {...}` gives it). Buffers that do not fit
their arrays (a short buffer, decreasing offsets, NULLs without a validity
buffer) are not a SQL error but a broken message: `INVALID_ARGUMENT`
with `malformed ingest stream: the buffers of field "<name>" do not fit
its arrays`. Only then are the
readers handed to the session, whose `get` cannot fail; a list's value
is a `ListRef` over the child's reader, a struct's a `StructRef` over
its fields' readers, so `Vector.set` copies them without an intermediate
form.

Unsigned and wide values: `UInt64` becomes `DECIMAL(20,0)` (an `i128`),
decimals whose precision is up to 18 are stored in `i64` by `Vector.set`,
which is why digits beyond the precision must be refused before.

### D6. Errors before anything is created

The schema is mapped to SQL types before the session is called: an
unsupported field is a `type` error naming it (with its path inside a
nested field, `s.a`), and nothing was created. A schema the reader
cannot read at all (a dictionary, a view type, an unknown type id) has
no names to give: `type` error `the Arrow schema has a field of a type
that cannot be ingested`, with the list of such types as a hint.

A value that cannot be assigned to an existing column (`Utf8` into an
`INTEGER` on append) fails as `INSERT ... SELECT` does, at binding:
`type` error `cannot assign VARCHAR to column "id" of type INTEGER`, not
per value.

`temporary`, a transaction id and missing or `UNSPECIFIED` options are
checked before the stream is read.

### D7. The whole body, as every DoPut

The server keeps receiving a `DoPut` whole (at most 256 MiB) before it
answers, as statement updates and parameter values do. An ingest
therefore holds the body (outside the accounting allocator, as every
request body), the stream table and, without a data directory, the
table's new rows. Reading the stream while it arrives, and inserting
batch by batch, needs the HTTP/2 layer to hand a call its data as it
comes; that is recorded as an open question in `ROADMAP.md`.

### D8. Server information

`GetSqlInfo` answers `FLIGHT_SQL_SERVER_BULK_INGESTION` (id 10) `true`
and `FLIGHT_SQL_SERVER_INGEST_TRANSACTIONS_SUPPORTED` (id 11) `false`,
both booleans.

### D9. An open transaction

The reference refused Flight SQL transaction ids, which stays. A session
that ran `BEGIN` as a statement has an open transaction, and ingest runs
in it as any statement would: its rows and its table become visible at
`COMMIT` and vanish at `ROLLBACK`. Only one catalog may change per
transaction (existing rule).

## Risks / Trade-offs

- Twice the memory of the data during an ingest (the body and the stream
  table), three times without a data directory. Acceptable for this
  step; D7's open question is the way out.
- Conversion runs under the database lock, as every write does.

## Testing

Server tests over sockets (`src/server/tests.zig`) build Arrow batches
by hand and cover every scenario; unit tests of `server/ingest.zig`
cover the validation of malformed buffers and a fuzz test reads mutated
batches; the ADBC scenario runs in `zig build compat`.
