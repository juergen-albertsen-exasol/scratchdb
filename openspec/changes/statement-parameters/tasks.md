## 1. Tests first

- [ ] 1.1 `tests/slt/prepared-statements/parameters.slt` (spec "Parameters in SQL text"): every scenario of the requirement
- [ ] 1.2 `tests/slt/prepared-statements/prepare.slt` ("PREPARE"): prepare and execute, binding errors, name in use, statements that cannot be prepared, rollback
- [ ] 1.3 `tests/slt/prepared-statements/parameter-types.slt` ("Parameter types"): types from context, insert and update, explicit types and unused numbers, two untyped parameters
- [ ] 1.4 `tests/slt/prepared-statements/execute.slt` ("EXECUTE"): every scenario of the requirement
- [ ] 1.5 `tests/slt/prepared-statements/deallocate.slt` ("DEALLOCATE") and `sessions.slt` ("Prepared statements belong to their session", with `session` lines)
- [ ] 1.6 `tests/slt/sql-admin/information-schema-prepared.slt` (sql-admin "Prepared statements are listed")
- [ ] 1.7 Unit tests: tokenizer (`?`, `$12`, `$` alone, inside strings and comments), parser (numbering, mixing, range, misplaced parameters, `parsePrepared`), fuzz seed inputs with parameters

## 2. Parser

- [ ] 2.1 Tokenizer kind `parameter`
- [ ] 2.2 `ast.Expr.Kind.parameter`, `ast.Prepare`, `ast.Execute`, `ast.Deallocate`
- [ ] 2.3 Parser: parameters in primary expressions with numbering and the mixing check; the three statements; where parameters are allowed (D2); `parsePrepared`

## 3. Binder

- [ ] 3.1 `Env.parameters`, `bound.Expr.parameter`; placeholders and type fixing in `coerce`/`adaptTo` (D5)
- [ ] 3.2 Values of `EXECUTE`: bound once per parameter, converted as D6 says
- [ ] 3.3 `bindTypeNames` for the `PREPARE` type list

## 4. Session

- [ ] 4.1 `Session.prepared`, `Session.prepare` (two bindings, D5, D7), `PREPARE`, `DEALLOCATE`, freeing in `deinit`
- [ ] 4.2 `EXECUTE`: combined text, `runParsed`, the statement run in place (D6)
- [ ] 4.3 `information_schema.prepared_statements` and `prepared_statement_parameters` (D8)

## 5. Docs and verification

- [ ] 5.1 `AGENTS.md` engine notes, capability lists (`prepared-statements`) in `AGENTS.md` and `openspec/config.yaml`, `ARCHITECTURE.md`, `README.md`
- [ ] 5.2 `zig build check` passes and `openspec validate statement-parameters --strict` passes
