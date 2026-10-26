const std = @import("std");
const log = std.log.scoped(.zigtty_raw_terminal);
const mod = @import("module.zig");
const builtin = @import("builtin");

/// `SMALL_RECT`: a console rectangle, inclusive at both ends.
const SmallRect = extern struct {
    const Self = @This();

    left: i16,
    top: i16,
    right: i16,
    bottom: i16,
};

/// `CONSOLE_SCREEN_BUFFER_INFO`.
const ConsoleScreenBufferInfo = extern struct {
    const Self = @This();

    size: std.os.windows.COORD,
    cursor_position: std.os.windows.COORD,
    attributes: u16,
    window: SmallRect,
    maximum_window_size: std.os.windows.COORD,
};

/// `INPUT_RECORD`, read as its key event (`KEY_EVENT_RECORD`); the other
/// events share its size and are told apart by `event_type`.
const InputRecord = extern struct {
    const Self = @This();

    event_type: u16,
    key_down: std.os.windows.BOOL,
    repeat_count: u16,
    virtual_key_code: u16,
    virtual_scan_code: u16,
    unicode_char: u16,
    control_key_state: u32,
};

/// The console calls `std.os.windows` does not declare.
const Console = struct {
    const Self = @This();

    /// `STD_INPUT_HANDLE` and `STD_OUTPUT_HANDLE`, as `DWORD`s.
    const std_input: u32 = @bitCast(@as(i32, -10));
    const std_output: u32 = @bitCast(@as(i32, -11));

    /// Console modes: `ENABLE_PROCESSED_INPUT`, `ENABLE_LINE_INPUT`,
    /// `ENABLE_ECHO_INPUT`, `ENABLE_VIRTUAL_TERMINAL_INPUT` (input);
    /// `ENABLE_VIRTUAL_TERMINAL_PROCESSING`, `DISABLE_NEWLINE_AUTO_RETURN`
    /// (output).
    const enable_processed_input: u32 = 0x0001;
    const enable_line_input: u32 = 0x0002;
    const enable_echo_input: u32 = 0x0004;
    const enable_virtual_terminal_input: u32 = 0x0200;
    const enable_virtual_terminal_processing: u32 = 0x0004;
    const disable_newline_auto_return: u32 = 0x0008;
    /// The UTF-8 code page.
    const utf8: u32 = 65001;
    /// `WAIT_OBJECT_0`: the handle is signalled.
    const wait_object_0: u32 = 0;
    /// `KEY_EVENT`: an `InputRecord` that is a key.
    const key_event: u16 = 0x0001;
    /// Input records looked at per peek.
    const peek_records = 16;

    extern "kernel32" fn GetStdHandle(which: u32) callconv(.winapi) ?std.os.windows.HANDLE;
    extern "kernel32" fn GetConsoleMode(console: std.os.windows.HANDLE, mode: *u32) callconv(.winapi) std.os.windows.BOOL;
    extern "kernel32" fn SetConsoleMode(console: std.os.windows.HANDLE, mode: u32) callconv(.winapi) std.os.windows.BOOL;
    extern "kernel32" fn GetConsoleCP() callconv(.winapi) u32;
    extern "kernel32" fn SetConsoleCP(page: u32) callconv(.winapi) std.os.windows.BOOL;
    extern "kernel32" fn GetConsoleOutputCP() callconv(.winapi) u32;
    extern "kernel32" fn SetConsoleOutputCP(page: u32) callconv(.winapi) std.os.windows.BOOL;
    extern "kernel32" fn GetConsoleScreenBufferInfo(console: std.os.windows.HANDLE, info: *ConsoleScreenBufferInfo) callconv(.winapi) std.os.windows.BOOL;
    extern "kernel32" fn WaitForSingleObject(handle: std.os.windows.HANDLE, milliseconds: u32) callconv(.winapi) u32;
    extern "kernel32" fn ReadFile(file: std.os.windows.HANDLE, buffer: [*]u8, size: u32, read: ?*u32, overlapped: ?*anyopaque) callconv(.winapi) std.os.windows.BOOL;
    extern "kernel32" fn PeekNamedPipe(pipe: std.os.windows.HANDLE, buffer: ?[*]u8, size: u32, read: ?*u32, available: ?*u32, left: ?*u32) callconv(.winapi) std.os.windows.BOOL;
    extern "kernel32" fn Sleep(milliseconds: u32) callconv(.winapi) void;
    extern "kernel32" fn PeekConsoleInputW(console: std.os.windows.HANDLE, records: [*]InputRecord, length: u32, read: *u32) callconv(.winapi) std.os.windows.BOOL;
    extern "kernel32" fn ReadConsoleInputW(console: std.os.windows.HANDLE, records: [*]InputRecord, length: u32, read: *u32) callconv(.winapi) std.os.windows.BOOL;
    extern "kernel32" fn WriteConsoleInputW(console: std.os.windows.HANDLE, records: [*]const InputRecord, length: u32, written: *u32) callconv(.winapi) std.os.windows.BOOL;
    extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
};

