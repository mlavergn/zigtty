const std = @import("std");
const log = std.log.scoped(.zigtty_pty_posix);
const mod = @import("module.zig");
const builtin = @import("builtin");

/// macOS's pseudo-terminal calls and requests, which `std.c` does not
/// declare. macOS builds always link libc, so these resolve there.
const Darwin = struct {
    const Self = @This();

    extern "c" fn grantpt(fd: c_int) c_int;
    extern "c" fn unlockpt(fd: c_int) c_int;
    extern "c" fn ptsname_r(fd: c_int, buffer: [*]u8, length: usize) c_int;
    /// macOS's own signature: `std.c.ioctl` takes the request as a `c_int`,
    /// which sign-extends requests with the top bit set (`TIOCSWINSZ`).
    extern "c" fn ioctl(fd: c_int, request: c_ulong, ...) c_int;

    /// `TIOCSCTTY`, `_IO('t', 97)`: make this terminal the caller's
    /// controlling one.
    const make_controlling_terminal: u32 = 0x20007461;
    /// `TIOCSWINSZ`, `_IOW('t', 103, struct winsize)`: set the window size.
    const set_window_size: u32 = 0x80087467;
};

/// How `PosixPty.init` learns that its child's `exec` happened, or that it
/// failed.
///
/// Linux: a pipe both ends of which are close-on-exec from the start; the
/// child's `exec` closes the write end, so the parent reads its end (or the
/// byte the child writes when `exec` fails).
///
/// macOS cannot make a pipe close-on-exec atomically, and a program another
/// thread forks between `pipe` and `fcntl` would keep the write end, and the
/// parent waiting for its end, as long as that program runs. So the parent
/// asks the kernel instead (kqueue's `NOTE_EXEC`), which it must do before the
/// child can `exec`: the child waits for a byte on a pipe first. Nothing waits
/// for that pipe's end, so a copy another program keeps changes nothing.
const ExecHandshake = struct {
    const Self = @This();

    /// The pipe's read and write ends; -1 once closed.
    ends: [2]std.posix.fd_t,

    /// Opens the pipe.
    ///
    /// - Returns: the handshake; `error.TtyUnavailable` when no pipe could be made.
    fn init() !Self {
        var ends: [2]std.posix.fd_t = undefined;
        if (builtin.os.tag == .linux) {
            if (std.os.linux.errno(std.os.linux.pipe2(&ends, .{ .CLOEXEC = true })) != .SUCCESS) return error.TtyUnavailable;
        } else {
            if (std.c.pipe(&ends) != 0) return error.TtyUnavailable;
            // Only so the shell does not inherit them; see the type's doc.
            for (ends) |end| _ = std.c.fcntl(end, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC));
        }
        const self = Self{ .ends = ends };
        return self;
    }

    /// Closes whatever ends are still open.
    ///
    /// - `self`: the handshake.
    /// - Returns: nothing.
    fn deinit(self: *Self) void {
        for (&self.ends) |*end| Self.close(end);
    }

    /// The child's side, right after the fork: Linux drops the read
    /// end; macOS drops the write end and waits for the parent's go-ahead,
    /// exiting if it never comes. Only system calls.
    fn childBegin(self: *Self) void {
        if (builtin.os.tag == .linux) {
            Self.close(&self.ends[0]);
            return;
        }
        Self.close(&self.ends[1]);
        var go: [1]u8 = undefined;
        while (true) {
            const rc = std.posix.system.read(self.ends[0], &go, 1);
            switch (std.posix.errno(rc)) {
                .INTR => continue,
                .SUCCESS => if (rc == 1) break,
                else => {},
            }
            std.c._exit(127);
        }
        Self.close(&self.ends[0]);
    }

    /// The child's side before its stdio is replaced: Linux moves the write
    /// end above 2 (a host started with its stdio closed may have been
    /// given it there), so the slave's `dup2`s do not replace it, and a
    /// failed `exec` is still reported. Only system calls.
    fn childLeaveStdio(self: *Self) void {
        if (builtin.os.tag != .linux) return;
        const end = self.ends[1];
        if (end > 2) return;
        const moved = std.os.linux.fcntl(end, std.os.linux.F.DUPFD_CLOEXEC, 3);
        if (std.os.linux.errno(moved) != .SUCCESS) return;
        Self.close(&self.ends[1]);
        self.ends[1] = @intCast(moved);
    }

    /// The child's side when `exec` failed: Linux writes the byte the parent
    /// waits for; macOS's parent learns it from the exit.
    fn childFailed(self: *const Self) void {
        if (builtin.os.tag != .linux) return;
        const failed = [1]u8{1};
        _ = std.posix.system.write(self.ends[1], &failed, 1);
    }

    /// The parent's side: waits until the child has `exec`'d or exited.
    ///
    /// - `self`: the handshake.
    /// - `pid`: the child.
    /// - Returns: true once the child has `exec`'d; false when it exited first,
    ///   or its fate could not be learned (the caller then kills it).
    fn parentAwait(self: *Self, pid: std.posix.pid_t) bool {
        if (builtin.os.tag != .linux) return self.parentAwaitDarwin(pid);

        Self.close(&self.ends[1]);
        var failed: [1]u8 = undefined;
        while (true) {
            const rc = std.posix.system.read(self.ends[0], &failed, 1);
            switch (std.posix.errno(rc)) {
                .INTR => continue,
                .SUCCESS => return rc == 0,
                else => |err| {
                    log.warn("exec handshake failed [{t}]", .{err});
                    return false;
                },
            }
        }
    }

    /// macOS's parent side: watches the child for `NOTE_EXEC` and
    /// `NOTE_EXIT`, then lets it go on.
    ///
    /// - `self`: the handshake.
    /// - `pid`: the child.
    /// - Returns: true when the child ran its program.
    fn parentAwaitDarwin(self: *Self, pid: std.posix.pid_t) bool {
        Self.close(&self.ends[0]);
        // Closing the go-ahead unwritten makes the child exit.
        defer Self.close(&self.ends[1]);

        const queue = std.c.kqueue();
        if (queue < 0) {
            log.warn("could not make a kqueue", .{});
            return false;
        }
        defer _ = std.c.close(queue);

        const watch = [1]std.c.Kevent{.{
            .ident = @intCast(pid),
            .filter = std.c.EVFILT.PROC,
            .flags = std.c.EV.ADD,
            .fflags = std.c.NOTE.EXEC | std.c.NOTE.EXIT,
            .data = 0,
            .udata = 0,
        }};
        var events: [1]std.c.Kevent = undefined;
        if (std.c.kevent(queue, &watch, 1, &events, 0, null) < 0) {
            log.warn("could not watch the child", .{});
            return false;
        }

        const go = [1]u8{1};
        if (std.posix.system.write(self.ends[1], &go, 1) != 1) return false;
        while (true) {
            const count = std.c.kevent(queue, &watch, 0, &events, 1, null);
            if (count == 1) return events[0].fflags & std.c.NOTE.EXEC != 0;
            if (count < 0 and std.posix.errno(count) == .INTR) continue;
            log.warn("could not wait for the child", .{});
            return false;
        }
    }

    /// Closes one end, once.
    ///
    /// - `end`: the descriptor; -1 once closed.
    fn close(end: *std.posix.fd_t) void {
        if (end.* < 0) return;
        _ = std.posix.system.close(end.*);
        end.* = -1;
    }
};

