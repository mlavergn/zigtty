const std = @import("std");
const log = std.log.scoped(.zigtty_vt_intermediate_escape);
const mod = @import("module.zig");

/// A decoded escape with an intermediate byte (`ESC ( 0`, `ESC # 8`).
///
/// The intermediate names the kind of function (ECMA-35): `(` and `)`
/// designate the G0 and G1 character sets, `#` is a line or screen
/// operation, and so on; the final byte says which one. Exposed, not acted
/// on: `VtDecoder` decides what a sequence is, never what it does.
pub const VtIntermediateEscape = struct {
    const Self = @This();

    /// The first intermediate byte (space through `/`). Any after it are dropped.
    intermediate: u8,
    /// The final byte (`0` through `~`).
    final: u8,

    /// Constructs a decoded escape.
    ///
    /// - `intermediate`: the first intermediate byte.
    /// - `final`: the final byte.
    /// - Returns: the escape.
    pub fn init(intermediate: u8, final: u8) !Self {
        const self = Self{ .intermediate = intermediate, .final = final };
        return self;
    }

    /// Releases nothing; an escape holds its bytes by value.
    ///
    /// - `self`: the escape.
    /// - Returns: nothing.
    pub fn deinit(self: *Self) void {
        _ = self;
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test "an intermediate escape carries both of its bytes" {
    log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });
    var escape = try mod.VtIntermediateEscape.init('(', '0');
    defer escape.deinit();
    try std.testing.expectEqual(@as(u8, '('), escape.intermediate);
    try std.testing.expectEqual(@as(u8, '0'), escape.final);
}
