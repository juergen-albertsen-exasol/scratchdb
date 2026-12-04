## ADDED Requirements

### Requirement: OR conditions in joins
A `WHERE` or `ON` conjunct that is an `OR` over a join SHALL be planned as
follows. Results SHALL be the same as without these rules, NULLs included
(both rewrites hold under three-valued logic).

The branches of an `OR` are its operands, with nested `OR`s flattened. A
branch's conjuncts are its `AND` operands.

- **Common conditions:** a conjunct that appears in every branch (the same
  expression after binding, column references included) SHALL be taken out
  of the `OR`: `(a AND b) OR (a AND c)` SHALL be treated as `a AND (b OR
  c)`. When a branch has no other conjunct, the remaining `OR` SHALL be
  dropped: `a OR (a AND c)` SHALL be treated as `a`. Each condition taken
  out SHALL then be handled as a conjunct of its own under "Join pushdown".
  An equality between an expression over one input's columns and one over
  the other's SHALL be used as a hash-join key, so the join does not
  compare every pair of rows.
- **Derived filters:** when every branch of an `OR` has at least one
  conjunct that references the columns of only one input, the system SHALL
  filter that input with the `OR` over the branches of the `AND` of those
  conjuncts. It SHALL do so only where "Join pushdown" lets a conjunct over
  only that input be pushed (never into the NULL-supplying side of an outer
  join from `WHERE`, and never into a preserved side from `ON`). The `OR`
  itself SHALL still be evaluated where it was. Such a filter SHALL skip
  Parquet row groups and files like any pushed conjunct.

Expressions in a common condition or a derived filter MAY be evaluated on
input rows the join would discard, as with every pushed conjunct, so an
error such as a division by zero MAY occur for them.

The scenarios that read `testdata/pruning.parquet` (capability
`parquet-reader`, "Row-group pruning": `n` from 0 to 1999 in row groups of
1,000 rows) fail with category `io` when the second row group is read, so
they also check that a filter was pushed.

#### Scenario: A condition common to every branch is a join key
- **WHEN** the query `SELECT a.k, a.x, b.y FROM (VALUES (1, 'p'), (2, 'q'), (3, 'r'), (NULL, 's')) AS a(k, x), (VALUES (1, 10), (2, 20), (3, 30), (NULL, 40)) AS b(k, y) WHERE (a.k = b.k AND a.x = 'p') OR (a.k = b.k AND b.y >= 30) ORDER BY a.k` is executed
- **THEN** the rows are `(1, 'p', 10)`, `(3, 'r', 30)` in that order, and the join hashes on `a.k = b.k` with the rest of the `OR` as its residual

#### Scenario: A branch made only of common conditions drops the OR
- **WHEN** the query `SELECT a.k, b.y FROM (VALUES (1), (2), (3), (NULL)) AS a(k), (VALUES (1, 10), (2, 20), (3, 30), (NULL, 40)) AS b(k, y) WHERE a.k = b.k OR (a.k = b.k AND b.y > 100) ORDER BY a.k` is executed
- **THEN** the rows are `(1, 10)`, `(2, 20)`, `(3, 30)` in that order, and the join hashes on `a.k = b.k` without a residual

#### Scenario: A common condition on one side is pushed into that side
- **WHEN** the query `SELECT count(*) FROM 'testdata/pruning.parquet' AS p, (VALUES (1), (2), (3)) AS v(n) WHERE (p.n < 3 AND v.n = 1) OR (p.n < 3 AND v.n = 2)` is executed
- **THEN** the single row is `(6)`

#### Scenario: Derived filter after a common join key
- **WHEN** the query `SELECT p.n, v.t FROM 'testdata/pruning.parquet' AS p, (VALUES (1, 'one'), (2, 'two')) AS v(n, t) WHERE (p.n = v.n AND p.n < 2) OR (p.n = v.n AND p.n = 2 AND v.t = 'two') ORDER BY p.n` is executed
- **THEN** the rows are `(1, 'one')`, `(2, 'two')` in that order

#### Scenario: Derived filter without a join key
- **WHEN** the query `SELECT p.n, v.n FROM 'testdata/pruning.parquet' AS p, (VALUES (10), (20), (30)) AS v(n) WHERE (p.n = 1 AND v.n = 10) OR (p.n = 2 AND v.n = 20) ORDER BY p.n` is executed
- **THEN** the rows are `(1, 10)`, `(2, 20)` in that order

#### Scenario: No derived filter when a branch has no conjunct over the input
- **WHEN** the query `SELECT a.k, b.k FROM (VALUES (1), (2)) AS a(k), (VALUES (2), (3)) AS b(k) WHERE (a.k = 1 AND b.k = 2) OR b.k = 3 ORDER BY a.k, b.k` is executed
- **THEN** the rows are `(1, 2)`, `(1, 3)`, `(2, 3)` in that order

#### Scenario: WHERE derives filters only for the preserved side of an outer join
- **WHEN** the queries `SELECT p.n, v.t FROM 'testdata/pruning.parquet' AS p LEFT JOIN (VALUES (1, 'one')) AS v(n, t) ON p.n = v.n WHERE (p.n = 1 AND v.t = 'one') OR (p.n = 2 AND v.t IS NULL) ORDER BY p.n` and `SELECT a.k, b.k FROM (VALUES (1), (2)) AS a(k) LEFT JOIN (VALUES (1), (2)) AS b(k) ON a.k = b.k WHERE (a.k = 1 AND b.k IS NULL) OR (a.k = 2 AND b.k + 0 IS NULL)` are executed
- **THEN** the first returns `(1, 'one')`, `(2, NULL)` in that order; the second returns no rows

#### Scenario: A common condition on the NULL-supplying side stays above the join
- **WHEN** the query `SELECT a.k, b.k FROM (VALUES (1), (2), (3)) AS a(k) LEFT JOIN (VALUES (1), (2), (3)) AS b(k) ON a.k = b.k WHERE (a.k = 1 AND b.k IS NULL) OR (a.k = 3 AND b.k IS NULL)` is executed
- **THEN** no rows are returned

#### Scenario: ON derives filters only for the NULL-supplying side
- **WHEN** the queries `SELECT v.n, p.n FROM (VALUES (1), (2000)) AS v(n) LEFT JOIN 'testdata/pruning.parquet' AS p ON (p.n = v.n AND p.n < 2) OR (p.n = v.n AND p.n = 5) ORDER BY v.n` and `SELECT v.n, p.n FROM (VALUES (1), (2), (3)) AS v(n) LEFT JOIN 'testdata/pruning.parquet' AS p ON (p.n = 1 AND v.n = 1) OR (p.n = 2 AND v.n = 3) ORDER BY v.n` are executed
- **THEN** the first returns `(1, 1)`, `(2000, NULL)` in that order; the second returns `(1, 1)`, `(2, NULL)`, `(3, 2)` in that order

#### Scenario: OR conditions in a join of three inputs
- **WHEN** the query `SELECT a.k, c.z FROM (VALUES (1), (2)) AS a(k), (VALUES (1), (2)) AS b(k), (VALUES (1, 'x'), (2, 'y')) AS c(k, z) WHERE (a.k = b.k AND b.k = c.k AND c.z = 'x') OR (a.k = b.k AND b.k = c.k AND a.k = 2) ORDER BY a.k` is executed
- **THEN** the rows are `(1, 'x')`, `(2, 'y')` in that order, and both joins hash on their key