/// A shell on a pseudo-terminal: macOS and Linux.
///
/// The master side stays here; the shell gets the slave side as its stdin,
/// stdout, stderr and controlling terminal, in a session of its own, so the
/// line discipline turns Ctrl-C into SIGINT for whatever runs in it, as it
/// would in a terminal window. That needs `setsid` and `TIOCSCTTY` between
/// `fork` and `exec`, which `std.process.spawn` cannot do, so the child is
/// forked here. It makes only system calls before `exec`, so forking a
/// threaded process is safe. `init` returns once the child has exec'd
/// (`ExecHandshake` tells it), so the shell's session exists by then.
///
/// Every descriptor it opens is close-on-exec from the start, so a program
/// another thread starts meanwhile holds none of them. Nothing signals the
/// program once it is reaped, by whichever thread: its id may belong to
/// another process by then.
pub const PosixPty = struct {
    const Self = @This();

    /// How long `read` waits before checking whether it was hung up.
    const poll_ms = 250;

    /// How long `read` waits for output after the shell has exited.
    const drain_ms = 100;

    /// After `hangup`, how long `read` waits for more of the shell's last
    /// words before it reports the end.
    const hangup_drain_ms = 300;

    /// After `hangup`, the most `read` still returns, so a program that
    /// floods its terminal cannot keep `read` from ending.
    const hangup_drain_bytes = 64 * 1024;

    /// Once the shell has exited or been hung up, the longest `read` goes
    /// on returning output, so a job it left behind that never stops
    /// writing cannot keep `read` from ending.
    const last_words_ms = 2000;

    /// How long `write` waits for the program to take any of its input
    /// before it gives up: a program that reads nothing (a full input queue)
    /// must not keep the caller (a `TtyClient`, reading `~.`) from its keys.
    const write_timeout_ms = 2000;

    /// How long a shell may ignore a hangup before it is killed.
    const linger_ms = 5000;

    /// How long `deinit` gives a program nobody waited for to go on the
    /// hangup before it is killed.
    const release_grace_ms = 500;

    /// How often `deinit` looks for that program gone.
    const reap_poll_ms = 10;

    /// Room for the slave's path (`/dev/pts/12`, `/dev/ttys004`).
    const path_size = 128;

    /// For the clock that bounds the drains and the linger, and the pauses.
    io: std.Io,
    /// The master side.
    master: std.posix.fd_t,
    /// The shell, a session and process group leader.
    pid: std.posix.pid_t,
    /// Set by `hangup`; `read` reports the end once the shell's last words
    /// are read.
    closing: std.atomic.Value(bool) = .init(false),
    /// What `read` may still return after `hangup`.
    hangup_budget: usize = hangup_drain_bytes,
    /// When `read` began reading the shell's last words; used by the reader
    /// only.
    last_words_since: ?std.Io.Timestamp = null,
    /// The shell's wait status, once reaped. Set under `lock`, and never
    /// changed after.
    status: ?u32 = null,
    /// Held across each reap and each signal, so no signal goes out once
    /// the program is reaped. Only ever held for a system call or two.
    lock: std.atomic.Mutex = .unlocked,

    /// Starts `argv` on a new pseudo-terminal.
    ///
    /// - `allocator`: allocator for the call's scratch.
    /// - `io`: IO interface, kept for the terminal's clock and pauses.
    /// - `argv`: the program, by absolute path, and its arguments.
    /// - `environ_map`: the program's environment.
    /// - `cwd`: the directory it starts in, or null for this process's.
    /// - `cols`, `rows`: the terminal's size.
    /// - Returns: the running shell; `error.TtyUnavailable` for an empty
    ///   `argv`, when no pseudo-terminal could be opened or the process could
    ///   not be forked; propagates allocation failure.
    pub fn init(allocator: std.mem.Allocator, io: std.Io, argv: []const []const u8, environ_map: *const std.process.Environ.Map, cwd: ?[]const u8, cols: u16, rows: u16) !Self {
        if (argv.len == 0) return error.TtyUnavailable;
        log.debug("{s}:{d} :: {s} {s}", .{ @src().file, @src().line, @src().fn_name, argv[0] });

        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const scratch = arena.allocator();

        // Everything the child touches is built before the fork.
        const argv_z = try scratch.allocSentinel(?[*:0]const u8, argv.len, null);
        for (argv, argv_z) |arg, *slot| slot.* = try scratch.dupeSentinel(u8, arg, 0);
        const envp_z = try scratch.allocSentinel(?[*:0]const u8, environ_map.count(), null);
        var entries = environ_map.iterator();
        var index: usize = 0;
        while (entries.next()) |entry| : (index += 1) {
            envp_z[index] = try scratch.printSentinel("{s}={s}", .{ entry.key_ptr.*, entry.value_ptr.* }, 0);
        }
        const cwd_z: ?[*:0]const u8 = if (cwd) |path| try scratch.dupeSentinel(u8, path, 0) else null;

        var path_buffer: [path_size]u8 = undefined;
        const master = try Self.openMaster(&path_buffer);
        errdefer _ = std.posix.system.close(master);

        const slave_path: [*:0]const u8 = @ptrCast(&path_buffer);
        // Close-on-exec, so a program another thread starts meanwhile does
        // not inherit it and keep the master's reads from ever ending. The
        // child's `dup2`s onto its stdio clear the flag there.
        const slave_rc = std.posix.system.open(slave_path, .{ .ACCMODE = .RDWR, .NOCTTY = true, .CLOEXEC = true }, @as(std.posix.mode_t, 0));
        if (std.posix.errno(slave_rc) != .SUCCESS) {
            log.warn("could not open {s} [{t}]", .{ std.mem.sliceTo(slave_path, 0), std.posix.errno(slave_rc) });
            return error.TtyUnavailable;
        }
        const slave: std.posix.fd_t = @intCast(slave_rc);
        // After the slave's first open: macOS resets the size then.
        Self.setSize(master, cols, rows);

        defer _ = std.posix.system.close(slave);

        var handshake = try ExecHandshake.init();
        defer handshake.deinit();

        const fork_rc = std.posix.system.fork();
        if (std.posix.errno(fork_rc) != .SUCCESS) {
            log.warn("could not fork [{t}]", .{std.posix.errno(fork_rc)});
            return error.TtyUnavailable;
        }
        const pid: std.posix.pid_t = @intCast(fork_rc);
        if (pid == 0) Self.becomeShell(master, slave, &handshake, argv_z, envp_z, cwd_z);

        var self = Self{ .io = io, .master = master, .pid = pid };
        if (handshake.parentAwait(pid)) return self;
        log.warn("could not start {s}", .{argv[0]});
        // It has exited, or is waiting for a go-ahead that never comes.
        self.send(.KILL);
        self.awaitReap();
        return error.TtyUnavailable;
    }

    /// Closes the master side, hanging up the shell if it still runs, and
    /// reaps it if no `wait` has: given `release_grace_ms` to go on the
    /// hangup, then killed, so no zombie is left behind.
    ///
    /// - `self`: the terminal; nothing may be reading it.
    /// - Returns: nothing.
    pub fn deinit(self: *Self) void {
        _ = std.posix.system.close(self.master);
        var waited: u32 = 0;
        while (!self.reap()) : (waited += reap_poll_ms) {
            if (waited == release_grace_ms) self.send(.KILL);
            self.pause(reap_poll_ms);
        }
    }

    /// Reads what the shell wrote.
    ///
    /// - `self`: the terminal.
    /// - `buffer`: where to put it.
    /// - Returns: the bytes read; 0 once the shell has exited and its output
    ///   is drained, or after `hangup` once its output pauses for
    ///   `hangup_drain_ms` (or passes `hangup_drain_bytes`), so a shell's last
    ///   words (zsh's `Saving session...`) are still read; either way at most
    ///   `last_words_ms` after the first such read. Propagates unexpected read
    ///   failures.
    pub fn read(self: *Self, buffer: []u8) !usize {
        while (!self.closing.load(.acquire)) {
            // Once the shell is gone, only its last output is read: a job it
            // left behind does not keep the terminal open.
            if (self.reap()) return self.readLastWords(buffer, drain_ms);
            if (!try self.awaitOutput(poll_ms)) continue;
            return try self.readNow(buffer) orelse continue;
        }
        if (self.hangup_budget == 0) return 0;
        const count = try self.readLastWords(buffer[0..@min(buffer.len, self.hangup_budget)], hangup_drain_ms);
        self.hangup_budget -= count;
        return count;
    }

    /// Writes what the operator typed. The master side is non-blocking, so
    /// a full input queue (a program that reads nothing) is waited on for
    /// `write_timeout_ms` at most, rather than for as long as it takes.
    ///
    /// - `self`: the terminal.
    /// - `bytes`: the input.
    /// - Returns: nothing; `error.Timeout` when the program took none of what
    ///   is left for `write_timeout_ms` (part of `bytes` may have gone),
    ///   `error.TtyUnavailable` once the shell is gone.
    pub fn write(self: *const Self, bytes: []const u8) !void {
        var done: usize = 0;
        while (done < bytes.len) {
            const rc = std.posix.system.write(self.master, bytes[done..].ptr, bytes.len - done);
            switch (std.posix.errno(rc)) {
                .SUCCESS => done += @intCast(rc),
                .INTR => continue,
                .AGAIN => if (!try self.awaitRoom()) {
                    log.warn("the program took no input for {d} ms; {d} byte(s) not sent", .{ write_timeout_ms, bytes.len - done });
                    return error.Timeout;
                },
                else => return error.TtyUnavailable,
            }
        }
    }

    /// Changes the terminal's size; the shell gets SIGWINCH.
    ///
    /// - `self`: the terminal.
    /// - `cols`, `rows`: the new size.
    /// - Returns: nothing.
    pub fn resize(self: *const Self, cols: u16, rows: u16) void {
        Self.setSize(self.master, cols, rows);
    }

    /// Hangs up: SIGHUP to the shell's session, and `read` returns the end.
    ///
    /// - `self`: the terminal.
    /// - Returns: nothing; a shell already gone is not an error.
    pub fn hangup(self: *Self) void {
        log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });

        self.closing.store(true, .release);
        self.send(.HUP);
    }

    /// Sends a signal to the program's session (its process group, which it
    /// leads), then to the program itself in case it left that group.
    ///
    /// - `self`: the terminal.
    /// - `sig`: the signal.
    /// - Returns: nothing; a program already gone is not an error, and one
    ///   already reaped is not signalled.
    pub fn signal(self: *Self, sig: std.posix.SIG) void {
        log.debug("{s}:{d} :: {s} {t}", .{ @src().file, @src().line, @src().fn_name, sig });

        self.send(sig);
    }

    /// Reports whether the program has exited, reaping it if it has.
    ///
    /// - `self`: the terminal.
    /// - Returns: true once it is reaped.
    pub fn exited(self: *Self) bool {
        return self.reap();
    }

    /// Waits for the shell to exit, killing it if it ignores a hangup.
    ///
    /// - `self`: the terminal; called from the thread that reads it.
    /// - Returns: its exit status, or null when a signal ended it.
    pub fn wait(self: *Self) ?i32 {
        return switch (self.waitTerm()) {
            .exited => |code| code,
            else => null,
        };
    }

    /// Waits for the shell to exit, as `wait` does, and says how it ended.
    ///
    /// - `self`: the terminal; called from the thread that reads it.
    /// - Returns: its exit code, or the signal that ended it.
    pub fn waitTerm(self: *Self) std.process.Child.Term {
        // From the first look after a hangup: time, not looks, since a look
        // that drops output returns at once.
        var hung_up_since: ?std.Io.Timestamp = null;
        while (!self.reap()) {
            // Read while waiting: an exiting program can wait on its unread
            // output (after `hangup`, `read` has stopped).
            self.discardOutput(poll_ms);
            if (!self.closing.load(.acquire)) continue;
            if (self.elapsedMs(&hung_up_since) >= linger_ms) self.send(.KILL);
        }
        const raw = self.status orelse return .{ .unknown = 0 };
        // WIFEXITED / WEXITSTATUS, then WIFSIGNALED / WTERMSIG. Stops are
        // never asked for, so 0x7f is `reap`'s marker for a failed waitpid.
        const low = raw & 0x7f;
        if (low == 0) return .{ .exited = @intCast((raw >> 8) & 0xff) };
        if (low == 0x7f) return .{ .unknown = raw };
        return .{ .signal = @fromBackingInt(@intCast(low)) };
    }

    /// Opens a new pseudo-terminal's master side and names its slave.
    ///
    /// - `path_buffer`: receives the slave's path, NUL-terminated.
    /// - Returns: the master; `error.TtyUnavailable` on failure.
    fn openMaster(path_buffer: *[path_size]u8) !std.posix.fd_t {
        switch (builtin.os.tag) {
            .linux => {
                const linux = std.os.linux;
                const rc = linux.openat(linux.AT.FDCWD, "/dev/ptmx", .{ .ACCMODE = .RDWR, .NOCTTY = true, .CLOEXEC = true, .NONBLOCK = true }, 0);
                if (linux.errno(rc) != .SUCCESS) {
                    log.warn("could not open /dev/ptmx [{t}]", .{linux.errno(rc)});
                    return error.TtyUnavailable;
                }
                const master: std.posix.fd_t = @intCast(rc);
                errdefer _ = linux.close(master);

                var unlock: c_int = 0;
                var number: c_uint = 0;
                if (linux.errno(linux.ioctl(master, linux.T.IOCSPTLCK, @intFromPtr(&unlock))) != .SUCCESS or
                    linux.errno(linux.ioctl(master, linux.T.IOCGPTN, @intFromPtr(&number))) != .SUCCESS)
                {
                    return error.TtyUnavailable;
                }
                _ = std.mem.printSentinel(path_buffer, "/dev/pts/{d}", .{number}, 0) catch return error.TtyUnavailable;
                return master;
            },
            else => {
                // What `posix_openpt` opens, but close-on-exec from the start,
                // which it cannot ask for: set afterwards, a program another
                // thread forks meanwhile could keep the master, and type into
                // the session.
                const rc = std.posix.system.open("/dev/ptmx", .{ .ACCMODE = .RDWR, .NOCTTY = true, .CLOEXEC = true, .NONBLOCK = true }, @as(std.posix.mode_t, 0));
                if (std.posix.errno(rc) != .SUCCESS) {
                    log.warn("could not open /dev/ptmx [{t}]", .{std.posix.errno(rc)});
                    return error.TtyUnavailable;
                }
                const master: std.posix.fd_t = @intCast(rc);
                errdefer _ = std.c.close(master);

                if (Darwin.grantpt(master) != 0 or Darwin.unlockpt(master) != 0) return error.TtyUnavailable;
                if (Darwin.ptsname_r(master, path_buffer, path_buffer.len) != 0) return error.TtyUnavailable;
                return master;
            },
        }
    }

    /// Collects the program's exit if it has exited, without waiting. Under
    /// `lock`, so a reap never falls between `send`'s check and its signal.
    ///
    /// - Returns: true once `status` is set.
    fn reap(self: *Self) bool {
        self.acquire();
        defer self.lock.unlock();
        if (self.status != null) return true;
        var status: if (builtin.os.tag == .linux) i32 else c_int = 0;
        while (true) {
            const rc = std.posix.system.waitpid(self.pid, &status, std.posix.W.NOHANG);
            switch (std.posix.errno(rc)) {
                .SUCCESS => {
                    if (rc == 0) return false;
                    self.status = @bitCast(@as(i32, status));
                    return true;
                },
                .INTR => continue,
                else => |err| {
                    log.warn("waitpid failed [{t}]", .{err});
                    // Nothing left to wait for.
                    self.status = 0xff;
                    return true;
                },
            }
        }
    }

    /// `read` once the shell has exited or been hung up: what arrives
    /// within `pause_ms` of asking (a moment for the last output to cross
    /// from the slave side), for `last_words_ms` at most from the first such
    /// read.
    ///
    /// - `self`: the terminal.
    /// - `buffer`: where the bytes go.
    /// - `pause_ms`: how long to wait for each read.
    /// - Returns: the bytes read; 0 for the end; `error.TtyUnavailable` when the
    ///   terminal fails.
    fn readLastWords(self: *Self, buffer: []u8, pause_ms: i32) !usize {
        while (self.elapsedMs(&self.last_words_since) < last_words_ms) {
            if (!try self.awaitOutput(pause_ms)) return 0;
            return try self.readNow(buffer) orelse continue;
        }
        log.debug("output still coming {d} ms after the end; reporting the end", .{last_words_ms});
        return 0;
    }

    /// Waits up to `ms` for output.
    ///
    /// - `self`: the terminal.
    /// - `ms`: the longest to wait; -1 waits for as long as it takes.
    /// - Returns: true once there is some to read (or the slave side is
    ///   closed, which a read reports); `error.TtyUnavailable` when the poll
    ///   fails.
    fn awaitOutput(self: *const Self, ms: i32) !bool {
        var fds = [_]std.posix.pollfd{.{ .fd = self.master, .events = std.posix.POLL.IN, .revents = 0 }};
        const ready = std.posix.poll(&fds, ms) catch |err| {
            log.warn("pty poll failed [{t}]", .{err});
            return error.TtyUnavailable;
        };
        return ready != 0;
    }

    /// Waits up to `write_timeout_ms` for room in the terminal's input queue.
    ///
    /// - `self`: the terminal.
    /// - Returns: true once there is some (or the slave side is closed,
    ///   which the write then reports); `error.TtyUnavailable` when the poll
    ///   fails.
    fn awaitRoom(self: *const Self) !bool {
        var fds = [_]std.posix.pollfd{.{ .fd = self.master, .events = std.posix.POLL.OUT, .revents = 0 }};
        const ready = std.posix.poll(&fds, write_timeout_ms) catch |err| {
            log.warn("pty poll failed [{t}]", .{err});
            return error.TtyUnavailable;
        };
        return ready != 0;
    }

    /// Reads once what the terminal holds.
    ///
    /// - `self`: the terminal.
    /// - `buffer`: where the bytes go.
    /// - Returns: the bytes read; null when interrupted (read again); 0 for the
    ///   end; `error.TtyUnavailable` for any other failure.
    fn readNow(self: *const Self, buffer: []u8) !?usize {
        const rc = std.posix.system.read(self.master, buffer.ptr, buffer.len);
        switch (std.posix.errno(rc)) {
            .SUCCESS => return @intCast(rc),
            .INTR, .AGAIN => return null,
            // Linux reports the slave's last close as EIO.
            .IO => return 0,
            else => |err| {
                log.warn("pty read failed [{t}]", .{err});
                return error.TtyUnavailable;
            },
        }
    }

    /// Waits up to `ms` for output, and reads and drops what arrives: an
    /// exiting program closing the terminal waits for its unread output to
    /// drain (macOS), so whoever waits for it must keep reading.
    ///
    /// - `self`: the terminal.
    /// - `ms`: how long to wait.
    fn discardOutput(self: *const Self, ms: i32) void {
        var fds = [_]std.posix.pollfd{.{ .fd = self.master, .events = std.posix.POLL.IN, .revents = 0 }};
        const ready = std.posix.poll(&fds, ms) catch |err| {
            log.debug("poll failed [{t}]", .{err});
            return;
        };
        if (ready == 0) return;
        var buffer: [4096]u8 = undefined;
        const rc = std.posix.system.read(self.master, &buffer, buffer.len);
        if (std.posix.errno(rc) == .SUCCESS and rc > 0) {
            log.debug("dropped {d} byte(s) of output nobody read", .{rc});
            return;
        }
        // The slave side is closed (Linux reports EIO): nothing to drain, so
        // the wait is a plain one, not a spin.
        self.pause(ms);
    }

    /// Waits until the program is reaped.
    fn awaitReap(self: *Self) void {
        while (!self.reap()) self.pause(reap_poll_ms);
    }

    /// Signals the program's session (its process group, which it leads),
    /// then the program itself in case it left that group; nothing once it
    /// is reaped, since its id may belong to another process by then.
    ///
    /// - `self`: the terminal.
    /// - `sig`: the signal.
    fn send(self: *Self, sig: std.posix.SIG) void {
        self.acquire();
        defer self.lock.unlock();
        if (self.status != null) {
            log.debug("{t} not sent: the program is reaped", .{sig});
            return;
        }
        std.posix.kill(-self.pid, sig) catch |err| log.debug("session already gone [{t}]", .{err});
        std.posix.kill(self.pid, sig) catch |err| log.debug("program already gone [{t}]", .{err});
    }

    /// Takes `lock`, spinning: it is held for a system call or two.
    fn acquire(self: *Self) void {
        while (!self.lock.tryLock()) std.atomic.spinLoopHint();
    }

    /// Sleeps for `ms`.
    ///
    /// - `self`: the terminal.
    /// - `ms`: how long to sleep.
    fn pause(self: *const Self, ms: i32) void {
        self.io.sleep(.fromMilliseconds(ms), .awake) catch |err| {
            log.debug("pause cut short [{t}]", .{err});
        };
    }

    /// Milliseconds since `since`, which the first call sets to now.
    ///
    /// - `self`: the terminal.
    /// - `since`: the start; null until the first call.
    /// - Returns: the milliseconds elapsed.
    fn elapsedMs(self: *const Self, since: *?std.Io.Timestamp) i64 {
        const now = std.Io.Clock.awake.now(self.io);
        const start = since.* orelse now;
        since.* = start;
        return start.durationTo(now).toMilliseconds();
    }

    /// Sets the terminal's window size.
    ///
    /// - `master`: the master side.
    /// - `cols`, `rows`: the size.
    fn setSize(master: std.posix.fd_t, cols: u16, rows: u16) void {
        var size: std.posix.winsize = .{ .row = rows, .col = cols, .xpixel = 0, .ypixel = 0 };
        const rc = Self.ioctl(master, if (builtin.os.tag == .linux) std.os.linux.T.IOCSWINSZ else Darwin.set_window_size, @intFromPtr(&size));
        if (rc != 0) log.debug("could not set the terminal size", .{});
    }

    /// Issues an `ioctl` with a pointer or integer argument.
    ///
    /// - `fd`: the descriptor.
    /// - `request`: the request.
    /// - `arg`: the argument: an integer, or a pointer as one.
    /// - Returns: 0 on success, nonzero on failure.
    fn ioctl(fd: std.posix.fd_t, request: u32, arg: usize) usize {
        if (builtin.os.tag == .linux) {
            return if (std.os.linux.errno(std.os.linux.ioctl(fd, request, arg)) == .SUCCESS) 0 else 1;
        }
        return if (Darwin.ioctl(fd, request, arg) == 0) 0 else 1;
    }

    /// Clears close-on-exec on a descriptor, in the child. Only system calls.
    ///
    /// - `fd`: the descriptor.
    fn keepOnExec(fd: std.posix.fd_t) void {
        if (builtin.os.tag == .linux) {
            _ = std.os.linux.fcntl(fd, std.os.linux.F.SETFD, 0);
        } else {
            _ = std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, 0));
        }
    }

    /// The child's side of the fork: make the slave its controlling terminal
    /// and its stdio, then become the shell. Only system calls from here on.
    ///
    /// - `master`: the master side, closed in the child.
    /// - `slave`: the slave side, which becomes the controlling terminal.
    /// - `handshake`: tells the parent whether the exec happened.
    /// - `argv`: the program and its arguments.
    /// - `envp`: the program's environment.
    /// - `cwd`: the directory to run in, or null for the parent's.
    fn becomeShell(master: std.posix.fd_t, slave: std.posix.fd_t, handshake: *ExecHandshake, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8, cwd: ?[*:0]const u8) noreturn {
        // The parent's signal actions, back to the defaults, as
        // `POSIX_SPAWN_SETSIGDEF` does: what it catches would run its own
        // handler here until the exec (`RawTerminal`'s, putting the operator's
        // terminal back), and what it ignores the shell would ignore too
        // (SIGHUP under `nohup`, SIGINT for a job started with `&`).
        const default: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.DFL }, .mask = std.posix.sigemptyset(), .flags = 0 };
        var number: u32 = 1;
        while (number < std.posix.NSIG) : (number += 1) {
            const sig: std.posix.SIG = @fromBackingInt(@intCast(number));
            if (sig == .KILL or sig == .STOP) continue;
            // A number with no signal behind it is refused; nothing to undo.
            _ = std.posix.system.sigaction(sig, &default, null);
        }

        handshake.childBegin();
        _ = std.posix.system.close(master);
        _ = std.posix.system.setsid();
        _ = Self.ioctl(slave, if (builtin.os.tag == .linux) std.os.linux.T.IOCSCTTY else Darwin.make_controlling_terminal, 0);
        handshake.childLeaveStdio();
        var stdio: std.posix.fd_t = 0;
        while (stdio <= 2) : (stdio += 1) {
            _ = std.posix.system.dup2(slave, stdio);
            // `dup2` onto itself (a slave given 0, 1 or 2, when the host
            // started with them closed) leaves it close-on-exec, and the
            // `exec` would close it.
            Self.keepOnExec(stdio);
        }
        if (slave > 2) _ = std.posix.system.close(slave);
        if (cwd) |path| _ = std.posix.system.chdir(path);

        // The parent's threads may block signals; the shell starts with none
        // blocked.
        const empty = std.posix.sigemptyset();
        std.posix.sigprocmask(std.posix.SIG.SETMASK, &empty, null);

        _ = std.posix.system.execve(argv[0].?, argv, envp);
        handshake.childFailed();
        if (builtin.os.tag == .linux) std.os.linux.exit_group(127);
        std.c._exit(127);
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(PosixPty);
}

