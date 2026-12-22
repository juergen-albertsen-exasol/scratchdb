//! Error categories and the diagnostic that travels next to `error.Sql`
//! (design D2). Every layer fills a `Diagnostic` and returns `error.Sql`;
//! interfaces render it as `Error [<category>]: <message>` plus the hint.
const std = @import("std");

pub const Category = enum {
    syntax,
    binding,
    type,
    execution,
    io,
    constraint,
    /// A concurrent transaction's change: retrying may succeed (design D11
    /// of transactions).
    conflict,
    /// A privilege, ownership or the admin attribute the session's user
    /// lacks (design D9 of privileges-and-roles).
    permission,
    /// A statement stopped while it ran: its timeout, `KILL`, its client
    /// (design D3 of statement-cancellation).
    cancelled,
    resources,
    internal,
};

pub const Diagnostic = struct {
    category: Category = .internal,
    message: []const u8 = "",
    hint: ?[]const u8 = null,
    /// Owns `message` and `hint` when they are allocated.
    arena: std.mem.Allocator,

    /// Sets category and message (formatted into the arena) and clears the
    /// hint. Returns `error.Sql` so callers can `return d.fail(...)`.
    pub fn fail(d: *Diagnostic, category: Category, comptime fmt: []const u8, args: anytype) error{ Sql, OutOfMemory } {
        d.category = category;
        d.message = try std.fmt.allocPrint(d.arena, fmt, args);
        d.hint = null;
        return error.Sql;
    }

    /// Like `fail`, with a hint.
    pub fn failHint(d: *Diagnostic, category: Category, comptime fmt: []const u8, args: anytype, comptime hint_fmt: []const u8, hint_args: anytype) error{ Sql, OutOfMemory } {
        if (d.fail(category, fmt, args) == error.OutOfMemory) return error.OutOfMemory;
        d.hint = try std.fmt.allocPrint(d.arena, hint_fmt, hint_args);
        return error.Sql;
    }

    /// Puts a formatted prefix before the message, keeping category and
    /// hint (design D4 of schemas-and-views: errors inside a view name it).
    pub fn prefix(d: *Diagnostic, comptime fmt: []const u8, args: anytype) error{OutOfMemory}!void {
        d.message = try std.fmt.allocPrint(d.arena, fmt ++ "{s}", args ++ .{d.message});
    }
};

test "fail sets category, message and hint" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var d: Diagnostic = .{ .arena = arena_state.allocator() };
    try std.testing.expectEqual(error.Sql, d.failHint(.execution, "division by zero in {s}", .{"x / 0"}, "use {s}", .{"NULLIF"}));
    try std.testing.expectEqual(Category.execution, d.category);
    try std.testing.expectEqualStrings("division by zero in x / 0", d.message);
    try std.testing.expectEqualStrings("use NULLIF", d.hint.?);
    try std.testing.expectEqual(error.Sql, d.fail(.binding, "column \"{s}\" does not exist", .{"foo"}));
    try std.testing.expect(d.hint == null);
    try std.testing.expectEqual(error.Sql, d.failHint(.binding, "table \"t\" does not exist", .{}, "a hint", .{}));
    try d.prefix("view \"{s}\": ", .{"v"});
    try std.testing.expectEqualStrings("view \"v\": table \"t\" does not exist", d.message);
    try std.testing.expectEqualStrings("a hint", d.hint.?);
    try std.testing.expectEqual(Category.binding, d.category);
}
