const std = @import("std");
const log = std.log.scoped(.zigtty_vt_mouse_tracking);
const mod = @import("module.zig");

/// Which mouse events a program asked to be told of (DEC private modes
/// 9, 1000, 1002 and 1003). The screen records the request; reporting the
/// events is the consumer's, encoded as `VtScreen.mouse_sgr` says.
pub const VtMouseTracking = enum {
    const Self = @This();

    /// None: the mouse is the terminal's own (selection, the wheel).
    off,
    /// Mode 9: presses only.
    press,
    /// Mode 1000: presses and releases.
    normal,
    /// Mode 1002: presses, releases and motion with a button held.
    buttonMotion,
    /// Mode 1003: every motion too.
    anyMotion,

    /// The tracking a DEC private mode number turns on.
    ///
    /// - `mode`: the mode's number.
    /// - Returns: the tracking, or null for a mode that is not a tracking mode.
    pub fn fromMode(mode: u16) ?Self {
        return switch (mode) {
            9 => .press,
            1000 => .normal,
            1002 => .buttonMotion,
            1003 => .anyMotion,
            else => null,
        };
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test "the four tracking modes and nothing else" {
    log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });
    try std.testing.expectEqual(@as(?mod.VtMouseTracking, .normal), mod.VtMouseTracking.fromMode(1000));
    try std.testing.expectEqual(@as(?mod.VtMouseTracking, .anyMotion), mod.VtMouseTracking.fromMode(1003));
    try std.testing.expectEqual(@as(?mod.VtMouseTracking, null), mod.VtMouseTracking.fromMode(1006));
}
