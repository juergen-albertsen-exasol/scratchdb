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

`scratchdb serve` runs a server with one in-memory database, shared by all
clients until Ctrl-C or SIGTERM. Clients connect over two protocols:
- the Postgres wire protocol on `127.0.0.1:5433`, for psql, psycopg, pgjdbc,
  …;
- Arrow Flight SQL on `127.0.0.1:50051`, for ADBC (Python, Go, Java, R, …)
  and the Arrow Flight SQL JDBC driver, with results as Arrow batches.

`--listen` changes only the protocols it names; the others keep their
default ports. Each entry is `name[=[127.0.0.1:]port]` or `name=off`, and port
`0` means any free port.

```sh
scratchdb serve --listen pg=6000           # Postgres wire on 6000, Flight SQL on 50051
scratchdb serve --listen pg=off            # only Flight SQL
scratchdb serve --listen pg=0,flight=off   # only Postgres wire, on a free port
```

`SHOW pg_port` and `SHOW flight_port` report the ports (`NULL` for a protocol
not started). The server listens on 127.0.0.1 only. `--pg-port` was removed;
use `--listen pg=<port>`.

Connect as user `scratchdb` with the password from `SCRATCHDB_PASSWORD`.
Without it, a password is generated and printed to stderr with ready-to-use
connection hints:

```sh
scratchdb serve
# scratchdb 0.1.0 listening on 127.0.0.1:5433 (Postgres wire protocol)
# scratchdb 0.1.0 listening on 127.0.0.1:50051 (Arrow Flight SQL)
# connect with: psql "postgresql://scratchdb:<password>@127.0.0.1:5433/scratchdb"
# connect with: grpc://127.0.0.1:50051 (user scratchdb, password <password>)
```

From Python with ADBC (`pip install adbc-driver-flightsql pyarrow`):

```python
import adbc_driver_flightsql.dbapi as flight_sql

with flight_sql.connect("grpc://127.0.0.1:50051",
                        db_kwargs={"username": "scratchdb", "password": "<password>"}) as conn:
    cur = conn.cursor()
    cur.execute("SELECT * FROM 'testdata/people.parquet' WHERE age > ?", (30,))
    table = cur.fetch_arrow_table()   # or fetchall(), fetch_df()
```

With JDBC, use the URL
`jdbc:arrow-flight-sql://127.0.0.1:50051/?useEncryption=false&user=scratchdb&password=<password>`.
Arrow Java needs a few JVM flags:
- `--add-opens=java.base/java.nio=ALL-UNNAMED`;
- on JDK 23+, `--sun-misc-unsafe-memory-access=allow`;
- `-Duser.timezone=UTC`, because the driver shifts `TIMESTAMP` values by the
  JVM's offset.

Over Flight SQL:
- each `Handshake` opens a session. `SET` persists for that client, and the
  `CloseSession` action ends the session;
- parameters are written `?` or `$1`;
- query results stream as they are produced;
- errors are gRPC status codes, and the message starts with
  `Error [<category>]:`;
- metadata calls list catalogs, schemas (including `information_schema` and
  `pg_catalog`), tables and views with their Arrow schemas, table types, SQL
  types and primary keys. This covers ADBC `adbc_get_objects` and
  `adbc_get_table_schema`, and JDBC `DatabaseMetaData`;
- bulk ingest (ADBC `cursor.adbc_ingest(table, data, mode=...)`) loads
  Arrow data in the modes `create`, `append`, `replace` and `create_append`.
  It is all-or-nothing like `INSERT`, and the data counts against
  `memory_limit`. Created tables take their columns from the Arrow schema.

ADBC warns "Cannot disable autocommit": every statement commits on its own.

Over the Postgres wire, each connection is a session (`SET` is per connection, including the client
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
