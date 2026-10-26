const std = @import("std");
const log = std.log.scoped(.zigtty_client);
const cli = @import("module.zig");
const mod = @import("zigtty");
const builtin = @import("builtin");

/// A program on a pseudo-terminal, as a `TtyClient`'s remote terminal: its
/// output pumped to the client's sink on a worker, keys and sizes written
/// back.
const LocalSession = struct {
    const Self = @This();

    /// Bytes read from the terminal per write to the sink.
    const chunk_size = 16 * 1024;

    pty: mod.Pty,
    sink: mod.TtySink,
    /// Set by the pump as its last act.
    done: std.atomic.Value(bool) = .init(false),

    /// The worker: the program's output to the sink, then its exit status.
    fn pump(self: *Self) void {
        defer self.done.store(true, .release);

        var buffer: [chunk_size]u8 = undefined;
        while (true) {
            const count = self.pty.read(&buffer) catch |err| {
                log.warn("could not read the program's output [{t}]", .{err});
                break;
            };
            if (count == 0) break;
            self.sink.write(buffer[0..count]);
        }
        self.sink.exit(self.pty.wait());
    }

    /// Where the client's keys and sizes go.
    ///
    /// - `self`: the session, which must stay at one address while the
    ///   remote is in use.
    /// - Returns: the remote.
    fn remote(self: *Self) mod.TtyRemote {
        return .{ .context = self, .inputFn = Self.input, .resizeFn = Self.resize };
    }

    /// Writes typed keys to the program (`TtyRemote.inputFn`).
    ///
    /// - `context`: the session.
    /// - `bytes`: the keys.
    /// - Returns: nothing; propagates the terminal's failure.
    fn input(context: *anyopaque, bytes: []const u8) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(context));
        // A program that reads nothing loses the keys, not the session:
        // `attach` would end it on an error.
        self.pty.write(bytes) catch |err| {
            // POSIX only: Windows's writes have no such bound.
            const failure: anyerror = err;
            if (failure != error.Timeout) return err;
        };
    }

    /// Passes a new size on to the program's terminal (`TtyRemote.resizeFn`).
    ///
    /// - `context`: the session.
    /// - `cols`, `rows`: the size.
    /// - Returns: nothing; never fails.
    fn resize(context: *anyopaque, cols: u16, rows: u16) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(context));
        self.pty.resize(cols, rows);
    }
};

