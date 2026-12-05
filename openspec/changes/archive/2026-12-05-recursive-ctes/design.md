## Context

This is step 6.6 of `ROADMAP.md`. The code it builds on:

- **Parsing.** `Parser.withClause` reads `WITH name [(columns)] AS [[NOT]
  MATERIALIZED] (query), ...` into `ast.Query.with`. It fails on
  `RECURSIVE` with "WITH RECURSIVE is not supported yet". A set operation
  is `ast.Body.set_operation`, left-associative. A parenthesized operand
  keeps its own `ORDER BY`/`LIMIT`, and `((q))` is `q`.
- **Binding.** `Binder.withClause` binds each CTE in order onto
  `Binder.ctes` (a `CteEntry`: name, columns, `*bound.Cte`, uses, hint,
  frame depth), and `later_ctes` gives forward references their hint.
  `tableRef` finds a name with `findCte` and makes a `.cte` source.
  `Binder.query` decides `materialize` when the query ends (hint, else
  used more than once; never for a correlated body).
  `Binder.setOperation` binds both operands with `setOperand`, unifies
  each column pair, coerces both operands' projections, and returns
  `resultLevel` over a `.set_operation` source.
- **Execution.** `pipeline.runQuery` runs a `.cte` source in place
  (`runQuery(c.query)`), or, when it is materialized, pushes the batches
  `subquery.Runner.cteRows` kept from the first run, a run that ignores
  `stop`. `UNION` runs as `UNION ALL` plus the level's `distinct`
  (`exec/distinct.zig`, which passes on the first row of each group). The
  runner also holds the domains and kept build sides of decorrelated
  queries (`Plan.domains`, `Plan.kept_builds`).

The owner decided on 2026-12-05 (the "Recursive CTEs" row of the
"Decided" table, and one later question):

- **Scope:** the basic form only.
- **Rounds:** 1,000,000 at most, as an `execution` error; an outer
  `LIMIT` still stops early.
- **References:** anywhere in `FROM`, but not in expression subqueries.
- **Types:** the starting part decides, with lossless conversions only.
  A decimal column becomes `DECIMAL(38, s)`, taking the starting part's
  scale.
- **Correlation:** a correlated recursive CTE is a `binding` error.

The comparisons behind these are in the proposal.

Not asked separately:

- **Forward references** under `RECURSIVE` stay a `binding` error, as in
  DuckDB 2.0.1; PostgreSQL 18 allows them (both tested).
- **Per-run `ORDER BY`/`LIMIT`:** a parenthesized part may carry them, as
  in both databases.
