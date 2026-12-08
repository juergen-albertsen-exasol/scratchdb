## ADDED Requirements

### Requirement: Array values
An array type `T[n]` SHALL hold, per row, NULL or exactly `n` elements
of type `T`, each of which may be NULL; `n` runs from 1 to 100,000, and
`T` may be any type, lists, structs, maps and arrays included. Arrays
come from casts (see "Array type names and casts"), `array_value`, and
array columns of tables. Array values SHALL be selected, carried through
filters, joins, sorts, `LIMIT`, CTEs, subqueries and the window
functions, written by `INSERT` and `UPDATE`, and kept in a data directory
and its checkpoints; `IS [NOT] NULL`, `typeof`, `count`, `CASE`,
`coalesce`, casts and comparisons SHALL accept them. Arithmetic on arrays
SHALL fail with category `type` and a message containing the array
type's name. `COPY ... TO` a Parquet file SHALL fail with category
`type` for an array column; CSV and JSON write it as a list.

`array_value(x, ...)` SHALL return an array of the arguments' common type
whose size is the number of arguments.

#### Scenario: Arrays in tables
- **WHEN** `CREATE TABLE e (id INTEGER, v REAL[3])`, `INSERT INTO e VALUES (1, [1, 0, 0]), (2, [0, 1, 0]), (3, [1, 1, 0]), (4, NULL)` and `SELECT id, v, typeof(v) AS t FROM e ORDER BY id` are executed
- **THEN** the rows are `(1, '[1.0, 0.0, 0.0]', 'REAL[3]')`, `(2, '[0.0, 1.0, 0.0]', 'REAL[3]')`, `(3, '[1.0, 1.0, 0.0]', 'REAL[3]')`, `(4, NULL, 'REAL[3]')` in that order

#### Scenario: Wrong lengths are refused
- **WHEN** `INSERT INTO e VALUES (5, [1, 2])` is executed on that table
- **THEN** it fails with category `type` and a message containing `REAL[3]`, and the table keeps its four rows

#### Scenario: Array constructor
- **WHEN** `SELECT array_value(1, 2.5) AS a, typeof(array_value(1, 2.5)) AS t, array_value('x') AS b` is executed
- **THEN** the row is `('[1.0, 2.5]', 'DECIMAL(20,1)[2]', '[''x'']')`

#### Scenario: Refused array operations
- **WHEN** `SELECT v + 1 FROM e` is executed
- **THEN** it fails with category `type` and a message containing `REAL[3]`

#### Scenario: Arrays survive a restart
- **WHEN** a table with a column `v REAL[2]` gets the rows `[1.5, NULL]` and `NULL` in a data directory, and the database is opened again, once before and once after `CHECKPOINT`
- **THEN** `SELECT v, typeof(v) FROM t` returns `('[1.5, NULL]', 'REAL[2]')` and `(NULL, 'REAL[2]')` both times

### Requirement: Array type names and casts
A type name followed by `[n]` SHALL name an array type wherever a type
name is accepted; suffixes combine from the inside out (`INTEGER[2][]` is
a list of `INTEGER[2]` arrays, `INTEGER[][2]` an array of two lists).
`VECTOR(n)` SHALL name `REAL[n]`. A size outside 1 to 100,000 SHALL fail
with category `type`.

`CAST` SHALL convert a list, or list text, to an array type when it has
exactly `n` elements, each element converted; other lengths SHALL fail
with category `type` and a message containing the array type and the
length. It SHALL convert an array to a list type, to `VARCHAR` (list
text) and to an array type of the same size whose element type it
converts to; an array to an array of another size SHALL fail with
category `type`. Assigning a list to an array column (`INSERT`, `UPDATE`)
SHALL convert it the same way.

#### Scenario: Array type names
- **WHEN** `SELECT typeof([1, 2]::INTEGER[2]) AS a, typeof(CAST(NULL AS VARCHAR[2][])) AS b, typeof(CAST(NULL AS INTEGER[][3])) AS c, typeof(CAST(NULL AS VECTOR(4))) AS d` is executed
- **THEN** the row is `('INTEGER[2]', 'VARCHAR[2][]', 'INTEGER[][3]', 'REAL[4]')`

#### Scenario: Invalid sizes
- **WHEN** `SELECT CAST(NULL AS INTEGER[0])` and `SELECT CAST(NULL AS VECTOR(100001))` are executed
- **THEN** both fail with category `type`

#### Scenario: Casts to and from arrays
- **WHEN** `SELECT CAST('[1, 2]' AS INTEGER[2]) AS a, CAST([1, 2]::INTEGER[2] AS VARCHAR) AS b, [1, 2]::INTEGER[2]::BIGINT[] AS c, [1, 2]::INTEGER[2]::DOUBLE[2] AS d, typeof([1, 2]::INTEGER[2]::DOUBLE[2]) AS t` is executed
- **THEN** the row is `('[1, 2]', '[1, 2]', '[1, 2]', '[1.0, 2.0]', 'DOUBLE[2]')`

#### Scenario: Lengths that do not match
- **WHEN** `SELECT [1, 2]::INTEGER[3]`, `SELECT CAST('[1, 2, 3]' AS INTEGER[2])`, `SELECT CAST(x AS INTEGER[2]) FROM (VALUES ([1, 2]), ([1])) AS t(x)` and `SELECT CAST([1, 2]::INTEGER[2] AS INTEGER[3])` are executed
- **THEN** each fails with category `type`; the first three messages contain `INTEGER[`

### Requirement: Arrays as lists
The system SHALL let element access, slices, `len`, `array_length`,
`cardinality`, `unnest`, `||` and the list functions take an array as the
list it holds,
with the results they give for that list (a slice or `||` of an array is
a list). Arrays SHALL compare, sort and group as lists. Two arrays of the
same size SHALL combine to an array of their common element type; arrays
of different sizes, or an array and a list, SHALL combine to a list of
the common element type.

