# extensions Specification

## Purpose
Extensions add functions to scratchdb from shared libraries, so the core
binary stays small while domains, external systems and heavy third-party
code can still be reached. This capability covers loading an extension file
with `LOAD '<path>'`, the build-id lock that refuses an extension built for
another scratchdb build, the scope of what is loaded (the database) and
repeated loads, how load failures are reported, and calling the scalar
functions an extension registers. Loading by name, the extension settings
and `scratchdb_extensions()` come later (`roadmap/extensions.md`).
## Requirements
### Requirement: Load an extension file
The statement `LOAD '<path>'` SHALL load the extension file at `<path>` into
the database. The path SHALL be taken as written: a relative path is
resolved against the process's working directory, and no suffix is added.
Extension files use the suffix `.sdbx` by convention on every platform; the
suffix SHALL NOT be required. `LOAD` SHALL be accepted in any letter case,
and SHALL return a result without columns and without rows; the CLI SHALL
print nothing for it, in every output format. `LOAD` is allowed in every
session in this version (a setting to forbid it comes later).

The scenarios of this capability use test extensions built from
`tests/extensions/` by `zig build test-extensions` (none is shipped):
`hello.sdbx` registers `hello(VARCHAR) -> VARCHAR`, which returns
`Hello, <name>!`, returns NULL for NULL, and reports the error
`name must not be empty` for an empty string; `hello_copy.sdbx` is a second
file with the same content; `hello_other_build.sdbx` is `hello.sdbx` built
with the build id `0.0.0-other`; `clash.sdbx` registers `bye(VARCHAR)` and
then `upper(VARCHAR)`; `failing_init.sdbx` reports the error
`refused on purpose` when loaded; `no_entry.sdbx` is a shared library
without the scratchdb entry point. `<dir>` stands for the directory these
files are in.

#### Scenario: Load and call a function
- **WHEN** `LOAD '<dir>/hello.sdbx'` is executed, then `SELECT hello('world') AS greeting`
- **THEN** `LOAD` succeeds with no columns and no rows, and the query returns one column `greeting` with the single value `Hello, world!`

#### Scenario: Keyword in any letter case
- **WHEN** `load '<dir>/hello.sdbx'` is executed
- **THEN** it succeeds, and `hello` can be called afterwards

#### Scenario: Function unknown before LOAD
- **WHEN** `SELECT hello('world')` is executed in a database that has not loaded `hello.sdbx`
- **THEN** an error with category `binding` is returned and its message contains `hello`

#### Scenario: The CLI prints nothing for LOAD
- **WHEN** `scratchdb -c "LOAD '<dir>/hello.sdbx'; SELECT hello('x') AS g" --format csv` is run
- **THEN** standard output is exactly `g`, a newline, `"Hello, x!"` (quoted, since CSV quotes a value containing a comma) and a newline, and the exit code is 0

#### Scenario: LOAD by name is not supported yet
- **WHEN** `LOAD hello` is executed
- **THEN** an error with category `syntax` is returned whose message says that `LOAD` takes the extension file's path in single quotes

### Requirement: Functions from extensions
A scalar function registered by a loaded extension SHALL be callable
wherever a built-in scalar function is: in select lists, in `WHERE`, over
`VALUES` and over Parquet files. Its name SHALL match case-insensitively,
like built-in function names. In this version extension functions take and
return `VARCHAR` only; arguments SHALL be checked like those of built-in
functions: a quoted literal adapts to `VARCHAR`, `NULL` is accepted, any
other type is a `type` error naming the function, and a wrong number of
arguments is a `binding` error naming the function. The result column of a
call SHALL be named after the call's text, like a built-in call. A value of
any length, including more than 12 bytes, SHALL reach the function and come
back unchanged in content. An error the function reports SHALL fail the
statement with category `execution`, a message that contains the function's
name and the function's own message, and no partial result.

#### Scenario: NULLs and long strings over many rows
- **WHEN** after loading `hello.sdbx`, `SELECT hello(x) AS g FROM (VALUES ('a'), (NULL), ('a name longer than twelve bytes')) AS t(x)` is executed
- **THEN** the rows are `Hello, a!`, `NULL` and `Hello, a name longer than twelve bytes!`, in that order

#### Scenario: Function in WHERE
- **WHEN** after loading `hello.sdbx`, `SELECT x FROM (VALUES ('a'), ('b'), (NULL)) AS t(x) WHERE hello(x) = 'Hello, b!'` is executed
- **THEN** the single row `b` is returned

#### Scenario: Function over a Parquet file
- **WHEN** after loading `hello.sdbx`, `SELECT id, hello(name) AS g FROM 'testdata/people.parquet'` is executed
- **THEN** the rows are `(1, Hello, alice!)`, `(2, Hello, bob!)` and `(3, Hello, carol!)`, in that order

