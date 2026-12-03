//! Calling a function of a loaded extension on a batch (design D4 of
//! zig-extension-loading). Arguments are exported as Arrow C Data Interface
//! arrays without copying string bytes; the result array is checked and
//! copied into a `Vector`, then released.
//!
//! Export: a constant vector is expanded to one value per row; validity
//! words are passed as they are (Arrow's bit order); every long string view
//! becomes a view into a variadic data buffer of its own (a constant's
//! string: one buffer for all rows). Everything lives in the batch arena,
//! so `release` of an argument does nothing.
//!
//! Import: whatever the extension returns is checked before it is read, so
//! an invalid result is an `execution` error, not a crash.
const std = @import("std");
const types = @import("../types.zig");
const vector = @import("vector.zig");
const functions = @import("../plan/functions.zig");
const abi = functions.abi;
const Vector = vector.Vector;
const StringView = types.StringView;
const Diagnostic = types.Diagnostic;

pub const Error = error{ Sql, OutOfMemory };

/// The host's state during one call (`Context.host`).
const CallState = struct {
    /// Messages.
    arena: std.mem.Allocator,
    /// What the host's `alloc` hands out: the batch arena for a scalar
    /// call; the database's allocator for aggregates, whose states may own
    /// memory across calls.
    memory: std.mem.Allocator,
    message: ?[]const u8 = null,
};

/// The host table during calls: functions can only be registered in `init`.
const call_api: abi.HostApi = .{
    .register_scalar = noRegister,
    .register_aggregate = noRegisterAggregate,
    .alloc = callAlloc,
    .free = callFree,
    .set_error = callSetError,
};

fn state(ctx: *abi.Context) *CallState {
    return @ptrCast(@alignCast(ctx.host));
}

fn noRegister(_: *abi.Context, _: [*:0]const u8, _: [*]const [*:0]const u8, _: u32, _: [*:0]const u8, _: abi.ScalarFn, _: ?*anyopaque) callconv(.c) abi.Status {
    return .failed;
}

fn noRegisterAggregate(_: *abi.Context, _: [*:0]const u8, _: [*]const [*:0]const u8, _: u32, _: [*:0]const u8, _: *const abi.AggregateFns, _: ?*anyopaque) callconv(.c) abi.Status {
    return .failed;
}

fn alignmentOf(alignment: u32) ?std.mem.Alignment {
    if (alignment == 0 or !std.math.isPowerOfTwo(alignment)) return null;
    return .fromByteUnits(alignment);
}

fn callAlloc(ctx: *abi.Context, len: usize, alignment: u32) callconv(.c) ?[*]u8 {
    const al = alignmentOf(alignment) orelse return null;
    return state(ctx).memory.rawAlloc(len, al, @returnAddress());
}

fn callFree(ctx: *abi.Context, ptr: [*]u8, len: usize, alignment: u32) callconv(.c) void {
    const al = alignmentOf(alignment) orelse return;
    state(ctx).memory.rawFree(ptr[0..len], al, @returnAddress());
}

/// Longest message kept from an extension.
const max_message = 4096;

fn callSetError(ctx: *abi.Context, msg: [*]const u8, len: usize) callconv(.c) void {
    const s = state(ctx);
    s.message = s.arena.dupe(u8, msg[0..@min(len, max_message)]) catch null;
}

fn releaseNothing(array: *abi.ArrowArray) callconv(.c) void {
    array.release = null;
}

