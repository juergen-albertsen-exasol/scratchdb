## MODIFIED Requirements

### Requirement: Flight SQL over gRPC
The server SHALL speak Arrow Flight SQL: the gRPC service
`arrow.flight.protocol.FlightService` over HTTP/2 (clients connect to
`grpc://127.0.0.1:<port>`, or to `grpc+tls://127.0.0.1:<port>` when the
server speaks TLS, see the `server` spec, "TLS"; HTTP/2 with prior
knowledge, no upgrade from HTTP/1.1, also inside TLS), with Flight SQL commands packed as
`google.protobuf.Any` in `FlightDescriptor`s, tickets and actions, and
results as Arrow IPC streams in `FlightData` messages.

Each connection SHALL be served independently: several clients SHALL be
connected at the same time, each with its own calls, and their
queries SHALL run at the same time, and no statement of a client SHALL
wait for another client's running query (see query-execution, "Queries
of several sessions run at the same time"); statements that write run
one at a time. A connection that breaks the protocol (bytes that are no
HTTP/2, a malformed frame or header block) SHALL be closed without
affecting other connections. A request message larger than 256 MiB
SHALL fail with `RESOURCE_EXHAUSTED`.

#### Scenario: Two clients at once
- **WHEN** clients A and B connect and authenticate, A executes `CREATE TABLE t AS SELECT 1 AS a`, B executes `INSERT INTO t VALUES (2)`, and A executes `SELECT sum(a) AS s FROM t`
- **THEN** A receives the single row `3`

#### Scenario: A connection that is no HTTP/2
- **WHEN** a client connects and sends `GET / HTTP/1.1\r\nHost: x\r\n\r\n`, and a second client then connects, authenticates and executes `SELECT 1 AS a`
- **THEN** the server closes the first connection, and the second client receives the single row `1`

#### Scenario: A request too large
- **WHEN** a client sends a `GetFlightInfo` whose gRPC message is 300 MiB long
- **THEN** the call fails with `RESOURCE_EXHAUSTED`, and the client's next `GetFlightInfo` for `SELECT 1 AS a` on the same connection succeeds

#### Scenario: A running query does not hold up another client
- **WHEN** clients A and B connect and authenticate, `CREATE TABLE t AS SELECT 1 AS a` is executed, A executes `SELECT sum(a) AS s FROM t`, held running by a test hook, and meanwhile B executes `INSERT INTO t VALUES (2)` and `SELECT sum(a) AS s FROM t`
- **THEN** B's statements complete while A's query runs and B receives the single row `3`; A then receives the single row `1`

#### Scenario: Flight SQL inside TLS
- **WHEN** a server speaks TLS (`server` spec, "A TLS server"), and clients A and B connect over TLS, authenticate, A executes `CREATE TABLE t AS SELECT 1 AS a`, B executes `INSERT INTO t VALUES (2)`, and A executes `SELECT sum(a) AS s FROM t`
- **THEN** A receives the single row `3`

### Requirement: Client compatibility
The following clients SHALL work against `scratchdb serve`, tested by
`zig build compat`. Each connects with user `scratchdb` and the server
password:
- the Python ADBC driver `adbc-driver-flightsql`, through its DB-API;
- the Arrow Flight SQL JDBC driver, which prepares every statement.

Each SHALL:
- run queries and parameterized queries;
- run DDL and DML, also with parameters, and read their update counts;
- read `INTEGER`, `BIGINT`, `DOUBLE`, `DECIMAL`, `VARCHAR`, `BOOLEAN`,
  `DATE`, `TIMESTAMP` and NULL values with their native types (ADBC also
  lists, through `fetchall()` and `fetch_arrow_table()`);
- see errors with the `Error [<category>]:` message;
- list catalogs, schemas, tables, their columns with types and
  nullability, and primary keys through its metadata API.

ADBC SHALL also load a pyarrow table with `adbc_ingest` in each of the
modes `create`, `append`, `replace` and `create_append`.

Each client SHALL do all of this both over plaintext and over TLS, against
a server started with the test certificate `testdata/tls/server-ec.pem`
(issued for `127.0.0.1` by the test authority `testdata/tls/ca.pem`),
trusting `ca.pem` and verifying the certificate.

#### Scenario: ADBC from Python
- **WHEN** a Python script connects with `adbc_driver_flightsql.dbapi.connect("grpc://127.0.0.1:<f>", db_kwargs={"username": "scratchdb", "password": <pw>})`, executes `CREATE TABLE p (id INTEGER, name VARCHAR)` and `INSERT INTO p VALUES (1, 'alice')`, and fetches `SELECT id, name, CAST(1.5 AS DOUBLE), CAST(1.25 AS DECIMAL(5,2)), true, DATE '2024-01-02', TIMESTAMP '2024-01-02 03:04:05', [1, 2], CAST(NULL AS INTEGER) FROM p`, once with `fetchall()` and once with `fetch_arrow_table()`
- **THEN** `fetchall()` returns `[(1, 'alice', 1.5, Decimal('1.25'), True, date(2024, 1, 2), datetime(2024, 1, 2, 3, 4, 5), [1, 2], None)]`, the Arrow table has 1 row and the field `name` of type `string`, and executing `SELECT foo` raises an error whose message contains `Error [binding]:`

