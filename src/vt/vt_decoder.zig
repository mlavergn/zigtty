const std = @import("std");
const log = std.log.scoped(.zigtty_vt_decoder);
const mod = @import("module.zig");

/// Where the scanner is in a sequence.
const VtDecoderState = enum {
    ground,
    /// After ESC.
    escape,
    /// After ESC and an intermediate byte (`ESC (`), until the final byte.
    escapeIntermediate,
    csi,
    osc,
    /// After an ESC inside an OSC: ST, or another escape, which ends the OSC
    /// as well.
    oscEscape,
    /// Inside a DCS, SOS, PM or APC string, which runs to ST.
    string,
    /// After an ESC inside such a string.
    stringEscape,
};

/// Incremental decoder for terminal output.
///
/// Reach for this to capture a terminal exchange and re-present it somewhere
/// a terminal cannot go — a web page, a transcript, a structured log. It
/// reports what the stream *asked for* and leaves the consumer to decide what
/// that means, which is what distinguishes it from an emulator: there is no
/// screen, and no opinion about one. `VtScreen` is the screen.
///
/// Feed it whatever chunks arrive, including ones that split a sequence in
/// half; the decoder resumes correctly across calls.
///
/// An escape with an intermediate byte (`ESC ( 0`, a character-set
/// designation) is reported with its first intermediate and its final byte;
/// SO and SI, which pick the character set, are reported too. The DCS, SOS,
/// PM and APC strings (`ESC P` … `ESC \`: terminal queries, graphics) are
/// consumed whole and reported as nothing. A CSI parameter's colon
/// sub-parameters (`ESC[4:3m`, `ESC[38:2:255:0:0m`) are dropped: the
/// parameter before them is kept.
///
/// Allocation-free. Events borrow their bytes and are valid only for the
/// duration of the callback, so anything retained must be copied.
pub const VtDecoder = struct {
    const Self = @This();

    /// Parameters kept per sequence. Real-world CSI sequences use a handful;
    /// the excess is parsed and dropped rather than desynchronising the stream.
    pub const max_params = 16;

    /// Cap on a retained OSC payload. Longer ones are truncated, never grown.
    pub const max_osc_payload = 1024;

    state: VtDecoderState = .ground,
    params: [max_params]u16 = @splat(0),
    param_count: usize = 0,
    /// Accumulator for the parameter currently being read.
    param_value: u32 = 0,
    /// Distinguishes `ESC[m` (no parameters) from `ESC[0m` (one zero).
    param_started: bool = false,
    /// Inside a parameter's colon sub-parameters, which are dropped.
    in_sub_param: bool = false,
    private: ?u8 = null,
    intermediate: ?u8 = null,
    osc_buffer: [max_osc_payload]u8 = @splat(0),
    osc_len: usize = 0,
    /// Set when an OSC payload overflowed, so the truncation can be logged once.
    osc_truncated: bool = false,

    /// Constructs a decoder in its initial state.
    ///
    /// - Returns: the decoder.
    pub fn init() !Self {
        log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });

        const self = Self{};
        return self;
    }

    /// Releases nothing; the decoder is allocation-free.
    ///
    /// - `self`: the decoder.
    /// - Returns: nothing.
    pub fn deinit(self: *Self) void {
        _ = self;
    }

    /// Feeds a chunk of terminal output, emitting one event per decoded item.
    ///
    /// - `self`: the decoder, whose state carries across calls.
    /// - `bytes`: the chunk to decode; may end mid-sequence.
    /// - `context`: opaque value forwarded to `emit`.
    /// - `emit`: receives each decoded event in stream order; events borrow their bytes.
    /// - Returns: nothing; propagates whatever `emit` returns.
    pub fn decode(self: *Self, bytes: []const u8, context: anytype, comptime emit: fn (@TypeOf(context), mod.VtEvent) std.mem.Allocator.Error!void) std.mem.Allocator.Error!void {
        var index: usize = 0;
        while (index < bytes.len) {
            switch (self.state) {
                .ground => {
                    // Take the longest printable run in one go.
                    const start = index;
                    while (index < bytes.len and isPrintable(bytes[index])) index += 1;
                    if (index > start) {
                        try emit(context, .{ .text = bytes[start..index] });
                        continue;
                    }
                    try self.decodeControl(bytes[index], context, emit);
                    index += 1;
                },
                .escape => {
                    self.resetSequence();
                    switch (bytes[index]) {
                        '[' => self.state = .csi,
                        ']' => self.state = .osc,
                        // DCS, SOS, PM, APC: a string that runs to ST.
                        'P', 'X', '^', '_' => self.state = .string,
                        // A second ESC starts the sequence over.
                        0x1b => {},
                        ' '...'/' => |byte| {
                            self.intermediate = byte;
                            self.state = .escapeIntermediate;
                        },
                        else => |byte| {
                            self.state = .ground;
                            try emit(context, .{ .escape = byte });
                        },
                    }
                    index += 1;
                },
                .escapeIntermediate => {
                    switch (bytes[index]) {
                        // More intermediates: the first names the function.
                        ' '...'/' => {},
                        0x1b => self.state = .escape,
                        '0'...'~' => |byte| {
                            self.state = .ground;
                            try emit(context, .{ .intermediateEscape = try mod.VtIntermediateEscape.init(self.intermediate.?, byte) });
                        },
                        // A malformed sequence ends here, and its last byte
                        // is not text.
                        else => self.state = .ground,
                    }
                    index += 1;
                },
                .csi => {
                    // ESC abandons the sequence and starts a new one, rather
                    // than being swallowed with it.
                    if (bytes[index] == 0x1b) {
                        self.state = .escape;
                    } else {
                        const done = self.decodeCsiByte(bytes[index], context, emit) catch |err| {
                            // The sequence ended at this byte even though its
                            // consumer failed, so the next write starts afresh
                            // rather than as more of it.
                            self.state = .ground;
                            return err;
                        };
                        if (done) self.state = .ground;
                    }
                    index += 1;
                },
                .osc => {
                    switch (bytes[index]) {
                        // BEL terminates an OSC.
                        0x07 => {
                            self.state = .ground;
                            try self.emitOsc(context, emit);
                        },
                        // ESC may begin the ST terminator.
                        0x1b => self.state = .oscEscape,
                        // CAN and SUB cancel the OSC.
                        0x18, 0x1a => self.state = .ground,
                        else => |byte| self.appendOsc(byte),
                    }
                    index += 1;
                },
                .oscEscape => {
                    if (bytes[index] == '\\') {
                        // ST: ESC \ closes the OSC.
                        self.state = .ground;
                        index += 1;
                    } else {
                        // Any other escape ends the OSC too, rather than
                        // swallowing the stream until a BEL, and is decoded
                        // as itself: the byte is read again in `.escape`.
                        self.state = .escape;
                    }
                    try self.emitOsc(context, emit);
                },
                .string => {
                    switch (bytes[index]) {
                        0x1b => self.state = .stringEscape,
                        // CAN and SUB cancel the string.
                        0x18, 0x1a => self.state = .ground,
                        else => {},
                    }
                    index += 1;
                },
                .stringEscape => {
                    if (bytes[index] == '\\') {
                        // ST closes the string.
                        self.state = .ground;
                        index += 1;
                    } else {
                        // Any other escape ends the string and is decoded as
                        // itself: the byte is read again in `.escape`.
                        self.state = .escape;
                    }
                },
            }
        }
    }

    /// Returns the decoder to its initial state, discarding any half-consumed sequence.
    ///
    /// - `self`: the decoder to reset.
    /// - Returns: nothing.
    pub fn reset(self: *Self) void {
        self.state = .ground;
        self.resetSequence();
    }

    /// Emits the event for a C0 control byte, or begins an escape sequence.
    ///
    /// - `self`: the decoder.
    /// - `byte`: the control byte.
    /// - `context`: value forwarded to `emit`.
    /// - `emit`: receives the decoded event.
    /// - Returns: nothing; propagates whatever `emit` returns.
    fn decodeControl(self: *Self, byte: u8, context: anytype, comptime emit: fn (@TypeOf(context), mod.VtEvent) std.mem.Allocator.Error!void) std.mem.Allocator.Error!void {
        switch (byte) {
            0x1b => self.state = .escape,
            '\n' => try emit(context, .lineFeed),
            '\r' => try emit(context, .carriageReturn),
            0x08 => try emit(context, .backspace),
            '\t' => try emit(context, .tab),
            0x07 => try emit(context, .bell),
            0x0e => try emit(context, .shiftOut),
            0x0f => try emit(context, .shiftIn),
            // Every other C0 byte is dropped: nothing downstream can use it and
            // passing it through would corrupt the text.
            else => {},
        }
    }

    /// Consumes one byte of a CSI sequence, emitting the sequence when it completes.
    ///
    /// - `self`: the decoder.
    /// - `byte`: the next byte of the sequence.
    /// - `context`: value forwarded to `emit`.
    /// - `emit`: receives the completed sequence.
    /// - Returns: true when the sequence is complete or aborted; propagates whatever `emit` returns.
    fn decodeCsiByte(self: *Self, byte: u8, context: anytype, comptime emit: fn (@TypeOf(context), mod.VtEvent) std.mem.Allocator.Error!void) std.mem.Allocator.Error!bool {
        switch (byte) {
            '0'...'9' => {
                if (self.in_sub_param) return false;
                self.param_value = self.param_value *| 10 +| (byte - '0');
                self.param_started = true;
                return false;
            },
            ';' => {
                // A parameter with sub-parameters was kept at its colon.
                if (self.in_sub_param) {
                    self.in_sub_param = false;
                } else {
                    self.pushParam();
                }
                return false;
            },
            // Sub-parameters: the parameter so far is kept, the rest dropped.
            ':' => {
                if (!self.in_sub_param) {
                    self.pushParam();
                    self.in_sub_param = true;
                }
                return false;
            },
            // Private markers only legal before any parameter.
            '?', '<', '=', '>' => {
                if (!self.param_started and self.param_count == 0) self.private = byte;
                return false;
            },
            ' '...'/' => {
                self.intermediate = byte;
                return false;
            },
            '@'...'~' => {
                if (self.param_started) self.pushParam();
                try emit(context, .{ .csi = try mod.VtCsi.init(byte, self.private, self.intermediate, self.params[0..self.param_count]) });
                return true;
            },
            // Anything else aborts the sequence rather than consuming the
            // stream: a malformed escape should cost one sequence, not the
            // rest of the session.
            else => return true,
        }
    }

    /// Commits the parameter under construction.
    ///
    /// - `self`: the decoder.
    /// - Returns: nothing.
    fn pushParam(self: *Self) void {
        if (self.param_count < max_params) {
            self.params[self.param_count] = std.math.lossyCast(u16, self.param_value);
            self.param_count += 1;
        }
        self.param_value = 0;
        self.param_started = false;
    }

    /// Appends a byte to the OSC payload, truncating at `max_osc_payload`.
    ///
    /// - `self`: the decoder.
    /// - `byte`: the payload byte to retain.
    /// - Returns: nothing.
    fn appendOsc(self: *Self, byte: u8) void {
        if (self.osc_len < self.osc_buffer.len) {
            self.osc_buffer[self.osc_len] = byte;
            self.osc_len += 1;
        } else if (!self.osc_truncated) {
            self.osc_truncated = true;
            log.debug("OSC payload exceeded {d} bytes; truncating", .{max_osc_payload});
        }
    }

    /// Emits the collected OSC with its leading numeric command split off.
    ///
    /// - `self`: the decoder.
    /// - `context`: value forwarded to `emit`.
    /// - `emit`: receives the completed command.
    /// - Returns: nothing; propagates whatever `emit` returns.
    fn emitOsc(self: *Self, context: anytype, comptime emit: fn (@TypeOf(context), mod.VtEvent) std.mem.Allocator.Error!void) std.mem.Allocator.Error!void {
        const payload = self.osc_buffer[0..self.osc_len];

        var command: ?u16 = null;
        var rest = payload;
        if (std.mem.findScalar(u8, payload, ';')) |separator| {
            if (std.fmt.parseInt(u16, payload[0..separator], 10)) |value| {
                command = value;
                rest = payload[separator + 1 ..];
            } else |_| {}
        }

        try emit(context, .{ .osc = try mod.VtOsc.init(command, rest) });
        self.resetSequence();
    }

    /// Clears per-sequence state, leaving the scanner state alone.
    ///
    /// - `self`: the decoder.
    /// - Returns: nothing.
    fn resetSequence(self: *Self) void {
        self.param_count = 0;
        self.param_value = 0;
        self.param_started = false;
        self.in_sub_param = false;
        self.private = null;
        self.intermediate = null;
        self.osc_len = 0;
        self.osc_truncated = false;
    }

    /// Reports whether a byte belongs in a text run.
    ///
    /// - `byte`: the byte to classify.
    /// - Returns: true when the byte belongs in a text run.
    fn isPrintable(byte: u8) bool {
        // Includes UTF-8 lead and continuation bytes: the decoder works in
        // bytes, so multi-byte characters pass through untouched.
        return byte >= 0x20 and byte != 0x7f;
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

/// Collects events into a readable form so tests can assert on a whole stream.
const TestRecorder = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    items: std.ArrayList([]u8) = .empty,

    /// Constructs an empty recorder.
    ///
    /// - `allocator`: owns every recorded item; must outlive the recorder.
    /// - Returns: the recorder.
    fn init(allocator: std.mem.Allocator) Self {
        return Self{ .allocator = allocator };
    }

    /// Frees every recorded item.
    ///
    /// - `self`: the recorder.
    /// - Returns: nothing.
    fn deinit(self: *Self) void {
        for (self.items.items) |item| self.allocator.free(item);
        self.items.deinit(self.allocator);
    }

    /// Records one event in readable form; the decoder's `emit` callback.
    ///
    /// - `self`: the recorder.
    /// - `event`: the decoded event.
    /// - Returns: nothing; `error.OutOfMemory`.
    fn record(self: *Self, event: mod.VtEvent) std.mem.Allocator.Error!void {
        return self.recordInner(event) catch error.OutOfMemory;
    }

    /// Records one event; `record` maps its failures.
    ///
    /// - `self`: the recorder.
    /// - `event`: the decoded event.
    /// - Returns: nothing; propagates allocation and writer failures.
    fn recordInner(self: *Self, event: mod.VtEvent) !void {
        // Coalesce adjacent text, so a trace reflects what was decoded rather
        // than how the input happened to be chunked.
        if (event == .text and self.items.items.len > 0) {
            const last = self.items.items[self.items.items.len - 1];
            if (std.mem.startsWith(u8, last, "text:")) {
                const merged = try std.mem.concat(self.allocator, u8, &.{ last, event.text });
                self.allocator.free(last);
                self.items.items[self.items.items.len - 1] = merged;
                return;
            }
        }

        const rendered = switch (event) {
            .text => |text| try self.allocator.print("text:{s}", .{text}),
            .lineFeed => try self.allocator.dupe(u8, "lf"),
            .carriageReturn => try self.allocator.dupe(u8, "cr"),
            .backspace => try self.allocator.dupe(u8, "bs"),
            .tab => try self.allocator.dupe(u8, "tab"),
            .bell => try self.allocator.dupe(u8, "bell"),
            .shiftOut => try self.allocator.dupe(u8, "so"),
            .shiftIn => try self.allocator.dupe(u8, "si"),
            .escape => |byte| try self.allocator.print("esc:{c}", .{byte}),
            .intermediateEscape => |escape| try self.allocator.print("esc:{c}{c}", .{ escape.intermediate, escape.final }),
            .osc => |osc| try self.allocator.print("osc:{?d}:{s}", .{ osc.command, osc.payload }),
            .csi => |csi| blk: {
                var buffer: std.Io.Writer.Allocating = .init(self.allocator);
                defer buffer.deinit();
                try buffer.writer.print("csi:{c}", .{csi.final});
                if (csi.private) |marker| try buffer.writer.print(":private={c}", .{marker});
                for (csi.params) |value| try buffer.writer.print(":{d}", .{value});
                break :blk try self.allocator.dupe(u8, buffer.written());
            },
        };
        try self.items.append(self.allocator, rendered);
    }

    /// Joins the recorded items with spaces.
    ///
    /// - `self`: the recorder.
    /// - Returns: the joined trace, caller-owned via `self.allocator`; propagates allocation failure.
    fn joined(self: *const Self) ![]u8 {
        return std.mem.join(self.allocator, " ", self.items.items);
    }
};

