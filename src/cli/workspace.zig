const std = @import("std");
const stdx = @import("../stdx.zig");
const fs_util = @import("../util/fs_util.zig");
const sailor = @import("sailor");
const color = @import("../output/color.zig");
const common = @import("common.zig");
const members_run = @import("members_run.zig");
const project = @import("project.zig");
const loader = @import("../config/loader.zig");
const run_answers = @import("run_answers.zig");
const glob = @import("../util/glob.zig");
const affected_mod = @import("../util/affected.zig");
const environ = @import("../util/environ.zig");
const synthetic = @import("../multirepo/synthetic.zig");
const options = @import("options.zig");
const RunOptions = @import("run_options.zig").RunOptions;

pub const HELP =
    \\Usage: zr workspace list
    \\       zr workspace run <task>
    \\       zr workspace sync [path]
    \\
    \\Several projects in one folder, which are the members of a workspace.
    \\
    \\  list    Show the folders of the members
    \\  run     Run a task in every member that has it
    \\  sync    Get the repositories of a zr-repos.toml, and make a workspace of them
    \\
    \\`zr --affected <ref> workspace run <task>` leaves out the members that have not changed.
    \\
;

pub const LIST: options.Syntax = .{ .command = "workspace list", .help = HELP };
pub const RUN: options.Syntax = .{
    .command = "workspace run",
    .help =
    \\Usage: zr workspace run <task> [options]
    \\
    \\Runs a task in every member of the workspace that has it.
    \\
    \\Options:
    \\  --param <name=value>   Give a parameter of the task a value
    \\  --input <name=value>   Answer a question of a task beforehand
    \\  --yes                  Say yes to all tasks that ask first
    \\  --non-interactive      Ask nothing. What needs a yes is left out
    \\  -j, --jobs <n>         Run at most n tasks of a member at once
    \\  -n, --dry-run          Show what would run, and run nothing
    \\  -h, --help             Show this help
    \\
    \\`zr --affected <ref> workspace run <task>` leaves out the members that have not changed.
    \\
    ,
    .flags = &members_run.flags,
    .words = &.{"task name"},
};
pub const SYNC: options.Syntax =
    .{ .command = "workspace sync", .help = HELP, .words = &.{"path"}, .optional = 1 };

/// `zr workspace`. `all` begins with the subcommand.
pub fn run(
    io: std.Io,
    allocator: std.mem.Allocator,
    all: []const []const u8,
    settings: *const RunOptions,
    affected_base: ?[]const u8,
    w: *std.Io.Writer,
    ew: *std.Io.Writer,
) !u8 {
    const use_color = settings.use_color;
    const path = settings.config_path;
    if (all.len == 0 or options.isHelp(all[0])) {
        try w.writeAll(HELP);
        return if (all.len == 0) 1 else 0;
    }
    const args = all[1..];
    const Subcommand = enum { list, run, sync };
    const subcommand = std.meta.stringToEnum(Subcommand, all[0]) orelse {
        const text = "workspace: unknown subcommand '{s}'\n\n  Hint: list, run or sync\n";
        try color.printError(ew, use_color, text, .{all[0]});
        return 1;
    };
    switch (subcommand) {
        inline else => |sub| {
            const syntax = switch (sub) {
                .list => LIST,
                .run => RUN,
                .sync => SYNC,
            };
            var given: options.Args(syntax) = .init(allocator);
            defer given.deinit();
            if (try given.read(args, w, ew, use_color)) |code| return code;
            return switch (sub) {
                .list => cmdWorkspaceList(io, allocator, path, settings.as_json, w, ew, use_color),
                .sync => cmdWorkspaceSync(io, allocator, given.word(0), w, ew, use_color),
                .run => {
                    var arena: std.heap.ArenaAllocator = .init(allocator);
                    defer arena.deinit();
                    var own = settings.*;
                    const name = syntax.command;
                    const is_right =
                        try run_answers.takeFlags(arena.allocator(), given, args, &own, name, ew);
                    if (!is_right) return 1;
                    const task = given.word(0).?;
                    return cmdWorkspaceRun(io, allocator, task, &own, affected_base, w, ew);
                },
            };
        },
    }
}

