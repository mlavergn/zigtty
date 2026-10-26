const std = @import("std");
const log = std.log.scoped(.zigtty_pty);
const mod = @import("module.zig");
const builtin = @import("builtin");

/// The backend for the build target.
const PtyBackend = if (builtin.os.tag == .windows) mod.WindowsPty else mod.PosixPty;

/// A shell (or any program) on a pseudo-terminal: it sees a real terminal,
/// so it draws, prompts and handles keys as it would in a terminal window.
///
/// Picks its backend at compile time: `PosixPty` (fork and exec on a
/// pseudo-terminal) or `WindowsPty` (ConPTY). Each backend compiles only for
/// its own OS, so the barrel exports the other as `void`. `spawn` runs the
/// operator's shell in their home directory; `init` runs any program with
/// the caller's environment and directory.
pub const Pty = struct {
    const Self = @This();

    /// `TERM` when the caller names none, or one that does not look like a
    /// terminal type.
    pub const default_term = "xterm-256color";

    /// The longest `TERM` accepted.
    const max_term = 32;

    /// How often `stop` looks for the program gone during its grace period.
    const stop_poll_ms: u64 = 10;

    /// Android's shell, where there is no `/bin/sh`.
    const android_shell = "/system/bin/sh";

    backend: PtyBackend,
    /// `startReader` started a task that reads the output.
    reading: bool = false,

    /// Starts a program on a new terminal, exactly as given: no login shell,
    /// no `TERM` of its own.
    ///
    /// POSIX: the program leads a session of its own, with the terminal as
    /// its controlling one and in front of it, as a terminal emulator starts
    /// a shell, so nothing it does there is stopped, and signalling its group
    /// reaches whatever it started. Windows: it runs in a job of its own, for
    /// `kill` to reach the same, and never as a batch file (`isBatchFile`).
    ///
    /// - `allocator`: allocator for the call's scratch.
    /// - `io`: IO interface, for looking along `PATH`.
    /// - `argv`: the program and its arguments; a bare name is looked for on
    ///   `environ_map`'s `PATH` (`findProgram`). Borrowed.
    /// - `environ_map`: the program's whole environment, `TERM` included.
    /// - `cwd`: the directory it starts in, or null for this process's.
    /// - `size`: the terminal's size.
    /// - Returns: the running program; `error.TtyUnavailable` when it is not
    ///   found or could not be started, or when an argument, the directory or
    ///   an environment value holds a NUL; propagates
    ///   allocation failure.
    pub fn init(allocator: std.mem.Allocator, io: std.Io, argv: []const []const u8, environ_map: *const std.process.Environ.Map, cwd: ?[]const u8, size: mod.tty.TerminalSize) !Self {
        log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });

        if (argv.len == 0) return error.TtyUnavailable;
        if (!Self.isPassable(argv, environ_map, cwd)) return error.TtyUnavailable;
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const scratch = arena.allocator();

        var program = argv;
        const found = try Self.findProgram(scratch, io, argv[0], Self.pathOf(environ_map));
        if (found) |path| {
            const resolved = try scratch.dupe([]const u8, argv);
            // POSIX: the program starts in `cwd`, so a relative path (`./tool`,
            // or one found on a relative `PATH` entry) is made absolute here,
            // where it was found. Windows resolves it here itself.
            const relative = builtin.os.tag != .windows and !std.Io.Dir.path.isAbsolute(path);
            resolved[0] = if (relative) try Self.absolutePath(scratch, io, path) else path;
            program = resolved;
        } else if (builtin.os.tag != .windows) {
            log.warn("{s} is not a program here", .{argv[0]});
            return error.TtyUnavailable;
        }
        // Windows: a name not on `PATH` goes to `CreateProcess` as it is,
        // which looks in its own places (the system directory among them).
        if (builtin.os.tag == .windows and Self.isBatchFile(program[0])) {
            log.warn("{s} is a batch file; run it through cmd.exe /c", .{program[0]});
            return error.TtyUnavailable;
        }
        const cols = @max(size.cols, 1);
        const rows = @max(size.rows, 1);
        const self = Self{ .backend = try PtyBackend.init(allocator, io, program, environ_map, cwd, cols, rows) };
        return self;
    }

    /// Releases the terminal, hanging the shell up if it still runs.
    ///
    /// - `self`: the terminal; nothing may be reading it.
    /// - Returns: nothing.
    pub fn deinit(self: *Self) void {
        self.backend.deinit();
    }

    /// Starts the operator's shell, or `command`, on a new terminal: `init`
    /// with this process's environment, the login shell and the home
    /// directory.
    ///
    /// - `allocator`: allocator for the call's scratch.
    /// - `io`: IO interface, for finding PowerShell on Windows.
    /// - `environ`: this process's environment, which the shell inherits
    ///   with `TERM` set to `term`.
    /// - `command`: the program and its arguments, or null for the login
    ///   shell (`defaultShell`).
    /// - `size`: the terminal's size.
    /// - `term`: its type; `default_term` when empty or not a terminal type
    ///   (`isTermName`), since it may come from another machine.
    /// - Returns: the running shell; `error.TtyUnavailable` when it could not be
    ///   started; propagates allocation failure.
    pub fn spawn(allocator: std.mem.Allocator, io: std.Io, environ: std.process.Environ, command: ?[]const []const u8, size: mod.tty.TerminalSize, term: []const u8) !Self {
        log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });

        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const scratch = arena.allocator();

        var environ_map = environ.createMap(scratch) catch |err| {
            log.warn("could not read the environment [{t}]", .{err});
            return error.TtyUnavailable;
        };
        try environ_map.put("TERM", if (Self.isTermName(term)) term else default_term);

        const home = environ_map.get(if (builtin.os.tag == .windows) "USERPROFILE" else "HOME");
        const argv = command orelse try Self.defaultShell(scratch, io, &environ_map);
        return Self.init(allocator, io, argv, &environ_map, home, size);
    }

    /// Reads what the shell wrote.
    ///
    /// - `self`: the terminal.
    /// - `buffer`: where to put it.
    /// - Returns: the bytes read, 0 at the end; propagates read failures.
    pub fn read(self: *Self, buffer: []u8) !usize {
        return self.backend.read(buffer);
    }

    /// Writes what the operator typed.
    ///
    /// - `self`: the terminal.
    /// - `bytes`: the input.
    /// - Returns: nothing; `error.TtyUnavailable` once the shell is gone;
    ///   POSIX: `error.Timeout` when the program takes none of it for 2 s (it
    ///   reads nothing, and its input queue is full), so a caller that also
    ///   reads keys is never held by it.
    pub fn write(self: *const Self, bytes: []const u8) !void {
        return self.backend.write(bytes);
    }

    /// Changes the terminal's size.
    ///
    /// - `self`: the terminal.
    /// - `cols`, `rows`: the new size.
    /// - Returns: nothing.
    pub fn resize(self: *Self, cols: u16, rows: u16) void {
        self.backend.resize(@max(cols, 1), @max(rows, 1));
    }

    /// Makes `read` reach the end once the shell exits, even while something
    /// else holds the terminal: ConPTY keeps its output open after the shell
    /// exits, so the Windows backend closes it then. POSIX reads already end.
    ///
    /// - `self`: the terminal, at the address it keeps until `deinit`.
    /// - Returns: nothing.
    pub fn watch(self: *Self) void {
        log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });

        if (builtin.os.tag == .windows) self.backend.watch();
    }

    /// Hangs the shell up; `read` then reaches the end.
    ///
    /// - `self`: the terminal.
    /// - Returns: nothing.
    pub fn hangup(self: *Self) void {
        self.backend.hangup();
    }

    /// Ends the shell from the thread that reads its output, which keeps
    /// reading until the end. On Windows the console is left open for
    /// `watch`'s callback to close once the shell exits: closing it here
    /// could wait for output only this thread drains. POSIX hangs up.
    ///
    /// - `self`: the terminal.
    /// - Returns: nothing.
    pub fn terminate(self: *Self) void {
        if (builtin.os.tag == .windows) self.backend.terminate() else self.backend.hangup();
    }

    /// Asks the program to end, as closing its window would: `SIGTERM` to
    /// its session (POSIX), or the console closed, which sends everything
    /// attached to it a close event (Windows). Its output is still read until
    /// it has gone, and on Windows the console stays closed.
    ///
    /// - `self`: the terminal; on Windows not on the thread that reads it.
    ///   POSIX sends nothing once the program is reaped, since its id may
    ///   belong to another process by then.
    /// - Returns: nothing.
    pub fn requestExit(self: *Self) void {
        if (builtin.os.tag == .windows) self.backend.hangup() else self.backend.signal(.TERM);
    }

    /// Ends the program and everything it started, at once: `SIGKILL` to its
    /// session (POSIX), or its job ended (Windows).
    ///
    /// - `self`: the terminal; as `requestExit`.
    /// - Returns: nothing.
    pub fn kill(self: *Self) void {
        if (builtin.os.tag == .windows) self.backend.kill() else self.backend.signal(.KILL);
    }

    /// Ends the program and whatever it started: asked first
    /// (`requestExit`), `grace_ms` to go on its own, then killed (`kill`).
    /// Nothing is signalled once the program is reaped (POSIX), since its
    /// id may belong to another process by then.
    ///
    /// On Windows without a reader (`startReader` never ran, or was
    /// refused) it kills at once: asking closes the console, which before
    /// Windows 11 24H2 waits for output that nobody is left to read.
    ///
    /// - `self`: the terminal; on Windows not on the thread that reads it.
    /// - `io`: IO interface, for the grace period's waits.
    /// - `grace_ms`: how long it may take; 0 kills it right after asking.
    /// - Returns: nothing.
    pub fn stop(self: *Self, io: std.Io, grace_ms: u64) void {
        log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });

        if (self.exited()) return;
        if (builtin.os.tag == .windows and !self.reading) {
            self.kill();
            return;
        }
        self.requestExit();
        var waited: u64 = 0;
        while (waited < grace_ms and !self.exited()) : (waited += stop_poll_ms) {
            io.sleep(.fromMilliseconds(stop_poll_ms), .awake) catch break;
        }
        if (!self.exited()) self.kill();
    }

    /// Reports whether the program has exited, without waiting. POSIX reaps
    /// it if it has, so a later `wait` returns at once.
    ///
    /// - `self`: the terminal.
    /// - Returns: true once it has exited.
    pub fn exited(self: *Self) bool {
        return self.backend.exited();
    }

    /// Starts the task that reads the program's output: `watch`, then
    /// `reader(context)` on a task of `group`'s.
    ///
    /// A long-lived reader starts with `concurrent`, and a refusal is a
    /// failed start: `async` would run it inline once the pool's slots are
    /// taken, and it would not return until the program exits.
    ///
    /// - `self`: the terminal, at the address it keeps until `deinit`.
    /// - `io`: IO interface the task runs on.
    /// - `group`: the group the task joins; the caller awaits it.
    /// - `reader`: the task's function, taking `context`.
    /// - `context`: its argument.
    /// - Returns: nothing; `error.TtyUnavailable` when the task is refused.
    pub fn startReader(self: *Self, io: std.Io, group: *std.Io.Group, comptime reader: anytype, context: anytype) !void {
        log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });

        // Windows: without it the reads never end, since ConPTY keeps its
        // output open after the program exits.
        self.watch();
        group.concurrent(io, reader, .{context}) catch |err| {
            log.warn("could not start the terminal's reader [{t}]", .{err});
            return error.TtyUnavailable;
        };
        self.reading = true;
    }

    /// Waits for the shell to exit.
    ///
    /// - `self`: the terminal.
    /// - Returns: its exit status, or null when a signal ended it.
    pub fn wait(self: *Self) ?i32 {
        return self.backend.wait();
    }

    /// Waits for the program to exit, as `wait` does, and says how it ended.
    ///
    /// - `self`: the terminal.
    /// - Returns: its exit code, or (POSIX) the signal that ended it; Windows
    ///   codes past 255 are `.unknown`, carrying the whole code.
    pub fn waitTerm(self: *Self) std.process.Child.Term {
        return self.backend.waitTerm();
    }

    /// The operator's login shell.
    ///
    /// - macOS, Linux: `$SHELL -l`. When `SHELL` is not an absolute path:
    ///   Termux's `$PREFIX/bin/login` (it starts the user's shell itself),
    ///   else `/bin/sh -l`, else Android's `/system/bin/sh -l`.
    /// - Windows: `pwsh.exe -NoLogo` from `PATH`, else Windows PowerShell.
    ///
    /// - `allocator`: allocator for the result; typically an arena.
    /// - `io`: IO interface, for looking along `PATH`.
    /// - `environ_map`: the environment.
    /// - Returns: the program and its arguments; propagates allocation failure.
    pub fn defaultShell(allocator: std.mem.Allocator, io: std.Io, environ_map: *const std.process.Environ.Map) ![]const []const u8 {
        if (builtin.os.tag != .windows) {
            const shell = environ_map.get("SHELL") orelse "";
            if (std.mem.startsWith(u8, shell, "/")) return allocator.dupe([]const u8, &.{ try allocator.dupe(u8, shell), "-l" });

            if (environ_map.get("PREFIX")) |prefix| {
                if (std.mem.startsWith(u8, prefix, "/")) {
                    const login = try std.Io.Dir.path.join(allocator, &.{ prefix, "bin", "login" });
                    if (Self.exists(io, login)) return allocator.dupe([]const u8, &.{login});
                }
            }
            // Android has no `/bin/sh`.
            const program = if (Self.exists(io, "/bin/sh") or !Self.exists(io, android_shell)) "/bin/sh" else android_shell;
            return allocator.dupe([]const u8, &.{ try allocator.dupe(u8, program), "-l" });
        }

        if (try Self.findProgram(allocator, io, "pwsh.exe", Self.pathOf(environ_map))) |pwsh| {
            return allocator.dupe([]const u8, &.{ pwsh, "-NoLogo" });
        }
        const root = environ_map.get("SystemRoot") orelse "C:\\Windows";
        const fallback = try std.Io.Dir.path.join(allocator, &.{ root, "System32", "WindowsPowerShell", "v1.0", "powershell.exe" });
        return allocator.dupe([]const u8, &.{ fallback, "-NoLogo" });
    }

    /// Finds the program a command names: itself when it holds a path
    /// separator, else the first of that name on `path_list`.
    ///
    /// POSIX: the first executable regular file, so a directory of that
    /// name (a checkout on `PATH`) is passed over. Windows: the name as given when it
    /// has an extension, else with `.exe`, then `.com`, as `CreateProcess`
    /// would add; never a batch file (`.cmd`, `.bat`), which only `cmd.exe`
    /// runs, with its own rules for arguments.
    ///
    /// - `allocator`: owns the result; typically an arena.
    /// - `io`: IO interface, for checking each candidate.
    /// - `name`: the command.
    /// - `path_list`: the `PATH` to search: `:`-separated, `;` on Windows.
    /// - Returns: the path, or null when nothing on `PATH` matches; propagates
    ///   allocation failure.
    pub fn findProgram(allocator: std.mem.Allocator, io: std.Io, name: []const u8, path_list: []const u8) !?[]const u8 {
        const windows = builtin.os.tag == .windows;
        const separators: []const u8 = if (windows) "/\\:" else "/";
        if (std.mem.findAny(u8, name, separators) != null) return try allocator.dupe(u8, name);

        const suffixes: []const []const u8 = if (!windows)
            &.{""}
        else if (std.mem.findScalar(u8, name, '.') != null)
            &.{""}
        else
            &.{ ".exe", ".com" };
        var directories = std.mem.tokenizeScalar(u8, path_list, if (windows) ';' else ':');
        while (directories.next()) |directory| {
            for (suffixes) |suffix| {
                const file = try std.mem.concat(allocator, u8, &.{ name, suffix });
                const candidate = try std.Io.Dir.path.join(allocator, &.{ directory, file });
                std.Io.Dir.cwd().access(io, candidate, .{ .execute = !windows }) catch continue;
                const stat = std.Io.Dir.cwd().statFile(io, candidate, .{}) catch continue;
                if (stat.kind != .file) continue;
                return candidate;
            }
        }
        return null;
    }

    /// Reports whether `text` looks like a terminal type: letters, digits,
    /// `-`, `.` and `_`, at most 32 of them.
    ///
    /// - `text`: the candidate, possibly from another machine.
    /// - Returns: true for a plausible `TERM`.
    pub fn isTermName(text: []const u8) bool {
        if (text.len == 0 or text.len > max_term) return false;
        for (text) |char| {
            if (!std.ascii.isAlphanumeric(char) and char != '-' and char != '.' and char != '_') return false;
        }
        return true;
    }

    /// Reports whether the strings a program is started with reach it whole.
    /// A NUL ends a string where the system reads it: an argument would be
    /// cut short (on Windows the whole command line, dropping the arguments
    /// after it), and an environment value would end early or, on Windows,
    /// add a variable of its own.
    ///
    /// - `argv`: the program and its arguments.
    /// - `environ_map`: the program's environment.
    /// - `cwd`: the directory it starts in, or null.
    /// - Returns: true when none holds a NUL.
    fn isPassable(argv: []const []const u8, environ_map: *const std.process.Environ.Map, cwd: ?[]const u8) bool {
        for (argv) |arg| {
            if (std.mem.findScalar(u8, arg, 0) == null) continue;
            log.warn("an argument of {s} holds a NUL", .{std.mem.sliceTo(argv[0], 0)});
            return false;
        }
        if (cwd) |path| if (std.mem.findScalar(u8, path, 0) != null) {
            log.warn("the directory for {s} holds a NUL", .{std.mem.sliceTo(argv[0], 0)});
            return false;
        };
        var entries = environ_map.iterator();
        while (entries.next()) |entry| {
            // Names: `Environ.Map.put` refuses a NUL or `=` in one already.
            if (std.mem.findScalar(u8, entry.value_ptr.*, 0) == null) continue;
            log.warn("the environment variable {s} holds a NUL", .{entry.key_ptr.*});
            return false;
        }
        return true;
    }

    /// `path` against this process's directory.
    ///
    /// - `allocator`: owns the returned path.
    /// - `io`: the I/O implementation.
    /// - `path`: a relative path.
    /// - Returns: the absolute path; `error.TtyUnavailable` when this
    ///   directory cannot be read; propagates allocation failure.
    fn absolutePath(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ![]const u8 {
        const current = std.process.currentPathAlloc(io, allocator) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                log.warn("could not read this directory, for {s} [{t}]", .{ path, err });
                return error.TtyUnavailable;
            },
        };
        return std.Io.Dir.path.join(allocator, &.{ current, path });
    }

    /// Reports whether `path` names something that exists.
    ///
    /// - `io`: the I/O implementation.
    /// - `path`: the path.
    /// - Returns: true when something is there.
    fn exists(io: std.Io, path: []const u8) bool {
        std.Io.Dir.cwd().access(io, path, .{}) catch return false;
        return true;
    }

    /// Reports whether Windows would run `name` as a batch file: it ends in
    /// `.bat` or `.cmd`, in any case, even before dots or spaces, which
    /// Windows drops from a file name. `CreateProcess` runs one through
    /// `cmd.exe`, which parses its arguments by rules of its own that
    /// `WindowsPty`'s quoting cannot guard: an `&` in one runs a second
    /// command.
    ///
    /// - `name`: the program's name or path.
    /// - Returns: true for a batch file.
    fn isBatchFile(name: []const u8) bool {
        const extension = std.Io.Dir.path.extension(std.mem.trimEnd(u8, name, ". "));
        return std.ascii.eqlIgnoreCase(extension, ".bat") or std.ascii.eqlIgnoreCase(extension, ".cmd");
    }

    /// The `PATH` in `environ_map`, which Windows spells in any case.
    ///
    /// - `environ_map`: the environment.
    /// - Returns: the `PATH`, or an empty one.
    fn pathOf(environ_map: *const std.process.Environ.Map) []const u8 {
        if (environ_map.get("PATH")) |path| return path;
        if (builtin.os.tag != .windows) return "";
        var entries = environ_map.iterator();
        while (entries.next()) |entry| {
            if (std.ascii.eqlIgnoreCase(entry.key_ptr.*, "PATH")) return entry.value_ptr.*;
        }
        return "";
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(Pty);
}

