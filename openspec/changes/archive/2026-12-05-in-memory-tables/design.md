## Context

This is step 8.1 of `ROADMAP.md`: tables held in memory, the first state
that outlives a statement. The code it builds on:

- **Statements.** `sql.parser.parse` returns an `ast.Statement`: `query`,
  `load`, `set`, `show`, `reset`. `session.runStatement` runs `LOAD`, `SET`,
  `SHOW` and `RESET` without the binder and binds and runs a query with
  `plan.binder.bind` and `exec.pipeline.run` into a `ResultSink`, which
  copies every batch into the `Result`'s arena.
- **Table references.** `ast.TableRef.kind.table` is a name; the binder
  looks it up among CTEs only (`findCte`) and otherwise fails with
  `table "x" does not exist`.
- **Data.** `exec/vector.zig`: a `Vector` holds up to `batch_size` (2,048)
  rows of one column (validity bitmap, values, 16-byte string views whose
  long strings point into the vector's allocator, list views over a child
  vector); `Vector.set(a, row, value)` copies strings and lists into `a`.
  A `Batch` is a length and a slice of vectors. Materialized CTEs
  (`subquery.Runner.cteRows`) already keep copied batches for a statement.
- **Hashing.** `exec/hash.zig`'s `GroupTable` keeps distinct key tuples
  (own chunks, `heads`/`next` chains, `findOrInsert`, `find`) with the
  equality `GROUP BY` uses; distinct, aggregation, joins and set operations
  share it.
- **Memory.** `Database.accounting` counts what the database allocates;
  statements allocate from an arena over it, freed at the statement's end.

Decisions taken before this change (`ROADMAP.md`, "Decided", 2026-12-05):
the in-memory table layout (immutable segments in the executor's layout,
published by swapping a segment list, copy-on-write of a partly filled
last segment); table name case (case-insensitive, spelling kept); `DEFAULT`
expressions (any expression without column references, subqueries,
aggregates or window calls; checked at `CREATE TABLE`, evaluated per
`INSERT`); an all-`NULL` column in `CREATE TABLE AS` becomes `VARCHAR`; list
columns in tables (copied, not declarable until step 11); step 8 split into
8.1–8.3, with the multi-session scenarios in 8.3; the SQLite sqllogictest
corpus opens with 8.1.

Decided while proposing (2026-12-05): **assignment conversions** on insert
(D6).

## Goals / Non-Goals

**Goals:**
- The `table-storage` capability of `openspec/reference/` without the
  scenarios that need several sessions ("Concurrent inserts lose nothing",
  "Insert during a scan": step 8.3) or `DESCRIBE` (step 12).
- A storage layout that steps 8.3 (MVCC), 10.2 (checkpoints), 13 (morsels)
  and 14 (memory limit) extend instead of replace.
- The SQLite sqllogictest corpus as a conformance suite.

**Non-Goals:**
- Schemas, views, qualified names (8.2); transactions and concurrent
  sessions (8.3); `UPDATE`/`DELETE`/`MERGE`, `ON CONFLICT`, `RETURNING`
  (10.3); persistence (10.2); `DESCRIBE`, `information_schema` (12); a
  memory limit for table data (14).
- `CHECK`, `FOREIGN KEY`, `CREATE INDEX`, temporary tables, `ALTER TABLE`,
  `CREATE TABLE t (cols) AS`, `DROP TABLE a, b`: no step yet; they are
  `syntax` errors (the corpus counts what they cost).
- Using the key index for lookups in queries (it only enforces keys).

## Decisions

### D1. Statements and their results

`ast.Statement` gains `create_table`, `insert` and `drop_table`:

