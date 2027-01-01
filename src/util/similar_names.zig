//! Finds the name that somebody has meant who has typed another one.

const std = @import("std");
const Allocator = std.mem.Allocator;
const distance = @import("sailor").arg.distance;

const Text = []const u8;

/// The three of `names` that are most like `word`, or fewer, the best one first. Less than half of
/// it may be another, and no more than three letters.
pub fn findSimilar(arena: Allocator, word: Text, names: []const Text) ![]const Text {
    const Name = struct {
        text: Text,
        distance: usize,

        fn isBetter(_: void, a: @This(), b: @This()) bool {
            return a.distance < b.distance;
        }
    };
    const distance_max = @min(3, (word.len + 1) / 2);
    var similar: std.ArrayList(Name) = .empty;
    for (names) |name| {
        const found = distance(word, name);
        if (found == 0 or found > distance_max or found >= word.len) continue;
        try similar.append(arena, .{ .text = name, .distance = found });
    }
    std.mem.sort(Name, similar.items, {}, Name.isBetter);
    const best = try arena.alloc(Text, @min(3, similar.items.len));
    for (best, similar.items[0..best.len]) |*text, name| text.* = name.text;
    return best;
}

/// Asks whether one of `names` was meant, each with `before` in front. Returns false if none is
/// like `word`.
pub fn suggest(
    arena: Allocator,
    w: *std.Io.Writer,
    word: Text,
    names: []const Text,
    before: Text,
) !bool {
    const similar = try findSimilar(arena, word, names);
    if (similar.len == 0) return false;
    try w.writeAll("\n  Did you mean?\n");
    for (similar) |name| try w.print("    {s}{s}\n", .{ before, name });
    return true;
}

test suggest {
    const names = [_]Text{ "run", "build", "list", "graph", "env", "lint", "lisp" };
    const cases = [_]struct { Text, Text }{
        .{ "rnu", "\n  Did you mean?\n    zr run\n    zr env\n" },
        .{ "biuld", "\n  Did you mean?\n    zr build\n" },
        .{ "lis", "\n  Did you mean?\n    zr list\n    zr lisp\n    zr lint\n" },
        // Not itself, and none that has nothing in common with it.
        .{ "graph", "" },
        .{ "xyz", "" },
        .{ "x", "" },
        .{ "", "" },
    };
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    for (cases) |case| {
        const word, const expected = case;
        var w: std.Io.Writer.Allocating = .init(arena_state.allocator());
        const has_any = try suggest(arena_state.allocator(), &w.writer, word, &names, "zr ");
        try std.testing.expectEqualStrings(expected, w.written());
        try std.testing.expectEqual(expected.len > 0, has_any);
    }
}
