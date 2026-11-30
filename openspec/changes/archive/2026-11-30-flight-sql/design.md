## Context

Step 3a added `scratchdb serve` with one Postgres wire listener
(`crates/pgwire`, a thin transport over `Session`). Step 3c adds Arrow Flight
SQL as the main programmatic interface. The decisions taken in exploration
(ROADMAP "Decided, not yet in a change") are captured here:
- server built on `arrow-flight`;
- `--listen` startup;
- Basic handshake with bearer token, where one token is one session;
- scope;
- streaming;
- compat targets.

At this step's start, step 3c was split in two. This change has the server and
statement execution. Step 3d has the metadata calls and bulk ingest.

Current state relevant here:
- `Session::execute_statement` returns a collected `QueryResult` (schema plus
  `Vec<RecordBatch>`).
- `Session::prepare` / `execute_prepared` (from 3a) classify statements
  (`StatementKind`), report `$n` parameter types and the result schema, and run
  intercepted statements (`SET`, `SHOW`, `COPY`, …) from their text.
- `Bootstrap { pg_port }` feeds the read-only setting.
- `crates/pgwire` owns `USER` and `generate_password`.
- `crates/scratchdb/src/main.rs` binds one listener, picks the password,
  installs signal handlers and runs `scratchdb_pgwire::serve`.

## Goals / Non-Goals

**Goals:**
- A Flight SQL server that ADBC (Python) and the Flight SQL JDBC driver can
  connect to, query, run parameterized and DML statements on, and stream
  results from.
- One `serve` process, one database, any subset of `pg` and `flight`.
- Keep Flight as transport only: every statement goes through `Session`, so
  naming, interception, memory limit and errors behave as on the CLI.

**Non-Goals:** see the proposal. The main ones: metadata calls other than
`GetSqlInfo`, bulk ingest (both 3d), TLS and non-localhost (4), session expiry
and cancellation (7), multiple endpoints (8).

## Decisions

### D1. Crate `scratchdb-flight` on `arrow-flight` `FlightSqlService`

A new crate `crates/flight`, a sibling of `crates/pgwire`, implements
`arrow_flight::sql::server::FlightSqlService`. It is served through `tonic`
with `FlightServiceServer::new(service)` and
`serve_with_incoming_shutdown(TcpListenerStream, shutdown)`. Its public API
mirrors pgwire: `bind(addr) -> TcpListener`,
`serve(listener, db, password, shutdown)`.

