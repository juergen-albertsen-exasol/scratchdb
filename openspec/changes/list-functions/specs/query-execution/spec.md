## ADDED Requirements

### Requirement: List functions
The system SHALL provide these scalar functions over lists (see the
`sql-types` spec, "List values"); names after `/` are aliases. Unless
stated otherwise a NULL list argument gives NULL, and element values
compare as in `ORDER BY` and `=` (NULL elements equal to each other where
noted).

- `list_concat(l1, l2, ...)` / `list_cat`, `array_cat`, `array_concat`:
  the elements of the lists in order; NULL arguments are skipped, and the
  result is NULL only when every argument is NULL. `l1 || l2` concatenates
  two lists too, but is NULL when either is NULL (PostgreSQL's `||` and
  DuckDB's agree on lists only in this strict form for `NULL` operands;
  DuckDB 2.0.1 tested). The lists' element types combine to their common
  type; lists with no common element type fail with category `type`.
- `list_append(l, x)` / `array_append`, `array_push_back`, and
  `list_prepend(x, l)` / `array_prepend`, `array_push_front`: `l` with `x`
  added at the end or the front; `x` may be NULL; a NULL list is an empty
  one (`list_append(NULL, 1)` is `[1]`, as in PostgreSQL and DuckDB).
- `list_contains(l, x)` / `array_contains`, `list_has`: whether a non-NULL
  element equals `x`; NULL when `x` is NULL.
