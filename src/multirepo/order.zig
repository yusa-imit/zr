//! The order of repositories that depend on each other.

const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("../config/types.zig");
const DAG = @import("../graph/dag.zig").DAG;
const task_graph = @import("../graph/task_graph.zig");
const Repo = types.RepoConfig;
const Config = types.RepoWorkspaceConfig;

/// The repositories of `config`, each after those that it depends on, and otherwise as in the file.
/// If some depend on each other, `circle` gets their names.
pub fn sort(
    arena: Allocator,
    config: *const Config,
    circle: *[]const []const u8,
) error{ OutOfMemory, Circle }![]const *const Repo {
    var graph: DAG = .init(arena);
    const names = try arena.alloc([]const u8, config.repos.len);
    for (names, config.repos) |*name, repo| {
        name.* = repo.name;
        for (dependencies(config, repo.name)) |wanted| try graph.addEdge(repo.name, wanted);
    }
    if (try task_graph.findCircle(arena, &graph, names)) |found| {
        circle.* = found;
        return error.Circle;
    }
    var sorted: std.ArrayList(*const Repo) = .empty;
    for (config.repos) |*repo| try visit(arena, config, repo, &sorted);
    return sorted.items;
}

fn visit(
    arena: Allocator,
    config: *const Config,
    repo: *const Repo,
    sorted: *std.ArrayList(*const Repo),
) error{OutOfMemory}!void {
    if (std.mem.findScalar(*const Repo, sorted.items, repo) != null) return;
    for (dependencies(config, repo.name)) |name| {
        if (config.find(name)) |wanted| try visit(arena, config, wanted, sorted);
    }
    try sorted.append(arena, repo);
}

pub fn dependencies(config: *const Config, name: []const u8) []const []const u8 {
    return config.dependencies.get(name) orelse &.{};
}

/// The names of the repositories that depend on the one called `name`.
pub fn dependents(
    arena: Allocator,
    config: *const Config,
    name: []const u8,
) error{OutOfMemory}![]const []const u8 {
    var found: std.ArrayList([]const u8) = .empty;
    for (config.repos) |repo| {
        if (contains(dependencies(config, repo.name), name)) try found.append(arena, repo.name);
    }
    return found.items;
}

pub fn contains(names: []const []const u8, name: []const u8) bool {
    for (names) |other| if (std.mem.eql(u8, other, name)) return true;
    return false;
}

test "sort" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var config: Config = .init(a);
    config.repos = &.{
        .{ .name = "app", .url = "", .path = "" },
        .{ .name = "alone", .url = "", .path = "" },
        .{ .name = "lib", .url = "", .path = "" },
        .{ .name = "base", .url = "", .path = "" },
    };
    try config.dependencies.put("app", try a.dupe([]const u8, &.{ "lib", "base" }));
    try config.dependencies.put("lib", try a.dupe([]const u8, &.{"base"}));
    var circle: []const []const u8 = &.{};
    const sorted = try sort(a, &config, &circle);
    for ([_][]const u8{ "base", "lib", "app", "alone" }, sorted) |name, repo| {
        try std.testing.expectEqualStrings(name, repo.name);
    }
    try std.testing.expectEqual(2, (try dependents(a, &config, "base")).len);

    try config.dependencies.put("base", try a.dupe([]const u8, &.{"lib"}));
    try std.testing.expectError(error.Circle, sort(a, &config, &circle));
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "lib", "base" }), circle);
}
