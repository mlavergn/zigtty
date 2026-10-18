const std = @import("std");
const log = std.log.scoped(.zigtty_local_terminal);
const mod = @import("module.zig");

/// This process's own terminal, whatever stdin turns out to be: a terminal,
/// which can be put in raw mode and back, or a pipe or a file, read as it is.
///
/// For callers that run their own loop on one thread, reading typed input
/// between other work (a remote shell pumped between keys, a line REPL that
/// runs one command at a time), where `TtyClient`'s attach does not fit.
/// Raw mode is a `RawTerminal`, so the signals that end the process restore
/// the terminal first. `readKey` names keys for a line editor.
pub const LocalTerminal = struct {
    const Self = @This();

    /// How long `readKey` waits for the rest of an escape sequence before it
    /// takes the ESC as a key of its own.
    const escape_timeout_ms = 100;
    /// How long each wait for a key lasts before `readKey` waits again.
    const key_poll_ms = 1000;
    /// Bytes `readKey` reads at a time: a paste arrives in one read rather
    /// than one per byte.
    const typed_size = 256;

    io: std.Io,
    /// Stdin is a terminal, and so belongs to the person typing.
    interactive: bool = false,
    /// Raw mode, while it is on.
    raw: ?mod.RawTerminal = null,
    /// Escape sequences part way through, for `readKey`.
    keys: mod.KeyDecoder = .{},
    /// What `readKey` has read and not yet decoded: `typed[typed_start..typed_end]`.
    /// `read` hands these out first.
    typed: [typed_size]u8 = undefined,
    typed_start: usize = 0,
    typed_end: usize = 0,

    /// Inspects stdin. Nothing about the terminal changes until `enterRaw`.
    ///
    /// Parameters:
    /// - `io`: IO interface for the terminal.
    ///
    /// Return: the terminal; the error union is reserved for the lifecycle
    /// convention: without a terminal it still reads stdin.
    pub fn init(io: std.Io) !Self {
        log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });

        const interactive = std.Io.File.stdin().isTty(io) catch false;
        const self = Self{ .io = io, .interactive = interactive };
        return self;
    }

    /// Puts the terminal back if raw mode is still on.
    ///
    /// Parameters:
    /// - `self`: the terminal.
    ///
    /// Return: nothing.
    pub fn deinit(self: *Self) void {
        self.leaveRaw();
    }

    /// Whether stdin is a terminal.
    ///
    /// Parameters:
    /// - `self`: the terminal.
    ///
    /// Return: true for a terminal, false for a pipe or a file.
    pub fn isInteractive(self: *const Self) bool {
        return self.interactive;
    }

    /// Whether raw mode is on.
    ///
    /// Parameters:
    /// - `self`: the terminal.
    ///
    /// Return: true between a successful `enterRaw` and `leaveRaw`.
    pub fn isRaw(self: *const Self) bool {
        return self.raw != null;
    }

    /// Puts the terminal in raw mode, or switches it to another. A no-op
    /// without a terminal or when it is already in `mode`.
    ///
    /// Parameters:
    /// - `self`: the terminal.
    /// - `mode`: how raw: `.full` to drive a remote terminal, `.keys` for a
    ///   line editor, `.secret` for a password.
    ///
    /// Return: nothing; a terminal that cannot go raw stays as it was.
    pub fn enterRaw(self: *Self, mode: mod.RawMode) void {
        log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });

        if (!self.interactive) return;
        if (self.raw) |*terminal| {
            if (terminal.mode == mode) return;
            self.leaveRaw();
        }
        self.raw = mod.RawTerminal.init(self.io, mode) catch |err| blk: {
            log.debug("could not make the terminal raw [{t}]", .{err});
            break :blk null;
        };
    }

    /// Puts the terminal back as it was. Safe to call when not raw.
    ///
    /// Parameters:
    /// - `self`: the terminal.
    ///
    /// Return: nothing.
    pub fn leaveRaw(self: *Self) void {
        if (self.raw) |*terminal| terminal.deinit();
        self.raw = null;
    }

    /// The terminal's size.
    ///
    /// Parameters:
    /// - `self`: the terminal.
    ///
    /// Return: columns and rows; `TerminalSize.default` when they cannot be
    /// read.
    pub fn size(self: *const Self) mod.TerminalSize {
        _ = self;
        return mod.RawTerminal.querySize() orelse .default;
    }

    /// Reads stdin, waiting at most `timeout_ms`. Bytes `readKey` read
    /// ahead and has not decoded come first, without waiting.
    ///
    /// Parameters:
    /// - `self`: the terminal.
    /// - `buffer`: where the bytes go.
    /// - `timeout_ms`: how long to wait for input; 0 does not wait.
    ///
    /// Return: the bytes read (0 at the end of input), or null when nothing
    /// arrived in time; propagates read failures.
    pub fn read(self: *Self, buffer: []u8, timeout_ms: u32) !?usize {
        if (self.typed_start < self.typed_end) {
            const count = @min(buffer.len, self.typed_end - self.typed_start);
            @memcpy(buffer[0..count], self.typed[self.typed_start..][0..count]);
            self.typed_start += count;
            return count;
        }
        return mod.RawTerminal.readInput(buffer, timeout_ms);
    }

    /// Reads one key, waiting for it. Meant for `.keys` mode; it reads
    /// whatever stdin holds, up to `typed_size` bytes at a time, and keeps
    /// what follows the key for the next call (or `read`). Stdin read ahead
    /// is this process's: a program it starts does not see those bytes.
    ///
    /// Parameters:
    /// - `self`: the terminal.
    ///
    /// Return: the key, or null at the end of input; propagates read failures.
    pub fn readKey(self: *Self) !?mod.KeyEvent {
        while (true) {
            while (self.typed_start < self.typed_end) {
                const byte = self.typed[self.typed_start];
                self.typed_start += 1;
                if (self.keys.feed(byte)) |event| return event;
            }
            const waiting = self.keys.pending();
            const count = try mod.RawTerminal.readInput(&self.typed, if (waiting) escape_timeout_ms else key_poll_ms) orelse {
                if (waiting) return self.keys.cancel();
                continue;
            };
            if (count == 0) return self.keys.cancel();
            self.typed_start = 0;
            self.typed_end = count;
        }
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(LocalTerminal);
}

test "local terminal decodes keys from what it read ahead, and read hands out the rest" {
    var terminal: mod.LocalTerminal = .{ .io = std.testing.io };
    defer terminal.deinit();
    // As one read of a paste would leave them: an arrow, then two characters.
    const typed = "\x1b[Aab";
    @memcpy(terminal.typed[0..typed.len], typed);
    terminal.typed_end = typed.len;

    try std.testing.expectEqual(mod.Key.up, (try terminal.readKey()).?.key);
    try std.testing.expectEqual(mod.KeyEvent{ .key = .char, .byte = 'a' }, (try terminal.readKey()).?);
    var buffer: [8]u8 = undefined;
    const count = (try terminal.read(&buffer, 0)).?;
    try std.testing.expectEqualStrings("b", buffer[0..count]);
}

test "local terminal without a terminal stays cooked and has a size" {
    // Under `zig build test` stdin is not a terminal.
    var terminal: mod.LocalTerminal = .{ .io = std.testing.io };
    defer terminal.deinit();
    try std.testing.expect(!terminal.isInteractive());
    terminal.enterRaw(.full);
    try std.testing.expect(!terminal.isRaw());
    terminal.leaveRaw();

    const dims = terminal.size();
    try std.testing.expect(dims.cols > 0 and dims.rows > 0);
}
