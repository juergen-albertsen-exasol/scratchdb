# ScratchDB

A relational, in-memory, columnar SQL database for analytics, written from
scratch in Zig: its own parser, planner, vectorized executor and Parquet
reader, in one small binary for Linux (x86_64) and macOS (Apple silicon);
native Windows support is planned.
It is an experiment in how well an analytics database can be built from
scratch, aiming at speed, a small binary and an easy SQL dialect, and meant
to become a shippable product.

Its target behavior is specified in `openspec/reference/`. It is at the beginning:
`SELECT` and `VALUES` with `WHERE`, `GROUP BY` and `HAVING` (`count`,
`sum`, `avg`, `min`, `max`, `stddev`, `variance` and their `_samp`/`_pop`
forms, `bool_and`, `bool_or`, `string_agg` (with `ORDER BY` inside the
call), `percentile_cont`/`percentile_disc` (`WITHIN GROUP`) and `median`,
also with `DISTINCT` and `FILTER (WHERE ...)`;
`GROUPING SETS`, `ROLLUP`, `CUBE` and `grouping()`; `GROUP BY ALL`),
`SELECT DISTINCT` and `DISTINCT ON (...)`, `SELECT * EXCLUDE (...)` and
`REPLACE (expr AS name)`, `ORDER BY` (also `ORDER BY ALL`), `LIMIT` and `OFFSET`, expressions over literals (including
`BETWEEN` and `IN` lists, `LIKE` and `ILIKE` with `ESCAPE`, `SIMILAR
TO`, regular expressions (`~`, `~*`, `regexp_like`, `regexp_replace`,
`regexp_substr`, `regexp_extract`, `regexp_count`, on our own engine with
linear matching time), and string
functions such as `substring`, `position`, `trim`, `lpad`, `replace`,
`split_part`, `concat` and `initcap`, and math functions such as `round`,
`abs`, `sqrt`, `power`, `ln`, `greatest` and `least`), joins (inner, left, right, full and cross, with
`ON`, `USING` or `NATURAL`, and comma lists) of derived tables and Parquet
files, set operations (`UNION`, `INTERSECT`, `EXCEPT`, each with `ALL`,
and `UNION BY NAME`), common table expressions (`WITH`, also `WITH RECURSIVE`), subqueries
(scalar, `IN`, `EXISTS`, `ANY`/`SOME`/`ALL`), also correlated ones that
reference the queries around them, `LATERAL` derived tables, window
functions (`row_number`, `rank`, `dense_rank`, `lag`, `lead`,
`first_value`, `last_value`, `nth_value`, `ntile`, `percent_rank`,
`cume_dist` and every aggregate, with `OVER (PARTITION BY ... ORDER BY
...)`, `ROWS`/`RANGE`/`GROUPS` frames with `EXCLUDE`, `IGNORE NULLS` and
named windows of a `WINDOW` clause; `QUALIFY` filters on their results), and scalar and aggregate functions
from extensions loaded with `LOAD`; `scratchdb serve` serves a
database over Arrow Flight SQL (see "Server" below).

```sh
scratchdb -c "SELECT 1 + 2 AS three, 'a' || 'b' AS s"
scratchdb -c "SELECT name, age + 1 AS next FROM 'testdata/people.parquet' WHERE age IS NOT NULL"
scratchdb -c "SELECT n, s FROM 'testdata/many_rows.parquet' WHERE n BETWEEN 10 AND 99 ORDER BY s DESC LIMIT 3"
scratchdb -c "SELECT region, count(*) AS n, sum(amount) AS total FROM 'testdata/sales/*.parquet' GROUP BY region ORDER BY total DESC"
scratchdb -c "SELECT p.name, v.tag FROM 'testdata/people.parquet' AS p LEFT JOIN (VALUES (1, 'x')) AS v(id, tag) USING (id)"
scratchdb -c "SELECT id FROM 'testdata/people.parquet' EXCEPT SELECT 2 UNION ALL BY NAME SELECT 9 AS id, 'new' AS note ORDER BY id"
scratchdb -c "WITH p AS (SELECT * FROM 'testdata/people.parquet') SELECT name FROM p WHERE age > (SELECT avg(age) FROM p)"
scratchdb -c "WITH RECURSIVE e(a, b) AS (VALUES (1, 2), (2, 3), (3, 1), (3, 4)), r(n) AS (SELECT 1 UNION SELECT e.b FROM r JOIN e ON e.a = r.n) SELECT n FROM r ORDER BY n"
scratchdb -c "SELECT region, sum(amount) AS total, rank() OVER (ORDER BY sum(amount) DESC) AS r FROM 'testdata/sales/*.parquet' GROUP BY region"
scratchdb -c "SELECT region, grouping(region) AS g, count(*) FILTER (WHERE amount > 5) AS big FROM 'testdata/sales/*.parquet' GROUP BY ROLLUP (region) ORDER BY ALL"
echo "SELECT x, x / 3 AS third FROM (VALUES (1), (2)) AS t(x);" | scratchdb --format csv
scratchdb -c "SELECT name, upper(left(name, 1)) || substring(name FROM 2) AS cap FROM 'testdata/people.parquet' WHERE name LIKE '_a%'"
scratchdb -c "SELECT 1 AS a; SELECT 2 AS b" --format json
scratchdb -c "SELECT n, i, s, X'AB01' || X'FF' AS b FROM 'testdata/lists.parquet' WHERE i IS NOT NULL"
```

Without `-c`, SQL is read from stdin; when stdin is a terminal, an
interactive shell starts instead:

```
$ scratchdb
scratchdb 0.1.0
Enter ".help" for usage hints.
scratchdb> SELECT 1
     -> AS a;
+---+
| a |
+---+
| 1 |
+---+

scratchdb> .quit
```

Statements end with `;` and may span several lines, which are edited
together: Enter runs the statement once it ends with `;` (wherever the
cursor is) and otherwise starts a new line; Alt-Enter or Ctrl-J always
start a new line. Arrow keys move through the statement's lines, and ↑ on
its first line (↓ on its last) recalls earlier statements of the session;
Home/End, Backspace/Delete, Ctrl-A/E/K/U/W and Ctrl-L edit as usual, long
lines wrap, and wide characters such as `漢字` take two columns. Ctrl-C
discards the statement being typed, and Ctrl-D (on an empty line) or
`.quit` exits. `.help` lists the meta commands; everything else is SQL.

The history is kept across sessions in `~/.scratchdb/history` (readable
by you only; the newest 1,000 statements, one line each). The environment
variable `SCRATCHDB_HISTORY` names another file, and set to an empty value
it turns the file off. A statement typed with a leading space is not kept,
and statements that carry passwords or secrets (`CREATE USER ... PASSWORD`,
`CREATE SECRET`) are never written to the file. Ctrl-R searches the
history backwards: type part of a statement (lower case matches either
case, an upper-case letter makes it exact), Ctrl-R again for older
matches, Enter runs the match, Esc or an arrow key keeps it for editing,
Ctrl-G gives up.

Tab completes the word before the cursor with what fits where it stands:
statement keywords at the start, tables, views and schemas after `FROM`
or `JOIN`, the columns of the statement's tables (`o.` for those of the
table aliased `o`), functions, settings after `SET` and `SHOW`, and
`.help`/`.quit`. Keywords come out in the case you typed them. When
several names fit, Tab adds what they have in common; when it cannot add
anything, it lists them. Names are read from `information_schema` as you
press Tab, so they include tables created in your open transaction, and
with `--connect` they are the server's.

The statement you type is colored with your terminal's basic colors:
keywords blue, type names dim cyan, strings red, numbers and comments
green. A string or comment you have not closed stays
colored to the end, so a missing `'` shows at once. Set `NO_COLOR` (to
any non-empty value) to turn colors off; scripts, pipes and `-c` never
get any.

A quoted path ending in `.parquet` in `FROM` reads that file (relative
paths from the working directory); the table is named after the file
(`people`) unless aliased. `read_parquet('path')` reads a file of any name
(the table is named `read_parquet`). Both take glob patterns and read the
matched files as one table, in path order: `*` and `?` within a directory,
`[a-z]` and `[!a-z]` classes, `**` for any number of directories, e.g.
`SELECT * FROM 'sales/**/*.parquet'`; names starting with `.` or `_` are
matched only when the pattern spells them out. Columns are matched by name
across files; a file without a column gives NULL, and integers, decimals
and floats widen to a common type without losing values (`TINYINT` to
`SMALLINT` to `INTEGER` to `BIGINT`, an integer and a decimal to a decimal,
`REAL` to `DOUBLE`, a `DATE` to a `TIMESTAMP`). The virtual column `filename` holds
each row's file (`WHERE filename = 'sales/2024.parquet'`). Partitioned
directories become columns: `key=value` directories in a path
(`sales/year=2024/region=eu/part-0.parquet`) give the columns `year` and
`region` after the file's columns, `BIGINT` when every value is an integer,
`DATE` when every value is a date written `2024-01-15`, `TIMESTAMP` when
values have times (`2024-01-15 10:30:00`), and `VARCHAR` otherwise (date
partitions were `VARCHAR` before step 5.2; apply string functions to them
through a `CAST`); `__HIVE_DEFAULT_PARTITION__` is NULL and `%XX`
escapes are decoded. Only the column chunks a query uses are read, and
files whose partition values, and row groups whose statistics, rule out the
`WHERE` condition are skipped (also for `BETWEEN` and `IN` lists of
constants); a `LIMIT` without `ORDER BY` stops reading once it has its
rows. Columns of type `BOOLEAN`, 8- to 64-bit integers (unsigned ones as
the next wider signed type: `UINT_8` as `SMALLINT` ... `UINT_64` as
`DECIMAL(20,0)`), `FLOAT`, `DOUBLE`, `DECIMAL`, strings, `DATE`, `TIME` and
`TIMESTAMP` of every unit (nanoseconds rounded to microseconds; timestamps
adjusted to UTC, and the legacy `TIMESTAMP_MILLIS`/`TIMESTAMP_MICROS`, are
`TIMESTAMP WITH TIME ZONE`, times adjusted to UTC their UTC `TIME`),
Impala's `INT96` timestamps, binary data (`BYTE_ARRAY` without a string
annotation, as `BYTEA`), `UUID`, `INTERVAL` and lists of any of these, also nested (`LIST`
columns in the standard and the legacy forms, as `INTEGER[]`,
`VARCHAR[][]`, ...), and structs (groups) of any of these and of
structs, as `STRUCT(x INTEGER, y VARCHAR)`, and maps of them, as
`MAP(VARCHAR, INTEGER)`, are read, in data pages of version 1 or 2,
with every current Parquet encoding (`PLAIN`, dictionary, `RLE` booleans,
`DELTA_BINARY_PACKED`, `DELTA_LENGTH_BYTE_ARRAY`, `DELTA_BYTE_ARRAY`,
`BYTE_STREAM_SPLIT`), uncompressed or compressed with Snappy, gzip, zstd,
Brotli, `LZ4_RAW` or the deprecated `LZ4` (Hadoop-framed or raw). Other
column types (lists of structs or maps, structs holding lists or maps,
maps with nested keys or values) are an
error only when a query uses them; LZO and the `ALP` encoding are not read.

