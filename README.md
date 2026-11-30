# scratchdb

A relational, in-memory, columnar SQL database for analytics, written in Rust.
Reads Parquet files natively.

- How we work and test: [AGENTS.md](AGENTS.md)
- What the system does: [openspec/specs/](openspec/specs/)
- What's in flight: [openspec/changes/](openspec/changes/)
- What's next: [ROADMAP.md](ROADMAP.md)

```sh
scratchdb -c "SELECT name, age FROM 'testdata/people.parquet' WHERE age > 30"
scratchdb -c "COPY (SELECT * FROM 'testdata/people.parquet') TO 'people.csv' (HEADER true)"
```

`COPY (query | table) TO '<path>'` writes Parquet, CSV or JSON (from the
extension or `FORMAT`); add `OVERWRITE` to replace an existing file.

One memory limit covers all table data and queries of the process (default
80% of memory). Inserts beyond it fail; sorts, grouped aggregations and joins
spill to temporary files; other queries fail. Failures have the error category
`resources`. The limit counts the memory DataFusion tracks, not the process's
total memory use.

```sql
SET GLOBAL memory_limit = '8GiB';   -- also '8GB' (1000-based), bytes, or '50%'
SHOW memory_limit;
SELECT * FROM scratchdb_memory();  -- memory_limit, used, used_by_tables, available (bytes)
```

```sh
just            # list tasks
just test       # run tests
just check      # full verification gate
just install    # install the scratchdb binary
```
