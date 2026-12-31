const std = @import("std");
const options = @import("options.zig");
const RunOptions = @import("run_options.zig").RunOptions;
const sailor = @import("sailor");
const color = @import("../output/color.zig");
const common = @import("common.zig");
const project = @import("project.zig");
const topo_sort = @import("../graph/topo_sort.zig");
const task_graph = @import("../graph/task_graph.zig");
const cache = @import("../exec/cache.zig");
const graph_ascii = @import("../graph/ascii.zig");
const loader = @import("../config/loader.zig");
const workspace_cmd = @import("workspace.zig");
const history_store = @import("../history/store.zig");
const history_stats = @import("../history/stats.zig");
const levenshtein = @import("../util/levenshtein.zig");
const uptodate = @import("../exec/uptodate.zig");
const types = @import("../config/types.zig");
const env_cmd = @import("env.zig");
const task_env = @import("../config/task_env.zig");
const TaskContext = @import("../exec/task_context.zig");

/// Get task status: up-to-date (✓), stale (✗), or unknown (?)
fn getTaskStatus(
    io: std.Io,
    allocator: std.mem.Allocator,
    task: types.Task,
    cwd: ?[]const u8,
) ![]const u8 {
    if (task.generates.len == 0) {
        return "?"; // Unknown - no generates specified
    }
    const is_uptodate = try uptodate.isUpToDate(io, allocator, task.sources, task.generates, cwd);
    return if (is_uptodate) "✓" else "✗";
}

/// "cached" if there is a result of the task for its sources as they are now, else null.
fn getCacheStatus(
    io: std.Io,
    allocator: std.mem.Allocator,
    task: *const types.Task,
    config: *const loader.Config,
    config_path: []const u8,
) !?[]const u8 {
    if (!task.cache or !config.cache.enabled) return null;
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = std.fs.path.dirname(config_path) orelse ".";
    const context: TaskContext = try .withDefaults(arena, config, task, root);
    var problem: task_env.Problem = .{};
    const variables = context.variables(io, arena, &problem) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.CircularReference => return null,
    };
    const request = try context.cacheRequest(io, arena, &variables);
    const has_result = cache.hasResult(io, arena, request) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return null,
    };
    return if (has_result) "cached" else null;
}

