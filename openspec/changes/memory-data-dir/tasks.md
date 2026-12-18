## 1. Tests first

- [ ] 1.1 `src/session/config.zig` unit test: `data_dir = ":memory:"` is kept as `:memory:` (not resolved against the file's directory); a relative `data_dir` is still resolved
- [ ] 1.2 `src/cli/run.zig` tests (cli-shell "Data directory option"): "In memory by the option and the variable", "In memory by the config file", "The variable wins over the file's memory, the option over the variable's", "A directory named :memory:"; the existing scenarios keep passing
- [ ] 1.3 `src/cli/run.zig` test (sql-admin "Config file"): "data_dir ":memory:" is not a path"
- [ ] 1.4 `src/cli/serve.zig` tests (server "Database of the server"): "In memory from the config file", "In memory from the option and the variable", "--memory with --data-dir" with `--data-dir :memory:`

## 2. Implementation

- [ ] 2.1 `src/session/config.zig`: `memory_dir = ":memory:"`; the key `data_dir` keeps it unresolved
- [ ] 2.2 `src/cli/run.zig` (`open`) and `src/cli/serve.zig` (`open`): the chosen data directory `:memory:` opens no directory and reads no `scratchdb.toml`; `serve` counts it as memory
- [ ] 2.3 Help text (`cli/run.zig` usage): `--data-dir :memory:` and `--memory`

## 3. Docs

- [ ] 3.1 `README.md`: `:memory:` for `--data-dir`, `SCRATCHDB_DATA_DIR` and `data_dir` in the config file; the password stays out of config files
- [ ] 3.2 `AGENTS.md` engine notes item 14 (data directory) or 36 (serve): `:memory:`; `ROADMAP.md`: the step's row

## 4. Verification

- [ ] 4.1 `zig build check` passes
- [ ] 4.2 `openspec validate memory-data-dir --strict` passes