/// The console's settings before raw mode, to put back.
const SavedConsole = struct {
    const Self = @This();

    input: std.os.windows.HANDLE,
    output: std.os.windows.HANDLE,
    input_mode: u32,
    output_mode: u32,
    input_page: u32,
    output_page: u32,
    /// Stdout is a console too, whose mode raw mode changes and puts back;
    /// false when it is redirected, which leaves the input raw all the same.
    output_console: bool,
};

/// What `RawTerminal` saves to put back: the console's settings on Windows,
/// termios elsewhere.
const SavedTerminal = if (builtin.os.tag == .windows) SavedConsole else std.posix.termios;

/// How raw a `RawTerminal` makes the terminal.
pub const RawMode = enum {
    /// Every byte, Ctrl-C included, read unechoed and untranslated, and
    /// output written untouched: for driving a terminal that lives elsewhere.
    full,
    /// Keys read one at a time, unechoed, Ctrl-C and Ctrl-D as bytes (and
    /// Ctrl-S, Ctrl-Q, Ctrl-V and Ctrl-O, which flow control and the
    /// terminal's own line editing would otherwise take); output
    /// is processed as usual, so `\n` still starts a new line: for a line
    /// editor that draws its own line.
    keys,
    /// Lines read as usual, but not echoed, and Ctrl-C still interrupts: for
    /// passwords and other secrets.
    secret,
};

