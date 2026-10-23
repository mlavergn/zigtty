const std = @import("std");
const log = std.log.scoped(.zigtty_pty_session);
const mod = @import("module.zig");
const builtin = @import("builtin");

/// A CLI running on a pseudoterminal, and what it has printed.
///
/// The first of three layers, and the only one that touches the operating
/// system: this produces the bytes, `VtDecoder` says what they ask for, and
/// `VtScreen` is the screen they ask about. Reach for it when a program has to
/// be run the way a terminal would run it rather than behind a pipe — an
/// interactive CLI checks `isatty` and refuses its interactive mode otherwise.
///
/// The program runs on a `Pty`. POSIX: it leads a session of its own, with
/// the pseudoterminal as its controlling terminal and in front of it, so a
/// resize reaches it as `SIGWINCH`. Windows: a pseudo console (ConPTY), in a
/// job of its own. Either way `terminate` reaches whatever it started.
///
/// On Windows the bytes are ConPTY's, not the program's: the console
/// repaints what changed, with its own escapes (and asks for win32 input
/// mode, which the session never sends).
///
/// It does not answer a program's terminal queries: a program that asks for
/// its status (`ESC[5n`) or its cursor (`ESC[6n`) and waits for the reply —
/// vaxis does, to wake its input thread when it quits — waits forever unless
/// whoever reads the session answers them as a terminal would.
///
/// Both readings of the output are kept. `raw` is the bytes untouched, for a
/// consumer with a real emulator to render; `screen` is what `VtDecoder` and
/// `VtScreen` make of the same bytes, for one without.
pub const PtySession = struct {
    const Self = @This();

    /// Refuse anything larger in one write.
    pub const max_prompt_len = 32 * 1024;

    /// End of text, the byte a terminal sends for Ctrl-C.
    const etx: u8 = 0x03;

    /// Escape, the byte a terminal sends for the Esc key.
    const esc: u8 = 0x1b;

    /// How long the CLI is given to act on `SIGTERM` before `SIGKILL`. Long
    /// enough for a graceful exit, short enough that quitting feels immediate.
    const terminate_grace_ms: u64 = 200;

    /// Size the terminal starts at, unless `PtySessionOptions.size` names
    /// one, until the caller's own arrives through
    /// `resize`. Only the fallback matters: the CLI lays its output out to
    /// fit, and a size it never hears about again would wrap every line
    /// against a pane of a different width.
    pub const initial_columns: u16 = 120;
    pub const initial_rows: u16 = 40;

    allocator: std.mem.Allocator,
    io: std.Io,
    /// The program on its pseudoterminal: writes reach its stdin, reads
    /// return whatever it printed.
    pty: mod.Pty,
    /// Raw bytes kept at least before the oldest are dropped.
    raw_limit: usize,
    /// How the child ended, once the reader has reaped it. Guarded by `mutex`.
    term: ?std.process.Child.Term = null,
    /// Raw bytes exactly as the terminal produced them: what the consumer's
    /// emulator renders, and what the decoder's output is compared against.
    raw: std.ArrayList(u8) = .empty,
    /// How many bytes the ring has already dropped off the front of `raw`.
    ///
    /// Added to `raw.items.len` this is the total the terminal has ever
    /// produced, which is the offset a reader resumes from. A reader cannot
    /// resume from a plain index into `raw`, because a trim renumbers every one
    /// of them.
    raw_base: usize = 0,
    /// The same bytes as a screen, which is the only reading of them that can
    /// represent a program painting by cursor address. Owns its own decoder.
    screen: mod.vt.VtScreen,
    /// Guards `raw`, `screen` and `term` between the reader task and callers.
    mutex: std.Io.Mutex = .init,
    /// Cleared when the reader sees end of stream.
    alive: std.atomic.Value(bool) = .init(true),
    /// Reader task for the terminal.
    group: std.Io.Group = .init,
    /// Set once `start` has the reader running; until then `deinit` reaps the program itself.
    reading: bool = false,

    /// Starts a program with its arguments on a new pseudoterminal, as `options` says; `start` then begins capturing its output.
    ///
    /// Parameters:
    /// - `allocator`: backs the session's buffers; must outlive it.
    /// - `io`: IO capability for spawning and reading.
    /// - `environ_map`: full child environment; borrowed, and `TERM` is set on it.
    /// - `options`: argv, directory, output kept.
    ///
    /// Return: the session, its program running; caller stores it, calls `start` once it has its final address, and `deinit`; `error.TtyUnavailable` when the program cannot be found or started, `error.OutOfMemory`.
    pub fn init(allocator: std.mem.Allocator, io: std.Io, environ_map: *std.process.Environ.Map, options: mod.PtySessionOptions) !Self {
        log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });

        // The consumer runs a terminal emulator, so the CLI is asked for the
        // real thing: a dumb terminal would deny it colour, cursor addressing,
        // and the full-screen interface the emulator exists to show. It has
        // to name a terminfo entry the CLI knows, and match what the
        // consumer's emulator implements: xterm.js implements xterm's.
        try environ_map.put("TERM", mod.Pty.default_term);

        const size = Self.screenSize(options.size orelse mod.tty.TerminalSize{ .cols = initial_columns, .rows = initial_rows });
        var pty = try mod.Pty.init(allocator, io, options.argv, environ_map, options.cwd, size);
        errdefer {
            pty.kill();
            _ = pty.waitTerm();
            pty.deinit();
        }

        const screen = try mod.vt.VtScreen.init(allocator, size.cols, size.rows);
        const self = Self{
            .allocator = allocator,
            .io = io,
            .pty = pty,
            .raw_limit = options.raw_limit,
            .screen = screen,
        };
        return self;
    }

    /// Stops the CLI and releases everything the session owns.
    ///
    /// Parameters:
    /// - `self`: the session to tear down; invalid afterwards.
    ///
    /// Return: nothing.
    pub fn deinit(self: *Self) void {
        self.alive.store(false, .release);

        // Stop the program first, then join the reader: its read ends on its
        // own once the program is gone. Closing the terminal first would pull
        // it from under that read.
        self.terminate();
        if (self.reading) self.group.await(self.io) catch |err| log.warn("the session's reader did not join cleanly [{t}]", .{err});
        // Reaped already, by the reader or by `terminate`; otherwise now.
        _ = self.pty.waitTerm();

        self.pty.deinit();
        self.screen.deinit();
        self.raw.deinit(self.allocator);
    }

    /// Begins capturing the CLI's output on a reader task.
    ///
    /// Parameters:
    /// - `self`: the session, at the address it keeps until `deinit` (the reader holds it).
    ///
    /// Return: nothing; `error.TtyUnavailable` when the reader task is refused (the caller still calls `deinit`).
    pub fn start(self: *Self) !void {
        log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });

        try self.pty.startReader(self.io, &self.group, pumpLoop, self);
        self.reading = true;
        log.info("interactive session started", .{});
    }

    /// Writes a prompt to the CLI and submits it.
    ///
    /// The prompt is text, not keys: its control bytes other than tab and
    /// line breaks are dropped (`writeNormalized`), as a terminal drops them
    /// from pasted text. An escape in it could otherwise end the bracketed
    /// paste early (`ESC[201~`), so the lines after it are submitted one by
    /// one, and a Ctrl-C or Ctrl-D in it would reach the CLI as a key.
    /// `sendKeys` sends keys.
    ///
    /// Parameters:
    /// - `self`: the running session.
    /// - `prompt`: text to send; borrowed.
    ///
    /// Return: nothing; `error.EmptyInput` when nothing but control bytes is left, `error.InputTooLong` past `max_prompt_len`, `error.TtyClosed` once the CLI has exited, `error.TtyUnavailable` when the write fails, `error.OutOfMemory`.
    pub fn send(self: *const Self, prompt: []const u8) !void {
        log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });

        if (prompt.len > max_prompt_len) return error.InputTooLong;
        const kept = for (prompt) |byte| {
            if (isPromptByte(byte)) break true;
        } else false;
        if (!kept) return error.EmptyInput;
        if (!self.alive.load(.acquire)) return error.TtyClosed;

        var payload: std.Io.Writer.Allocating = .init(self.allocator);
        defer payload.deinit();

        const multiline = std.mem.findScalar(u8, prompt, '\n') != null or
            std.mem.findScalar(u8, prompt, '\r') != null;

        // Each step prevents a specific failure:
        // 1. Line endings are normalized so the trailing CR is the *only* submit
        //    byte — the CLI treats a bare CR at its prompt as Enter — and the
        //    other control bytes dropped, so the text cannot end the paste.
        // 2. Multi-line text is wrapped in bracketed-paste markers so embedded
        //    newlines arrive as one literal block, not a submit per line.
        // 3. The submit CR goes *after* the closing marker, so it still submits.
        if (multiline) payload.writer.writeAll("\x1b[200~") catch return error.OutOfMemory;
        writeNormalized(&payload.writer, prompt) catch return error.OutOfMemory;
        if (multiline) payload.writer.writeAll("\x1b[201~") catch return error.OutOfMemory;
        payload.writer.writeAll("\r") catch return error.OutOfMemory;

        log.debug("sending {d} byte(s) to the session", .{payload.written().len});
        try self.sendKeys(payload.written());
    }

    /// Writes bytes to the CLI unmodified, as keys typed at its terminal.
    ///
    /// Parameters:
    /// - `self`: the running session.
    /// - `bytes`: what a terminal would send for the keys; borrowed.
    ///
    /// Return: nothing; `error.TtyClosed` when the CLI has exited, `error.TtyUnavailable` when the write fails.
    pub fn sendKeys(self: *const Self, bytes: []const u8) !void {
        // Not through `send`: its normalisation, bracketed paste and submit CR
        // are right for a prompt and wrong for a forwarded key.
        if (!self.alive.load(.acquire)) return error.TtyClosed;
        self.pty.write(bytes) catch |err| {
            log.warn("could not write to the session [{t}]", .{err});
            return error.TtyUnavailable;
        };
    }

    /// Sends Ctrl-C to the CLI as a keystroke.
    ///
    /// Parameters:
    /// - `self`: the running session.
    ///
    /// Return: nothing; `error.TtyClosed` when the CLI has exited, `error.TtyUnavailable` when the write fails.
    pub fn interrupt(self: *const Self) !void {
        log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });

        // A keystroke, not a signal: a raw-mode CLI reads its own keys, and
        // the line discipline turns it into `SIGINT` for one that does not.
        return self.sendKeys(&.{etx});
    }

    /// Sends the Esc key to the CLI.
    ///
    /// Parameters:
    /// - `self`: the running session.
    ///
    /// Return: nothing; `error.TtyClosed` when the CLI has exited, `error.TtyUnavailable` when the write fails.
    pub fn escape(self: *const Self) !void {
        log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });

        return self.sendKeys(&.{esc});
    }

    /// Ends the program and whatever it started: asked first (`SIGTERM` to its session; on Windows its console closed), a grace period to go on its own, then killed (`SIGKILL`; on Windows its job ended).
    ///
    /// The session stays: its output is still read (on Windows, what the console already holds), and the reader reports how the program ended, so `exitStatus` then says.
    ///
    /// Parameters:
    /// - `self`: the session.
    ///
    /// Return: nothing.
    pub fn terminate(self: *Self) void {
        log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });

        self.pty.stop(self.io, terminate_grace_ms);
    }

    /// Says how the program ended, once the reader has reaped it.
    ///
    /// Parameters:
    /// - `self`: the session.
    ///
    /// Return: its exit code or signal; null while it runs.
    pub fn exitStatus(self: *Self) ?std.process.Child.Term {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.term;
    }

    /// Counts the raw bytes dropped off the front to keep the output bounded.
    ///
    /// Parameters:
    /// - `self`: the session.
    ///
    /// Return: how many bytes `rawSnapshotOwned` no longer holds.
    pub fn rawDropped(self: *Self) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.raw_base;
    }

    /// Renders what is currently on the session's screen as text.
    ///
    /// Parameters:
    /// - `self`: the session.
    /// - `allocator`: owns the returned text.
    ///
    /// Return: the screen text, caller-owned; `error.OutOfMemory`.
    pub fn snapshotOwned(self: *Self, allocator: std.mem.Allocator) std.mem.Allocator.Error![]u8 {
        // A terminal repaints in place, so overwritten lines are gone rather
        // than kept above their replacement.
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.screen.renderOwned(allocator);
    }

    /// Copies all raw terminal bytes still retained.
    ///
    /// Parameters:
    /// - `self`: the session.
    /// - `allocator`: owns the returned copy.
    ///
    /// Return: the raw bytes, caller-owned; `error.OutOfMemory`.
    pub fn rawSnapshotOwned(self: *Self, allocator: std.mem.Allocator) std.mem.Allocator.Error![]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return allocator.dupe(u8, self.raw.items);
    }

    /// Copies the raw terminal bytes produced after `offset`.
    ///
    /// Parameters:
    /// - `self`: the session.
    /// - `allocator`: owns the returned bytes.
    /// - `offset`: total bytes the reader has already seen; `0` for everything retained.
    ///
    /// Return: the new bytes and the offset to resume from, which the caller `deinit`s; `error.OutOfMemory`.
    pub fn rawSinceOwned(self: *Self, allocator: std.mem.Allocator, offset: usize) std.mem.Allocator.Error!mod.PtyRawSlice {
        // An emulator is fed a stream, not a snapshot: replaying bytes it has
        // rendered would re-run their escapes. Asking only for what is new also
        // keeps a multi-byte character or escape whole across two reads.
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const total = self.raw_base + self.raw.items.len;
        // A reader that fell behind the ring gets the oldest bytes still held.
        // It has lost the bytes between, and its emulator will render the first
        // of these mid-sequence; there is nothing left to hand it instead.
        const from = @max(offset, self.raw_base);
        if (from >= total) return try mod.PtyRawSlice.init(allocator, &.{}, total);

        const bytes = try allocator.dupe(u8, self.raw.items[from - self.raw_base ..]);
        return try mod.PtyRawSlice.init(allocator, bytes, total);
    }

    /// Resizes the terminal and its screen model; the program gets `SIGWINCH`.
    ///
    /// Parameters:
    /// - `self`: the running session.
    /// - `columns`: visible columns; clamped to `1..VtScreen.max_dimension`.
    /// - `rows`: visible rows; clamped the same way.
    ///
    /// Return: nothing; `error.TtyClosed` when the CLI has exited, `error.OutOfMemory` (the terminal keeps its size).
    pub fn resize(self: *Self, columns: u16, rows: u16) !void {
        log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });

        if (!self.alive.load(.acquire)) return error.TtyClosed;
        const size = Self.screenSize(.{ .cols = columns, .rows = rows });

        // The screen has to agree with the terminal it is modelling, or every
        // line the CLI now writes for the new width wraps at the old one: the
        // screen first, since only it can fail, and both under the lock, so
        // two resizes cannot leave them at different sizes.
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.screen.resize(size.cols, size.rows);
        self.pty.resize(size.cols, size.rows);

        log.debug("terminal resized to {d}x{d}", .{ size.cols, size.rows });
    }

    /// Reports whether the CLI is still running.
    ///
    /// Parameters:
    /// - `self`: the session to check.
    ///
    /// Return: true while the CLI is running.
    pub fn isAlive(self: *const Self) bool {
        return self.alive.load(.acquire);
    }

    /// A size the screen can model, so the terminal is never wider or taller
    /// than the screen that follows it.
    fn screenSize(size: mod.tty.TerminalSize) mod.tty.TerminalSize {
        const limit = mod.vt.VtScreen.max_dimension;
        return .{ .cols = std.math.clamp(size.cols, 1, limit), .rows = std.math.clamp(size.rows, 1, limit) };
    }

    /// Writes text with every CRLF or bare CR collapsed to a single LF, and
    /// every other control byte but tab dropped (`isPromptByte`).
    ///
    /// Parameters:
    /// - `writer`: destination for the normalized text.
    /// - `text`: the text to write.
    ///
    /// Return: nothing; propagates writer errors.
    fn writeNormalized(writer: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
        var i: usize = 0;
        while (i < text.len) : (i += 1) {
            if (text[i] == '\r') {
                // Swallow the LF of a CRLF pair so it becomes one newline.
                if (i + 1 < text.len and text[i + 1] == '\n') i += 1;
                try writer.writeAll("\n");
            } else if (isPromptByte(text[i])) {
                try writer.writeByte(text[i]);
            }
        }
    }

    /// Reports whether a byte belongs in a prompt: anything but a control
    /// byte (C0 or DEL), except tab and the line breaks.
    ///
    /// Parameters:
    /// - `byte`: the byte to classify.
    ///
    /// Return: true when `send` keeps it.
    fn isPromptByte(byte: u8) bool {
        return switch (byte) {
            '\t', '\n', '\r' => true,
            0x00...0x08, 0x0b...0x0c, 0x0e...0x1f, 0x7f => false,
            else => true,
        };
    }

    /// Reads the terminal until the CLI exits, recording everything it
    /// prints, then reaps it and keeps how it ended.
    ///
    /// Parameters:
    /// - `self`: the session to read from.
    ///
    /// Return: nothing.
    fn pumpLoop(self: *Self) void {
        // SAFETY: only the prefix each read fills is used.
        var chunk: [8 * 1024]u8 = undefined;
        while (true) {
            // 0 once the CLI has exited and its output is drained.
            const count = self.pty.read(&chunk) catch |err| {
                log.debug("the session's terminal went away [{t}]", .{err});
                break;
            };
            if (count == 0) break;
            self.append(chunk[0..count]) catch |err| {
                log.warn("could not record session output [{t}]", .{err});
            };
        }

        self.alive.store(false, .release);
        const term = self.pty.waitTerm();
        self.mutex.lockUncancelable(self.io);
        self.term = term;
        self.mutex.unlock(self.io);
        log.info("interactive session ended", .{});
    }

    /// Records output both raw and painted onto the screen.
    ///
    /// Parameters:
    /// - `self`: the session recording the output.
    /// - `bytes`: raw terminal output; borrowed.
    ///
    /// Return: nothing; propagates lock and allocation failure.
    fn append(self: *Self, bytes: []const u8) (std.Io.Cancelable || std.mem.Allocator.Error)!void {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);

        try self.raw.appendSlice(self.allocator, bytes);
        try self.screen.write(bytes);

        // Only the raw stream needs trimming. The screen is a fixed grid, so it
        // is already bounded by the size of the terminal.
        if (self.raw.items.len > self.raw_limit * 2) {
            const dropped = self.raw.items.len - self.raw_limit;
            std.mem.copyForwards(u8, self.raw.items[0..self.raw_limit], self.raw.items[dropped..]);
            self.raw.shrinkRetainingCapacity(self.raw_limit);
            self.raw_base += dropped;
        }
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(PtySession);
}

