//! Reads a zr-repos.toml.

const std = @import("std");
const fs_util = @import("../util/fs_util.zig");
const owned = @import("owned.zig");
const sigil = @import("sigil");
const types = @import("types.zig");

const RepoConfig = types.RepoConfig;
const RepoWorkspaceConfig = types.RepoWorkspaceConfig;
const Tables = @import("file.zig").Tables;

const file_size_max = 10 * 1024 * 1024;

/// What a zr-repos.toml may hold.
const File = struct {
    workspace: struct { name: ?[]const u8 = null } = .{},
    repos: Tables(Repo) = .empty,
    deps: Tables([][]const u8) = .empty,

    const Repo = struct {
        url: []const u8,
        path: []const u8,
        branch: []const u8 = "main",
        tags: [][]const u8 = &.{},
    };
};

/// Loads a zr-repos.toml. Logs what is wrong with it, and where.
pub fn loadRepoConfig(io: std.Io, gpa: std.mem.Allocator, path: []const u8) !RepoWorkspaceConfig {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const text = try fs_util.readToEndAlloc(io, file, gpa, file_size_max);
    defer gpa.free(text);
    var problem: sigil.core.Diagnostics = undefined;
    var config = parse(gpa, text, &problem) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => {
            std.log.err("{s}:{f}", .{ path, problem });
            return err;
        },
    };
    errdefer config.deinit(gpa);
    var dependencies = config.dependencies.iterator();
    while (dependencies.next()) |entry| {
        for (entry.value_ptr.*) |wanted| {
            if (config.find(entry.key_ptr.*) != null and config.find(wanted) != null) continue;
            const text_wrong = "{s}: deps: {s} = [\"{s}\"]: both have to be in repos";
            std.log.err(text_wrong, .{ path, entry.key_ptr.*, wanted });
            return error.UnknownRepository;
        }
    }
    return config;
}

pub fn parseRepoConfig(gpa: std.mem.Allocator, text: []const u8) !RepoWorkspaceConfig {
    var problem: sigil.core.Diagnostics = undefined;
    return parse(gpa, text, &problem);
}

fn parse(
    gpa: std.mem.Allocator,
    text: []const u8,
    problem: *sigil.core.Diagnostics,
) !RepoWorkspaceConfig {
    var tree: sigil.core.ValueTree = undefined; // `init` sets it.
    tree.init(gpa);
    defer tree.deinit();
    const limits: sigil.toml.ParseOptions = .{ .depth_max = 8, .bytes_max = file_size_max };
    const file = try sigil.toml.parse(File, gpa, &tree, text, limits, problem);

    const arena = tree.arena.allocator();
    const repos = try arena.alloc(RepoConfig, file.repos.count());
    for (repos, file.repos.keys(), file.repos.values()) |*repo, name, source| repo.* = .{
        .name = name,
        .url = source.url,
        .path = source.path,
        .branch = source.branch,
        .tags = source.tags,
    };
    var dependencies: @FieldType(RepoWorkspaceConfig, "dependencies") = .init(gpa);
    defer dependencies.deinit();
    for (file.deps.keys(), file.deps.values()) |name, wanted| {
        if (wanted.len > 0) try dependencies.put(name, wanted);
    }
    return owned.copy(gpa, RepoWorkspaceConfig{
        .name = file.workspace.name,
        .repos = repos,
        .dependencies = dependencies,
    });
}

test "parseRepoConfig: basic multi-repo config" {
    const allocator = std.testing.allocator;

    const content =
        \\[workspace]
        \\name = "acme-platform"
        \\
        \\[repos.api]
        \\url = "git@github.com:acme/api.git"
        \\path = "../api"
        \\branch = "main"
        \\tags = ["backend", "core"]
        \\
        \\[repos.frontend]
        \\url = "git@github.com:acme/frontend.git"
        \\path = "../frontend"
        \\
        \\[repos.shared-lib]
        \\url = "git@github.com:acme/shared-lib.git"
        \\path = "../shared-lib"
        \\tags = ["lib", "core"]
        \\
        \\[deps]
        \\api = ["shared-lib"]
        \\frontend = ["shared-lib", "api"]
    ;

    var config = try parseRepoConfig(allocator, content);
    defer config.deinit(allocator);

    // Check workspace name
    try std.testing.expect(config.name != null);
    try std.testing.expectEqualStrings("acme-platform", config.name.?);

    // Check repos count
    try std.testing.expectEqual(@as(usize, 3), config.repos.len);

    // Check api repo
    const api = findRepo(config.repos, "api").?;
    try std.testing.expectEqualStrings("git@github.com:acme/api.git", api.url);
    try std.testing.expectEqualStrings("../api", api.path);
    try std.testing.expectEqualStrings("main", api.branch);
    try std.testing.expectEqual(@as(usize, 2), api.tags.len);

    // Check frontend repo (branch default)
    const frontend = findRepo(config.repos, "frontend").?;
    try std.testing.expectEqualStrings("main", frontend.branch);
    try std.testing.expectEqual(@as(usize, 0), frontend.tags.len);

    // Check dependencies
    try std.testing.expectEqual(@as(usize, 2), config.dependencies.count());

    const api_deps = config.dependencies.get("api").?;
    try std.testing.expectEqual(@as(usize, 1), api_deps.len);
    try std.testing.expectEqualStrings("shared-lib", api_deps[0]);

    const frontend_deps = config.dependencies.get("frontend").?;
    try std.testing.expectEqual(@as(usize, 2), frontend_deps.len);
    try std.testing.expectEqualStrings("shared-lib", frontend_deps[0]);
    try std.testing.expectEqualStrings("api", frontend_deps[1]);
}

test "parseRepoConfig: minimal config" {
    const allocator = std.testing.allocator;

    const content =
        \\[repos.myrepo]
        \\url = "git@github.com:user/repo.git"
        \\path = "./repo"
    ;

    var config = try parseRepoConfig(allocator, content);
    defer config.deinit(allocator);

    try std.testing.expect(config.name == null);
    try std.testing.expectEqual(@as(usize, 1), config.repos.len);
    try std.testing.expectEqual(@as(usize, 0), config.dependencies.count());

    const repo = config.repos[0];
    try std.testing.expectEqualStrings("myrepo", repo.name);
    try std.testing.expectEqualStrings("git@github.com:user/repo.git", repo.url);
    try std.testing.expectEqualStrings("./repo", repo.path);
    try std.testing.expectEqualStrings("main", repo.branch); // default
}

test "parseRepoConfig: missing required field" {
    const allocator = std.testing.allocator;

    const content =
        \\[repos.myrepo]
        \\url = "git@github.com:user/repo.git"
    ;

    const result = parseRepoConfig(allocator, content);
    try std.testing.expectError(error.MissingField, result);
}

fn findRepo(repos: []const RepoConfig, name: []const u8) ?RepoConfig {
    for (repos) |repo| {
        if (std.mem.eql(u8, repo.name, name)) return repo;
    }
    return null;
}
