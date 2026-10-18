const std = @import("std");
const log = std.log.scoped(.zigtty_pty_raw_slice);
const mod = @import("module.zig");

/// A run of raw terminal bytes, and the offset that follows it.
///
/// The offset is returned rather than derived, because it is not always the
/// requested one plus the run's length: a reader that asks for bytes the ring
/// has already dropped is answered with the oldest it still holds, and has to
/// learn where that left it.
pub const PtyRawSlice = struct {
    const Self = @This();

    /// The bytes; owned by whoever asked for them.
    bytes: []u8,
    /// Total bytes the terminal had produced once these had been read.
    offset: usize,

    /// Bundles a run of bytes with the offset that follows it.
    ///
    /// Parameters:
    /// - `bytes`: the run; ownership passes to the slice's holder.
    /// - `offset`: total bytes produced once the run was read.
    ///
    /// Return: the slice.
    pub fn init(bytes: []u8, offset: usize) !Self {
        const self = Self{ .bytes = bytes, .offset = offset };
        return self;
    }

    /// Releases nothing; the holder frees `bytes` with the allocator it passed to `PtySession.rawSinceOwned`.
    ///
    /// Parameters:
    /// - `self`: the slice.
    ///
    /// Return: nothing.
    pub fn deinit(self: *Self) void {
        _ = self;
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test "a slice carries its bytes and the offset after them" {
    const allocator = std.testing.allocator;
    const bytes = try allocator.dupe(u8, "abc");
    defer allocator.free(bytes);

    var slice = try mod.PtyRawSlice.init(bytes, 10);
    defer slice.deinit();
    try std.testing.expectEqualStrings("abc", slice.bytes);
    try std.testing.expectEqual(@as(usize, 10), slice.offset);
}

test {
    log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });
    std.testing.refAllDecls(@This());
}
