//! The `scratchdb-extension` package (design D1 of zig-extension-loading):
//! the C boundary between scratchdb and dynamically loaded extensions
//! (`abi`), and the Zig wrapper extension authors write against. The host
//! uses `abi`; an extension imports this module and calls `declare`.
//! Imports: `std` only (and its build options: the build id).

pub const abi = @import("extension/abi.zig");
const wrapper = @import("extension/wrapper.zig");

/// The build id of the scratchdb build this module belongs to; an extension
/// built with it loads only into that build.
pub const build_id: []const u8 = @import("extension_options").build_id;

pub const Error = wrapper.Error;
pub const Type = wrapper.Type;
pub const Loader = wrapper.Loader;
pub const Call = wrapper.Call;
pub const Column = wrapper.Column;
pub const Strings = wrapper.Strings;
pub const Builder = wrapper.Builder;
pub const AggregateFns = wrapper.AggregateFns;

/// Exports the extension's build id and entry point, which runs `init`.
/// Call it once in the extension's root file: `comptime { declare(init); }`.
pub fn declare(comptime init: fn (*Loader) Error!void) void {
    wrapper.declare(build_id, init);
}

test {
    _ = abi;
    _ = wrapper;
}
