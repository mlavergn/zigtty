const std = @import("std");
const log = std.log.scoped(.zigtty_serial_port);
const mod = @import("module.zig");
const builtin = @import("builtin");

/// The calls and requests `std` does not declare for a serial port on macOS.
/// macOS builds always link libc, so these resolve there.
const Darwin = struct {
    const Self = @This();

    /// macOS's own signature: `std.c.ioctl` takes the request as a `c_int`,
    /// which sign-extends requests with the top bit set (`IOSSIOSPEED`).
    extern "c" fn ioctl(fd: c_int, request: c_ulong, ...) c_int;
    /// Neither `std.posix` nor `std.c` declares it in 0.17.
    extern "c" fn tcflush(fd: c_int, action: c_int) c_int;

    /// `IOSSIOSPEED`, `_IOW('T', 2, speed_t)` with an 8-byte `speed_t`, from
    /// `<IOKit/serial/ioss.h>`: sets any line rate.
    const set_speed: c_ulong = 0x80085402;
    /// `TCIOFLUSH`: discard both directions.
    const flush_both: c_int = 3;
    /// `CSTOPB`, from `<sys/termios.h>`: two stop bits. std 0.17 puts its
    /// `CSTOPB` at 0x40, which macOS leaves unused.
    const two_stop_bits: u64 = 0x400;
};

/// The rate bits of a Linux termios's `cflag`, which std leaves unnamed:
/// `TCSETS` takes the rate from them, not from `ispeed` and `ospeed`.
const Linux = struct {
    const Self = @This();

    /// `CBAUD` with `CBAUDEX`: the line rate.
    const rate_bits: std.os.linux.tcflag_t = 0o10017;
    /// `CIBAUD`: the input rate; 0 means the line rate.
    const input_rate_bits: std.os.linux.tcflag_t = 0o10017 << 16;
};

/// What ends a line typed at a device: what `SerialPort.writeTyped` sends
/// for Return.
pub const SerialLineEnding = enum {
    const Self = @This();

    /// A carriage return, as a terminal sends Return: a device's own console.
    cr,
    /// CR LF: devices that read commands by line (the UM980).
    crlf,
    /// A line feed alone.
    lf,

    /// The bytes it is on the wire.
    ///
    /// - `self`: the line ending.
    /// - Returns: the bytes; static.
    pub fn bytes(self: Self) []const u8 {
        return switch (self) {
            .cr => "\r",
            .crlf => "\r\n",
            .lf => "\n",
        };
    }
};

/// How a `SerialPort` opens its device.
pub const SerialOptions = struct {
    const Self = @This();

    /// Line rate; null leaves the device's own (a Bluetooth Serial Port
    /// Profile link has no rate to set).
    baud: ?u32 = null,
    /// How long `read` waits for data before `error.Timeout`; 0 waits for as
    /// long as it takes.
    read_timeout_ms: u32 = 0,
    /// How long a write waits for the device to take more before
    /// `error.Timeout` (a stalled link, or flow control holding it); 0 waits
    /// for as long as it takes.
    write_timeout_ms: u32 = 2000,
    /// What `writeTyped` sends for Return; the device decides, so its
    /// adopter says.
    line_ending: SerialLineEnding = .cr,
};

/// What one read that does not wait found.
const ReadNow = union(enum) {
    const Self = @This();

    /// Bytes arrived.
    count: usize,
    /// Nothing has arrived yet (`EAGAIN`, or a signal).
    nothing,
    /// A read of no bytes: the end on a pipe or file, but on a raw tty with
    /// `VMIN` 0 (macOS and Linux) merely nothing yet, so its meaning depends
    /// on the caller.
    empty,
    /// The device has gone (`EIO`, `ENXIO`): a USB adapter unplugged, the line hung up.
    gone,
};

