# extensions Specification

## Purpose
Extensions add functions to scratchdb from shared libraries, so the core
binary stays small while domains, external systems and heavy third-party
code can still be reached. This capability covers loading an extension file
with `LOAD '<path>'`, the build-id lock that refuses an extension built for
another scratchdb build, the scope of what is loaded (the database) and
repeated loads, how load failures are reported, and calling the scalar
functions an extension registers. Loading by name, the extension settings
and `scratchdb_extensions()` come later (roadmap step Z5b).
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

