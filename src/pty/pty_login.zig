const std = @import("std");
const log = std.log.scoped(.zigtty_pty_login);
const mod = @import("module.zig");
const builtin = @import("builtin");

/// One CLI sign-in, running on a pseudoterminal.
///
/// Every agent CLI signs in the same way at heart: it prints a page to open
/// (and maybe a code to type there), perhaps asks for a code the page hands
/// back, and exits 0 once it holds a sign-in. Some only do so on a terminal, so
/// the CLI runs on one (`Pty`), and its output is kept as plain text —
/// escapes, colours and hyperlink wrappers dropped by `VtDecoder` — for the
/// agent to read the page and the code out of. The agent writes the pasted
/// code back; the reader task reaps the CLI and records how it ended.
///
/// What to run and what to read out of it is each agent's; this is the part
/// they share. Nothing here reads a credential: only what the CLI prints.
///
/// On Windows the CLI runs on a pseudo console (ConPTY), whose output is a
/// repaint: a cursor move that starts a new row is kept as a line break, so
/// a URL and the text after it on the screen stay apart.
pub const PtyLogin = struct {
    const Self = @This();

    /// Most output kept: plenty for a page, a code and an error. Past it,
    /// the first half (the page, its URL and code) and the latest lines
    /// (the result) are kept, and the lines between them dropped.
    pub const max_output = 64 * 1024;
    /// Longest line `typeLine` sends: far past any code a sign-in asks for.
    pub const max_line_len = 4 * 1024;
    /// Columns the CLI lays its text out for. Wide, so a long URL stays on one line.
    pub const columns: u16 = 1000;
    /// Rows of the pseudoterminal.
    pub const rows: u16 = 50;
    /// How often a wait looks again.
    const poll_ms = 50;
    /// Bytes read from the pseudoterminal at a time.
    const read_chunk = 4096;
    /// How long the CLI gets to stop after `SIGTERM` before `SIGKILL`.
    const kill_grace_ms: u64 = 1000;

    allocator: std.mem.Allocator,
    io: std.Io,
    /// The CLI on its pseudoterminal.
    pty: mod.Pty,
    /// Turns the CLI's bytes into text; used by the reader task only.
    decoder: mod.vt.VtDecoder,
    /// Guards everything below between the reader task and the agent.
    mutex: std.Io.Mutex = .init,
    /// What the CLI printed, as plain text, bounded. Owned.
    text: std.ArrayList(u8) = .empty,
    end: mod.PtyLoginEnd = .running,
    /// A carriage return left the cursor at the start of the last line, so
    /// the next text replaces that line, as it does on the screen (a
    /// spinner, a progress line); a line feed or a row move keeps it.
    rewind: bool = false,
    reader_group: std.Io.Group = .init,
    /// Set once `start` has the reader running; until then `deinit` reaps the CLI itself.
    reading: bool = false,

    /// Starts a CLI's sign-in on a new pseudoterminal; `start` then begins reading it.
    ///
    /// The child leads a session of its own (`Pty.init`), the
    /// pseudoterminal its controlling terminal, so it is never stopped for
    /// touching a terminal, and stopping its group stops whatever it started
    /// (a browser opener, a helper). Give it `TERM=dumb` in `environ_map` for
    /// the plainest output.
    ///
    /// - `allocator`: backs the run; stored.
    /// - `io`: IO capability for the child, the pseudoterminal and the reader task.
    /// - `argv`: the command and its arguments; a bare name is looked for on the environment's `PATH`. Borrowed for the spawn.
    /// - `environ_map`: the child's whole environment; borrowed for the spawn.
    /// - `cwd`: where it runs, or null for this process's directory.
    /// - Returns: the run, its CLI running; caller stores it, calls `start` once it has its final address, and `deinit` when done; `error.TtyUnavailable` when the CLI cannot be found or started, `error.OutOfMemory`.
    pub fn init(allocator: std.mem.Allocator, io: std.Io, argv: []const []const u8, environ_map: *const std.process.Environ.Map, cwd: ?[]const u8) !Self {
        log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });

        if (argv.len == 0) {
            log.warn("no sign-in to start", .{});
            return error.TtyUnavailable;
        }
        // A session of its own, not only a group: in a group of a program that
        // runs on a terminal, the CLI would keep that terminal as its own, and
        // the kernel stops it the first time it touches it from the background.
        const pty = mod.Pty.init(allocator, io, argv, environ_map, cwd, .{ .cols = columns, .rows = rows }) catch |err| {
            log.warn("could not start the sign-in {s} [{t}]", .{ argv[0], err });
            return err;
        };

        log.info("sign-in started: {s}", .{argv[0]});
        const self = Self{ .allocator = allocator, .io = io, .pty = pty, .decoder = try mod.vt.VtDecoder.init() };
        return self;
    }

    /// Stops the CLI if it is still running (`SIGTERM`, then `SIGKILL` after
    /// `kill_grace_ms`; on Windows its console closed, then its job ended),
    /// and frees the run.
    ///
    /// - `self`: the run; invalid afterwards.
    /// - Returns: nothing.
    pub fn deinit(self: *Self) void {
        // Stop the CLI first, then join the reader, whose read ends once the
        // CLI is gone.
        self.pty.stop(self.io, kill_grace_ms);
        if (self.reading) self.reader_group.await(self.io) catch |err| log.warn("the sign-in reader did not join cleanly [{t}]", .{err});
        // Reaped already, by the reader or by `stop`; otherwise now.
        _ = self.pty.waitTerm();
        self.pty.deinit();
        self.decoder.deinit();
        self.text.deinit(self.allocator);
    }

    /// Begins reading the CLI's output on a reader task, which reaps the CLI when it ends.
    ///
    /// - `self`: the run, at the address it keeps until `deinit` (the reader holds it).
    /// - Returns: nothing; `error.TtyUnavailable` when the reader task is refused (the caller still calls `deinit`, which stops the CLI).
    pub fn start(self: *Self) !void {
        log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });

        try self.pty.startReader(self.io, &self.reader_group, readLoop, self);
        self.reading = true;
    }

    /// Types a line into the CLI, as a person pasting it and pressing Enter.
    ///
    /// - `self`: the run.
    /// - `line`: what to type; surrounding whitespace is dropped, and so are
    ///   its control bytes (a line break in it included), as a terminal drops
    ///   them from pasted text: a pasted code is one line, and never keys.
    /// - Returns: nothing; `error.EmptyInput` when nothing but whitespace and control bytes is left, `error.InputTooLong` past `max_line_len`, `error.TtyClosed` once the CLI has exited, `error.TtyUnavailable` when the write fails.
    pub fn typeLine(self: *Self, line: []const u8) !void {
        log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });

        const trimmed = std.mem.trim(u8, line, " \t\r\n");
        if (trimmed.len > max_line_len) return error.InputTooLong;
        // Room for the line and the Return after it.
        // SAFETY: only the prefix filled below is sent.
        var typed: [max_line_len + 1]u8 = undefined;
        var len: usize = 0;
        for (trimmed) |byte| {
            if (std.ascii.isControl(byte)) continue;
            typed[len] = byte;
            len += 1;
        }
        if (std.mem.trim(u8, typed[0..len], " ").len == 0) return error.EmptyInput;
        if (self.ended() != .running) return error.TtyClosed;
        // A carriage return is Enter on a terminal.
        typed[len] = '\r';
        self.pty.write(typed[0 .. len + 1]) catch |err| {
            log.warn("could not type into the sign-in [{t}]", .{err});
            return err;
        };
    }

    /// Copies what the CLI has printed so far, as plain text.
    ///
    /// - `self`: the run.
    /// - `allocator`: allocates the copy.
    /// - Returns: the text, caller-owned; `error.OutOfMemory`.
    pub fn textOwned(self: *Self, allocator: std.mem.Allocator) std.mem.Allocator.Error![]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return allocator.dupe(u8, self.text.items);
    }

    /// Reports whether the CLI has ended, and how.
    ///
    /// - `self`: the run.
    /// - Returns: the end, `running` while it runs.
    pub fn ended(self: *Self) mod.PtyLoginEnd {
        // No entry log: a getter, and `waitForEnd` polls it every `poll_ms`.
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.end;
    }

    /// Waits until the CLI's output says enough, or it ends, or time runs out.
    ///
    /// - `self`: the run.
    /// - `context`: forwarded to `ready`.
    /// - `ready`: whether the text so far holds what the caller waits for.
    /// - `timeout_ms`: the longest to wait.
    /// - Returns: true once `ready` says so; false when the CLI ended or time ran out first.
    pub fn waitForText(self: *Self, context: anytype, comptime ready: fn (@TypeOf(context), []const u8) bool, timeout_ms: u64) bool {
        var waited: u64 = 0;
        while (true) {
            {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                if (ready(context, self.text.items)) return true;
                if (self.end != .running) return false;
            }
            if (waited >= timeout_ms) return false;
            self.io.sleep(.fromMilliseconds(poll_ms), .awake) catch return false;
            waited += poll_ms;
        }
    }

    /// Waits for the CLI to end, or for time to run out.
    ///
    /// - `self`: the run.
    /// - `timeout_ms`: the longest to wait.
    /// - Returns: how it ended; `running` when time ran out first.
    pub fn waitForEnd(self: *Self, timeout_ms: u64) mod.PtyLoginEnd {
        var waited: u64 = 0;
        while (true) {
            const now = self.ended();
            if (now != .running or waited >= timeout_ms) return now;
            self.io.sleep(.fromMilliseconds(poll_ms), .awake) catch return now;
            waited += poll_ms;
        }
    }

    /// Finds the text after a label on the same line, as a CLI prints `Label: value`.
    ///
    /// - `text`: the output.
    /// - `label`: what comes before the value.
    /// - Returns: the first word after the label, borrowed; null until a whole one follows it.
    pub fn wordAfter(text: []const u8, label: []const u8) ?[]const u8 {
        const at = std.mem.find(u8, text, label) orelse return null;
        const rest = std.mem.trimStart(u8, text[at + label.len ..], " \t");
        const end = std.mem.findAny(u8, rest, " \t\r\n") orelse return null;
        return if (end == 0) null else rest[0..end];
    }

    /// Finds the first whole URL that starts with a prefix.
    ///
    /// - `text`: the output.
    /// - `prefix`: how the URL starts (`https://`).
    /// - Returns: the URL, borrowed; null until a whole one is there.
    pub fn urlStarting(text: []const u8, prefix: []const u8) ?[]const u8 {
        const at = std.mem.find(u8, text, prefix) orelse return null;
        const rest = text[at..];
        const end = std.mem.findAny(u8, rest, " \t\r\n") orelse return null;
        return rest[0..end];
    }

    /// Finds the last line that starts with one of a few words, for a failed sign-in's reason.
    ///
    /// - `text`: the output.
    /// - `starts`: what such a line begins with (`Error:`, `Login failed`).
    /// - Returns: the line, trimmed and borrowed; null when there is none.
    pub fn lastLineStarting(text: []const u8, starts: []const []const u8) ?[]const u8 {
        var found: ?[]const u8 = null;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            for (starts) |opening| {
                if (std.mem.startsWith(u8, line, opening)) found = line;
            }
        }
        return found;
    }

    /// Reads the CLI's output until it ends, then reaps it and records how it ended.
    ///
    /// - `self`: the run.
    /// - Returns: nothing.
    fn readLoop(self: *Self) void {
        // SAFETY: filled by each read before the bytes it returns are used.
        var chunk: [read_chunk]u8 = undefined;
        while (true) {
            // 0 once the CLI has exited and its output is drained.
            const n = self.pty.read(&chunk) catch |err| {
                log.debug("the sign-in's terminal went away [{t}]", .{err});
                break;
            };
            if (n == 0) break;
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.decoder.decode(chunk[0..n], self, absorb) catch |err| log.debug("output not kept [{t}]", .{err});
        }

        const ok = switch (self.pty.waitTerm()) {
            .exited => |code| code == 0,
            else => false,
        };

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.end = if (ok) .succeeded else .failed;
        log.info("sign-in {s}", .{if (ok) "succeeded" else "failed"});
    }

    /// Keeps a decoded event's text; the caller holds the mutex.
    ///
    /// - `self`: the run.
    /// - `event`: what the decoder saw.
    /// - Returns: nothing; propagates allocation failure, past the bound nothing is kept.
    fn absorb(self: *Self, event: mod.vt.VtEvent) std.mem.Allocator.Error!void {
        const kept: []const u8 = switch (event) {
            .text => |text| text: {
                if (self.rewind) self.dropLastLine();
                break :text text;
            },
            .lineFeed => line: {
                self.rewind = false;
                break :line "\n";
            },
            .carriageReturn => {
                self.rewind = true;
                return;
            },
            .tab => " ",
            // A repaint (ConPTY's, or a CLI's own) moves the cursor instead
            // of writing line feeds and spaces: a move to another row ends
            // the line, and a skip along it (or a run erased) is a gap. A
            // move to the first column is a carriage return: how a spinner
            // or progress line redraws itself (`ESC[2K ESC[1G`).
            .csi => |csi| if (csi.private != null) return else switch (csi.final) {
                'A', 'B', 'E', 'F', 'H', 'f', 'd' => row: {
                    self.rewind = false;
                    break :row self.separator('\n');
                },
                'G' => if (csi.param(0, 1) == 1) {
                    self.rewind = true;
                    return;
                } else self.separator(' '),
                'C', 'X' => self.separator(' '),
                else => return,
            },
            else => return,
        };
        self.makeRoom(kept.len);
        const room = max_output -| self.text.items.len;
        try self.text.appendSlice(self.allocator, kept[0..@min(room, kept.len)]);
    }

    /// Drops whole lines after the first half of the text until `len`
    /// more bytes fit within `max_output`, so both the page a sign-in opens
    /// with and its latest lines are kept.
    ///
    /// - `self`: the run.
    /// - `len`: the bytes about to be added.
    fn makeRoom(self: *Self, len: usize) void {
        const items = self.text.items;
        if (items.len + len <= max_output) return;
        const half = max_output / 2;
        if (items.len <= half) return;
        // From the start of the line the first half ends in, to the end of
        // the line the excess ends in: a line is kept whole or not at all.
        const from = if (std.mem.findScalarLast(u8, items[0..half], '\n')) |at| at + 1 else half;
        const excess = items.len + len - max_output;
        const to = if (std.mem.findScalarPos(u8, items, @min(from + excess, items.len), '\n')) |at| at + 1 else items.len;
        self.text.replaceRangeAssumeCapacity(from, to - from, &.{});
    }

    /// Drops the text's last line, which a carriage return has the CLI
    /// write over.
    fn dropLastLine(self: *Self) void {
        self.rewind = false;
        const line_start = if (std.mem.findScalarLast(u8, self.text.items, '\n')) |at| at + 1 else 0;
        self.text.shrinkRetainingCapacity(line_start);
    }

    /// What a cursor move adds to the text: `byte`, unless the text is
    /// empty or already ends with it (or, for a space, with a line break).
    ///
    /// - `self`: the sign-in.
    /// - `byte`: a line break or a space.
    /// - Returns: `byte` as a slice, or an empty one.
    fn separator(self: *const Self, byte: u8) []const u8 {
        const items = self.text.items;
        if (items.len == 0) return "";
        const last = items[items.len - 1];
        if (last == byte or last == '\n') return "";
        return if (byte == '\n') "\n" else " ";
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(PtyLogin);
}

