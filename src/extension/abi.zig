//! The C boundary between scratchdb and a dynamically loaded extension
//! (design D2, D4 of zig-extension-loading), shared by the host and every
//! extension. Everything here is `extern` and `callconv(.c)`, so an extension
//! may be written in any language with a C ABI. No stability is promised:
//! the host refuses an extension whose build id differs from its own.
//!
//! An extension exports two symbols:
//! - `scratchdb_extension_build_id`: NUL-terminated data, the build id it was
//!   built for (at most `max_build_id_len` bytes). The host reads it before
//!   it calls anything in the library.
//! - `scratchdb_extension_init`: an `InitFn`, called once per database that
//!   loads the extension. It registers functions through `HostApi`.
//!
//! Batches cross as Arrow C Data Interface arrays
//! (https://arrow.apache.org/docs/format/CDataInterface.html). A `Context`
//! is valid only during the call it is passed to; the host calls the
//! `release` of a result array before that call's context ends, so
//! `release` may use the context.
const std = @import("std");

pub const build_id_symbol = "scratchdb_extension_build_id";
pub const init_symbol = "scratchdb_extension_init";
/// Longest build id the host reads (without the NUL).
pub const max_build_id_len = 64;

/// The Arrow format string of `VARCHAR` at the boundary: `Utf8View`.
pub const format_varchar = "vu";

/// Result of every call across the boundary. Anything other than `ok` is a
/// failure; the message comes through `HostApi.set_error`.
pub const Status = enum(c_int) { ok = 0, failed = 1, _ };

/// What the host passes to every call: its function table and its own state
/// for this call (opaque to the extension).
pub const Context = extern struct {
    api: *const HostApi,
    host: *anyopaque,
};

/// `scratchdb_extension_init`.
pub const InitFn = *const fn (ctx: *Context) callconv(.c) Status;

/// A scalar function: computes `rows` results from `arg_count` arrays of
/// `rows` values each, into `out` (which the host has zeroed). On `ok`, `out`
/// is a valid array of the registered result format with a `release`.
pub const ScalarFn = *const fn (
    data: ?*anyopaque,
    ctx: *Context,
    args: [*]const ArrowArray,
    arg_count: u32,
    rows: i64,
    out: *ArrowArray,
) callconv(.c) Status;

/// `AggregateFns.flags` bit: `update` also gets rows whose argument is
/// NULL (otherwise the host drops them first).
pub const aggregate_receive_nulls: u32 = 1;
/// Every flag bit this version knows.
pub const aggregate_known_flags: u32 = aggregate_receive_nulls;
/// Largest `AggregateFns.state_size` and `state_align`.
pub const max_state_size: u32 = 1 << 20;
pub const max_state_align: u32 = 16;

/// An aggregate function (design D6 of zig-aggregation): a fixed-size state
/// per group and callbacks over many states at once. The host keeps the
/// states; they arrive zeroed, and they may move between calls, so an
/// extension keeps no pointers to them (pointers from a state to memory it
/// owns are fine).
pub const AggregateFns = extern struct {
    state_size: u32,
    /// A power of two, at most `max_state_align`.
    state_align: u32,
    /// `aggregate_receive_nulls`, or 0. Other bits must be 0.
    flags: u32,
    /// Optional: sets up `count` zeroed states further.
    init: ?*const fn (data: ?*anyopaque, ctx: *Context, states: [*]const *anyopaque, count: u64) callconv(.c) Status,
    /// Adds `rows` rows: `states[i]` is the state of row `i`'s group,
    /// `args` hold `arg_count` arrays of `rows` values each.
    update: *const fn (data: ?*anyopaque, ctx: *Context, args: [*]const ArrowArray, arg_count: u32, rows: i64, states: [*]const *anyopaque) callconv(.c) Status,
    /// Fills `out` (zeroed by the host) with one result per state, like a
    /// scalar function's result. It may be called several times for one
    /// state, with `update` calls in between (a window aggregate over a
    /// running frame asks after each group of peers), so it must leave the
    /// states it reads unchanged, as PostgreSQL requires of a final
    /// function (design D8 of zig-window-functions).
    finalize: *const fn (data: ?*anyopaque, ctx: *Context, states: [*]const *anyopaque, count: i64, out: *ArrowArray) callconv(.c) Status,
    /// Merges
    /// `sources[i]` into `targets[i]` for `count` pairs, so that a target
    /// then holds what it would hold had it also seen the rows the source
    /// saw (design D7 of window-frames). The sources must stay unchanged:
    /// a source is merged into many targets (window aggregates over sliding
    /// frames merge the states of parts of the partition). A target is
    /// never also a source in one call. During `combine`, `HostApi.alloc`
    /// serves the database's allocator, as during `update`.
    /// Required: the host refuses a registration without it.
    combine: *const fn (data: ?*anyopaque, ctx: *Context, sources: [*]const *const anyopaque, targets: [*]const *anyopaque, count: u64) callconv(.c) Status,
    /// Optional: frees what states own. Called once for every state the
    /// host initialized, also after errors.
    destroy: ?*const fn (data: ?*anyopaque, ctx: *Context, states: [*]const *anyopaque, count: u64) callconv(.c) void,
};