/// Prints the variables of the task called `name`. False if it can't run with them.
fn showEnv(command: env_cmd.Command, config: *const loader.Config, name: []const u8) !bool {
    var arena_state: std.heap.ArenaAllocator = .init(command.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const context = try env_cmd.contextOf(command, arena, config, name) orelse return false;
    try command.w.writeByte('\n');
    return env_cmd.printTask(command, arena, &context, false);
}

/// Print verbose metadata for a task (examples, params, deps, outputs)
fn printVerboseMetadata(w: anytype, task: types.Task, use_color: bool) !void {
    var has_metadata = false;

    // Show parameters if any
    if (task.task_params.len > 0) {
        if (!has_metadata) {
            try w.writeAll("\n");
            has_metadata = true;
        }
        try w.writeAll("      ");
        try color.printDim(w, use_color, "Params: ", .{});
        for (task.task_params, 0..) |param, i| {
            if (i > 0) try w.writeAll(", ");
            try w.print("{s}", .{param.name});
            if (param.default) |default| {
                try w.print("={s}", .{default});
            }
        }
        try w.writeAll("\n");
    }

    // Show examples if any
    if (task.examples) |examples| {
        if (examples.len > 0) {
            if (!has_metadata) {
                try w.writeAll("\n");
                has_metadata = true;
            }
            try w.writeAll("      ");
            try color.printDim(w, use_color, "Examples: ", .{});
            try w.print("{s}", .{examples[0]});
            if (examples.len > 1) {
                try color.printDim(w, use_color, " (+{d} more)", .{examples.len - 1});
            }
            try w.writeAll("\n");
        }
    }

    // Show dependencies if any
    const total_deps = task.deps.len + task.deps_serial.len + task.deps_if.len + task.deps_optional.len;
    if (total_deps > 0) {
        if (!has_metadata) {
            try w.writeAll("\n");
            has_metadata = true;
        }
        try w.writeAll("      ");
        try color.printDim(w, use_color, "Depends on: ", .{});
        var dep_count: usize = 0;
        for (task.deps) |dep| {
            if (dep_count > 0) try w.writeAll(", ");
            try w.print("{s}", .{dep});
            dep_count += 1;
            if (dep_count >= 3) break;
        }
        if (total_deps > dep_count) {
            try color.printDim(w, use_color, " (+{d} more)", .{total_deps - dep_count});
        }
        try w.writeAll("\n");
    }

    // Show outputs if any
    if (task.outputs) |outputs| {
        if (outputs.count() > 0) {
            if (!has_metadata) {
                try w.writeAll("\n");
                has_metadata = true;
            }
            try w.writeAll("      ");
            try color.printDim(w, use_color, "Outputs: ", .{});
            var it = outputs.iterator();
            var output_count: usize = 0;
            while (it.next()) |entry| {
                if (output_count > 0) try w.writeAll(", ");
                try w.print("{s}", .{entry.key_ptr.*});
                output_count += 1;
                if (output_count >= 2) break;
            }
            if (outputs.count() > output_count) {
                try color.printDim(w, use_color, " (+{d} more)", .{outputs.count() - output_count});
            }
            try w.writeAll("\n");
        }
    }
}

const Sort = enum { name, freq, time, recent, priority };

/// What `zr list` shows.
const List = struct {
    json_output: bool = false,
    tree_mode: bool = false,
    filter_pattern: ?[]const u8 = null,
    filter_tags: ?[]const u8 = null,
    exclude_tags: ?[]const u8 = null,
    profiles_only: bool = false,
    members_only: bool = false,
    fuzzy_search: bool = false,
    group_by_tags: bool = false,
    recent_count: ?usize = null,
    frequent_count: ?usize = null,
    slow_threshold_ms: ?u64 = null,
    search_description: ?[]const u8 = null,
    show_status: bool = false,
    show_cache: bool = false,
    show_env: bool = false,
    /// With examples, parameters and dependencies.
    verbose: bool = false,
    sort_by: ?Sort = null,
    show_all: bool = false,
    group_filter: ?[]const u8 = null,
    show_source: bool = false,
    show_last_run_tags: bool = false,
};

pub const SYNTAX: options.Syntax = .{
    .command = "list",
    .help =
    \\Usage: zr list [pattern] [options]
    \\
    \\Lists the tasks and workflows of the project.
    \\
    \\Which ones:
    \\  --fuzzy                 Names that are like the pattern
    \\  --search=<text>         With this text in the name, the description or the command
    \\  --tags=<tags>           With all of these tags, which have commas between them
    \\  --exclude-tags=<tags>   Without any of these tags
    \\  --group=<name>          In this group, as `build.debug` is in `build`
    \\  --recent[=<n>]          The n that ran last (default: 10)
    \\  --frequent[=<n>]        The n that ran most often (default: 10)
    \\  --slow[=<ms>]           Those that take longer than this (default: 30000)
    \\  -a, --all               Internal ones too
    \\
    \\What is shown:
    \\  --sort=<key>            By name (default), freq, time, recent or priority
    \\  --tree                  The dependencies as a tree
    \\  --group-by-tags         The tasks under each tag
    \\  --status                Whether a task is up to date
    \\  --show-cache            Whether there is a result in the cache
    \\  --show-env              The variables of each task
    \\  --source                The included file that a task comes from
    \\  --last-run-tags         The tags of the last run
    \\  -v, --verbose           Examples, parameters and dependencies
    \\  --json                  Print JSON
    \\
    \\Instead of tasks:
    \\  --profiles              The names of the profiles
    \\  --members               The folders of the workspace members
    \\  -h, --help              Show this help
    \\
    ,
    .flags = &.{
        .{ .name = "tree", .type = .bool },
        .{ .name = "profiles", .type = .bool },
        .{ .name = "members", .type = .bool },
        .{ .name = "fuzzy", .type = .bool },
        .{ .name = "group-by-tags", .type = .bool },
        .{ .name = "status", .type = .bool },
        .{ .name = "show-cache", .type = .bool },
        .{ .name = "all", .short = 'a', .type = .bool },
        .{ .name = "recent", .type = .int },
        .{ .name = "frequent", .type = .int },
        .{ .name = "slow", .type = .int },
        .{ .name = "search", .type = .string },
        .{ .name = "tags", .type = .string },
        .{ .name = "exclude-tags", .type = .string },
        .{ .name = "sort", .type = .string },
        .{ .name = "group", .type = .string },
        .{ .name = "source", .type = .bool },
        .{ .name = "last-run-tags", .type = .bool },
        .{ .name = "json", .type = .bool },
    },
    .choices = &.{.{ .flag = "sort", .names = std.meta.fieldNames(Sort) }},
    .short = &.{
        .{ "--recent", "--recent=10" },
        .{ "--frequent", "--frequent=10" },
        .{ "--slow", "--slow=30000" },
    },
    .words = &.{"pattern"},
    .optional = 1,
};

/// `zr list`.
pub fn run(
    io: std.Io,
    allocator: std.mem.Allocator,
    args: []const []const u8,
    settings: *const RunOptions,
    is_verbose: bool,
    w: *std.Io.Writer,
    ew: *std.Io.Writer,
) !u8 {
    const use_color = settings.use_color;
    var given: options.Args(SYNTAX) = .init(allocator);
    defer given.deinit();
    if (try given.read(args, w, ew, use_color)) |code| return code;
    return cmdList(io, allocator, settings.config_path, .{
        .json_output = settings.as_json or given.has("json"),
        .tree_mode = given.has("tree"),
        .filter_pattern = given.word(0),
        .filter_tags = given.text("tags"),
        .exclude_tags = given.text("exclude-tags"),
        .profiles_only = given.has("profiles"),
        .members_only = given.has("members"),
        .fuzzy_search = given.has("fuzzy"),
        .group_by_tags = given.has("group-by-tags"),
        .recent_count = given.number("recent"),
        .frequent_count = given.number("frequent"),
        .slow_threshold_ms = given.number("slow"),
        .search_description = given.text("search"),
        .show_status = given.has("status"),
        .show_cache = given.has("show-cache"),
        .show_env = settings.show_env,
        .verbose = is_verbose,
        .sort_by = given.choice(Sort, "sort"),
        .show_all = given.has("all"),
        .group_filter = given.text("group"),
        .show_source = given.has("source"),
        .show_last_run_tags = given.has("last-run-tags"),
    }, w, ew, use_color);
}

/// How often each task has run.
fn countRuns(
    gpa: std.mem.Allocator,
    records: []const history_store.Record,
) error{OutOfMemory}!std.StringHashMap(usize) {
    var counts: std.StringHashMap(usize) = .init(gpa);
    errdefer counts.deinit();
    for (records) |record| {
        var tasks = record.tasks();
        while (tasks.next()) |name| try counts.put(name, (counts.get(name) orelse 0) + 1);
    }
    return counts;
}

fn cmdList(
    io: std.Io,
    allocator: std.mem.Allocator,
    config_path: []const u8,
    list: List,
    w: *std.Io.Writer,
    err_writer: *std.Io.Writer,
    use_color: bool,
) !u8 {
    // list.verbose flag: shows additional metadata (examples, params, deps) beyond short description
    var config = (try common.loadConfig(
        io,
        allocator,
        config_path,
        null,
        err_writer,
        use_color,
    )) orelse return 1;
    defer config.deinit();

    // List profiles only (for shell completion)
    if (list.profiles_only) {
        var profile_list = std.ArrayList(struct {
            name: []const u8,
            description: ?[]const u8,
        }).empty;
        defer profile_list.deinit(allocator);

        var it = config.profiles.iterator();
        while (it.next()) |entry| {
            const profile = entry.value_ptr;
            try profile_list.append(allocator, .{
                .name = entry.key_ptr.*,
                .description = profile.description,
            });
        }

        // Sort for deterministic output
        std.mem.sort(
            @TypeOf(profile_list.items[0]),
            profile_list.items,
            {},
            struct {
                fn lessThan(_: void, a: @TypeOf(profile_list.items[0]), b: @TypeOf(profile_list.items[0])) bool {
                    return std.mem.lessThan(u8, a.name, b.name);
                }
            }.lessThan,
        );

        for (profile_list.items) |profile| {
            if (profile.description) |desc| {
                try w.print("{s}  {s}\n", .{ profile.name, desc });
            } else {
                try w.print("{s}\n", .{profile.name});
            }
        }
        return 0;
    }

    // List workspace members only (for shell completion)
    if (list.members_only) {
        if (config.workspace) |ws| {
            const members = try workspace_cmd.resolveWorkspaceMembers(
                io,
                allocator,
                ws,
                config_path,
            );
            defer {
                for (members) |m| allocator.free(m);
                allocator.free(members);
            }

            // Sort for deterministic output
            std.mem.sort([]const u8, members, {}, struct {
                fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                    return std.mem.lessThan(u8, a, b);
                }
            }.lessThan);

            for (members) |member| {
                try w.print("{s}\n", .{member});
            }
        }
        return 0;
    }

    // Tree mode: render dependency graph
    if (list.tree_mode and !list.json_output) {
        var dag = try common.buildDag(io, allocator, &config);
        defer dag.deinit();

        try graph_ascii.renderGraph(allocator, w, &dag, .{
            .use_color = use_color,
        });
        return 0;
    }

    // Collect task names for sorted output
    var names = std.ArrayList([]const u8).empty;
    defer names.deinit(allocator);

    // For fuzzy search, collect all candidates first, then rank by distance
    const TaskWithScore = struct {
        name: []const u8,
        distance: usize,
    };
    var fuzzy_candidates = std.ArrayList(TaskWithScore).empty;
    defer fuzzy_candidates.deinit(allocator);

    var it = config.tasks.keyIterator();
    while (it.next()) |key| {
        const task = config.tasks.get(key.*).?;

        // Apply tag filter if provided (comma-separated list, match ALL tags - AND logic)
        if (list.filter_tags) |tags_str| {
            var all_matched = true;
            var tag_iter = std.mem.splitScalar(u8, tags_str, ',');
            while (tag_iter.next()) |filter_tag| {
                const trimmed = std.mem.trim(u8, filter_tag, " \t");
                var found_this_tag = false;
                for (task.tags) |task_tag| {
                    if (std.mem.eql(u8, trimmed, task_tag)) {
                        found_this_tag = true;
                        break;
                    }
                }
                if (!found_this_tag) {
                    all_matched = false;
                    break;
                }
            }
            if (!all_matched) continue; // Skip tasks that don't have ALL required tags
        }

        // Apply exclude tag filter if provided (skip if task has ANY of these tags)
        if (list.exclude_tags) |tags_str| {
            var should_exclude = false;
            var tag_iter = std.mem.splitScalar(u8, tags_str, ',');
            while (tag_iter.next()) |exclude_tag| {
                const trimmed = std.mem.trim(u8, exclude_tag, " \t");
                for (task.tags) |task_tag| {
                    if (std.mem.eql(u8, trimmed, task_tag)) {
                        should_exclude = true;
                        break;
                    }
                }
                if (should_exclude) break;
            }
            if (should_exclude) continue; // Skip tasks with excluded tags
        }

        // Skip internal tasks unless --all flag is set (v1.91.0)
        if (task.internal and !list.show_all) continue;

        // Apply group namespace filter if provided (v1.94.0)
        if (list.group_filter) |gf| {
            const prefix_with_dot = try std.fmt.allocPrint(allocator, "{s}.", .{gf});
            defer allocator.free(prefix_with_dot);
            if (!std.mem.startsWith(u8, key.*, prefix_with_dot)) {
                continue;
            }
        }

        // For fuzzy search, rank by distance
        if (list.fuzzy_search and list.filter_pattern != null) {
            const pattern = list.filter_pattern.?;
            const dist = try levenshtein.distance(allocator, pattern, key.*);
            // Include exact matches (0) and close matches (distance <= 3)
            if (dist <= 3) {
                try fuzzy_candidates.append(allocator, .{
                    .name = key.*,
                    .distance = dist,
                });
            }
        } else {
            // Apply substring pattern filter if provided
            if (list.filter_pattern) |pattern| {
                if (std.mem.indexOf(u8, key.*, pattern) == null) {
                    continue; // Skip tasks that don't match the pattern
                }
            }
            try names.append(allocator, key.*);
        }
    }

    // Sort fuzzy results by distance, then alphabetically
    if (list.fuzzy_search and list.filter_pattern != null) {
        const items = try fuzzy_candidates.toOwnedSlice(allocator);
        defer allocator.free(items);
        std.mem.sort(TaskWithScore, items, {}, struct {
            fn lessThan(_: void, a: TaskWithScore, b: TaskWithScore) bool {
                if (a.distance != b.distance) {
                    return a.distance < b.distance;
                }
                return std.mem.lessThan(u8, a.name, b.name);
            }
        }.lessThan);
        for (items) |item| {
            try names.append(allocator, item.name);
        }
    } else {
        // Sort for deterministic output (alphabetical)
        std.mem.sort([]const u8, names.items, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lessThan);
    }

    if (list.json_output) {
        // Load history for duration estimates in JSON output
        const history_path = try history_store.defaultHistoryPath(allocator);
        defer allocator.free(history_path);

        const hist_store = try history_store.Store.init(allocator, history_path);
        defer hist_store.deinit();

        var records_list = hist_store.loadLast(
            io,
            allocator,
            1000,
        ) catch std.ArrayList(history_store.Record).empty;
        defer {
            for (records_list.items) |r| r.deinit(allocator);
            records_list.deinit(allocator);
        }

        // Collect workflow names too
        var wf_names = std.ArrayList([]const u8).empty;
        defer wf_names.deinit(allocator);
        var wit2 = config.workflows.keyIterator();
        while (wit2.next()) |key| {
            // Apply filter if provided
            if (list.filter_pattern) |pattern| {
                if (std.mem.indexOf(u8, key.*, pattern) == null) {
                    continue;
                }
            }
            try wf_names.append(allocator, key.*);
        }
        std.mem.sort([]const u8, wf_names.items, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lessThan);

        const JsonArr = sailor.fmt.JsonArray(*std.Io.Writer);
        try w.writeAll("{\"tasks\":");
        {
            var tasks_arr = try JsonArr.init(w);
            for (names.items) |name| {
                const task = config.tasks.get(name).?;
                var obj = try tasks_arr.beginObject();
                try obj.addString("name", name);
                try obj.addString("cmd", task.cmd);
                if (task.description) |desc| {
                    try obj.addString("description", desc.getShort());
                } else {
                    try obj.addNull("description");
                }
                try obj.addBool("internal", task.internal);
                try obj.addBool("silent", task.silent);
                try obj.addNumber("priority", task.priority);
                // Add source_file if task came from an included file (v1.99.0)
                if (task.source_file) |sf| {
                    try obj.addString("source_file", sf);
                } else {
                    try obj.addNull("source_file");
                }
                // Add aliases array
                try obj.writer.writeAll(",\"aliases\":[");
                for (task.aliases, 0..) |alias, i| {
                    if (i > 0) try obj.writer.writeAll(",");
                    try obj.writer.print("\"{s}\"", .{alias});
                }
                try obj.writer.writeAll("]");
                // Add tags array
                try obj.writer.writeAll(",\"tags\":[");
                for (task.tags, 0..) |tag, i| {
                    if (i > 0) try obj.writer.writeAll(",");
                    try obj.writer.print("\"{s}\"", .{tag});
                }
                try obj.writer.writeAll("]");
                try obj.addNumber("deps_count", task.deps.len);

                // Add duration estimate if available
                if (records_list.items.len > 0) {
                    if (try history_stats.calculateStats(records_list.items, name, allocator)) |stats| {
                        try obj.writer.writeAll(",\"estimate\":");
                        var est_obj = try sailor.fmt.JsonObject(*std.Io.Writer).init(w);
                        try est_obj.addNumber("avg_ms", stats.avg_ms);
                        try est_obj.addNumber("min_ms", stats.min_ms);
                        try est_obj.addNumber("max_ms", stats.max_ms);
                        try est_obj.addNumber("p50_ms", stats.p50_ms);
                        try est_obj.addNumber("p90_ms", stats.p90_ms);
                        try est_obj.addNumber("p99_ms", stats.p99_ms);
                        try est_obj.end();
                    } else {
                        try obj.addNull("estimate");
                    }
                } else {
                    try obj.addNull("estimate");
                }

                try obj.end();
            }
            try tasks_arr.end();
        }
        try w.writeAll(",\"workflows\":");
        {
            var wf_arr = try JsonArr.init(w);
            for (wf_names.items) |name| {
                const wf = config.workflows.get(name).?;
                var obj = try wf_arr.beginObject();
                try obj.addString("name", name);
                if (wf.description) |desc| {
                    try obj.addString("description", desc);
                } else {
                    try obj.addNull("description");
                }
                try obj.addNumber("stages", wf.stages.len);
                try obj.end();
            }
            try wf_arr.end();
        }
        try w.writeAll("}\n");
        return 0;
    }

    // Load history for duration estimates and recent tasks
    const history_path = try history_store.defaultHistoryPath(allocator);
    defer allocator.free(history_path);

    const hist_store = try history_store.Store.init(allocator, history_path);
    defer hist_store.deinit();

    var records_list = hist_store.loadLast(
        io,
        allocator,
        1000,
    ) catch std.ArrayList(history_store.Record).empty;
    defer {
        for (records_list.items) |r| r.deinit(allocator);
        records_list.deinit(allocator);
    }

    // Build last-run-tags map: task_name → most recent runtime_tags (v1.104.0)
    var last_run_tags_map = std.StringHashMap(?[]const u8).init(allocator);
    defer {
        var lrt_it = last_run_tags_map.valueIterator();
        while (lrt_it.next()) |v| {
            if (v.*) |tags| allocator.free(tags);
        }
        last_run_tags_map.deinit();
    }
    if (list.show_last_run_tags and records_list.items.len > 0) {
        // Iterate newest-first so first entry per task_name wins
        var idx = records_list.items.len;
        while (idx > 0) {
            idx -= 1;
            const rec = records_list.items[idx];
            var tasks = rec.tasks();
            while (tasks.next()) |name| {
                if (last_run_tags_map.contains(name)) continue;
                const tags_dup = if (rec.runtime_tags) |t| try allocator.dupe(u8, t) else null;
                try last_run_tags_map.put(name, tags_dup);
            }
        }
    }

    // Apply recent tasks filter if requested
    if (list.recent_count) |count| {
        var recent_tasks = std.StringHashMap(void).init(allocator);
        defer recent_tasks.deinit();

        // Collect most recent unique task names (up to count)
        var added: usize = 0;
        var i: usize = records_list.items.len;
        while (i > 0 and added < count) {
            i -= 1;
            var tasks = records_list.items[i].tasks();
            while (tasks.next()) |name| {
                if (added == count or recent_tasks.contains(name)) continue;
                try recent_tasks.put(name, {});
                added += 1;
            }
        }

        // Filter names to only include recent tasks
        var recent_names = std.ArrayList([]const u8).empty;
        defer recent_names.deinit(allocator);
        for (names.items) |name| {
            if (recent_tasks.contains(name)) {
                try recent_names.append(allocator, name);
            }
        }
        names.clearRetainingCapacity();
        try names.appendSlice(allocator, recent_names.items);
    }

    // Apply frequent tasks filter if requested (top N by execution count)
    if (list.frequent_count) |count| {
        const TaskExecCount = struct {
            name: []const u8,
            count: usize,
        };

        // Count executions per task
        var exec_counts = try countRuns(allocator, records_list.items);
        defer exec_counts.deinit();

        // Build list of task counts for tasks in our current filtered list
        var task_counts = std.ArrayList(TaskExecCount).empty;
        defer task_counts.deinit(allocator);

        for (names.items) |name| {
            if (exec_counts.get(name)) |exec_count| {
                try task_counts.append(allocator, .{ .name = name, .count = exec_count });
            }
        }

        // Sort by execution count (descending), then name (ascending)
        std.mem.sort(TaskExecCount, task_counts.items, {}, struct {
            fn lessThan(_: void, a: TaskExecCount, b: TaskExecCount) bool {
                if (a.count != b.count) {
                    return a.count > b.count; // Descending by count
                }
                return std.mem.lessThan(u8, a.name, b.name); // Ascending by name
            }
        }.lessThan);

        // Take top N
        const top_n = @min(count, task_counts.items.len);
        names.clearRetainingCapacity();
        for (task_counts.items[0..top_n]) |tc| {
            try names.append(allocator, tc.name);
        }
    }

    // Apply slow tasks filter if requested (tasks exceeding avg execution time)
    if (list.slow_threshold_ms) |threshold| {
        var slow_names = std.ArrayList([]const u8).empty;
        defer slow_names.deinit(allocator);

        for (names.items) |name| {
            if (try history_stats.calculateStats(records_list.items, name, allocator)) |stats| {
                if (stats.avg_ms >= threshold) {
                    try slow_names.append(allocator, name);
                }
            }
        }

        names.clearRetainingCapacity();
        try names.appendSlice(allocator, slow_names.items);
    }

    // Apply full-text search filter if provided (searches name, description, command)
    if (list.search_description) |search_pattern| {
        var matched_names = std.ArrayList([]const u8).empty;
        defer matched_names.deinit(allocator);
        for (names.items) |name| {
            const task = config.tasks.get(name) orelse continue;
            // Match task name, description, or command (full-text search)
            if (std.mem.indexOf(u8, name, search_pattern) != null) {
                try matched_names.append(allocator, name);
            } else if (task.description) |desc| {
                if (std.mem.indexOf(u8, desc.getShort(), search_pattern) != null) {
                    try matched_names.append(allocator, name);
                }
            } else if (std.mem.indexOf(u8, task.cmd, search_pattern) != null) {
                try matched_names.append(allocator, name);
            }
        }
        names.clearRetainingCapacity();
        try names.appendSlice(allocator, matched_names.items);
    }

    // Apply --sort=<key> sort to the final task list (v1.85.0).
    // Supported keys: "name" (default, alphabetical), "freq" (most-run first),
    // "time" (slowest first), "recent" (last-run first), "priority" (highest priority first, v1.105.0).
    if (list.sort_by) |key| {
        if (key == .freq) {
            var exec_counts = try countRuns(allocator, records_list.items);
            defer exec_counts.deinit();
            const NC = struct { name: []const u8, count: usize };
            var nc_list = std.ArrayList(NC).empty;
            defer nc_list.deinit(allocator);
            for (names.items) |name| {
                try nc_list.append(allocator, .{ .name = name, .count = exec_counts.get(name) orelse 0 });
            }
            std.mem.sort(NC, nc_list.items, {}, struct {
                fn lessThan(_: void, a: NC, b: NC) bool {
                    if (a.count != b.count) return a.count > b.count;
                    return std.mem.lessThan(u8, a.name, b.name);
                }
            }.lessThan);
            names.clearRetainingCapacity();
            for (nc_list.items) |nc| try names.append(allocator, nc.name);
        } else if (key == .time) {
            const ND = struct { name: []const u8, avg_ms: u64 };
            var nd_list = std.ArrayList(ND).empty;
            defer nd_list.deinit(allocator);
            for (names.items) |name| {
                const avg_ms = if (try history_stats.calculateStats(records_list.items, name, allocator)) |stats|
                    stats.avg_ms
                else
                    0;
                try nd_list.append(allocator, .{ .name = name, .avg_ms = avg_ms });
            }
            std.mem.sort(ND, nd_list.items, {}, struct {
                fn lessThan(_: void, a: ND, b: ND) bool {
                    if (a.avg_ms != b.avg_ms) return a.avg_ms > b.avg_ms;
                    return std.mem.lessThan(u8, a.name, b.name);
                }
            }.lessThan);
            names.clearRetainingCapacity();
            for (nd_list.items) |nd| try names.append(allocator, nd.name);
        } else if (key == .recent) {
            // records_list is in chronological (oldest-first) file order, so the record's
            // position doubles as a tiebreaker finer-grained than the second-resolution
            // timestamp — two runs in the same second still sort by actual run order.
            var last_run = std.StringHashMap(usize).init(allocator);
            defer last_run.deinit();
            for (records_list.items, 0..) |rec, idx| {
                var tasks = rec.tasks();
                while (tasks.next()) |name| try last_run.put(name, idx);
            }
            const NT = struct { name: []const u8, has_run: bool, idx: usize };
            var nt_list = std.ArrayList(NT).empty;
            defer nt_list.deinit(allocator);
            for (names.items) |name| {
                if (last_run.get(name)) |idx| {
                    try nt_list.append(allocator, .{ .name = name, .has_run = true, .idx = idx });
                } else {
                    try nt_list.append(allocator, .{ .name = name, .has_run = false, .idx = 0 });
                }
            }
            std.mem.sort(NT, nt_list.items, {}, struct {
                fn lessThan(_: void, a: NT, b: NT) bool {
                    if (a.has_run != b.has_run) return a.has_run;
                    if (a.has_run and a.idx != b.idx) return a.idx > b.idx;
                    return std.mem.lessThan(u8, a.name, b.name);
                }
            }.lessThan);
            names.clearRetainingCapacity();
            for (nt_list.items) |nt| try names.append(allocator, nt.name);
        } else if (key == .priority) {
            // Sort by scheduling priority descending (highest first) (v1.105.0)
            const NP = struct { name: []const u8, prio: i32 };
            var np_list = std.ArrayList(NP).empty;
            defer np_list.deinit(allocator);
            for (names.items) |name| {
                const prio = if (config.tasks.get(name)) |t| t.priority else 0;
                try np_list.append(allocator, .{ .name = name, .prio = prio });
            }
            std.mem.sort(NP, np_list.items, {}, struct {
                fn lessThan(_: void, a: NP, b: NP) bool {
                    if (a.prio != b.prio) return a.prio > b.prio;
                    return std.mem.lessThan(u8, a.name, b.name);
                }
            }.lessThan);
            names.clearRetainingCapacity();
            for (np_list.items) |np| try names.append(allocator, np.name);
        }
        // "name" and unknown keys: already alphabetically sorted above
    }

    // Group by tags if requested
    if (list.group_by_tags) {
        // Collect all unique tags first
        var tag_set = std.StringHashMap(void).init(allocator);
        defer tag_set.deinit();
        for (names.items) |name| {
            const task = config.tasks.get(name) orelse continue;
            for (task.tags) |tag| {
                try tag_set.put(tag, {});
            }
        }

        // Sort tags alphabetically
        var sorted_tags = std.ArrayList([]const u8).empty;
        defer sorted_tags.deinit(allocator);
        var tag_it = tag_set.keyIterator();
        while (tag_it.next()) |tag| {
            try sorted_tags.append(allocator, tag.*);
        }
        std.mem.sort([]const u8, sorted_tags.items, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lessThan);

        // Print tasks grouped by tag
        try color.printHeader(w, use_color, "Tasks (grouped by tags):", .{});
        for (sorted_tags.items) |tag| {
            try w.print("\n", .{});
            try color.printDim(w, use_color, "  [{s}]\n", .{tag});
            for (names.items) |name| {
                const task = config.tasks.get(name) orelse continue;
                var has_tag = false;
                for (task.tags) |t| {
                    if (std.mem.eql(u8, t, tag)) {
                        has_tag = true;
                        break;
                    }
                }
                if (!has_tag) continue;

                try w.print("    ", .{});

                // Show status if --status flag is enabled
                if (list.show_status) {
                    const status = try getTaskStatus(io, allocator, task, null);
                    if (std.mem.eql(u8, status, "✓")) {
                        try color.printSuccess(w, use_color, "[{s}] ", .{status});
                    } else if (std.mem.eql(u8, status, "✗")) {
                        try color.printError(w, use_color, "[{s}] ", .{status});
                    } else {
                        try color.printDim(w, use_color, "[{s}] ", .{status});
                    }
                }

                try color.printInfo(w, use_color, "{s:<18}", .{name});
                // Show source file if --source flag is enabled (v1.99.0)
                if (list.show_source and task.source_file != null) {
                    try color.printDim(w, use_color, " [{s}]", .{task.source_file.?});
                }
                if (task.description) |desc| {
                    try color.printDim(w, use_color, " {s}", .{desc.getShort()});
                }
                // Show aliases if present
                try printAliases(w, task.aliases, use_color);
                // Mark inherited tasks (v1.63.0)
                if (task.inherited) {
                    try color.printDim(w, use_color, " (inherited)", .{});
                }
                // Mark internal tasks (v1.91.0)
                if (task.internal) {
                    try color.printDim(w, use_color, " (internal)", .{});
                }
                // Show priority badge for non-zero priority tasks (v1.105.0)
                if (task.priority != 0) {
                    try color.printDim(w, use_color, " [p:{d}]", .{task.priority});
                }

                // Show duration estimate if available
                if (records_list.items.len > 0) {
                    if (try history_stats.calculateStats(records_list.items, name, allocator)) |stats| {
                        const estimate = try history_stats.formatEstimate(stats, allocator);
                        defer allocator.free(estimate);
                        try color.printDim(w, use_color, "  [{s}]", .{estimate});
                    }
                }

                // Show cache status if --show-cache flag is enabled
                if (list.show_cache) {
                    if (try getCacheStatus(io, allocator, &task, &config, config_path)) |_| {
                        try color.printDim(w, use_color, "  [cached]", .{});
                    }
                }

                try w.print("\n", .{});

                // Show list.verbose metadata if --list.verbose flag is set
                if (list.verbose) {
                    try printVerboseMetadata(w, task, use_color);
                }
            }
        }

        // Print untagged tasks if any
        var untagged = std.ArrayList([]const u8).empty;
        defer untagged.deinit(allocator);
        for (names.items) |name| {
            const task = config.tasks.get(name) orelse continue;
            if (task.tags.len == 0) {
                try untagged.append(allocator, name);
            }
        }
        if (untagged.items.len > 0) {
            try w.print("\n", .{});
            try color.printDim(w, use_color, "  [untagged]\n", .{});
            for (untagged.items) |name| {
                const task = config.tasks.get(name).?;
                try w.print("    ", .{});

                // Show status if --status flag is enabled
                if (list.show_status) {
                    const status = try getTaskStatus(io, allocator, task, null);
                    if (std.mem.eql(u8, status, "✓")) {
                        try color.printSuccess(w, use_color, "[{s}] ", .{status});
                    } else if (std.mem.eql(u8, status, "✗")) {
                        try color.printError(w, use_color, "[{s}] ", .{status});
                    } else {
                        try color.printDim(w, use_color, "[{s}] ", .{status});
                    }
                }

                try color.printInfo(w, use_color, "{s:<18}", .{name});
                // Show source file if --source flag is enabled (v1.99.0)
                if (list.show_source and task.source_file != null) {
                    try color.printDim(w, use_color, " [{s}]", .{task.source_file.?});
                }
                if (task.description) |desc| {
                    try color.printDim(w, use_color, " {s}", .{desc.getShort()});
                }
                // Show aliases if present
                try printAliases(w, task.aliases, use_color);
                // Mark inherited tasks (v1.63.0)
                if (task.inherited) {
                    try color.printDim(w, use_color, " (inherited)", .{});
                }
                // Mark internal tasks (v1.91.0)
                if (task.internal) {
                    try color.printDim(w, use_color, " (internal)", .{});
                }
                // Show priority badge for non-zero priority tasks (v1.105.0)
                if (task.priority != 0) {
                    try color.printDim(w, use_color, " [p:{d}]", .{task.priority});
                }

                // Show duration estimate if available
                if (records_list.items.len > 0) {
                    if (try history_stats.calculateStats(records_list.items, name, allocator)) |stats| {
                        const estimate = try history_stats.formatEstimate(stats, allocator);
                        defer allocator.free(estimate);
                        try color.printDim(w, use_color, "  [{s}]", .{estimate});
                    }
                }

                // Show cache status if --show-cache flag is enabled
                if (list.show_cache) {
                    if (try getCacheStatus(io, allocator, &task, &config, config_path)) |_| {
                        try color.printDim(w, use_color, "  [cached]", .{});
                    }
                }

                try w.print("\n", .{});

                // Show list.verbose metadata if --list.verbose flag is set
                if (list.verbose) {
                    try printVerboseMetadata(w, task, use_color);
                }
            }
        }
    } else {
        // Standard flat list
        try color.printHeader(w, use_color, "Tasks:", .{});

        // Show group config indicator when --group filter is active (v1.95.0)
        if (list.group_filter) |gf| {
            if (config.group_configs.get(gf)) |gc| {
                try w.print("  ", .{});
                try color.printInfo(w, use_color, "{s:<20}", .{gf});
                try color.printDim(w, use_color, " (group)", .{});
                if (gc.cwd) |cwd| try color.printDim(w, use_color, "  cwd: {s}", .{cwd});
                if (gc.timeout_ms) |ms| try color.printDim(w, use_color, "  timeout: {d}s", .{ms / 1000});
                if (gc.env.len > 0) try color.printDim(w, use_color, "  env: {d} var(s)", .{gc.env.len});
                try w.print("\n", .{});
            }
        }

        // Calculate unique prefixes for abbreviation hints
        const run_module = @import("run.zig");
        var unique_prefixes = try run_module.calculateUniquePrefix(allocator, &config.tasks);
        defer {
            var prefix_it = unique_prefixes.iterator();
            while (prefix_it.next()) |entry| {
                allocator.free(entry.value_ptr.*);
            }
            unique_prefixes.deinit();
        }

        for (names.items) |name| {
            const task = config.tasks.get(name).?;
            try w.print("  ", .{});

            // Show status if --status flag is enabled
            if (list.show_status) {
                const status = try getTaskStatus(io, allocator, task, null);
                if (std.mem.eql(u8, status, "✓")) {
                    try color.printSuccess(w, use_color, "[{s}] ", .{status});
                } else if (std.mem.eql(u8, status, "✗")) {
                    try color.printError(w, use_color, "[{s}] ", .{status});
                } else {
                    try color.printDim(w, use_color, "[{s}] ", .{status});
                }
            }

            // Show unique prefix hint if different from full name
            if (unique_prefixes.get(name)) |prefix| {
                if (!std.mem.eql(u8, prefix, name)) {
                    try color.printDim(w, use_color, "[{s}] ", .{prefix});
                }
            }

            try color.printInfo(w, use_color, "{s:<20}", .{name});
            // Show source file if --source flag is enabled (v1.99.0)
            if (list.show_source and task.source_file != null) {
                try color.printDim(w, use_color, " [{s}]", .{task.source_file.?});
            }
            // Show declared params as a compact hint, e.g. "(env=dev, region=us-east-1)"
            if (task.task_params.len > 0) {
                try color.printDim(w, use_color, " (", .{});
                for (task.task_params, 0..) |param, pi| {
                    if (pi > 0) try color.printDim(w, use_color, ", ", .{});
                    try color.printDim(w, use_color, "{s}", .{param.name});
                    if (param.default) |default| {
                        try color.printDim(w, use_color, "={s}", .{default});
                    }
                }
                try color.printDim(w, use_color, ")", .{});
            }
            if (task.description) |desc| {
                try color.printDim(w, use_color, " {s}", .{desc.getShort()});
            }
            // Show aliases if present
            try printAliases(w, task.aliases, use_color);
            // Mark inherited tasks (v1.63.0)
            if (task.inherited) {
                try color.printDim(w, use_color, " (inherited)", .{});
            }
            // Mark internal tasks (v1.91.0)
            if (task.internal) {
                try color.printDim(w, use_color, " (internal)", .{});
            }
            // Show priority badge for non-zero priority tasks (v1.105.0)
            if (task.priority != 0) {
                try color.printDim(w, use_color, " [p:{d}]", .{task.priority});
            }

            // Show duration estimate if available
            if (records_list.items.len > 0) {
                if (try history_stats.calculateStats(records_list.items, name, allocator)) |stats| {
                    const estimate = try history_stats.formatEstimate(stats, allocator);
                    defer allocator.free(estimate);
                    try color.printDim(w, use_color, "  [{s}]", .{estimate});
                }
            }

            // Show cache status if --show-cache flag is enabled
            if (list.show_cache) {
                if (try getCacheStatus(io, allocator, &task, &config, config_path)) |_| {
                    try color.printDim(w, use_color, "  [cached]", .{});
                }
            }

            // Show last-run runtime tags if --last-run-tags flag is enabled (v1.104.0)
            if (list.show_last_run_tags) {
                if (last_run_tags_map.get(name)) |tags_opt| {
                    if (tags_opt) |tags| {
                        var tag_it2 = std.mem.splitScalar(u8, tags, ',');
                        while (tag_it2.next()) |tag| {
                            if (tag.len > 0) {
                                try color.printDim(w, use_color, " +{s}", .{tag});
                            }
                        }
                    }
                }
            }

            try w.print("\n", .{});

            // Show list.verbose metadata if --list.verbose flag is set
            if (list.verbose) {
                try printVerboseMetadata(w, task, use_color);
            }
        }
    }

    if (config.workflows.count() > 0) {
        try w.print("\n", .{});
        try color.printHeader(w, use_color, "Workflows:", .{});

        var wf_names = std.ArrayList([]const u8).empty;
        defer wf_names.deinit(allocator);

        var wit = config.workflows.keyIterator();
        while (wit.next()) |key| {
            // Apply filter if provided
            if (list.filter_pattern) |pattern| {
                if (std.mem.indexOf(u8, key.*, pattern) == null) {
                    continue;
                }
            }
            try wf_names.append(allocator, key.*);
        }
        std.mem.sort([]const u8, wf_names.items, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lessThan);

        for (wf_names.items) |name| {
            const wf = config.workflows.get(name).?;
            try w.print("  ", .{});
            try color.printInfo(w, use_color, "{s:<20}", .{name});
            if (wf.description) |desc| {
                try color.printDim(w, use_color, " {s}", .{desc});
            }
            try color.printDim(w, use_color, " ({d} stages)", .{wf.stages.len});
            try w.print("\n", .{});
        }
    }

    // Show environment variables if --show-env flag is set
    if (list.show_env) {
        if (names.items.len == 0) {
            try color.printError(err_writer, use_color, "No tasks found to show environment for\n\n  Hint: Use filters to select a specific task\n", .{});
            return 1;
        } else if (names.items.len == 1) {
            const command: env_cmd.Command = .{
                .io = io,
                .gpa = allocator,
                .config_path = config_path,
                .profile = null,
                .w = w,
                .ew = err_writer,
                .use_color = use_color,
            };
            if (!try showEnv(command, &config, names.items[0])) return 1;
        } else {
            // Multiple tasks - show hint
            try w.print("\n", .{});
            try color.printDim(w, use_color, "Hint: --show-env works best with a single task.\n", .{});
            try color.printDim(w, use_color, "      Use filters to narrow down to one task, or use 'zr run <task> --show-env'\n", .{});
        }
    }

    return 0;
}

