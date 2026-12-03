//! The Zig layer over the C boundary (design D5 of zig-extension-loading):
//! extension authors write Zig functions over slices and error unions, and
//! the wrapper turns them into the C entry points and Arrow arrays.
//!
//! ```zig
//! const ext = @import("scratchdb-extension");
//! comptime { ext.declare(init); }
//!
//! fn init(loader: *ext.Loader) ext.Error!void {
//!     try loader.scalar("hello", &.{.varchar}, .varchar, hello);
//! }
//!
//! fn hello(call: *ext.Call, args: []const ext.Column, out: *ext.Builder) ext.Error!void {
//!     const names = args[0].strings();
//!     for (0..call.rows) |i| {
//!         const name = names.get(i) orelse { try out.appendNull(); continue; };
//!         try out.appendFmt("Hello, {s}!", .{name});
//!     }
//! }
//! ```
//!
//! Aggregates (design D6 of zig-aggregation) take a `State` type, whose
//! zero bytes must be a valid empty state, and typed callbacks:
//!
//! ```zig
//! try loader.aggregate("longest", &.{.varchar}, .varchar, Longest, .{
//!     .update = update,     // fn (*Call, []const Column, []const *Longest) Error!void
//!     .finalize = finalize, // fn (*Call, []const *const Longest, *Builder) Error!void
//!     .combine = combine,   // fn (*Call, []const *const Longest, []const *Longest) Error!void
//!     .deinit = deinit,     // optional: fn (*Call, *Longest) void
//! });
//! ```
const std = @import("std");
const abi = @import("abi.zig");

pub const Error = error{
    /// The call fails with the message set by `fail`.
    Failed,
    OutOfMemory,
};

/// Types an extension function may take and return. In this version only
/// `VARCHAR`; more come with later steps.
pub const Type = enum {
    varchar,

    fn format(t: Type) [*:0]const u8 {
        return switch (t) {
            .varchar => abi.format_varchar,
        };
    }
};

/// Exports the build id and the C entry point, which runs `init`. Call it
/// once, at comptime, in the extension's root file: `comptime { declare(init); }`.
pub fn declare(comptime build_id: []const u8, comptime init: fn (*Loader) Error!void) void {
    const S = struct {
        const id: [build_id.len:0]u8 = blk: {
            var a: [build_id.len:0]u8 = undefined;
            @memcpy(a[0..build_id.len], build_id);
            a[build_id.len] = 0;
            break :blk a;
        };

        fn entry(ctx: *abi.Context) callconv(.c) abi.Status {
            var loader: Loader = .{ .ctx = ctx };
            init(&loader) catch |err| return failure(ctx, err);
            return .ok;
        }
    };
    @export(&S.id, .{ .name = abi.build_id_symbol });
    @export(&S.entry, .{ .name = abi.init_symbol });
}

/// The `failed` status; for `OutOfMemory` also its message (for `Failed`
/// the message was set before).
fn failure(ctx: *abi.Context, err: Error) abi.Status {
    if (err == error.OutOfMemory) {
        const msg = "out of memory";
        ctx.api.set_error(ctx, msg.ptr, msg.len);
    }
    return .failed;
}

fn setError(ctx: *abi.Context, comptime fmt: []const u8, args: anytype) Error {
    var buf: [1024]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, fmt, args) catch blk: {
        @memcpy(buf[buf.len - 3 ..], "...");
        break :blk &buf;
    };
    ctx.api.set_error(ctx, msg.ptr, msg.len);
    return error.Failed;
}