/// A serial device in raw mode: a USB-serial adapter (`/dev/cu.usbserial-*`,
/// `/dev/ttyUSB0`), a board's bridge, or the tty the system makes for a
/// paired Bluetooth device (`/dev/cu.*`, `/dev/rfcomm0`). macOS and Linux;
/// `void` on Windows.
///
/// Bytes pass exactly as sent: no echo, no line buffering, no CR/LF
/// translation, no flow control and no signal characters, 8 data bits, no
/// parity, one stop bit. Binary protocols (TLV frames, RTCM) survive it.
///
/// The device opens without blocking (a `/dev/tty.*` open otherwise waits
/// for carrier detect, which a three-wire adapter never raises) and stays
/// non-blocking; reads wait through `poll`, so there are three ways to read:
/// `readAvailable` never waits, `read` waits for at least one byte (up to
/// `read_timeout_ms`), and `readFor` collects everything for a window.
///
/// A path that is not a tty (a FIFO, `/dev/null`) is opened and used as it
/// is, which is what tests stand in a device with.
pub const SerialPort = struct {
    const Self = @This();

    /// Where USB-serial adapters show up, the order `findUsb` tries them in.
    /// `cu.*` before `tty.*`: a `tty.*` open waits for carrier detect.
    pub const usb_prefixes = [_][]const u8{
        "/dev/cu.usbserial",
        "/dev/cu.usbmodem",
        "/dev/cu.SLAB",
        "/dev/cu.wchusb",
        "/dev/ttyUSB",
        "/dev/ttyACM",
    };

    io: std.Io,
    /// The device's path; borrowed.
    path: []const u8,
    handle: std.posix.fd_t,
    /// How long `read` waits; 0 waits for as long as it takes.
    read_timeout_ms: u32,
    /// How long a write waits for room; 0 waits for as long as it takes.
    write_timeout_ms: u32,
    /// What `writeTyped` sends for Return.
    line_ending: SerialLineEnding,

    /// Opens a device, puts a tty in raw mode at `options.baud`, and discards
    /// whatever it had buffered before.
    ///
    /// - `io`: IO capability, for telling a tty from anything else.
    /// - `path`: the device, e.g. `/dev/cu.usbserial-210`; borrowed.
    /// - `options`: line rate, timeouts and line ending.
    /// - Returns: the open port; the caller `deinit`s it. Propagates open and
    ///   termios failures (`error.FileNotFound` for a missing device);
    ///   `error.UnsupportedBaudRate` for a rate Linux cannot name,
    ///   `error.BaudRateRejected` when the driver refuses one.
    pub fn init(io: std.Io, path: []const u8, options: SerialOptions) !Self {
        log.debug("{s}:{d} :: {s} {s}", .{ @src().file, @src().line, @src().fn_name, path });

        // `std.posix`, not `std.Io.Dir`: a serial device needs `NOCTTY` and
        // `NONBLOCK` at open, which `std.Io` cannot ask for.
        const handle = try std.posix.openat(std.posix.AT.FDCWD, path, .{
            .ACCMODE = .RDWR,
            .NOCTTY = true,
            .NONBLOCK = true,
            .CLOEXEC = true,
        }, 0);
        var self = Self{ .io = io, .path = path, .handle = handle, .read_timeout_ms = options.read_timeout_ms, .write_timeout_ms = options.write_timeout_ms, .line_ending = options.line_ending };
        errdefer self.deinit();

        // Asked first: on macOS, `tcgetattr` on a device that is not a tty
        // fails with ENODEV rather than ENOTTY.
        if (try self.file().isTty(io)) {
            try self.configure(options.baud);
            self.flush();
        }
        return self;
    }

    /// Closes the port.
    ///
    /// - `self`: the port; invalid afterwards.
    /// - Returns: nothing.
    pub fn deinit(self: *Self) void {
        _ = std.posix.system.close(self.handle);
    }

    /// Writes all of `bytes`, waiting whenever the device's buffer is full.
    ///
    /// - `self`: the port.
    /// - `bytes`: the data.
    /// - Returns: nothing; `error.WriteFailed` when the device refuses,
    ///   `error.Timeout` when it takes nothing for `write_timeout_ms` (part of
    ///   `bytes` may have gone).
    pub fn writeAll(self: *const Self, bytes: []const u8) !void {
        const timeout_ms: i32 = if (self.write_timeout_ms == 0) -1 else std.math.lossyCast(i32, self.write_timeout_ms);
        var sent: usize = 0;
        while (sent < bytes.len) {
            const rc = std.posix.system.write(self.handle, bytes[sent..].ptr, bytes.len - sent);
            switch (std.posix.errno(rc)) {
                .SUCCESS => sent += @intCast(rc),
                .INTR => continue,
                // The buffer is full; the bytes still need sending.
                .AGAIN => if (!try self.wait(std.posix.POLL.OUT, timeout_ms)) {
                    log.warn("{s} took nothing for {d} ms; {d} of {d} byte(s) sent", .{ self.path, self.write_timeout_ms, sent, bytes.len });
                    return error.Timeout;
                },
                else => |err| {
                    log.warn("could not write to {s} [{t}]", .{ self.path, err });
                    return error.WriteFailed;
                },
            }
        }
    }

    /// Writes what an operator typed: as `writeAll`, but each Return (a
    /// carriage return, as a terminal sends it) as the device's
    /// `line_ending`.
    ///
    /// - `self`: the port.
    /// - `bytes`: the keys typed.
    /// - Returns: nothing; `error.WriteFailed` when the device refuses,
    ///   `error.Timeout` when it stops taking bytes (`writeAll`).
    pub fn writeTyped(self: *const Self, bytes: []const u8) !void {
        if (self.line_ending == .cr) return self.writeAll(bytes);
        var rest = bytes;
        while (std.mem.findScalar(u8, rest, '\r')) |at| {
            try self.writeAll(rest[0..at]);
            try self.writeAll(self.line_ending.bytes());
            rest = rest[at + 1 ..];
        }
        try self.writeAll(rest);
    }

    /// Returns whatever has arrived, without waiting. An empty result means
    /// nothing has arrived yet, so the end, which `read` reports as 0, is an
    /// error here: a device that has gone (unplugged, hung up) would otherwise
    /// read as an idle one forever.
    ///
    /// - `self`: the port.
    /// - `buffer`: where the bytes go.
    /// - Returns: the filled prefix of `buffer`, empty when nothing has arrived;
    ///   `error.EndOfStream` once the device has gone, `error.ReadFailed` when
    ///   it refuses.
    pub fn readAvailable(self: *const Self, buffer: []u8) ![]u8 {
        return switch (try self.readNow(buffer)) {
            .count => |count| buffer[0..count],
            .nothing => buffer[0..0],
            .gone => error.EndOfStream,
            // A raw tty reads nothing as no bytes; only a hang-up says it has ended.
            .empty => if (try self.hungUp()) error.EndOfStream else buffer[0..0],
        };
    }

    /// Reads whatever has arrived, waiting for at least one byte, or for
    /// `read_timeout_ms` when it is set.
    ///
    /// - `self`: the port.
    /// - `buffer`: where the bytes go.
    /// - Returns: the bytes read, 0 once the other end has gone;
    ///   `error.Timeout` when nothing arrives in time, `error.ReadFailed` when
    ///   the device refuses.
    pub fn read(self: *const Self, buffer: []u8) !usize {
        const timeout: i32 = if (self.read_timeout_ms == 0) -1 else @intCast(@min(self.read_timeout_ms, std.math.maxInt(i32)));
        while (true) {
            if (!try self.wait(std.posix.POLL.IN, timeout)) return error.Timeout;
            switch (try self.readNow(buffer)) {
                .count => |count| return count,
                // Ready but nothing is a wakeup with nothing to read: wait again.
                .nothing => {},
                // Ready and no bytes is the end, as it is once the device has gone.
                .empty, .gone => return 0,
            }
        }
    }

    /// Collects everything that arrives within `window_ms`.
    ///
    /// Waits out the whole window rather than returning on the first chunk:
    /// a device at the wrong rate dribbles framing errors, and telling that
    /// from silence takes more than one read.
    ///
    /// - `self`: the port.
    /// - `buffer`: where the bytes go; the read stops early when it fills.
    /// - `window_ms`: how long to listen.
    /// - Returns: the filled prefix of `buffer`; `error.ReadFailed` when the
    ///   device refuses.
    pub fn readFor(self: *const Self, buffer: []u8, window_ms: u32) ![]u8 {
        const start = std.Io.Clock.awake.now(self.io);
        const window_ns: i128 = @as(i128, window_ms) * std.time.ns_per_ms;

        var filled: usize = 0;
        while (filled < buffer.len) {
            const now = std.Io.Clock.awake.now(self.io);
            const left = window_ns - (@as(i128, now.nanoseconds) - @as(i128, start.nanoseconds));
            if (left <= 0) break;

            const wait_ms: i32 = @intCast(@min(@divTrunc(left, std.time.ns_per_ms) + 1, 1000));
            if (!try self.wait(std.posix.POLL.IN, wait_ms)) continue;
            switch (try self.readNow(buffer[filled..])) {
                .count => |count| filled += count,
                .nothing => continue,
                .empty, .gone => break,
            }
        }
        return buffer[0..filled];
    }

    /// Guesses the USB-serial adapter: the first entry of `/dev` matching
    /// `usb_prefixes`, in their order, the lowest within a prefix, numbers
    /// compared by value (`ttyUSB2` before `ttyUSB10`).
    ///
    /// Picks the wrong one when several adapters are attached: pass the
    /// device explicitly when it is known.
    ///
    /// - `io`: IO capability, for listing `/dev`.
    /// - `buffer`: where the path goes.
    /// - Returns: the path within `buffer`, or null when nothing matches.
    pub fn findUsb(io: std.Io, buffer: []u8) !?[]const u8 {
        log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });

        var dir = std.Io.Dir.cwd().openDir(io, "/dev", .{ .iterate = true }) catch return null;
        defer dir.close(io);
        return Self.matchUsb(io, dir, buffer);
    }

    /// `findUsb`'s search, over any directory standing in for `/dev`.
    ///
    /// - `io`: the I/O implementation.
    /// - `dir`: the directory searched.
    /// - `buffer`: holds the path returned.
    /// - Returns: `/dev/` and the best entry's name, within `buffer`, or null.
    fn matchUsb(io: std.Io, dir: std.Io.Dir, buffer: []u8) !?[]const u8 {
        // One pass, keeping the lowest match per prefix.
        var best: [usb_prefixes.len]?[]const u8 = @splat(null);
        var best_buffers: [usb_prefixes.len][std.Io.Dir.max_name_bytes]u8 = undefined;
        var entries = dir.iterate();
        while (try entries.next(io)) |entry| {
            for (usb_prefixes, &best, &best_buffers) |prefix, *current, *storage| {
                if (!std.mem.startsWith(u8, entry.name, prefix["/dev/".len..])) continue;
                if (current.*) |name| {
                    if (Self.naturalOrder(entry.name, name) != .lt) break;
                }
                @memcpy(storage[0..entry.name.len], entry.name);
                current.* = storage[0..entry.name.len];
                break;
            }
        }
        for (best) |found| {
            if (found) |name| return std.mem.print(buffer, "/dev/{s}", .{name}) catch null;
        }
        return null;
    }

    /// Orders device names as a person would: runs of digits by their value,
    /// everything else byte by byte.
    ///
    /// - Returns: how `a` sorts against `b`.
    fn naturalOrder(a: []const u8, b: []const u8) std.math.Order {
        var i: usize = 0;
        var j: usize = 0;
        while (i < a.len and j < b.len) {
            if (std.ascii.isDigit(a[i]) and std.ascii.isDigit(b[j])) {
                const a_end = Self.digitsEnd(a, i);
                const b_end = Self.digitsEnd(b, j);
                // Without leading zeros, the longer number is the larger.
                const a_number = std.mem.trimStart(u8, a[i..a_end], "0");
                const b_number = std.mem.trimStart(u8, b[j..b_end], "0");
                if (a_number.len != b_number.len) return std.math.order(a_number.len, b_number.len);
                const order = std.mem.order(u8, a_number, b_number);
                if (order != .eq) return order;
                i = a_end;
                j = b_end;
                continue;
            }
            if (a[i] != b[j]) return std.math.order(a[i], b[j]);
            i += 1;
            j += 1;
        }
        return std.math.order(a.len - i, b.len - j);
    }

    /// Where the run of digits starting at `start` ends.
    ///
    /// - `text`: the text.
    /// - `start`: where the digits start.
    /// - Returns: the index past the last digit.
    fn digitsEnd(text: []const u8, start: usize) usize {
        var end = start;
        while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
        return end;
    }

    /// The handle as a `std.Io.File`, opened non-blocking.
    ///
    /// - `self`: the port.
    /// - Returns: the file.
    fn file(self: *const Self) std.Io.File {
        return .{ .handle = self.handle, .flags = .{ .nonblocking = true } };
    }

    /// Reads what has arrived, without waiting, and says what it found.
    ///
    /// - `self`: the port.
    /// - `buffer`: where the bytes go.
    /// - Returns: what the read found; `error.ReadFailed` when the device
    ///   refuses for any other reason.
    fn readNow(self: *const Self, buffer: []u8) !ReadNow {
        const rc = std.posix.system.read(self.handle, buffer.ptr, buffer.len);
        switch (std.posix.errno(rc)) {
            .SUCCESS => return if (rc == 0) .empty else .{ .count = @intCast(rc) },
            .AGAIN, .INTR => return .nothing,
            // The device has gone (a USB adapter unplugged, the line hung
            // up): the end, as a terminal's EIO is in `RawTerminal` and
            // `PosixPty`, not a failure.
            .IO, .NXIO => {
                log.info("{s} has gone", .{self.path});
                return .gone;
            },
            else => |err| {
                log.warn("could not read {s} [{t}]", .{ self.path, err });
                return error.ReadFailed;
            },
        }
    }

    /// Whether the line has hung up, asked of `poll` without waiting. It asks
    /// for input: macOS reports a tty's `POLLHUP` only alongside `POLLIN`,
    /// and a raw tty with `VMIN` 0 reads no bytes both idle and hung up.
    ///
    /// - `self`: the port.
    /// - Returns: true on a hang-up or an error on the line; propagates
    ///   `poll`'s failure.
    fn hungUp(self: *const Self) !bool {
        var fds = [_]std.posix.pollfd{.{ .fd = self.handle, .events = std.posix.POLL.IN, .revents = 0 }};
        _ = try std.posix.poll(&fds, 0);
        // Not `POLLNVAL`: that is a device poll cannot watch (`/dev/null` on
        // macOS), which says nothing about whether it has gone.
        return fds[0].revents & (std.posix.POLL.HUP | std.posix.POLL.ERR) != 0;
    }

    /// Waits until the port is ready for `events`.
    ///
    /// - `self`: the port.
    /// - `events`: the `poll` events to wait for.
    /// - `timeout_ms`: the longest to wait.
    /// - Returns: true when ready (or hung up, which a read then reports), false
    ///   when `timeout_ms` passed first; -1 waits for as long as it takes.
    fn wait(self: *const Self, events: i16, timeout_ms: i32) !bool {
        var fds = [_]std.posix.pollfd{.{ .fd = self.handle, .events = events, .revents = 0 }};
        return try std.posix.poll(&fds, timeout_ms) != 0;
    }

    /// Puts the line in raw mode at `baud`.
    ///
    /// - `self`: the port.
    /// - `baud`: the rate, or null to leave it as it is.
    /// - Returns: nothing; propagates termios failures,
    ///   `error.UnsupportedBaudRate`, `error.BaudRateRejected`.
    fn configure(self: *const Self, baud: ?u32) !void {
        const settings = Self.lineSettings(try mod.tty.TerminalAttributes.get(self.handle));

        const rate = baud orelse {
            try mod.tty.TerminalAttributes.set(self.handle, .NOW, settings);
            return;
        };
        // `B0` is no rate: it hangs the line up (drops DTR).
        if (rate == 0) return error.UnsupportedBaudRate;
        if (Self.standardSpeed(rate)) |speed| {
            mod.tty.TerminalAttributes.set(self.handle, .NOW, Self.withSpeed(settings, speed)) catch |err| switch (err) {
                error.SettingsRejected => {
                    log.warn("the driver refused {d} baud on {s}", .{ rate, self.path });
                    return error.BaudRateRejected;
                },
                else => return err,
            };
            return;
        }
        if (builtin.os.tag != .macos) {
            log.warn("{d} baud has no termios constant here", .{rate});
            return error.UnsupportedBaudRate;
        }
        // The line settings first: `tcsetattr` would overwrite a rate the
        // ioctl set before it.
        try mod.tty.TerminalAttributes.set(self.handle, .NOW, settings);
        const speed: c_ulong = rate;
        if (Darwin.ioctl(self.handle, Darwin.set_speed, &speed) != 0) {
            log.warn("the driver refused {d} baud on {s}", .{ rate, self.path });
            return error.BaudRateRejected;
        }
    }

    /// Discards what the device buffered in both directions.
    fn flush(self: *const Self) void {
        const failed = if (builtin.os.tag == .linux)
            std.os.linux.errno(std.os.linux.ioctl(self.handle, std.os.linux.T.CFLSH, 2)) != .SUCCESS
        else
            Darwin.tcflush(self.handle, Darwin.flush_both) != 0;
        if (failed) log.debug("could not flush {s}", .{self.path});
    }

    /// A device's line, from its current settings: a terminal's raw mode,
    /// and beyond it no flow control of any kind, one stop bit, no modem
    /// lines, and the receiver on.
    ///
    /// - `current`: the line's settings.
    /// - Returns: the device's settings.
    fn lineSettings(current: std.posix.termios) std.posix.termios {
        var settings = mod.tty.RawTerminal.rawSettings(current);
        settings.iflag.IXOFF = false;
        settings.iflag.IXANY = false;
        settings.lflag.ECHOE = false;
        settings.cflag.CLOCAL = true;
        settings.cflag.CREAD = true;
        if (builtin.os.tag == .macos) {
            // std's `CSTOPB` is not macOS's (`Darwin.two_stop_bits`).
            settings.cflag = @bitCast(@as(u64, @bitCast(settings.cflag)) & ~Darwin.two_stop_bits);
            // macOS's `CRTSCTS` is the first two; the rest hold output or
            // input on the other modem lines.
            settings.cflag.CCTS_OFLOW = false;
            settings.cflag.CRTS_IFLOW = false;
            settings.cflag.CDTR_IFLOW = false;
            settings.cflag.CDSR_OFLOW = false;
            settings.cflag.CCAR_OFLOW = false;
        } else {
            settings.cflag.CSTOPB = false;
            settings.cflag.CRTSCTS = false;
        }
        // Reads wait in `poll`; the read itself returns what has arrived.
        settings.cc[@backingInt(std.posix.V.MIN)] = 0;
        settings.cc[@backingInt(std.posix.V.TIME)] = 0;
        return settings;
    }

    /// `settings` at a rate the platform names (`standardSpeed`).
    ///
    /// - `settings`: the line's settings.
    /// - `speed`: the `termios` rate constant.
    /// - Returns: `settings` at that rate.
    fn withSpeed(settings: std.posix.termios, speed: std.posix.speed_t) std.posix.termios {
        var rated = settings;
        rated.ispeed = speed;
        rated.ospeed = speed;
        if (builtin.os.tag == .linux) {
            // Where `TCSETS` reads the rate (`Linux`), the input's the same.
            const cflag: std.os.linux.tcflag_t = @bitCast(rated.cflag);
            rated.cflag = @bitCast((cflag & ~(Linux.rate_bits | Linux.input_rate_bits)) | @backingInt(speed));
        }
        return rated;
    }

    /// The `termios` constant for a rate, when the platform names one.
    ///
    /// The constants are spelled `B<rate>` everywhere, but their values
    /// differ (macOS uses the rate, Linux an index), so the name is what is
    /// matched. macOS's names stop at 230400: anything faster goes through
    /// `IOSSIOSPEED`.
    ///
    /// - `baud`: the rate.
    /// - Returns: the constant, or null when the platform has none.
    fn standardSpeed(baud: u32) ?std.posix.speed_t {
        // Parsing every name at comptime outruns the default quota.
        @setEvalBranchQuota(10_000);
        inline for (@typeInfo(std.posix.speed_t).@"enum".field_names) |name| {
            const named: ?u32 = comptime (std.fmt.parseInt(u32, name[1..], 10) catch null);
            if (named) |rate| {
                if (rate == baud) return @field(std.posix.speed_t, name);
            }
        }
        return null;
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(SerialPort);
}

