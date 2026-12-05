//! `zig build clean`: deletes the directories named on the command line
//! (the build passes `zig-out` and `.zig-cache` in the repository root).
//! A missing directory is no error. Zig's build
//! system has no step that removes a directory, so the step builds and runs
//! this program; it runs from the cache it deletes, which Unix allows.
const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const argv = try init.minimal.args.toSlice(init.arena.allocator());
    for (argv[1..]) |path| {
        try std.Io.Dir.cwd().deleteTree(io, path);
    }
}
