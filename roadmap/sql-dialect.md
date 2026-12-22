# SQL dialect, later

Work after step 26, outside the numbered roadmap in
[`ROADMAP.md`](../ROADMAP.md) (decided 2026-12-22): steps up to 26 give
scratchdb its first viable state, and a topic gets a step number only
when the owner takes it into that table. Decisions and open questions
of this topic live here; references to steps are to `ROADMAP.md`.

## What

SQL left out of earlier steps, to be built when a query needs it.
Step 24 (the SQL completeness audit) reviews these questions with the
gaps it finds, so each one is built before the testing round, planned
for later or left out.

## Depends on

- Nothing. Step 24's audit reviews these questions.

## Open questions

| Question | Options | Decide by |
|---|---|---|
| Smaller choices made while specifying step 1.1 (`2026-12-01-zig-walking-skeleton/design.md` D13: `DECIMAL` alone means `DECIMAL(18,3)`, strings compare by code point, `upper`/`lower` change ASCII only, `1e20` is `DOUBLE`, CSV writes an empty string as `""`, ...) were implemented without explicit review; the owner archived the change without objections. Revisit any of them with a change of its own | keep; change individually | whenever one is questioned |
| `PIVOT`/`UNPIVOT`, deferred from step 6: static forms with an explicit `IN` list (Snowflake, Oracle, SQL Server, BigQuery from documentation; DuckDB tested) are syntax over aggregate `FILTER` and `UNION ALL`; DuckDB's dynamic `PIVOT t ON col` derives the result's columns from the data, so binding must run a query and Flight SQL cannot describe a prepared statement's columns in advance. PostgreSQL 18 and ClickHouse (tested) have no `PIVOT`; until then `FILTER` covers pivots | static forms; static and dynamic; leave out | when a step after 9 is planned |
| `SEARCH`/`CYCLE` clauses and `USING KEY` for recursive CTEs, left out of step 6.6 (decided 2026-12-05): `SEARCH DEPTH|BREADTH FIRST BY ... SET col` and `CYCLE ... SET ... USING path` are standard SQL (PostgreSQL 14+, Oracle, DB2 from documentation; DuckDB 2.0.1 and SQLite 3.54 reject them, tested); DuckDB's `USING KEY (k)` keeps one row per key, replaced each round (only DuckDB, tested) | add `SEARCH`/`CYCLE`; add `USING KEY`; both; leave out | when recursive queries come up again |
| Correlated recursive CTEs, refused with a `binding` error in step 6.6 (decided 2026-12-05): a recursive CTE inside a subquery that references the outer query (`... WHERE n < k`, `k` from the outer row). DuckDB (tested) and PostgreSQL (documentation) support it; for us decorrelation would carry the domain through every round (working table, round cap and `UNION`'s duplicate check per domain row) | support through decorrelation; keep the error | when such a query is needed |
| `regexp_matches` (raised 2026-12-05 in step 6.8, which left it out): PostgreSQL returns a set of `text[]` (one row per match with `g`, tested), DuckDB a boolean (tested); either gives the other's users different results without an error. `regexp_split_to_array`/`regexp_split_to_table` wait for list results and set-returning functions too | PostgreSQL's set of arrays (with set-returning functions); DuckDB's boolean; leave it out and point to `regexp_like` | with set-returning functions in the select list |
| Formatting and parsing dates by pattern (raised 2026-12-05 when step 6.7 was split): PostgreSQL's `to_char(ts, 'YYYY-MM-DD')`/`to_date`/`to_timestamp(text, pattern)` use their own pattern words; DuckDB's `strftime`/`strptime` use C's `%Y-%m-%d` (tested); MySQL's `date_format` also `%` patterns, Snowflake `to_char` with `YYYY` words (from documentation) | `strftime`/`strptime` (`%` patterns); `to_char`/`to_date` (pattern words); both | when a query needs it |