test "posix pty runs a program on a terminal" {
    const allocator = std.testing.allocator;

    var environ_map = std.process.Environ.Map.init(allocator);
    defer environ_map.deinit();
    try environ_map.put("TERM", "dumb");
    try environ_map.put("PATH", "/bin:/usr/bin");

    var pty = try mod.PosixPty.init(allocator, std.testing.io, &.{ "/bin/sh", "-c", "test -t 0 && echo tty-ok; stty size; exit 3" }, &environ_map, null, 132, 43);
    defer pty.deinit();

    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(allocator);
    var buffer: [256]u8 = undefined;
    while (true) {
        const count = try pty.read(&buffer);
        if (count == 0) break;
        try output.appendSlice(allocator, buffer[0..count]);
    }

    try std.testing.expect(std.mem.find(u8, output.items, "tty-ok") != null);
    // The size set on the master is the one the shell sees.
    try std.testing.expect(std.mem.find(u8, output.items, "43 132") != null);
    try std.testing.expectEqual(@as(?i32, 3), pty.wait());
    // Reaped: its id may be another process's now, so nothing is signalled.
    try std.testing.expect(pty.exited());
    pty.signal(.TERM);
}

test "posix pty reports a program that cannot start" {
    const allocator = std.testing.allocator;

    var environ_map = std.process.Environ.Map.init(allocator);
    defer environ_map.deinit();
    try std.testing.expectError(error.TtyUnavailable, mod.PosixPty.init(allocator, std.testing.io, &.{"/nonexistent/shell"}, &environ_map, null, 80, 24));
    try std.testing.expectError(error.TtyUnavailable, mod.PosixPty.init(allocator, std.testing.io, &.{}, &environ_map, null, 80, 24));
}

