//! Loading extensions with `LOAD '<path>'` (design D3 of
//! zig-extension-loading): the file is opened with `dlopen`, its build id
//! checked against ours before any of its code runs, then its init function
//! registers functions through the host table. Registrations are validated
//! as they arrive and committed only when the whole init succeeded, so a
//! failed `LOAD` leaves the database as it was.
//!
//! Each `Database` has its own `Extensions`: its own `dlopen` reference per
//! library and its own registry. There is no unloading; `deinit` closes the
//! libraries when the database closes.
const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const types = @import("../types.zig");
const fs = @import("../fs.zig");
const functions = @import("../plan/functions.zig");
const abi = functions.abi;
const Diagnostic = types.Diagnostic;
const Category = types.Category;

pub const Error = error{ Sql, OutOfMemory };

/// Extensions are loaded with the system's `dlopen`, which needs libc
/// (glibc and macOS builds; not the static musl build).
pub const can_load = builtin.link_libc;

/// The build id extensions must have.
pub const build_id: []const u8 = build_options.build_id;

pub const Extensions = struct {
    registry: functions.Registry = .{},
    /// `dlopen` handles of the loaded libraries, closed by `deinit`.
    handles: std.ArrayList(*anyopaque) = .empty,

    pub fn deinit(e: *Extensions, gpa: std.mem.Allocator) void {
        e.registry.deinit(gpa);
        if (can_load) {
            for (e.handles.items) |h| _ = std.c.dlclose(h);
        }
        e.handles.deinit(gpa);
    }

    /// Runs `LOAD '<path>'`. `gpa` is the database's allocator; messages go
    /// into the diagnostic's arena.
    pub fn load(e: *Extensions, gpa: std.mem.Allocator, io: std.Io, path: []const u8, d: *Diagnostic) Error!void {
        if (!can_load) return d.fail(.execution, "this scratchdb build cannot load extensions", .{});
        // A missing file is reported like a missing Parquet file.
        var file = try fs.File.open(io, path, d);
        file.close();
        // dlopen searches the library path, not the working directory, for
        // a name without a slash: pass it the absolute path.
        const absolute = std.Io.Dir.cwd().realPathFileAlloc(io, path, d.arena) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return d.fail(.io, "could not read \"{s}\": {s}", .{ path, @errorName(err) }),
        };

        var mode: std.c.RTLD = .{ .NOW = true };
        if (@hasField(std.c.RTLD, "LOCAL")) mode.LOCAL = true;
        const handle = std.c.dlopen(absolute, mode) orelse {
            const reason: []const u8 = if (std.c.dlerror()) |m| std.mem.span(m) else "unknown reason";
            return d.fail(.io, "cannot load \"{s}\": {s}", .{ path, reason });
        };
        var keep = false;
        defer if (!keep) {
            _ = std.c.dlclose(handle);
        };
        // The linker returns the same handle for the same file under any
        // spelling of its path: loading it again changes nothing.
        for (e.handles.items) |h| {
            if (h == handle) return;
        }

        const id_symbol = std.c.dlsym(handle, abi.build_id_symbol) orelse
            return notExtension(d, path, abi.build_id_symbol);
        const theirs = readBuildId(@ptrCast(id_symbol));
        if (!std.mem.eql(u8, theirs orelse "", build_id)) {
            return d.failHint(.io, "cannot load \"{s}\": it was built for scratchdb {s}, this is scratchdb {s}", .{ path, theirs orelse "(an unreadable build id)", build_id }, "rebuild the extension with this scratchdb build", .{});
        }
        const init_symbol = std.c.dlsym(handle, abi.init_symbol) orelse
            return notExtension(d, path, abi.init_symbol);
        const init: abi.InitFn = @ptrCast(@alignCast(init_symbol));

        var state: InitState = .{ .gpa = gpa, .arena = d.arena, .path = path, .registry = &e.registry };
        defer state.deinit();
        var ctx: abi.Context = .{ .api = &init_api, .host = &state };
        const status = init(&ctx);
        if (state.out_of_memory) return error.OutOfMemory;
        if (state.rejection) |r| return d.fail(r.category, "cannot load \"{s}\": {s}", .{ path, r.message });
        if (status != .ok) {
            return d.fail(.execution, "cannot load \"{s}\": {s}", .{ path, state.message orelse "its initialization failed without a message" });
        }

        // Commit: nothing can fail after the capacity is there.
        try e.registry.functions.ensureUnusedCapacity(gpa, state.pending.items.len);
        try e.handles.ensureUnusedCapacity(gpa, 1);
        e.registry.functions.appendSliceAssumeCapacity(state.pending.items);
        state.pending.clearRetainingCapacity();
        e.handles.appendAssumeCapacity(handle);
        keep = true;
    }
};