/// Calls `f` on `n` rows of `args` (dense vectors of `n` rows, or constant
/// vectors). Allocates in `a`, the batch arena.
pub fn call(a: std.mem.Allocator, d: *Diagnostic, f: *const functions.ExternalFunction, args: []const Vector, n: u32) Error!Vector {
    const scalar = switch (f.kind) {
        .scalar => |g| g,
        .aggregate => return d.fail(.internal, "aggregate {s} called as a scalar function", .{f.name}),
    };
    if (n == 0) return Vector.init(a, f.result, 0);
    const arrays = try a.alloc(abi.ArrowArray, args.len);
    for (arrays, args) |*array, *arg| array.* = try exportVarchar(a, arg, n);
    var s: CallState = .{ .arena = a, .memory = a };
    var ctx: abi.Context = .{ .api = &call_api, .host = &s };
    var out: abi.ArrowArray = .empty;
    const status = scalar(f.data, &ctx, arrays.ptr, @intCast(args.len), n, &out);
    // The result is released before the call's context ends (abi.zig).
    defer if (out.release) |release| release(&out);
    if (status != .ok) {
        return d.fail(.execution, "function {s} failed: {s}", .{ f.name, s.message orelse "it reported an error without a message" });
    }
    return importVarchar(a, d, f.name, &out, n);
}

/// Calls of an extension aggregate (design D6 of zig-aggregation). `a` is
/// the batch arena (exported arguments, messages, results); `gpa` serves
/// the extension's allocations, which its states may keep.
pub const AggregateCalls = struct {
    f: *const functions.ExternalFunction,
    fns: *const abi.AggregateFns,
    gpa: std.mem.Allocator,

    pub fn of(f: *const functions.ExternalFunction, gpa: std.mem.Allocator) AggregateCalls {
        return .{ .f = f, .fns = &f.kind.aggregate, .gpa = gpa };
    }

    fn failed(c: AggregateCalls, d: *Diagnostic, s: *const CallState) Error {
        return d.fail(.execution, "function {s} failed: {s}", .{ c.f.name, s.message orelse "it reported an error without a message" });
    }

    /// `init` of freshly zeroed states.
    pub fn init(c: AggregateCalls, a: std.mem.Allocator, d: *Diagnostic, states: []const *anyopaque) Error!void {
        const f = c.fns.init orelse return;
        if (states.len == 0) return;
        var s: CallState = .{ .arena = a, .memory = c.gpa };
        var ctx: abi.Context = .{ .api = &call_api, .host = &s };
        if (f(c.f.data, &ctx, states.ptr, states.len) != .ok) return c.failed(d, &s);
    }

    /// `update` with `args` (dense `VARCHAR` vectors of `states.len` rows).
    pub fn update(c: AggregateCalls, a: std.mem.Allocator, d: *Diagnostic, args: []const Vector, states: []const *anyopaque) Error!void {
        const n: u32 = @intCast(states.len);
        if (n == 0) return;
        const arrays = try a.alloc(abi.ArrowArray, args.len);
        for (arrays, args) |*array, *arg| array.* = try exportVarchar(a, arg, n);
        var s: CallState = .{ .arena = a, .memory = c.gpa };
        var ctx: abi.Context = .{ .api = &call_api, .host = &s };
        if (c.fns.update(c.f.data, &ctx, arrays.ptr, @intCast(args.len), n, states.ptr) != .ok) return c.failed(d, &s);
    }

    /// `combine`: merges `sources[i]` into `targets[i]` (design D7 of
    /// window-frames).
    pub fn combine(c: AggregateCalls, a: std.mem.Allocator, d: *Diagnostic, sources: []const *anyopaque, targets: []const *anyopaque) Error!void {
        if (sources.len == 0) return;
        var s: CallState = .{ .arena = a, .memory = c.gpa };
        var ctx: abi.Context = .{ .api = &call_api, .host = &s };
        if (c.fns.combine(c.f.data, &ctx, @ptrCast(sources.ptr), targets.ptr, sources.len) != .ok) return c.failed(d, &s);
    }

    /// `finalize`: one result per state.
    pub fn finalize(c: AggregateCalls, a: std.mem.Allocator, d: *Diagnostic, states: []const *anyopaque) Error!Vector {
        const n: u32 = @intCast(states.len);
        if (n == 0) return Vector.init(a, c.f.result, 0);
        var s: CallState = .{ .arena = a, .memory = c.gpa };
        var ctx: abi.Context = .{ .api = &call_api, .host = &s };
        var out: abi.ArrowArray = .empty;
        const status = c.fns.finalize(c.f.data, &ctx, states.ptr, n, &out);
        defer if (out.release) |release| release(&out);
        if (status != .ok) return c.failed(d, &s);
        return importVarchar(a, d, c.f.name, &out, n);
    }

    /// `destroy`, if the function has one; cannot fail.
    pub fn destroy(c: AggregateCalls, states: []const *anyopaque) void {
        const f = c.fns.destroy orelse return;
        if (states.len == 0) return;
        // Messages are not kept: a failing `destroy` reports nothing.
        var arena_state = std.heap.ArenaAllocator.init(c.gpa);
        defer arena_state.deinit();
        var s: CallState = .{ .arena = arena_state.allocator(), .memory = c.gpa };
        var ctx: abi.Context = .{ .api = &call_api, .host = &s };
        f(c.f.data, &ctx, states.ptr, states.len);
    }
};

