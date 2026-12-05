## Context

Step 6.4 (grouping-extensions) binds each `GROUP BY` key through
`Binder.groupKey` and deduplicates the keys by `bound.sameExpr`
(`Binder.itemKeys`). The grouped rewrite (`Binder.grouped`) then replaces
every part of a projection, `HAVING`, or window argument that equals a key
with that key's column. Hash aggregation (`exec/aggregate.zig`) emits one
row per group and set, with the keys outside the set NULL. It computes
`grouping()` bits by looking up each argument's key index (the first key
equal to it).

So two select-list items with the same expression (`g AS a1, g AS a2`) are
one key, which is in a set if either alias is. The 6.4 design left this as
an open question; the owner decided on 2026-12-05 to keep keys per
select-list item (`ROADMAP.md`, "Decided"), and that other expressions see
a value while any equal key is in the set (D2).

What PostgreSQL 18.7 and DuckDB 2.0.1 do (all tested locally):

| Query (`t(g)` = 1, 1, 2) | PostgreSQL 18 | DuckDB 2.0.1 | scratchdb after this change |
|---|---|---|---|
| `g AS a1, g AS a2 ... GROUP BY a1, ROLLUP (a2)` | `a2` NULL in `(a1)` | same | same |
| `... GROUP BY 1, ROLLUP (2)` | same as above | same | same |
| `... GROUP BY g, ROLLUP (a2)` | `g` is `a1`'s key; `a2` NULL in `(g)` | rows `(NULL, NULL, 1)`, `(NULL, NULL, 2)` | as PostgreSQL |
| `... GROUP BY a1, ROLLUP (g)` | `g` is `a1`'s key: one key, never NULL | `a2` NULL in `(a1)` | as PostgreSQL |
| `g AS a3` (no key item) under `ROLLUP (a1, a2)`, set `(a1)` | 1 | NULL | 1 |
| `g * 10 AS h` under `ROLLUP (a2, a1)`, set `(a2)` | NULL | NULL | 10 |
| `HAVING g IS NULL` under `ROLLUP (a1, a2)` | only `()` | `(a1)` and `()` | only `()` |
| `grouping(g)` under `ROLLUP (a2, a1)`, set `(a2)` | 0 | 1 | 0 |

PostgreSQL resolves a grouping expression to the first target-list entry
equal to it and nulls a non-key `g` by that entry's key. Its `grouping()`
instead takes the first group clause equal to the argument, so the two
disagree in the last two rows of the table. DuckDB takes the key bound
last.

Also observed: PostgreSQL 18 sorts `ORDER BY 2` (where item 2 is `a2`) by
`a1`'s key and puts subtotal NULLs between values. scratchdb's `ORDER BY`
sorts by the output column's values, so the scenarios list rows in value
order, and the ported test compares row sets (`rowsort`).

## Goals / Non-Goals

**Goals:**
- Keys per select-list item in grouping sets, as specified in the delta
  spec "Grouping sets".
- Expressions equal to several keys, and `grouping()` arguments, are in a
  set when any of those keys is.
- No change for a plain `GROUP BY`, `GROUP BY ALL`, or keys that are not
  repeated.

**Non-Goals:**
- Aliases as `grouping()` arguments.
- Any change to execution apart from `grouping()` bits.

## Decisions

### D1. Key identity: the select-list item, else the expression

`itemKeys` gives each `GROUP BY` item an identity before deduplicating:

- position `n` or alias → select-list item `n` (the alias's item);
- an expression equal (`sameExpr`) to a visible projection → the first
  such projection's item;
- anything else → the expression.

Two items with the same identity are one key (item index equal, or both
without an item and `sameExpr`). `groupKey` already distinguishes the
three forms; it returns the item index alongside the bound key (a new
`GroupKey` result: `expr`, `item: ?u32`). `GroupContext.keys` keeps
`(expr, item)` pairs. `Grouping` gets `item_keys: []const ?u32`, one per
visible projection: the key index of the item, or null.

For an alias, the item is found from `aliases` (which holds the bound
expression, not the index). So `Alias` gets the projection index it names,
set where aliases are appended in `select`. Only then can two aliases with
equal expressions be told apart.

Rejected: identity by AST span (aliases and positions have no span of the
key itself); keeping one key and adding per-item set masks (moves the
problem into execution, which has no notion of select-list items).

### D2. The grouped rewrite: key items first, then any equal key

After `Aggregation` is built, each visible projection `i` with
`item_keys[i] = k` becomes `column k` directly (the item's own key). Every
other expression goes through `grouped`, whose key match changes: it
collects all key indexes whose key is `sameExpr` to the part. With one, the
part becomes that column, as today. With several, it becomes
`coalesce(column k1, column k2, ...)`, in key order.

Why `coalesce` is exact: in any set, the equal keys that are in the set
all hold the group's value of the expression, and those outside it hold
NULL. So the first non-NULL one is the value when any equal key is in the
set (NULL if the value itself is NULL, which is also right), and NULL when
none is. No new node kind is needed. `coalesce` is an existing call
(`bound.Function.coalesce`), which `exec/eval.zig` evaluates lazily per row.
`grouped` builds it with the part's type; every key has the same type
because the keys are `sameExpr` (types included).

Hidden `ORDER BY` projections and window parts go through `grouped` as
well, so they follow the D2 rule. An `ORDER BY` given as a position or
alias refers to the output column, which is the item's own key column.

Rejected: PostgreSQL's rule (the key of the first equal select-list item;
owner's decision of 2026-12-05). It depends on the order of the select
list, and disagrees with PostgreSQL's own `grouping()`.

### D3. Plain `GROUP BY` stays merged

Without grouping sets every key is in the one set, so keys per item change
no value. `groupBy` deduplicates the keys by `sameExpr` as today when it
returns no sets (the "plain" return paths, including one set of all keys).
`item_keys` is then empty, and `grouped` finds exactly one key per part.
This keeps hash tables and the decorrelation paths (domain keys,
`mask_keys`) exactly as they are for all queries that 6.4 already handled
identically. Deduplication happens after the sets are expanded, so set
indexes are remapped only in the "one set of all keys" case, where the set
is dropped anyway.

### D4. `grouping()` over every equal key

`exec/aggregate.zig` maps each `grouping()` argument to the list of all
key indexes `sameExpr` to it (today: the first one). The bit is 1 when
none of them is in the set. `grouping_keys` becomes `[][][]u32`
(per call, per argument, the keys), allocated in the aggregation's `gpa`
and freed in `deinit` as today. `Binder.checkGrouping` is unchanged: an
argument must equal at least one key.

### D5. Decorrelation and subqueries

`decorrelate.zig` prepends domain keys to `Aggregation.keys` and shifts
column references. It never matches expressions against keys, and the
rewrite of D2 has already happened in the binder, so the duplicated keys
need nothing there. `groupedParam` (a subquery's parameter that is a key)
uses `grouped`, so a parameter equal to several keys becomes a `coalesce`
of them; parameters must be key columns or expressions over them, which
holds.

### D6. `ORDER BY` expressions equal to an item key (found while applying)

`orderBy` matched an expression key to the first visible projection
`sameExpr` to it, so `ORDER BY g` sorted by `a1`'s output column, which is
NULL in sets without `a1`: PostgreSQL's rule, not D2. With grouping sets,
`orderBy` now skips projections that are item keys (`item_keys`), so the
expression becomes a hidden projection and goes through `grouped`
(`coalesce` of the equal keys). Under `DISTINCT` an `ORDER BY` expression
must be a select-list item, so there it still matches the first equal
item. Tested in `grouping_sets.slt`.

## Risks / Trade-offs

- [Equal keys hashed twice] A grouping-set query with repeated keys hashes
  the same value twice per set. → Rare, and only with grouping sets
  (D3).
- [`coalesce` over keys in a projection changes plan shapes that tests
  inspect] → No test inspects bound plans for this case. Binder unit tests
  added for D1/D2 pin the new shape.
- [Differs from PostgreSQL and DuckDB for non-key expressions] → The owner
  decided this (D2); the spec records both databases' behavior.

## Migration Plan

Observable results change only for grouping-set queries that repeat an
expression through different select-list items (`feat!` with a `BREAKING
CHANGE:` footer). Nothing is stored.

## Open Questions

None.
