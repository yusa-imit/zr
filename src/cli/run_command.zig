//! `zr run`: finds out which tasks its words mean, and runs them.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const color = @import("../output/color.zig");
const loader = @import("../config/loader.zig");
const fs_util = @import("../util/fs_util.zig");
const history = @import("../history/store.zig");
const common = @import("common.zig");
const explain = @import("explain.zig");
const run_cmd = @import("run.zig");
const run_options = @import("run_options.zig");
const RunOptions = run_options.RunOptions;
const task_selector = @import("task_selector.zig");

const Names = []const []const u8;

/// `settings` holds what the options of every command say.
pub fn run(
    io: Io,
    gpa: Allocator,
    args: []const []const u8,
    settings: RunOptions,
    w: *Io.Writer,
    ew: *Io.Writer,
) !u8 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var options = settings;
    if (!try run_options.read(arena, args, &options, ew)) return 1;
    if (options.help) return printHelp(io, gpa, &options, w, ew);

    const target = options.target orelse if (options.hasFilter()) "*" else "";
    if (options.retry_failed) return retryFailed(io, gpa, arena, target, &options, w, ew);
    const names = try run_options.split(arena, target);
    if (names.len == 0) {
        const plain = "zr run <task-name>, where zr list shows the names";
        const hint = if (options.explain) "zr run <task-name> --explain" else plain;
        const text = "run: missing task name\n\n  Hint: {s}\n";
        try color.printError(ew, options.use_color, text, .{hint});
        return 1;
    }
    const is_selection = options.hasFilter() or hasPattern(names);
    const chosen = if (is_selection)
        try select(io, gpa, arena, names, &options, ew) orelse return 1
    else
        names;
    if (options.explain) {
        const form: Names = if (options.as_json) &.{"--json"} else &.{};
        const words = try std.mem.concat(arena, []const u8, &.{ chosen, form });
        const path = options.config_path;
        return explain.cmdExplain(io, gpa, words, path, w, ew, options.use_color);
    }
    if (is_selection) {
        return runEach(io, gpa, "Selected {d} task(s):\n", chosen, &options, w, ew);
    }
    if (chosen.len == 1) return run_cmd.cmdRun(io, gpa, chosen[0], &options, true, w, ew);
    return runEach(io, gpa, "Running {d} task(s):\n", chosen, &options, w, ew);
}

/// `zr !!` runs the last task of the history again, and `zr !-3` the one before the last two, with
/// the values that it had. `args` are more words and options for `zr run`.
pub fn runAgain(
    io: Io,
    gpa: Allocator,
    which: []const u8,
    args: []const []const u8,
    settings: RunOptions,
    w: *Io.Writer,
    ew: *Io.Writer,
) !u8 {
    const hint = "\n\n  Hint: Use !! for the last task or !-N for the Nth-to-last (e.g., !-2)\n";
    const is_last = std.mem.eql(u8, which, "!!");
    if (!is_last and !std.mem.startsWith(u8, which, "!-")) {
        const text = "Unknown history syntax: {s}" ++ hint;
        try color.printError(ew, settings.use_color, text, .{which});
        return 1;
    }
    const back = if (is_last) 1 else std.fmt.parseInt(usize, which[2..], 10) catch 0;
    if (back == 0) {
        const text = "Invalid history index: {s}" ++ hint;
        try color.printError(ew, settings.use_color, text, .{which});
        return 1;
    }

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const store: history.Store = try .init(arena, history.PATH);
    const records = (try store.loadLast(io, arena, back)).items;
    if (records.len == 0) {
        const text = "No task history found\n\n  Hint: Run a task first to populate history\n";
        try color.printError(ew, settings.use_color, text, .{});
        return 1;
    }
    if (records.len < back) {
        const text = "History index out of range: only {d} tasks in history\n";
        try color.printError(ew, settings.use_color, text, .{records.len});
        return 1;
    }
    const record = records[0];
    const values = try history.splitParams(arena, record.params orelse "");
    const has_values = record.params != null;
    const words = if (has_values) try std.mem.join(arena, " ", values) else "";
    const gap = if (has_values) " " else "";
    const text = "Re-running: {s}{s}{s}\n";
    try color.printInfo(w, settings.use_color, text, .{ record.task_name, gap, words });
    const given: Names = if (has_values) values else &.{};
    const all = try std.mem.concat(arena, []const u8, &.{ &.{record.task_name}, given, args });
    return run(io, gpa, all, settings, w, ew);
}

/// `build.*` alone is no pattern: it stands for a group, and all of a group runs at once.
fn hasPattern(names: Names) bool {
    if (names.len == 1 and std.mem.endsWith(u8, names[0], ".*")) return false;
    for (names) |name| if (isPattern(name)) return true;
    return false;
}

fn isPattern(name: []const u8) bool {
    return std.mem.findAny(u8, name, "*?") != null;
}

