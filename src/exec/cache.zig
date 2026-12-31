//! The results of tasks with `cache = true`: what a task printed and the files that it made, for
//! the same command, variables and contents of its sources.
//!
//! `.zr/cache/<task>/<sources>-<command>/` holds one result: `manifest.json`, `output`, `files/`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = std.Io.Dir;
const Blake3 = std.crypto.hash.Blake3;
const glob = @import("../util/glob.zig");
const stdx = @import("../stdx.zig");
const TaskOutput = @import("task_output.zig").TaskOutput;

/// In the folder of the settings.
pub const FOLDER = ".zr/cache";
/// Older results of a task go.
const results_per_task_max = 10;
/// Goes up when results of an older zr can't be used any more.
const format = 1;
const unfinished = "tmp-";
/// Another zr can still be writing one that is younger.
const unfinished_age_max: Io.Duration = .fromSeconds(60 * 60);

/// 128 bits in hexadecimal digits.
const Digest = [32]u8;

/// Patterns of files, in a folder.
pub const Files = struct { folder: []const u8, patterns: []const []const u8 };

pub const Request = struct {
    /// The folder of the settings.
    project: []const u8,
    task: []const u8,
    /// The folder of the task, in which `sources` and `generates` are.
    folder: []const u8,
    cmd: []const u8,
    env: []const [2][]const u8,
    sources: []const []const u8,
    generates: []const []const u8,
    /// What the tasks before this one make.
    before: []const Files,
};

const Manifest = struct {
    format: u32,
    task: []const u8,
    duration_ms: u64,
    files: []const File,

    const File = struct { path: []const u8, digest: []const u8 };
};