test "a repaint's cursor moves become line breaks and gaps" {
    const allocator = std.testing.allocator;
    // Only the decoder and the text are used.
    var login: mod.PtyLogin = .{ .allocator = allocator, .io = std.testing.io, .pty = undefined, .decoder = try mod.vt.VtDecoder.init() };
    defer login.text.deinit(allocator);
    defer login.decoder.deinit();

    // As ConPTY paints it: a cleared screen, a row, the next row by address,
    // and spaces as a cursor skip.
    const painted = "\x1b[2J\x1b[m\x1b[Hvisit https://example.com/x\x1b[2;1Hcode:\x1b[3CABCD-1234\x1b[?25h\x1b[3;1H";
    try login.decoder.decode(painted, &login, mod.PtyLogin.absorb);
    try std.testing.expectEqualStrings("visit https://example.com/x\ncode: ABCD-1234\n", login.text.items);
    try std.testing.expectEqualStrings("https://example.com/x", mod.PtyLogin.urlStarting(login.text.items, "https://").?);
    try std.testing.expectEqualStrings("ABCD-1234", mod.PtyLogin.wordAfter(login.text.items, "code:").?);
}

test "a carriage return has the next text replace the line, and CR LF still ends it" {
    const allocator = std.testing.allocator;
    // Only the decoder and the text are used.
    var login: mod.PtyLogin = .{ .allocator = allocator, .io = std.testing.io, .pty = undefined, .decoder = try mod.vt.VtDecoder.init() };
    defer login.text.deinit(allocator);
    defer login.decoder.deinit();

    // A spinner redrawn in place, then its outcome; the CR LF arrives split.
    try login.decoder.decode("visit https://example.com/x\r", &login, mod.PtyLogin.absorb);
    try login.decoder.decode("\n- Waiting\r\\ Waiting\r", &login, mod.PtyLogin.absorb);
    try login.decoder.decode("Error: denied\r\n", &login, mod.PtyLogin.absorb);
    try std.testing.expectEqualStrings("visit https://example.com/x\nError: denied\n", login.text.items);
    try std.testing.expectEqualStrings("Error: denied", mod.PtyLogin.lastLineStarting(login.text.items, &.{"Error:"}).?);
}

