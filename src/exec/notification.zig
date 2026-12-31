//! Shows a message on the desktop, with the program that the system has for it.

const std = @import("std");
const builtin = @import("builtin");
const subprocess = @import("../util/subprocess.zig");

/// There is none on Windows. Without a desktop, or without the program, nothing happens.
pub fn send(io: std.Io, gpa: std.mem.Allocator, title: []const u8, text: []const u8) void {
    const command: []const []const u8 = switch (builtin.os.tag) {
        .linux => &.{ "notify-send", "--", title, text },
        // The texts are arguments of the script, so nothing in them is run.
        .macos => &.{
            "osascript",
            "-e",
            "on run {title, message}",
            "-e",
            "display notification message with title title",
            "-e",
            "end run",
            "--",
            title,
            text,
        },
        else => return,
    };
    _ = subprocess.spawnAndWait(io, gpa, .{
        .argv = command,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch {
        // The task is done all the same.
    };
}
