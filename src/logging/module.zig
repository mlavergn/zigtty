//! The `logging` group barrel: `std.log` records kept in memory, for a program
//! whose stderr is a terminal it paints or a window it has none of.

const std = @import("std");
const log = std.log.scoped(.zigtty_logging_module);

// -----------------------------------------------------------------------------
// Types

/// One record as a `LogRing` kept it.
pub const LogRecord = @import("log_ring.zig").LogRecord;
/// The newest `std.log` records, in a fixed ring, for a log pane.
pub const LogRing = @import("log_ring.zig").LogRing;

// -----------------------------------------------------------------------------
// Unit Tests

test {
    log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });
    std.testing.refAllDecls(@This());
}
