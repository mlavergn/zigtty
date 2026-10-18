//! The `tty` group barrel: this process's own terminal (raw modes, keys,
//! size) and driving a terminal that runs elsewhere from it.

const std = @import("std");
const log = std.log.scoped(.zigtty_tty_module);

pub const EscapedInput = @import("tty_escape.zig").EscapedInput;
pub const Key = @import("key_decoder.zig").Key;
pub const KeyDecoder = @import("key_decoder.zig").KeyDecoder;
pub const KeyEvent = @import("key_decoder.zig").KeyEvent;
pub const LocalTerminal = @import("local_terminal.zig").LocalTerminal;
pub const RawMode = @import("raw_terminal.zig").RawMode;
pub const RawTerminal = @import("raw_terminal.zig").RawTerminal;
pub const TerminalSize = @import("terminal_size.zig").TerminalSize;
pub const TtyClient = @import("tty_client.zig").TtyClient;
pub const TtyEscape = @import("tty_escape.zig").TtyEscape;
pub const TtyRemote = @import("tty_client.zig").TtyRemote;
pub const TtySink = @import("tty_sink.zig").TtySink;

// -----------------------------------------------------------------------------
// Unit Tests

test {
    log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });
    std.testing.refAllDecls(@This());
}