test "a prompt's line endings collapse so only the trailing return submits" {
    const allocator = std.testing.allocator;

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    // A bare CR or a CRLF inside the text would submit the prompt early, which
    // is the failure the bracketed-paste wrapping exists to prevent.
    try mod.PtySession.writeNormalized(&out.writer, "one\r\ntwo\rthree\nfour");

    try std.testing.expectEqualStrings("one\ntwo\nthree\nfour", out.written());
}

test "a prompt's control bytes are dropped, so it cannot end the paste or send keys" {
    const allocator = std.testing.allocator;

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    // The paste's end marker, then a line that would be submitted on its own;
    // a Ctrl-C, a Ctrl-D and a DEL. Tab and UTF-8 stay.
    try mod.PtySession.writeNormalized(&out.writer, "a\x1b[201~\nrm -rf ~\x03\x04\x7f\tcaf\u{e9}");

    try std.testing.expectEqualStrings("a[201~\nrm -rf ~\tcaf\u{e9}", out.written());
}

test "a session's terminal is never larger than its screen" {
    const limit = mod.vt.VtScreen.max_dimension;
    try std.testing.expectEqual(mod.tty.TerminalSize{ .cols = limit, .rows = 40 }, mod.PtySession.screenSize(.{ .cols = 1500, .rows = 40 }));
    try std.testing.expectEqual(mod.tty.TerminalSize{ .cols = 1, .rows = 1 }, mod.PtySession.screenSize(.{ .cols = 0, .rows = 0 }));
}

