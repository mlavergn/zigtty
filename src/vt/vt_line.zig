const std = @import("std");
const log = std.log.scoped(.zigtty_vt_line);
const mod = @import("module.zig");

/// One line of a `VtScreen`, from its history or its visible rows
/// (`VtScreen.line`): the characters and their renditions, side by side.
/// A history line is as long as it was written (its trailing blanks gone);
/// a visible row is the screen's width. A double-width character's second
/// cell holds `VtScreen.wide_continuation`. Borrowed: valid until the
/// screen is next written, resized or freed.
pub const VtLine = struct {
    const Self = @This();

    /// The characters, one per cell.
    cells: []const u21,
    /// Each cell's rendition, as many as `cells`.
    styles: []const mod.VtStyle,

    /// The character in a column, blank past the line's end.
    ///
    /// - `self`: the line.
    /// - `column`: the column, from 0.
    /// - Returns: the character there.
    pub fn character(self: *const Self, column: usize) u21 {
        return if (column < self.cells.len) self.cells[column] else ' ';
    }

    /// The rendition of a column, the default past the line's end.
    ///
    /// - `self`: the line.
    /// - `column`: the column, from 0.
    /// - Returns: the rendition there.
    pub fn style(self: *const Self, column: usize) mod.VtStyle {
        return if (column < self.styles.len) self.styles[column] else .{};
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test "a line reads blank and plain past its end" {
    log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });
    const cells = [_]u21{ 'o', 'k' };
    const styles = [_]mod.VtStyle{ .{ .bold = true }, .{} };
    const line: mod.VtLine = .{ .cells = &cells, .styles = &styles };
    try std.testing.expectEqual(@as(u21, 'k'), line.character(1));
    try std.testing.expectEqual(@as(u21, ' '), line.character(5));
    try std.testing.expect(line.style(0).bold);
    try std.testing.expect(line.style(9).eql(.{}));
}