/// Makes a FIFO at `path`. Opened read-write, a FIFO loops writes back to
/// reads, standing in for a device on the other end of a link. std has no
/// `mkfifo`: Linux uses the `mknod` system call, macOS libc's `mkfifo`.
const Fifo = struct {
    const Self = @This();

    /// libc's `mkfifo` (macOS).
    extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

    /// Makes a FIFO at a path, readable and writable by its owner only.
    ///
    /// - `path`: where to make it.
    /// - Returns: nothing; `error.MakeFifoFailed` when it cannot be made.
    fn make(path: [:0]const u8) !void {
        switch (builtin.os.tag) {
            .linux => if (std.os.linux.errno(std.os.linux.mknod(path, std.os.linux.S.IFIFO | 0o600, 0)) != .SUCCESS) return error.MakeFifoFailed,
            else => if (mkfifo(path, 0o600) != 0) return error.MakeFifoFailed,
        }
    }
};

/// A pseudo-terminal pair standing in for a serial line whose far end can
/// hang up: the slave is opened as a `SerialPort`, and closing the master
/// hangs it up, as unplugging a USB adapter does. Opened here, not through
/// `PosixPty`, since `serial/` depends on no `pty/`.
const PtyPair = struct {
    const Self = @This();

    /// The master side, the line's far end; -1 once hung up.
    master: std.posix.fd_t,
    /// The slave's path, NUL-terminated in `path_buffer`.
    path: [:0]const u8,
    /// Storage for `path`.
    path_buffer: [128]u8 = undefined,

    /// libc's `grantpt` (macOS): gives the slave to the caller.
    extern "c" fn grantpt(fd: c_int) c_int;
    /// libc's `unlockpt` (macOS): lets the slave be opened.
    extern "c" fn unlockpt(fd: c_int) c_int;
    /// libc's `ptsname_r` (macOS): the slave's path.
    extern "c" fn ptsname_r(fd: c_int, buffer: [*]u8, length: usize) c_int;

    /// Opens a master and names its slave; `self` must stay put after.
    ///
    /// - `self`: the pair.
    /// - Returns: nothing; `error.SkipZigTest` where no pseudo-terminal can be
    ///   had, and propagates formatting failure.
    fn open(self: *Self) !void {
        switch (builtin.os.tag) {
            .linux => {
                const linux = std.os.linux;
                const rc = linux.openat(linux.AT.FDCWD, "/dev/ptmx", .{ .ACCMODE = .RDWR, .NOCTTY = true, .CLOEXEC = true }, 0);
                if (linux.errno(rc) != .SUCCESS) return error.SkipZigTest;
                self.master = @intCast(rc);
                var unlock: c_int = 0;
                var number: c_uint = 0;
                if (linux.errno(linux.ioctl(self.master, linux.T.IOCSPTLCK, @intFromPtr(&unlock))) != .SUCCESS) return error.SkipZigTest;
                if (linux.errno(linux.ioctl(self.master, linux.T.IOCGPTN, @intFromPtr(&number))) != .SUCCESS) return error.SkipZigTest;
                self.path = try std.mem.printSentinel(&self.path_buffer, "/dev/pts/{d}", .{number}, 0);
            },
            else => {
                const rc = std.posix.system.open("/dev/ptmx", .{ .ACCMODE = .RDWR, .NOCTTY = true, .CLOEXEC = true }, @as(std.posix.mode_t, 0));
                if (std.posix.errno(rc) != .SUCCESS) return error.SkipZigTest;
                self.master = @intCast(rc);
                if (grantpt(self.master) != 0 or unlockpt(self.master) != 0) return error.SkipZigTest;
                if (ptsname_r(self.master, &self.path_buffer, self.path_buffer.len) != 0) return error.SkipZigTest;
                self.path = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&self.path_buffer)), 0);
            },
        }
    }

    /// Writes to the line from the far end.
    ///
    /// - `self`: the pair.
    /// - `bytes`: what the far end sends.
    fn write(self: *const Self, bytes: []const u8) void {
        _ = std.posix.system.write(self.master, bytes.ptr, bytes.len);
    }

    /// Hangs the line up.
    ///
    /// - `self`: the pair.
    fn hangUp(self: *Self) void {
        _ = std.posix.system.close(self.master);
        self.master = -1;
    }
};

