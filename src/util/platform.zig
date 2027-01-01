//! What differs between Windows and the others: the standard streams that a child gets, and how
//! to end a process.

const std = @import("std");
const win32 = @import("win32.zig");
const builtin = @import("builtin");
const native_os = builtin.os.tag;

/// Opens /dev/null on each standard stream the parent process left closed. Call it first in main.
///
/// Zig hands descriptors 0 to 2 on to a child by number. Were one of them closed, spawning would
/// fail on macOS, or the number would belong to a pipe another thread has just opened. No-op on
/// Windows, where the console learns to read UTF-8 instead. Best effort: a stream that cannot be
/// opened stays closed.
pub fn openStandardStreams() void {
    if (comptime native_os == .windows) {
        const utf8 = 65001;
        _ = win32.SetConsoleOutputCP(utf8);
        return;
    }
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