test "a spinner that redraws by moving to the first column replaces its line" {
    const allocator = std.testing.allocator;
    // Only the decoder and the text are used.
    var login: mod.PtyLogin = .{ .allocator = allocator, .io = std.testing.io, .pty = undefined, .decoder = try mod.vt.VtDecoder.init() };
    defer login.text.deinit(allocator);
    defer login.decoder.deinit();

    // As Node's `cursorTo(0)` redraws: erase the line, column 1, the next frame.
    try login.decoder.decode("visit https://example.com/x\r\n- Waiting", &login, mod.PtyLogin.absorb);
    try login.decoder.decode("\x1b[2K\x1b[1G\\ Waiting\x1b[2K\x1b[G", &login, mod.PtyLogin.absorb);
    try login.decoder.decode("Error: denied\n", &login, mod.PtyLogin.absorb);
    try std.testing.expectEqualStrings("visit https://example.com/x\nError: denied\n", login.text.items);
}

test "a sign-in past its bound keeps its first page and its latest lines" {
    const allocator = std.testing.allocator;
    // Only the decoder and the text are used.
    var login: mod.PtyLogin = .{ .allocator = allocator, .io = std.testing.io, .pty = undefined, .decoder = try mod.vt.VtDecoder.init() };
    defer login.text.deinit(allocator);
    defer login.decoder.deinit();

    try login.decoder.decode("visit https://example.com/x\n", &login, mod.PtyLogin.absorb);
    const filler = "waiting for the browser to sign in\n";
    for (0..mod.PtyLogin.max_output / filler.len * 2) |_| try login.decoder.decode(filler, &login, mod.PtyLogin.absorb);
    try login.decoder.decode("Error: denied\n", &login, mod.PtyLogin.absorb);

    const text = login.text.items;
    try std.testing.expect(text.len <= mod.PtyLogin.max_output);
    try std.testing.expectEqualStrings("https://example.com/x", mod.PtyLogin.urlStarting(text, "https://").?);
    try std.testing.expectEqualStrings("Error: denied", mod.PtyLogin.lastLineStarting(text, &.{"Error:"}).?);
    // Whole lines only: every line kept is one the CLI wrote.
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| try std.testing.expect(std.mem.eql(u8, line, filler[0 .. filler.len - 1]) or std.mem.startsWith(u8, line, "visit") or std.mem.startsWith(u8, line, "Error"));
}

