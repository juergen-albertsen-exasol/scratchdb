//! The single scratchdb binary: hands the command line to `cli.run`.
const std = @import("std");
const scratchdb = @import("scratchdb");

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const argv = try init.minimal.args.toSlice(init.arena.allocator());

    var in_buffer: [64 * 1024]u8 = undefined;
    var out_buffer: [64 * 1024]u8 = undefined;
    var err_buffer: [4096]u8 = undefined;
    var stdin = std.Io.File.stdin().readerStreaming(io, &in_buffer);
    var stdout = std.Io.File.stdout().writerStreaming(io, &out_buffer);
    var stderr = std.Io.File.stderr().writerStreaming(io, &err_buffer);

    const args = try init.arena.allocator().alloc([]const u8, argv.len - 1);
    for (args, argv[1..]) |*a, arg| a.* = arg;

    const code = try scratchdb.cli.run(init.gpa, args, .{
        .stdin = &stdin.interface,
        .stdout = &stdout.interface,
        .stderr = &stderr.interface,
    });
    stdout.interface.flush() catch {};
    stderr.interface.flush() catch {};
    return code;
}
