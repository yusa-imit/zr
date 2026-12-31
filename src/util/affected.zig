//! What has changed in a folder since a commit, as git has it.

const std = @import("std");
const subprocess = @import("subprocess.zig");

const Allocator = std.mem.Allocator;
const Texts = []const []const u8;

/// Whether a file below `folder` is not as in `base`.
pub fn hasChanged(
    io: std.Io,
    gpa: Allocator,
    base: []const u8,
    folder: []const u8,
) !bool {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const files = try changedFiles(io, arena.allocator(), base, folder);
    return files.len > 0;
}

/// The files below `folder` that are not as in `base`, a commit or a branch, whether that is
/// committed or not, and those that git does not know yet. Their paths count from `folder`.
pub fn changedFiles(
    io: std.Io,
    arena: Allocator,
    base: []const u8,
    folder: []const u8,
) !Texts {
    var files: std.ArrayList([]const u8) = .empty;
    // `BASE...HEAD` would leave out what is not committed, and `BASE` alone would take what others
    // have changed since. Without a common commit, as in a shallow clone, that is all there is.
    const since = [_][]const u8{
        "git", "diff", "--name-only", "--relative", "-z", "--merge-base", base, "--",
    };
    const all = [_][]const u8{ "git", "diff", "--name-only", "--relative", "-z", base, "--" };
    appendFiles(io, arena, &since, folder, &files) catch |err| switch (err) {
        error.GitDiffFailed => try appendFiles(io, arena, &all, folder, &files),
        else => return err,
    };
    const new = [_][]const u8{ "git", "ls-files", "--others", "--exclude-standard", "-z" };
    try appendFiles(io, arena, &new, folder, &files);
    return files.items;
}

/// Adds the files that a command of git prints.
fn appendFiles(
    io: std.Io,
    arena: Allocator,
    argv: Texts,
    folder: []const u8,
    files: *std.ArrayList([]const u8),
) !void {
    const result = try subprocess.run(io, arena, .{
        .argv = argv,
        .cwd = folder,
        .max_output_bytes = 10 * 1024 * 1024,
    });
    if (result.term != .exited or result.term.exited != 0) return error.GitDiffFailed;
    // git writes `/` on every system.
    std.mem.replaceScalar(u8, result.stdout, '/', std.fs.path.sep);
    var names = std.mem.tokenizeScalar(u8, result.stdout, 0);
    while (names.next()) |name| try files.append(arena, name);
}