test "a label's word, a URL and an error line are read out of a CLI's text" {
    const printed =
        "To sign in, open this URL in your browser:\n  https://example.com/device?x=1\n" ++
        "Then enter this code: ABCD-1234\nWaiting...\nError: first\nLogin failed: expired\n";
    try std.testing.expectEqualStrings("https://example.com/device?x=1", mod.PtyLogin.urlStarting(printed, "https://").?);
    try std.testing.expectEqualStrings("ABCD-1234", mod.PtyLogin.wordAfter(printed, "enter this code:").?);
    try std.testing.expectEqualStrings("Login failed: expired", mod.PtyLogin.lastLineStarting(printed, &.{ "Error:", "Login failed" }).?);

    // Cut mid-word, nothing is there yet.
    try std.testing.expect(mod.PtyLogin.urlStarting("visit https://example.com/de", "https://") == null);
    try std.testing.expect(mod.PtyLogin.wordAfter("enter this code: AB", "enter this code:") == null);
    try std.testing.expect(mod.PtyLogin.lastLineStarting("all fine\n", &.{"Error:"}) == null);
}

/// The test's wait: the prompt has appeared.
fn asksForCode(_: void, text: []const u8) bool {
    return std.mem.find(u8, text, "code>") != null;
}

test "a sign-in on a pseudoterminal shows its page, takes a typed code and ends by its exit" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var environ = std.process.Environ.Map.init(allocator);
    defer environ.deinit();
    try environ.put("TERM", "dumb");

    // A stand-in CLI: prints a coloured page, asks for a code, exits 0 only for the right one.
    const script = "printf '\\033[1mvisit\\033[0m https://example.com/x\\ncode> '; read c; [ \"$c\" = 4321 ] && echo ok";
    var run = try mod.PtyLogin.init(allocator, io, &.{ "/bin/sh", "-c", script }, &environ, null);
    defer run.deinit();
    try run.start();
    const login = &run;

    try std.testing.expect(login.waitForText({}, asksForCode, 5000));
    const text = try login.textOwned(allocator);
    defer allocator.free(text);
    // The escapes are gone; the words are there.
    try std.testing.expect(std.mem.find(u8, text, "visit https://example.com/x") != null);
    try std.testing.expectEqualStrings("https://example.com/x", mod.PtyLogin.urlStarting(text, "https://").?);

    try std.testing.expectError(error.EmptyInput, login.typeLine("  "));
    try std.testing.expectError(error.EmptyInput, login.typeLine("\x03 \x1b"));
    const long: [mod.PtyLogin.max_line_len + 1]u8 = @splat('1');
    try std.testing.expectError(error.InputTooLong, login.typeLine(&long));
    // A paste's escape and line break are dropped, not typed as keys or a second line.
    try login.typeLine("43\x1b2\n1");
    try std.testing.expectEqual(mod.PtyLoginEnd.succeeded, login.waitForEnd(5000));
    try std.testing.expectError(error.TtyClosed, login.typeLine("again"));
}