#### Scenario: Name in any letter case, column named after the call
- **WHEN** after loading `hello.sdbx`, `SELECT HELLO('x')` is executed
- **THEN** one column named `HELLO('x')` with the value `Hello, x!` is returned

#### Scenario: NULL argument
- **WHEN** after loading `hello.sdbx`, `SELECT hello(NULL) AS g` is executed
- **THEN** the single value is `NULL`

#### Scenario: Argument of the wrong type
- **WHEN** after loading `hello.sdbx`, `SELECT hello(1)` is executed
- **THEN** an error with category `type` is returned and its message contains `hello` and `BIGINT`

#### Scenario: Wrong number of arguments
- **WHEN** after loading `hello.sdbx`, `SELECT hello('a', 'b')` is executed
- **THEN** an error with category `binding` is returned and its message contains `hello`

#### Scenario: Error reported by the function
- **WHEN** after loading `hello.sdbx`, `SELECT hello(x) FROM (VALUES ('a'), ('')) AS t(x)` is executed
- **THEN** an error with category `execution` is returned, its message contains `hello` and `name must not be empty`, and no rows are returned

### Requirement: Build-id check
Every scratchdb binary SHALL have a build id: its version for release builds
(e.g. `0.2.0`), and for other builds its version, `-dev-`, and the
abbreviated git commit, with `-dirty` appended when the working tree had
uncommitted changes (e.g. `0.0.0-dev-9f2eff0-dirty`); `-dev` alone when no
git commit is known. An extension SHALL record the build id it was built
for, and `LOAD` SHALL refuse an extension whose build id differs from the
running binary's, with category `io` and a message containing the path and
both build ids, before running any of the extension's code. A refused
extension SHALL register nothing.

#### Scenario: Extension of another build
- **WHEN** `LOAD '<dir>/hello_other_build.sdbx'` is executed
- **THEN** an error with category `io` is returned whose message contains `hello_other_build.sdbx`, `0.0.0-other` and the running binary's build id, and `SELECT hello('x')` then fails with category `binding`

