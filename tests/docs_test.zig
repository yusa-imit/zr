//! What the documents tell is true: zr can read the settings in them, and knows the commands. The
//! first line of a block that is something else names its file, as in `# Cargo.toml`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const helpers = @import("helpers.zig");

const io = std.testing.io;
const gpa = std.testing.allocator;

const Document = struct { path: []const u8, text: []const u8 };

/// All that people read before they use zr. `arena` holds them.
fn readDocuments(arena: Allocator) ![]const Document {
    var documents: std.ArrayList(Document) = .empty;
    for ([_][]const u8{ "README.md", "docs/README.md", "examples/README.md" }) |path| {
        try documents.append(arena, try readDocument(arena, path));
    }
    for ([_][]const u8{ "docs/guides", "examples" }) |folder| {
        var dir = try Io.Dir.cwd().openDir(io, folder, .{ .iterate = true });
        defer dir.close(io);
        var entries = dir.iterate();
        while (try entries.next(io)) |entry| {
            const name = switch (entry.kind) {
                .directory => try std.fs.path.join(arena, &.{ entry.name, "README.md" }),
                else => entry.name,
            };
            const path = try std.fs.path.join(arena, &.{ folder, name });
            if (std.mem.endsWith(u8, path, ".md") and !std.mem.eql(u8, name, "README.md")) {
                try documents.append(arena, try readDocument(arena, path));
            }
        }
    }
    return documents.items;
}

fn readDocument(arena: Allocator, path: []const u8) !Document {
    const text = try Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 20));
    return .{ .path = path, .text = text };
}

/// Goes through the blocks of code in a document.
const Blocks = struct {
    document: Document,
    at: usize = 0,

    const Block = struct { language: []const u8, text: []const u8 };

    fn next(blocks: *Blocks) ?Block {
        const text = blocks.document.text;
        const start = std.mem.findPos(u8, text, blocks.at, "```") orelse return null;
        const first = std.mem.findScalarPos(u8, text, start, '\n').? + 1;
        const end = std.mem.findPos(u8, text, first, "```").?;
        blocks.at = end + 3;
        return .{ .language = text[start + 3 .. first - 1], .text = text[first..end] };
    }

    /// Says where the last block is.
    fn say(blocks: *const Blocks, what: []const u8) void {
        const line = std.mem.countScalar(u8, blocks.document.text[0..blocks.at], '\n') + 1;
        std.debug.print("{s}: block before line {d}: {s}\n", .{ blocks.document.path, line, what });
    }
};

test "docs: zr can read every example of its settings" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const folder = try tmp.dir.realPathFileAlloc(io, ".", arena.allocator());
    // What the examples include.
    for ([_][]const u8{ "ci", "docker" }) |name| {
        try tmp.dir.createDirPath(io, name);
        const path = try std.fs.path.join(arena.allocator(), &.{ name, "tasks.toml" });
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "" });
    }
    var count: usize = 0;
    for (try readDocuments(arena.allocator())) |document| {
        var blocks: Blocks = .{ .document = document };
        while (blocks.next()) |block| {
            if (!std.mem.eql(u8, block.language, "toml") or isOfOther(block.text)) continue;
            const is_of_repos = std.mem.find(u8, block.text, "[repos.") != null;
            const file = if (is_of_repos) "zr-repos.toml" else "zr.toml";
            try tmp.dir.writeFile(io, .{ .sub_path = file, .data = block.text });
            const args: []const []const u8 = if (is_of_repos) &.{ "repo", "graph" } else &.{"list"};
            var result = try helpers.runZr(gpa, args, folder);
            defer result.deinit();
            errdefer blocks.say(result.stderr);
            try std.testing.expectEqual(0, result.exit_code);
            count += 1;
        }
    }
    try std.testing.expect(count > 50);
}

/// Whether the first line names a file of something else.
fn isOfOther(text: []const u8) bool {
    const line = std.mem.trim(u8, text[0 .. std.mem.findScalar(u8, text, '\n') orelse 0], " ");
    if (!std.mem.startsWith(u8, line, "# ")) return false;
    return for ([_][]const u8{ "Cargo.toml", "pyproject.toml", ".zrconfig" }) |name| {
        if (std.mem.endsWith(u8, line, name)) break true;
    } else false;
}

test "docs: zr knows every command and option" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var known: std.array_hash_map.String(void) = .empty;
    var count: usize = 0;
    for (try readDocuments(arena.allocator())) |document| {
        var blocks: Blocks = .{ .document = document };
        while (blocks.next()) |block| {
            if (!std.mem.eql(u8, block.language, "bash")) continue;
            var lines = std.mem.tokenizeScalar(u8, block.text, '\n');
            while (lines.next()) |line| {
                var words: std.ArrayList([]const u8) = .empty;
                var parts = std.mem.tokenizeScalar(u8, line, ' ');
                while (parts.next()) |word| {
                    if (std.mem.findScalar(u8, "#|&>;", word[0]) != null) break;
                    if (std.mem.eql(u8, word, "--")) break;
                    try words.append(arena.allocator(), word);
                }
                if (words.items.len < 2 or !std.mem.eql(u8, words.items[0], "zr")) continue;
                const alias = try std.mem.concat(arena.allocator(), u8, &.{
                    "alias add ", words.items[1], " ",
                });
                if (std.mem.find(u8, document.text, alias) != null) continue;
                errdefer blocks.say(line);
                try expectKnown(arena.allocator(), &known, words.items[1..]);
                count += 1;
            }
        }
    }
    try std.testing.expect(count > 100);
}

