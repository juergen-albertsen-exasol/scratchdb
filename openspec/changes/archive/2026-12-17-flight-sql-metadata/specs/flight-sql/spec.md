## ADDED Requirements

### Requirement: Catalog metadata
The metadata calls SHALL describe the catalogs as SQL sees them in the
token's session at the time of the call: what `information_schema`
shows, the session's own uncommitted changes included. Their result
columns are the ones the Flight SQL protocol defines for each call. They
SHALL NOT require any other call first. `GetFlightInfo` of a metadata
command SHALL answer its result schema and a ticket; `DoGet` of the
ticket SHALL send the rows, read at that time.

The scenarios of this requirement and of "Keys" start from a fresh server
held in memory where one client has run:

```sql
CREATE SCHEMA sales;
CREATE TABLE sales.orders (id INTEGER PRIMARY KEY, note VARCHAR NOT NULL, amount DECIMAL(10,2));
CREATE TABLE t (a BIGINT);
CREATE VIEW v AS SELECT 1 AS one;
```

`GetCatalogs` SHALL return one row per catalog, the main catalog
`scratchdb` and every attached one, ordered by name.

`GetDbSchemas` SHALL return one row per schema, as `(catalog_name,
db_schema_name)`, ordered by catalog name and schema name. The rows
SHALL include each catalog's `information_schema`.

`GetTables` SHALL return one row per table or view, as `(catalog_name,
db_schema_name, table_name, table_type)`, ordered by catalog name,
schema name and table name:
- tables have `table_type` `TABLE`;
- views have `table_type` `VIEW`;
- the tables of `information_schema` have `table_type` `SYSTEM TABLE`.

With `include_schema`, each row SHALL also carry the object's Arrow schema
(an encapsulated IPC schema message), with the same column names and
types as the result of `SELECT * FROM <object>` over Flight SQL. Columns
declared `NOT NULL` or `PRIMARY KEY` SHALL be non-nullable fields; all
others SHALL be nullable. A view whose query no longer binds SHALL carry
a schema without fields.

`GetTableTypes` SHALL return the rows `SYSTEM TABLE`, `TABLE`, `VIEW`, in
this order.

