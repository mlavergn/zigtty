const std = @import("std");
const log = std.log.scoped(.zigtty_pty_windows);
const mod = @import("module.zig");

/// A pseudo console (`HPCON`).
const PseudoConsole = *anyopaque;

/// A thread-pool wait's callback (`WAITORTIMERCALLBACK`).
const WaitCallback = *const fn (context: ?*anyopaque, timed_out: std.os.windows.BOOLEAN) callconv(.winapi) void;

/// `STARTUPINFOEXW`: `STARTUPINFOW` with a process-thread attribute list.
const StartupInfoEx = extern struct {
    const Self = @This();

    startup_info: std.os.windows.STARTUPINFOW,
    attribute_list: ?*anyopaque,
};

/// `JOBOBJECT_BASIC_ACCOUNTING_INFORMATION`.
const JobAccounting = extern struct {
    const Self = @This();

    total_user_time: i64,
    total_kernel_time: i64,
    this_period_total_user_time: i64,
    this_period_total_kernel_time: i64,
    total_page_fault_count: u32,
    total_processes: u32,
    active_processes: u32,
    total_terminated_processes: u32,
};

/// The kernel32 calls ConPTY needs, which `std.os.windows` does not declare.
const Kernel32 = struct {
    const Self = @This();

    /// `PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE`, `ProcThreadAttributeValue(22, FALSE, TRUE, FALSE)`.
    const proc_thread_attribute_pseudoconsole: usize = 0x00020016;
    /// `WAIT_OBJECT_0`: `WaitForSingleObject`'s answer when the object is signalled.
    const wait_object_0: u32 = 0;
    /// `WAIT_TIMEOUT`: `WaitForSingleObject`'s answer when the wait timed out.
    const wait_timeout: u32 = 0x102;
    /// `INFINITE`: wait forever.
    const infinite: u32 = 0xffffffff;
    /// `WT_EXECUTEONLYONCE`: `RegisterWaitForSingleObject` calls back once, then stops waiting.
    const wt_execute_only_once: u32 = 0x00000008;
    /// `JobObjectBasicAccountingInformation`.
    const job_basic_accounting: u32 = 1;

    extern "kernel32" fn CreatePipe(read: *std.os.windows.HANDLE, write: *std.os.windows.HANDLE, attributes: ?*std.os.windows.SECURITY_ATTRIBUTES, size: u32) callconv(.winapi) std.os.windows.BOOL;
    extern "kernel32" fn CreatePseudoConsole(size: std.os.windows.COORD, input: std.os.windows.HANDLE, output: std.os.windows.HANDLE, flags: u32, console: *PseudoConsole) callconv(.winapi) i32;
    extern "kernel32" fn ResizePseudoConsole(console: PseudoConsole, size: std.os.windows.COORD) callconv(.winapi) i32;
    extern "kernel32" fn ClosePseudoConsole(console: PseudoConsole) callconv(.winapi) void;
    extern "kernel32" fn InitializeProcThreadAttributeList(list: ?*anyopaque, count: u32, flags: u32, size: *usize) callconv(.winapi) std.os.windows.BOOL;
    extern "kernel32" fn UpdateProcThreadAttribute(list: *anyopaque, flags: u32, attribute: usize, value: ?*const anyopaque, size: usize, previous: ?*anyopaque, return_size: ?*usize) callconv(.winapi) std.os.windows.BOOL;
    extern "kernel32" fn DeleteProcThreadAttributeList(list: *anyopaque) callconv(.winapi) void;
    extern "kernel32" fn ReadFile(file: std.os.windows.HANDLE, buffer: [*]u8, size: u32, read: ?*u32, overlapped: ?*anyopaque) callconv(.winapi) std.os.windows.BOOL;
    extern "kernel32" fn WriteFile(file: std.os.windows.HANDLE, buffer: [*]const u8, size: u32, written: ?*u32, overlapped: ?*anyopaque) callconv(.winapi) std.os.windows.BOOL;
    extern "kernel32" fn WaitForSingleObject(handle: std.os.windows.HANDLE, milliseconds: u32) callconv(.winapi) u32;
    extern "kernel32" fn GetExitCodeProcess(process: std.os.windows.HANDLE, code: *u32) callconv(.winapi) std.os.windows.BOOL;
    extern "kernel32" fn TerminateProcess(process: std.os.windows.HANDLE, code: u32) callconv(.winapi) std.os.windows.BOOL;
    extern "kernel32" fn ResumeThread(thread: std.os.windows.HANDLE) callconv(.winapi) u32;
    extern "kernel32" fn CreateJobObjectW(attributes: ?*std.os.windows.SECURITY_ATTRIBUTES, name: ?[*:0]const u16) callconv(.winapi) ?std.os.windows.HANDLE;
    extern "kernel32" fn AssignProcessToJobObject(job: std.os.windows.HANDLE, process: std.os.windows.HANDLE) callconv(.winapi) std.os.windows.BOOL;
    extern "kernel32" fn TerminateJobObject(job: std.os.windows.HANDLE, code: u32) callconv(.winapi) std.os.windows.BOOL;
    extern "kernel32" fn QueryInformationJobObject(job: ?std.os.windows.HANDLE, class: u32, info: *anyopaque, size: u32, returned: ?*u32) callconv(.winapi) std.os.windows.BOOL;
    extern "kernel32" fn RegisterWaitForSingleObject(wait: *?std.os.windows.HANDLE, object: std.os.windows.HANDLE, callback: WaitCallback, context: ?*anyopaque, milliseconds: u32, flags: u32) callconv(.winapi) std.os.windows.BOOL;
    extern "kernel32" fn UnregisterWaitEx(wait: std.os.windows.HANDLE, completion: ?std.os.windows.HANDLE) callconv(.winapi) std.os.windows.BOOL;
};