test "pty accepts terminal types and nothing else" {
    try std.testing.expect(mod.Pty.isTermName("xterm-256color"));
    try std.testing.expect(mod.Pty.isTermName("screen.xterm-256color"));
    try std.testing.expect(!mod.Pty.isTermName("xterm; rm -rf /"));
    try std.testing.expect(!mod.Pty.isTermName(""));
}

test "pty picks the login shell" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var environ_map = std.process.Environ.Map.init(arena.allocator());
    try environ_map.put("SHELL", "/bin/zsh");
    const zsh = try mod.Pty.defaultShell(arena.allocator(), std.testing.io, &environ_map);
    try std.testing.expectEqualStrings("/bin/zsh", zsh[0]);
    try std.testing.expectEqualStrings("-l", zsh[1]);

    try environ_map.put("SHELL", "zsh");
    try std.testing.expectEqualStrings("/bin/sh", (try mod.Pty.defaultShell(arena.allocator(), std.testing.io, &environ_map))[0]);

    // Termux: no usable `SHELL`, but `$PREFIX/bin/login`, which takes no `-l`.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "bin");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "bin/login", .data = "#!/bin/sh\n" });
    const prefix = try std.Io.Dir.path.join(arena.allocator(), &.{ std.testing.TmpDir.parent_dir_path, &tmp.sub_path });
    const prefix_absolute = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, prefix, arena.allocator());
    try environ_map.put("PREFIX", prefix_absolute);
    const login = try mod.Pty.defaultShell(arena.allocator(), std.testing.io, &environ_map);
    try std.testing.expectEqual(@as(usize, 1), login.len);
    try std.testing.expect(std.mem.endsWith(u8, login[0], "/bin/login"));
}

