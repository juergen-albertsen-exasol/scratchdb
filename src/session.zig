//! Session layer: `Database`, `Session`, `Result`, error categories and
//! diagnostics, the accounting allocator and the memory limit with the
//! total memory it defaults from, the extension loader, session
//! settings (`SET`, `SHOW`, `RESET`) and the config file, catalogs (the main one and the
//! attached data directories), transactions (snapshot isolation over the
//! catalogs' snapshots, one statement at a time per database), the
//! file-access policy of users who are not admins (`files`),
//! the operating system's time zone, queries bound now and run later
//! into a bounded buffer (`open`, `Query`, `stream`), and the sessions and
//! running statements `KILL` stops (`activity`). Every interface goes
//! through it.
//! Imports: `types`, `sql`, `plan`, `exec`.

pub const accounting = @import("session/accounting.zig");
pub const system_memory = @import("session/system_memory.zig");
pub const extensions = @import("session/extensions.zig");
pub const settings = @import("session/settings.zig");
pub const config = @import("session/config.zig");
pub const listen = @import("session/listen.zig");
pub const local_zone = @import("session/local_zone.zig");
pub const transaction = @import("session/transaction.zig");
pub const catalogs = @import("session/catalogs.zig");
const session_impl = @import("session/session.zig");

pub const Database = session_impl.Database;
pub const Session = session_impl.Session;
pub const Result = session_impl.Result;
pub const Failure = session_impl.Failure;
pub const Outcome = session_impl.Outcome;
pub const Opened = session_impl.Opened;
pub const Query = session_impl.Query;
pub const Prepared = session_impl.Prepared;
pub const PrepareOutcome = session_impl.PrepareOutcome;
pub const ParameterValue = session_impl.ParameterValue;
pub const RowsOutcome = session_impl.RowsOutcome;
pub const stream = @import("session/stream.zig");
pub const ingest = @import("session/ingest.zig");
pub const users = @import("session/users.zig");
pub const files = @import("session/files.zig");
pub const activity = @import("session/activity.zig");
pub const Column = session_impl.Column;
pub const Batch = session_impl.Batch;
pub const Statement = session_impl.Statement;
pub const splitScript = session_impl.splitScript;
pub const completeScript = session_impl.completeScript;
pub const carriesSecret = session_impl.carriesSecret;
pub const completion = session_impl.completion;
pub const highlight = session_impl.highlight;

test {
    _ = accounting;
    _ = system_memory;
    _ = extensions;
    _ = settings;
    _ = config;
    _ = listen;
    _ = local_zone;
    _ = transaction;
    _ = catalogs;
    _ = session_impl;
    _ = stream;
    _ = ingest;
    _ = activity;
    _ = users;
    _ = files;
    _ = @import("session/access.zig");
    _ = @import("session/introspection.zig");
}