/// The place of one result, which is there or not.
pub const Slot = struct {
    io: Io,
    arena: Allocator,
    request: Request,
    sources: Digest,
    /// The folder of the results of this task, and the name of this one in it.
    results: []const u8,
    name: []const u8,

    /// Null if no source is there, so that nothing tells when a result is out of date. What it
    /// needs belongs to `arena`.
    pub fn init(io: Io, arena: Allocator, request: Request) !?Slot {
        const sources = try digestOfSources(io, arena, request) orelse return null;
        const command = try digestOfCommand(arena, request);
        const folder = try nameOf(arena, request.task);
        return .{
            .io = io,
            .arena = arena,
            .request = request,
            .sources = sources,
            .results = try std.fs.path.join(arena, &.{ request.project, FOLDER, folder }),
            .name = try std.fmt.allocPrint(arena, "{s}-{s}", .{ sources, command }),
        };
    }

    pub const Hit = struct {
        duration_ms: u64,
        /// Whether a file was missing or another one.
        has_changed_files: bool,
    };

    /// Puts the files of the result in place and prints what the task printed. Null if there is no
    /// result, or if it is not complete.
    pub fn restore(self: *const Slot, output: *TaskOutput) error{OutOfMemory}!?Hit {
        return self.tryRestore(output) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            // The task makes it again.
            else => return null,
        };
    }

    fn tryRestore(self: *const Slot, output: *TaskOutput) !?Hit {
        const io, const arena = .{ self.io, self.arena };
        const path = try std.fs.path.join(arena, &.{ self.results, self.name });
        var result = Dir.cwd().openDir(io, path, .{}) catch return null;
        defer result.close(io);
        const text = try result.readFileAlloc(io, "manifest.json", arena, .unlimited);
        const manifest = try std.json.parseFromSliceLeaky(Manifest, arena, text, .{});
        const lines = try result.readFileAlloc(io, "output", arena, .unlimited);

        var folder = try Dir.cwd().openDir(io, self.request.folder, .{});
        defer folder.close(io);
        var has_changed_files = false;
        for (manifest.files, 0..) |file, index| {
            const current: ?Digest = digestOfFile(io, folder, file.path) catch null;
            if (current) |digest| if (std.mem.eql(u8, &digest, file.digest)) continue;
            const options: Dir.CopyFileOptions = .{ .make_path = true };
            try result.copyFile(try copyName(arena, index), folder, file.path, io, options);
            has_changed_files = true;
        }
        output.replay(lines);
        return .{ .duration_ms = manifest.duration_ms, .has_changed_files = has_changed_files };
    }

    /// Whether there is a result, complete or not.
    pub fn isThere(self: *const Slot) bool {
        const path = std.fs.path.join(self.arena, &.{ self.results, self.name }) catch return false;
        Dir.cwd().access(self.io, path, .{}) catch return false;
        return true;
    }

    /// Keeps what the task has printed and made, if it is the result of these sources.
    pub fn save(self: *const Slot, output: *TaskOutput, duration_ms: u64) !void {
        const io, const arena = .{ self.io, self.arena };
        const lines = try output.saved(arena) orelse return;
        const sources = try digestOfSources(io, arena, self.request) orelse return;
        if (!std.mem.eql(u8, &sources, &self.sources)) return;
        const paths = try self.generated() orelse return;

        var results = try Dir.cwd().createDirPathOpen(io, self.results, .{
            .open_options = .{ .iterate = true },
        });
        defer results.close(io);
        var random: [8]u8 = undefined;
        io.random(&random);
        const temporary = try std.fmt.allocPrint(arena, unfinished ++ "{x}", .{&random});
        // It has another name if all went well.
        defer results.deleteTree(io, temporary) catch {};
        try self.write(results, temporary, paths, lines, duration_ms);

        // It is there if the task ran by force, or if it was not complete.
        try results.deleteTree(io, self.name);
        results.rename(temporary, results, self.name, io) catch |err| switch (err) {
            // Another zr was faster.
            error.DirNotEmpty => {},
            else => return err,
        };
        try removeOld(io, arena, results);
    }

    fn write(
        self: *const Slot,
        results: Dir,
        name: []const u8,
        paths: []const []const u8,
        lines: []const u8,
        duration_ms: u64,
    ) !void {
        const io, const arena = .{ self.io, self.arena };
        var result = try results.createDirPathOpen(io, name, .{});
        defer result.close(io);
        try result.createDirPath(io, "files");
        var folder = try Dir.cwd().openDir(io, self.request.folder, .{});
        defer folder.close(io);
        const files = try arena.alloc(Manifest.File, paths.len);
        for (files, paths, 0..) |*file, path, index| {
            const copy = try copyName(arena, index);
            try folder.copyFile(path, result, copy, io, .{});
            const digest = try digestOfFile(io, result, copy);
            file.* = .{ .path = path, .digest = try arena.dupe(u8, &digest) };
        }
        const manifest = try std.json.Stringify.valueAlloc(arena, Manifest{
            .format = format,
            .task = self.request.task,
            .duration_ms = duration_ms,
            .files = files,
        }, .{});
        try result.writeFile(io, .{ .sub_path = "output", .data = lines });
        try result.writeFile(io, .{ .sub_path = "manifest.json", .data = manifest });
    }

    /// The files that the task has made, or null if it left one out.
    fn generated(self: *const Slot) !?[]const []const u8 {
        var folder = try Dir.cwd().openDir(self.io, self.request.folder, .{});
        defer folder.close(self.io);
        var paths: std.ArrayList([]const u8) = .empty;
        for (self.request.generates) |pattern| {
            const found = try glob.find(self.io, self.arena, folder, pattern);
            if (found.len == 0) return null;
            try paths.appendSlice(self.arena, found);
        }
        return paths.items;
    }
};

/// Whether there is a result for the sources of `request` as they are, with any command.
pub fn hasResult(io: Io, arena: Allocator, request: Request) !bool {
    const slot = try Slot.init(io, arena, request) orelse return false;
    var results = Dir.cwd().openDir(io, slot.results, .{ .iterate = true }) catch return false;
    defer results.close(io);
    var entries = results.iterate();
    while (try entries.next(io)) |entry| {
        if (std.mem.startsWith(u8, entry.name, &slot.sources)) return true;
    }
    return false;
}

fn copyName(arena: Allocator, index: usize) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(arena, "files/{d}", .{index});
}

/// The name of the folder for `task`: letters, digits, `-` and `_` stand for themselves.
fn nameOf(arena: Allocator, task: []const u8) error{OutOfMemory}![]const u8 {
    var name: std.ArrayList(u8) = .empty;
    for (task) |byte| switch (byte) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '_' => try name.append(arena, byte),
        else => try name.print(arena, "%{x:0>2}", .{byte}),
    };
    return name.items;
}

