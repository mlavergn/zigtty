const std = @import("std");
const log = std.log.scoped(.zigtty_vt_style);
const mod = @import("module.zig");

/// A cell's rendition: its colours and the SGR attributes (`ESC[…m`) it
/// was written with. The screen records them; drawing them (a bold face,
/// an underline, swapping colours for inverse) is the consumer's.
pub const VtStyle = struct {
    const Self = @This();

    /// The text colour.
    foreground: mod.VtColor = .default,
    /// The cell's colour behind the text.
    background: mod.VtColor = .default,
    /// SGR 1: bold, or brighter.
    bold: bool = false,
    /// SGR 2: faint, or dimmer.
    faint: bool = false,
    /// SGR 3: italic.
    italic: bool = false,
    /// SGR 4 (and 21, a double underline, kept as one): underlined.
    underline: bool = false,
    /// SGR 5 and 6: blinking.
    blink: bool = false,
    /// SGR 7: foreground and background swapped.
    inverse: bool = false,
    /// SGR 8: hidden, drawn as blank.
    invisible: bool = false,
    /// SGR 9: struck through.
    strikethrough: bool = false,

    /// Reports whether two renditions draw alike.
    ///
    /// - `self`: one rendition.
    /// - `other`: the other.
    /// - Returns: true when every colour and attribute matches.
    pub fn eql(self: *const Self, other: Self) bool {
        // Field by field, so an attribute added later is compared too.
        return std.meta.eql(self.*, other);
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test "a rendition differs from the default once any attribute is set" {
    log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });
    const plain: mod.VtStyle = .{};
    try std.testing.expect(plain.eql(.{}));
    try std.testing.expect(!plain.eql(.{ .bold = true }));
    try std.testing.expect(!plain.eql(.{ .foreground = .{ .indexed = 2 } }));
    const styled: mod.VtStyle = .{ .inverse = true, .background = .{ .rgb = .{ 1, 2, 3 } } };
    try std.testing.expect(styled.eql(.{ .inverse = true, .background = .{ .rgb = .{ 1, 2, 3 } } }));
}