/// This process's terminal in raw mode, for driving a terminal elsewhere (a
/// pseudo-terminal, a remote shell) from it, or for reading keys or secrets
/// (`RawMode`).
///
/// In `.full` mode keys go straight to the remote shell (Ctrl-C included),
/// unechoed, and the shell's output is written as it arrives. POSIX: termios
/// on stdin. Windows: VT input on the console's input and VT processing on
/// its output, both in UTF-8. `deinit` puts everything back.
///
/// POSIX: SIGTERM, SIGHUP, SIGINT and SIGQUIT put the terminal back before
/// they take effect, so a killed process never leaves it raw. Each signal then
/// gets the action it had before (one that was ignored is left alone): the
/// default ends the process; a handler of the program's own runs on the
/// terminal as it was, and raw mode comes back if it returns. Only the first
/// raw terminal of a process takes the signals over.
pub const RawTerminal = struct {
    const Self = @This();

    /// The signals that end a process, on which raw mode is undone first.
    const signals = [_]std.posix.SIG{ .TERM, .HUP, .INT, .QUIT };

    /// The settings a signal handler restores while raw mode is on.
    var restore_termios: ?std.posix.termios = null;
    /// The raw settings, put back when the program's own handler for a
    /// signal returns.
    var raw_termios: std.posix.termios = undefined;
    /// The actions `signals` had before raw mode, handed back on a signal.
    var previous_actions: [signals.len]std.posix.Sigaction = undefined;
    /// Raw mode is on, so a signal whose own handler returns puts it back.
    /// Set before the terminal goes raw and cleared before it is put back,
    /// so no signal makes it raw again once `deinit` has restored it.
    var raw_on: std.atomic.Value(bool) = .init(false);

    io: std.Io,
    mode: RawMode,
    saved: SavedTerminal,
    /// This terminal installed the signal handlers, and removes them.
    handles_signals: bool = false,

    /// Puts the terminal in raw mode.
    ///
    /// - `io`: IO interface stdout is written under.
    /// - `mode`: how raw.
    /// - Returns: the raw terminal; `error.NotATerminal` when stdin is not one.
    pub fn init(io: std.Io, mode: RawMode) !Self {
        log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });

        if (builtin.os.tag == .windows) {
            const input = Console.GetStdHandle(Console.std_input) orelse return error.NotATerminal;
            const output = Console.GetStdHandle(Console.std_output) orelse return error.NotATerminal;
            var saved: SavedConsole = .{
                .input = input,
                .output = output,
                .input_mode = 0,
                .output_mode = 0,
                .input_page = Console.GetConsoleCP(),
                .output_page = Console.GetConsoleOutputCP(),
                .output_console = false,
            };
            if (!Console.GetConsoleMode(input, &saved.input_mode).toBool()) return error.NotATerminal;
            // Stdout may be redirected (`> out.txt`) while stdin is the
            // console: the input still goes raw, or a `.secret` read would
            // echo the password.
            saved.output_console = Console.GetConsoleMode(output, &saved.output_mode).toBool();

            const vt_input = Console.enable_virtual_terminal_input;
            const vt_output = Console.enable_virtual_terminal_processing;
            const input_mode = switch (mode) {
                .full, .keys => (saved.input_mode & ~(Console.enable_processed_input | Console.enable_line_input | Console.enable_echo_input)) | vt_input,
                .secret => saved.input_mode & ~Console.enable_echo_input,
            };
            const output_mode = switch (mode) {
                .full => saved.output_mode | vt_output | Console.disable_newline_auto_return,
                .keys => saved.output_mode | vt_output,
                .secret => saved.output_mode,
            };
            if (!Console.SetConsoleMode(input, input_mode).toBool()) {
                log.warn("the console refused raw input", .{});
                return error.NotATerminal;
            }
            if (saved.output_console and !Console.SetConsoleMode(output, output_mode).toBool()) {
                log.warn("the console refused VT output", .{});
            }
            _ = Console.SetConsoleCP(Console.utf8);
            _ = Console.SetConsoleOutputCP(Console.utf8);
            const self = Self{ .io = io, .mode = mode, .saved = saved };
            return self;
        }

        // Asked first: `tcgetattr` on a pipe or `/dev/null` is an errno std
        // reports with a stack trace.
        if (!(std.Io.File.stdin().isTty(io) catch false)) return error.NotATerminal;
        const saved = mod.TerminalAttributes.get(std.posix.STDIN_FILENO) catch return error.NotATerminal;
        var self = Self{ .io = io, .mode = mode, .saved = saved };
        // The handlers first, so a signal that arrives as the terminal goes
        // raw still puts it back.
        self.handleSignals();
        if (self.handles_signals) raw_on.store(true, .seq_cst);
        mod.TerminalAttributes.set(std.posix.STDIN_FILENO, .FLUSH, rawTermios(saved, mode)) catch {
            self.releaseSignals();
            return error.NotATerminal;
        };
        return self;
    }

    /// Puts the terminal back as it was.
    ///
    /// - `self`: the raw terminal.
    /// - Returns: nothing.
    pub fn deinit(self: *Self) void {
        if (builtin.os.tag == .windows) {
            _ = Console.SetConsoleMode(self.saved.input, self.saved.input_mode);
            if (self.saved.output_console) _ = Console.SetConsoleMode(self.saved.output, self.saved.output_mode);
            _ = Console.SetConsoleCP(self.saved.input_page);
            _ = Console.SetConsoleOutputCP(self.saved.output_page);
            return;
        }
        // Before the terminal is put back: a signal from here on restores it
        // too, and never makes it raw again.
        if (self.handles_signals) raw_on.store(false, .seq_cst);
        mod.TerminalAttributes.set(std.posix.STDIN_FILENO, .FLUSH, self.saved) catch |err| {
            log.warn("could not restore the terminal [{t}]", .{err});
        };
        self.releaseSignals();
    }

    /// Reads the terminal's size.
    ///
    /// - `self`: the raw terminal.
    /// - Returns: columns and rows, or null when it cannot be read.
    pub fn size(self: *const Self) ?mod.TerminalSize {
        _ = self;
        return querySize();
    }

    /// Reads what the operator typed, waiting at most `timeout_ms`.
    ///
    /// - `self`: the raw terminal.
    /// - `buffer`: where the bytes go.
    /// - `timeout_ms`: how long to wait for a key.
    /// - Returns: the bytes read (0 at the end of input), or null when nothing
    ///   arrived in time; propagates read failures.
    pub fn read(self: *const Self, buffer: []u8, timeout_ms: u32) !?usize {
        _ = self;
        return readInput(buffer, timeout_ms);
    }

    /// Writes the remote shell's output.
    ///
    /// - `self`: the raw terminal.
    /// - `bytes`: the output.
    /// - Returns: nothing; propagates write failure.
    pub fn write(self: *const Self, bytes: []const u8) !void {
        try std.Io.File.stdout().writeStreamingAll(self.io, bytes);
    }

    /// Reads the size of this process's terminal, raw or not: stdout's, or
    /// stdin's when stdout is not a terminal.
    ///
    /// - Returns: columns and rows, or null when neither is a terminal.
    pub fn querySize() ?mod.TerminalSize {
        if (builtin.os.tag == .windows) {
            const output = Console.GetStdHandle(Console.std_output) orelse return null;
            var info: ConsoleScreenBufferInfo = undefined;
            if (!Console.GetConsoleScreenBufferInfo(output, &info).toBool()) return null;
            return .{
                .cols = @intCast(@max(1, info.window.right - info.window.left + 1)),
                .rows = @intCast(@max(1, info.window.bottom - info.window.top + 1)),
            };
        }
        for ([_]std.posix.fd_t{ std.posix.STDOUT_FILENO, std.posix.STDIN_FILENO }) |fd| {
            var window: std.posix.winsize = undefined;
            const ok = if (builtin.os.tag == .linux)
                std.os.linux.errno(std.os.linux.ioctl(fd, std.os.linux.T.IOCGWINSZ, @intFromPtr(&window))) == .SUCCESS
            else
                std.c.ioctl(fd, @intCast(std.c.T.IOCGWINSZ), @intFromPtr(&window)) == 0;
            if (ok and window.col != 0 and window.row != 0) return .{ .cols = window.col, .rows = window.row };
        }
        return null;
    }

    /// Reads stdin, waiting at most `timeout_ms`, whatever it is: a terminal
    /// in raw mode or not, a pipe, or a file. Windows: a console that is not
    /// in raw mode returns whole lines, and a pipe is checked once, after the
    /// wait. A console's events that are not typed characters (focus, menu,
    /// mouse, a lone Shift) are discarded rather than read: a read would wait
    /// past them for a key, however long that takes.
    ///
    /// - `buffer`: where the bytes go.
    /// - `timeout_ms`: how long to wait for input; 0 does not wait.
    /// - Returns: the bytes read (0 at the end of input: a closed pipe, a file's
    ///   end, a terminal hung up), or null when nothing arrived in time;
    ///   `error.ReadFailed` for any other failure, and propagates `poll`'s.
    pub fn readInput(buffer: []u8, timeout_ms: u32) !?usize {
        if (builtin.os.tag == .windows) {
            const input = Console.GetStdHandle(Console.std_input) orelse return 0;
            var mode: u32 = 0;
            if (Console.GetConsoleMode(input, &mode).toBool()) {
                if (!consoleReady(input, timeout_ms)) return null;
            } else if (!pipeReady(input)) {
                // A pipe cannot be waited on; a file, or a pipe whose writer
                // has gone, falls through to a read that does not block.
                Console.Sleep(timeout_ms);
                if (!pipeReady(input)) return null;
            }
            var count: u32 = 0;
            if (Console.ReadFile(input, buffer.ptr, @intCast(@min(buffer.len, std.math.maxInt(u32))), &count, null).toBool()) return count;
            switch (std.os.windows.GetLastError()) {
                .BROKEN_PIPE, .HANDLE_EOF => return 0,
                else => |err| {
                    log.warn("stdin read failed [{t}]", .{err});
                    return error.ReadFailed;
                },
            }
        }
        var fds = [_]std.posix.pollfd{.{ .fd = std.posix.STDIN_FILENO, .events = std.posix.POLL.IN, .revents = 0 }};
        if (try std.posix.poll(&fds, std.math.lossyCast(i32, timeout_ms)) == 0) return null;
        const rc = std.posix.system.read(std.posix.STDIN_FILENO, buffer.ptr, buffer.len);
        switch (std.posix.errno(rc)) {
            .SUCCESS => return @intCast(rc),
            .INTR, .AGAIN => return null,
            // A terminal that has hung up.
            .IO => return 0,
            else => |err| {
                log.warn("stdin read failed [{t}]", .{err});
                return error.ReadFailed;
            },
        }
    }

    /// POSIX: a line's settings made raw, as `cfmakeraw` makes them: bytes
    /// pass exactly as sent, with no echo, no line buffering, no CR/LF
    /// translation, no software flow control and no signal characters, 8
    /// data bits and no parity. `VMIN` and `VTIME` are left to the caller.
    /// `SerialPort` starts from these too.
    ///
    /// - `settings`: the line's own settings.
    /// - Returns: the raw settings.
    pub fn rawSettings(settings: std.posix.termios) std.posix.termios {
        // Windows has no termios; `RawTerminal` sets console modes there.
        if (builtin.os.tag == .windows) return settings else {
            var raw = settings;
            raw.iflag.IGNBRK = false;
            raw.iflag.BRKINT = false;
            raw.iflag.PARMRK = false;
            raw.iflag.ISTRIP = false;
            raw.iflag.INLCR = false;
            raw.iflag.IGNCR = false;
            raw.iflag.ICRNL = false;
            raw.iflag.IXON = false;
            raw.oflag.OPOST = false;
            raw.lflag.ECHO = false;
            raw.lflag.ECHONL = false;
            raw.lflag.ICANON = false;
            raw.lflag.ISIG = false;
            raw.lflag.IEXTEN = false;
            raw.cflag.CSIZE = .CS8;
            raw.cflag.PARENB = false;
            return raw;
        }
    }

    /// POSIX: the settings `mode` asks for, from the terminal's own.
    ///
    /// - `saved`: the terminal's settings before raw mode.
    /// - `mode`: the raw mode.
    /// - Returns: the raw settings.
    fn rawTermios(saved: std.posix.termios, mode: RawMode) std.posix.termios {
        var raw = saved;
        switch (mode) {
            .secret => {
                raw.lflag.ECHO = false;
                return raw;
            },
            .keys => {
                raw.lflag.ECHO = false;
                raw.lflag.ICANON = false;
                raw.lflag.ISIG = false;
                // Ctrl-S and Ctrl-Q (flow control), Ctrl-V and Ctrl-O (the
                // terminal's literal-next and discard) are keys too.
                raw.iflag.IXON = false;
                raw.lflag.IEXTEN = false;
            },
            .full => {
                raw = rawSettings(saved);
                raw.iflag.INPCK = false;
            },
        }
        raw.cc[@backingInt(std.posix.V.MIN)] = 1;
        raw.cc[@backingInt(std.posix.V.TIME)] = 0;
        return raw;
    }

    /// Windows: waits up to `timeout_ms` for a typed character on a console,
    /// discarding the events before it that a read would wait past.
    ///
    /// - `input`: the console's input handle.
    /// - `timeout_ms`: the longest to wait.
    /// - Returns: true once a read has a character to return.
    fn consoleReady(input: std.os.windows.HANDLE, timeout_ms: u32) bool {
        const deadline = Console.GetTickCount64() + timeout_ms;
        while (true) {
            const now = Console.GetTickCount64();
            const left: u32 = if (now >= deadline) 0 else @intCast(deadline - now);
            if (Console.WaitForSingleObject(input, left) != Console.wait_object_0) return false;

            var records: [Console.peek_records]InputRecord = undefined;
            var count: u32 = 0;
            if (!Console.PeekConsoleInputW(input, &records, records.len, &count).toBool()) return true;
            for (records[0..count]) |record| {
                if (record.event_type == Console.key_event and record.key_down.toBool() and record.unicode_char != 0) return true;
            }
            // Nothing a read returns: drop what was looked at, and wait on.
            if (!Console.ReadConsoleInputW(input, &records, count, &count).toBool()) return true;
            if (left == 0) return false;
        }
    }

    /// Windows: whether a read of `input` would return at once. False only
    /// for a live pipe with nothing in it.
    ///
    /// - `input`: the input handle.
    /// - Returns: true when a read would return at once.
    fn pipeReady(input: std.os.windows.HANDLE) bool {
        var available: u32 = 0;
        if (!Console.PeekNamedPipe(input, null, 0, null, &available, null).toBool()) return true;
        return available > 0;
    }

    /// Takes over `signals` so they restore the terminal first, unless
    /// another raw terminal already has.
    fn handleSignals(self: *Self) void {
        if (restore_termios != null) return;
        raw_termios = rawTermios(self.saved, self.mode);
        restore_termios = self.saved;
        self.handles_signals = true;
        // With its information, which a handler of the program's own may want.
        var action = std.posix.Sigaction{
            .handler = .{ .sigaction = onSignal },
            .mask = std.posix.sigemptyset(),
            .flags = std.posix.SA.SIGINFO,
        };
        for (signals, &previous_actions) |sig, *previous| {
            std.posix.sigaction(sig, null, previous);
            if (previous.handler.handler == std.posix.SIG.IGN) continue;
            std.posix.sigaction(sig, &action, null);
        }
    }

    /// Gives `signals` back the actions they had, if this terminal took them
    /// over.
    fn releaseSignals(self: *Self) void {
        if (!self.handles_signals) return;
        raw_on.store(false, .seq_cst);
        for (signals, &previous_actions) |sig, *previous| std.posix.sigaction(sig, previous, null);
        restore_termios = null;
        self.handles_signals = false;
    }

    /// Restores the terminal, then hands the signal to the action it had
    /// before raw mode. The default is put back and the signal raised again,
    /// to be delivered (ending the process) once this handler returns. A
    /// handler of the program's own is called as the kernel would have, and
    /// if it returns, raw mode comes back and this handler stays.
    ///
    /// Only async-signal-safe calls, with nowhere to report a failure.
    ///
    /// - `sig`: the signal.
    /// - `info`: what the kernel says of it.
    /// - `context`: the interrupted context, passed on to a handler.
    fn onSignal(sig: std.posix.SIG, info: *const std.posix.siginfo_t, context: ?*anyopaque) callconv(.c) void {
        if (restore_termios) |*original| {
            mod.TerminalAttributes.setFromSignal(std.posix.STDIN_FILENO, .FLUSH, original);
        }
        for (signals, &previous_actions) |candidate, *previous| {
            if (candidate != sig) continue;
            if (previous.flags & std.posix.SA.SIGINFO != 0) {
                if (previous.handler.sigaction) |handler| {
                    handler(sig, info, context);
                    return reraw();
                }
            } else if (previous.handler.handler != std.posix.SIG.DFL and previous.handler.handler != std.posix.SIG.IGN) {
                if (previous.handler.handler) |handler| {
                    handler(sig);
                    return reraw();
                }
            }
            std.posix.sigaction(sig, previous, null);
            std.posix.raise(sig) catch return;
            return;
        }
    }

    /// Puts raw mode back after the program's own handler returned, while
    /// raw mode is still on.
    fn reraw() void {
        if (!raw_on.load(.seq_cst)) return;
        mod.TerminalAttributes.setFromSignal(std.posix.STDIN_FILENO, .FLUSH, &raw_termios);
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(RawTerminal);
}

