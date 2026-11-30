## Context

scratchdb is reachable only through its own binary: the shell, `-c` or stdin,
each with a fresh `Database` (`crates/scratchdb/src/main.rs`). The session
layer (`crates/core`) already does everything an interface needs except two
things the Postgres extended protocol requires: knowing a statement's
parameter types and result columns before running it, and binding parameter
values. `Session::execute_statement` takes SQL text and returns a collected
`QueryResult`; scratchdb-only statements (`COPY`, `SET GLOBAL`, `SHOW`,
`DESCRIBE`) are intercepted before DataFusion sees them, and `CREATE TABLE
[AS]` after planning (`ddl.rs`).

The ROADMAP "Decided" table fixed for 3a: localhost only until step 4,
unrestricted file access behind a password, password from
`SCRATCHDB_PASSWORD` or generated and printed with a `psql` command, never
through SQL; SCRAM-SHA-256 with the single user `scratchdb`; `scratchdb serve`
in the foreground until Ctrl-C/SIGTERM, logging to stderr, shell and `-c`
unchanged; default port 5433, `--pg-port`, taken port fails at startup, `SHOW
pg_port`; compatibility targets psql (queries), psycopg and JDBC (connect,
query, parameters, types), node-postgres if cheap; check whether
`datafusion-pg-catalog` fits DataFusion 56.

## Goals / Non-Goals

**Goals:**
- A Postgres wire server that is a thin transport over `Session`, like the CLI.
- psql, psycopg 3 and pgjdbc work for everyday querying, including prepared
  statements and native types.
- Startup is one command and prints how to connect.

**Non-Goals:** see the proposal (pg_catalog and BI browsing are 3b; users,
TLS, non-localhost are step 4 or later; no real transactions, `COPY` over the
wire, cancel, streaming).

## Decisions

### D1. New crate `crates/pgwire` on top of the `pgwire` crate

`scratchdb-pgwire` (directory `crates/pgwire`) holds the server: listener,
authentication, protocol handlers, type encoding, SQLSTATE mapping. It depends
on `scratchdb-core` only through its public API, as `scratchdb-cli` does. The
binary calls `scratchdb_pgwire::serve(...)` for the `serve` subcommand.

It uses [`pgwire`](https://github.com/sunng87/pgwire) 0.42 (MIT/Apache-2.0,
actively maintained, used by GreptimeDB, datafusion-postgres and others) for
message framing, the startup/SCRAM handshake and the simple and extended query
handler traits, with features `server-api-ring` (SCRAM without the `aws-lc-rs`
C build) and no default features.

Alternatives:
- `datafusion-postgres` / `arrow-pg` / `datafusion-pg-catalog` 0.19: they
  depend on DataFusion `^55` and arrow `^59`; we are pinned to DataFusion 56
  and arrow 60, so they do not build together. They also run SQL straight on a
  `SessionContext`, bypassing scratchdb's session layer (interceptions, naming,
  error categories), which would break "same SQL, same result on every
  interface". **Answer to the 3b check: `datafusion-pg-catalog` does not fit
  DataFusion 56 as of 0.19.** 3b re-checks; its table definitions can still be
  a reference.
- Writing the protocol ourselves: SCRAM and the extended-query state machine
  are well-trodden and easy to get subtly wrong; `pgwire` is the established
  crate.

### D2. Prepare step in the session layer

New public API in `scratchdb-core`:

```rust
impl Session {
    pub async fn prepare(&self, statement: &str) -> Result<Prepared>;
    pub async fn execute_prepared(&self, p: &Prepared, params: &[ScalarValue]) -> Result<QueryResult>;
}
impl Prepared {
    pub fn parameter_types(&self) -> &[Option<DataType>];   // None = not inferable
    pub fn result_schema(&self) -> SchemaRef;                // empty for no-row statements
    pub fn kind(&self) -> StatementKind;                     // for command tags (D6)
}
```

