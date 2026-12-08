//! Functions registered by loaded extensions (design D1 of
//! zig-extension-loading), and the names built-in functions take, which no
//! extension may register. The registry belongs to a `Database`; the binder
//! looks names up in it after the built-in functions.
const std = @import("std");
const types = @import("../types.zig");
pub const abi = @import("scratchdb-extension").abi;
const SqlType = types.SqlType;

/// Built-in scalar functions (the binder's table must match).
pub const scalar_names = [_][]const u8{
    "upper",                 "lower",            "length",              "coalesce",          "nullif",                       "typeof",                     "date_part",
    "date_trunc",            "make_date",        "make_time",           "make_timestamp",    "timezone",                     "make_timestamptz",           "now",
    "current_setting",       "octet_length",     "char_length",         "character_length",  "substring",                    "substr",                     "left",
    "right",                 "overlay",          "split_part",          "strpos",            "position",                     "starts_with",                "ends_with",
    "contains",              "btrim",            "trim",                "ltrim",             "rtrim",                        "lpad",                       "rpad",
    "repeat",                "concat",           "concat_ws",           "replace",           "translate",                    "reverse",                    "initcap",
    "ascii",                 "chr",              "abs",                 "sign",              "round",                        "trunc",                      "ceil",
    "ceiling",               "floor",            "sqrt",                "cbrt",              "power",                        "pow",                        "exp",
    "ln",                    "log",              "log10",               "log2",              "pi",                           "degrees",                    "radians",
    "sin",                   "cos",              "tan",                 "cot",               "asin",                         "acos",                       "atan",
    "atan2",                 "mod",              "greatest",            "least",             "date_diff",                    "datediff",                   "age",
    "date_add",              "last_day",         "dayname",             "monthname",         "epoch",                        "to_timestamp",               "make_interval",
    "regexp_like",           "regexp_replace",   "regexp_count",        "regexp_substr",     "regexp_extract",               "list_value",                 "make_array",
    "list_extract",          "list_slice",       "len",                 "cardinality",       "array_length",                 "list_concat",                "list_cat",
    "array_cat",             "array_concat",     "list_append",         "array_append",      "array_push_back",              "list_prepend",               "array_prepend",
    "array_push_front",      "list_contains",    "array_contains",      "list_has",          "list_position",                "array_position",             "list_indexof",
    "list_has_any",          "array_has_any",    "list_has_all",        "array_has_all",     "list_distinct",                "array_distinct",             "list_unique",
    "array_unique",          "list_sort",        "array_sort",          "list_reverse_sort", "array_reverse_sort",           "list_reverse",               "array_reverse",
    "flatten",               "array_to_string",  "list_to_string",      "string_to_array",   "string_split",                 "str_split",                  "list_sum",
    "list_min",              "list_max",         "list_avg",            "list_count",        "struct_pack",                  "row",                        "struct_extract",
    "map",                   "map_from_entries", "map_extract_value",   "map_contains",      "map_keys",                     "map_values",                 "map_entries",
    "array_value",           "array_distance",   "array_inner_product", "array_dot_product", "array_negative_inner_product", "array_negative_dot_product", "array_cosine_similarity",
    "array_cosine_distance", "version",
};
/// Built-in aggregate functions.
pub const aggregate_names = [_][]const u8{ "count", "sum", "avg", "min", "max", "grouping", "stddev_samp", "stddev", "stddev_pop", "var_samp", "variance", "var_pop", "bool_and", "bool_or", "string_agg", "percentile_cont", "percentile_disc", "median", "array_agg", "list" };
/// Names of functions later steps add, reported as not supported yet and
/// reserved now.
pub const later_names = [_][]const u8{};
/// Built-in table functions (`FROM`; `unnest` also in a select list).
pub const table_names = [_][]const u8{ "unnest", "generate_series", "range" };
/// Built-in window functions (only with `OVER`).
pub const window_names = [_][]const u8{ "row_number", "rank", "dense_rank", "lag", "lead", "first_value", "last_value", "nth_value", "ntile", "percent_rank", "cume_dist" };
/// Every name of a built-in function, compared case-insensitively.
pub const builtin_names = scalar_names ++ aggregate_names ++ later_names ++ table_names ++ window_names;

