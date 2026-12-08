//! The `vt` group barrel: what a terminal's output asks for, and the screen
//! it paints. Pure parsing: no system calls, no other group.

const std = @import("std");
const log = std.log.scoped(.zigtty_vt_module);

/// A cell's colour: the default, one of 256 indexed, or 24-bit.
pub const VtColor = @import("vt_color.zig").VtColor;
/// A decoded CSI (Control Sequence Introducer) sequence.
pub const VtCsi = @import("vt_csi.zig").VtCsi;
/// The cursor's shape a program asked for.
pub const VtCursorShape = @import("vt_cursor_shape.zig").VtCursorShape;
/// Incremental decoder for terminal output.
pub const VtDecoder = @import("vt_decoder.zig").VtDecoder;
/// One decoded item from a terminal byte stream.
pub const VtEvent = @import("vt_event.zig").VtEvent;
/// A decoded escape with an intermediate byte (`ESC ( 0`, `ESC # 8`).
pub const VtIntermediateEscape = @import("vt_intermediate_escape.zig").VtIntermediateEscape;
/// One line of a screen's history or visible rows.
pub const VtLine = @import("vt_line.zig").VtLine;
/// Which mouse events a program asked to be told of.
pub const VtMouseTracking = @import("vt_mouse_tracking.zig").VtMouseTracking;
/// A decoded OSC (Operating System Command), such as a window-title change.
pub const VtOsc = @import("vt_osc.zig").VtOsc;
/// A character grid painted by a terminal byte stream.
pub const VtScreen = @import("vt_screen.zig").VtScreen;
/// What a screen is for: capturing output, or a terminal a person uses.
pub const VtScreenMode = @import("vt_screen_mode.zig").VtScreenMode;
/// What a screen models beyond the visible characters.
pub const VtScreenOptions = @import("vt_screen_options.zig").VtScreenOptions;
/// A cell's rendition: its colours and SGR attributes.
pub const VtStyle = @import("vt_style.zig").VtStyle;

// -----------------------------------------------------------------------------
// Unit Tests

test {
    log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });
    std.testing.refAllDecls(@This());
}