test "a serial port whose line hangs up stops reading as idle" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    var pair: PtyPair = .{ .master = -1, .path = "" };
    // Before `open`: it can fail after opening the master.
    defer if (pair.master >= 0) pair.hangUp();
    try pair.open();

    var port = try mod.SerialPort.init(std.testing.io, pair.path, .{});
    defer port.deinit();

    // Idle: nothing yet, not the end.
    var buffer: [16]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), (try port.readAvailable(&buffer)).len);

    // Bytes from the far end arrive.
    pair.write("ok");
    var got: []u8 = &.{};
    var tries: usize = 0;
    while (got.len == 0 and tries < 200) : (tries += 1) {
        got = try port.readAvailable(&buffer);
        if (got.len == 0) try std.testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    try std.testing.expectEqualStrings("ok", got);

    // Hung up: the end, where it used to read as nothing forever.
    pair.hangUp();
    try std.testing.expectError(error.EndOfStream, port.readAvailable(&buffer));
}

test "a serial port names the standard rates, and macOS needs its ioctl past 230400" {
    try std.testing.expect(mod.SerialPort.standardSpeed(9600) != null);
    try std.testing.expect(mod.SerialPort.standardSpeed(115200) != null);
    try std.testing.expect(mod.SerialPort.standardSpeed(230400) != null);
    try std.testing.expect(mod.SerialPort.standardSpeed(123) == null);
    switch (builtin.os.tag) {
        .macos => try std.testing.expect(mod.SerialPort.standardSpeed(921600) == null),
        .linux => try std.testing.expect(mod.SerialPort.standardSpeed(921600) != null),
        else => {},
    }
}

