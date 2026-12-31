//! Words for a command of `sh`.

const std = @import("std");

const Allocator = std.mem.Allocator;
const Text = []const u8;

/// `word` as `sh` reads it back. It has quotes only if it needs them.
pub fn quote(arena: Allocator, word: Text) error{OutOfMemory}!Text {
    const is_plain = for (word) |char| switch (char) {
        'A'...'Z', 'a'...'z', '0'...'9', '_', '-', '.', '/', ':', '@', '%', '+', '=', ',' => {},
        else => break false,
    } else word.len > 0;
    if (is_plain) return word;
    const inner = try std.mem.replaceOwned(u8, arena, word, "'", "'\\''");
    return std.mem.concat(arena, u8, &.{ "'", inner, "'" });
}

/// `words` as one text.
pub fn join(arena: Allocator, words: []const Text) error{OutOfMemory}!Text {
    const quoted = try arena.alloc(Text, words.len);
    for (words, quoted) |word, *text| text.* = try quote(arena, word);
    return std.mem.join(arena, " ", quoted);
}

test join {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const words = [_]Text{ "--out=a,b", "it's", "", "a b", "$HOME", "x/y.z", "~", "*" };
    const text = try join(arena.allocator(), &words);
    try std.testing.expectEqualStrings("--out=a,b 'it'\\''s' '' 'a b' '$HOME' x/y.z '~' '*'", text);
    try std.testing.expectEqualStrings("", try join(arena.allocator(), &.{}));
}