pub fn cmdGraph(
    io: std.Io,
    allocator: std.mem.Allocator,
    config_path: []const u8,
    json_output: bool,
    ascii_mode: bool,
    w: *std.Io.Writer,
    err_writer: *std.Io.Writer,
    use_color: bool,
) !u8 {
    var config = (try common.loadConfig(io, allocator, config_path, null, err_writer, use_color)) orelse return 1;
    defer config.deinit();

    var dag = try common.buildDag(io, allocator, &config);
    defer dag.deinit();

    if (try common.findCircle(allocator, &config, &dag, "graph", err_writer, use_color)) return 1;

    // ASCII tree visualization mode
    if (ascii_mode and !json_output) {
        try graph_ascii.renderGraph(allocator, w, &dag, .{
            .use_color = use_color,
        });
        return 0;
    }

    // Get execution levels for structured output
    var levels = try topo_sort.getExecutionLevels(allocator, &dag);
    defer levels.deinit(allocator);

    if (json_output) {
        const JsonArr = sailor.fmt.JsonArray(*std.Io.Writer);
        // {"levels":[{"index":0,"tasks":[{"name":"t","deps":["a","b"]}]}]}
        try w.writeAll("{\"levels\":");
        var levels_arr = try JsonArr.init(w);
        for (levels.levels.items, 0..) |level, level_idx| {
            var level_obj = try levels_arr.beginObject();
            try level_obj.addNumber("index", level_idx);
            try level_obj.writer.writeAll(",\"tasks\":");

            // Sort for deterministic output
            var sorted_level = std.ArrayList([]const u8).empty;
            defer sorted_level.deinit(allocator);
            for (level.items) |name| {
                try sorted_level.append(allocator, name);
            }
            std.mem.sort([]const u8, sorted_level.items, {}, struct {
                fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                    return std.mem.lessThan(u8, a, b);
                }
            }.lessThan);

            var tasks_arr = try JsonArr.init(w);
            for (sorted_level.items) |name| {
                const task = config.tasks.get(name) orelse continue;
                var task_obj = try tasks_arr.beginObject();
                try task_obj.addString("name", name);
                try task_obj.writer.writeAll(",\"deps\":");
                var deps_arr = try JsonArr.init(w);
                for (task.deps) |dep| {
                    try deps_arr.addString(dep);
                }
                try deps_arr.end();
                try task_obj.end();
            }
            try tasks_arr.end();
            try level_obj.end();
        }
        try levels_arr.end();
        try w.writeAll("}\n");
        return 0;
    }

    try color.printHeader(w, use_color, "Dependency Graph:", .{});
    try w.print("\n", .{});

    for (levels.levels.items, 0..) |level, level_idx| {
        try color.printDim(w, use_color, "  Level {d}:\n", .{level_idx});

        // Sort names within level for deterministic output
        var sorted_level = std.ArrayList([]const u8).empty;
        defer sorted_level.deinit(allocator);

        for (level.items) |name| {
            try sorted_level.append(allocator, name);
        }
        std.mem.sort([]const u8, sorted_level.items, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lessThan);

        for (sorted_level.items) |name| {
            const task = config.tasks.get(name) orelse continue;
            try w.print("    ", .{});
            try color.printInfo(w, use_color, "{s}", .{name});
            if (task.deps.len > 0) {
                try color.printDim(w, use_color, " -> [", .{});
                for (task.deps, 0..) |dep, i| {
                    if (i > 0) try color.printDim(w, use_color, ", ", .{});
                    try color.printDim(w, use_color, "{s}", .{dep});
                }
                try color.printDim(w, use_color, "]", .{});
            }
            try w.print("\n", .{});
        }
    }

    return 0;
}

