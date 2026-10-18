//! The `pty` group barrel: programs on pseudo-terminals, and the sessions and
//! sign-ins built on them.

const std = @import("std");
const log = std.log.scoped(.zigtty_pty_module);
const builtin = @import("builtin");

// -----------------------------------------------------------------------------
// Groups

/// The screen a session paints and the decoder a sign-in reads with.
pub const vt = @import("../vt/module.zig");
/// `TerminalSize`.
pub const tty = @import("../tty/module.zig");

// -----------------------------------------------------------------------------
// Types

/// macOS and Linux only; `void` on Windows, so it is never compiled there.
pub const PosixPty = if (builtin.os.tag == .windows) void else @import("pty_posix.zig").PosixPty;
pub const Pty = @import("pty.zig").Pty;
pub const PtyLogin = @import("pty_login.zig").PtyLogin;
pub const PtyLoginEnd = @import("pty_login_end.zig").PtyLoginEnd;
pub const PtyRawSlice = @import("pty_raw_slice.zig").PtyRawSlice;
pub const PtySession = @import("pty_session.zig").PtySession;
/// How `PtySession.init` starts its program: argv, directory, output kept.
pub const PtySessionOptions = @import("pty_session_options.zig").PtySessionOptions;
/// Windows only; `void` elsewhere, so it is never compiled there.
pub const WindowsPty = if (builtin.os.tag == .windows) @import("pty_windows.zig").WindowsPty else void;

// -----------------------------------------------------------------------------
// Unit Tests

test {
    log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });
    std.testing.refAllDecls(@This());
}
