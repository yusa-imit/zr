//! Reads the environment of this process as it is now.
//!
//! `std.process.Init` and `std.Io.Threaded` keep the environment block the process started with.
//! When something adds a variable with setenv(3) while zr runs, libc moves the block, and the
//! captured one misses it. Lookups and child processes go through this file to see them.

const std = @import("std");
const builtin = @import("builtin");
const Environ = std.process.Environ;

const is_windows = builtin.os.tag == .windows;

comptime {
    // Without libc there is no `environ` symbol, and no setenv(3) either.
    if (!is_windows and !builtin.link_libc) @compileError("zr reads the environment through libc");
}

/// The current environment. The result is invalidated by the next setenv(3).
pub fn current() Environ {
    if (is_windows) return .{ .block = .global };
    return .{ .block = .{ .slice = std.mem.span(std.c.environ) } };
}

/// Returns null on Windows, where the value cannot be borrowed; use `getOwned` there.
pub fn get(key: []const u8) ?[:0]const u8 {
    if (is_windows) return null;
    return current().getPosix(key);
}

pub const GetOwnedError = error{ OutOfMemory, EnvironmentVariableNotFound, InvalidWtf8 };

/// Caller owns the returned memory.
pub fn getOwned(gpa: std.mem.Allocator, key: []const u8) GetOwnedError![]u8 {
    if (!is_windows) {
        return gpa.dupe(u8, get(key) orelse return error.EnvironmentVariableNotFound);
    }
    return current().getAlloc(gpa, key) catch |err| switch (err) {
        error.EnvironmentVariableMissing => error.EnvironmentVariableNotFound,
        error.OutOfMemory, error.InvalidWtf8 => |e| e,
    };
}

/// What to say where a command needs the home folder and there is none.
pub const no_home = "there is no home folder, because HOME is not set";

/// The home folder of the user, or null if the environment does not name one. Windows has it in
/// USERPROFILE, and a shell there can set HOME too. The memory is `arena`'s.
pub fn home(arena: std.mem.Allocator) error{OutOfMemory}!?[]const u8 {
    for ([_][]const u8{ "HOME", "USERPROFILE" }) |name| {
        const path = getOwned(arena, name) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => continue,
        };
        if (path.len > 0) return path;
    }
    return null;
}

pub fn has(comptime key: []const u8) bool {
    if (!is_windows) return get(key) != null;
    return current().getWindows(std.unicode.wtf8ToWtf16LeStringLiteral(key)) != null;
}

/// Copies the current environment. Caller calls `deinit` on the result.
pub fn createMap(gpa: std.mem.Allocator) Environ.CreateMapError!Environ.Map {
    return current().createMap(gpa);
}

test "getOwned: returns a value and reports a missing variable" {
    const gpa = std.testing.allocator;
    const path = try getOwned(gpa, "PATH");
    defer gpa.free(path);
    try std.testing.expect(path.len > 0);
    try std.testing.expect(has("PATH"));
    try std.testing.expect(!has("ZR_TEST_NO_SUCH_VARIABLE"));
    try std.testing.expectError(
        error.EnvironmentVariableNotFound,
        getOwned(gpa, "ZR_TEST_NO_SUCH_VARIABLE"),
    );
}

test "createMap: sees a variable added after the process started" {
    if (is_windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const Setenv = *const fn ([*:0]const u8, [*:0]const u8, c_int) callconv(.c) c_int;
    const setenv = @extern(Setenv, .{ .name = "setenv" });
    try std.testing.expectEqual(@as(c_int, 0), setenv("ZR_TEST_LIVE_ENVIRON", "added", 1));

    var map = try createMap(gpa);
    defer map.deinit();
    try std.testing.expectEqualStrings("added", map.get("ZR_TEST_LIVE_ENVIRON").?);
    try std.testing.expectEqualStrings("added", get("ZR_TEST_LIVE_ENVIRON").?);
}