test "posix pty gives up writing to a program that reads nothing" {
    const allocator = std.testing.allocator;

    var environ_map = std.process.Environ.Map.init(allocator);
    defer environ_map.deinit();

    // Raw, so the line discipline keeps every byte until the queue is full.
    var pty = try mod.PosixPty.init(allocator, std.testing.io, &.{ "/bin/sh", "-c", "stty raw -echo; sleep 30" }, &environ_map, null, 80, 24);
    defer pty.deinit();
    var buffer: [64]u8 = undefined;
    // Until `stty` has run: it writes nothing, so the first read times out.
    _ = pty.awaitOutput(500) catch false;
    const paste: [256 * 1024]u8 = @splat('x');
    try std.testing.expectError(error.Timeout, pty.write(&paste));
    pty.hangup();
    while (try pty.read(&buffer) > 0) {}
}

test "posix pty hangs up a shell that would run forever" {
    const allocator = std.testing.allocator;

    var environ_map = std.process.Environ.Map.init(allocator);
    defer environ_map.deinit();

    var pty = try mod.PosixPty.init(allocator, std.testing.io, &.{ "/bin/sh", "-c", "while :; do sleep 1; done" }, &environ_map, null, 80, 24);
    defer pty.deinit();
    pty.resize(120, 40);

    pty.hangup();
    var buffer: [64]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), try pty.read(&buffer));
    // Ended by SIGHUP: no exit status.
    try std.testing.expectEqual(@as(?i32, null), pty.wait());
}

