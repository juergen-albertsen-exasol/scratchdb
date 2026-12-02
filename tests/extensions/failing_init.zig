//! Test extension `failing_init.sdbx`: its initialization fails with the
//! message `refused on purpose`.
const ext = @import("scratchdb-extension");

comptime {
    ext.declare(init);
}

fn init(loader: *ext.Loader) ext.Error!void {
    return loader.fail("refused on purpose", .{});
}