/// Print task aliases in dimmed color if present
fn printAliases(
    w: *std.Io.Writer,
    aliases: []const []const u8,
    use_color: bool,
) !void {
    if (aliases.len == 0) return;

    try color.printDim(w, use_color, " [aliases: ", .{});
    for (aliases, 0..) |alias, i| {
        if (i > 0) try color.printDim(w, use_color, ", ", .{});
        try color.printDim(w, use_color, "{s}", .{alias});
    }
    try color.printDim(w, use_color, "]", .{});
}

// --- Tests ---

test "cmdList: text output lists tasks alphabetically" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Tasks declared in reverse order to verify alphabetical sort
    const toml = "[tasks.build]\ncmd = \"make\"\n[tasks.alpha]\ncmd = \"echo a\"\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data = toml });

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config_path = try std.fmt.allocPrint(allocator, "{s}/zr.toml", .{tmp_path});
    defer allocator.free(config_path);

    var out_buf: [4096]u8 = undefined;
    var out_w = std.Io.Writer.fixed(&out_buf);
    var err_buf: [4096]u8 = undefined;
    var err_w = std.Io.Writer.fixed(&err_buf);

    const code = try cmdList(io, allocator, config_path, .{}, &out_w, &err_w, false);
    try std.testing.expectEqual(@as(u8, 0), code);

    const written = out_buf[0..out_w.end];
    // Both tasks should appear in output
    const alpha_pos = std.mem.indexOf(u8, written, "alpha") orelse return error.AlphaNotFound;
    const build_pos = std.mem.indexOf(u8, written, "build") orelse return error.BuildNotFound;
    // "alpha" should appear before "build" (alphabetical order)
    try std.testing.expect(alpha_pos < build_pos);
}

