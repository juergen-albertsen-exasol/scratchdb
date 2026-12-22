## ADDED Requirements

### Requirement: Explaining statements
`EXPLAIN <statement>` SHALL return how the statement would run, without
running it: one `VARCHAR` column `plan`, one row per line of the plan (see
"Plan rows"). It SHALL accept a query (also one in parentheses and one
starting with `WITH`), `INSERT` (also with `ON CONFLICT` and `OR
REPLACE`/`OR IGNORE`), `UPDATE`, `DELETE`, `MERGE`, `CREATE TABLE ... AS`
and `COPY ... TO` (see "Explaining writes"). The statement SHALL be bound
as if it ran, so its `binding`, `type` and `permission` errors are
`EXPLAIN`'s, and Parquet files it reads have their footers read; nothing
SHALL be written, no file created and no row computed. `EXPLAIN` of any
other statement (`SET`, `SHOW`, `CREATE TABLE` without `AS`, `DROP`,
`ALTER TABLE`, `BEGIN`, `EXPLAIN` itself, ...) SHALL fail with category
`binding` and a message containing `EXPLAIN` and naming the statements it
shows. `EXPLAIN` with nothing after it SHALL fail with category `syntax`.
Every scenario of this and the following requirements runs with the
session's `threads` set to 1 unless it says otherwise.

#### Scenario: A query's plan
- **WHEN** `CREATE TABLE t (g INTEGER, x INTEGER)` and `INSERT INTO t VALUES (1, 10), (1, 20), (2, 5), (3, -1)` are executed, then `EXPLAIN SELECT g, sum(x) AS s FROM t WHERE x > 0 GROUP BY g ORDER BY s DESC LIMIT 2`
- **THEN** the result has the one column `plan` and the rows `limit  limit: 2`, `  sort  keys: s DESC; top: 2`, `    aggregate  keys: g; aggregates: sum(x); where: x > 0`, `      table scan  table: public.t; columns: g, x`

#### Scenario: Nothing runs
- **WHEN** `EXPLAIN SELECT 1 / 0` is executed
- **THEN** it succeeds with the rows `project  columns: 1 / 0` and `  one row`

#### Scenario: Errors of the statement are EXPLAIN's
- **WHEN** `EXPLAIN SELECT * FROM missing_table` is executed
- **THEN** it fails with category `binding` and a message containing `missing_table`

#### Scenario: Statements without a plan
- **WHEN** `EXPLAIN SET threads = 2`, `EXPLAIN CREATE TABLE u (a INTEGER)`, `EXPLAIN DROP TABLE t` and `EXPLAIN EXPLAIN SELECT 1` are executed
- **THEN** each fails with category `binding` and a message containing `EXPLAIN`, and `SHOW threads` still returns `('threads', '1')`

#### Scenario: Nothing to explain
- **WHEN** `EXPLAIN` is executed
- **THEN** it fails with category `syntax`

#### Scenario: Privileges of the statement
- **WHEN** an admin creates the user `alice` and the table `t`, and `alice`, who has no privilege on `t`, executes `EXPLAIN SELECT * FROM t`
- **THEN** it fails with category `permission`