/// The tasks that one of `names` means and that all filters let through. If there are none, says so
/// and returns null.
fn select(
    io: Io,
    gpa: Allocator,
    arena: Allocator,
    names: Names,
    options: *const RunOptions,
    ew: *Io.Writer,
) !?Names {
    const path = options.config_path;
    const loaded = try common.loadConfig(io, gpa, path, options.profile, ew, options.use_color);
    var config = loaded orelse return null;
    defer config.deinit();

    var selected: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (names) |name| {
        const found = try task_selector.selectTasks(arena, config.tasks, .{
            .pattern = if (isPattern(name)) name else try fullName(arena, &config, name),
            .include_tags = options.tags.items,
            .exclude_tags = options.tags_excluded.items,
            .dir_filter = options.folder,
        });
        for (found.task_names) |task| try selected.put(arena, task, {});
    }
    if (selected.count() > 0) return selected.keys();

    const what = try std.mem.join(arena, ",", names);
    try color.printError(ew, options.use_color, "run: No tasks match {s}", .{what});
    for (options.tags.items) |tag| try ew.print(" --tag={s}", .{tag});
    for (options.tags_excluded.items) |tag| try ew.print(" --exclude-tag={s}", .{tag});
    if (options.folder) |folder| try ew.print(" --dir={s}", .{folder});
    try ew.writeAll("\n\n  Hint: Run 'zr list' to see available tasks and their tags\n");
    return null;
}

/// The name of the task that `name` stands for: an alias, or how only one task starts.
fn fullName(
    arena: Allocator,
    config: *const loader.Config,
    name: []const u8,
) error{OutOfMemory}![]const u8 {
    const match = try run_cmd.findTasksByPrefix(arena, name, &config.tasks);
    if (match.exact) |exact| return exact;
    return if (match.prefix_matches.len == 1) match.prefix_matches[0] else name;
}

/// Runs the tasks that have failed in the last run.
fn retryFailed(
    io: Io,
    gpa: Allocator,
    arena: Allocator,
    target: []const u8,
    options: *const RunOptions,
    w: *Io.Writer,
    ew: *Io.Writer,
) !u8 {
    if (target.len > 0) {
        const text = "run: --retry-failed takes the tasks of the last run, not '{s}'\n";
        try color.printError(ew, options.use_color, text, .{target});
        return 1;
    }
    const folder = std.fs.path.dirname(options.config_path) orelse ".";
    const path = try std.fs.path.join(arena, &.{ folder, ".zr", "last-failures.txt" });
    const limit = 1 << 20;
    const text = fs_util.readFileAlloc(io, .cwd(), arena, path, limit) catch |err| switch (err) {
        error.FileNotFound => "",
        else => |e| return e,
    };
    var names: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |name| try names.append(arena, name);
    if (names.items.len == 0) {
        try color.printInfo(w, options.use_color, "No previous failures to retry.\n", .{});
        return 0;
    }
    const title = "Retrying {d} failed task(s):\n";
    if (names.items.len > 1) return runEach(io, gpa, title, names.items, options, w, ew);
    try printNames(title, names.items, options, w);
    return run_cmd.cmdRun(io, gpa, names.items[0], options, true, w, ew);
}

fn printNames(
    comptime title: []const u8,
    names: Names,
    options: *const RunOptions,
    w: *Io.Writer,
) !void {
    try color.printBold(w, options.use_color, title, .{names.len});
    for (names) |name| try w.print("  - {s}\n", .{name});
    try w.writeByte('\n');
}

/// Runs one task after the other, and writes down which have failed.
fn runEach(
    io: Io,
    gpa: Allocator,
    comptime title: []const u8,
    names: Names,
    options: *const RunOptions,
    w: *Io.Writer,
    ew: *Io.Writer,
) !u8 {
    if (options.junit != null and names.len > 1) {
        const text = "run: --junit works with one task, not with {d}\n";
        try color.printError(ew, options.use_color, text, .{names.len});
        return 1;
    }
    if (names.len > 1 or options.is_dry) try printNames(title, names, options, w);
    const path = options.config_path;
    if (!options.is_dry) run_cmd.clearLastFailures(io, gpa, path);
    var code: u8 = 0;
    for (names) |name| {
        if (try run_cmd.cmdRun(io, gpa, name, options, false, w, ew) == 0) continue;
        code = 1;
        if (!options.is_dry) run_cmd.appendLastFailureName(io, gpa, path, name);
        if (!options.fail_fast) continue;
        const text = "run: Task '{s}' failed — stopping (--fail-fast)\n";
        try color.printError(ew, options.use_color, text, .{name});
        break;
    }
    return code;
}