test "a serial line has one stop bit and no flow control of any kind" {
    // Every control bit set, as another program may have left a device.
    var current = std.mem.zeroes(std.posix.termios);
    current.cflag = @bitCast(~@as(@typeInfo(@TypeOf(current.cflag)).@"struct".backing_integer.?, 0));
    const settings = mod.SerialPort.lineSettings(current);
    if (builtin.os.tag == .macos) {
        try std.testing.expectEqual(@as(u64, 0), @as(u64, @bitCast(settings.cflag)) & Darwin.two_stop_bits);
        try std.testing.expect(!settings.cflag.CCTS_OFLOW and !settings.cflag.CRTS_IFLOW);
        try std.testing.expect(!settings.cflag.CDTR_IFLOW and !settings.cflag.CDSR_OFLOW and !settings.cflag.CCAR_OFLOW);
    } else {
        try std.testing.expect(!settings.cflag.CSTOPB and !settings.cflag.CRTSCTS);
    }
    try std.testing.expect(settings.cflag.CLOCAL and settings.cflag.CREAD);
}

test "a Linux serial rate goes where the kernel reads it, replacing the one before" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var current = std.mem.zeroes(std.posix.termios);
    current.cflag = @bitCast(@as(std.os.linux.tcflag_t, @backingInt(std.posix.speed_t.B9600)) | (@as(std.os.linux.tcflag_t, @backingInt(std.posix.speed_t.B9600)) << 16));
    const rated = mod.SerialPort.withSpeed(mod.SerialPort.lineSettings(current), .B921600);
    const cflag: std.os.linux.tcflag_t = @bitCast(rated.cflag);
    try std.testing.expectEqual(@backingInt(std.posix.speed_t.B921600), cflag & Linux.rate_bits);
    try std.testing.expectEqual(@as(std.os.linux.tcflag_t, 0), cflag & Linux.input_rate_bits);
}