/// The folders of the members, in order: those that a pattern of `ws` names and that have a file
/// `config_filename`. The caller frees them.
pub fn resolveWorkspaceMembers(
    io: std.Io,
    allocator: std.mem.Allocator,
    ws: loader.Workspace,
    config_filename: []const u8,
) ![][]const u8 {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    // Two patterns can name one folder.
    var members: std.BufSet = .init(arena.allocator());
    for (ws.members) |pattern| {
        const folders = glob.findDirs(io, arena.allocator(), .cwd(), pattern) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => continue,
        };
        for (folders) |folder| {
            const path = try std.fs.path.join(arena.allocator(), &.{ folder, config_filename });
            std.Io.Dir.cwd().access(io, path, .{}) catch continue;
            try members.insert(folder);
        }
    }

    var found: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (found.items) |folder| allocator.free(folder);
        found.deinit(allocator);
    }
    try found.ensureTotalCapacityPrecise(allocator, members.count());
    var folders = members.iterator();
    while (folders.next()) |folder| {
        found.appendAssumeCapacity(try allocator.dupe(u8, folder.*));
    }
    std.mem.sort([]const u8, found.items, {}, stdx.isBefore);
    return found.toOwnedSlice(allocator);
}

fn cmdWorkspaceList(
    io: std.Io,
    allocator: std.mem.Allocator,
    config_path: []const u8,
    json_output: bool,
    w: *std.Io.Writer,
    ew: *std.Io.Writer,
    use_color: bool,
) !u8 {
    // Check if synthetic workspace is active
    var synthetic_workspace = try synthetic.loadSyntheticWorkspace(io, allocator);
    if (synthetic_workspace) |*sw| {
        defer sw.deinit(allocator);

        if (json_output) {
            const JsonArr = sailor.fmt.JsonArray(*std.Io.Writer);
            try w.writeAll("{\"members\":");
            var members_arr = try JsonArr.init(w);
            for (sw.members) |m| {
                var obj = try members_arr.beginObject();
                try obj.addString("path", m);
                try obj.end();
            }
            try members_arr.end();
            try w.writeAll("}\n");
        } else {
            try color.printBold(w, use_color, "Workspace Members ({d}) [synthetic]:\n", .{sw.members.len});
            if (sw.members.len == 0) {
                try color.printDim(w, use_color, "  (no members found)\n", .{});
            } else {
                for (sw.members) |m| {
                    try w.print("  {s}\n", .{m});
                }
            }
        }

        return 0;
    }

    // Fall back to regular workspace configuration
    var config = (try common.loadConfig(
        io,
        allocator,
        config_path,
        null,
        ew,
        use_color,
    )) orelse return 1;
    defer config.deinit();

    const ws = config.workspace orelse {
        try color.printError(
            ew,
            use_color,
            "workspace: no [workspace] section in {s}\n\n  Hint: Add [workspace] members = [\"packages/*\"] to your zr.toml\n",
            .{config_path},
        );
        return 1;
    };

    const members = try resolveWorkspaceMembers(io, allocator, ws, common.CONFIG_FILE);
    defer {
        for (members) |m| allocator.free(m);
        allocator.free(members);
    }

    if (json_output) {
        const JsonArr = sailor.fmt.JsonArray(*std.Io.Writer);
        try w.writeAll("{\"members\":");
        var members_arr = try JsonArr.init(w);
        for (members) |m| {
            var obj = try members_arr.beginObject();
            try obj.addString("path", m);
            try obj.end();
        }
        try members_arr.end();
        try w.writeAll("}\n");
    } else {
        try color.printBold(w, use_color, "Workspace Members ({d}):\n", .{members.len});
        if (members.len == 0) {
            try color.printDim(w, use_color, "  (no members found — check your glob patterns)\n", .{});
        } else {
            for (members) |m| {
                try w.print("  {s}\n", .{m});
            }
        }
    }

    return 0;
}

