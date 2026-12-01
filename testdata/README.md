# Test fixtures

Small, checked-in fixtures. All files below were produced on branch `main` by
`cargo xtask gen-testdata` (source: `xtask/src/main.rs`, Arrow/Parquet writers
from the pinned `datafusion` version). This branch has no generator yet; how to
regenerate them is an open question in `ROADMAP.md` (decide by step Z2). Data
equality matters, byte equality does not.

| File | Schema | Rows |
|---|---|---|
| `people.parquet` | `id INT32 NOT NULL, name UTF8, age INT32` | `(1,'alice',34)`, `(2,'bob',NULL)`, `(3,'carol',27)` |
| `empty.parquet` | same as `people.parquet` | none |
| `sales/part-0.parquet` | `region UTF8, amount INT32` | `('eu',10)`, `('us',20)` |
| `sales/part-1.parquet` | same as `part-0` | `('eu',5)` |
| `not_parquet.parquet` | plain text, deliberately invalid | — |
