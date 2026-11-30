# Test fixtures

Small, checked-in fixtures. All files below are produced by
`cargo xtask gen-testdata` (source: `xtask/src/main.rs`, Arrow/Parquet writers
from the workspace's pinned `datafusion` version). Regenerate after changing the
generator; data equality matters, byte equality does not.

| File | Schema | Rows |
|---|---|---|
| `people.parquet` | `id INT32 NOT NULL, name UTF8, age INT32` | `(1,'alice',34)`, `(2,'bob',NULL)`, `(3,'carol',27)` |
| `empty.parquet` | same as `people.parquet` | none |
| `sales/part-0.parquet` | `region UTF8, amount INT32` | `('eu',10)`, `('us',20)` |
| `sales/part-1.parquet` | same as `part-0` | `('eu',5)` |
| `not_parquet.parquet` | plain text, deliberately invalid | — |
