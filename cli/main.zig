const std = @import("std");
const log = std.log.scoped(.zigtty_main);
const cli = @import("module.zig");
const builtin = @import("builtin");

/// Log configuration for the executable: everything a debug build logs can
/// be shown, and `CliLog` shows debug and info only with `-v`.
pub const std_options: std.Options = .{
    .log_level = if (builtin.mode == .debug) .debug else .info,
    .logFn = cli.CliLog.logFn,
};

/// Entry point for the zigtty demo CLI.
///
/// Keeps the executable thin: everything the CLI does lives in `cli.Client`
/// so it stays reachable from the unit test suite.
///
/// - `init`: process capabilities supplied by the runtime (allocator, IO, args).
/// - Returns: the exit status: the program's own (1 when it was detached,
///   killed, or ended with a code past 255); for `serial`, 0 when the
///   operator left and 1 when the device failed or went away; 1 for any
///   other failure, 2 for arguments it does not understand.
pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args_z = try init.minimal.args.toSlice(arena);
    // The argument vector's strings are sentinel-terminated; the parser's are not.
    const args = try arena.alloc([]const u8, args_z.len);
    for (args_z, args) |arg, *slot| slot.* = arg;

    var out_buffer: [1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &out_buffer);
    var err_buffer: [256]u8 = undefined;
    var stderr = std.Io.File.stderr().writerStreaming(init.io, &err_buffer);

    var parsed = cli.CliArgs.init(args) catch {
        try stderr.interface.writeAll(cli.CliArgs.usage);
        try stderr.interface.flush();
        return 2;
    };
    defer parsed.deinit();
    cli.CliLog.setVerbose(parsed.verbose);
    log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });

    var client = try cli.Client.init(init.gpa, init.io, init.minimal.environ);
    defer client.deinit();

    return client.execute(&stdout.interface, parsed.command, init.environ_map.get("TERM") orelse "") catch |err| {
        try stderr.interface.print("zigtty: {s}\n", .{cli.Client.describe(err)});
        try stderr.interface.flush();
        return 1;
    };
}