test "the IOSSIOSPEED request matches what the system header computes" {
    // _IOW('T', 2, speed_t) with an 8-byte speed_t:
    //   IOC_IN | ((8 & IOCPARM_MASK) << 16) | ('T' << 8) | 2
    const expected = @as(u32, 0x80000000) | (@as(u32, 8) << 16) | (@as(u32, 'T') << 8) | 2;
    try std.testing.expectEqual(@as(c_ulong, expected), Darwin.set_speed);
}

test "a serial port that is not there fails rather than hanging" {
    try std.testing.expectError(error.FileNotFound, mod.SerialPort.init(std.testing.io, "/dev/cu.zigtty-nonexistent", .{ .baud = 115200 }));
}

test "cu devices are tried before tty ones" {
    var last_cu: usize = 0;
    var first_tty: usize = mod.SerialPort.usb_prefixes.len;
    for (mod.SerialPort.usb_prefixes, 0..) |prefix, index| {
        if (std.mem.startsWith(u8, prefix, "/dev/cu.")) last_cu = index;
        if (std.mem.startsWith(u8, prefix, "/dev/tty") and index < first_tty) first_tty = index;
    }
    try std.testing.expect(last_cu < first_tty);
}

test "the USB-serial search prefers the earlier prefix, then the lowest name" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = std.testing.io;
    var buffer: [64]u8 = undefined;

    try std.testing.expectEqual(@as(?[]const u8, null), try mod.SerialPort.matchUsb(io, tmp.dir, &buffer));
    for ([_][]const u8{ "ttyUSB0", "cu.usbmodem1", "cu.usbserial-B", "cu.usbserial-A", "null" }) |name| {
        (try tmp.dir.createFile(io, name, .{})).close(io);
    }
    try std.testing.expectEqualStrings("/dev/cu.usbserial-A", (try mod.SerialPort.matchUsb(io, tmp.dir, &buffer)).?);
}

