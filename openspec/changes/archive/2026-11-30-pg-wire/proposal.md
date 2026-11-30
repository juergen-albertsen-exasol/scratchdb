## Why

Today scratchdb is only reachable from its own shell or `-c`, inside one
short-lived process. Postgres-compatible clients (psql, psycopg, JDBC, BI tools)
are the widest door into a SQL database: speaking the Postgres wire protocol
lets every one of them query scratchdb without a scratchdb-specific driver, and
gives scratchdb its first long-running server process that several clients
share. It comes before users and permissions (step 4), so it is restricted to
localhost and protected by one password.

## What Changes

- **`scratchdb serve`**: new subcommand that starts a server in the foreground,
  holding one database for all connections, until Ctrl-C or SIGTERM. It logs to
  stderr. The shell and `-c` keep working as before with their own database.
- **Postgres wire listener** on `127.0.0.1` only, default port `5433`, chosen
  with `--pg-port <port>` (`0` picks a free port). A port that is already taken
  fails at startup with a message naming the port and `--pg-port`.
- **Authentication**: SCRAM-SHA-256, one fixed user `scratchdb`; other user
  names fail with a message naming `scratchdb`. The password comes from the
  environment variable `SCRATCHDB_PASSWORD`; otherwise one is generated at
  startup and printed to stderr together with a ready-to-use `psql` command.
  The password is never shown through SQL. No TLS.
- **Protocol**: simple query (several statements per message) and extended
  query (prepared statements with `$1` parameters, text and binary formats).
  Each connection is one session: `SET` applies to that connection only,
  `SET GLOBAL` to all. Result types map to Postgres types; errors carry a
  SQLSTATE derived from the scratchdb error category.
- **Read-only bootstrap setting `pg_port`**: `SHOW pg_port` returns the port
  the server listens on (`NULL` outside `serve`); `SET pg_port` and `SET GLOBAL
  pg_port` fail with a hint to use `--pg-port`.
- **Postgres client settings** `application_name` and `extra_float_digits`
  as session settings (`SET`, `SHOW`, `SHOW ALL`), because pgjdbc sets them
  with `SET` on every connection; startup parameters of the same names
  initialize them. (Added during implementation, found by the JDBC check.)
- **Transaction statements** `BEGIN`, `START TRANSACTION`, `COMMIT`, `END`,
  `ROLLBACK` are accepted as no-ops on every interface, because Postgres drivers
  send them by default. Every statement still commits on its own; `ROLLBACK`
  undoes nothing. **BREAKING** only in that these statements used to fail with
  `binding`.
- **Compatibility**: psql (queries), psycopg and pgjdbc (connect, query,
  parameters, types) are tested by a new `just compat` recipe.

SQL surface: the read-only setting `pg_port` (`SHOW`, `SHOW ALL`), the
session settings `application_name` and `extra_float_digits`, the
statements `BEGIN`, `START TRANSACTION`, `COMMIT`, `END`, `ROLLBACK`. All other
SQL is unchanged and reaches the server through the wire protocol. Bootstrap
(`serve`, `--pg-port`, `SCRATCHDB_PASSWORD`) is command-line only, as AGENTS.md
allows for process bootstrap; the port is readable through SQL, the password
deliberately is not.

## Non-goals

- `pg_catalog`, `current_database()`, psql meta commands (`\dt`, `\d`) and BI
  tool browsing: step 3b.
- Users, roles, `GRANT`, listening on other interfaces than localhost, file
  access restrictions: step 4.
- TLS (`sslmode=require` fails; `prefer`, the default, falls back to plain).
- Real transactions; `ROLLBACK` does not undo anything.
- `COPY ... FROM STDIN` / `TO STDOUT`, cancel requests, streaming results
  (results are collected before they are sent), `LISTEN`/`NOTIFY`.
- node-postgres in `just compat` (later, if cheap).
- Persistence: data lives as long as the `serve` process.

## Capabilities

### New Capabilities
- `pg-wire`: `scratchdb serve`, the listener and its port, authentication and
  password, connection = session, simple and extended query protocol,
  parameters, result type mapping, command tags, SQLSTATEs, shutdown, client
  compatibility.

### Modified Capabilities
- `sql-admin`: new requirements "Bootstrap settings" (read-only `pg_port`)
  and "Postgres client settings" (`application_name`, `extra_float_digits`).
- `query-execution`: new requirement "Transaction statements" (accepted as no-ops).

## Impact

- New crate `crates/pgwire` (`scratchdb-pgwire`): the Postgres wire server over
  `scratchdb-core`; the binary gains the `serve` subcommand.
- `crates/core`: a prepare step that reports parameter types and the result
  schema before execution (needed by the extended protocol); bootstrap settings
  on `Database`; transaction statements; `SHOW pg_port`.
- New dependencies: `pgwire` (MIT/Apache-2.0, feature `server-api-ring`),
  `getrandom` (MIT/Apache-2.0) for the generated password; tokio features
  `net` and `signal`; dev-dependency `tokio-postgres` (MIT/Apache-2.0).
- Tooling: `just compat` (`scripts/compat.sh`) needs `psql`, `uv` and a JDK;
  it is not part of `just check`.
- Docs: `AGENTS.md` (layout, capability list, statement flow, build section),
  `openspec/config.yaml`, `README.md`, `ROADMAP.md`.