#### Scenario: List operations on arrays
- **WHEN** `SELECT len(a) AS n, a[2] AS x, a[2:] AS s, typeof(a[2:]) AS t, list_sum(a) AS m, a || [4] AS c, list_contains(a, 3) AS h FROM (SELECT [1, 2, 3]::INTEGER[3] AS a) AS q` and `SELECT unnest([5, 6]::INTEGER[2]) AS u` are executed
- **THEN** the first returns `(3, 2, '[2, 3]', 'INTEGER[]', 6, '[1, 2, 3, 4]', true)`, the second `(5)`, `(6)`

#### Scenario: Comparison and common types
- **WHEN** `SELECT [1, 2]::INTEGER[2] = [1, 2] AS a, [1, 2]::INTEGER[2] < [1, 3]::BIGINT[2] AS b, typeof(coalesce([1, 2]::INTEGER[2], [3, 4]::BIGINT[2])) AS c, typeof(coalesce([1, 2]::INTEGER[2], [3, 4, 5])) AS d, typeof(coalesce([1, 2]::INTEGER[2], [3, 4, 5]::INTEGER[3])) AS f` is executed
- **THEN** the row is `(true, true, 'BIGINT[2]', 'BIGINT[]', 'INTEGER[]')`

#### Scenario: Grouping arrays
- **WHEN** `SELECT v, count(*) AS c FROM (VALUES ([1, 2]::INTEGER[2]), ([1, 2]::INTEGER[2]), ([2, 1]::INTEGER[2])) AS t(v) GROUP BY v ORDER BY v` is executed
- **THEN** the rows are `('[1, 2]', 2)`, `('[2, 1]', 1)` in that order

### Requirement: Vector distance functions
The system SHALL provide, for two arrays of the same size whose element
types are numeric:

- `array_distance(a, b)`: the Euclidean distance;
- `array_inner_product(a, b)`, alias `array_dot_product`: the sum of the
  element products;
- `array_negative_inner_product(a, b)`, alias
  `array_negative_dot_product`: its negation;
- `array_cosine_similarity(a, b)`: the inner product divided by the
  product of the Euclidean norms;
- `array_cosine_distance(a, b)`: one minus the cosine similarity.

The result SHALL be `REAL` when both arrays have `REAL` elements, else
`DOUBLE`. A list argument SHALL be converted to the other argument's
array type (failing as that cast fails); two list arguments, non-numeric
elements and arrays of different sizes SHALL fail with category `type`.
A NULL argument SHALL give NULL; a NULL element SHALL fail with category
`execution`. The cosine of a zero vector SHALL be NaN, and an overflow
infinity, as in DuckDB 2.0.1 (tested).

#### Scenario: Distances
- **WHEN** `SELECT array_distance(a, b) AS d, array_inner_product(a, b) AS i, array_dot_product(a, b) AS j, array_negative_inner_product(a, b) AS n, array_cosine_similarity(a, b) AS s, array_cosine_distance(a, b) AS c, typeof(array_distance(a, b)) AS t FROM (SELECT [1, 2, 3]::DOUBLE[3] AS a, [1, 2, 4]::DOUBLE[3] AS b) AS q` is executed
- **THEN** the row is `(1.0, 17.0, 17.0, -17.0, 0.9914601339836673, 0.00853986601633272, 'DOUBLE')`

#### Scenario: REAL arrays and list arguments
- **WHEN** `SELECT array_cosine_similarity([1, 2, 3]::REAL[3], [1, 2, 4]::REAL[3]) AS s, typeof(array_cosine_similarity([1, 2, 3]::REAL[3], [1, 2, 4]::REAL[3])) AS t, array_distance(v, [0, 0, 0]) AS d, array_distance([0, 0]::INTEGER[2], [3, 4]::INTEGER[2]) AS e FROM e WHERE id = 3` is executed on the table of "Array values"
- **THEN** the row is `(0.99146014, 'REAL', 1.4142135, 5.0)`

#### Scenario: NULLs and degenerate vectors
- **WHEN** `SELECT array_distance([1, 2]::REAL[2], NULL) IS NULL AS a, array_cosine_similarity([0, 0]::REAL[2], [1, 2]::REAL[2]) AS b` is executed
- **THEN** the row is `(true, NaN)`

#### Scenario: Refused arguments
- **WHEN** `SELECT array_distance([1, NULL]::REAL[2], [1, 2]::REAL[2])`, `SELECT array_distance([1, 2]::REAL[2], [1, 2, 3]::REAL[3])`, `SELECT array_distance([1, 2], [3, 4])`, `SELECT array_distance(['a']::VARCHAR[1], ['b']::VARCHAR[1])` and `SELECT array_distance([1, 2]::REAL[2], [1, 2, 3])` are executed
- **THEN** the first fails with category `execution`, the second, third and fourth with category `type`, and the fifth with category `type` and a message containing `REAL[2]`

### Requirement: Nearest-neighbour search
`ORDER BY` a distance function `LIMIT k` SHALL return the `k` rows
nearest to the query vector (rows whose distance is NULL last), keeping
only `k` rows while it reads its input.

#### Scenario: Nearest rows
- **WHEN** `SELECT id FROM e ORDER BY array_distance(v, [0.9, 0.1, 0]) LIMIT 2` and `SELECT id FROM e ORDER BY array_cosine_distance(v, [1, 1, 0]::REAL[3]) LIMIT 1` are executed on the table of "Array values"
- **THEN** the first returns `(1)`, `(3)` in that order, and the second `(3)`