Filters:
- `GetDbSchemas` and `GetTables` take a `catalog`. An absent catalog SHALL
  match every catalog; a given one SHALL match the catalog of exactly
  that name. The empty catalog `""` (the protocol's "objects without a
  catalog") SHALL match nothing.
- `GetDbSchemas` and `GetTables` take a schema name pattern; `GetTables`
  also takes a table name pattern. In a pattern, `%` SHALL match any
  sequence of characters, `_` SHALL match one character, and `\` SHALL
  make the next character match itself. Every other character SHALL match
  itself, with case significant. An absent pattern SHALL match every name.
  A pattern that ends in a single `\` SHALL fail the call with
  `INVALID_ARGUMENT`, category `execution`, and the session SHALL stay
  usable.
- `GetTables` takes a list of table types. A non-empty list SHALL keep only
  rows whose `table_type` is in it. An empty list SHALL keep all rows.

#### Scenario: Catalogs
- **WHEN** a client calls `GetCatalogs`
- **THEN** it receives the single row `scratchdb`

#### Scenario: Attached catalogs
- **WHEN** a client executes `ATTACH '<dir>' AS att` and `CREATE TABLE att.t3 (x INTEGER)`, calls `GetCatalogs`, then `GetTables` with the catalog `att` and the table types `TABLE`
- **THEN** the first call returns the rows `att`, `scratchdb`, in this order, and the second the single row `(att, public, t3, TABLE)`

#### Scenario: Schemas
- **WHEN** a client calls `GetDbSchemas` without filters
- **THEN** it receives the rows `(scratchdb, information_schema)`, `(scratchdb, public)`, `(scratchdb, sales)`, in this order

#### Scenario: Schema pattern
- **WHEN** a client calls `GetDbSchemas` with the schema pattern `p%`, then with `SALES`, then with the catalog `other`, then with the catalog `""`
- **THEN** the first call returns the single row `(scratchdb, public)`, and the other three return no rows

#### Scenario: User tables and views
- **WHEN** a client calls `GetTables` with the table types `TABLE` and `VIEW`
- **THEN** it receives the rows `(scratchdb, public, t, TABLE)`, `(scratchdb, public, v, VIEW)`, `(scratchdb, sales, orders, TABLE)`, in this order

#### Scenario: System tables
- **WHEN** a client calls `GetTables` with the schema pattern `information_schema` and the table name pattern `col%`, then with the schema pattern `information\_schema` and the table name pattern `t_bles`, then with the table name pattern `t\_bles`
- **THEN** the first call returns the single row `(scratchdb, information_schema, columns, SYSTEM TABLE)`, the second the single row `(scratchdb, information_schema, tables, SYSTEM TABLE)`, and the third no rows

#### Scenario: A pattern ending in the escape character
- **WHEN** a client calls `GetTables` with the table name pattern `x\`, then executes `SELECT 1 AS a`
- **THEN** the call fails with `INVALID_ARGUMENT` and a message starting with `Error [execution]:` and containing `escape`, and the query returns the single row `1`

#### Scenario: Table name pattern
- **WHEN** a client calls `GetTables` with the table name pattern `_` and the table types `TABLE` and `VIEW`
- **THEN** it receives the rows for `t` and `v` only

#### Scenario: Table schemas
- **WHEN** a client calls `GetTables` with the schema pattern `sales`, the table name pattern `orders` and `include_schema`, then with the table name pattern `v` and `include_schema`
- **THEN** the first row's schema has the fields `id` (`Int32`, not nullable), `note` (`Utf8`, not nullable) and `amount` (`Decimal128(10, 2)`, nullable), and the second row's schema the single field `one` (`Int64`, nullable)

#### Scenario: A view that no longer binds
- **WHEN** a client executes `CREATE TABLE b (x INTEGER)`, `CREATE VIEW w AS SELECT x FROM b` and `DROP TABLE b`, then calls `GetTables` with the table name pattern `w` and `include_schema`
- **THEN** it receives the single row `(scratchdb, public, w, VIEW)`, whose schema has no fields

#### Scenario: Unknown table
- **WHEN** a client calls `GetTables` with the table name pattern `nope`
- **THEN** it receives no rows

#### Scenario: Metadata follows DDL
- **WHEN** client A calls `GetTables` with the table name pattern `t2`, client B executes `CREATE TABLE t2 (x INTEGER)`, and client A calls `GetTables` with the same pattern again
- **THEN** the first call returns no rows and the second returns the single row `(scratchdb, public, t2, TABLE)`

#### Scenario: Uncommitted DDL of the own session
- **WHEN** client A executes `BEGIN` and `CREATE TABLE t4 (x INTEGER)`, and clients A and B call `GetTables` with the table name pattern `t4`
- **THEN** client A receives the single row `(scratchdb, public, t4, TABLE)` and client B no rows

#### Scenario: Table types
- **WHEN** a client calls `GetTableTypes`
- **THEN** it receives the rows `SYSTEM TABLE`, `TABLE`, `VIEW`, in this order

#### Scenario: Ticket from GetFlightInfo
- **WHEN** a client calls `GetFlightInfo` for `CommandGetTables` with `include_schema`
- **THEN** the answer's schema has the fields `catalog_name`, `db_schema_name`, `table_name`, `table_type` and `table_schema` (`Binary`, not nullable), and `DoGet` of its ticket returns the rows of the call

### Requirement: Type information
`GetXdbcTypeInfo` SHALL describe the scalar SQL types a table column can
be declared with, one row per type. The rows SHALL be ordered by
`data_type`, then by `type_name`. The `type_name` and `data_type` (the
XDBC type code) SHALL be:

| type_name | data_type |
|---|---|
| `BOOLEAN` | -7 (BIT) |
| `TINYINT` | -6 |
| `BIGINT` | -5 |
| `BYTEA` | -3 (VARBINARY) |
| `UUID` | -2 (BINARY) |
| `DECIMAL` | 3 |
| `INTEGER` | 4 |
| `SMALLINT` | 5 |
| `REAL` | 7 |
| `DOUBLE` | 8 |
| `INTERVAL` | 10 |
| `VARCHAR` | 12 |
| `DATE` | 91 |
| `TIME` | 92 |
| `TIMESTAMP` | 93 |
| `TIMESTAMP WITH TIME ZONE` | 93 |

Lists, arrays, structs, maps and types added by extensions SHALL NOT be
listed: XDBC has no codes for them.

Every row SHALL have `nullable` = 1 (nullable) and `auto_increment` =
false. `DECIMAL` SHALL have `column_size` 38, `create_params` `precision`
and `scale`, `minimum_scale` 0 and `maximum_scale` 38. `VARCHAR` SHALL have
`case_sensitive` true and a NULL `column_size`; every other type SHALL have
`case_sensitive` false.

A request with a `data_type` SHALL return only the rows with that code. A
code that no row has SHALL give no rows.

#### Scenario: All types
- **WHEN** a client calls `GetXdbcTypeInfo` without a data type
- **THEN** it receives 16 rows whose `type_name`s, in order, are `BOOLEAN`, `TINYINT`, `BIGINT`, `BYTEA`, `UUID`, `DECIMAL`, `INTEGER`, `SMALLINT`, `REAL`, `DOUBLE`, `INTERVAL`, `VARCHAR`, `DATE`, `TIME`, `TIMESTAMP`, `TIMESTAMP WITH TIME ZONE`, and the `DECIMAL` row has `column_size` 38, `maximum_scale` 38 and the `create_params` `precision`, `scale`

#### Scenario: One type code
- **WHEN** a client calls `GetXdbcTypeInfo` with the data type 93, then with 1 (CHAR)
- **THEN** the first call returns the rows `TIMESTAMP` and `TIMESTAMP WITH TIME ZONE`, and the second returns no rows

### Requirement: Keys
`GetPrimaryKeys` SHALL return the declared primary key of the named table,
one row per key column, as `(catalog_name, db_schema_name, table_name,
column_name, key_name, key_sequence)`:
- `key_sequence` is the column's position in the key, starting at 1;
- `key_name` is the key's name in `information_schema.table_constraints`;
- rows are ordered by catalog, schema, table and `key_sequence`.

When the request names no catalog or no schema, the table SHALL be looked
up in every catalog or schema. Names SHALL match exactly; they are not
patterns. A table or view without a primary key, and a table that does not
exist, SHALL give no rows.

`GetExportedKeys`, `GetImportedKeys` and `GetCrossReference` SHALL return
no rows, with the columns the protocol defines; scratchdb has no foreign
keys.

#### Scenario: Single-column primary key
- **WHEN** a client calls `GetPrimaryKeys` for the schema `sales` and the table `orders`
- **THEN** it receives the single row `(scratchdb, sales, orders, id, orders_id_pkey, 1)`

#### Scenario: Composite primary key without a schema
- **WHEN** a client executes `CREATE TABLE k (b INTEGER, a INTEGER, PRIMARY KEY (a, b))` and calls `GetPrimaryKeys` for the table `k` without a schema
- **THEN** it receives the rows `(scratchdb, public, k, a, k_a_b_pkey, 1)` and `(scratchdb, public, k, b, k_a_b_pkey, 2)`

#### Scenario: No primary key
- **WHEN** a client executes `CREATE TABLE u (x INTEGER UNIQUE)` and calls `GetPrimaryKeys` for the table `u`, then for the table `t`, then for the table `nope`, then for the table `ORDERS`
- **THEN** every call returns no rows

#### Scenario: Foreign keys
- **WHEN** a client calls `GetExportedKeys` and `GetImportedKeys` for the table `orders`, and `GetCrossReference` for `orders` and `t`
- **THEN** each call returns no rows, with the fields `pk_catalog_name` to `delete_rule` (13 fields)

## MODIFIED Requirements

### Requirement: Unsupported commands
These calls SHALL fail with `UNIMPLEMENTED` and a message naming the
command (`<command> is not supported`):
- Substrait plans (`CommandStatementSubstraitPlan`);
- the actions `BeginTransaction`, `EndTransaction`, `BeginSavepoint` and
  `EndSavepoint`;
- `CancelQuery` and `CancelFlightInfo`;
- until the step that brings it: `DoPut` with `CommandStatementIngest`
  (step 16.5);
- `ListFlights`, `DoExchange`, `PollFlightInfo`, `GetSchema`, other
  actions, `DoPut` with other commands, and descriptors whose command is
  unknown.

The session SHALL stay usable.

#### Scenario: Substrait plan
- **WHEN** a client calls `GetFlightInfo` for a `CommandStatementSubstraitPlan`, then executes `SELECT 1 AS a`
- **THEN** the first call fails with `UNIMPLEMENTED` and a message containing `Substrait`, and the query returns the single row `1`

#### Scenario: Transactions
- **WHEN** a client calls the action `BeginTransaction`
- **THEN** the call fails with `UNIMPLEMENTED` and a message containing `BeginTransaction`

#### Scenario: A command of a later step
- **WHEN** a client calls `DoPut` with `CommandStatementIngest`
- **THEN** the call fails with `UNIMPLEMENTED`, with a message containing `CommandStatementIngest`

#### Scenario: An unknown command
- **WHEN** a client calls `GetFlightInfo` with a command packed as `type.googleapis.com/x.Unknown`
- **THEN** the call fails with `UNIMPLEMENTED` and a message containing `x.Unknown`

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

Ingest follows with step 16.5.

#### Scenario: ADBC from Python
- **WHEN** a Python script connects with `adbc_driver_flightsql.dbapi.connect("grpc://127.0.0.1:<f>", db_kwargs={"username": "scratchdb", "password": <pw>})`, executes `CREATE TABLE p (id INTEGER, name VARCHAR)` and `INSERT INTO p VALUES (1, 'alice')`, and fetches `SELECT id, name, CAST(1.5 AS DOUBLE), CAST(1.25 AS DECIMAL(5,2)), true, DATE '2024-01-02', TIMESTAMP '2024-01-02 03:04:05', [1, 2], CAST(NULL AS INTEGER) FROM p`, once with `fetchall()` and once with `fetch_arrow_table()`
- **THEN** `fetchall()` returns `[(1, 'alice', 1.5, Decimal('1.25'), True, date(2024, 1, 2), datetime(2024, 1, 2, 3, 4, 5), [1, 2], None)]`, the Arrow table has 1 row and the field `name` of type `string`, and executing `SELECT foo` raises an error whose message contains `Error [binding]:`

#### Scenario: ADBC parameters
- **WHEN** the script then executes `INSERT INTO p VALUES (?, ?)` with `(2, 'bob')`, `SELECT name FROM p WHERE id = ?` with `(2,)`, and `executemany("INSERT INTO p VALUES (?, ?)", [(3, 'carol'), (4, 'dave')])`, and fetches `SELECT count(*) FROM p`
- **THEN** the insert's `rowcount` is 1, the query returns `[('bob',)]`, and the count is `4`

#### Scenario: ADBC metadata
- **WHEN** the script then executes `CREATE TABLE k (id INTEGER PRIMARY KEY, note VARCHAR NOT NULL)`, and calls `adbc_get_objects(depth="all", catalog_filter="scratchdb", db_schema_filter="public")`, `adbc_get_table_schema("k")` and `adbc_get_table_types()`
- **THEN** the objects hold the single catalog `scratchdb` with the single schema `public`, whose tables include `p` and `k`, the columns of `k` being `id` and `note`; the schema of `k` has `id` as a non-nullable `int32` and `note` as a non-nullable `string`; and the table types are `["SYSTEM TABLE", "TABLE", "VIEW"]`

#### Scenario: Flight SQL JDBC
- **WHEN** a Java program, running with the time zone `UTC` (the driver shifts timestamps without time zone by the JVM's offset), connects with `jdbc:arrow-flight-sql://127.0.0.1:<f>/?useEncryption=false&user=scratchdb&password=<pw>`, creates `CREATE TABLE p (id INTEGER, name VARCHAR)` through a `Statement`, inserts `(1, 'alice')` through a `PreparedStatement` with `?` parameters (reading the update count 1), runs `DELETE FROM p WHERE id = 99` through `Statement.executeUpdate` (reading 0), and reads `SELECT id, name, CAST(1.5 AS DOUBLE), CAST(1.25 AS DECIMAL(5,2)), true, DATE '2024-01-02', TIMESTAMP '2024-01-02 03:04:05', CAST(NULL AS INTEGER) FROM p WHERE id = ?` with `1` through a `PreparedStatement` with `getInt`, `getString`, `getDouble`, `getBigDecimal`, `getBoolean`, `getDate`, `getTimestamp` and `getObject`
- **THEN** it reads `1`, `alice`, `1.5`, `1.25`, `true`, `2024-01-02`, `2024-01-02 03:04:05.0` and `null`, and executing `SELECT foo` throws a `SQLException` whose message contains `Error [binding]:`

#### Scenario: JDBC DatabaseMetaData
- **WHEN** the program then executes `CREATE TABLE k (id INTEGER PRIMARY KEY, note VARCHAR NOT NULL)` and calls `getCatalogs()`, `getSchemas()`, `getTables(null, "public", "%", {"TABLE"})`, `getColumns(null, "public", "k", "%")` and `getPrimaryKeys(null, "public", "k")`
- **THEN** the catalogs are `["scratchdb"]`, the schemas include `public`, the tables are `["k", "p"]`, the columns are `id` and `note`, both `columnNoNulls`, and the primary key is the single row with `COLUMN_NAME` `id` and `KEY_SEQ` 1