`prepare` classifies the statement with the same token checks
`execute_statement` uses. Intercepted statements (`SET`, `SET GLOBAL`, `SHOW`,
`DESCRIBE`, `COPY`, transaction statements) have fixed, known result schemas
(`SHOW` → `name`, `value`; `DESCRIBE` → three text columns; `COPY` → `count`;
the rest → none) and no parameters; a `$n` placeholder in them fails with
`syntax` (→ `42601`). Everything else is planned once with `Session::plan`
(so naming and `information_schema` rewrites apply); DataFusion's
`LogicalPlan::get_parameter_types` gives the inferred types and the plan's
schema the result columns. `execute_prepared` substitutes values with
`LogicalPlan::with_param_values` and runs the plan through the same path as
`run_sql` (including the `CREATE TABLE` interception), so a prepared statement
and the same text with literals behave alike. `execute_statement` stays as is.

Plans are kept per prepared statement and re-run; DataFusion plans are cheap
to execute repeatedly. If a table a plan refers to is dropped in between, the
scan fails at execution, which is the same `binding`/`execution` behavior as
running it fresh. The risk that a re-used plan sees a stale schema after `DROP`
+ `CREATE` of the same name is accepted for 3a (see Risks).

Parameter types: client-declared OIDs win; then DataFusion's inference; then
`Utf8` (`text`). Values arrive as text or binary and are decoded into a
`ScalarValue` of that type in `scratchdb-pgwire`; text values that do not parse
fail with `22P02`.

Alternative: substituting parameters textually into the SQL (quoted literals).
Rejected: it reports no parameter or result types at describe time, which
pgjdbc and tokio-postgres require, and string quoting is an injection hazard.

### D3. Connection = `Session`; one `Database` per `serve`

`serve` creates one `Database` and opens one `Session` per accepted
connection, so `SET` is per connection and `SET GLOBAL` and the catalog are
shared, as the session layer already specifies. Statements of one connection
run one after another; connections run concurrently on the tokio
multi-thread runtime. Results are collected (`QueryResult`) and then encoded;
streaming is a later optimization.

### D4. Bootstrap settings on `Database`

`Database::with_bootstrap(Bootstrap { pg_port: Option<u16> })` (the default
`Database::new()` has `pg_port: None`). `serve` binds the listener first, then
creates the database with the actual port, so `--pg-port 0` reports the real
port. `settings.rs` intercepts `SHOW pg_port`, adds `pg_port` to `SHOW ALL`,
and rejects `SET pg_port` / `SET GLOBAL pg_port` with a `binding` error
naming `read-only` and `--pg-port`. The password is not a bootstrap setting:
it is passed to `scratchdb-pgwire` only and never reaches `Database`.

### D5. Authentication

