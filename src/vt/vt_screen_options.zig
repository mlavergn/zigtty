const std = @import("std");
const log = std.log.scoped(.zigtty_vt_screen_options);
const mod = @import("module.zig");

/// What a `VtScreen` models beyond the visible characters
/// (`VtScreen.initWithOptions`).
pub const VtScreenOptions = struct {
    const Self = @This();

    /// What the screen is for: a capture (the default) or a terminal.
    mode: mod.VtScreenMode = .capture,
    /// Lines kept after they scroll off the top (never off the alternate
    /// screen or a scroll region that is not the whole screen); 0 keeps
    /// none. Capped at `VtScreen.max_scrollback`.
    scrollback_limit: u32 = 0,
};

// -----------------------------------------------------------------------------
// Unit Tests

test "the default options keep no history" {
    log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });
    const options: mod.VtScreenOptions = .{};
    try std.testing.expectEqual(@as(u32, 0), options.scrollback_limit);
}