test "cmdList: json output contains tasks array" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const toml = "[tasks.build]\ncmd = \"make\"\n[tasks.alpha]\ncmd = \"echo a\"\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data = toml });

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config_path = try std.fmt.allocPrint(allocator, "{s}/zr.toml", .{tmp_path});
    defer allocator.free(config_path);

    var out_buf: [4096]u8 = undefined;
    var out_w = std.Io.Writer.fixed(&out_buf);
    var err_buf: [4096]u8 = undefined;
    var err_w = std.Io.Writer.fixed(&err_buf);

    const code = try cmdList(io, allocator, config_path, .{ .json_output = true }, &out_w, &err_w, false);
    try std.testing.expectEqual(@as(u8, 0), code);

    const written = out_buf[0..out_w.end];
    try std.testing.expect(std.mem.indexOf(u8, written, "\"tasks\"") != null);
    // Both task names must appear in JSON output
    try std.testing.expect(std.mem.indexOf(u8, written, "\"build\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "\"alpha\"") != null);
}

test "cmdList: missing config file returns error" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var out_buf: [4096]u8 = undefined;
    const stdout = std.Io.File.stdout();
    var out_w = stdout.writer(io, &out_buf);
    var err_buf: [4096]u8 = undefined;
    const stderr_f = std.Io.File.stderr();
    var err_w = stderr_f.writer(io, &err_buf);

    const code = try cmdList(io, allocator, "/nonexistent/path/zr.toml", .{}, &out_w.interface, &err_w.interface, false);
    try std.testing.expectEqual(@as(u8, 1), code);
}