fn cmdWorkspaceRun(
    io: std.Io,
    allocator: std.mem.Allocator,
    task_name: []const u8,
    settings: *const RunOptions,
    affected_base: ?[]const u8,
    w: *std.Io.Writer,
    ew: *std.Io.Writer,
) !u8 {
    var synthetic_workspace = try synthetic.loadSyntheticWorkspace(io, allocator);
    defer if (synthetic_workspace) |*sw| sw.deinit(allocator);
    var root_config_opt: ?loader.Config = null;
    defer if (root_config_opt) |*cfg| cfg.deinit();
    var resolved: []const []const u8 = &.{};
    defer glob.free(allocator, resolved);

    const members = if (synthetic_workspace) |*sw| sw.members else members: {
        root_config_opt = (try common.loadConfig(
            io,
            allocator,
            settings.config_path,
            settings.profile,
            ew,
            settings.use_color,
        )) orelse return 1;
        const ws = root_config_opt.?.workspace orelse {
            try color.printError(
                ew,
                settings.use_color,
                "workspace: no [workspace] section in {s}\n\n  Hint: Add [workspace] members = [\"packages/*\"] to your zr.toml\n",
                .{settings.config_path},
            );
            return 1;
        };
        resolved = try resolveWorkspaceMembers(io, allocator, ws, common.CONFIG_FILE);
        break :members resolved;
    };

    if (members.len == 0) {
        try color.printError(
            ew,
            settings.use_color,
            "workspace: no member directories found\n\n  Hint: Check your [workspace] members patterns\n",
            .{},
        );
        return 1;
    }

    // Filter members based on affected detection if --affected is provided
    var filtered_members: []const []const u8 = undefined;
    var filtered: std.ArrayList([]const u8) = .empty;
    defer filtered.deinit(allocator);
    var affected_result_opt: ?affected_mod.AffectedResult = null;
    defer if (affected_result_opt) |*ar| ar.deinit(allocator);

    if (affected_base) |base_ref| {
        const cwd = fs_util.realpathAlloc(io, std.Io.Dir.cwd(), allocator, ".") catch ".";
        defer allocator.free(cwd);

        affected_result_opt = affected_mod.detectAffected(
            io,
            allocator,
            base_ref,
            members,
            cwd,
        ) catch |err| {
            try color.printError(
                ew,
                settings.use_color,
                "workspace: affected detection failed: {s}\n\n  Hint: Ensure git is installed and {s} is a valid git reference\n",
                .{ @errorName(err), base_ref },
            );
            return 1;
        };

        // Build dependency map from all workspace member configs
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
            const member_cfg = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ member_path, common.CONFIG_FILE });
            defer allocator.free(member_cfg);

            var member_config = loader.loadFromFile(io, allocator, member_cfg) catch continue;
            defer member_config.deinit();

            // Inherit workspace shared tasks (v1.63.0)
            if (root_config_opt) |*root_cfg| {
                loader.inheritWorkspaceSharedTasks(allocator, &member_config, root_cfg) catch {};
            }

            if (member_config.workspace) |member_ws| {
                if (member_ws.member_dependencies.len > 0) {
                    const deps_copy = try allocator.alloc([]const u8, member_ws.member_dependencies.len);
                    for (member_ws.member_dependencies, 0..) |dep, i| {
                        deps_copy[i] = try allocator.dupe(u8, dep);
                    }
                    const key = try allocator.dupe(u8, member_path);
                    try dep_map.put(key, deps_copy);
                }
            }
        }

        // Expand affected projects to include dependents
        try affected_mod.expandWithDependents(allocator, &affected_result_opt.?, dep_map);

        // Filter members to only affected ones
        for (members) |m| {
            if (affected_result_opt.?.contains(m)) {
                try filtered.append(allocator, m);
            }
        }

        if (filtered.items.len == 0) {
            if (settings.as_json) {
                try members_run.printOutcomes(task_name, &.{}, 0, true, w);
            } else {
                try color.printDim(w, settings.use_color, "No affected members found (base: {s})\n", .{base_ref});
            }
            return 0;
        }

        filtered_members = filtered.items;

        if (!settings.as_json) {
            try color.printBold(w, settings.use_color, "Affected members ({d} of {d}, base: {s}):\n", .{ filtered_members.len, members.len, base_ref });
            for (filtered_members) |m| {
                try color.printDim(w, settings.use_color, "  {s}\n", .{m});
            }
            try w.writeAll("\n");
        }
    } else {
        filtered_members = members;
    }

    return members_run.run(io, allocator, .{
        .task = task_name,
        .members = filtered_members,
        .workspace = if (root_config_opt) |*config| config else null,
        .settings = settings.*,
    }, w, ew);
}

