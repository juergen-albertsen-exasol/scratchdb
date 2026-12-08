## Context

Lists (step 11.1), structs (11.4) and maps (11.5) set the pattern for
nested types: interned types in `registry.ListTypes`, values that point
into vectors, recursion in `types.value.order` and the text functions,
breakers that copy rows through `Vector.set(get)`. Maps showed that a new
type family over the list layout costs little: `SqlType.elementType()`
lets the list code serve it. A fixed-size array is a list whose every
value has the same number of elements, so it takes the same route.

DuckDB 2.0.1 (tested) has `T[n]` arrays (`FLOAT[3]`; `FLOAT` is single
precision there) with `array_value`, `array_distance`,
`array_inner_product`, `array_negative_inner_product`,
`array_cosine_similarity` and `array_cosine_distance`; sizes 1 to
100,000; list functions accept arrays. PostgreSQL has no fixed-size array
(its `INTEGER[3]` ignores the size); pgvector adds `vector(n)` and the
operators `<->`, `<=>`, `<#>`; Snowflake `VECTOR(FLOAT, n)`, Oracle
`VECTOR(n, FLOAT32)`, SQL Server and MySQL `VECTOR(n)`, ClickHouse
`Array(Float32)` with `L2Distance`/`cosineDistance` (all from
documentation).

## Goals / Non-Goals

Goals: store embeddings in tables, cast lists to them, compute distances,
rank rows with `ORDER BY ... LIMIT k`. Non-goals: see the proposal.

## Decisions

### D1: The type: `SqlType.array` over the list layout

`SqlType.array: *const ArrayType`, `ArrayType = { element, size }`,
interned by `ListTypes.arrayOf(element, size)`; `Family.array`; physical
layout `.list`, `elementType()` the element type. Every non-NULL array
value is a `Value.list` of exactly `size` elements (casts and `INSERT`
check it), so the list vector, `order`, hashing, value text and the log
serve arrays unchanged. Arrow's `FixedSizeList` (no offsets) is a wire
concern for Flight SQL (step 16), converted there. Sizes run from 1 to
100,000, as in DuckDB (tested); others fail with `type`.

### D2: Names: `T[n]`, and `VECTOR(n)` for `REAL[n]`

`[n]` after a type name (and after `[]` or another `[n]`) names an array:
`INTEGER[2][]` is a list of arrays, `INTEGER[][2]` an array of lists. The
parser keeps the suffixes in order (`TypeName.suffixes`: 0 for `[]`,
else the size). Type text writes the same form (`REAL[3]`).

The open question "Name of the vector type" (ROADMAP, raised 2026-12-05)
is settled with its proposed option, adapted: `T[n]` as in DuckDB, plus
`VECTOR(n)` as an alias. Because `FLOAT` is `DOUBLE` in scratchdb (as in
PostgreSQL, not as in DuckDB), `VECTOR(n)` stands for `REAL[n]`, single
precision as pgvector's `vector`, SQL Server's and Oracle's default; so
DuckDB's `FLOAT[768]` is written `REAL[768]` or `VECTOR(768)` here.
Rejected: `VECTOR(n)` as `FLOAT[n]` (double precision doubles the memory
of every embedding); `VECTOR(n)` only; `T[n]` only. The distance
functions take DuckDB's names; the pgvector operators are left out
(non-goal), as operators that look alike but differ by system confuse.

### D3: Casts and assignment

`CAST` converts: a list (or list text) to an array when it has exactly
`size` elements (others fail with `type`, naming the array type and the
length, as DuckDB fails with a conversion error), each element converted;
an array to a list, to `VARCHAR` (list text), and to an array of the same
size with another element type; NULL to any array type. An array to an
array of another size fails with `type` at bind time. `INSERT` (and
`UPDATE`, `MERGE`) assigns a list to an array column through the same
cast, as DuckDB does (tested). A quoted literal next to an array adapts
as list text.

### D4: Common types

Two arrays of the same size combine to an array of their common element
type; two arrays of different sizes, or an array and a list, combine to a
list of the common element type (lossless). DuckDB (tested) picks the
array in `CASE` with a list and fails at run time on other lengths; the
list keeps every query that binds working. So `[1, 2]::INTEGER[2] = [1,
2]` compares as lists and is true.

### D5: Arrays as lists

Element access, slices, `len`/`array_length`/`cardinality`, `unnest`
(table function and select list), `||` and every list function take an
array as the list it holds: the binder casts the argument to the list of
its element type (`Binder.listArgument`). Results are as for lists: a
slice of an array is a list (DuckDB, tested). `array_value(x, ...)`
builds an array of the arguments' common type, its size the argument
count.

### D6: Distance functions

`array_distance` (Euclidean), `array_inner_product` (alias
`array_dot_product`), `array_negative_inner_product` (alias
`array_negative_dot_product`), `array_cosine_similarity` and
`array_cosine_distance` (`1 - similarity`) take two arrays of the same
size whose elements are numbers. Easier than DuckDB, which refuses both
(tested): a list argument (a literal such as `[0.1, 0.2]`) takes the
other argument's array type, its length checked when it is converted,
and arrays of integers or decimals are converted to `DOUBLE`. Two lists
fail with `type`, with a hint to cast one to an array. Arrays of
different sizes fail with `type` at bind time. The result is `REAL` when
both arrays are `REAL`, else `DOUBLE`, as in DuckDB; it is computed in
`DOUBLE` (`@Vector` over the elements). A NULL array gives NULL; a NULL
element fails with `execution` (DuckDB, tested). The cosine of a zero
vector is NaN and an overflow is infinity, as in DuckDB (tested): unlike
the scalar math functions, which fail on non-finite results, a ranking
over many rows should not end at one degenerate vector, and NaN sorts
after every number.

### D7: Nearest neighbours

`ORDER BY array_distance(v, <query>) LIMIT k` runs as a scan into the
top-N heap of the sort (step 4.1), which keeps `k` rows; nothing new is
needed, and the requirement pins it as a behaviour. Approximate indexes
stay extensions (index providers).

### D8: Storage and export

The log encodes an array type with tag 20 (element type, size) and its
values as lists; checkpoints write them as a `binary` chunk, as lists;
the catalog file names them `T[n]` (`catalog_file.parseTypeAt`). `COPY`
writes CSV list text and JSON arrays; Parquet refuses them, as it
refuses lists.

## Risks / Trade-offs

- An array costs an offset and a size per row that a `FixedSizeList`
  would not: 8 bytes against 3,072 for a `REAL[768]`; worth the reuse.
- Distances computed per row through values would be slow; the kernel
  reads the child vector's `f32`/`f64` storage directly.
