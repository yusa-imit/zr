//! Patterns such as `src/**/*.zig` and the files and folders that they name.

const std = @import("std");
const zuda = @import("zuda");
const stdx = @import("../stdx.zig");
const Allocator = std.mem.Allocator;

/// Whether `str` fits `pattern`. `*` stands for any text, `?` for one character, `[abc]` and `[a-c]`
/// for one of these, `[^abc]` for any other, and `\` takes the meaning of the character after it.
pub fn match(pattern: []const u8, str: []const u8) bool {
    return zuda.algorithms.string.globMatch(pattern, str);
}

/// What stands between the names of a pattern. On Windows, a backslash does too.
const SEPARATORS = if (std.fs.path.sep == '/') "/" else "/\\";
/// What makes a name one that others can match.
const WILDCARDS = if (std.fs.path.sep == '/') "*?[\\" else "*?[";

const Kind = enum { files, folders };
const Error = Allocator.Error || std.Io.Dir.OpenError || std.Io.Dir.StatFileError ||
    std.Io.Dir.Iterator.Error;

/// Whether `pattern` can name more than one file or folder.
pub fn hasWildcards(pattern: []const u8) bool {
    return std.mem.findAny(u8, pattern, WILDCARDS) != null;
}

/// The files in `base_dir` that `pattern` names, in order. In one name, `*` stands for any text, `?`
/// for one character and `[abc]` for one of these. `**` stands for any number of folders. A pattern
/// that names a folder means all files in it, at every depth.
///
/// What the pattern does not name itself is left out if it is a hidden folder. The caller frees the
/// paths, for example with `free`.
pub fn find(io: std.Io, gpa: Allocator, base_dir: std.Io.Dir, pattern: []const u8) Error![][]const u8 {
    return search(.files, io, gpa, base_dir, pattern);
}

/// Like `find`, but for folders.
pub fn findDirs(
    io: std.Io,
    gpa: Allocator,
    base_dir: std.Io.Dir,
    pattern: []const u8,
) Error![][]const u8 {
    return search(.folders, io, gpa, base_dir, pattern);
}

pub fn free(gpa: Allocator, paths: []const []const u8) void {
    for (paths) |path| gpa.free(path);
    gpa.free(paths);
}

fn search(
    kind: Kind,
    io: std.Io,
    gpa: Allocator,
    base_dir: std.Io.Dir,
    pattern: []const u8,
) Error![][]const u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const root = pattern[0..rootLength(pattern)];
    var names: std.ArrayList([]const u8) = .empty;
    var rest = std.mem.tokenizeAny(u8, pattern, SEPARATORS);
    rest.index = root.len;
    while (rest.next()) |name| {
        if (std.mem.eql(u8, name, ".")) continue;
        // `**/**` names nothing else than `**`.
        const last = if (names.items.len == 0) "" else names.items[names.items.len - 1];
        if (isAnyDepth(name) and isAnyDepth(last)) continue;
        try names.append(arena.allocator(), name);
    }

    var finder: Finder = .{ .io = io, .arena = arena.allocator(), .kind = kind };
    var dir = try base_dir.openDir(io, if (root.len == 0) "." else root, .{ .iterate = true });
    defer dir.close(io);
    if (names.items.len == 0 and kind == .folders) {
        try finder.add(if (root.len == 0) "." else root);
    } else {
        try finder.visit(dir, root, names.items);
    }
    return finder.toSorted(gpa);
}

/// Where the path starts, if `pattern` has the whole one: `/`, or `C:\` on Windows.
fn rootLength(pattern: []const u8) usize {
    return if (std.fs.path.isAbsolute(pattern)) std.fs.path.parsePath(pattern).root.len else 0;
}

fn isAnyDepth(name: []const u8) bool {
    return std.mem.eql(u8, name, "**");
}