test "workspace: Workspace struct deinit is safe" {
    const allocator = std.testing.allocator;
    // Build a Workspace manually and deinit it
    const members = try allocator.alloc([]const u8, 2);
    members[0] = try allocator.dupe(u8, "packages/*");
    members[1] = try allocator.dupe(u8, "apps/*");
    const ignore = try allocator.alloc([]const u8, 1);
    ignore[0] = try allocator.dupe(u8, "**/node_modules");
    var ws = loader.Workspace{
        .members = members,
        .ignore = ignore,
        .member_dependencies = &.{},
        .shared_tasks = std.StringHashMap(loader.Task).init(allocator),
    };

    // Verify fields are set correctly before deinit
    try std.testing.expectEqual(@as(usize, 2), ws.members.len);
    try std.testing.expectEqualStrings("packages/*", ws.members[0]);
    try std.testing.expectEqualStrings("apps/*", ws.members[1]);
    try std.testing.expectEqual(@as(usize, 1), ws.ignore.len);
    try std.testing.expectEqualStrings("**/node_modules", ws.ignore[0]);

    ws.deinit(allocator);
}

test "resolveWorkspaceMembers: glob pattern finds dirs with config" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Get absolute path to the tmp directory
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // Create packages/foo/, packages/bar/, packages/baz/
    try tmp.dir.createDirPath(io, "packages/foo");
    try tmp.dir.createDirPath(io, "packages/bar");
    try tmp.dir.createDirPath(io, "packages/baz");

    // Write zr.toml in foo and bar but NOT baz
    try tmp.dir.writeFile(io, .{ .sub_path = "packages/foo/zr.toml", .data = "[tasks.build]\ncmd = \"echo foo\"\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "packages/bar/zr.toml", .data = "[tasks.build]\ncmd = \"echo bar\"\n" });

    // Build the glob pattern as absolute path
    const pattern = try std.fmt.allocPrint(allocator, "{s}/packages/*", .{tmp_path});
    defer allocator.free(pattern);

    var patterns = [_][]const u8{pattern};
    const ws = loader.Workspace{
        .members = patterns[0..],
        .ignore = &.{},
        .member_dependencies = &.{},
        .shared_tasks = std.StringHashMap(loader.Task).init(allocator),
    };

    const result = try resolveWorkspaceMembers(io, allocator, ws, "zr.toml");
    defer {
        for (result) |m| allocator.free(m);
        allocator.free(result);
    }

    // foo and bar should be included; baz excluded
    try std.testing.expectEqual(@as(usize, 2), result.len);

    // Results are sorted, so bar comes before foo
    const bar_path = try std.fmt.allocPrint(allocator, "{s}/packages/bar", .{tmp_path});
    defer allocator.free(bar_path);
    const foo_path = try std.fmt.allocPrint(allocator, "{s}/packages/foo", .{tmp_path});
    defer allocator.free(foo_path);

    try std.testing.expectEqualStrings(bar_path, result[0]);
    try std.testing.expectEqualStrings(foo_path, result[1]);
}

test "resolveWorkspaceMembers: literal path with config" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // Create myapp/ with a zr.toml
    try tmp.dir.createDirPath(io, "myapp");
    try tmp.dir.writeFile(io, .{ .sub_path = "myapp/zr.toml", .data = "[tasks.start]\ncmd = \"echo myapp\"\n" });

    const pattern = try std.fmt.allocPrint(allocator, "{s}/myapp", .{tmp_path});
    defer allocator.free(pattern);

    var patterns = [_][]const u8{pattern};
    const ws = loader.Workspace{
        .members = patterns[0..],
        .ignore = &.{},
        .member_dependencies = &.{},
        .shared_tasks = std.StringHashMap(loader.Task).init(allocator),
    };

    const result = try resolveWorkspaceMembers(io, allocator, ws, "zr.toml");
    defer {
        for (result) |m| allocator.free(m);
        allocator.free(result);
    }

    try std.testing.expectEqual(@as(usize, 1), result.len);
    try std.testing.expectEqualStrings(pattern, result[0]);
}

test "resolveWorkspaceMembers: literal path without config returns empty" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // Create myapp/ but do NOT write a zr.toml inside
    try tmp.dir.createDirPath(io, "myapp");

    const pattern = try std.fmt.allocPrint(allocator, "{s}/myapp", .{tmp_path});
    defer allocator.free(pattern);

    var patterns = [_][]const u8{pattern};
    const ws = loader.Workspace{
        .members = patterns[0..],
        .ignore = &.{},
        .member_dependencies = &.{},
        .shared_tasks = std.StringHashMap(loader.Task).init(allocator),
    };

    const result = try resolveWorkspaceMembers(io, allocator, ws, "zr.toml");
    defer {
        for (result) |m| allocator.free(m);
        allocator.free(result);
    }

    try std.testing.expectEqual(@as(usize, 0), result.len);
}