/// Passed to `init`: registers the extension's functions.
pub const Loader = struct {
    ctx: *abi.Context,

    /// Registers `f` as the scalar function `name`. `f` writes one value per
    /// row into the builder: `call.rows` values.
    pub fn scalar(
        loader: *Loader,
        comptime name: [:0]const u8,
        comptime args: []const Type,
        comptime result: Type,
        comptime f: fn (*Call, []const Column, *Builder) Error!void,
    ) Error!void {
        const T = struct {
            const formats: [args.len][*:0]const u8 = blk: {
                var fs: [args.len][*:0]const u8 = undefined;
                for (args, &fs) |a, *o| o.* = a.format();
                break :blk fs;
            };

            fn trampoline(_: ?*anyopaque, ctx: *abi.Context, arrays: [*]const abi.ArrowArray, arg_count: u32, rows: i64, out: *abi.ArrowArray) callconv(.c) abi.Status {
                var call: Call = .{ .ctx = ctx, .rows = std.math.cast(usize, rows) orelse return failure(ctx, setError(ctx, "invalid row count {d}", .{rows})) };
                if (arg_count != args.len) return failure(ctx, setError(ctx, "{s} takes {d} arguments, got {d}", .{ name, args.len, arg_count }));
                var columns: [args.len]Column = undefined;
                for (&columns, 0..) |*c, i| c.* = .{ .array = &arrays[i] };
                var builder = Builder.init(&call);
                f(&call, &columns, &builder) catch |err| {
                    builder.deinit();
                    return failure(ctx, err);
                };
                builder.finish(out) catch |err| {
                    builder.deinit();
                    return failure(ctx, err);
                };
                return .ok;
            }
        };
        const status = loader.ctx.api.register_scalar(loader.ctx, name, &T.formats, args.len, result.format(), T.trampoline, null);
        if (status != .ok) return error.Failed;
    }

    /// Registers the aggregate function `name` over states of type `State`
    /// (see `AggregateFns`).
    pub fn aggregate(
        loader: *Loader,
        comptime name: [:0]const u8,
        comptime args: []const Type,
        comptime result: Type,
        comptime State: type,
        comptime fns: AggregateFns(State),
    ) Error!void {
        const T = struct {
            const formats: [args.len][*:0]const u8 = blk: {
                var fs: [args.len][*:0]const u8 = undefined;
                for (args, &fs) |a, *o| o.* = a.format();
                break :blk fs;
            };
            const c_fns = aggregateCallbacks(name, args.len, State, fns);
        };
        const status = loader.ctx.api.register_aggregate(loader.ctx, name, &T.formats, args.len, result.format(), &T.c_fns, null);
        if (status != .ok) return error.Failed;
    }

    /// Fails `init` with a message.
    pub fn fail(loader: *Loader, comptime fmt: []const u8, args: anytype) Error {
        return setError(loader.ctx, fmt, args);
    }
};

/// The callbacks of an aggregate over states of type `State`. The host
/// keeps one `State` per group, zero-initialized: all-zero bytes must be a
/// valid empty state. States may own memory from `Call.allocator()` across
/// calls; `deinit` frees it (the host calls it once per state, also after
/// errors).
pub fn AggregateFns(comptime State: type) type {
    return struct {
        /// Adds `call.rows` rows: `states[i]` is the state of row `i`'s group.
        update: fn (call: *Call, args: []const Column, states: []const *State) Error!void,
        /// Appends one result per state to the builder. The host may call
        /// it several times for one state, with `update` calls in between
        /// (window aggregates), so it must leave the states unchanged.
        finalize: fn (call: *Call, states: []const *const State, out: *Builder) Error!void,
        /// Merges `sources[i]` into `targets[i]` (`call.rows` pairs): a
        /// target then holds what it would hold had it also seen the rows
        /// of its source. The sources must stay unchanged (window
        /// aggregates over sliding frames merge one state into many); no
        /// target is also a source in one call.
        combine: fn (call: *Call, sources: []const *const State, targets: []const *State) Error!void,
        deinit: ?fn (call: *Call, state: *State) void = null,
        /// `update` also gets rows whose argument is NULL (otherwise the host
        /// drops them first).
        receive_nulls: bool = false,
    };
}

