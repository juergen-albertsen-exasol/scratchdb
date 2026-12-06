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
    var db = scratchdb.Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    var first = db.session();
    defer first.deinit();
    var second = db.session();
    defer second.deinit();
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
    var loaded = scratchdb.Database.init(testing.allocator, testing.io, .{});
    defer loaded.deinit();
    var other = scratchdb.Database.init(testing.allocator, testing.io, .{});
    defer other.deinit();
    var s = loaded.session();
    defer s.deinit();
    try loadHello(&s);
    var t = other.session();
    defer t.deinit();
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

/// Runs `sql` and returns its first value as text (owned by the caller),
/// or the failure's message when `expect_failure`.
fn firstText(s: *scratchdb.Session, sql: []const u8, expect_failure: bool) ![]u8 {
    var outcome = try s.execute(sql);
    defer outcome.deinit();
    switch (outcome) {
        .failure => |*f| {
            if (!expect_failure) {
                std.debug.print("{f}\n", .{f});
                return error.TestUnexpectedResult;
            }
            return testing.allocator.dupe(u8, f.message);
        },
        .result => |r| {
            if (expect_failure) return error.TestUnexpectedResult;
            var rows = r.rows();
            try testing.expect(rows.next());
            return testing.allocator.dupe(u8, rows.value(0).varchar);
        },
    }
}

// extensions spec, "Aggregate functions from extensions": the states'
// memory comes from the database's allocator (here the testing allocator,
// which fails the test on a leak) and is freed after success and after an
// error.
test "Extension aggregates free their states after success and errors" {
    var db = scratchdb.Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    var s = db.session();
    defer s.deinit();
    try loadHello(&s);
    const cases = [_]struct { sql: []const u8, text: []const u8, fails: bool = false }{
        .{ .sql = "SELECT longest(s) FROM 'testdata/many_rows.parquet'", .text = "value 1002 with a long tail" },
        .{ .sql = "SELECT max(l) FROM (SELECT n % 100 AS k, longest(s) AS l FROM 'testdata/many_rows.parquet' GROUP BY k) AS g", .text = "value 1581 with a long tail" },
        .{ .sql = "SELECT longest(DISTINCT x) FROM (VALUES ('a string longer than twelve'), ('b')) AS t(x)", .text = "a string longer than twelve" },
        .{ .sql = "SELECT null_count(s) FROM 'testdata/many_rows.parquet'", .text = "715" },
        .{ .sql = "SELECT longest(x) FROM (VALUES ('a string longer than twelve'), ('')) AS t(x)", .text = "function longest failed: value must not be empty", .fails = true },
        // Fails in the last row group, when every group's state holds a string.
        .{ .sql = "SELECT n % 10 AS k, longest(CASE WHEN n = 4000 THEN CAST(1 / (n - 4000) AS VARCHAR) ELSE s END) FROM 'testdata/many_rows.parquet' GROUP BY k", .text = "division by zero", .fails = true },
    };
    for (cases) |c| {
        const text = try firstText(&s, c.sql, c.fails);
        defer testing.allocator.free(text);
        if (std.mem.indexOf(u8, text, c.text) == null) {
            std.debug.print("{s}: got {s}\n", .{ c.sql, text });
            return error.TestUnexpectedResult;
        }
    }
}