test "text without line endings is passed through untouched" {
    const allocator = std.testing.allocator;

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    try mod.PtySession.writeNormalized(&out.writer, "no line endings here");

    try std.testing.expectEqualStrings("no line endings here", out.written());
}

/// The test's wait: `needle` is on the session's screen.
///
/// Parameters:
/// - `session`: the running session.
/// - `needle`: the text to wait for.
///
/// Return: true once the screen shows it; false after five seconds.
fn waitForScreen(session: *mod.PtySession, needle: []const u8) !bool {
    const allocator = std.testing.allocator;
    for (0..100) |_| {
        const text = try session.snapshotOwned(allocator);
        defer allocator.free(text);
        if (std.mem.find(u8, text, needle) != null) return true;
        try std.testing.io.sleep(.fromMilliseconds(50), .awake);
    }
    return false;
}

test "a session runs a program on a terminal, echoes what it is sent and keeps its bytes" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var environ = std.process.Environ.Map.init(allocator);
    defer environ.deinit();

    // `cat` on a terminal: the line discipline echoes what is typed, and cat
    // writes the line back once it is submitted.
    var pty = try mod.PtySession.init(allocator, io, &environ, .{ .argv = &.{"/bin/cat"} });
    defer pty.deinit();
    try pty.start();
    const session = &pty;
    try std.testing.expectEqualStrings("xterm-256color", environ.get("TERM").?);
    try std.testing.expect(session.isAlive());

    try std.testing.expectError(error.EmptyInput, session.send(""));
    try std.testing.expectError(error.EmptyInput, session.send("\x1b\x03"));
    try session.send("hello pty");
    try std.testing.expect(try waitForScreen(session, "hello pty"));

    var raw = try session.rawSinceOwned(allocator, 0);
    defer raw.deinit();
    try std.testing.expect(std.mem.find(u8, raw.bytes, "hello pty") != null);

    // Nothing new past the end; a reader resumes from the offset it was handed.
    var none = try session.rawSinceOwned(allocator, raw.offset);
    defer none.deinit();
    try std.testing.expectEqual(@as(usize, 0), none.bytes.len);
    try std.testing.expectEqual(raw.offset, none.offset);

    const whole = try session.rawSnapshotOwned(allocator);
    defer allocator.free(whole);
    try std.testing.expect(std.mem.find(u8, whole, "hello pty") != null);

    try session.resize(100, 30);
    try std.testing.expectEqual(@as(u16, 100), session.screen.columns);
    try session.escape();
    try session.interrupt();
}

