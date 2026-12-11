## MODIFIED Requirements

### Requirement: Tables read from their files
With a data directory, the rows of a table that a checkpoint wrote SHALL
NOT be held in memory once the checkpoint has written its catalog file:
queries SHALL read them from the table's Parquet data files, reading only
the column chunks they use and skipping row groups whose statistics show
that no row can pass the query's filter. The rows of a load file (see
"Streaming loads") SHALL be read in the same way from the moment its
statement has written it. Opening a data directory SHALL read each data
file's footer, but none of its columns, key columns included (see "Keys
of stored rows"). Other rows committed since
the last checkpoint SHALL be held in memory until the next checkpoint
writes them. Query results, declared types and constraints
SHALL be the same as for rows held in memory, and row order SHALL be the
same before and after reopening. `DELETE`, `UPDATE`, `MERGE` and `INSERT ... ON
CONFLICT` SHALL work on such rows as on any other, reading what they
need from the files, without holding the rows they keep: a deleted row is
marked deleted (one bit per row of the changed part of a data file), and
the new version of a changed row is a new row. A row of a data file that
`UPDATE`, `MERGE` or `INSERT ... ON CONFLICT DO UPDATE` changes SHALL
move after the table's other rows (decided 2026-12-10: a checkpoint adds
new rows after the rows of the table's data files; PostgreSQL also may
move an updated row, as its `UPDATE` writes a new tuple wherever there is
room, from documentation; DuckDB and SQLite keep it in place, tested);
rows held in memory keep their place. The write-ahead log SHALL record
such a change without the rows it keeps.

A transaction SHALL keep reading the rows of its snapshot even when
later checkpoints rewrote or dropped the files that hold them (see
"Cleanup of table files"). A data file that is missing or cannot be read
when a query needs it SHALL fail the query with category `io` and a
message containing the file's path; the database keeps working.

DuckDB reads its tables from its database file through a buffer manager,
and an Iceberg reader (pyiceberg, Spark) reads data files per query
(from documentation); PostgreSQL reads tables through its shared buffers.

#### Scenario: Checkpointed rows are read from the files
- **WHEN** with a data directory, `CREATE TABLE t AS SELECT generate_series AS x FROM generate_series(1, 1000000)` and `CHECKPOINT` are executed, and `SELECT count(*), sum(x), min(x), max(x) FROM t` and `SELECT used_by_tables < 1048576 FROM scratchdb_memory()` are executed
- **THEN** the results are `(1000000, 500000500000, 1, 1000000)` and `true`

#### Scenario: Opening reads no rows
- **WHEN** after that, the database is closed and opened again, and the same two queries are executed
- **THEN** the results are the same

#### Scenario: Rows since the last checkpoint
- **WHEN** after that, `INSERT INTO t SELECT generate_series FROM generate_series(1000001, 1000100)` and `SELECT x FROM t LIMIT 3 OFFSET 999998` are executed
- **THEN** the rows are `999999`, `1000000`, `1000001` in this order, and `SELECT count(*) FROM t` returns `1000100`

#### Scenario: Declared types without reopening
- **WHEN** with a data directory, the table `v` of "Declared types after a checkpoint" is created and `CHECKPOINT` is executed, and `SELECT typeof(ti), typeof(si), typeof(iv), * FROM v` is executed in a session whose time zone is `UTC` without reopening
- **THEN** the types are `TINYINT`, `SMALLINT` and `INTERVAL`, and the rows equal those before the checkpoint, the row of NULLs included

#### Scenario: Changes to checkpointed rows
- **WHEN** with a data directory, `CREATE TABLE k (id INTEGER PRIMARY KEY, v VARCHAR)`, `INSERT INTO k VALUES (1, 'a'), (2, 'b'), (3, 'c')` and `CHECKPOINT` are executed, then `UPDATE k SET v = 'B' WHERE id = 2`, `DELETE FROM k WHERE id = 1`, `INSERT INTO k VALUES (4, 'd') ON CONFLICT (id) DO UPDATE SET v = 'D'`, `INSERT INTO k VALUES (3, 'x') ON CONFLICT (id) DO UPDATE SET v = 'C'` and `INSERT INTO k VALUES (2, 'y')` are executed
- **THEN** the last insert fails with category `constraint`, and `SELECT id, v FROM k` returns `(2, 'B')`, `(4, 'd')`, `(3, 'C')` in this order, before and after the database is closed and opened again

