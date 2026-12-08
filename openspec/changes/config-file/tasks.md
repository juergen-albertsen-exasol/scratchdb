## 1. Tests first

- [ ] 1.1 `src/types/toml.zig` unit tests: every form of D1 read (comments, CRLF, bare, quoted and dotted keys, tables, escapes, literal strings, integers in every base with `_`, floats with `inf`/`nan`, booleans), every refused form with its line, the TOML errors (key or table twice, key and table of one name, leading zeros, 64-bit overflow, text after a value, control characters, invalid UTF-8); a fuzz test with seed inputs
- [ ] 1.2 Session tests (`src/session/session.zig`): "Defaults from the file", "SET GLOBAL overrides the file, RESET GLOBAL returns to it", "A saved value overrides the file after a restart", "Tables and dotted keys name settings", "Unknown key", "Invalid values and syntax", "Without a file" (`config_file` NULL and read-only), sources of `data_dir` and `config_file`
- [ ] 1.3 CLI tests (`src/cli/run.zig`): "A named file", "The variable, and the option wins", "The data directory from the file", "The data directory's file", "data_dir in the data directory's file", "A missing file", "Missing value"
- [ ] 1.4 Storage test: "A directory with only its config file"
- [ ] 1.5 SLT: `SHOW ALL` and "Sources and scopes" with the `config_file` row; `config_file` read-only (`tests/slt/sql-admin/settings.slt`)

## 2. TOML parser

- [ ] 2.1 `src/types/toml.zig`: entries with dotted keys and lines, the values and refusals of D1, errors with line and column (D1, D6)

## 3. Settings from the file

- [ ] 3.1 `settings.zig`: `FileValues`, the source `config file` with `source_file`, the bootstrap setting `config_file` (D4)
- [ ] 3.2 `session/config.zig`: reading the file (1 MiB at most), names and values as `SET` takes them, setting twice, `data_dir` and `config_file` rules, near-miss hint, errors prefixed `<path>:<line>:` (D2, D5)
- [ ] 3.3 `Database.loadConfig`; `data_dir` relative to the file (D3, D6)

## 4. CLI and storage

- [ ] 4.1 `--config`, `SCRATCHDB_CONFIG` (`main.zig`, `cli.Io.config`), `<data-dir>/scratchdb.toml`, the file's `data_dir`; usage text (D3)
- [ ] 4.2 `storage/directory.zig`: `scratchdb.toml` allowed in a new directory (D3)

## 5. Docs

- [ ] 5.1 `AGENTS.md` (layout: `types` holds the TOML parser; engine notes), `ARCHITECTURE.md`, `README.md` (config file section with an example), `ROADMAP.md` (config file row captured)

## 6. Verification

- [ ] 6.1 `zig build check` passes
- [ ] 6.2 `openspec validate config-file --strict` passes