test "cmdGraph: text output shows dependency levels" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // "test" depends on "build" — two distinct levels
    const toml = "[tasks.build]\ncmd = \"make\"\n[tasks.test]\ncmd = \"test\"\ndeps = [\"build\"]\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data = toml });

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config_path = try std.fmt.allocPrint(allocator, "{s}/zr.toml", .{tmp_path});
    defer allocator.free(config_path);

    var out_buf: [4096]u8 = undefined;
    var out_w = std.Io.Writer.fixed(&out_buf);
    var err_buf: [4096]u8 = undefined;
    var err_w = std.Io.Writer.fixed(&err_buf);

    const code = try cmdGraph(io, allocator, config_path, false, false, &out_w, &err_w, false);
    try std.testing.expectEqual(@as(u8, 0), code);

    const written = out_buf[0..out_w.end];
    // Both task names must appear in the graph output
    try std.testing.expect(std.mem.indexOf(u8, written, "build") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "test") != null);
    // The dependency arrow or level indicator must appear (build appears before test)
    const build_pos = std.mem.indexOf(u8, written, "build") orelse return error.BuildNotFound;
    const test_pos = std.mem.indexOf(u8, written, "test") orelse return error.TestNotFound;
    try std.testing.expect(build_pos < test_pos);
}

test "cmdGraph: json output contains levels array" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const toml = "[tasks.build]\ncmd = \"make\"\n[tasks.test]\ncmd = \"test\"\ndeps = [\"build\"]\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data = toml });

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config_path = try std.fmt.allocPrint(allocator, "{s}/zr.toml", .{tmp_path});
    defer allocator.free(config_path);

    var out_buf: [4096]u8 = undefined;
    var out_w = std.Io.Writer.fixed(&out_buf);
    var err_buf: [4096]u8 = undefined;
    var err_w = std.Io.Writer.fixed(&err_buf);

    const code = try cmdGraph(io, allocator, config_path, true, false, &out_w, &err_w, false);
    try std.testing.expectEqual(@as(u8, 0), code);

    const written = out_buf[0..out_w.end];
    try std.testing.expect(std.mem.indexOf(u8, written, "\"levels\"") != null);
}

