const std = @import("std");
const stdx = @import("../stdx.zig");
const fs_util = @import("../util/fs_util.zig");
const sailor = @import("sailor");
const color = @import("../output/color.zig");
const common = @import("common.zig");
const loader = @import("../config/loader.zig");
const scheduler = @import("../exec/scheduler.zig");
const glob = @import("../util/glob.zig");
const affected_mod = @import("../util/affected.zig");
const synthetic = @import("../multirepo/synthetic.zig");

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

pub fn cmdWorkspaceList(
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

pub fn cmdWorkspaceRun(
    io: std.Io,
    allocator: std.mem.Allocator,
    task_name: []const u8,
    profile_name: ?[]const u8,
    dry_run: bool,
    max_jobs: u32,
    config_path: []const u8,
    json_output: bool,
    affected_base: ?[]const u8,
    w: *std.Io.Writer,
    ew: *std.Io.Writer,
    use_color: bool,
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
            config_path,
            profile_name,
            ew,
            use_color,
        )) orelse return 1;
        const ws = root_config_opt.?.workspace orelse {
            try color.printError(
                ew,
                use_color,
                "workspace: no [workspace] section in {s}\n\n  Hint: Add [workspace] members = [\"packages/*\"] to your zr.toml\n",
                .{config_path},
            );
            return 1;
        };
        resolved = try resolveWorkspaceMembers(io, allocator, ws, common.CONFIG_FILE);
        break :members resolved;
    };

    if (members.len == 0) {
        try color.printError(
            ew,
            use_color,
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
                use_color,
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
            if (json_output) {
                try printOutcomes(task_name, &.{}, 0, true, w);
            } else {
                try color.printDim(w, use_color, "No affected members found (base: {s})\n", .{base_ref});
            }
            return 0;
        }

        filtered_members = filtered.items;

        if (!json_output) {
            try color.printBold(w, use_color, "Affected members ({d} of {d}, base: {s}):\n", .{ filtered_members.len, members.len, base_ref });
            for (filtered_members) |m| {
                try color.printDim(w, use_color, "  {s}\n", .{m});
            }
            try w.writeAll("\n");
        }
    } else {
        filtered_members = members;
    }

    return runInMembers(io, allocator, .{
        .task = task_name,
        .members = filtered_members,
        .workspace = if (root_config_opt) |*config| config else null,
        .max_jobs = max_jobs,
        .is_dry = dry_run,
        .as_json = json_output,
        .use_color = use_color,
    }, w, ew);
}

/// A task to run in several members.
pub const MembersRun = struct {
    task: []const u8,
    /// The folders of the members.
    members: []const []const u8,
    /// The settings above them, for the tasks that they share.
    workspace: ?*const loader.Config,
    max_jobs: u32,
    is_dry: bool,
    as_json: bool,
    use_color: bool,
};

const Outcome = struct { path: []const u8, success: bool };

/// Runs a task in one member after the other. Those that do not have it are left out.
pub fn runInMembers(
    io: std.Io,
    gpa: std.mem.Allocator,
    options: MembersRun,
    w: *std.Io.Writer,
    ew: *std.Io.Writer,
) !u8 {
    var outcomes: std.ArrayList(Outcome) = .empty;
    defer outcomes.deinit(gpa);
    var skipped: usize = 0;
    var success = true;
    for (options.members) |folder| {
        const outcome = runInMember(io, gpa, options, folder, w, ew) catch |err| switch (err) {
            error.OutOfMemory, error.WriteFailed => |e| return e,
            else => {
                const failed = "workspace: {s}: failed: {s}\n";
                try color.printError(ew, options.use_color, failed, .{ folder, @errorName(err) });
                success = false;
                continue;
            },
        };
        const has_passed = outcome orelse {
            skipped += 1;
            continue;
        };
        try outcomes.append(gpa, .{ .path = folder, .success = has_passed });
        success = success and has_passed;
    }
    // Something has to run, or the name of the task is wrong.
    if (outcomes.items.len == 0 and !options.is_dry) success = false;

    // A plan is always text.
    if (options.as_json and !options.is_dry) {
        try printOutcomes(options.task, outcomes.items, skipped, success, w);
    } else if (outcomes.items.len == 0 and !options.is_dry) {
        const nobody = "workspace: no members define task '{s}'\n";
        try color.printError(ew, options.use_color, nobody, .{options.task});
    } else {
        try w.writeByte('\n');
        const left_out = "  ({d} member(s) skipped — task '{s}' not defined)\n";
        if (skipped > 0) {
            try color.printDim(w, options.use_color, left_out, .{ skipped, options.task });
        }
        const all = "All {d} member(s) succeeded\n";
        if (success) {
            try color.printSuccess(w, options.use_color, all, .{outcomes.items.len});
        } else {
            try color.printError(ew, options.use_color, "workspace: one or more members failed\n", .{});
        }
    }
    return if (success) 0 else 1;
}

