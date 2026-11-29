const std = @import("std");
const log = std.log.scoped(.zigtty_vt_color);
const mod = @import("module.zig");

/// A cell's colour as the stream set it (SGR 30–49, 90–107, `38;5;n`,
/// `38;2;r;g;b`): the terminal's own default, one of the 256 indexed
/// colours, or a 24-bit one. What an index looks like is the consumer's
/// palette; the screen keeps only what was asked for.
pub const VtColor = union(enum) {
    const Self = @This();

    /// The terminal's default foreground or background.
    default,
    /// One of the 256 indexed colours: 0–7 the standard, 8–15 the bright,
    /// 16–231 the 6×6×6 cube, 232–255 the grey ramp.
    indexed: u8,
    /// A 24-bit colour, red, green and blue.
    rgb: [3]u8,

    /// Reports whether two colours are the same request.
    ///
    /// - `self`: one colour.
    /// - `other`: the other.
    /// - Returns: true when both are the default, the same index, or the same 24-bit value.
    pub fn eql(self: *const Self, other: Self) bool {
        // The tag, then the payload it names.
        return std.meta.eql(self.*, other);
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test "colours compare by what they ask for" {
    log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });
    const red: mod.VtColor = .{ .indexed = 1 };
    try std.testing.expect(red.eql(.{ .indexed = 1 }));
    try std.testing.expect(!red.eql(.{ .indexed = 9 }));
    try std.testing.expect(!red.eql(.default));
    const orange: mod.VtColor = .{ .rgb = .{ 255, 128, 0 } };
    try std.testing.expect(orange.eql(.{ .rgb = .{ 255, 128, 0 } }));
    try std.testing.expect(!orange.eql(.{ .rgb = .{ 255, 128, 1 } }));
    const default: mod.VtColor = .default;
    try std.testing.expect(default.eql(.default));
}
