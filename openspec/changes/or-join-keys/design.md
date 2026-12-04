## Context

`src/plan/joins.zig` distributes the conjuncts of a level's `WHERE`
(`pushWhere`) and of each join's `ON` (`addOn`) over the join tree. Conjuncts
over one input are pushed into it, and conjuncts over both inputs go into
the join's condition. `finish` then splits each condition into hash-join
key pairs (`=` across the sides) and a residual (design D4 of
[zig-joins](../archive/2026-12-03-zig-joins/design.md)). An `OR` conjunct is
one opaque unit in all of this. When it references both inputs, it lands in
the residual. Without another equality, the join has no keys and runs as a
nested loop over every pair (`exec/join.zig`). Its one-sided parts filter
nothing before the join.

The callers are the binder (`WHERE` after binding, `ON` per join) and
`plan/decorrelate.zig` (decorrelated subqueries and `LATERAL` inputs). All
of them go through `pushWhere`/`addOn`, so a change there covers every join.

Logic is evaluated eagerly (`exec/eval.zig` evaluates both operands of
`AND`/`OR` on every row), so reordering inside a condition changes no
evaluation. Only pushing into an input can evaluate an expression on rows
that would not have reached it.

## Goals / Non-Goals

**Goals:**
- Hash joins for conditions such as TPC-H Q19, where the key appears in
  every branch of an `OR`.
- Filters derived from the `OR` reach each input and its Parquet pruning.
- Results identical to today's, NULLs included.

**Non-Goals:** see the proposal. In short: no range or `IN` simplification
of derived filters, no general CNF, no `OR`-to-`UNION`, no `EXPLAIN`.

## Decisions

### D1. One rewrite inside `pushWhere` and `addOn`

Both functions first check whether a conjunct is an `OR` that references
both inputs (`side(c) == .both`). If so, they hand it to a new
`splitOr(a, c)`, which returns the common conjuncts, the remaining `OR` (or
none) and that remainder's derived filters for each side. The common
conjuncts and the remainder are then distributed one by one through the
same function, exactly like conjuncts that came from `AND`. Each derived
filter goes through the one-sided path of that function (D3).

A one-sided `OR` is left alone. It already filters its input as a whole,
and `exec/prune.zig` already skips row groups for `OR`s (both branches must
be skippable). If the input is itself a join, `filterInput` hands the `OR`
to that join's `pushWhere`, where the rewrite applies at that level. The
same recursion takes derived filters into nested joins. In the three-input
scenario, the common `a.k = b.k` is left-only for the top join and becomes
a key of the inner join.

