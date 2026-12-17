# prepared-statements Specification

## Purpose
Statements prepared once and executed many times with different values
(step 16.3.1, change `statement-parameters`): parameters `$1`, `$2`, ...
and `?` in SQL text, typed from their context when the statement is
prepared, and the statements `PREPARE`, `EXECUTE` and `DEALLOCATE` of a
session. The Flight SQL calls that prepare statements and bind values
from Arrow batches follow with step 16.3.2 (`flight-sql`).
## Requirements
### Requirement: Parameters in SQL text
A parameter SHALL be written `$<n>` (a `$` directly followed by the
decimal digits of a number from 1 to 65535) or `?`. Each `?` SHALL be
the next of `$1`, `$2`, ... in order of appearance from left to right. A
`?` or `$` inside a string literal, a quoted name or a comment SHALL NOT
be a parameter. A statement SHALL have as many parameters as its highest
number (or its number of `?`), unless `PREPARE` lists more types (see
"Parameter types").

Each of these SHALL fail with category `syntax`:
- a statement that uses both `?` and `$<n>`, with a message containing
  `cannot mix`;
- `$0`, a number above 65535, or `$` not followed by a digit;
- a parameter in a statement that is not prepared (outside `PREPARE`,
  also in `EXECUTE`'s values), with a message containing `prepared
  statement`;
- a parameter in a prepared statement that is not a query (`SELECT`,
  `VALUES`, `WITH`, a set operation), `INSERT`, `UPDATE`, `DELETE` or
  `MERGE`, with a message containing `parameters`.

#### Scenario: Question marks are numbered from left to right
- **WHEN** `PREPARE q AS SELECT ? AS a, ? AS b` and `EXECUTE q(1, 'x')` are executed
- **THEN** the result is the single row `(1, 'x')`

#### Scenario: Dollar parameters may repeat and come in any order
- **WHEN** `PREPARE q AS SELECT $2 AS a, $1 AS b, $2 AS c` and `EXECUTE q('x', 'y')` are executed
- **THEN** the result is the single row `('y', 'x', 'y')`

#### Scenario: Question marks in strings and comments
- **WHEN** `PREPARE q AS SELECT '?' AS a /* ? */, "?" FROM (VALUES (1)) AS t("?") WHERE "?" = ?` and `EXECUTE q(1)` are executed
- **THEN** the result is the single row `('?', 1)`

#### Scenario: Mixed forms
- **WHEN** `PREPARE q AS SELECT ? + $1` is executed
- **THEN** it fails with category `syntax` and a message containing `cannot mix`

#### Scenario: Invalid parameter numbers
- **WHEN** `PREPARE q AS SELECT $0`, `PREPARE q AS SELECT $65536` and `PREPARE q AS SELECT $x` are executed
- **THEN** each fails with category `syntax`

#### Scenario: Parameters outside a prepared statement
- **WHEN** `SELECT $1` and `SELECT ?` are executed
- **THEN** each fails with category `syntax` and a message containing `prepared statement`

#### Scenario: Parameters in other statements
- **WHEN** `PREPARE q AS CREATE TABLE t AS SELECT $1 AS a` and `PREPARE q AS SET threads = $1` are executed
- **THEN** each fails with category `syntax`, and the first with a message containing `parameters`

### Requirement: PREPARE
`PREPARE name [(type, ...)] AS statement` SHALL keep `statement` under
`name` in the session. `name` is an identifier (quoted or not), matched
ASCII case-insensitively. Any statement can be prepared except `PREPARE`,
`EXECUTE` and `DEALLOCATE`, which SHALL fail with category `syntax`. A
query or DML statement SHALL be bound when it is prepared, in the
session's current snapshot (its open transaction's, if any), so that
binding errors (an unknown table or column, a type error) fail the
`PREPARE` with their own category; other statements are checked only
when executed. `PREPARE` SHALL return no rows and SHALL NOT be part of
the transaction: a rollback keeps the prepared statement.

`PREPARE` with a name the session already uses SHALL fail with category
`binding` and a message containing `already exists`.

#### Scenario: Prepare and execute
- **WHEN** `CREATE TABLE p (id INTEGER, name VARCHAR)`, `INSERT INTO p VALUES (1, 'alice'), (2, 'bob')`, `PREPARE by_id AS SELECT name FROM p WHERE id = $1`, `EXECUTE by_id(2)` and `EXECUTE BY_ID(1)` are executed
- **THEN** the results are the single rows `('bob')` and `('alice')`

#### Scenario: Binding errors at PREPARE
- **WHEN** `PREPARE q AS SELECT * FROM nope WHERE a = $1` and `PREPARE q AS SELECT nope FROM (VALUES (1)) AS t(a)` are executed
- **THEN** each fails with category `binding`, and `SELECT count(*) FROM information_schema.prepared_statements` returns `0`

#### Scenario: Name already in use
- **WHEN** `PREPARE q AS SELECT 1` and `PREPARE Q AS SELECT 2` are executed
- **THEN** the second fails with category `binding` and a message containing `already exists`

#### Scenario: Statements that cannot be prepared
- **WHEN** `PREPARE q AS PREPARE r AS SELECT 1`, `PREPARE q AS EXECUTE r` and `PREPARE q AS DEALLOCATE r` are executed
- **THEN** each fails with category `syntax`

#### Scenario: Prepared statements outlive a rollback
- **WHEN** `BEGIN`, `CREATE TABLE t (a INTEGER)`, `PREPARE q AS SELECT count(*) AS n FROM t`, `ROLLBACK` and `SELECT name FROM information_schema.prepared_statements` are executed
- **THEN** the last result is the single row `('q')`, and `EXECUTE q` then fails with category `binding` (the table no longer exists)

### Requirement: Parameter types
Each parameter's type SHALL be fixed when the statement is prepared. A
type given in the `PREPARE` list SHALL be the type of the parameter of
that position (`$1` first). Otherwise the parameter's type SHALL be the
one its context gives a quoted literal (such as `'2'`) in its place: the
other operand's type next to a comparison or arithmetic operator (`BIGINT`
next to an integer constant, as `'2' + 1` is `BIGINT`), the column's type
when it is inserted into or assigned to a column, the target type of a
`CAST`, `BOOLEAN` as a condition, `BIGINT` for `LIMIT` and `OFFSET`;
next to a `DECIMAL(p,s)` value it SHALL be `DECIMAL(38,s)`. A parameter
whose uses give it no type (`SELECT $1`, or a number that no `$<n>` uses)
SHALL be `VARCHAR`. Where several uses would give different types, the
first one the binder meets fixes it and the others convert from it.

#### Scenario: Types from context
- **WHEN** `CREATE TABLE p (id INTEGER, name VARCHAR, price DECIMAL(10,2), day DATE)` and `PREPARE q AS SELECT $1 + 1 AS a, $2 AS b FROM p WHERE id = $3 AND price < $4 AND day = CAST($5 AS DATE) AND $6 LIMIT $7` and `SELECT parameter_name, data_type FROM information_schema.prepared_statement_parameters WHERE statement_name = 'q' ORDER BY ordinal_position` are executed
- **THEN** the rows are `('$1', 'BIGINT')`, `('$2', 'VARCHAR')`, `('$3', 'INTEGER')`, `('$4', 'DECIMAL(38,2)')`, `('$5', 'DATE')`, `('$6', 'BOOLEAN')`, `('$7', 'BIGINT')`

#### Scenario: Types from the columns of an insert and an update
- **WHEN** `CREATE TABLE p (id INTEGER, name VARCHAR, price DECIMAL(10,2))`, `PREPARE ins AS INSERT INTO p VALUES (?, ?, ?)` and `PREPARE upd AS UPDATE p SET price = $2 WHERE id = $1` are executed, then the types of both are listed from `information_schema.prepared_statement_parameters` by statement name and position
- **THEN** `ins` has `INTEGER`, `VARCHAR`, `DECIMAL(10,2)` and `upd` has `INTEGER`, `DECIMAL(10,2)`

#### Scenario: Explicit types and unused numbers
- **WHEN** `PREPARE q (INTEGER, DOUBLE, DATE) AS SELECT $1 AS a, $3 AS c` and `PREPARE r AS SELECT $2 AS b` are executed and their parameters listed by statement name and position
- **THEN** `q` has `INTEGER`, `DOUBLE`, `DATE` and `r` has `VARCHAR`, `VARCHAR`

#### Scenario: Two untyped parameters in arithmetic
- **WHEN** `PREPARE q AS SELECT $1 + $2` is executed
- **THEN** it fails with category `type`, as `SELECT '1' + '2'` does

### Requirement: EXECUTE
`EXECUTE name [(value, ...)]` SHALL run the prepared statement `name` as
if it had been written in place of the `EXECUTE`, with each parameter
standing for the value at its position converted to the parameter's
type: it returns the statement's rows, its count, or nothing, and runs
in the session's transaction like the statement would. The statement
SHALL be bound again against the catalog as the `EXECUTE` sees it, with
the parameter types fixed at `PREPARE`; its result columns are the ones
this binding gives.

A value is an expression without column references, aggregates or
window functions. A quoted literal SHALL be read as a literal of the
parameter's type (a failure is category `type`); any other value SHALL
be converted as an assignment to a column of the parameter's type
converts it (a conversion that is not allowed is category `type`, with a
message naming the parameter). A NULL value SHALL behave as SQL `NULL`
of the parameter's type.

Each of these SHALL fail with category `binding`:
- an unknown name, with a message containing `does not exist`;
- a number of values other than the number of parameters (also none for
  a statement with parameters), with a message containing `parameter`.

#### Scenario: NULL parameter
- **WHEN** `CREATE TABLE p (id INTEGER, name VARCHAR)` with the rows `(1, 'alice')`, `(2, 'bob')`, `PREPARE q AS SELECT name FROM p WHERE id = $1` and `EXECUTE q(NULL)` are executed
- **THEN** the result has no rows

#### Scenario: Inserting through a prepared statement
- **WHEN** `CREATE TABLE p (id INTEGER, name VARCHAR)`, `PREPARE ins AS INSERT INTO p VALUES (?, ?)`, `EXECUTE ins(3, 'carol')`, `EXECUTE ins(4, NULL)` and `SELECT id, name FROM p ORDER BY id` are executed
- **THEN** each `EXECUTE` returns the count `1`, and the rows are `(3, 'carol')`, `(4, NULL)`

#### Scenario: Values are converted to the parameter types
- **WHEN** `PREPARE q AS SELECT $1 + 1 AS a, typeof($1) AS t` and `EXECUTE q('41')`, `EXECUTE q(41)`, `EXECUTE q(CAST(41 AS SMALLINT))` and `EXECUTE q(2 * 20 + 1)` are executed
- **THEN** each result is the single row `(42, 'BIGINT')`

#### Scenario: Unconvertible values
- **WHEN** `PREPARE q AS SELECT $1 + 1 AS a` and `EXECUTE q('abc')` and `EXECUTE q(true)` are executed
- **THEN** both fail with category `type`, and the second with a message containing `$1`

#### Scenario: Wrong number of values
- **WHEN** `PREPARE q AS SELECT $1 AS a`, `EXECUTE q(1, 2)` and `EXECUTE q` are executed
- **THEN** both fail with category `binding` and a message containing `parameter`

#### Scenario: Unknown prepared statement
- **WHEN** `EXECUTE nope(1)` is executed
- **THEN** it fails with category `binding` and a message containing `does not exist`

#### Scenario: Values cannot reference columns
- **WHEN** `PREPARE q AS SELECT $1 AS a` and `EXECUTE q(x)` are executed
- **THEN** the second fails with category `binding`

#### Scenario: A statement without parameters
- **WHEN** `CREATE TABLE t (a INTEGER)`, `PREPARE ins AS INSERT INTO t VALUES (1)`, `EXECUTE ins`, `EXECUTE ins()` and `PREPARE n AS SELECT count(*) AS n FROM t` and `EXECUTE n` are executed
- **THEN** both inserts return the count `1`, and the last result is the single row `(2)`

#### Scenario: DDL is checked when executed
- **WHEN** `PREPARE mk AS CREATE TABLE made (a INTEGER)`, `EXECUTE mk`, `SELECT count(*) FROM made` and `EXECUTE mk` are executed
- **THEN** the count is `0`, and the second `EXECUTE` fails with a message containing `already exists`

#### Scenario: Binding again sees the current catalog
- **WHEN** `CREATE TABLE t (a INTEGER)`, `PREPARE q AS SELECT * FROM t`, `DROP TABLE t`, `CREATE TABLE t (a INTEGER, b VARCHAR)` and `EXECUTE q` are executed
- **THEN** the result has the columns `a` and `b`

#### Scenario: EXECUTE in a transaction
- **WHEN** `CREATE TABLE t (a INTEGER)`, `PREPARE ins AS INSERT INTO t VALUES ($1)`, `BEGIN`, `EXECUTE ins(1)`, `ROLLBACK` and `SELECT count(*) FROM t` are executed
- **THEN** the count is `0`

### Requirement: DEALLOCATE
`DEALLOCATE [PREPARE] name` SHALL remove the prepared statement `name`
from the session; an unknown name SHALL fail with category `binding` and
a message containing `does not exist`. `DEALLOCATE [PREPARE] ALL` SHALL
remove all of them. Neither is part of the transaction.

#### Scenario: Deallocate one and all
- **WHEN** `PREPARE a AS SELECT 1`, `PREPARE b AS SELECT 2`, `DEALLOCATE a`, `EXECUTE a`, `DEALLOCATE PREPARE ALL` and `SELECT count(*) FROM information_schema.prepared_statements` are executed
- **THEN** `EXECUTE a` fails with category `binding` and a message containing `does not exist`, and the count is `0`

#### Scenario: Deallocate an unknown name
- **WHEN** `DEALLOCATE nope` is executed
- **THEN** it fails with category `binding` and a message containing `does not exist`

### Requirement: Prepared statements belong to their session
A prepared statement SHALL exist only in the session that prepared it,
until it is deallocated or the session ends. Other sessions SHALL NOT see
it, and SHALL be able to use the same name for their own.

#### Scenario: Another session
- **WHEN** session A executes `PREPARE q AS SELECT 1 AS a`, and session B executes `EXECUTE q`, `PREPARE q AS SELECT 2 AS a` and `EXECUTE q`
- **THEN** B's first `EXECUTE` fails with category `binding` and a message containing `does not exist`, B's second returns `(2)`, and `EXECUTE q` in session A still returns `(1)`