fn printHelp(
    io: Io,
    gpa: Allocator,
    options: *const RunOptions,
    w: *Io.Writer,
    ew: *Io.Writer,
) !u8 {
    const name = options.target orelse {
        try color.printInfo(w, options.use_color, "{s}", .{HELP});
        return 0;
    };
    const path = options.config_path;
    const loaded = try common.loadConfig(io, gpa, path, options.profile, ew, options.use_color);
    var config = loaded orelse return 1;
    defer config.deinit();
    const task = config.tasks.get(name) orelse {
        try color.printError(ew, options.use_color, "run: Unknown task '{s}'\n", .{name});
        return 1;
    };
    try w.print("Usage: zr run {s} [PARAMS...]\n\n", .{name});
    if (task.description) |description| try w.print("{s}\n\n", .{description.getShort()});
    if (task.task_params.len == 0) {
        try w.writeAll("(no declared params)\n");
        return 0;
    }
    try color.printBold(w, options.use_color, "Params:\n", .{});
    for (task.task_params) |param| {
        try w.print("  {s}", .{param.name});
        const has_type = param.type.len > 0 and !std.mem.eql(u8, param.type, "string");
        if (has_type) try w.print(" ({s})", .{param.type});
        if (param.default) |value| {
            try w.print(" [default: {s}]", .{value});
        } else {
            try w.writeAll(" (required)");
        }
        if (param.description) |description| try w.print(" — {s}", .{description});
        try w.writeByte('\n');
    }
    return 0;
}

const HELP =
    \\Usage: zr run [TASK|PATTERN] [OPTIONS] [PARAMS...]
    \\
    \\Run a task and all its dependencies in topological order.
    \\
    \\ARGUMENTS:
    \\  <task>                Task name, glob pattern, or several with commas between them
    \\  [key=value...]        Named task parameters
    \\  [value...]            Positional task parameters (in declaration order)
    \\
    \\TASK OPTIONS:
    \\  --tag=TAG             Filter tasks by tag (repeatable, AND logic)
    \\  --exclude-tag=TAG     Exclude tasks with tag (repeatable)
    \\  --dir=PATH            Filter tasks by working directory prefix
    \\  --skip=TASK           Skip specific tasks (repeatable, comma-separated)
    \\  --only                Run only this task without its dependencies
    \\  --explain             Show execution plan without running
    \\  --notify              Enable desktop notifications for all tasks
    \\  --fail-fast           Stop on first task failure (default: continue)
    \\  --param key=value     Set a named task parameter
    \\  --env KEY=VALUE       Inject environment variable (repeatable, overrides task env)
    \\  --env-file <path>     Load env vars from a dotenv file (repeatable; --env overrides)
    \\  --input KEY=VALUE     Provide answer for input_prompt (repeatable)
    \\  --non-interactive     Ask nothing: take the defaults, and skip tasks that need a yes
    \\  --yes                 Run the tasks that need a yes without asking
    \\  --add-tag TAG         Give the tasks a tag for this run (repeatable)
    \\  --junit <file>        Write JUnit XML test report to file
    \\  --retry-failed        Re-run only the tasks that failed in the last run
    \\  --output-on-failure   Suppress output for successful tasks; show for failures
    \\  --json                Print the result as JSON
    \\  --summary             Print a formatted summary table after all tasks complete
    \\  -- <args...>          Pass remaining args through to the task as ZR_ARGS (shell-quoted)
    \\
    \\GLOBAL OPTIONS:
    \\  --dry-run, -n         Preview what would run without executing
    \\  --jobs, -j <N>        Max parallel tasks (default: CPU count)
    \\  --profile, -p NAME    Activate a named profile
    \\  --force               Force re-run even if task outputs are up-to-date
    \\  --show-env            Show effective environment variables
    \\  --show-outputs        Show captured task outputs (share_output=true) after execution
    \\  --quiet, -q           Suppress non-error output
    \\  --verbose, -v         Verbose output
    \\  -h, --help            Show this help
    \\
    \\EXAMPLES:
    \\  zr run build                         # Run build task with all its dependencies
    \\  zr run test --only                   # Run test without running its dependencies
    \\  zr run build --dry-run               # Preview what would run without executing
    \\  zr run --tag=backend                 # Run all tasks tagged 'backend'
    \\  zr run deploy --skip=test,lint       # Deploy but skip test and lint tasks
    \\  zr run build --jobs=4                # Limit parallel execution to 4 jobs
    \\  zr run deploy env=production         # Pass 'env=production' as a task parameter
    \\  zr run test --env DATABASE=test      # Inject env var (override task config)
    \\  zr run deploy --env KEY=val --env SECRET=xyz  # Multiple env vars
    \\  zr run deploy --env-file .env.prod   # Load env vars from dotenv file
    \\  zr run build,test,lint               # Run three tasks in sequence
    \\  zr run build,test --fail-fast        # Stop on first failure
    \\  zr run --retry-failed                # Re-run tasks that failed in the last run
    \\  zr run build,test,lint --summary     # Run tasks and show summary table at the end
    \\  zr run deploy -- --verbose --dry-run # Forward '--verbose --dry-run' to the task as $ZR_ARGS
    \\
;