test "the USB-serial search compares numbers by value" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = std.testing.io;
    var buffer: [64]u8 = undefined;

    for ([_][]const u8{ "ttyUSB10", "ttyUSB2", "ttyUSB11" }) |name| {
        (try tmp.dir.createFile(io, name, .{})).close(io);
    }
    try std.testing.expectEqualStrings("/dev/ttyUSB2", (try mod.SerialPort.matchUsb(io, tmp.dir, &buffer)).?);
    try std.testing.expectEqual(std.math.Order.lt, mod.SerialPort.naturalOrder("cu.usbserial-210", "cu.usbserial-1100"));
    try std.testing.expectEqual(std.math.Order.eq, mod.SerialPort.naturalOrder("ttyACM007", "ttyACM7"));
    try std.testing.expectEqual(std.math.Order.lt, mod.SerialPort.naturalOrder("ttyACM", "ttyACM0"));
}

test "a serial port reads zero once the other end has gone" {
    // `/dev/null` swallows writes and reads as ended: not a tty, so it is
    // used as it is.
    var port = try mod.SerialPort.init(std.testing.io, "/dev/null", .{ .baud = 115200 });
    defer port.deinit();
    try port.writeAll("GET /\r\n");
    var buffer: [8]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), try port.read(&buffer));
}

