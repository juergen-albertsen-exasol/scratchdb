## 1. Tests first

- [x] 1.1 `tests/slt/catalog/attach.slt`: every scenario of "Attaching data directories", "Detaching data directories" and "Transactions across catalogs" (one-session ones), and the new scenarios of "Default catalog and schema"
- [x] 1.2 Session tests (`src/session/session.zig`): "A catalog detached under a transaction", attachments shared by sessions, attached directories checkpointed at close, the lock released by `DETACH`
- [x] 1.3 Parser tests: `ATTACH`, `DETACH`, `CHECKPOINT name`, `attach` as a name elsewhere

## 2. Parser

- [x] 2.1 `ast.Attach`, `ast.Detach`, `Statement.checkpoint` with an optional name; `attach` out of `later_statements`

## 3. Catalog and binder

- [x] 3.1 `Snapshot.resolve` removed; the session resolves catalogs (D12)
- [x] 3.2 Binder: `ObjectName.default_catalog`, `Lookup.ambiguous`, catalog names in `TableInfo`/`ViewInfo` and scope columns, `qualifierMatches` with the catalog, the view's catalog while its query is bound, the self-reference check with catalogs, the new hint (D4, D10)

## 4. Session

- [x] 4.1 `session/catalogs.zig`: `Catalog` (D5); `Database.main` and `Database.attached`; commit, checkpoint and close per catalog
- [x] 4.2 Transactions with parts per catalog, the one-catalog rule, marks over parts, the detached conflict (D6)
- [x] 4.3 Name resolution for lookups and DDL (D4); `ATTACH`, `DETACH`, `CHECKPOINT [name]` (D3, D7, D8)

## 5. Docs

- [x] 5.1 `AGENTS.md` (engine notes), `ARCHITECTURE.md` (catalogs), `README.md` (`ATTACH`), `ROADMAP.md` (status; listing catalogs noted for step 12)

## 6. Verification

- [x] 6.1 `zig build check` passes
- [x] 6.2 `openspec validate attach --strict` passes
