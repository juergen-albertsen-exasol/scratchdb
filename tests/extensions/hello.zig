//! Test extension `hello.sdbx` (also built as `hello_copy.sdbx` and, with
//! the build id `0.0.0-other`, as `hello_other_build.sdbx`), the reference
//! example of the `scratchdb-extension` wrapper. It registers:
//! - `hello(VARCHAR) -> VARCHAR`: `Hello, <name>!`, NULL for NULL, an
//!   error for an empty name;
//! - the aggregate `longest(VARCHAR) -> VARCHAR`: the longest string of the
//!   group (the smallest by code point among equally long ones), NULL for
//!   none, an error for an empty string. Its state owns a copy of the
//!   string, so `deinit` runs for every group, and `combine` copies the
//!   longer of two strings;
//! - the aggregate `null_count(VARCHAR) -> VARCHAR`, which asks for NULL
//!   rows: the number of NULL arguments as text.
const std = @import("std");
const ext = @import("scratchdb-extension");

comptime {
    ext.declare(init);
}

fn init(loader: *ext.Loader) ext.Error!void {
    try loader.scalar("hello", &.{.varchar}, .varchar, hello);
    try loader.aggregate("longest", &.{.varchar}, .varchar, Longest, .{
        .update = longestUpdate,
        .finalize = longestFinalize,
        .combine = longestCombine,
        .deinit = longestDeinit,
    });
    try loader.aggregate("null_count", &.{.varchar}, .varchar, NullCount, .{
        .update = nullCountUpdate,
        .finalize = nullCountFinalize,
        .combine = nullCountCombine,
        .receive_nulls = true,
    });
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

/// Zero bytes are the empty state: no string yet.
const Longest = struct {
    best: ?[]u8,
};

fn longestUpdate(call: *ext.Call, args: []const ext.Column, states: []const *Longest) ext.Error!void {
    const values = args[0].strings();
    for (states, 0..) |st, i| {
        // The host drops NULL rows before calling.
        const v = values.get(i) orelse continue;
        if (v.len == 0) return call.fail("value must not be empty", .{});
        try longestOffer(call, st, v);
    }
}

/// Keeps `v` in `st` if it is longer, or as long and smaller.
fn longestOffer(call: *ext.Call, st: *Longest, v: []const u8) ext.Error!void {
    if (st.best) |best| {
        if (v.len < best.len) return;
        if (v.len == best.len and std.mem.order(u8, v, best) != .lt) return;
    }
    const copy = try call.allocator().dupe(u8, v);
    if (st.best) |old| call.allocator().free(old);
    st.best = copy;
}

fn longestCombine(call: *ext.Call, sources: []const *const Longest, targets: []const *Longest) ext.Error!void {
    for (sources, targets) |src, dst| {
        if (src.best) |best| try longestOffer(call, dst, best);
    }
}

fn longestFinalize(_: *ext.Call, states: []const *const Longest, out: *ext.Builder) ext.Error!void {
    for (states) |st| {
        if (st.best) |best| try out.append(best) else try out.appendNull();
    }
}

fn longestDeinit(call: *ext.Call, st: *Longest) void {
    if (st.best) |best| call.allocator().free(best);
    st.best = null;
}

const NullCount = struct {
    nulls: u64,
};

fn nullCountUpdate(_: *ext.Call, args: []const ext.Column, states: []const *NullCount) ext.Error!void {
    const values = args[0].strings();
    for (states, 0..) |st, i| {
        if (values.get(i) == null) st.nulls += 1;
    }
}

fn nullCountCombine(_: *ext.Call, sources: []const *const NullCount, targets: []const *NullCount) ext.Error!void {
    for (sources, targets) |src, dst| dst.nulls += src.nulls;
}

fn nullCountFinalize(_: *ext.Call, states: []const *const NullCount, out: *ext.Builder) ext.Error!void {
    for (states) |st| try out.appendFmt("{d}", .{st.nulls});
}
