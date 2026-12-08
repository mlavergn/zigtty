const std = @import("std");
const log = std.log.scoped(.zigtty_vt_event);
const mod = @import("module.zig");

/// One decoded item from a terminal byte stream.
///
/// The stream is reduced to printable runs plus the control operations that
/// carry meaning. What a consumer does with them — paint a grid, extract a
/// transcript, diff successive repaints — is deliberately not decided here.
///
/// New kinds of event may arrive in a minor release, as the decoder learns
/// more of the stream: switch on it with an `else` branch.
pub const VtEvent = union(enum) {
    const Self = @This();

    /// A run of printable characters. Borrowed from the input slice, so it is
    /// only valid for the duration of the callback.
    text: []const u8,
    /// Move to the next line (LF, 0x0A).
    lineFeed,
    /// Return to column zero (CR, 0x0D). The workhorse of terminal repainting.
    carriageReturn,
    /// Move back one column (BS, 0x08).
    backspace,
    /// Advance to the next tab stop (HT, 0x09).
    tab,
    /// Audible bell (BEL, 0x07).
    bell,
    /// Shift Out (SO, 0x0E): characters come from the G1 set.
    shiftOut,
    /// Shift In (SI, 0x0F): characters come from the G0 set again.
    shiftIn,
    /// A control sequence: cursor movement, erasure, rendition, modes.
    csi: mod.VtCsi,
    /// An operating-system command, such as a window title.
    osc: mod.VtOsc,
    /// A two-byte escape such as `ESC c` (reset) or `ESC 7` (save cursor).
    /// One with an intermediate byte is `intermediateEscape`.
    escape: u8,
    /// An escape with an intermediate byte, such as a character-set
    /// designation (`ESC ( 0`).
    intermediateEscape: mod.VtIntermediateEscape,
};

// -----------------------------------------------------------------------------
// Unit Tests

test "an event carries its sequence and its command by value" {
    log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });
    const params = [_]u16{ 1, 31 };
    const csi: mod.VtEvent = .{ .csi = try mod.VtCsi.init('m', null, null, &params) };
    try std.testing.expectEqual(@as(u8, 'm'), csi.csi.final);
    try std.testing.expectEqual(@as(u16, 31), csi.csi.param(1, 0));

    const osc: mod.VtEvent = .{ .osc = try mod.VtOsc.init(2, "title") };
    try std.testing.expectEqual(@as(?u16, 2), osc.osc.command);
    try std.testing.expectEqualStrings("title", osc.osc.payload);
}