/// `v` (a `VARCHAR` vector) as a `Utf8View` array of `n` rows.
pub fn exportVarchar(a: std.mem.Allocator, v: *const Vector, n: u32) error{OutOfMemory}!abi.ArrowArray {
    const views = try a.alloc(abi.View, n);
    var data: std.ArrayList(?*const anyopaque) = .empty;
    var sizes: std.ArrayList(i64) = .empty;
    var null_count: u32 = 0;
    var validity: ?*const anyopaque = null;
    const strings: []const StringView = if (v.data == .string) v.data.string else &.{};
    if (v.constant) {
        if (strings.len > 0 and v.isValid(0)) {
            const view = try toView(a, &strings[0], &data, &sizes);
            @memset(views, view);
        } else {
            const bits = try a.alloc(u8, (n + 7) / 8);
            @memset(bits, 0);
            validity = bits.ptr;
            @memset(views, std.mem.zeroes(abi.View));
            null_count = n;
        }
    } else {
        for (views, 0..) |*view, ii| {
            const i: u32 = @intCast(ii);
            if (strings.len == 0 or !v.isValid(i)) {
                view.* = std.mem.zeroes(abi.View);
                null_count += 1;
                continue;
            }
            view.* = try toView(a, &strings[i], &data, &sizes);
        }
        if (null_count > 0) {
            if (strings.len == 0) {
                const bits = try a.alloc(u8, (n + 7) / 8);
                @memset(bits, 0);
                validity = bits.ptr;
            } else {
                // Validity words are LSB first, as Arrow's bitmaps (on our
                // little-endian targets).
                validity = v.validity.ptr;
            }
        }
    }
    const buffers = try a.alloc(?*const anyopaque, 2 + data.items.len + 1);
    buffers[0] = validity;
    buffers[1] = views.ptr;
    @memcpy(buffers[2..][0..data.items.len], data.items);
    buffers[buffers.len - 1] = if (sizes.items.len > 0) sizes.items.ptr else &no_sizes;
    return .{
        .length = n,
        .null_count = null_count,
        .offset = 0,
        .n_buffers = @intCast(buffers.len),
        .n_children = 0,
        .buffers = buffers.ptr,
        .children = null,
        .dictionary = null,
        .release = releaseNothing,
        .private_data = null,
    };
}

/// The sizes buffer when there are no variadic data buffers.
const no_sizes: [1]i64 = .{0};

/// The Arrow view of `sv`: inline strings are the same bytes; a long one
/// gets a data buffer of its own (index `data.len`, offset 0).
fn toView(a: std.mem.Allocator, sv: *const StringView, data: *std.ArrayList(?*const anyopaque), sizes: *std.ArrayList(i64)) error{OutOfMemory}!abi.View {
    var view: abi.View = @as(*const abi.View, @ptrCast(sv)).*;
    if (sv.len <= StringView.max_inline) return view;
    view.data.ref.buffer_index = @intCast(data.items.len);
    view.data.ref.offset = 0;
    try data.append(a, sv.rest.ptr);
    try sizes.append(a, sv.len);
    return view;
}

