//! `zr run`: finds out which tasks its words mean, and runs them.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const color = @import("../output/color.zig");
const loader = @import("../config/loader.zig");
const stdx = @import("../stdx.zig");
const types = @import("../config/types.zig");
const glob = @import("../util/glob.zig");
const levenshtein = @import("../util/levenshtein.zig");
const history = @import("../history/store.zig");
const common = @import("common.zig");
const explain = @import("explain.zig");
const last_failures = @import("last_failures.zig");
const run_answers = @import("run_answers.zig");
const run_options = @import("run_options.zig");
const RunOptions = run_options.RunOptions;
const run_tasks = @import("run_tasks.zig");
const scheduler = @import("../exec/scheduler.zig");
const Group = run_tasks.Group;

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

    const use_color = options.use_color;
    const target = options.target orelse if (options.hasFilter()) "*" else "";
    const names = if (options.retry_failed)
        try last_failures.read(io, arena, options.config_path)
    else
        try run_options.split(arena, target);
    if (options.retry_failed and target.len > 0) {
        const text = "run: --retry-failed takes the tasks of the last run, not '{s}'\n";
        try color.printError(ew, use_color, text, .{target});
        return 1;
    }
    if (names.len == 0) {
        if (options.retry_failed) {
            try color.printInfo(w, use_color, "No previous failures to retry.\n", .{});
            return 0;
        }
        const plain = "zr run <task-name>, where zr list shows the names";
        const hint = if (options.explain) "zr run <task-name> --explain" else plain;
        const text = "run: missing task name\n\n  Hint: {s}\n";
        try color.printError(ew, use_color, text, .{hint});
        return 1;
    }

    var config = try common.loadConfig(io, gpa, &options, ew) orelse return 1;
    defer config.deinit();
    const groups = try choose(arena, &config, names, &options, ew) orelse return 1;
    options.skip = try namesToSkip(arena, &config, &options, ew) orelse return 1;
    if (options.explain) {
        const steps = try stepsOf(io, arena, &config, groups, &options, w, ew) orelse return 1;
        const format: explain.Format = if (options.as_json) .json else .text;
        return explain.explain(io, arena, &config, steps, &options, format, w, ew);
    }
    if (!options.as_json) {
        const chosen = try namesOf(arena, groups);
        if (options.retry_failed) {
            try printNames("Retrying {d} failed task(s):\n", chosen, use_color, w);
        } else if (options.hasFilter() or hasPattern(names)) {
            try printNames("Selected {d} task(s):\n", chosen, use_color, w);
        } else if (groups.len > 1) {
            try printNames("Running {d} task(s):\n", chosen, use_color, w);
        }
    }
    return run_tasks.run(io, gpa, &config, groups, &options, w, ew);
}

/// The steps with the values that are given. If one of these is wrong, says so and returns null.
fn stepsOf(
    io: Io,
    arena: Allocator,
    config: *const loader.Config,
    groups: []const Group,
    options: *const RunOptions,
    w: *Io.Writer,
    ew: *Io.Writer,
) !?[]const scheduler.Step {
    const steps = try arena.alloc(scheduler.Step, groups.len);
    for (steps, groups) |*step, group| step.* = .{ .names = group.names };
    // A task can be explained without the values that it needs.
    const has_env = options.env.count() > 0 or options.env_files.items.len > 0;
    const has_values = options.params.count() > 0 or options.values.items.len > 0;
    if (!has_values and !has_env) return steps;
    const wanted = try arena.alloc(run_answers.Group, groups.len);
    for (wanted, groups) |*one, group| one.* = .{ .names = group.names };
    var dry = options.*;
    dry.is_dry = true;
    const answers = try run_answers.collect(io, arena, config, wanted, &dry, "run", w, ew);
    return if (answers) |all| all.steps else null;
}