/// Deletes all but the newest results, and what a zr that was stopped has left.
fn removeOld(io: Io, arena: Allocator, results: Dir) !void {
    const Entry = struct {
        name: []const u8,
        time: Io.Timestamp,

        fn isNewer(_: void, a: @This(), b: @This()) bool {
            return a.time.nanoseconds > b.time.nanoseconds;
        }
    };
    const now: Io.Timestamp = .now(io, .real);
    var entries: std.ArrayList(Entry) = .empty;
    var iterator = results.iterate();
    while (try iterator.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        const name = try arena.dupe(u8, entry.name);
        // Another zr can delete it meanwhile.
        const stat = results.statFile(io, name, .{}) catch continue;
        if (!std.mem.startsWith(u8, name, unfinished)) {
            try entries.append(arena, .{ .name = name, .time = stat.mtime });
        } else if (stat.mtime.durationTo(now).nanoseconds > unfinished_age_max.nanoseconds) {
            try results.deleteTree(io, name);
        }
    }
    std.mem.sort(Entry, entries.items, {}, Entry.isNewer);
    for (entries.items, 0..) |entry, index| {
        if (index >= results_per_task_max) try results.deleteTree(io, entry.name);
    }
}

/// Null if the task has no source, or none that is there.
fn digestOfSources(io: Io, arena: Allocator, request: Request) !?Digest {
    var hasher: Blake3 = .init(.{});
    const own: Files = .{ .folder = request.folder, .patterns = request.sources };
    if (try addFiles(io, arena, &hasher, own) == 0) return null;
    for (request.before) |files| _ = try addFiles(io, arena, &hasher, files);
    return finish(&hasher);
}

/// Adds the names and contents of the files, and returns how many there are.
fn addFiles(io: Io, arena: Allocator, hasher: *Blake3, files: Files) !usize {
    var folder = Dir.cwd().openDir(io, files.folder, .{}) catch |err| switch (err) {
        error.FileNotFound => return 0,
        else => return err,
    };
    defer folder.close(io);
    var paths: std.ArrayList([]const u8) = .empty;
    for (files.patterns) |pattern| {
        try paths.appendSlice(arena, try glob.find(io, arena, folder, pattern));
    }
    std.mem.sort([]const u8, paths.items, {}, stdx.isBefore);
    addNumber(hasher, paths.items.len);
    for (paths.items) |path| {
        addText(hasher, path);
        hasher.update(&(try digestOfFile(io, folder, path)));
    }
    return paths.items.len;
}

fn digestOfCommand(arena: Allocator, request: Request) error{OutOfMemory}!Digest {
    var hasher: Blake3 = .init(.{});
    addNumber(&hasher, format);
    addText(&hasher, request.cmd);
    addText(&hasher, request.folder);
    addNumber(&hasher, request.generates.len);
    for (request.generates) |pattern| addText(&hasher, pattern);
    // The variables come in any order.
    const env = try arena.dupe([2][]const u8, request.env);
    std.mem.sort([2][]const u8, env, {}, isPairBefore);
    addNumber(&hasher, env.len);
    for (env) |pair| for (pair) |text| addText(&hasher, text);
    return finish(&hasher);
}

/// The names after a `$` in `cmd`, with or without braces. The command itself may set some of them.
pub fn variablesIn(arena: Allocator, cmd: []const u8) error{OutOfMemory}![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    var parts = std.mem.splitScalar(u8, cmd, '$');
    _ = parts.next();
    while (parts.next()) |part| {
        const text = if (std.mem.startsWith(u8, part, "{")) part[1..] else part;
        const end = for (text, 0..) |byte, index| {
            if (!std.ascii.isAlphanumeric(byte) and byte != '_') break index;
        } else text.len;
        if (end > 0 and !std.ascii.isDigit(text[0])) try names.append(arena, text[0..end]);
    }
    return names.items;
}

