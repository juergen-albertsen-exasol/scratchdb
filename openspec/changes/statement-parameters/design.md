## Context

Step 16.3 was split on 2026-12-17: this change (16.3.1) brings statement
parameters to the engine and SQL, step 16.3.2 the Flight SQL calls on top
of it. Three decisions of that day hold (rows in `ROADMAP.md` "Decided"):
parameters are part of SQL with `PREPARE`/`EXECUTE`/`DEALLOCATE`;
parameter types come from context when the statement is prepared, with an
optional type list (PostgreSQL's model, not DuckDB's typing by value at
each `EXECUTE`); `$n` and `?` are both accepted but never mixed.

Today the tokenizer rejects `$` and `?`. The binder already types an
untyped quoted literal from its context (`bound.Expr.untyped`, resolved
by `Binder.adaptTo` and `Binder.coerce`), which is exactly the typing a
parameter needs.

## Goals / Non-Goals

**Goals:** parameters in SQL text, typed at `PREPARE`; the three
statements; the two `information_schema` tables; a session API that
reports parameter types and result columns for step 16.3.2.

**Non-Goals:** Flight SQL (16.3.2); caching bound plans across
`EXECUTE`s; named parameters; parameters in DDL, `COPY`, `CREATE TABLE
... AS` or settings.

## Decisions

### D1. Tokens and AST

The tokenizer gets one kind, `parameter`: `?`, or `$` followed by digits
(the span covers them). `$` without a digit stays "unexpected
character". The parser turns it into `ast.Expr.Kind.parameter: u16` (the
number, from 1), checking the range (1 to 65535) and the form: the parser
remembers the first form it saw (`param_form`) and fails on the other
with "cannot mix ? and $n parameters"; each `?` takes `++question_count`.
It keeps `parameters`, the highest number, and `first_parameter`, the
position of the first one, for messages.

Why not number `?` in the binder: the numbering is textual (left to
right), and the binder visits clauses in its own order (`ORDER BY` keys,
`WINDOW` definitions, ...). Rejected: SQLite's mixing rule (`?` after
`$2` is `$3`) and DuckDB's (`?` is `$1` after `$1`), see the roadmap row.

### D2. Where parameters are allowed: in the parser