test "posix pty reports the signal that ended a program" {
    const allocator = std.testing.allocator;

    var environ_map = std.process.Environ.Map.init(allocator);
    defer environ_map.deinit();

    var pty = try mod.PosixPty.init(allocator, std.testing.io, &.{ "/bin/sh", "-c", "kill -TERM $$" }, &environ_map, null, 80, 24);
    defer pty.deinit();
    var buffer: [64]u8 = undefined;
    while (try pty.read(&buffer) != 0) {}
    try std.testing.expectEqual(std.process.Child.Term{ .signal = .TERM }, pty.waitTerm());
}

test "posix pty starts a program with the signals this process ignores at their defaults" {
    const allocator = std.testing.allocator;

    // Ignored here, as `nohup` ignores SIGHUP; the program must not inherit it.
    const ignore: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 };
    var previous: std.posix.Sigaction = undefined;
    std.posix.sigaction(.USR1, &ignore, &previous);
    defer std.posix.sigaction(.USR1, &previous, null);

    var environ_map = std.process.Environ.Map.init(allocator);
    defer environ_map.deinit();

    var pty = try mod.PosixPty.init(allocator, std.testing.io, &.{ "/bin/sh", "-c", "kill -USR1 $$; echo ignored" }, &environ_map, null, 80, 24);
    defer pty.deinit();
    var buffer: [64]u8 = undefined;
    while (try pty.read(&buffer) != 0) {}
    try std.testing.expectEqual(std.process.Child.Term{ .signal = .USR1 }, pty.waitTerm());
}

