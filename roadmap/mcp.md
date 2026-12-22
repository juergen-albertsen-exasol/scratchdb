# MCP

Work after step 26, outside the numbered roadmap in
[`ROADMAP.md`](../ROADMAP.md) (decided 2026-12-22): steps up to 26 give
scratchdb its first viable state, and a topic gets a step number only
when the owner takes it into that table. Decisions and open questions
of this topic live here; references to steps are to `ROADMAP.md`.
Until 2026-12-22 this was step 31.

## What

An MCP server for tool-calling agents, as an extension (services point, installed with `INSTALL`); the system tables for sessions and running queries and `KILL QUERY` it uses come with step 19

## Depends on

- [Extensions](extensions.md), required: the MCP server is an extension on the services point.
- [Object storage](object-storage.md), for distribution only: the decision says it is installed with `INSTALL`, which comes with object storage. Before that it can be built and loaded by path or from `extension_directory`.
- Step 19, in the numbered roadmap: the system tables of sessions and running queries and `KILL QUERY` that it uses.

## Decided

- MCP server as an extension (decided 2026-12-02): the MCP server is an extension using the services point, installed with `INSTALL`; the system tables for sessions and running queries and `KILL QUERY` stay core (step 19). DuckDB has MCP only as community extensions (`duckdb_mcp`), ClickHouse as a separate `mcp-clickhouse` server, PostgreSQL through external servers (all from documentation). Rejected: a built-in `scratchdb mcp`; shipping the extension with each release

- No HTTP+JSON interface: agents that run code use Flight SQL through ADBC or the CLI, tool-calling agents use MCP; the remaining niche (HTTP without shell or MCP) does not justify another transport to maintain and secure

- The MCP server is tested with MCP Inspector (moved here 2026-12-22 from the conformance rows of `ROADMAP.md`).

- The CLI's output format for agents (`table` always, `--format csv|json` for agents that parse) is decided under "Decided" in `ROADMAP.md`; tool-calling agents get MCP instead.
