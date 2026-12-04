## 1. Tests first

- [x] 1.1 `tests/slt/query-execution/or_conditions_in_joins.slt` (`# spec: openspec/specs/query-execution/spec.md — OR conditions in joins`): one block per scenario of "OR conditions in joins", with the queries and rows of the spec. Scenarios: "A condition common to every branch is a join key", "A branch made only of common conditions drops the OR", "A common condition on one side is pushed into that side", "Derived filter after a common join key", "Derived filter without a join key", "No derived filter when a branch has no conjunct over the input", "WHERE derives filters only for the preserved side of an outer join", "A common condition on the NULL-supplying side stays above the join", "ON derives filters only for the NULL-supplying side", "OR conditions in a join of three inputs". Confirm that the pruning blocks fail with `io` before the implementation.
- [x] 1.2 Unit tests in `src/plan/binder.zig` (`bindSql`) for the join keys: "A condition common to every branch is a join key" (one key pair `a.k`/`b.k`, residual the `OR` of the rest), "A branch made only of common conditions drops the OR" (one key pair, no residual), "OR conditions in a join of three inputs" (a key on the inner and on the outer join).

## 2. Moving `sameExpr`

- [x] 2.1 Move `sameExpr`, `sameExprs` and `sameValue` from `src/plan/binder.zig` to `src/plan/bound.zig` as public functions; the binder calls `bound.sameExpr` (pure refactor, `zig build unit` passes).

## 3. Taking `OR` apart

- [x] 3.1 `joins.splitOr` (design D2, D3): flatten the branches, take out the common conjuncts, rebuild the remainder (or drop it by absorption), and build the derived filter for each side; with an `orOf` helper next to `andOf`. Unit tests in `src/plan/joins.zig`: nested `OR`s flattened, a conjunct appearing twice in one branch, absorption, constant conjuncts that count for no side, no derived filter when a branch lacks a side's conjunct.
- [x] 3.2 Restructure `pushWhere` and `addOn` so that the one-sided case is a helper that reports whether the conjunct was pushed (design D3), with the existing unit tests unchanged.
- [x] 3.3 In `pushWhere` and `addOn`, send a two-sided `OR` through `splitOr`: distribute the common conjuncts and the remainder like conjuncts of their own, push each derived filter through the one-sided helper, and discard it where that is not allowed. The tests of 1.1 and 1.2 pass.

## 4. Docs

- [x] 4.1 `AGENTS.md` "Engine notes", step 3 (the paragraph on `plan/joins.zig`): `OR` conjuncts are split into common conditions, a remainder and derived filters; pitfall: `sameExpr` must exclude volatile functions once they exist. `ARCHITECTURE.md`: mention the rewrite where it describes join pushdown, if it does.
- [x] 4.2 `ROADMAP.md`: step 6.2 `in progress` with a link to this change (on proposing), `done` with the archive link and 6.3 `next` (on archiving).

## 5. Verification

- [x] 5.1 `zig build check` passes.
- [x] 5.2 `openspec validate or-join-keys --strict` passes.
