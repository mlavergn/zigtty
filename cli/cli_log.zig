const std = @import("std");
const log = std.log.scoped(.zigtty_cli_log);

/// The demo's log output: warnings and errors only, unless `-v` asks for the
/// rest, and every line ended with CRLF.
///
/// The demo puts this terminal in raw mode with output processing off, so a
/// bare line feed there moves down without returning to the first column,
/// and each log line would start where the last one ended. And a debug
/// build's entry traces would land in the middle of the operator's shell, so
/// they are shown only when asked for.
pub const CliLog = struct {
    const Self = @This();

    /// Debug and info messages are written.
    var verbose: std.atomic.Value(bool) = .init(false);

    /// Turns debug and info messages on or off.
    ///
    /// Parameters:
    /// - `on`: true to write them.
    ///
    /// Return: nothing.
    pub fn setVerbose(on: bool) void {
        verbose.store(on, .release);
        log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });
    }

    /// The executable's `std_options.logFn`: `std.log.defaultLog`, filtered,
    /// with a carriage return before each line feed.
    ///
    /// Parameters:
    /// - `level`: the message's level.
    /// - `scope`: the message's scope.
    /// - `format`: the message's format.
    /// - `args`: its arguments.
    ///
    /// Return: nothing.
    pub fn logFn(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) void {
        if (!verbose.load(.acquire) and @backingInt(level) > @backingInt(std.log.Level.warn)) return;
        std.log.defaultLog(level, scope, format ++ "\r", args);
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test {
    log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });
    std.testing.refAllDecls(@This());
    CliLog.setVerbose(false);
    try std.testing.expect(!CliLog.verbose.load(.acquire));
}