Lists are ordinary values: written as `[1, 2, 3]` or `ARRAY[1, 2, 3]`
(also `list_value(...)`, `make_array(...)`), declared as `INTEGER[]`,
`VARCHAR[][]`, ... (also as table columns), cast between list types and
from their text (`'[1, 2]'::INTEGER[]`; the text is the SQL literal form,
`[1, NULL]`, `['a', 'it''s']`; JSON output writes arrays), indexed
1-based with negative positions from the end (`l[1]`, `l[-1]`), sliced
(`l[2:3]`, `l[2:]`, `l[:-2]`), measured (`len`, `array_length`,
`cardinality`), compared and ordered element by element (NULL elements
last, as in PostgreSQL and DuckDB), and used as keys of `ORDER BY`,
`GROUP BY`, `DISTINCT`, joins, set operations and windows. `min`/`max`
take lists, and `array_agg(x [ORDER BY ...])` (or `list(x)`) collects a
group's values into a list. `read_parquet(['a.parquet', 'b/*.parquet'])`
reads several paths or globs as one table.

`unnest(l)` turns lists into rows, in `FROM` (several lists side by side,
`WITH ORDINALITY` for positions, arguments from the tables before it: `FROM
t, unnest(t.tags) AS u(tag)`) and in the select list (each row repeated per
element). `generate_series(start, stop [, step])` and `range(...)` (stop
excluded) make series of integers or timestamps (`INTERVAL` steps):

```sql
SELECT d::DATE AS day FROM generate_series(DATE '2024-01-01', DATE '2024-01-03', INTERVAL 1 DAY) AS g(d);
SELECT n, tag, pos FROM (VALUES (1, ['a', 'b'])) AS t(n, tags), unnest(tags) WITH ORDINALITY AS u(tag, pos);
```

```sql
SELECT [3, 1, 2][2] AS second, [1, 2, 3][2:] AS tail, len(['a', NULL]) AS n,
       [1, 2] < [1, NULL] AS lt, array_agg(x ORDER BY x DESC) AS xs
FROM (VALUES (1), (2)) AS t(x);
```

Structs are values too: written as `{'a': 1, 'b': 'x'}`,
`struct_pack(a := 1, b := 'x')` or `ROW(1, 'x')` (fields `f1`, `f2`),
declared as `STRUCT(a INTEGER, b VARCHAR)` (also as table columns, and
`STRUCT(...)[]`), read field by field as `s.a`, `s['a']` or
`struct_extract(s, 'a')` (a column of that name wins: `t.s.a` is a field
only when no table `t` has a column `s.a`), cast between struct types with
the same field names (matched by name) and from their text (`'{a: 1}'`),
and compared, sorted and grouped field by field. Their text is the
literal form, `{'a': 1, 'b': 'x'}`; JSON output writes objects:

```sql
SELECT p.x, q.inner.d, {'n': n, 'xs': [n]} AS s FROM 'testdata/structs.parquet' WHERE p IS NOT NULL;
SELECT CAST('{a: 2}' AS STRUCT(a INTEGER, b VARCHAR)) AS s, ROW(1, 'x') < ROW(2, 'a') AS lt;
```

Maps hold keys (non-NULL, unique) and values in insertion order, as in
DuckDB: written as `MAP {'a': 1, 'b': 2}`, `map(keys, values)` or
`map_from_entries([{'k': 1, 'v': 'x'}])`, declared as `MAP(VARCHAR,
INTEGER)`, looked up with `m['a']` or `map_extract_value` (NULL for a
missing key), and taken apart with `map_keys`, `map_values`,
`map_entries`, `map_contains` and `cardinality`. Their text is `{'a'=1,
'b'=2}`, which casts back to a map; JSON output writes objects. Maps
compare, sort and group as lists of entries, so `MAP {'a': 1, 'b': 2}`
and `MAP {'b': 2, 'a': 1}` differ:

```sql
SELECT n, m['a'] AS a, map_keys(m) AS k, i FROM 'testdata/maps.parquet' WHERE m IS NOT NULL ORDER BY n;
SELECT MAP {'x': 1, 'y': 2}['y'] AS y, map(['a'], [[1, 2]]) AS m, CAST('{1=a}' AS MAP(INTEGER, VARCHAR)) AS c, map_entries(MAP {'k': 1}) AS e;
```

Fixed-size arrays hold embeddings: `REAL[768]` (or `VECTOR(768)`, the
same type; any element type and sizes up to 100,000 work, as
`INTEGER[2]`), built by casting a list (`[0.1, 0.2]::REAL[2]`, the length
must match) or with `array_value(...)`, and usable wherever a list is.
`array_distance` (Euclidean), `array_inner_product`,
`array_negative_inner_product`, `array_cosine_similarity` and
`array_cosine_distance` compare two arrays of one size (a list argument
takes the other's array type), so exact nearest-neighbour search is an
`ORDER BY ... LIMIT k`:

```sql
CREATE TABLE docs (id INTEGER, embedding VECTOR(3));
INSERT INTO docs VALUES (1, [0.1, 0.9, 0.0]), (2, [0.8, 0.2, 0.1]), (3, [0.7, 0.7, 0.0]);
SELECT id, array_cosine_distance(embedding, [1, 0, 0]) AS d FROM docs ORDER BY d LIMIT 2;
SELECT array_distance([1, 2, 3]::DOUBLE[3], [1, 2, 4]) AS e, [1, 2]::INTEGER[2] || [3] AS l, typeof(array_value(1.5, 2)) AS t;
```

List functions work on whole lists, under PostgreSQL's and DuckDB's
names: `||` and `list_concat`, `list_append`, `list_prepend`,
`list_contains`, `list_position`, `list_has_any`, `list_has_all`,
`list_distinct`, `list_unique`, `list_sort` (`'DESC'`, `'NULLS FIRST'`),
`list_reverse`, `flatten`, `array_to_string`, `string_to_array`, and the
list aggregates `list_sum`, `list_avg`, `list_min`, `list_max`,
`list_count`:

```sql
SELECT list_sort(list_distinct(tags)) AS tags, array_to_string(tags, ', ') AS text,
       list_contains(tags, 'b') AS has_b, list_sum([1, 2, 3]) AS total
FROM (VALUES (['b', 'a', 'b'])) AS t(tags);
```

Without a data directory, tables are held in memory and last as long as
the process; with one they survive restarts, and the rows a checkpoint
wrote (see below) are read from the table's Parquet files instead of
being held in memory:

```sh
scratchdb --data-dir ~/sales-db -c "CREATE TABLE t AS SELECT * FROM 'testdata/sales/*.parquet'"
scratchdb --data-dir ~/sales-db -c "SELECT count(*) FROM t"
SCRATCHDB_DATA_DIR=~/sales-db scratchdb    # the same, for the shell
```

`--data-dir <dir>` (or the environment variable `SCRATCHDB_DATA_DIR`;
the option wins, an empty variable is unset) creates the directory if it
is missing and refuses a non-empty one that is not a data directory.
Every commit (schemas, tables, views, rows) is appended to the
directory's write-ahead log and synced before it returns, and the next
start reads the log back into memory; values set with `SET GLOBAL` are
kept too, while `SET` and loaded extensions are not. `SELECT current_setting('data_dir')` shows the
directory's absolute path (NULL in memory). The data directory
`:memory:` means a database held in memory, as in SQLite and DuckDB,
also in the variable and in the config file (a directory of that name is
`./:memory:`). One process at a time may
use a directory; a second one fails with an error naming the first
one's process id. On macOS the sync (`fsync`) protects commits against
a crash of scratchdb or the operating system, but not necessarily
against a power cut, since it does not flush the drive's cache.

With a data directory, an `INSERT` or `CREATE TABLE ... AS` of at
least 122,880 rows (one Parquet row group) writes its rows straight into
a Parquet file in the directory's `loads/` folder instead of holding
them in memory; the log only references the file, and the next
checkpoint moves the file into the table as it is. So a load can be far
larger than the memory limit:

```sql
SET GLOBAL memory_limit = '16MiB';
CREATE TABLE big (x BIGINT);
INSERT INTO big SELECT generate_series FROM generate_series(1, 4000000);  -- 4000000
SELECT used_by_tables < 1048576 FROM scratchdb_memory();                  -- true
```

A checkpoint writes every table that changed since the last one as
Parquet files and an Iceberg snapshot under `tables/<schema>/<table>-<id>/`
in the data directory, writes the catalog (schemas, views, table
locations) into `scratchdb.catalog`, and empties the log. It runs on
`CHECKPOINT`, after a commit once the log has reached
`checkpoint_threshold` (16 MiB unless set otherwise), and when
the database closes; the next start opens the tables' files (reading
their metadata and key columns, not their rows) and replays the log
after them. Queries read checkpointed rows from the files, only the
columns they use and only the row groups their filter does not rule
out; rows committed since the last checkpoint stay in memory until the
next one. Other tools can read the
tables as of the last checkpoint, for example DuckDB with
`iceberg_scan('<data-dir>/tables/public/t-2')` or pyiceberg, but must not
write them: a version written by another tool fails the next checkpoint
or start with an error naming the table. Each table keeps its two newest
versions (the second for readers in flight); older metadata, the files of
failed or interrupted checkpoints and the directories of dropped tables
are deleted by the next checkpoint or start. Everything under `tables/`
belongs to scratchdb.

```sql
CHECKPOINT;
```

Further data directories can be attached as catalogs beside the main one,
`scratchdb`, also to a database in memory. Each keeps its own log,
checkpoints and lock; attachments last until `DETACH` or the end of the
process.

```sql
ATTACH 'archive-db' AS archive;              -- created if missing
CREATE TABLE archive.orders AS SELECT * FROM orders WHERE year < 2020;
SELECT count(*) FROM archive.public.orders;  -- catalog.schema.table
CHECKPOINT archive;                          -- CHECKPOINT alone: every catalog
DETACH archive;
```

`x.t` means schema `x` of `scratchdb` if there is one, else table `t` in
schema `public` of catalog `x`. A view's query reads its own catalog. A
transaction reads every catalog but writes to only one.

`CREATE TABLE` declares columns with `NOT NULL`,
`DEFAULT <expr>` (evaluated by each `INSERT`, so `DEFAULT now()` gives the
inserting statement's time), `PRIMARY KEY` and `UNIQUE` (also over several
columns); `CREATE OR REPLACE TABLE` and `IF NOT EXISTS` are accepted, and
`CREATE TABLE name AS <query>` copies a query's result, e.g. a Parquet
file into memory. `INSERT INTO name [(columns)]` takes `VALUES` (with
`DEFAULT` for a value), a query or `DEFAULT VALUES` and returns the number
of rows inserted as `count`; values convert to the column types as `CAST`
would where no information is lost by surprise (numbers to numbers, any
value to text, dates to timestamps), anything else needs an explicit
`CAST`. A statement that fails (a duplicate key, a NULL in a `NOT NULL`
column, an error in any row) inserts nothing, and every statement reads
the tables as they were when it started. `DROP TABLE [IF EXISTS] name`
removes a table. Table names, like column names, match without regard to
case and keep their spelling.

```
scratchdb> CREATE TABLE items (id INTEGER PRIMARY KEY, name VARCHAR NOT NULL, price DECIMAL(10,2) DEFAULT 0);
scratchdb> INSERT INTO items (id, name) VALUES (1, 'pen'), (2, 'ink');
+-------+
| count |
+-------+
|     2 |
+-------+

scratchdb> INSERT INTO items VALUES (3, 'paper', 4.5);
scratchdb> SELECT * FROM items ORDER BY id;
+----+-------+-------+
| id | name  | price |
+----+-------+-------+
|  1 | pen   |  0.00 |
|  2 | ink   |  0.00 |
|  3 | paper |  4.50 |
+----+-------+-------+

scratchdb> INSERT INTO items VALUES (3, 'card', 1);
Error [constraint]: duplicate key (id) = (3) violates the PRIMARY KEY constraint of table "items"
scratchdb> CREATE TABLE people AS SELECT * FROM 'testdata/people.parquet';
```

`DELETE FROM name [[AS] alias] [USING items] [WHERE condition]` removes
rows, and `UPDATE name [[AS] alias] SET column = {value | DEFAULT}, ...
[FROM items] [WHERE condition]` changes them; both return the number of
rows they removed or changed as `count`. `USING` and `FROM` join other
tables, views or queries to choose the rows (and, for `UPDATE`, to supply
values); an `UPDATE` that matches one row with several `FROM` rows fails.
New values convert as in `INSERT`, and keys and `NOT NULL` are checked
for the statement as a whole, so `UPDATE t SET id = id + 1` works on a
key. Two transactions that both delete or update rows of one table
conflict at the later `COMMIT`; rows others inserted meanwhile are kept.

```
scratchdb> CREATE TABLE price_changes (id INTEGER, price DECIMAL(10,2));
scratchdb> INSERT INTO price_changes VALUES (1, 1.75), (3, 5);
scratchdb> UPDATE items SET price = c.price FROM price_changes AS c WHERE items.id = c.id;
+-------+
| count |
+-------+
|     2 |
+-------+

scratchdb> DELETE FROM items WHERE name = 'ink';
scratchdb> SELECT * FROM items ORDER BY id;
+----+-------+-------+
| id | name  | price |
+----+-------+-------+
|  1 | pen   |  1.75 |
|  3 | paper |  5.00 |
+----+-------+-------+

scratchdb> UPDATE items SET id = 3 WHERE id = 1;
Error [constraint]: duplicate key (id) = (3) violates the PRIMARY KEY constraint of table "items"
```

`INSERT ... ON CONFLICT [(key columns)] DO NOTHING` skips the rows whose
`PRIMARY KEY` or `UNIQUE` key is taken, and `ON CONFLICT [(key columns)]
DO UPDATE SET column = value, ... [WHERE condition]` updates the existing
row instead (an upsert): `excluded.column` is the value the row would have
been inserted with, the table's name (or `INSERT INTO t AS alias`) the
existing row. Without the key columns, `DO NOTHING` looks at every key
and `DO UPDATE` at the table's only one. `INSERT OR IGNORE` and `INSERT OR
REPLACE` are short for `ON CONFLICT DO NOTHING` and for `DO UPDATE`
setting every other column from `excluded`. A row that one statement would
update twice is an error; `count` is the rows inserted plus those updated.

```
scratchdb> CREATE TABLE stock (sku VARCHAR PRIMARY KEY, qty INTEGER NOT NULL);
scratchdb> INSERT INTO stock VALUES ('pen', 10), ('ink', 5);
scratchdb> INSERT INTO stock VALUES ('pen', 3), ('cap', 7) ON CONFLICT (sku) DO UPDATE SET qty = stock.qty + excluded.qty;
+-------+
| count |
+-------+
|     2 |
+-------+

scratchdb> INSERT INTO stock VALUES ('ink', 1), ('pad', 2) ON CONFLICT DO NOTHING;
scratchdb> INSERT OR REPLACE INTO stock VALUES ('ink', 0);
scratchdb> SELECT * FROM stock ORDER BY sku;
+-----+-----+
| sku | qty |
+-----+-----+
| cap |   7 |
| ink |   0 |
| pad |   2 |
| pen |  13 |
+-----+-----+

scratchdb> INSERT INTO stock VALUES ('pen', 1), ('pen', 2) ON CONFLICT (sku) DO UPDATE SET qty = excluded.qty;
Error [execution]: ON CONFLICT DO UPDATE cannot change a row of "stock" a second time
Hint: make the inserted rows unique per key of the conflict target
```

`MERGE INTO table USING source ON condition` brings a table in line with
a source (a table, view, Parquet file, `VALUES` list or subquery) by any
match condition. Each row takes the first `WHEN` clause whose kind and
`AND` condition fit: `WHEN MATCHED` (`UPDATE SET ...`, `DELETE` or `DO
NOTHING`), `WHEN NOT MATCHED [BY TARGET]` for source rows without a
target row (`INSERT [(columns)] VALUES (...)`, `INSERT DEFAULT VALUES` or
`DO NOTHING`), and `WHEN NOT MATCHED BY SOURCE` for target rows without a
source row. A target row that two source rows would change is an error;
`count` is the rows inserted, updated and deleted.

```
scratchdb> CREATE TABLE counted (sku VARCHAR, qty INTEGER);
scratchdb> INSERT INTO counted VALUES ('pen', 12), ('ink', 0), ('tape', 4);
scratchdb> MERGE INTO stock USING counted c ON stock.sku = c.sku
     ->   WHEN MATCHED AND c.qty = 0 THEN DELETE
     ->   WHEN MATCHED THEN UPDATE SET qty = c.qty
     ->   WHEN NOT MATCHED THEN INSERT VALUES (c.sku, c.qty)
     ->   WHEN NOT MATCHED BY SOURCE THEN DELETE;
+-------+
| count |
+-------+
|     5 |
+-------+

scratchdb> SELECT * FROM stock ORDER BY sku;
+------+-----+
| sku  | qty |
+------+-----+
| pen  |  12 |
| tape |   4 |
+------+-----+
```

Tables and views live in schemas of the one catalog `scratchdb`; all
sessions of a process share them. Unqualified names mean the default
schema `public`, which cannot be dropped; names may be qualified
(`sales.orders`, `scratchdb.sales.orders`, also in column references such
as `sales.orders.id`). `CREATE SCHEMA [IF NOT EXISTS] name` makes one,
`DROP SCHEMA [IF EXISTS] name [CASCADE]` removes it (with `CASCADE` also
its tables and views). `CREATE [OR REPLACE] VIEW [IF NOT EXISTS] name
[(columns)] AS <query>` names a query and `DROP VIEW [IF EXISTS] name`
removes it. A view is bound again whenever it is read, so it sees the
current data and columns (`SELECT *` picks up new columns), and a view
whose table was dropped fails when read until the table exists again.

```
scratchdb> CREATE SCHEMA sales;
scratchdb> CREATE TABLE sales.orders (id INTEGER, amount DECIMAL(10,2));
scratchdb> INSERT INTO sales.orders VALUES (1, 20), (2, 250), (3, 900);
scratchdb> CREATE VIEW sales.big_orders AS SELECT id, amount FROM sales.orders WHERE amount > 100;
scratchdb> INSERT INTO sales.orders VALUES (4, 120);
scratchdb> SELECT * FROM sales.big_orders ORDER BY id;
+----+--------+
| id | amount |
+----+--------+
|  2 | 250.00 |
|  3 | 900.00 |
|  4 | 120.00 |
+----+--------+

scratchdb> DROP TABLE sales.orders;
scratchdb> SELECT * FROM sales.big_orders;
Error [binding]: view "sales.big_orders": table "sales.orders" does not exist
scratchdb> DROP SCHEMA sales;
Error [binding]: schema "sales" is not empty
Hint: DROP SCHEMA sales CASCADE drops its tables and views too
scratchdb> DROP SCHEMA sales CASCADE;
```

`ALTER TABLE` changes a table's definition: `ADD [COLUMN]` (with a
default and `NOT NULL`), `DROP [COLUMN]`, `RENAME [COLUMN] a TO b`,
`RENAME TO`, `ALTER [COLUMN] c [SET DATA] TYPE t [USING expr]`, `SET`/`DROP
DEFAULT`, `SET`/`DROP NOT NULL`, `ADD PRIMARY KEY (...)`, `ADD UNIQUE
(...)` and `DROP CONSTRAINT <name>` (the names `information_schema`
gives keys, such as `orders_id_pkey`). Several actions separated by commas
run as one: all or nothing. Only the table's owner may alter it. Views
follow renames and keep their column names; a change that would break a
view is refused and names it. `SHOW CREATE TABLE` and `SHOW CREATE VIEW`
give the statement that creates an object as it is now.

```
scratchdb> CREATE TABLE sales.orders (id INTEGER PRIMARY KEY, amount DECIMAL(10,2));
scratchdb> CREATE VIEW sales.big_orders AS SELECT id, amount FROM sales.orders WHERE amount > 100;
scratchdb> ALTER TABLE sales.orders RENAME COLUMN amount TO total, ADD COLUMN status VARCHAR NOT NULL DEFAULT 'open';
scratchdb> SHOW CREATE VIEW sales.big_orders;
+------------------------------------------------------------------------------------------------+
| sql                                                                                            |
+------------------------------------------------------------------------------------------------+
| CREATE VIEW sales.big_orders AS SELECT id, total AS amount FROM sales.orders WHERE total > 100 |
+------------------------------------------------------------------------------------------------+

scratchdb> ALTER TABLE sales.orders DROP COLUMN total;
Error [binding]: cannot alter table "sales.orders": view "sales.big_orders" would fail: column "total" does not exist
Hint: change or drop the view first
```

What a database holds can be asked in SQL. `SHOW TABLES`, `SHOW SCHEMAS`
and `SHOW DATABASES` list tables and views, schemas and catalogs (of every
catalog, attached ones included). `DESCRIBE` lists the columns of a table,
a view, a Parquet file, `read_parquet(...)` or a query, with their types,
whether they may be NULL, and a table column's key (`PRI`, `UNI`) and
default. The read-only schema `information_schema`
has the tables `catalogs`, `schemata`, `tables`, `columns`, `views`,
`routines` (every function name), `settings`, the keys of tables
(`table_constraints`, `key_column_usage`, with generated names such as
`orders_id_pkey`) and the session's prepared statements (below) for
queries of their own. `version()`
returns `scratchdb` and the version.

```
scratchdb> SHOW TABLES;
+---------------+--------------+------------+------------+
| table_catalog | table_schema | table_name | table_type |
+---------------+--------------+------------+------------+
| scratchdb     | sales        | big_orders | VIEW       |
| scratchdb     | sales        | orders     | BASE TABLE |
+---------------+--------------+------------+------------+

scratchdb> DESCRIBE sales.orders;
+-------------+---------------+-------------+------+---------+
| column_name | data_type     | is_nullable | key  | default |
+-------------+---------------+-------------+------+---------+
| id          | INTEGER       | NO          | NULL | NULL    |
| amount      | DECIMAL(10,2) | YES         | NULL | NULL    |
+-------------+---------------+-------------+------+---------+

scratchdb> SELECT table_name, column_name, data_type FROM information_schema.columns
     -> WHERE table_schema = 'sales' ORDER BY table_name, ordinal_position;
+------------+-------------+---------------+
| table_name | column_name | data_type     |
+------------+-------------+---------------+
| big_orders | id          | INTEGER       |
| orders     | id          | INTEGER       |
| orders     | amount      | DECIMAL(10,2) |
+------------+-------------+---------------+
```


`EXPLAIN <statement>` shows how a query or a write would run, one
operator per row, without running it: sources (`table scan`, `parquet
scan` with the row groups left after pruning), joins with their keys,
aggregation, sorts, subqueries, and the threads a scan would use.
`EXPLAIN ANALYZE` runs the statement (a write writes) and adds the rows
each operator put out and its own time, then a `total` row with the
statement's rows, time and the bytes it spilled. `EXPLAIN (ANALYZE,
TIMING false, FORMAT json)` takes PostgreSQL's options: `TIMING` leaves
times out, `FORMAT json` returns the tree as one JSON value.

```
scratchdb> EXPLAIN ANALYZE SELECT id, amount FROM sales.orders WHERE amount > 10 ORDER BY amount DESC LIMIT 1;
+---------------------------------------------------------------------------------------+
| plan                                                                                  |
+---------------------------------------------------------------------------------------+
| limit  limit: 1  [rows: 1; time: 0.000 ms]                                            |
|   sort  keys: amount DESC; top: 1  [rows: 1; time: 0.782 ms]                          |
|     filter  amount > 10  [rows: 2; time: 0.629 ms]                                    |
|       table scan  table: sales.orders; columns: id, amount  [rows: 3; time: 0.001 ms] |
| total  [rows: 1; time: 2.592 ms]                                                      |
+---------------------------------------------------------------------------------------+
```

A statement can be prepared once and executed many times with different
values. `PREPARE name AS <statement>` takes parameters `$1`, `$2`, ... or
`?` (numbered from left to right, never both in one statement) in a
query, `INSERT`, `UPDATE`, `DELETE` or `MERGE`; each parameter takes the
type its place implies (`amount > $1` with a `DECIMAL(10,2)` column:
`DECIMAL(38,2)`; with no hint, `VARCHAR`), or the type listed in
`PREPARE name (INTEGER, ...) AS ...`. `EXECUTE name(value, ...)` runs the
statement with the values converted to those types, and `DEALLOCATE
name` (or `ALL`) forgets it. Prepared statements belong to their session;
`information_schema.prepared_statements` and
`information_schema.prepared_statement_parameters` list them.

```
scratchdb> PREPARE big AS SELECT id, amount FROM orders WHERE amount > $1 ORDER BY id;
scratchdb> EXECUTE big(40);
+----+--------+
| id | amount |
+----+--------+
|  2 | 120.00 |
|  3 |  42.00 |
+----+--------+

scratchdb> PREPARE add AS INSERT INTO orders VALUES (?, ?);
scratchdb> EXECUTE add(4, 7.25);
+-------+
| count |
+-------+
|     1 |
+-------+

scratchdb> SELECT statement_name, parameter_name, data_type FROM information_schema.prepared_statement_parameters;
+----------------+----------------+---------------+
| statement_name | parameter_name | data_type     |
+----------------+----------------+---------------+
| big            | $1             | DECIMAL(38,2) |
| add            | $1             | INTEGER       |
| add            | $2             | DECIMAL(10,2) |
+----------------+----------------+---------------+

scratchdb> EXECUTE big('cheap');
Error [type]: 'cheap' is not a valid DECIMAL(38,2)
```

Settings are changed with `SET`, read with `SHOW` or
`current_setting(...)` and returned to their defaults with `RESET`.
`SHOW` gives every value as text; `current_setting` gives it in the
setting's type, so it works in expressions without casts: sizes as
`BIGINT` bytes (`current_setting('memory_limit') > 1e9`), `threads` and
`flight_port` as `BIGINT`, `statement_timeout` as `BIGINT` milliseconds, the directory lists as `VARCHAR[]`
(`list_contains(current_setting('file_read_directories'), '/data')`),
everything else as `VARCHAR`.
`SET TimeZone = ...` changes the session's own value; `SET GLOBAL` sets
the value of the whole database, which every session uses unless it set
its own, and `RESET GLOBAL` returns to the default. Some settings exist
only for the whole database (`checkpoint_threshold`, the size of the
write-ahead log after which a commit writes a checkpoint, default 16
MiB) and some are fixed at start (`data_dir`, `config_file`). With a data directory,
`SET GLOBAL` values are saved there and survive restarts. `SHOW ALL`
lists every setting with its value and where it comes from, and
`information_schema.settings` adds each setting's scope and a
description.

```
scratchdb> SET GLOBAL TimeZone = 'Europe/Berlin';
scratchdb> SET GLOBAL checkpoint_threshold = '64MiB';
scratchdb> SET TimeZone = 'Asia/Tokyo';
scratchdb> SHOW ALL;
+-------------------------+-----------------------------+--------------+
| name                    | value                       | source       |
+-------------------------+-----------------------------+--------------+
| checkpoint_threshold    | 64.0 MiB                    | SET GLOBAL   |
| config_file             | NULL                        | default      |
| data_dir                | /var/lib/sdb                | command line |
| max_temp_directory_size | 90% of available disk space | default      |
| memory_limit            | 38.4 GiB                    | default      |
| statement_timeout       | 0                           | default      |
| temp_directory          | /var/lib/sdb/tmp            | default      |
| threads                 | 12                          | default      |
| TimeZone                | Asia/Tokyo                  | SET          |
+-------------------------+-----------------------------+--------------+
```

`statement_timeout` stops a statement that runs longer than it allows,
as in PostgreSQL: `SET statement_timeout = '30s'` for the session, `SET
GLOBAL` for every session, a number of milliseconds or a time with the
units `ms`, `s`, `min`, `h` and `d`; `0`, the default, turns it off. The
time counts from the moment the session starts the statement, waiting for
other sessions' writes included. A statement it stops fails with `Error
[cancelled]: statement timeout: ...`, returns no rows and changes
nothing; inside `BEGIN` the transaction stays open. A commit that has
begun is never stopped.

```
scratchdb> SET statement_timeout = '2s';
scratchdb> SELECT count(*) FROM range(10000000000);
Error [cancelled]: statement timeout: the statement ran longer than 2s
Hint: SET statement_timeout = '<longer>' allows more time; 0 turns the timeout off
```

Queries use every core: scans of Parquet files and tables, filters,
projections and `GROUP BY` run on as many threads as the setting
`threads` says (default: the number of cores; `SET threads = 4` for the
session, `SET GLOBAL threads = 4` for every session). Results are the
same at any number of threads: rows without `ORDER BY` keep the order of
their source, groups the order in which they first appear, and an error
is the one a single thread would report. Only `DOUBLE` sums and averages
may differ in their last digits.

`memory_limit` bounds the memory the database holds: table data, running
statements and their results. It defaults to 80% of the machine's
memory (or of the container's limit, if lower) and takes sizes such as
`'4GiB'`, `'1gb'`, a number of bytes, or a percentage of the memory
(`'50%'`). A statement that would go beyond it fails with `Error
[resources]: memory limit exceeded` and changes nothing; an insert into
a table counts like any other memory. The limit cannot be set below what
the tables hold in memory; with a data directory, rows a checkpoint
wrote are read from the files and do not count, nor do the rows of a
large load (below). `scratchdb_memory()` shows the limit and its use, in
bytes. A sort (`ORDER BY`, also with `LIMIT`/`OFFSET` and before
`DISTINCT ON`) whose rows do not fit spills: it writes sorted runs to
temporary files and merges them, with the same result. So do `GROUP BY`
with more groups than fit, `DISTINCT`, `UNION`, `INTERSECT` and
`EXCEPT`: they write the rows of the groups they cannot keep to
temporary files and finish them afterwards (the groups may then come in
another order, as SQL allows without `ORDER BY`). A join on an equality
whose right side does not fit writes both sides to temporary files,
partitioned by the join key, and joins them part by part. Window
functions with `PARTITION BY` write their rows to temporary files by
partition and compute a few partitions at a time. A single group larger
than the memory (`array_agg` of every row), the rows of a single join
key or window partition that do not fit, joins without an equality and
windows without `PARTITION BY` do not spill, and a query's result must
fit: at the limit they fail.

```
scratchdb> SET GLOBAL memory_limit = '64MiB';
scratchdb> CREATE TABLE t AS SELECT generate_series AS x FROM generate_series(1, 1000000);
+---------+
|   count |
+---------+
| 1000000 |
+---------+
scratchdb> SELECT * FROM scratchdb_memory();
+--------------+----------+----------------+---------------+-----------+
| memory_limit |     used | used_by_tables | used_by_cache | available |
+--------------+----------+----------------+---------------+-----------+
|     67108864 | 12860878 |       12834624 |             0 |  54247986 |
+--------------+----------+----------------+---------------+-----------+
scratchdb> SET GLOBAL memory_limit = '4MiB';
Error [resources]: memory limit 4.0 MiB is below the 12.2 MiB that table data holds
Hint: drop tables or choose a larger value
scratchdb> SET GLOBAL memory_limit = '16MiB';
scratchdb> INSERT INTO t SELECT generate_series FROM generate_series(1, 10000000);
Error [resources]: memory limit exceeded
Hint: SET GLOBAL memory_limit raises it; SELECT * FROM scratchdb_memory() shows what uses memory
```

With a data directory, the column chunks queries read from tables'
files stay in memory for later queries: a cache of the bytes as stored
(compressed), shared by all sessions. It has no size of its own: it uses
the memory `memory_limit` leaves, counts in `used` (`used_by_cache`),
and gives memory back before any statement would fail or spill for it.
A chunk read a second time is protected, so one large scan does not push
out the data that is used again and again. `scratchdb_cache()` lists the
cached chunks, `scratchdb_cache_stats()` counts hits, misses and
evictions. Parquet files queried by path are not cached.

```
scratchdb> CREATE TABLE t AS SELECT generate_series AS x FROM generate_series(1, 1000000);
scratchdb> CHECKPOINT;
scratchdb> SELECT sum(x) FROM t;
scratchdb> SELECT sum(x) FROM t;
scratchdb> SELECT * FROM scratchdb_cache_stats();
+---------+---------+------+--------+-----------+
| entries |   bytes | hits | misses | evictions |
+---------+---------+------+--------+-----------+
|       9 | 4997404 |    9 |      9 |         0 |
+---------+---------+------+--------+-----------+
scratchdb> SELECT table_name, column_name, row_group, bytes, hits, segment FROM scratchdb_cache() LIMIT 3;
+------------+-------------+-----------+--------+------+-----------+
| table_name | column_name | row_group |  bytes | hits | segment   |
+------------+-------------+-----------+--------+------+-----------+
| t          | x           |         0 | 614133 |    1 | protected |
| t          | x           |         1 | 614057 |    1 | protected |
| t          | x           |         2 | 614068 |    1 | protected |
+------------+-------------+-----------+--------+------+-----------+
```

Temporary files go to `temp_directory`: by default `tmp` in the data
directory, or the operating system's temporary directory (`TMPDIR`, else
`/tmp`) for a database in memory. The directory is created when first
needed; the files have no names there and are gone when the statement
ends, also after a crash. `SET GLOBAL temp_directory = ''` turns
spilling off. `max_temp_directory_size` caps what the temporary files of
all statements hold together: a size (`'10GiB'`, `0` for nothing) or a
percentage of the disk space available to them, by default `90%`, as in
DuckDB. A query whose spill would pass it fails with `Error [resources]:
temporary files exceed max_temp_directory_size`, and its files are gone.

```
scratchdb> SET GLOBAL memory_limit = '16MiB';
scratchdb> SELECT x FROM (SELECT generate_series AS x FROM generate_series(1, 5000000)) ORDER BY x DESC LIMIT 3 OFFSET 4999997;
+---+
| x |
+---+
| 3 |
| 2 |
| 1 |
+---+
scratchdb> SET GLOBAL temp_directory = '';
scratchdb> SELECT x FROM (SELECT generate_series AS x FROM generate_series(1, 5000000)) ORDER BY x DESC LIMIT 3 OFFSET 4999997;
Error [resources]: memory limit exceeded
Hint: SET GLOBAL memory_limit raises it; SELECT * FROM scratchdb_memory() shows what uses memory
```

A config file sets defaults for these settings, and the data directory,
so that a setup lives in one file. It is TOML, each key a setting's
name. `--config <file>` (or `SCRATCHDB_CONFIG`) names it; without one,
`scratchdb.toml` in the data directory is read if it exists. `SET
GLOBAL` overrides the file's values, and `RESET GLOBAL` returns to them;
`--data-dir` and `SCRATCHDB_DATA_DIR` win over the file's `data_dir`,
whose relative path is taken from the file's directory (`data_dir =
":memory:"` holds the database in memory, also for `serve`). The server
password never goes into a config file: users and their passwords are
kept in the data directory (see "Users" below). A key that names
no setting, a value a setting does not accept or broken TOML stops
startup with an error naming the file and the line. The file is read
once, at start.

```toml
# /srv/scratchdb.toml
data_dir = "sales-db"
TimeZone = "Europe/Berlin"
checkpoint_threshold = "64MiB"
memory_limit = "8GiB"
```

```
$ scratchdb --config /srv/scratchdb.toml -c "SHOW ALL"
+-------------------------+-----------------------------+--------------+
| name                    | value                       | source       |
+-------------------------+-----------------------------+--------------+
| allow_plaintext         | NULL                        | default      |
| checkpoint_threshold    | 64.0 MiB                    | config file  |
| config_file             | /srv/scratchdb.toml         | command line |
| data_dir                | /srv/sales-db               | config file  |
| flight_port             | NULL                        | default      |
| listen                  | NULL                        | default      |
| max_temp_directory_size | 90% of available disk space | default      |
| memory_limit            | 8.0 GiB                     | config file  |
| temp_directory          | /srv/sales-db/tmp           | default      |
| TimeZone                | Europe/Berlin               | config file  |
+-------------------------+-----------------------------+--------------+
$ echo 'checkpoint_treshold = "1GB"' >> /srv/scratchdb.toml
$ scratchdb --config /srv/scratchdb.toml -c "SELECT 1"
Error [binding]: /srv/scratchdb.toml:6: unknown setting "checkpoint_treshold"
Hint: did you mean "checkpoint_threshold"?
```

Transactions group statements: `BEGIN` (or `START TRANSACTION`) opens
one, `COMMIT` (or `END`) makes all its changes visible to other sessions
at once, and `ROLLBACK` (or `ABORT`) discards them; outside a transaction
every statement commits on its own. A transaction reads the tables,
views and schemas as they were at its `BEGIN`, plus its own changes
(snapshot isolation), and `CREATE`/`DROP` are part of it. Inserts from
concurrent transactions never conflict, except on a duplicate key; other
clashes, such as two transactions deleting or updating rows of one table
or creating the same table, fail the later
`COMMIT` with `Error [conflict]`, and the transaction can be retried. A
statement that fails inside a transaction undoes only itself. `SET` and
`LOAD` are not undone by `ROLLBACK`, and a session that ends with a
transaction open rolls it back.

```
scratchdb> CREATE TABLE accounts (id INTEGER PRIMARY KEY, balance DECIMAL(10,2));
scratchdb> INSERT INTO accounts VALUES (1, 100), (2, 50);
scratchdb> BEGIN;
scratchdb> INSERT INTO accounts VALUES (3, 75);
scratchdb> CREATE TABLE audit AS SELECT id FROM accounts;
scratchdb> SELECT count(*) FROM accounts;
+----------+
| count(*) |
+----------+
|        3 |
+----------+

scratchdb> ROLLBACK;
scratchdb> SELECT count(*) FROM accounts;
+----------+
| count(*) |
+----------+
|        2 |
+----------+

scratchdb> SELECT * FROM audit;
Error [binding]: table "audit" does not exist
scratchdb> COMMIT;
Error [execution]: no transaction is open
Hint: BEGIN starts one
```

`COPY` writes a table, a view or a query's result to one file:
`COPY accounts TO 'accounts.parquet'` or `COPY (SELECT ...) TO 'out.csv'`.
The format comes from the extension (`.parquet`, `.csv`, `.json`,
`.jsonl`, `.ndjson`) or from `(FORMAT parquet|csv|json)`. CSV files get a
header line (`HEADER false` leaves it out) and `,` between fields
(`DELIMITER ';'`); JSON files hold one object per line, without the keys
of NULL values. An existing file is replaced only with `(OVERWRITE)`, and
a `COPY` that fails leaves no file behind, nor a partly written one.
Parquet files carry the columns' types and statistics, so scratchdb,
DuckDB and pyarrow read them back as they were; list columns cannot be
written to Parquet yet.

```
scratchdb> COPY accounts TO 'accounts.parquet';
+-------+
| count |
+-------+
|     2 |
+-------+

scratchdb> COPY (SELECT id, balance FROM accounts WHERE balance > 60) TO 'rich.csv' (DELIMITER ';');
+-------+
| count |
+-------+
|     1 |
+-------+

scratchdb> SELECT * FROM 'accounts.parquet';
+----+---------+
| id | balance |
+----+---------+
|  1 |  100.00 |
|  2 |   50.00 |
+----+---------+

scratchdb> COPY accounts TO 'accounts.parquet';
Error [io]: "accounts.parquet" already exists
Hint: add (OVERWRITE) to replace it
```

Binary strings are `BYTEA` (also `BLOB`, `VARBINARY`, `BINARY`), written
`X'AB01'` or cast from text (`'\xab01'::BYTEA` reads hex, other text its
UTF-8 bytes) and shown as PostgreSQL does, `\xab01`; they compare byte by
byte, concatenate with `||` and have a `length`.

`UUID` values are written as text (`'a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11'::UUID`,
in either case, with or without hyphens after groups of four digits or
braces) and shown in lower case, grouped 8-4-4-4-12. They compare, sort,
group and join in the order of their bytes; a quoted literal next to a
`UUID` becomes one, and they cast only to and from `VARCHAR`.

Extensions add scalar and aggregate functions from a shared library:
`LOAD '<path>'` loads an extension file (by convention `name.sdbx`; the path
is taken as written, relative to the working directory) into the database,
and its functions are then called like built-in ones (an aggregate also
with `DISTINCT`, `GROUP BY` and `HAVING`). An extension is locked to the scratchdb build
it was built for (its build id: the version for releases, otherwise version
and git commit); `LOAD` refuses any other with an error. Loading the same
file again does nothing, and a function name that already exists makes
`LOAD` fail. Extensions are written in Zig against the `scratchdb-extension`
module of this package (or in any language against its C boundary);
`tests/extensions/hello.zig` is the example, built with
`zig build test-extensions`:

```sh
cd zig-out/test-extensions
scratchdb -c "LOAD 'hello.sdbx'; SELECT hello('world')"
scratchdb -c "LOAD 'hello.sdbx'; SELECT longest(s) FROM (VALUES ('a'), ('ccc'), ('bb')) AS t(s)"
```

**Server.** `scratchdb serve` holds one database and serves it over
Arrow Flight SQL until Ctrl-C or SIGTERM, which close it as the CLI does
at its end. It needs `--data-dir` (or `SCRATCHDB_DATA_DIR`, or
`data_dir` in the config file) or `--memory`, so a server never loses
its data silently. It listens on 127.0.0.1, port 50051, unless
`--listen` says otherwise (`flight=0` picks a free port; also
`SCRATCHDB_LISTEN` or `listen` in the config file; other addresses under
"Beyond localhost" below). Clients sign in as
one of the database's users. On a database without users (a new data
directory, or `--memory`) `serve` creates the user `scratchdb` with the
password of `SCRATCHDB_PASSWORD`, or with one generated and printed:

```
$ scratchdb serve --memory --listen flight=0
listening on 127.0.0.1:62313 (Arrow Flight SQL)
connect: grpc://127.0.0.1:62313 (user scratchdb, password DhuFsomFIFJVLofYO4jnb7s2)
```

**Users.** Users are made, changed and dropped with SQL by an admin,
and kept in the data
directory, so the next start of `serve` on it signs in the same users
with the same passwords and ignores `SCRATCHDB_PASSWORD`:

```sql
CREATE USER alice PASSWORD 'correct horse';
ALTER USER alice PASSWORD 'battery staple';
SHOW USERS;                        -- alice, scratchdb
SELECT current_user;               -- the signed-in user (NULL in the local CLI)
DROP USER IF EXISTS alice;
```

Names match in any case (`ALICE` signs in as `alice`). Passwords are
stored only as Argon2id hashes; `information_schema.users` lists the
names, never a hash. User statements take effect at once, also inside a
transaction, which cannot roll them back. A dropped user's open sessions
go on; it cannot sign in again. Users can be made before a server runs,
with `scratchdb --data-dir <dir> -c "CREATE USER ... ADMIN"`; then `serve`
creates no `scratchdb`.

**Privileges and roles.** The local CLI may do everything, and so may
admins (`CREATE USER ... ADMIN`, `ALTER USER alice ADMIN`; the user
`serve` creates is one). Any other user starts with no privileges and
gets them by `GRANT`, directly or through roles. Who creates a table,
view or schema owns it, and only its owner or an admin drops, replaces
or grants it:

```sql
CREATE ROLE analysts;
GRANT analysts TO alice;
GRANT SELECT ON sales.orders TO analysts;     -- a table or view
GRANT SELECT, INSERT ON SCHEMA sales TO bob;  -- everything in it, also later
GRANT CREATE ON SCHEMA sales TO bob;          -- may create tables and views
GRANT SELECT ON sales.orders TO PUBLIC;       -- every user
REVOKE INSERT ON SCHEMA sales FROM bob;
SHOW GRANTS FOR alice;                         -- the grants made to alice by name
SHOW ROLES;
```

Privileges are `SELECT`, `INSERT`, `UPDATE` and `DELETE` on tables,
`SELECT` on views, `CREATE` on schemas and catalogs (`ON DATABASE`), and
`ALL`. A view reads its tables with its owner's privileges, so granting
a view exposes only what it selects. A refused statement fails with
`Error [permission]:` (gRPC `PERMISSION_DENIED`), and
`information_schema` lists only what the user may use. User and role
management, `SET GLOBAL`, `LOAD`, `ATTACH`, `DETACH` and `CHECKPOINT`
need an admin. Grants take effect at once, also inside a transaction,
and last as long as their object.

**Sessions and running statements.** `information_schema.sessions` lists
every open session (the local CLI's with protocol `local`, Flight SQL
clients with their user and address), `information_schema.queries` every
running statement with its text, the rows it produced so far and the
memory it holds. `KILL QUERY <id>` stops a statement (it fails with
`Error [cancelled]: the statement was cancelled by KILL`), `KILL SESSION
<id>` ends a session, rolling back its open transaction; its client gets
an error on its next call. Admins see and stop everything, other users
only their own sessions.

```sql
SELECT session_id, user_name, client_address, state FROM information_schema.sessions;
SELECT query_id, user_name, started_at, state, rows, memory, statement
FROM information_schema.queries
ORDER BY started_at;
KILL QUERY 42;
KILL SESSION 7;
```

**File access.** Users who are not admins read files (`FROM '<file>'`,
`read_parquet`) and write them (`COPY ... TO`) only in the directories an
admin opens; none are open by default:

```sql
SET GLOBAL file_read_directories = ['/data/lake', '/data/shared'];
SET GLOBAL file_write_directories = ['/data/exports'];
```

or in the config file, `file_read_directories = ["/data/lake"]`. Paths
are compared after resolving `..` and symbolic links, so a link inside an
open directory cannot lead out of it, and the files of the database
itself (data directories, temporary files) stay closed. Admins reach
every file, and a view of an admin over a file can be granted to anyone.

The CLI connects to a running server with `--connect` and the address
`serve` printed (`host:port` alone works too; the port defaults to
50051). `-c`, SQL from stdin and the interactive shell then run on the
server, and results print exactly as they do locally. The user is
`--user`, else `SCRATCHDB_USER`, else `scratchdb`; the password comes
from `--password`, else `SCRATCHDB_PASSWORD`, else a prompt that does not
echo it; one run is one server session, closed when the CLI ends:

```
$ scratchdb --connect grpc://127.0.0.1:62313 -c "SELECT 1 + 2 AS three"
Password for scratchdb at grpc://127.0.0.1:62313:
+-------+
| three |
+-------+
|     3 |
+-------+
```

This is also the way into a data directory while a server holds it: a
second `scratchdb --data-dir` on it fails with "in use", and its hint
names `--connect`.

**TLS.** With `--tls-cert <file>` and `--tls-key <file>` (or
`SCRATCHDB_TLS_CERT` and `SCRATCHDB_TLS_KEY`, or `tls_cert` and `tls_key`
in the config file, relative to it) the server speaks TLS 1.3 only, on
the same port, and no plaintext. The certificate file holds the
server's certificate first, then any intermediates (PEM); the key is an
unencrypted PEM key, P-256, P-384, RSA or Ed25519, in PKCS #8 (`BEGIN
PRIVATE KEY`) or SEC 1 (`BEGIN EC PRIVATE KEY`) form. Every fault (a
missing file, a key of another certificate, an encrypted key) stops the
start; an expired certificate only warns. `SHOW tls_cert` tells the file
in use. Clients connect with `grpc+tls://`; the CLI checks the
certificate against the system's trusted roots, or against the PEM file
of `--tls-ca` (or `SCRATCHDB_TLS_CA`), which is how a private
certificate authority's certificates are trusted, and there is no switch
to skip the check:

```
$ scratchdb serve --memory --listen flight=0 --tls-cert server.pem --tls-key server.key
listening on 127.0.0.1:51152 (Arrow Flight SQL over TLS)
connect: grpc+tls://127.0.0.1:51152 (user scratchdb, password DhuFsomFIFJVLofYO4jnb7s2)
$ scratchdb --connect grpc+tls://localhost:51152 --tls-ca ca.pem -c "SELECT 1 + 2 AS three"
Password for scratchdb at grpc+tls://localhost:51152:
+-------+
| three |
+-------+
|     3 |
+-------+
$ scratchdb --connect grpc+tls://localhost:51152 -c "SELECT 1"
Password for scratchdb at grpc+tls://localhost:51152:
Error [io]: cannot connect to grpc+tls://localhost:51152: the server's certificate is not trusted (issued by an authority that is not trusted)
```

Other clients need the same authority: ADBC takes its PEM text as
`db_kwargs["adbc.flight.sql.client_option.tls_root_certs"]` with a
`grpc+tls://` URI, the Flight SQL JDBC driver its path as
`useEncryption=true&tlsRootCerts=<file>`. `testdata/tls/` holds test
certificates (`ca.pem` and `server-ec.pem` with `server-ec.key`, for
`localhost` and `127.0.0.1`); they are public, so never use them for
anything but tests.

**Beyond localhost.** `--listen` takes a comma-separated list of
listeners, each an IP address and a port: `flight=0.0.0.0:50051` (every
IPv4 address of the machine), `flight=[::]:50051` (every IPv6 address,
and IPv4 too where the system allows), `flight=10.0.0.5:50051`,
`flight=[fd00::5]:6000`, `flight=localhost:6000`; a host without a port
takes 50051. Host names other than `localhost` are not accepted. An
address that is not a loopback address (`127.x.x.x`, `::1`) needs TLS,
since Flight SQL clients send their passwords with every sign-in;
without a certificate `serve` refuses to start:

```
$ scratchdb serve --memory --listen flight=0.0.0.0:0
scratchdb serve: --listen: flight=0.0.0.0:0 listens beyond localhost without TLS, so passwords would travel in clear text; give a certificate and key (--tls-cert and --tls-key), or --allow-plaintext for a trusted network or a TLS proxy in front
$ scratchdb serve --memory --listen flight=0.0.0.0:0 --tls-cert server.pem --tls-key server.key
listening on 0.0.0.0:57809 (Arrow Flight SQL over TLS)
connect: grpc+tls://127.0.0.1:57809 (user scratchdb, password RKFEydXya6qQmwkIKbRgtXtp)
```

`--allow-plaintext` (or `SCRATCHDB_ALLOW_PLAINTEXT=true`, or
`allow_plaintext = true` in the config file) allows plaintext for a
trusted network or a TLS proxy in front, with a warning per listener:

```
$ scratchdb serve --memory --listen 'flight=0.0.0.0:0,flight=[::]:0' --allow-plaintext
warning: flight=0.0.0.0:0 listens without TLS: passwords and data travel in clear text
warning: flight=[::]:0 listens without TLS: passwords and data travel in clear text
listening on 0.0.0.0:57804 (Arrow Flight SQL)
listening on [::]:57805 (Arrow Flight SQL)
connect: grpc://127.0.0.1:57804 (user scratchdb, password IOxqtiYHbNI2Fr1mf3l1x2FM)
```

`SHOW listen` lists the listeners, `SHOW allow_plaintext` whether
plaintext was allowed.

**Limits.** The server ends what clients leave behind and slows down
password guessing, with four global settings (`SET GLOBAL`, or the config
file) that are on by default:

| Setting | Default | What it does |
|---|---|---|
| `ticket_timeout` | `5min` | a result fetched with `GetFlightInfo` but never read with `DoGet` is dropped |
| `stream_timeout` | `5min` | a result whose client stops reading is reset and its statement stops |
| `idle_session_timeout` | `1h` | a session without a call ends; its open transaction is rolled back |
| `max_sessions` | `100` | a sign-in beyond this many sessions fails with `RESOURCE_EXHAUSTED` |

A timeout of `0` turns it off. A client's `grpc-timeout` deadline stops
its statement like `statement_timeout` (gRPC `DEADLINE_EXCEEDED`), and
`CancelFlightInfo` drops a ticket or stops its stream. After three failed
sign-ins from an address within 10 minutes, every further attempt from
it waits first: 1 second, then twice as long after each failure, at most
30 seconds; a successful sign-in resets it. No user is ever locked out.
At most four passwords are checked at once.

```
scratchdb> SELECT name, value, scope FROM information_schema.settings
       ... WHERE name IN ('ticket_timeout', 'stream_timeout', 'idle_session_timeout', 'max_sessions')
       ... ORDER BY name;
+----------------------+-------+--------+
| name                 | value | scope  |
+----------------------+-------+--------+
| idle_session_timeout | 1h    | global |
| max_sessions         | 100   | global |
| stream_timeout       | 5min  | global |
| ticket_timeout       | 5min  | global |
+----------------------+-------+--------+
scratchdb> SET GLOBAL idle_session_timeout = '15min';
scratchdb> SET GLOBAL max_sessions = 0;
Error [type]: invalid value for max_sessions: "0"
Hint: a number of sessions from 1 to 1000000
```

Each login is a session of its own (its settings, its transaction);
tables, views and `SET GLOBAL` are shared. Results arrive as Arrow
batches, errors as gRPC status with the `Error [<category>]:` text, and
`SHOW flight_port` tells the port. With ADBC from Python
(`pip install adbc-driver-flightsql pyarrow`):

```python
import adbc_driver_flightsql.dbapi as flight_sql

with flight_sql.connect(
    "grpc://127.0.0.1:62313",
    db_kwargs={"username": "scratchdb", "password": "DhuFsomFIFJVLofYO4jnb7s2"},
) as conn:
    with conn.cursor() as cur:
        cur.execute("SELECT name, age FROM 'testdata/people.parquet' ORDER BY name")
        print(cur.fetchall())  # [('alice', 34), ('bob', None), ('carol', 27)]
```

`LOAD` is refused on a server (any client with the password could load
native code into it). Statement updates report the rows they changed,
and prepared statements take parameters (`?` or `$1`) bound as Arrow
values, so ADBC's `cursor.execute(sql, params)` and `executemany` and the
Flight SQL JDBC driver's `Statement` and `PreparedStatement` work:

```python
with conn.cursor() as cur:
    cur.execute("CREATE TABLE p (id INTEGER, name VARCHAR)")
    cur.executemany("INSERT INTO p VALUES (?, ?)", [(1, "alice"), (2, "bob")])
    cur.execute("SELECT name FROM p WHERE id = ?", (2,))
    print(cur.fetchall())  # [('bob',)]
```

Clients' metadata calls work too: ADBC's `adbc_get_objects`,
`adbc_get_table_schema` and `adbc_get_table_types`, and the JDBC driver's
`DatabaseMetaData` (`getCatalogs`, `getSchemas`, `getTables`,
`getColumns`, `getPrimaryKeys`, `getTypeInfo`). They show what
`information_schema` shows, attached catalogs included, and the tables of
`information_schema` as `SYSTEM TABLE`:

```python
tables = conn.adbc_get_objects(depth="tables", db_schema_filter="public").read_all()
print(conn.adbc_get_table_schema("p"))  # id: int32, name: string
```

Bulk ingest loads Arrow tables in one call: ADBC's `adbc_ingest` with the
modes `create`, `append`, `replace` and `create_append`. Columns are matched
by name (the spelling is kept, as in a quoted SQL name), values are cast to
an existing table's types, and nested Arrow types become lists, arrays,
structs and maps. An ingest is one statement: it changes nothing when it
fails, and inside `BEGIN` it belongs to the open transaction.

```python
import pyarrow as pa
t = pa.table({"id": [1, 2, 3], "tags": [["a"], [], ["b", "c"]]})
with conn.cursor() as cur:
    print(cur.adbc_ingest("events", t, mode="create"))  # 3
    cur.execute("SELECT id, tags FROM events WHERE len(tags) > 0")
    print(cur.fetchall())  # [(1, ['a']), (3, ['b', 'c'])]
```

Output formats are `table` (default),
`csv` and `json`; errors go to stderr as `Error [<category>]: <message>`, with
a `Hint:` line when there is one. Exit codes: 0 success, 1 a statement
failed, 2 a usage error.

The types are `BOOLEAN`, `TINYINT` (`INT1`), `SMALLINT` (`INT2`),
`INTEGER` (`INT`, `INT4`), `BIGINT` (`INT8`), `REAL` (`FLOAT4`, `FLOAT(1)`
to `FLOAT(24)`), `DOUBLE` (`DOUBLE PRECISION`, `FLOAT8`, `FLOAT`,
`FLOAT(25)` to `FLOAT(53)`), `DECIMAL(p,s)` (`NUMERIC`), `VARCHAR`
(`TEXT`, `STRING`), `DATE`, `TIME`, `TIMESTAMP` (`DATETIME`),
`TIMESTAMP WITH TIME ZONE` (`TIMESTAMPTZ`: an instant, shown in the
session's time zone) and `INTERVAL`; `typeof(x)` names a value's type. Dates and
timestamps hold the years 1 to 9999 with microsecond precision; intervals
keep months, days and microseconds apart and compare by length (a month as
30 days). There are no unsigned
types (as in PostgreSQL; DuckDB has them), and plain `FLOAT` is `DOUBLE`
(as in PostgreSQL; DuckDB reads it as `REAL`).

The SQL dialect aims to do what people and agents expect:
- decimal literals are exact: `0.1 + 0.2 = 0.3` is true;
- `/` never truncates (`7 / 2` is `3.500000`, a decimal); `//` is integer
  division (`7 // 2` is `3`);
- integer arithmetic is 64-bit, so 8- to 32-bit columns do not overflow
  at their width; arithmetic with a `REAL` is done in `DOUBLE` and gives
  `DOUBLE` (PostgreSQL keeps `REAL + REAL` as `REAL`), so
  `CAST(1.1 AS REAL) = 1.1` is false, as in PostgreSQL, while
  `CAST(1.1 AS REAL) = '1.1'` is true;
- division by zero and overflow are errors whose hint says how to avoid
  them (`x / NULLIF(y, 0)`);
- quoted literals adapt to their context (`1 = '1'`, `1 + '5'`,
  `WHERE d >= '2024-01-01'`), while values of different types never
  convert silently;
- dates and times are written `DATE '2024-01-15'`, `TIME '10:30'`,
  `TIMESTAMP '2024-01-15 10:30:00'`, intervals `INTERVAL '1 year 2 months
  3 days'`, `INTERVAL '3' DAY` or `INTERVAL (n * 2) HOUR`; text is read in
  ISO forms only, and a time zone in it is an error (its hint points to
  `TIMESTAMPTZ`);
- instants are written `TIMESTAMPTZ '2024-07-01 12:00:00+02'` (also `Z`,
  `-05:30` or a zone name such as `Europe/Berlin`; without one, the
  session's zone) and shown in the session's time zone, which `SET
  TimeZone = 'Europe/Berlin'` (or `SET TIME ZONE ...`) changes, `RESET
  TimeZone` and `SHOW TimeZone` read back, and `current_setting('TimeZone')`
  returns. The binary starts in the operating system's zone (`TZ`, else
  `/etc/localtime`), zone names come from the system's zoneinfo
  (`/usr/share/zoneinfo`, or `TZDIR`), and offsets like `'+02:00'` are east
  of UTC as in ISO 8601 (PostgreSQL reads them as POSIX zones, west);
  a local time a daylight-saving change skips moves forward, a repeated one
  is the later instant;
- `ts AT TIME ZONE 'Asia/Tokyo'` turns a `TIMESTAMP` into the instant of
  that local time there and an instant into its local time there (`AT
  LOCAL`: the session's zone; also `timezone(zone, ts)`), `tstz + INTERVAL
  '1 day'` keeps the wall-clock time across daylight-saving changes,
  `tstz - tstz` is the elapsed time, and `EXTRACT`, `date_trunc` and
  `make_timestamptz` work in the session's zone; `now()` and
  `current_timestamp`, `localtimestamp` and `current_date` are the
  statement's start;
- `date + 1` is a `DATE`, `date - date` the number of days, `ts + INTERVAL
  '1 month'` keeps the day of the month where it can (`2024-01-31` plus a
  month is `2024-02-29`), `ts - ts` is an `INTERVAL`, and a result outside
  the years 1 to 9999 is an error; `EXTRACT(year FROM d)`, `date_part`,
  `date_trunc('month', ts)`, `make_date`, `make_time` and `make_timestamp`
  work on them, and `RANGE BETWEEN INTERVAL '7 days' PRECEDING AND CURRENT
  ROW` frames windows by time; `date_diff('month', a, b)` counts the
  month boundaries between two values, `age(b, a)` is the difference in
  years, months and days (`age(d)`: from today), and `last_day`,
  `dayname`, `monthname`, `epoch`, `to_timestamp(seconds)`, `date_add`
  and `make_interval(years, months, weeks, days, hours, mins, secs)` fill
  in the rest;
- names match case-insensitively and keep their spelling
  (`SELECT customerid` finds `CustomerID`);
- `ORDER BY` puts NULLs last in both directions (`NULLS FIRST` changes
  that), sorts strings by code point, and takes positions (`ORDER BY 2`),
  output names, or expressions that may use select-list aliases
  (`SELECT price * qty AS revenue ... ORDER BY revenue / 1000 DESC`);
- `LIMIT n OFFSET m` (in either order) and the standard `OFFSET m ROWS
  FETCH FIRST n ROWS ONLY` take constant expressions; MySQL's `LIMIT m, n`
  is an error whose hint shows the `OFFSET` form;
- `x BETWEEN a AND b` includes both bounds, and `x IN (...)` compares like
  `=`; `SELECT DISTINCT` treats NULLs as equal;
- `sum` widens so that it does not overflow (`sum` of a `BIGINT` column is
  `DECIMAL(38,0)`), `avg` is `DOUBLE`, `min`/`max` also take strings,
  booleans, dates, times, instants and intervals, and `sum`/`avg` take
  intervals;
- `GROUP BY` takes positions (`GROUP BY 1`), select-list aliases and
  expressions; `HAVING` may use select-list aliases (`HAVING n > 1` with
  `count(*) AS n`); a column that is neither grouped nor aggregated is an
  error that names it;
- `GROUP BY GROUPING SETS ((a, b), (a), ())`, `ROLLUP (a, b)` and `CUBE
  (a, b)` return subtotals and totals in one pass over the input; a key
  outside a row's set is NULL there, and `grouping(a, b)` (an `INTEGER`
  bit mask, as in PostgreSQL) tells such a NULL from one in the data;
  `GROUP BY a, ROLLUP (b)` combines the elements by cross product; at most
  4096 sets (as in PostgreSQL); `rollup`, `cube`, `grouping` and `sets`
  stay usable as names;
- `count(*) FILTER (WHERE x > 5)` aggregates only the rows where the
  condition is true, also with `DISTINCT`, in window functions and with
  aggregates from extensions; the condition must be `BOOLEAN` (as in
  PostgreSQL; DuckDB also takes `FILTER (WHERE 1)`);
- `GROUP BY ALL` groups by every select-list item that uses a column and
  no aggregate (DuckDB's rule; without such an item it is no `GROUP BY`),
  and `ORDER BY ALL [DESC]` sorts by every output column from left to
  right (as in DuckDB; PostgreSQL has neither); a column only `HAVING` uses
  is not added as a key (DuckDB adds it, ClickHouse does not);
- joins match a pair only when the condition is true, so NULL keys never
  match; `USING (k)` merges `k` into one column (`l.k` and `r.k` stay
  addressable); `NATURAL JOIN` of tables without a shared column name is
  an error that suggests `CROSS JOIN`, not a silent cross product; in
  `FROM a, b JOIN c ON ...` the condition may also use `a`, as DuckDB and
  SQLite allow; the same alias twice in one `FROM` is an error;
- `UNION`, `INTERSECT` and `EXCEPT` remove duplicate rows (NULLs count as
  equal), with `ALL` they keep them as multisets; `INTERSECT` binds tighter
  than the others, and parentheses group, also around an operand with its
  own `ORDER BY` or `LIMIT`; columns take the first operand's names and a
  common type as `VALUES` columns do, so `SELECT 1 UNION SELECT 'x'` is an
  error, not text (as in PostgreSQL; DuckDB returns `VARCHAR`); `ORDER BY`
  after the last operand takes output names, positions and expressions
  over them (`ORDER BY lower(name)`, as in DuckDB; PostgreSQL takes only
  names and positions); `UNION [ALL] BY NAME` matches columns by name and
  fills a missing one with NULL (DuckDB's spelling); `MINUS` is not a
  synonym for `EXCEPT`;
- `WITH` names queries for the rest of the statement; a CTE used more than
  once runs once (`MATERIALIZED` and `NOT MATERIALIZED` decide it
  explicitly); `WITH RECURSIVE` runs `starting part UNION [ALL] recursive
  part`, the recursive part again and again over the rows its last run
  added, until a run adds none (`UNION` drops rows seen before, so cycles
  in graph data end); the recursive part may read the CTE anywhere in
  `FROM` (several times, in joins, under aggregates, as in DuckDB; not in
  a subquery in an expression); its values convert to the starting
  part's column types only without loss (a decimal column takes 38
  digits), else the error asks for a `CAST`; after 1,000,000 runs that
  still add rows the query fails, and an outer `LIMIT` stops a recursion
  early; a scalar subquery that returns more than one row is an
  error whose hint suggests `LIMIT 1` or an aggregate; `x NOT IN
  (subquery)` follows the standard, so a NULL in the subquery makes it
  NULL, never true;
- each subquery runs at most once per statement, and only when a row
  needs it: in `CASE WHEN x > 5 THEN (SELECT ...) ELSE 0 END` the
  subquery does not run if no row has `x > 5` (PostgreSQL and DuckDB run
  it first, and fail if it fails);
- a correlated subquery is evaluated only for the outer values of the
  rows that reach it, as in PostgreSQL (DuckDB evaluates it for all outer
  values first and can fail where PostgreSQL does not); it is never run
  once per row, but rewritten into joins and aggregations over the
  distinct outer values; `count(*)` over no matching rows is `0`; an
  aggregate of outer columns only, such as `(SELECT sum(o.x))`, belongs to
  the outer query, as the standard says;
- `LIMIT` and `OFFSET` cannot reference the query around them (as in
  DuckDB; PostgreSQL allows it), but `ORDER BY ... LIMIT 1` works per
  outer row;
- a derived table that references an earlier `FROM` item needs `LATERAL`
  (as in PostgreSQL); `lateral` is still usable as a name; a `LATERAL`
  derived table on the right of a `RIGHT` or `FULL` join may reference
  nothing, not even items before a comma (PostgreSQL and DuckDB allow
  those);
- window functions run after `WHERE`, `GROUP BY` and `HAVING`, so
  `rank() OVER (ORDER BY sum(x) DESC)` ranks groups; without a frame
  clause, an aggregate with `OVER` covers the whole partition, or with a
  window `ORDER BY` the rows up to the current row's last peer; a frame
  (`avg(x) OVER (ORDER BY d ROWS 6 PRECEDING)`, `RANGE BETWEEN 1.5
  PRECEDING AND CURRENT ROW`, `GROUPS ... EXCLUDE TIES`) takes constant
  offsets only, as in PostgreSQL (DuckDB also takes column references); a
  `RANGE` offset may be a decimal over an integer key (as in DuckDB;
  PostgreSQL refuses it); the window `ORDER BY` puts NULLs last
  in both directions, like `ORDER BY` (as in DuckDB; PostgreSQL puts them
  first for `DESC`); `DISTINCT` works in window aggregates over every
  frame, sliding ones included (as in DuckDB; PostgreSQL refuses it);
  `IGNORE NULLS` is written either after the call (`lag(x) IGNORE NULLS
  OVER w`, the standard's place) or after the last argument (`lag(x
  IGNORE NULLS) OVER w`, DuckDB's); `n` of `ntile(n)` and `nth_value(x,
  n)` is read per row (as in DuckDB; PostgreSQL takes `ntile`'s from the
  partition's first row); `lag(x, 1, 1.5)` over an integer `x` is typed
  like `coalesce(x, 1.5)` (as in PostgreSQL; DuckDB converts the default to
  `x`'s type); a bare name in `PARTITION BY` or the window `ORDER BY` is an
  input column, else an earlier select-list alias (as in DuckDB;
  PostgreSQL refuses aliases there); `over` is a reserved word, so
  `SELECT 1 over` is an error (write `AS "over"`).

- How we work and test: [AGENTS.md](AGENTS.md)
- What the Zig engine does today: [openspec/specs/](openspec/specs/)
- What it is heading for: [openspec/reference/](openspec/reference/)
- What's in flight: [openspec/changes/](openspec/changes/)
- What's next: [ROADMAP.md](ROADMAP.md)

Building needs Zig 0.17.1 (`brew install zig`).

```sh
zig build -l                                  # list tasks
zig build test                                # run tests
zig build check                               # full verification gate
zig build dist                                # release binaries for every target
zig build -Doptimize=small --prefix ~/.local  # install scratchdb to ~/.local/bin
```
