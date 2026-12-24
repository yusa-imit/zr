const std = @import("std");
const fs_util = @import("../util/fs_util.zig");
const sailor = @import("sailor");
const color = @import("../output/color.zig");
const common = @import("common.zig");
const loader = @import("../config/loader.zig");
const scheduler = @import("../exec/scheduler.zig");
const glob = @import("../util/glob.zig");
const affected_mod = @import("../util/affected.zig");
const synthetic = @import("../multirepo/synthetic.zig");

/// Resolve workspace member directories from glob patterns.
/// Supports wildcards in patterns (e.g., "packages/*", "tools/*/src", "apps/*/backend").
/// Returns a caller-owned slice of owned paths (absolute or relative to cwd).
pub fn resolveWorkspaceMembers(
    io: std.Io,
    allocator: std.mem.Allocator,
    ws: loader.Workspace,
    config_filename: []const u8,
) ![][]const u8 {
    var members = std.ArrayList([]const u8).empty;
    errdefer {
        for (members.items) |m| allocator.free(m);
        members.deinit(allocator);
    }

    for (ws.members) |pattern| {
        // Check if pattern contains wildcards
        const has_wildcards = std.mem.indexOfAny(u8, pattern, "*?") != null;

        if (has_wildcards) {
            // Determine base directory and relative pattern
            // If pattern is absolute, extract the base dir
            var base_dir: std.Io.Dir = blk: {
                if (std.fs.path.isAbsolute(pattern)) {
                    // Absolute path - find the first component with wildcard
                    var i: usize = 0;
                    while (i < pattern.len) : (i += 1) {
                        if (pattern[i] == '*' or pattern[i] == '?') break;
                    }
                    // Find last '/' before the wildcard
                    const last_slash = std.mem.lastIndexOfScalar(u8, pattern[0..i], std.fs.path.sep);
                    if (last_slash) |idx| {
                        const base_path = pattern[0..idx];
                        break :blk std.Io.Dir.openDirAbsolute(
                            io,
                            base_path,
                            .{ .iterate = true },
                        ) catch {
                            continue;
                        };
                    }
                }
                break :blk std.Io.Dir.cwd();
            };
            const is_absolute = std.fs.path.isAbsolute(pattern);
            defer if (is_absolute) base_dir.close(io);

            // Extract relative pattern
            const relative_pattern: []const u8 = blk: {
                if (std.fs.path.isAbsolute(pattern)) {
                    var i: usize = 0;
                    while (i < pattern.len) : (i += 1) {
                        if (pattern[i] == '*' or pattern[i] == '?') break;
                    }
                    const last_slash = std.mem.lastIndexOfScalar(u8, pattern[0..i], std.fs.path.sep);
                    if (last_slash) |idx| {
                        break :blk pattern[idx + 1 ..];
                    }
                }
                break :blk pattern;
            };

            // Use glob.findDirs to resolve directories matching the pattern
            const matching_dirs = glob.findDirs(
                io,
                allocator,
                base_dir,
                relative_pattern,
            ) catch continue;
            defer {
                for (matching_dirs) |d| allocator.free(d);
                allocator.free(matching_dirs);
            }

            for (matching_dirs) |dir_path| {
                // Reconstruct full path
                const full_path: []const u8 = blk: {
                    if (std.fs.path.isAbsolute(pattern)) {
                        // Find the base part of the absolute pattern
                        var i: usize = 0;
                        while (i < pattern.len) : (i += 1) {
                            if (pattern[i] == '*' or pattern[i] == '?') break;
                        }
                        const last_slash = std.mem.lastIndexOfScalar(u8, pattern[0..i], std.fs.path.sep);
                        if (last_slash) |idx| {
                            const base_path = pattern[0..idx];
                            break :blk try std.fs.path.join(allocator, &[_][]const u8{ base_path, dir_path });
                        }
                    }
                    break :blk try allocator.dupe(u8, dir_path);
                };
                defer allocator.free(full_path);

                // Only include if it has a config file
                const cfg_path = try std.fs.path.join(allocator, &[_][]const u8{ full_path, config_filename });
                defer allocator.free(cfg_path);
                const has_config: bool = blk: {
                    std.Io.Dir.cwd().access(io, cfg_path, .{}) catch break :blk false;
                    break :blk true;
                };
                if (!has_config) continue;

                const member_path = try allocator.dupe(u8, full_path);
                try members.append(allocator, member_path);
            }
        } else {
            // Treat as a literal directory path
            const cfg_path = try std.fs.path.join(allocator, &[_][]const u8{ pattern, config_filename });
            defer allocator.free(cfg_path);
            const has_config: bool = blk: {
                std.Io.Dir.cwd().access(io, cfg_path, .{}) catch break :blk false;
                break :blk true;
            };
            if (!has_config) continue;
            const member_path = try allocator.dupe(u8, pattern);
            try members.append(allocator, member_path);
        }
    }

    // Sort for deterministic output
    std.mem.sort([]const u8, members.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);

    return members.toOwnedSlice(allocator);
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
    // Check if synthetic workspace is active
    var synthetic_workspace = try synthetic.loadSyntheticWorkspace(io, allocator);
    const members_from_synthetic = if (synthetic_workspace) |*sw| blk: {
        // Use synthetic workspace members
        const members_copy = try allocator.alloc([]const u8, sw.members.len);
        for (sw.members, 0..) |m, i| {
            members_copy[i] = try allocator.dupe(u8, m);
        }
        break :blk members_copy;
    } else null;
    defer if (synthetic_workspace) |*sw| {
        sw.deinit(allocator);
    };
    defer if (members_from_synthetic) |mfs| {
        for (mfs) |m| allocator.free(m);
        allocator.free(mfs);
    };

    // Fall back to regular workspace if no synthetic workspace
    var root_config_opt: ?loader.Config = null;
    defer if (root_config_opt) |*cfg| cfg.deinit();

    const members = if (members_from_synthetic) |mfs| blk: {
        break :blk mfs;
    } else blk: {
        const root_config = (try common.loadConfig(
            io,
            allocator,
            config_path,
            profile_name,
            ew,
            use_color,
        )) orelse return 1;
        root_config_opt = root_config;

        const ws = root_config.workspace orelse {
            try color.printError(
                ew,
                use_color,
                "workspace: no [workspace] section in {s}\n\n  Hint: Add [workspace] members = [\"packages/*\"] to your zr.toml\n",
                .{config_path},
            );
            return 1;
        };

        const resolved_members = try resolveWorkspaceMembers(io, allocator, ws, common.CONFIG_FILE);
        break :blk resolved_members;
    };
    // Note: members will be freed by the defers above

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
        var filtered = std.ArrayList([]const u8).empty;
        defer filtered.deinit(allocator);

        for (members) |m| {
            if (affected_result_opt.?.contains(m)) {
                try filtered.append(allocator, m);
            }
        }

        if (filtered.items.len == 0) {
            if (!json_output) {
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

    var overall_success: bool = true;
    var ran_count: usize = 0;
    var skip_count: usize = 0;
    // json_emitted tracks how many members have been emitted to the JSON array
    // (separate from ran_count which also counts dry-run members)
    var json_emitted: usize = 0;

    // For dry-run mode, always use text output regardless of json_output flag
    // (dry-run produces plan text that can't be nested inside JSON)
    const effective_json = json_output and !dry_run;

    if (effective_json) {
        const JsonObj = sailor.fmt.JsonObject(*std.Io.Writer);
        var root_obj = try JsonObj.init(w);
        try root_obj.addString("task", task_name);
        try root_obj.writer.writeAll(",\"members\":[");
    }

    for (filtered_members) |member_path| {
        // Build path to member config
        const member_cfg = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ member_path, common.CONFIG_FILE });
        defer allocator.free(member_cfg);

        var member_config = loader.loadFromFile(io, allocator, member_cfg) catch |err| {
            if (err == error.FileNotFound) continue;
            try color.printError(
                ew,
                use_color,
                "workspace: failed to load {s}: {s}\n",
                .{ member_cfg, @errorName(err) },
            );
            overall_success = false;
            continue;
        };
        defer member_config.deinit();

        // Inherit workspace shared tasks (v1.63.0)
        if (root_config_opt) |*root_cfg| {
            loader.inheritWorkspaceSharedTasks(allocator, &member_config, root_cfg) catch {};
        }

        // Skip members that don't define this task
        if (member_config.tasks.get(task_name) == null) {
            skip_count += 1;
            continue;
        }

        ran_count += 1;

        if (dry_run) {
            try color.printBold(w, use_color, "\n── {s} (dry-run) ──\n", .{member_path});
            var plan = try scheduler.planDryRun(
                io,
                allocator,
                &member_config,
                &[_][]const u8{task_name},
                false,
            );
            defer plan.deinit();
            for (plan.levels, 0..) |level, li| {
                try w.print("  Level {d}: ", .{li});
                for (level.tasks, 0..) |t, ti| {
                    if (ti > 0) try w.writeAll(", ");
                    try w.writeAll(t);
                }
                try w.writeAll("\n");
            }
            continue;
        }

        if (effective_json) {
            if (json_emitted > 0) try w.writeAll(",");
        } else {
            try color.printBold(w, use_color, "\n── {s} ──\n", .{member_path});
        }

        const sched_cfg = scheduler.SchedulerConfig{
            .max_jobs = max_jobs,
            .inherit_stdio = true,
            .dry_run = false,
        };
        const task_names = [_][]const u8{task_name};
        var result = scheduler.run(
            io,
            allocator,
            &member_config,
            &task_names,
            sched_cfg,
        ) catch |err| {
            try color.printError(
                ew,
                use_color,
                "workspace: {s}: failed: {s}\n",
                .{ member_path, @errorName(err) },
            );
            overall_success = false;
            if (effective_json) {
                const JsonObj2 = sailor.fmt.JsonObject(*std.Io.Writer);
                var obj = try JsonObj2.init(w);
                try obj.addString("path", member_path);
                try obj.addBool("success", false);
                try obj.end();
                json_emitted += 1;
            }
            continue;
        };
        defer result.deinit(allocator);

        if (!result.total_success) overall_success = false;

        if (effective_json) {
            const JsonObj2 = sailor.fmt.JsonObject(*std.Io.Writer);
            var obj = try JsonObj2.init(w);
            try obj.addString("path", member_path);
            try obj.addBool("success", result.total_success);
            try obj.end();
            json_emitted += 1;
        } else {
            if (result.total_success) {
                if (use_color) try w.writeAll(color.Code.bright_green);
                try w.print("  ✓ {s}\n", .{member_path});
                if (use_color) try w.writeAll(color.Code.reset);
            } else {
                if (use_color) try ew.writeAll(color.Code.bright_red);
                try ew.print("  ✗ {s}: task failed\n", .{member_path});
                if (use_color) try ew.writeAll(color.Code.reset);
            }
        }
    }

    // Check if no member ran the task (consistent behavior for both text and JSON)
    if (ran_count == 0 and !dry_run) {
        if (effective_json) {
            try w.print("],\"ran\":0,\"skipped\":{d},\"success\":false}}\n", .{skip_count});
        } else {
            try color.printError(
                ew,
                use_color,
                "workspace: no members define task '{s}'\n",
                .{task_name},
            );
        }
        return 1;
    }

    if (effective_json) {
        try w.print("],\"ran\":{d},\"skipped\":{d},\"success\":{s}}}\n",
            .{ ran_count, skip_count, if (overall_success) "true" else "false" });
    } else {
        try w.print("\n", .{});
        if (skip_count > 0) {
            try color.printDim(w, use_color, "  ({d} member(s) skipped — task '{s}' not defined)\n",
                .{ skip_count, task_name });
        }
        if (overall_success) {
            try color.printSuccess(w, use_color, "All {d} member(s) succeeded\n", .{ran_count});
        } else {
            try color.printError(ew, use_color,
                "workspace: one or more members failed\n", .{});
            return 1;
        }
    }

    return if (overall_success) 0 else 1;
}