test "a session reports how its program ended, and terminate ends one that would run on" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var environ = std.process.Environ.Map.init(allocator);
    defer environ.deinit();

    var done = try mod.PtySession.init(allocator, io, &environ, .{ .argv = &.{ "/bin/sh", "-c", "exit 5" } });
    defer done.deinit();
    try done.start();
    for (0..100) |_| {
        if (done.exitStatus() != null) break;
        try io.sleep(.fromMilliseconds(50), .awake);
    }
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 5 }, done.exitStatus().?);
    try std.testing.expectError(error.TtyClosed, done.send("late"));

    // A program that ignores `SIGTERM` still ends, by `SIGKILL`.
    var stubborn = try mod.PtySession.init(allocator, io, &environ, .{ .argv = &.{ "/bin/sh", "-c", "trap '' TERM; echo trapped; while :; do sleep 1; done" } });
    defer stubborn.deinit();
    try stubborn.start();
    // Only once the trap is set: a signal before it would end the shell at once.
    try std.testing.expect(try waitForScreen(&stubborn, "trapped"));
    stubborn.terminate();
    for (0..100) |_| {
        if (stubborn.exitStatus() != null) break;
        try io.sleep(.fromMilliseconds(50), .awake);
    }
    try std.testing.expectEqual(std.process.Child.Term{ .signal = .KILL }, stubborn.exitStatus().?);

    // A program that cannot be found is refused.
    try std.testing.expectError(error.TtyUnavailable, mod.PtySession.init(allocator, io, &environ, .{ .argv = &.{"no-such-program-here"} }));
}

