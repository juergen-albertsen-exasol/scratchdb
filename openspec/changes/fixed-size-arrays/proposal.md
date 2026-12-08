## Why

Embeddings are fixed-size arrays of numbers, and users of an analytical
database in 2026 expect to store them and rank rows by their distance to
a query vector without an extension (ROADMAP "Vectors in core", decided
2026-12-05). Step 11.6 adds the fixed-size array type and the distance
functions; exact nearest-neighbour search is then a scan with the top-N
sort that exists already. It also settles the open question on the
vector type's name.

## What Changes

- A new type family: fixed-size arrays `T[n]` (`REAL[768]`,
  `INTEGER[2][]`), n from 1 to 100,000, in `CAST`, `::` and `CREATE
  TABLE`; `VECTOR(n)` as an alias for `REAL[n]`.
- Casts: lists and list text to arrays (the length must match), arrays to
  lists, to `VARCHAR` and to arrays of the same size with another element
  type; `INSERT` of a list into an array column.
- `array_value(x, ...)` builds an array.
- Arrays work wherever a list does: element access, slices, `len`,
  `unnest`, the list functions, comparison, sorting and grouping (as
  lists); arrays of different sizes, or an array and a list, combine to a
  list type.
- Distance functions over numeric arrays of equal size:
  `array_distance` (Euclidean), `array_inner_product` (alias
  `array_dot_product`), `array_negative_inner_product` (alias
  `array_negative_dot_product`), `array_cosine_similarity`,
  `array_cosine_distance`. A list argument takes the other argument's
  array type.
- Tables, the write-ahead log, checkpoints and the catalog file keep array
  columns; `COPY TO` writes them to CSV and JSON as lists, not to Parquet.

SQL surface: the type names `T[n]` and `VECTOR(n)`, the functions
`array_value`, `array_distance`, `array_inner_product`,
`array_dot_product`, `array_negative_inner_product`,
`array_negative_dot_product`, `array_cosine_similarity` and
`array_cosine_distance`. No statements, settings or system tables.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `sql-types`: new requirements "Array values", "Array type names and
  casts", "Arrays as lists", "Vector distance functions" and
  "Nearest-neighbour search".

## Non-goals

- Approximate vector indexes (HNSW, IVF; extensions through the index
  providers point), generating embeddings, Parquet files with fixed-size
  lists (Parquet has none; DuckDB writes arrays as lists), writing arrays
  to Parquet, Arrow `FixedSizeList` on the wire (Flight SQL, step 16),
  the pgvector operators `<->`, `<=>`, `<#>`, `array_cross_product`.

## Impact

- `src/types/`: `SqlType.array` (`ArrayType`: element and size), interned
  with list types; arrays share the list layout; text, order and casts.
- `src/sql/`: `[n]` after a type name.
- `src/plan/`: binder: `VECTOR(n)`, casts, common types, arrays as list
  arguments, the distance functions.
- `src/exec/`: casts that check lengths, `array_value`, distance kernels.
- `src/storage/`: log encoding, checkpoint files and catalog type names
  of arrays.
- Tests: new `.slt` files per requirement, unit tests.
