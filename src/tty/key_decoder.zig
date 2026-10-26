const std = @import("std");
const log = std.log.scoped(.zigtty_key_decoder);
const mod = @import("module.zig");

/// The keys a line editor tells apart.
pub const Key = enum {
    char,
    tab,
    enter,
    backspace,
    ctrlC,
    ctrlD,
    up,
    down,
    left,
    right,
    wordLeft,
    wordRight,
    unknown,
};

/// One key, with the byte that produced it: the character for `.char` (a
/// byte of one: a UTF-8 character arrives as one `.char` per byte), the
/// control byte for `.tab`, `.enter`, `.backspace`, `.ctrlC`, `.ctrlD` and a
/// lone `.unknown`, ESC (0x1b) for an unknown escape sequence, and 0 for the keys
/// an escape sequence names.
pub const KeyEvent = struct {
    const Self = @This();

    key: Key,
    byte: u8,
};

/// How far into an escape sequence a `KeyDecoder` is.
const KeyDecoderState = enum {
    ground,
    escape,
    csi,
    /// After `ESC O`: SS3, which a terminal in application cursor mode
    /// sends for the arrows.
    ss3,
};

/// Turns typed bytes into keys, one byte at a time, so it works on input from
/// any source and however it is split.
///
/// Knows the arrows (ESC [ A to D, or ESC O A to D from a terminal in
/// application cursor mode), word motion as alt keys (ESC b, ESC f) and
/// as macOS's Option+Arrow (ESC [ 1 ; 3 C or D), and the control keys a line
/// editor needs. Any other escape sequence is `.unknown`; a CSI sequence
/// (ESC [) is read to its final byte, and an SS3 one (ESC O) to the byte
/// after it, so none of it turns into characters. An ESC that arrives
/// before a sequence is done ends it as `.unknown` and starts one of its own
/// (Option+Up with Option as Meta is ESC ESC [ A: `.unknown`, then `.up`),
/// and a control byte after an ESC, or inside a CSI or SS3 sequence, ends
/// it as the control key. A
/// lone ESC stays pending until the next byte; a reader that times out on it
/// calls `cancel`.
pub const KeyDecoder = struct {
    const Self = @This();

    const esc: u8 = 0x1b;
    /// Room for the parameters of the sequences it knows, with some spare.
    const max_params = 8;

    state: KeyDecoderState = .ground,
    /// A CSI sequence's parameter and intermediate bytes so far.
    params: [max_params]u8 = undefined,
    params_len: usize = 0,
    /// The parameters did not fit, so the sequence is not one it knows.
    params_overflow: bool = false,

    /// Takes the next byte.
    ///
    /// - `self`: the decoder.
    /// - `byte`: the byte typed.
    /// - Returns: the key it completes, or null while an escape sequence is
    ///   still arriving.
    pub fn feed(self: *Self, byte: u8) ?KeyEvent {
        switch (self.state) {
            .ground => {
                if (byte != esc) return classify(byte);
                self.state = .escape;
                return null;
            },
            .escape => {
                if (byte == esc) return unknown();
                self.state = .ground;
                // Esc, then a control key before the reader gave up on it
                // (Esc then Return): the key is kept, as inside a sequence.
                if (byte < 0x20) return classify(byte);
                switch (byte) {
                    'b' => return .{ .key = .wordLeft, .byte = 0 },
                    'f' => return .{ .key = .wordRight, .byte = 0 },
                    '[' => {
                        self.state = .csi;
                        self.params_len = 0;
                        self.params_overflow = false;
                        return null;
                    },
                    'O' => {
                        self.state = .ss3;
                        return null;
                    },
                    else => return unknown(),
                }
            },
            .ss3 => {
                if (byte == esc) return self.restart();
                self.state = .ground;
                if (byte < 0x20) return classify(byte);
                return csi(&.{}, byte);
            },
            .csi => {
                if (byte == esc) return self.restart();
                // A key typed before the sequence finished: the sequence is
                // dropped, the key kept.
                if (byte < 0x20) {
                    self.state = .ground;
                    return classify(byte);
                }
                // Parameter (0x30-0x3f) and intermediate (0x20-0x2f) bytes
                // run until a final byte (0x40-0x7e).
                if (byte >= 0x20 and byte <= 0x3f) {
                    if (self.params_len < max_params) {
                        self.params[self.params_len] = byte;
                        self.params_len += 1;
                    } else self.params_overflow = true;
                    return null;
                }
                self.state = .ground;
                if (self.params_overflow) return unknown();
                return csi(self.params[0..self.params_len], byte);
            },
        }
    }

    /// Whether an escape sequence has started and not finished.
    ///
    /// - `self`: the decoder.
    /// - Returns: true between an ESC and the byte that ends its sequence.
    pub fn pending(self: *const Self) bool {
        return self.state != .ground;
    }

    /// Gives up on an escape sequence that stopped arriving.
    ///
    /// - `self`: the decoder.
    /// - Returns: `.unknown` for the abandoned sequence, or null when none had
    ///   started.
    pub fn cancel(self: *Self) ?KeyEvent {
        if (!self.pending()) return null;
        log.debug("escape sequence cut short", .{});
        self.state = .ground;
        return unknown();
    }

    /// Ends the sequence under way as `.unknown`, an ESC having started
    /// another.
    ///
    /// - `self`: the decoder.
    /// - Returns: `.unknown`.
    fn restart(self: *Self) KeyEvent {
        self.state = .escape;
        return unknown();
    }

    /// Names a complete CSI sequence.
    ///
    /// - `params`: the bytes between `[` and the final byte.
    /// - `final`: the final byte.
    /// - Returns: the key, or `.unknown`.
    fn csi(params: []const u8, final: u8) KeyEvent {
        if (params.len == 0) return switch (final) {
            'A' => .{ .key = .up, .byte = 0 },
            'B' => .{ .key = .down, .byte = 0 },
            'C' => .{ .key = .right, .byte = 0 },
            'D' => .{ .key = .left, .byte = 0 },
            else => unknown(),
        };
        if (std.mem.eql(u8, params, "1;3")) return switch (final) {
            'C' => .{ .key = .wordRight, .byte = 0 },
            'D' => .{ .key = .wordLeft, .byte = 0 },
            else => unknown(),
        };
        return unknown();
    }

    /// Names a byte that is not part of an escape sequence.
    ///
    /// - `byte`: the byte.
    /// - Returns: the key.
    fn classify(byte: u8) KeyEvent {
        const key: Key = switch (byte) {
            '\t' => .tab,
            '\r', '\n' => .enter,
            127, 8 => .backspace,
            3 => .ctrlC,
            4 => .ctrlD,
            // UTF-8's bytes too: a line editor puts them together.
            0x20...0x7e, 0x80...0xff => .char,
            else => .unknown,
        };
        return .{ .key = key, .byte = byte };
    }

    /// An escape sequence that names no key.
    ///
    /// - Returns: `.unknown`.
    fn unknown() KeyEvent {
        return .{ .key = .unknown, .byte = esc };
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(KeyDecoder);
}

/// Feeds `bytes` and returns the keys they complete.
fn decodeAll(bytes: []const u8, keys: []mod.Key) []mod.Key {
    var decoder: mod.KeyDecoder = .{};
    var count: usize = 0;
    for (bytes) |byte| {
        const event = decoder.feed(byte) orelse continue;
        keys[count] = event.key;
        count += 1;
    }
    return keys[0..count];
}

test "key decoder names plain and control keys" {
    var keys: [8]mod.Key = undefined;
    try std.testing.expectEqualSlices(mod.Key, &.{ .char, .enter, .enter, .backspace, .backspace, .ctrlC, .ctrlD, .unknown }, decodeAll("a\r\n\x7f\x08\x03\x04\x01", &keys));

    var decoder: mod.KeyDecoder = .{};
    try std.testing.expectEqual(mod.KeyEvent{ .key = .char, .byte = 'q' }, decoder.feed('q').?);
}

test "key decoder passes tab and UTF-8 through" {
    var keys: [8]mod.Key = undefined;
    // Tab, then é (C3 A9): one `.char` per byte.
    try std.testing.expectEqualSlices(mod.Key, &.{ .tab, .char, .char, .char }, decodeAll("\t\xc3\xa9a", &keys));

    var decoder: mod.KeyDecoder = .{};
    try std.testing.expectEqual(mod.KeyEvent{ .key = .char, .byte = 0xc3 }, decoder.feed(0xc3).?);
}

test "key decoder names arrows and word motion" {
    var keys: [8]mod.Key = undefined;
    try std.testing.expectEqualSlices(mod.Key, &.{ .up, .down, .right, .left }, decodeAll("\x1b[A\x1b[B\x1b[C\x1b[D", &keys));
    try std.testing.expectEqualSlices(mod.Key, &.{ .wordLeft, .wordRight, .wordRight, .wordLeft }, decodeAll("\x1bb\x1bf\x1b[1;3C\x1b[1;3D", &keys));
    // Application cursor mode: SS3, its final byte not typed.
    try std.testing.expectEqualSlices(mod.Key, &.{ .up, .down, .right, .left, .char, .unknown, .char }, decodeAll("\x1bOA\x1bOB\x1bOC\x1bODx\x1bOPa", &keys));
}

test "key decoder starts over at an ESC that arrives before a sequence is done" {
    var keys: [8]mod.Key = undefined;
    // ESC ESC [ A (Option+Up as Meta), then ESC inside a CSI and an SS3
    // sequence: each abandoned one unknown, the next decoded whole.
    try std.testing.expectEqualSlices(mod.Key, &.{ .unknown, .up, .unknown, .down, .unknown, .left }, decodeAll("\x1b\x1b[A\x1b[1\x1b[B\x1bO\x1b[D", &keys));
    // A control key inside a CSI or SS3 sequence, or right after an ESC, is
    // kept; the sequence is dropped.
    try std.testing.expectEqualSlices(mod.Key, &.{ .enter, .char }, decodeAll("\x1b[1\ra", &keys));
    try std.testing.expectEqualSlices(mod.Key, &.{ .enter, .tab, .ctrlC }, decodeAll("\x1b\r\x1bO\t\x1b\x03", &keys));
}

test "key decoder reports unknown sequences and a cut-short escape" {
    var keys: [8]mod.Key = undefined;
    // ESC x, ESC [ Z, ESC [ 1 ; 5 C, ESC [ 3 ~, an overlong sequence: each
    // one unknown and wholly consumed, then `a` as itself.
    try std.testing.expectEqualSlices(mod.Key, &.{ .unknown, .unknown, .unknown, .unknown, .unknown, .char }, decodeAll("\x1bx\x1b[Z\x1b[1;5C\x1b[3~\x1b[1;2;3;4;5;6C" ++ "a", &keys));

    var decoder: mod.KeyDecoder = .{};
    try std.testing.expectEqual(@as(?mod.KeyEvent, null), decoder.cancel());
    try std.testing.expectEqual(@as(?mod.KeyEvent, null), decoder.feed(0x1b));
    try std.testing.expect(decoder.pending());
    try std.testing.expectEqual(mod.KeyEvent{ .key = .unknown, .byte = 0x1b }, decoder.cancel().?);
    try std.testing.expect(!decoder.pending());
}