test "resolveWorkspaceMembers: empty members list" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const ws = loader.Workspace{
        .members = &.{},
        .ignore = &.{},
        .member_dependencies = &.{},
        .shared_tasks = std.StringHashMap(loader.Task).init(allocator),
    };

    const result = try resolveWorkspaceMembers(io, allocator, ws, "zr.toml");
    defer {
        for (result) |m| allocator.free(m);
        allocator.free(result);
    }

    try std.testing.expectEqual(@as(usize, 0), result.len);
}

test "cmdWorkspaceList: no workspace section returns error" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // Write a zr.toml with tasks but no [workspace] section
    try tmp.dir.writeFile(
        io,
        .{ .sub_path = "zr.toml", .data = "[tasks.build]\ncmd = \"make\"\n" },
    );

    const config_path = try std.fmt.allocPrint(allocator, "{s}/zr.toml", .{tmp_path});
    defer allocator.free(config_path);

    var out_buf: [4096]u8 = undefined;
    const stdout = std.Io.File.stdout();
    var out_w = stdout.writer(io, &out_buf);
    var err_buf: [4096]u8 = undefined;
    const stderr_f = std.Io.File.stderr();
    var err_w = stderr_f.writer(io, &err_buf);

    const code = try cmdWorkspaceList(io, allocator, config_path, false, &out_w.interface, &err_w.interface, false);
    try std.testing.expectEqual(@as(u8, 1), code);
}

fn cmdWorkspaceSync(
    io: std.Io,
    allocator: std.mem.Allocator,
    repo_config_path: ?[]const u8,
    w: *std.Io.Writer,
    ew: *std.Io.Writer,
    use_color: bool,
) !u8 {
    const config_path = try project.enter(io, allocator, repo_config_path, "zr-repos.toml");
    defer allocator.free(config_path);

    // Check if file exists
    std.Io.Dir.cwd().access(io, config_path, .{}) catch {
        try color.printError(ew, use_color, "workspace sync: {s} not found\n\n  Hint: Create a zr-repos.toml file with a section [repos.NAME] for each\n", .{config_path});
        return 1;
    };

    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const home = try environ.home(arena.allocator()) orelse {
        try color.printError(ew, use_color, "workspace sync: " ++ environ.no_home ++ "\n", .{});
        return 1;
    };
    try color.printBold(w, use_color, "Building synthetic workspace from {s}...\n", .{config_path});

    // Build synthetic workspace (this also syncs all repos)
    var workspace = synthetic.buildSyntheticWorkspace(io, allocator, config_path) catch |err| {
        try color.printError(ew, use_color, "workspace sync: failed to build synthetic workspace: {s}\n", .{@errorName(err)});
        return 1;
    };
    defer workspace.deinit(allocator);

    // Save to cache
    synthetic.saveSyntheticWorkspace(io, allocator, home, &workspace) catch |err| {
        try color.printError(ew, use_color, "workspace sync: failed to save workspace metadata: {s}\n", .{@errorName(err)});
        return 1;
    };

    try color.printSuccess(w, use_color, "\nSynthetic workspace '{s}' created successfully\n", .{workspace.name});
    try w.print("  Root: {s}\n", .{workspace.root_path});
    try w.print("  Members: {d}\n", .{workspace.members.len});

    try color.printDim(w, use_color, "\nYou can now use 'zr graph', 'zr affected', etc. across all repos.\n", .{});

    return 0;
}

test "cmdWorkspaceList: missing config returns error" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var out_buf: [4096]u8 = undefined;
    const stdout = std.Io.File.stdout();
    var out_w = stdout.writer(io, &out_buf);
    var err_buf: [4096]u8 = undefined;
    const stderr_f = std.Io.File.stderr();
    var err_w = stderr_f.writer(io, &err_buf);

    const code = try cmdWorkspaceList(io, allocator, "/nonexistent/path/to/zr.toml", false, &out_w.interface, &err_w.interface, false);
    try std.testing.expectEqual(@as(u8, 1), code);
}
