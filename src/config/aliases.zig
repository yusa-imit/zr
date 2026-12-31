//! Short names for commands: those of `zr alias add`, in `~/.zr/aliases.toml`, and those that the
//! user writes into the table `alias` of `~/.zrconfig`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const sigil = @import("sigil");
const environ = @import("../util/environ.zig");
const Tables = @import("file.zig").Tables;

const file_size_max = 1 << 20;

/// Names, each with its command.
pub const Table = Tables([]const u8);

pub const Aliases = struct {
    /// Of `~/.zrconfig`. They come first.
    written: Table = .empty,
    /// Of `~/.zr/aliases.toml`.
    added: Table = .empty,

    pub fn get(self: *const Aliases, name: []const u8) ?[]const u8 {
        return self.written.get(name) orelse self.added.get(name);
    }
};

/// What zr reads in a `.zrconfig`. Other tables may be there for others.
const Config = struct {
    alias: Table = .empty,

    pub const sigil_options = .{ .deny_unknown_fields = false };
};

/// Loads both files, as far as they are there. Logs what is wrong with one, and where. The result
/// lives as long as `arena`.
pub fn load(io: Io, arena: Allocator) !Aliases {
    const home = try homeOf(arena) orelse return .{};
    const path = try std.fs.path.join(arena, &.{ home, ".zrconfig" });
    const config = try read(Config, io, arena, path);
    const added = try read(Table, io, arena, try pathOfAdded(arena, home));
    return .{ .written = if (config) |one| one.alias else .empty, .added = added orelse .empty };
}

/// Writes `added` in place of what is there.
pub fn save(io: Io, arena: Allocator, added: *const Table) !void {
    const home = try homeOf(arena) orelse return error.HomeNotFound;
    const path = try pathOfAdded(arena, home);
    try Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(path).?);

    var text: Io.Writer.Allocating = .init(arena);
    try text.writer.writeAll("# Written by `zr alias`\n");
    var tree: sigil.core.ValueTree = undefined; // `init` sets it.
    tree.init(arena);
    defer tree.deinit();
    var problem: sigil.core.Diagnostics = undefined;
    const limits: sigil.toml.StringifyOptions = .{ .depth_max = 2 };
    try sigil.toml.stringify(Table, &tree, &text.writer, added.*, limits, &problem);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = text.written() });
}

fn homeOf(arena: Allocator) error{OutOfMemory}!?[]const u8 {
    for ([_][]const u8{ "HOME", "USERPROFILE" }) |name| {
        return environ.getOwned(arena, name) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => continue,
        };
    }
    return null;
}

fn pathOfAdded(arena: Allocator, home: []const u8) error{OutOfMemory}![]const u8 {
    return std.fs.path.join(arena, &.{ home, ".zr", "aliases.toml" });
}

fn read(comptime T: type, io: Io, arena: Allocator, path: []const u8) !?T {
    const limit: Io.Limit = .limited(file_size_max);
    const text = Io.Dir.cwd().readFileAlloc(io, path, arena, limit) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => |e| return e,
    };
    const tree = try arena.create(sigil.core.ValueTree);
    tree.init(arena);
    var problem: sigil.core.Diagnostics = undefined;
    const limits: sigil.toml.ParseOptions = .{ .depth_max = 16, .bytes_max = file_size_max };
    return sigil.toml.parse(T, arena, tree, text, limits, &problem) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => |e| {
            std.log.err("{s}:{f}", .{ path, problem });
            return e;
        },
    };
}

pub const SplitError = error{ OutOfMemory, UnclosedQuote, EmptyCommand };

/// The commands in `text`, which has a `&&` between them, and their words. As in a shell, quotes
/// keep words together, and a backslash takes away what the next character means.
pub fn split(arena: Allocator, text: []const u8) SplitError![]const []const []const u8 {
    var commands: std.ArrayList([]const []const u8) = .empty;
    var words: std.ArrayList([]const u8) = .empty;
    var rest = std.mem.trimStart(u8, text, " \t");
    while (rest.len > 0) : (rest = std.mem.trimStart(u8, rest, " \t")) {
        const start = rest;
        const word = try cutWord(arena, &rest);
        if (!std.mem.eql(u8, start[0 .. start.len - rest.len], "&&")) {
            try words.append(arena, word);
            continue;
        }
        if (words.items.len == 0) return error.EmptyCommand;
        try commands.append(arena, try words.toOwnedSlice(arena));
    }
    if (words.items.len == 0) return error.EmptyCommand;
    try commands.append(arena, words.items);
    return commands.items;
}

/// Cuts the first word off `rest`.
fn cutWord(arena: Allocator, rest: *[]const u8) SplitError![]const u8 {
    var word: std.ArrayList(u8) = .empty;
    var quote: ?u8 = null;
    var index: usize = 0;
    while (index < rest.len) : (index += 1) {
        const byte = rest.*[index];
        if (quote == byte) {
            quote = null;
        } else if (byte == '\\' and quote != '\'' and index + 1 < rest.len) {
            index += 1;
            try word.append(arena, rest.*[index]);
        } else if (quote != null) {
            try word.append(arena, byte);
        } else switch (byte) {
            '\'', '"' => quote = byte,
            ' ', '\t' => break,
            else => try word.append(arena, byte),
        }
    }
    if (quote != null) return error.UnclosedQuote;
    rest.* = rest.*[index..];
    return word.items;
}

test "split" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { []const u8, []const []const []const u8 }{
        .{ "run build", &.{&.{ "run", "build" }} },
        .{ " a  'b  c'\t\"d 'e'\" ", &.{&.{ "a", "b  c", "d 'e'" }} },
        .{ "a x\\ y \"\\\"z\\\"\" '\\' ''", &.{&.{ "a", "x y", "\"z\"", "\\", "" }} },
        .{ "a && b c&&d && '&&'", &.{ &.{"a"}, &.{ "b", "c&&d" }, &.{"&&"} } },
    };
    for (cases) |case| {
        const text, const expected = case;
        try std.testing.expectEqualDeep(expected, try split(arena, text));
    }
    for ([_][]const u8{ "", " ", "&& a", "a &&", "a && && b" }) |text| {
        try std.testing.expectError(error.EmptyCommand, split(arena, text));
    }
    try std.testing.expectError(error.UnclosedQuote, split(arena, "a 'b"));
}
