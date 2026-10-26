//! Documentation root.
//!
//! Zig's autodoc cannot root a module at `module.zig`, so this sibling exists
//! solely for the `docs` build step. It re-exports the barrel; the rest of the
//! module comes along with it.

const std = @import("std");
const log = std.log.scoped(.zigtty_root);

/// The library, whose barrel the docs are generated from.
pub const mod = @import("module.zig");

// -----------------------------------------------------------------------------
// Unit Tests

test {
    log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });
    std.testing.refAllDecls(@This());
}
