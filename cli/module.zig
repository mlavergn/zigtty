//! CLI barrel for the zigtty demo executable.
//!
//! Re-exports every public type in `cli/` so the entry point imports through
//! this module rather than reaching for sibling files directly.

const std = @import("std");
const log = std.log.scoped(.zigtty_cli_module);
const builtin = @import("builtin");

/// The demo's command line.
pub const CliArgs = @import("cli_args.zig").CliArgs;
/// What the demo was asked to do.
pub const CliCommand = @import("cli_args.zig").CliCommand;
/// The demo's log output.
pub const CliLog = @import("cli_log.zig").CliLog;
/// The demo CLI, which runs the parsed command.
pub const Client = @import("client.zig").Client;
/// `zigtty keys`: shows each key typed.
pub const KeyInspector = @import("key_inspector.zig").KeyInspector;
/// `zigtty screen`'s arguments.
pub const ScreenArgs = @import("cli_args.zig").ScreenArgs;
/// `zigtty screen`: prints what a program's screen shows.
pub const ScreenCapture = @import("screen_capture.zig").ScreenCapture;
/// `zigtty serial`'s arguments.
pub const SerialArgs = @import("cli_args.zig").SerialArgs;
/// macOS and Linux only, as `SerialPort` is; `void` on Windows.
pub const SerialConsole = if (builtin.os.tag == .windows) void else @import("serial_console.zig").SerialConsole;

// -----------------------------------------------------------------------------
// Unit Tests

test {
    log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });
    std.testing.refAllDecls(@This());
}
