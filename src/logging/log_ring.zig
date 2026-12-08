const std = @import("std");
// Never called from `logFn` or `write`: a record logged while the ring is
// installed would re-enter the ring and deadlock on its own mutex.
const log = std.log.scoped(.zigtty_log_ring);
const mod = @import("module.zig");

/// One record as the ring kept it.
pub const LogRecord = struct {
    const Self = @This();

    /// The record's level.
    level: std.log.Level,
    /// `level(scope) message`, one line: cut at its first newline, and at
    /// `LogRing.record_len` bytes on a character boundary.
    text: []const u8,
};

/// Where `std.log` records go while something else owns stderr.
///
/// `std.log`'s default writes to stderr, which a full-screen terminal program
/// is painting (a record lands on top of the frame) and a windowed app has no
/// one reading. Point `std_options.logFn` at `LogRing.logFn` and `install` the
/// ring: until `uninstall`, records are kept here, the newest `capacity` of
/// them, for a log pane to draw (zigtui's `Session.runWith` takes a ring and
/// does both, and its `LogView` draws it). Otherwise they reach stderr as before.
///
/// To also send records elsewhere (a file log), write a `logFn` that does that
/// and then calls `LogRing.logFn`; one that treats stderr differently from the
/// ring (fewer levels) asks `LogRing.current` and calls `write` itself.
///
/// One ring is reachable from a file-scope pointer, because `std.Options.logFn`
/// takes no context. Keep the ring as a field of something that outlives its
/// installation, never in a frame arena.
///
/// The ring's lock is not re-entrant, and two calls run the caller's code
/// under it: `write` formats the record's arguments (their `format` methods
/// included), and `tail`/`tailBack` allocate with the caller's allocator.
/// Neither may log while this ring is installed: the record would come back
/// to the ring on the same thread and deadlock.
pub const LogRing = struct {
    const Self = @This();

    /// Records held before the oldest is overwritten.
    pub const capacity = 256;

    /// Longest record kept, in bytes. A longer one is cut rather than dropped:
    /// its head carries the level, the scope and the point of it.
    pub const record_len = 240;

    /// The ring `logFn` writes to, or null when none is installed.
    var installed: std.atomic.Value(?*Self) = .init(null);

    /// Guards the slots against the tasks that log concurrently.
    mutex: std.Io.Mutex = .init,
    /// Owns the slots.
    allocator: std.mem.Allocator,
    /// Held because `logFn` takes no context to receive one through.
    io: std.Io,
    /// `capacity * record_len` bytes, one fixed-width slot per record.
    storage: []u8,
    /// Bytes used in each slot.
    lengths: []u16,
    /// Each slot's level.
    levels: []std.log.Level,
    /// Slot the next record goes in.
    next: usize = 0,
    /// Records written, saturating at `capacity`.
    count: usize = 0,
    /// Records ever written, for a view scrolled back to hold its place.
    written: u64 = 0,

    /// Allocates an empty ring.
    ///
    /// - `allocator`: backs the slots; must outlive the ring.
    /// - `io`: IO for the slots' lock; must outlive the ring.
    /// - Returns: the empty ring; propagates allocation failures.
    pub fn init(allocator: std.mem.Allocator, io: std.Io) !Self {
        log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });
        const storage = try allocator.alloc(u8, capacity * record_len);
        errdefer allocator.free(storage);
        const lengths = try allocator.alloc(u16, capacity);
        errdefer allocator.free(lengths);
        const levels = try allocator.alloc(std.log.Level, capacity);
        @memset(lengths, 0);
        @memset(levels, .debug);
        const self = Self{ .allocator = allocator, .io = io, .storage = storage, .lengths = lengths, .levels = levels };
        return self;
    }

    /// Releases the slots.
    ///
    /// - `self`: the ring; must not be installed.
    pub fn deinit(self: *Self) void {
        std.debug.assert(installed.load(.acquire) != self);
        self.allocator.free(self.levels);
        self.allocator.free(self.lengths);
        self.allocator.free(self.storage);
    }

    /// Sends `logFn`'s records to this ring.
    ///
    /// - `self`: the ring; must outlive the matching `uninstall`.
    pub fn install(self: *Self) void {
        log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });
        installed.store(self, .release);
    }

    /// Sends `logFn`'s records back to stderr.
    pub fn uninstall() void {
        log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });
        installed.store(null, .release);
    }

    /// The installed ring, for a `logFn` of the owner's own.
    ///
    /// - Returns: the installed ring, or null when records go to stderr.
    pub fn current() ?*Self {
        return installed.load(.acquire);
    }

    /// Log function for `std_options`: the installed ring, else stderr.
    ///
    /// - `message_level`: the record's level.
    /// - `scope`: the record's scope.
    /// - `format`: the format string.
    /// - `args`: the format arguments.
    pub fn logFn(comptime message_level: std.log.Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) void {
        const ring = installed.load(.acquire) orelse return std.log.defaultLog(message_level, scope, format, args);
        ring.write(message_level, scope, format, args);
    }

    /// Adds one record, overwriting the oldest when the ring is full. An
    /// overlong record is cut, never dropped. The arguments are formatted
    /// under the ring's lock, so their `format` methods must not log.
    ///
    /// - `self`: the ring.
    /// - `message_level`: the record's level.
    /// - `scope`: the record's scope.
    /// - `format`: the format string.
    /// - `args`: the format arguments.
    pub fn write(self: *Self, comptime message_level: std.log.Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) void {
        // Uncancelable: a log call has no way to report a cancel, and the
        // lock is held only for a copy.
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        var writer: std.Io.Writer = .fixed(self.storage[self.next * record_len ..][0..record_len]);
        // The fixed writer fails only when the slot is full, and then keeps
        // what fit. Nothing can be logged about it without re-entering the ring.
        var full = false;
        writer.print("{s}({s}) ", .{ message_level.asText(), @tagName(scope) }) catch |err| switch (err) {
            error.WriteFailed => full = true,
        };
        writer.print(format, args) catch |err| switch (err) {
            error.WriteFailed => full = true,
        };

        self.lengths[self.next] = @intCast(keptLength(writer.buffered(), full));
        self.levels[self.next] = message_level;
        self.next = (self.next + 1) % capacity;
        if (self.count < capacity) self.count += 1;
        self.written +%= 1;
    }

    /// Counts the records the ring holds.
    ///
    /// - `self`: the ring.
    /// - Returns: how many, at most `capacity`.
    pub fn recordCount(self: *Self) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.count;
    }

    /// Counts the records ever written, including those overwritten since.
    ///
    /// - `self`: the ring.
    /// - Returns: how many; the difference between two calls is how many arrived between them.
    pub fn writtenCount(self: *Self) u64 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.written;
    }

    /// Copies the newest records out, oldest first.
    ///
    /// - `self`: the ring.
    /// - `allocator`: owns the records and their text; meant to be a frame
    ///   arena. It allocates under the ring's lock, so it must not log.
    /// - `max`: the most records to copy.
    /// - Returns: up to `max` records; propagates allocation failures.
    pub fn tail(self: *Self, allocator: std.mem.Allocator, max: usize) std.mem.Allocator.Error![]const LogRecord {
        return self.tailBack(allocator, max, 0);
    }

    /// Copies records out, oldest first, leaving out the newest `back`: a
    /// view scrolled back, which stops at the oldest.
    ///
    /// - `self`: the ring.
    /// - `allocator`: owns the records and their text; meant to be a frame
    ///   arena. It allocates under the ring's lock, so it must not log.
    /// - `max`: the most records to copy.
    /// - `back`: the newest records to leave out, fewer when that would leave fewer than `max`.
    /// - Returns: up to `max` records; propagates allocation failures.
    pub fn tailBack(self: *Self, allocator: std.mem.Allocator, max: usize, back: usize) std.mem.Allocator.Error![]const LogRecord {
        // A copy rather than a view: the ring keeps moving under a drawn frame.
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const shown = @min(max, self.count);
        const records = try allocator.alloc(LogRecord, shown);
        // An allocator that is not an arena gets back what was copied before
        // a copy failed.
        var copied: usize = 0;
        errdefer {
            for (records[0..copied]) |record| allocator.free(record.text);
            allocator.free(records);
        }
        const oldest = if (self.count < capacity) 0 else self.next;
        const skip = self.count - shown - @min(back, self.count - shown);
        for (records, 0..) |*record, i| {
            const slot = (oldest + skip + i) % capacity;
            record.* = .{
                .level = self.levels[slot],
                .text = try allocator.dupe(u8, self.storage[slot * record_len ..][0..self.lengths[slot]]),
            };
            copied += 1;
        }
        return records;
    }

    /// How much of a written record to keep.
    ///
    /// - `written`: the record as formatted into its slot.
    /// - `full`: whether the slot ran out of room.
    /// - Returns: the bytes to keep: up to the first newline, and never a
    ///   character cut in half by a full slot.
    fn keptLength(written: []const u8, full: bool) usize {
        // A newline would split one record across two rows.
        if (std.mem.findScalar(u8, written, '\n')) |at| return at;
        if (!full) return written.len;

        // Back up to the last character's first byte; drop the character if
        // the slot ended inside it.
        var start = written.len;
        while (start > 0 and written.len - start < 4) {
            start -= 1;
            if (written[start] & 0xC0 != 0x80) break;
        }
        if (start == written.len) return start;
        // A byte that cannot lead a character stands alone, and is kept.
        const need: usize = switch (written[start]) {
            0xC0...0xDF => 2,
            0xE0...0xEF => 3,
            0xF0...0xF7 => 4,
            else => 1,
        };
        return if (start + need > written.len) start else written.len;
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

/// The ring's records as one string, a line each.
///
/// - `allocator`: owns the result.
/// - `ring`: the ring.
/// - Returns: the text; propagates allocation failures.
fn joined(allocator: std.mem.Allocator, ring: *mod.LogRing) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    for (try ring.tail(allocator, mod.LogRing.capacity), 0..) |record, i| {
        if (i > 0) try text.append(allocator, '\n');
        try text.appendSlice(allocator, record.text);
    }
    return text.items;
}