test "a sign-in with no program is refused" {
    const allocator = std.testing.allocator;
    var environ = std.process.Environ.Map.init(allocator);
    defer environ.deinit();
    try std.testing.expectError(error.TtyUnavailable, mod.PtyLogin.init(allocator, std.testing.io, &.{}, &environ, null));
}

test "a sign-in that is abandoned is stopped, and one that exits non-zero failed" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var environ = std.process.Environ.Map.init(allocator);
    defer environ.deinit();

    var waiting = try mod.PtyLogin.init(allocator, io, &.{ "/bin/sh", "-c", "sleep 30" }, &environ, null);
    try waiting.start();
    try std.testing.expectEqual(mod.PtyLoginEnd.running, waiting.waitForEnd(100));
    waiting.deinit();

    var unread = try mod.PtyLogin.init(allocator, io, &.{ "/bin/sh", "-c", "sleep 30" }, &environ, null);
    unread.deinit();

    var refused = try mod.PtyLogin.init(allocator, io, &.{ "/bin/sh", "-c", "echo 'Error: no'; exit 3" }, &environ, null);
    defer refused.deinit();
    try refused.start();
    try std.testing.expectEqual(mod.PtyLoginEnd.failed, refused.waitForEnd(5000));
    const text = try refused.textOwned(allocator);
    defer allocator.free(text);
    try std.testing.expectEqualStrings("Error: no", mod.PtyLogin.lastLineStarting(text, &.{"Error:"}).?);
}

