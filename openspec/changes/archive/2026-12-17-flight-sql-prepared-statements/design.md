## Context

Step 16.3.1 (`statement-parameters`) gave the engine parameters (`$n`,
`?`), typed when a statement is prepared, the SQL statements `PREPARE`,
`EXECUTE` and `DEALLOCATE`, and `Session.prepare`, which prepares a
statement without a name and returns a `Prepared` (text, parameter types,
a query's result columns) that the session does not keep. Its design
decided that a Flight SQL handle is one of the session's prepared
statements, and that Flight values are cast to the parameter types as
`EXECUTE` casts its values.

The server (`src/server/`) answers `Handshake`, `GetFlightInfo` of
statement queries and `GetSqlInfo`, `DoGet`, and the action
`CloseSession`; every other call is `UNIMPLEMENTED`. A call is handed to
`Service.handle` when its request has ended (`END_STREAM`), so a `DoPut`
arrives with all its messages in `stream.body`. The Arrow IPC reader
(`wire/arrow.zig`: `decodeMessage`, `readSchema`, `readBatch`) already
reads schemas and record batches into `arrow.Array`s whose buffers point
into the message body.

The JDBC driver prepares every statement it runs (`Statement.execute`
too): a statement whose prepared result schema has no fields runs as an
update (`DoPut` with `CommandPreparedStatementUpdate`), any other as a
query (`DoPut` with `CommandPreparedStatementQuery` when it has parameter
rows, then `GetFlightInfo`). ADBC's DB-API prepares every statement too
(it fell back to statement queries on `UNIMPLEMENTED` until now), binds
parameters with `DoPut` and executes with `GetFlightInfo`; `executemany`
runs a prepared update with all rows.

## Goals / Non-Goals

**Goals:** the reference requirements "Statement updates" and "Prepared
statements", adapted; the Flight SQL JDBC driver in `zig build compat`;
ADBC parameters and `executemany`.

**Non-Goals:** metadata commands (16.4), ingest (16.5), Flight SQL
transactions, nested Arrow parameter values, plan caching (see the
proposal).

## Decisions

### D1. Handles belong to the token's entry

`sessions.Entry` keeps `handles: AutoHashMap(u64, *Handle)`, next to its
held results. A `Handle` owns the `*session.Prepared` that
`Session.prepare` returned and its bound values (`Bound`: an arena and
one row of `session.ParameterValue`s). Its wire form is `h` and 16 hex
digits of the number, as tickets are `t` and 16 digits; a handle is
found only in the entry of the calling token, so another session's
handle is `NOT_FOUND` like a never issued one. Every call that touches
handles runs under the entry's `call_lock` (it also runs statements of
the session), so the map needs no lock of its own. `Entry.destroy` frees
the handles; `ClosePreparedStatement` frees one.

The handles are not the session's named prepared statements
(`Session.prepared`): they have no name, `DEALLOCATE ALL` does not touch
them and `information_schema.prepared_statements` does not list them.
This is what step 16.3.1's `Session.prepare` was made for (its design
D7). Rejected: naming each handle in `Session.prepared` (`__flight_1`),
which would make SQL see and drop handles a client still uses.

### D2. Values reach the binder as typed constants

`Env.Parameters` gets `constants: ?[]const Constant` beside `values`
(the `EXECUTE` expressions). A `Constant` is a SQL type, a `Value`,
`untyped` (a `Utf8` value, read like a quoted literal) and a span.
`Binder.parameter` turns it into a constant expression and passes it to
`parameterConversion`, the conversion `EXECUTE` uses, so both paths
convert alike: a `Utf8` value `'2'` becomes the `INTEGER` 2, `'abc'`
fails with "'abc' is not a valid INTEGER" (`type`), an `Int64` into an
`INTEGER` parameter goes through an assignment cast (out of range:
`execution` when it runs), a `Float64` into a `DATE` is a `type` error.

The session (`runPreparedValues`, the shared part of `executePrepared`)
builds the binder text as `EXECUTE` does: a first line with the values'
text (`'abc'` quoted for untyped text, others through `writeText`), each
constant's span over its own text, then the statement. Messages quote
the value. Strings are copied into the statement arena first: a bound
query runs at `DoGet` (its `Query` owns the arena), while the handle's
values may be bound again or closed before that.

Rejected: rendering the values as SQL literals and running `EXECUTE
name(<literals>)` text. It needs a name in the session (D1), loses Arrow
types (a `Float32` printed and read back as a `DECIMAL` literal) and
needs escaping for every type.

### D3. Arrow arrays to parameter values (`server/params.zig`)

`params.rows(arena, fields, batches)` reads every row of the parameter
batches into `[]const []ParameterValue` in `arena`; values point into the
request body, which lives as long as the call. Types, as the spec says:
`Bool`, `Int8`..`Int64`, `UInt8`..`UInt64` (one size wider, `UInt64` as
`DECIMAL(20,0)`), `Float32` (`REAL`), `Float64`, `Decimal128` (precision
1 to 38), `Utf8` (untyped `VARCHAR`), `Binary` and `FixedSizeBinary`
(`BYTEA`; 16 bytes with the `arrow.uuid` extension name: `UUID`, through
`uuid.fromBytes`), `Date32`, `Time32`/`Time64`, `Timestamp` (zone:
`TIMESTAMPTZ`), `Interval(MonthDayNano)`, `Null`. Units become
microseconds with checked arithmetic (overflow: `type`), nanoseconds
rounded half up as `parquet.metadata.temporalValue` does. Anything else
is a `type` error naming the parameter. The reader's own types end
there: a type `arrow.readField` does not know (`LargeUtf8`, `Date64`)
fails decoding with `Unsupported`, which becomes the same `type` error.