test "pty makes a relative program absolute against this directory" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const current = try std.process.currentPathAlloc(std.testing.io, arena.allocator());
    const absolute = try mod.Pty.absolutePath(arena.allocator(), std.testing.io, "./tool");
    try std.testing.expect(std.Io.Dir.path.isAbsolute(absolute));
    try std.testing.expect(std.mem.startsWith(u8, absolute, current));
    try std.testing.expect(std.mem.endsWith(u8, absolute, "tool"));
}

test "pty finds a program on PATH" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const io = std.testing.io;
    try std.testing.expectEqualStrings("./tool", (try mod.Pty.findProgram(scratch, io, "./tool", "/bin")).?);
    try std.testing.expectEqualStrings("/bin/sh", (try mod.Pty.findProgram(scratch, io, "sh", "/nowhere::/bin")).?);
    try std.testing.expectEqual(@as(?[]const u8, null), try mod.Pty.findProgram(scratch, io, "no-such-program-here", "/bin"));

    // A directory of that name (a checkout on `PATH`) is passed over.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "sh", .default_dir);
    const checkouts = try std.fmt.allocPrint(scratch, ".zig-cache/tmp/{s}:/bin", .{tmp.sub_path});
    try std.testing.expectEqualStrings("/bin/sh", (try mod.Pty.findProgram(scratch, io, "sh", checkouts)).?);
}