/// The C callbacks of an aggregate (`Loader.aggregate`).
fn aggregateCallbacks(comptime name: []const u8, comptime arg_count: usize, comptime State: type, comptime fns: AggregateFns(State)) abi.AggregateFns {
    if (@alignOf(State) > abi.max_state_align) @compileError("aggregate state alignment above " ++ std.fmt.comptimePrint("{d}", .{abi.max_state_align}));
    if (@sizeOf(State) > abi.max_state_size) @compileError("aggregate state larger than " ++ std.fmt.comptimePrint("{d}", .{abi.max_state_size}) ++ " bytes");
    const S = struct {
        fn rowCount(ctx: *abi.Context, rows: i64) Error!usize {
            return std.math.cast(usize, rows) orelse setError(ctx, "invalid row count {d}", .{rows});
        }

        fn update(_: ?*anyopaque, ctx: *abi.Context, arrays: [*]const abi.ArrowArray, count: u32, rows: i64, states: [*]const *anyopaque) callconv(.c) abi.Status {
            var call: Call = .{ .ctx = ctx, .rows = rowCount(ctx, rows) catch |err| return failure(ctx, err) };
            if (count != arg_count) return failure(ctx, setError(ctx, "{s} takes {d} arguments, got {d}", .{ name, arg_count, count }));
            var columns: [arg_count]Column = undefined;
            for (&columns, 0..) |*c, i| c.* = .{ .array = &arrays[i] };
            const typed: [*]const *State = @ptrCast(states);
            fns.update(&call, &columns, typed[0..call.rows]) catch |err| return failure(ctx, err);
            return .ok;
        }

        fn finalize(_: ?*anyopaque, ctx: *abi.Context, states: [*]const *anyopaque, count: i64, out: *abi.ArrowArray) callconv(.c) abi.Status {
            var call: Call = .{ .ctx = ctx, .rows = rowCount(ctx, count) catch |err| return failure(ctx, err) };
            const typed: [*]const *const State = @ptrCast(states);
            var builder = Builder.init(&call);
            fns.finalize(&call, typed[0..call.rows], &builder) catch |err| {
                builder.deinit();
                return failure(ctx, err);
            };
            builder.finish(out) catch |err| {
                builder.deinit();
                return failure(ctx, err);
            };
            return .ok;
        }

        fn combine(_: ?*anyopaque, ctx: *abi.Context, sources: [*]const *const anyopaque, targets: [*]const *anyopaque, count: u64) callconv(.c) abi.Status {
            var call: Call = .{ .ctx = ctx, .rows = std.math.cast(usize, count) orelse return failure(ctx, setError(ctx, "invalid count {d}", .{count})) };
            const typed_sources: [*]const *const State = @ptrCast(sources);
            const typed_targets: [*]const *State = @ptrCast(targets);
            fns.combine(&call, typed_sources[0..call.rows], typed_targets[0..call.rows]) catch |err| return failure(ctx, err);
            return .ok;
        }

        fn destroy(_: ?*anyopaque, ctx: *abi.Context, states: [*]const *anyopaque, count: u64) callconv(.c) void {
            const f = fns.deinit.?;
            var call: Call = .{ .ctx = ctx, .rows = 0 };
            const typed: [*]const *State = @ptrCast(states);
            for (typed[0..@intCast(count)]) |st| f(&call, st);
        }
    };
    return .{
        .state_size = @sizeOf(State),
        .state_align = @alignOf(State),
        .flags = if (fns.receive_nulls) abi.aggregate_receive_nulls else 0,
        .init = null,
        .update = S.update,
        .finalize = S.finalize,
        .combine = S.combine,
        .destroy = if (fns.deinit != null) S.destroy else null,
    };
}

