const std = @import("std");
const log = std.log.scoped(.zigtty_vt_screen_mode);
const mod = @import("module.zig");

/// What a `VtScreen` is for (`VtScreenOptions.mode`).
///
/// `.capture` (what `VtScreen.init` gives) reads a CLI's output: no
/// alternate screen, no scroll regions, every character one cell wide, and
/// nothing answered back, so a capture never depends on a reader.
/// `.terminal` is a screen a person uses: the alternate screen
/// (`ESC[?1049h`), scroll regions (`ESC[r`), origin and autowrap modes,
/// double-width characters, and the replies a program waits for (cursor
/// position, device attributes, colours), queued for `VtScreen.pendingReplies`.
pub const VtScreenMode = enum {
    const Self = @This();

    /// Reading output: the screen `init` has always given.
    capture,
    /// A full terminal a person types into.
    terminal,
};

// -----------------------------------------------------------------------------
// Unit Tests

test "a screen is a capture unless asked to be a terminal" {
    log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });
    const options: mod.VtScreenOptions = .{};
    try std.testing.expectEqual(mod.VtScreenMode.capture, options.mode);
}
