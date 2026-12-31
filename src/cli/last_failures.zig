//! The tasks that have failed in the last run, for `zr run --retry-failed`: a name on each line of
//! `.zr/last-failures.txt`.

const std = @import("std");
const fs_util = @import("../util/fs_util.zig");
const TaskResult = @import("../exec/scheduler.zig").TaskResult;

const Allocator = std.mem.Allocator;
const Io = std.Io;

const FOLDER = ".zr";
const FILE = "last-failures.txt";

fn folderOf(arena: Allocator, config_path: []const u8) error{OutOfMemory}![]const u8 {
    const project = std.fs.path.dirname(config_path) orelse ".";
    return std.fs.path.join(arena, &.{ project, FOLDER });
}

pub fn read(io: Io, arena: Allocator, config_path: []const u8) ![]const []const u8 {
    const path = try std.fs.path.join(arena, &.{ try folderOf(arena, config_path), FILE });
    const limit = 1 << 20;
    const text = fs_util.readFileAlloc(io, .cwd(), arena, path, limit) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => |e| return e,
    };
    var names: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |name| try names.append(arena, name);
    return names.items;
}

/// Keeps those of `results` that have failed, and those that did not get their turn.
pub fn save(io: Io, arena: Allocator, config_path: []const u8, results: []const TaskResult) !void {
    var text: std.ArrayList(u8) = .empty;
    for (results) |result| {
        if (!result.success) try text.print(arena, "{s}\n", .{result.task_name});
    }
    const folder = try folderOf(arena, config_path);
    if (text.items.len > 0) try Io.Dir.cwd().createDirPath(io, folder);
    const path = try std.fs.path.join(arena, &.{ folder, FILE });
    Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = text.items }) catch |err| switch (err) {
        // Without the folder there are none from before.
        error.FileNotFound => {},
        else => |e| return e,
    };
}