fn notExtension(d: *Diagnostic, path: []const u8, symbol: []const u8) Error {
    return d.fail(.io, "\"{s}\" is not a scratchdb extension: it has no {s}", .{ path, symbol });
}

/// The NUL-terminated build id at `p`, read up to `max_build_id_len` bytes;
/// null if it is longer or not printable.
fn readBuildId(p: [*]const u8) ?[]const u8 {
    var len: usize = 0;
    while (len <= abi.max_build_id_len) : (len += 1) {
        if (p[len] == 0) return p[0..len];
        if (!std.ascii.isPrint(p[len])) return null;
    }
    return null;
}

/// The host's state while an extension's init runs (`Context.host`).
const InitState = struct {
    gpa: std.mem.Allocator,
    /// For messages (the statement's arena).
    arena: std.mem.Allocator,
    path: []const u8,
    registry: *const functions.Registry,
    pending: std.ArrayList(*functions.ExternalFunction) = .empty,
    /// The first rejected registration.
    rejection: ?struct { category: Category, message: []const u8 } = null,
    message: ?[]const u8 = null,
    out_of_memory: bool = false,

    fn deinit(s: *InitState) void {
        for (s.pending.items) |f| functions.destroy(s.gpa, f);
        s.pending.deinit(s.gpa);
    }

    fn reject(s: *InitState, category: Category, comptime fmt: []const u8, args: anytype) abi.Status {
        if (s.rejection == null) {
            const message = std.fmt.allocPrint(s.arena, fmt, args) catch {
                s.out_of_memory = true;
                return .failed;
            };
            s.rejection = .{ .category = category, .message = message };
        }
        return .failed;
    }

    fn registerScalar(s: *InitState, name: []const u8, arg_formats: []const [*:0]const u8, result_format: []const u8, f: abi.ScalarFn, data: ?*anyopaque) abi.Status {
        return s.register(name, arg_formats, result_format, .{ .scalar = f }, data);
    }

    /// An aggregate (design D6 of zig-aggregation): validated like a
    /// scalar, plus its callbacks, state layout and flags.
    fn registerAggregate(s: *InitState, name: []const u8, arg_formats: []const [*:0]const u8, result_format: []const u8, fns: *const abi.AggregateFns, data: ?*anyopaque) abi.Status {
        // `update`, `finalize` and `combine` are non-optional pointers in
        // Zig, but a C extension can pass NULL: check the raw words.
        const raw: *const [@sizeOf(abi.AggregateFns)]u8 = @ptrCast(fns);
        for ([_][]const u8{ "update", "finalize", "combine" }) |field| {
            const offset: usize = if (std.mem.eql(u8, field, "update"))
                @offsetOf(abi.AggregateFns, "update")
            else if (std.mem.eql(u8, field, "finalize"))
                @offsetOf(abi.AggregateFns, "finalize")
            else
                @offsetOf(abi.AggregateFns, "combine");
            const word = std.mem.readInt(usize, raw[offset..][0..@sizeOf(usize)], builtin.cpu.arch.endian());
            if (word == 0) return s.reject(.binding, "aggregate {s} has no {s} callback", .{ name, field });
        }
        if (fns.state_align == 0 or !std.math.isPowerOfTwo(fns.state_align) or fns.state_align > abi.max_state_align) {
            return s.reject(.binding, "aggregate {s} has state alignment {d}; it must be a power of two up to {d}", .{ name, fns.state_align, abi.max_state_align });
        }
        if (fns.state_size > abi.max_state_size) {
            return s.reject(.binding, "aggregate {s} has a state of {d} bytes; at most {d} are supported", .{ name, fns.state_size, abi.max_state_size });
        }
        if (fns.flags & ~abi.aggregate_known_flags != 0) {
            return s.reject(.binding, "aggregate {s} has unknown flags 0x{x}", .{ name, fns.flags & ~abi.aggregate_known_flags });
        }
        return s.register(name, arg_formats, result_format, .{ .aggregate = fns.* }, data);
    }

    fn register(s: *InitState, name: []const u8, arg_formats: []const [*:0]const u8, result_format: []const u8, kind: functions.ExternalFunction.Kind, data: ?*anyopaque) abi.Status {
        if (!validName(name)) return s.reject(.binding, "invalid function name \"{s}\"", .{name});
        for (arg_formats) |fmt| {
            const arg = std.mem.span(fmt);
            if (!std.mem.eql(u8, arg, abi.format_varchar)) return s.unsupported(name, arg);
        }
        if (!std.mem.eql(u8, result_format, abi.format_varchar)) return s.unsupported(name, result_format);
        if (functions.isBuiltin(name)) return s.reject(.binding, "function \"{s}\" already exists (built in)", .{name});
        if (s.registry.lookup(name)) |other| return s.reject(.binding, "function \"{s}\" already exists (from \"{s}\")", .{ name, other.path });
        for (s.pending.items) |p| {
            if (std.ascii.eqlIgnoreCase(p.name, name)) return s.reject(.binding, "it registers function \"{s}\" twice", .{name});
        }
        var args: [max_args]types.SqlType = undefined;
        @memset(args[0..arg_formats.len], .varchar);
        s.pending.ensureUnusedCapacity(s.gpa, 1) catch return s.oom();
        const created = functions.create(s.gpa, .{
            .name = name,
            .args = args[0..arg_formats.len],
            .result = .varchar,
            .kind = kind,
            .data = data,
            .path = s.path,
        }) catch return s.oom();
        s.pending.appendAssumeCapacity(created);
        return .ok;
    }

    fn unsupported(s: *InitState, name: []const u8, format: []const u8) abi.Status {
        return s.reject(.type, "function {s} uses the type with Arrow format \"{s}\"; this version supports only VARCHAR (\"{s}\")", .{ name, format, abi.format_varchar });
    }

    fn oom(s: *InitState) abi.Status {
        s.out_of_memory = true;
        return .failed;
    }
};

