//! zr, a task runner. Finds out which command its arguments name, and starts it.

const std = @import("std");
const sailor = @import("sailor");
const aliases = @import("config/aliases.zig");
const color = @import("output/color.zig");
const commands = @import("cli/commands.zig");
const common = @import("cli/common.zig");
const global_options = @import("cli/global_options.zig");
const similar_names = @import("util/similar_names.zig");
const options = @import("cli/options.zig");
const overview = @import("cli/overview.zig");
const platform = @import("util/platform.zig");
const project = @import("cli/project.zig");
const removed = @import("cli/removed.zig");
const run_command = @import("cli/run_command.zig");
const workflow = @import("cli/workflow.zig");
const RunOptions = @import("cli/run_options.zig").RunOptions;

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Texts = []const []const u8;

/// Without a separate signal stack a stack overflow ends the process at once. With one, the
/// crash handler of Zig 0.17.1 can fault again while it unwinds and then wait for its own lock
/// forever (seen on macOS with an alias that expands to itself).
pub const std_options: std.Options = .{ .signal_stack_size = null };

pub const config_parser = @import("config/parser.zig");

pub fn main(process_init: std.process.Init) !void {
    platform.openStandardStreams();
    const io = process_init.io;
    var gpa = std.heap.DebugAllocator(.{}).init;
    const args = try process_init.minimal.args.toSlice(process_init.arena.allocator());

    var out_buffer: [8192]u8 = undefined;
    const stdout = Io.File.stdout();
    var out = stdout.writerStreaming(io, &out_buffer);
    var err_buffer: [4096]u8 = undefined;
    var err = Io.File.stderr().writerStreaming(io, &err_buffer);
    const w = &out.interface;
    const ew = &err.interface;

    const level = try sailor.color.ColorLevel.detect(process_init.environ_map, io);
    const use_color = level != .none;
    const result = run(io, gpa.allocator(), args[@min(1, args.len)..], null, w, ew, use_color);
    w.flush() catch {
        // The reason is in `out`.
    };
    const code = codeOf(result, out.err, ew, use_color);
    ew.flush() catch {
        // Nobody is left to tell.
    };
    _ = gpa.deinit();
    if (code != 0) std.process.exit(code);
}

/// What a shell shows for a program that a closed pipe has ended. This is not always how zr ends
/// then: a task that failed is more important.
const EXIT_CODE_OF_CLOSED_PIPE = 141;

/// The exit code of zr. Says so if it could not do its work, or if its output is lost.
fn codeOf(
    result: anyerror!u8,
    lost: ?Io.File.Writer.Error,
    ew: *Io.Writer,
    use_color: bool,
) u8 {
    const code = result catch 0;
    if (code != 0) return code;
    const printed = if (lost) |err| switch (err) {
        error.BrokenPipe => return EXIT_CODE_OF_CLOSED_PIPE,
        else => color.printError(ew, use_color, "zr: can't write the output: {t}\n", .{err}),
    } else if (result) |_| {
        return 0;
    } else |err| color.printError(ew, use_color, "zr: {t}\n", .{err});
    printed catch {
        // Nobody is left to tell.
    };
    return 1;
}

/// The aliases that have led to a command, the last one first.
const Trail = struct { name: []const u8, before: ?*const Trail };

/// Runs the command that `args` name, and returns its exit code.
fn run(
    io: Io,
    gpa: Allocator,
    args: Texts,
    trail: ?*const Trail,
    stdout: *Io.Writer,
    ew: *Io.Writer,
    use_color: bool,
) anyerror!u8 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const given = try global_options.read(arena, args, use_color, ew) orelse return 1;
    var nothing: Io.Writer.Discarding = .init(&.{});
    const w = if (given.is_quiet) &nothing.writer else stdout;
    var settings = given.settings;

    const name = if (given.words.len > 0) given.words[0] else "";
    if (options.isHelp(name)) {
        try overview.print(w, settings.use_color);
        return 0;
    }
    if (std.mem.eql(u8, name, "--version")) {
        try overview.printVersion(w, settings.use_color);
        return 0;
    }
    const words = given.words[@min(1, given.words.len)..];
    const command = commands.get(name);
    if (!try fits(command orelse meantBy(name), words, &settings, ew)) return 1;
    const is_outside = if (command) |known| known.is_outside.have(words) else false;
    settings.config_path = if (is_outside)
        settings.given_config orelse common.CONFIG_FILE
    else
        try project.enter(io, arena, settings.given_config, common.CONFIG_FILE);

    if (command) |known| return known.run(io, gpa, words, &settings, w, ew);
    if (name.len == 0) return runDefault(io, gpa, &settings, w, ew);
    // Neither `w/name` nor `!!` is a command or an alias.
    if (std.mem.cutPrefix(u8, name, "w/")) |flow| {
        const all = try std.mem.concat(arena, []const u8, &.{ &.{flow}, words });
        return workflow.run(io, gpa, if (flow.len > 0) all else words, &settings, w, ew);
    }
    if (name[0] == '!') return run_command.runAgain(io, gpa, name, words, settings, w, ew);
    return runAlias(io, gpa, name, &given, trail, stdout, ew);
}