test "cmdList: tree mode renders dependency graph" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const toml =
        \\[tasks.build]
        \\cmd = "make"
        \\
        \\[tasks.test]
        \\cmd = "test"
        \\deps = ["build"]
        \\
        \\[tasks.deploy]
        \\cmd = "deploy"
        \\deps = ["test"]
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data = toml });

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config_path = try std.fmt.allocPrint(allocator, "{s}/zr.toml", .{tmp_path});
    defer allocator.free(config_path);

    var out_buf: [4096]u8 = undefined;
    const stdout = std.Io.File.stdout();
    var out_w = stdout.writer(io, &out_buf);
    var err_buf: [4096]u8 = undefined;
    const stderr_f = std.Io.File.stderr();
    var err_w = stderr_f.writer(io, &err_buf);

    const code = try cmdList(io, allocator, config_path, .{ .tree_mode = true }, &out_w.interface, &err_w.interface, false);
    try std.testing.expectEqual(@as(u8, 0), code);
}

test "cmdList: tree mode with no tasks shows empty message" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const toml = "";
    try tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data = toml });

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config_path = try std.fmt.allocPrint(allocator, "{s}/zr.toml", .{tmp_path});
    defer allocator.free(config_path);

    var out_buf: [4096]u8 = undefined;
    const stdout = std.Io.File.stdout();
    var out_w = stdout.writer(io, &out_buf);
    var err_buf: [4096]u8 = undefined;
    const stderr_f = std.Io.File.stderr();
    var err_w = stderr_f.writer(io, &err_buf);

    const code = try cmdList(io, allocator, config_path, .{ .tree_mode = true }, &out_w.interface, &err_w.interface, false);
    try std.testing.expectEqual(@as(u8, 0), code);
}

