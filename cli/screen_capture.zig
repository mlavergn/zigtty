const std = @import("std");
const log = std.log.scoped(.zigtty_screen_capture);
const mod = @import("zigtty");

/// `zigtty screen`: runs a program unseen on a pseudo-terminal, then prints
/// what its screen shows as plain text.
///
/// The program draws as it would in a terminal (at this terminal's size,
/// with `TERM=xterm-256color`), and `VtScreen` keeps the characters it paints:
/// a full-screen interface comes out laid out, without its escapes. The
/// screen is printed once the program exits, its output pauses for
/// `quiet_ms`, or the wait runs out; a program still running is then ended.
pub const ScreenCapture = struct {
    const Self = @This();

    /// The longest `run` waits when the caller names no wait.
    pub const default_wait_ms: u32 = 5000;

    /// How long the output must pause before the screen counts as drawn.
    const quiet_ms: u32 = 500;

    /// How often the output is looked at.
    const poll_ms: u32 = 50;

    allocator: std.mem.Allocator,
    io: std.Io,
    environ: std.process.Environ,

    /// Constructs a capture bound to the process's capabilities.
    ///
    /// - `allocator`: backs the session and the screen.
    /// - `io`: IO interface for the session.
    /// - `environ`: this process's environment, which the program inherits.
    /// - Returns: the capture; the error union is reserved for the lifecycle
    ///   convention.
    pub fn init(allocator: std.mem.Allocator, io: std.Io, environ: std.process.Environ) !Self {
        log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });

        const self = Self{ .allocator = allocator, .io = io, .environ = environ };
        return self;
    }

    /// Releases nothing; each `run` frees its own session.
    ///
    /// - `self`: the capture.
    /// - Returns: nothing.
    pub fn deinit(self: *Self) void {
        _ = self;
    }

    /// Runs `argv` and writes its screen to `writer`.
    ///
    /// - `self`: the capture.
    /// - `writer`: where the screen goes; flushed.
    /// - `argv`: the program and its arguments.
    /// - `wait_ms`: the longest to wait, or null for `default_wait_ms`.
    /// - Returns: the program's exit code, or 0 when it was still running and
    ///   was ended; propagates the session's failures.
    pub fn run(self: *const Self, writer: *std.Io.Writer, argv: []const []const u8, wait_ms: ?u32) !u8 {
        log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });

        var environ_map = self.environ.createMap(self.allocator) catch |err| {
            log.warn("could not read the environment [{t}]", .{err});
            return error.TtyUnavailable;
        };
        defer environ_map.deinit();

        var session = try mod.PtySession.init(self.allocator, self.io, &environ_map, .{
            .argv = argv,
            .size = mod.RawTerminal.querySize(),
        });
        defer session.deinit();
        try session.start();

        try self.settle(&session, wait_ms orelse default_wait_ms);

        const text = try session.snapshotOwned(self.allocator);
        defer self.allocator.free(text);
        try writer.writeAll(text);
        try writer.writeAll("\n");
        try writer.flush();

        const term = session.exitStatus() orelse return 0;
        return switch (term) {
            .exited => |code| code,
            else => 1,
        };
    }

    /// Waits until the program exits, its output pauses for `quiet_ms`
    /// after it has drawn something, or `wait_ms` passes, measured on the
    /// clock.
    ///
    /// - `self`: the capture.
    /// - `session`: the running program.
    /// - `wait_ms`: the longest to wait.
    /// - Returns: nothing; propagates the session's failure.
    fn settle(self: *const Self, session: *mod.PtySession, wait_ms: u32) !void {
        const start = std.Io.Clock.awake.now(self.io);
        var total: usize = 0;
        var changed = start;
        while (true) {
            if (session.exitStatus() != null) return;
            // Only how much has arrived: asking from past the end copies
            // nothing, however much the program draws.
            var seen = try session.rawSinceOwned(self.allocator, std.math.maxInt(usize));
            defer seen.deinit();
            const now = std.Io.Clock.awake.now(self.io);
            if (seen.offset != total) {
                total = seen.offset;
                changed = now;
            }
            if (total > 0 and changed.durationTo(now).toMilliseconds() >= quiet_ms) return;
            if (start.durationTo(now).toMilliseconds() >= wait_ms) break;
            try self.io.sleep(.fromMilliseconds(poll_ms), .awake);
        }
        log.debug("still drawing after {d} ms", .{wait_ms});
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(ScreenCapture);
}

test "screen capture prints what a program painted, laid out" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    var capture = try ScreenCapture.init(allocator, std.testing.io, .{ .block = .empty });
    defer capture.deinit();

    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    // Painted by cursor address, out of order: the screen puts it in place.
    const code = try capture.run(&output.writer, &.{ "/bin/sh", "-c", "printf '\\033[2J\\033[3;5Hworld\\033[1;1Hhello'; exit 4" }, 3000);
    try std.testing.expectEqual(@as(u8, 4), code);
    try std.testing.expectEqualStrings("hello\n\n    world\n", output.written());
}
