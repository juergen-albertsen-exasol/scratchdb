# scratchdb

A relational, in-memory, columnar SQL database for analytics, written in Rust.
Reads Parquet files natively.

- How we work and test: [AGENTS.md](AGENTS.md)
- What the system does: [openspec/specs/](openspec/specs/)
- What's in flight: [openspec/changes/](openspec/changes/)
- What's next: [ROADMAP.md](ROADMAP.md)

```sh
scratchdb -c "SELECT name, age FROM 'testdata/people.parquet' WHERE age > 30"
scratchdb -c "COPY (SELECT * FROM 'testdata/people.parquet') TO 'people.csv' (HEADER true)"
```

`COPY (query | table) TO '<path>'` writes Parquet, CSV or JSON (from the
extension or `FORMAT`); add `OVERWRITE` to replace an existing file.

One memory limit covers all table data and queries of the process (default
80% of memory). Inserts beyond it fail; sorts, grouped aggregations and joins
spill to temporary files; other queries fail. Failures have the error category
`resources`. The limit counts the memory DataFusion tracks, not the process's
total memory use.

```sql
SET GLOBAL memory_limit = '8GiB';   -- also '8GB' (1000-based), bytes, or '50%'
SHOW memory_limit;
SELECT * FROM scratchdb_memory();  -- memory_limit, used, used_by_tables, available (bytes)
```

`scratchdb serve` runs a server that Postgres clients (psql, psycopg, JDBC, …)
connect to. It listens on `127.0.0.1:5433` only (`--pg-port <port>`, `0` for
any free port; `SHOW pg_port` reports it) and holds one in-memory database for
all connections until Ctrl-C or SIGTERM. Connect as user `scratchdb` with the
password from `SCRATCHDB_PASSWORD`; without it, a password is generated and
printed to stderr with a ready-to-use `psql` command:

```sh
scratchdb serve
# scratchdb 0.1.0 listening on 127.0.0.1:5433 (Postgres wire protocol)
# connect with: psql "postgresql://scratchdb:<password>@127.0.0.1:5433/scratchdb"
```

Each connection is a session (`SET` is per connection, including the client
settings `application_name` and `extra_float_digits` that drivers set; tables
and `SET GLOBAL` are shared). Errors carry a SQLSTATE derived from their category (e.g.
`binding` → `42704`). There are no multi-statement transactions: `BEGIN`,
`COMMIT` and `ROLLBACK` are accepted so drivers work, but every statement
commits on its own and `ROLLBACK` undoes nothing. No TLS, and anyone with the
password can read and write files the process can access (users and
permissions come later).

psql's `\dt` and `\d <table>` work: a read-only `pg_catalog` schema
(`pg_namespace`, `pg_class`, `pg_attribute`, `pg_type`, …) and functions such
as `current_user`, `current_schema()` and `format_type()` describe the
database the way Postgres does, in every interface, not only over the wire.
It shows tables and views with their columns and Postgres types; defaults,
indexes and constraints are not shown.

```sh
just            # list tasks
just test       # run tests
just check      # full verification gate
just install    # install the scratchdb binary
```
