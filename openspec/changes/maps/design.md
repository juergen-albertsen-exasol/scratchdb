## Context

Lists (step 11.1) and structs (step 11.4) set the pattern for nested
types: interned types in `registry.ListTypes`, values that point into
vectors, recursion in `types.value.order` and the text functions, and
breakers that copy rows through `Vector.set(get)`. A map is, physically,
a list of `(key, value)` entries, as in Arrow (`Map` is a `List` of a
two-field `Struct`), DuckDB and Parquet; maps reuse both.

## Decisions

### D1: The type: a map over an interned entry struct

`SqlType.map: *const MapType`, `MapType = { key, value, entry }`, where
`entry` is the interned struct type `STRUCT(key K, value V)`.
`ListTypes.mapOf(key, value)` interns both. `Family.map`; the physical
layout is `.list`, and `SqlType.elementType()` gives a list's element
type or a map's entry type, so vector code written for lists serves maps.
`eql` compares key and value types; `commonType` combines key types and
value types as list element types do (`registry.commonType` interns the
result). `MAP {}` and `map()` are `MAP(NULL, NULL)`, which combines with
every map type.

Alternatives: a vector layout of two child vectors (keys, values) of its
own (duplicates the list code: offsets, gather, copy, encoding); a map as
a plain `STRUCT(key, value)[]` type (loses the name, the text form and
the unique-key rule).

### D2: Values: lists of entry structs

A map value is a `Value.list` whose elements are entry structs; only the
type tells a map from a list, as `BYTEA` and `VARCHAR` share string
views. So `Vector.get`/`set`, gather, hashing and the copies of breakers
need no new arms beyond `SqlType.map` where they switch on types.
`types.value.order` orders maps as lists of entries (key, then value), in
insertion order: `MAP {'a': 1, 'b': 2}` and `MAP {'b': 2, 'a': 1}` are
different, and `MAP {'a': 1} < MAP {'b': 1}`, as in DuckDB 2.0.1
(tested). PostgreSQL has no map type; its `hstore` compares as a set
(from documentation). Order-insensitive equality would need a canonical
order for sorting and hashing; deferred.

### D3: Construction and the key rules

`MAP {k: v, ...}` parses (only `MAP` right before `{`) into a call of
`map` with two `list_value` calls, so `MAP {}` is `map()`; the binder
types keys and values as list elements (`registry.commonType`). `map`,
`map_from_entries` (a list of two-field structs, by position) and casts
check every map they build in `eval`: a NULL key fails with `execution`
("map keys cannot be NULL"), a repeated key (by `types.value.order`) with
`execution` ("map keys must be unique"), key and value lists of
different lengths with `execution`. A NULL argument of `map` or
`map_from_entries` gives NULL (DuckDB fails for `map_from_entries(NULL)`,
which reads as a bug; we follow `map`'s rule). The uniqueness check sorts
the key positions (`O(n log n)`).

### D4: Lookup and functions

`m[k]` stays a `list_extract` call in the parser; the binder makes it a
call of `map_extract_value` when the operand is a map, the key converted
to the map's key type as `=` would compare them (a quoted literal adapts;
types that do not combine are a `type` error naming both). The result is
the value (NULL for a missing key, a NULL key or a NULL map), as in
DuckDB 2.0.1 (tested); DuckDB's `element_at`/`map_extract` return a
one-element list and are not added. `map_keys` and `map_values` build
lists of the entries' fields; `map_entries` returns the same value typed
`STRUCT(key K, value V)[]`; `map_contains(m, k)` is a `BOOLEAN` (NULL
for a NULL map or key); `cardinality(m)` counts entries (`len` and
`array_length` stay list-only, as in DuckDB). Lookups compare with
`types.value.order` per entry (linear in the map's size).

### D5: Text and casts

Map text is `{`, entries `key=value` separated by `, `, `}`, keys and
values written as list elements (`writeElement`: strings quoted), so
`{'a'=1, 'b'=NULL}`; DuckDB writes `{a=1, b=NULL}` (tested), whose
strings cannot be told from other text. Reading (`text.splitMap`)
mirrors `splitList`: a key and a value as list elements (quoted, nested
or bare up to `=`, `,` or `}`). A cast from text, or from another map
type (keys and values converted), checks the key rules again (D3).
`CAST(map AS VARCHAR)` is the text. Other casts to and from maps fail
with `type`.

### D6: Parquet map columns

A `MAP` (or legacy `MAP_KEY_VALUE`) group whose repeated child holds a
`REQUIRED` primitive `key` and an optional primitive `value` leaf maps to
`MAP(K, V)`: `Column.Supported.list` is the key leaf's list shape (as for
a list of the key), `fields` holds the key and value leaves. The scan
reads both leaves with `ColumnReader.readLists` over the same rows: the
key leaf's offsets, sizes and validity make the map vector; the value
leaf's leaf values (one per entry, NULL where its definition level is
below the maximum) become the entry struct's `value` field. A map with a
nested key or value stays unsupported (`MAP<LIST>`, `MAP<STRUCT>`,
`MAP<MAP>`), as do lists of maps (`LIST<MAP>`) and structs holding maps
(`STRUCT<MAP>`). Statistics of map leaves are never used.

### D7: Storage, `COPY`, output

The log encoding gets a map tag (19) with the key and value types; a map
column is encoded as a list of its entry struct. Checkpoints store maps as
a one-row chunk of the log encoding in a `binary` column, as lists and
structs. The catalog file names the type `MAP(K, V)`. `COPY ... TO`
Parquet refuses map columns (`type`); CSV writes the text; JSON (and the
CLI's JSON output) writes an object whose names are the keys' value text
(`{"a":1,"b":null}`, as DuckDB writes).

### D8: Refusals

Arithmetic, `||`, string functions, field access (`m.a`), `unnest` and
`len` of a map fail with `type` and a message naming the map type, as for
structs.

## Risks / Trade-offs

- Lookups are linear per row; fine for the small maps Parquet files and
  literals hold. A hash per map is a later optimization.
- Insertion-order equality surprises users who expect set semantics;
  matches DuckDB and keeps sorting and hashing simple.