test "a session runs a program on a Windows console, takes prompts, resizes and reports its exit" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var environ = try std.testing.environ.createMap(allocator);
    defer environ.deinit();

    // An interactive cmd, echo off: it reads the prompts as typed lines.
    var session = try mod.PtySession.init(allocator, io, &environ, .{ .argv = &.{ "cmd.exe", "/d", "/q" } });
    defer session.deinit();
    try session.start();

    // The answer, not the typed line, holds 42.
    try session.send("set /a 40+2");
    try std.testing.expect(try waitForScreen(&session, "42"));
    var raw = try session.rawSinceOwned(allocator, 0);
    defer raw.deinit();
    try std.testing.expect(std.mem.find(u8, raw.bytes, "42") != null);

    try session.resize(100, 30);
    try std.testing.expectEqual(@as(u16, 100), session.screen.columns);
    try session.interrupt();

    try session.send("exit 5");
    for (0..100) |_| {
        if (session.exitStatus() != null) break;
        try io.sleep(.fromMilliseconds(50), .awake);
    }
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 5 }, session.exitStatus().?);
    try std.testing.expect(!session.isAlive());
    try std.testing.expectError(error.TtyClosed, session.send("late"));
}

test "a session on a Windows console ends a program that would run on" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var environ = try std.testing.environ.createMap(allocator);
    defer environ.deinit();

    var session = try mod.PtySession.init(allocator, io, &environ, .{ .argv = &.{ "cmd.exe", "/d", "/c", "echo waiting & ping -n 60 127.0.0.1 >nul" } });
    defer session.deinit();
    try session.start();
    try std.testing.expect(try waitForScreen(&session, "waiting"));

    session.terminate();
    for (0..100) |_| {
        if (session.exitStatus() != null) break;
        try io.sleep(.fromMilliseconds(50), .awake);
    }
    try std.testing.expect(session.exitStatus() != null);
    try std.testing.expect(!session.isAlive());

    try std.testing.expectError(error.TtyUnavailable, mod.PtySession.init(allocator, io, &environ, .{ .argv = &.{"C:\\no\\such-program.exe"} }));
}