#### Scenario: Deletes of checkpointed rows hold no rows
- **WHEN** with a data directory, `CREATE TABLE z AS SELECT generate_series AS x FROM generate_series(1, 1000000)` and `CHECKPOINT` are executed, then `DELETE FROM z WHERE x % 10 = 0` and `UPDATE z SET x = -x WHERE x <= 3`, and `SELECT used_by_tables < 1048576 FROM scratchdb_memory()`, `SELECT count(*), sum(x) FROM z` and `SELECT x FROM z LIMIT 2 OFFSET 899998` are executed
- **THEN** the results are `true`, `(900000, 449999999988)` and the rows `-2`, `-3` in this order; the size of `scratchdb.wal` stays below 1 MiB; and after a `CHECKPOINT`, the database is closed and opened again, the same queries return the same results

#### Scenario: A transaction keeps its snapshot across checkpoints
- **WHEN** with a data directory, `CREATE TABLE s AS SELECT generate_series AS x FROM generate_series(1, 3)` and `CHECKPOINT` are executed, session `a` executes `BEGIN` and `SELECT sum(x) FROM s`, session `b` executes `DELETE FROM s WHERE x = 1`, `CHECKPOINT`, `INSERT INTO s VALUES (10)`, `CHECKPOINT`, `DELETE FROM s WHERE x = 2` and `CHECKPOINT`, and session `a` executes `SELECT sum(x) FROM s`
- **THEN** both of session `a`'s results are `6`, and `SELECT sum(x) FROM s` in session `b` returns `13`

#### Scenario: A data file missing under a running database
- **WHEN** with a data directory, `CREATE TABLE m AS SELECT 1 AS x` and `CHECKPOINT` are executed, the table's data file is deleted by another process, and `SELECT x FROM m` is executed
- **THEN** the query fails with category `io` and a message containing the data file's path, and `SELECT 1` succeeds

## ADDED Requirements

### Requirement: Keys of stored rows
With a data directory, `PRIMARY KEY` and `UNIQUE` keys SHALL be enforced
as for rows held in memory (same statements refused, category
`constraint`, a message containing `duplicate key`), but the keys of rows
read from data files (rows a checkpoint wrote, rows of load files) SHALL
NOT be held in memory: a statement that adds keys SHALL check them
against those rows by reading the key columns of the data files, skipping
row groups whose statistics show that none of the new keys can be there.
Only the keys of rows held in memory, and the keys a transaction adds
until it commits, SHALL be held. A checkpoint SHALL release the keys of
the rows it wrote, and opening a data directory SHALL hold no keys of
stored rows. A `DELETE` SHALL NOT read key columns. A commit SHALL also
check the transaction's new keys against rows other transactions
committed after it began, also when a checkpoint stored them since.
Decided 2026-12-11 for step 14.5.2: no key index on disk; PostgreSQL
keeps a B-tree on disk, DuckDB an ART index in its database file,
Snowflake and BigQuery do not enforce keys (from documentation).

#### Scenario: A checkpointed key is refused
- **WHEN** with a data directory, `CREATE TABLE k (id BIGINT PRIMARY KEY, v VARCHAR)`, `INSERT INTO k SELECT generate_series, 'v' FROM generate_series(1, 100000)` and `CHECKPOINT` are executed, and `INSERT INTO k VALUES (500, 'x')` and `INSERT INTO k VALUES (100001, 'y'), (100002, 'z')` are executed
- **THEN** the first insert fails with category `constraint` and a message containing `duplicate key`, the second returns `count = 2`, and `SELECT count(*) FROM k` returns `100002`, before and after the database is closed and opened again

#### Scenario: Keys of checkpointed rows hold no memory
- **WHEN** with a data directory, `CREATE TABLE p (id BIGINT PRIMARY KEY)` and ten statements `INSERT INTO p SELECT generate_series FROM generate_series(<100000 k + 1>, <100000 (k + 1)>)` (for k = 0 to 9) are executed, `SELECT used_by_tables >= 8000000 FROM scratchdb_memory()` is read, then `CHECKPOINT` is executed and `SELECT used_by_tables < 1048576 FROM scratchdb_memory()` is read
- **THEN** both results are `true`, also the second after the database is closed and opened again, and `INSERT INTO p VALUES (999999)` then fails with category `constraint`