/// Every host service an extension may use.
pub const HostApi = extern struct {
    /// Registers a scalar function (only during `init`). Formats are Arrow
    /// format strings; in this version only `format_varchar`. A rejected
    /// registration (name taken, invalid name or format) returns `failed`
    /// and makes the whole `LOAD` fail.
    register_scalar: *const fn (
        ctx: *Context,
        name: [*:0]const u8,
        arg_formats: [*]const [*:0]const u8,
        arg_count: u32,
        result_format: [*:0]const u8,
        f: ScalarFn,
        data: ?*anyopaque,
    ) callconv(.c) Status,
    /// Registers an aggregate function (only during `init`), validated like
    /// `register_scalar`; `fns` is copied.
    register_aggregate: *const fn (
        ctx: *Context,
        name: [*:0]const u8,
        arg_formats: [*]const [*:0]const u8,
        arg_count: u32,
        result_format: [*:0]const u8,
        fns: *const AggregateFns,
        data: ?*anyopaque,
    ) callconv(.c) Status,
    /// Memory from the database's allocator; null when out of memory.
    alloc: *const fn (ctx: *Context, len: usize, alignment: u32) callconv(.c) ?[*]u8,
    free: *const fn (ctx: *Context, ptr: [*]u8, len: usize, alignment: u32) callconv(.c) void,
    /// Sets the message of the failure the current call is about to return.
    set_error: *const fn (ctx: *Context, msg: [*]const u8, len: usize) callconv(.c) void,
};

/// Arrow C Data Interface `struct ArrowSchema`, verbatim.
pub const ArrowSchema = extern struct {
    format: [*:0]const u8,
    name: ?[*:0]const u8,
    metadata: ?[*]const u8,
    flags: i64,
    n_children: i64,
    children: ?[*]*ArrowSchema,
    dictionary: ?*ArrowSchema,
    release: ?*const fn (*ArrowSchema) callconv(.c) void,
    private_data: ?*anyopaque,
};

/// Arrow C Data Interface `struct ArrowArray`, verbatim.
pub const ArrowArray = extern struct {
    length: i64,
    null_count: i64,
    offset: i64,
    n_buffers: i64,
    n_children: i64,
    buffers: ?[*]const ?*const anyopaque,
    children: ?[*]*ArrowArray,
    dictionary: ?*ArrowArray,
    release: ?*const fn (*ArrowArray) callconv(.c) void,
    private_data: ?*anyopaque,

    pub const empty: ArrowArray = .{
        .length = 0,
        .null_count = 0,
        .offset = 0,
        .n_buffers = 0,
        .n_children = 0,
        .buffers = null,
        .children = null,
        .dictionary = null,
        .release = null,
        .private_data = null,
    };
};

/// One value of an Arrow `Utf8View` array: up to 12 bytes inline, otherwise
/// a 4-byte prefix, the index of a variadic data buffer and the offset in it.
pub const View = extern struct {
    len: i32,
    data: extern union {
        inline_bytes: [12]u8,
        ref: extern struct { prefix: [4]u8, buffer_index: i32, offset: i32 },
    },

    pub const max_inline = 12;
};

comptime {
    std.debug.assert(@sizeOf(View) == 16);
}

// Tests

const testing = std.testing;

test "Arrow C Data Interface structs have the C layout" {
    if (@sizeOf(usize) != 8) return error.SkipZigTest;
    // struct ArrowSchema: 3 pointers, 2 int64, 4 pointers.
    try testing.expectEqual(72, @sizeOf(ArrowSchema));
    try testing.expectEqual(0, @offsetOf(ArrowSchema, "format"));
    try testing.expectEqual(8, @offsetOf(ArrowSchema, "name"));
    try testing.expectEqual(16, @offsetOf(ArrowSchema, "metadata"));
    try testing.expectEqual(24, @offsetOf(ArrowSchema, "flags"));
    try testing.expectEqual(32, @offsetOf(ArrowSchema, "n_children"));
    try testing.expectEqual(40, @offsetOf(ArrowSchema, "children"));
    try testing.expectEqual(48, @offsetOf(ArrowSchema, "dictionary"));
    try testing.expectEqual(56, @offsetOf(ArrowSchema, "release"));
    try testing.expectEqual(64, @offsetOf(ArrowSchema, "private_data"));
    // struct ArrowArray: 5 int64, 5 pointers.
    try testing.expectEqual(80, @sizeOf(ArrowArray));
    try testing.expectEqual(0, @offsetOf(ArrowArray, "length"));
    try testing.expectEqual(8, @offsetOf(ArrowArray, "null_count"));
    try testing.expectEqual(16, @offsetOf(ArrowArray, "offset"));
    try testing.expectEqual(24, @offsetOf(ArrowArray, "n_buffers"));
    try testing.expectEqual(32, @offsetOf(ArrowArray, "n_children"));
    try testing.expectEqual(40, @offsetOf(ArrowArray, "buffers"));
    try testing.expectEqual(48, @offsetOf(ArrowArray, "children"));
    try testing.expectEqual(56, @offsetOf(ArrowArray, "dictionary"));
    try testing.expectEqual(64, @offsetOf(ArrowArray, "release"));
    try testing.expectEqual(72, @offsetOf(ArrowArray, "private_data"));
    // Utf8View: int32 length, then 12 inline bytes or prefix, buffer index, offset.
    try testing.expectEqual(0, @offsetOf(View, "len"));
    try testing.expectEqual(4, @offsetOf(View, "data"));
    const v: View = .{ .len = 20, .data = .{ .ref = .{ .prefix = "abcd".*, .buffer_index = 1, .offset = 2 } } };
    const bytes = std.mem.asBytes(&v);
    try testing.expectEqualSlices(u8, "abcd", bytes[4..8]);
    try testing.expectEqual(1, std.mem.readInt(i32, bytes[8..12], .little));
    try testing.expectEqual(2, std.mem.readInt(i32, bytes[12..16], .little));
}