/// Asks zr, as the tab key does, for the command and the long options in `words`. `known` has those
/// that it has said yes to.
fn expectKnown(
    arena: Allocator,
    known: *std.array_hash_map.String(void),
    words: []const []const u8,
) !void {
    var has_command = false;
    for (words, 0..) |word, index| {
        const is_option = word[0] == '-';
        const is_after_value = index > 0 and std.mem.findScalar(u8, words[index - 1], '=') != null;
        const is_value = index > 0 and words[index - 1][0] == '-' and !is_after_value;
        if (!is_option and (has_command or is_value or word[0] == '\'')) continue;
        if (is_option and !std.mem.startsWith(u8, word, "--")) continue;
        if (!is_option) has_command = true;
        const name = word[0 .. std.mem.findScalar(u8, word, '=') orelse word.len];
        const before = try std.mem.join(arena, " ", words[0..index]);
        const key = try std.fmt.allocPrint(arena, "{s} {s}", .{ before, name });
        if ((try known.getOrPut(arena, key)).found_existing) continue;

        const question = try std.fmt.allocPrint(arena, "--word={s}", .{name});
        const parts = [_][]const []const u8{ &.{ "completion", question, "--" }, words[0..index] };
        var result = try helpers.runZr(gpa, try std.mem.concat(arena, []const u8, &parts), null);
        defer result.deinit();
        var lines = std.mem.tokenizeScalar(u8, result.stdout, '\n');
        const is_known = while (lines.next()) |line| {
            const end = std.mem.findScalar(u8, line, '\t') orelse line.len;
            if (std.mem.eql(u8, line[0..end], name)) break true;
        } else false;
        errdefer std.debug.print("zr does not know '{s}'\n", .{name});
        try std.testing.expect(is_known);
    }
}

test "docs: the guide to the commands has the help of each" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const guide = try readDocument(arena.allocator(), "docs/guides/commands.md");
    var commands = try helpers.runZr(gpa, &.{ "completion", "--word=", "--" }, null);
    defer commands.deinit();
    var options = try helpers.runZr(gpa, &.{ "completion", "--word=-", "--" }, null);
    defer options.deinit();

    var lines = std.mem.tokenizeScalar(u8, commands.stdout, '\n');
    while (lines.next()) |line| {
        const name = line[0..std.mem.findScalar(u8, line, '\t').?];
        var help = try helpers.runZr(gpa, &.{ name, "--help" }, null);
        defer help.deinit();
        const form = "\n## zr {s}\n\n```text\n{s}```\n";
        const part = try std.fmt.allocPrint(arena.allocator(), form, .{ name, help.stdout });
        errdefer std.debug.print("{s} should have:\n{s}", .{ guide.path, part });
        try std.testing.expect(std.mem.find(u8, guide.text, part) != null);
    }
    lines = std.mem.tokenizeScalar(u8, options.stdout, '\n');
    while (lines.next()) |line| {
        const name = line[0..std.mem.findScalar(u8, line, '\t').?];
        errdefer std.debug.print("{s} should have {s}\n", .{ guide.path, name });
        const quoted = try std.fmt.allocPrint(arena.allocator(), "`{s}", .{name});
        try std.testing.expect(std.mem.find(u8, guide.text, quoted) != null);
    }
}

test "docs: every link between the documents leads somewhere" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    for (try readDocuments(arena.allocator())) |document| {
        var rest = document.text;
        while (std.mem.find(u8, rest, "](")) |start| {
            rest = rest[start + 2 ..];
            const target = rest[0..std.mem.findScalar(u8, rest, ')').?];
            if (std.mem.find(u8, target, "://") != null) continue;
            errdefer std.debug.print("{s}: {s}\n", .{ document.path, target });
            const hash = std.mem.findScalar(u8, target, '#') orelse target.len;
            const folder = std.fs.path.dirname(document.path) orelse ".";
            const to = try std.fs.path.resolve(arena.allocator(), &.{ folder, target[0..hash] });
            const path = if (hash == 0) document.path else to;
            try Io.Dir.cwd().access(io, path, .{});
            if (hash == target.len) continue;
            const other = try readDocument(arena.allocator(), path);
            const anchor = target[hash + 1 ..];
            try std.testing.expect(try hasHeading(arena.allocator(), other.text, anchor));
        }
    }
}

/// Whether `text` has a heading that GitHub gives the name `anchor`.
fn hasHeading(arena: Allocator, text: []const u8, anchor: []const u8) !bool {
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line[0] != '#') continue;
        var name: std.ArrayList(u8) = .empty;
        for (std.mem.trimStart(u8, line, "# ")) |byte| switch (byte) {
            ' ' => try name.append(arena, '-'),
            'a'...'z', '0'...'9', '-', '_' => try name.append(arena, byte),
            'A'...'Z' => try name.append(arena, std.ascii.toLower(byte)),
            else => {},
        };
        if (std.mem.eql(u8, name.items, anchor)) return true;
    }
    return false;
}
