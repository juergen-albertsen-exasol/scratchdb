//! Session layer: `Database`, `Session`, `Result`, error categories and
//! diagnostics, the accounting allocator, the extension loader, session
//! settings (`SET`, `SHOW`, `RESET`), the operating system's time zone.
//! Every
//! interface goes through it.
//! Imports: `types`, `sql`, `plan`, `exec`.

pub const accounting = @import("session/accounting.zig");
pub const extensions = @import("session/extensions.zig");
pub const settings = @import("session/settings.zig");
pub const local_zone = @import("session/local_zone.zig");
const session_impl = @import("session/session.zig");

pub const Database = session_impl.Database;
pub const Session = session_impl.Session;
pub const Result = session_impl.Result;
pub const Failure = session_impl.Failure;
pub const Outcome = session_impl.Outcome;
pub const Column = session_impl.Column;
pub const Statement = session_impl.Statement;
pub const splitScript = session_impl.splitScript;
pub const completeScript = session_impl.completeScript;

test {
    _ = accounting;
    _ = extensions;
    _ = settings;
    _ = local_zone;
    _ = session_impl;
}