/// A shell on a Windows pseudo console (ConPTY, Windows 10 1809 and later).
///
/// Two pipes join the console to this process: what the operator types goes
/// into one, and what the shell draws, as VT sequences, comes out of the
/// other. The shell is started with the console as its only console, so it
/// behaves as it would in Windows Terminal.
///
/// The console keeps its output pipe open after the shell exits, so a reader
/// would wait forever. `watch` closes the console when the shell exits, from
/// a thread-pool wait: closing can block until the output is drained, so it
/// must not run on the thread that reads it.
///
/// The shell runs in a job of its own, so `kill` ends whatever it started
/// too, as a signal to a POSIX session does. Closing the job's handle does
/// not: what the shell started on purpose outlives a hangup.
pub const WindowsPty = struct {
    const Self = @This();

    /// How long a shell may linger after `hangup` before it is terminated.
    const linger_ms = 5000;

    /// How long each wait for the shell lasts before `hangup` is checked.
    const wait_slice_ms = 250;

    console: PseudoConsole,
    /// Where the operator's input goes.
    input: std.os.windows.HANDLE,
    /// Where the shell's output comes from.
    output: std.os.windows.HANDLE,
    process: std.os.windows.HANDLE,
    thread: std.os.windows.HANDLE,
    /// The job the shell and everything it starts belong to; null when the
    /// system refused one, and `kill` then ends the shell alone.
    job: ?std.os.windows.HANDLE,
    /// Set by `hangup`, which closes the console once.
    closing: std.atomic.Value(bool) = .init(false),
    /// Held while `resize` uses the console and while `closing` is set, so
    /// the console is never closed (and freed) under a resize: the exit
    /// watch closes it from a thread-pool thread. Held for one call at most.
    lock: std.atomic.Mutex = .unlocked,
    /// The thread-pool wait `watch` registered.
    exit_wait: ?std.os.windows.HANDLE = null,

    /// Starts `argv` on a new pseudo console.
    ///
    /// - `allocator`: allocator for the call's scratch.
    /// - `io`: unused: the console's own waits keep time here. Taken so
    ///   both backends start alike (`PosixPty` keeps it).
    /// - `argv`: the program, by path, and its arguments.
    /// - `environ_map`: the program's whole environment.
    /// - `cwd`: the directory it starts in, or null for this process's.
    /// - `cols`, `rows`: the console's size.
    /// - Returns: the running shell; `error.TtyUnavailable` for an empty
    ///   `argv`, or when the console or the process could not be created;
    ///   propagates allocation failure.
    pub fn init(allocator: std.mem.Allocator, io: std.Io, argv: []const []const u8, environ_map: *const std.process.Environ.Map, cwd: ?[]const u8, cols: u16, rows: u16) !Self {
        _ = io;
        if (argv.len == 0) return error.TtyUnavailable;
        log.debug("{s}:{d} :: {s} {s}", .{ @src().file, @src().line, @src().fn_name, argv[0] });

        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const scratch = arena.allocator();

        var input_read: std.os.windows.HANDLE = undefined;
        var input_write: std.os.windows.HANDLE = undefined;
        if (!Kernel32.CreatePipe(&input_read, &input_write, null, 0).toBool()) return error.TtyUnavailable;
        errdefer std.os.windows.CloseHandle(input_write);
        defer std.os.windows.CloseHandle(input_read);

        var output_read: std.os.windows.HANDLE = undefined;
        var output_write: std.os.windows.HANDLE = undefined;
        if (!Kernel32.CreatePipe(&output_read, &output_write, null, 0).toBool()) return error.TtyUnavailable;
        errdefer std.os.windows.CloseHandle(output_read);
        // The console holds its own copies of its pipe ends.
        defer std.os.windows.CloseHandle(output_write);

        var console: PseudoConsole = undefined;
        if (Kernel32.CreatePseudoConsole(Self.coord(cols, rows), input_read, output_write, 0, &console) < 0) {
            log.warn("could not create a pseudo console", .{});
            return error.TtyUnavailable;
        }
        errdefer Kernel32.ClosePseudoConsole(console);

        var list_size: usize = 0;
        _ = Kernel32.InitializeProcThreadAttributeList(null, 1, 0, &list_size);
        const list_bytes = try scratch.alignedAlloc(u8, .of(usize), list_size);
        const list: *anyopaque = @ptrCast(list_bytes.ptr);
        if (!Kernel32.InitializeProcThreadAttributeList(list, 1, 0, &list_size).toBool()) return error.TtyUnavailable;
        defer Kernel32.DeleteProcThreadAttributeList(list);
        if (!Kernel32.UpdateProcThreadAttribute(list, 0, Kernel32.proc_thread_attribute_pseudoconsole, console, @sizeOf(PseudoConsole), null, null).toBool()) {
            return error.TtyUnavailable;
        }

        var startup: StartupInfoEx = .{
            .startup_info = std.mem.zeroes(std.os.windows.STARTUPINFOW),
            .attribute_list = list,
        };
        startup.startup_info.cb = @sizeOf(StartupInfoEx);
        // Null standard handles: without this a child of a redirected process
        // writes to those handles instead of the console.
        startup.startup_info.dwFlags = std.os.windows.STARTF_USESTDHANDLES;

        const command_line = try std.unicode.wtf8ToWtf16LeAllocZ(scratch, try Self.commandLine(scratch, argv));
        const directory: ?[:0]u16 = if (cwd) |path| try std.unicode.wtf8ToWtf16LeAllocZ(scratch, path) else null;
        const environment = environ_map.createWindowsBlock(scratch, .{}) catch |err| {
            log.warn("could not build the environment [{t}]", .{err});
            return error.TtyUnavailable;
        };

        // Suspended until it is in its job, so nothing it starts escapes it.
        var process: std.os.windows.PROCESS.INFORMATION = undefined;
        if (!std.os.windows.kernel32.CreateProcessW(
            null,
            command_line.ptr,
            null,
            null,
            .FALSE,
            .{ .extended_startupinfo_present = true, .create_unicode_environment = true, .create_suspended = true },
            @ptrCast(@constCast(environment.slice.ptr)),
            if (directory) |path| path.ptr else null,
            &startup.startup_info,
            &process,
        ).toBool()) {
            log.warn("could not start {s}", .{argv[0]});
            return error.TtyUnavailable;
        }
        const job = Self.joinJob(process.hProcess);
        if (Kernel32.ResumeThread(process.hThread) == std.math.maxInt(u32)) {
            log.warn("could not resume {s}", .{argv[0]});
            _ = Kernel32.TerminateProcess(process.hProcess, 1);
            if (job) |handle| std.os.windows.CloseHandle(handle);
            std.os.windows.CloseHandle(process.hThread);
            std.os.windows.CloseHandle(process.hProcess);
            return error.TtyUnavailable;
        }

        const self = Self{
            .console = console,
            .input = input_write,
            .output = output_read,
            .process = process.hProcess,
            .thread = process.hThread,
            .job = job,
        };
        return self;
    }

    /// Closes the console and the handles, ending the shell if it still runs.
    ///
    /// - `self`: the terminal; nothing may be reading it.
    /// - Returns: nothing.
    pub fn deinit(self: *Self) void {
        // The output first: before Windows 11 24H2, closing the console waits
        // for output nobody is left to read, and so would a `watch` callback
        // closing it now, which the unregistering below waits for.
        std.os.windows.CloseHandle(self.output);
        // Waits for a callback in progress, so it never runs on freed memory.
        if (self.exit_wait) |registered| _ = Kernel32.UnregisterWaitEx(registered, std.os.windows.INVALID_HANDLE_VALUE);
        self.closeConsole();
        std.os.windows.CloseHandle(self.input);
        std.os.windows.CloseHandle(self.thread);
        std.os.windows.CloseHandle(self.process);
        if (self.job) |job| std.os.windows.CloseHandle(job);
    }

    /// Reads what the shell drew.
    ///
    /// - `self`: the terminal.
    /// - `buffer`: where to put it.
    /// - Returns: the bytes read; 0 once the console has closed (its end of
    ///   the pipe gone); `error.TtyUnavailable` for any other failure.
    pub fn read(self: *Self, buffer: []u8) !usize {
        var count: u32 = 0;
        const size: u32 = @intCast(@min(buffer.len, std.math.maxInt(u32)));
        if (Kernel32.ReadFile(self.output, buffer.ptr, size, &count, null).toBool()) return count;
        switch (std.os.windows.GetLastError()) {
            .BROKEN_PIPE, .HANDLE_EOF => return 0,
            else => |err| {
                log.warn("console read failed [{t}]", .{err});
                return error.TtyUnavailable;
            },
        }
    }

    /// Writes what the operator typed.
    ///
    /// - `self`: the terminal.
    /// - `bytes`: the input.
    /// - Returns: nothing; `error.TtyUnavailable` once the console is gone.
    pub fn write(self: *const Self, bytes: []const u8) !void {
        var done: usize = 0;
        while (done < bytes.len) {
            var count: u32 = 0;
            const size: u32 = @intCast(@min(bytes.len - done, std.math.maxInt(u32)));
            if (!Kernel32.WriteFile(self.input, bytes[done..].ptr, size, &count, null).toBool()) return error.TtyUnavailable;
            done += count;
        }
    }

    /// Changes the console's size.
    ///
    /// - `self`: the terminal.
    /// - `cols`, `rows`: the new size.
    /// - Returns: nothing.
    pub fn resize(self: *Self, cols: u16, rows: u16) void {
        self.acquire();
        defer self.lock.unlock();
        if (self.closing.load(.acquire)) return;
        if (Kernel32.ResizePseudoConsole(self.console, Self.coord(cols, rows)) < 0) log.debug("could not resize the console", .{});
    }

    /// Closes the console when the shell exits, so `read` then reaches the
    /// end.
    ///
    /// - `self`: the terminal, at the address it keeps until `deinit`.
    /// - Returns: nothing; when the wait cannot be registered, `read` ends only
    ///   on `hangup`.
    pub fn watch(self: *Self) void {
        if (!Kernel32.RegisterWaitForSingleObject(&self.exit_wait, self.process, Self.onExit, self, Kernel32.infinite, Kernel32.wt_execute_only_once).toBool()) {
            log.warn("could not watch the shell; its terminal closes on hangup only", .{});
            self.exit_wait = null;
        }
    }

    /// Hangs up: closes the console, which ends the shell and, once its
    /// output is drained, `read`.
    ///
    /// - `self`: the terminal.
    /// - Returns: nothing.
    pub fn hangup(self: *Self) void {
        log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });

        self.closeConsole();
    }

    /// Ends the shell without closing the console, for the thread that reads
    /// its output: `watch`'s callback closes the console once the shell has
    /// exited, and `read` then reaches the end.
    ///
    /// - `self`: the terminal.
    /// - Returns: nothing.
    pub fn terminate(self: *Self) void {
        log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });

        if (!Kernel32.TerminateProcess(self.process, 1).toBool()) log.debug("shell already gone", .{});
    }

    /// Ends the shell and everything it started, at once: its job, or the
    /// shell alone without one. The console stays open; `watch`'s callback
    /// closes it once the shell has exited.
    ///
    /// - `self`: the terminal.
    /// - Returns: nothing.
    pub fn kill(self: *Self) void {
        log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });

        if (self.job) |job| {
            if (Kernel32.TerminateJobObject(job, 1).toBool()) return;
            log.debug("could not end the shell's job", .{});
        }
        if (!Kernel32.TerminateProcess(self.process, 1).toBool()) log.debug("shell already gone", .{});
    }

    /// Reports whether the shell has exited, without waiting.
    ///
    /// - `self`: the terminal.
    /// - Returns: true once it has exited.
    pub fn exited(self: *const Self) bool {
        return Kernel32.WaitForSingleObject(self.process, 0) == Kernel32.wait_object_0;
    }

    /// Waits for the shell to exit, as `wait` does, and says how it ended.
    ///
    /// - `self`: the terminal.
    /// - Returns: its exit code; one past 255 (an `NTSTATUS` such as
    ///   `STATUS_CONTROL_C_EXIT`) is `.unknown`, carrying the whole code.
    pub fn waitTerm(self: *Self) std.process.Child.Term {
        const code: u32 = @bitCast(self.wait() orelse return .{ .unknown = 0 });
        return if (code <= std.math.maxInt(u8)) .{ .exited = @intCast(code) } else .{ .unknown = code };
    }

    /// Waits for the shell to exit, terminating it if it lingers after a
    /// hangup.
    ///
    /// - `self`: the terminal.
    /// - Returns: its exit status.
    pub fn wait(self: *Self) ?i32 {
        var lingered: u32 = 0;
        while (Kernel32.WaitForSingleObject(self.process, wait_slice_ms) == Kernel32.wait_timeout) {
            if (!self.closing.load(.acquire)) continue;
            lingered += wait_slice_ms;
            if (lingered >= linger_ms) _ = Kernel32.TerminateProcess(self.process, 1);
        }
        var code: u32 = 0;
        if (!Kernel32.GetExitCodeProcess(self.process, &code).toBool()) return null;
        return @bitCast(code);
    }

    /// Closes the console, once: `closing` is set under `lock`, so no resize
    /// is using the console when it goes.
    fn closeConsole(self: *Self) void {
        {
            self.acquire();
            defer self.lock.unlock();
            if (self.closing.load(.acquire)) return;
            self.closing.store(true, .release);
        }
        // Outside the lock: it can block until the output is drained.
        Kernel32.ClosePseudoConsole(self.console);
    }

    /// Takes `lock`, spinning: it is held for one call at most.
    fn acquire(self: *Self) void {
        while (!self.lock.tryLock()) std.atomic.spinLoopHint();
    }

    /// How many processes are alive in the shell's job: the shell and what
    /// it started.
    ///
    /// - Returns: the count; null without a job or when it cannot be read.
    fn jobProcesses(self: *const Self) ?u32 {
        const job = self.job orelse return null;
        var info: JobAccounting = undefined;
        if (!Kernel32.QueryInformationJobObject(job, Kernel32.job_basic_accounting, &info, @sizeOf(JobAccounting), null).toBool()) return null;
        return info.active_processes;
    }

    /// Puts a suspended process in a job of its own.
    ///
    /// - `process`: the suspended process.
    /// - Returns: the job; null when the system refused one (the process then
    ///   runs without).
    fn joinJob(process: std.os.windows.HANDLE) ?std.os.windows.HANDLE {
        const job = Kernel32.CreateJobObjectW(null, null) orelse {
            log.debug("could not create a job", .{});
            return null;
        };
        if (!Kernel32.AssignProcessToJobObject(job, process).toBool()) {
            log.debug("could not put the shell in a job", .{});
            std.os.windows.CloseHandle(job);
            return null;
        }
        return job;
    }

    /// The thread-pool callback `watch` registers: the shell exited.
    ///
    /// - `context`: the terminal.
    /// - `timed_out`: never set: the wait has no timeout.
    fn onExit(context: ?*anyopaque, timed_out: std.os.windows.BOOLEAN) callconv(.winapi) void {
        _ = timed_out;
        const self: *Self = @ptrCast(@alignCast(context.?));
        self.hangup();
    }

    /// Joins `argv` into a command line that `CommandLineToArgvW` and the C
    /// runtime split back into the same arguments: the rules
    /// `std.process.spawn` follows, whose builder std keeps private. Not for
    /// batch files, which `cmd.exe` splits by rules of its own.
    ///
    /// - `allocator`: owns the line.
    /// - `argv`: the program and its arguments.
    /// - Returns: the line; `error.TtyUnavailable` for a program path holding a
    ///   `"`, which no quoting carries; propagates allocation failure.
    fn commandLine(allocator: std.mem.Allocator, argv: []const []const u8) ![]u8 {
        var line: std.ArrayList(u8) = .empty;
        for (argv, 0..) |arg, index| {
            if (index > 0) try line.append(allocator, ' ');
            // Quoted when empty, or holding a space, a control character or a quote.
            const quote = for (arg) |byte| {
                if (byte <= ' ' or byte == '"') break true;
            } else arg.len == 0;

            if (index == 0) {
                // The program's path takes no escapes, so a quote in it would
                // spill into the arguments; Windows paths cannot hold one.
                if (std.mem.findScalar(u8, arg, '"') != null) {
                    log.warn("a program path cannot hold a quote: {s}", .{arg});
                    return error.TtyUnavailable;
                }
                if (quote) try line.append(allocator, '"');
                try line.appendSlice(allocator, arg);
                if (quote) try line.append(allocator, '"');
                continue;
            }
            if (!quote) {
                try line.appendSlice(allocator, arg);
                continue;
            }

            // Backslashes are literal except before a quote, where each is
            // doubled and the quote escaped; those before the closing quote
            // are doubled too.
            try line.append(allocator, '"');
            var backslashes: usize = 0;
            for (arg) |byte| {
                switch (byte) {
                    '\\' => backslashes += 1,
                    '"' => {
                        try line.appendNTimes(allocator, '\\', backslashes * 2 + 1);
                        try line.append(allocator, '"');
                        backslashes = 0;
                    },
                    else => {
                        try line.appendNTimes(allocator, '\\', backslashes);
                        try line.append(allocator, byte);
                        backslashes = 0;
                    },
                }
            }
            try line.appendNTimes(allocator, '\\', backslashes * 2);
            try line.append(allocator, '"');
        }
        return line.items;
    }

    /// A console size.
    ///
    /// - `cols`, `rows`: the size.
    /// - Returns: the size as a `COORD`.
    fn coord(cols: u16, rows: u16) std.os.windows.COORD {
        return .{ .X = @intCast(@min(cols, std.math.maxInt(i16))), .Y = @intCast(@min(rows, std.math.maxInt(i16))) };
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(WindowsPty);
}

