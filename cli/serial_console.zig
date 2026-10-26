const std = @import("std");
const log = std.log.scoped(.zigtty_serial_console);
const mod = @import("zigtty");

/// `zigtty serial`: a serial device driven from this terminal, as `screen
/// /dev/cu.usbserial-210 115200` would, until the operator leaves (Return,
/// `~`, `.`) or the device goes away.
///
/// What is typed goes to the device through `SerialPort.writeTyped`, so
/// Return is the device's line ending (the default, a carriage return, as a
/// device's own console wants). What the device sends is written as it
/// arrives, except that a bare line feed is written as CR LF: this terminal
/// is raw, and a lone LF would move down without returning to the first
/// column. macOS and Linux; `void` on Windows.
pub const SerialConsole = struct {
    const Self = @This();

    /// The line rate when none is given: the common one for USB-serial
    /// adapters and boards' consoles.
    pub const default_baud: u32 = 115200;

    /// How long each read of the device waits before the reader checks
    /// whether the operator has left.
    const poll_ms = 100;

    /// Bytes read from the device per write to this terminal.
    const chunk_size = 4096;

    io: std.Io,
    port: mod.SerialPort,
    /// Where the device's output goes; set by `run` before the reader starts.
    sink: ?mod.TtySink = null,
    /// Set when the operator leaves, so the reader stops.
    leaving: std.atomic.Value(bool) = .init(false),
    /// The device failed, went away, or would not take a key: `run` reports
    /// it in its exit status.
    failed: std.atomic.Value(bool) = .init(false),
    /// The device's last byte was a CR, so an LF that starts the next chunk
    /// already ends its line. Used by the reader only.
    after_cr: bool = false,

    /// Opens the device.
    ///
    /// - `io`: IO interface for the device, this terminal and the reader.
    /// - `device`: its path, or null for the first USB-serial adapter
    ///   (`SerialPort.findUsb`).
    /// - `path_buffer`: holds the path found; must outlive the console.
    /// - `baud`: the line rate, or null for `default_baud`.
    /// - Returns: the console; `error.NoDevice` when none was named or found;
    ///   propagates `SerialPort.init`'s failures.
    pub fn init(io: std.Io, device: ?[]const u8, path_buffer: []u8, baud: ?u32) !Self {
        log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });

        const path = device orelse (try mod.SerialPort.findUsb(io, path_buffer)) orelse return error.NoDevice;
        const port = try mod.SerialPort.init(io, path, .{ .baud = baud orelse default_baud, .read_timeout_ms = poll_ms });
        const self = Self{ .io = io, .port = port };
        return self;
    }

    /// Closes the device.
    ///
    /// - `self`: the console.
    /// - Returns: nothing.
    pub fn deinit(self: *Self) void {
        self.port.deinit();
    }

    /// Runs the console until the operator leaves or the device goes away.
    ///
    /// - `self`: the console, at the address it keeps until `deinit`.
    /// - `writer`: where the greeting goes; flushed before the console starts.
    /// - Returns: the exit status: 0 when the operator left, 1 when the
    ///   device or this terminal failed or the device went away; propagates
    ///   terminal and task failures.
    pub fn run(self: *Self, writer: *std.Io.Writer) !u8 {
        log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });

        var client = try mod.TtyClient.init(self.io);
        defer client.deinit();
        self.sink = client.sink();

        try writer.print("Connected to {s}. {s}.\r\n", .{ self.port.path, mod.TtyClient.detach_hint });
        try writer.flush();

        var reader = try self.io.concurrent(Self.pump, .{self});
        _ = client.attach(self.remote()) catch |err| {
            log.warn("terminal failed [{t}]", .{err});
            self.failed.store(true, .release);
        };
        self.leaving.store(true, .release);
        reader.await(self.io);
        client.endLine();
        return if (self.failed.load(.acquire)) 1 else 0;
    }

    /// The reader: the device's output to the sink, until the operator
    /// leaves or the device goes away.
    fn pump(self: *Self) void {
        const sink = self.sink orelse return;
        var buffer: [chunk_size]u8 = undefined;
        // Every byte an LF made CR LF.
        var shown: [2 * chunk_size]u8 = undefined;
        while (!self.leaving.load(.acquire)) {
            const count = self.port.read(&buffer) catch |err| switch (err) {
                error.Timeout => continue,
                else => {
                    log.warn("the device failed [{t}]", .{err});
                    self.failed.store(true, .release);
                    break;
                },
            };
            // The other end has gone: a USB adapter unplugged.
            if (count == 0) {
                log.warn("the device went away", .{});
                self.failed.store(true, .release);
                break;
            }
            var out: std.Io.Writer = .fixed(&shown);
            Self.expandNewlines(&out, buffer[0..count], &self.after_cr) catch |err| {
                log.warn("device output not shown [{t}]", .{err});
                continue;
            };
            sink.write(out.buffered());
        }
        if (!self.leaving.load(.acquire)) sink.exit(null);
    }

    /// Where the client's keys go: the device. A size means nothing to it.
    ///
    /// - `self`: the console, which must stay at one address while the
    ///   remote is in use.
    /// - Returns: the remote.
    fn remote(self: *Self) mod.TtyRemote {
        return .{ .context = self, .inputFn = Self.input, .resizeFn = Self.resize };
    }

    /// Sends typed keys to the device (`TtyRemote.inputFn`).
    ///
    /// - `context`: the console.
    /// - `bytes`: the keys, each Return as the device's line ending.
    /// - Returns: nothing; propagates the device's failure.
    fn input(context: *anyopaque, bytes: []const u8) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(context));
        // `attach` ends the session on a failed write, without a word.
        self.port.writeTyped(bytes) catch |err| {
            log.warn("the device did not take the keys [{t}]", .{err});
            self.failed.store(true, .release);
            return err;
        };
    }

    /// Writes `bytes` with each bare LF (one no CR comes right before) as
    /// CR LF.
    ///
    /// - `writer`: where the bytes go.
    /// - `bytes`: a chunk of the device's output.
    /// - `after_cr`: whether the chunk before ended with a CR; updated.
    /// - Returns: nothing; propagates the writer's failure.
    fn expandNewlines(writer: *std.Io.Writer, bytes: []const u8, after_cr: *bool) std.Io.Writer.Error!void {
        for (bytes) |byte| {
            if (byte == '\n' and !after_cr.*) try writer.writeByte('\r');
            try writer.writeByte(byte);
            after_cr.* = byte == '\r';
        }
    }

    /// Ignores a new size: a device has none (`TtyRemote.resizeFn`).
    ///
    /// - `context`: the console.
    /// - `cols`, `rows`: the size.
    /// - Returns: nothing; never fails.
    fn resize(context: *anyopaque, cols: u16, rows: u16) anyerror!void {
        _ = context;
        _ = cols;
        _ = rows;
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(SerialConsole);
}

test "serial console ends when the device goes away" {
    // `/dev/null` reads as a device whose other end has gone; with no
    // terminal under the test runner, nothing is typed.
    const io = std.testing.io;
    var path_buffer: [64]u8 = undefined;
    var console = try SerialConsole.init(io, "/dev/null", &path_buffer, null);
    defer console.deinit();

    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    // A device that went away is a failure, not the operator leaving.
    try std.testing.expectEqual(@as(u8, 1), try console.run(&output.writer));
    try std.testing.expect(std.mem.startsWith(u8, output.written(), "Connected to /dev/null."));
}

test "serial console shows a bare line feed as CR LF, across chunks too" {
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var after_cr = false;
    try SerialConsole.expandNewlines(&output.writer, "a\nb\r\nc\r", &after_cr);
    try std.testing.expect(after_cr);
    // The LF that ends a line split after its CR is left alone.
    try SerialConsole.expandNewlines(&output.writer, "\nd\n", &after_cr);
    try std.testing.expectEqualStrings("a\r\nb\r\nc\r\nd\r\n", output.written());
}