- `ast.CreateTable`: name, `or_replace`, `if_not_exists`, then either
  `columns` (`ast.ColumnDef`: name, `ast.TypeName`, `not_null`, `default:
  ?*const ast.Expr` with the default's span, `primary_key`, `unique`) and
  `keys` (`ast.TableKey`: `primary` or `unique`, column names), or `query`.
- `ast.Insert`: table name, `columns: []const ast.Name` (empty: all),
  and a `source`: `values` (rows whose items are an expression or
  `default`), `query`, or `default_values`.
- `ast.DropTable`: name, `if_exists`.

`CREATE`, `INSERT`, `DROP`, `TABLE`, `INTO`, `KEY`, `PRIMARY`, `UNIQUE`,
`REPLACE` stay non-reserved: they are read only where a statement or a
column definition starts. `CREATE TABLE t ()` fails in the parser
("a table needs at least one column"). `CHECK`, `REFERENCES`, `FOREIGN`,
`CONSTRAINT`, `COLLATE` and `GENERATED` after a column's type fail with
"<word> constraints are not supported", category `syntax`. A type name
followed by `[` fails as "list columns cannot be declared yet" (`syntax`,
hint: `CREATE TABLE ... AS` copies list columns).

The `DEFAULT` expression ends before `NOT NULL` and the other constraints:
outside parentheses it takes no `NOT`, `IS`, `LIKE`, `IN`, `BETWEEN`, `AND`
or `OR` (PostgreSQL's `b_expr` does the same; DuckDB parses `DEFAULT 1 NOT
NULL` too). Implementation: one binding power cannot express this, since
comparisons bind below `LIKE`/`IN`/`BETWEEN` in our parser (as in
PostgreSQL), so `Parser.defaultExpr` parses operands above `BETWEEN`'s
power and joins them with comparison operators itself.

Results: `CREATE TABLE` (with columns) and `DROP TABLE` return no columns
and no rows, like `LOAD` and `SET`; `INSERT` and `CREATE TABLE AS` return
one row of one `BIGINT` column `count`. PostgreSQL reports `INSERT 0 3` as
a command tag and DuckDB returns a `Count` column (tested); the reference
spec names it `count`.

### D2. Catalog and table versions (`src/exec/table.zig`)

The data structures live in `exec`, because segments are vectors; `plan`
sees tables only through a small interface (D4). New file
`src/exec/table.zig` (no new directory):

```
Catalog            (in Database)
  tables: name (case-folded) -> *Table
Table
  name, columns: []Column{ name, type, not_null }   (spelling kept)
  defaults: []?Default{ text }                        (SQL text, D5)
  keys: []Key{ primary: bool, columns: []u16, index: KeyIndex }
  current: *Version
Version            (immutable once published; reference counted)
  segments: []*Segment, rows: u64
Segment            (immutable; reference counted)
  arena (over the database allocator), len: u32, columns: []Vector
```

- **Segments** hold up to `batch_size` rows, one `Vector` per column,
  with every string and list copied into the segment's own arena (`set`
  into a vector initialized from that arena). A scan pushes a segment as a
  `Batch` without copying (D3).
- **Publishing.** An insert builds new segments privately. When the
  statement has succeeded, the session makes a new `Version` whose segment
  list is the old one's (each segment's count +1) plus the new segments,
  and swaps it into `Table.current`; the old version's count drops by one.
  A partly filled last segment is not appended to in place: the insert
  starts its first new segment with a copy of that segment's rows and the
  new version lists the copy instead (copy-on-write, at most `batch_size -
  1` rows copied per insert).
- **Snapshots.** Binding a table reference takes `Table.current` and
  increments its count; the bound source holds that `Version`, and the
  statement releases it when it ends (`bound.Plan.versions`, released by
  the session after execution, also after errors). So a statement reads
  each table as of its binding, which is the statement's start, and `INSERT
  INTO t SELECT * FROM t` reads the old version while the new one is built.
- **Dropping and replacing** remove the `Table` from the catalog and drop
  its reference to `current`; a version frees its segments' counts when its
  own count reaches zero, a segment its arena when its count does. Nothing
  outlives the statements that use it.
- **Memory.** Segments, versions, tables and key indexes allocate through
  the database's accounting allocator, so `bytesUsed` includes table data
  (step 14 limits it). An empty table owns no segment.
- **Threads.** Statements of one database run one at a time in step 8.1
  (the CLI and the SLT runner are single-threaded), so counts are plain
  integers and the catalog has no lock. Step 8.3 brings concurrent sessions
  (atomic counts, a catalog lock, MVCC on versions) and step 13 parallel
  scans over segments (a segment is a morsel).

Compared: DuckDB keeps row groups of 122,880 rows of compressed column
segments with MVCC per row group (from documentation); ClickHouse's
`Memory` engine is a list of inserted blocks; HyPer/Umbra use columnar
chunks of 2^16 rows (from papers). Rejected: segments of one row group
size larger than a batch (a scan would slice them; nothing gains before
step 13 measures morsel sizes); appending in place to the last segment
(a running scan of the old version would see rows change).

### D3. Scanning a table

`bound.Source` gains `.table: *const exec_table.Version` behind an opaque
handle (`plan` holds `*anyopaque` plus the column types; `exec` casts it
back). `pipeline.runQuery` pushes each segment as a `Batch` whose columns
are the segment's vectors; the scan honours `stop` between segments.
Operators already treat incoming batches as read-only (filters use
selection vectors, projections write new vectors), so sharing the segment's
vectors needs no copy; a test pins this (a filter and a projection over a
table, then the table read again). Sinks that keep rows copy them as they
do for Parquet strings. The scan pushes all columns of the segment; unused
ones cost nothing since they are not copied.

### D4. Binding table references and statements

`binder.Env` gains `tables: ?*const TableLookup`, a context pointer and a
function `find(name) ?TableInfo`: name as created, column names and types,
not-null flags, key columns, defaults' text, and the opaque `Version`
handle (already referenced). `tableRef` looks a name up as a CTE first
(innermost first, unchanged), then as a table, then fails. The
case-insensitive lookup folds ASCII case, as column names do
(`std.ascii.eqlIgnoreCase`; corrected while applying: column names fold
ASCII only, not Unicode simple case as first written here).

New binder entry points, each returning a plan the session runs:

- `bindCreateTable(ast.CreateTable) -> TableDef`: resolves type names
  through the type registry (unknown: `binding` with the name; list type:
  refused in the parser), checks column names (case-insensitively unique),
  keys (known columns, one primary key; a `PRIMARY KEY` implies `NOT
  NULL`), and binds each default (D5). With `query`, it binds the query and
  derives the columns: names as the result's, a `NULL`-typed column
  converted to `VARCHAR` by a cast projection, two names equal
  case-insensitively a `binding` error; then the insert plan below.
- `bindInsert(ast.Insert) -> bound.Insert`: the target table, and a
  `bound.Query` whose projections are exactly the table's columns in
  order, each of its column type: the listed values (converted, D6), a
  bound default (D5), or a `NULL` constant. `VALUES` rows are bound row by
  row against the target types (each value converted on its own, so
  `VALUES (1), ('a')` into a `VARCHAR` column works), forming a `.values`
  source; `DEFAULT` in a row becomes the column's default there; `DEFAULT
  VALUES` is one such row. A query is bound as usual and wrapped in a level
  whose projections convert its columns.
- `DROP TABLE` needs no binder: the session looks the name up.

Errors: an unknown table (`table "x" does not exist`), an unknown or
repeated column in the column list (`column "c" ...`), and a count
mismatch (`table "t" has 2 columns but 3 values were supplied`, or `... the
column list names 1 column but 2 values were supplied`; DuckDB's wording,
tested) are `binding` errors.

### D5. Defaults

A default is kept as its SQL text (the span of the expression in the
`CREATE TABLE` statement, copied into the table's memory) and parsed and
bound again by every `INSERT` that uses it, with the insert's `Env`. That
makes "evaluated per insert" hold by construction: `now()` folds to the
inserting statement's start, `current_setting` to the setting then, and a
volatile function (once one exists) runs per row like any projection. At
`CREATE TABLE` the default is bound once to check it: column references
(the binder has no scope for it: `column "a" does not exist`, with the hint
that defaults cannot reference columns), subqueries, aggregates and window
calls are `binding` errors (the binder's `agg`/`win` flags and a
`no_subqueries` flag set for this context), and its type must convert to
the column's type (D6), else `type` naming the column. A constant default
that fails to convert at `CREATE TABLE` (`DEFAULT 'abc'` for an `INTEGER`)
fails then, since conversion folds it.

Implementation: spans must point into the text the binder holds (column
names and messages quote it), but a default's text is not part of the
inserting statement. `Binder.insertDefaults` therefore parses a source of
as many spaces as the statement is long, then ` SELECT `, then the
default's text, and binds it with that combined text as `Binder.text`:
the statement's own spans still point at the same bytes, and the
default's spans point at its copy.

Rejected: storing a bound expression (it would hold the statement arena's
memory and a `now()` folded at `CREATE TABLE`); DuckDB's binding per insert
is the same approach (from documentation).

### D6. Assignment conversions (decided 2026-12-05)

A new binder function `assignConversion(expr, target, column_name)`:

| From | To | Allowed |
|---|---|---|
| same type, `NULL` | any | yes |
| numeric (`TINYINT` … `DOUBLE`, `DECIMAL`) | numeric | yes, as `CAST` (rounding, range errors) |
| any type | `VARCHAR` | yes, the value's text as `CAST` |
| `DATE` | `TIMESTAMP`, `TIMESTAMPTZ` | yes |
| `TIMESTAMP` | `TIMESTAMPTZ` and back | yes, in the session's zone |
| `TIMESTAMP`, `TIMESTAMPTZ` | `DATE`, `TIME` | yes |
| quoted literal | any | yes, as "Literals adapt to their context" |
| anything else | | `type`: `cannot assign VARCHAR to column "n" of type INTEGER`, hint `CAST(... AS INTEGER)` |

Each allowed conversion becomes the same explicit `cast` node `CAST`
produces, so constants fold (`INSERT ... VALUES (300)` into `TINYINT` fails
at bind time with `type`, as `CAST(300 AS TINYINT)` does) and run-time
values fail as `CAST` fails at run time: with `type` for a value the
target cannot hold (corrected while applying; first written here as
`execution`, but a run-time `CAST` already reports `type`, and both must
agree). Added types (`SqlType.added`) and list types
convert only from themselves and `NULL`.

The owner's choice, put as one question: PostgreSQL's assignment casts
(from documentation: numeric to numeric in either direction, I/O
conversion to string types, `timestamp` to `date`/`time`; `text`
expressions into `integer` fail with "column is of type integer but
expression is of type text") over DuckDB 2.0.1 (tested: any cast `CAST`
allows happens implicitly, `INSERT INTO t(i) SELECT '5'::VARCHAR` gives 5,
`SELECT 1` into `BOOLEAN` gives `true`) and over the lossless-only rule
scratchdb's `UNION` and recursive CTEs use (`INSERT ... SELECT int_col`
into a `TINYINT` column would fail). SQLite stores any value.

### D7. Inserting: the insert sink (`src/exec/insert.zig`)

`exec.insert.run(gpa, env, plan, table, d) -> Built` runs the insert's
query with `pipeline.run` into an `InsertSink`:

1. **Copy.** Each pushed batch is appended to the private segments (rows
   copied with `set(get)`, the selection applied), filling each segment to
   `batch_size` rows, the first one started with the copy of the table's
   partly filled last segment (D2).
2. **NOT NULL.** For each not-null column, the batch's validity is checked
   (a word at a time); the first NULL fails with `constraint`: `NULL value
   in column "id" of table "t" violates NOT NULL`.
3. **Keys.** For each key, rows without a NULL key column are looked up in
   the key's index with `findOrInsert` (D8); a hit fails with
   `constraint`: `duplicate key (a, b) = (1, 2) violates the UNIQUE
   constraint of table "t"` (`PRIMARY KEY` likewise), the values as value
   text. Rows of the same insert collide in the same index, so duplicates
   within one statement are found the same way.
4. **End.** `Built` holds the new segments and the row count; the session
   publishes them (D2) and returns the count. On any error (constraint,
   conversion, evaluation, out of memory) the private segments are freed
   and every index is rolled back (D8), so nothing becomes visible.

`CREATE TABLE AS` creates the `Table` privately, runs the same sink, and
adds the table to the catalog only after success (`OR REPLACE`: replaces
the old entry then; `IF NOT EXISTS` on an existing name: nothing runs and
`count` is `0`). `CREATE TABLE` with columns adds an empty table.

Cost: one copy of every inserted value (into its segment), plus per key a
hash lookup per row. `INSERT` of n rows into a table of m rows is O(n)
apart from at most one segment's copy-on-write; key checks do not depend
on m.

### D8. The key index

Each `PRIMARY KEY` and `UNIQUE` key has a `GroupTable` over its columns'
types, holding the key of every stored row without a NULL key column; it
lives with the `Table` (not the version: only one statement writes at a
time in step 8.1). An insert inserts its keys straight into it and records
the group count before it started; on failure, `GroupTable.truncate(n)`
removes the groups added since, newest first. `GroupTable` probes
linearly, so each removal is a backward-shift deletion (the entries after
it in its cluster move back to keep every key findable; O(1) expected per
group). Chunks after the last kept group's chunk are taken off the
list, but their bytes, like the removed keys' bytes in kept chunks, stay
in the index's storage arena until the index is freed (an arena cannot
free single allocations). Repeated failing inserts therefore grow the
index's memory, bounded by what those statements inserted. On success the new
groups simply stay. A primary-key index needs no NULL handling (the not-null
check runs first); a `UNIQUE` key skips rows with a NULL in any key column,
so NULLs never conflict.

Equality is `GroupTable`'s, i.e. `GROUP BY`'s: strings by bytes, `1.5 =
1.50` for decimals, `NaN` equal to `NaN`, `-0.0` equal to `0.0`.

`DROP TABLE`, `OR REPLACE` free the indexes with the table. Step 8.3 must
revisit this: with concurrent transactions an index entry needs a version
(or the check moves to commit), which is why the index sits behind
`Table` and not inside the hash table code.

Rejected: checking keys by scanning existing rows (O(m) per insert); a
sorted index (no range queries yet to justify it).

### D9. Session dispatch

`runStatement` dispatches the new statements before the query path:
`create_table` → bind, then create or run the insert and publish;
`insert` → bind, run, publish, result `count`; `drop_table` → catalog
removal. The catalog lives in `Database` (`db.tables: exec.table.Catalog`),
freed in `Database.deinit`. Each statement keeps the versions it bound in a
list released in a `defer`, so failures release them too.

### D10. SQL logic tests and labels

`tables` joins `SessionEngine.supported`. Records labelled `tables` that
also need step 8.2 get a new label, `schemas` (`CREATE SCHEMA`, qualified
names) or `views` (`CREATE VIEW`, `DROP VIEW`), both added to
`known_labels` with step 8.2; records that only set up such scenarios get
the same label, so no scenario runs half. In
`query-execution/transaction_statements.slt` the scenario "ROLLBACK undoes
nothing" is gated by `transactions` as a whole (it contradicts the decided
transactions and is rewritten in step 8.3). `memory-management/*.slt`
records that set up tables for `memory_limit` scenarios get that label too.
The two `DESCRIBE`/`information_schema` records stay `introspection`.

### D11. The SQLite sqllogictest corpus

**Source.** The corpus (public domain, `test/select1.test` …
`select5.test`, `test/evidence/`, `test/index/`, `test/random/`, about
600 files) is fetched by `scripts/conformance.py` as a tarball of a pinned
commit of the GitHub mirror `gregrahn/sqllogictest`
(`https://codeload.github.com/gregrahn/sqllogictest/tar.gz/<commit>`),
checked against a pinned SHA-256, and unpacked under
`zig-out/conformance/sqlite/`. sqlite.org's Fossil serves its tarballs to
browsers only (tested: `curl` gets an HTML page), so the mirror is used;
DuckDB vendors the same files into its repository (from documentation).

**Runner.** `scratchdb-slt` gains `--dialect sqlite`, which runs a file as
SQLite's runner does, without changing our own `.slt` dialect:

- `onlyif <engine>`/`skipif <engine>` name engines (`sqlite`, `mysql`,
  `mssql`, `oracle`, `postgresql`); our engine name is `scratchdb`, so
  `onlyif X` skips the record and `skipif X` runs it, and unknown names are
  no error. `halt` and `hash-threshold n` apply.
- Results are compared value by value, one value per line in row order
  (after `rowsort`/`valuesort` as defined by sqllogictest), each formatted
  by its column's type letter as SQLite's reference driver does: `I` the
  value as an integer (decimals and floats truncated toward zero, as
  SQLite's integer conversion), `R` as `%.3f`, `T` the value text; `NULL`
  as `NULL`, an empty string as `(empty)`, characters outside printable
  ASCII as `@`. The type letters' own check (`I` must be an integer column)
  is off in this dialect. Truncation makes `7 / 2` (`DECIMAL` 3.5 in
  scratchdb, `3` in SQLite) pass in `I` columns, as SQLite's integer
  division does; a wrong result that truncates to the right integer would
  pass too, which the suite accepts as its blind spot.
- An expected result `N values hashing to <md5>` (or more values than the
  hash threshold) is compared by count and the MD5 of the values, each
  followed by a newline (`std.crypto.hash.Md5`; no dependency).
- A `label-x` after the sort mode is accepted and ignored.
- A failing `statement ok` (e.g. `CREATE INDEX`) counts as a failure and the
  file continues, as SQLite's runner does.
- At the end it prints its usual summary line; `--dialect sqlite` changes
  nothing else.

**Suite.** `SUITES["sqlite"]` runs `scratchdb-slt --dialect sqlite` once
per file (from the ReleaseSafe build that `zig build conformance` makes;
the step builds and passes `scratchdb-slt` too, `--slt <binary>`), with
the per-case timeout, and yields one outcome per file with its count of
failed records. A file fails often for one missing feature (`CREATE INDEX`
in most of `test/index/`, integer `/` in a `T` column), so per-file
pass/fail would hide progress; the known-failures file therefore lists
`<file> <count>` (e.g. `index/between/1/slt_good_0.test 12  # CREATE
INDEX`): a file with more failures than listed fails the run, fewer fails
it too with "IMPROVED: lower the count to n", so the counts only shrink, as
the `tpch` lists do. `--file <substring>` (repeatable) restricts the run.
The `Outcome` gains `failures: int`; `tpch` leaves it 0.

**Time and CI.** The full corpus has about 5.9 million records. The apply
step measures the run on a Mac and on CI and records it here; if the
nightly job would grow by more than 30 minutes, the nightly run is
restricted with `--file` and the choice is put to the owner.

Measured while applying (Apple Silicon Mac, ReleaseSafe, one file at a
time as the suite runs them): 622 files in 703 s, of which 600 s are
`select5.test` reaching the per-case timeout and the rest about 100 s for
the other 621 files (16 s when run 8 at a time by hand). `select5.test`
joins up to 64 tables written in random order in `FROM`; without join
reordering the comma joins become cross products, so it is listed as a
whole (no count) until a join-order step. The nightly job grows by about
12 minutes plus the one-time download of the 116 MB tarball, under the
30-minute limit, so it runs the whole corpus. CI's time is measured by
the first nightly run after this change.

Result of the first run: 6 files pass, 616 fail; in the 621 files that
finish, 5,695,125 records pass and 243,153 fail (counts per file in
`tests/conformance/sqlite/known-failures.txt`).
Every failure falls into a group that is a missing feature or a dialect
difference: `CREATE INDEX`, views, `DELETE`, `UPDATE`, `INSERT OR
REPLACE`, triggers; integer `/` (SQLite truncates, D11's truncation of
`I` columns covers only the final value, not intermediate results) and
division by zero (NULL in SQLite); unary `+` on text; SQLite's lenient
`GROUP BY`; `IN ()`; `IN` across types. No failure was a bug in what this
change built (task 5.4): every result difference outside files with
unsupported statements has a `/` in its query. Two runner fixes came out
of it: a `#` comment after a condition (`skipif mssql  # this is
allowed`), and the summary's failure count parsed per file.

Compared: DuckDB runs the corpus in its test suite with its own runner and
skips files it cannot pass (from documentation); DataFusion and RisingWave
run it through `sqllogictest-rs` (from documentation).

### D12. Docs

`ARCHITECTURE.md`: tables in the module table, a "Tables" section (catalog,
versions, segments, insert sink, key index), the statement kinds in "How a
statement runs", and "Where the planned parts attach" for 8.2, 8.3, 10.2
and 13. `AGENTS.md`: engine notes for the new statements, the label list
(`tables` supported; `schemas`, `views` for 8.2), the `sqlite` suite under
"Conformance suites". `README.md`: tables in the usage section.
`openspec/specs/query-execution/spec.md`'s Purpose loses "but no stored
tables yet" when archiving.

## Risks / Trade-offs

- **Shared segment vectors in pipelines.** An operator that writes into an
  incoming batch would corrupt a table. Mitigation: D3's test, and a
  debug-build check is not planned (no operator does it today).
- **Key index outside versions.** Correct only while one statement writes
  at a time; step 8.3 must redesign it (D8). Recorded there.
- **Copy-on-write of the last segment.** Many one-row inserts copy up to
  2,047 rows each (O(batch) per insert); the SQLite corpus inserts row by
  row (thousands of one-row `INSERT`s per file). Acceptable at these sizes
  (a segment copy is microseconds); step 10.2's write-ahead log changes the
  write path anyway.
- **Corpus blind spot.** `I` truncation (D11) can hide wrong fractional
  results in integer-typed corpus columns; our own `.slt` files stay strict.
- **Corpus runtime.** About 12 minutes on a Mac, 10 of them `select5.test`'s timeout (D11).
