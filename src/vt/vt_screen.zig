const std = @import("std");
const log = std.log.scoped(.zigtty_vt_screen);
const mod = @import("module.zig");
const config = @import("config");

/// The part of the screen an erase applies to.
///
/// `ESC[J` and `ESC[K` share their parameter's meaning — 0 forward from the
/// cursor, 1 back to the start, 2 the whole thing — so they share this rather
/// than each reading the number again.
const EraseExtent = enum {
    const Self = @This();

    /// From the cursor to the end, cursor included.
    toEnd,
    /// From the start to the cursor, cursor included.
    toStart,
    /// The whole line, or the whole screen.
    all,

    /// Maps an erase sequence's raw parameter to an extent.
    ///
    /// - `value`: the raw parameter, zero included.
    /// - Returns: the extent; unrecognised values erase forward.
    fn fromParam(value: u16) Self {
        return switch (value) {
            1 => .toStart,
            2 => .all,
            else => .toEnd,
        };
    }
};

/// Which way rows move when a region scrolls.
const ScrollDirection = enum {
    const Self = @This();

    /// Rows move up; blank ones enter at the bottom (a line feed at the bottom margin).
    up,
    /// Rows move down; blank ones enter at the top (a reverse index at the top margin).
    down,
};

/// How many cells a character takes on a screen in `.terminal` mode, as
/// the programs writing to it count them (`wcwidth`): two for East Asian
/// wide and fullwidth characters and emoji, none for combining marks and
/// joiners, one for everything else.
const CharacterWidth = struct {
    const Self = @This();

    /// Characters two cells wide, as inclusive ranges in order.
    const wide = [_][2]u21{
        .{ 0x1100, 0x115F },   .{ 0x231A, 0x231B },   .{ 0x2329, 0x232A },   .{ 0x23E9, 0x23EC },
        .{ 0x23F0, 0x23F0 },   .{ 0x23F3, 0x23F3 },   .{ 0x25FD, 0x25FE },   .{ 0x2614, 0x2615 },
        .{ 0x2648, 0x2653 },   .{ 0x267F, 0x267F },   .{ 0x2693, 0x2693 },   .{ 0x26A1, 0x26A1 },
        .{ 0x26AA, 0x26AB },   .{ 0x26BD, 0x26BE },   .{ 0x26C4, 0x26C5 },   .{ 0x26CE, 0x26CE },
        .{ 0x26D4, 0x26D4 },   .{ 0x26EA, 0x26EA },   .{ 0x26F2, 0x26F3 },   .{ 0x26F5, 0x26F5 },
        .{ 0x26FA, 0x26FA },   .{ 0x26FD, 0x26FD },   .{ 0x2705, 0x2705 },   .{ 0x270A, 0x270B },
        .{ 0x2728, 0x2728 },   .{ 0x274C, 0x274C },   .{ 0x274E, 0x274E },   .{ 0x2753, 0x2755 },
        .{ 0x2757, 0x2757 },   .{ 0x2795, 0x2797 },   .{ 0x27B0, 0x27B0 },   .{ 0x27BF, 0x27BF },
        .{ 0x2B1B, 0x2B1C },   .{ 0x2B50, 0x2B50 },   .{ 0x2B55, 0x2B55 },   .{ 0x2E80, 0x303E },
        .{ 0x3041, 0x33FF },   .{ 0x3400, 0x4DBF },   .{ 0x4E00, 0x9FFF },   .{ 0xA000, 0xA4CF },
        .{ 0xA960, 0xA97F },   .{ 0xAC00, 0xD7A3 },   .{ 0xF900, 0xFAFF },   .{ 0xFE10, 0xFE19 },
        .{ 0xFE30, 0xFE6F },   .{ 0xFF00, 0xFF60 },   .{ 0xFFE0, 0xFFE6 },   .{ 0x16FE0, 0x16FE4 },
        .{ 0x17000, 0x18AFF }, .{ 0x1B000, 0x1B2FF }, .{ 0x1F004, 0x1F004 }, .{ 0x1F0CF, 0x1F0CF },
        .{ 0x1F18E, 0x1F18E }, .{ 0x1F191, 0x1F19A }, .{ 0x1F200, 0x1F251 }, .{ 0x1F300, 0x1F64F },
        .{ 0x1F680, 0x1F6FF }, .{ 0x1F7E0, 0x1F7EB }, .{ 0x1F900, 0x1F9FF }, .{ 0x1FA70, 0x1FAFF },
        .{ 0x20000, 0x2FFFD }, .{ 0x30000, 0x3FFFD },
    };

    /// Characters that take no cell of their own, as inclusive ranges in order.
    const zero = [_][2]u21{
        .{ 0x0300, 0x036F },   .{ 0x0483, 0x0489 }, .{ 0x0591, 0x05BD }, .{ 0x0610, 0x061A },
        .{ 0x064B, 0x065F },   .{ 0x200B, 0x200F }, .{ 0x2060, 0x2064 }, .{ 0x20D0, 0x20FF },
        .{ 0xFE00, 0xFE0F },   .{ 0xFE20, 0xFE2F }, .{ 0xFEFF, 0xFEFF }, .{ 0x1F3FB, 0x1F3FF },
        .{ 0xE0100, 0xE01EF },
    };

    /// The cells a character takes.
    ///
    /// - `codepoint`: the character.
    /// - Returns: 0, 1 or 2.
    fn of(codepoint: u21) u16 {
        if (codepoint < 0x300) return 1;
        if (Self.within(&Self.zero, codepoint)) return 0;
        if (codepoint >= 0x1100 and Self.within(&Self.wide, codepoint)) return 2;
        return 1;
    }

    /// Reports whether a character falls in one of a table's ranges.
    ///
    /// - `ranges`: inclusive ranges, in order.
    /// - `codepoint`: the character.
    /// - Returns: true when one range holds it.
    fn within(ranges: []const [2]u21, codepoint: u21) bool {
        var low: usize = 0;
        var high: usize = ranges.len;
        while (low < high) {
            const middle = (low + high) / 2;
            if (codepoint < ranges[middle][0]) {
                high = middle;
            } else if (codepoint > ranges[middle][1]) {
                low = middle + 1;
            } else return true;
        }
        return false;
    }
};

/// A character set G0 or G1 can be designated (`ESC ( F`, `ESC ) F`): what
/// a printed ASCII character draws as while that set is in use.
const CharacterSet = enum {
    const Self = @This();

    /// US ASCII (`B`): characters draw as themselves.
    ascii,
    /// DEC Special Graphics (`0`): the line-drawing set that ncurses draws
    /// boxes with (`lqqk` for `┌──┐`).
    decSpecialGraphics,
    /// United Kingdom (`A`): `#` draws as `£`.
    british,

    /// What DEC Special Graphics draws for `_` (0x5F) through `~` (0x7E).
    const dec_special_graphics = [_]u21{
        ' ',    0x25C6, 0x2592, 0x2409, 0x240C, 0x240D, 0x240A, 0x00B0,
        0x00B1, 0x2424, 0x240B, 0x2518, 0x2510, 0x250C, 0x2514, 0x253C,
        0x23BA, 0x23BB, 0x2500, 0x23BC, 0x23BD, 0x251C, 0x2524, 0x2534,
        0x252C, 0x2502, 0x2264, 0x2265, 0x03C0, 0x2260, 0x00A3, 0x00B7,
    };

    /// Maps a designation's final byte to the set it names.
    ///
    /// - `final`: the designation's final byte.
    /// - Returns: the set; any this does not draw is taken as ASCII.
    fn fromFinal(final: u8) Self {
        return switch (final) {
            '0' => .decSpecialGraphics,
            'A' => .british,
            else => .ascii,
        };
    }

    /// The character a printed character draws as in this set.
    ///
    /// - `self`: the set.
    /// - `codepoint`: the character printed.
    /// - Returns: the character to draw; anything past ASCII is itself.
    fn map(self: Self, codepoint: u21) u21 {
        return switch (self) {
            .ascii => codepoint,
            .decSpecialGraphics => if (codepoint >= 0x5f and codepoint <= 0x7e) Self.dec_special_graphics[codepoint - 0x5f] else codepoint,
            .british => if (codepoint == '#') 0x00A3 else codepoint,
        };
    }
};

/// One bit per column a screen can have.
const TabStopBits = std.bit_set.Static(VtScreen.max_dimension);

/// The columns a tab stops at: one every eight until a program sets its own
/// (HTS, `ESC H`) or clears them (TBC, `ESC[g`, `ESC[3g`).
const TabStops = struct {
    const Self = @This();

    /// Columns between the stops a screen starts with.
    const interval: u16 = 8;

    /// Whether a tab stops at each column.
    stops: TabStopBits = Self.defaults(),

    /// The stops a screen starts with: every `interval` columns, from the first.
    ///
    /// - Returns: the stops.
    fn defaults() TabStopBits {
        var stops: TabStopBits = .empty;
        var column: usize = interval;
        while (column < VtScreen.max_dimension) : (column += interval) stops.set(column);
        return stops;
    }

    /// Puts the default stops back from a column on: the columns a screen
    /// that gets wider gains.
    ///
    /// - `self`: the stops.
    /// - `from`: the first column to reset.
    fn resetFrom(self: *Self, from: u16) void {
        const fresh = Self.defaults();
        for (from..VtScreen.max_dimension) |column| self.stops.setValue(column, fresh.isSet(column));
    }

    /// Sets or clears the stop at a column.
    ///
    /// - `self`: the stops.
    /// - `column`: the column, from 0.
    /// - `on`: true to set it.
    fn setAt(self: *Self, column: u16, on: bool) void {
        self.stops.setValue(@min(column, VtScreen.max_dimension - 1), on);
    }

    /// Clears every stop.
    ///
    /// - `self`: the stops.
    fn clearAll(self: *Self) void {
        self.stops = .empty;
    }

    /// The first stop after a column, or the last column when there is none.
    ///
    /// - `self`: the stops.
    /// - `column`: the cursor's column.
    /// - `columns`: the screen's width.
    /// - Returns: the column a tab moves to.
    fn next(self: *const Self, column: u16, columns: u16) u16 {
        var candidate = column +| 1;
        while (candidate < columns) : (candidate += 1) {
            if (self.stops.isSet(candidate)) return candidate;
        }
        return columns - 1;
    }

    /// The last stop before a column, or the first column when there is none.
    ///
    /// - `self`: the stops.
    /// - `column`: the cursor's column.
    /// - Returns: the column a back tab moves to.
    fn previous(self: *const Self, column: u16) u16 {
        var candidate = column;
        while (candidate > 0) {
            candidate -= 1;
            if (self.stops.isSet(candidate)) return candidate;
        }
        return 0;
    }
};

/// A line kept after it scrolled off the top, as long as it was written.
const HistoryLine = struct {
    const Self = @This();

    /// The characters, owned by the screen's allocator.
    cells: []u21,
    /// Their renditions, as many as `cells`, owned likewise.
    styles: []mod.VtStyle,
};

/// A cursor stashed by DECSC (`ESC 7`), SCOSC (`ESC[s`) or mode 1049, with
/// what DECSC saves alongside it: the pen, the origin and autowrap modes, and
/// the character sets.
const SavedCursor = struct {
    const Self = @This();

    /// The row, from 0.
    row: u16 = 0,
    /// The column, from 0; may equal the width, as `VtScreen.cursor_column` may.
    column: u16 = 0,
    /// The rendition characters were being written with.
    pen: mod.VtStyle = .{},
    /// DECOM: whether rows counted from the scroll region's top.
    origin_mode: bool = false,
    /// DECAWM: whether a character past the last column wrapped.
    autowrap: bool = true,
    /// The sets designated as G0 and G1.
    charsets: [2]CharacterSet = @splat(.ascii),
    /// Whether G1 was in use (SO).
    shift_out: bool = false,

    /// Keeps the cursor on a screen of a new size.
    ///
    /// - `self`: the saved cursor.
    /// - `columns`, `rows`: the screen's new size.
    fn clamp(self: *Self, columns: u16, rows: u16) void {
        self.row = @min(self.row, rows - 1);
        self.column = @min(self.column, columns);
    }
};

/// The cursor's row of a screen, for the edits that stay inside it.
const CursorRow = struct {
    const Self = @This();

    /// The row's characters.
    cells: []u21,
    /// Their renditions, as many as `cells`.
    styles: []mod.VtStyle,
    /// The cursor's column; the last one after a deferred wrap.
    column: usize,
};

/// One character of a window title or working directory as it is kept
/// (`VtScreen.keepText`).
const KeptCharacter = struct {
    const Self = @This();

    /// The title's bytes it was read from.
    consumed: usize,
    /// What is kept of them: the character, nothing, or U+FFFD.
    bytes: []const u8,
};