`pgwire`'s SCRAM-SHA-256 startup handler with an auth source that accepts the
user `scratchdb` only. The salted password is computed once at startup (4096
iterations, random 16-byte salt). Unknown users fail with `28000` ("user
'<name>' does not exist; connect as 'scratchdb'"), wrong passwords with
`28P01`. SSLRequest is answered with `N` (no TLS). The database name is
ignored; there is one catalog.

Password: `SCRATCHDB_PASSWORD` if set and non-empty; otherwise 24 characters
drawn uniformly from `[A-Za-z0-9]` by rejection sampling over bytes from
`getrandom` (MIT/Apache-2.0, the OS CSPRNG; already in the dependency tree via
`ring`/`rand`). ~143 bits of entropy. Startup output on stderr:

```
scratchdb 0.1.0 listening on 127.0.0.1:5433 (Postgres wire protocol)
connect with: psql "postgresql://scratchdb:Xy...@127.0.0.1:5433/scratchdb"
```

With `SCRATCHDB_PASSWORD` the URL has no password and a third line says the
password is taken from `SCRATCHDB_PASSWORD`.

### D6. Command tags

`StatementKind` (from `Prepared::kind`, and for the simple protocol from the
same classifier) is derived from the leading keywords: query-like statements
(`SELECT`, `WITH`, `VALUES`, `SHOW`, `DESCRIBE`, `EXPLAIN`, `TABLE`) →
`SELECT <rows>`; `INSERT` → `INSERT 0 <count>` from the `count` column, rows
not sent; `COPY` → `COPY <count>`; `CREATE TABLE ... AS` → `SELECT <count>`,
no rows; other statements → their first two keywords (`CREATE TABLE`, `DROP
VIEW`, ...) or one (`SET`, `BEGIN`, `COMMIT`, `ROLLBACK`; `END` → `COMMIT`,
`START TRANSACTION` → `BEGIN`). The CLI keeps showing the `count` result rows
for `INSERT` (unchanged); over the wire the count travels in the tag, which is
how Postgres clients read affected rows (`cursor.rowcount`,
`executeUpdate()`). Describing such a statement therefore reports no result
columns (found with psycopg: libpq computes `rowcount` from the rows it was
told to expect, so a described `count` column made it 0).

### D7. Type mapping and encoding

Arrow → Postgres as in the "Result types" requirement. `TINYINT` widens to
`int2` (Postgres has no 1-byte integer), unsigned types widen to the next
signed type, `BIGINT UNSIGNED` to `numeric`. `Utf8View`/`LargeUtf8` →
`varchar`; dictionary and run-end encoded columns use their value type. Text
format follows Postgres output functions (`t`/`f`, ISO dates, `YYYY-MM-DD
HH:MM:SS[.ffffff]`, timestamptz with `+00`, Postgres interval style, array
literals with `NULL` and quoting). Binary format uses `postgres-types`
encoders through `pgwire` (`DataRowEncoder`). One-dimensional arrays of mapped
scalar types get array OIDs; anything else (structs, maps, nested lists,
unions) is sent as `text` using Arrow's display formatter, the same one the
CLI's table output uses (the CSV writer rejects nested types, found while
implementing). Numeric values are taken from Arrow's decimal-to-string cast,
which keeps the scale as Postgres does (`1.00`); the binary `numeric` encoding
is computed from that string, so `DECIMAL` with precision above 38
(`Decimal256`) works the same way. Text-format parameters are passed to the
session as `VARCHAR` and cast there to the parameter type, so an invalid value
is a `type` error (`22P02`); binary parameters are decoded by their Postgres
type. Encoding is O(rows × columns), one pass per batch.

### D8. SQLSTATEs: one code per category

| Category | SQLSTATE | Postgres name |
|---|---|---|
| syntax | `42601` | syntax_error |
| binding | `42704` | undefined_object |
| type | `22P02` | invalid_text_representation |
| execution | `22000` | data_exception |
| io | `58030` | io_error |
| constraint | `23000` | integrity_constraint_violation |
| resources | `53200` | out_of_memory |
| internal | `XX000` | internal_error |

One code per category keeps the mapping total and reversible (a client can
recover the category from the SQLSTATE). Finer codes (`42P01` undefined table,
`23505` unique violation, `22012` division by zero) would need sub-categories
in core; deferred until a client needs them. The message is the session
layer's message without the `Error [category]:` prefix, which is a CLI
rendering.

### D9. Transaction statements are no-ops in core

psycopg 3 sends `BEGIN` before the first statement by default and pgjdbc
sends `BEGIN`/`COMMIT` with autocommit off. The session layer accepts the
plain forms (see the query-execution delta) and returns an empty result;
options and savepoints fail with `binding`. Implemented as a token check in
`execute_statement`/`prepare` before DataFusion (which rejects them as
unsupported). The wire server always reports transaction status idle (`I`):
psycopg then sends `BEGIN` again before the next statement and skips `COMMIT`
on `commit()`; pgjdbc tolerates idle after `BEGIN`. Reporting `T` would
promise a rollback we cannot do. Real transactions come with Iceberg (step 5).

### D10. `serve` lifecycle

