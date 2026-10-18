//! The `vt` group barrel: what a terminal's output asks for, and the screen
//! it paints. Pure parsing: no system calls, no other group.

const std = @import("std");
const log = std.log.scoped(.zigtty_vt_module);

pub const VtCsi = @import("vt_csi.zig").VtCsi;
pub const VtDecoder = @import("vt_decoder.zig").VtDecoder;
pub const VtEvent = @import("vt_event.zig").VtEvent;
pub const VtOsc = @import("vt_osc.zig").VtOsc;
pub const VtScreen = @import("vt_screen.zig").VtScreen;

// -----------------------------------------------------------------------------
// Unit Tests

test {
    log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });
    std.testing.refAllDecls(@This());
}