/// Decodes `input` in one call and renders the event trace.
///
/// - `allocator`: owns the returned trace.
/// - `input`: the bytes to decode.
/// - Returns: the space-separated trace, caller-owned; propagates allocation failure.
fn traceOwned(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var recorder = TestRecorder.init(allocator);
    defer recorder.deinit();

    var decoder = try mod.VtDecoder.init();
    defer decoder.deinit();
    try decoder.decode(input, &recorder, TestRecorder.record);
    return recorder.joined();
}

/// Decodes `input` one byte per call and renders the event trace.
///
/// - `allocator`: owns the returned trace.
/// - `input`: the bytes to decode.
/// - Returns: the space-separated trace, caller-owned; propagates allocation failure.
fn traceByteByByteOwned(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var recorder = TestRecorder.init(allocator);
    defer recorder.deinit();

    var decoder = try mod.VtDecoder.init();
    defer decoder.deinit();
    for (input) |byte| {
        try decoder.decode(&[_]u8{byte}, &recorder, TestRecorder.record);
    }
    return recorder.joined();
}

test "plain text decodes as a single run" {
    const result = try traceOwned(std.testing.allocator, "hello world");
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings("text:hello world", result);
}

test "C0 controls decode to their own events" {
    const result = try traceOwned(std.testing.allocator, "a\r\nb\tc\x08\x07");
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings("text:a cr lf text:b tab text:c bs bell", result);
}

