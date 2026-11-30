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

```sh
just            # list tasks
just test       # run tests
just check      # full verification gate
just install    # install the scratchdb binary
```
