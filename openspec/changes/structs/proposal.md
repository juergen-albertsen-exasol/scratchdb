## Why

Structs are the second nested type of step 11: Parquet files from Spark,
DuckDB, pyarrow and most data pipelines hold struct (group) columns, which
scratchdb cannot read today (`nulls.snappy.parquet` fails), and SQL users
expect to build records and take them apart (`{'a': 1}`, `s.a`). Step
11.4 of `ROADMAP.md` adds them.

## What Changes

- A new type family: `STRUCT(name TYPE, ...)`, in `CAST`, `::` and
  `CREATE TABLE`, nested freely with lists.
- Literals `{'a': 1, b: 2}`, `struct_pack(a := 1)`, `ROW(1, 'x')` (fields
  `f1`, `f2`, ...).
- Field access `s.a`, `t.s.a`, `(expr).a`, `s['a']`, `struct_extract(s,
  'a')`; a column reference resolves its longest prefix that names a
  column, the rest as fields.
- Struct text `{'a': 1, 'b': 'x'}` (output and `CAST` both ways), casts
  between struct types by field name.
- Comparison, ordering, grouping, joins and set operations over structs
  (field by field, NULL fields last, as lists).
- Parquet struct columns (of primitives and structs) readable; structs
  holding lists or maps and lists of structs stay unsupported.
- Tables, the write-ahead log and checkpoints keep structs; `COPY TO`
  writes them to CSV (text) and JSON (objects), not to Parquet.

SQL surface: the type `STRUCT(...)`, literals `{...}`, `struct_pack`,
`ROW(...)`, field access, `struct_extract`. No statements, settings or
system tables.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `sql-types`: new requirements "Struct values", "Struct literals",
  "Struct field access", "Struct text", "Struct type names and casts",
  "Struct comparison and ordering".
- `parquet-reader`: new requirement "Parquet struct columns"; "Parquet
  type mapping" and "Parquet files from other writers" modified (structs
  are no longer unsupported).

## Non-goals

- Lists of structs and structs of lists in Parquet files, maps (step
  11.5), `unnest` of structs, `s.*`, `struct_insert`, row comparisons
  `(a, b) < (c, d)`, `ROW` as a type name, PostgreSQL's composite types
  (`CREATE TYPE ... AS (...)`), pruning on struct fields, writing structs
  to Parquet with `COPY`.

## Impact

- `src/types/`: `SqlType.struct` (`StructType`), interned with list types
  (`registry.ListTypes`); `Value.struct` (`StructRef`); struct text
  (write and parse), order and casts.
- `src/sql/`: `{`, `}`, `:=` tokens; struct literals, `ROW(`,
  `struct_pack` named arguments, `.name` after an operand, `STRUCT(...)`
  type names, column references of any number of parts.
- `src/plan/`: binder: literals, field access resolution, common types,
  casts, refusals; `bound.Function.struct_pack`/`struct_extract`.
- `src/exec/`: struct vectors (a vector per field), get/set/gather, hash,
  sort, casts, the scan of struct columns, `COPY` JSON objects.
- `src/parquet/`: struct columns (one reader per leaf, definition levels
  above 1).
- `src/storage/`: log encoding and checkpoint files of structs; type names
  in the catalog file.
- Tests: new `.slt` files per requirement, `structs.parquet` fixture,
  unit tests.