### Requirement: Plan rows
Each row of a plan SHALL be one operator: two spaces of indentation per
level of the tree, the operator's name, and, if it has details, two
spaces and its details separated by `; `, each `key: value` or a single
word. An operator's inputs SHALL follow it one level deeper; a join's
left input first, then its right input (the one its hash table is built
from). Expressions SHALL appear as the statement wrote them (for a view,
as the view's text wrote them); a column of a derived table, view or
`*` as its name. An expression the statement did not write (one the
engine adds for `MERGE`, an upsert or a correlated subquery) SHALL appear
as `(generated)`, a column of it as its name or as `#<n>`, a constant as
its value. Operators of a query level, from the top:

- `limit` (`limit: n`, `offset: n`, as written);
- `sort` (`keys:` the sort keys by output name, each with `DESC` when
  descending and `NULLS FIRST` when NULLs come first, NULLs sorting last
  in both directions by default; `top: n` when only the first `n` rows are kept for a
  `LIMIT`); `distinct on` (`keys:`) after the sort when the level has
  both;
- `distinct`, or `distinct on` (`keys:`) when the level has no `ORDER BY`;
- for a level with `unnest` in its select list, `project` (`columns:`),
  then `unnest`;
- for a level with window functions, `project` or `filter` with
  `qualify:` (the `QUALIFY` condition), then `window` (`calls:` the window
  function calls);
- `project` (`where:`, `having:` or `qualify:` when it filters, and
  `columns:` its expressions), or `filter` (the condition) when it only
  filters; no row when it does neither (its columns are its input's, in
  order), as for the inputs of a window;
- `aggregate` (`keys:`, `aggregates:`, `sets: n` for `GROUPING SETS`,
  `ROLLUP` and `CUBE`, `where:` the `WHERE` condition it applies);
- the level's source.

Sources: `parquet scan` (`file:` the path, or `files:` their number;
`row groups: k of n`, the row groups left after pruning by statistics and
partition values out of all; `columns:` those read), `table scan`
(`table:` the schema-qualified name, or catalog-qualified outside the main
catalog; `columns:` those read), `values` (`rows: n`), `one row` (a
`SELECT` without `FROM`), `hash join` and `nested loop join` (the join
type `inner`, `left`, `right`, `full`, `cross`, `semi`... as written,
`lateral` for a LATERAL input; `keys:` the equal pairs, `condition:` the
rest of the join condition), `union all`, `intersect`, `intersect all`,
`except`, `except all` (a `UNION` is a `distinct` above a `union all`),
`recursive union` (`name:`, `all` for `UNION ALL`; the starting part, then
the recursive part), `working table` (the rows the last run of a
recursive CTE added), `cte` (`name:`, `materialized` when its rows are
kept for several references; its query one level deeper, shown at its
first reference only, later ones adding `shown above`), `domain` (the
distinct outer values a correlated subquery or LATERAL input runs for),
and the table functions `generate_series`, `range` and `unnest`
(`ordinality` with `WITH ORDINALITY`). A derived table or view adds no row
of its own; its levels' operators follow.

A Parquet or table scan that would run on several threads SHALL show
`threads: n` (at most the session's `threads` and the morsels) and
`morsels: m`. Subqueries in expressions SHALL follow the statement's tree,
each as a row `subquery` (`scalar`, `exists`, `in`, `not in` or the
comparison such as `> all`; `correlated` when it uses outer values; then
`sql:` its text) and its plan one level deeper.

#### Scenario: Joins and filters
- **WHEN** `CREATE TABLE a (id INTEGER, v VARCHAR)` and `CREATE TABLE b (id INTEGER, w VARCHAR)` are executed, then `EXPLAIN SELECT a.v, b.w FROM a JOIN b ON a.id = b.id AND a.v < b.w WHERE b.id > 1`
- **THEN** the rows are `project  columns: v, w`, `  hash join  inner; keys: a.id = b.id; condition: a.v < b.w`, `    table scan  table: public.a; columns: id, v`, `    filter  b.id > 1`, `      table scan  table: public.b; columns: id, w`

#### Scenario: Parquet pruning
- **WHEN** `EXPLAIN SELECT n FROM 'testdata/pruning.parquet' WHERE n < 500` is executed
- **THEN** the rows are `project  where: n < 500; columns: n` and `  parquet scan  file: testdata/pruning.parquet; row groups: 1 of 2; columns: n`

#### Scenario: Several threads
- **WHEN** `SET threads = 4` and then `EXPLAIN SELECT n, s FROM 'testdata/many_rows.parquet'` are executed
- **THEN** the rows are `project  columns: n, s` and `  parquet scan  file: testdata/many_rows.parquet; row groups: 2 of 2; columns: n, s; threads: 2; morsels: 2`

#### Scenario: Set operations and CTEs
- **WHEN** `EXPLAIN WITH c AS MATERIALIZED (SELECT 1 AS x) SELECT x FROM c UNION SELECT x FROM c` is executed
- **THEN** the rows are `distinct`, `  union all`, `    cte  name: c; materialized`, `      project  columns: 1`, `        one row`, `    cte  name: c; materialized; shown above`

#### Scenario: Subqueries
- **WHEN** `CREATE TABLE t (x INTEGER)` is executed, then `EXPLAIN SELECT x FROM t WHERE x > (SELECT avg(x) FROM t)`
- **THEN** the rows are `filter  x > (SELECT avg(x) FROM t)`, `  table scan  table: public.t; columns: x`, `subquery  scalar; sql: (SELECT avg(x) FROM t)`, `  aggregate  aggregates: avg(x)`, `    table scan  table: public.t; columns: x`

#### Scenario: Window functions
- **WHEN** `CREATE TABLE t (g INTEGER, x INTEGER)` is executed, then `EXPLAIN SELECT g, rank() OVER (PARTITION BY g ORDER BY x) AS r FROM t QUALIFY r = 1`
- **THEN** the rows are `project  qualify: r = 1; columns: g, r`, `  window  calls: rank() OVER (PARTITION BY g ORDER BY x)`, `    table scan  table: public.t; columns: g, x`

### Requirement: Explaining writes
`EXPLAIN` of a write SHALL start with a row naming it and its target, the
plan of the rows it writes one level deeper: `insert` (`table:`; the word `on
conflict do nothing` with `ON CONFLICT DO NOTHING` or `OR IGNORE`),
`upsert` (`table:`; for `ON CONFLICT DO UPDATE` and `OR REPLACE`),
`update`, `delete` and `merge` (`table:`), `create table` (`table:` as
written), `copy` (`file:` the path as written, `format:` `csv`, `json` or
`parquet`). A plan of `UPDATE`, `DELETE`, `MERGE` and `ON CONFLICT DO
UPDATE` SHALL read its target's `table scan` with the detail `positions`.
Plain `EXPLAIN` of a write SHALL change nothing: no row is written, no
table created, no file created.

#### Scenario: Insert
- **WHEN** `CREATE TABLE t (x INTEGER)` is executed, then `EXPLAIN INSERT INTO t VALUES (1), (2)` and `SELECT count(*) FROM t`
- **THEN** the rows of the first are `insert  table: public.t` and `  values  rows: 2`, and the count is 0

#### Scenario: Delete
- **WHEN** `CREATE TABLE t (x INTEGER)` is executed, then `EXPLAIN DELETE FROM t WHERE x > 1`
- **THEN** the rows are `delete  table: public.t`, `  project  where: x > 1; columns: position`, `    table scan  table: public.t; columns: x; positions`

#### Scenario: Copy and create table
- **WHEN** `EXPLAIN COPY (SELECT 1 AS a) TO 'missing_dir/out.csv'` and `EXPLAIN CREATE TABLE u AS SELECT 1 AS a` are executed, then `SELECT count(*) FROM information_schema.tables WHERE table_name = 'u'`
- **THEN** the first succeeds although the directory `missing_dir` does not exist (nothing touches the file system), with the rows `copy  file: missing_dir/out.csv; format: csv`, `  project  columns: 1`, `    one row`; the second's rows are `create table  table: u`, `  project  columns: 1`, `    one row`; the count is 0

### Requirement: Explain analyze
`EXPLAIN ANALYZE <statement>` SHALL run the statement as it runs without
`EXPLAIN`, in the session's transaction or one of its own (a write
writes, a failing statement fails as it would), discard the rows a query
returns, and return the plan as `EXPLAIN` does with each row of an
operator followed by two spaces and `[rows: n; time: t ms]`: `n` the rows
the operator put out, over every run (a subquery or LATERAL input that
ran several times, every run of a recursive part, every thread), and `t`
the time spent in the operator itself, not in the operators it passes its
rows to, summed over the threads that ran it, with three decimals. An
operator that never ran SHALL show `[never executed]`. A Parquet or table
scan SHALL show `threads:` and `morsels:` when it ran on several threads,
as it did. A write's first row SHALL show the rows written, inserted,
updated, deleted, merged or copied. The last row SHALL be `total`, with
`spilled: <size>` (the bytes written to temporary files, as
`memory_limit` shows sizes) when the statement spilled, then `[rows: n;
time: t ms]`: the rows the statement returned (for a write, its count)
and its time.

#### Scenario: Rows per operator
- **WHEN** `EXPLAIN (ANALYZE, TIMING false) SELECT n FROM 'testdata/pruning.parquet' WHERE n < 500` is executed
- **THEN** the rows are `project  where: n < 500; columns: n  [rows: 500]`, `  parquet scan  file: testdata/pruning.parquet; row groups: 1 of 2; columns: n  [rows: 1000]`, `total  [rows: 500]`

#### Scenario: Times
- **WHEN** `EXPLAIN ANALYZE SELECT 1` is executed
- **THEN** every row ends with `time: ` followed by a number with three decimals and ` ms]`

#### Scenario: Never executed
- **WHEN** `CREATE TABLE t (x INTEGER)` is executed, then `EXPLAIN (ANALYZE, TIMING false) SELECT x FROM t WHERE x > (SELECT avg(x) FROM t)`
- **THEN** the rows are `filter  x > (SELECT avg(x) FROM t)  [rows: 0]`, `  table scan  table: public.t; columns: x  [rows: 0]`, `subquery  scalar; sql: (SELECT avg(x) FROM t)  [never executed]`, `  aggregate  aggregates: avg(x)  [never executed]`, `    table scan  table: public.t; columns: x  [never executed]`, `total  [rows: 0]`

#### Scenario: A write is performed
- **WHEN** `CREATE TABLE t (x INTEGER)` is executed, then `EXPLAIN (ANALYZE, TIMING false) INSERT INTO t VALUES (1), (2)` and `SELECT count(*) FROM t`
- **THEN** the rows of the first are `insert  table: public.t  [rows: 2]`, `  values  rows: 2  [rows: 2]`, `total  [rows: 2]`, and the count is 2

#### Scenario: Inside a transaction
- **WHEN** `CREATE TABLE t (x INTEGER)` and `INSERT INTO t VALUES (1), (2), (3)` are executed, then `BEGIN`, `EXPLAIN ANALYZE DELETE FROM t WHERE x > 1`, `ROLLBACK` and `SELECT count(*) FROM t`
- **THEN** the count is 3

#### Scenario: A failing statement
- **WHEN** `EXPLAIN ANALYZE SELECT 1 / x FROM (VALUES (0)) AS v(x)` is executed
- **THEN** it fails with category `execution` and a message containing `zero`

#### Scenario: Threads as run
- **WHEN** `SET threads = 4` and then `EXPLAIN (ANALYZE, TIMING false) SELECT count(*) FROM 'testdata/many_rows.parquet'` are executed
- **THEN** the rows are `aggregate  aggregates: count(*)  [rows: 1]`, `  parquet scan  file: testdata/many_rows.parquet; row groups: 2 of 2; columns: none; threads: 2; morsels: 2  [rows: 5000]`, `total  [rows: 1]`

#### Scenario: Spilled bytes
- **WHEN** a query that sorts more rows than `memory_limit` holds runs under `EXPLAIN ANALYZE`
- **THEN** its `total` row contains `spilled: ` followed by a size

### Requirement: Explain options
`EXPLAIN` SHALL take PostgreSQL's option list before the statement:
`EXPLAIN (option [value], ...) <statement>`, where `ANALYZE` and `TIMING`
take `TRUE`, `FALSE`, `ON` or `OFF` (none: `TRUE`) and `FORMAT` takes
`TEXT` or `JSON`, all case-insensitive. `EXPLAIN ANALYZE <statement>` is
`EXPLAIN (ANALYZE) <statement>`. `TIMING` (default `TRUE`) SHALL decide
whether `EXPLAIN ANALYZE` shows times (`[rows: n]` without it). A `(`
after `EXPLAIN` that starts a query (`SELECT`, `VALUES`, `WITH` or another
`(`) SHALL be the statement, not an option list. `FORMAT JSON` SHALL
return one row whose `plan` is a JSON array of the plan's top-level
operators in the order of the text format, each an object with
`"operator"` (its name), `"details"` (an object of its details in order;
a single-word detail is `true`), with `EXPLAIN ANALYZE` `"executed"`
(a boolean) and, when executed, `"rows"` (a number) and with timing
`"time_ms"` (a number), and `"children"` (an array of its inputs). An
unknown option, an unknown value, an option given twice, and `TIMING`
without `ANALYZE` SHALL fail with category `syntax`.

#### Scenario: Option list
- **WHEN** `CREATE TABLE t (x INTEGER)` and `INSERT INTO t VALUES (1)` are executed, then `EXPLAIN (analyze true, timing off) SELECT x FROM t` and `EXPLAIN (ANALYZE false) SELECT x FROM t`
- **THEN** the first's rows are `table scan  table: public.t; columns: x  [rows: 1]` and `total  [rows: 1]`; the second's is `table scan  table: public.t; columns: x`

#### Scenario: A query in parentheses
- **WHEN** `EXPLAIN (SELECT 1)` is executed
- **THEN** the rows are `project  columns: 1` and `  one row`

#### Scenario: JSON
- **WHEN** `EXPLAIN (FORMAT JSON) SELECT 1` is executed
- **THEN** the result is one row whose `plan` is `[{"operator":"project","details":{"columns":"1"},"children":[{"operator":"one row","details":{},"children":[]}]}]`

#### Scenario: JSON with analyze
- **WHEN** `EXPLAIN (ANALYZE, TIMING FALSE, FORMAT JSON) SELECT 1` is executed
- **THEN** the result is one row whose `plan` is `[{"operator":"project","details":{"columns":"1"},"executed":true,"rows":1,"children":[{"operator":"one row","details":{},"executed":true,"rows":1,"children":[]}]},{"operator":"total","details":{},"executed":true,"rows":1,"children":[]}]`

#### Scenario: Wrong options
- **WHEN** `EXPLAIN (VERBOSE) SELECT 1`, `EXPLAIN (FORMAT xml) SELECT 1`, `EXPLAIN (ANALYZE, ANALYZE) SELECT 1`, `EXPLAIN (TIMING false) SELECT 1` and `EXPLAIN (ANALYZE maybe) SELECT 1` are executed
- **THEN** each fails with category `syntax`
