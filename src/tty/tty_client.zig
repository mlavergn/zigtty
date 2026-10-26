const std = @import("std");
const log = std.log.scoped(.zigtty_tty_client);
const mod = @import("module.zig");

/// A terminal running elsewhere that a `TtyClient` drives: a pseudo-terminal
/// in this process, a shell on another machine. Keys and size changes go to
/// it; its output comes back through the `TtySink` it was opened with.
pub const TtyRemote = struct {
    const Self = @This();

    context: *anyopaque,
    /// Sends typed bytes; an error ends the session.
    inputFn: *const fn (context: *anyopaque, bytes: []const u8) anyerror!void,
    /// Sends the terminal's new size; an error ends the session.
    resizeFn: *const fn (context: *anyopaque, cols: u16, rows: u16) anyerror!void,

    /// Sends typed bytes.
    ///
    /// - `self`: the remote terminal.
    /// - `bytes`: the input.
    /// - Returns: nothing; propagates the remote terminal's failure.
    pub fn input(self: Self, bytes: []const u8) !void {
        return self.inputFn(self.context, bytes);
    }

    /// Sends the terminal's new size.
    ///
    /// - `self`: the remote terminal.
    /// - `cols`, `rows`: the size.
    /// - Returns: nothing; propagates the remote terminal's failure.
    pub fn resize(self: Self, cols: u16, rows: u16) !void {
        return self.resizeFn(self.context, cols, rows);
    }
};

/// Runs a terminal that lives elsewhere in this one, like `ssh`, until it
/// exits or the operator detaches: Return, then `~`, then `.`.
///
/// `init` makes this terminal raw; open the remote terminal at `size` with
/// `sink` as its output, then `attach` to it with a `TtyRemote`. Its size goes
/// to the remote terminal when it changes, and its output is written from
/// whichever thread delivers it. Without a terminal (a pipe, a script)
/// nothing is typed: output is written as it arrives until the remote
/// terminal exits.
pub const TtyClient = struct {
    const Self = @This();

    /// What the operator types to leave: three keys, as in `ssh`.
    pub const detach_hint = "To disconnect, press Return, then ~ and . (no spaces)";

    /// How long a read waits before the size and the remote terminal are
    /// checked.
    const poll_ms = 100;

    io: std.Io,
    /// This terminal in raw mode; null without one.
    raw: ?mod.RawTerminal,
    /// Set by the sink when the remote terminal exits or its connection drops.
    finished: std.atomic.Value(bool) = .init(false),
    /// The exit status the sink reported. Written by the sink's worker before
    /// it sets `finished`, so read only once `finished` is seen set
    /// (`exitCode`).
    code: ?i32 = null,
    /// The last output written did not end its line.
    line_open: std.atomic.Value(bool) = .init(false),

    /// Puts this terminal in raw mode, if there is one.
    ///
    /// - `io`: IO interface for the terminal.
    /// - Returns: the client; the error union is reserved for the lifecycle
    ///   convention: without a terminal the client still works, unraw.
    pub fn init(io: std.Io) !Self {
        log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });

        const raw = mod.RawTerminal.init(io, .full) catch |err| blk: {
            log.debug("no terminal to make raw [{t}]", .{err});
            break :blk null;
        };
        const self = Self{ .io = io, .raw = raw };
        return self;
    }

    /// Puts the terminal back as it was.
    ///
    /// - `self`: the client.
    /// - Returns: nothing.
    pub fn deinit(self: *Self) void {
        if (self.raw) |*terminal| terminal.deinit();
    }

    /// This terminal's size, to open the remote terminal at.
    ///
    /// - `self`: the client.
    /// - Returns: the size; `TerminalSize.default` without a terminal.
    pub fn size(self: *const Self) mod.TerminalSize {
        const terminal = if (self.raw) |*terminal| terminal else return .default;
        return terminal.size() orelse .default;
    }

    /// Where the remote terminal's output goes: this terminal, or stdout.
    ///
    /// - `self`: the client, at the address it keeps while the sink is used.
    /// - Returns: the sink.
    pub fn sink(self: *Self) mod.TtySink {
        return .{ .context = self, .writeFn = Self.write, .exitFn = Self.exit };
    }

    /// Forwards keys and size changes to `remote` until it exits or the
    /// operator detaches.
    ///
    /// - `self`: the client.
    /// - `remote`: the remote terminal, opened with `sink`.
    /// - Returns: the remote program's exit status, or null when it was
    ///   detached, killed or cut off; propagates read failures.
    pub fn attach(self: *Self, remote: TtyRemote) !?i32 {
        log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });

        const terminal = if (self.raw) |*terminal| terminal else {
            while (!self.finished.load(.acquire)) {
                std.Io.Clock.Duration.sleep(.{ .raw = .fromMilliseconds(poll_ms), .clock = .awake }, self.io) catch break;
            }
            return self.exitCode();
        };

        var current = self.size();
        var escape: mod.TtyEscape = .{};
        var input: [4096]u8 = undefined;
        var filtered: [4097]u8 = undefined;
        while (!self.finished.load(.acquire)) {
            const read = try terminal.read(&input, poll_ms);
            if (terminal.size()) |now| {
                if (now.cols != current.cols or now.rows != current.rows) {
                    current = now;
                    remote.resize(current.cols, current.rows) catch break;
                }
            }
            const count = read orelse continue;
            if (count == 0) break;

            const typed = escape.feed(input[0..count], &filtered);
            if (typed.bytes.len > 0) remote.input(typed.bytes) catch break;
            if (typed.detach) break;
        }
        return self.exitCode();
    }

    /// Ends the line the remote terminal's output left open, so whatever
    /// this terminal shows next (a shell's prompt) starts on a line of its
    /// own: a shell hung up often writes a last line without its line feed.
    /// Call it once nothing more is written to the sink.
    ///
    /// - `self`: the client.
    /// - Returns: nothing.
    pub fn endLine(self: *Self) void {
        log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });

        if (!self.line_open.swap(false, .acq_rel)) return;
        Self.write(self, "\r\n");
    }

    /// The remote program's exit status, or null when it has not exited
    /// (detached, cut off): `code` only once `finished` says it is written.
    ///
    /// - `self`: the client.
    /// - Returns: the exit status, or null.
    fn exitCode(self: *const Self) ?i32 {
        return if (self.finished.load(.acquire)) self.code else null;
    }

    /// Writes the remote program's output to this terminal (`TtySink.writeFn`).
    ///
    /// - `context`: the client.
    /// - `bytes`: the output.
    fn write(context: *anyopaque, bytes: []const u8) void {
        const self: *Self = @ptrCast(@alignCast(context));
        self.track(bytes);
        const written = if (self.raw) |*terminal| terminal.write(bytes) else std.Io.File.stdout().writeStreamingAll(self.io, bytes);
        written catch |err| {
            log.debug("could not write to the terminal [{t}]", .{err});
        };
    }

    /// Notes whether `bytes`, about to be written, leave their line open.
    ///
    /// - `self`: the client.
    /// - `bytes`: the output about to be written.
    fn track(self: *Self, bytes: []const u8) void {
        if (bytes.len > 0) self.line_open.store(bytes[bytes.len - 1] != '\n', .release);
    }

    /// Notes the remote program's exit status and ends `attach` (`TtySink.exitFn`).
    ///
    /// - `context`: the client.
    /// - `code`: the exit status, or null when there is none.
    fn exit(context: *anyopaque, code: ?i32) void {
        const self: *Self = @ptrCast(@alignCast(context));
        self.code = code;
        self.finished.store(true, .release);
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(TtyClient);
}

