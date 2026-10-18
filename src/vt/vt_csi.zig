const std = @import("std");
const log = std.log.scoped(.zigtty_vt_csi);
const mod = @import("module.zig");

/// A decoded CSI (Control Sequence Introducer) sequence.
///
/// Parameters are exposed rather than acted upon: `VtDecoder` decides what a
/// sequence *is*, never what it should do to a screen.
pub const VtCsi = struct {
    const Self = @This();

    /// Final byte, which names the operation: 'H' for cursor position, 'J' for
    /// erase in display, 'm' for graphics rendition, and so on.
    final: u8,
    /// Private-marker byte (`?`, `<`, `=`, `>`) when the sequence carries one.
    private: ?u8 = null,
    /// Intermediate byte (space through `/`) when present.
    intermediate: ?u8 = null,
    /// Numeric parameters, in order. Empty for a bare sequence like `ESC[H`.
    params: []const u16 = &.{},

    /// Constructs a decoded sequence.
    ///
    /// Parameters:
    /// - `final`: the final byte naming the operation.
    /// - `private`: the private-marker byte, or null.
    /// - `intermediate`: the intermediate byte, or null.
    /// - `params`: the numeric parameters; borrowed.
    ///
    /// Return: the sequence.
    pub fn init(final: u8, private: ?u8, intermediate: ?u8, params: []const u16) !Self {
        const self = Self{ .final = final, .private = private, .intermediate = intermediate, .params = params };
        return self;
    }

    /// Releases nothing; a sequence borrows its parameters.
    ///
    /// Parameters:
    /// - `self`: the sequence.
    ///
    /// Return: nothing.
    pub fn deinit(self: *Self) void {
        _ = self;
    }

    /// Returns a parameter, substituting `fallback` when it is absent or zero.
    ///
    /// Parameters:
    /// - `self`: the sequence.
    /// - `index`: zero-based parameter position.
    /// - `fallback`: value to use when the parameter is absent or zero.
    ///
    /// Return: the parameter, or `fallback`.
    pub fn param(self: *const Self, index: usize, fallback: u16) u16 {
        // VT parameters are 1-based and an omitted or zero parameter means
        // "use the default", so callers almost never want the raw value.
        if (index >= self.params.len) return fallback;
        return if (self.params[index] == 0) fallback else self.params[index];
    }

    /// Returns a parameter exactly as received, including zero.
    ///
    /// Parameters:
    /// - `self`: the sequence.
    /// - `index`: zero-based parameter position.
    /// - `fallback`: value to use when the parameter is absent.
    ///
    /// Return: the raw parameter, or `fallback` when absent.
    pub fn rawParam(self: *const Self, index: usize, fallback: u16) u16 {
        // For the few operations where zero is meaningful rather than a
        // request for the default: `ESC[0J` erases forward, `ESC[0m` resets.
        if (index >= self.params.len) return fallback;
        return self.params[index];
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test "param and rawParam differ on absent and zero values" {
    const params = [_]u16{ 0, 7 };
    var csi = try mod.VtCsi.init('m', null, null, &params);
    defer csi.deinit();

    // Zero means "use the default" for most operations…
    try std.testing.expectEqual(@as(u16, 1), csi.param(0, 1));
    // …but a few need to see it as written.
    try std.testing.expectEqual(@as(u16, 0), csi.rawParam(0, 1));

    try std.testing.expectEqual(@as(u16, 7), csi.param(1, 1));
    try std.testing.expectEqual(@as(u16, 99), csi.param(5, 99));
    try std.testing.expectEqual(@as(u16, 99), csi.rawParam(5, 99));
}

test {
    log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });
    std.testing.refAllDecls(@This());
}