/// Most arguments an extension function may take.
const max_args = 64;
/// Longest function name.
const max_name = 255;

fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name) return false;
    if (!std.ascii.isAlphabetic(name[0]) and name[0] != '_') return false;
    for (name) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    }
    return true;
}

const init_api: abi.HostApi = .{
    .register_scalar = initRegister,
    .register_aggregate = initRegisterAggregate,
    .alloc = initAlloc,
    .free = initFree,
    .set_error = initSetError,
};

fn initState(ctx: *abi.Context) *InitState {
    return @ptrCast(@alignCast(ctx.host));
}

fn initRegister(ctx: *abi.Context, name: [*:0]const u8, arg_formats: [*]const [*:0]const u8, arg_count: u32, result_format: [*:0]const u8, f: abi.ScalarFn, data: ?*anyopaque) callconv(.c) abi.Status {
    const s = initState(ctx);
    const n = std.mem.span(name);
    if (arg_count > max_args) return s.reject(.binding, "function {s} has {d} arguments; at most {d} are supported", .{ n, arg_count, max_args });
    return s.registerScalar(n, arg_formats[0..arg_count], std.mem.span(result_format), f, data);
}

fn initRegisterAggregate(ctx: *abi.Context, name: [*:0]const u8, arg_formats: [*]const [*:0]const u8, arg_count: u32, result_format: [*:0]const u8, fns: *const abi.AggregateFns, data: ?*anyopaque) callconv(.c) abi.Status {
    const s = initState(ctx);
    const n = std.mem.span(name);
    if (arg_count > max_args) return s.reject(.binding, "function {s} has {d} arguments; at most {d} are supported", .{ n, arg_count, max_args });
    return s.registerAggregate(n, arg_formats[0..arg_count], std.mem.span(result_format), fns, data);
}

