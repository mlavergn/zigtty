const std = @import("std");
const log = std.log.scoped(.zigtty_cli_args);

/// `zigtty serial`'s arguments.
pub const SerialArgs = struct {
    const Self = @This();

    /// The device, or null for the first USB-serial adapter found.
    device: ?[]const u8 = null,
    /// The line rate, or null for `SerialConsole.default_baud`.
    baud: ?u32 = null,
};

/// `zigtty screen`'s arguments.
pub const ScreenArgs = struct {
    const Self = @This();

    /// The longest to wait for the screen to settle, in milliseconds; null
    /// for `ScreenCapture.default_wait_ms`.
    wait_ms: ?u32 = null,
    /// The program and its arguments.
    argv: []const []const u8,
};

/// What the demo was asked to do.
pub const CliCommand = union(enum) {
    /// Print the usage.
    help,
    /// The login shell (null), or a program, on a pseudo-terminal here.
    shell: ?[]const []const u8,
    /// A serial device, driven from this terminal.
    serial: SerialArgs,
    /// A program run unseen, and its screen printed.
    screen: ScreenArgs,
    /// The keys typed, with their bytes.
    keys,
};

/// The demo's command line: `zigtty [-v] [serial | screen | keys | -- <command>]`.
///
/// A subcommand's name wins over a program of that name; `--` runs the
/// program (`zigtty -- screen`).
pub const CliArgs = struct {
    const Self = @This();

    /// What `--help` prints.
    pub const usage =
        \\usage: zigtty [-v] [-- <command> [args...]]
        \\       zigtty [-v] serial [device] [baud]
        \\       zigtty [-v] screen [--wait <ms>] [--] <command> [args...]
        \\       zigtty [-v] keys
        \\
        \\(no subcommand)  Your login shell, or <command>, on a pseudo-terminal in
        \\                 this terminal. Return, then ~ and ., leaves.
        \\serial           A serial console: the device (default: the first
        \\                 USB-serial adapter) at baud (default: 115200). Return,
        \\                 then ~ and ., leaves.
        \\screen           Runs <command> unseen at this terminal's size, then
        \\                 prints its screen as text, once its output pauses, it
        \\                 exits, or --wait passes (default: 5000).
        \\keys             Shows each key typed: its bytes, and the key they
        \\                 decode to. Ctrl-D leaves.
        \\
        \\-v               Write debug and info logs to stderr.
        \\
    ;

    /// Debug and info logs are wanted.
    verbose: bool = false,
    command: CliCommand,

    /// Reads the command line.
    ///
    /// - `args`: the full argument vector, program name included; borrowed
    ///   by the result.
    /// - Returns: the arguments; `error.BadArguments` for anything it does not
    ///   understand.
    pub fn init(args: []const []const u8) !Self {
        log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });

        var rest = if (args.len > 0) args[1..] else args;
        var verbose = false;
        while (rest.len > 0 and (std.mem.eql(u8, rest[0], "-v") or std.mem.eql(u8, rest[0], "--verbose"))) {
            verbose = true;
            rest = rest[1..];
        }

        const command: CliCommand = if (rest.len == 0)
            .{ .shell = null }
        else if (isOneOf(rest[0], &.{ "-h", "--help", "help" }))
            .help
        else if (std.mem.eql(u8, rest[0], "--"))
            .{ .shell = if (rest.len > 1) rest[1..] else null }
        else if (std.mem.eql(u8, rest[0], "serial"))
            .{ .serial = try Self.parseSerial(rest[1..]) }
        else if (std.mem.eql(u8, rest[0], "screen"))
            .{ .screen = try Self.parseScreen(rest[1..]) }
        else if (std.mem.eql(u8, rest[0], "keys"))
            if (rest.len == 1) .keys else return error.BadArguments
        else if (std.mem.startsWith(u8, rest[0], "-"))
            return error.BadArguments
        else
            .{ .shell = rest };

        const self = Self{ .verbose = verbose, .command = command };
        return self;
    }

    /// Releases nothing; the arguments are borrowed.
    ///
    /// - `self`: the arguments.
    /// - Returns: nothing.
    pub fn deinit(self: *Self) void {
        _ = self;
    }

    /// `serial [device] [baud]`: a number (digits only) is the rate,
    /// anything else the device.
    ///
    /// - `args`: the arguments after `serial`.
    /// - Returns: the device and rate, each null when not given;
    ///   `error.BadArguments` for a second rate, a second device or an option.
    fn parseSerial(args: []const []const u8) !SerialArgs {
        var parsed: SerialArgs = .{};
        for (args) |arg| {
            if (Self.parseNumber(arg)) |rate| {
                if (parsed.baud != null) return error.BadArguments;
                parsed.baud = rate;
            } else {
                if (parsed.device != null or std.mem.startsWith(u8, arg, "-")) return error.BadArguments;
                parsed.device = arg;
            }
        }
        return parsed;
    }

    /// `screen [--wait <ms>] [--] <command> [args...]`.
    ///
    /// - `args`: the arguments after `screen`.
    /// - Returns: the wait and the command; `error.BadArguments` for a
    ///   `--wait` without a number, or no command.
    fn parseScreen(args: []const []const u8) !ScreenArgs {
        var rest = args;
        var wait_ms: ?u32 = null;
        // Options until `--` or the command: anything else that starts with
        // `-` (`-v` here, `--wait=500`, a second `--wait`) is refused, never
        // run as the program.
        while (rest.len > 0 and std.mem.startsWith(u8, rest[0], "-")) {
            if (std.mem.eql(u8, rest[0], "--")) {
                rest = rest[1..];
                break;
            }
            if (!std.mem.eql(u8, rest[0], "--wait") or wait_ms != null or rest.len < 2) return error.BadArguments;
            wait_ms = Self.parseNumber(rest[1]) orelse return error.BadArguments;
            rest = rest[2..];
        }
        if (rest.len == 0) return error.BadArguments;
        return .{ .wait_ms = wait_ms, .argv = rest };
    }

    /// Reads a count written in digits alone: no sign, no `_`, which
    /// `std.fmt.parseInt` would take.
    ///
    /// - `text`: the argument.
    /// - Returns: its value, or null for anything else or one past `u32`.
    fn parseNumber(text: []const u8) ?u32 {
        if (text.len == 0) return null;
        for (text) |char| if (!std.ascii.isDigit(char)) return null;
        return std.fmt.parseInt(u32, text, 10) catch null;
    }

    /// Whether `arg` is one of `names`.
    ///
    /// - `arg`: the argument.
    /// - `names`: the spellings to match.
    /// - Returns: true when `arg` is one of them.
    fn isOneOf(arg: []const u8, names: []const []const u8) bool {
        for (names) |name| {
            if (std.mem.eql(u8, arg, name)) return true;
        }
        return false;
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test {
    log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(CliArgs);
}

test "the command line names the shell, a program, or a subcommand" {
    try std.testing.expectEqual(@as(?[]const []const u8, null), (try CliArgs.init(&.{"zigtty"})).command.shell);
    try std.testing.expectEqual(@as(?[]const []const u8, null), (try CliArgs.init(&.{ "zigtty", "--" })).command.shell);
    try std.testing.expectEqualStrings("top", (try CliArgs.init(&.{ "zigtty", "top" })).command.shell.?[0]);
    // `--` runs a program that shares a subcommand's name.
    try std.testing.expectEqualStrings("screen", (try CliArgs.init(&.{ "zigtty", "--", "screen", "-r" })).command.shell.?[0]);

    const verbose = try CliArgs.init(&.{ "zigtty", "-v", "keys" });
    try std.testing.expect(verbose.verbose and verbose.command == .keys);
    try std.testing.expect((try CliArgs.init(&.{ "zigtty", "--help" })).command == .help);
    try std.testing.expectError(error.BadArguments, CliArgs.init(&.{ "zigtty", "--nope" }));
    try std.testing.expectError(error.BadArguments, CliArgs.init(&.{ "zigtty", "keys", "extra" }));
}

test "serial takes a device and a rate in either order" {
    const both = (try CliArgs.init(&.{ "zigtty", "serial", "921600", "/dev/cu.usbserial-210" })).command.serial;
    try std.testing.expectEqualStrings("/dev/cu.usbserial-210", both.device.?);
    try std.testing.expectEqual(@as(?u32, 921600), both.baud);

    const neither = (try CliArgs.init(&.{ "zigtty", "serial" })).command.serial;
    try std.testing.expect(neither.device == null and neither.baud == null);
    try std.testing.expectError(error.BadArguments, CliArgs.init(&.{ "zigtty", "serial", "--nope" }));
    try std.testing.expectError(error.BadArguments, CliArgs.init(&.{ "zigtty", "serial", "9600", "115200" }));
    // A sign or a `_` makes it no rate: the device, and then a second one.
    try std.testing.expectEqualStrings("+9600", (try CliArgs.init(&.{ "zigtty", "serial", "+9600" })).command.serial.device.?);
}

test "screen takes a wait and a command" {
    const screen = (try CliArgs.init(&.{ "zigtty", "screen", "--wait", "800", "--", "top", "-l", "1" })).command.screen;
    try std.testing.expectEqual(@as(?u32, 800), screen.wait_ms);
    try std.testing.expectEqual(@as(usize, 3), screen.argv.len);

    try std.testing.expectEqualStrings("htop", (try CliArgs.init(&.{ "zigtty", "screen", "htop" })).command.screen.argv[0]);
    try std.testing.expectError(error.BadArguments, CliArgs.init(&.{ "zigtty", "screen" }));
    try std.testing.expectError(error.BadArguments, CliArgs.init(&.{ "zigtty", "screen", "--wait", "soon", "top" }));
    // An option it does not know is refused, never run as the program.
    try std.testing.expectError(error.BadArguments, CliArgs.init(&.{ "zigtty", "screen", "-v", "--", "top" }));
    try std.testing.expectError(error.BadArguments, CliArgs.init(&.{ "zigtty", "screen", "--wait=500", "top" }));
    try std.testing.expectError(error.BadArguments, CliArgs.init(&.{ "zigtty", "screen", "--wait", "1", "--wait", "2", "top" }));
    // After `--`, a command may start with `-`.
    try std.testing.expectEqualStrings("-x", (try CliArgs.init(&.{ "zigtty", "screen", "--", "-x" })).command.screen.argv[0]);
}
