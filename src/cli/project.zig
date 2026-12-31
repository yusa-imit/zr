//! The folder of the project, which is the one of its zr.toml. zr works there wherever it was
//! started, because the paths in zr.toml, `.env` and what zr keeps count from there.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Where zr was started, once it has left that folder. This is as global as the folder itself.
var start_buffer: [std.fs.max_path_bytes]u8 = undefined;
var start: ?[]const u8 = null;

/// Finds the settings, which are `given` or a file called `name` in this folder or one above, and
/// goes to their folder. Without any, it stays. Returns their path, which the caller frees.
pub fn enter(io: std.Io, gpa: Allocator, given: ?[]const u8, name: []const u8) ![]const u8 {
    const found = if (given) |path|
        try pathOfArgument(gpa, path)
    else
        try find(io, gpa, name) orelse return gpa.dupe(u8, name);
    errdefer gpa.free(found);
    // The command says what is wrong with settings that are not there.
    std.Io.Dir.cwd().access(io, found, .{}) catch return found;

    var here_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const here = here_buffer[0..try std.Io.Dir.cwd().realPathFile(io, ".", &here_buffer)];
    const path = try std.fs.path.resolve(gpa, &.{ here, found });
    defer gpa.free(path);
    const folder = std.fs.path.dirname(path) orelse here;
    if (std.mem.eql(u8, folder, here)) return found;

    try std.process.setCurrentPath(io, folder);
    if (start == null) {
        @memcpy(start_buffer[0..here.len], here);
        start = start_buffer[0..here.len];
    }
    const copy = try gpa.dupe(u8, path);
    gpa.free(found);
    return copy;
}

/// The path of the nearest file called `name`, in this folder or one above. The caller frees it.
fn find(io: std.Io, gpa: Allocator, name: []const u8) !?[]const u8 {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    var folder: []const u8 = buffer[0..try std.Io.Dir.cwd().realPathFile(io, ".", &buffer)];
    // Each pass makes `folder` shorter.
    for (0..folder.len + 1) |_| {
        const path = try std.fs.path.join(gpa, &.{ folder, name });
        if (std.Io.Dir.accessAbsolute(io, path, .{})) return path else |err| {
            gpa.free(path);
            switch (err) {
                error.FileNotFound => {},
                else => return err,
            }
        }
        folder = std.fs.path.dirname(folder) orelse return null;
    }
    return null;
}

/// The path that `argument` names, which counts from where zr was started. The caller frees it.
pub fn pathOfArgument(gpa: Allocator, argument: []const u8) error{OutOfMemory}![]const u8 {
    const folder = start orelse return gpa.dupe(u8, argument);
    return std.fs.path.resolve(gpa, &.{ folder, argument });
}