fn isPairBefore(_: void, a: [2][]const u8, b: [2][]const u8) bool {
    return switch (std.mem.order(u8, a[0], b[0])) {
        .lt => true,
        .gt => false,
        .eq => std.mem.lessThan(u8, a[1], b[1]),
    };
}

fn digestOfFile(io: Io, folder: Dir, path: []const u8) !Digest {
    const file = try folder.openFile(io, path, .{});
    defer file.close(io);
    var hasher: Blake3 = .init(.{});
    var buffer: [64 * 1024]u8 = undefined;
    var reader = file.readerStreaming(io, &.{});
    while (true) {
        const size = try reader.interface.readSliceShort(&buffer);
        hasher.update(buffer[0..size]);
        if (size < buffer.len) return finish(&hasher);
    }
}

/// With its length, so that two texts are not the same as other two.
fn addText(hasher: *Blake3, text: []const u8) void {
    addNumber(hasher, text.len);
    hasher.update(text);
}

fn addNumber(hasher: *Blake3, number: u64) void {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &bytes, number, .little);
    hasher.update(&bytes);
}

fn finish(hasher: *Blake3) Digest {
    var bytes: [16]u8 = undefined;
    hasher.final(&bytes);
    return std.fmt.bytesToHex(bytes, .lower);
}

pub const Size = struct { entries: usize = 0, size_bytes: u64 = 0 };

/// How many results there are below the folder of the settings, and how much space they take.
pub fn sizeOf(io: Io, gpa: Allocator, project: []const u8) !Size {
    var size: Size = .{};
    const path = try std.fs.path.join(gpa, &.{ project, FOLDER });
    defer gpa.free(path);
    var folder = Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return size,
        else => return err,
    };
    defer folder.close(io);
    var walker = try folder.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (std.mem.eql(u8, entry.basename, "manifest.json")) size.entries += 1;
        size.size_bytes += (try entry.dir.statFile(io, entry.basename, .{})).size;
    }
    return size;
}

/// Deletes the results of one task or of all, and returns how many there were.
pub fn clear(io: Io, gpa: Allocator, project: []const u8, task: ?[]const u8) !usize {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const all = try std.fs.path.join(a, &.{ project, FOLDER });
    const path = if (task) |name| try std.fs.path.join(a, &.{ all, try nameOf(a, name) }) else all;
    const before = try sizeOf(io, gpa, project);
    try Dir.cwd().deleteTree(io, path);
    const after = try sizeOf(io, gpa, project);
    return before.entries - after.entries;
}

test "nameOf" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const cases = [_][2][]const u8{
        .{ "build-all_2", "build-all_2" }, .{ "build:prod", "build%3aprod" },
        .{ "..", "%2e%2e" },               .{ "a/b", "a%2fb" },
    };
    for (cases) |case| {
        const task, const name = case;
        try std.testing.expectEqualStrings(name, try nameOf(arena.allocator(), task));
    }
}

test "variablesIn" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const cmd = "$CC -o ${OUT:-a} \"$HOME/x$\" $1 $$ ${#A_1} $(ls)$B";
    const expected = [_][]const u8{ "CC", "OUT", "HOME", "B" };
    try std.testing.expectEqualDeep(
        @as([]const []const u8, &expected),
        try variablesIn(arena.allocator(), cmd),
    );
}

test "digestOfCommand: what makes another result" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const request: Request = .{
        .project = ".",
        .task = "t",
        .folder = ".",
        .cmd = "make",
        .env = &.{ .{ "A", "1" }, .{ "B", "2" } },
        .sources = &.{},
        .generates = &.{"out"},
        .before = &.{},
    };
    const digest = try digestOfCommand(a, request);
    var other = request;
    other.env = &.{ .{ "B", "2" }, .{ "A", "1" } };
    try std.testing.expectEqual(digest, try digestOfCommand(a, other));

    other.env = &.{ .{ "A", "1B" }, .{ "", "2" } };
    var others = [_]Request{ other, request, request, request };
    others[1].cmd = "make all";
    others[2].folder = "sub";
    others[3].generates = &.{ "o", "ut" };
    for (others) |one| {
        const found = try digestOfCommand(a, one);
        try std.testing.expect(!std.mem.eql(u8, &digest, &found));
    }
}
