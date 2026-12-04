## Context

This is step 5.4.1 of `ROADMAP.md`, the first half of step 5.4 (split on
2026-12-04). The dialect was decided with the owner on 2026-12-02 and
2026-12-04 (`ROADMAP.md` "Decided" table, rows marked 5.4.1, quoted as
"decided" in the specs). Behavior was compared with PostgreSQL 18 and
DuckDB 2.0.1, both run locally, and SQLite; other databases from their
documentation.

The engine today:
- `SqlType` (`src/types/sql_type.zig`) is a flat union; every type has a
  fixed-size `Physical` layout (`none`, `boolean`, `i8` … `i128`, `f32`,
  `f64`, `string` (16-byte views), `interval`). `Value` has `varchar:
  []const u8` for strings.
- `Vector` (`src/exec/vector.zig`) holds one `Data` slice per physical
  layout plus a validity bitmap; `get`/`set` convert to and from `Value`.
  Breakers copy rows with `sort.copyRows` (through `get`/`set`), the
  window with `copySlot` (raw slots), `eval.gather` gathers slots.
- `parquet.metadata.mapSchema` maps leaves; every group (`LIST`, `MAP`,
  struct) becomes an `unsupported` column, and a repeated leaf too.
  `ColumnReader` assumes flat columns: definition levels of width 1, no
  repetition levels (v2 pages' repetition bytes are skipped, and
  `num_rows != num_values` is refused as corrupt).
- `parquet.File.open` runs at bind time in the statement's arena; column
  types flow into the bound plan and the `Result`, which outlives that
  arena.
- `codec.zig` decodes Snappy (own), gzip and zstd (std); `LZ4_RAW` fails
  with `io`.
- `plan/partition.zig` keeps raw path bytes in keys and values; `filename`
  is the matched path.

## Goals / Non-Goals

**Goals:**
- `BYTEA` as a full scalar type: literals, casts, comparisons, hashing,
  sorting, aggregation, Parquet binary columns with pruning.
- List types `T[]` as values that can be read from Parquet (all depths,
  standard and primitive legacy layouts) and carried through every
  operator, with clear errors for what step 10 brings.
- An LZ4 block decoder for `LZ4_RAW` pages.
- Valid UTF-8 in every `VARCHAR` derived from paths.

**Non-Goals:** see the proposal (list literals and functions, structs and
maps, `BYTEA` functions beyond `length` and `||`, writing, Flight SQL,
extension boundary, Hadoop LZ4, step 5.4.2).

## Decisions

### D1. `BYTEA`: a string layout in a family of its own

`SqlType.bytea`, `Physical.string` (the same 16-byte views as `VARCHAR`),
`Family.binary`. Because the physical layout is the string layout, the
existing kernels for comparison, hashing (`hash.GroupTable`), sorting,
`min`/`max`, join keys and the scan's string decoding work unchanged:
`StringView.order` compares bytes as `u8`, i.e. unsigned, which is the
order PostgreSQL and DuckDB use. The family keeps `BYTEA` apart from
`VARCHAR` in `commonType` and in the binder's mixing check.

`Value` gains `bytes: []const u8`. `Vector.get` returns `.bytes` for a
`BYTEA` vector and `.varchar` otherwise; `set` accepts either for the
string layout. A separate tag (instead of reusing `.varchar` as `DATE`
reuses `.int`) makes `writeText`, `toText` and the sinks that copy strings
(`subquery.zig`, the SLT collector) handle bytes deliberately; every site
that tests `v == .varchar` to copy long strings is extended to `.bytes`.

Alternatives: a `VARCHAR` with a flag (rejected: comparisons with text
would silently work); a separate `binary` physical layout (rejected: it
would duplicate every string kernel).

### D2. `BYTEA` text and parsing (`src/types/text.zig`)

`writeBytea(w, bytes)`: `\x` then two lower-case hex digits per byte.
`parseBytea(arena, text) Error![]u8`: if `text` starts with `\x`, the rest
must be an even number of hex digits (either case), else `error.Invalid`
(the cast layer turns it into the `type` error with the text); otherwise
the bytes of `text` themselves (no allocation). No whitespace trimming for
`BYTEA`, unlike the numeric casts. `value.castable` gains `VARCHAR` ↔
`BYTEA` and list → `VARCHAR`; `BYTEA` and lists cast to nothing else.