/// A character grid painted by a terminal byte stream.
///
/// `VtDecoder` says what the stream asked for; this is the screen it was asking
/// about. The pair is the whole emulator: a stream that positions its cursor,
/// erases regions, and repaints in place cannot be understood without somewhere
/// to paint, and a linear transcript is not that — it has no second dimension,
/// so a repaint appends instead of replacing and text placed by column arrives
/// with its spacing gone.
///
/// Every cell keeps its character (`cells`) and the rendition it was
/// written with (`styles`: colours, bold, italic, underline, inverse, …), and
/// the screen keeps the modes a program sets (cursor visibility and shape,
/// application cursor keys, bracketed paste, mouse tracking) and its window
/// title. Those paint nothing, so a capture's text is the same with or
/// without them.
///
/// `init` gives a capture (`VtScreenMode.capture`): what is on screen now,
/// for reading a CLI's output. Two behaviours are deliberately not
/// implemented there, and a stream that uses them renders wrongly rather than
/// partially: the alternate screen buffer (`ESC[?1049h`), and scrolling
/// regions (`ESC[r`). `initWithOptions` with `.terminal` gives a screen a
/// person uses: both of those, origin and autowrap modes, double-width
/// characters, and replies to the queries programs wait on. Either may keep
/// a history of the lines scrolled off the top (`scrollback_limit`).
pub const VtScreen = struct {
    const Self = @This();

    /// What an unwritten cell holds.
    const blank: u21 = ' ';

    /// Substituted for a byte that is not valid UTF-8, so one bad byte costs one
    /// cell rather than desynchronising the rest of the run.
    const replacement: u21 = 0xFFFD;

    /// The most reply bytes held for a reader that never takes them.
    const max_reply_bytes: usize = 4096;

    /// Refuse a size beyond this on either axis. A resize arrives from outside
    /// the process, and the grid it asks for is allocated.
    pub const max_dimension: u16 = 1000;

    /// The most lines of history a screen keeps, whatever it asks for.
    pub const max_scrollback: u32 = 100_000;

    /// What the second cell of a double-width character holds (`.terminal`
    /// only): nothing of its own, the character before it drawn across both.
    pub const wide_continuation: u21 = 0;

    /// The longest window title kept (OSC 0 and 2), in bytes; a longer one
    /// is cut at a character boundary.
    pub const max_title: usize = 256;

    /// The longest working directory kept (OSC 7), in bytes; a longer one is
    /// cut at a character boundary.
    pub const max_working_directory: usize = 1024;

    // Grid
    /// Backs the grids, the history and the replies.
    allocator: std.mem.Allocator,
    /// What the screen models (`initWithOptions`).
    options: mod.VtScreenOptions = .{},
    /// Grid of `rows * columns` characters, row-major.
    cells: []u21,
    /// Each cell's rendition, parallel to `cells`.
    styles: []mod.VtStyle,
    /// Visible columns.
    columns: u16,
    /// Visible rows.
    rows: u16,
    /// `.terminal` only: the grid not shown, the main screen while the
    /// alternate one is up and the alternate one otherwise.
    other_cells: []u21 = &.{},
    /// The renditions of `other_cells`.
    other_styles: []mod.VtStyle = &.{},
    /// Whether the alternate screen is up (`.terminal` only).
    alternate: bool = false,

    // Cursor and pen
    /// The cursor's row, from 0.
    cursor_row: u16 = 0,
    /// May equal `columns`, which means the last column has been written and the
    /// next character wraps. A cursor *move* never leaves it there; only writing
    /// does, which is what makes the wrap happen on the next character rather
    /// than immediately — a line that exactly fills the screen must not push the
    /// next one down before anything is written to it.
    cursor_column: u16 = 0,
    /// The rendition characters are written with now (SGR).
    pen: mod.VtStyle = .{},
    /// The cursor and pen `ESC 7` (or mode 1049) stashed on the screen shown,
    /// restored by `ESC 8`.
    saved: SavedCursor = .{},
    /// The same for the screen not shown (`.terminal` only): each screen
    /// keeps its own, as xterm does, so a program that saves the cursor on
    /// the alternate screen does not move the shell's when it leaves.
    other_saved: SavedCursor = .{},
    /// The main screen's cursor row while the alternate one is up, so a
    /// resize keeps the main screen's prompt in view.
    main_cursor_row: u16 = 0,
    /// The character just written, for REP (`ESC[n b`); null once anything
    /// else (a control, another sequence) comes between.
    last_printed: ?u21 = null,
    /// The character sets designated as G0 (`ESC ( F`) and G1 (`ESC ) F`).
    charsets: [2]CharacterSet = @splat(.ascii),
    /// SO: printed characters come from G1 until SI.
    shift_out: bool = false,

    // Decoding
    /// Bytes of a character the previous run ended in the middle of. A run ends
    /// wherever the reader happened to stop, which is not necessarily on a
    /// character boundary.
    partial: [4]u8 = @splat(0),
    /// How many of `partial` are held.
    partial_len: u3 = 0,
    /// Incremental decoder; its state carries across writes.
    decoder: mod.VtDecoder = .{},

    // Modes
    /// The columns a tab stops at, shared by both screens.
    tab_stops: TabStops = .{},
    /// The scroll region's top row (`ESC[r`; `.terminal` only, else 0).
    scroll_top: u16 = 0,
    /// The scroll region's bottom row, inclusive (`.terminal` only, else the last row).
    scroll_bottom: u16 = 0,
    /// DECOM (mode 6): cursor rows count from the scroll region's top.
    origin_mode: bool = false,
    /// DECAWM (mode 7): a character past the last column wraps (`.terminal`
    /// only; a capture always wraps).
    autowrap: bool = true,
    /// IRM (mode 4): a character pushes the rest of its row right rather than
    /// replacing the one under the cursor.
    insert_mode: bool = false,
    /// DECCKM (mode 1): the arrow keys send `ESC O A` rather than `ESC [ A`.
    application_cursor: bool = false,
    /// DECKPAM (`ESC =`): the keypad sends application sequences.
    application_keypad: bool = false,
    /// DECTCEM (mode 25): whether the cursor is drawn.
    cursor_visible: bool = true,
    /// DECSCUSR (`ESC[n q`): the cursor's shape.
    cursor_shape: mod.VtCursorShape = .block,
    /// Mode 2004: pasted text is to be wrapped in `ESC[200~` … `ESC[201~`.
    bracketed_paste: bool = false,
    /// Modes 9, 1000, 1002, 1003: which mouse events the program wants.
    mouse_tracking: mod.VtMouseTracking = .off,
    /// Mode 1006: mouse events are reported as `ESC[<b;x;yM` rather than in bytes.
    mouse_sgr: bool = false,
    /// Mode 1004: focus changes are reported (`ESC[I`, `ESC[O`).
    focus_reporting: bool = false,
    /// DECSCNM (mode 5): the whole screen is drawn in reverse video.
    reverse_video: bool = false,
    /// Mode 1007: on the alternate screen, the wheel is to send the arrow
    /// keys (up and down) rather than scroll the history, unless the program
    /// tracks the mouse.
    alternate_scroll: bool = false,
    /// Mode 2026: the program is drawing a frame; hold the painting until it
    /// resets the mode, so a half-drawn frame is never shown. A front end
    /// should paint anyway after a short while (xterm-likes use about
    /// 150 ms), since a program that dies mid-frame never resets it.
    synchronized_output: bool = false,

    // Title, working directory and bell
    /// The window title's bytes (OSC 0 and 2), `title_length` of them.
    title_bytes: [max_title]u8 = @splat(0),
    /// How many of `title_bytes` hold the title.
    title_length: usize = 0,
    /// The working directory's bytes (OSC 7), `working_directory_length` of them.
    working_directory_bytes: [max_working_directory]u8 = @splat(0),
    /// How many of `working_directory_bytes` hold the working directory.
    working_directory_length: usize = 0,
    /// How many bells (BEL) have rung.
    bell_count: u32 = 0,

    // Replies
    /// Replies to the program's queries (`.terminal` only), oldest first,
    /// until `clearReplies`.
    reply_bytes: std.ArrayList(u8) = .empty,
    /// The foreground a colour query (OSC 10) is answered with.
    reply_foreground: [3]u8 = .{ 0xe5, 0xe5, 0xe5 },
    /// The background a colour query (OSC 11) is answered with.
    reply_background: [3]u8 = .{ 0x1e, 0x1e, 0x1e },

    // History
    /// The history ring, `scrollback_limit` slots.
    history: []HistoryLine = &.{},
    /// The ring slot of the oldest kept line.
    history_start: usize = 0,
    /// How many lines the history holds.
    history_count: usize = 0,
    /// How many lines have left the front of the history (pushed out when
    /// it was full, or cleared): `history_dropped + index` numbers a line
    /// (`line(index)`) the same way however many go after it, so a reader can
    /// keep hold of one (a selection) while output scrolls.
    history_dropped: u64 = 0,

    /// Creates a blank screen of the given size, for capturing output (`VtScreenMode.capture`).
    ///
    /// - `allocator`: backs the grid; must outlive the screen.
    /// - `columns`: visible columns; clamped to `1..max_dimension`.
    /// - `rows`: visible rows; clamped to `1..max_dimension`.
    /// - Returns: a blank screen; `error.OutOfMemory`.
    pub fn init(allocator: std.mem.Allocator, columns: u16, rows: u16) std.mem.Allocator.Error!Self {
        return Self.initWithOptions(allocator, columns, rows, .{});
    }

    /// Creates a blank screen of the given size that models what `options` asks for.
    ///
    /// - `allocator`: backs the grids, the history and the replies; must outlive the screen.
    /// - `columns`: visible columns; clamped to `1..max_dimension`.
    /// - `rows`: visible rows; clamped to `1..max_dimension`.
    /// - `options`: the mode and the history kept.
    /// - Returns: a blank screen; `error.OutOfMemory`.
    pub fn initWithOptions(allocator: std.mem.Allocator, columns: u16, rows: u16, options: mod.VtScreenOptions) std.mem.Allocator.Error!Self {
        log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });

        const width = std.math.clamp(columns, 1, max_dimension);
        const height = std.math.clamp(rows, 1, max_dimension);
        const limit = @min(options.scrollback_limit, max_scrollback);
        // A capture has no alternate screen.
        const other_columns: u16 = if (options.mode == .terminal) width else 0;

        // Built empty, then filled: `deinit` frees whatever was allocated
        // before a later allocation fails.
        var self = Self{
            .allocator = allocator,
            .cells = &.{},
            .styles = &.{},
            .columns = width,
            .rows = height,
            .options = .{ .mode = options.mode, .scrollback_limit = limit },
            .scroll_bottom = height - 1,
        };
        errdefer self.deinit();
        self.cells = try self.blankGrid(width, height);
        self.styles = try self.blankStyles(width, height);
        self.other_cells = try self.blankGrid(other_columns, height);
        self.other_styles = try self.blankStyles(other_columns, height);
        self.history = try self.allocator.alloc(HistoryLine, limit);
        return self;
    }

    /// Releases the grids, the history and the replies.
    ///
    /// - `self`: the screen to tear down.
    /// - Returns: nothing.
    pub fn deinit(self: *Self) void {
        self.clearHistory();
        self.allocator.free(self.history);
        self.reply_bytes.deinit(self.allocator);
        self.decoder.deinit();
        self.allocator.free(self.other_styles);
        self.allocator.free(self.other_cells);
        self.allocator.free(self.styles);
        self.allocator.free(self.cells);
    }

    /// Paints a chunk of terminal output onto the screen.
    ///
    /// - `self`: the screen to paint on.
    /// - `bytes`: raw terminal output; may split a sequence or character.
    /// - Returns: nothing; the error union is the decoder's callback type, and
    ///   nothing in it fails (a reply that cannot be queued is dropped).
    pub fn write(self: *Self, bytes: []const u8) std.mem.Allocator.Error!void {
        try self.decoder.decode(bytes, self, apply);
    }

    /// Changes the screen's size, keeping the top-left content that still fits.
    /// A terminal keeps each screen's cursor row instead when it gets
    /// shorter: the rows above it that no longer fit go up, the main
    /// screen's into the history, even while the alternate one is shown.
    ///
    /// - `self`: the screen to resize.
    /// - `columns`: new column count; clamped as in `init`.
    /// - `rows`: new row count; clamped as in `init`.
    /// - Returns: nothing; `error.OutOfMemory`, leaving the previous size intact.
    pub fn resize(self: *Self, columns: u16, rows: u16) std.mem.Allocator.Error!void {
        log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });

        const width = std.math.clamp(columns, 1, max_dimension);
        const height = std.math.clamp(rows, 1, max_dimension);
        if (width == self.columns and height == self.rows) return;
        const terminal = self.isTerminal();
        const other_columns: u16 = if (terminal) width else 0;

        // The top-left is kept because the program redraws after a resize
        // anyway; holding the old content only avoids a flash of blank screen.
        const cells = try self.blankGrid(width, height);
        errdefer self.allocator.free(cells);
        const styles = try self.blankStyles(width, height);
        errdefer self.allocator.free(styles);
        const other_cells = try self.blankGrid(other_columns, height);
        errdefer self.allocator.free(other_cells);
        const other_styles = try self.blankStyles(other_columns, height);

        // A terminal's prompt stays in view: the rows above it go up first.
        // Under a full-screen program the prompt is on the main screen, so
        // that one scrolls by its own cursor, into the history.
        if (terminal) {
            if (self.alternate) {
                self.swapScreens();
                self.alternate = false;
                self.main_cursor_row -= self.scrollIntoView(self.main_cursor_row, height);
                self.swapScreens();
                self.alternate = true;
            }
            self.cursor_row -= self.scrollIntoView(self.cursor_row, height);
        }

        const kept_rows = @min(self.rows, height);
        const kept_columns = @min(self.columns, width);
        for (0..kept_rows) |row| {
            const from = row * self.columns;
            // A double-width character the new right edge cuts goes whole.
            unsplitWide(self.cells[from..][0..self.columns], self.styles[from..][0..self.columns], kept_columns, .{});
            @memcpy(cells[row * width ..][0..kept_columns], self.cells[from..][0..kept_columns]);
            @memcpy(styles[row * width ..][0..kept_columns], self.styles[from..][0..kept_columns]);
            if (terminal) {
                unsplitWide(self.other_cells[from..][0..self.columns], self.other_styles[from..][0..self.columns], kept_columns, .{});
                @memcpy(other_cells[row * width ..][0..kept_columns], self.other_cells[from..][0..kept_columns]);
                @memcpy(other_styles[row * width ..][0..kept_columns], self.other_styles[from..][0..kept_columns]);
            }
        }

        self.allocator.free(self.other_styles);
        self.allocator.free(self.other_cells);
        self.allocator.free(self.styles);
        self.allocator.free(self.cells);
        self.cells = cells;
        self.styles = styles;
        self.other_cells = other_cells;
        self.other_styles = other_styles;
        if (width > self.columns) self.tab_stops.resetFrom(self.columns);
        self.columns = width;
        self.rows = height;
        self.cursor_row = @min(self.cursor_row, height - 1);
        self.cursor_column = @min(self.cursor_column, width);
        self.main_cursor_row = @min(self.main_cursor_row, height - 1);
        self.saved.clamp(width, height);
        self.other_saved.clamp(width, height);
        self.scroll_top = 0;
        self.scroll_bottom = height - 1;
        log.debug("screen resized to {d}x{d}", .{ width, height });
    }

    /// Renders the visible screen as text.
    ///
    /// - `self`: the screen to render.
    /// - `allocator`: owns the returned text.
    /// - Returns: `\n`-separated UTF-8 lines with trailing blanks trimmed, caller-owned; `error.OutOfMemory`.
    pub fn renderOwned(self: *const Self, allocator: std.mem.Allocator) std.mem.Allocator.Error![]u8 {
        return self.render(allocator) catch error.OutOfMemory;
    }

    /// Blanks the whole screen and homes the cursor.
    ///
    /// - `self`: the screen to clear.
    /// - Returns: nothing.
    pub fn clear(self: *Self) void {
        log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });

        @memset(self.cells, blank);
        @memset(self.styles, .{});
        self.cursor_row = 0;
        self.cursor_column = 0;
    }

    /// How many lines the history holds, oldest first before the visible rows.
    ///
    /// - `self`: the screen.
    /// - Returns: the count; 0 without a `scrollback_limit`.
    pub fn historyCount(self: *const Self) usize {
        return self.history_count;
    }

    /// How many lines `line` reaches: the history, then the visible rows.
    ///
    /// - `self`: the screen.
    /// - Returns: `historyCount() + rows`.
    pub fn lineCount(self: *const Self) usize {
        return self.history_count + self.rows;
    }

    /// One line of the history or the screen: indices below `historyCount`
    /// are history lines, oldest first; the rest are visible rows, top first.
    ///
    /// - `self`: the screen.
    /// - `index`: the line, from 0; past the last row reads the last row.
    /// - Returns: the line, borrowed until the screen is next written, resized or freed.
    pub fn line(self: *const Self, index: usize) mod.VtLine {
        if (index < self.history_count) {
            const kept = self.history[(self.history_start + index) % self.history.len];
            return .{ .cells = kept.cells, .styles = kept.styles };
        }
        const row = @min(index - self.history_count, self.rows - 1);
        return .{
            .cells = self.cells[row * @as(usize, self.columns) ..][0..self.columns],
            .styles = self.styles[row * @as(usize, self.columns) ..][0..self.columns],
        };
    }

    /// Forgets every history line (as `ESC[3J` asks).
    ///
    /// - `self`: the screen.
    pub fn clearHistory(self: *Self) void {
        for (0..self.history_count) |index| {
            const kept = self.history[(self.history_start + index) % self.history.len];
            self.allocator.free(kept.styles);
            self.allocator.free(kept.cells);
        }
        self.history_dropped += self.history_count;
        self.history_start = 0;
        self.history_count = 0;
    }

    /// The window title the program last set (OSC 0 or 2).
    ///
    /// - `self`: the screen.
    /// - Returns: the title, empty when none was set; borrowed like `line`.
    pub fn title(self: *const Self) []const u8 {
        return self.title_bytes[0..self.title_length];
    }

    /// The working directory the program last reported (OSC 7), as it sent
    /// it: a `file://host/path` URL, percent-encoded, for the consumer to parse.
    /// Any program can claim any directory (a file being `cat`ed, a shell on
    /// another machine), so check that its host is this one before acting on
    /// it, such as opening a new tab there.
    ///
    /// - `self`: the screen.
    /// - Returns: the URL, empty when none was reported; borrowed like `line`.
    pub fn workingDirectory(self: *const Self) []const u8 {
        return self.working_directory_bytes[0..self.working_directory_length];
    }

    /// The replies queued for the program (`.terminal` only): the answers to
    /// its cursor-position, status, device-attribute and colour queries, to
    /// be written to its input as they are.
    ///
    /// - `self`: the screen.
    /// - Returns: the bytes, oldest first; borrowed until `clearReplies` or the next write.
    pub fn pendingReplies(self: *const Self) []const u8 {
        return self.reply_bytes.items;
    }

    /// Drops the queued replies, once they are written.
    ///
    /// - `self`: the screen.
    pub fn clearReplies(self: *Self) void {
        self.reply_bytes.clearRetainingCapacity();
    }

    /// Sets the colours a colour query (OSC 10, 11, 12) is answered with:
    /// the ones the screen is drawn in.
    ///
    /// - `self`: the screen.
    /// - `foreground`: the default text colour, red, green and blue.
    /// - `background`: the default background.
    pub fn setReplyColors(self: *Self, foreground: [3]u8, background: [3]u8) void {
        self.reply_foreground = foreground;
        self.reply_background = background;
    }

    /// Renders the visible screen as text; `renderOwned` maps its failures.
    ///
    /// - `self`: the screen to render.
    /// - `allocator`: owns the returned text.
    /// - Returns: the rendered text, caller-owned; propagates allocation and writer failures.
    fn render(self: *const Self, allocator: std.mem.Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();

        // SAFETY: filled by `utf8Encode` before each read of its prefix.
        var encoded: [4]u8 = undefined;
        var pending_newlines: usize = 0;

        for (0..self.rows) |row| {
            const row_cells = self.cells[row * self.columns ..][0..self.columns];
            // Trailing blanks go: the grid is blank-padded by construction, and
            // rendering the padding would make every line terminal-wide.
            const end = trimmedLength(row_cells);
            if (end == 0) {
                // Held back rather than written, so a blank row between two
                // written ones survives but a run of them at the foot does not.
                pending_newlines += 1;
                continue;
            }

            for (0..pending_newlines) |_| try out.writer.writeByte('\n');
            pending_newlines = 1;

            for (row_cells[0..end]) |codepoint| {
                // A double-width character's second cell is drawn by its first.
                if (codepoint == wide_continuation) continue;
                const length = std.unicode.utf8Encode(codepoint, &encoded) catch {
                    try out.writer.writeByte('?');
                    continue;
                };
                try out.writer.writeAll(encoded[0..length]);
            }
        }

        return out.toOwnedSlice();
    }

    /// Allocates a grid filled with blanks.
    ///
    /// - `self`: the screen whose allocator owns the grid.
    /// - `columns`: column count.
    /// - `rows`: row count.
    /// - Returns: the grid, owned by `self.allocator`; propagates allocation failure.
    fn blankGrid(self: *const Self, columns: u16, rows: u16) std.mem.Allocator.Error![]u21 {
        const cells = try self.allocator.alloc(u21, @as(usize, columns) * rows);
        @memset(cells, blank);
        return cells;
    }

    /// Allocates a grid of default renditions.
    ///
    /// - `self`: the screen whose allocator owns the grid.
    /// - `columns`: column count.
    /// - `rows`: row count.
    /// - Returns: the grid, owned by `self.allocator`; propagates allocation failure.
    fn blankStyles(self: *const Self, columns: u16, rows: u16) std.mem.Allocator.Error![]mod.VtStyle {
        const styles = try self.allocator.alloc(mod.VtStyle, @as(usize, columns) * rows);
        @memset(styles, .{});
        return styles;
    }

    /// Measures a row up to its last non-blank cell.
    ///
    /// - `row_cells`: the row's cells.
    /// - Returns: the length without trailing blanks; zero for a blank row.
    fn trimmedLength(row_cells: []const u21) usize {
        var end = row_cells.len;
        while (end > 0 and row_cells[end - 1] == blank) end -= 1;
        return end;
    }

    /// Whether the screen is a terminal rather than a capture.
    ///
    /// - `self`: the screen.
    /// - Returns: true for `.terminal`.
    fn isTerminal(self: *const Self) bool {
        return self.options.mode == .terminal;
    }

    /// The rendition an erase leaves: the pen's background, nothing else (as xterm erases).
    ///
    /// - `self`: the screen.
    /// - Returns: the rendition.
    fn eraseStyle(self: *const Self) mod.VtStyle {
        return .{ .background = self.pen.background };
    }

    /// Applies one decoded event to the screen; the decoder's `emit` callback.
    ///
    /// - `self`: the screen to paint on.
    /// - `event`: the decoded event.
    /// - Returns: nothing; the decoder's callback type allows an error, and
    ///   none arises.
    fn apply(self: *Self, event: mod.VtEvent) std.mem.Allocator.Error!void {
        // REP repeats only the character printed right before it (ECMA-48);
        // anything else in between forgets it.
        const keeps_last = switch (event) {
            .text => true,
            .csi => |csi| csi.final == 'b' and csi.private == null and csi.intermediate == null,
            else => false,
        };
        if (!keeps_last) self.last_printed = null;
        switch (event) {
            .text => |text| self.putText(text),
            .lineFeed => self.lineFeed(),
            // A carriage return is the workhorse of in-place repainting: it
            // returns to column zero so the same row can be written again.
            .carriageReturn => self.cursor_column = 0,
            .backspace => {
                self.leaveWrap();
                if (self.cursor_column > 0) self.cursor_column -= 1;
            },
            .tab => self.tab(),
            .shiftOut => self.shift_out = true,
            .shiftIn => self.shift_out = false,
            .csi => |csi| self.applyCsi(csi),
            .escape => |final| self.applyEscape(final),
            .intermediateEscape => |escape| self.applyIntermediateEscape(escape),
            .bell => self.bell_count +%= 1,
            .osc => |osc| self.applyOsc(osc),
        }
    }

    /// Writes a run of printable text at the cursor.
    ///
    /// - `self`: the screen to write on.
    /// - `text`: the run; may begin or end mid-character.
    /// - Returns: nothing.
    fn putText(self: *Self, text: []const u8) void {
        var rest = text;

        // Finish the character the previous run ended inside.
        while (self.partial_len > 0 and rest.len > 0) {
            const needed = std.unicode.utf8ByteSequenceLength(self.partial[0]) catch {
                self.partial_len = 0;
                self.putCodepoint(replacement);
                break;
            };
            // Cut short: the character costs one cell, and the byte that
            // cut it is read as itself below.
            if (!isContinuation(rest[0])) {
                self.partial_len = 0;
                self.putCodepoint(replacement);
                break;
            }
            self.partial[self.partial_len] = rest[0];
            self.partial_len += 1;
            rest = rest[1..];

            if (self.partial_len == needed) {
                self.putCodepoint(std.unicode.utf8Decode(self.partial[0..needed]) catch replacement);
                self.partial_len = 0;
            }
        }

        var index: usize = 0;
        while (index < rest.len) {
            const length = std.unicode.utf8ByteSequenceLength(rest[index]) catch {
                self.putCodepoint(replacement);
                index += 1;
                continue;
            };

            // The continuation bytes actually there.
            var present: usize = 1;
            while (present < length and index + present < rest.len and isContinuation(rest[index + present])) present += 1;
            if (present < length) {
                // The run stops mid-character; hold the bytes for the next one.
                if (index + present == rest.len) {
                    const tail = rest[index..];
                    @memcpy(self.partial[0..tail.len], tail);
                    self.partial_len = @intCast(tail.len);
                    return;
                }
                // Cut short by a byte that is not a continuation: one cell for
                // the broken character, and that byte is read as itself.
                self.putCodepoint(replacement);
                index += present;
                continue;
            }

            self.putCodepoint(std.unicode.utf8Decode(rest[index..][0..length]) catch replacement);
            index += length;
        }
    }

    /// Reports whether a byte continues a UTF-8 character (`10xxxxxx`).
    ///
    /// - `byte`: the byte to classify.
    /// - Returns: true for a continuation byte.
    fn isContinuation(byte: u8) bool {
        return byte & 0xc0 == 0x80;
    }

    /// Writes one character at the cursor, in the pen's rendition and the
    /// character set in use, and advances it; in insert mode the rest of the
    /// row moves right to make room.
    ///
    /// - `self`: the screen to write on.
    /// - `printed`: the character to write, as the program sent it.
    /// - Returns: nothing.
    fn putCodepoint(self: *Self, printed: u21) void {
        const codepoint = self.charsets[@intFromBool(self.shift_out)].map(printed);
        // A capture gives every character one column: wrong for double-width
        // ranges, right for the Latin text, box drawing and symbols a CLI
        // actually emits. A terminal counts as the program does.
        const terminal = self.isTerminal();
        var width: u16 = if (terminal) CharacterWidth.of(codepoint) else 1;
        // A combining mark or joiner has no cell of its own.
        if (width == 0) return;
        if (width > self.columns) width = 1;

        // The deferred wrap from the last character written to the final
        // column, or a double-width character with one column left.
        if (self.cursor_column + width > self.columns) {
            if (!terminal or self.autowrap) {
                // The column a double-width character could not fit in stays blank.
                if (width == 2 and self.cursor_column < self.columns) {
                    const row = self.cursorRow();
                    unsplitWide(row.cells, row.styles, row.column, self.eraseStyle());
                    row.cells[row.column] = blank;
                }
                self.cursor_column = 0;
                self.lineFeed();
            } else {
                self.cursor_column = self.columns - width;
            }
        }

        if (self.insert_mode) self.insertCharacters(width);
        const index = @as(usize, self.cursor_row) * self.columns + self.cursor_column;
        if (terminal) {
            const row = self.cursorRow();
            unsplitWide(row.cells, row.styles, row.column, self.eraseStyle());
            unsplitWide(row.cells, row.styles, row.column + width, self.eraseStyle());
        }
        self.cells[index] = codepoint;
        self.styles[index] = self.pen;
        if (width == 2) {
            self.cells[index + 1] = wide_continuation;
            self.styles[index + 1] = self.pen;
        }
        self.cursor_column += width;
        self.last_printed = printed;
    }

    /// Blanks both halves of a double-width character that straddles a
    /// boundary in a row, before an edit parts the cells either side of it (a
    /// write, an erase, an insert or delete, a resize's new right edge): half
    /// of one would draw as a whole one over its neighbour, or as a gap.
    ///
    /// - `row_cells`: the row's characters.
    /// - `row_styles`: their renditions.
    /// - `boundary`: the column the edit starts or stops at; the row's ends never split one.
    /// - `fill`: the rendition the blanked halves take.
    fn unsplitWide(row_cells: []u21, row_styles: []mod.VtStyle, boundary: usize, fill: mod.VtStyle) void {
        if (boundary == 0 or boundary >= row_cells.len) return;
        if (row_cells[boundary] != wide_continuation) return;
        row_cells[boundary - 1] = blank;
        row_cells[boundary] = blank;
        row_styles[boundary - 1] = fill;
        row_styles[boundary] = fill;
    }

    /// Moves the cursor down one row, scrolling the region at its bottom margin.
    ///
    /// - `self`: the screen to move on.
    /// - Returns: nothing.
    fn lineFeed(self: *Self) void {
        // The column is left alone: a pseudoterminal turns `\n` into `\r\n`, so
        // the return arrives as its own event and homing here would do it twice.
        self.leaveWrap();
        if (self.cursor_row == self.scroll_bottom) {
            self.scrollRows(self.scroll_top, self.scroll_bottom, 1, .up, true);
            return;
        }
        if (self.cursor_row + 1 < self.rows) self.cursor_row += 1;
    }

    /// Moves the cursor up one row, scrolling the region at its top margin (RI).
    ///
    /// - `self`: the screen to move on.
    fn reverseIndex(self: *Self) void {
        self.leaveWrap();
        if (self.cursor_row == self.scroll_top) {
            self.scrollRows(self.scroll_top, self.scroll_bottom, 1, .down, false);
            return;
        }
        if (self.cursor_row > 0) self.cursor_row -= 1;
    }

    /// Ends a deferred wrap: the cursor moves from the final column, where
    /// the last character went, not from past it. Every move but a carriage
    /// return (which homes it anyway) and the absolute ones starts here.
    ///
    /// - `self`: the screen.
    fn leaveWrap(self: *Self) void {
        self.cursor_column = @min(self.cursor_column, self.columns - 1);
    }

    /// Advances the cursor to the next tab stop, or the last column.
    ///
    /// - `self`: the screen to move on.
    /// - Returns: nothing.
    fn tab(self: *Self) void {
        self.cursor_column = self.tab_stops.next(self.cursor_column, self.columns);
    }

    /// Moves the cursor back to the previous tab stop, or the first column (CBT).
    ///
    /// - `self`: the screen to move on.
    fn backTab(self: *Self) void {
        self.leaveWrap();
        self.cursor_column = self.tab_stops.previous(self.cursor_column);
    }

    /// Scrolls rows `top` through `bottom` by `count`, blanking the rows that
    /// enter. With `keep_history`, rows that leave the top of the whole main
    /// screen go to the history.
    ///
    /// - `self`: the screen to scroll.
    /// - `top`: the region's first row.
    /// - `bottom`: its last row, inclusive.
    /// - `count`: rows to scroll by; at or beyond the region's height blanks it.
    /// - `direction`: which way the rows move.
    /// - `keep_history`: whether rows scrolled off the screen's top are kept (a scroll, not a deletion).
    fn scrollRows(self: *Self, top: u16, bottom: u16, count: u16, direction: ScrollDirection, keep_history: bool) void {
        if (bottom < top or count == 0) return;
        const height = bottom - top + 1;
        const columns: usize = self.columns;
        const region_cells = self.cells[@as(usize, top) * columns .. (@as(usize, bottom) + 1) * columns];
        const region_styles = self.styles[@as(usize, top) * columns .. (@as(usize, bottom) + 1) * columns];
        const fill = self.eraseStyle();

        if (keep_history and direction == .up and top == 0 and bottom + 1 == self.rows and !self.alternate) {
            for (0..@min(count, height)) |row| self.keepLine(row);
        }
        if (count >= height) {
            @memset(region_cells, blank);
            @memset(region_styles, fill);
            return;
        }

        const moved = @as(usize, height - count) * columns;
        const shift = @as(usize, count) * columns;
        switch (direction) {
            .up => {
                std.mem.copyForwards(u21, region_cells[0..moved], region_cells[shift..]);
                std.mem.copyForwards(mod.VtStyle, region_styles[0..moved], region_styles[shift..]);
                @memset(region_cells[moved..], blank);
                @memset(region_styles[moved..], fill);
            },
            .down => {
                std.mem.copyBackwards(u21, region_cells[shift..], region_cells[0..moved]);
                std.mem.copyBackwards(mod.VtStyle, region_styles[shift..], region_styles[0..moved]);
                @memset(region_cells[0..shift], blank);
                @memset(region_styles[0..shift], fill);
            },
        }
    }

    /// Scrolls the shown grid up until `row` fits in `height` rows, its saved
    /// cursor moving with it: a terminal getting shorter.
    ///
    /// - `self`: the screen.
    /// - `row`: the row to keep in view.
    /// - `height`: the rows there will be.
    /// - Returns: how many rows it scrolled by.
    fn scrollIntoView(self: *Self, row: u16, height: u16) u16 {
        if (row < height) return 0;
        const overflow = row + 1 - height;
        self.scrollRows(0, self.rows - 1, overflow, .up, true);
        self.saved.row -|= overflow;
        return overflow;
    }

    /// Copies a visible row into the history, its trailing blanks dropped,
    /// pushing out the oldest line when the history is full. A line that
    /// cannot be allocated is lost, and logged.
    ///
    /// - `self`: the screen.
    /// - `row`: the row to keep.
    fn keepLine(self: *Self, row: usize) void {
        if (self.history.len == 0) return;
        const row_cells = self.cells[row * self.columns ..][0..self.columns];
        const row_styles = self.styles[row * self.columns ..][0..self.columns];
        var end: usize = row_cells.len;
        while (end > 0 and row_cells[end - 1] == blank and row_styles[end - 1].eql(.{})) end -= 1;

        const cells = self.allocator.dupe(u21, row_cells[0..end]) catch |err| {
            log.warn("history line dropped: {s}", .{@errorName(err)});
            return;
        };
        const styles = self.allocator.dupe(mod.VtStyle, row_styles[0..end]) catch |err| {
            self.allocator.free(cells);
            log.warn("history line dropped: {s}", .{@errorName(err)});
            return;
        };
        const kept: HistoryLine = .{ .cells = cells, .styles = styles };
        if (self.history_count == self.history.len) {
            const oldest = self.history[self.history_start];
            self.allocator.free(oldest.styles);
            self.allocator.free(oldest.cells);
            self.history[self.history_start] = kept;
            self.history_start = (self.history_start + 1) % self.history.len;
            self.history_dropped += 1;
            return;
        }
        self.history[(self.history_start + self.history_count) % self.history.len] = kept;
        self.history_count += 1;
    }

    /// Applies a two-byte escape sequence.
    ///
    /// - `self`: the screen to act on.
    /// - `final`: the sequence's final byte.
    /// - Returns: nothing; unrecognised escapes are ignored.
    fn applyEscape(self: *Self, final: u8) void {
        switch (final) {
            // RIS: reset to initial state.
            'c' => self.reset(),
            // DECSC / DECRC: save and restore the cursor.
            '7' => self.saveCursor(),
            '8' => self.restoreCursor(),
            // IND: down one row, scrolling at the bottom.
            'D' => self.lineFeed(),
            // RI: up one row, scrolling at the top.
            'M' => self.reverseIndex(),
            // NEL: the next line's start.
            'E' => if (self.isTerminal()) {
                self.cursor_column = 0;
                self.lineFeed();
            },
            // HTS: a tab stop at the cursor's column.
            'H' => self.tab_stops.setAt(@min(self.cursor_column, self.columns - 1), true),
            // DECKPAM / DECKPNM: the keypad's application mode.
            '=' => self.application_keypad = true,
            '>' => self.application_keypad = false,
            else => {},
        }
    }

    /// Applies an escape with an intermediate byte: of those, only the G0
    /// and G1 character-set designations (`ESC ( F`, `ESC ) F`).
    ///
    /// - `self`: the screen to act on.
    /// - `escape`: the decoded escape.
    /// - Returns: nothing; unrecognised escapes are ignored.
    fn applyIntermediateEscape(self: *Self, escape: mod.VtIntermediateEscape) void {
        switch (escape.intermediate) {
            '(' => self.charsets[0] = CharacterSet.fromFinal(escape.final),
            ')' => self.charsets[1] = CharacterSet.fromFinal(escape.final),
            else => {},
        }
    }

    /// Saves the cursor, the pen, the origin and autowrap modes and the
    /// character sets (DECSC).
    ///
    /// - `self`: the screen.
    fn saveCursor(self: *Self) void {
        self.saved = .{
            .row = self.cursor_row,
            .column = self.cursor_column,
            .pen = self.pen,
            .origin_mode = self.origin_mode,
            .autowrap = self.autowrap,
            .charsets = self.charsets,
            .shift_out = self.shift_out,
        };
    }

    /// Restores what DECSC saved (DECRC): the cursor, the pen, the origin
    /// and autowrap modes and the character sets.
    ///
    /// - `self`: the screen.
    fn restoreCursor(self: *Self) void {
        self.cursor_row = @min(self.saved.row, self.rows - 1);
        self.cursor_column = @min(self.saved.column, self.columns);
        self.pen = self.saved.pen;
        self.origin_mode = self.saved.origin_mode;
        self.autowrap = self.saved.autowrap;
        self.charsets = self.saved.charsets;
        self.shift_out = self.saved.shift_out;
    }

    /// Puts the modes a program edits with back (DECSTR, `ESC[!p`), leaving
    /// the text and the cursor where they are: the default pen and saved
    /// cursor, the whole screen as the scroll region, origin mode off,
    /// autowrap on, insert mode off, ASCII, the cursor and keypad keys' normal
    /// mode, and the cursor shown.
    ///
    /// - `self`: the screen.
    fn softReset(self: *Self) void {
        self.pen = .{};
        self.saved = .{};
        self.scroll_top = 0;
        self.scroll_bottom = self.rows - 1;
        self.origin_mode = false;
        self.autowrap = true;
        self.insert_mode = false;
        self.charsets = @splat(.ascii);
        self.shift_out = false;
        self.application_cursor = false;
        self.application_keypad = false;
        self.cursor_visible = true;
    }

    /// Puts the screen back as it started (RIS), in either mode: the main
    /// screen, blank, what a soft reset puts back, the other screen's saved
    /// cursor, the tab stops and every other mode. The history, title and
    /// working directory stay.
    ///
    /// - `self`: the screen.
    fn reset(self: *Self) void {
        self.leaveAlternate(false);
        self.softReset();
        self.clear();
        self.other_saved = .{};
        self.tab_stops = .{};
        self.cursor_shape = .block;
        self.bracketed_paste = false;
        self.mouse_tracking = .off;
        self.mouse_sgr = false;
        self.focus_reporting = false;
        self.reverse_video = false;
        self.alternate_scroll = false;
        self.synchronized_output = false;
    }

    /// Applies an OSC: the window title, and on a terminal the colour queries.
    ///
    /// - `self`: the screen.
    /// - `osc`: the command.
    fn applyOsc(self: *Self, osc: mod.VtOsc) void {
        const command = osc.command orelse return;
        switch (command) {
            0, 2 => self.title_length = keepText(&self.title_bytes, osc.payload),
            7 => self.working_directory_length = keepText(&self.working_directory_bytes, osc.payload),
            10, 11, 12 => if (self.isTerminal() and std.mem.eql(u8, osc.payload, "?")) {
                const color = if (command == 11) self.reply_background else self.reply_foreground;
                // Each channel twice: `rgb:` takes 16-bit components.
                self.reply("\x1b]{d};rgb:{x:0>2}{x:0>2}/{x:0>2}{x:0>2}/{x:0>2}{x:0>2}\x1b\\", .{ command, color[0], color[0], color[1], color[1], color[2], color[2] });
            },
            else => {},
        }
    }

    /// Keeps text a program sent to be shown (a window title, a working
    /// directory), safe to show: valid UTF-8 without control characters, cut
    /// at a character boundary to fit.
    ///
    /// - `kept`: where it is kept; its length is the most kept.
    /// - `text`: the text as sent.
    /// - Returns: how many bytes of `kept` hold it.
    fn keepText(kept: []u8, text: []const u8) usize {
        var length: usize = 0;
        var index: usize = 0;
        while (index < text.len) {
            const character = keptCharacter(text[index..]);
            index += character.consumed;
            if (length + character.bytes.len > kept.len) break;
            @memcpy(kept[length..][0..character.bytes.len], character.bytes);
            length += character.bytes.len;
        }
        return length;
    }

    /// Reads the next character of a title or working directory, as it is to be kept.
    ///
    /// - `text`: the rest of the text; not empty.
    /// - Returns: the bytes it consumed, and what is kept of them: the
    ///   character, nothing for a control (C0, DEL, C1), or U+FFFD for a
    ///   byte that does not start a valid UTF-8 character.
    fn keptCharacter(text: []const u8) KeptCharacter {
        const invalid: KeptCharacter = .{ .consumed = 1, .bytes = "\u{fffd}" };
        const size = std.unicode.utf8ByteSequenceLength(text[0]) catch return invalid;
        if (size > text.len) return invalid;
        const codepoint = std.unicode.utf8Decode(text[0..size]) catch return invalid;
        const control = codepoint < 0x20 or (codepoint >= 0x7f and codepoint < 0xa0);
        return .{ .consumed = size, .bytes = if (control) "" else text[0..size] };
    }

    /// Queues a reply for the program (`pendingReplies`). It is dropped once
    /// `max_reply_bytes` wait unread, or when it cannot be allocated (logged):
    /// a lost reply costs the program one answer, never the rest of the stream.
    ///
    /// - `self`: the screen.
    /// - `format`: the reply's format.
    /// - `args`: its arguments.
    fn reply(self: *Self, comptime format: []const u8, args: anytype) void {
        if (self.reply_bytes.items.len >= max_reply_bytes) return;
        const start = self.reply_bytes.items.len;
        self.reply_bytes.print(self.allocator, format, args) catch |err| {
            // Never half a reply: the program would read the rest as keys.
            self.reply_bytes.shrinkRetainingCapacity(start);
            log.warn("reply dropped: {s}", .{@errorName(err)});
        };
    }

    /// Applies a CSI sequence.
    ///
    /// - `self`: the screen to act on.
    /// - `csi`: the decoded sequence.
    /// - Returns: nothing; unrecognised sequences are ignored.
    fn applyCsi(self: *Self, csi: mod.VtCsi) void {
        // A sequence with an intermediate byte is another operation than the
        // same final byte without one (`CSI Ps SP @` shifts the screen left);
        // of those only the cursor's shape, the mode queries and the soft
        // reset are kept.
        if (csi.intermediate) |intermediate| {
            switch (intermediate) {
                // DECSCUSR: the cursor's shape.
                ' ' => if (csi.final == 'q' and csi.private == null) {
                    self.cursor_shape = mod.VtCursorShape.fromParam(csi.rawParam(0, 0));
                },
                // DECRQM: whether an ANSI or DEC private mode is set.
                '$' => if (csi.final == 'p' and self.isTerminal()) {
                    if (csi.private) |private| {
                        if (private == '?') self.reportMode(csi.rawParam(0, 0), true);
                    } else self.reportMode(csi.rawParam(0, 0), false);
                },
                // DECSTR: a soft reset.
                '!' => if (csi.final == 'p' and csi.private == null) self.softReset(),
                else => {},
            }
            return;
        }
        // Private sequences set modes — cursor visibility, bracketed paste,
        // the alternate screen — or query the terminal.
        if (csi.private) |private| {
            switch (private) {
                '?' => switch (csi.final) {
                    'h' => for (csi.params) |mode| self.setPrivateMode(mode, true),
                    'l' => for (csi.params) |mode| self.setPrivateMode(mode, false),
                    else => {},
                },
                '>' => if (self.isTerminal()) switch (csi.final) {
                    // DA2: a VT220-class terminal, firmware 10.
                    'c' => self.reply("\x1b[>1;10;0c", .{}),
                    // XTVERSION: the terminal's name and version.
                    'q' => if (csi.rawParam(0, 0) == 0) self.reply("\x1bP>|zigtty({s})\x1b\\", .{config.version}),
                    else => {},
                },
                else => {},
            }
            return;
        }

        const terminal = self.isTerminal();
        switch (csi.final) {
            // CUU / CUD / CUF / CUB: relative cursor movement, stopping at a
            // scroll margin the cursor is inside.
            'A' => {
                self.leaveWrap();
                const top = if (self.cursor_row >= self.scroll_top) self.scroll_top else 0;
                self.cursor_row = @max(top, self.cursor_row -| csi.param(0, 1));
            },
            'B', 'e' => {
                self.leaveWrap();
                const bottom = if (self.cursor_row <= self.scroll_bottom) self.scroll_bottom else self.rows - 1;
                self.cursor_row = @min(self.cursor_row +| csi.param(0, 1), bottom);
            },
            'C', 'a' => self.cursor_column = @min(self.cursor_column +| csi.param(0, 1), self.columns - 1),
            'D' => {
                self.leaveWrap();
                self.cursor_column -|= @intCast(csi.param(0, 1));
            },
            // CNL / CPL: rows down or up, and back to column zero.
            'E' => {
                self.cursor_row = @min(self.cursor_row +| csi.param(0, 1), self.rows - 1);
                self.cursor_column = 0;
            },
            'F' => {
                self.cursor_row -|= @intCast(csi.param(0, 1));
                self.cursor_column = 0;
            },
            // CHA / HPA / VPA: absolute column, absolute row. One-based on the wire.
            'G', '`' => self.cursor_column = @min(csi.param(0, 1) - 1, self.columns - 1),
            'd' => {
                self.leaveWrap();
                self.cursor_row = self.originRow(csi.param(0, 1) - 1);
            },
            // CUP / HVP: absolute position. This is how a full-screen interface
            // lays itself out, and ignoring it is what welds its words together.
            'H', 'f' => {
                self.cursor_row = self.originRow(csi.param(0, 1) - 1);
                self.cursor_column = @min(csi.param(1, 1) - 1, self.columns - 1);
            },
            // ED / EL: erase in display, erase in line. ED 3 erases the history alone.
            'J' => if (csi.rawParam(0, 0) == 3) self.clearHistory() else self.eraseDisplay(EraseExtent.fromParam(csi.rawParam(0, 0))),
            'K' => self.eraseLine(EraseExtent.fromParam(csi.rawParam(0, 0))),
            // IL / DL: insert and delete whole rows, and home the column.
            'L' => {
                self.insertLines(csi.param(0, 1));
                self.cursor_column = 0;
            },
            'M' => {
                self.deleteLines(csi.param(0, 1));
                self.cursor_column = 0;
            },
            // DCH / ICH: delete and insert characters within the row.
            'P' => self.deleteCharacters(csi.param(0, 1)),
            '@' => self.insertCharacters(csi.param(0, 1)),
            // ECH: blank characters without moving anything.
            'X' => self.eraseCharacters(csi.param(0, 1)),
            // SU / SD: scroll the region.
            'S' => self.scrollRows(self.scroll_top, self.scroll_bottom, csi.param(0, 1), .up, true),
            'T' => self.scrollRows(self.scroll_top, self.scroll_bottom, csi.param(0, 1), .down, false),
            // SGR: the pen's colours and attributes.
            'm' => self.applySgr(csi),
            // DSR: the terminal's status, or where the cursor is.
            'n' => if (terminal) self.reportStatus(csi.rawParam(0, 0)),
            // DA1: a VT100 with advanced video.
            'c' => if (terminal and csi.rawParam(0, 0) == 0) self.reply("\x1b[?1;2c", .{}),
            // XTWINOPS 18: the text area's size, in characters.
            't' => if (terminal and csi.rawParam(0, 0) == 18) self.reply("\x1b[8;{d};{d}t", .{ self.rows, self.columns }),
            // DECSTBM: the scroll region.
            'r' => if (terminal) self.setScrollRegion(csi),
            // SCOSC / SCORC: save and restore the cursor.
            's' => if (terminal) self.saveCursor(),
            'u' => if (terminal) self.restoreCursor(),
            // REP: the character just printed, again; nothing after anything
            // else, and never more than fit before the bottom margin.
            'b' => if (terminal) if (self.last_printed) |character| {
                const count = @min(csi.param(0, 1), self.repeatRoom(character));
                for (0..count) |_| self.putCodepoint(character);
            },
            // CHT / CBT: forward or back by tab stops.
            'I' => for (0..csi.param(0, 1)) |_| {
                if (self.cursor_column + 1 >= self.columns) break;
                self.tab();
            },
            'Z' => for (0..csi.param(0, 1)) |_| {
                if (self.cursor_column == 0) break;
                self.backTab();
            },
            // TBC: clear the stop at the cursor (0), or every stop (3).
            'g' => switch (csi.rawParam(0, 0)) {
                0 => self.tab_stops.setAt(@min(self.cursor_column, self.columns - 1), false),
                3 => self.tab_stops.clearAll(),
                else => {},
            },
            // SM / RM: the ANSI modes, of which only IRM (4) is kept.
            'h' => for (csi.params) |mode| self.setMode(mode, true),
            'l' => for (csi.params) |mode| self.setMode(mode, false),
            // The rest set modes this grid does not carry.
            else => {},
        }
    }

    /// How many copies of a character REP may write: as many as fit between
    /// the cursor and the bottom margin (the line's end with autowrap off),
    /// so a repeat never scrolls. A program repeats a run within a line; a
    /// few bytes asking for more would cost a screenful of scrolls each.
    ///
    /// - `self`: the screen.
    /// - `character`: the character to repeat.
    /// - Returns: the most copies.
    fn repeatRoom(self: *const Self, character: u21) usize {
        // As `putCodepoint` counts it: one cell for a character wider than the screen.
        var width: usize = CharacterWidth.of(character);
        if (width == 0 or width > self.columns) width = 1;
        // The cursor's row (none of it past a deferred wrap), then whole rows,
        // a wide character that does not fit at a row's end wrapping whole.
        const first = (self.columns - @min(self.cursor_column, self.columns)) / width;
        if (!self.autowrap) return first;
        const bottom = if (self.cursor_row <= self.scroll_bottom) self.scroll_bottom else self.rows - 1;
        const rows_below: usize = bottom - self.cursor_row;
        return first + rows_below * (self.columns / width);
    }

    /// The row a one-based-less absolute row lands on: inside the scroll
    /// region with origin mode on, else on the screen.
    ///
    /// - `self`: the screen.
    /// - `row`: the row asked for, from 0.
    /// - Returns: the row, clamped.
    fn originRow(self: *const Self, row: u16) u16 {
        if (self.origin_mode) return @min(self.scroll_top +| row, self.scroll_bottom);
        return @min(row, self.rows - 1);
    }

    /// Answers a mode query (DECRQM) with the mode's state: 1 set, 2 reset,
    /// 0 a mode this screen does not know.
    ///
    /// - `self`: the screen.
    /// - `mode`: the mode's number.
    /// - `private`: true for a DEC private mode (`ESC[?n$p`), false for an ANSI one.
    fn reportMode(self: *Self, mode: u16, private: bool) void {
        const set = if (private) self.privateModeSet(mode) else self.modeSet(mode);
        const state: u8 = if (set) |on| (if (on) 1 else 2) else 0;
        if (private) self.reply("\x1b[?{d};{d}$y", .{ mode, state }) else self.reply("\x1b[{d};{d}$y", .{ mode, state });
    }

    /// Whether an ANSI mode is set.
    ///
    /// - `self`: the screen.
    /// - `mode`: the mode's number.
    /// - Returns: its state, or null for a mode this screen does not know.
    fn modeSet(self: *const Self, mode: u16) ?bool {
        return switch (mode) {
            4 => self.insert_mode,
            else => null,
        };
    }

    /// Whether a DEC private mode is set.
    ///
    /// - `self`: the screen.
    /// - `mode`: the mode's number.
    /// - Returns: its state, or null for a mode this screen does not know.
    fn privateModeSet(self: *const Self, mode: u16) ?bool {
        return switch (mode) {
            1 => self.application_cursor,
            5 => self.reverse_video,
            6 => self.origin_mode,
            7 => self.autowrap,
            25 => self.cursor_visible,
            9, 1000, 1002, 1003 => self.mouse_tracking == mod.VtMouseTracking.fromMode(mode).?,
            1004 => self.focus_reporting,
            1006 => self.mouse_sgr,
            1007 => self.alternate_scroll,
            47, 1047, 1049 => self.alternate,
            2004 => self.bracketed_paste,
            2026 => self.synchronized_output,
            else => null,
        };
    }

    /// Sets or resets one ANSI mode (`ESC[n h` / `l`).
    ///
    /// - `self`: the screen.
    /// - `mode`: the mode's number.
    /// - `on`: true to set it.
    fn setMode(self: *Self, mode: u16, on: bool) void {
        switch (mode) {
            4 => self.insert_mode = on,
            else => {},
        }
    }

    /// Sets or resets one DEC private mode (`ESC[?n h` / `l`).
    ///
    /// - `self`: the screen.
    /// - `mode`: the mode's number.
    /// - `on`: true to set it.
    fn setPrivateMode(self: *Self, mode: u16, on: bool) void {
        const terminal = self.isTerminal();
        switch (mode) {
            1 => self.application_cursor = on,
            6 => if (terminal) {
                self.origin_mode = on;
                self.cursor_row = if (on) self.scroll_top else 0;
                self.cursor_column = 0;
            },
            7 => if (terminal) {
                self.autowrap = on;
            },
            25 => self.cursor_visible = on,
            9, 1000, 1002, 1003 => self.mouse_tracking = if (on) mod.VtMouseTracking.fromMode(mode).? else .off,
            5 => self.reverse_video = on,
            1004 => self.focus_reporting = on,
            1006 => self.mouse_sgr = on,
            1007 => self.alternate_scroll = on,
            2004 => self.bracketed_paste = on,
            2026 => self.synchronized_output = on,
            // The alternate screen: 47 switches, 1047 also clears it on the
            // way out, 1049 also saves the cursor and clears it on the way in.
            47, 1047 => if (terminal) {
                if (on) self.enterAlternate(false) else self.leaveAlternate(mode == 1047);
            },
            1049 => if (terminal) {
                if (on) {
                    if (self.alternate) return;
                    self.saveCursor();
                    self.enterAlternate(true);
                } else {
                    if (!self.alternate) return;
                    self.leaveAlternate(false);
                    self.restoreCursor();
                }
            },
            else => {},
        }
    }

    /// Brings up the alternate screen (`.terminal` only).
    ///
    /// - `self`: the screen.
    /// - `clear_first`: blank it as it comes up.
    fn enterAlternate(self: *Self, clear_first: bool) void {
        if (self.alternate or !self.isTerminal()) return;
        self.main_cursor_row = self.cursor_row;
        self.swapScreens();
        self.alternate = true;
        if (clear_first) self.eraseDisplay(.all);
    }

    /// Goes back to the main screen.
    ///
    /// - `self`: the screen.
    /// - `clear_first`: blank the alternate screen as it goes.
    fn leaveAlternate(self: *Self, clear_first: bool) void {
        if (!self.alternate) return;
        if (clear_first) self.eraseDisplay(.all);
        self.swapScreens();
        self.alternate = false;
    }

    /// Exchanges the shown grid, and its saved cursor, with the other one.
    ///
    /// - `self`: the screen.
    fn swapScreens(self: *Self) void {
        std.mem.swap([]u21, &self.cells, &self.other_cells);
        std.mem.swap([]mod.VtStyle, &self.styles, &self.other_styles);
        std.mem.swap(SavedCursor, &self.saved, &self.other_saved);
    }

    /// Sets the scroll region (DECSTBM) and homes the cursor; one smaller
    /// than two rows is ignored.
    ///
    /// - `self`: the screen.
    /// - `csi`: the sequence: top and bottom rows, one-based.
    fn setScrollRegion(self: *Self, csi: mod.VtCsi) void {
        const top = csi.param(0, 1) - 1;
        const bottom = @min(csi.param(1, self.rows), self.rows) - 1;
        if (top >= bottom) return;
        self.scroll_top = top;
        self.scroll_bottom = bottom;
        self.cursor_row = if (self.origin_mode) top else 0;
        self.cursor_column = 0;
    }

    /// Answers a device status report (DSR 5 and 6).
    ///
    /// - `self`: the screen.
    /// - `kind`: 5 for the status, 6 for the cursor's position.
    fn reportStatus(self: *Self, kind: u16) void {
        switch (kind) {
            5 => self.reply("\x1b[0n", .{}),
            6 => {
                const top: u16 = if (self.origin_mode) self.scroll_top else 0;
                const row = self.cursor_row - @min(top, self.cursor_row) + 1;
                const column = @min(self.cursor_column, self.columns - 1) + 1;
                self.reply("\x1b[{d};{d}R", .{ row, column });
            },
            else => {},
        }
    }

    /// Applies SGR: the pen's colours and attributes, each parameter in turn.
    ///
    /// - `self`: the screen.
    /// - `csi`: the sequence; no parameters resets the pen.
    fn applySgr(self: *Self, csi: mod.VtCsi) void {
        const params = csi.params;
        if (params.len == 0) {
            self.pen = .{};
            return;
        }
        var index: usize = 0;
        while (index < params.len) : (index += 1) {
            switch (params[index]) {
                0 => self.pen = .{},
                1 => self.pen.bold = true,
                2 => self.pen.faint = true,
                3 => self.pen.italic = true,
                4, 21 => self.pen.underline = true,
                5, 6 => self.pen.blink = true,
                7 => self.pen.inverse = true,
                8 => self.pen.invisible = true,
                9 => self.pen.strikethrough = true,
                22 => {
                    self.pen.bold = false;
                    self.pen.faint = false;
                },
                23 => self.pen.italic = false,
                24 => self.pen.underline = false,
                25 => self.pen.blink = false,
                27 => self.pen.inverse = false,
                28 => self.pen.invisible = false,
                29 => self.pen.strikethrough = false,
                30...37 => |value| self.pen.foreground = .{ .indexed = @intCast(value - 30) },
                39 => self.pen.foreground = .default,
                40...47 => |value| self.pen.background = .{ .indexed = @intCast(value - 40) },
                49 => self.pen.background = .default,
                90...97 => |value| self.pen.foreground = .{ .indexed = @intCast(value - 90 + 8) },
                100...107 => |value| self.pen.background = .{ .indexed = @intCast(value - 100 + 8) },
                38 => if (Self.extendedColor(params, &index)) |color| {
                    self.pen.foreground = color;
                },
                48 => if (Self.extendedColor(params, &index)) |color| {
                    self.pen.background = color;
                },
                // The underline's colour: read past, not kept.
                58 => _ = Self.extendedColor(params, &index),
                else => {},
            }
        }
    }

    /// Reads an extended colour after a 38, 48 or 58: `5;n` (indexed) or
    /// `2;r;g;b` (24-bit), moving `index` past what it read.
    ///
    /// - `params`: the sequence's parameters.
    /// - `index`: the 38, 48 or 58; left at the colour's last parameter.
    /// - Returns: the colour, or null when the parameters do not make one.
    fn extendedColor(params: []const u16, index: *usize) ?mod.VtColor {
        if (index.* + 1 >= params.len) return null;
        switch (params[index.* + 1]) {
            5 => {
                if (index.* + 2 >= params.len) {
                    index.* = params.len;
                    return null;
                }
                const value = params[index.* + 2];
                index.* += 2;
                return .{ .indexed = std.math.lossyCast(u8, value) };
            },
            2 => {
                if (index.* + 4 >= params.len) {
                    index.* = params.len;
                    return null;
                }
                const color: mod.VtColor = .{ .rgb = .{
                    std.math.lossyCast(u8, params[index.* + 2]),
                    std.math.lossyCast(u8, params[index.* + 3]),
                    std.math.lossyCast(u8, params[index.* + 4]),
                } };
                index.* += 4;
                return color;
            },
            else => return null,
        }
    }

    /// The cursor's row, for an edit that stays inside it.
    ///
    /// - `self`: the screen.
    /// - Returns: the row's cells and renditions, borrowed from the grids,
    ///   and the cursor's column in it.
    fn cursorRow(self: *const Self) CursorRow {
        const start = @as(usize, self.cursor_row) * self.columns;
        return .{
            .cells = self.cells[start..][0..self.columns],
            .styles = self.styles[start..][0..self.columns],
            .column = @min(self.cursor_column, self.columns - 1),
        };
    }

    /// Erases part of the screen relative to the cursor.
    ///
    /// - `self`: the screen to erase on.
    /// - `extent`: which part to erase.
    /// - Returns: nothing.
    fn eraseDisplay(self: *const Self, extent: EraseExtent) void {
        const row = self.cursorRow();
        const cursor = @as(usize, self.cursor_row) * self.columns + row.column;
        const fill = self.eraseStyle();
        switch (extent) {
            .toEnd => {
                unsplitWide(row.cells, row.styles, row.column, fill);
                @memset(self.cells[cursor..], blank);
                @memset(self.styles[cursor..], fill);
            },
            .toStart => {
                unsplitWide(row.cells, row.styles, row.column + 1, fill);
                @memset(self.cells[0 .. cursor + 1], blank);
                @memset(self.styles[0 .. cursor + 1], fill);
            },
            .all => {
                @memset(self.cells, blank);
                @memset(self.styles, fill);
            },
        }
    }

    /// Erases part of the cursor's row.
    ///
    /// - `self`: the screen to erase on.
    /// - `extent`: which part to erase.
    /// - Returns: nothing.
    fn eraseLine(self: *const Self, extent: EraseExtent) void {
        const row = self.cursorRow();
        const fill = self.eraseStyle();
        switch (extent) {
            .toEnd => {
                unsplitWide(row.cells, row.styles, row.column, fill);
                @memset(row.cells[row.column..], blank);
                @memset(row.styles[row.column..], fill);
            },
            .toStart => {
                unsplitWide(row.cells, row.styles, row.column + 1, fill);
                @memset(row.cells[0 .. row.column + 1], blank);
                @memset(row.styles[0 .. row.column + 1], fill);
            },
            .all => {
                @memset(row.cells, blank);
                @memset(row.styles, fill);
            },
        }
    }

    /// Blanks characters from the cursor without shifting the row.
    ///
    /// - `self`: the screen to erase on.
    /// - `count`: characters to blank.
    /// - Returns: nothing.
    fn eraseCharacters(self: *const Self, count: u16) void {
        const row = self.cursorRow();
        const end = @min(row.column + count, row.cells.len);
        const fill = self.eraseStyle();
        unsplitWide(row.cells, row.styles, row.column, fill);
        unsplitWide(row.cells, row.styles, end, fill);
        @memset(row.cells[row.column..end], blank);
        @memset(row.styles[row.column..end], fill);
    }

    /// Deletes characters at the cursor, pulling the rest of the row left.
    ///
    /// - `self`: the screen to edit.
    /// - `count`: characters to delete.
    /// - Returns: nothing.
    fn deleteCharacters(self: *const Self, count: u16) void {
        const row = self.cursorRow();
        const removed = @min(@as(usize, count), row.cells.len - row.column);
        const kept_end = row.cells.len - removed;
        const fill = self.eraseStyle();
        // Both ends of what goes: a character half deleted goes whole.
        unsplitWide(row.cells, row.styles, row.column, fill);
        unsplitWide(row.cells, row.styles, row.column + removed, fill);

        std.mem.copyForwards(u21, row.cells[row.column..kept_end], row.cells[row.column + removed ..]);
        std.mem.copyForwards(mod.VtStyle, row.styles[row.column..kept_end], row.styles[row.column + removed ..]);
        @memset(row.cells[kept_end..], blank);
        @memset(row.styles[kept_end..], fill);
    }

    /// Inserts blanks at the cursor, pushing the rest of the row right.
    ///
    /// - `self`: the screen to edit.
    /// - `count`: blanks to insert.
    /// - Returns: nothing.
    fn insertCharacters(self: *const Self, count: u16) void {
        const row = self.cursorRow();
        const added = @min(@as(usize, count), row.cells.len - row.column);
        const moved_end = row.cells.len - added;
        const fill = self.eraseStyle();
        // The insertion point, and the cells pushed off the end: a character
        // parted by either goes whole.
        unsplitWide(row.cells, row.styles, row.column, fill);
        unsplitWide(row.cells, row.styles, moved_end, fill);

        std.mem.copyBackwards(u21, row.cells[row.column + added ..], row.cells[row.column..moved_end]);
        std.mem.copyBackwards(mod.VtStyle, row.styles[row.column + added ..], row.styles[row.column..moved_end]);
        @memset(row.cells[row.column..][0..added], blank);
        @memset(row.styles[row.column..][0..added], fill);
    }

    /// Inserts blank rows at the cursor, pushing the rows below down to the
    /// region's bottom; nothing when the cursor is outside the region.
    ///
    /// - `self`: the screen to edit.
    /// - `count`: rows to insert.
    /// - Returns: nothing.
    fn insertLines(self: *Self, count: u16) void {
        if (self.cursor_row < self.scroll_top or self.cursor_row > self.scroll_bottom) return;
        self.scrollRows(self.cursor_row, self.scroll_bottom, count, .down, false);
    }

    /// Deletes rows at the cursor, pulling the rows below up from the
    /// region's bottom; nothing when the cursor is outside the region.
    ///
    /// - `self`: the screen to edit.
    /// - `count`: rows to delete.
    /// - Returns: nothing.
    fn deleteLines(self: *Self, count: u16) void {
        if (self.cursor_row < self.scroll_top or self.cursor_row > self.scroll_bottom) return;
        self.scrollRows(self.cursor_row, self.scroll_bottom, count, .up, false);
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

/// Renders a fresh screen after writing `bytes` to it.
///
/// - `allocator`: backs the screen and owns the returned text.
/// - `columns`: screen width.
/// - `rows`: screen height.
/// - `bytes`: terminal output to paint.
/// - Returns: the rendered text, caller-owned; propagates allocation failure.
fn renderAfterOwned(allocator: std.mem.Allocator, columns: u16, rows: u16, bytes: []const u8) ![]u8 {
    var screen = try mod.VtScreen.init(allocator, columns, rows);
    defer screen.deinit();

    try screen.write(bytes);
    return screen.renderOwned(allocator);
}

test "absolute positioning keeps the spacing between placed words" {
    const allocator = std.testing.allocator;
    // The exact failure a linear transcript produces: "PTY" and "OK" placed by
    // column, arriving as "PTYOK".
    const text = try renderAfterOwned(allocator, 20, 3, "\x1b[1;1HPTY\x1b[1;7HOK");
    defer allocator.free(text);

    try std.testing.expectEqualStrings("PTY   OK", text);
}

test "a carriage-return repaint replaces the line rather than stacking it" {
    const allocator = std.testing.allocator;
    const text = try renderAfterOwned(allocator, 20, 3, "\r/ Working\r- Working\r| Done   ");
    defer allocator.free(text);

    try std.testing.expectEqualStrings("| Done", text);
}

test "a repainted block replaces what it covers" {
    const allocator = std.testing.allocator;
    const text = try renderAfterOwned(
        allocator,
        24,
        4,
        "\x1b[1;1Hfirst A\r\n\x1b[2;1Hfirst B\x1b[1;1Hsecond A\x1b[2;1Hsecond B",
    );
    defer allocator.free(text);

    try std.testing.expectEqualStrings("second A\nsecond B", text);
}

test "erase in display clears forward from the cursor" {
    const allocator = std.testing.allocator;
    const text = try renderAfterOwned(allocator, 10, 3, "keep\r\n\x1b[2;1Hgone\x1b[2;1H\x1b[0J");
    defer allocator.free(text);

    try std.testing.expectEqualStrings("keep", text);
}

test "erase in line clears back to the start" {
    const allocator = std.testing.allocator;
    const text = try renderAfterOwned(allocator, 12, 2, "abcdefgh\x1b[1;4H\x1b[1K");
    defer allocator.free(text);

    try std.testing.expectEqualStrings("    efgh", text);
}

test "text wraps at the last column, and only once written past" {
    const allocator = std.testing.allocator;
    // Exactly five characters on a five-column screen must not push a line.
    const exact = try renderAfterOwned(allocator, 5, 3, "abcde");
    defer allocator.free(exact);
    try std.testing.expectEqualStrings("abcde", exact);

    const over = try renderAfterOwned(allocator, 5, 3, "abcdefg");
    defer allocator.free(over);
    try std.testing.expectEqualStrings("abcde\nfg", over);
}

test "the screen scrolls when the last row fills" {
    const allocator = std.testing.allocator;
    const text = try renderAfterOwned(allocator, 6, 3, "one\r\ntwo\r\nthree\r\nfour");
    defer allocator.free(text);

    try std.testing.expectEqualStrings("two\nthree\nfour", text);
}

test "a character split across two writes is reassembled" {
    const allocator = std.testing.allocator;
    var screen = try mod.VtScreen.init(allocator, 10, 2);
    defer screen.deinit();

    // "✓" is E2 9C 93; cut it after its first byte.
    try screen.write("ok \xe2");
    try screen.write("\x9c\x93 go");

    const text = try screen.renderOwned(allocator);
    defer allocator.free(text);
    try std.testing.expectEqualStrings("ok ✓ go", text);
}

test "a broken character costs one cell, and the text after it survives" {
    const allocator = std.testing.allocator;
    var screen = try mod.VtScreen.init(allocator, 20, 2);
    defer screen.deinit();

    // A lead byte cut short within a write, then across two writes.
    try screen.write("a\xe2bc d\xe2\x9c");
    try screen.write("ef");

    const text = try screen.renderOwned(allocator);
    defer allocator.free(text);
    try std.testing.expectEqualStrings("a\u{fffd}bc d\u{fffd}ef", text);
}

test "a sequence split across two writes still applies" {
    const allocator = std.testing.allocator;
    var screen = try mod.VtScreen.init(allocator, 12, 2);
    defer screen.deinit();

    try screen.write("abc\x1b[1");
    try screen.write(";1Hxy");

    const text = try screen.renderOwned(allocator);
    defer allocator.free(text);
    try std.testing.expectEqualStrings("xyc", text);
}

test "insert and delete characters shift the rest of the row" {
    const allocator = std.testing.allocator;
    const deleted = try renderAfterOwned(allocator, 10, 2, "abcdef\x1b[1;2H\x1b[2P");
    defer allocator.free(deleted);
    try std.testing.expectEqualStrings("adef", deleted);

    const inserted = try renderAfterOwned(allocator, 10, 2, "abcdef\x1b[1;2H\x1b[2@");
    defer allocator.free(inserted);
    try std.testing.expectEqualStrings("a  bcdef", inserted);
}

test "insert and delete lines shift the rows below" {
    const allocator = std.testing.allocator;
    const deleted = try renderAfterOwned(allocator, 8, 4, "a\r\nb\r\nc\x1b[2;1H\x1b[1M");
    defer allocator.free(deleted);
    try std.testing.expectEqualStrings("a\nc", deleted);

    const inserted = try renderAfterOwned(allocator, 8, 4, "a\r\nb\x1b[2;1H\x1b[1L");
    defer allocator.free(inserted);
    try std.testing.expectEqualStrings("a\n\nb", inserted);
}

test "blank rows between content survive but trailing ones do not" {
    const allocator = std.testing.allocator;
    const text = try renderAfterOwned(allocator, 8, 6, "top\x1b[3;1Hmiddle");
    defer allocator.free(text);

    try std.testing.expectEqualStrings("top\n\nmiddle", text);
}

test "resize keeps what still fits and clamps the cursor" {
    const allocator = std.testing.allocator;
    var screen = try mod.VtScreen.init(allocator, 20, 4);
    defer screen.deinit();

    try screen.write("hello world");
    try screen.resize(8, 2);

    const text = try screen.renderOwned(allocator);
    defer allocator.free(text);
    try std.testing.expectEqualStrings("hello wo", text);
    try std.testing.expect(screen.cursor_column <= screen.columns);
    try std.testing.expect(screen.cursor_row < screen.rows);
}

test "a sequence with an intermediate byte is not taken for the one without" {
    const allocator = std.testing.allocator;
    // `CSI 1 SP @` (shift left) and `CSI 2 SP q` (cursor shape), not an
    // insert-characters and nothing.
    const text = try renderAfterOwned(allocator, 10, 2, "abc\x1b[1G\x1b[1 @\x1b[2 qX");
    defer allocator.free(text);
    try std.testing.expectEqualStrings("Xbc", text);
}

test "a private sequence paints nothing" {
    const allocator = std.testing.allocator;
    // Cursor hide, bracketed paste, alternate screen: all modes, no painting.
    const text = try renderAfterOwned(allocator, 12, 2, "\x1b[?25lkeep\x1b[?2004h\x1b[?1049h");
    defer allocator.free(text);

    try std.testing.expectEqualStrings("keep", text);
}

test "an oversized screen is refused rather than allocated" {
    const allocator = std.testing.allocator;
    var screen = try mod.VtScreen.init(allocator, 60000, 60000);
    defer screen.deinit();

    try std.testing.expectEqual(mod.VtScreen.max_dimension, screen.columns);
    try std.testing.expectEqual(mod.VtScreen.max_dimension, screen.rows);
}

test "screen moves from the final column after a line that fills it" {
    const allocator = std.testing.allocator;
    const cases = [_]struct {
        const Self = @This();

        bytes: []const u8,
        rendered: []const u8,
    }{
        // Backspace and cursor-left start from the last character, as a
        // shell's line editor expects of a line exactly the screen's width.
        .{ .bytes = "abcde\x08X", .rendered = "abcXe" },
        .{ .bytes = "abcde\x1b[DX", .rendered = "abcXe" },
        // A row move keeps the column at the final one.
        .{ .bytes = "\r\nabcde\x1b[AX", .rendered = "    X\nabcde" },
        .{ .bytes = "abcde\nX", .rendered = "abcde\n    X" },
        // And the deferred wrap still happens when text comes next.
        .{ .bytes = "abcdeX", .rendered = "abcde\nX" },
    };
    for (cases) |case| {
        const rendered = try renderAfterOwned(allocator, 5, 3, case.bytes);
        defer allocator.free(rendered);
        try std.testing.expectEqualStrings(case.rendered, rendered);
    }
}

test "screen keeps the visible rows when the scrollback is cleared" {
    const allocator = std.testing.allocator;
    const rendered = try renderAfterOwned(allocator, 10, 3, "keep\x1b[3J");
    defer allocator.free(rendered);
    try std.testing.expectEqualStrings("keep", rendered);
}

test "screen homes the column when it inserts or deletes rows" {
    const allocator = std.testing.allocator;
    const inserted = try renderAfterOwned(allocator, 10, 3, "ab\x1b[1;3H\x1b[1Lxy");
    defer allocator.free(inserted);
    try std.testing.expectEqualStrings("xy\nab", inserted);
    const deleted = try renderAfterOwned(allocator, 10, 3, "ab\r\ncd\x1b[1;3H\x1b[1Mxy");
    defer allocator.free(deleted);
    try std.testing.expectEqualStrings("xy", deleted);
}

/// A terminal screen with a history, for the tests of `.terminal` mode.
///
/// - `allocator`: backs the screen.
/// - `columns`: screen width.
/// - `rows`: screen height.
/// - Returns: the screen; propagates allocation failure.
fn terminalScreen(allocator: std.mem.Allocator, columns: u16, rows: u16) !mod.VtScreen {
    return mod.VtScreen.initWithOptions(allocator, columns, rows, .{ .mode = .terminal, .scrollback_limit = 100 });
}

test "SGR sets colours and attributes cell by cell" {
    const allocator = std.testing.allocator;
    var screen = try mod.VtScreen.init(allocator, 20, 2);
    defer screen.deinit();

    try screen.write("\x1b[1;31mR\x1b[0m\x1b[38;5;200mI\x1b[48;2;1;2;3mT\x1b[0;7;4;3;94mX\x1b[22;27mY\x1b[mZ");
    try std.testing.expect(screen.styles[0].bold);
    try std.testing.expect(screen.styles[0].foreground.eql(.{ .indexed = 1 }));
    try std.testing.expect(screen.styles[1].foreground.eql(.{ .indexed = 200 }));
    try std.testing.expect(!screen.styles[1].bold);
    try std.testing.expect(screen.styles[2].background.eql(.{ .rgb = .{ 1, 2, 3 } }));
    try std.testing.expect(screen.styles[3].inverse and screen.styles[3].underline and screen.styles[3].italic);
    try std.testing.expect(screen.styles[3].foreground.eql(.{ .indexed = 12 }));
    try std.testing.expect(!screen.styles[4].inverse and screen.styles[4].underline);
    try std.testing.expect(screen.styles[5].eql(.{}));
    // The text is the same as without the colours.
    const text = try screen.renderOwned(allocator);
    defer allocator.free(text);
    try std.testing.expectEqualStrings("RITXYZ", text);
}

test "a truncated extended colour is dropped rather than read past the end" {
    const allocator = std.testing.allocator;
    var screen = try mod.VtScreen.init(allocator, 10, 1);
    defer screen.deinit();
    try screen.write("\x1b[38;2;10mA\x1b[48;5mB");
    try std.testing.expect(screen.styles[0].foreground.eql(.default));
    try std.testing.expect(screen.styles[1].background.eql(.default));
}

test "an erase leaves the pen's background" {
    const allocator = std.testing.allocator;
    var screen = try mod.VtScreen.init(allocator, 6, 2);
    defer screen.deinit();
    try screen.write("abc\x1b[44m\x1b[1;2H\x1b[K");
    try std.testing.expect(screen.styles[0].background.eql(.default));
    try std.testing.expect(screen.styles[1].background.eql(.{ .indexed = 4 }));
    try std.testing.expect(screen.styles[5].background.eql(.{ .indexed = 4 }));
}

test "lines scrolled off the top are kept in the history, oldest first" {
    const allocator = std.testing.allocator;
    var screen = try mod.VtScreen.initWithOptions(allocator, 8, 2, .{ .scrollback_limit = 2 });
    defer screen.deinit();

    try screen.write("one\r\ntwo\r\n\x1b[32mthree\x1b[m\r\nfour");
    try std.testing.expectEqual(@as(usize, 2), screen.historyCount());
    try std.testing.expectEqual(@as(usize, 4), screen.lineCount());
    try std.testing.expectEqual(@as(usize, 3), screen.line(0).cells.len);
    try std.testing.expectEqual(@as(u21, 'o'), screen.line(0).character(0));
    try std.testing.expectEqual(@as(u21, 't'), screen.line(1).character(0));
    try std.testing.expectEqual(@as(u21, 't'), screen.line(2).character(0));
    try std.testing.expect(screen.line(2).style(0).foreground.eql(.{ .indexed = 2 }));
    try std.testing.expectEqual(@as(u21, 'f'), screen.line(3).character(0));

    // Full: the oldest goes, and is counted.
    try screen.write("\r\nfive");
    try std.testing.expectEqual(@as(usize, 2), screen.historyCount());
    try std.testing.expectEqual(@as(u64, 1), screen.history_dropped);
    try std.testing.expectEqual(@as(u21, 'w'), screen.line(0).character(1));

    // ED 3 forgets it, and the screen stays.
    try screen.write("\x1b[3J");
    try std.testing.expectEqual(@as(usize, 0), screen.historyCount());
    const text = try screen.renderOwned(allocator);
    defer allocator.free(text);
    try std.testing.expectEqualStrings("four\nfive", text);
}

test "deleting the top line is not a scroll into the history" {
    const allocator = std.testing.allocator;
    var screen = try terminalScreen(allocator, 8, 3);
    defer screen.deinit();
    try screen.write("a\r\nb\x1b[1;1H\x1b[M");
    try std.testing.expectEqual(@as(usize, 0), screen.historyCount());
}

test "the alternate screen comes and goes, and the main screen and cursor come back" {
    const allocator = std.testing.allocator;
    var screen = try terminalScreen(allocator, 10, 3);
    defer screen.deinit();

    try screen.write("main\x1b[?1049h");
    try std.testing.expect(screen.alternate);
    try std.testing.expectEqual(@as(u21, ' '), screen.cells[0]);
    try screen.write("\x1b[2;1Halt\r\n\r\n\r\nmore");
    // The alternate screen keeps no history.
    try std.testing.expectEqual(@as(usize, 0), screen.historyCount());
    try screen.write("\x1b[?1049l");
    try std.testing.expect(!screen.alternate);
    const text = try screen.renderOwned(allocator);
    defer allocator.free(text);
    try std.testing.expectEqualStrings("main", text);
    try std.testing.expectEqual(@as(u16, 4), screen.cursor_column);
    try std.testing.expectEqual(@as(u16, 0), screen.cursor_row);
}

test "a capture ignores the alternate screen and the scroll region" {
    const allocator = std.testing.allocator;
    const text = try renderAfterOwned(allocator, 10, 3, "keep\x1b[?1049h\x1b[2;3r\x1b[3;1Hx\r\ny");
    defer allocator.free(text);
    try std.testing.expectEqualStrings("\nx\ny", text);
}

test "a scroll region scrolls only its own rows" {
    const allocator = std.testing.allocator;
    var screen = try terminalScreen(allocator, 10, 4);
    defer screen.deinit();

    try screen.write("head\x1b[2;3r\x1b[2;1Hone\r\ntwo\r\nthree\x1b[r\x1b[4;1Hfoot");
    const text = try screen.renderOwned(allocator);
    defer allocator.free(text);
    try std.testing.expectEqualStrings("head\ntwo\nthree\nfoot", text);
    // A region that is not the whole screen keeps nothing.
    try std.testing.expectEqual(@as(usize, 0), screen.historyCount());

    // Reverse index at the region's top scrolls it down.
    try screen.write("\x1b[2;3r\x1b[2;1H\x1bM");
    const reversed = try screen.renderOwned(allocator);
    defer allocator.free(reversed);
    try std.testing.expectEqualStrings("head\n\ntwo\nfoot", reversed);
}

test "origin mode counts rows from the region's top" {
    const allocator = std.testing.allocator;
    var screen = try terminalScreen(allocator, 10, 5);
    defer screen.deinit();
    try screen.write("\x1b[2;4r\x1b[?6h\x1b[1;1Hx\x1b[9;1Hy");
    try std.testing.expectEqual(@as(u21, 'x'), screen.cells[10]);
    try std.testing.expectEqual(@as(u21, 'y'), screen.cells[30]);
}

test "a terminal answers the queries a program waits on" {
    const allocator = std.testing.allocator;
    var screen = try terminalScreen(allocator, 20, 5);
    defer screen.deinit();
    screen.setReplyColors(.{ 0xff, 0xff, 0xff }, .{ 0x12, 0x34, 0x56 });

    try screen.write("\x1b[3;5H\x1b[6n\x1b[c\x1b[5n\x1b]11;?\x07");
    try std.testing.expectEqualStrings("\x1b[3;5R\x1b[?1;2c\x1b[0n\x1b]11;rgb:1212/3434/5656\x1b\\", screen.pendingReplies());
    screen.clearReplies();
    try std.testing.expectEqualStrings("", screen.pendingReplies());

    // A capture answers nothing: nobody reads its replies.
    var capture = try mod.VtScreen.init(allocator, 20, 5);
    defer capture.deinit();
    try capture.write("\x1b[6n\x1b[c");
    try std.testing.expectEqualStrings("", capture.pendingReplies());
}

test "the modes a program sets are kept" {
    const allocator = std.testing.allocator;
    var screen = try terminalScreen(allocator, 20, 5);
    defer screen.deinit();

    try screen.write("\x1b[?25l\x1b[?2004h\x1b[?1h\x1b[?1002;1006h\x1b[5 q\x1b=");
    try std.testing.expect(!screen.cursor_visible);
    try std.testing.expect(screen.bracketed_paste);
    try std.testing.expect(screen.application_cursor);
    try std.testing.expect(screen.application_keypad);
    try std.testing.expectEqual(mod.VtMouseTracking.buttonMotion, screen.mouse_tracking);
    try std.testing.expect(screen.mouse_sgr);
    try std.testing.expectEqual(mod.VtCursorShape.bar, screen.cursor_shape);

    try screen.write("\x1b[?25h\x1b[?2004l\x1b[?1l\x1b[?1002l\x1b>");
    try std.testing.expect(screen.cursor_visible);
    try std.testing.expect(!screen.bracketed_paste);
    try std.testing.expect(!screen.application_cursor);
    try std.testing.expect(!screen.application_keypad);
    try std.testing.expectEqual(mod.VtMouseTracking.off, screen.mouse_tracking);

    // RIS puts them back.
    try screen.write("\x1b[?25l\x1b[31mx\x1bc");
    try std.testing.expect(screen.cursor_visible);
    try std.testing.expect(screen.pen.eql(.{}));
}

test "the window title is kept, cut at a character boundary" {
    const allocator = std.testing.allocator;
    var screen = try mod.VtScreen.init(allocator, 20, 2);
    defer screen.deinit();
    try screen.write("\x1b]0;first\x07\x1b]2;second\x1b\\");
    try std.testing.expectEqualStrings("second", screen.title());

    var long: [mod.VtScreen.max_title + 2]u8 = @splat('a');
    // A two-byte character straddling the limit is dropped whole.
    long[mod.VtScreen.max_title - 1] = 0xc3;
    long[mod.VtScreen.max_title] = 0xa9;
    try screen.write("\x1b]2;");
    try screen.write(&long);
    try screen.write("\x07");
    try std.testing.expectEqual(mod.VtScreen.max_title - 1, screen.title().len);
}

test "a terminal gives a wide character two cells and a combining mark none" {
    const allocator = std.testing.allocator;
    var screen = try terminalScreen(allocator, 5, 2);
    defer screen.deinit();

    try screen.write("中a\u{301}b");
    try std.testing.expectEqual(@as(u21, '中'), screen.cells[0]);
    try std.testing.expectEqual(mod.VtScreen.wide_continuation, screen.cells[1]);
    try std.testing.expectEqual(@as(u21, 'a'), screen.cells[2]);
    try std.testing.expectEqual(@as(u21, 'b'), screen.cells[3]);
    try std.testing.expectEqual(@as(u16, 4), screen.cursor_column);
    // One column left: the wide character wraps whole.
    try screen.write("文");
    try std.testing.expectEqual(@as(u21, ' '), screen.cells[4]);
    try std.testing.expectEqual(@as(u21, '文'), screen.cells[5]);
    const text = try screen.renderOwned(allocator);
    defer allocator.free(text);
    try std.testing.expectEqualStrings("中ab\n文", text);
    // Overwriting half of one blanks the other half.
    try screen.write("\x1b[1;2Hx");
    try std.testing.expectEqual(@as(u21, ' '), screen.cells[0]);
}

test "a terminal without autowrap overwrites its last column" {
    const allocator = std.testing.allocator;
    var screen = try terminalScreen(allocator, 4, 2);
    defer screen.deinit();
    try screen.write("\x1b[?7labcdef");
    const text = try screen.renderOwned(allocator);
    defer allocator.free(text);
    try std.testing.expectEqualStrings("abcf", text);
}

test "REP repeats the last character" {
    const allocator = std.testing.allocator;
    var screen = try terminalScreen(allocator, 10, 2);
    defer screen.deinit();
    try screen.write("-\x1b[4b");
    const text = try screen.renderOwned(allocator);
    defer allocator.free(text);
    try std.testing.expectEqualStrings("-----", text);
}

test "a shorter terminal keeps the cursor's row and sends the rows above to the history" {
    const allocator = std.testing.allocator;
    var screen = try terminalScreen(allocator, 10, 4);
    defer screen.deinit();
    try screen.write("one\r\ntwo\r\nthree\r\n$ ");
    try screen.resize(10, 2);
    try std.testing.expectEqual(@as(u16, 1), screen.cursor_row);
    try std.testing.expectEqual(@as(usize, 2), screen.historyCount());
    const text = try screen.renderOwned(allocator);
    defer allocator.free(text);
    try std.testing.expectEqualStrings("three\n$", text);
    // The alternate grid is resized with it.
    try screen.write("\x1b[?1049hX\x1b[?1049l");
    try std.testing.expectEqual(@as(usize, 20), screen.other_cells.len);
}

test "the bell is counted" {
    const allocator = std.testing.allocator;
    var screen = try mod.VtScreen.init(allocator, 4, 1);
    defer screen.deinit();
    try screen.write("\x07a\x07");
    try std.testing.expectEqual(@as(u32, 2), screen.bell_count);
}

test "saving the cursor on the alternate screen leaves the main screen's alone" {
    const allocator = std.testing.allocator;
    var screen = try terminalScreen(allocator, 20, 5);
    defer screen.deinit();

    // A full-screen program that saves and restores the cursor itself.
    try screen.write("\x1b[3;7H\x1b[?1049h\x1b[1;1H\x1b7\x1b[5;1H\x1b8\x1b[?1049l");
    try std.testing.expectEqual(@as(u16, 2), screen.cursor_row);
    try std.testing.expectEqual(@as(u16, 6), screen.cursor_column);
}

test "a shorter terminal keeps the main screen's prompt under the alternate screen" {
    const allocator = std.testing.allocator;
    var screen = try terminalScreen(allocator, 10, 6);
    defer screen.deinit();

    try screen.write("a\r\nb\r\nc\r\nd\r\ne\r\n$ \x1b[?1049h\x1b[6;1Hvim");
    try screen.resize(10, 3);
    // The alternate screen keeps its own cursor's row, and no history.
    try std.testing.expectEqual(@as(u16, 2), screen.cursor_row);
    try std.testing.expectEqual(@as(usize, 3), screen.historyCount());

    try screen.write("\x1b[?1049l");
    const text = try screen.renderOwned(allocator);
    defer allocator.free(text);
    try std.testing.expectEqualStrings("d\ne\n$", text);
    try std.testing.expectEqual(@as(u16, 2), screen.cursor_row);
    try std.testing.expectEqual(@as(u16, 2), screen.cursor_column);
    try std.testing.expectEqual(@as(u21, 'c'), screen.line(2).character(0));
}

test "a reply that cannot be allocated is dropped, and the stream goes on" {
    var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{});
    var screen = try terminalScreen(failing.allocator(), 10, 3);
    defer screen.deinit();

    // Every allocation from here on fails.
    failing.fail_index = failing.alloc_index;
    try screen.write("\x1b[6n\x1b[2;1Hok");
    try std.testing.expectEqualStrings("", screen.pendingReplies());
    const text = try screen.renderOwned(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("\nok", text);
}

test "RIS resets a capture's pen and modes as well as its text" {
    const allocator = std.testing.allocator;
    var screen = try mod.VtScreen.init(allocator, 10, 2);
    defer screen.deinit();

    try screen.write("old\x1b[31;1m\x1b[?25l\x1b7\x1bcx\x1b8");
    try std.testing.expect(screen.styles[0].eql(.{}));
    try std.testing.expect(screen.cursor_visible);
    try std.testing.expectEqual(@as(u16, 0), screen.cursor_column);
    const text = try screen.renderOwned(allocator);
    defer allocator.free(text);
    try std.testing.expectEqualStrings("x", text);
}

test "the alternate screen is cleared alike coming and going" {
    const allocator = std.testing.allocator;
    var screen = try terminalScreen(allocator, 4, 2);
    defer screen.deinit();

    // 1047 clears on the way out; 47 shows that screen again as it was left.
    try screen.write("\x1b[44m\x1b[?1047hX\x1b[?1047l\x1b[?47h");
    try std.testing.expectEqual(@as(u21, ' '), screen.cells[0]);
    try std.testing.expect(screen.styles[0].background.eql(.{ .indexed = 4 }));
}

test "REP repeats nothing after anything but a printed character" {
    const allocator = std.testing.allocator;
    var screen = try terminalScreen(allocator, 10, 2);
    defer screen.deinit();
    try screen.write("a\r\x1b[3bx\x1b[1m\x1b[2b");
    const text = try screen.renderOwned(allocator);
    defer allocator.free(text);
    try std.testing.expectEqualStrings("x", text);
}

test "an edit that parts a wide character blanks both its halves" {
    const allocator = std.testing.allocator;
    const cases = [_]struct {
        const Self = @This();

        columns: u16,
        bytes: []const u8,
        rendered: []const u8,
    }{
        // Erase in line from its second half; erase in display up to its first.
        .{ .columns = 5, .bytes = "中文\x1b[1;2H\x1b[K", .rendered = "" },
        .{ .columns = 5, .bytes = "中文\x1b[1;3H\x1b[1J", .rendered = "" },
        // Erase characters over its first half.
        .{ .columns = 5, .bytes = "中文\x1b[1;3H\x1b[1X", .rendered = "中" },
        // Delete at its second half: the rest moves up whole.
        .{ .columns = 5, .bytes = "中文x\x1b[1;2H\x1b[P", .rendered = " 文x" },
        // Insert at its second half, and push one half off the end.
        .{ .columns = 5, .bytes = "中文\x1b[1;2H\x1b[@", .rendered = "   文" },
        .{ .columns = 4, .bytes = "ab中\x1b[1;1H\x1b[@", .rendered = " ab" },
    };
    for (cases) |case| {
        var screen = try terminalScreen(allocator, case.columns, 2);
        defer screen.deinit();
        try screen.write(case.bytes);
        const rendered = try screen.renderOwned(allocator);
        defer allocator.free(rendered);
        try std.testing.expectEqualStrings(case.rendered, rendered);
        for (screen.cells, 0..) |cell, index| {
            // No second half without its first.
            if (cell == mod.VtScreen.wide_continuation) try std.testing.expect(index % case.columns > 0 and screen.cells[index - 1] != ' ');
        }
    }
}

test "a narrower terminal drops a wide character its new edge cuts" {
    const allocator = std.testing.allocator;
    var screen = try terminalScreen(allocator, 3, 2);
    defer screen.deinit();
    try screen.write("a中");
    try screen.resize(2, 2);
    try std.testing.expectEqual(@as(u21, ' '), screen.cells[1]);
    const text = try screen.renderOwned(allocator);
    defer allocator.free(text);
    try std.testing.expectEqualStrings("a", text);
}

test "DECSC saves the origin and autowrap modes with the cursor" {
    const allocator = std.testing.allocator;
    var screen = try terminalScreen(allocator, 10, 5);
    defer screen.deinit();
    try screen.write("\x1b[2;4r\x1b[?6h\x1b[?7l\x1b7\x1b[?6l\x1b[?7h\x1b8");
    try std.testing.expect(screen.origin_mode);
    try std.testing.expect(!screen.autowrap);
}

test "a window title keeps no controls and no invalid UTF-8" {
    const allocator = std.testing.allocator;
    var screen = try mod.VtScreen.init(allocator, 20, 2);
    defer screen.deinit();
    // C0 (SOH), a stray byte, and C1 (NEL, as C2 85).
    try screen.write("\x1b]2;a\x01b\xffc\xc2\x85d\x07");
    try std.testing.expectEqualStrings("ab\u{fffd}cd", screen.title());
}

test "REP stops at the bottom margin rather than scroll" {
    const allocator = std.testing.allocator;
    var screen = try terminalScreen(allocator, 4, 3);
    defer screen.deinit();

    try screen.write("\x1b[2;1H-\x1b[100b");
    try std.testing.expectEqual(@as(usize, 0), screen.historyCount());
    const filled = try screen.renderOwned(allocator);
    defer allocator.free(filled);
    try std.testing.expectEqualStrings("\n----\n----", filled);

    // Wide characters by whole rows; a scroll region's margin; no autowrap.
    var wide = try terminalScreen(allocator, 5, 2);
    defer wide.deinit();
    try wide.write("中\x1b[9b");
    const doubled = try wide.renderOwned(allocator);
    defer allocator.free(doubled);
    try std.testing.expectEqualStrings("中中\n中中", doubled);
    try std.testing.expectEqual(@as(usize, 0), wide.historyCount());

    var region = try terminalScreen(allocator, 3, 4);
    defer region.deinit();
    try region.write("\x1b[1;2r\x1b[1;1Hx\x1b[50b");
    const margined = try region.renderOwned(allocator);
    defer allocator.free(margined);
    try std.testing.expectEqualStrings("xxx\nxxx", margined);

    var unwrapped = try terminalScreen(allocator, 4, 2);
    defer unwrapped.deinit();
    try unwrapped.write("\x1b[?7la\x1b[50b");
    try std.testing.expectEqual(@as(u16, 0), unwrapped.cursor_row);
}

test "DEC Special Graphics draws an ncurses box as lines" {
    const allocator = std.testing.allocator;
    // smacs / rmacs, as xterm's terminfo has them.
    const text = try renderAfterOwned(allocator, 10, 3, "\x1b(0lqqk\x1b(B\r\n\x1b(0x\x1b(Bab\x1b(0x\x1b(B\r\n\x1b(0mqqj\x1b(B ok");
    defer allocator.free(text);
    try std.testing.expectEqualStrings("┌──┐\n│ab│\n└──┘ ok", text);
}

test "SO and SI switch between G0 and G1" {
    const allocator = std.testing.allocator;
    // The linux and screen terminfo entries: G1 designated once, shifted in and out.
    const text = try renderAfterOwned(allocator, 10, 1, "\x1b)0a\x0eqx\x0fq#\x1b(A#");
    defer allocator.free(text);
    try std.testing.expectEqualStrings("a─│q#£", text);
}

test "DECSC keeps the character sets, and RIS puts ASCII back" {
    const allocator = std.testing.allocator;
    var screen = try terminalScreen(allocator, 10, 2);
    defer screen.deinit();
    try screen.write("\x1b(0\x1b7\x1b(Bq\x1b8q\x1bcq");
    const text = try screen.renderOwned(allocator);
    defer allocator.free(text);
    try std.testing.expectEqualStrings("q", text);
    try std.testing.expectEqual(@as(u21, 'q'), screen.cells[0]);

    try screen.write("\x1b(0\x1b7\x1b(Bq\x1b8q");
    try std.testing.expectEqual(@as(u21, 'q'), screen.cells[0]);
    try std.testing.expectEqual(@as(u21, 0x2500), screen.cells[1]);
}

test "REP repeats a line-drawing character as drawn" {
    const allocator = std.testing.allocator;
    var screen = try terminalScreen(allocator, 10, 1);
    defer screen.deinit();
    try screen.write("\x1b(0q\x1b[3b");
    const text = try screen.renderOwned(allocator);
    defer allocator.free(text);
    try std.testing.expectEqualStrings("────", text);
}

test "insert mode pushes the rest of the row right" {
    const allocator = std.testing.allocator;
    const text = try renderAfterOwned(allocator, 8, 1, "abcdef\x1b[1;3H\x1b[4hXY\x1b[4lZ");
    defer allocator.free(text);
    // XY go in before `c`; Z replaces it again once the mode is off; `f` and
    // `e` are pushed off the end.
    try std.testing.expectEqualStrings("abXYZdef", text);
}

test "insert mode keeps a wide character whole or not at all" {
    const allocator = std.testing.allocator;
    var whole = try terminalScreen(allocator, 6, 1);
    defer whole.deinit();
    try whole.write("ab\u{4e2d}cd\x1b[1;1H\x1b[4h\u{4e2d}");
    const moved = try whole.renderOwned(allocator);
    defer allocator.free(moved);
    // The new wide character pushes the old one right; `c` and `d` go off the end.
    try std.testing.expectEqualStrings("\u{4e2d}ab\u{4e2d}", moved);

    var parted = try terminalScreen(allocator, 5, 1);
    defer parted.deinit();
    try parted.write("ab\u{4e2d}c\x1b[1;1H\x1b[4h\u{4e2d}");
    const dropped = try parted.renderOwned(allocator);
    defer allocator.free(dropped);
    // The right edge would part the old one, so both its halves go.
    try std.testing.expectEqualStrings("\u{4e2d}ab", dropped);
}

test "RIS turns insert mode off" {
    const allocator = std.testing.allocator;
    var screen = try terminalScreen(allocator, 6, 1);
    defer screen.deinit();
    try screen.write("\x1b[4h");
    try std.testing.expect(screen.insert_mode);
    try screen.write("\x1bc");
    try std.testing.expect(!screen.insert_mode);
}

test "tab stops are every eight columns until a program sets its own" {
    const allocator = std.testing.allocator;
    var screen = try mod.VtScreen.init(allocator, 30, 1);
    defer screen.deinit();
    try screen.write("a\tb");
    try std.testing.expectEqual(@as(u21, 'b'), screen.cells[8]);

    // Clear them all, set stops at columns 3 and 12, and tab twice from the start.
    try screen.write("\r\x1b[3g\x1b[1;4H\x1bH\x1b[1;13H\x1bH\r\tx\ty\tz");
    try std.testing.expectEqual(@as(u21, 'x'), screen.cells[3]);
    try std.testing.expectEqual(@as(u21, 'y'), screen.cells[12]);
    // Past the last stop, a tab goes to the last column.
    try std.testing.expectEqual(@as(u21, 'z'), screen.cells[29]);

    // TBC 0 clears the stop under the cursor only.
    try screen.write("\x1b[1;4H\x1b[g\r\tw");
    try std.testing.expectEqual(@as(u21, 'w'), screen.cells[12]);
}

test "CHT and CBT move by tab stops, stopping at the row's ends" {
    const allocator = std.testing.allocator;
    var screen = try mod.VtScreen.init(allocator, 30, 1);
    defer screen.deinit();
    try screen.write("\x1b[2I");
    try std.testing.expectEqual(@as(u16, 16), screen.cursor_column);
    try screen.write("\x1b[Z");
    try std.testing.expectEqual(@as(u16, 8), screen.cursor_column);
    try screen.write("\x1b[1;12H\x1b[Z");
    try std.testing.expectEqual(@as(u16, 8), screen.cursor_column);
    try screen.write("\x1b[9Z");
    try std.testing.expectEqual(@as(u16, 0), screen.cursor_column);
    try screen.write("\x1b[9I");
    try std.testing.expectEqual(@as(u16, 29), screen.cursor_column);
}

test "a wider screen gains default stops, and RIS puts them all back" {
    const allocator = std.testing.allocator;
    var screen = try mod.VtScreen.init(allocator, 10, 1);
    defer screen.deinit();
    try screen.write("\x1b[3g\x1b[1;3H\x1bH");
    try screen.resize(30, 1);
    try screen.write("\r\t");
    try std.testing.expectEqual(@as(u16, 2), screen.cursor_column);
    // Column 8 was within the old width, so it stays cleared; 16 is new.
    try screen.write("\t");
    try std.testing.expectEqual(@as(u16, 16), screen.cursor_column);

    try screen.write("\x1bc\t");
    try std.testing.expectEqual(@as(u16, 8), screen.cursor_column);
}

test "DECSTR puts the editing modes back and leaves the text" {
    const allocator = std.testing.allocator;
    var screen = try terminalScreen(allocator, 10, 4);
    defer screen.deinit();
    try screen.write("keep\x1b[2;3r\x1b[?6h\x1b[?7l\x1b[4h\x1b(0\x1b[?1h\x1b=\x1b[?25l\x1b[1m\x1b[?2004h\x1b[3g");
    try screen.write("\x1b[!p");
    try std.testing.expectEqual(@as(u16, 0), screen.scroll_top);
    try std.testing.expectEqual(@as(u16, 3), screen.scroll_bottom);
    try std.testing.expect(!screen.origin_mode and screen.autowrap and !screen.insert_mode);
    try std.testing.expect(!screen.application_cursor and !screen.application_keypad and screen.cursor_visible);
    try std.testing.expect(screen.pen.eql(.{}));
    // What a soft reset leaves: the text, bracketed paste, the tab stops.
    try std.testing.expect(screen.bracketed_paste);
    // Origin mode is off, so row 2 is the screen's; the stops were all cleared,
    // so the tab goes to the last column.
    try screen.write("\x1b[2;1Hq\tx");
    const text = try screen.renderOwned(allocator);
    defer allocator.free(text);
    try std.testing.expectEqualStrings("keep\nq        x", text);
}

test "DECRQM reports a mode as set, reset or unknown" {
    const allocator = std.testing.allocator;
    var screen = try terminalScreen(allocator, 10, 2);
    defer screen.deinit();
    try screen.write("\x1b[?2026h\x1b[?2026$p\x1b[?2004$p\x1b[?1002h\x1b[?1002$p\x1b[?1000$p\x1b[?9999$p\x1b[4h\x1b[4$p\x1b[20$p");
    try std.testing.expectEqualStrings("\x1b[?2026;1$y\x1b[?2004;2$y\x1b[?1002;1$y\x1b[?1000;2$y\x1b[?9999;0$y\x1b[4;1$y\x1b[20;0$y", screen.pendingReplies());
    try std.testing.expect(screen.synchronized_output);
    try screen.write("\x1b[?2026l");
    try std.testing.expect(!screen.synchronized_output);
}

test "XTVERSION and the size report answer on a terminal only" {
    const allocator = std.testing.allocator;
    var screen = try terminalScreen(allocator, 80, 24);
    defer screen.deinit();
    try screen.write("\x1b[>q\x1b[18t\x1b[14t");
    const expected = "\x1bP>|zigtty(" ++ config.version ++ ")\x1b\\\x1b[8;24;80t";
    try std.testing.expectEqualStrings(expected, screen.pendingReplies());

    var capture = try mod.VtScreen.init(allocator, 80, 24);
    defer capture.deinit();
    try capture.write("\x1b[>q\x1b[18t\x1b[?25$p");
    try std.testing.expectEqualStrings("", capture.pendingReplies());
}

test "OSC 7 keeps the working directory, without its controls" {
    const allocator = std.testing.allocator;
    var screen = try mod.VtScreen.init(allocator, 10, 1);
    defer screen.deinit();
    try std.testing.expectEqualStrings("", screen.workingDirectory());
    try screen.write("\x1b]7;file://host/Users/me/my%20dir\x07");
    try std.testing.expectEqualStrings("file://host/Users/me/my%20dir", screen.workingDirectory());
    try screen.write("\x1b]7;file://host/a\x01b\x1b\\\x1bc");
    try std.testing.expectEqualStrings("file://host/ab", screen.workingDirectory());
}

test "reverse video and alternate scroll are recorded, and RIS clears them" {
    const allocator = std.testing.allocator;
    var screen = try terminalScreen(allocator, 10, 1);
    defer screen.deinit();
    try screen.write("\x1b[?5h\x1b[?1007h\x1b[?2026h");
    try std.testing.expect(screen.reverse_video and screen.alternate_scroll and screen.synchronized_output);
    try screen.write("\x1bc");
    try std.testing.expect(!screen.reverse_video and !screen.alternate_scroll and !screen.synchronized_output);
}

/// Whether any of a screen's flags or enum states differ between two
/// snapshots: the modes, which are all one or the other.
///
/// - `before`: the screen as it was.
/// - `after`: the screen as it is.
/// - Returns: true when a `bool` or enum field changed.
fn modeFieldsDiffer(before: *const mod.VtScreen, after: *const mod.VtScreen) bool {
    const info = @typeInfo(mod.VtScreen).@"struct";
    inline for (info.field_names, info.field_types) |name, field_type| {
        switch (@typeInfo(field_type)) {
            .bool, .@"enum" => if (@field(before, name) != @field(after, name)) return true,
            else => {},
        }
    }
    return false;
}

test "every mode a screen sets, a mode query reports, and no other" {
    const allocator = std.testing.allocator;
    var screen = try mod.VtScreen.initWithOptions(allocator, 4, 2, .{ .mode = .terminal });
    defer screen.deinit();
    var sequence: [16]u8 = undefined;
    // Past the highest mode in use (9001, win32 input).
    for (1..10_000) |number| {
        const mode: u16 = @intCast(number);
        for ([_]bool{ true, false }) |private| {
            // RIS puts every mode back, so each starts from the same screen.
            try screen.write("\x1bc");
            const before = screen;
            const marker = if (private) "?" else "";
            try screen.write(try std.mem.print(&sequence, "\x1b[{s}{d}h", .{ marker, mode }));
            const known = if (private) screen.privateModeSet(mode) else screen.modeSet(mode);
            if (known) |on| {
                // A mode the query knows is one setting turns on and resetting off.
                std.testing.expect(on) catch |err| {
                    log.err("mode {s}{d} reads as reset once set", .{ marker, mode });
                    return err;
                };
                try screen.write(try std.mem.print(&sequence, "\x1b[{s}{d}l", .{ marker, mode }));
                const off = if (private) screen.privateModeSet(mode) else screen.modeSet(mode);
                std.testing.expect(!off.?) catch |err| {
                    log.err("mode {s}{d} reads as set once reset", .{ marker, mode });
                    return err;
                };
            } else if (modeFieldsDiffer(&before, &screen)) {
                // Setting it changed the screen, but the query calls it unknown.
                log.err("mode {s}{d} is set but not reported", .{ marker, mode });
                return error.TestUnexpectedResult;
            }
        }
    }
}
