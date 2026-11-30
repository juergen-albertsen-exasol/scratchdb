## 1. Test infrastructure

- [ ] 1.1 SLT runner: make `__TEST_DIR__` substitution available (`control substitution on` per file); verify with a throwaway query that the path resolves
- [ ] 1.2 Add `tempfile` as a workspace dev-dependency of `scratchdb-core` (D6)

## 2. Tests from spec scenarios (expected to fail first)

- [ ] 2.1 `tests/slt/data-export/copy_to_file.slt` — Copy a query or table to a file: query to Parquet, table, schema-qualified table and view, column names follow result naming, types preserved, empty result, unknown source table (error part)
- [ ] 2.2 `tests/slt/data-export/file_format.slt` — File format: `.PARQUET` case via `read_parquet`, FORMAT contradicts extension, no format, unknown format (errors)
- [ ] 2.3 `tests/slt/data-export/csv_options.slt` — CSV options: CSV option on another format, invalid delimiter (errors)
- [ ] 2.4 `tests/slt/data-export/options_validated.slt` — Options are validated: unknown option, repeated option, invalid boolean, DataFusion syntax rejected, missing target
- [ ] 2.5 `tests/slt/data-export/overwrite.slt` — Existing targets and OVERWRITE: target exists, OVERWRITE replaces, OVERWRITE false, OVERWRITE without a file
- [ ] 2.6 `tests/slt/data-export/atomic_copy.slt` — Atomic copy: failing query errors with `execution`; failing overwrite keeps the old contents (read back)
- [ ] 2.7 `crates/core/tests/copy.rs` (Rust, temp dir per test) — exact file contents: CSV by extension, CSV quoting and NULL, JSON by extension with omitted NULL key, `.jsonl`/`.ndjson`, FORMAT with unrecognized extension, FORMAT as quoted string with WITH, no header with semicolon delimiter, HEADER without a value
- [ ] 2.8 `crates/core/tests/copy.rs` — file system state: no file after unknown source, contradicting format and STORED AS; target is a directory; directory target `out/` not created; missing parent directory not created; failing query leaves the directory empty; failing overwrite leaves only the old file (no temporary files)

## 3. Statement parsing and validation

- [ ] 3.1 `copy.rs`: parse `COPY <name|(query)> TO '<path>' [[WITH] (options)]` from significant tokens, keeping the query's original text (D1); unit tests for both source forms, `WITH`, quoted names, trailing tokens → `syntax`
- [ ] 3.2 Option parsing: `FORMAT`, `OVERWRITE [bool]`, `HEADER [bool]`, `DELIMITER '<c>'`; unknown, repeated and invalid values → `binding` with the specified message fragments; unit tests
- [ ] 3.3 Route statements starting with `COPY` from `Session::execute_statement` to `copy.rs`; 2.4 passes

## 4. Execution

- [ ] 4.1 Format resolution and target checks in the order of D3; 2.2, 2.3 and the error parts of 2.5 pass
- [ ] 4.2 Plan the source through the normal pipeline (naming, info_schema rewrite) and wrap it with `LogicalPlanBuilder::copy_to`, mapping HEADER/DELIMITER to DataFusion options (D2); 2.1 passes
- [ ] 4.3 Temporary file in the target directory, re-check without OVERWRITE, rename; remove the temporary file on every error path (D4); 2.5–2.8 pass

## 5. Docs and verification

- [ ] 5.1 Add `data-export` to the capability names in `AGENTS.md` and the naming rule in `openspec/config.yaml`
- [ ] 5.2 `AGENTS.md` "DataFusion integration notes": `COPY` is intercepted (`copy.rs`) in the statement flow; pitfalls found (single-file output decided by extension, JSON nulls omitted)
- [ ] 5.3 `README.md`: exporting with `COPY ... TO`
- [x] 5.4 `ROADMAP.md`: 2c in progress with link to this change; remove the 2c rows from "Decided, not yet in a change"
- [ ] 5.5 Every scenario in `specs/data-export/spec.md` maps to at least one test above
- [ ] 5.6 `just check` passes and `openspec validate export-copy --strict` passes
