const std = @import("std");
const log = std.log.scoped(.zigtty_pty_login_end);
const mod = @import("module.zig");

/// How a `PtyLogin` run ended, or that it has not.
pub const PtyLoginEnd = enum {
    /// The CLI is still running.
    running,
    /// The CLI exited 0.
    succeeded,
    /// The CLI exited otherwise, or could not be waited for.
    failed,
};

// -----------------------------------------------------------------------------
// Unit Tests

test "a run that has not ended is running" {
    log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });

    const end: mod.PtyLoginEnd = .running;
    try std.testing.expect(end != .succeeded and end != .failed);
    try std.testing.expectEqualStrings("succeeded", @tagName(mod.PtyLoginEnd.succeeded));
}