- **Out-of-range values:** a conversion fails as the same `CAST` fails.
  For integers and decimals that is category `type` today ("200 is out of
  range for TINYINT", runtime casts included). The roadmap row said
  `execution`, but a second error path for the same failure would only
  confuse.

## Goals / Non-Goals

**Goals:**
- `WITH RECURSIVE` with `UNION` and `UNION ALL` wherever `WITH` is
  allowed.
- References anywhere in `FROM`.
- Streaming when the CTE is inlined, so `LIMIT` and `EXISTS` stop the
  recursion.
- Errors that name the CTE.

**Non-Goals:**
- `SEARCH`/`CYCLE`, `USING KEY` and correlated recursive CTEs.
- References in expression subqueries, and mutual recursion.
- A round-limit setting (step 12).
- Stopping a materialized recursive CTE early.

## Decisions

### D1. Parser and AST

- `ast.Query` gains `recursive: bool`, set by `WITH RECURSIVE` and
  covering the whole list.
- After `WITH`, `recursive` is the keyword only when a name follows it.
  So `WITH recursive AS (...)` and `WITH recursive(x) AS (...)` define a
  CTE named `recursive`, which today's parser refuses.
- The "not supported yet" error and its unit test go.

### D2. Bound plan

Two new `bound.Source` kinds:

- **`recursive: *const Recursive`.** The source of the level that is a
  recursive CTE's query:

  ```zig
  pub const Recursive = struct {
      name: []const u8,          // for messages
      anchor: *const Query,      // the starting part, projections of the CTE's types
      step: *const Query,        // the recursive part, likewise
      all: bool,                 // UNION ALL
      slot: u32,                 // the CTE's slot: its working table in the runner
      /// Statement slots bound inside `step`, reset before each run.
      cte_slots: [2]u32,         // [first, end) of CTE buffer slots
      kept_builds: [2]u32,       // [first, end) of kept build-side slots
  };
  ```

  The CTE's query is `resultLevel(.{ .recursive = r }, columns, false,
  empty order, null)`: identity projections, no `distinct` (the
  recursion removes duplicates itself, D5). `bound.Cte` stays unchanged,
  so materialization (`Binder.query`) and `cteRows` work as for any CTE.
- **`working: u32`** (the CTE's slot). It reads the rows the previous run
  added. Its column types are the CTE's.

Using the CTE's slot as the working-table index needs no new plan
counter: a slot belongs to exactly one CTE.

### D3. Binding a `WITH RECURSIVE` list

`CteEntry` gains `state`:

| state | set while binding | a reference |
|---|---|---|
| `ready` | — (every CTE once bound; every CTE without `RECURSIVE`) | `.cte` source, as today |
| `wrong_form` | the body of a CTE whose query is no `UNION [ALL]` (single query, `INTERSECT`, `EXCEPT`, `BY NAME`) | `binding`: `recursive query "t" must have the form: starting part UNION [ALL] recursive part` |
| `clause` | a `UNION [ALL]` body with `ORDER BY`/`LIMIT`/`OFFSET`/`FETCH` on the whole | `binding`: `ORDER BY is not allowed on recursive query "t"`, with a hint to put the recursive part in parentheses to order or limit each run |
| `starting` | the left operand of a candidate | `binding`: `recursive query "t" refers to itself in its starting part` (hint for `a UNION ALL b UNION ALL c`: `a UNION ALL (b UNION ALL c)`) |
| `working` | the right operand of a candidate | `.working` source (D2) |

The entry is pushed before its body is bound, so a reference finds it.
Without a reference, the states have no effect, and the CTE binds exactly
as it does today. Under `RECURSIVE`, `withClause` does the following for
each CTE:

1. **Not a candidate:** push the entry as `wrong_form` or `clause`, bind
   the body as today, set it `ready`.
2. **Candidate** (body is `UNION [ALL]` without `BY NAME`, no clauses on
   the whole):
   - Bind the left operand with `setOperand`, entry `starting`.
   - Derive the CTE's columns from the left operand (D4), apply the
     column list's names, and set the entry `working` with those
     columns.
   - Remember `b.cte_slots`, `b.kept_builds` and the entry's `uses`.
   - Push the slot onto `Binder.open_recursions`, then bind the right
     operand with `setOperand` and pop it.
3. **No new reference** while binding the right operand: this is an
   ordinary `UNION`. `setOperation` is split into binding the operands and
   `combineSetOperation(so, left, right, order)`. The candidate calls the
   second with the operands it already has, so a non-recursive `UNION`
   under `RECURSIVE` types as it does today.
4. **Otherwise:**
   - `decorrelate.correlated(left)` or `correlated(right)` is the
     "outer query" `binding` error.
   - Convert the right operand's projections and coerce the left's (D4).
   - With `UNION`, refuse list columns as `setOperation` does.
   - Build `Recursive` with the slot ranges `[remembered, current)`, and
     set the CTE's query to the level of D2.

**Expression subqueries.** When `subqueryQuery` has bound a subquery,
`readsWorking(query, open_recursions)` walks its sources, including the
bodies of `.cte` sources and every nested query. If it finds a `.working`
source of a slot that is open, binding fails: `recursive reference to "t"
must not appear in a subquery`.
- One walker covers both a direct reference and one through a CTE defined
  inside the recursive part.
- A recursion opened inside the subquery is not in the list when the
  check runs (it was popped), so a recursive CTE inside a subquery works.

**Rejected:**
- *Scanning the AST for self-references before binding.* That needs a
  second walker over every AST expression and table reference, with
  shadowing by inner `WITH`s, and duplicates what binding resolves anyway.
- *Binding the body twice* (once to detect, once for real). It leaves
  orphan subquery entries and slots behind.

### D4. Column types

- **Starting part.** Untyped literals are finished as by `unify` over one
  expression (a quoted literal becomes `VARCHAR`). A
  `DECIMAL(p,s)` column becomes `DECIMAL(38,s)`. Every other type stays.
  The left operand's projections are coerced to these types.
- **Recursive part.** `recursiveConversion(from, to)` decides each
  column. It allows:
  - `from == to`;
  - `from` `NULL`;
  - an untyped literal that `adaptTo(to)` accepts;
  - an integer into an integer or a decimal;
  - a decimal with scale ≤ the column's;
  - `REAL` into `DOUBLE`.

  The value then becomes a `coerce` cast, which fails at run time as
  `CAST` does. Anything else is the `type` error:

  ```
  recursive query "t" column "n" has type BIGINT in its starting part but DECIMAL(20,1) in its recursive part
  hint: cast the starting part's column to a type that holds both, e.g. CAST(... AS DECIMAL(20,1))
  ```

  The type in the hint is `commonType(starting, recursive)` when there is
  one; otherwise the hint just says to cast the starting part.

**Rejected:**
- *Unifying both parts by a fixpoint* (bind the recursive part with the
  starting part's types, unify, rebind until stable). Decimal arithmetic
  grows precision or scale on every pass, so it either never settles or
  needs an arbitrary cap. The rebinding also has D3's problems.
- *Casting anything silently* (DuckDB's rule). It changes results without
  a word: `1.5` becomes `2`.

### D5. Execution: `runRecursive`

`pipeline.runQuery` gets `.recursive => |r| try runRecursive(x, r,
sink)` and `.working => |slot|` (push the runner's working batches for
`slot`, stop on `stop`; a slot without a working table is an `internal`
error).

```
runRecursive(x, r, sink):
    rounds: Rounds{ downstream = sink }      // copies each batch into rounds.next, forwards it
    head = rounds.sink()
    distinct = if !r.all: Distinct.init(gpa, column types, head); head = distinct.sink()
    runQuery(x, r.anchor, head)
    runs = 0
    while !rounds.stopped and rounds.next has rows:
        if runs == x.env.recursion_limit: fail execution
            "recursive query \"t\" did not end after 1000000 runs of its recursive part"
            hint: "add a condition to its recursive part that stops it, e.g. WHERE n < 100"
        runs += 1
        swap rounds.current / rounds.next; reset the new rounds.next
        runner.working[r.slot] = rounds.current batches
        runner.resetSlots(r.cte_slots, r.kept_builds)
        runQuery(x, r.step, head)
    runner.working[r.slot] = previous value (null, or an outer run's table)
```

- **`Rounds`** keeps two `ArenaAllocator`s over `x.gpa` (the session's
  accounting allocator) and alternates them. Each run's rows are copied
  into the arena of `next` with the batch copy that `subquery.Buffer`
  uses today. That copy is moved into a shared helper, since strings
  must outlive the push.
  - Resetting the arena of the old `current` frees the run before last.
    Memory therefore holds two runs at a time, plus the duplicate table
    for `UNION`.
  - Rows go downstream in the same push, so an inlined CTE streams.
- **`UNION`:** one `Distinct` (hash on all columns, NULL equal to NULL)
  for the whole recursion, in front of `Rounds`. A row seen in any earlier
  run, or earlier in this run, is not passed on, so it neither reaches the
  result nor the next working table. The CTE's level has no `distinct`
  of its own (D2).
- **`stop`:** when the downstream says `stop`, `Rounds` records it and
  passes it up. The running part's pipeline ends, and the loop does not
  start another run. A materialized CTE runs through `cteRows`, whose
  buffer never says `stop`, so it runs to the end or the limit, as the
  spec says.
- **The limit:** `pipeline.Env.recursion_limit` (default `1_000_000`)
  exists so that unit tests can lower it; SQL cannot change it until step
  12. The check comes before run `limit + 1`. So `n < 1000000` (999,999
  runs add rows, run 1,000,000 adds none) succeeds, and `n < 1000001`
  fails.
- **Resetting statement slots.** Within the recursive part, a CTE
  materialized from the working table (`WITH u AS MATERIALIZED (SELECT n
  FROM t)`) and a kept build side filled from it (a `LATERAL` input
  reading `t`) must not keep their first run's rows.
  - `Runner.resetSlots` frees the CTE buffers in `cte_slots` and marks
    them unfilled, and deinits the kept build sides in `kept_builds`.
  - The ranges are exactly the slots bound inside the recursive part
    (D3), so CTEs and build sides outside it keep their rows.
  - Subquery results need no reset: a subquery cannot read the working
    table (D3), so its result is the same in every run. A correlated
    one's entries are keyed by its parameters.
  - A recursive CTE nested in the recursive part has its slot in the
    range, and its own runs set its working table.
- **Several references** in one run all read the same working batches;
  pushing them is read-only. A join builds its hash table from them anew
  in every run.

**Complexity.** Each row is copied once into a working table and, with
`UNION`, hashed once. Each run costs one pipeline setup for the recursive
part, about microseconds: a recursion of 1,000,000 one-row runs is
dominated by that setup. This is semi-naive evaluation; for a recursive
part that reads the CTE once, it is the standard fixpoint. With several
references, every reference reads only the previous run, as in DuckDB.
So `a.n + b.n` combines rows of the same run only.

**Rejected:**
- *Always materializing a recursive CTE.* An outer `LIMIT` could not stop
  it.
- *A working table in the plan's CTE buffers.* Those last for the
  statement and are filled once; the working table changes every run.

### D6. Walkers

Every switch over `bound.Source` gets the two kinds:
- `decorrelate.zig`: `correlated`, `usedParams`, `remap`, `rewrite`;
- `joins.zig`: pushdown and `read` flags;
- the binder's walkers;
- `pipeline.zig`.

- **`.working`** is a leaf without parameters, like `.domain`.
- **`.recursive`** visits `anchor` and `step`.
- Rewriting a `.recursive` source for a domain cannot happen, since a
  correlated recursive CTE fails binding. The rewrite returns an
  `internal` error rather than `unreachable` (no panics on paths input
  can reach).

### D7. Messages

| Case | Category | Message (fragment pinned by tests) |
|---|---|---|
| self-reference in a query that is no `UNION [ALL]` | binding | `recursive query "t" must have the form: starting part UNION [ALL] recursive part` |
| self-reference in the starting part | binding | `recursive query "t" refers to itself in its starting part` |
| `ORDER BY`/`LIMIT`/`OFFSET`/`FETCH` on the whole | binding | `ORDER BY is not allowed on recursive query "t"` (the clause's name) |
| reference in a subquery | binding | `recursive reference to "t" must not appear in a subquery` |
| outer reference | binding | `recursive query "t" cannot use columns of an outer query yet` |
| type mismatch | type | D4 |
| limit | execution | D5 |

## What implementation changed or revealed

- **The body's own `WITH`.** A candidate's query may carry a `WITH` of its
  own (`WITH RECURSIVE t AS (WITH s AS (...) SELECT ... UNION ALL SELECT
  ... FROM t)`, PostgreSQL's with.sql:1158). It stays a candidate; its
  CTEs are bound in the `starting` state, before the left operand, and
  are in scope in both operands. So a self-reference inside them is the
  "starting part" error (PostgreSQL says "within a subquery", DuckDB
  refuses it too; with.sql:977 and 1198).
- **`FETCH`** is merged into `ast.Query.limit` by the parser; the new
  flag `ast.Query.fetch` lets the clause error name it.
- **`working_refs`.** References in the `working` state are counted apart
  from `uses`, so they do not make the CTE materialized, and the count
  decides the ordinary-`UNION` fallback (D3, step 3).
- **Decorrelation.** `decorrelate.zig` has no diagnostic and returns only
  `OutOfMemory`; since the binder refuses a correlated recursive CTE
  before any rewrite, `.recursive` and `.working` join the existing
  "never correlated" arm (as `.domain` does) instead of an `internal`
  error (D6).
- **CTE buffers per slot.** Materialized CTE rows lived in the runner's
  statement arena, which a reset cannot free piecemeal. Each CTE slot now
  has its own arena, so `resetSlots` frees a slot's rows.
- **Cost per run.** In a debug build a run of `SELECT n + 1 FROM t WHERE
  n < ...` took 0.3 ms (2 µs in a `safe` build): Zig's debug allocator
  records a stack trace per allocation, and each run set up its
  pipeline's arenas from the session allocator. The recursive part now
  runs with an `Exec` whose `gpa` is an arena that each run resets
  (`retain_capacity`), which makes 1,000,000 runs take seconds in debug
  builds too, so the spec's 1,000,000-run scenarios stay SLT records (the
  "Risks" fallback was not needed). Everything a run's pipelines hold is
  freed when the run ends; what outlives a run (Rounds, the `UNION`
  duplicate table, the runner's buffers and kept build sides) uses the
  session allocator.
- **A latent allocator mismatch.** `join.Join` grew a kept build side's
  lists with its own `gpa` instead of the build's; harmless while both
  were the session allocator, it broke once the join ran in the per-run
  arena. The build's lists now always grow with `Build.gpa`.
- **Aggregates in the recursive part.** `sum` over `BIGINT` is
  `DECIMAL(38,0)`, so `SELECT 1 UNION ALL SELECT sum(n) FROM t` is the
  `type` error of D4 (DuckDB returns `1` forever; PostgreSQL refuses
  aggregates). `count(*)` (`BIGINT`) and `max(n)` keep the column type.

## Risks / Trade-offs

- [The 1,000,000-run scenarios take long in a debug build] → Measure them
  when the tests are written. If they take more than a few seconds, the
  SLT records keep the boundary as a cheaper query (one-row runs with
  nothing else), and a unit test runs the same boundary with
  `Env.recursion_limit` lowered to 1,000.
- [A materialized recursive CTE without a stopping condition runs to the
  limit even under `LIMIT`] → Specified. The error names the limit, and
  PostgreSQL's lazy reading can come later without changing results.
- [A `UNION` over many distinct rows holds them all in its hash table] →
  The same as `SELECT DISTINCT`; `memory_limit` (step 13) bounds it.
- [Semi-naive evaluation differs from a full fixpoint for recursive
  parts with several references] → It is DuckDB's behavior. PostgreSQL
  refuses those queries, so nothing PostgreSQL accepts changes.
- [Resetting slot ranges relies on slots being allocated in binding
  order] → `cte_slots` and `kept_builds` are counters incremented while
  binding. A unit test checks that a materialized inner CTE and a `LATERAL`
  build side inside the recursive part get reset.

## Open Questions

None for this change. `SEARCH`/`CYCLE`/`USING KEY` and correlated
recursive CTEs are open questions in `ROADMAP.md`.