/// Copies a `Utf8View` result of `n` rows into a `VARCHAR` vector, checking
/// everything first.
pub fn importVarchar(a: std.mem.Allocator, d: *Diagnostic, name: []const u8, out: *const abi.ArrowArray, n: u32) Error!Vector {
    const invalid = struct {
        fn f(dg: *Diagnostic, fname: []const u8, comptime what: []const u8, args: anytype) Error {
            return dg.fail(.execution, "function {s} returned an invalid result: " ++ what, .{fname} ++ args);
        }
    }.f;
    if (out.release == null) return invalid(d, name, "no array (it has no release function)", .{});
    if (out.length != n) return invalid(d, name, "{d} values for {d} rows", .{ out.length, n });
    if (out.offset < 0 or out.offset > std.math.maxInt(u32)) return invalid(d, name, "offset {d}", .{out.offset});
    if (out.n_children != 0 or out.dictionary != null) return invalid(d, name, "a VARCHAR result has no children or dictionary", .{});
    if (out.n_buffers < 3 or out.n_buffers > std.math.maxInt(u32)) return invalid(d, name, "{d} buffers, a VARCHAR result needs at least 3", .{out.n_buffers});
    const buffers_ptr = out.buffers orelse return invalid(d, name, "no buffers", .{});
    const buffers = buffers_ptr[0..@intCast(out.n_buffers)];
    const data_count = buffers.len - 3;
    const views_ptr = buffers[1] orelse return invalid(d, name, "no views buffer", .{});
    if (@intFromPtr(views_ptr) % @alignOf(abi.View) != 0) return invalid(d, name, "the views buffer is not aligned", .{});
    var sizes: []const i64 = &.{};
    if (data_count > 0) {
        const sizes_ptr = buffers[buffers.len - 1] orelse return invalid(d, name, "no buffer sizes", .{});
        if (@intFromPtr(sizes_ptr) % @alignOf(i64) != 0) return invalid(d, name, "the buffer sizes are not aligned", .{});
        sizes = @as([*]const i64, @ptrCast(@alignCast(sizes_ptr)))[0..data_count];
    }
    const offset: usize = @intCast(out.offset);
    const views: [*]const abi.View = @ptrCast(@alignCast(views_ptr));
    const validity: ?[*]const u8 = if (buffers[0]) |p| @ptrCast(p) else null;

    var result = try Vector.init(a, .varchar, n);
    for (0..n) |i| {
        const at = offset + i;
        if (validity) |bits| {
            if ((bits[at / 8] >> @intCast(at % 8)) & 1 == 0) continue;
        }
        const view = &views[at];
        if (view.len < 0) return invalid(d, name, "row {d} has length {d}", .{ i + 1, view.len });
        const len: usize = @intCast(view.len);
        const bytes: []const u8 = if (len <= abi.View.max_inline) view.data.inline_bytes[0..len] else blk: {
            const ref = view.data.ref;
            if (ref.buffer_index < 0 or ref.buffer_index >= data_count) {
                return invalid(d, name, "row {d} points to buffer {d} of {d}", .{ i + 1, ref.buffer_index, data_count });
            }
            const index: usize = @intCast(ref.buffer_index);
            const size = sizes[index];
            if (ref.offset < 0 or size < 0 or @as(i64, ref.offset) + view.len > size) {
                return invalid(d, name, "row {d} reaches beyond the end of buffer {d}", .{ i + 1, index });
            }
            const p = buffers[2 + index] orelse return invalid(d, name, "data buffer {d} is missing", .{index});
            const start: usize = @intCast(ref.offset);
            break :blk @as([*]const u8, @ptrCast(p))[start..][0..len];
        };
        try result.set(a, @intCast(i), .{ .varchar = bytes });
    }
    return result;
}

// Tests

