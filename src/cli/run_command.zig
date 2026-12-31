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
        const path = options.config_path;
        const as_json = options.as_json;
        return explain.cmdExplain(io, gpa, chosen, path, as_json, w, ew, options.use_color);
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
        try w.writeAll(HELP);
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

pub const HELP =
    \\Usage: zr run <task> [parameter]... [options]
    \\       zr run --tag=<tag> [options]
    \\
    \\Runs a task and all that it depends on, side by side where it can.
    \\
    \\Instead of one task it can be several with commas between them, `build,lint`, or a pattern,
    \\`test-*`. Parameters are `name=value`, or values in the order in which the task has them.
    \\
    \\Which tasks:
    \\  --tag=<tag>             Those with this tag. With several, those that have all of them
    \\  --exclude-tag=<tag>     Without this tag
    \\  --dir=<path>            Those that run in this folder or below
    \\  --skip=<task>           All but this one. It can be several, with commas between them
    \\  --only                  Without the tasks that it depends on
    \\  --retry-failed          Those that failed in the last run
    \\
    \\What they get:
    \\  --param <name>=<value>  A parameter
    \\  --input <name>=<value>  The answer to a question of `input_prompt`
    \\  --env <NAME>=<value>    A variable. It comes before those in zr.toml
    \\  --env-file <path>       Variables from a file
    \\  -- <word>...            The rest of the line, in the variable ZR_ARGS
    \\  --yes                   Yes to every question of `confirm`
    \\  --non-interactive       Ask nothing: take the defaults, and leave out what needs a yes
    \\
    \\How they run:
    \\  -n, --dry-run           Show what would run, and run nothing
    \\  --explain               Show the plan, and run nothing
    \\  -j, --jobs=<n>          At most n at once (default: as many as there are processors)
    \\  -p, --profile=<name>    With the settings of a profile
    \\  --force                 Also what is up to date
    \\  --fail-fast             Stop as soon as one of several fails
    \\
    \\What is shown:
    \\  --output-on-failure     The output of a task only if it fails
    \\  --summary               A table of all tasks at the end
    \\  --show-env              The variables of each task
    \\  --show-outputs          What tasks with `share_output` hand on
    \\  --json                  The result as JSON
    \\  --junit <path>          The result as JUnit XML, in this file
    \\  --notify                A notification of the system for each task
    \\  --add-tag=<tag>         A tag for this run, see `zr history --tag`
    \\  -h, --help              Show this help, or with a task its parameters
    \\
    \\Examples:
    \\  zr run deploy env=production
    \\  zr run build,test,lint --fail-fast
    \\  zr run test --only -- --verbose
    \\
;
