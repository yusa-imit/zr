const std = @import("std");
const fs_util = @import("../util/fs_util.zig");
const sailor = @import("sailor");
const loader = @import("../config/loader.zig");
const common = @import("common.zig");
const members_run = @import("members_run.zig");
const options = @import("options.zig");
const run_answers = @import("run_answers.zig");
const RunOptions = @import("run_options.zig").RunOptions;
const color = @import("../output/color.zig");
const workspace_mod = @import("workspace.zig");
const affected_util = @import("../util/affected.zig");

pub const SYNTAX: options.Syntax = .{
    .command = "affected",
    .help =
    \\Usage: zr affected <task> [options]
    \\       zr affected --list [options]
    \\
    \\Runs a task in the workspace members that have changed.
    \\
    \\Options:
    \\  --base <ref>              Compare with this commit or branch (default: HEAD)
    \\  --include-dependents      Also the members that depend on a changed one
    \\  --include-dependencies    Also the members that a changed one depends on
    \\  --exclude-self            Not the changed ones themselves
    \\  --list                    Only list the members
    \\  --param <name=value>      Give a parameter of the task a value
    \\  --input <name=value>      Answer a question of a task beforehand
    \\  --yes                     Say yes to all tasks that ask first
    \\  --non-interactive         Ask nothing. What needs a yes is left out
    \\  -h, --help                Show this help
    \\
    \\Examples:
    \\  zr affected test --base origin/main
    \\  zr affected lint --include-dependents
    \\  zr affected --list --base main
    \\
    ,
    .flags = &members_run.flags ++ [_]options.Flag{
        .{ .name = "base", .type = .string },
        .{ .name = "include-dependents", .type = .bool },
        .{ .name = "include-dependencies", .type = .bool },
        .{ .name = "exclude-self", .type = .bool },
        .{ .name = "list", .type = .bool },
    },
    .words = &.{"task name"},
    .optional = 1,
};