fn alignmentOf(alignment: u32) ?std.mem.Alignment {
    if (alignment == 0 or !std.math.isPowerOfTwo(alignment)) return null;
    return .fromByteUnits(alignment);
}

fn initAlloc(ctx: *abi.Context, len: usize, alignment: u32) callconv(.c) ?[*]u8 {
    const al = alignmentOf(alignment) orelse return null;
    return initState(ctx).gpa.rawAlloc(len, al, @returnAddress());
}

fn initFree(ctx: *abi.Context, ptr: [*]u8, len: usize, alignment: u32) callconv(.c) void {
    const al = alignmentOf(alignment) orelse return;
    initState(ctx).gpa.rawFree(ptr[0..len], al, @returnAddress());
}

fn initSetError(ctx: *abi.Context, msg: [*]const u8, len: usize) callconv(.c) void {
    const s = initState(ctx);
    s.message = s.arena.dupe(u8, msg[0..@min(len, 4096)]) catch blk: {
        s.out_of_memory = true;
        break :blk null;
    };
}

// Tests (loading real libraries is tested by tests/slt/extensions/ and
// tests/extensions/scope_test.zig).

const testing = std.testing;

test "function names" {
    try testing.expect(validName("hello"));
    try testing.expect(validName("_x9"));
    try testing.expect(!validName(""));
    try testing.expect(!validName("9x"));
    try testing.expect(!validName("a-b"));
    try testing.expect(!validName("a b"));
}

test "build ids are read up to the NUL, at most 64 bytes" {
    try testing.expectEqualStrings("0.0.0-dev-abc", readBuildId("0.0.0-dev-abc").?);
    var too_long: [abi.max_build_id_len + 2]u8 = @splat('x');
    too_long[too_long.len - 1] = 0;
    try testing.expect(readBuildId(&too_long) == null);
    try testing.expect(readBuildId("a\x01b") == null);
}

fn dummy(_: ?*anyopaque, _: *abi.Context, _: [*]const abi.ArrowArray, _: u32, _: i64, _: *abi.ArrowArray) callconv(.c) abi.Status {
    return .failed;
}

test "registrations are validated as they arrive; the first rejection wins" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var registry: functions.Registry = .{};
    defer registry.deinit(testing.allocator);
    try registry.append(testing.allocator, try functions.create(testing.allocator, .{ .name = "hello", .args = &.{.varchar}, .result = .varchar, .kind = .{ .scalar = dummy }, .data = null, .path = "a/hello.sdbx" }));
    var s: InitState = .{ .gpa = testing.allocator, .arena = arena_state.allocator(), .path = "b.sdbx", .registry = &registry };
    defer s.deinit();
    const vu: []const [*:0]const u8 = &.{"vu"};
    try testing.expectEqual(abi.Status.ok, s.registerScalar("bye", vu, "vu", dummy, null));
    try testing.expectEqual(abi.Status.failed, s.registerScalar("HELLO", vu, "vu", dummy, null));
    try testing.expectEqual(abi.Status.failed, s.registerScalar("Upper", vu, "vu", dummy, null));
    try testing.expectEqual(abi.Status.failed, s.registerScalar("BYE", vu, "vu", dummy, null));
    try testing.expectEqual(abi.Status.failed, s.registerScalar("n", &.{"l"}, "vu", dummy, null));
    try testing.expectEqual(abi.Status.failed, s.registerScalar("1n", vu, "vu", dummy, null));
    try testing.expectEqual(1, s.pending.items.len);
    try testing.expectEqual(Category.binding, s.rejection.?.category);
    try testing.expectEqualStrings("function \"HELLO\" already exists (from \"a/hello.sdbx\")", s.rejection.?.message);

    var t: InitState = .{ .gpa = testing.allocator, .arena = arena_state.allocator(), .path = "c.sdbx", .registry = &registry };
    defer t.deinit();
    try testing.expectEqual(abi.Status.failed, t.registerScalar("Upper", vu, "vu", dummy, null));
    try testing.expectEqualStrings("function \"Upper\" already exists (built in)", t.rejection.?.message);
    var u: InitState = .{ .gpa = testing.allocator, .arena = arena_state.allocator(), .path = "c.sdbx", .registry = &registry };
    defer u.deinit();
    try testing.expectEqual(abi.Status.failed, u.registerScalar("n", vu, "l", dummy, null));
    try testing.expectEqual(Category.type, u.rejection.?.category);
}