/// Run a task on a filtered list of workspace members
/// Used by `zr affected` command with pre-computed affected projects
pub fn cmdWorkspaceRunFiltered(
    io: std.Io,
    allocator: std.mem.Allocator,
    task_name: []const u8,
    filtered_members: []const []const u8,
    profile_name: ?[]const u8,
    dry_run: bool,
    max_jobs: u32,
    config_path: []const u8,
    json_output: bool,
    w: *std.Io.Writer,
    ew: *std.Io.Writer,
    use_color: bool,
) !u8 {
    _ = profile_name;

    // Load workspace root config for shared task inheritance (v1.63.0)
    var root_config_opt = try common.loadConfig(io, allocator, config_path, null, ew, use_color);
    defer if (root_config_opt) |*cfg| cfg.deinit();

    var overall_success: bool = true;
    var ran_count: usize = 0;
    var skip_count: usize = 0;
    var json_emitted: usize = 0;

    const effective_json = json_output and !dry_run;

    if (effective_json) {
        const JsonObj = sailor.fmt.JsonObject(*std.Io.Writer);
        var root_obj = try JsonObj.init(w);
        try root_obj.addString("task", task_name);
        try root_obj.writer.writeAll(",\"members\":[");
    }

    for (filtered_members) |member_path| {
        const member_cfg = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ member_path, common.CONFIG_FILE });
        defer allocator.free(member_cfg);

        var member_config = loader.loadFromFile(io, allocator, member_cfg) catch |err| {
            if (err == error.FileNotFound) continue;
            try color.printError(ew, use_color,
                "workspace: failed to load {s}: {s}\n", .{ member_cfg, @errorName(err) });
            overall_success = false;
            continue;
        };
        defer member_config.deinit();

        // Inherit workspace shared tasks (v1.63.0)
        if (root_config_opt) |*root_cfg| {
            loader.inheritWorkspaceSharedTasks(allocator, &member_config, root_cfg) catch {};
        }

        if (member_config.tasks.get(task_name) == null) {
            skip_count += 1;
            continue;
        }

        ran_count += 1;

        if (dry_run) {
            try color.printBold(w, use_color, "\n── {s} (dry-run) ──\n", .{member_path});
            var plan = try scheduler.planDryRun(io, allocator, &member_config, &[_][]const u8{task_name}, false);
            defer plan.deinit();
            for (plan.levels, 0..) |level, li| {
                try w.print("  Level {d}: ", .{li});
                for (level.tasks, 0..) |t, ti| {
                    if (ti > 0) try w.writeAll(", ");
                    try w.writeAll(t);
                }
                try w.writeAll("\n");
            }
            continue;
        }

        if (effective_json) {
            if (json_emitted > 0) try w.writeAll(",");
        } else {
            try color.printBold(w, use_color, "\n── {s} ──\n", .{member_path});
        }

        const sched_cfg = scheduler.SchedulerConfig{
            .max_jobs = max_jobs,
            .inherit_stdio = true,
            .dry_run = false,
        };
        const task_names = [_][]const u8{task_name};
        var result = scheduler.run(
            io,
            allocator,
            &member_config,
            &task_names,
            sched_cfg,
        ) catch |err| {
            try color.printError(ew, use_color, "workspace: {s}: failed: {s}\n", .{ member_path, @errorName(err) });
            overall_success = false;
            if (effective_json) {
                const JsonObj2 = sailor.fmt.JsonObject(*std.Io.Writer);
                var obj = try JsonObj2.init(w);
                try obj.addString("path", member_path);
                try obj.addBool("success", false);
                try obj.end();
                json_emitted += 1;
            }
            continue;
        };
        defer result.deinit(allocator);

        if (!result.total_success) overall_success = false;

        if (effective_json) {
            const JsonObj2 = sailor.fmt.JsonObject(*std.Io.Writer);
            var obj = try JsonObj2.init(w);
            try obj.addString("path", member_path);
            try obj.addBool("success", result.total_success);
            try obj.end();
            json_emitted += 1;
        } else {
            if (result.total_success) {
                if (use_color) try w.writeAll(color.Code.bright_green);
                try w.print("  ✓ {s}\n", .{member_path});
                if (use_color) try w.writeAll(color.Code.reset);
            } else {
                if (use_color) try ew.writeAll(color.Code.bright_red);
                try ew.print("  ✗ {s}: task failed\n", .{member_path});
                if (use_color) try ew.writeAll(color.Code.reset);
            }
        }
    }

    if (ran_count == 0 and !dry_run) {
        if (effective_json) {
            try w.print("],\"ran\":0,\"skipped\":{d},\"success\":false}}\n", .{skip_count});
        } else {
            try color.printError(ew, use_color,
                "workspace: no members define task '{s}'\n", .{task_name});
        }
        return 1;
    }

    if (effective_json) {
        try w.print("],\"ran\":{d},\"skipped\":{d},\"success\":{s}}}\n",
            .{ ran_count, skip_count, if (overall_success) "true" else "false" });
    } else {
        try w.print("\n", .{});
        if (skip_count > 0) {
            try color.printDim(w, use_color, "  ({d} member(s) skipped — task '{s}' not defined)\n",
                .{ skip_count, task_name });
        }
        if (overall_success) {
            try color.printSuccess(w, use_color, "All {d} member(s) succeeded\n", .{ran_count});
        } else {
            try color.printError(ew, use_color,
                "workspace: one or more members failed\n", .{});
            return 1;
        }
    }

    return if (overall_success) 0 else 1;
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