test "a sign-in leads a session of its own, on the pseudoterminal it was given and in front of it" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var environ_map = std.process.Environ.Map.init(allocator);
    defer environ_map.deinit();
    try environ_map.put("PATH", "/bin:/usr/bin");

    // The child names its standard input's terminal, its controlling one, its group, itself, and that terminal's foreground group.
    const script = "echo \"$(tty) $(ps -o tty= -p $$) $(ps -o pgid= -p $$) $$ $(ps -o tpgid= -p $$)\"";
    var login = try mod.PtyLogin.init(allocator, io, &.{ "sh", "-c", script }, &environ_map, null);
    defer login.deinit();
    try login.start();
    try std.testing.expectEqual(mod.PtyLoginEnd.succeeded, login.waitForEnd(5000));
    const text = try login.textOwned(allocator);
    defer allocator.free(text);

    var words = std.mem.tokenizeAny(u8, text, " \r\n");
    const stdin_tty = words.next() orelse return error.TestUnexpectedResult;
    const controlling = words.next() orelse return error.TestUnexpectedResult;
    const group = words.next() orelse return error.TestUnexpectedResult;
    const own = words.next() orelse return error.TestUnexpectedResult;
    const foreground = words.next() orelse return error.TestUnexpectedResult;
    // Its controlling terminal is the one it was given (`ps` drops the `/dev/` and, on Linux, keeps `pts/`).
    try std.testing.expect(std.mem.endsWith(u8, stdin_tty, controlling));
    // It leads its own group, which is in front of that terminal: nothing it does there is stopped.
    try std.testing.expectEqualStrings(own, group);
    try std.testing.expectEqualStrings(own, foreground);
}