Alternatives: rewriting the whole `WHERE` in the binder before distribution
(also rewrites `OR`s over a single table for no gain, and misses
`decorrelate.zig`'s conditions unless repeated there); an optimizer pass
over the finished plan (no such pass exists, and the pushdown rules would
be duplicated).

### D2. Taking out common conditions

`splitOr` flattens the `OR` tree into branches (an `OR` under an `OR`,
not under an `AND`) and each branch into conjuncts (`joins.conjuncts`). A
conjunct of the first branch is common when every other branch has a
conjunct equal to it by `sameExpr` (same tree, same types, same column
indexes; spans ignored). Each common conjunct is removed once from every
branch (the first equal one). Duplicates within one branch are left as
they are. Then:

- if some branch has no conjuncts left, the remainder is dropped
  (absorption: `a OR (a AND c)` = `a`);
- otherwise the remainder is the `OR` of the branches' remaining `AND`s,
  rebuilt left-deep with `andOf` and an `orOf` next to it (spans joined
  from the parts).

Both rewrites are laws of three-valued (Kleene) logic, which is a
distributive lattice: `(a ∧ b) ∨ (a ∧ c) = a ∧ (b ∨ c)` and `a ∨ (a ∧ c) =
a` hold for TRUE, FALSE and NULL. A row passes a filter only when it is
TRUE, so the rewritten condition keeps exactly the same rows, also in an
outer join's `ON`.

`sameExpr` and its helpers (`sameValue`, `sameExprs`) move from
`plan/binder.zig` to `plan/bound.zig` as public functions. The binder keeps
using them for `GROUP BY` matching. When volatile functions (`random()`)
arrive, `sameExpr` must not treat two calls as one for this rewrite. Today
no function is volatile; this is recorded under "Risks".

Cost: for `b` branches of `k` conjuncts, O(b·k²) tree comparisons at bind
time, which is negligible.

### D3. Derived filters

For the remainder (it still references both inputs, or it would have been
pushed as a whole) and each side `s`, collect in every branch the
conjuncts with `side(conjunct) == s`. Constant conjuncts (`.none`) count for
neither side. If every branch has at least one, the derived filter is
`OR_i (AND of branch i's s-conjuncts)`. It is implied by the remainder: a
row of side `s` for which it is not TRUE makes every branch not TRUE (an
`AND` with an operand that is not TRUE is not TRUE), so no pair with that
row can pass. Filtering the input with it removes only rows that the
condition would reject.

A derived filter is pushed only where a conjunct over that side may be
pushed by the existing table (D4 of zig-joins), so it goes through the
same branches of `pushWhere`/`addOn`:

| | left-derived | right-derived |
|---|---|---|
| `WHERE`, inner/cross | push into left | push into right |
| `WHERE`, left join | push into left | dropped |
| `WHERE`, right join | dropped | push into right |
| `WHERE`, full join | dropped | dropped |
| `ON`, inner/cross | push into left | push into right |
| `ON`, left join | dropped | push into right |
| `ON`, right join | push into left | dropped |
| `ON`, full join | dropped | dropped |

"Dropped" is safe because the filter is redundant: the remainder, which
stays where it was, still decides. The functions are restructured so that
the one-sided case is a helper (`pushOneSided(j, c, s, origin) bool`) that
both the normal path and the derived path call; for derived filters a
`false` (not pushable) discards the filter instead of keeping it.

The remainder still goes to the condition (or stays above), so the
expressions of a derived filter are evaluated twice for rows that pass it.
The extra work is one filter over the input. In exchange, the join's
build side gets smaller, its probe side shrinks, and Parquet input skips
row groups.

### D4. Tests

Results and pruning are SQL-visible and go into
`tests/slt/query-execution/or_conditions_in_joins.slt`, one block per
scenario. The pruning scenarios fail with `io` without the change (checked
against the engine before this change: all six failed so). Every expected
result was checked against DuckDB v2.0.1. That a condition became a hash-join
key is not visible in results (there is no `EXPLAIN`), so the scenarios
"A condition common to every branch is a join key", "A branch made only of
common conditions drops the OR" and "OR conditions in a join of three
inputs" also get unit tests in `plan/binder.zig` (`bindSql`), which check
the bound join's `left_keys`, `right_keys` and `residual`. `splitOr` gets
unit tests in `plan/joins.zig` for flattening, duplicates, absorption and
constant conjuncts.

## Risks / Trade-offs

- [Errors from pushed expressions] A derived or common filter evaluates its
  expressions on input rows the join would discard, so `(a.k = b.k AND 1 /
  a.x > 0) OR ...` can now fail with division by zero for an `a` row that
  matches nothing. → Same as every pushed conjunct today. PostgreSQL and
  DuckDB behave alike (the standard leaves evaluation order open). Stated
  in the spec.
- [Volatile functions] Taking out a common `random() < 0.5` would turn two
  draws into one. → No volatile function exists yet. When one is added,
  `sameExpr` gets a volatility check. Recorded as a pitfall in `AGENTS.md`
  "Engine notes" when this change is archived.
- [Larger conditions] Derived filters copy expressions, so a very wide `OR`
  is evaluated once more per input row. → Bounded by the size of the
  query's text. Only filters for which every branch has a part are built.

## Migration Plan

None. No observable behavior other than speed and fewer reads.

## Open Questions

None.