test "raw terminal waits past console events that are not keys" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const input = Console.GetStdHandle(Console.std_input) orelse return error.SkipZigTest;
    var mode: u32 = 0;
    if (!Console.GetConsoleMode(input, &mode).toBool()) return error.SkipZigTest;

    // A focus event (`FOCUS_EVENT`, 0x10) wakes a wait on the console, but no
    // read returns it: the read must time out, not wait for a key.
    const focus = [1]InputRecord{.{ .event_type = 0x0010, .key_down = .TRUE, .repeat_count = 0, .virtual_key_code = 0, .virtual_scan_code = 0, .unicode_char = 0, .control_key_state = 0 }};
    var written: u32 = 0;
    try std.testing.expect(Console.WriteConsoleInputW(input, &focus, 1, &written).toBool());
    var buffer: [8]u8 = undefined;
    try std.testing.expectEqual(@as(?usize, null), try mod.RawTerminal.readInput(&buffer, 200));
}

/// The test's handler of the program's own: counts its calls.
var test_handled: u32 = 0;

fn testHandler(sig: std.posix.SIG) callconv(.c) void {
    _ = sig;
    test_handled += 1;
}

test "raw terminal hands a signal to the program's own handler and stays" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // As `handleSignals` would leave it, for SIGHUP, without a terminal: the
    // program had a handler of its own, so the signal is not raised again.
    const index = std.mem.findScalar(std.posix.SIG, &RawTerminal.signals, .HUP).?;
    const saved = RawTerminal.previous_actions[index];
    defer RawTerminal.previous_actions[index] = saved;
    RawTerminal.previous_actions[index] = .{ .handler = .{ .handler = testHandler }, .mask = std.posix.sigemptyset(), .flags = 0 };

    const info = std.mem.zeroes(std.posix.siginfo_t);
    RawTerminal.onSignal(.HUP, &info, null);
    RawTerminal.onSignal(.HUP, &info, null);
    try std.testing.expectEqual(@as(u32, 2), test_handled);
}

test "raw terminal's key mode reads every control key, and output stays processed" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var saved = std.mem.zeroes(std.posix.termios);
    saved.iflag.IXON = true;
    saved.lflag.IEXTEN = true;
    saved.oflag.OPOST = true;
    const keys = RawTerminal.rawTermios(saved, .keys);
    try std.testing.expect(!keys.iflag.IXON and !keys.lflag.IEXTEN);
    try std.testing.expect(keys.oflag.OPOST);
}

test "raw terminal needs a terminal" {
    // Under `zig build test` stdin is not a terminal; when it is one, raw
    // mode must come and go cleanly.
    var terminal = mod.RawTerminal.init(std.testing.io, .full) catch |err| {
        try std.testing.expectEqual(error.NotATerminal, err);
        return;
    };
    terminal.deinit();
}