test "posix pty reaps a program nobody waited for, killing one that ignores the hangup" {
    const allocator = std.testing.allocator;

    var environ_map = std.process.Environ.Map.init(allocator);
    defer environ_map.deinit();

    var pty = try mod.PosixPty.init(allocator, std.testing.io, &.{ "/bin/sh", "-c", "trap '' HUP; echo ready; while :; do sleep 1; done" }, &environ_map, null, 80, 24);
    // Only once the trap is set: a hangup before it would end the shell at once.
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(allocator);
    var buffer: [64]u8 = undefined;
    while (std.mem.find(u8, output.items, "ready") == null) {
        const count = try pty.read(&buffer);
        if (count == 0) return error.TestUnexpectedResult;
        try output.appendSlice(allocator, buffer[0..count]);
    }

    const pid = pty.pid;
    pty.deinit();
    // No zombie: there is no child of that id left to wait for.
    var status: if (builtin.os.tag == .linux) i32 else c_int = 0;
    try std.testing.expectEqual(std.posix.E.CHILD, std.posix.errno(std.posix.system.waitpid(pid, &status, std.posix.W.NOHANG)));
}

test "posix pty reads a hung-up shell's last words, then reaps it" {
    const allocator = std.testing.allocator;

    var environ_map = std.process.Environ.Map.init(allocator);
    defer environ_map.deinit();

    // As zsh does on a hangup: a last line, without its line feed. The trap
    // runs once the `sleep` it waits on is gone, after `read` saw the hangup.
    var pty = try mod.PosixPty.init(allocator, std.testing.io, &.{ "/bin/sh", "-c", "trap 'printf \"Saving session...\"; exit 0' HUP; echo ready; while :; do sleep 0.1; done" }, &environ_map, null, 80, 24);
    defer pty.deinit();
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(allocator);
    var buffer: [64]u8 = undefined;
    while (std.mem.find(u8, output.items, "ready") == null) {
        const count = try pty.read(&buffer);
        if (count == 0) return error.TestUnexpectedResult;
        try output.appendSlice(allocator, buffer[0..count]);
    }

    pty.hangup();
    while (true) {
        const count = try pty.read(&buffer);
        if (count == 0) break;
        try output.appendSlice(allocator, buffer[0..count]);
    }
    try std.testing.expect(std.mem.endsWith(u8, output.items, "Saving session..."));
    // It exits by its own hand, not the linger kill.
    try std.testing.expectEqual(@as(?i32, 0), pty.wait());
}