The input is untrusted, so every buffer is checked against the array's
length before it is read (values `length × width`, validity
`ceil(length / 8)`, offsets `length + 1` rising within the data); a
violation is `INVALID_ARGUMENT` "malformed parameter batch", never a
panic.

### D4. `DoPut`

`dispatch` hands `DoPut` the whole body. `doPut` splits its gRPC messages
(`grpc.Messages`), decodes each `FlightData` (now with its descriptor),
takes the descriptor from the first, and reads the IPC messages in order:
a schema, then record batches; a dictionary batch is a `type` error
(dictionary-encoded values are not supported). A stream with only a
descriptor (statement updates; JDBC's updates without parameters send an
empty schema and an empty batch) has no fields and no rows. The command
decides the rest: `CommandStatementUpdate`,
`CommandPreparedStatementQuery`, `CommandPreparedStatementUpdate`;
`CommandStatementIngest` and others are `UNIMPLEMENTED`. The answer is
one `PutResult`: a `DoPutUpdateResult` for updates, a
`DoPutPreparedStatementResult` with the same handle for a bind (clients
that read it keep using the handle; older ones ignore it).

Found while running the JDBC driver (Arrow Java 20): its
`FlightSqlClient.executeUpdate` calls `startPut` and then waits for the
`PutResult` before `getResult`, never `completed`, so its request stream
ends only after the answer; requests dispatched at `END_STREAM` hang
forever. Its prepared statements call `putNext` and `completed` first,
and ADBC ends every stream. So `http2.Handler` gained `early`: after each
DATA frame without `END_STREAM` the reader asks it (under the connection
lock) whether the body so far suffices; the server's
`flight_sql.answersEarly` says yes for a `DoPut` whose first gRPC message
is whole and names `CommandStatementUpdate`. The stream is then
dispatched and marked `early`; data arriving later is dropped (credited
for flow control, never appended, so the call reads `body` without a
race), `dispatch` passes only the first message, and `release` resets
the unfinished stream with `NO_ERROR` after the response, as RFC 9113
8.1 allows. The test client's `grpc.beginEnding(..., false)` sends such
a request.

### D5. Update counts come from `Result.count`

`countResult` sets a new field `Result.count` (`?u64`) beside its
`count` column, so the server does not guess counts from column names. A
statement update's record count is `count orelse 0`.

### D6. What returns rows

A statement update must refuse a statement that returns rows before it
runs. `Session.returnsRows(text)` parses the text (no binding): a query,
`SHOW`, a `SHOW` list and `DESCRIBE` return rows; `EXECUTE name` returns
rows when the session's prepared statement `name` has result columns;
a text that does not parse returns `false`, so running it reports the
syntax error. For a handle, `Prepared.columns` answers: `prepareStatement`
now gives columns for `SHOW <setting>` (`name`, `value`), the `SHOW`
lists (their query bound) and `DESCRIBE` (its three columns), so the
result schema of `CreatePreparedStatement` tells JDBC to run them as
queries. (`Prepared.columns` is not visible in SQL, so `PREPARE` behaves
as before.)

Rejected: preparing every statement update first, which refuses
`PREPARE`, `EXECUTE` and `DEALLOCATE` (they cannot be prepared) and
binds a query only to refuse it.

### D7. Several update rows run in one transaction

`Session.executeRows(p, rows)` runs the prepared statement once per row
and sums the counts. With more than one row and no open transaction it
opens one, runs the rows in it, and commits; a failing row rolls the
whole batch back. One row (and a statement without parameters) runs as
`EXECUTE` would, with autocommit, so statements that refuse to run in a
transaction (`CHECKPOINT`, `ATTACH`) can still be run through a JDBC
`Statement`. In an open transaction each row is a statement of it: a
failing row undoes only itself, as separate statements do.

PgJDBC sends a batch with one `Sync` at its end, so in autocommit the
batch is one implicit transaction (from PostgreSQL's protocol
documentation on pipelining, not tested). Rejected: committing row by row, which leaves
half a batch behind a failure the client sees as one.

### D8. Executing a handle

`GetFlightInfo` with `CommandPreparedStatementQuery` calls
`Session.openPrepared(p, row)` (the `open` path of streamed results with
the run mode `prepared`), so a query binds now against the current
catalog and runs at `DoGet`, and any other statement runs now; the reply
is built by the same code as a statement query's (`statementInfo`).
Missing values (a statement with parameters, nothing bound) fail before
the session is called. `DoPut` checks the number of columns against
`p.types.len` and, for a bind, the number of rows.

### D9. Compatibility tests

`scripts/compat.sh` runs the JDBC part by default (`COMPAT_JDBC` goes).
`FlightJdbcTest.java` keeps its `DatabaseMetaData` part as a method that
`main` does not call until step 16.4, as `adbc_test.py` does with its
later scenarios; `adbc_test.py` now calls `parameters`. The test client
in `server/tests.zig` sends several request messages through a new
`grpc.callMessages` and builds parameter batches with the Arrow writer.

## Risks / Trade-offs

- [Clients prepare every statement, so every ADBC and JDBC statement now
  binds twice (prepare, execute)] → binding is cheap next to running; a
  plan cache is a later optimization (non-goal).
- [JDBC cannot run `PREPARE`, `EXECUTE` or `DEALLOCATE`] → they cannot be
  prepared (prepared-statements spec); Flight's own prepared statements
  cover the use. Recorded in the proposal's non-goals.
- [A prepared `SHOW <setting>` reports its schema at prepare but its
  value when executed] → the value is read at execution, as a statement
  query reads it at `GetFlightInfo`.
- [The whole `DoPut` is buffered (up to 256 MiB, the request limit)] →
  parameter batches are small; streaming ingest is step 16.5's concern.