const Finder = struct {
    io: std.Io,
    arena: Allocator,
    kind: Kind,
    /// Two ways can lead to one path: `**/a/**` names `a/a/b` twice.
    found: std.StringHashMapUnmanaged(void) = .empty,

    /// Adds what `names` name in `dir`, whose own path is `path`.
    fn visit(self: *Finder, dir: std.Io.Dir, path: []const u8, names: []const []const u8) Error!void {
        if (names.len == 0) return switch (self.kind) {
            // What `**` names is below `base_dir`.
            .folders => if (path.len > 0) self.add(path),
            .files => self.visitAll(dir, path),
        };
        if (isAnyDepth(names[0])) {
            // With nothing after it, all files are what is named here, and in the folders below.
            try self.visit(dir, path, names[1..]);
            if (names.len > 1 or self.kind == .folders) try self.visitBelow(dir, path, names);
        } else if (!hasWildcards(names[0])) {
            try self.visitOne(dir, path, names);
        } else {
            try self.visitMatches(dir, path, names);
        }
    }

    /// Adds the files in `dir` and in all folders below.
    fn visitAll(self: *Finder, dir: std.Io.Dir, path: []const u8) Error!void {
        try self.visitMatches(dir, path, &.{"*"});
        try self.visitBelow(dir, path, &.{});
    }

    /// Goes on with the same `names` in each folder of `dir`.
    fn visitBelow(
        self: *Finder,
        dir: std.Io.Dir,
        path: []const u8,
        names: []const []const u8,
    ) Error!void {
        var entries = dir.iterate();
        while (try entries.next(self.io)) |entry| {
            if (entry.kind != .directory or entry.name[0] == '.') continue;
            try self.enter(dir, path, entry.name, names);
        }
    }

    /// The first name is the one of a file or folder.
    fn visitOne(
        self: *Finder,
        dir: std.Io.Dir,
        path: []const u8,
        names: []const []const u8,
    ) Error!void {
        const kind = try kindOf(self.io, dir, names[0]) orelse return;
        if (kind == .directory) return self.enter(dir, path, names[0], names[1..]);
        if (names.len == 1 and self.kind == .files) try self.add(try self.join(path, names[0]));
    }

    /// The first name can be the one of several files or folders.
    fn visitMatches(
        self: *Finder,
        dir: std.Io.Dir,
        path: []const u8,
        names: []const []const u8,
    ) Error!void {
        const wants_files = names.len == 1 and self.kind == .files;
        var entries = dir.iterate();
        while (try entries.next(self.io)) |entry| {
            if (!match(names[0], entry.name)) continue;
            if (!wants_files) {
                if (entry.kind != .directory or entry.name[0] == '.') continue;
                try self.enter(dir, path, entry.name, names[1..]);
            } else {
                const kind = switch (entry.kind) {
                    .sym_link, .unknown => try kindOf(self.io, dir, entry.name) orelse continue,
                    else => entry.kind,
                };
                if (kind == .file) try self.add(try self.join(path, entry.name));
            }
        }
    }

    fn enter(
        self: *Finder,
        dir: std.Io.Dir,
        path: []const u8,
        name: []const u8,
        names: []const []const u8,
    ) Error!void {
        var folder = dir.openDir(self.io, name, .{ .iterate = true }) catch |err| switch (err) {
            // It can go while the search runs.
            error.FileNotFound, error.NotDir => return,
            else => return err,
        };
        defer folder.close(self.io);
        try self.visit(folder, try self.join(path, name), names);
    }

    fn join(self: *Finder, path: []const u8, name: []const u8) error{OutOfMemory}![]const u8 {
        if (path.len == 0) return self.arena.dupe(u8, name);
        return std.fs.path.join(self.arena, &.{ path, name });
    }

    fn add(self: *Finder, path: []const u8) error{OutOfMemory}!void {
        try self.found.put(self.arena, path, {});
    }

    fn toSorted(self: *const Finder, gpa: Allocator) error{OutOfMemory}![][]const u8 {
        var paths: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (paths.items) |path| gpa.free(path);
            paths.deinit(gpa);
        }
        try paths.ensureTotalCapacityPrecise(gpa, self.found.count());
        var names = self.found.keyIterator();
        while (names.next()) |name| paths.appendAssumeCapacity(try gpa.dupe(u8, name.*));
        std.mem.sort([]const u8, paths.items, {}, stdx.isBefore);
        return paths.toOwnedSlice(gpa);
    }
};

/// What `name` is in `dir`, or what it leads to. Null if there is nothing.
fn kindOf(io: std.Io, dir: std.Io.Dir, name: []const u8) Error!?std.Io.File.Kind {
    const stat = dir.statFile(io, name, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return null,
        error.IsDir => return .directory,
        else => return err,
    };
    return stat.kind;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "match - literal" {
    try std.testing.expect(match("hello", "hello"));
    try std.testing.expect(!match("hello", "world"));
    try std.testing.expect(!match("hello", "hell"));
    try std.testing.expect(!match("hello", "hello!"));
}

test "match - single wildcard *" {
    try std.testing.expect(match("*.txt", "file.txt"));
    try std.testing.expect(match("*.txt", ".txt"));
    try std.testing.expect(!match("*.txt", "file.zig"));
    try std.testing.expect(match("test*", "test"));
    try std.testing.expect(match("test*", "test123"));
    try std.testing.expect(match("*test", "mytest"));
    try std.testing.expect(match("*", "anything"));
}

test "match - question mark ?" {
    try std.testing.expect(match("file?.txt", "file1.txt"));
    try std.testing.expect(match("file?.txt", "fileX.txt"));
    try std.testing.expect(!match("file?.txt", "file.txt"));
    try std.testing.expect(!match("file?.txt", "file12.txt"));
}

test "match - combined wildcards" {
    try std.testing.expect(match("*.??g", "test.zig"));
    try std.testing.expect(match("*.??g", "main.log"));
    try std.testing.expect(!match("*.??g", "file.z"));
    try std.testing.expect(match("test*.txt", "test123.txt"));
    try std.testing.expect(match("*test*", "mytestfile"));
}

test "match - edge cases" {
    try std.testing.expect(match("", ""));
    try std.testing.expect(!match("", "x"));
    try std.testing.expect(match("*", ""));
    try std.testing.expect(match("**", "anything"));
}

const TREE = [_][]const u8{
    "README.md",           ".hidden/no.zig",      "src/.dot.zig",             "src/main.zig",
    "src/a/one.zig",       "src/a/b/two.zig",     "src/a/b/other.c",          "src/x/a/b/three.zig",
    "packages/p1/zr.toml", "packages/p2/zr.toml", "packages/p2/src/deep.zig",
};

/// Fails unless `pattern` names just `expected` in a folder with the files of `TREE`.
fn expectFound(kind: Kind, pattern: []const u8, expected: []const []const u8) !void {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for (TREE) |path| {
        if (std.fs.path.dirnamePosix(path)) |folder| try tmp.dir.createDirPath(io, folder);
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = path });
    }
    const paths = try search(kind, io, gpa, tmp.dir, pattern);
    defer free(gpa, paths);
    const found = try std.mem.join(gpa, "\n", paths);
    defer gpa.free(found);
    std.mem.replaceScalar(u8, found, std.fs.path.sep, '/');
    const wanted = try std.mem.join(gpa, "\n", expected);
    defer gpa.free(wanted);
    try std.testing.expectEqualStrings(wanted, found);
}

