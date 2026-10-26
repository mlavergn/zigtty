const std = @import("std");
const log = std.log.scoped(.zigtty_key_inspector);
const mod = @import("zigtty");

/// `zigtty keys`: shows each key typed, as the bytes the terminal sent and
/// the key `KeyDecoder` makes of them, until Ctrl-D.
///
/// For finding out what a terminal sends: `ESC [ A` or `ESC O A` for Up,
/// what Option+Left is, whether a paste arrives in one read.
pub const KeyInspector = struct {
    const Self = @This();

    /// How long a lone ESC waits for the rest of a sequence.
    const escape_timeout_ms = 100;

    /// How long each wait for a key lasts.
    const key_poll_ms = 1000;

    terminal: mod.LocalTerminal,

    /// Takes this terminal; it goes raw in `run`.
    ///
    /// - `io`: IO interface for the terminal.
    /// - Returns: the inspector; `error.NotATerminal` when stdin is not one.
    pub fn init(io: std.Io) !Self {
        log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });

        const terminal = try mod.LocalTerminal.init(io);
        if (!terminal.isInteractive()) return error.NotATerminal;
        const self = Self{ .terminal = terminal };
        return self;
    }

    /// Puts the terminal back.
    ///
    /// - `self`: the inspector.
    /// - Returns: nothing.
    pub fn deinit(self: *Self) void {
        self.terminal.deinit();
    }

    /// Shows keys until Ctrl-D or the end of input.
    ///
    /// - `self`: the inspector.
    /// - `writer`: where each read is described; flushed after each.
    /// - Returns: nothing; propagates read and write failures.
    pub fn run(self: *Self, writer: *std.Io.Writer) !void {
        log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });

        try writer.writeAll("Press keys to see their bytes and the keys they decode to; Ctrl-D leaves.\n");
        try writer.flush();
        self.terminal.enterRaw(.keys);
        defer self.terminal.leaveRaw();

        var decoder: mod.KeyDecoder = .{};
        var buffer: [256]u8 = undefined;
        while (true) {
            const read = try self.terminal.read(&buffer, if (decoder.pending()) escape_timeout_ms else key_poll_ms);
            const count = read orelse {
                // A lone ESC: nothing followed it in time.
                if (decoder.cancel()) |event| {
                    try writer.writeAll("  (nothing followed)  keys: ");
                    try Self.writeKey(writer, event);
                    try writer.writeAll("\n");
                    try writer.flush();
                }
                continue;
            };
            if (count == 0) return;

            const bytes = buffer[0..count];
            try writer.writeAll("bytes:");
            for (bytes) |byte| try writer.print(" {x:0>2}", .{byte});
            try writer.writeAll("  \"");
            for (bytes) |byte| try Self.writeEscaped(writer, byte);
            try writer.writeAll("\"  keys:");
            var quit = false;
            for (bytes) |byte| {
                const event = decoder.feed(byte) orelse continue;
                try writer.writeAll(" ");
                try Self.writeKey(writer, event);
                if (event.key == .ctrlD) quit = true;
            }
            if (decoder.pending()) try writer.writeAll(" …");
            try writer.writeAll("\n");
            try writer.flush();
            if (quit) return;
        }
    }

    /// Writes a key's name, and the character for `.char`: a byte of a
    /// UTF-8 character as its value, since it is no character by itself.
    ///
    /// - `writer`: where the name goes.
    /// - `event`: the decoded key.
    /// - Returns: nothing; propagates the writer's failure.
    fn writeKey(writer: *std.Io.Writer, event: mod.KeyEvent) !void {
        if (event.key == .char) {
            if (event.byte >= 0x80) return writer.print("'\\x{x:0>2}'", .{event.byte});
            return writer.print("'{c}'", .{event.byte});
        }
        try writer.print("{t}", .{event.key});
    }

    /// Writes a byte as Zig would spell it in a string.
    ///
    /// - `writer`: where the byte goes.
    /// - `byte`: the byte.
    /// - Returns: nothing; propagates the writer's failure.
    fn writeEscaped(writer: *std.Io.Writer, byte: u8) !void {
        switch (byte) {
            0x1b => try writer.writeAll("\\x1b"),
            '\r' => try writer.writeAll("\\r"),
            '\n' => try writer.writeAll("\\n"),
            '\t' => try writer.writeAll("\\t"),
            '"', '\\' => try writer.print("\\{c}", .{byte}),
            0x20...0x21, 0x23...0x5b, 0x5d...0x7e => try writer.writeByte(byte),
            else => try writer.print("\\x{x:0>2}", .{byte}),
        }
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(KeyInspector);
}

test "key inspector needs a terminal" {
    // Under `zig build test` stdin is not a terminal; where it is one (a
    // Windows test run on a console), the inspector takes it.
    var inspector = KeyInspector.init(std.testing.io) catch |err| {
        try std.testing.expectEqual(error.NotATerminal, err);
        return;
    };
    inspector.deinit();
}

test "key inspector spells bytes as a string would" {
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    for ("\x1b[A\r\"\\a\x7f") |byte| try KeyInspector.writeEscaped(&output.writer, byte);
    try KeyInspector.writeKey(&output.writer, .{ .key = .wordLeft, .byte = 0 });
    try KeyInspector.writeKey(&output.writer, .{ .key = .char, .byte = 'q' });
    try KeyInspector.writeKey(&output.writer, .{ .key = .char, .byte = 0xc3 });
    try KeyInspector.writeKey(&output.writer, .{ .key = .tab, .byte = '\t' });
    try std.testing.expectEqualStrings("\\x1b[A\\r\\\"\\\\a\\x7fwordLeft'q''\\xc3'tab", output.written());
}
