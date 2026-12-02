//! Test extension `hello.sdbx` (also built as `hello_copy.sdbx` and, with
//! the build id `0.0.0-other`, as `hello_other_build.sdbx`): registers
//! `hello(VARCHAR) -> VARCHAR`, which returns `Hello, <name>!`, NULL for
//! NULL, and fails for an empty name. The reference example of the
//! `scratchdb-extension` wrapper.
const ext = @import("scratchdb-extension");

comptime {
    ext.declare(init);
}

fn init(loader: *ext.Loader) ext.Error!void {
    try loader.scalar("hello", &.{.varchar}, .varchar, hello);
}

fn hello(call: *ext.Call, args: []const ext.Column, out: *ext.Builder) ext.Error!void {
    const names = args[0].strings();
    for (0..call.rows) |i| {
        const name = names.get(i) orelse {
            try out.appendNull();
            continue;
        };
        if (name.len == 0) return call.fail("name must not be empty", .{});
        try out.appendFmt("Hello, {s}!", .{name});
    }
}
