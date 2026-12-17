## Why

Flight SQL clients run DDL and DML as statement updates and use prepared
statements for parameters, and the Flight SQL JDBC driver prepares every
statement, even a plain `Statement.execute`. Step 16.3.1 gave the engine
parameters and session prepared statements; this change (step 16.3.2)
offers them over Flight SQL, so that ADBC can pass parameters and read
update counts, and the JDBC driver works at all.

## What Changes

- `DoPut` with `CommandStatementUpdate`: runs one statement that returns
  no rows and answers with a `DoPutUpdateResult`. The record count is
  the row count the statement reports (`INSERT`, `CREATE TABLE ... AS`,
  `COPY ... TO`, `DELETE`, `UPDATE`, `MERGE`), else `0`. A statement that
  returns rows fails with `INVALID_ARGUMENT` without running.
- The action `CreatePreparedStatement`: prepares one statement in the
  token's session (as `Session.prepare` of step 16.3.1) and returns a
  handle, the result schema (no fields for statements without rows) and
  the parameter schema (`$1`, `$2`, ... with their Arrow types).
- `DoPut` with `CommandPreparedStatementQuery`: binds one row of
  parameter values from Arrow record batches to the handle; `GetFlightInfo`
  with `CommandPreparedStatementQuery` executes the statement with the
  values bound last, as a statement query is executed (a query binds at
  `GetFlightInfo` and runs at `DoGet`).
- `DoPut` with `CommandPreparedStatementUpdate`: executes the statement
  once per parameter row (once without parameters) and reports the sum
  of the record counts; several rows run in one transaction when the
  session has none open.
- The action `ClosePreparedStatement`: discards a handle; a closed handle
  or one of another session is `NOT_FOUND`.
- Values arrive as Arrow arrays of scalar types and are converted to the
  parameter types as `EXECUTE` converts its values; a `Utf8` value is
  read like a quoted literal. Errors carry the categories `type` and
  `binding` with "parameter" in their messages.
- A prepared `SHOW <setting>`, `SHOW TABLES` (and the other `SHOW`
  lists) or `DESCRIBE` reports its result schema, so clients that prepare
  every statement read their rows.
- `zig build compat` runs the Flight SQL JDBC driver by default, and the
  ADBC script runs parameters and update counts.

SQL surface: none new. The Flight SQL calls above are a transport over
the SQL statements `PREPARE`/`EXECUTE`/`DEALLOCATE` semantics of step
16.3.1; a Flight handle is a prepared statement of the session without a
name.

## Capabilities

### New Capabilities
None.

### Modified Capabilities
- `flight-sql`: new requirements "Statement updates" and "Prepared
  statements" (from the reference, adapted); "Unsupported commands" no
  longer lists `DoPut` for updates and prepared statements nor the
  prepared statement actions; "Client compatibility" adds parameters,
  update counts and the Flight SQL JDBC driver.

## Non-goals

- Metadata commands (`CommandGetTables`, ...) and the JDBC
  `DatabaseMetaData` scenario: step 16.4.
- Bulk ingest (`CommandStatementIngest`): step 16.5.
- Flight SQL transactions (`BeginTransaction`, transaction ids in
  commands): `BEGIN`/`COMMIT` in statements remain the way.
- Parameter values of nested Arrow types (lists, structs, maps, unions)
  and of dictionary-encoded arrays.
- Caching bound plans across executions of a handle.
- Running `PREPARE`, `EXECUTE` and `DEALLOCATE` through the JDBC driver
  (it prepares every statement, and these cannot be prepared).

## Impact

- `src/wire/flight.zig`: `FlightData` with its descriptor, `PutResult`,
  `DoPutUpdateResult`, `DoPutPreparedStatementResult`, the prepared
  statement action messages and commands.
- `src/wire/grpc.zig`: a client call with several request messages
  (tests).
- `src/server/`: `DoPut`, the two actions, prepared `GetFlightInfo`;
  handles and their bound values per token (`sessions.zig`); Arrow
  arrays to parameter values (new `params.zig`).
- `src/session/`: executing a prepared statement with typed values
  (`Session.openPrepared`, `executePrepared`-style batch runs),
  `Result.count`, `Session.returnsRows`, result columns of prepared
  `SHOW`/`DESCRIBE`.
- `src/plan/binder.zig`: parameter values given as typed constants.
- `scripts/compat.sh`, `tests/compat/`: JDBC on by default; ADBC
  parameters.
- No new dependency.
