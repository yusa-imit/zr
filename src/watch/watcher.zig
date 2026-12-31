//! Finds out which files have changed, by looking at them again and again. That works the same way
//! on all systems, for a file that is replaced by a new one, and in a folder that another machine
//! or a container writes to.

const std = @import("std");
const glob = @import("../util/glob.zig");
const Allocator = std.mem.Allocator;
const Names = []const []const u8;

const Watcher = @This();

io: std.Io,
gpa: Allocator,
dir: std.Io.Dir,
what: What,
files: Files = .empty,
/// Holds `files`, and the other one those of the next look.
arenas: [2]std.heap.ArenaAllocator,
/// Those that the task writes itself.
made: std.BufSet,
/// Those that existed and have changed while the task ran the last time.
suspects: Suspects = .empty,
/// For the names of `suspects`.
names: std.heap.ArenaAllocator,
/// How long to wait before the next look: most of the time zr does nothing.
pause: std.Io.Duration = pause_min,

const pause_min: std.Io.Duration = .fromMilliseconds(100);
/// The part of the time for looking, as in one of 20.
const share_of_looks = 20;

const Files = std.StringHashMapUnmanaged(Stamp);
const Suspects = std.StringHashMapUnmanaged(Suspect);

const Suspect = struct {
    /// Null if the file can't be read.
    digest: ?u64,
    /// In how many runs one after the other the file has changed.
    count: u32,
};
/// After so many it is the task that writes the file.
const suspicions_max = 3;

/// A change of the file changes this too.
const Stamp = struct {
    inode: std.Io.File.INode,
    size: u64,
    mtime: std.Io.Timestamp,
};

/// Which files count. All of these are patterns as for `glob.find`.
pub const What = struct {
    any_of: Names,
    /// If there are some, a file has to fit one of these too.
    also_of: Names = &.{},
    without: Names = &.{},
};

/// Paths are from `dir`. Nothing counts before the first `start`.
pub fn init(io: std.Io, gpa: Allocator, dir: std.Io.Dir) Watcher {
    return .{
        .io = io,
        .gpa = gpa,
        .dir = dir,
        .what = .{ .any_of = &.{} },
        .arenas = .{ .init(gpa), .init(gpa) },
        .made = .init(gpa),
        .names = .init(gpa),
    };
}

pub fn deinit(self: *Watcher) void {
    for (&self.arenas) |*arena| arena.deinit();
    self.made.deinit();
    self.suspects.deinit(self.gpa);
    self.names.deinit();
}

/// To call before the task runs. `what` has to live until the next call.
pub fn start(self: *Watcher, what: What) !void {
    self.what = what;
    self.keep(try self.look());
}

/// Files that have changed while the task ran. The paths are valid until the next call.
pub const End = struct {
    /// Somebody else has changed it, so the task has to run again.
    changed: ?[]const u8 = null,
    /// From now on it is taken for a file that the task writes, because it is another one after
    /// each run.
    given_up: ?[]const u8 = null,
};

/// To call when the task has run. A new file is from the task. So is one with the same content as
/// after the run before, although it was written.
pub fn end(self: *Watcher) !End {
    const now = try self.look();
    var suspects: Suspects = .empty;
    errdefer suspects.deinit(self.gpa);
    var result: End = .{};
    var each = now.iterator();
    while (each.next()) |file| {
        const path = file.key_ptr.*;
        const before = self.files.get(path) orelse {
            try self.made.insert(path);
            continue;
        };
        if (std.meta.eql(before, file.value_ptr.*) or self.made.contains(path)) continue;
        var suspect: Suspect = .{ .digest = self.digestOf(path), .count = 1 };
        if (self.suspects.get(path)) |last| {
            suspect.count += last.count;
            const is_same = suspect.digest == last.digest;
            if (is_same or suspect.count == suspicions_max) {
                try self.made.insert(path);
                if (!is_same) result.given_up = firstOf(result.given_up, path);
                continue;
            }
        }
        try suspects.put(self.gpa, path, suspect);
        result.changed = firstOf(result.changed, path);
    }
    self.suspects.deinit(self.gpa);
    self.suspects = suspects;
    // The paths live only until the next look but one.
    _ = self.names.reset(.retain_capacity);
    var kept = suspects.keyIterator();
    while (kept.next()) |path| path.* = try self.names.allocator().dupe(u8, path.*);
    self.keep(now);
    return result;
}