test "tty client without a terminal waits for the remote exit" {
    const Remote = struct {
        const Self = @This();

        fn input(_: *anyopaque, _: []const u8) anyerror!void {}
        fn resize(_: *anyopaque, _: u16, _: u16) anyerror!void {}
    };

    var client: mod.TtyClient = .{ .io = std.testing.io, .raw = null };
    defer client.deinit();
    try std.testing.expectEqual(mod.TerminalSize.default, client.size());

    // The remote terminal ends before anyone attaches: attach returns at once.
    client.sink().exit(3);
    var context: u8 = 0;
    const remote: mod.TtyRemote = .{ .context = &context, .inputFn = Remote.input, .resizeFn = Remote.resize };
    try std.testing.expectEqual(@as(?i32, 3), try client.attach(remote));
}

test "tty client knows when output left its line open" {
    // Nothing is written: without a terminal the client writes to stdout,
    // which is the test runner's channel to the build.
    var client: mod.TtyClient = .{ .io = std.testing.io, .raw = null };
    defer client.deinit();

    client.track("whole\r\n");
    try std.testing.expect(!client.line_open.load(.acquire));
    // Ending a line that is not open writes nothing.
    client.endLine();
    client.track("Saving session...");
    try std.testing.expect(client.line_open.load(.acquire));
    client.track("");
    try std.testing.expect(client.line_open.load(.acquire));
}

test "tty remote forwards input and size" {
    const Recorder = struct {
        const Self = @This();

        bytes: usize = 0,
        cols: u16 = 0,

        fn input(context: *anyopaque, bytes: []const u8) anyerror!void {
            const self: *Self = @ptrCast(@alignCast(context));
            self.bytes += bytes.len;
        }

        fn resize(context: *anyopaque, cols: u16, _: u16) anyerror!void {
            const self: *Self = @ptrCast(@alignCast(context));
            self.cols = cols;
        }
    };
    var recorder: Recorder = .{};
    const remote: mod.TtyRemote = .{ .context = &recorder, .inputFn = Recorder.input, .resizeFn = Recorder.resize };
    try remote.input("ls\r");
    try remote.resize(132, 50);
    try std.testing.expectEqual(@as(usize, 3), recorder.bytes);
    try std.testing.expectEqual(@as(u16, 132), recorder.cols);
}
