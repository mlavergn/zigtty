const std = @import("std");
const log = std.log.scoped(.zigtty_terminal_attributes);
const mod = @import("module.zig");
const builtin = @import("builtin");

/// Reads and sets a POSIX terminal's attributes (`termios`).
///
/// Every call goes to the system directly rather than through std's
/// `tcgetattr`/`tcsetattr`. On Linux it is the kernel (`TCGETS`, `TCSETS*`)
/// rather than libc: with libc linked, Zig 0.17's `std.posix.tcgetattr`
/// hands libc the kernel's `termios`, and glibc fills in its own larger one
/// (32 control characters and both speeds), writing 16 bytes past the
/// caller's. The kernel's layout is the one std declares, so the ioctls fit
/// it exactly. On macOS it is libc, since std's `tcsetattr` takes `EINVAL`
/// (a driver refusing a rate) for unreachable. Windows has no `termios`, so
/// none of them applies there.
pub const TerminalAttributes = struct {
    const Self = @This();

    /// Reads `handle`'s attributes.
    ///
    /// - `handle`: the terminal.
    /// - Returns: the attributes; `error.NotATerminal` for anything else, and
    ///   always on Windows.
    pub fn get(handle: std.posix.fd_t) !std.posix.termios {
        if (builtin.os.tag == .windows) return error.NotATerminal;
        var termios: std.posix.termios = undefined;
        while (true) {
            const rc = if (builtin.os.tag == .linux) std.os.linux.tcgetattr(handle, &termios) else std.posix.system.tcgetattr(handle, &termios);
            switch (Self.errnoOf(rc)) {
                .SUCCESS => return termios,
                .INTR => continue,
                .NOTTY, .BADF => return error.NotATerminal,
                else => |err| return std.posix.unexpectedErrno(err),
            }
        }
    }

    /// Sets `handle`'s attributes.
    ///
    /// - `handle`: the terminal.
    /// - `action`: when they take effect.
    /// - `termios`: the attributes, as `get` returned them.
    /// - Returns: nothing; `error.NotATerminal` (always on Windows),
    ///   `error.SettingsRejected` when the driver refuses them (a rate it
    ///   cannot run at), `error.ProcessOrphaned`.
    pub fn set(handle: std.posix.fd_t, action: std.posix.TCSA, termios: std.posix.termios) !void {
        if (builtin.os.tag == .windows) return error.NotATerminal;
        while (true) {
            const rc = if (builtin.os.tag == .linux) std.os.linux.tcsetattr(handle, action, &termios) else std.posix.system.tcsetattr(handle, action, &termios);
            switch (Self.errnoOf(rc)) {
                .SUCCESS => return,
                .INTR => continue,
                .NOTTY, .BADF => return error.NotATerminal,
                .INVAL => return error.SettingsRejected,
                .IO => return error.ProcessOrphaned,
                else => |err| return std.posix.unexpectedErrno(err),
            }
        }
    }

    /// Sets `handle`'s attributes from a signal handler: one call, no
    /// retries, nothing reported.
    ///
    /// - `handle`: the terminal.
    /// - `action`: when they take effect.
    /// - `termios`: the attributes.
    pub fn setFromSignal(handle: std.posix.fd_t, action: std.posix.TCSA, termios: *const std.posix.termios) void {
        switch (builtin.os.tag) {
            .windows => {},
            .linux => _ = std.os.linux.tcsetattr(handle, action, termios),
            else => _ = std.posix.system.tcsetattr(handle, action, termios),
        }
    }

    /// The error a system call reported: Linux's from its result, libc's
    /// from `errno`.
    ///
    /// - `rc`: the call's result.
    /// - Returns: the error, or `.SUCCESS`.
    fn errnoOf(rc: anytype) std.posix.E {
        return if (builtin.os.tag == .linux) std.os.linux.errno(rc) else std.posix.errno(rc);
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test {
    log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(TerminalAttributes);
}

test "terminal attributes refuse what is not a terminal" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // A regular file: macOS answers a device that is not a tty with ENODEV.
    const file = try tmp.dir.createFile(std.testing.io, "plain", .{});
    defer file.close(std.testing.io);
    try std.testing.expectError(error.NotATerminal, mod.TerminalAttributes.get(file.handle));
}

test "terminal attributes report settings a terminal refuses" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // macOS's calls for a pseudo-terminal's slave side, which `std.c` does
    // not declare; Linux's master side is a terminal itself.
    const Darwin = struct {
        const Self = @This();

        extern "c" fn grantpt(fd: c_int) c_int;
        extern "c" fn unlockpt(fd: c_int) c_int;
        extern "c" fn ptsname_r(fd: c_int, buffer: [*]u8, length: usize) c_int;
    };
    const master = std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/ptmx", .{ .mode = .read_write }) catch return error.SkipZigTest;
    defer master.close(std.testing.io);
    var terminal = master;
    var path_buffer: [128]u8 = undefined;
    if (builtin.os.tag == .macos) {
        if (Darwin.grantpt(master.handle) != 0 or Darwin.unlockpt(master.handle) != 0) return error.SkipZigTest;
        if (Darwin.ptsname_r(master.handle, &path_buffer, path_buffer.len) != 0) return error.SkipZigTest;
        const path = std.mem.sliceTo(&path_buffer, 0);
        terminal = try std.Io.Dir.openFileAbsolute(std.testing.io, path, .{ .mode = .read_write });
    }
    defer if (builtin.os.tag == .macos) terminal.close(std.testing.io);

    const termios = try mod.TerminalAttributes.get(terminal.handle);
    try mod.TerminalAttributes.set(terminal.handle, .NOW, termios);
    // An action no system defines: libc refuses it with EINVAL, which std's
    // own `tcsetattr` takes for unreachable. On Linux it would be another
    // ioctl altogether.
    if (builtin.os.tag != .macos) return;
    try std.testing.expectError(error.SettingsRejected, mod.TerminalAttributes.set(terminal.handle, @fromBackingInt(@intCast(99)), termios));
}