test "windows pty quotes a command line" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    try std.testing.expectEqualStrings("\"C:\\Program Files\\PowerShell\\7\\pwsh.exe\" -NoLogo", try WindowsPty.commandLine(scratch, &.{ "C:\\Program Files\\PowerShell\\7\\pwsh.exe", "-NoLogo" }));
    // Quotes are escaped, and backslashes doubled only before a quote, including the closing one.
    try std.testing.expectEqualStrings(
        \\git commit -m "say \"hi\"" "C:\a b\\" C:\plain\ "" "x\\\"y"
    , try WindowsPty.commandLine(scratch, &.{ "git", "commit", "-m", "say \"hi\"", "C:\\a b\\", "C:\\plain\\", "", "x\\\"y" }));
    try std.testing.expectEqualStrings("zig \"bb\tbb\" \"cc\ncc\"", try WindowsPty.commandLine(scratch, &.{ "zig", "bb\tbb", "cc\ncc" }));
    try std.testing.expectError(error.TtyUnavailable, WindowsPty.commandLine(scratch, &.{"quo\"te"}));
    try std.testing.expectError(error.TtyUnavailable, WindowsPty.init(std.testing.allocator, std.testing.io, &.{}, undefined, null, 80, 24));
}

test "windows pty runs a program on a console" {
    const allocator = std.testing.allocator;

    var environ_map = try std.testing.environ.createMap(allocator);
    defer environ_map.deinit();
    try environ_map.put("ZIGTTY_PROBE", "from-the-map");

    var pty = try mod.WindowsPty.init(allocator, std.testing.io, &.{ "cmd.exe", "/d", "/c", "echo ok %ZIGTTY_PROBE% & exit 3" }, &environ_map, null, 80, 24);
    defer pty.deinit();
    pty.watch();

    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(allocator);
    var buffer: [256]u8 = undefined;
    // `watch` closes the console when the program exits, so reading ends.
    while (true) {
        const count = try pty.read(&buffer);
        if (count == 0) break;
        try output.appendSlice(allocator, buffer[0..count]);
    }
    // The environment is the map's, not this process's.
    try std.testing.expect(std.mem.find(u8, output.items, "ok from-the-map") != null);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 3 }, pty.waitTerm());
}

test "windows pty kills the program and everything it started" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var environ_map = try std.testing.environ.createMap(allocator);
    defer environ_map.deinit();

    // cmd, a second cmd it starts in the background, and a ping under each.
    var pty = try mod.WindowsPty.init(allocator, std.testing.io, &.{ "cmd.exe", "/d", "/c", "start /b cmd.exe /d /c ping -n 60 127.0.0.1 >nul & ping -n 60 127.0.0.1 >nul" }, &environ_map, null, 80, 24);
    defer pty.deinit();
    pty.watch();

    var started: u32 = 0;
    for (0..50) |_| {
        started = pty.jobProcesses() orelse return error.TestUnexpectedResult;
        if (started >= 4) break;
        try io.sleep(.fromMilliseconds(100), .awake);
    }
    try std.testing.expect(started >= 4);

    pty.kill();
    var left: u32 = started;
    for (0..50) |_| {
        left = pty.jobProcesses() orelse return error.TestUnexpectedResult;
        if (left == 0) break;
        try io.sleep(.fromMilliseconds(100), .awake);
    }
    try std.testing.expectEqual(@as(u32, 0), left);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, pty.waitTerm());
}
