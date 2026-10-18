const std = @import("std");
const log = std.log.scoped(.zigtty_tty_sink);
const mod = @import("module.zig");

/// Where a terminal's output goes, whatever carries it: this process's
/// terminal (`TtyClient`), a TUI that stepped aside, a browser's WebSocket.
pub const TtySink = struct {
    const Self = @This();

    context: *anyopaque,
    /// Called with the shell's output, on whichever thread receives it.
    writeFn: *const fn (context: *anyopaque, bytes: []const u8) void,
    /// Called once, when the shell exits or its connection drops.
    exitFn: *const fn (context: *anyopaque, code: ?i32) void,

    /// Hands the shell's output on.
    ///
    /// Parameters:
    /// - `self`: the sink.
    /// - `bytes`: the output.
    ///
    /// Return: nothing.
    pub fn write(self: Self, bytes: []const u8) void {
        self.writeFn(self.context, bytes);
    }

    /// Reports that the terminal ended.
    ///
    /// Parameters:
    /// - `self`: the sink.
    /// - `code`: the shell's exit status; null when its connection dropped or
    ///   a signal ended it.
    ///
    /// Return: nothing.
    pub fn exit(self: Self, code: ?i32) void {
        log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });

        self.exitFn(self.context, code);
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(TtySink);
}

test "tty sink forwards output and the exit status" {
    const Collector = struct {
        const Self = @This();

        bytes: usize = 0,
        code: ?i32 = null,

        fn write(context: *anyopaque, bytes: []const u8) void {
            const self: *Self = @ptrCast(@alignCast(context));
            self.bytes += bytes.len;
        }

        fn exit(context: *anyopaque, code: ?i32) void {
            const self: *Self = @ptrCast(@alignCast(context));
            self.code = code;
        }
    };
    var collector: Collector = .{};
    const sink: mod.TtySink = .{ .context = &collector, .writeFn = Collector.write, .exitFn = Collector.exit };
    sink.write("hello");
    sink.exit(3);
    try std.testing.expectEqual(@as(usize, 5), collector.bytes);
    try std.testing.expectEqual(@as(?i32, 3), collector.code);
}
