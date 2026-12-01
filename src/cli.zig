//! Command-line interface: argument parsing, output formats (table, CSV,
//! JSON) and `run`, the entry point `main.zig` calls.
//! Imports: `session`, `types`.

pub const output = @import("cli/output.zig");
const run_impl = @import("cli/run.zig");

pub const run = run_impl.run;
pub const Io = run_impl.Io;
pub const usage = run_impl.usage;

test {
    _ = output;
    _ = run_impl;
}
