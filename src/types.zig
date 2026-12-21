//! SQL types and their physical representation, the type registry (names,
//! aliases, types added at runtime), decimal arithmetic (scale rules,
//! rounding, overflow), calendar math and date/time text, intervals, UUIDs, time zones (TZif files,
//! POSIX rules, the zone cache), Unicode case mapping, display width of text, `LIKE` patterns, regular
//! expressions and string functions, value
//! text, CSV fields and JSON strings, the TOML of config files, scalar values and casts, and the
//! error diagnostic every layer fills.
//! Imports: std only.

pub const sql_type = @import("types/sql_type.zig");
pub const registry = @import("types/registry.zig");
pub const decimal = @import("types/decimal.zig");
pub const text = @import("types/text.zig");
pub const cast = @import("types/cast.zig");
pub const value = @import("types/value.zig");
pub const datetime = @import("types/datetime.zig");
pub const interval = @import("types/interval.zig");
pub const uuid = @import("types/uuid.zig");
pub const timezone = @import("types/timezone.zig");
pub const diagnostic = @import("types/diagnostic.zig");
pub const string_view = @import("types/string_view.zig");
pub const utf8 = @import("types/utf8.zig");
pub const case = @import("types/case.zig");
pub const width = @import("types/width.zig");
pub const like = @import("types/like.zig");
pub const regex = @import("types/regex.zig");
pub const strings = @import("types/strings.zig");
pub const text_formats = @import("types/text_formats.zig");
pub const toml = @import("types/toml.zig");

pub const SqlType = sql_type.SqlType;
pub const Decimal = sql_type.Decimal;
pub const AddedType = sql_type.AddedType;
pub const TypeRegistry = registry.Registry;
pub const ListTypes = registry.ListTypes;
pub const Value = value.Value;
pub const Interval = interval.Interval;
pub const Zone = timezone.Zone;
pub const Zones = timezone.Zones;
pub const Diagnostic = diagnostic.Diagnostic;
pub const Category = diagnostic.Category;
pub const StringView = string_view.StringView;

test {
    _ = sql_type;
    _ = toml;
    _ = registry;
    _ = decimal;
    _ = text;
    _ = cast;
    _ = value;
    _ = datetime;
    _ = interval;
    _ = uuid;
    _ = timezone;
    _ = diagnostic;
    _ = string_view;
    _ = utf8;
    _ = case;
    _ = width;
    _ = like;
    _ = regex;
    _ = strings;
    _ = text_formats;
}
