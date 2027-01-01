//! Reads a zr-repos.toml.

const std = @import("std");
const fs_util = @import("../util/fs_util.zig");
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

/// Reads a zr-repos.toml. All that it makes of it is in `arena`. Logs what is wrong with the file,
/// and where.
pub fn loadRepoConfig(
    io: std.Io,
    arena: std.mem.Allocator,
    path: []const u8,
) !RepoWorkspaceConfig {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const text = try fs_util.readToEndAlloc(io, file, arena, file_size_max);
    var problem: sigil.core.Diagnostics = undefined;
    const config = parse(arena, text, &problem) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => {
            std.log.err("{s}:{f}", .{ path, problem });
            return err;
        },
    };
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

fn parse(
    arena: std.mem.Allocator,
    text: []const u8,
    problem: *sigil.core.Diagnostics,
) !RepoWorkspaceConfig {
    var tree: sigil.core.ValueTree = undefined; // `init` sets it.
    tree.init(arena);
    const limits: sigil.toml.ParseOptions = .{ .depth_max = 8, .bytes_max = file_size_max };
    const file = try sigil.toml.parse(File, arena, &tree, text, limits, problem);
    const repos = try arena.alloc(RepoConfig, file.repos.count());
    for (repos, file.repos.keys(), file.repos.values()) |*repo, name, source| repo.* = .{
        .name = name,
        .url = source.url,
        .path = source.path,
        .branch = source.branch,
        .tags = source.tags,
    };
    var dependencies: @FieldType(RepoWorkspaceConfig, "dependencies") = .init(arena);
    for (file.deps.keys(), file.deps.values()) |name, wanted| {
        if (wanted.len > 0) try dependencies.put(name, wanted);
    }
    return .{ .name = file.workspace.name, .repos = repos, .dependencies = dependencies };
}

test parse {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var problem: sigil.core.Diagnostics = undefined;
    const start =
        \\[repos.myrepo]
        \\url = "git@github.com:user/repo.git"
        \\
    ;
    const config = try parse(arena.allocator(), start ++ "path = \"./repo\"", &problem);
    try std.testing.expectEqual(null, config.name);
    try std.testing.expectEqual(0, config.dependencies.count());
    try std.testing.expectEqualDeep(&[_]RepoConfig{.{
        .name = "myrepo",
        .url = "git@github.com:user/repo.git",
        .path = "./repo",
        .branch = "main",
    }}, config.repos);

    const result = parse(arena.allocator(), start, &problem);
    try std.testing.expectError(error.MissingField, result);
}