test "unassigned C0 bytes are dropped rather than emitted as text" {
    // They vanish entirely, leaving the surrounding text contiguous — passing
    // them through would corrupt whatever consumes the decoded stream.
    const result = try traceOwned(std.testing.allocator, "a\x00\x01b");
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings("text:ab", result);
}

test "CSI parameters decode in order" {
    const result = try traceOwned(std.testing.allocator, "\x1b[1;31m\x1b[2J");
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings("csi:m:1:31 csi:J:2", result);
}

test "a bare CSI carries no parameters" {
    const result = try traceOwned(std.testing.allocator, "\x1b[H");
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings("csi:H", result);
}

test "an explicit zero parameter is preserved" {
    // ESC[0m and ESC[m mean the same to a terminal, but they are different
    // sequences and a decoder must not conflate them.
    const result = try traceOwned(std.testing.allocator, "\x1b[0m");
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings("csi:m:0", result);
}

test "private markers decode separately from parameters" {
    const result = try traceOwned(std.testing.allocator, "\x1b[?25l");
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings("csi:l:private=?:25", result);
}

test "OSC splits its command from the payload" {
    const result = try traceOwned(std.testing.allocator, "\x1b]0;window title\x07");
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings("osc:0:window title", result);
}

test "OSC accepts the ST terminator as well as BEL" {
    const result = try traceOwned(std.testing.allocator, "\x1b]2;title\x1b\\rest");
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings("osc:2:title text:rest", result);
}

