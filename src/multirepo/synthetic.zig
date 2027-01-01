//! A workspace made of repositories: `zr workspace sync` writes down the ones of a zr-repos.toml,
//! and the commands for a workspace take them as its members.

const std = @import("std");
const environ = @import("../util/environ.zig");
const fs_util = @import("../util/fs_util.zig");
const repos = @import("../config/repos.zig");
const sync = @import("sync.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Text = []const u8;

/// Where the file is, below the home of the user.
pub const FOLDER = ".zr/synthetic-workspace";
const FILE = "metadata.json";
const file_bytes_max = 10 << 20;

/// What the file holds.
pub const Workspace = struct {
    name: Text,
    /// The folder in which it was made.
    root_path: Text,
    /// The folders of the repositories, as paths in `root_path`.
    members: []const Text,
};

/// Clones or pulls the repositories of the zr-repos.toml at `path`. What it returns is in `arena`.
pub fn make(io: Io, arena: Allocator, path: Text) !Workspace {
    const config = try repos.loadRepoConfig(io, arena, path);
    const members = try arena.alloc(Text, config.repos.len);
    for (members, config.repos) |*member, *repo| {
        member.* = repo.path;
        const result = try sync.sync(io, arena, repo, .{});
        if (result.state != .failed) continue;
        std.log.err("{s}: {s}", .{ repo.name, result.message });
        return error.SyncFailed;
    }
    return .{
        .name = config.name orelse "synthetic-workspace",
        .root_path = try here(io, arena),
        .members = members,
    };
}

/// Writes it into `home`, where `load` finds it.
pub fn save(io: Io, arena: Allocator, home: Text, workspace: *const Workspace) !void {
    const folder = try std.fs.path.join(arena, &.{ home, FOLDER });
    var dir = try Io.Dir.cwd().createDirPathOpen(io, folder, .{});
    defer dir.close(io);
    const text = try std.json.Stringify.valueAlloc(arena, workspace, .{});
    try dir.writeFile(io, .{ .sub_path = FILE, .data = text });
}

/// The workspace that `save` has written. There is one file for all projects, so this is null
/// unless zr works in the folder where it was made.
pub fn load(io: Io, arena: Allocator) !?Workspace {
    const home = try environ.home(arena) orelse return null;
    const path = try std.fs.path.join(arena, &.{ home, FOLDER, FILE });
    const file = Io.Dir.cwd().openFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer file.close(io);
    const text = try fs_util.readToEndAlloc(io, file, arena, file_bytes_max);
    const workspace = std.json.parseFromSliceLeaky(Workspace, arena, text, .{}) catch |err| {
        switch (err) {
            error.OutOfMemory => |e| return e,
            // A file that zr cannot read is as good as none. The next sync writes a new one.
            else => return null,
        }
    };
    return if (std.mem.eql(u8, try here(io, arena), workspace.root_path)) workspace else null;
}

/// The folder in which zr works.
fn here(io: Io, arena: Allocator) !Text {
    return fs_util.realpathAlloc(io, Io.Dir.cwd(), arena, ".");
}
