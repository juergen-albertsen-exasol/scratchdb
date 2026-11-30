## Context

Decided in the step-2 exploration (see `ROADMAP.md`): unaliased columns are
named after their SQL text, and users see SQL type names. Today the session
layer passes statement text straight to DataFusion (`SessionContext::sql`), so
names come from DataFusion's logical expressions, and `DESCRIBE` prints
`DataType`'s Arrow display.

## Goals / Non-Goals

**Goals:** SQL-text column names at every query level; one Arrow→SQL
type-name mapping used by `DESCRIBE` and `typeof()`; `DESCRIBE <table>`.

**Non-Goals:** `information_schema.columns` type names (step 2b); rewriting
DataFusion error texts; parsing SQL type names back into Arrow types (DataFusion
already does that for `CAST`/`CREATE TABLE`).

## Decisions

**D1. Name columns by rewriting the AST before planning.** Parse each statement
with DataFusion's `DFParser`, walk it with sqlparser's `VisitorMut`, and for
every `SELECT` (including subqueries, CTEs and set-operation branches) turn each
`SelectItem::UnnamedExpr` that is not a plain or qualified identifier into
`ExprWithAlias` with a quoted identifier. Then plan the modified statement with
`SessionState::statement_to_plan` and execute as before.
- Name text: slice the original statement using the expression's span
  (`Spanned::span()`, line/column → byte offset) and collapse whitespace runs.
  Spans are not exact for every expression type: for function calls
  sqlparser 0.63 ends the span before the closing parenthesis (`count(*)` is
  reported as `count`). So the slice is accepted only if it re-parses to an
  expression with the same AST, trying the span end and then the position after
  each following `)` (up to 32); otherwise the AST's `Display` is used.
- Duplicates: track output names in the select list (aliases, column names,
  generated names); a generated name that collides gets `_1`, `_2`, ...
  Explicit aliases are never renamed.
- Alternative: rename columns after planning (a final projection over the
  logical plan). Rejected: it would not reach subqueries, so outer queries could
  not reference inner names by their SQL text, and the original text is no
  longer available at that point.

**D2. One type-name mapping.** `scratchdb_core::types::sql_type_name(&DataType)`
implements the `sql-types` table. Representation variants collapse to one name
(`Utf8`/`LargeUtf8`/`Utf8View` → `VARCHAR`, all binary → `BYTEA`, `Date32`/
`Date64` → `DATE`, `Time32`/`Time64` → `TIME`, list variants → `T[]`),
dictionary and run-end encodings report their value type. Unmapped types fall
back to the Arrow display. Step 2b reuses it for `information_schema`.

**D3. `typeof(expr)`** is a scalar UDF (`ScalarUDFImpl`, signature: any one
argument, immutable) returning `Utf8`; it maps the argument's data type with D2
and returns a scalar, so it costs nothing per row. It is registered after the
built-ins, replacing any DataFusion function of the same name.

**D4. `DESCRIBE <name>`.** The existing pre-parser routes `DESCRIBE` followed
only by identifiers and dots to the same describe path as Parquet sources
(`SELECT * FROM <name>`, schema → rows), now printing `sql_type_name`. Other
`DESCRIBE` forms still go to DataFusion.

## Risks / Trade-offs

- [Breaking change to column names] → acceptable before any release; the SLT
  suite and CLI tests are updated in the same change.
- [Span inaccuracies in sqlparser] → re-parse check with `Display` fallback;
  the fallback may differ from the written text only in whitespace or
  keyword case.
- [Planning from a modified AST could diverge from `SessionContext::sql`] →
  use the same `SessionState` path DataFusion uses internally
  (`statement_to_plan` + `execute_logical_plan`), with the same SQL options.
- [Quoted alias names with special characters, e.g. `"x + 1"`] → aliases are
  quoted identifiers, so any text is valid; referencing them requires double
  quotes, as the spec scenario shows.

## Open Questions

None.