test "an escape inside an OSC ends it and decodes as itself" {
    const result = try traceOwned(std.testing.allocator, "\x1b]0;t\x1b[2Jhello");
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings("osc:0:t csi:J:2 text:hello", result);
}

test "CAN and SUB cancel an OSC" {
    const result = try traceOwned(std.testing.allocator, "\x1b]0;t\x18hello\x1b]2;u\x1aworld");
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings("text:helloworld", result);
}

test "two-byte escapes decode as themselves" {
    const result = try traceOwned(std.testing.allocator, "\x1bc\x1b7");
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings("esc:c esc:7", result);
}

test "a sequence split across chunks decodes identically" {
    // The bug this prevents: an ESC[6G cut in half surfaced as literal "6G".
    const input = "before\x1b[6Gafter\x1b]0;title\x07end";

    const whole = try traceOwned(std.testing.allocator, input);
    defer std.testing.allocator.free(whole);
    const split = try traceByteByByteOwned(std.testing.allocator, input);
    defer std.testing.allocator.free(split);

    try std.testing.expectEqualStrings(whole, split);
    try std.testing.expect(std.mem.find(u8, split, "text:6G") == null);
}

test "excess parameters do not desynchronise the stream" {
    const allocator = std.testing.allocator;
    var input: std.Io.Writer.Allocating = .init(allocator);
    defer input.deinit();

    try input.writer.writeAll("\x1b[");
    for (0..mod.VtDecoder.max_params + 8) |i| {
        if (i > 0) try input.writer.writeAll(";");
        try input.writer.print("{d}", .{i + 1});
    }
    try input.writer.writeAll("mtail");

    const result = try traceOwned(allocator, input.written());
    defer allocator.free(result);
    try std.testing.expect(std.mem.endsWith(u8, result, "text:tail"));
}