/// One call of a function on a batch of `rows` rows (for an aggregate's
/// `finalize`: `rows` states).
pub const Call = struct {
    ctx: *abi.Context,
    rows: usize,

    /// Fails the call (and the statement) with a message.
    pub fn fail(call: *Call, comptime fmt: []const u8, args: anytype) Error {
        return setError(call.ctx, fmt, args);
    }

    /// The database's allocator; memory not freed by the end of the call
    /// counts against the database until the database closes.
    pub fn allocator(call: *Call) std.mem.Allocator {
        return hostAllocator(call.ctx);
    }
};

/// An allocator over the host's `alloc` and `free`.
pub fn hostAllocator(ctx: *abi.Context) std.mem.Allocator {
    return .{ .ptr = ctx, .vtable = &host_vtable };
}

const host_vtable: std.mem.Allocator.VTable = .{
    .alloc = hostAlloc,
    .resize = std.mem.Allocator.noResize,
    .remap = std.mem.Allocator.noRemap,
    .free = hostFree,
};

fn hostAlloc(p: *anyopaque, len: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
    const ctx: *abi.Context = @ptrCast(@alignCast(p));
    return ctx.api.alloc(ctx, len, @intCast(alignment.toByteUnits()));
}

fn hostFree(p: *anyopaque, memory: []u8, alignment: std.mem.Alignment, _: usize) void {
    const ctx: *abi.Context = @ptrCast(@alignCast(p));
    ctx.api.free(ctx, memory.ptr, memory.len, @intCast(alignment.toByteUnits()));
}

/// An argument of a call.
pub const Column = struct {
    array: *const abi.ArrowArray,

    /// The values of a `VARCHAR` argument.
    pub fn strings(c: Column) Strings {
        return .{ .array = c.array };
    }
};

/// Reads a `Utf8View` array.
pub const Strings = struct {
    array: *const abi.ArrowArray,

    pub fn len(s: Strings) usize {
        return @intCast(s.array.length);
    }

    /// The value of row `i`, null for NULL. The bytes live until the call
    /// returns.
    pub fn get(s: Strings, i: usize) ?[]const u8 {
        const a = s.array;
        const buffers = a.buffers.?;
        const at: usize = @as(usize, @intCast(a.offset)) + i;
        if (buffers[0]) |validity_ptr| {
            const validity: [*]const u8 = @ptrCast(validity_ptr);
            if ((validity[at / 8] >> @intCast(at % 8)) & 1 == 0) return null;
        }
        const views: [*]const abi.View = @ptrCast(@alignCast(buffers[1].?));
        const v = &views[at];
        const n: usize = @intCast(v.len);
        if (n <= abi.View.max_inline) return v.data.inline_bytes[0..n];
        const data: [*]const u8 = @ptrCast(buffers[2 + @as(usize, @intCast(v.data.ref.buffer_index))].?);
        return data[@intCast(v.data.ref.offset)..][0..n];
    }
};