/// The demo CLI: runs the login shell, or a command, on a pseudo-terminal in
/// this terminal until it exits or the operator detaches with `~.`; or one
/// of the subcommands (`execute`).
///
/// Everything the executable does lives here rather than in `main`, so it
/// stays reachable from the unit tests below.
pub const Client = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    io: std.Io,
    environ: std.process.Environ,

    /// Constructs a client bound to the process capabilities.
    ///
    /// - `allocator`: allocator for the pseudo-terminal's scratch.
    /// - `io`: IO interface for the terminal and the pump.
    /// - `environ`: this process's environment, which the program inherits.
    /// - Returns: an initialized `Client`; the error union is reserved for the
    ///   lifecycle convention and yields no error today.
    pub fn init(allocator: std.mem.Allocator, io: std.Io, environ: std.process.Environ) !Self {
        log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });
        const self = Self{ .allocator = allocator, .io = io, .environ = environ };
        return self;
    }

    /// Releases the client.
    ///
    /// - `self`: the client to tear down.
    /// - Returns: nothing.
    pub fn deinit(self: *Self) void {
        _ = self;
    }

    /// Does what the command line asked for.
    ///
    /// - `self`: the client.
    /// - `writer`: stdout.
    /// - `command`: the parsed command.
    /// - `term`: this terminal's type, for a program's `TERM`.
    /// - Returns: the exit status to leave with; propagates what the command
    ///   failed with (`error.NoDevice`, `error.NotATerminal`,
    ///   `error.SerialUnsupported` on Windows, and the library's).
    pub fn execute(self: *const Self, writer: *std.Io.Writer, command: cli.CliCommand, term: []const u8) !u8 {
        log.debug("{s}:{d} :: {s} {t}", .{ @src().file, @src().line, @src().fn_name, command });

        switch (command) {
            .help => {
                try writer.writeAll(cli.CliArgs.usage);
                try writer.flush();
                return 0;
            },
            .shell => |argv| {
                const code = try self.run(writer, argv, term) orelse return 1;
                // Windows's codes are 32 bits (0xC0000005 for a crash): one a
                // byte cannot hold is a failure, never what its low byte says.
                return std.math.cast(u8, code) orelse 1;
            },
            .serial => |args| {
                if (builtin.os.tag == .windows) return error.SerialUnsupported else {
                    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
                    var console = try cli.SerialConsole.init(self.io, args.device, &path_buffer, args.baud);
                    defer console.deinit();
                    return console.run(writer);
                }
            },
            .screen => |args| {
                var capture = try cli.ScreenCapture.init(self.allocator, self.io, self.environ);
                defer capture.deinit();
                return capture.run(writer, args.argv, args.wait_ms);
            },
            .keys => {
                var inspector = try cli.KeyInspector.init(self.io);
                defer inspector.deinit();
                try inspector.run(writer);
                return 0;
            },
        }
    }

    /// What to tell the operator about a failure `execute` returned.
    ///
    /// - `err`: the failure.
    /// - Returns: a sentence for stderr; the error's name for one it does not
    ///   know.
    pub fn describe(err: anyerror) []const u8 {
        return switch (err) {
            error.NoDevice => "no USB-serial adapter found; name the device (zigtty serial /dev/cu.usbserial-210)",
            error.FileNotFound => "no such device or program",
            error.AccessDenied, error.PermissionDenied => "permission denied",
            error.DeviceBusy => "the device is in use",
            error.UnsupportedBaudRate, error.BaudRateRejected => "the device cannot run at that rate",
            error.NotATerminal => "this needs a terminal",
            error.SerialUnsupported => "serial ports are not supported on Windows yet",
            error.TtyUnavailable => "the program could not be started",
            else => @errorName(err),
        };
    }

    /// Runs `command`, or the login shell, in this terminal.
    ///
    /// - `self`: the client.
    /// - `writer`: destination for the detach hint; flushed before the
    ///   program starts.
    /// - `command`: the program and its arguments, or null for the login
    ///   shell.
    /// - `term`: this terminal's type, for the program's `TERM`.
    /// - Returns: the program's exit status, or null when it was detached or a
    ///   signal ended it; propagates `Pty.spawn` and terminal failures.
    pub fn run(self: *const Self, writer: *std.Io.Writer, command: ?[]const []const u8, term: []const u8) !?i32 {
        log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });

        var client = try mod.TtyClient.init(self.io);
        defer client.deinit();

        var session: LocalSession = .{
            .pty = try mod.Pty.spawn(self.allocator, self.io, self.environ, command, client.size(), term),
            .sink = client.sink(),
        };
        defer session.pty.deinit();
        // At its final address now: Windows can close the console when the
        // program exits.
        session.pty.watch();

        try writer.print("{s}.\r\n", .{mod.TtyClient.detach_hint});
        try writer.flush();

        var pump = try self.io.concurrent(LocalSession.pump, .{&session});
        const code = client.attach(session.remote()) catch |err| blk: {
            log.warn("terminal failed [{t}]", .{err});
            break :blk null;
        };
        // Detached: end the program, so the pump reaches the end.
        if (!session.done.load(.acquire)) session.pty.hangup();
        pump.await(self.io);
        // After the pump: a hung-up shell's last words come after the detach.
        client.endLine();
        return code;
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(Client);
}

test "client runs a command on a pseudo-terminal" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    var client = try Client.init(allocator, std.testing.io, .{ .block = .empty });
    defer client.deinit();

    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    // No terminal under the test runner: the output goes to stdout and the
    // client waits for the exit.
    try std.testing.expectEqual(@as(?i32, 7), try client.run(&output.writer, &.{ "/bin/sh", "-c", "exit 7" }, "vt100"));
    try std.testing.expect(std.mem.startsWith(u8, output.written(), "To disconnect"));
}

test "client prints the usage and runs a subcommand" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    var client = try Client.init(allocator, std.testing.io, .{ .block = .empty });
    defer client.deinit();

    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    try std.testing.expectEqual(@as(u8, 0), try client.execute(&output.writer, .help, ""));
    try std.testing.expect(std.mem.startsWith(u8, output.written(), "usage: zigtty"));
    try std.testing.expectEqualStrings("this needs a terminal", Client.describe(error.NotATerminal));
    try std.testing.expectEqualStrings("Unexpected", Client.describe(error.Unexpected));
    // Where stdin is a terminal (a test run on one), `keys` would wait for Ctrl-D.
    if (!(std.Io.File.stdin().isTty(std.testing.io) catch false)) {
        try std.testing.expectError(error.NotATerminal, client.execute(&output.writer, .keys, ""));
    }
    try std.testing.expectEqual(@as(u8, 2), try client.execute(&output.writer, .{ .screen = .{ .argv = &.{ "/bin/sh", "-c", "exit 2" } } }, ""));
}