### D3. The `X'...'` literal (`src/sql/`)

The tokenizer emits a `binary_string` token when `X` or `x` is directly
followed by `'` (no space, as in the SQL standard), and checks the digits
there: an odd count or a non-hex character is a `syntax` error naming the
literal. The parser makes an `ast` literal of kind `bytes` holding the
token span; the binder folds it to a `BYTEA` constant (decoding into the
arena). `x 'a'` (with a space) stays a name followed by a string, which is
a syntax error as before. The splitter (`splitScript`) already treats every `'` as a
string start, so no change is needed there; a unit test
confirms it.

### D4. `BYTEA` in the binder and evaluator

- Literal adaptation: next to a `BYTEA` operand a quoted literal is cast
  with `parseBytea` (the existing `adapt` path with `BYTEA` as context);
  in a `VALUES` column the common type rules give `BYTEA`.
- `||`: both operands `BYTEA` (after adaptation) → `concat_bytes`, a new
  kernel next to `concat` (same loop, result `BYTEA`); a typed `VARCHAR`
  with a `BYTEA` → the existing text concatenation with the `BYTEA`'s
  value text; any list operand → `type` error.
- `length`: a second signature over `BYTEA` returning the byte count.
- `upper`/`lower` and other functions keep `VARCHAR` signatures, so a
  `BYTEA` argument fails with `type` through the existing signature check.