test "pty refuses strings that would not reach the program whole" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var environ_map = std.process.Environ.Map.init(allocator);
    defer environ_map.deinit();
    const size: mod.tty.TerminalSize = .{ .cols = 80, .rows = 24 };

    try std.testing.expectError(error.TtyUnavailable, mod.Pty.init(allocator, std.testing.io, &.{ "/bin/sh", "--x\x00--y" }, &environ_map, null, size));
    try std.testing.expectError(error.TtyUnavailable, mod.Pty.init(allocator, std.testing.io, &.{"/bin/sh"}, &environ_map, "/tmp\x00/x", size));
    try environ_map.put("NAME", "x\x00PATH=/evil");
    try std.testing.expectError(error.TtyUnavailable, mod.Pty.init(allocator, std.testing.io, &.{"/bin/sh"}, &environ_map, null, size));
}

test "pty knows a batch file however it is spelled" {
    try std.testing.expect(mod.Pty.isBatchFile("npm.cmd"));
    try std.testing.expect(mod.Pty.isBatchFile("C:\\tools\\Build.BAT"));
    try std.testing.expect(mod.Pty.isBatchFile("x.cmd. ."));
    try std.testing.expect(!mod.Pty.isBatchFile("cmd.exe"));
    try std.testing.expect(!mod.Pty.isBatchFile("C:\\x.cmd\\tool.exe"));
    try std.testing.expect(!mod.Pty.isBatchFile("pwsh"));
}