/// Builds a `Utf8View` result: values are appended in row order. Long
/// strings go into one data buffer.
pub const Builder = struct {
    call: *Call,
    views: std.ArrayList(abi.View) = .empty,
    validity: std.ArrayList(u8) = .empty,
    data: std.ArrayList(u8) = .empty,
    null_count: usize = 0,

    pub fn init(call: *Call) Builder {
        return .{ .call = call };
    }

    fn deinit(b: *Builder) void {
        const a = b.call.allocator();
        b.views.deinit(a);
        b.validity.deinit(a);
        b.data.deinit(a);
    }

    fn appendValid(b: *Builder, valid: bool) Error!void {
        const a = b.call.allocator();
        const i = b.views.items.len;
        if (i % 8 == 0) try b.validity.append(a, 0);
        if (valid) b.validity.items[i / 8] |= @as(u8, 1) << @intCast(i % 8) else b.null_count += 1;
    }

    pub fn appendNull(b: *Builder) Error!void {
        try b.appendValid(false);
        try b.views.append(b.call.allocator(), .{ .len = 0, .data = .{ .inline_bytes = @splat(0) } });
    }

    pub fn append(b: *Builder, s: []const u8) Error!void {
        const a = b.call.allocator();
        try b.views.ensureUnusedCapacity(a, 1);
        if (s.len > abi.View.max_inline) try b.data.ensureUnusedCapacity(a, s.len);
        try b.appendValid(true);
        b.views.appendAssumeCapacity(try b.view(s));
    }

    /// Appends the formatted text.
    pub fn appendFmt(b: *Builder, comptime fmt: []const u8, args: anytype) Error!void {
        const a = b.call.allocator();
        const n = std.fmt.count(fmt, args);
        if (n <= abi.View.max_inline) {
            var buf: [abi.View.max_inline]u8 = undefined;
            return b.append(std.fmt.bufPrint(&buf, fmt, args) catch unreachable);
        }
        try b.data.ensureUnusedCapacity(a, n);
        const start = b.data.items.len;
        const dst = b.data.unusedCapacitySlice()[0..n];
        _ = std.fmt.bufPrint(dst, fmt, args) catch unreachable;
        b.data.items.len += n;
        try b.views.ensureUnusedCapacity(a, 1);
        try b.appendValid(true);
        b.views.appendAssumeCapacity(try refView(b.data.items[start..][0..n], start));
    }

    /// The view of `s`; a long `s` is copied into the data buffer, whose
    /// capacity the caller has ensured.
    fn view(b: *Builder, s: []const u8) Error!abi.View {
        if (s.len <= abi.View.max_inline) {
            var v: abi.View = .{ .len = @intCast(s.len), .data = .{ .inline_bytes = @splat(0) } };
            @memcpy(v.data.inline_bytes[0..s.len], s);
            return v;
        }
        const start = b.data.items.len;
        b.data.appendSliceAssumeCapacity(s);
        return refView(s, start);
    }

    fn refView(s: []const u8, start: usize) Error!abi.View {
        return .{ .len = std.math.cast(i32, s.len) orelse return error.OutOfMemory, .data = .{ .ref = .{
            .prefix = s[0..4].*,
            .buffer_index = 0,
            .offset = std.math.cast(i32, start) orelse return error.OutOfMemory,
        } } };
    }

    /// Everything the result array owns: the builder's lists.
    const Owned = struct {
        ctx: *abi.Context,
        views: std.ArrayList(abi.View),
        validity: std.ArrayList(u8),
        data: std.ArrayList(u8),
        sizes: [1]i64,
        buffers: [4]?*const anyopaque,
    };

    /// Moves the values into `out`, whose `release` frees them.
    fn finish(b: *Builder, out: *abi.ArrowArray) Error!void {
        const owned = try b.call.allocator().create(Owned);
        owned.* = .{
            .ctx = b.call.ctx,
            .views = b.views,
            .validity = b.validity,
            .data = b.data,
            .sizes = .{@intCast(b.data.items.len)},
            .buffers = undefined,
        };
        const null_count = b.null_count;
        b.* = .init(b.call);
        const has_data = owned.data.items.len > 0;
        owned.buffers = .{
            if (null_count > 0) owned.validity.items.ptr else null,
            owned.views.items.ptr,
            if (has_data) owned.data.items.ptr else &owned.sizes,
            &owned.sizes,
        };
        out.* = .{
            .length = @intCast(owned.views.items.len),
            .null_count = @intCast(null_count),
            .offset = 0,
            // validity, views, [data,] sizes
            .n_buffers = if (has_data) 4 else 3,
            .n_children = 0,
            .buffers = &owned.buffers,
            .children = null,
            .dictionary = null,
            .release = release,
            .private_data = owned,
        };
    }

    fn release(array: *abi.ArrowArray) callconv(.c) void {
        const owned: *Owned = @ptrCast(@alignCast(array.private_data.?));
        const a = hostAllocator(owned.ctx);
        owned.views.deinit(a);
        owned.validity.deinit(a);
        owned.data.deinit(a);
        a.destroy(owned);
        array.release = null;
    }
};

