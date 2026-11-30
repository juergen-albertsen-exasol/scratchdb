## 1. Workspace and project docs

- [x] 1.1 Replace `crates/scratchdb` with `crates/core` (`scratchdb-core`, lib) `crates/cli` (`scratchdb-cli`, lib) and `crates/scratchdb` (`scratchdb`, bin); add `xtask` crate and `.cargo/config.toml` alias `xtask`
- [x] 1.2 Add dependencies from design D10 to `[workspace.dependencies]`, pinned; `cargo build` passes
- [x] 1.3 Update `openspec/config.yaml`: context (DataFusion foundation, F1–F6), capability naming rule (user-facing capabilities: query-execution, parquet-reader, sql-admin, cli-shell, catalog, table-storage, http-api, mcp-server, pg-wire, …), and a proposal/specs rule that every feature specifies its SQL surface (F6)
- [x] 1.4 Update `AGENTS.md`: architecture summary with F1–F6 and roadmap table, crate layout, `cargo xtask gen-testdata`

## 2. Fixtures and test harness

- [x] 2.1 Implement `cargo xtask gen-testdata` writing `people.parquet`, `empty.parquet`, `sales/part-0.parquet`, `sales/part-1.parquet`, `not_parquet.parquet` exactly as listed in the parquet-reader spec; commit files and document them in `testdata/README.md`
- [x] 2.2 Add `Session` stub, `Error`/`ErrorCategory` types in `scratchdb-core` (enough to compile tests)
- [x] 2.3 Implement SLT runner `crates/core/tests/slt.rs` (harness = false) over `tests/slt/**/*.slt`, errors rendered as `Error [<category>]: <message>`; verify with one passing and one deliberately failing file, then remove the failing one

## 3. Tests from spec scenarios (written before implementation, expected to fail)

- [x] 3.1 `tests/slt/query-execution/queries_without_tables.slt`: literals, division, CTE + window, empty result
- [x] 3.2 `tests/slt/query-execution/null_semantics.slt`: NULL comparison, aggregates ignore NULL, all-NULL aggregate
- [x] 3.3 `tests/slt/query-execution/categorized_errors.slt`: syntax, unknown column, unknown table, invalid cast, division by zero
- [x] 3.4 `tests/slt/parquet-reader/query_by_path.slt`: select all, filter on NULL, expressions, empty file
- [x] 3.5 `tests/slt/parquet-reader/read_parquet.slt`: single file, glob, no matches, wrong argument type
- [x] 3.6 `tests/slt/parquet-reader/read_failures.slt`: missing file by path and via read_parquet, file not Parquet
- [x] 3.7 `tests/slt/sql-admin/settings.slt`: set/show, show all, unknown setting; per-session isolation as a `scratchdb-core` integration test with two sessions
- [x] 3.8 `tests/slt/sql-admin/introspection.slt`: information_schema views, SHOW TABLES columns, routines, DESCRIBE file/glob/missing file, version()
- [x] 3.9 `crates/scratchdb/tests/cli.rs` (assert_cmd): version, unknown option, `-c` single/several statements, stdin, error stops execution, table/csv/json output, JSON empty result, binding error message, same result as session API
- [x] 3.10 Unit tests for the shell loop with scripted input: multi-line statement, error continues, `.help`/`.quit`, unknown meta command, Ctrl-D exits

## 4. Core implementation (`scratchdb-core`)

- [x] 4.1 `Session::new` and `Session::execute`: statement splitting, sequential execution, materialized `QueryResult`; 3.1 and 3.2 pass
- [x] 4.2 Error mapping per design D3 (root-cause walk); 3.3 passes
- [x] 4.3 Parquet-only `UrlTableFactory` with `io` error for missing files (D4); 3.4 and missing-file case of 3.6 pass
- [x] 4.4 `read_parquet` table function with glob expansion and `ListingTable` (D5); 3.5 and 3.6 pass
- [x] 4.5 Enable `information_schema`; validate `SET` names in the session layer (D9); 3.7 passes
- [x] 4.6 Session-layer pre-parser for scratchdb statements; `DESCRIBE` on Parquet sources and `version()` override (D9); 3.8 passes

## 5. CLI implementation (`scratchdb`)

- [x] 5.1 Argument parsing (`-c`, `--format`, `--version`), non-interactive execution from `-c` and stdin, exit codes
- [x] 5.2 Output writers for `table`, `csv`, `json` (empty JSON result is `[]`), error output `Error [<category>]: <message>`; 3.9 passes
- [x] 5.3 Interactive shell with `rustyline`: prompts, tokenizer-based statement completion, history, `.help`, `.quit`, Ctrl-D; 3.10 passes
- [x] 5.4 Manual smoke test of the interactive shell in a real terminal against `testdata/people.parquet`

## 6. Verification

- [x] 6.1 Every scenario in the four delta specs maps to at least one test from group 3 (check off against the spec files)
- [x] 6.2 `scripts/check.sh` passes
- [x] 6.3 `openspec validate walking-skeleton --strict` passes