- Type names: `BYTEA`, `BLOB`, `VARBINARY`, `BINARY` in the registry's
  comptime table with `params = .none`; a parameter list after
  `BINARY`/`VARBINARY` fails with `binding` naming the type (the
  registry's existing "takes no parameters" path).

### D5. List types: interned element types

`SqlType.list: *const SqlType` (the element type). Types are passed by
value everywhere and must outlive the statement (the `Result` keeps its
column types), while Parquet footers are decoded in the statement's arena.
So list types are interned: `types.ListTypes` (in `types/registry.zig`), a
mutex-guarded table owned by the `Database`, maps an element type to a
stable `*const SqlType` allocated in the database's backing allocator and
freed with the database. `eql` compares lists by their element types
recursively (interning makes it a pointer compare in practice, but the
recursive form also holds for types built in tests). `format` writes
`<element>[]`; `family` is `.list`; `physical` is `.list`. The number of
distinct list types is bounded by the distinct element types seen (nesting
depth × scalar types), like the zone cache.

`parquet.File.open` takes the interner (through the binder's `Env`, which
already reaches the `Database`) so that `mapSchema` can build list types.
`types` stays a leaf: `parquet` and `plan` import it, nothing new.

`commonType(list a, list b)` is `a` when the element types are equal (or
one side is `NULL`), else none. File-schema combination (`plan`) uses its
own lossless-widening function recursively on element types, so
`INTEGER[]` and `BIGINT[]` combine to `BIGINT[]` across files.

### D6. List vectors: Arrow `ListView`

```
Data.list = List {
    offsets: []u32,   // per row (or 1 slot when constant)
    sizes:   []u32,   // per row
    child:   *Vector, // element type; grows; may be a list vector itself
}
row i (valid) = child[offsets[i] .. offsets[i] + sizes[i]]
```

Arrow's `ListView` layout (C Data Interface format `+vl`) rather than the
classic `List` (`+l`, offsets only): rows can be set out of order
(`Vector.set(i)`, as hash tables and joins do), and `eval.gather` and
selections gather `offsets`/`sizes` while sharing the child, without
copying elements, as string views share their bytes. Flight SQL (step 14)
will convert to `List`, as it converts `Utf8View` to `Utf8` already.

`Value.list = ListRef { vector: *const Vector, offset: u32, len: u32 }`:
a view of elements in a child vector, valid as long as that vector, like
`varchar` slices into a vector's storage. `Vector.set(row, .list)` copies
the referenced elements into its own child (appending; recursively for
nested lists and long strings) and records offset and size; the child's
slices grow by doubling in the vector's allocator. `get` returns a
`ListRef` into the child. So every place that copies rows through
`get`/`set` (`sort.copyRows` for sorts, materialized CTEs and subquery
buffers, the join's build side, the window's chunks) handles lists with
no further change; their element memory is owned by the same allocator
as the copied row (the accounting allocator for breakers).

Element counts are `u32`; appending beyond 2³²−1 elements to one vector
fails with `resources` ("list too large") instead of overflowing.

Places that copy raw slots get a list arm:
- `window.copySlot` (value window functions) copies offsets/sizes only
  when source and destination share a child; otherwise it goes through
  `set(get)` with the batch allocator. Window chunks and outputs use
  separate children, so in practice the `set(get)` path runs (O(elements)).
- `eval.caseExpr`/`coalesce` merge branch results row by row into the
  result vector; for lists they use `set(get)`.
- `eval.gather`: shares the child (see above).

Constant list vectors (one slot) arise only from NULL constants
(`CAST(NULL AS ...)` is not offered for lists, but `CASE` with a missing
`ELSE` yields a NULL constant of the list type).

The scalar subquery runner and sinks that keep a `Value` beyond a push
(`subquery.zig` scalar results, `Result` arena copies in
`session.zig`'s sink) deep-copy a list by `set` into a one-row vector of
their allocator and keep its `ListRef`.

### D7. What lists may do (binder)

Lists reach operators only as payload. The binder refuses them as keys or
operands with a `type` error naming the list type:
- comparisons, `IN`, `BETWEEN`: in the compare
  binding, before the family check ("comparing INTEGER[] values is not
  supported yet");
- `ORDER BY` keys, `GROUP BY` keys, `SELECT DISTINCT` columns,
  `PARTITION BY` and window `ORDER BY` keys, `USING`/`NATURAL` columns
  ("ordering/grouping by INTEGER[] is not supported yet");
- aggregates: `count(l)` and `count(*)` only; `aggregateSignature` refuses
  others (also `count(DISTINCT l)`);
- arithmetic, `||`, functions: the existing family and signature checks
  already refuse them; their messages name the type through `SqlType.format`;
- casts: `castable` (D2).
`CASE`/`coalesce`/`nullif` use `commonType` (D5); `nullif` compares, so
it is refused like a comparison.

Execution kernels that switch on `Physical` (hash, compare, sort keys,
pruning bounds) get a `.list` arm that returns an `internal` error
("list keys are refused by the binder"), never `unreachable` (AGENTS.md
"No panics on user-influenced paths").

### D8. Value text and output

`value.writeText` gains `.bytes` (D2) and `.list`: `[`, elements joined
by `, `, `]`; NULL → `NULL`; numeric and boolean elements → their value
text; lists → recursive; all others → their value text inside `'...'` with
`'` doubled. `toText` returns the bytes of `writeText`. `cli/output.zig`'s
JSON writer gets a recursive value writer: lists as arrays, elements by
the rules for top-level values (numbers bare, text and dates as JSON
strings, `BYTEA` as its text). `table` and `csv` use the value text.
Alignment in `table`: `BYTEA` and lists are not numeric, so left-aligned.

### D9. Parquet schema: list columns

`mapSchema` walks groups instead of skipping them. A top-level field is a
list when it is (a) a group annotated `LIST` (logical or converted) with
one child that is `repeated`, or (b) a repeated primitive field without
annotation. For (a), per the format's backward-compatibility rules (in
this order): if the repeated child is a primitive, it is the element
(`REQUIRED`); if it is a group with one child and its name is not `array`
and not `<name>_tuple`, that one child is the element (standard
three-level form); otherwise the element is the repeated group itself (a
struct): unsupported, `LIST<STRUCT>`. An element that is itself a `LIST`
group is recursed into; a `MAP` element is `LIST<MAP>`; any other element
group is `LIST<STRUCT>`. The leaf is mapped with `mapType` as today; an
unsupported leaf type makes the column unsupported with `LIST<...>` around
its name.

`Column.Supported` gains `list: ?*const ListShape`, where
```
ListShape = struct {
    max_rep: u8, max_def: u8,
    // per nesting level k (outermost first):
    levels: []const struct { def_list: u8, def_elements: u8, rep: u8 },
    element_optional: bool,
}
```
computed from the repetition of each schema node on the path (an
`OPTIONAL` node adds a definition level, a `REPEATED` node a definition
and a repetition level). `def < def_list[k]` means the list at level `k`
is NULL (or an ancestor is), `def == def_list[k]` an empty list, more an
element. The column's `type` is `T[]…[]`.

`File.open` sees all groups now; leaves are counted as before so
`Supported.leaf` still indexes the row groups' column chunks.

### D10. Reading list columns

The `ColumnReader` gets repetition levels (`levels.Decoder` with the bit
width of `max_rep`) and definition levels of width `max_def`; v1 pages
read both level sections (repetition first), v2 pages take the
repetition bytes as levels instead of skipping them, and `num_rows !=
num_values` is accepted for list columns. Flat columns keep today's path
unchanged.

`readLists(n_rows, out)` produces, for a batch of `n_rows` rows, the
nested `ListView` vectors directly:
1. Levels first: decode `(rep, def)` pairs value by value; a value with
   `rep == 0` starts a row, and reading stops before the value that would
   start row `n_rows + 1` (kept as a one-value lookahead in the reader).
   A row may continue on the next page (v1); the loop moves to the next
   page inside a row.
2. Per value, the Dremel assembly: for each level `k` from `rep + 1` to
   depth, start a new list (if `def >= def_list[k]`) or record NULL; if
   `def == max_def` the element is present, if `def == max_def - 1` and
   the element is optional it is a NULL element. Offsets/sizes go into
   the level's vector; element slots are appended to the leaf child.
3. Values: the present leaf values of each page segment are decoded in
   one call into the leaf child with the existing value decoders
   (`decode(kind, tag, count, ...)`); the per-value `present()` check is
   replaced by the buffered definition levels for list columns.

Cost: O(values) per batch; the leaf child holds as many slots as there
are elements in the batch's rows (unbounded per row; memory counts like
strings do until step 12). Strings in the child point into page buffers,
retired after the push exactly as for flat columns (AGENTS.md "Parquet
strings point into page bytes").

Pruning: `exec/prune.zig` returns "no bounds" for list columns (the
statistics describe elements). The scan widens list elements like flat
values: the reader's output type is the table column's element type.

### D11. Parquet binary columns

`mapType`: unannotated `BYTE_ARRAY` and `FIXED_LEN_BYTE_ARRAY` → `BYTEA`
(`FIXED_LEN_BYTE_ARRAY` values become views of `type_length` bytes).
They skip the UTF-8 check. Statistics: `boundValue` returns `.bytes` for
`BYTEA` columns from `min_value`/`max_value` only (the deprecated `min`
and `max` of byte arrays were written in signed byte order by old
writers, as for strings).

### D12. LZ4_RAW (`src/parquet/lz4.zig`)

An LZ4 block decoder (no frame format): a sequence of tokens, each with a
literal length (4 bits plus 255-continuation bytes), literals, then
(except for the last sequence) a 2-byte little-endian offset (1 to
65,535, not beyond the output written so far) and a match length (4 bits
+ 4, plus continuation bytes); matches may overlap their source (copied
byte by byte when `offset < length`, else by `@memcpy`). The output size
is the page's uncompressed size; the decoder writes into a buffer of
exactly that size and fails with `error.Corrupt` when a length, offset or
literal would cross either buffer, or when the output is not filled
exactly. About 120 lines, no allocation besides the output. `codec.zig`
dispatches `lz4_raw`; the Hadoop-framed `lz4` codec (a prefix of big-
endian sizes, ambiguous with raw blocks in old files) keeps its
"unsupported codec" error. Fuzz test seeded with the fixture pages;
throughput is linear in the output size.

Alternative: the reference C `lz4` library (rejected: a dependency for a
small, well-specified format; the roadmap decided our own decoder).

### D13. Paths that are not valid UTF-8

`types.text.sanitizeUtf8(arena, bytes) ![]const u8`: returns `bytes`
itself when it is valid UTF-8, otherwise a copy in which each maximal
invalid subsequence (Unicode's "U+FFFD substitution of maximal subparts",
also Rust's `Utf8Chunks` and the WHATWG decoder) becomes U+FFFD. Applied
in `plan/partition.zig` to keys and values after `%` decoding, and where
the binder builds the `filename` constant of each file. The file itself
is opened with its real path bytes. The decision row in `ROADMAP.md` says
"each byte that is not valid UTF-8"; maximal subparts give the same
result for a lone invalid byte (`\xFC`) and one replacement for a
truncated sequence (`\xE2\x82` gives one `�`, not two); this refinement
is for the owner to confirm in review.

Test: the scenario needs a directory whose name is not UTF-8, which
macOS refuses and git cannot check out portably, so it is a Zig test in
`src/session/session.zig` that creates the directories in a temporary
directory at run time and is skipped (`error.SkipZigTest`) where the file
system refuses the name; CI runs it on Linux. Unit tests of
`sanitizeUtf8` cover the rules on every platform.

### D14. Fixtures

`scripts/fixtures.py` (pyarrow) writes `binary.parquet`, `lists.parquet`,
`lists_long.parquet` (+ `_v2`, `_lz4`), `lists_unsupported.parquet`,
`list_widen/`, `list_clash/`, `people_lz4.parquet`, and adds `bin` to
`pruning.parquet`. `lists_legacy.parquet` is written as three-level lists
with `REQUIRED` elements and its footer rewritten with the script's
Thrift compact encoder (from time-zones D11): the middle group is removed
and the leaf made `REPEATED` (and the `LIST` annotation dropped for
`bare`), with `path_in_schema` updated; the level layout is the same
before and after, so the pages stay valid. DuckDB 2.0.1 reads the result
for a cross-check.

From `apache/parquet-testing` (`data/`, into `testdata/parquet-testing/`
with origin and commit in `testdata/README.md`, embedded through
`unit_fixtures` for `src/parquet/conformance.zig`):
`lz4_raw_compressed.parquet`, `lz4_raw_compressed_larger.parquet`,
`hadoop_lz4_compressed.parquet`, and the list files whose elements are
not structs (`nested_lists.snappy.parquet`, `null_list.parquet`,
`list_columns.parquet`, and the legacy-form files there, checked against
DuckDB). Exact names are checked against the repository when fetching;
any of them with struct elements is used as an "unsupported" case.

### D15. Errors

| Situation | Category | Message contains |
|---|---|---|
| `X'ABC'`, `X'GG'` | `syntax` | the literal |
| `'\xabc'::BYTEA`, `X'01' = '\xzz'` | `type` | the text |
| `BINARY(4)` | `binding` | `BINARY` |
| `BYTEA` mixed with another family | `type` | both type names, hint `CAST` |
| list compared, ordered, grouped, … | `type` | the list type, `not supported yet` |
| list column of structs/maps used | `binding` | column, `LIST<STRUCT>`/`LIST<MAP>` |
| `LZ4_RAW` page corrupt | `io` | path, `LZ4_RAW` |
| Hadoop `LZ4` page | `io` | path, `LZ4` |
| list levels inconsistent (rep > max, first rep ≠ 0, …) | `io` | path, column |
| more than 2³²−1 elements in one vector | `resources` | (the out-of-memory message; see "Implementation notes") |

## Implementation notes

What implementation changed or revealed (2026-12-04):

- **D1: no `Value.bytes`.** `BYTEA` values travel in `Value.varchar`, as
  `DATE` travels in `.int`; the type tells them apart (`writeText`,
  `toText`, JSON output). A separate tag would have made every sink that
  copies strings (`subquery.zig`, the result sink, the SLT collector,
  `distinct`, aggregation states) need a second arm, and a missed one is
  a silent dangling slice, not a compile error. Family `binary` keeps
  `BYTEA` apart from `VARCHAR` as planned.
- **D4: no `concat_bytes` kernel.** `||` of two `BYTEA` operands is the
  `concat` node with type `BYTEA`; the kernel concatenates bytes either
  way and builds its output in the node's type. `BINARY(n)` and
  `VARBINARY(n)` fail through a registry parameter rule of their own
  (`Params.binary`, category `binding` as the spec says), not the generic
  "takes no parameters" (`type`).
- **D3: digits checked by the parser.** The tokenizer emits
  `binary_string` for `X'...'`/`x'...'`; the parser checks the digits and
  decodes them into the AST (`Expr.bytes`), because tokenizer messages
  are static strings and the spec wants the literal in the message
  (`binary string X'ABC' needs two hexadecimal digits per byte`).
- **D6: `Value.list` without `Vector`.** `types` cannot import `exec`, so
  `ListRef` is `{ ctx, get, offset, len }`: `get` reads an element from
  the child vector `ctx` points to. `value.writeText` writes list text
  through it. `vector.ownValue` copies a string or a list into an
  allocator for values kept beyond a push (scalar subquery results);
  `window.copySlot` takes the destination's allocator for lists.
- **D10: the reader returns arrays, the scan makes vectors.** `parquet`
  cannot import `exec` either: `ColumnReader.readLists` returns
  `parquet.Lists` (per level offsets, sizes, validity; the leaf `Output`)
  and `scan.listVector` wraps them as nested list vectors without copying.
  The flat decoders are reused through a buffer of leaf presence
  (`present()` reads it while a page segment's values are decoded).
- **D7 additions.** Outer references of a list type are refused too
  (a subquery's parameters are keys of its domain), and `||` refuses a
  list explicitly (a literal operand would otherwise turn the list into
  its text). Kernels whose functions return no error (`hash.hashValue`,
  `hash.equalAt`, `sort.orderAt`, `eval.orderValue`) get list arms that
  return a harmless constant; `eval.compare` returns an `internal`
  error.
- **D15: list size limit.** More than 2^32 − 1 elements in one vector
  fail as running out of memory (category `resources`, the static
  out-of-memory message), not with a message naming `list`: `Vector.set`
  keeps its error set `error{OutOfMemory}`.
- **D14: fixtures.** `null_list.parquet` turned out to hold `INT32`
  elements with the `UNKNOWN` (always NULL) logical type, which stays
  unsupported (`LIST<UNKNOWN>`); it is a test of that. The scenarios of
  `tasks.md` 1.11 to 1.13 went into the existing files
  `encodings_and_codecs.slt`, `combining_schemas.slt` and `pruning.slt`.
  In SQL logic tests list columns take the type letter `?` (like dates),
  `BYTEA` columns `T`.
- **D13 confirmed on Linux** (Debian 10 in Podman): `region=M\xFCnchen`
  gives `M�nchen`, a key `k\xFF` the column `k�`; the Zig test skips on
  macOS, whose file systems refuse such names.

## Risks / Trade-offs

- [Deep copies of lists in breakers are O(elements)] → acceptable for
  this step; lists are payload only. Step 10 can share children between
  vectors of one allocator if profiles show it matters.
- [Child vectors grow by doubling in arenas, leaving old buffers] → at
  most 2× the element memory per batch; freed with the batch arena or
  the breaker's storage.
- [`ListView` is less common than `List` among Arrow consumers] → only
  Flight SQL sends Arrow, and step 14 converts as it does for views.
- [Interned list types live as long as the database] → bounded by the
  distinct element types; no user-controlled growth beyond file schemas.
- [Lists widen the surface of every exhaustive switch over `Physical`] →
  the compiler finds them; binder refusals keep the kernels unreachable,
  and their arms return `internal` errors.
- [Legacy list forms beyond the primitive ones] → files with struct
  elements stay unsupported (structs are step 10); the rules are applied
  in the format's documented order.

## Migration Plan

No data or settings migrate. Behavior changes: binary and list columns
that failed with `binding` now read; `LZ4_RAW` files that failed with `io`
now read; `filename` and partition values from non-UTF-8 paths change
text. None is incompatible with a successful query of before, so the
commit is a `feat:` without `BREAKING CHANGE`.

## Open Questions

- Maximal subparts versus one U+FFFD per invalid byte (D13): the specs
  use maximal subparts; to confirm in review.
- The scope of D7 (what lists may do before step 10) and the JSON array
  form of lists were chosen while specifying, not asked one by one; to
  confirm in review.
