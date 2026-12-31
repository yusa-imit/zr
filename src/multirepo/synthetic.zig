//! A workspace made of repositories: `zr workspace sync` writes down the ones of a zr-repos.toml,
//! and the commands for a workspace take them as its members.

const std = @import("std");
const fs_util = @import("../util/fs_util.zig");
const types = @import("../config/types.zig");
const loader = @import("../config/loader.zig");
const repos_mod = @import("../config/repos.zig");
const sync_mod = @import("sync.zig");
const platform = @import("../util/platform.zig");
const owned = @import("../config/owned.zig");

/// Where the file is, below the home of the user.
const FOLDER = ".zr/synthetic-workspace";
const FILE = "metadata.json";

/// Metadata for a synthetic workspace built from multi-repo.
pub const SyntheticWorkspace = struct {
    /// Name of the workspace (from zr-repos.toml [workspace] name).
    name: []const u8,
    /// Absolute path to the directory containing all synced repos.
    root_path: []const u8,
    /// List of member paths (relative to root_path).
    members: []const []const u8,
    /// Dependency map (project name -> list of dependencies).
    dependencies: std.StringHashMap([]const []const u8),

    pub fn deinit(self: *SyntheticWorkspace, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.root_path);
        for (self.members) |m| allocator.free(m);
        allocator.free(self.members);

        var it = self.dependencies.iterator();
        while (it.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            for (entry.value_ptr.*) |dep| allocator.free(dep);
            allocator.free(entry.value_ptr.*);
        }
        self.dependencies.deinit();
    }
};

/// Build a synthetic workspace from a multi-repo configuration.
/// This unifies all repos into a single workspace structure.
pub fn buildSyntheticWorkspace(
    io: std.Io,
    allocator: std.mem.Allocator,
    repo_config_path: []const u8,
) !SyntheticWorkspace {
    // Load repo configuration
    var repo_config = try repos_mod.loadRepoConfig(io, allocator, repo_config_path);
    defer repo_config.deinit(allocator);

    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    for (repo_config.repos) |*repo| {
        const result = try sync_mod.sync(io, arena.allocator(), repo, .{});
        if (result.state != .failed) continue;
        std.log.err("{s}: {s}", .{ repo.name, result.message });
        return error.SyncFailed;
    }

    const root_path = try getRootPath(io, allocator);
    errdefer allocator.free(root_path);

    // Build member list (each repo is a member)
    var members = std.ArrayList([]const u8).empty;
    errdefer {
        for (members.items) |m| allocator.free(m);
        members.deinit(allocator);
    }

    for (repo_config.repos) |repo| {
        const member_path = try allocator.dupe(u8, repo.path);
        try members.append(allocator, member_path);
    }

    // Build dependency map
    var dependencies = std.StringHashMap([]const []const u8).init(allocator);
    errdefer {
        var it = dependencies.iterator();
        while (it.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            for (entry.value_ptr.*) |dep| allocator.free(dep);
            allocator.free(entry.value_ptr.*);
        }
        dependencies.deinit();
    }

    // Copy dependencies from repo config
    var dep_it = repo_config.dependencies.iterator();
    while (dep_it.next()) |entry| {
        const key = try allocator.dupe(u8, entry.key_ptr.*);
        const deps_copy = try allocator.alloc([]const u8, entry.value_ptr.*.len);
        for (entry.value_ptr.*, 0..) |dep, i| {
            deps_copy[i] = try allocator.dupe(u8, dep);
        }
        try dependencies.put(key, deps_copy);
    }

    const workspace_name = if (repo_config.name) |name|
        try allocator.dupe(u8, name)
    else
        try allocator.dupe(u8, "synthetic-workspace");

    return SyntheticWorkspace{
        .name = workspace_name,
        .root_path = root_path,
        .members = try members.toOwnedSlice(allocator),
        .dependencies = dependencies,
    };
}

