//! Ends a process, or sends it a signal, with all that it has started.

const std = @import("std");
const builtin = @import("builtin");
const platform = @import("platform.zig");
const subprocess = @import("subprocess.zig");

const Allocator = std.mem.Allocator;
pub const Id = std.process.Child.Id;
const posix = std.posix;

/// A process and the one that has started it.
const Link = struct { process: posix.pid_t, parent: posix.pid_t };

/// How often to look for processes that were started meanwhile.
const rounds_max = 8;

/// A child of `root` that has left it, as a daemon does, goes on. On Windows only `root` ends.
pub fn kill(io: std.Io, gpa: Allocator, root: Id) void {
    if (comptime builtin.os.tag == .windows) return platform.killProcess(root);
    send(io, gpa, root, .KILL);
}

/// Sends `signal` to `root` and to all that it has started.
pub fn send(io: std.Io, gpa: Allocator, root: posix.pid_t, signal: posix.SIG) void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var family: std.ArrayList(posix.pid_t) = .empty;
    sendTo(io, arena.allocator(), &family, root, signal);
}

/// Like `send`, and adds all of them to `family`.
pub fn sendTo(
    io: std.Io,
    arena: Allocator,
    family: *std.ArrayList(posix.pid_t),
    root: posix.pid_t,
    signal: posix.SIG,
) void {
    const first = family.items.len;
    stopAll(io, arena, family, root) catch {
        // Without memory, or if nobody can say which processes there are. Those it knows get it.
    };
    const all = if (family.items.len == first) &.{root} else family.items[first..];
    for (all) |process| posix.kill(process, signal) catch {};
    // None of them goes on before all have it, so a shell starts no other command meanwhile.
    for (all) |process| posix.kill(process, .CONT) catch {};
}

fn stopAll(
    io: std.Io,
    arena: Allocator,
    family: *std.ArrayList(posix.pid_t),
    root: posix.pid_t,
) !void {
    const first = family.items.len;
    try family.append(arena, root);
    // A process that is stopped starts no other one, so this finds all of them.
    posix.kill(root, .STOP) catch return;
    for (0..rounds_max) |_| {
        const known = family.items.len;
        const links = if (builtin.os.tag == .linux)
            try readProc(io, arena)
        else
            try askPs(io, arena);
        try addChildren(arena, family, first, links);
        if (family.items.len == known) return;
        for (family.items[known..]) |process| posix.kill(process, .STOP) catch {};
    }
}

/// Whether `process` has not ended yet. Not for Windows.
pub fn isThere(io: std.Io, process: Id) bool {
    if (comptime builtin.os.tag == .windows) return false;
    if (builtin.os.tag != .linux) {
        posix.kill(process, @fromBackingInt(0)) catch return false;
        return true;
    }
    // In a container it may be that nobody asks how it has ended, and then it still has a number.
    var path_buffer: [32]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buffer, "/proc/{d}/stat", .{process}) catch
        unreachable; // proof: a number has 10 digits at most.
    var buffer: [512]u8 = undefined;
    const text = std.Io.Dir.cwd().readFile(io, path, &buffer) catch return false;
    const end = std.mem.findScalarLast(u8, text, ')') orelse return false;
    return !std.mem.startsWith(u8, text[end + 1 ..], " Z");
}

/// Adds the children of those in `family` from `first` on, and their children.
fn addChildren(
    arena: Allocator,
    family: *std.ArrayList(posix.pid_t),
    first: usize,
    links: []const Link,
) error{OutOfMemory}!void {
    var index = first;
    while (index < family.items.len) : (index += 1) {
        for (links) |link| {
            if (link.parent != family.items[index]) continue;
            if (std.mem.findScalar(posix.pid_t, family.items, link.process) != null) continue;
            try family.append(arena, link.process);
        }
    }
}

