//! Library barrel for zigtty.
//!
//! The groups (`pty`, `vt`, `tty`, `serial`) each have a barrel of their own; this one
//! re-exports them as namespaces and every public type by name, so consumers
//! write `zigtty.PtySession` whichever group it lives in.

const std = @import("std");
const log = std.log.scoped(.zigtty_module);
const builtin = @import("builtin");

pub const is_debug = builtin.mode == .debug;

// -----------------------------------------------------------------------------
// Groups

/// Programs on pseudo-terminals, and the sessions and sign-ins built on them (`src/pty/`).
pub const pty = @import("pty/module.zig");
/// What a terminal's output asks for, and the screen it paints (`src/vt/`).
pub const vt = @import("vt/module.zig");
/// This process's own terminal, and driving one elsewhere from it (`src/tty/`).
pub const tty = @import("tty/module.zig");
/// Serial devices in raw mode (`src/serial/`).
pub const serial = @import("serial/module.zig");

// -----------------------------------------------------------------------------
// Types

pub const PosixPty = pty.PosixPty;
pub const Pty = pty.Pty;
pub const PtyLogin = pty.PtyLogin;
pub const PtyLoginEnd = pty.PtyLoginEnd;
pub const PtyRawSlice = pty.PtyRawSlice;
pub const PtySession = pty.PtySession;
pub const PtySessionOptions = pty.PtySessionOptions;
pub const WindowsPty = pty.WindowsPty;

pub const VtCsi = vt.VtCsi;
pub const VtDecoder = vt.VtDecoder;
pub const VtEvent = vt.VtEvent;
pub const VtOsc = vt.VtOsc;
pub const VtScreen = vt.VtScreen;

pub const SerialLineEnding = serial.SerialLineEnding;
pub const SerialOptions = serial.SerialOptions;
pub const SerialPort = serial.SerialPort;

pub const EscapedInput = tty.EscapedInput;
pub const Key = tty.Key;
pub const KeyDecoder = tty.KeyDecoder;
pub const KeyEvent = tty.KeyEvent;
pub const LocalTerminal = tty.LocalTerminal;
pub const RawMode = tty.RawMode;
pub const RawTerminal = tty.RawTerminal;
pub const TerminalSize = tty.TerminalSize;
pub const TtyClient = tty.TtyClient;
pub const TtyEscape = tty.TtyEscape;
pub const TtyRemote = tty.TtyRemote;
pub const TtySink = tty.TtySink;

// -----------------------------------------------------------------------------
// Unit Tests

test {
    log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });
    std.testing.refAllDecls(@This());
}
