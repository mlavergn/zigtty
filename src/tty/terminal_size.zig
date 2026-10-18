const std = @import("std");
const log = std.log.scoped(.zigtty_terminal_size);
const mod = @import("module.zig");

/// A terminal size, in character cells.
pub const TerminalSize = struct {
    const Self = @This();

    /// The size assumed when a terminal's own cannot be read.
    pub const default: Self = .{ .cols = 80, .rows = 24 };

    cols: u16,
    rows: u16,
};

// -----------------------------------------------------------------------------
// Unit Tests

test {
    log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });
    std.testing.refAllDecls(@This());
    const size: mod.TerminalSize = .default;
    try std.testing.expect(size.cols > size.rows);
}