// Tests: a fake host table over std.testing.allocator.

const testing = std.testing;

const FakeHost = struct {
    message: [256]u8 = undefined,
    message_len: usize = 0,

    const api: abi.HostApi = .{ .register_scalar = register, .register_aggregate = registerAggregate, .alloc = alloc, .free = free, .set_error = setErr };

    fn of(ctx: *abi.Context) *FakeHost {
        return @ptrCast(@alignCast(ctx.host));
    }
    fn register(_: *abi.Context, _: [*:0]const u8, _: [*]const [*:0]const u8, _: u32, _: [*:0]const u8, _: abi.ScalarFn, _: ?*anyopaque) callconv(.c) abi.Status {
        return .ok;
    }
    fn registerAggregate(_: *abi.Context, _: [*:0]const u8, _: [*]const [*:0]const u8, _: u32, _: [*:0]const u8, _: *const abi.AggregateFns, _: ?*anyopaque) callconv(.c) abi.Status {
        return .ok;
    }
    fn alloc(_: *abi.Context, len: usize, alignment: u32) callconv(.c) ?[*]u8 {
        return testing.allocator.rawAlloc(len, .fromByteUnits(alignment), @returnAddress());
    }
    fn free(_: *abi.Context, ptr: [*]u8, len: usize, alignment: u32) callconv(.c) void {
        testing.allocator.rawFree(ptr[0..len], .fromByteUnits(alignment), @returnAddress());
    }
    fn setErr(ctx: *abi.Context, msg: [*]const u8, len: usize) callconv(.c) void {
        const h = of(ctx);
        h.message_len = @min(len, h.message.len);
        @memcpy(h.message[0..h.message_len], msg[0..h.message_len]);
    }
};

test "Builder: inline, long and NULL values, released through the host" {
    var host: FakeHost = .{};
    var ctx: abi.Context = .{ .api = &FakeHost.api, .host = &host };
    var call: Call = .{ .ctx = &ctx, .rows = 4 };
    var b = Builder.init(&call);
    try b.append("short");
    try b.appendNull();
    try b.append("a string longer than twelve");
    try b.appendFmt("Hello, {s}!", .{"a name longer than twelve bytes"});
    var out: abi.ArrowArray = .empty;
    try b.finish(&out);
    try testing.expectEqual(4, out.length);
    try testing.expectEqual(1, out.null_count);
    try testing.expectEqual(4, out.n_buffers);
    const s: Strings = .{ .array = &out };
    try testing.expectEqualStrings("short", s.get(0).?);
    try testing.expect(s.get(1) == null);
    try testing.expectEqualStrings("a string longer than twelve", s.get(2).?);
    try testing.expectEqualStrings("Hello, a name longer than twelve bytes!", s.get(3).?);
    const sizes: [*]const i64 = @ptrCast(@alignCast(out.buffers.?[3].?));
    try testing.expectEqual(27 + 39, sizes[0]);
    out.release.?(&out);
    try testing.expect(out.release == null);
}

test "Builder: no long strings, no NULLs" {
    var host: FakeHost = .{};
    var ctx: abi.Context = .{ .api = &FakeHost.api, .host = &host };
    var call: Call = .{ .ctx = &ctx, .rows = 1 };
    var b = Builder.init(&call);
    try b.appendFmt("{d}", .{42});
    var out: abi.ArrowArray = .empty;
    try b.finish(&out);
    try testing.expectEqual(3, out.n_buffers);
    try testing.expect(out.buffers.?[0] == null);
    const s: Strings = .{ .array = &out };
    try testing.expectEqualStrings("42", s.get(0).?);
    out.release.?(&out);
}

