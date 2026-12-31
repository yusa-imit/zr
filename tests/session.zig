//! A zr that runs while the test reads what it has shown so far.

const std = @import("std");
const helpers = @import("helpers.zig");

const io = std.testing.io;
const Session = @This();

child: std.process.Child,
shown: std.ArrayList(u8) = .empty,

const wait_ms = 100;
const waits_max = 200;

pub fn start(dir: std.Io.Dir, args: []const []const u8) !Session {
    const gpa = std.testing.allocator;
    const bin = try std.Io.Dir.cwd().realPathFileAlloc(io, helpers.ZR_BIN, gpa);
    defer gpa.free(bin);
    const cwd = try dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(cwd);
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.append(gpa, bin);
    try argv.appendSlice(gpa, args);
    var env = try helpers.testEnviron(gpa);
    defer env.deinit();
    return .{ .child = try std.process.spawn(io, .{
        .argv = argv.items,
        .stdout = .pipe,
        .stderr = .ignore,
        .stdin = .pipe,
        .cwd = .{ .path = cwd },
        .environ_map = &env,
    }) };
}

pub fn deinit(session: *Session) void {
    session.child.kill(io);
    session.shown.deinit(std.testing.allocator);
}

/// Fails if zr does not show `text` within 20 seconds.
pub fn expect(session: *Session, text: []const u8) !void {
    for (0..waits_max) |_| {
        if (std.mem.indexOf(u8, session.shown.items, text) != null) return;
        var fds = [_]std.posix.pollfd{.{
            .fd = session.child.stdout.?.handle,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        if (try std.posix.poll(&fds, wait_ms) == 0) continue;
        var buffer: [4096]u8 = undefined;
        const n = try helpers.read(session.child.stdout.?, &buffer);
        if (n == 0) break;
        try session.shown.appendSlice(std.testing.allocator, buffer[0..n]);
    }
    std.debug.print("zr has shown only: {s}\n", .{session.shown.items});
    return error.NotShown;
}

pub fn answer(session: *Session, text: []const u8) !void {
    try session.child.stdin.?.writeStreamingAll(io, text);
}
