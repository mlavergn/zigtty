//! `VtOsc` — a decoded OSC (Operating System Command), such as a window-title change.

const std = @import("std");
const log = std.log.scoped(.zigtty_vt_osc);
const mod = @import("module.zig");

/// A decoded OSC (Operating System Command), such as a window-title change.
///
/// Carried only by `VtEvent.osc`.
pub const VtOsc = struct {
    const Self = @This();

    /// Leading numeric command, when the payload starts with one.
    command: ?u16 = null,
    /// Payload after the command and its separator. Borrowed from the
    /// decoder's buffer and only valid during the callback.
    payload: []const u8 = &.{},

    /// Constructs a decoded command.
    ///
    /// Parameters:
    /// - `command`: the leading numeric command, or null.
    /// - `payload`: the text after the command; borrowed.
    ///
    /// Return: the command.
    pub fn init(command: ?u16, payload: []const u8) !Self {
        const self = Self{ .command = command, .payload = payload };
        return self;
    }

    /// Releases nothing; a command borrows its payload.
    ///
    /// Parameters:
    /// - `self`: the command.
    ///
    /// Return: nothing.
    pub fn deinit(self: *Self) void {
        _ = self;
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test {
    log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });
    std.testing.refAllDecls(@This());
}

test "a command carries its number and its payload" {
    var osc = try mod.VtOsc.init(2, "title");
    defer osc.deinit();
    try std.testing.expectEqual(@as(?u16, 2), osc.command);
    try std.testing.expectEqualStrings("title", osc.payload);
}
