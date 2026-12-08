//! Library barrel for zigtty.
//!
//! The groups (`pty`, `vt`, `tty`, `serial`, `logging`) each have a barrel of their own; this one
//! re-exports them as namespaces and every public type by name, so consumers
//! write `zigtty.PtySession` whichever group it lives in.

const std = @import("std");
const log = std.log.scoped(.zigtty_module);
const builtin = @import("builtin");

/// Whether this is a debug build.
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
/// `std.log` records kept in memory for a log pane (`src/logging/`).
pub const logging = @import("logging/module.zig");

// -----------------------------------------------------------------------------
// Types

/// A program on a pseudo-terminal: macOS and Linux; `void` on Windows.
pub const PosixPty = pty.PosixPty;
/// A program on a pseudo-terminal: `PosixPty` or `WindowsPty`, picked at compile time.
pub const Pty = pty.Pty;
/// One CLI sign-in on a pseudo-terminal.
pub const PtyLogin = pty.PtyLogin;
/// How a `PtyLogin` run ended, or that it has not.
pub const PtyLoginEnd = pty.PtyLoginEnd;
/// A run of raw terminal bytes, and the offset that follows it.
pub const PtyRawSlice = pty.PtyRawSlice;
/// A CLI on a pseudo-terminal, and what it has printed.
pub const PtySession = pty.PtySession;
/// How `PtySession.init` starts its program.
pub const PtySessionOptions = pty.PtySessionOptions;
/// A program on a Windows pseudo console (ConPTY); `void` elsewhere.
pub const WindowsPty = pty.WindowsPty;

/// A cell's colour: the default, one of 256 indexed, or 24-bit.
pub const VtColor = vt.VtColor;
/// A decoded CSI (Control Sequence Introducer) sequence.
pub const VtCsi = vt.VtCsi;
/// The cursor's shape a program asked for.
pub const VtCursorShape = vt.VtCursorShape;
/// Incremental decoder for terminal output.
pub const VtDecoder = vt.VtDecoder;
/// One decoded item from a terminal byte stream.
pub const VtEvent = vt.VtEvent;
/// A decoded escape with an intermediate byte (`ESC ( 0`, `ESC # 8`).
pub const VtIntermediateEscape = vt.VtIntermediateEscape;
/// One line of a screen's history or visible rows.
pub const VtLine = vt.VtLine;
/// Which mouse events a program asked to be told of.
pub const VtMouseTracking = vt.VtMouseTracking;
/// A decoded OSC (Operating System Command), such as a window-title change.
pub const VtOsc = vt.VtOsc;
/// A character grid painted by a terminal byte stream.
pub const VtScreen = vt.VtScreen;
/// What a screen is for: capturing output, or a terminal a person uses.
pub const VtScreenMode = vt.VtScreenMode;
/// What a screen models beyond the visible characters.
pub const VtScreenOptions = vt.VtScreenOptions;
/// A cell's rendition: its colours and SGR attributes.
pub const VtStyle = vt.VtStyle;

/// One record as a `LogRing` kept it.
pub const LogRecord = logging.LogRecord;
/// The newest `std.log` records, in a fixed ring, for a log pane.
pub const LogRing = logging.LogRing;

/// What `SerialPort.writeTyped` sends for Return; `void` on Windows.
pub const SerialLineEnding = serial.SerialLineEnding;
/// How a `SerialPort` opens its device; `void` on Windows.
pub const SerialOptions = serial.SerialOptions;
/// A serial device in raw mode: macOS and Linux; `void` on Windows.
pub const SerialPort = serial.SerialPort;

/// Typed input after the detach sequence has been taken out.
pub const EscapedInput = tty.EscapedInput;
/// The keys a line editor tells apart.
pub const Key = tty.Key;
/// Turns typed bytes into keys, however the input is split.
pub const KeyDecoder = tty.KeyDecoder;
/// One key, with the byte that produced it.
pub const KeyEvent = tty.KeyEvent;
/// This process's own terminal, whatever stdin turns out to be.
pub const LocalTerminal = tty.LocalTerminal;
/// How raw a `RawTerminal` makes the terminal.
pub const RawMode = tty.RawMode;
/// This process's terminal in raw mode.
pub const RawTerminal = tty.RawTerminal;
/// Reads and sets a POSIX terminal's attributes (`termios`).
pub const TerminalAttributes = tty.TerminalAttributes;
/// A terminal size, in character cells.
pub const TerminalSize = tty.TerminalSize;
/// Runs a terminal that lives elsewhere in this one, until it exits or the operator detaches.
pub const TtyClient = tty.TtyClient;
/// Watches typed input for `~.` at the start of a line, as `ssh` does.
pub const TtyEscape = tty.TtyEscape;
/// A terminal running elsewhere that a `TtyClient` drives.
pub const TtyRemote = tty.TtyRemote;
/// Where a terminal's output goes, whatever carries it.
pub const TtySink = tty.TtySink;

// -----------------------------------------------------------------------------
// Unit Tests

test {
    log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });
    std.testing.refAllDecls(@This());
}
