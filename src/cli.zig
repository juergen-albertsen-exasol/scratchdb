//! Command-line interface: argument parsing, output formats (table, CSV,
//! JSON), `run` (the entry point `main.zig` calls), and the interactive
//! shell with its line editor, Tab completion, its history file and
//! terminal layer (raw mode, width; the only platform code here).
//! `serve` (`cli/serve.zig`) starts the Flight SQL server.
//! Imports: `session`, `types`, `server`.

pub const output = @import("cli/output.zig");
pub const shell = @import("cli/shell.zig");
pub const editor = @import("cli/editor.zig");
pub const history = @import("cli/history.zig");
pub const complete = @import("cli/complete.zig");
pub const terminal = @import("cli/terminal.zig");
const run_impl = @import("cli/run.zig");
const serve = @import("cli/serve.zig");

pub const run = run_impl.run;
pub const Io = run_impl.Io;
pub const usage = run_impl.usage;

test {
    _ = output;
    _ = shell;
    _ = editor;
    _ = history;
    _ = complete;
    _ = terminal;
    _ = run_impl;
    _ = serve;
}
