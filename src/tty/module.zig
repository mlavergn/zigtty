//! The `tty` group barrel: this process's own terminal (raw modes, keys,
//! size) and driving a terminal that runs elsewhere from it.

const std = @import("std");
const log = std.log.scoped(.zigtty_tty_module);

/// Typed input after the detach sequence has been taken out.
pub const EscapedInput = @import("tty_escape.zig").EscapedInput;
/// The keys a line editor tells apart.
pub const Key = @import("key_decoder.zig").Key;
/// Turns typed bytes into keys, however the input is split.
pub const KeyDecoder = @import("key_decoder.zig").KeyDecoder;
/// One key, with the byte that produced it.
pub const KeyEvent = @import("key_decoder.zig").KeyEvent;
/// This process's own terminal, whatever stdin turns out to be.
pub const LocalTerminal = @import("local_terminal.zig").LocalTerminal;
/// How raw a `RawTerminal` makes the terminal.
pub const RawMode = @import("raw_terminal.zig").RawMode;
/// This process's terminal in raw mode.
pub const RawTerminal = @import("raw_terminal.zig").RawTerminal;
/// Reads and sets a POSIX terminal's attributes (`termios`).
pub const TerminalAttributes = @import("terminal_attributes.zig").TerminalAttributes;
/// A terminal size, in character cells.
pub const TerminalSize = @import("terminal_size.zig").TerminalSize;
/// Runs a terminal that lives elsewhere in this one, until it exits or the operator detaches.
pub const TtyClient = @import("tty_client.zig").TtyClient;
/// Watches typed input for `~.` at the start of a line, as `ssh` does.
pub const TtyEscape = @import("tty_escape.zig").TtyEscape;
/// A terminal running elsewhere that a `TtyClient` drives.
pub const TtyRemote = @import("tty_client.zig").TtyRemote;
/// Where a terminal's output goes, whatever carries it.
pub const TtySink = @import("tty_sink.zig").TtySink;

// -----------------------------------------------------------------------------
// Unit Tests

test {
    log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });
    std.testing.refAllDecls(@This());
}