#### Scenario: ADBC parameters
- **WHEN** the script then executes `INSERT INTO p VALUES (?, ?)` with `(2, 'bob')`, `SELECT name FROM p WHERE id = ?` with `(2,)`, and `executemany("INSERT INTO p VALUES (?, ?)", [(3, 'carol'), (4, 'dave')])`, and fetches `SELECT count(*) FROM p`
- **THEN** the insert's `rowcount` is 1, the query returns `[('bob',)]`, and the count is `4`

#### Scenario: ADBC metadata
- **WHEN** the script then executes `CREATE TABLE k (id INTEGER PRIMARY KEY, note VARCHAR NOT NULL)`, and calls `adbc_get_objects(depth="all", catalog_filter="scratchdb", db_schema_filter="public")`, `adbc_get_table_schema("k")` and `adbc_get_table_types()`
- **THEN** the objects hold the single catalog `scratchdb` with the single schema `public`, whose tables include `p` and `k`, the columns of `k` being `id` and `note`; the schema of `k` has `id` as a non-nullable `int32` and `note` as a non-nullable `string`; and the table types are `["SYSTEM TABLE", "TABLE", "VIEW"]`

#### Scenario: ADBC ingest
- **WHEN** the script calls `cursor.adbc_ingest("ing", t, mode="create")` with a pyarrow table `t` of the columns `id` (`int64`) and `name` (`string`) and 3 rows, then `adbc_ingest("ing", t, mode="append")`, then `adbc_ingest("ing", t, mode="replace")`, then `adbc_ingest("ing2", t, mode="create_append")` twice, then `adbc_ingest("ing", t, mode="create")`, and finally `adbc_ingest("nest", n, mode="create")` with a table `n` of a `large_string`, a `list<int64>` and a `struct<x: int64>` column
- **THEN** every call but the fifth returns `3` (the last `1`); `SELECT count(*) FROM ing` returns `6` after the append and `3` after the replace; `SELECT count(*) FROM ing2` returns `6`; the fifth call raises an error whose message contains `already exists`; and `SELECT * FROM nest` reads back the values of `n`

#### Scenario: Flight SQL JDBC
- **WHEN** a Java program, running with the time zone `UTC` (the driver shifts timestamps without time zone by the JVM's offset), connects with `jdbc:arrow-flight-sql://127.0.0.1:<f>/?useEncryption=false&user=scratchdb&password=<pw>`, creates `CREATE TABLE p (id INTEGER, name VARCHAR)` through a `Statement`, inserts `(1, 'alice')` through a `PreparedStatement` with `?` parameters (reading the update count 1), runs `DELETE FROM p WHERE id = 99` through `Statement.executeUpdate` (reading 0), and reads `SELECT id, name, CAST(1.5 AS DOUBLE), CAST(1.25 AS DECIMAL(5,2)), true, DATE '2024-01-02', TIMESTAMP '2024-01-02 03:04:05', CAST(NULL AS INTEGER) FROM p WHERE id = ?` with `1` through a `PreparedStatement` with `getInt`, `getString`, `getDouble`, `getBigDecimal`, `getBoolean`, `getDate`, `getTimestamp` and `getObject`
- **THEN** it reads `1`, `alice`, `1.5`, `1.25`, `true`, `2024-01-02`, `2024-01-02 03:04:05.0` and `null`, and executing `SELECT foo` throws a `SQLException` whose message contains `Error [binding]:`

#### Scenario: JDBC DatabaseMetaData
- **WHEN** the program then executes `CREATE TABLE k (id INTEGER PRIMARY KEY, note VARCHAR NOT NULL)` and calls `getCatalogs()`, `getSchemas()`, `getTables(null, "public", "%", {"TABLE"})`, `getColumns(null, "public", "k", "%")` and `getPrimaryKeys(null, "public", "k")`
- **THEN** the catalogs are `["scratchdb"]`, the schemas include `public`, the tables are `["k", "p"]`, the columns are `id` and `note`, both `columnNoNulls`, and the primary key is the single row with `COLUMN_NAME` `id` and `KEY_SEQ` 1

#### Scenario: ADBC over TLS
- **WHEN** the scenarios "ADBC from Python" to "ADBC ingest" are run with `adbc_driver_flightsql.dbapi.connect("grpc+tls://127.0.0.1:<f>", db_kwargs={"username": "scratchdb", "password": <pw>, "adbc.flight.sql.client_option.tls_root_certs": <contents of ca.pem>})` against a server speaking TLS
- **THEN** their results are those of the plaintext runs

#### Scenario: Flight SQL JDBC over TLS
- **WHEN** the scenarios "Flight SQL JDBC" and "JDBC DatabaseMetaData" are run with `jdbc:arrow-flight-sql://127.0.0.1:<f>/?useEncryption=true&tlsRootCerts=<path of ca.pem>&user=scratchdb&password=<pw>` against a server speaking TLS
- **THEN** their results are those of the plaintext runs
