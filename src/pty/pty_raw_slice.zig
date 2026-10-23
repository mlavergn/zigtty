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

    /// Frees `bytes`.
    allocator: std.mem.Allocator,
    /// The bytes; owned by the slice, freed by `deinit`.
    bytes: []u8,
    /// Total bytes the terminal had produced once these had been read.
    offset: usize,

    /// Bundles a run of bytes with the offset that follows it.
    ///
    /// Parameters:
    /// - `allocator`: the one `bytes` came from; stored, for `deinit`.
    /// - `bytes`: the run; ownership passes to the slice (an empty one need
    ///   not come from `allocator`).
    /// - `offset`: total bytes produced once the run was read.
    ///
    /// Return: the slice; the caller `deinit`s it.
    pub fn init(allocator: std.mem.Allocator, bytes: []u8, offset: usize) !Self {
        const self = Self{ .allocator = allocator, .bytes = bytes, .offset = offset };
        return self;
    }

    /// Frees the bytes.
    ///
    /// Parameters:
    /// - `self`: the slice; invalid afterwards.
    ///
    /// Return: nothing.
    pub fn deinit(self: *Self) void {
        self.allocator.free(self.bytes);
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test "a slice carries its bytes and the offset after them" {
    const allocator = std.testing.allocator;
    // Owned by the slice from here; the testing allocator reports a leak if
    // `deinit` does not free it.
    var slice = try mod.PtyRawSlice.init(allocator, try allocator.dupe(u8, "abc"), 10);
    defer slice.deinit();
    try std.testing.expectEqualStrings("abc", slice.bytes);
    try std.testing.expectEqual(@as(usize, 10), slice.offset);
}

test {
    log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });
    std.testing.refAllDecls(@This());
}
