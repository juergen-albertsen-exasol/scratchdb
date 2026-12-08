## Context

Lists (step 11.1) set the pattern for nested types: an interned
`SqlType.list`, a `Value.list` that points into a child vector
(`ListRef`), recursion in `types.value.order` and the text functions, and
breakers that copy rows through `Vector.set(get)`. Structs follow it.

## Decisions

### D1: The type: interned field lists

`SqlType.struct: *const StructType`, `StructType = { fields: []const
Field }`, `Field = { name, type }`. Struct types are interned with list
types by `registry.ListTypes` (`structOf`), which copies the names into
its allocator, so types outlive statements (Parquet footers, `Result`s)
for the same reason lists are interned. Two struct types are `eql` when
their names match ASCII case-insensitively and their field types are
`eql`; the interner returns the first spelling it saw for such a type.
`Family.struct`, `Physical.struct`. `commonType` combines two struct
types field by field when names match in order; a new field type needs
interning, so `registry.commonType` builds it (as for lists).

Alternatives: structural types without interning (dangling pointers into
statement arenas, which lists already ran into); PostgreSQL's named
composite types (need `CREATE TYPE`, a catalog object, and do not match
Parquet's anonymous groups).

### D2: Values and vectors: a vector per field

A struct vector is Arrow's struct layout: a validity bitmap and one
vector per field with the same row slots (`Data.@"struct": []Vector`).
`Value.@"struct"` is a `StructRef { ctx, get, row }` reading field `i` of
row `row` (`types` cannot name vectors). `Vector.set` of a struct sets
every field vector at the slot (so breakers copy structs through
`set(get)` like lists); `gather` gathers each field vector; `resized`
resizes each field (a list child of structs grows). A NULL struct's
field slots are set NULL, so a field vector is valid only where its
struct is, which field access relies on.

### D3: Order, hashing, text

`types.value.order` compares structs field by field (NULL fields equal
and last), so the compare kernels, sort and hash equality need only a
`.struct` arm calling it; `hash.hashValue` hashes each field. Text: `{`,
`'name': value` with the element rules of list text (`writeElement`,
shared with lists), `}`. Parsing (`text.splitStruct`) mirrors
`text.splitList`: a key (quoted or bare, up to `:`), a value as a list
element. Casting text to a struct checks literals at bind time
(`value.checkStructText`) as lists do.

### D4: Literals and field access in the parser and binder

The tokenizer gains `{`, `}` and `:=`. In prefix position `{` reads
`key: value` pairs into a call of `struct_pack` whose arguments carry
names (`ast.Call.arg_names`); `struct_pack(a := 1)` fills the same, and
`ROW(` (only before `(`) is a call of `row`, bound as `struct_pack` with
names `f1...`. After an operand, `.name` (or `."name"`) is a field access
node (`ast.Expr.field`); a column reference keeps all its dotted parts
(`ast.ColumnRef.parts` for more than four). `s['a']` stays a
`list_extract` call that the binder turns into a field access when the
operand is a struct.

The binder resolves a column reference of parts `p1..pn` by trying
`p1..pk` as a column for `k` from `min(n, 4)` down to 1 (the existing
lookup with qualifiers), taking the first that resolves; the rest become
field accesses (`struct_extract` with `option` = field index). Errors are
those of the full reference when no prefix resolves. A field access is a
`call` of `struct_extract` whose option is the field index, so every
walker handles it; `sameExpr` compares the option, so `GROUP BY p.x`
matches `p.x` in the select list.

### D5: Casts

`value.castable` allows struct to struct when the field-name sets match
and each field pair is castable; `eval.convertToStruct` maps target
fields to source fields by name. Text to struct parses and converts each
field from text; missing fields are NULL.

### D6: Parquet struct columns

`metadata.mapField` maps an unannotated group to `Column.Supported` with
`type` the struct type and `fields: []const Column.Supported` (one per
field, nested groups recursively), each leaf with its own `leaf` index
and `max_def` (its definition level when present; flat columns: 0 or
1). The group's own `def` level (when present) is recorded too
(`struct_def`). A list or map inside a struct, or an unsupported field
type, makes the whole column unsupported with `STRUCT<...>` around the
field's name. The scan opens one `ColumnReader` per leaf
(`ColumnReader.initLeaf`, chunk ranges by leaf), reads each leaf into its
field vector (values present when the level equals `max_def`), and
derives each struct level's validity from the first leaf's definition
levels (`read` with a level buffer): present when the level is at least
the struct's `struct_def`. A required struct is valid everywhere.
`File` sets combine struct columns only when types are `eql`; pruning
skips them.

### D7: Storage, COPY and output

The log encodes a struct (tag of its own) as its fields' encodings
recursively, after the struct's validity; type text in the catalog file
uses the type's name (`STRUCT(a INTEGER, ...)`), which `parseType` reads
back through the parser's type grammar. Checkpoint data files store a
struct column as `binary` holding a one-row chunk of the log encoding,
like lists. `COPY ... TO` Parquet refuses struct columns (`type`); JSON
writes an object, CSV the struct text. The CLI's JSON output writes an
object.

### D8: Refusals

Arithmetic, `||`, string functions and other functions with a struct
argument fail with `type` through the same checks that refuse lists
(`refuseList` generalized to nested types).

## Risks / Trade-offs

- Field access through `Value`s row by row is slower than sharing the
  field vector; good enough first, and the vector layout allows a
  zero-copy version later.
- Column references with more than four parts change the parser's
  `ColumnRef`; qualified stars keep their limits.

## Implementation notes

- A column reference of five or more parts used to be a `syntax` error
  ("at most four parts"); now parts after the fourth are struct fields,
  so `SELECT a.b.c.d.e FROM t` fails with `binding` (column `a.b.c.d`
  does not exist). `tests/slt/catalog/names_and_schemas.slt` changed
  accordingly; the catalog spec only covers table names.
- Reserved words are names after `.` and as field names in `STRUCT(...)`
  (`q.inner.d`, `STRUCT(inner DATE)`), since the spec's fixture has a
  field `inner`.
- The struct text `{}` is a struct with every field NULL (as fields the
  text lacks are NULL); the literal `{}` stays a `syntax` error.
- `struct_extract` carries the field index as a second, constant
  `BIGINT` argument instead of `call.option` (a `u8`), so structs of more
  than 255 fields work.
- The catalog file names struct types as `SqlType.format` writes them;
  `catalog_file.parseStruct` reads them back (quoted names, nested
  parentheses), so a checkpointed struct column survives reopening.