fn readProc(io: std.Io, arena: Allocator) ![]const Link {
    var links: std.ArrayList(Link) = .empty;
    var folder = try std.Io.Dir.openDirAbsolute(io, "/proc", .{ .iterate = true });
    defer folder.close(io);
    var entries = folder.iterate();
    while (try entries.next(io)) |entry| {
        const process = std.fmt.parseInt(posix.pid_t, entry.name, 10) catch continue;
        var path_buffer: [32]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buffer, "{d}/stat", .{process});
        var buffer: [512]u8 = undefined;
        // It may have ended meanwhile.
        const text = folder.readFile(io, path, &buffer) catch continue;
        const parent = parentIn(text) orelse continue;
        try links.append(arena, .{ .process = process, .parent = parent });
    }
    return links.items;
}

/// The parent in `PID (NAME) STATE PARENT ...`. The name can have spaces and brackets in it.
fn parentIn(stat: []const u8) ?posix.pid_t {
    const end = std.mem.findScalarLast(u8, stat, ')') orelse return null;
    var words = std.mem.tokenizeScalar(u8, stat[end + 1 ..], ' ');
    _ = words.next();
    return std.fmt.parseInt(posix.pid_t, words.next() orelse return null, 10) catch null;
}

fn askPs(io: std.Io, arena: Allocator) ![]const Link {
    const result = try subprocess.run(io, arena, .{
        .argv = &.{ "ps", "-A", "-o", "pid=,ppid=" },
        .max_output_bytes = 4 << 20,
    });
    var links: std.ArrayList(Link) = .empty;
    var lines = std.mem.tokenizeScalar(u8, result.stdout, '\n');
    while (lines.next()) |line| {
        var words = std.mem.tokenizeScalar(u8, line, ' ');
        const process = words.next() orelse continue;
        const parent = words.next() orelse continue;
        try links.append(arena, .{
            .process = std.fmt.parseInt(posix.pid_t, process, 10) catch continue,
            .parent = std.fmt.parseInt(posix.pid_t, parent, 10) catch continue,
        });
    }
    return links.items;
}

test "parentIn" {
    try std.testing.expectEqual(7, parentIn("42 (sh) S 7 42 1 0").?);
    try std.testing.expectEqual(7, parentIn("42 (a) b (c) R 7 42").?);
    for ([_][]const u8{ "", "42 (sh", "42 (sh) S", "42 (sh) S x" }) |text| {
        try std.testing.expectEqual(null, parentIn(text));
    }
}

test "addChildren" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var family: std.ArrayList(posix.pid_t) = .empty;
    // What is from another root does not matter.
    try family.appendSlice(arena.allocator(), &.{ 1, 5 });
    const links = [_]Link{
        .{ .process = 9, .parent = 8 }, .{ .process = 5, .parent = 1 },
        .{ .process = 6, .parent = 1 }, .{ .process = 8, .parent = 5 },
        .{ .process = 7, .parent = 5 },
    };
    try addChildren(arena.allocator(), &family, 1, &links);
    try std.testing.expectEqualSlices(posix.pid_t, &.{ 1, 5, 8, 7, 9 }, family.items);
}

test "isThere" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    const argv = &.{ "sleep", "20" };
    var child = try subprocess.spawn(io, std.testing.allocator, .{ .argv = argv });
    const id = child.id.?;
    errdefer child.kill(io);
    try std.testing.expect(isThere(io, id));
    child.kill(io);
    try std.testing.expect(!isThere(io, id));
}

test "the ways to ask which processes there are find this one" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var child = try subprocess.spawn(io, arena.allocator(), .{ .argv = &.{ "sleep", "20" } });
    defer child.kill(io);
    const ps = askPs(io, arena.allocator()) catch |err| switch (err) {
        // Not each system has it. zr needs it only where there is no /proc.
        error.FileNotFound => &.{},
        else => |e| return e,
    };
    const proc = if (builtin.os.tag == .linux) try readProc(io, arena.allocator()) else ps;
    for ([_][]const Link{ ps, proc }) |links| {
        if (links.len == 0) continue;
        const parent = for (links) |link| {
            if (link.process == child.id.?) break link.parent;
        } else return error.NotFound;
        try std.testing.expectEqual(std.c.getpid(), parent);
    }
}