/// Runs the task that is called `name`, which is one of `config`.
pub fn runTask(
    io: Io,
    gpa: Allocator,
    config: *loader.Config,
    name: []const u8,
    options: *const RunOptions,
    w: *Io.Writer,
    ew: *Io.Writer,
) !u8 {
    const group: Group = .{ .word = name, .names = &.{name} };
    return run_tasks.run(io, gpa, config, &.{group}, options, w, ew);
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
    const records = try history.readLast(io, arena, back);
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

/// Whether what runs is not plain from `names`. All know what is in a group.
fn hasPattern(names: Names) bool {
    for (names) |name| if (isPattern(name) and !isGroup(name)) return true;
    return false;
}

fn isPattern(name: []const u8) bool {
    return std.mem.findAny(u8, name, "*?") != null;
}

fn isGroup(name: []const u8) bool {
    return std.mem.endsWith(u8, name, ".*") and !isPattern(name[0 .. name.len - 2]);
}

fn namesOf(arena: Allocator, groups: []const Group) error{OutOfMemory}!Names {
    var names: std.ArrayList([]const u8) = .empty;
    for (groups) |group| try names.appendSlice(arena, group.names);
    return names.items;
}

/// The tasks that one of `words` means and that all filters let through, each of them once. Those
/// of `build.*` start together, and all others one after the other. If a word means nothing or if
/// there are none, says so and returns null.
fn choose(
    arena: Allocator,
    config: *const loader.Config,
    words: Names,
    options: *const RunOptions,
    ew: *Io.Writer,
) !?[]const Group {
    var chosen: std.StringArrayHashMapUnmanaged(void) = .empty;
    var groups: std.ArrayList(Group) = .empty;
    for (words) |word| {
        const found = if (isPattern(word))
            try findAll(arena, config, word)
        else
            &.{try findOne(arena, config, word, "run", options.use_color, ew) orelse return null};
        var names: std.ArrayList([]const u8) = .empty;
        for (found) |name| {
            if (!isWanted(config.tasks.getPtr(name).?, options)) continue;
            if (!(try chosen.getOrPut(arena, name)).found_existing) try names.append(arena, name);
        }
        if (names.items.len == 0) continue;
        if (!isGroup(word)) {
            for (names.items) |name| {
                const one = try arena.dupe([]const u8, &.{name});
                try groups.append(arena, .{ .word = name, .names = one });
            }
            continue;
        }
        const is_whole = names.items.len == found.len;
        const list = if (is_whole) word else try std.mem.join(arena, ",", names.items);
        try groups.append(arena, .{ .word = list, .names = names.items });
    }
    if (groups.items.len > 0) return groups.items;

    if (words.len == 1 and isGroup(words[0]) and !options.hasFilter()) {
        const text = "run: No tasks found in group '{s}'";
        try color.printError(ew, options.use_color, text, .{words[0][0 .. words[0].len - 2]});
    } else {
        try color.printError(ew, options.use_color, "run: No tasks match", .{});
        if (options.target != null) {
            try ew.print(" {s}", .{try std.mem.join(arena, ",", words)});
        }
    }
    for (options.tags.items) |tag| try ew.print(" --tag={s}", .{tag});
    for (options.tags_excluded.items) |tag| try ew.print(" --exclude-tag={s}", .{tag});
    if (options.folder) |folder| try ew.print(" --dir={s}", .{folder});
    try ew.writeAll("\n\n  Hint: Run 'zr list' to see available tasks and their tags\n");
    return null;
}

/// The tasks that `--skip` means. If there is none for a word, says so and returns null, because
/// the task with a mistake in its name would run.
fn namesToSkip(
    arena: Allocator,
    config: *const loader.Config,
    options: *const RunOptions,
    ew: *Io.Writer,
) !?std.ArrayList([]const u8) {
    const where = "run: --skip";
    var names: std.ArrayList([]const u8) = .empty;
    for (options.skip.items) |word| {
        if (!isPattern(word)) {
            const found = try findOne(arena, config, word, where, options.use_color, ew);
            try names.append(arena, found orelse return null);
            continue;
        }
        const found = try findAll(arena, config, word);
        if (found.len == 0) {
            try color.printError(ew, options.use_color, where ++ ": No tasks match {s}\n", .{word});
            return null;
        }
        try names.appendSlice(arena, found);
    }
    return names;
}

/// The names that fit `pattern`, sorted.
fn findAll(
    arena: Allocator,
    config: *const loader.Config,
    pattern: []const u8,
) error{OutOfMemory}!Names {
    var names: std.ArrayList([]const u8) = .empty;
    var tasks = config.tasks.keyIterator();
    while (tasks.next()) |name| {
        const fits = if (isGroup(pattern))
            std.mem.startsWith(u8, name.*, pattern[0 .. pattern.len - 1])
        else
            glob.match(pattern, name.*);
        if (fits) try names.append(arena, name.*);
    }
    std.mem.sort([]const u8, names.items, {}, stdx.isBefore);
    return names.items;
}

/// Whether the filters let `task` through.
fn isWanted(task: *const types.Task, options: *const RunOptions) bool {
    for (options.tags.items) |tag| if (!hasTag(task, tag)) return false;
    for (options.tags_excluded.items) |tag| if (hasTag(task, tag)) return false;
    const folder = std.mem.trimEnd(u8, options.folder orelse return true, "/");
    const place = task.cwd orelse "";
    if (!std.mem.startsWith(u8, place, folder)) return false;
    return place.len == folder.len or folder.len == 0 or place[folder.len] == '/';
}

fn hasTag(task: *const types.Task, tag: []const u8) bool {
    for (task.tags) |own| if (std.mem.eql(u8, own, tag)) return true;
    return false;
}

/// The task that has `word` as its name or as an alias.
fn nameOf(config: *const loader.Config, word: []const u8) ?[]const u8 {
    if (config.tasks.getKey(word)) |name| return name;
    var tasks = config.tasks.valueIterator();
    while (tasks.next()) |task| for (task.aliases) |alias| {
        if (std.mem.eql(u8, alias, word)) return task.name;
    };
    return null;
}

/// The tasks whose names, or an alias of them, start with `prefix`.
fn startingWith(
    arena: Allocator,
    config: *const loader.Config,
    prefix: []const u8,
) error{OutOfMemory}![][]const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    var tasks = config.tasks.valueIterator();
    while (tasks.next()) |task| {
        const fits = std.mem.startsWith(u8, task.name, prefix) or for (task.aliases) |alias| {
            if (std.mem.startsWith(u8, alias, prefix)) break true;
        } else false;
        if (fits) try names.append(arena, task.name);
    }
    return names.items;
}