test "pty finds a program on the Windows PATH" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const io = std.testing.io;
    var environ_map = try std.testing.environ.createMap(scratch);
    const path_list = mod.Pty.pathOf(&environ_map);
    const cmd = (try mod.Pty.findProgram(scratch, io, "cmd", path_list)) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.ascii.endsWithIgnoreCase(cmd, "\\cmd.exe"));
    try std.testing.expectEqualStrings("C:\\tool.exe", (try mod.Pty.findProgram(scratch, io, "C:\\tool.exe", path_list)).?);
    try std.testing.expectEqual(@as(?[]const u8, null), try mod.Pty.findProgram(scratch, io, "no-such-program-here", path_list));
}

test "pty runs a command on a terminal" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    var pty = try mod.Pty.spawn(allocator, std.testing.io, .{ .block = .empty }, &.{ "/bin/sh", "-c", "echo $TERM" }, .{ .cols = 80, .rows = 24 }, "vt100");
    defer pty.deinit();

    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(allocator);
    var buffer: [128]u8 = undefined;
    while (true) {
        const count = try pty.read(&buffer);
        if (count == 0) break;
        try output.appendSlice(allocator, buffer[0..count]);
    }
    try std.testing.expect(std.mem.find(u8, output.items, "vt100") != null);
    try std.testing.expectEqual(@as(?i32, 0), pty.wait());
}