test "Strings over a hand-built array with an offset" {
    const long_a = "first long string, buffer 0";
    const long_b = "second long string, buffer 1";
    const views = [_]abi.View{
        .{ .len = 1, .data = .{ .inline_bytes = "x".* ++ @as([11]u8, @splat(0)) } },
        .{ .len = 2, .data = .{ .inline_bytes = "ab".* ++ @as([10]u8, @splat(0)) } },
        .{ .len = 0, .data = .{ .inline_bytes = @splat(0) } },
        .{ .len = long_a.len - 6, .data = .{ .ref = .{ .prefix = long_a[6..10].*, .buffer_index = 0, .offset = 6 } } },
        .{ .len = long_b.len, .data = .{ .ref = .{ .prefix = long_b[0..4].*, .buffer_index = 1, .offset = 0 } } },
    };
    // Row 2 is NULL (bit 2 clear).
    const validity = [_]u8{0b11011};
    const sizes = [_]i64{ long_a.len, long_b.len };
    const buffers = [_]?*const anyopaque{ &validity, &views, long_a.ptr, long_b.ptr, &sizes };
    const array: abi.ArrowArray = .{
        .length = 4,
        .null_count = 1,
        .offset = 1,
        .n_buffers = buffers.len,
        .n_children = 0,
        .buffers = &buffers,
        .children = null,
        .dictionary = null,
        .release = null,
        .private_data = null,
    };
    const s = (Column{ .array = &array }).strings();
    try testing.expectEqual(4, s.len());
    try testing.expectEqualStrings("ab", s.get(0).?);
    try testing.expect(s.get(1) == null);
    try testing.expectEqualStrings("long string, buffer 0", s.get(2).?);
    try testing.expectEqualStrings(long_b, s.get(3).?);
}

test "Call.fail sets the message through the host" {
    var host: FakeHost = .{};
    var ctx: abi.Context = .{ .api = &FakeHost.api, .host = &host };
    var call: Call = .{ .ctx = &ctx, .rows = 0 };
    try testing.expectEqual(error.Failed, call.fail("name must not be {s}", .{"empty"}));
    try testing.expectEqualStrings("name must not be empty", host.message[0..host.message_len]);
}

/// A test aggregate: the total length of the non-NULL strings, and how
/// many NULLs it saw; owns a heap copy of its last string.
const TestState = struct {
    total: u64,
    nulls: u64,
    last: ?[]u8,
};

fn testUpdate(call: *Call, args: []const Column, states: []const *TestState) Error!void {
    const strings = args[0].strings();
    for (states, 0..) |st, i| {
        const s = strings.get(i) orelse {
            st.nulls += 1;
            continue;
        };
        if (std.mem.eql(u8, s, "boom")) return call.fail("boom at row {d}", .{i});
        st.total += s.len;
        if (st.last) |old| call.allocator().free(old);
        st.last = try call.allocator().dupe(u8, s);
    }
}

fn testFinalize(_: *Call, states: []const *const TestState, out: *Builder) Error!void {
    for (states) |st| try out.appendFmt("{d}/{d}/{s}", .{ st.total, st.nulls, st.last orelse "-" });
}

fn testCombine(call: *Call, sources: []const *const TestState, targets: []const *TestState) Error!void {
    for (sources, targets) |src, dst| {
        if (src.total == 4) return call.fail("cannot merge {d}", .{src.total});
        dst.total += src.total;
        dst.nulls += src.nulls;
        if (src.last) |last| {
            if (dst.last) |old| call.allocator().free(old);
            dst.last = try call.allocator().dupe(u8, last);
        }
    }
}

fn testDeinit(call: *Call, st: *TestState) void {
    if (st.last) |old| call.allocator().free(old);
    st.last = null;
}