pub fn isBuiltin(name: []const u8) bool {
    for (builtin_names) |n| {
        if (std.ascii.eqlIgnoreCase(n, name)) return true;
    }
    return false;
}

/// A function of a loaded extension.
pub const ExternalFunction = struct {
    /// As registered.
    name: []const u8,
    args: []const SqlType,
    result: SqlType,
    kind: Kind,
    data: ?*anyopaque,
    /// The extension's path as written in `LOAD`, for messages.
    path: []const u8,

    pub const Kind = union(enum) {
        scalar: abi.ScalarFn,
        /// A copy of the registered callbacks.
        aggregate: abi.AggregateFns,
    };
};

/// Append-only: functions are never removed (there is no `UNLOAD`), so
/// pointers to them stay valid while the database is open.
pub const Registry = struct {
    functions: std.ArrayList(*ExternalFunction) = .empty,

    /// Frees the functions and their strings.
    pub fn deinit(r: *Registry, gpa: std.mem.Allocator) void {
        for (r.functions.items) |f| destroy(gpa, f);
        r.functions.deinit(gpa);
    }

    /// The function named `name`, compared case-insensitively.
    pub fn lookup(r: *const Registry, name: []const u8) ?*const ExternalFunction {
        for (r.functions.items) |f| {
            if (std.ascii.eqlIgnoreCase(f.name, name)) return f;
        }
        return null;
    }

    /// Takes ownership of `f` (allocated with `create`).
    pub fn append(r: *Registry, gpa: std.mem.Allocator, f: *ExternalFunction) error{OutOfMemory}!void {
        try r.functions.append(gpa, f);
    }
};

/// A function with copies of `name`, `args` and `path`, for `Registry.append`.
pub fn create(gpa: std.mem.Allocator, proto: ExternalFunction) error{OutOfMemory}!*ExternalFunction {
    const f = try gpa.create(ExternalFunction);
    errdefer gpa.destroy(f);
    const name = try gpa.dupe(u8, proto.name);
    errdefer gpa.free(name);
    const args = try gpa.dupe(SqlType, proto.args);
    errdefer gpa.free(args);
    const path = try gpa.dupe(u8, proto.path);
    f.* = proto;
    f.name = name;
    f.args = args;
    f.path = path;
    return f;
}

pub fn destroy(gpa: std.mem.Allocator, f: *ExternalFunction) void {
    gpa.free(f.name);
    gpa.free(f.args);
    gpa.free(f.path);
    gpa.destroy(f);
}

// Tests

const testing = std.testing;

fn noop(_: ?*anyopaque, _: *abi.Context, _: [*]const abi.ArrowArray, _: u32, _: i64, _: *abi.ArrowArray) callconv(.c) abi.Status {
    return .failed;
}

test "registry: append and case-insensitive lookup" {
    var r: Registry = .{};
    defer r.deinit(testing.allocator);
    try testing.expect(r.lookup("hello") == null);
    try r.append(testing.allocator, try create(testing.allocator, .{
        .name = "Hello",
        .args = &.{.varchar},
        .result = .varchar,
        .kind = .{ .scalar = noop },
        .data = null,
        .path = "x/hello.sdbx",
    }));
    const f = r.lookup("HELLO").?;
    try testing.expectEqualStrings("Hello", f.name);
    try testing.expectEqualStrings("x/hello.sdbx", f.path);
    try testing.expect(r.lookup("hell") == null);
}

test "built-in names" {
    try testing.expect(isBuiltin("UPPER"));
    try testing.expect(isBuiltin("typeof"));
    try testing.expect(isBuiltin("count"));
    try testing.expect(isBuiltin("Row_Number"));
    try testing.expect(isBuiltin("lead"));
    try testing.expect(isBuiltin("ntile"));
    try testing.expect(!isBuiltin("hello"));
}
