//! `PtySessionOptions` — how `PtySession.init` starts its program.

const std = @import("std");
const log = std.log.scoped(.zigtty_pty_session_options);
const mod = @import("module.zig");

/// How `PtySession.init` starts its program on the pseudoterminal.
pub const PtySessionOptions = struct {
    const Self = @This();

    /// The program and its arguments; `argv[0]` is looked up on the environment's `PATH`.
    argv: []const []const u8,
    /// The directory to run in, or null for the caller's own.
    cwd: ?[]const u8 = null,
    /// Raw output bytes kept at least; older ones are dropped and counted (`PtySession.rawDropped`).
    raw_limit: usize = 256 * 1024,
    /// The size the terminal starts at, or null for `PtySession.initial_columns` by `initial_rows`.
    size: ?mod.tty.TerminalSize = null,
};

// -----------------------------------------------------------------------------
// Unit Tests

test {
    log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });
    std.testing.refAllDecls(@This());
    const options = mod.PtySessionOptions{ .argv = &.{"/bin/cat"} };
    try std.testing.expect(options.cwd == null and options.raw_limit > 0);
}