const testing = std.testing;
const ext = @import("scratchdb-extension");

fn testDiagnostic(a: std.mem.Allocator) Diagnostic {
    return .{ .arena = a };
}

test "export: flat and constant VARCHAR vectors decode back" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const values = [_]?[]const u8{ "a", null, "a string longer than twelve", "", "another long string here" };
    var v = try Vector.init(a, .varchar, values.len);
    for (values, 0..) |x, i| try v.set(a, @intCast(i), if (x) |s| .{ .varchar = s } else .null);
    const array = try exportVarchar(a, &v, values.len);
    try testing.expectEqual(5, array.length);
    try testing.expectEqual(1, array.null_count);
    try testing.expectEqual(2 + 2 + 1, array.n_buffers);
    const s: ext.Strings = .{ .array = &array };
    for (values, 0..) |x, i| {
        if (x) |want| try testing.expectEqualStrings(want, s.get(i).?) else try testing.expect(s.get(i) == null);
    }
    const sizes: [*]const i64 = @ptrCast(@alignCast(array.buffers.?[4].?));
    try testing.expectEqual(27, sizes[0]);
    try testing.expectEqual(24, sizes[1]);

    const long = try Vector.initConstant(a, .varchar, .{ .varchar = "a constant longer than twelve" }, 3);
    const c = try exportVarchar(a, &long, 3);
    try testing.expectEqual(4, c.n_buffers);
    try testing.expect(c.buffers.?[0] == null);
    const cs: ext.Strings = .{ .array = &c };
    for (0..3) |i| try testing.expectEqualStrings("a constant longer than twelve", cs.get(i).?);

    const nulls = try Vector.initConstant(a, .varchar, .null, 70);
    const ns = try exportVarchar(a, &nulls, 70);
    try testing.expectEqual(70, ns.null_count);
    const nss: ext.Strings = .{ .array = &ns };
    try testing.expect(nss.get(69) == null);
}

// Fake extension functions over hand-built results.

var released: usize = 0;

fn countRelease(array: *abi.ArrowArray) callconv(.c) void {
    released += 1;
    array.release = null;
}

const long_text = "a result longer than twelve bytes";
const fake_views = [_]abi.View{
    .{ .len = 2, .data = .{ .inline_bytes = "ok".* ++ @as([10]u8, @splat(0)) } },
    .{ .len = 0, .data = .{ .inline_bytes = @splat(0) } },
    .{ .len = long_text.len, .data = .{ .ref = .{ .prefix = long_text[0..4].*, .buffer_index = 0, .offset = 0 } } },
};
const fake_validity = [_]u8{0b101};
const fake_sizes = [_]i64{long_text.len};
const fake_buffers = [_]?*const anyopaque{ &fake_validity, &fake_views, long_text.ptr, &fake_sizes };
const bad_index_views = [_]abi.View{
    .{ .len = long_text.len, .data = .{ .ref = .{ .prefix = long_text[0..4].*, .buffer_index = 3, .offset = 0 } } },
};
const bad_index_buffers = [_]?*const anyopaque{ null, &bad_index_views, long_text.ptr, &fake_sizes };
const bad_offset_views = [_]abi.View{
    .{ .len = long_text.len, .data = .{ .ref = .{ .prefix = long_text[0..4].*, .buffer_index = 0, .offset = 5 } } },
};
const bad_offset_buffers = [_]?*const anyopaque{ null, &bad_offset_views, long_text.ptr, &fake_sizes };

fn fakeArray(length: i64, buffers: []const ?*const anyopaque) abi.ArrowArray {
    var out: abi.ArrowArray = .empty;
    out.length = length;
    out.n_buffers = @intCast(buffers.len);
    out.buffers = buffers.ptr;
    out.release = countRelease;
    return out;
}