#### Scenario: Deleted and changed stored keys are free
- **WHEN** with a data directory, `CREATE TABLE d (id INTEGER PRIMARY KEY, v VARCHAR)`, `INSERT INTO d VALUES (1, 'a'), (2, 'b'), (3, 'c')` and `CHECKPOINT` are executed, then `DELETE FROM d WHERE id = 1`, `UPDATE d SET id = 20 WHERE id = 2`, `INSERT INTO d VALUES (1, 'A'), (2, 'B')` and `UPDATE d SET id = 3 WHERE id = 20` are executed
- **THEN** the inserts return `count = 2`, the last update fails with category `constraint`, and `SELECT id, v FROM d ORDER BY id` returns `(1, 'A')`, `(2, 'B')`, `(3, 'c')`, `(20, 'b')`

#### Scenario: Upserts and MERGE against stored keys
- **WHEN** with a data directory, `CREATE TABLE u (id INTEGER PRIMARY KEY, n INTEGER UNIQUE)`, `INSERT INTO u VALUES (1, 10), (2, 20)` and `CHECKPOINT` are executed, then `INSERT INTO u VALUES (2, 99), (3, 30) ON CONFLICT DO NOTHING`, `INSERT INTO u VALUES (4, 10) ON CONFLICT (id) DO UPDATE SET n = 0` and `MERGE INTO u USING (SELECT 5 AS id, 20 AS n) s ON u.id = s.id WHEN NOT MATCHED THEN INSERT VALUES (s.id, s.n)` are executed
- **THEN** the first returns `count = 1`, the second and the `MERGE` fail with category `constraint`, and `SELECT id, n FROM u ORDER BY id` returns `(1, 10)`, `(2, 20)`, `(3, 30)`

#### Scenario: NULLs in stored UNIQUE keys
- **WHEN** with a data directory, `CREATE TABLE n (a INTEGER, b INTEGER, UNIQUE (a, b))`, `INSERT INTO n VALUES (1, NULL), (1, 2)` and `CHECKPOINT` are executed, then `INSERT INTO n VALUES (1, NULL)` and `INSERT INTO n VALUES (1, 2)` are executed
- **THEN** the first returns `count = 1`, the second fails with category `constraint`

#### Scenario: Loads into a table with a key
- **WHEN** with a data directory, `CREATE TABLE l (id BIGINT PRIMARY KEY)`, `INSERT INTO l SELECT generate_series FROM generate_series(1, 200000)` (a load) are executed, then `INSERT INTO l VALUES (150000)`, `INSERT INTO l SELECT generate_series FROM generate_series(199990, 400000)` and `INSERT INTO l SELECT generate_series FROM generate_series(200001, 400000)` are executed
- **THEN** the first two fail with category `constraint`, the third returns `count = 200000`, `SELECT count(*), sum(id) FROM l` returns `(400000, 80000200000)`, and `SELECT used_by_tables < 1048576 FROM scratchdb_memory()` returns `true`

#### Scenario: A concurrent commit stored by a checkpoint
- **WHEN** with a data directory, `CREATE TABLE c (id INTEGER PRIMARY KEY)` is executed, session `a` executes `BEGIN` and `INSERT INTO c VALUES (1)`, session `b` executes `INSERT INTO c VALUES (1)` and `CHECKPOINT`, and session `a` executes `COMMIT`
- **THEN** the commit fails with category `constraint`, and `SELECT count(*) FROM c` returns `1`

#### Scenario: A concurrent commit against a transaction's load
- **WHEN** with a data directory, `CREATE TABLE cl (id BIGINT PRIMARY KEY)` is executed, session `a` executes `BEGIN`, `INSERT INTO cl SELECT generate_series FROM generate_series(1, 200000)` (a load) and `DELETE FROM cl WHERE id = 1`, session `b` executes `INSERT INTO cl VALUES (150000)`, and session `a` executes `COMMIT`
- **THEN** the commit fails with category `constraint`, and `SELECT count(*) FROM cl` returns `1`

#### Scenario: Inserts read only the row groups of their keys
- **WHEN** with a data directory, `CREATE TABLE r (id BIGINT PRIMARY KEY)`, `INSERT INTO r SELECT generate_series FROM generate_series(0, 299999)` (three row groups) and `CHECKPOINT` are executed, and `INSERT INTO r VALUES (300000)` and `INSERT INTO r VALUES (5)` are executed
- **THEN** the first insert succeeds without reading a row group of the table's data file; the second fails with category `constraint` after reading one