test "a malformed sequence costs one sequence, not the stream" {
    // The NUL aborts the CSI. Everything after it, including the 'm' that
    // would have been the final byte, is ordinary text again — the stream
    // resynchronises immediately instead of being swallowed.
    const result = try traceOwned(std.testing.allocator, "\x1b[1\x00mrecovered");
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings("text:mrecovered", result);
}

test "an escape with an intermediate byte decodes whole, as itself" {
    // `tput sgr0` for xterm: its `B` must not surface as text.
    const result = try traceOwned(std.testing.allocator, "\x1b(B\x1b[mhello\x1b#8x\x1b$(Cy");
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings("esc:(B csi:m text:hello esc:#8 text:x esc:$C text:y", result);
}

test "shift out and shift in decode to their own events" {
    const result = try traceOwned(std.testing.allocator, "\x1b)0a\x0eq\x0fb");
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings("esc:)0 text:a so text:q si text:b", result);
}

test "colon sub-parameters keep the parameter before them" {
    const result = try traceOwned(std.testing.allocator, "\x1b[4:3mA\x1b[38:2:255:0:0;1mB\x1b[0m");
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings("csi:m:4 text:A csi:m:38:1 text:B csi:m:0", result);
}

test "DCS, APC, PM and SOS strings are consumed whole" {
    const result = try traceOwned(std.testing.allocator, "a\x1bP+q544e\x1b\\b\x1b_Gf=24;AAAA\x1b\\c\x1b^pm\x1b\\d\x1bXsos\x1b\\e");
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings("text:abcde", result);
}