### Requirement: Load failures
`LOAD` SHALL fail with a categorized error, and register nothing, when the
file does not exist (`io`, message contains the path and `file not found`),
when it is not a loadable library (`io`, message contains the path), when it
is a library without the scratchdb entry point (`io`, message contains the
path and `not a scratchdb extension`), and when the extension reports an
error while loading (`execution`, message contains the path and the
extension's message). A failed `LOAD` SHALL leave the database as it was:
functions loaded before stay callable, and later `LOAD` statements work.

#### Scenario: Missing file
- **WHEN** `LOAD 'no/such/file.sdbx'` is executed
- **THEN** an error with category `io` is returned whose message contains `no/such/file.sdbx` and `file not found`

#### Scenario: Not a library
- **WHEN** `LOAD 'testdata/people.parquet'` is executed
- **THEN** an error with category `io` is returned whose message contains `testdata/people.parquet`

#### Scenario: Library without the entry point
- **WHEN** `LOAD '<dir>/no_entry.sdbx'` is executed
- **THEN** an error with category `io` is returned whose message contains `no_entry.sdbx` and `not a scratchdb extension`

#### Scenario: Extension fails while loading
- **WHEN** `LOAD '<dir>/failing_init.sdbx'` is executed
- **THEN** an error with category `execution` is returned whose message contains `failing_init.sdbx` and `refused on purpose`

#### Scenario: Database unchanged after a failed LOAD
- **WHEN** `LOAD '<dir>/hello.sdbx'`, then `LOAD 'no/such/file.sdbx'` (which fails), then `SELECT hello('x') AS g` are executed
- **THEN** the query returns `Hello, x!`

### Requirement: Function name conflicts
A function an extension registers SHALL NOT have the name (compared
case-insensitively) of a built-in function or of a function another loaded
extension registered. Such a conflict SHALL fail `LOAD` with category
`binding` and a message containing the function's name, and nothing that
extension registered, before or after the conflicting function, SHALL
remain.

#### Scenario: Conflict with a built-in function
- **WHEN** `LOAD '<dir>/clash.sdbx'` is executed
- **THEN** an error with category `binding` is returned whose message contains `upper`; afterwards `SELECT bye('x')` fails with category `binding`, and `SELECT upper('x')` returns `X`

#### Scenario: Conflict with another extension
- **WHEN** `LOAD '<dir>/hello.sdbx'` and then `LOAD '<dir>/hello_copy.sdbx'` are executed
- **THEN** the second `LOAD` fails with category `binding` and a message containing `hello`, and `SELECT hello('x')` still returns `Hello, x!`

### Requirement: Scope and repeated loads
What `LOAD` registers SHALL belong to the database: every session of that
database SHALL see it, and another database in the same process SHALL NOT.
Loading a file that this database has already loaded, under the same or
another spelling of its path, SHALL succeed and change nothing. There SHALL
be no statement that unloads an extension.

#### Scenario: Every session of the database sees the function
- **WHEN** one session of a database executes `LOAD '<dir>/hello.sdbx'` and a second session of the same database executes `SELECT hello('x') AS g`
- **THEN** the second session gets `Hello, x!`

#### Scenario: Another database does not see the function
- **WHEN** one database has loaded `hello.sdbx` and a session of a second database in the same process executes `SELECT hello('x')`
- **THEN** an error with category `binding` is returned

#### Scenario: Loading the same file again
- **WHEN** `LOAD '<dir>/hello.sdbx'` is executed twice, then `LOAD '<dir>/./hello.sdbx'`, then `SELECT hello('x') AS g`
- **THEN** all three `LOAD` statements succeed and the query returns `Hello, x!`

### Requirement: Aggregate functions from extensions
An extension SHALL be able to register aggregate functions in addition to
scalar functions. Such a function SHALL be callable wherever a built-in
aggregate is. That includes `DISTINCT` before its argument (the function
then sees each distinct value once). It follows the rules of the
`query-execution` requirements "Aggregate functions", "GROUP BY", "HAVING"
and "Grouped queries". Followed by `OVER`, it SHALL be a window function
(`query-execution` requirement "Aggregate window functions") over every
frame, also with `DISTINCT`. Over a frame that only grows the host asks for
the function's result after each group of peers and then keeps adding rows
to the same state, so an extension's result callback (`finalize`) SHALL
leave the states it reads unchanged, as PostgreSQL requires of an
aggregate's final function (from documentation). Over sliding frames the
host merges states of parts of the partition, so every extension aggregate
SHALL provide a `combine` callback that merges one state into another and
leaves the merged-in state unchanged; DuckDB requires `combine` of every
aggregate and ClickHouse `merge` (from documentation). Registering an
aggregate without `combine` SHALL fail `LOAD` with category `binding` and
a message containing the function's name and `combine`, and register
nothing, like the other checks of a registration. The result over a frame SHALL be the same as
over a group of the frame's rows. Like a built-in aggregate, it SHALL NOT see rows
whose argument is NULL, unless the extension asks to receive them when it
registers the function. Then it SHALL see every row, and with `DISTINCT`,
NULL once as one of the distinct values. Its name follows "Function name conflicts" and matches
case-insensitively. Its arguments are checked like those of extension
scalar functions (`VARCHAR` only in this version). A result over a group
without rows SHALL be whatever the function returns for a group it has
seen nothing of. An error the function reports SHALL fail the statement
with category `execution`, a message that contains the function's name and
its own message, and no partial result.

The test extension `hello.sdbx` also registers the aggregate
`longest(VARCHAR) -> VARCHAR`. It returns the longest non-NULL string of
the group; among strings of the same length it returns the smallest by
code point. It returns NULL when the group has no non-NULL string, and
reports the error `value must not be empty` for an empty string. It does
not ask for NULL rows. `hello.sdbx` also registers
`null_count(VARCHAR) -> VARCHAR`, which asks for NULL rows and returns the
number of NULL arguments in the group as text (`'0'` for none).

#### Scenario: Aggregate over rows and groups
- **WHEN** after loading `hello.sdbx`, `SELECT longest(x) AS l FROM (VALUES ('a'), ('ccc'), (NULL), ('bb')) AS t(x)` and `SELECT k, LONGEST(s) AS l FROM (VALUES (1, 'ab'), (1, 'b'), (2, 'zz'), (2, 'yy'), (3, NULL)) AS t(k, s) GROUP BY k ORDER BY k` are executed
- **THEN** the first returns `ccc`, and the second the rows `(1, 'ab')`, `(2, 'yy')`, `(3, NULL)` in that order

#### Scenario: No rows, DISTINCT and HAVING
- **WHEN** after loading `hello.sdbx`, `SELECT longest(x) AS l FROM (VALUES ('a')) AS t(x) WHERE x = 'b'`, `SELECT longest(DISTINCT x) AS l FROM (VALUES ('a'), ('a'), ('bb')) AS t(x)` and `SELECT k FROM (VALUES (1, 'a'), (2, 'bbb')) AS t(k, s) GROUP BY k HAVING longest(s) = 'bbb'` are executed
- **THEN** they return `NULL`, `bb` and `2`

#### Scenario: An aggregate that asks for NULL rows
- **WHEN** after loading `hello.sdbx`, `SELECT k, null_count(s) AS n FROM (VALUES (1, 'a'), (1, NULL), (1, NULL), (2, 'b')) AS t(k, s) GROUP BY k ORDER BY k` and `SELECT null_count(DISTINCT s) AS n FROM (VALUES (NULL), (NULL), ('a')) AS t(s)` are executed
- **THEN** the first returns `(1, '2')`, `(2, '0')` in that order, and the second `'1'`

#### Scenario: Long strings across batches
- **WHEN** after loading `hello.sdbx`, `SELECT longest(s) AS l, count(*) AS n FROM 'testdata/many_rows.parquet'` is executed
- **THEN** the row is `('value 1002 with a long tail', 5000)`

#### Scenario: Wrong arguments
- **WHEN** after loading `hello.sdbx`, `SELECT longest(1)` and `SELECT longest('a', 'b')` are executed
- **THEN** the first fails with category `type` and a message containing `longest` and `BIGINT`, the second with category `binding` and a message containing `longest`

#### Scenario: Error reported by an aggregate
- **WHEN** after loading `hello.sdbx`, `SELECT longest(x) FROM (VALUES ('a'), ('')) AS t(x)` is executed
- **THEN** an error with category `execution` is returned, its message contains `longest` and `value must not be empty`, and no rows are returned

#### Scenario: Extension aggregates are grouped queries
- **WHEN** after loading `hello.sdbx`, `SELECT x FROM (VALUES ('a')) AS t(x) WHERE longest(x) = 'a'` and `SELECT longest(x), x FROM (VALUES ('a')) AS t(x)` are executed
- **THEN** the first fails with category `binding` and a message containing `WHERE`, the second with category `binding` and a message containing `x` and `GROUP BY`

#### Scenario: Extension aggregates as window functions
- **WHEN** after loading `hello.sdbx`, `SELECT k, s, longest(s) OVER (PARTITION BY k ORDER BY s) AS r, longest(s) OVER (PARTITION BY k) AS w FROM (VALUES (1, 'a'), (1, 'ccc'), (1, 'bb'), (2, NULL)) AS t(k, s) ORDER BY k, s`, `SELECT null_count(DISTINCT s) OVER () AS n FROM (VALUES (NULL), (NULL), ('a')) AS t(s)` and `SELECT longest(x) OVER (ORDER BY x) FROM (VALUES ('a'), ('')) AS t(x)` are executed
- **THEN** the first returns `(1, 'a', 'a', 'ccc')`, `(1, 'bb', 'bb', 'ccc')`, `(1, 'ccc', 'ccc', 'ccc')`, `(2, NULL, NULL, NULL)` in that order; the second three rows `('1')`; the third fails with category `execution` and a message containing `longest` and `value must not be empty`

#### Scenario: Extension scalar functions are not window functions
- **WHEN** after loading `hello.sdbx`, `SELECT hello('a') OVER ()` is executed
- **THEN** an error with category `binding` is returned whose message contains `hello` and `OVER`

#### Scenario: Extension aggregates over sliding frames
- **WHEN** after loading `hello.sdbx`, `SELECT i, longest(s) OVER (ORDER BY i ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING) AS a, null_count(s) OVER (ORDER BY i ROWS BETWEEN CURRENT ROW AND 1 FOLLOWING) AS b, longest(DISTINCT s) OVER (ORDER BY i ROWS 1 PRECEDING EXCLUDE CURRENT ROW) AS c FROM (VALUES (1, 'a'), (2, 'ccc'), (3, NULL), (4, 'bb'), (5, 'd')) AS t(i, s) ORDER BY i` is executed
- **THEN** the rows are `(1, 'ccc', '0', NULL)`, `(2, 'ccc', '1', 'a')`, `(3, 'ccc', '1', 'ccc')`, `(4, 'bb', '0', NULL)`, `(5, 'bb', '0', 'bb')` in that order

#### Scenario: Extension aggregates over sliding frames across batches
- **WHEN** after loading `hello.sdbx`, `SELECT count(DISTINCT v) AS d, count(v) AS c FROM (SELECT longest(s) OVER (ORDER BY n ROWS BETWEEN 100 PRECEDING AND 100 FOLLOWING) AS v FROM 'testdata/many_rows.parquet') AS t` and `SELECT count(*) FROM (SELECT longest(s) OVER (ORDER BY n ROWS BETWEEN 100 PRECEDING AND 100 FOLLOWING) AS v FROM 'testdata/many_rows.parquet') AS t WHERE v = 'value 1002 with a long tail'` are executed
- **THEN** they return `(1315, 5000)` and `(201)`

#### Scenario: An aggregate without combine
- **WHEN** an extension whose init registers the scalar function `nc_hello` and then the aggregate `nc_agg` without `combine` is loaded
- **THEN** `LOAD` fails with category `binding` and a message containing `nc_agg` and `combine`, and afterwards `nc_hello` is not registered

