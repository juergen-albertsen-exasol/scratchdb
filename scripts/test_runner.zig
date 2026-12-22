//! Writes Zig's own test runner (`lib/compiler/test_runner.zig` of the Zig
//! running the build) with one change: `std.testing.allocator` records no
//! stack traces. In debug builds Zig records 7 frames per allocation, about
//! 30 µs each on macOS, which made the unit tests three times slower (and
//! single tests 45 times). Leaks, double frees and writes after free are
//! still caught; a leak report just names no allocation site. To see the
//! sites, run with `-Dalloc-traces`, which uses Zig's runner unchanged.
//!
//! Usage: `test_runner <zig's test_runner.zig> <output>`. Fails when the
//! text it changes is not found, so a Zig upgrade that moves it is noticed.
const std = @import("std");

const from = ".check_write_after_free = true,";
const to = ".check_write_after_free = true, .stack_trace_frames = 0,";

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3) {
        std.debug.print("usage: test_runner <zig's test_runner.zig> <output>\n", .{});
        return 2;
    }
    const a = init.arena.allocator();
    const io = init.io;
    const source = try std.Io.Dir.cwd().readFileAlloc(io, args[1], a, .unlimited);
    const count = std.mem.count(u8, source, from);
    if (count == 0) {
        std.debug.print("test_runner: \"{s}\" not found in {s}; adapt scripts/test_runner.zig to this Zig version\n", .{ from, args[1] });
        return 1;
    }
    const patched = try std.mem.replaceOwned(u8, a, source, from, to);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = args[2], .data = patched });
    return 0;
}