test "a sign-in on a Windows console shows its page, takes a typed code and ends by its exit" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var environ = try std.testing.environ.createMap(allocator);
    defer environ.deinit();

    // A stand-in CLI: prints a page, asks for a code, exits 0 only for the right one.
    const script = "echo visit https://example.com/x& set /p c=code^> & if !c!==4321 (exit /b 0) else (exit /b 1)";
    var run = try mod.PtyLogin.init(allocator, io, &.{ "cmd", "/d", "/v:on", "/c", script }, &environ, null);
    defer run.deinit();
    try run.start();

    try std.testing.expect(run.waitForText({}, asksForCode, 10000));
    const text = try run.textOwned(allocator);
    defer allocator.free(text);
    try std.testing.expectEqualStrings("https://example.com/x", mod.PtyLogin.urlStarting(text, "https://").?);

    try run.typeLine("4321");
    try std.testing.expectEqual(mod.PtyLoginEnd.succeeded, run.waitForEnd(10000));
    try std.testing.expectError(error.TtyClosed, run.typeLine("again"));
}

test "a sign-in on a Windows console that is abandoned is stopped, and one that exits non-zero failed" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var environ = try std.testing.environ.createMap(allocator);
    defer environ.deinit();

    var waiting = try mod.PtyLogin.init(allocator, io, &.{ "cmd", "/d", "/c", "ping -n 60 127.0.0.1 >nul" }, &environ, null);
    try waiting.start();
    try std.testing.expectEqual(mod.PtyLoginEnd.running, waiting.waitForEnd(300));
    waiting.deinit();

    var unread = try mod.PtyLogin.init(allocator, io, &.{ "cmd", "/d", "/c", "ping -n 60 127.0.0.1 >nul" }, &environ, null);
    unread.deinit();

    var refused = try mod.PtyLogin.init(allocator, io, &.{ "cmd", "/d", "/c", "echo Error: no& exit /b 3" }, &environ, null);
    defer refused.deinit();
    try refused.start();
    try std.testing.expectEqual(mod.PtyLoginEnd.failed, refused.waitForEnd(10000));
    const text = try refused.textOwned(allocator);
    defer allocator.free(text);
    try std.testing.expectEqualStrings("Error: no", mod.PtyLogin.lastLineStarting(text, &.{"Error:"}).?);
}