test "aggregate shims: layout, update, finalize, destroy, errors" {
    const fns = aggregateCallbacks("t", 1, TestState, .{ .update = testUpdate, .finalize = testFinalize, .combine = testCombine, .deinit = testDeinit, .receive_nulls = true });
    try testing.expectEqual(@sizeOf(TestState), fns.state_size);
    try testing.expectEqual(@alignOf(TestState), fns.state_align);
    try testing.expectEqual(abi.aggregate_receive_nulls, fns.flags);
    try testing.expect(fns.init == null and fns.destroy != null);
    const plain = aggregateCallbacks("p", 1, TestState, .{ .update = testUpdate, .finalize = testFinalize, .combine = testCombine });
    try testing.expectEqual(0, plain.flags);
    try testing.expect(plain.destroy == null);

    var host: FakeHost = .{};
    var ctx: abi.Context = .{ .api = &FakeHost.api, .host = &host };
    // Two zeroed states; rows go to states 0, 1, 0.
    var states = std.mem.zeroes([2]TestState);
    const pointers = [_]*anyopaque{ &states[0], &states[1], &states[0] };

    // An argument array built with the Builder: "ab", NULL, "a string longer than twelve".
    var arg_call: Call = .{ .ctx = &ctx, .rows = 3 };
    var b = Builder.init(&arg_call);
    try b.append("ab");
    try b.appendNull();
    try b.append("a string longer than twelve");
    var arg: abi.ArrowArray = .empty;
    try b.finish(&arg);
    defer arg.release.?(&arg);

    try testing.expectEqual(abi.Status.ok, fns.update(null, &ctx, @ptrCast(&arg), 1, 3, &pointers));
    try testing.expectEqual(abi.Status.failed, fns.update(null, &ctx, @ptrCast(&arg), 2, 3, &pointers));
    try testing.expectEqualStrings("t takes 1 arguments, got 2", host.message[0..host.message_len]);

    const finals = [_]*anyopaque{ &states[0], &states[1] };
    var out: abi.ArrowArray = .empty;
    try testing.expectEqual(abi.Status.ok, fns.finalize(null, &ctx, &finals, 2, &out));
    const s: Strings = .{ .array = &out };
    try testing.expectEqualStrings("29/0/a string longer than twelve", s.get(0).?);
    try testing.expectEqualStrings("0/1/-", s.get(1).?);
    out.release.?(&out);

    // An error from update carries its message.
    var boom_call: Call = .{ .ctx = &ctx, .rows = 1 };
    var bb = Builder.init(&boom_call);
    try bb.append("boom");
    var boom: abi.ArrowArray = .empty;
    try bb.finish(&boom);
    defer boom.release.?(&boom);
    try testing.expectEqual(abi.Status.failed, fns.update(null, &ctx, @ptrCast(&boom), 1, 1, &finals));
    try testing.expectEqualStrings("boom at row 0", host.message[0..host.message_len]);

    // combine: state 0 into a third, and into state 1; the source stays.
    var third = std.mem.zeroes(TestState);
    const sources = [_]*const anyopaque{ &states[0], &states[0] };
    const targets = [_]*anyopaque{ &third, &states[1] };
    try testing.expectEqual(abi.Status.ok, fns.combine(null, &ctx, &sources, &targets, 2));
    try testing.expectEqual(29, third.total);
    try testing.expectEqualStrings("a string longer than twelve", third.last.?);
    try testing.expectEqual(29, states[1].total);
    try testing.expectEqual(1, states[1].nulls);
    try testing.expectEqual(29, states[0].total);
    var four = std.mem.zeroes(TestState);
    four.total = 4;
    const bad = [_]*const anyopaque{&four};
    const bad_target = [_]*anyopaque{&third};
    try testing.expectEqual(abi.Status.failed, fns.combine(null, &ctx, &bad, &bad_target, 1));
    try testing.expectEqualStrings("cannot merge 4", host.message[0..host.message_len]);
    const third_ptr = [_]*anyopaque{&third};
    fns.destroy.?(null, &ctx, &third_ptr, 1);

    // destroy frees what the states own (the testing allocator checks).
    fns.destroy.?(null, &ctx, &finals, 2);
    try testing.expect(states[0].last == null);
}
