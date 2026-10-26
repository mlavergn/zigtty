//! The `vt` group barrel: what a terminal's output asks for, and the screen
//! it paints. Pure parsing: no system calls, no other group.

const std = @import("std");
const log = std.log.scoped(.zigtty_vt_module);

/// A decoded CSI (Control Sequence Introducer) sequence.
pub const VtCsi = @import("vt_csi.zig").VtCsi;
/// Incremental decoder for terminal output.
pub const VtDecoder = @import("vt_decoder.zig").VtDecoder;
/// One decoded item from a terminal byte stream.
pub const VtEvent = @import("vt_event.zig").VtEvent;
/// A decoded OSC (Operating System Command), such as a window-title change.
pub const VtOsc = @import("vt_osc.zig").VtOsc;
/// A character grid painted by a terminal byte stream.
pub const VtScreen = @import("vt_screen.zig").VtScreen;

// -----------------------------------------------------------------------------
// Unit Tests

test {
    log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });
    std.testing.refAllDecls(@This());
}