clap gains a subcommand `serve` with `--pg-port <u16>` (default 5433);
top-level `-c`/`--format` conflict with it, `--pg-port` exists only under
`serve` (both give clap's usage error, exit 2). `serve` binds
`TcpListener::bind(("127.0.0.1", port))` before printing anything; failure →
`Error [io]: cannot listen on 127.0.0.1:<port>: <os error>; choose another
port with --pg-port`, exit 1. The accept loop runs until
`tokio::signal::ctrl_c()` or SIGTERM (`tokio::signal::unix`); then it stops
accepting, drops connection tasks (closing their sockets) and returns, exit 0.
Signal handlers are installed before the startup lines are printed
(found while implementing: `tokio::signal::ctrl_c()` registers only when
first polled, so a Ctrl-C right after startup killed the process instead of
shutting it down). Logging: plain `eprintln!` lines for startup, shutdown and per-connection
errors that are not statement errors; no logging crate yet. tokio gains the
`net`, `signal` and `io-util` features.

### D11. Server parameters and startup options

Reported: `server_version` = `16.0 (scratchdb <version>)` (drivers parse the
leading number; 16 is a current release whose protocol features we cover),
`server_encoding`/`client_encoding` `UTF8`, `DateStyle` `ISO, MDY`,
`integer_datetimes` `on`, `standard_conforming_strings` `on`, `TimeZone`
`UTC` (DataFusion's default session time zone renders timestamptz in UTC).
Startup options are ignored except `client_encoding`, which must be UTF8.

### D12. Testing

- **Protocol tests** (`crates/pgwire/tests/*.rs`): start the server in-process
  on port 0 with a fixed password and drive it with `tokio-postgres`
  (dev-dependency, MIT/Apache-2.0), which uses the extended protocol with
  binary results by default and exposes `simple_query`, SQLSTATEs, parameter
  and column types. Most pg-wire scenarios live here.
- **Binary tests** (`crates/scratchdb/tests/serve.rs`): spawn `scratchdb
  serve`, read stderr for the port and password, signals, port taken, env
  password, usage errors.
- **SQL logic tests** for the core deltas (`pg_port` without a listener,
  transaction statements).
- **`just compat`** (`scripts/compat.sh`): starts `scratchdb serve --pg-port
  0`, then runs psql, a psycopg 3 script (`uv run --with 'psycopg[binary]'`)
  and a pgjdbc program (Java single-file launch, driver jar fetched from Maven
  Central into `target/compat/`). It fails, not skips, when `psql`, `uv` or
  `java` is missing, so a green run means all three clients were tested. It is
  not part of `just check` because it needs external tools and network.
  Scripts live in `tests/compat/`.

### D13. Postgres client settings in core (added during implementation)

The JDBC check showed that pgjdbc runs `SET extra_float_digits = 3` and `SET
application_name = 'PostgreSQL JDBC Driver'` right after connecting, and fails
the connection when they error. Both become real session settings in core,
so the same SQL works on every interface: `Session` keeps them in a small
mutex-protected struct (no DataFusion config namespace fits a bare name), and
`settings.rs` intercepts `SET`/`SHOW` of these names and adds them to `SHOW
ALL`. `application_name` is stored for session monitoring later (step 7);
`extra_float_digits` is validated (-15..3) but changes nothing, because
float text is already the shortest exact form, what Postgres 12+ produces for
values above 0. The wire server applies the startup parameters of the same
names to the connection's session before its first statement (pgjdbc sends
them that way with `assumeMinServerVersion` ≥ 9.0, psql sends
`application_name`).

Alternatives: swallowing the `SET`s in the wire server only (rejected: the
same SQL would behave differently per interface); accepting a list of
Postgres setting names as no-ops (rejected: `SET` that silently does nothing
and cannot be read back).

## Risks / Trade-offs

- [Prepared plans go stale after `DROP` + `CREATE` of the same name with a
  different schema] → execution fails or returns the old column set; accepted
  for 3a; 3b or later can re-plan when the catalog version changed.
- [Results are fully collected before sending] → memory for large results is
  held twice (Arrow + encoded rows per batch); counted against the memory limit
  only for the Arrow part. Streaming is a follow-up once HTTP needs it too.
- [`ROLLBACK` undoes nothing] → documented in the spec and README; drivers that
  depend on rollback semantics will silently keep data. Real transactions come
  with step 5.
- [No TLS, password over plain TCP] → localhost only; SCRAM never sends the
  password itself.
- [Unrestricted file access for anyone with the password] → accepted until
  step 4 (ROADMAP decision).
- [`pgwire` API churn between minor versions] → pin the minor version in
  `[workspace.dependencies]`; the protocol tests are the regression net.
- [`just compat` is outside the gate and can rot] → run it before archiving
  this change and whenever `crates/pgwire` changes; noted in AGENTS.md.

## Migration Plan

New subcommand and crate; existing CLI behavior is unchanged except that
transaction statements are now accepted. No data migration.

## Open Questions

None blocking. Finer SQLSTATEs (D8) and node-postgres in `just compat` are
follow-ups when a client needs them.