fn dummyUpdate(_: ?*anyopaque, _: *abi.Context, _: [*]const abi.ArrowArray, _: u32, _: i64, _: [*]const *anyopaque) callconv(.c) abi.Status {
    return .failed;
}

fn dummyFinalize(_: ?*anyopaque, _: *abi.Context, _: [*]const *anyopaque, _: i64, _: *abi.ArrowArray) callconv(.c) abi.Status {
    return .failed;
}

fn dummyCombine(_: ?*anyopaque, _: *abi.Context, _: [*]const *const anyopaque, _: [*]const *anyopaque, _: u64) callconv(.c) abi.Status {
    return .failed;
}

test "aggregate registrations: callbacks, state layout, flags, names" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var registry: functions.Registry = .{};
    defer registry.deinit(testing.allocator);
    try registry.append(testing.allocator, try functions.create(testing.allocator, .{ .name = "hello", .args = &.{.varchar}, .result = .varchar, .kind = .{ .scalar = dummy }, .data = null, .path = "a/hello.sdbx" }));
    const vu: []const [*:0]const u8 = &.{"vu"};
    const good: abi.AggregateFns = .{ .state_size = 16, .state_align = 8, .flags = abi.aggregate_receive_nulls, .init = null, .update = dummyUpdate, .finalize = dummyFinalize, .combine = dummyCombine, .destroy = null };

    const Case = struct { name: []const u8 = "agg", fns: abi.AggregateFns = good, args: []const [*:0]const u8 = &.{"vu"}, result: []const u8 = "vu", category: Category = .binding, message: []const u8 };
    var no_update: abi.AggregateFns = good;
    @memset(std.mem.asBytes(&no_update)[@offsetOf(abi.AggregateFns, "update")..][0..@sizeOf(usize)], 0);
    var no_finalize: abi.AggregateFns = good;
    @memset(std.mem.asBytes(&no_finalize)[@offsetOf(abi.AggregateFns, "finalize")..][0..@sizeOf(usize)], 0);
    var no_combine: abi.AggregateFns = good;
    @memset(std.mem.asBytes(&no_combine)[@offsetOf(abi.AggregateFns, "combine")..][0..@sizeOf(usize)], 0);
    var align3 = good;
    align3.state_align = 3;
    var align0 = good;
    align0.state_align = 0;
    var align32 = good;
    align32.state_align = 32;
    var huge = good;
    huge.state_size = abi.max_state_size + 1;
    var flags = good;
    flags.flags = 6;
    const cases = [_]Case{
        .{ .fns = no_update, .message = "aggregate agg has no update callback" },
        .{ .fns = no_finalize, .message = "aggregate agg has no finalize callback" },
        .{ .fns = no_combine, .message = "aggregate agg has no combine callback" },
        .{ .fns = align3, .message = "aggregate agg has state alignment 3; it must be a power of two up to 16" },
        .{ .fns = align0, .message = "aggregate agg has state alignment 0; it must be a power of two up to 16" },
        .{ .fns = align32, .message = "aggregate agg has state alignment 32; it must be a power of two up to 16" },
        .{ .fns = huge, .message = "aggregate agg has a state of 1048577 bytes; at most 1048576 are supported" },
        .{ .fns = flags, .message = "aggregate agg has unknown flags 0x6" },
        .{ .name = "Sum", .message = "function \"Sum\" already exists (built in)" },
        .{ .name = "HELLO", .message = "function \"HELLO\" already exists (from \"a/hello.sdbx\")" },
        .{ .name = "a b", .message = "invalid function name \"a b\"" },
        .{ .args = &.{"l"}, .category = .type, .message = "function agg uses the type with Arrow format \"l\"; this version supports only VARCHAR (\"vu\")" },
        .{ .result = "l", .category = .type, .message = "function agg uses the type with Arrow format \"l\"; this version supports only VARCHAR (\"vu\")" },
    };
    for (cases) |c| {
        var s: InitState = .{ .gpa = testing.allocator, .arena = arena_state.allocator(), .path = "b.sdbx", .registry = &registry };
        defer s.deinit();
        try testing.expectEqual(abi.Status.failed, s.registerAggregate(c.name, c.args, c.result, &c.fns, null));
        try testing.expectEqual(0, s.pending.items.len);
        try testing.expectEqual(c.category, s.rejection.?.category);
        try testing.expectEqualStrings(c.message, s.rejection.?.message);
    }
    // A valid aggregate is registered with a copy of its callbacks, and its
    // name then conflicts with scalars of the same extension.
    var s: InitState = .{ .gpa = testing.allocator, .arena = arena_state.allocator(), .path = "b.sdbx", .registry = &registry };
    defer s.deinit();
    var fns = good;
    try testing.expectEqual(abi.Status.ok, s.registerAggregate("agg", vu, "vu", &fns, null));
    fns.state_size = 99;
    try testing.expectEqual(16, s.pending.items[0].kind.aggregate.state_size);
    try testing.expectEqual(abi.aggregate_receive_nulls, s.pending.items[0].kind.aggregate.flags);
    try testing.expectEqual(abi.Status.failed, s.registerScalar("AGG", vu, "vu", dummy, null));
    try testing.expectEqualStrings("it registers function \"AGG\" twice", s.rejection.?.message);
}