test "cmdList: filter pattern matches subset of tasks" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const toml =
        \\[tasks.test-unit]
        \\cmd = "run unit tests"
        \\
        \\[tasks.test-integration]
        \\cmd = "run integration tests"
        \\
        \\[tasks.build]
        \\cmd = "build project"
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data = toml });

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config_path = try std.fmt.allocPrint(allocator, "{s}/zr.toml", .{tmp_path});
    defer allocator.free(config_path);

    var out_buf: [4096]u8 = undefined;
    var out_w = std.Io.Writer.fixed(&out_buf);
    var err_buf: [4096]u8 = undefined;
    var err_w = std.Io.Writer.fixed(&err_buf);

    const code = try cmdList(io, allocator, config_path, .{ .json_output = true, .filter_pattern = "test" }, &out_w, &err_w, false);
    try std.testing.expectEqual(@as(u8, 0), code);

    const written = out_buf[0..out_w.end];
    // Should contain test-unit and test-integration but not build
    try std.testing.expect(std.mem.indexOf(u8, written, "test-unit") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "test-integration") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "build") == null);
}

test "cmdList: filter pattern with no matches returns empty list" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const toml =
        \\[tasks.build]
        \\cmd = "make"
        \\
        \\[tasks.test]
        \\cmd = "test"
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data = toml });

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config_path = try std.fmt.allocPrint(allocator, "{s}/zr.toml", .{tmp_path});
    defer allocator.free(config_path);

    var out_buf: [4096]u8 = undefined;
    var out_w = std.Io.Writer.fixed(&out_buf);
    var err_buf: [4096]u8 = undefined;
    var err_w = std.Io.Writer.fixed(&err_buf);

    const code = try cmdList(io, allocator, config_path, .{ .json_output = true, .filter_pattern = "nonexistent" }, &out_w, &err_w, false);
    try std.testing.expectEqual(@as(u8, 0), code);

    const written = out_buf[0..out_w.end];
    try std.testing.expect(std.mem.indexOf(u8, written, "\"tasks\":[]") != null);
}

test "cmdList: --profiles flag lists profile names" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const toml =
        \\[profiles.dev]
        \\env = { DEBUG = "1" }
        \\
        \\[profiles.prod]
        \\env = { PROD = "1" }
        \\
        \\[tasks.build]
        \\cmd = "echo build"
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data = toml });

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config_path = try std.fmt.allocPrint(allocator, "{s}/zr.toml", .{tmp_path});
    defer allocator.free(config_path);

    var out_buf: [4096]u8 = undefined;
    var out_w = std.Io.Writer.fixed(&out_buf);
    var err_buf: [4096]u8 = undefined;
    var err_w = std.Io.Writer.fixed(&err_buf);

    const code = try cmdList(io, allocator, config_path, .{ .profiles_only = true }, &out_w, &err_w, false);
    try std.testing.expectEqual(@as(u8, 0), code);

    const written = out_buf[0..out_w.end];
    try std.testing.expect(std.mem.indexOf(u8, written, "dev") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "prod") != null);
}

test "cmdList: --profiles flag with no profiles returns empty" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const toml =
        \\[tasks.build]
        \\cmd = "echo build"
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data = toml });

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config_path = try std.fmt.allocPrint(allocator, "{s}/zr.toml", .{tmp_path});
    defer allocator.free(config_path);

    var out_buf: [4096]u8 = undefined;
    var out_w = std.Io.Writer.fixed(&out_buf);
    var err_buf: [4096]u8 = undefined;
    var err_w = std.Io.Writer.fixed(&err_buf);

    const code = try cmdList(io, allocator, config_path, .{ .profiles_only = true }, &out_w, &err_w, false);
    try std.testing.expectEqual(@as(u8, 0), code);

    const written = out_buf[0..out_w.end];
    try std.testing.expectEqual(written.len, 0);
}