/// Whether the task has passed in the member in `folder`. Null if the member does not have it.
fn runInMember(
    io: std.Io,
    gpa: std.mem.Allocator,
    options: MembersRun,
    folder: []const u8,
    w: *std.Io.Writer,
    ew: *std.Io.Writer,
) !?bool {
    const path = try std.fs.path.join(gpa, &.{ folder, common.CONFIG_FILE });
    defer gpa.free(path);
    var config = try loader.loadFromFile(io, gpa, path);
    defer config.deinit();
    if (options.workspace) |above| try loader.inheritWorkspaceSharedTasks(gpa, &config, above);
    if (!config.tasks.contains(options.task)) return null;

    if (options.is_dry) {
        try color.printBold(w, options.use_color, "\n── {s} (dry-run) ──\n", .{folder});
        var plan = try scheduler.planDryRun(io, gpa, &config, &.{options.task}, false);
        defer plan.deinit();
        for (plan.levels, 0..) |level, number| {
            try w.print("  Level {d}: ", .{number});
            for (level.tasks, 0..) |task, index| {
                if (index > 0) try w.writeAll(", ");
                try w.writeAll(task);
            }
            try w.writeByte('\n');
        }
        return true;
    }

    if (!options.as_json) try color.printBold(w, options.use_color, "\n── {s} ──\n", .{folder});
    try common.showSoFar(w, ew);
    var result = try scheduler.run(io, gpa, &config, &.{options.task}, .{
        .max_jobs = options.max_jobs,
        .inherit_stdio = true,
        .project_root = folder,
    });
    defer result.deinit(gpa);
    if (options.as_json) return result.total_success;
    if (result.total_success) {
        if (options.use_color) try w.writeAll(color.Code.bright_green);
        try w.print("  ✓ {s}\n", .{folder});
        if (options.use_color) try w.writeAll(color.Code.reset);
    } else {
        if (options.use_color) try ew.writeAll(color.Code.bright_red);
        try ew.print("  ✗ {s}: task failed\n", .{folder});
        if (options.use_color) try ew.writeAll(color.Code.reset);
    }
    return result.total_success;
}

fn printOutcomes(
    task: []const u8,
    members: []const Outcome,
    skipped: usize,
    success: bool,
    w: *std.Io.Writer,
) error{WriteFailed}!void {
    const result = .{
        .task = task,
        .members = members,
        .ran = members.len,
        .skipped = skipped,
        .success = success,
    };
    try w.print("{f}\n", .{std.json.fmt(result, .{})});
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

pub fn cmdWorkspaceSync(
    io: std.Io,
    allocator: std.mem.Allocator,
    repo_config_path: ?[]const u8,
    w: *std.Io.Writer,
    ew: *std.Io.Writer,
    use_color: bool,
) !u8 {
    // Default to zr-repos.toml in current directory
    const config_path = repo_config_path orelse "zr-repos.toml";

    // Check if file exists
    std.Io.Dir.cwd().access(io, config_path, .{}) catch {
        try color.printError(ew, use_color, "workspace sync: {s} not found\n\n  Hint: Create a zr-repos.toml file with [workspace] and [[repos.X]] sections\n", .{config_path});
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
    synthetic.saveSyntheticWorkspace(io, allocator, &workspace) catch |err| {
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