test "an aggregate without combine: LOAD fails and registers nothing" {
    // Scenario "An aggregate without combine": the scalar registered
    // before it does not remain.
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var registry: functions.Registry = .{};
    defer registry.deinit(testing.allocator);
    var fns: abi.AggregateFns = .{ .state_size = 8, .state_align = 8, .flags = 0, .init = null, .update = dummyUpdate, .finalize = dummyFinalize, .combine = dummyCombine, .destroy = null };
    @memset(std.mem.asBytes(&fns)[@offsetOf(abi.AggregateFns, "combine")..][0..@sizeOf(usize)], 0);
    const Init = struct {
        var fns_ptr: *const abi.AggregateFns = undefined;
        fn init(ctx: *abi.Context) callconv(.c) abi.Status {
            const vu = [_][*:0]const u8{"vu"};
            if (ctx.api.register_scalar(ctx, "nc_hello", &vu, 1, "vu", dummy, null) != .ok) return .failed;
            return ctx.api.register_aggregate(ctx, "nc_agg", &vu, 1, "vu", fns_ptr, null);
        }
    };
    Init.fns_ptr = &fns;
    var state: InitState = .{ .gpa = testing.allocator, .arena = arena_state.allocator(), .path = "nc.sdbx", .registry = &registry };
    defer state.deinit();
    var ctx: abi.Context = .{ .api = &init_api, .host = &state };
    try testing.expectEqual(abi.Status.failed, Init.init(&ctx));
    try testing.expectEqual(Category.binding, state.rejection.?.category);
    try testing.expectEqualStrings("aggregate nc_agg has no combine callback", state.rejection.?.message);
    // `load` returns at the rejection, before its commit: only the scalar
    // is pending, and it is freed with the state.
    try testing.expectEqual(1, state.pending.items.len);
    try testing.expect(registry.lookup("nc_hello") == null);
}
