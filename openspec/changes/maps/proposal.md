## Why

Maps are the third nested type of step 11: Parquet files from Spark,
pyarrow and DuckDB hold `MAP` columns (properties, tags, attributes),
which scratchdb cannot read today, and SQL users expect to build maps and
look keys up (`MAP {'a': 1}`, `m['a']`). Step 11.5 of `ROADMAP.md` adds
them.

## What Changes

- A new type family: `MAP(K, V)`, in `CAST`, `::` and `CREATE TABLE`,
  nested freely with lists and structs.
- Construction: `MAP {k: v, ...}`, `MAP {}`, `map(keys, values)`,
  `map()`, `map_from_entries(entries)`; NULL keys and duplicate keys are
  errors.
- Lookup `m[k]` and `map_extract_value(m, k)`; `map_keys`, `map_values`,
  `map_entries`, `map_contains`, `cardinality`.
- Map text `{'a'=1, 'b'=NULL}` (output and `CAST` both ways), casts
  between map types.
- Comparison, ordering, grouping, joins and set operations over maps
  (as lists of entries, in insertion order, as in DuckDB).
- Parquet `MAP` columns with primitive keys and values readable.
- Tables, the write-ahead log and checkpoints keep maps; `COPY TO` writes
  them to CSV (text) and JSON (objects), not to Parquet.

SQL surface: the type `MAP(K, V)`, literals `MAP {...}`, the functions
`map`, `map_from_entries`, `map_extract_value`, `map_keys`, `map_values`,
`map_entries`, `map_contains`, `cardinality` of a map, and `m[k]`. No
statements, settings or system tables.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `sql-types`: new requirements "Map values", "Map construction", "Map
  lookup and functions", "Map text", "Map type names and casts", "Map
  comparison and ordering".
- `parquet-reader`: new requirement "Parquet map columns"; "Parquet type
  mapping" and "Parquet list columns" modified (maps are no longer
  unsupported).

## Non-goals

- Maps whose keys or values are lists, structs or maps in Parquet files,
  lists of maps and structs holding maps in Parquet files; `map_concat`,
  `element_at`/`map_extract` (which return a list in DuckDB), lambdas,
  `unnest` of maps, writing maps to Parquet with `COPY`, pruning on maps.

## Impact

- `src/types/`: `SqlType.map` (`MapType`: key, value and the entry type
  `STRUCT(key K, value V)`), interned with list types; map values share
  the list layout (`Value.list` of entry structs); map text, order and
  casts.
- `src/sql/`: `MAP {` literals, `MAP(K, V)` type names.
- `src/plan/`: binder: construction, lookup, functions, common types,
  casts, refusals; new `bound.Function`s.
- `src/exec/`: map vectors (list vectors over a struct child), the map
  functions, casts, the scan of map columns, `COPY` and CLI JSON objects.
- `src/parquet/`: `MAP` columns (two leaves sharing repetition levels).
- `src/storage/`: log encoding, checkpoint files and catalog type names
  of maps.
- Tests: new `.slt` files per requirement, `maps.parquet` fixtures, unit
  tests.
