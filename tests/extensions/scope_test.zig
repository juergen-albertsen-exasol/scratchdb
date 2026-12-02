//! extensions spec, "Scope and repeated loads": what `LOAD` registers
//! belongs to the database, through the library API (`Database`,
//! `Session`). Run by `zig build unit`; the test extensions' directory comes
//! from the build.
const std = @import("std");
const scratchdb = @import("scratchdb");
const extension_dir: []const u8 = @import("scope_options").extension_dir;
const testing = std.testing;

fn loadHello(s: *scratchdb.Session) !void {
    const sql = try std.fmt.allocPrint(testing.allocator, "LOAD '{s}/hello.sdbx'", .{extension_dir});
    defer testing.allocator.free(sql);
    var outcome = try s.execute(sql);
    defer outcome.deinit();
    switch (outcome) {
        .failure => |*f| {
            std.debug.print("{f}\n", .{f});
            return error.TestUnexpectedResult;
        },
        .result => |r| {
            try testing.expectEqual(0, r.columns.len);
            try testing.expectEqual(0, r.row_count);
        },
    }
}

test "Every session of the database sees the function" {
    var db = scratchdb.Database.init(testing.allocator, testing.io);
    defer db.deinit();
    var first = db.session();
    var second = db.session();
    try loadHello(&first);
    var outcome = try second.execute("SELECT hello('x') AS g");
    defer outcome.deinit();
    const r = &outcome.result;
    try testing.expectEqualStrings("g", r.columns[0].name);
    var rows = r.rows();
    try testing.expect(rows.next());
    try testing.expectEqualStrings("Hello, x!", rows.value(0).varchar);
    try testing.expect(!rows.next());
}

test "Another database does not see the function" {
    var loaded = scratchdb.Database.init(testing.allocator, testing.io);
    defer loaded.deinit();
    var other = scratchdb.Database.init(testing.allocator, testing.io);
    defer other.deinit();
    var s = loaded.session();
    try loadHello(&s);
    var t = other.session();
    var outcome = try t.execute("SELECT hello('x')");
    defer outcome.deinit();
    try testing.expectEqual(scratchdb.types.Category.binding, outcome.failure.category);
    // The other database can load it too, with its own registry.
    try loadHello(&t);
    var again = try t.execute("SELECT hello('y') AS g");
    defer again.deinit();
    var rows = again.result.rows();
    try testing.expect(rows.next());
    try testing.expectEqualStrings("Hello, y!", rows.value(0).varchar);
}