test "an escape inside a string or a CSI starts a sequence of its own" {
    const result = try traceOwned(std.testing.allocator, "\x1bPdata\x1b[1mA\x1b[2\x1b[3mB");
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings("csi:m:1 text:A csi:m:3 text:B", result);
}

test "split sequences of every kind decode identically" {
    const input = "a\x1b(Bb\x1b[4:3mc\x1bPq\x1b\\d\x1b]0;t\x07e";
    const whole = try traceOwned(std.testing.allocator, input);
    defer std.testing.allocator.free(whole);
    const split = try traceByteByByteOwned(std.testing.allocator, input);
    defer std.testing.allocator.free(split);
    try std.testing.expectEqualStrings(whole, split);
    try std.testing.expectEqualStrings("text:a esc:(B text:b csi:m:4 text:cd osc:0:t text:e", whole);
}

test "UTF-8 passes through untouched" {
    const result = try traceOwned(std.testing.allocator, "caf\u{e9} \u{2713} \u{1f680}");
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings("text:caf\u{e9} \u{2713} \u{1f680}", result);
}

test "reset clears a half-consumed sequence" {
    var recorder = TestRecorder.init(std.testing.allocator);
    defer recorder.deinit();

    var decoder = try mod.VtDecoder.init();
    defer decoder.deinit();
    try decoder.decode("\x1b[12", &recorder, TestRecorder.record);
    decoder.reset();
    try decoder.decode("ok", &recorder, TestRecorder.record);

    const joined = try recorder.joined();
    defer std.testing.allocator.free(joined);
    try std.testing.expectEqualStrings("text:ok", joined);
}

test "a consumer that fails on a sequence leaves the decoder ready for the next" {
    var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = 0 });
    var refused = TestRecorder.init(failing.allocator());
    defer refused.deinit();
    var recorder = TestRecorder.init(std.testing.allocator);
    defer recorder.deinit();

    var decoder = try mod.VtDecoder.init();
    defer decoder.deinit();
    try std.testing.expectError(error.OutOfMemory, decoder.decode("\x1b[6n", &refused, TestRecorder.record));
    try decoder.decode("1;2Hok", &recorder, TestRecorder.record);

    const joined = try recorder.joined();
    defer std.testing.allocator.free(joined);
    try std.testing.expectEqualStrings("text:1;2Hok", joined);
}