/// `zr affected <task> [options]`
/// Run a task on affected workspace members based on git changes.
///
pub fn cmdAffected(
    io: std.Io,
    allocator: std.mem.Allocator,
    args: []const []const u8,
    globals: *const RunOptions,
    w: *std.Io.Writer,
    ew: *std.Io.Writer,
) !u8 {
    const config_path = globals.config_path;
    const json_output = globals.as_json;
    const use_color = globals.use_color;
    var given: options.Args(SYNTAX) = .init(allocator);
    defer given.deinit();
    if (try given.read(args, w, ew, use_color)) |code| return code;
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    var settings = globals.*;
    if (!try run_answers.takeFlags(arena.allocator(), given, args, &settings, "affected", ew)) {
        return 1;
    }
    const base_ref = given.text("base") orelse "HEAD";
    const include_dependents = given.has("include-dependents");
    const include_dependencies = given.has("include-dependencies");
    const exclude_self = given.has("exclude-self");
    const list_only = given.has("list");
    const task_name = given.word(0);
    if (task_name == null and !list_only) {
        try color.printError(ew, use_color, "affected: missing task name\n", .{});
        try ew.writeAll("\n  Hint: zr affected --help\n");
        return 1;
    }

    var cfg = (try common.loadConfig(io, allocator, config_path, globals.profile, ew, use_color)) orelse return 1;
    defer cfg.deinit();

    if (cfg.workspace == null) {
        try color.printError(ew, use_color, "[Affected]: not a workspace project\n\n  Hint: define [workspace] in {s} to use affected detection\n", .{config_path});
        return 1;
    }

    // Resolve workspace members
    const members = try workspace_mod.resolveWorkspaceMembers(io, allocator, cfg.workspace.?, common.CONFIG_FILE);
    defer {
        for (members) |m| allocator.free(m);
        allocator.free(members);
    }

    if (members.len == 0) {
        try color.printError(ew, use_color, "[Affected]: no workspace members found\n\n  Hint: check your [workspace] members patterns\n", .{});
        return 1;
    }

    // Get current working directory for git operations
    const cwd = fs_util.realpathAlloc(io, std.Io.Dir.cwd(), allocator, ".") catch ".";
    defer allocator.free(cwd);

    // Detect affected projects
    var affected_result = affected_util.detectAffected(io, allocator, base_ref, members, cwd) catch |err| {
        try color.printError(ew, use_color, "[Affected]: failed to detect changes: {s}\n\n  Hint: ensure git is installed and this is a git repository\n", .{@errorName(err)});
        return 1;
    };
    defer affected_result.deinit(allocator);

    // Build dependency map from workspace members for expansion
    var dep_map = std.StringHashMap([]const []const u8).init(allocator);
    defer {
        var dep_it = dep_map.iterator();
        while (dep_it.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            for (entry.value_ptr.*) |dep| allocator.free(dep);
            allocator.free(entry.value_ptr.*);
        }
        dep_map.deinit();
    }

    for (members) |member_path| {
        const member_cfg_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ member_path, common.CONFIG_FILE });
        defer allocator.free(member_cfg_path);

        var member_cfg = loader.loadFromFile(io, allocator, member_cfg_path) catch continue;
        defer member_cfg.deinit();

        if (member_cfg.workspace) |member_ws| {
            if (member_ws.member_dependencies.len > 0) {
                const deps_copy = try allocator.alloc([]const u8, member_ws.member_dependencies.len);
                for (member_ws.member_dependencies, 0..) |dep, dep_idx| {
                    deps_copy[dep_idx] = try allocator.dupe(u8, dep);
                }
                const key = try allocator.dupe(u8, member_path);
                try dep_map.put(key, deps_copy);
            }
        }
    }

    // Those that changed, before the ones that depend on them join them.
    var changed = try affected_result.projects.clone();
    defer changed.deinit();
    if (include_dependents or exclude_self) {
        try affected_util.expandWithDependents(allocator, &affected_result, dep_map);
    }

    // Build final project list
    var final_projects = std.ArrayList([]const u8).empty;
    defer {
        for (final_projects.items) |p| allocator.free(p);
        final_projects.deinit(allocator);
    }
    for (members) |member| {
        if (!affected_result.contains(member)) continue;
        if (exclude_self and changed.contains(member)) continue;
        try final_projects.append(allocator, try allocator.dupe(u8, member));
    }

    // The list grows while its members bring what they depend on.
    var index: usize = 0;
    while (include_dependencies and index < final_projects.items.len) : (index += 1) {
        for (dep_map.get(final_projects.items[index]) orelse &.{}) |dependency| {
            const is_in = for (final_projects.items) |member| {
                if (std.mem.eql(u8, member, dependency)) break true;
            } else false;
            if (is_in) continue;
            try final_projects.append(allocator, try allocator.dupe(u8, dependency));
        }
    }

    if (final_projects.items.len == 0) {
        if (list_only) {
            if (!json_output) {
                try color.printSuccess(w, use_color, "No affected projects found\n", .{});
            } else {
                try w.print("{{\"affected\":[]}}\n", .{});
            }
            return 0;
        } else {
            try color.printSuccess(w, use_color, "No affected projects — nothing to run\n", .{});
            return 0;
        }
    }

    // List mode: just print affected projects
    if (list_only) {
        if (json_output) {
            const JsonArr = sailor.fmt.JsonArray(*std.Io.Writer);
            try w.writeAll("{\"affected\":");
            var arr = try JsonArr.init(w);
            for (final_projects.items) |proj| {
                try arr.addString(proj);
            }
            try arr.end();
            try w.writeAll("}\n");
        } else {
            try color.printHeader(w, use_color, "Affected projects ({d}):\n", .{final_projects.items.len});
            for (final_projects.items) |proj| {
                try w.print("  • {s}\n", .{proj});
            }
        }
        return 0;
    }

    // Run task on affected projects
    // Use workspace run logic with filtered members
    if (!json_output) {
        try color.printHeader(w, use_color, "Running task '{s}' on {d} affected project(s)...\n\n", .{ task_name.?, final_projects.items.len });
    }

    return members_run.run(io, allocator, .{
        .task = task_name.?,
        .members = final_projects.items,
        .workspace = &cfg,
        .settings = settings,
    }, w, ew);
}
