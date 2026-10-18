//! The `serial` group barrel: serial devices (USB-serial adapters, boards'
//! bridges, Bluetooth serial links) in raw mode. Depends on `tty` for the raw
//! line settings a terminal shares with a device.

const std = @import("std");
const log = std.log.scoped(.zigtty_serial_module);
const builtin = @import("builtin");

// -----------------------------------------------------------------------------
// Groups

/// This process's terminal: `RawTerminal.rawSettings`.
pub const tty = @import("../tty/module.zig");

// -----------------------------------------------------------------------------
// Types

/// macOS and Linux only; `void` on Windows, so it is never compiled there.
pub const SerialPort = if (builtin.os.tag == .windows) void else @import("serial_port.zig").SerialPort;
/// macOS and Linux only; `void` on Windows, so it is never compiled there.
pub const SerialOptions = if (builtin.os.tag == .windows) void else @import("serial_port.zig").SerialOptions;
/// macOS and Linux only; `void` on Windows, so it is never compiled there.
pub const SerialLineEnding = if (builtin.os.tag == .windows) void else @import("serial_port.zig").SerialLineEnding;

// -----------------------------------------------------------------------------
// Unit Tests

test {
    log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });
    std.testing.refAllDecls(@This());
}