- `list_position(l, x)` / `array_position`, `list_indexof`: the 1-based
  position of the first element not distinct from `x` (a NULL `x` finds a
  NULL element, as in DuckDB and PostgreSQL's `array_position`), NULL when
  there is none.
- `list_has_any(l1, l2)` / `array_has_any` and `list_has_all(l1, l2)` /
  `array_has_all`: whether some, or every, non-NULL element of `l2` is an
  element of `l1` (`list_has_all(l, [])` is `true`); NULL when either list
  is NULL.
- `list_distinct(l)` / `array_distinct`: the distinct non-NULL elements,
  in the order of their first occurrence (DuckDB 2.0.1 drops NULLs too,
  in no promised order); `list_unique(l)` / `array_unique`: their number.
- `list_sort(l [, order [, nulls]])` / `array_sort`, and
  `list_reverse_sort(l [, nulls])` / `array_reverse_sort`: the elements
  sorted; `order` is `'ASC'` (the default) or `'DESC'`, `nulls` is
  `'NULLS FIRST'` or `'NULLS LAST'`, both case-insensitive string
  literals; anything else fails with category `binding`. Without `nulls`,
  NULLs sort as `ORDER BY` puts them: last ascending, first descending
  (DuckDB 2.0.1 puts them last in both).
- `list_reverse(l)` / `array_reverse`: the elements in reverse order.
- `flatten(l)`: the elements of a list of lists, concatenated; NULL inner
  lists are skipped. A list that is not a list of lists fails with
  category `type`.
- `array_to_string(l, sep [, null_text])` / `list_to_string`: the
  elements' value text joined by `sep`; NULL elements are skipped, or
  written as `null_text` when it is given (PostgreSQL); NULL when `l` or
  `sep` is NULL.
- `string_to_array(s, sep)` / `string_split`, `str_split`: the parts of
  `s` between occurrences of `sep`, as a `VARCHAR[]`
  (`string_to_array('', ',')` is `['']`, as in DuckDB); an empty `sep`
  splits `s` into its characters; NULL when `s` or `sep` is NULL.
- `list_sum(l)`, `list_avg(l)`, `list_min(l)`, `list_max(l)`,
  `list_count(l)`: the aggregate `sum`, `avg`, `min`, `max`, `count` over
  the elements, with the aggregate's result type and NULL handling
  (`list_sum([])` is NULL, `list_count([])` is 0, `list_count` counts the
  non-NULL elements); `list_sum` and `list_avg` need a list of numbers,
  else they fail with category `type`.

Every function SHALL fail with category `type` when an argument that must
be a list is not one, and with category `binding` for a wrong number of
arguments. Lambdas (`list_transform`, `list_filter`) are not provided.

#### Scenario: Concatenating lists
- **WHEN** `SELECT [1, 2] || [3] AS a, list_concat([1], NULL, [2]) AS b, list_concat(NULL::INT[], NULL) AS c, list_append([1], 2) AS d, list_append(NULL::INT[], 2) AS e, list_prepend(0, [1]) AS f, array_cat([1], [2.5]) AS g` is executed
- **THEN** the row is `([1, 2, 3], [1, 2], NULL, [1, 2], [2], [0, 1], [1.0, 2.5])`

#### Scenario: Lists that do not combine
- **WHEN** `SELECT list_concat([1], ['a'])` and `SELECT list_append([1], 'x')` are executed
- **THEN** both fail with category `type`

#### Scenario: Searching a list
- **WHEN** `SELECT list_contains([1, NULL, 3], 3) AS a, list_contains([1], NULL) AS b, list_has([1], 2) AS c, list_position([1, NULL], NULL) AS d, list_position([1], 5) AS e, array_position(['a', 'b'], 'b') AS f, list_has_any([1, 2], [2, 9]) AS g, list_has_all([1, 2], [2, 9]) AS h, list_has_all([1], []) AS i` is executed
- **THEN** the row is `(true, NULL, false, 2, NULL, 2, true, false, true)`

#### Scenario: Distinct elements
- **WHEN** `SELECT list_distinct([3, 1, 3, NULL, 1]) AS a, list_unique([1, 1, NULL, 2]) AS b, list_distinct(['b', 'a', 'b']) AS c` is executed
- **THEN** the row is `([3, 1], 2, ['b', 'a'])`

#### Scenario: Sorting and reversing
- **WHEN** `SELECT list_sort([3, NULL, 1]) AS a, list_sort([3, NULL, 1], 'desc') AS b, list_sort([3, NULL, 1], 'ASC', 'NULLS FIRST') AS c, list_reverse_sort([3, NULL, 1], 'nulls last') AS d, list_reverse([1, 2, 3]) AS e` is executed
- **THEN** the row is `([1, 3, NULL], [NULL, 3, 1], [NULL, 1, 3], [3, 1, NULL], [3, 2, 1])`

#### Scenario: Wrong sort order
- **WHEN** `SELECT list_sort([1], 'up')` and `SELECT list_sort([1], x) FROM (VALUES ('asc')) AS t(x)` are executed
- **THEN** both fail with category `binding`

#### Scenario: Flattening
- **WHEN** `SELECT flatten([[1], [2, 3], NULL, []]) AS a` and then `SELECT flatten([1])` are executed
- **THEN** the first returns `([1, 2, 3])` and the second fails with category `type`

#### Scenario: Lists and strings
- **WHEN** `SELECT array_to_string([1, NULL, 3], '-') AS a, array_to_string([1, NULL, 3], '-', 'x') AS b, list_to_string(['a'], NULL) AS c, string_to_array('a,b,,c', ',') AS d, string_split('', ',') AS e, str_split('héj', '') AS f` is executed
- **THEN** the row is `('1-3', '1-x-3', NULL, ['a', 'b', '', 'c'], [''], ['h', 'é', 'j'])`

#### Scenario: List aggregates
- **WHEN** `SELECT id, list_sum(l), list_avg(l), list_min(l), list_max(l), list_count(l) FROM (VALUES (1, [1, 2, 2]), (2, NULL), (3, []), (4, [NULL, 5])) AS t(id, l) ORDER BY id` is executed
- **THEN** the rows are `(1, 5, 1.6666666666666667, 1, 2, 3)`, `(2, NULL, NULL, NULL, NULL, NULL)`, `(3, NULL, NULL, NULL, NULL, 0)` and `(4, 5, 5.0, 5, 5, 1)`

#### Scenario: List aggregates of other types
- **WHEN** `SELECT list_sum([1.5, 2.25]) AS a, list_max(['b', 'a']) AS b, list_min([[2], [1, 3]]) AS c, typeof(list_avg([1])) AS d` and then `SELECT list_sum(['a'])` are executed
- **THEN** the row is `(3.75, 'b', [1, 3], 'DOUBLE')`, and the second fails with category `type`

#### Scenario: List functions over rows
- **WHEN** `SELECT id, list_distinct(l) AS d, array_to_string(l, ', ') AS s FROM (VALUES (1, [1, 2, 2]), (2, NULL), (3, [])) AS t(id, l) ORDER BY id` is executed
- **THEN** the rows are `(1, [1, 2], '1, 2, 2')`, `(2, NULL, NULL)` and `(3, [], '')`

#### Scenario: Not a list
- **WHEN** `SELECT list_contains(1, 1)` and `SELECT list_reverse('abc')` are executed
- **THEN** both fail with category `type`

## MODIFIED Requirements

### Requirement: Literals adapt to their context
A quoted string literal SHALL take the type its context needs, in
comparisons, arithmetic, `CASE` branches and function arguments alike: next
to an operand of type T it is read as a T literal, and if its text is not a
valid T value the statement fails with category `type` and a message
containing the text. `NULL` likewise takes the type its context needs. The
values of one `VALUES` column are each other's context: their common type
decides, and a column of only quoted literals is `VARCHAR`. A literal whose
context gives no type (`SELECT '5'`) is `VARCHAR`. Next to a
`DATE`, `TIME`, `TIMESTAMP` or `INTERVAL` it is read as a literal of that
type, except as an operand of `+` or `-` next to a `DATE`, `TIMESTAMP` or
`TIME`, where it is an `INTERVAL` (see the `sql-types` spec, "Date and time
arithmetic"). Typed
values SHALL never convert implicitly between type families (numbers,
`VARCHAR`, `BOOLEAN`, dates and timestamps, `TIME`, `INTERVAL`): such a mix
fails with category `type`, with a message containing both type names and
the hint `CAST`; `BYTEA`, `UUID` and each list type are families of their
own (see the `sql-types` spec, "Binary strings", "UUID type" and "List
values"). Next to a `BYTEA` a quoted literal is read as `BYTEA` text (see
the `sql-types` spec, "Binary string text"), next to a `UUID` as `UUID`
text (see the `sql-types` spec, "UUID text"). Within the numbers, values
widen to their common type (see the `sql-types` spec, "Numeric types"):
`TINYINT` to `SMALLINT` to `INTEGER` to `BIGINT` to `DECIMAL` to `DOUBLE`,
and `REAL` to `DOUBLE`; a `DATE` widens to `TIMESTAMP`. `||` of two `BYTEA` operands (a quoted literal next to a `BYTEA` is one)
SHALL concatenate their bytes into a `BYTEA`. Otherwise `||` SHALL accept
one non-`VARCHAR` operand and use its value text (a typed `VARCHAR` next
to a `BYTEA` gives text with the hex text of the bytes); `||` with no
`VARCHAR` operand fails with category `type`. `||` of two lists SHALL
concatenate them (see "List functions"); `||` of a list and anything but
a list or `NULL` SHALL fail with category `type` and a hint naming
`list_append`.

#### Scenario: Literal adapts in comparison and arithmetic
- **WHEN** `SELECT 1 = '1' AS a, 1 + '5' AS b, 1.5 + '2.25' AS c, true = 'yes' AS d` is executed
- **THEN** the row is `(true, 6, 3.75, true)`

#### Scenario: Literals in a VALUES column
- **WHEN** `SELECT x + 1 AS y, typeof(x) AS t FROM (VALUES (1), ('2')) AS t(x)` is executed
- **THEN** the rows are `(2, 'BIGINT')` and `(3, 'BIGINT')`

#### Scenario: Invalid literal for its context
- **WHEN** `SELECT 1 = 'abc'` is executed
- **THEN** an error with category `type` is returned and its message contains `abc`

#### Scenario: Typed values do not convert
- **WHEN** `SELECT x = s FROM (VALUES (1, '1')) AS t(x, s)` is executed
- **THEN** an error with category `type` is returned and its message contains `BIGINT`, `VARCHAR` and `CAST`

#### Scenario: Concatenation with a number
- **WHEN** `SELECT 'a' || 1 AS a, 'v' || 1.50 AS b, NULL || 'x' AS c` is executed
- **THEN** the row is `('a1', 'v1.50', NULL)`

#### Scenario: Literals adapt to dates and times
- **WHEN** `SELECT d FROM (VALUES (DATE '2024-01-01'), (DATE '2024-02-01')) AS t(d) WHERE d >= '2024-01-15'`, `SELECT typeof(x) AS t FROM (VALUES ('2024-01-01'), (DATE '2024-02-01')) AS v(x) LIMIT 1`, `SELECT i FROM (VALUES (INTERVAL '1 day'), (INTERVAL '2 days')) AS t(i) WHERE i IN ('48 hours')` and `SELECT TIME '10:00' < '9:30' AS a` are executed
- **THEN** they return `('2024-02-01')`; `('DATE')`; `('2 days')`; and `(false)`

#### Scenario: Dates and text do not mix
- **WHEN** `SELECT DATE '2024-01-01' = 'yesterday'` and `SELECT d = s FROM (VALUES (DATE '2024-01-01', '2024-01-01')) AS t(d, s)` are executed
- **THEN** the first fails with category `type` and a message containing `yesterday`, and the second with category `type` and a message containing `DATE`, `VARCHAR` and `CAST`

#### Scenario: Literals adapt to the small types
- **WHEN** `SELECT CAST(1 AS TINYINT) = '1' AS a, CAST(1.1 AS REAL) = '1.1' AS b, CAST(1.1 AS REAL) = 1.1 AS c, typeof(coalesce(CAST(1 AS SMALLINT), '2')) AS d` is executed, and then `SELECT CAST(1 AS TINYINT) = '300'`
- **THEN** the row is `(true, true, false, 'SMALLINT')`, and the second fails with category `type` and a message containing `300`

#### Scenario: Literals adapt to UUIDs
- **WHEN** `SELECT u FROM (VALUES (CAST('00000000-0000-0000-0000-000000000002' AS UUID)), ('00000000-0000-0000-0000-000000000001')) AS t(u) ORDER BY u` and `SELECT typeof(x) FROM (VALUES (CAST(NULL AS UUID)), ('00000000-0000-0000-0000-000000000001')) AS t(x) LIMIT 1` are executed
- **THEN** the first returns `('00000000-0000-0000-0000-000000000001')`, `('00000000-0000-0000-0000-000000000002')` in that order, and the second `('UUID')`

#### Scenario: Literals adapt to binary strings
- **WHEN** `SELECT b FROM (VALUES (X'01'), (X'AB')) AS t(b) WHERE b = '\xab'`, `SELECT typeof(x) AS t FROM (VALUES ('abc'), (X'01')) AS v(x) LIMIT 1` and `SELECT s || X'AB' AS c FROM (VALUES ('id: ')) AS t(s)` are executed
- **THEN** they return `('\xab')`; `('BYTEA')`; and `('id: \xab')`

#### Scenario: Concatenation of lists
- **WHEN** `SELECT [1, 2] || [3] AS a, [1] || NULL AS b` and then `SELECT [1] || 2` and `SELECT 'a' || [1]` are executed
- **THEN** the row is `([1, 2, 3], NULL)`, and the other two fail with category `type` and a hint containing `list_append`