test "find: in one folder" {
    try expectFound(.files, "*.md", &.{"README.md"});
    try expectFound(.files, "*.zig", &.{});
    try expectFound(.files, "src/ma?n.zig", &.{"src/main.zig"});
    try expectFound(.files, "src/[mn]*.zig", &.{"src/main.zig"});
    try expectFound(.files, "./src/main.zig", &.{"src/main.zig"});
    try expectFound(.files, "src/none.zig", &.{});
    try expectFound(.files, "none/*.zig", &.{});
    try expectFound(.files, "README.md/*", &.{});
}

test "find: in folders of any name" {
    try expectFound(.files, "packages/*/zr.toml", &.{ "packages/p1/zr.toml", "packages/p2/zr.toml" });
    try expectFound(.files, "packages/p[2-9]/*", &.{"packages/p2/zr.toml"});
    try expectFound(.files, "src/*/b/*.zig", &.{"src/a/b/two.zig"});
}

test "find: ** stands for any number of folders" {
    const all = [_][]const u8{
        "src/.dot.zig", "src/a/b/two.zig", "src/a/one.zig", "src/main.zig", "src/x/a/b/three.zig",
    };
    try expectFound(.files, "src/**/*.zig", &all);
    try expectFound(.files, "src/**/**/*.zig", &all);
    try expectFound(.files, "**/one.zig", &.{"src/a/one.zig"});
    try expectFound(.files, "src/**/b/*.zig", &.{ "src/a/b/two.zig", "src/x/a/b/three.zig" });
    try expectFound(.files, "**/a/**/*.c", &.{"src/a/b/other.c"});
    try expectFound(.files, "**/no.zig", &.{});
    try expectFound(.files, ".hidden/**", &.{".hidden/no.zig"});
}

test "find: a folder means all files in it" {
    const all = [_][]const u8{ "src/a/b/other.c", "src/a/b/two.zig", "src/a/one.zig" };
    try expectFound(.files, "src/a", &all);
    try expectFound(.files, "src/a/", &all);
    try expectFound(.files, "src/a/**", &all);
}

test "findDirs" {
    try expectFound(.folders, "*", &.{ "packages", "src" });
    try expectFound(.folders, "src", &.{"src"});
    try expectFound(.folders, "README.md", &.{});
    try expectFound(.folders, "none", &.{});
    try expectFound(.folders, ".", &.{"."});
    try expectFound(.folders, "packages/*", &.{ "packages/p1", "packages/p2" });
    try expectFound(.folders, "packages/*/src", &.{"packages/p2/src"});
    try expectFound(.folders, "src/**/b", &.{ "src/a/b", "src/x/a/b" });
}

test "find: a pattern with the whole path" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const pattern = try std.fs.path.join(gpa, &.{ root, "*.txt" });
    defer gpa.free(pattern);
    const found = try find(io, gpa, .cwd(), pattern);
    defer free(gpa, found);
    try std.testing.expectEqual(1, found.len);
    try std.testing.expect(std.mem.startsWith(u8, found[0], root));
}

test "find: a link to a file is one" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "real.c", .data = "" });
    try tmp.dir.symLink(io, "real.c", "link.txt", .{});
    try tmp.dir.symLink(io, "nothing", "broken.txt", .{});
    const found = try find(io, gpa, tmp.dir, "*.txt");
    defer free(gpa, found);
    try std.testing.expectEqual(1, found.len);
    try std.testing.expectEqualStrings("link.txt", found[0]);
}
