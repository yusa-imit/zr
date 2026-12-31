//! Tiger Style assertion helpers, shared kingdom-wide until zuda ships them.
//!
//! `assert` documents a condition that must always hold; it is `std.debug.assert` and is
//! compiled out in ReleaseFast/ReleaseSmall, so it never protects data that reaches production
//! unchecked. `maybe` documents a condition that is legitimately sometimes true, so a reader does
//! not mistake silence for an oversight and does not "fix" it into a wrong `assert`.

const std = @import("std");

pub const assert = std.debug.assert;

/// No-op marker for a condition that is legitimately sometimes true and sometimes false.
pub fn maybe(ok: bool) void {
    _ = ok;
}

/// The order of names, for `std.mem.sort`.
pub fn isBefore(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

test "maybe accepts both true and false without side effects" {
    maybe(true);
    maybe(false);
}
