## Why

Arrow Flight SQL is to be scratchdb's main programmatic interface (ROADMAP,
interface strategy). Agents and Python, Go, Java and R programs reach it through
ADBC and get Arrow results, with no row encoding and no emulated Postgres
catalog. Postgres wire stays for reach (psql, drivers). This change is the first
half of step 3c. It covers the server, startup and authentication, running
statements and prepared statements, and streaming results. Metadata calls (other
than `GetSqlInfo`) and bulk ingest are step 3d.

## What Changes

- **Flight SQL listener**: `scratchdb serve` also serves Arrow Flight SQL
  (gRPC), on `127.0.0.1`, default port `50051`. It shares the one database with
  the Postgres wire listener, so a table created over one protocol can be queried
  over the other.
- **`--listen <list>`** changes where protocols listen, or turns them off.
  Entries look like `name[=[host:]port]` or `name=off`, separated by commas:
  for example `--listen pg=9999` or `--listen pg=off`.
  - Names are `pg` and `flight`. An entry without `=port` uses the protocol's
    default port, and port `0` picks a free one.
  - Every protocol starts on its default port unless an entry names it, so
    turning one off never means listing the others. Turning all of them off
    is an error.
  - The host may only be `127.0.0.1` for now. Other addresses are reserved for
    step 4.
  - Unknown names, duplicate names, bad ports and other hosts fail with a usage
    error.
  - **BREAKING:** `--pg-port` is removed. Using it fails with a hint to use
    `--listen pg=<port>`.
- **Authentication**: the Flight `Handshake` uses HTTP Basic with user
  `scratchdb` and the server password, the same password the Postgres wire
  listener uses. It returns a bearer token that later calls send. One token is
  one session, so `SET` persists across calls of the same client. The
  `CloseSession` action ends the session. There is no TLS, and the listener
  binds localhost only.
- **Statements**:
  - `CommandStatementQuery` runs any statement and returns its result as Arrow
    batches through `GetFlightInfo` and `DoGet`.
  - `CommandStatementUpdate` runs a statement that returns no rows and reports
    its row count.
  - Errors map scratchdb's error categories to gRPC status codes, and their
    messages keep the `Error [<category>]:` prefix.
- **Prepared statements**:
  - Create and close them.
  - The server reports parameter and result schemas.
  - Parameters are bound as Arrow record batches. Several parameter rows on an
    update run the statement once per row.
  - The server executes them as a query or as an update.
- **Streaming**: `DoGet` sends Arrow batches as DataFusion produces them. The
  session layer gains a streaming execute. Postgres wire and the CLI keep
  collecting results before they send them.
- **`GetSqlInfo`** reports the server name and version, and that the server has
  no transactions. ADBC and JDBC drivers read these when they connect.
- **Read-only bootstrap setting `flight_port`**, alongside `pg_port`. Each is
  `NULL` when its protocol is not started, and the read-only error for either
  points to `--listen`.
- **Compatibility**: `just compat` adds Python `adbc-driver-flightsql` (query
  into pyarrow, parameters, update counts) and the Arrow Flight SQL JDBC driver
  (query, prepared statement with parameters).

SQL surface: the read-only setting `flight_port` (`SHOW`, `SHOW ALL`), and the
changed read-only hint of `pg_port`. Everything else Flight SQL carries is
existing SQL. Bootstrap (`serve`, `--listen`, `SCRATCHDB_PASSWORD`) stays on the
command line, as AGENTS.md allows. The ports can be read through SQL; the
password deliberately cannot.

## Non-goals

- Metadata calls `GetCatalogs`, `GetDbSchemas`, `GetTables`, `GetTableTypes`,
  `GetXdbcTypeInfo`, `GetPrimaryKeys`, and the key and cross-reference calls:
  step 3d. Until then they fail with `UNIMPLEMENTED`.
- Bulk ingest (`CommandStatementIngest`, ADBC `adbc_ingest`): step 3d.
- Flight SQL transactions and Substrait plans. They fail with `UNIMPLEMENTED`.
  SQL `BEGIN` and `COMMIT` stay no-ops.
- TLS, listening beyond `127.0.0.1`, users other than `scratchdb`: step 4.
- Expiring idle sessions and cancelling queries (`CancelFlightInfo`): later
  (system tables for sessions, `KILL QUERY` are step 7).
- Several endpoints per result or distributed `DoGet`: step 8.
- Streaming for Postgres wire and the CLI.

## Capabilities

### New Capabilities
- `server`: `scratchdb serve`, `--listen` and its validation, listening on
  localhost only, the server password, startup output and shutdown. These are
  shared by all network protocols. The serve and listener requirements move here
  from `pg-wire`.
- `flight-sql`: the Arrow Flight SQL interface. It covers the handshake and
  bearer tokens, token = session, statement query and update, prepared
  statements with Arrow parameters, streamed results and their Arrow types,
  errors as gRPC status codes, `GetSqlInfo`, unsupported commands, and client
  compatibility (ADBC, Flight SQL JDBC).

### Modified Capabilities
- `pg-wire`: the requirements "Serve command" and "Listen on localhost only"
  are removed (moved to `server`). "Password authentication" keeps only the
  SCRAM handshake and refers to the server password from `server`.
- `sql-admin`: "Bootstrap settings" adds `flight_port`, and the read-only error
  names `--listen` instead of `--pg-port`.

## Impact

- New crate `crates/flight` (`scratchdb-flight`): the Flight SQL server over
  `scratchdb-core`.
- `crates/core`:
  - `Session::execute_stream` and a streaming `execute_prepared`.
  - `Bootstrap::flight_port`.
  - The fixed user name and password generation move here from
    `crates/pgwire`, so both servers share them.
- `crates/scratchdb`: `--listen` parsing, both listeners bound before either
  server starts, one shared shutdown.
- New dependencies, all Apache-2.0 or MIT:
  - `arrow-flight` (feature `flight-sql`), at the same 60.x as arrow.
  - `tonic`, at the version arrow-flight uses.
  - `tokio-stream` (`net`), for the listener stream.
  - `base64`, for Basic credentials.
- Tooling: `scripts/compat.sh` adds ADBC (through `uv`) and the Flight SQL JDBC
  jar (pinned with a checksum). Both need network access, like the existing
  clients.
- Docs:
  - `AGENTS.md`: layout, capability list, statement flow, pitfalls.
  - `openspec/config.yaml`: capability names.
  - `README.md`: `serve`, `--listen`, connecting with ADBC and JDBC.
  - `ROADMAP.md`: 3c split into 3c and 3d.