test "posix pty reports the end soon after the program exits, though a job it left keeps writing" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var environ_map = std.process.Environ.Map.init(allocator);
    defer environ_map.deinit();

    // The job ignores the hangup the exit sends it and writes until the
    // terminal is closed, which `deinit` does.
    var pty = try mod.PosixPty.init(allocator, io, &.{ "/bin/sh", "-c", "trap '' HUP; (while echo flood; do :; done) & sleep 0.2; exit 0" }, &environ_map, null, 80, 24);
    defer pty.deinit();
    const start = std.Io.Clock.awake.now(io);
    var buffer: [4096]u8 = undefined;
    while (try pty.read(&buffer) != 0) {}
    const waited = start.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds();
    try std.testing.expect(waited < mod.PosixPty.last_words_ms + 2000);
    try std.testing.expectEqual(@as(?i32, 0), pty.wait());
}

test "posix pty gives a hung-up program that writes as it goes its whole grace period" {
    const allocator = std.testing.allocator;

    var environ_map = std.process.Environ.Map.init(allocator);
    defer environ_map.deinit();

    // Far more on the way out than `read` returns after a hangup, so
    // `waitTerm` drops the rest, chunk by chunk, well inside `linger_ms`.
    var pty = try mod.PosixPty.init(allocator, std.testing.io, &.{ "/bin/sh", "-c", "trap 'i=0; while [ $i -lt 100000 ]; do echo bye; i=$((i+1)); done; exit 0' HUP; echo ready; while :; do sleep 0.1; done" }, &environ_map, null, 80, 24);
    defer pty.deinit();
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(allocator);
    var buffer: [64]u8 = undefined;
    while (std.mem.find(u8, output.items, "ready") == null) {
        const count = try pty.read(&buffer);
        if (count == 0) return error.TestUnexpectedResult;
        try output.appendSlice(allocator, buffer[0..count]);
    }

    pty.hangup();
    while (try pty.read(&buffer) != 0) {}
    // It exits by its own hand, not the linger kill.
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, pty.waitTerm());
}