test "a serial port times out when nothing arrives, then reads what does" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.mem.concatWithSentinel(allocator, u8, &.{ ".zig-cache/tmp/", &tmp.sub_path, "/port" }, 0);
    defer allocator.free(path);
    try Fifo.make(path);

    var port = try mod.SerialPort.init(std.testing.io, path, .{ .read_timeout_ms = 50 });
    defer port.deinit();

    var buffer: [8]u8 = undefined;
    try std.testing.expectError(error.Timeout, port.read(&buffer));
    try std.testing.expectEqual(@as(usize, 0), (try port.readAvailable(&buffer)).len);

    try port.writeAll("ok");
    try std.testing.expectEqualStrings("ok", buffer[0..try port.read(&buffer)]);

    try port.writeAll("abc");
    try std.testing.expectEqualStrings("abc", try port.readFor(&buffer, 50));
}

test "a serial port sends a typed Return as the device's line ending" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.mem.concatWithSentinel(allocator, u8, &.{ ".zig-cache/tmp/", &tmp.sub_path, "/port" }, 0);
    defer allocator.free(path);
    try Fifo.make(path);

    var port = try mod.SerialPort.init(std.testing.io, path, .{ .read_timeout_ms = 50, .line_ending = .crlf });
    defer port.deinit();
    var buffer: [16]u8 = undefined;
    try port.writeTyped("MODE\rCONFIG\r");
    try std.testing.expectEqualStrings("MODE\r\nCONFIG\r\n", try port.readFor(&buffer, 50));

    // Raw writes are left alone.
    try port.writeAll("a\rb");
    try std.testing.expectEqualStrings("a\rb", try port.readFor(&buffer, 50));
    try std.testing.expectEqualStrings("\n", mod.SerialLineEnding.lf.bytes());
}
