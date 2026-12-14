## ADDED Requirements

### Requirement: Table files written on several threads
Load files SHALL be encoded on up to as many threads as the session's
setting `threads` says (the files of `INSERT` and `CREATE TABLE ... AS`
in "Streaming loads"), and the data files a checkpoint writes on up to
as many as the database-wide value of `threads` says (`SET GLOBAL
threads`, else the config file, else the default; a session's own `SET
threads` does not apply to checkpoints, which also run after commits
and at close). A table's rows, their order and its files' row groups
SHALL NOT depend on the number of threads. Under a memory limit, a load
or checkpoint that succeeds with one thread SHALL succeed with several.

#### Scenario: A load and a checkpoint on several threads
- **WHEN** a database with a data directory executes `SET GLOBAL threads = 4`, `CREATE TABLE t AS SELECT x, 'v' || (x % 1000) AS s FROM generate_series(1, 300000) AS g(x)`, `CHECKPOINT`, is opened again, and `SELECT x FROM t WHERE x % 50000 = 7` and `SELECT count(*), sum(x), count(DISTINCT s) FROM t` are executed
- **THEN** the first query returns `7`, `50007`, `100007`, `150007`, `200007`, `250007` in this order and the second `(300000, 45000150000, 1000)`

#### Scenario: The same table files at any number of threads
- **WHEN** two databases with data directories execute `CREATE TABLE t AS SELECT x, 'v' || (x % 1000) AS s FROM generate_series(1, 300000) AS g(x)`, `CREATE TABLE h AS SELECT x FROM generate_series(1, 100000) AS g(x)`, `INSERT INTO h SELECT x FROM generate_series(100001, 200000) AS g(x)` and `CHECKPOINT`, one with `SET GLOBAL threads = 1` and one with `SET GLOBAL threads = 4` before
- **THEN** the load files of `t` the two databases wrote have the same bytes, and so do the data files of `t` and of `h` (whose rows were held in memory until the checkpoint)

#### Scenario: A load on several threads under a memory limit
- **WHEN** a database with a data directory executes `SET GLOBAL memory_limit = '16MiB'`, `SET threads = 4`, `CREATE TABLE big (x BIGINT)` and `INSERT INTO big SELECT generate_series FROM generate_series(1, 4000000)`
- **THEN** the insert returns `4000000`, and `SELECT count(*), sum(x) FROM big` returns `(4000000, 8000002000000)`