Dependencies:
- `arrow-flight` 60.x (feature `flight-sql`; Apache-2.0, the Apache Arrow
  project; its version must equal arrow's, 60.2 today);
- `tonic`, at the version `arrow-flight` 60 depends on (MIT; server transport
  feature);
- `tokio-stream` (feature `net`, MIT) for `TcpListenerStream`;
- `base64` (MIT/Apache-2.0) to decode Basic credentials;
- `getrandom` (already present) for tokens.

The integration tests use `arrow-flight`'s own `FlightSqlServiceClient`.

*Alternative:* `datafusion-flight-sql-server` 0.4. It fits DataFusion 56 but
runs SQL directly on a `SessionContext`, bypassing scratchdb's session layer
(naming, `CREATE TABLE` interception, settings, errors). Rejected in
exploration.

*Alternative:* the Flight server lives in `crates/pgwire` renamed to
`crates/server`. Rejected: the two protocols share nothing but startup, and the
startup code is in the binary.

### D2. Startup: `--listen` parsed in the binary, bind everything before serving

`crates/scratchdb` parses `--listen` with a clap `value_parser` into
`Vec<Listener { protocol: Pg | Flight, port: u16 }>`. That makes parse errors
clap usage errors (exit 2) with our message.

The parser starts from every protocol on its default port. Each entry
overrides only the protocol it names, with a port or with `off`, and the
result lists the protocols that are on, in protocol order. This was changed
after review: when `--listen` replaced the whole default set, turning one
protocol off meant listing all the others, which gets worse with every
protocol added. The reverse case, starting one protocol out of many, now
needs `off` for the others; a shortcut such as `--only <name>` can be added
later without breaking anything.

The parser applies these checks:
- empty list or entry;
- unknown name (message lists `pg`, `flight`);
- duplicates (also `pg=0,pg=off`);
- port not in `0..=65535` and not `off` (message quotes the entry);
- a host that is not `127.0.0.1` (message names `127.0.0.1`; other hosts are
  reserved for step 4);
- every protocol `off` (message contains "at least one").

A hidden `--pg-port <p>` argument exists only to fail with
`--pg-port was removed; use --listen pg=<p>` (exit 2).

`serve`:
1. Binds all listeners in order. The first failure prints
   `Error [io]: cannot listen on 127.0.0.1:<p>: <cause>; choose another port
   with --listen` and exits 1. Listeners already bound are dropped, so nothing
   accepts.
2. Reads the bound ports.
3. Builds `Database::with_bootstrap(Bootstrap { pg_port, flight_port })`.
4. Picks the password.
5. Prints one `listening on` line and one connection hint per protocol.
6. Runs both servers concurrently on the same `Database`.

Shutdown is one signal future turned into a `tokio::sync::watch` (or
`futures::future::Shared`) that both servers await. If a server returns an
error, the binary triggers the shutdown of the other, prints
`Error [io]: server failed: …` and exits 1.

The "same port for both" scenario fails at bind time like any taken port.

### D3. Shared credentials move to core

`USER` and `generate_password` (plus `PASSWORD_LENGTH`) move from
`scratchdb-pgwire` to a new `scratchdb_core::auth` module, together with
`check_password(user, password, expected) -> Result<(), AuthError>`:
- an unknown user gives a message naming `scratchdb`;
- a wrong password gives `password authentication failed for user
  "scratchdb"`.

The comparison is constant-time on the bytes, with a small hand-written loop.
pgwire keeps SCRAM (which needs the clear password only to derive keys) and
re-exports nothing.

*Alternative:* the flight crate depends on the pgwire crate. Rejected: it
couples unrelated transports.

### D4. Handshake, tokens and sessions

`do_handshake` reads the `authorization` request header, which must be
`Basic <b64>` where `<b64>` decodes to `user:password`. It then:
1. checks the credentials with `auth::check_password`;
2. creates `db.session()`;
3. stores it under a new token: 32 random bytes from `getrandom`, hex-encoded;
4. returns the token in the response header `authorization: Bearer <token>`
   (and in the `HandshakeResponse` payload, which some clients read).

ADBC and the Flight SQL JDBC driver both send Basic on `Handshake` and then
use the returned bearer header.

Every other call looks up the session with
`bearer(request) -> Result<Arc<SessionState>, Status>`:
- a missing header, Basic credentials or an unknown token give
  `UNAUTHENTICATED`;
- otherwise the call gets that token's state.

State layout:

```
Sessions: Mutex<HashMap<Token, Arc<SessionState>>>
SessionState {
  session: scratchdb_core::Session,
  tickets:  Mutex<HashMap<u64, Pending>>,     // single-use DoGet tickets
  prepared: Mutex<HashMap<u64, PreparedEntry>>,
  next_id:  AtomicU64,
}
Pending = Query(Prepared, Vec<ScalarValue>) | Done(QueryResult)
PreparedEntry { prepared: Prepared, bound: Option<Vec<ScalarValue>> }
```

Tickets and prepared-statement handles are opaque bytes: an 8-byte id.
Session binding comes from the token, so a ticket or handle used with another
token is simply not found (`NOT_FOUND`). Ids are per session and sequential.
That is acceptable because they are not credentials (the token is).

`CloseSession` (`do_action_close_session`) removes the token. In-flight
streams keep their `Arc` and finish.

Found in implementation:
- Basic credentials are decoded with or without `=` padding. ADBC's Go
  Flight client sends them unpadded; strict standard base64 rejected
  `scratchdb:compat-pw` and accepted only lengths that need no padding.
- arrow-flight 60 does not generate the Flight `CloseSession` messages, so
  `crates/flight/src/close_session.rs` declares `CloseSessionRequest` and
  `CloseSessionResult` with prost, as in `Flight.proto`. The action arrives
  through `do_action_fallback`.
- A `DoPut` for a prepared update without parameters carries a single
  `FlightData` with only the descriptor (arrow-flight's own client sends
  this). Parameter decoding skips messages with an empty IPC header.
- tonic's graceful shutdown waits for open calls, including long `DoGet`
  streams. `serve` therefore gives open calls one second after the signal and
  then drops the server.

*Alternative:* stateless tickets that carry the SQL text, re-planned on
`DoGet`. Attractive for scale-out (any node can redeem), but non-query
statements must run at `GetFlightInfo` (D5), so their result must be held
anyway, and re-planning doubles work. Revisit in step 8 together with
multiple endpoints.

*Alternative:* basic auth on every call, without tokens. Rejected: there would
be no stable session, so `SET` would be lost between calls.

Sessions that are never closed live until shutdown. Each one is a
`SessionContext` plus small maps, a few KB. Expiry is left for step 7, where
sessions become visible in system tables.

### D5. When statements run

`GetFlightInfo` (statement query, or a prepared statement query):
1. Calls `session.prepare(sql)`. This rejects several or no statements with
   `syntax`, and gives the kind and the result schema.
2. If the kind is `Query`, it stores `Pending::Query(prepared, params)`. The
   statement runs at `DoGet`.
3. Otherwise (`Insert`, `CreateTableAs`, `Copy`, transaction no-ops, `Other`)
   it runs the statement now through `execute_prepared` and stores
   `Pending::Done(result)`. Running it at once makes DDL take effect even when
   the client never calls `DoGet`. ADBC's `execute` with DDL would otherwise
   depend on whether the driver reads the stream.
4. It returns `FlightInfo` with the schema (after D7's type mapping), one
   endpoint with the ticket and no location (the client reuses its channel),
   and `total_records = -1` (unknown) for queries or the row count for `Done`.

`DoGet` removes the pending entry (single use). For `Query` it calls the
streaming execute (D6); for `Done` it streams the held batches.

`DoPut` `CommandStatementUpdate`: prepare, reject the `Query` kind with
`INVALID_ARGUMENT` "statement returns rows; execute it as a query", run, and
answer with the record count from the kind:
- `Insert`, `CreateTableAs`, `Copy`: the value of the `count` column;
- all others: `0`.

The kinds come from the existing `StatementKind`, which pgwire also uses for
command tags.

Prepared statements:
- `CreatePreparedStatement`: `session.prepare(sql)`. The parameter schema has
  fields `$1…$n`, typed from `parameter_types()`, with `None` → `Utf8`, all
  nullable.
- `DoPut` `CommandPreparedStatementQuery` collects the parameter batches and
  requires exactly one row and `n` columns. It converts each column's value to
  a `ScalarValue` (`ScalarValue::try_from_array(col, 0)`) and stores them as
  `bound`. It returns `DoPutPreparedStatementResult` with the same handle:
  we are stateful, and the protocol allows the server to return a new one.
- `DoPut` `CommandPreparedStatementUpdate` runs `execute_prepared` once per
  parameter row (once with no params when `n = 0` and the stream is empty) and
  sums the counts.
- `execute_prepared` already casts values to the parameter types. A failed
  cast gives `type` (3a). Passing typed Arrow values instead of text is new.
  Task 1.2 confirms casts such as Int64 → Int32 and that overflow reports
  `type`.

Per-row execution of an `INSERT` with N rows is O(N) statements. That is
acceptable for JDBC `executeBatch` and ADBC `executemany` of modest size. Bulk
loads use ingest (3d).

### D6. Streaming execute in the session layer

New in core:
- `Session::execute_stream(statement) -> Result<ResultStream>`;
- `Session::execute_prepared_stream(&Prepared, &[ScalarValue]) ->
  Result<ResultStream>`.

`ResultStream` holds the schema and a `Stream<Item = Result<RecordBatch>>`
whose errors are already categorized `scratchdb_core::Error`s.

For DataFusion-planned queries it uses `DataFrame::execute_stream()` instead
of `collect()`, with the same plan, the same `naming.rs` rewrite and the same
error categorization applied per item. Statements scratchdb handles itself
(`SHOW`, `DESCRIBE`, `SET`, `COPY`, `CREATE TABLE` interception) still produce
a collected `QueryResult`, wrapped as a stream of its batches: they are small
or have no rows.

`execute_statement` and `execute_prepared` become "stream then collect", so
the CLI and pgwire keep their behavior and share one code path.

Error categorization needs a look: errors that used to surface at
`collect()` now surface per batch. Mid-stream errors therefore go through the
same mapping as `collect()` errors, including `ResourcesExhausted` →
`resources` and the division-by-zero → `execution` path. The "Error after the
first rows" scenario tests this.

Memory: the stream holds the plan's memory reservations until it is dropped.
A client that stops reading keeps the query's operator state alive through
gRPC flow control, until the client cancels or disconnects (the stream is then
dropped). Sorts and aggregates still materialize what they must; streaming
removes only the final collect.

### D7. Arrow types on the wire

`FlightDataEncoderBuilder` encodes batches (arrow-flight splits large batches
by `max_flight_data_size`).

Before encoding, a schema mapper replaces view types recursively (list
elements, struct fields, map entries), and each batch is cast with
`arrow::compute::cast`, which is cheap for views:
- `Utf8View` → `Utf8`;
- `BinaryView` → `Binary`.

Reason: scratchdb's `VARCHAR` columns are `Utf8View` (AGENTS.md), but Arrow
Java's Flight SQL JDBC driver has no accessor for view types, and older
pyarrow/ADBC versions handle them poorly. `Utf8` is universally supported.
The mapped schema is also what `FlightInfo` and the prepared result schema
report, so schema and data agree.

*Alternative:* send views and let clients cope. Rejected after checking the
JDBC driver. Task 1.3 confirms it in the spike; if the driver turns out to
handle views, we keep the mapping anyway for older clients, and the spec says
so.

### D8. Errors → gRPC status

`Status::new(code, err.to_string())`, where `to_string()` is the CLI's
`Error [<category>]: <message>` rendering. The codes are:

| category | code |
|---|---|
| syntax, binding, type, execution, io | `INVALID_ARGUMENT` |
| constraint | `FAILED_PRECONDITION` |
| resources | `RESOURCE_EXHAUSTED` |
| internal | `INTERNAL` |

Protocol-level errors:
- a bad ticket or handle → `NOT_FOUND`;
- a parameter count or row mismatch → `INVALID_ARGUMENT`, message contains
  "parameter";
- unsupported calls → `UNIMPLEMENTED` "<Command> is not supported".

`INVALID_ARGUMENT` for execution and io errors is deliberate: they are caused
by the statement or its inputs, and `UNAVAILABLE`/`ABORTED` would invite
automatic retries. The category in the message is the precise signal.

### D9. `GetSqlInfo`

`SqlInfoDataBuilder` builds a static `SqlInfoData` once, with the seven values
of the spec. `get_flight_info_sql_info` and `do_get_sql_info` follow
arrow-flight's example server, filtered by the requested ids. ADBC's Go driver
asks for `FLIGHT_SQL_SERVER_TRANSACTION` when it connects, and JDBC asks for
server name and version; both need this in 3c, so it moved from the 3d
metadata list into this change.

### D10. Unsupported calls

Every `FlightSqlService` method we do not implement keeps the trait's default,
which returns `UNIMPLEMENTED`. Where the default message does not name the
command, we override it with "<Command> is not supported" (spec "Unsupported
commands"). This includes:
- the metadata `get_flight_info_*` calls;
- `do_put_statement_ingest`;
- Substrait;
- the transaction and savepoint actions;
- `CancelQuery` and `CancelFlightInfo`.

`list_flights`, `do_exchange` and the non-SQL Flight actions also stay
`UNIMPLEMENTED`.

### D11. Compatibility tests

`scripts/compat.sh` gains two sections, each run against a fresh
`serve --listen pg=off,flight=0`:
- ADBC: `uv run --with adbc-driver-flightsql --with pyarrow
  tests/compat/adbc_test.py`.
- Flight SQL JDBC: the Maven artifact `org.apache.arrow:flight-sql-jdbc-driver`
  20.0.0, verified against Maven's SHA-1, pinned by SHA-256 like pgjdbc, and
  cached in `target/compat/`. `tests/compat/FlightJdbcTest.java` runs with:
  - `--add-opens=java.base/java.nio=ALL-UNNAMED`, which Arrow's memory module
    needs on JDK 17+;
  - on JDK 23+, `--sun-misc-unsafe-memory-access=allow`. Arrow Java still uses
    `sun.misc.Unsafe`, and JDK 27 refuses it by default ("Arrow requires that
    the JVM used supports access sun.misc.Unsafe");
  - `-Duser.timezone=UTC`. The driver converts timestamps without time zone
    with the JVM's offset, so `getTimestamp` on `TIMESTAMP '2024-01-02
    03:04:05'` reads `02:04:05` in Europe/Berlin. The server sends the correct
    Arrow type (`Timestamp(ns)` with no zone), and pgjdbc reads the same value
    correctly over the Postgres wire, so this is client behavior. The spec
    scenario names the setting.

The existing psql/psycopg/pgjdbc sections move from `--pg-port 0` to
`--listen pg=0,flight=off` and read the port from the protocol's startup
line.

Findings of the driver check (task 1.3):
- Both drivers connect, run DDL and DML, prepared statements and queries with
  only what this change implements. Neither needs a 3d metadata call for that.
- ADBC's DB-API warns "Cannot disable autocommit". That is expected: the
  server reports `FLIGHT_SQL_SERVER_TRANSACTION = NONE`, and `commit()` still
  succeeds.
- Both drivers send `?` placeholders; see D12.
- Results arrive as `Utf8`, never `Utf8View` (D7). The check did not test
  whether the JDBC driver reads views. D7 keeps the mapping for older clients
  in any case.

### D12. `?` parameters (found by the ADBC check, task 1.3)

ADBC's DB-API (`paramstyle = "qmark"`) and JDBC send `?` placeholders.
DataFusion's parser only knows `$n`, so Flight SQL rewrites `?` to `$1`, `$2`,
… before it prepares a statement (`scratchdb_core::sql::number_placeholders`).

The rewrite tokenizes the text and replaces only `Placeholder("?")` tokens,
by their source position. So `?` in strings, quoted identifiers and comments
stays as it is, and the rest of the text is untouched. Re-rendering tokens
would, for example, double the newline after a `--` comment. Mixing `?` and
`$n` is ambiguous and fails with `syntax`.

The rewrite is not applied on the Postgres wire, where clients (psycopg,
pgjdbc) already send `$n`, nor on the CLI.

## Risks / Trade-offs

- **[arrow-flight/tonic versions tied to arrow]** → Pin `arrow-flight` to the
  exact arrow version in `[workspace.dependencies]`, and upgrade it in the same
  change as DataFusion. Note this in AGENTS.md "Upgrades".
- **[Client drivers call commands we left for 3d at connect time]** → The spike
  (task 1.3) connects both drivers before anything else is built. If one of
  them needs `GetTables`, `GetCatalogs` or similar just to connect or run a
  query, the minimal form moves into this change and the spec is updated
  first.
- **[Stateful tickets and handles pin a session to a process]** → Accepted for
  now; D4 records the stateless alternative for step 8.
- **[Unbounded sessions and unredeemed tickets]** → Small per entry. A ticket
  for a query holds only a plan; a `Done` ticket holds at most a one-row
  count. Clients that create sessions in a loop without closing them leak a
  few KB each until shutdown. Expiry comes with step 7.
- **[Streaming changes error timing for the CLI/pgwire]** → Both still collect,
  so a statement either fully succeeds or fails, as before. The SQL logic
  tests and the pgwire suite are the regression net for D6.
- **[Per-row prepared updates are slow for large batches]** → Documented. Bulk
  ingest is 3d.
- **[Default Flight port 50051 is a common gRPC example port]** → `--listen
  flight=<port>` overrides it, and a taken port fails clearly at startup.

## Migration Plan

`--pg-port` is removed (**BREAKING**):
- scripts change to `--listen pg=<p>`, adding `flight=off` to keep the old
  behavior of starting only the Postgres wire listener;
- the old flag fails with exactly that hint;
- plain `scratchdb serve` now also opens port 50051 on localhost.

`scripts/compat.sh`, `crates/scratchdb/tests/serve.rs` and the README move to
`--listen`. The commit carries a `BREAKING CHANGE:` footer.

## Open Questions

None blocking. The spike (tasks 1.x) confirms that:
- arrow-flight 60's handshake and header access work as D4 assumes;
- `ScalarValue` casts behave as D5 assumes;
- the JDBC driver needs D7's view mapping.

Deviations are recorded here before implementation continues.