test "a record carries its level and scope" {
    log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ring = try mod.LogRing.init(std.testing.allocator, std.testing.io);
    defer ring.deinit();

    ring.write(.warn, .zigtty_test, "the {s}", .{"message"});

    const records = try ring.tail(arena.allocator(), 10);
    try std.testing.expectEqual(1, records.len);
    try std.testing.expectEqual(std.log.Level.warn, records[0].level);
    try std.testing.expectEqualStrings("warning(zigtty_test) the message", records[0].text);
}

test "a record is cut at its first newline" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ring = try mod.LogRing.init(std.testing.allocator, std.testing.io);
    defer ring.deinit();

    ring.write(.info, .zigtty_test, "kept{s}", .{"\ndropped"});

    try std.testing.expectEqualStrings("info(zigtty_test) kept", try joined(arena.allocator(), &ring));
}

test "an overlong record is cut on a character boundary" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ring = try mod.LogRing.init(std.testing.allocator, std.testing.io);
    defer ring.deinit();

    // `info(zigtty_test) x` is 19 bytes, then 3-byte characters: the slot's
    // 240 bytes end two bytes into the 74th, which is dropped whole.
    const euros: [100][3]u8 = @splat("€".*);
    ring.write(.info, .zigtty_test, "x{s}", .{std.mem.sliceAsBytes(&euros)});

    const text = (try ring.tail(arena.allocator(), 1))[0].text;
    try std.testing.expect(std.unicode.utf8ValidateSlice(text));
    try std.testing.expectEqual(19 + 3 * 73, text.len);
}

