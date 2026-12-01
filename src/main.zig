//! The single scratchdb binary. Parses arguments and hands off to the
//! library; for now it only reports its version.
const std = @import("std");
const scratchdb = @import("scratchdb");

pub fn main(init: std.process.Init) !void {
    var buffer: [256]u8 = undefined;
    var stdout: std.Io.File.Writer = .init(.stdout(), init.io, &buffer);
    try stdout.interface.print("scratchdb {s}\n", .{scratchdb.version});
    try stdout.interface.flush();
}