fn validFn(_: ?*anyopaque, _: *abi.Context, _: [*]const abi.ArrowArray, _: u32, rows: i64, out: *abi.ArrowArray) callconv(.c) abi.Status {
    out.* = fakeArray(rows, &fake_buffers);
    return .ok;
}
fn wrongLengthFn(_: ?*anyopaque, _: *abi.Context, _: [*]const abi.ArrowArray, _: u32, rows: i64, out: *abi.ArrowArray) callconv(.c) abi.Status {
    out.* = fakeArray(rows - 1, &fake_buffers);
    return .ok;
}
fn badIndexFn(_: ?*anyopaque, _: *abi.Context, _: [*]const abi.ArrowArray, _: u32, rows: i64, out: *abi.ArrowArray) callconv(.c) abi.Status {
    out.* = fakeArray(rows, &bad_index_buffers);
    return .ok;
}
fn badOffsetFn(_: ?*anyopaque, _: *abi.Context, _: [*]const abi.ArrowArray, _: u32, rows: i64, out: *abi.ArrowArray) callconv(.c) abi.Status {
    out.* = fakeArray(rows, &bad_offset_buffers);
    return .ok;
}
fn noArrayFn(_: ?*anyopaque, _: *abi.Context, _: [*]const abi.ArrowArray, _: u32, _: i64, _: *abi.ArrowArray) callconv(.c) abi.Status {
    return .ok;
}
fn failingFn(_: ?*anyopaque, ctx: *abi.Context, args: [*]const abi.ArrowArray, _: u32, _: i64, _: *abi.ArrowArray) callconv(.c) abi.Status {
    const s: ext.Strings = .{ .array = &args[0] };
    var buf: [64]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "cannot greet {s}", .{s.get(0).?}) catch unreachable;
    ctx.api.set_error(ctx, msg.ptr, msg.len);
    return @fromBackingInt(@intCast(7));
}

fn fakeFunction(f: abi.ScalarFn) functions.ExternalFunction {
    return .{ .name = "fake", .args = &.{.varchar}, .result = .varchar, .kind = .{ .scalar = f }, .data = null, .path = "fake.sdbx" };
}

test "import: valid results are copied and released" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var d = testDiagnostic(a);
    const arg = try Vector.initConstant(a, .varchar, .{ .varchar = "x" }, 3);
    released = 0;
    const f = fakeFunction(validFn);
    const out = try call(a, &d, &f, &.{arg}, 3);
    try testing.expectEqual(1, released);
    try testing.expectEqualStrings("ok", out.get(0).varchar);
    try testing.expectEqual(types.Value.null, out.get(1));
    try testing.expectEqualStrings(long_text, out.get(2).varchar);
    // Copied: the vector does not point into the extension's buffer.
    try testing.expect(out.data.string[2].rest.ptr != long_text.ptr);
}

test "import: invalid results and failures are execution errors" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const arg = try Vector.initConstant(a, .varchar, .{ .varchar = "bob" }, 1);
    const Case = struct { f: abi.ScalarFn, message: []const u8, releases: usize };
    const cases = [_]Case{
        .{ .f = wrongLengthFn, .message = "function fake returned an invalid result: 0 values for 1 rows", .releases = 1 },
        .{ .f = badIndexFn, .message = "function fake returned an invalid result: row 1 points to buffer 3 of 1", .releases = 1 },
        .{ .f = badOffsetFn, .message = "function fake returned an invalid result: row 1 reaches beyond the end of buffer 0", .releases = 1 },
        .{ .f = noArrayFn, .message = "function fake returned an invalid result: no array (it has no release function)", .releases = 0 },
        .{ .f = failingFn, .message = "function fake failed: cannot greet bob", .releases = 0 },
    };
    for (cases) |c| {
        var d = testDiagnostic(a);
        released = 0;
        const f = fakeFunction(c.f);
        try testing.expectError(error.Sql, call(a, &d, &f, &.{arg}, 1));
        try testing.expectEqual(types.Category.execution, d.category);
        try testing.expectEqualStrings(c.message, d.message);
        try testing.expectEqual(c.releases, released);
    }
}