/// The name of the task that `word` stands for: its name, an alias, or how only one task starts. If
/// there is none, says so and returns null.
pub fn findOne(
    arena: Allocator,
    config: *const loader.Config,
    word: []const u8,
    command: []const u8,
    use_color: bool,
    ew: *Io.Writer,
) !?[]const u8 {
    if (nameOf(config, word)) |name| return name;
    const names = try startingWith(arena, config, word);
    if (names.len == 1) {
        const text = "Resolved '{s}' → '{s}'\n";
        try color.printDim(ew, use_color, text, .{ word, names[0] });
        return names[0];
    }
    if (names.len > 1) {
        std.mem.sort([]const u8, names, {}, stdx.isBefore);
        const text = "{s}: Ambiguous task prefix '{s}'\n\n  Matching tasks:\n";
        try color.printError(ew, use_color, text, .{ command, word });
        for (names) |name| try ew.print("    {s}\n", .{name});
        try ew.writeAll("\n  Hint: Use a more specific prefix or full task name\n");
        return null;
    }
    try color.printError(ew, use_color, "{s}: Task '{s}' not found\n", .{ command, word });
    const all = try findAll(arena, config, "**");
    const has_any = try levenshtein.suggest(arena, ew, word, all, "");
    const hint = "\n  Hint: Run 'zr list' to see available tasks\n";
    try ew.writeAll(if (has_any) "\n" else hint);
    return null;
}

fn printNames(comptime title: []const u8, names: Names, use_color: bool, w: *Io.Writer) !void {
    try color.printBold(w, use_color, title, .{names.len});
    for (names) |name| try w.print("  - {s}\n", .{name});
    try w.writeByte('\n');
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
    var config = try common.loadConfig(io, gpa, options, ew) orelse return 1;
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
        const has_type = param.type != .string;
        if (has_type) try w.print(" ({t})", .{param.type});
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
    \\Runs a task and what it depends on, side by side if possible.
    \\
    \\Instead of one task it can be several with commas between them, `build,lint`, or a pattern,
    \\`test-*`. They run one after the other, and what they share runs once. All tasks of a group,
    \\`db.*`, start together. Parameters are `name=value`, or values in the order in which the task
    \\has them.
    \\
    \\Which tasks:
    \\  --tag=<tag>             Those with this tag. With several, those that have all of them
    \\  --exclude-tag=<tag>     Without this tag
    \\  --dir=<path>            Those that run in this folder or below
    \\  --skip=<task>           All but this one. Several with commas, or a pattern, are fine too
    \\  --only                  Without the tasks that it depends on
    \\  --retry-failed          Those that failed in the last run, or were left out for that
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