`parser.parse` (every statement a user or interface runs, view texts and
defaults through `parseQuery`/`parse`) fails with `syntax` when the
statement holds a parameter and is not `PREPARE`: "parameters ($1, ?)
are allowed only in a prepared statement", hint `PREPARE name AS ...,
then EXECUTE name(...)`. Inside `PREPARE`, a parameter in a statement
other than a query, `INSERT`, `UPDATE`, `DELETE` or `MERGE` fails with
"parameters are allowed only in queries, INSERT, UPDATE, DELETE and
MERGE". `PREPARE` of `PREPARE`, `EXECUTE` or `DEALLOCATE` is a syntax
error too (it would let `EXECUTE` recurse).

`parser.parsePrepared(arena, source, failure)` parses a statement that
may hold parameters (with the same rules as inside `PREPARE`) and
returns it with its parameter count; `EXECUTE` uses it, and step 16.3.2
will for `CreatePreparedStatement`.

Checking in the parser (not the binder) catches parameters in statements
that are never bound in full (a `DEFAULT $1`, a view's text) and gives
one category for every misplaced parameter, the one the reference spec
names (`Error [syntax]:` for `SET ... = $1`).

### D3. The statements

`PREPARE name [(type, ...)] AS statement`, `EXECUTE name [(value,
...)]`, `DEALLOCATE [PREPARE] {name | ALL}` are recognized as a
statement's first word only, like `MERGE` (`prepare`, `execute`,
`deallocate` stay names). `ast.Prepare` holds the name, the type names,
the statement, its span (`statement_span`, the text that is kept) and the
parameter count; `ast.Execute` the name and the value expressions;
`ast.Deallocate` the name or `all`.

### D4. The session's prepared statements

`Session.prepared` is a list of `Prepared` (name, the statement's text,
parameter types, result columns of a query or null), allocated with the
database's accounting allocator and freed by `DEALLOCATE` and
`Session.deinit`. Names compare ASCII case-insensitively; a list (not a
map) because sessions hold few. Types are `SqlType` values; nested types
point into the database's `ListTypes`, which lives as long as the
database.

`PREPARE` and `DEALLOCATE` change the session, not the catalog, so they
are not undone by a rollback (PostgreSQL behaves the same; tested). `
PREPARE` still runs inside the statement's transaction (`runInTransaction`)
because binding needs the catalog the session sees.

### D5. Typing at PREPARE: two bindings over placeholders

The binder's `Env` gets `parameters: ?*Parameters`:

```zig
pub const Parameters = struct {
    /// One per parameter; null while preparing for a type not fixed yet.
    types: []?SqlType,
    /// The values of EXECUTE (expressions in the binder's text); null
    /// while preparing.
    values: ?[]const *const ast.Expr = null,
    /// Bound values, one per parameter, made on first use (EXECUTE).
    bound: []?*const bound.Expr,
};
```

Preparing binds the statement twice:

1. **Inference.** A parameter whose type is not fixed binds as an
   *untyped placeholder*: an untyped `VARCHAR` constant `''` (so every
   check that accepts a quoted literal accepts it) with
   `bound.Expr.parameter = n`. `coerce` and `adaptTo` look at
   `parameter` first: they fix `types[n-1]` (the target type; in
   `adaptTo`, the other operand's type, `DECIMAL(38,s)` for a decimal
   and `VARCHAR` for `NULL`) and return a *typed placeholder*, a NULL
   constant of that type. A parameter whose type is already fixed binds
   as a typed placeholder directly. Types still null afterwards become
   `VARCHAR`.
2. **Result.** The statement is bound again with all types fixed (every
   parameter a typed placeholder) to give the result columns, which is
   what `EXECUTE` binds too, so they agree.

Rejected: a new `bound.Expr.Kind` for parameters. Every exhaustive switch
over expression kinds (evaluation, the walkers of joins, decorrelation,
pruning) would need a case for a node that must never reach execution.
Placeholders are constants, which every part already handles; they never
run, since a prepared plan is not executed.

Known limits of placeholders: a function that needs a constant argument
at bind time (a field name in `date_part`, the places of `round` on a
decimal, a struct field by text) sees `''` or NULL while preparing and
may fail the `PREPARE`; at `EXECUTE` the value is there. Written with a
literal in the statement they work as before.

### D6. EXECUTE: binding again with the values

`EXECUTE` looks the name up and checks the number of values, then
parses the prepared text again and runs it in place of the `EXECUTE`
(`runParsed`, the part of `runStatement` after parsing), so every
statement kind runs exactly as if written directly, inside the session's
transaction. The binder's text must contain the spans of both the
statement and the values (error messages quote them), so the session
builds `<EXECUTE text>\n<prepared text>` and parses the statement from a
copy whose first part is spaces (the arrangement of views and defaults,
"A default's spans" in `AGENTS.md`).

With `Parameters.values` set, a parameter binds its value (once; later
uses share the bound expression) through `constantExpr` (no columns,
aggregates or windows) and converts it to its type: an untyped literal
through `coerce` (a `type` failure names the literal), anything else
through the rules of `assignConversion` with the message `parameter $n
of type T cannot take a value of type U`. Binding again each time makes
`EXECUTE` see the current catalog: a dropped table fails with `binding`,
an added column shows. Rejected for now: keeping the bound plan, which
would need invalidation on catalog changes; binding is cheap next to
running a query.

### D7. `Session.prepare` for interfaces

`Session.prepare(text) -> PrepareOutcome` prepares a statement under no
name for step 16.3.2: it returns the parameter types and the result
columns (or a failure) and keeps nothing. `PREPARE` uses the same
function and stores the result. Running with values from Arrow batches
is step 16.3.2's.

### D8. `information_schema` tables

`prepared_statements(name, statement)` and
`prepared_statement_parameters(statement_name, ordinal_position,
parameter_name, data_type)` are built from the session's list
(`Held.prepared`, passed to `introspection.Source`). Two tables instead
of a list column: `information_schema` has no list columns, and
`data_type` matches `columns.data_type`. PostgreSQL has
`pg_prepared_statements` (with a `regtype[]` column), DuckDB
`duckdb_prepared_statements()` (with a `VARCHAR[]`); neither is part of
the SQL standard.

## Risks / Trade-offs

- [A placeholder differs from a real value where the binder folds or
  inspects constants] → only the functions named in D5 read constant
  values at bind time; their `PREPARE` fails rather than guessing, and the
  limit is in the design.
- [`EXECUTE` result columns may differ from `PREPARE`'s when the catalog
  changed] → intended (the statement is bound again); step 16.3.2 sends
  the columns `EXECUTE` binds.
- [`$65535` allocates 65,535 type slots] → bounded (a few hundred KiB),
  and PostgreSQL has the same limit.