/// The command that `name` is short for. Null if it can be an alias, whose commands are asked
/// themselves whether the options fit.
fn meantBy(name: []const u8) ?*const commands.Command {
    if (std.mem.startsWith(u8, name, "w/")) return commands.get("workflow");
    return if (name.len == 0 or name[0] == '!') commands.get("run") else null;
}

/// Whether the options for all commands mean something to `command`. Says so if one does not.
fn fits(
    command: ?*const commands.Command,
    words: Texts,
    settings: *const RunOptions,
    ew: *Io.Writer,
) !bool {
    const known = command orelse return true;
    const use_color = settings.use_color;
    if (settings.affected != null and !known.has_members) {
        const text = "{s}: --affected is for workspaces and repositories\n\n" ++
            "  Hint: zr --affected origin/main workspace run <task>\n";
        try color.printError(ew, use_color, text, .{known.name});
        return false;
    }
    if (settings.is_dry and !known.has_preview.have(words)) {
        const text = "{s}: this command has no preview for --dry-run, so nothing was run or " ++
            "changed\n\n  Hint: Run it without --dry-run to do it for real\n";
        try color.printError(ew, use_color, text, .{known.name});
        return false;
    }
    if (settings.as_json and !known.has_json) {
        try color.printError(ew, use_color, "{s}: this command prints no JSON\n", .{known.name});
        return false;
    }
    return true;
}

/// `zr` alone: runs the task `default`, or the only one that there is.
fn runDefault(
    io: Io,
    gpa: Allocator,
    settings: *const RunOptions,
    w: *Io.Writer,
    ew: *Io.Writer,
) !u8 {
    const path = settings.config_path;
    const use_color = settings.use_color;
    const has_none = if (Io.Dir.cwd().access(io, path, .{})) |_| false else |_| true;
    if (has_none and settings.given_config == null) {
        try overview.print(w, use_color);
        return 0;
    }
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var config = try common.loadConfig(io, arena.allocator(), settings, ew) orelse return 1;
    const tasks = &config.tasks;
    var names = tasks.keyIterator();
    const name = if (tasks.count() == 1) names.next().?.* else "default";
    if (tasks.contains(name)) return run_command.runTask(io, gpa, &config, name, settings, w, ew);
    try overview.print(w, use_color);
    return 0;
}

/// Runs what the alias called `name` stands for. The options in front of it go to each of its
/// commands, and all after it to the last one.
fn runAlias(
    io: Io,
    gpa: Allocator,
    name: []const u8,
    given: *const global_options.Given,
    before: ?*const Trail,
    w: *Io.Writer,
    ew: *Io.Writer,
) anyerror!u8 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const use_color = given.settings.use_color;
    // It has said itself what is wrong.
    const all = aliases.load(io, arena) catch return 1;
    const text = all.get(name) orelse {
        try printUnknown(arena, name, ew, use_color);
        return 1;
    };
    const trail: Trail = .{ .name = name, .before = before };
    if (isCircle(&trail)) {
        try color.printError(ew, use_color, "alias: a circle: ", .{});
        try printTrail(&trail, ew);
        try ew.writeAll("\n");
        return 1;
    }
    const several = aliases.split(arena, text) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.EmptyCommand, error.UnclosedQuote => {
            try color.printError(ew, use_color, "alias: can't read '{s}': {s}\n", .{ name, text });
            return 1;
        },
    };
    for (several, 1..) |words, number| {
        // Repeated in front, because `words` can hold a `--` that would hand it to the task.
        const dry: Texts = if (given.settings.is_dry) &.{"--dry-run"} else &.{};
        const after = if (number == several.len) given.after else &.{};
        const args = try std.mem.concat(arena, []const u8, &.{ given.before, dry, words, after });
        const code = try run(io, gpa, args, &trail, w, ew, use_color);
        if (code != 0) return code;
    }
    return 0;
}

fn isCircle(trail: *const Trail) bool {
    var before = trail.before;
    while (before) |one| : (before = one.before) {
        if (std.mem.eql(u8, one.name, trail.name)) return true;
    }
    return false;
}