test "the oldest record goes first, and order holds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ring = try mod.LogRing.init(std.testing.allocator, std.testing.io);
    defer ring.deinit();

    for (0..LogRing.capacity + 1) |i| ring.write(.info, .zigtty_test, "record {d}", .{i});

    const records = try ring.tail(arena.allocator(), mod.LogRing.capacity);
    try std.testing.expectEqual(mod.LogRing.capacity, records.len);
    try std.testing.expectEqualStrings("info(zigtty_test) record 1", records[0].text);
    try std.testing.expectEqualStrings("info(zigtty_test) record 256", records[records.len - 1].text);
}

test "a tail is the newest records, oldest first" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ring = try mod.LogRing.init(std.testing.allocator, std.testing.io);
    defer ring.deinit();

    for (0..5) |i| ring.write(.info, .zigtty_test, "record {d}", .{i});
    try std.testing.expectEqual(5, ring.recordCount());

    const records = try ring.tail(arena.allocator(), 2);
    try std.testing.expectEqual(2, records.len);
    try std.testing.expectEqualStrings("info(zigtty_test) record 3", records[0].text);
    try std.testing.expectEqualStrings("info(zigtty_test) record 4", records[1].text);
}

test "a tail back leaves out the newest, and stops at the oldest" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ring = try mod.LogRing.init(std.testing.allocator, std.testing.io);
    defer ring.deinit();

    for (0..LogRing.capacity + 4) |i| ring.write(.info, .zigtty_test, "record {d}", .{i});
    // Overwritten records still count as written.
    try std.testing.expectEqual(mod.LogRing.capacity + 4, ring.writtenCount());

    const back_two = try ring.tailBack(arena.allocator(), 2, 2);
    try std.testing.expectEqual(2, back_two.len);
    try std.testing.expectEqualStrings("info(zigtty_test) record 256", back_two[0].text);
    try std.testing.expectEqualStrings("info(zigtty_test) record 257", back_two[1].text);

    const too_far = try ring.tailBack(arena.allocator(), 2, 1000);
    try std.testing.expectEqualStrings("info(zigtty_test) record 4", too_far[0].text);
    try std.testing.expectEqualStrings("info(zigtty_test) record 5", too_far[1].text);
}

test "an empty ring has no records" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ring = try mod.LogRing.init(std.testing.allocator, std.testing.io);
    defer ring.deinit();

    try std.testing.expectEqual(0, (try ring.tail(arena.allocator(), 10)).len);
}

test "logFn writes to the installed ring only" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ring = try mod.LogRing.init(std.testing.allocator, std.testing.io);
    defer ring.deinit();

    ring.install();
    try std.testing.expectEqual(&ring, mod.LogRing.current().?);
    mod.LogRing.logFn(.info, .zigtty_test, "caught", .{});
    mod.LogRing.uninstall();
    try std.testing.expectEqual(null, mod.LogRing.current());

    try std.testing.expectEqualStrings("info(zigtty_test) caught", try joined(arena.allocator(), &ring));
}

test "a tail that cannot be copied whole leaks nothing" {
    var ring = try mod.LogRing.init(std.testing.allocator, std.testing.io);
    defer ring.deinit();

    for (0..3) |i| ring.write(.info, .zigtty_test, "record {d}", .{i});

    // The record list and the first two texts are allocated; the third fails.
    var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = 3 });
    try std.testing.expectError(error.OutOfMemory, ring.tail(failing.allocator(), 3));
}
