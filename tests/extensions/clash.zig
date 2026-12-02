//! Test extension `clash.sdbx`: registers `bye(VARCHAR)`, then
//! `upper(VARCHAR)`, whose name a built-in function has, so `LOAD` fails
//! and neither function remains.
const ext = @import("scratchdb-extension");

comptime {
    ext.declare(init);
}

fn init(loader: *ext.Loader) ext.Error!void {
    try loader.scalar("bye", &.{.varchar}, .varchar, echo);
    try loader.scalar("upper", &.{.varchar}, .varchar, echo);
}

fn echo(call: *ext.Call, args: []const ext.Column, out: *ext.Builder) ext.Error!void {
    const values = args[0].strings();
    for (0..call.rows) |i| {
        if (values.get(i)) |v| try out.append(v) else try out.appendNull();
    }
}