/// Save synthetic workspace metadata to cache.
pub fn saveSyntheticWorkspace(
    io: std.Io,
    allocator: std.mem.Allocator,
    workspace: *const SyntheticWorkspace,
) !void {
    const folder = try std.fs.path.join(allocator, &.{ platform.getHome(), FOLDER });
    defer allocator.free(folder);
    var dir = try std.Io.Dir.cwd().createDirPathOpen(io, folder, .{});
    defer dir.close(io);
    const text = try std.json.Stringify.valueAlloc(allocator, Metadata{
        .name = workspace.name,
        .root_path = workspace.root_path,
        .members = workspace.members,
    }, .{});
    defer allocator.free(text);
    try dir.writeFile(io, .{ .sub_path = FILE, .data = text });
}

/// What the file holds.
const Metadata = struct {
    name: []const u8,
    root_path: []const u8,
    members: []const []const u8,
};

/// Load synthetic workspace metadata from cache. There is one file for all projects, so this is
/// null unless zr works in the folder where it was made.
pub fn loadSyntheticWorkspace(io: std.Io, allocator: std.mem.Allocator) !?SyntheticWorkspace {
    const path = try std.fs.path.join(allocator, &.{ platform.getHome(), FOLDER, FILE });
    defer allocator.free(path);
    const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer file.close(io);

    const content = try fs_util.readToEndAlloc(io, file, allocator, 10 * 1024 * 1024);
    defer allocator.free(content);

    const metadata = std.json.parseFromSlice(Metadata, allocator, content, .{}) catch |err| {
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // A file that zr cannot read is as good as none. The next sync writes a new one.
            else => return null,
        }
    };
    defer metadata.deinit();
    const here = try getRootPath(io, allocator);
    defer allocator.free(here);
    if (!std.mem.eql(u8, here, metadata.value.root_path)) return null;

    const copy = try owned.copy(allocator, metadata.value);
    return SyntheticWorkspace{
        .name = copy.name,
        .root_path = copy.root_path,
        .members = copy.members,
        .dependencies = std.StringHashMap([]const []const u8).init(allocator),
    };
}

/// Whether there is something to clear.
pub fn hasMetadata(io: std.Io, allocator: std.mem.Allocator) error{OutOfMemory}!bool {
    const folder = try std.fs.path.join(allocator, &.{ platform.getHome(), FOLDER });
    defer allocator.free(folder);
    return if (std.Io.Dir.cwd().access(io, folder, .{})) true else |_| false;
}

/// Clear synthetic workspace cache.
pub fn clearSyntheticWorkspace(io: std.Io, allocator: std.mem.Allocator) !void {
    const folder = try std.fs.path.join(allocator, &.{ platform.getHome(), FOLDER });
    defer allocator.free(folder);
    try std.Io.Dir.cwd().deleteTree(io, folder);
}

/// The folder in which zr works.
fn getRootPath(io: std.Io, allocator: std.mem.Allocator) ![]const u8 {
    return fs_util.realpathAlloc(io, std.Io.Dir.cwd(), allocator, ".");
}

// ========== TESTS ==========

test "SyntheticWorkspace: init and deinit" {
    const allocator = std.testing.allocator;

    const members = try allocator.alloc([]const u8, 2);
    members[0] = try allocator.dupe(u8, "repo1");
    members[1] = try allocator.dupe(u8, "repo2");

    const deps = std.StringHashMap([]const []const u8).init(allocator);

    var workspace = SyntheticWorkspace{
        .name = try allocator.dupe(u8, "test"),
        .root_path = try allocator.dupe(u8, "/tmp"),
        .members = members,
        .dependencies = deps,
    };
    defer workspace.deinit(allocator);

    try std.testing.expectEqualStrings("test", workspace.name);
    try std.testing.expectEqualStrings("/tmp", workspace.root_path);
    try std.testing.expectEqual(@as(usize, 2), workspace.members.len);
}
