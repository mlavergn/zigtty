const std = @import("std");
const log = std.log.scoped(.zigtty_vt_cursor_shape);
const mod = @import("module.zig");

/// The cursor's shape a program asked for (DECSCUSR, `ESC[n q`).
pub const VtCursorShape = enum {
    const Self = @This();

    /// A filled cell (0, 1 and 2).
    block,
    /// A line under the cell (3 and 4).
    underline,
    /// A bar at the cell's leading edge (5 and 6).
    bar,

    /// Maps DECSCUSR's parameter to a shape; blinking and steady are not told apart.
    ///
    /// - `value`: the raw parameter.
    /// - Returns: the shape; an unknown value is a block.
    pub fn fromParam(value: u16) Self {
        return switch (value) {
            3, 4 => .underline,
            5, 6 => .bar,
            else => .block,
        };
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test "DECSCUSR's parameters map to three shapes" {
    log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });
    try std.testing.expectEqual(mod.VtCursorShape.block, mod.VtCursorShape.fromParam(0));
    try std.testing.expectEqual(mod.VtCursorShape.block, mod.VtCursorShape.fromParam(2));
    try std.testing.expectEqual(mod.VtCursorShape.underline, mod.VtCursorShape.fromParam(4));
    try std.testing.expectEqual(mod.VtCursorShape.bar, mod.VtCursorShape.fromParam(5));
    try std.testing.expectEqual(mod.VtCursorShape.block, mod.VtCursorShape.fromParam(99));
}
