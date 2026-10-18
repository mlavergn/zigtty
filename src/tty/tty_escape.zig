const std = @import("std");
const log = std.log.scoped(.zigtty_tty_escape);
const mod = @import("module.zig");

/// Typed input after the detach sequence has been taken out.
pub const EscapedInput = struct {
    const Self = @This();

    /// What to send to the shell, borrowed from the caller's buffer.
    bytes: []const u8,
    /// The operator typed the detach sequence.
    detach: bool = false,
};

/// Watches typed input for `~.` at the start of a line, as `ssh` does.
///
/// `~` at the start of a line is held back until the next key: `.` detaches,
/// a second `~` sends one `~`, anything else sends both.
pub const TtyEscape = struct {
    const Self = @This();

    /// The last key ended a line (or nothing has been typed yet).
    line_start: bool = true,
    /// A `~` at the start of a line is being held back.
    tilde: bool = false,

    /// Filters `input`.
    ///
    /// Parameters:
    /// - `self`: the filter.
    /// - `input`: what was typed.
    /// - `out`: room for at least `input.len + 1` bytes.
    ///
    /// Return: what to send, and whether to detach; bytes after a detach are
    /// dropped.
    pub fn feed(self: *Self, input: []const u8, out: []u8) EscapedInput {
        var length: usize = 0;
        for (input) |byte| {
            if (self.tilde) {
                self.tilde = false;
                if (byte == '.') {
                    log.debug("detach sequence typed", .{});
                    return .{ .bytes = out[0..length], .detach = true };
                }
                out[length] = '~';
                length += 1;
                if (byte == '~') {
                    self.line_start = false;
                    continue;
                }
            } else if (self.line_start and byte == '~') {
                self.tilde = true;
                continue;
            }
            out[length] = byte;
            length += 1;
            self.line_start = byte == '\r' or byte == '\n';
        }
        return .{ .bytes = out[0..length] };
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(TtyEscape);
}

test "tty escape detaches on tilde-dot at the start of a line" {
    var out: [64]u8 = undefined;

    var escape: mod.TtyEscape = .{};
    const first = escape.feed("~.", &out);
    try std.testing.expect(first.detach);
    try std.testing.expectEqualStrings("", first.bytes);

    escape = .{};
    const later = escape.feed("ls\r~.", &out);
    try std.testing.expect(later.detach);
    try std.testing.expectEqualStrings("ls\r", later.bytes);
}

test "tty escape passes tildes that are not an escape" {
    var out: [64]u8 = undefined;

    var escape: mod.TtyEscape = .{};
    // Mid-line: untouched.
    const mid = escape.feed("a~.b", &out);
    try std.testing.expect(!mid.detach);
    try std.testing.expectEqualStrings("a~.b", mid.bytes);

    // `~~` sends one; `~x` sends both; split across reads too.
    escape = .{};
    try std.testing.expectEqualStrings("\r~", escape.feed("\r~~", &out).bytes);
    escape = .{};
    try std.testing.expectEqualStrings("", escape.feed("~", &out).bytes);
    try std.testing.expectEqualStrings("~x", escape.feed("x", &out).bytes);
}