fn printTrail(trail: *const Trail, w: *Io.Writer) Io.Writer.Error!void {
    if (trail.before) |before| {
        try printTrail(before, w);
        try w.writeAll(" → ");
    }
    try w.writeAll(trail.name);
}

/// Says that there is no command called `name`, and which one could be meant.
fn printUnknown(arena: Allocator, name: []const u8, ew: *Io.Writer, use_color: bool) !void {
    if (name[0] == '-') {
        const text = "Unknown option: {s}\n\n  Hint: zr --help shows the options of all commands\n";
        return color.printError(ew, use_color, text, .{name});
    }
    try color.printError(ew, use_color, "Unknown command: {s}\n", .{name});
    if (removed.isOne(name)) return removed.writeHint(ew, name);
    _ = try similar_names.suggest(arena, ew, name, &commands.names, "zr ");
    try ew.writeAll("\n  Hint: zr --help shows all commands\n");
}

// The tests of these files run with those of zr.
test {
    _ = @import("cli/affected.zig");
    _ = @import("cli/alias.zig");
    _ = @import("cli/cache.zig");
    _ = @import("cli/cd.zig");
    _ = @import("cli/clean.zig");
    _ = @import("cli/commands.zig");
    _ = @import("cli/common.zig");
    _ = @import("cli/completion.zig");
    _ = @import("cli/env.zig");
    _ = @import("cli/explain.zig");
    _ = @import("cli/export.zig");
    _ = @import("cli/global_options.zig");
    _ = @import("cli/graph.zig");
    _ = @import("cli/history.zig");
    _ = @import("cli/init.zig");
    _ = @import("cli/list.zig");
    _ = @import("cli/members.zig");
    _ = @import("cli/options.zig");
    _ = @import("cli/overview.zig");
    _ = @import("cli/project.zig");
    _ = @import("cli/removed.zig");
    _ = @import("cli/repo.zig");
    _ = @import("cli/run_command.zig");
    _ = @import("cli/run_options.zig");
    _ = @import("cli/shell_hook.zig");
    _ = @import("cli/shell_text.zig");
    _ = @import("cli/show.zig");
    _ = @import("cli/status.zig");
    _ = @import("cli/tags.zig");
    _ = @import("cli/upgrade.zig");
    _ = @import("cli/validate.zig");
    _ = @import("cli/watch.zig");
    _ = @import("cli/which.zig");
    _ = @import("cli/workflow.zig");
    _ = @import("cli/workspace.zig");
    _ = @import("config/aliases.zig");
    _ = @import("config/env_file.zig");
    _ = @import("config/expr.zig");
    _ = @import("config/file.zig");
    _ = @import("config/file_values.zig");
    _ = @import("config/loader.zig");
    _ = @import("config/matrix.zig");
    _ = @import("config/owned.zig");
    _ = @import("config/parser.zig");
    _ = @import("config/parser_test.zig");
    _ = @import("config/placeholders.zig");
    _ = @import("config/removed_settings.zig");
    _ = @import("config/repos.zig");
    _ = @import("config/retry.zig");
    _ = @import("config/schema.zig");
    _ = @import("config/task_env.zig");
    _ = @import("config/types.zig");
    _ = @import("exec/cache.zig");
    _ = @import("exec/plan.zig");
    _ = @import("exec/process.zig");
    _ = @import("exec/scheduler.zig");
    _ = @import("exec/task_output.zig");
    _ = @import("graph/drawing.zig");
    _ = @import("graph/needs.zig");
    _ = @import("graph/task_graph.zig");
    _ = @import("migrate/just.zig");
    _ = @import("migrate/make.zig");
    _ = @import("migrate/npm.zig");
    _ = @import("migrate/plan.zig");
    _ = @import("migrate/task.zig");
    _ = @import("migrate/toml.zig");
    _ = @import("migrate/yaml.zig");
    _ = @import("multirepo/git.zig");
    _ = @import("multirepo/order.zig");
    _ = @import("multirepo/status.zig");
    _ = @import("multirepo/sync.zig");
    _ = @import("multirepo/synthetic.zig");
    _ = @import("output/color.zig");
    _ = @import("output/columns.zig");
    _ = @import("output/filter.zig");
    _ = @import("output/progress.zig");
    _ = @import("upgrade/checker.zig");
    _ = @import("upgrade/installer.zig");
    _ = @import("upgrade/types.zig");
    _ = @import("util/environ.zig");
    _ = @import("util/fs_util.zig");
    _ = @import("util/glob.zig");
    _ = @import("util/similar_names.zig");
    _ = @import("util/platform.zig");
    _ = @import("util/process_tree.zig");
    _ = @import("util/semver.zig");
    _ = @import("util/shell_words.zig");
    _ = @import("watch/watcher.zig");
}
