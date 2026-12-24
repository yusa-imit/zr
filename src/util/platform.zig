//! Cross-platform shims for the few POSIX-only calls zr makes: HOME and environment lookup
//! and process kill, pause and resume.
//!
//! Every function is allocation-free. On Windows, lookups return a fixed fallback and pause
//! and resume are no-ops; kill failures are ignored because the target may already be gone.

const std = @import("std");
const win32 = @import("win32.zig");
const environ = @import("environ.zig");
const builtin = @import("builtin");
const native_os = builtin.os.tag;

/// Cross-platform HOME directory lookup.
/// Returns "." on Windows (where POSIX getenv is unavailable).
pub fn getHome() []const u8 {
    if (comptime native_os == .windows) return ".";
    return environ.get("HOME") orelse ".";
}

/// Opens /dev/null on each standard stream the parent process left closed. Call it first in main.
///
/// Zig hands descriptors 0 to 2 on to a child by number. Were one of them closed, spawning would
/// fail on macOS, or the number would belong to a pipe another thread has just opened. No-op on
/// Windows, and best effort: a stream that cannot be opened stays closed.
pub fn openStandardStreams() void {
    if (comptime native_os == .windows) return;
    const posix = std.posix;
    for ([_]posix.fd_t{ posix.STDIN_FILENO, posix.STDOUT_FILENO, posix.STDERR_FILENO }) |fd| {
        if (std.c.fcntl(fd, posix.F.GETFD) != -1) continue;
        // The lowest free descriptor is `fd`: the ones below it were just made sure of.
        const opened = posix.openat(posix.AT.FDCWD, "/dev/null", .{ .ACCMODE = .RDWR }, 0) catch
            return;
        std.debug.assert(opened == fd);
    }
}

/// Cross-platform process kill.
/// Sends SIGKILL on POSIX; uses TerminateProcess on Windows.
pub fn killProcess(pid: std.process.Child.Id) void {
    if (comptime native_os == .windows) {
        _ = win32.TerminateProcess(pid, 1);
    } else {
        std.posix.kill(pid, std.posix.SIG.KILL) catch {};
    }
}

/// Cross-platform process pause.
/// Sends SIGSTOP on POSIX; no-op on Windows.
pub fn pauseProcess(pid: std.process.Child.Id) void {
    if (comptime native_os == .windows) return;
    std.posix.kill(pid, std.posix.SIG.STOP) catch {};
}

/// Cross-platform process resume.
/// Sends SIGCONT on POSIX; no-op on Windows.
pub fn resumeProcess(pid: std.process.Child.Id) void {
    if (comptime native_os == .windows) return;
    std.posix.kill(pid, std.posix.SIG.CONT) catch {};
}

/// Cross-platform getenv wrapper.
/// Returns null on Windows (where POSIX getenv is unavailable).
pub fn getenv(key: []const u8) ?[:0]const u8 {
    if (comptime native_os == .windows) return null;
    return environ.get(key);
}

/// Creates ~/.zr, which installing a plugin or a toolchain expects to find. Tests that install
/// something call this first, so that they do not depend on another test having run before.
pub fn createZrHomeForTest(io: std.Io) !void {
    comptime std.debug.assert(builtin.is_test);
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&buffer, "{s}/.zr", .{getHome()});
    try std.Io.Dir.cwd().createDirPath(io, path);
}

// Tests
test "getHome returns valid path" {
    const home = getHome();
    try std.testing.expect(home.len > 0);
    if (comptime native_os != .windows) {
        // On POSIX, HOME should be set
        try std.testing.expect(!std.mem.eql(u8, home, ".") or environ.get("HOME") == null);
    } else {
        // On Windows, should return "."
        try std.testing.expectEqualStrings(".", home);
    }
}

test "killProcess handles invalid PID without panic" {
    // killProcess silently ignores errors (no-op on invalid PIDs).
    // The test verifies no panic/crash occurs for clearly invalid inputs.
    if (comptime native_os != .windows) {
        killProcess(999999); // ESRCH from kernel, caught internally
        killProcess(1); // permission denied for init, caught internally
    } else {
        killProcess(0); // invalid handle, TerminateProcess failure caught internally
    }
    // If we reach here, no panic occurred — that IS the assertion
}

test "getenv returns env vars on POSIX" {
    if (comptime native_os == .windows) {
        // Windows always returns null
        try std.testing.expectEqual(@as(?[:0]const u8, null), getenv("PATH"));
    } else {
        // PATH should exist on all POSIX systems
        const path = getenv("PATH");
        try std.testing.expect(path != null);
        if (path) |p| {
            try std.testing.expect(p.len > 0);
            // Verify PATH contains reasonable path separators
            const has_separator = std.mem.indexOfScalar(u8, p, ':') != null or
                std.mem.indexOfScalar(u8, p, '/') != null;
            try std.testing.expect(has_separator);
        }
    }
}

test "openStandardStreams: a closed stdin is replaced, open streams are left alone" {
    if (comptime native_os == .windows) return error.SkipZigTest;
    const saved = std.c.dup(std.posix.STDIN_FILENO);
    defer if (saved != -1) {
        _ = std.c.dup2(saved, std.posix.STDIN_FILENO);
        _ = std.c.close(saved);
    };
    _ = std.c.close(std.posix.STDIN_FILENO);
    try std.testing.expectEqual(@as(c_int, -1), std.c.fcntl(0, std.posix.F.GETFD));

    openStandardStreams();
    try std.testing.expect(std.c.fcntl(0, std.posix.F.GETFD) != -1);
    var byte: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), try std.posix.read(0, &byte));
    openStandardStreams();
}