fn digestOf(self: *const Watcher, path: []const u8) ?u64 {
    const file = self.dir.openFile(self.io, path, .{}) catch return null;
    defer file.close(self.io);
    var buffer: [4096]u8 = undefined;
    var reader = file.readerStreaming(self.io, &buffer);
    var hash: std.hash.Wyhash = .init(0);
    // top-level loop: ends with the file.
    while (true) {
        const part = reader.interface.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => return hash.final(),
            error.ReadFailed => return null,
        };
        hash.update(part);
        reader.interface.toss(part.len);
    }
}

/// Waits until a file changes and then none for the time of `quiet`. Returns the first one. The
/// path belongs to `arena`.
pub fn wait(self: *Watcher, arena: Allocator, quiet: std.Io.Duration) ![]const u8 {
    // top-level loop: ends with the first change.
    while (true) {
        try self.io.sleep(self.pause, .awake);
        const path = try self.findChange() orelse continue;
        const result = try arena.dupe(u8, path);
        try self.waitForQuiet(quiet);
        return result;
    }
}

/// Waits until no file has changed for the time of `quiet`.
pub fn waitForQuiet(self: *Watcher, quiet: std.Io.Duration) !void {
    var left = quiet.nanoseconds;
    while (left > 0) {
        const pause = @min(left, self.pause.nanoseconds);
        try self.io.sleep(.fromNanoseconds(pause), .awake);
        left = if (try self.findChange() == null) left - pause else quiet.nanoseconds;
    }
}

/// A file that is new, gone or has changed since the last look.
fn findChange(self: *Watcher) !?[]const u8 {
    const now = try self.look();
    var first: ?[]const u8 = null;
    var each = now.iterator();
    while (each.next()) |file| {
        const path = file.key_ptr.*;
        if (self.files.get(path)) |before| if (std.meta.eql(before, file.value_ptr.*)) continue;
        // The task does not run, so it was somebody else.
        self.made.remove(path);
        first = firstOf(first, path);
    }
    var gone = self.files.keyIterator();
    while (gone.next()) |path| {
        if (!now.contains(path.*)) first = firstOf(first, path.*);
    }
    // It may be from the arena of the last look.
    const result = if (first) |path| try self.arenas[1].allocator().dupe(u8, path) else null;
    self.keep(now);
    return result;
}

/// So that what is shown does not depend on the order in the map.
fn firstOf(a: ?[]const u8, b: []const u8) []const u8 {
    const other = a orelse return b;
    return if (std.mem.lessThan(u8, other, b)) other else b;
}

/// What the files are like now. It is in the second arena.
fn look(self: *Watcher) !Files {
    const begin = std.Io.Timestamp.now(self.io, .awake);
    const arena = self.arenas[1].allocator();
    var found: glob.Found = .empty;
    for (self.what.any_of) |pattern| {
        try glob.findWithout(self.io, arena, self.dir, pattern, self.what.without, &found);
    }
    var files: Files = .empty;
    try files.ensureTotalCapacity(arena, found.count());
    var paths = found.keyIterator();
    while (paths.next()) |path| {
        if (!self.counts(path.*)) continue;
        // It can be gone again.
        const stat = self.dir.statFile(self.io, path.*, .{}) catch continue;
        const stamp: Stamp = .{ .inode = stat.inode, .size = stat.size, .mtime = stat.mtime };
        files.putAssumeCapacity(path.*, stamp);
    }
    const taken = begin.durationTo(.now(self.io, .awake)).nanoseconds;
    self.pause = .fromNanoseconds(@max(pause_min.nanoseconds, taken * share_of_looks));
    return files;
}

fn counts(self: *const Watcher, path: []const u8) bool {
    if (self.what.also_of.len == 0) return true;
    for (self.what.also_of) |pattern| if (glob.fits(pattern, path)) return true;
    return false;
}

/// `now` is from the last `look`.
fn keep(self: *Watcher, now: Files) void {
    self.files = now;
    std.mem.swap(std.heap.ArenaAllocator, &self.arenas[0], &self.arenas[1]);
    _ = self.arenas[1].reset(.retain_capacity);
}
