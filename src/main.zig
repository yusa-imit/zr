const std = @import("std");
const environ = @import("util/environ.zig");
const fs_util = @import("util/fs_util.zig");
const sailor = @import("sailor");
const loader = @import("config/loader.zig");
const parser = @import("config/parser.zig");
const expr = @import("config/expr.zig");
const matrix = @import("config/matrix.zig");
const dag_mod = @import("graph/dag.zig");
const topo_sort = @import("graph/topo_sort.zig");
const graph_ascii = @import("graph/ascii.zig");
const scheduler = @import("exec/scheduler.zig");
const process = @import("exec/process.zig");
const task_output = @import("exec/task_output.zig");
const retry_strategy = @import("exec/retry_strategy.zig");
const color = @import("output/color.zig");
const progress = @import("output/progress.zig");
const filter_mod = @import("output/filter.zig");
const watch_cmd = @import("cli/watch.zig");
const cache = @import("exec/cache.zig");
const types = @import("config/types.zig");
const project = @import("cli/project.zig");
const common = @import("cli/common.zig");
const completion = @import("cli/completion.zig");
const init = @import("cli/init.zig");
const workspace = @import("cli/workspace.zig");
const history_cmd = @import("cli/history.zig");
const workflow_cmd = @import("cli/workflow.zig");
const run_command = @import("cli/run_command.zig");
const run_options = @import("cli/run_options.zig");
const commands = @import("cli/commands.zig");
const options = @import("cli/options.zig");
const list_cmd = @import("cli/list.zig");
const help_cmd = @import("cli/help.zig");
const validate_cmd = @import("cli/validate.zig");
const graph_cmd = @import("cli/graph.zig");
const cache_cmd = @import("cli/cache.zig");
const repo_cmd = @import("cli/repo.zig");
const which_cmd = @import("cli/which.zig");
const cd_cmd = @import("cli/cd.zig");
const shell_hook_cmd = @import("cli/shell_hook.zig");
const env_cmd = @import("cli/env.zig");
const export_cmd = @import("cli/export.zig");
const explain_cmd = @import("cli/explain.zig");
const affected_cmd = @import("cli/affected.zig");
const clean_cmd = @import("cli/clean.zig");
const upgrade_cmd = @import("cli/upgrade.zig");
const alias_cmd = @import("cli/alias.zig");
const status_cmd = @import("cli/status.zig");
const show_cmd = @import("cli/show.zig");
const tags_cmd = @import("cli/tags.zig");
const platform = @import("util/platform.zig");
const semver = @import("util/semver.zig");
const glob = @import("util/glob.zig");
const affected = @import("util/affected.zig");
const error_codes = @import("util/error_codes.zig");
const repos = @import("config/repos.zig");
const multirepo_git = @import("multirepo/git.zig");
const multirepo_sync = @import("multirepo/sync.zig");
const multirepo_status = @import("multirepo/status.zig");
const multirepo_order = @import("multirepo/order.zig");
const multirepo_synthetic = @import("multirepo/synthetic.zig");
const aliases = @import("config/aliases.zig");
const levenshtein = @import("util/levenshtein.zig");
const removed = @import("cli/removed.zig");
const checker = @import("upgrade/checker.zig");

/// Without a separate signal stack a stack overflow ends the process at once. With one, the
/// crash handler of Zig 0.17.1 can fault again while it unwinds and then wait for its own lock
/// forever (seen on macOS with an alias that expands to itself).
pub const std_options: std.Options = .{ .signal_stack_size = null };

// Public exports for fuzz tests and external tools
// Use different names to avoid shadowing internal const declarations
pub const config_parser = parser;

// Ensure tests in all imported modules are included in test binary
comptime {
    _ = aliases;
    _ = alias_cmd;
    _ = loader;
    _ = @import("config/removed_settings.zig");
    _ = parser;
    _ = @import("config/parser_test.zig");
    _ = @import("migrate/just.zig");
    _ = @import("migrate/make.zig");
    _ = @import("migrate/npm.zig");
    _ = @import("migrate/plan.zig");
    _ = @import("migrate/task.zig");
    _ = @import("migrate/toml.zig");
    _ = @import("migrate/yaml.zig");
    _ = @import("config/env_file.zig");
    _ = @import("config/file.zig");
    _ = @import("config/file_values.zig");
    _ = expr;
    _ = @import("config/schema.zig");
    _ = matrix;
    _ = @import("config/owned.zig");
    _ = @import("config/placeholders.zig");
    _ = @import("config/task_env.zig");
    _ = @import("cli/shell_text.zig");
    _ = dag_mod;
    _ = topo_sort;
    _ = @import("graph/task_graph.zig");
    _ = graph_ascii;
    _ = scheduler;
    _ = process;
    _ = @import("util/process_tree.zig");
    _ = @import("util/shell_words.zig");
    _ = task_output;
    _ = color;
    _ = progress;
    _ = history_cmd;
    _ = @import("watch/watcher.zig");
    _ = watch_cmd;
    _ = cache;
    _ = types;
    _ = common;
    _ = completion;
    _ = init;
    _ = workspace;
    _ = workflow_cmd;
    _ = list_cmd;
    _ = validate_cmd;
    _ = graph_cmd;
    _ = cache_cmd;
    _ = repo_cmd;
    _ = platform;
    _ = semver;
    _ = glob;
    _ = affected;
    _ = repos;
    _ = multirepo_git;
    _ = multirepo_sync;
    _ = multirepo_status;
    _ = multirepo_order;
    _ = multirepo_synthetic;
    _ = explain_cmd;
    _ = env_cmd;
    _ = export_cmd;
    _ = affected_cmd;
    _ = clean_cmd;
    _ = upgrade_cmd;
    _ = @import("upgrade/types.zig");
    _ = checker;
    _ = @import("upgrade/installer.zig");
    _ = alias_cmd;
    _ = show_cmd;
    _ = @import("util/levenshtein.zig");
    _ = removed;
}

pub fn main(process_init: std.process.Init) !void {
    platform.openStandardStreams();
    const io = process_init.io;
    var gpa = std.heap.DebugAllocator(.{}).init;
    const allocator = gpa.allocator();

    const args = try process_init.minimal.args.toSlice(process_init.arena.allocator());

    var out_buf: [8192]u8 = undefined;
    const stdout = std.Io.File.stdout();
    var out_writer = stdout.writerStreaming(io, &out_buf);

    var err_buf: [4096]u8 = undefined;
    const stderr_file = std.Io.File.stderr();
    var err_writer = stderr_file.writerStreaming(io, &err_buf);

    const use_color = color.isTty(io, stdout);
    const result = run(io, allocator, args, &out_writer.interface, &err_writer.interface, use_color);
    out_writer.interface.flush() catch {
        // The reason is in `out_writer`.
    };
    const code = codeOf(result, out_writer.err, &err_writer.interface, use_color);
    err_writer.interface.flush() catch {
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
    lost: ?std.Io.File.Writer.Error,
    ew: *std.Io.Writer,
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

/// Print unknown command error with suggestions using error code system.
fn printUnknownCommandError(
    allocator: std.mem.Allocator,
    unknown_cmd: []const u8,
    known_commands: []const []const u8,
    ew: *std.Io.Writer,
    use_color: bool,
) !void {
    // Find suggestions
    const suggestions = try levenshtein.findClosestMatches(
        allocator,
        unknown_cmd,
        known_commands,
        3, // max distance: allow up to 3 edits
        3, // max suggestions: show at most 3 alternatives
    );
    defer allocator.free(suggestions);

    // Build hint with suggestions
    var hint_buf: [512]u8 = undefined;
    var hint_stream: std.Io.Writer = .fixed(&hint_buf);
    const hint_writer = &hint_stream;

    // Detect joined-args pattern: if unknown_cmd contains spaces, argv may have been
    // concatenated. This can happen due to a macOS arm64 / Zig startup interaction
    // (see issue #100). Provide a specific diagnostic hint in this case.
    const has_space = std.mem.indexOfScalar(u8, unknown_cmd, ' ') != null;
    if (has_space) {
        try hint_writer.print("Command name contains a space — check if 'zr' is a shell\n", .{});
        try hint_writer.print("function using \"$*\" (joins args) instead of \"$@\".\n", .{});
        try hint_writer.print("Run: type zr   to inspect, or restart your shell session.", .{});
    } else if (removed.isOne(unknown_cmd)) {
        try removed.writeHint(hint_writer, unknown_cmd);
    } else if (suggestions.len > 0) {
        try hint_writer.print("Did you mean one of these?\n", .{});
        for (suggestions) |suggestion| {
            try hint_writer.print("    zr {s}\n", .{suggestion.name});
        }
        try hint_writer.print("\nOr run 'zr --help' to see all available commands.", .{});
    } else {
        try hint_writer.print("Run 'zr --help' to see all available commands.", .{});
    }

    // Create error detail (allocate message buffer because unknown_cmd is stack-local)
    var msg_buf: [256]u8 = undefined;
    const msg = try std.fmt.bufPrint(&msg_buf, "Unknown command: {s}", .{unknown_cmd});

    const err = error_codes.ErrorDetail{
        .code = .task_not_found, // Reusing task_not_found for now (command is similar to task)
        .message = msg,
        .hint = hint_stream.buffered(),
    };

    try err.print(ew, use_color);
}

const global_flags = options.global_flags;
const GlobalFlagParser = sailor.arg.Parser(&global_flags);

const GlobalFlagInfo = struct {
    long_name: []const u8,
    takes_value: bool,
    inline_value: ?[]const u8 = null,
};

/// Check if an arg token is a known global flag.
/// Returns flag info if recognized, null otherwise (passed through to subcommand).
/// Supports both `--flag value` and `--flag=value` forms for value-taking flags.
fn isGlobalFlag(arg: []const u8) ?GlobalFlagInfo {
    if (std.mem.startsWith(u8, arg, "--")) {
        const rest = arg[2..];
        const eq_pos = std.mem.indexOfScalar(u8, rest, '=');
        const name = if (eq_pos) |pos| rest[0..pos] else rest;
        inline for (global_flags) |flag| {
            if (std.mem.eql(u8, name, flag.name)) {
                if (eq_pos) |pos| {
                    if (flag.type == .bool) return null; // bool flags don't take `=value`
                    return .{ .long_name = "--" ++ flag.name, .takes_value = true, .inline_value = rest[pos + 1 ..] };
                }
                return .{ .long_name = "--" ++ flag.name, .takes_value = flag.type != .bool };
            }
        }
        return null;
    }
    if (std.mem.startsWith(u8, arg, "-") and arg.len == 2) {
        const ch = arg[1];
        inline for (global_flags) |flag| {
            if (flag.short != null and flag.short.? == ch) {
                return .{ .long_name = "--" ++ flag.name, .takes_value = flag.type != .bool };
            }
        }
        return null;
    }
    return null;
}

/// Whether `command`, written before `flag`, reads that flag itself. The global scan must then hand
/// the flag over: if it used the flag up, the command would run without it.
fn isCommandFlag(command: []const u8, flag: []const u8) bool {
    const eql = std.mem.eql;
    if (eql(u8, flag, "--affected") or eql(u8, flag, "--config")) {
        return eql(u8, command, "repo"); // `--affected [ref]`, and the path of a zr-repos.toml.
    }
    return false;
}

/// Whether `command` reads `flag` itself, because of its value or of its place.
fn isCommandValue(
    command: []const u8,
    flag: []const u8,
    value: []const u8,
    is_after_command: bool,
) bool {
    const eql = std.mem.eql;
    const is_graph = eql(u8, command, "graph");
    if (is_graph and eql(u8, flag, "--affected")) return true;
    if (!eql(u8, flag, "--format") or !is_after_command) return false;
    // Both have more formats than other commands, such as dot.
    return is_graph or
        (eql(u8, command, "repo") and !eql(u8, value, "text") and !eql(u8, value, "json"));
}

/// What a command does with the global --dry-run.
const DryRunSupport = enum {
    /// It shows a preview, or it only reads.
    global,
    /// It shows a preview, and reads `--dry-run` from its own arguments.
    own_flag,
    /// It would do the real work, so it must not start.
    none,
};

/// A command that is missing here refuses --dry-run: better no preview than one that does the work.
fn dryRunSupport(command: []const u8, subcommand: []const u8) DryRunSupport {
    const global = [_][]const u8{
        "run",     "workflow", "affected", "init",
        "list",    "graph",    "validate", "show",
        "explain", "which",    "status",   "tags",
        "help",    "man",      "env",      "export",
    };
    if (std.mem.eql(u8, command, "clean")) return .own_flag;
    for (global) |name| if (std.mem.eql(u8, command, name)) return .global;
    const is_run = std.mem.eql(u8, subcommand, "run");
    if (std.mem.eql(u8, command, "repo")) return if (is_run) .own_flag else .none;
    if (std.mem.eql(u8, command, "workspace")) {
        return if (is_run or std.mem.eql(u8, subcommand, "list")) .global else .none;
    }
    return .none;
}

/// Gives --dry-run and --affected back to a command that reads them from its own arguments. They go
/// in front of its other options: at the end, an option whose value is missing would take the flag
/// for its value. Returns what the command does with --dry-run.
fn returnCommandFlags(
    allocator: std.mem.Allocator,
    args: *std.ArrayListUnmanaged([]const u8),
    dry_run: bool,
    affected_base: ?[]const u8,
) !DryRunSupport {
    if (args.items.len < 2) return .global;
    const command = args.items[1];
    const subcommand = if (args.items.len > 2) args.items[2] else "";
    const support = dryRunSupport(command, subcommand);
    const is_repo = std.mem.eql(u8, command, "repo") and subcommand.len > 0;
    const index: usize = if (is_repo) 3 else 2;
    if (dry_run and support == .own_flag) try args.insert(allocator, index, "--dry-run");
    if (affected_base) |base| if (is_repo) {
        try args.insertSlice(allocator, index, &.{ "--affected", base });
    };
    return support;
}

/// Whether `command` has what the options for all commands ask of it. Says so if not.
fn has(
    command: []const u8,
    has_preview: bool,
    wants_json: bool,
    ew: *std.Io.Writer,
    use_color: bool,
) !bool {
    if (!has_preview) {
        const text = "{s}: this command has no preview for --dry-run, so nothing was run or " ++
            "changed\n\n  Hint: Run it without --dry-run to do it for real\n";
        try color.printError(ew, use_color, text, .{command});
        return false;
    }
    if (!wants_json) return true;
    for (commands.with_json) |name| if (std.mem.eql(u8, command, name)) return true;
    try color.printError(ew, use_color, "{s}: this command prints no JSON\n", .{command});
    return false;
}

/// Where the name of a command stands that zr does not have.
const Place = struct { args: []const []const u8, index: usize, is_dry: bool };

/// The aliases that have led to a command, the last one first.
const Trail = struct { name: []const u8, before: ?*const Trail };

/// Runs what the alias at `place` stands for. The words in front of it, all of them options, go to
/// each of its commands, and those after it to the last one.
fn runAlias(
    io: std.Io,
    gpa: std.mem.Allocator,
    place: Place,
    before: ?*const Trail,
    w: *std.Io.Writer,
    ew: *std.Io.Writer,
    use_color: bool,
) anyerror!u8 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const name = place.args[place.index];
    // It has said itself what is wrong.
    const all = aliases.load(io, arena) catch return 1;
    const text = all.get(name) orelse {
        try printUnknownCommandError(gpa, name, &commands.names, ew, use_color);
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
        const dry: []const []const u8 = if (place.is_dry) &.{"--dry-run"} else &.{};
        const after = if (number == several.len) place.args[place.index + 1 ..] else &.{};
        const parts = [_][]const []const u8{ place.args[0..place.index], dry, words, after };
        const args = try std.mem.concat(arena, []const u8, &parts);
        const code = try runAfter(io, gpa, args, &trail, w, ew, use_color);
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

fn printTrail(trail: *const Trail, w: *std.Io.Writer) std.Io.Writer.Error!void {
    if (trail.before) |before| {
        try printTrail(before, w);
        try w.writeAll(" → ");
    }
    try w.writeAll(trail.name);
}

/// Whether the command that `args` name works with a zr.toml. `init` makes one, and the commands
/// for repositories have settings of their own.
fn isInProject(args: []const []const u8) bool {
    if (args.len < 2) return true;
    if (std.mem.eql(u8, args[1], "init") or std.mem.eql(u8, args[1], "repo")) return false;
    if (args.len < 3 or !std.mem.eql(u8, args[1], "workspace")) return true;
    return !std.mem.eql(u8, args[2], "sync");
}

/// Custom error hints for missing-value global flags.
fn globalFlagHint(long_name: []const u8) []const u8 {
    if (std.mem.eql(u8, long_name, "--profile")) {
        return "--profile: missing profile name\n\n  Hint: zr --profile <name> run <task>";
    }
    if (std.mem.eql(u8, long_name, "--format")) return "--format: missing value\n\n  Hint: zr --format <text|json> <command>";
    if (std.mem.eql(u8, long_name, "--jobs")) return "--jobs: missing value\n\n  Hint: zr --jobs <N> run <task>";
    if (std.mem.eql(u8, long_name, "--config")) return "--config: missing path\n\n  Hint: zr --config <path> run <task>";
    if (std.mem.eql(u8, long_name, "--affected")) return "--affected: missing base reference\n\n  Hint: zr --affected origin/main workspace run <task>";
    if (std.mem.eql(u8, long_name, "--grep")) return "--grep: missing regex pattern\n\n  Hint: zr --grep 'error|warning' run <task>";
    if (std.mem.eql(u8, long_name, "--grep-v")) return "--grep-v: missing regex pattern\n\n  Hint: zr --grep-v 'verbose' run <task>";
    if (std.mem.eql(u8, long_name, "--highlight")) return "--highlight: missing regex pattern\n\n  Hint: zr --highlight 'TODO|FIXME' run <task>";
    if (std.mem.eql(u8, long_name, "--context")) return "--context: missing line count\n\n  Hint: zr --grep 'ERROR' --context 3 run <task>";
    return "missing flag value";
}

/// Returns the exit code.
fn run(
    io: std.Io,
    allocator: std.mem.Allocator,
    args: []const []const u8,
    w: *std.Io.Writer,
    ew: *std.Io.Writer,
    use_color: bool,
) !u8 {
    return runAfter(io, allocator, args, null, w, ew, use_color);
}

/// Runs the command that `args` name. `trail` are the aliases that have led to it.
fn runAfter(
    io: std.Io,
    allocator: std.mem.Allocator,
    args: []const []const u8,
    trail: ?*const Trail,
    w: *std.Io.Writer,
    ew: *std.Io.Writer,
    use_color: bool,
) !u8 {
    if (args.len < 2) {
        // Smart no-args behavior:
        // 1. If 'default' task exists → run it
        // 2. If single task exists → run it
        // 3. If multiple tasks → show help
        // 4. Otherwise → show help

        const config_path = try project.enter(io, allocator, null, common.CONFIG_FILE);
        defer allocator.free(config_path);
        std.Io.Dir.cwd().access(io, config_path, .{}) catch {
            // No config → show help
            try printHelp(w, use_color);
            return 0;
        };

        // Load config
        var config = (try common.loadConfig(io, allocator, config_path, null, ew, use_color)) orelse {
            // Load failed → error already printed
            return 1;
        };
        defer config.deinit();

        // Check for 'default' task
        if (config.tasks.get("default")) |_| {
            // Run default task
            const settings: run_options.RunOptions =
                .{ .config_path = config_path, .use_color = use_color };
            return run_command.runTask(io, allocator, &config, "default", &settings, w, ew);
        }

        // Count tasks
        const task_count = config.tasks.count();
        if (task_count == 0) {
            // No tasks → show help
            try printHelp(w, use_color);
            return 0;
        } else if (task_count == 1) {
            // Single task → auto-run it
            var task_it = config.tasks.iterator();
            const single_task = task_it.next().?;
            const settings: run_options.RunOptions =
                .{ .config_path = config_path, .use_color = use_color };
            const name = single_task.key_ptr.*;
            return run_command.runTask(io, allocator, &config, name, &settings, w, ew);
        } else {
            try printHelp(w, use_color);
            return 0;
        }
    }

    // Parse global flags using sailor.arg — extract known global flags from args,
    // passing through unknown flags (subcommand-specific) to remaining_args.
    var remaining_args: std.ArrayListUnmanaged([]const u8) = .empty;
    defer remaining_args.deinit(allocator);
    var global_flag_tokens: std.ArrayListUnmanaged([]const u8) = .empty;
    defer global_flag_tokens.deinit(allocator);

    // `graph` has its own --affected parsing (a git ref, positioned after the
    // subcommand) that's distinct from the global --affected used by
    // `zr --affected <ref> workspace run <task>`. Don't let the global scan
    // swallow it before graphCommand ever sees it.
    // The subcommand isn't always args[1] — global flags (e.g. `--config X`)
    // may precede it, so skip past any leading global flag/value pairs first.
    var top_level_cmd_idx: usize = 0;
    const top_level_cmd: []const u8 = blk: {
        var j: usize = 1;
        while (j < args.len) : (j += 1) {
            const a = args[j];
            if (isGlobalFlag(a)) |flag_info| {
                if (flag_info.takes_value and flag_info.inline_value == null) j += 1;
                continue;
            }
            top_level_cmd_idx = j;
            break :blk a;
        }
        break :blk "";
    };

    // Defensive normalization for joined-argv pattern (macOS arm64 / issue #100):
    // When the command contains spaces and is not a flag, the process may have received
    // multiple arguments pre-joined as one string. Split it before looking for flags in it.
    if (std.mem.indexOfScalar(u8, top_level_cmd, ' ') != null and top_level_cmd[0] != '-') {
        var words: std.ArrayList([]const u8) = .empty;
        defer words.deinit(allocator);
        var tok = std.mem.tokenizeAny(u8, top_level_cmd, " \t");
        while (tok.next()) |word| try words.append(allocator, word);
        const before = args[0..top_level_cmd_idx];
        const after = args[top_level_cmd_idx + 1 ..];
        const split = try std.mem.concat(allocator, []const u8, &.{ before, words.items, after });
        defer allocator.free(split);
        return try runAfter(io, allocator, split, trail, w, ew, use_color);
    }

    {
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (std.mem.eql(u8, arg, "--")) {
                // `--` terminates global flag parsing — everything from here on
                // (including `--` itself) is passed through untouched so that
                // e.g. `zr run task -- --verbose` doesn't get --verbose stolen
                // as a global flag instead of forwarded to the task.
                while (i < args.len) : (i += 1) {
                    try remaining_args.append(allocator, args[i]);
                }
                break;
            }
            if (isGlobalFlag(arg)) |flag_info| {
                const flag = if (flag_info.takes_value) flag_info.long_name else arg;
                if (i > top_level_cmd_idx and isCommandFlag(top_level_cmd, flag)) {
                    try remaining_args.append(allocator, flag);
                    if (flag_info.inline_value) |value| try remaining_args.append(allocator, value);
                } else if (flag_info.takes_value) {
                    const is_apart = flag_info.inline_value == null;
                    if (is_apart and i + 1 == args.len) {
                        const hints = globalFlagHint(flag_info.long_name);
                        try color.printError(ew, use_color, "{s}\n", .{hints});
                        return 1;
                    }
                    const value = flag_info.inline_value orelse args[i + 1];
                    const is_after = i > top_level_cmd_idx;
                    if (isCommandValue(top_level_cmd, flag_info.long_name, value, is_after)) {
                        try remaining_args.append(allocator, arg);
                        if (is_apart) try remaining_args.append(allocator, value);
                    } else {
                        // Emit long form for sailor (normalize short to long)
                        try global_flag_tokens.append(allocator, flag_info.long_name);
                        try global_flag_tokens.append(allocator, value);
                    }
                    if (is_apart) i += 1;
                } else {
                    try global_flag_tokens.append(allocator, flag_info.long_name);
                }
            } else {
                try remaining_args.append(allocator, arg);
            }
        }
    }

    var flag_parser = GlobalFlagParser.init(allocator);
    defer flag_parser.deinit();
    flag_parser.parse(global_flag_tokens.items) catch |err| switch (err) {
        error.InvalidValue => {
            // --jobs had a non-integer value
            try color.printError(ew, use_color,
                "--jobs: invalid value — must be a positive integer\n\n  Hint: zr --jobs 4 run <task>\n", .{});
            return 1;
        },
        else => {
            try color.printError(ew, use_color, "Invalid flag value\n", .{});
            return 1;
        },
    };

    // Extract parsed values with type-safe access
    const profile_name: ?[]const u8 = if (flag_parser.get("profile")) |v| (v.asString() catch null) else null;
    const dry_run = flag_parser.getBool("dry-run", false);
    const force_run = flag_parser.getBool("force", false);
    const no_color = flag_parser.getBool("no-color", false);
    const quiet = flag_parser.getBool("quiet", false);
    const verbose = flag_parser.getBool("verbose", false);
    const silent = flag_parser.getBool("silent", false);
    const show_env = flag_parser.getBool("show-env", false);
    const show_outputs = flag_parser.getBool("show-outputs", false);
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const given_config = if (flag_parser.get("config")) |value| try value.asString() else null;
    const config_path = if (isInProject(remaining_args.items))
        try project.enter(io, arena.allocator(), given_config, common.CONFIG_FILE)
    else
        given_config orelse common.CONFIG_FILE;
    const affected_base: ?[]const u8 = if (flag_parser.get("affected")) |v| (v.asString() catch null) else null;

    const dry_run_support =
        try returnCommandFlags(allocator, &remaining_args, dry_run, affected_base);

    // Output filtering flags
    const filter_options = filter_mod.FilterOptions{
        .grep_pattern = if (flag_parser.get("grep")) |v| (v.asString() catch null) else null,
        .grep_v_pattern = if (flag_parser.get("grep-v")) |v| (v.asString() catch null) else null,
        .highlight_pattern = if (flag_parser.get("highlight")) |v| (v.asString() catch null) else null,
        .context_lines = if (flag_parser.get("context")) |v| blk: {
            const ctx_val = v.asInt() catch 0;
            if (ctx_val < 0 or ctx_val > 100) {
                try color.printError(ew, use_color,
                    "--context: value must be between 0 and 100\n\n  Hint: zr --grep 'ERROR' --context 3 run <task>\n", .{});
                return 1;
            }
            break :blk @intCast(ctx_val);
        } else 0,
    };

    // --format: custom validation (only "json" or "text")
    const format_str = flag_parser.getString("format", "text");
    var json_output: bool = false;
    if (std.mem.eql(u8, format_str, "json")) {
        json_output = true;
    } else if (std.mem.eql(u8, format_str, "text")) {
        json_output = false;
    } else {
        try color.printError(ew, use_color,
            "--format: unknown format '{s}'\n\n  Hint: supported formats: text, json\n",
            .{format_str});
        return 1;
    }

    // --jobs: if explicitly set, must be >= 1. If not set, default to 0 (auto-detect CPU count).
    const max_jobs: u32 = if (flag_parser.get("jobs")) |v| blk: {
        const jobs_val = v.asInt() catch 0;
        if (jobs_val <= 0 or jobs_val > std.math.maxInt(u32)) {
            try color.printError(ew, use_color,
                "--jobs: value must be >= 1 (use 1 for sequential execution)\n\n  Hint: zr --jobs 4 run <task>\n", .{});
            return 1;
        }
        break :blk @intCast(jobs_val);
    } else 0;

    // Apply --no-color override.
    const effective_color = use_color and !no_color;

    // For --quiet: redirect stdout to /dev/null so non-error output is suppressed.
    // On non-Unix systems this silently falls back to normal output.
    var quiet_file_opt: ?std.Io.File = null;
    defer if (quiet_file_opt) |f| f.close(io);
    var quiet_buf: [4096]u8 = undefined;
    // quiet_writer must be a plain (non-optional) var so that &quiet_writer.interface
    // is a stable pointer into this stack frame (not into an optional wrapper).
    var quiet_writer: std.Io.File.Writer = undefined;
    const effective_w: *std.Io.Writer = blk: {
        if (quiet) {
            if (std.Io.Dir.openFileAbsolute(io, "/dev/null", .{ .mode = .write_only })) |qf| {
                quiet_file_opt = qf;
                quiet_writer = qf.writer(io, &quiet_buf);
                break :blk &quiet_writer.interface;
            } else |_| {}
        }
        break :blk w;
    };

    const effective_args: []const []const u8 = remaining_args.items;
    if (effective_args.len < 2) {
        try printHelp(effective_w, effective_color);
        return 0;
    }

    // --verbose: print a dim note after the help guard.
    if (verbose) {
        try color.printDim(effective_w, effective_color, "[verbose mode]\n", .{});
    }

    const cmd = effective_args[1];

    if (std.mem.eql(u8, cmd, "--help") or std.mem.eql(u8, cmd, "-h")) {
        try printHelp(effective_w, effective_color);
        return 0;
    }

    if (std.mem.eql(u8, cmd, "--version")) {
        try printVersion(effective_w, effective_color);
        return 0;
    }

    const run_settings: run_options.RunOptions = .{
        .config_path = config_path,
        .profile = profile_name,
        .max_jobs = max_jobs,
        .is_dry = dry_run,
        .force = force_run,
        .as_json = json_output,
        .use_color = effective_color,
        .filter = filter_options,
        .silent = silent,
        .show_env = show_env,
        .show_outputs = show_outputs,
    };

    // Neither `w/name` nor `!!` is a command or an alias.
    if (std.mem.startsWith(u8, cmd, "w/")) {
        const more = effective_args[2..];
        const words = try std.mem.concat(arena.allocator(), []const u8, &.{ &.{cmd[2..]}, more });
        const args_of_it = if (cmd.len == 2) more else words;
        return workflow_cmd.run(io, allocator, args_of_it, &run_settings, effective_w, ew);
    }
    if (std.mem.startsWith(u8, cmd, "!")) {
        const more = effective_args[2..];
        return run_command.runAgain(io, allocator, cmd, more, run_settings, effective_w, ew);
    }

    if (commands.find(cmd) == null) {
        const place: Place = .{ .args = args, .index = top_level_cmd_idx, .is_dry = dry_run };
        return runAlias(io, allocator, place, trail, w, ew, use_color);
    }

    const has_preview = !dry_run or dry_run_support != .none;
    if (!try has(cmd, has_preview, json_output, ew, effective_color)) return 1;

    const words = effective_args[2..];
    const eql = std.mem.eql;
    if (eql(u8, cmd, "help") and words.len == 0) {
        try printHelp(effective_w, effective_color);
        return 0;
    }
    if (eql(u8, cmd, "run")) {
        return run_command.run(io, allocator, words, run_settings, effective_w, ew);
    } else if (eql(u8, cmd, "watch")) {
        return watch_cmd.run(io, allocator, words, &run_settings, effective_w, ew);
    } else if (eql(u8, cmd, "workflow")) {
        return workflow_cmd.run(io, allocator, words, &run_settings, effective_w, ew);
    } else if (eql(u8, cmd, "list")) {
        return list_cmd.run(io, allocator, words, &run_settings, verbose, effective_w, ew);
    } else if (eql(u8, cmd, "help")) {
        return help_cmd.run(io, allocator, .help, words, config_path, profile_name, effective_w, ew, effective_color);
    } else if (eql(u8, cmd, "man")) {
        return help_cmd.run(io, allocator, .man, words, config_path, profile_name, effective_w, ew, effective_color);
    } else if (eql(u8, cmd, "graph")) {
        return graph_cmd.graphCommand(io, allocator, words, config_path, json_output, effective_w, ew, effective_color);
    } else if (eql(u8, cmd, "history")) {
        return history_cmd.run(io, allocator, words, json_output, effective_w, ew, effective_color);
    } else if (eql(u8, cmd, "init")) {
        return init.run(io, allocator, words, config_path, dry_run, effective_w, ew, effective_color);
    } else if (eql(u8, cmd, "validate")) {
        return validate_cmd.run(io, allocator, words, config_path, effective_w, ew, effective_color);
    } else if (eql(u8, cmd, "completion")) {
        return completion.run(io, allocator, words, effective_w, ew, effective_color);
    } else if (eql(u8, cmd, "workspace")) {
        return workspace.run(io, allocator, words, .{
            .config_path = config_path,
            .profile = profile_name,
            .is_dry = dry_run,
            .max_jobs = max_jobs,
            .as_json = json_output,
            .affected_base = affected_base,
            .use_color = effective_color,
        }, effective_w, ew);
    } else if (eql(u8, cmd, "cache")) {
        return cache_cmd.cmdCache(io, allocator, words, config_path, json_output, effective_w, ew, effective_color);
    } else if (eql(u8, cmd, "repo")) {
        return repo_cmd.cmdRepo(io, allocator, words, .{
            .config = given_config,
            .max_jobs = max_jobs,
            .as_json = json_output,
            .use_color = effective_color,
        }, effective_w, ew);
    } else if (eql(u8, cmd, "version")) {
        if (words.len > 0 and !options.isHelp(words[0])) {
            const text = "version: '{s}': it only shows the version of zr since 2.0.0\n\n" ++
                "  Hint: zr 1.114.0 is the last version that can raise the one of a package\n";
            try color.printError(ew, effective_color, text, .{words[0]});
            return 1;
        }
        try printVersion(effective_w, effective_color);
        return 0;
    } else if (eql(u8, cmd, "cd")) {
        return cd_cmd.run(io, allocator, words, config_path, effective_w, ew, effective_color);
    } else if (eql(u8, cmd, "shell-hook")) {
        return shell_hook_cmd.cmdShellHook(allocator, words, effective_w, ew, effective_color);
    } else if (eql(u8, cmd, "env")) {
        return env_cmd.cmdEnv(.of(io, allocator, &run_settings, effective_w, ew), words);
    } else if (eql(u8, cmd, "export")) {
        return export_cmd.cmdExport(.of(io, allocator, &run_settings, effective_w, ew), words);
    } else if (eql(u8, cmd, "affected")) {
        return affected_cmd.cmdAffected(io, allocator, words, profile_name, dry_run, max_jobs, config_path, json_output, effective_w, ew, effective_color);
    } else if (eql(u8, cmd, "clean")) {
        return clean_cmd.cmdClean(io, allocator, words, effective_w, ew, effective_color);
    } else if (eql(u8, cmd, "upgrade")) {
        return upgrade_cmd.cmdUpgrade(io, allocator, words, verbose, effective_w, ew, effective_color);
    } else if (eql(u8, cmd, "alias")) {
        return alias_cmd.cmdAlias(io, allocator, words, effective_w, ew, effective_color);
    } else if (eql(u8, cmd, "show")) {
        return show_cmd.run(io, allocator, words, config_path, effective_w, ew, effective_color);
    } else if (eql(u8, cmd, "explain")) {
        return explain_cmd.cmdExplain(io, allocator, words, config_path, json_output, effective_w, ew, effective_color);
    } else if (eql(u8, cmd, "tags")) {
        return tags_cmd.cmdTags(io, allocator, words, config_path, json_output, effective_w, ew, effective_color);
    } else if (eql(u8, cmd, "status")) {
        return status_cmd.cmdStatus(io, allocator, words, config_path, json_output, effective_w, ew, effective_color);
    } else if (eql(u8, cmd, "which")) {
        return which_cmd.cmdWhich(io, allocator, words, config_path, effective_w, ew, effective_color);
    }

    // This should never be reached due to alias expansion logic above
    unreachable;
}

fn printVersion(w: *std.Io.Writer, use_color: bool) !void {
    try color.printBold(w, use_color, "zr v" ++ checker.CURRENT_VERSION, .{});
    try w.print("\n", .{});
}

fn printHelp(w: *std.Io.Writer, use_color: bool) !void {
    try color.printBold(w, use_color, "zr v" ++ checker.CURRENT_VERSION, .{});
    try w.print(" - Zig Task Runner\n\n", .{});
    try color.printBold(w, use_color, "Usage:\n", .{});
    try w.print("  zr [options] <command> [arguments]\n\n", .{});
    try color.printBold(w, use_color, "Commands:\n", .{});
    try w.print("  run <task|pattern>     Run a task and its dependencies\n", .{});
    try w.print("    --tag=TAG            Filter tasks by tag (repeatable, AND logic)\n", .{});
    try w.print("    --exclude-tag=TAG    Exclude tasks with tag (repeatable)\n", .{});
    try w.print("    --dir=PATH           Filter tasks by working directory prefix\n", .{});
    try w.print("    --skip=TASK          Skip specific tasks (repeatable, comma-separated)\n", .{});
    try w.print("    --only               Run only the specified task(s) without their dependencies\n", .{});
    try w.print("    --notify             Enable desktop notifications for all tasks\n", .{});
    try w.print("    --fail-fast          Stop on first task failure (default: continue)\n", .{});
    try w.print("  watch <task> [path...] Watch files and auto-run task on changes\n", .{});
    try w.print("  workflow <name>        Run a workflow by name\n", .{});
    try w.print("  list [pattern] [--tree] [--tags=TAG,...]  List tasks (filters: pattern, tags; --tree for dependency tree)\n", .{});
    try w.print("  which <task>           Show where a task is defined\n", .{});
    try w.print("  graph [--ascii]        Show task dependency graph (--ascii for tree view)\n", .{});
    try w.print("  history [stats|clear]  Show recent run history; stats for aggregates, clear to delete\n", .{});
    try w.print("  workspace list         List workspace member directories\n", .{});
    try w.print("  workspace run <task>   Run a task across all workspace members\n", .{});
    try w.print("  workspace sync         Build synthetic workspace from multi-repo\n", .{});
    try w.print("  affected <task>        Run task on affected workspace members\n", .{});
    try w.print("  cache clear            Clear all cached task results\n", .{});
    try w.print("  cache status           Show cache statistics\n", .{});
    try w.print("  clean [OPTIONS]        Clean zr data (cache, history, toolchains, plugins)\n", .{});
    try w.print("  init                   Scaffold a new zr.toml in the current directory\n", .{});
    try w.print("    --detect             Auto-detect project languages and generate tasks\n", .{});
    try w.print("    --from-npm           Migrate from package.json scripts\n", .{});
    try w.print("    --from-make          Migrate from Makefile\n", .{});
    try w.print("    --from-just          Migrate from justfile\n", .{});
    try w.print("    --from-task          Migrate from Taskfile.yml\n", .{});
    try w.print("    --dry-run            Preview migration without creating files\n", .{});
    try w.print("  validate               Validate zr.toml configuration file\n", .{});
    try w.print("  completion <shell>     Print shell completion script (bash|zsh|fish|powershell)\n", .{});
    try w.print("  repo sync              Sync all multi-repo repositories\n", .{});
    try w.print("  repo status            Show git status of all repositories\n", .{});
    try w.print("  version                Show the version of zr\n", .{});
    try w.print("  cd <member>            Print path to workspace member (for shell integration)\n", .{});
    try w.print("  env [OPTIONS]          Display environment variables for tasks\n", .{});
    try w.print("  export [OPTIONS]       Export env vars in shell-sourceable format\n", .{});
    try w.print("  upgrade [OPTIONS]      Upgrade zr to the latest version\n", .{});
    try w.print("  alias <subcommand>     Manage command aliases (add|list|remove|show)\n", .{});
    try w.print("  show <task>            Display detailed information about a task\n", .{});
    try w.print("  explain <task>         Show execution plan and dependency chain for a task\n", .{});
    try w.print("    --tree               Display dependency tree visually\n", .{});
    try w.print("    --json               Output execution plan as JSON\n", .{});
    try w.print("  tags [<tag>]           List all tags (or tasks for a specific tag)\n", .{});
    try w.print("    --sort=count         Sort by task count (default: alphabetical)\n", .{});
    try w.print("    --json               Output as JSON\n", .{});
    try w.print("  help <task>            Show rich formatted help for a task\n", .{});
    try w.print("  man <task>             Show man-page style documentation for a task\n", .{});
    try w.print("  <alias>                Run a user-defined alias (e.g., 'zr dev' if 'dev' is defined)\n\n", .{});
    try color.printBold(w, use_color, "Options:\n", .{});
    try w.print("  --help, -h            Show this help message\n", .{});
    try w.print("  --version             Show version information\n", .{});
    try w.print("  --profile, -p <name>  Activate a named profile (overrides env/task settings)\n", .{});
    try w.print("  --dry-run, -n         Show what a command would do; one without a preview refuses\n", .{});
    try w.print("  --jobs, -j <N>        Max parallel tasks (default: CPU count)\n", .{});
    try w.print("  --no-color            Disable color output\n", .{});
    try w.print("  --quiet, -q           Suppress non-error output\n", .{});
    try w.print("  --verbose, -v         Verbose output\n", .{});
    try w.print("  --config <path>       Config file path (default: zr.toml)\n", .{});
    try w.print("  --format, -f <fmt>    Output format: text (default) or json\n", .{});
    try w.print("  --affected <ref>      Run only affected workspace members (e.g., origin/main)\n\n", .{});
    try color.printDim(w, use_color, "Config file: zr.toml (in current directory)\n", .{});
    try color.printDim(w, use_color, "Profile env: ZR_PROFILE=<name> (alternative to --profile)\n", .{});
}

test "basic functionality - program structure" {
    const io = std.testing.io;
    // Verify main module compiles successfully and exports expected functions
    const allocator = std.testing.allocator;

    // Test that run function signature is correct
    const null_file = try std.Io.Dir.openFileAbsolute(io, "/dev/null", .{ .mode = .write_only });
    defer null_file.close(io);

    var buf: [4096]u8 = undefined;
    var writer = null_file.writer(io, &buf);

    // Verify help text can be printed (basic smoke test)
    try printHelp(&writer.interface, false);

    // Verify we can call run with minimal args (should show help)
    const args = [_][]const u8{"zr"};
    const exit_code = try run(io, allocator, &args, &writer.interface, &writer.interface, true);
    try std.testing.expectEqual(@as(u8, 0), exit_code);
}

test "--no-color and --jobs are consumed before command dispatch" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    // Open /dev/null for discard writer
    const null_file = try std.Io.Dir.openFileAbsolute(io, "/dev/null", .{ .mode = .write_only });
    defer null_file.close(io);

    var out_buf: [4096]u8 = undefined;
    var err_buf: [4096]u8 = undefined;
    var out_w = null_file.writer(io, &out_buf);
    var err_w = null_file.writer(io, &err_buf);

    // With only flags and no command after them, should print help (exit 0),
    // not "Unknown command: --no-color".
    const fake_args = [_][]const u8{ "zr", "--no-color", "--jobs", "4" };
    const code = try run(io, allocator, &fake_args, &out_w.interface, &err_w.interface, true);
    try std.testing.expectEqual(@as(u8, 0), code);
}

test "--quiet flag is parsed and does not crash" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const null_file = try std.Io.Dir.openFileAbsolute(io, "/dev/null", .{ .mode = .write_only });
    defer null_file.close(io);

    var out_buf: [4096]u8 = undefined;
    var err_buf: [4096]u8 = undefined;
    var out_w = null_file.writer(io, &out_buf);
    var err_w = null_file.writer(io, &err_buf);

    // --quiet with no command prints help (exit 0).
    const fake_args = [_][]const u8{ "zr", "--quiet" };
    const code = try run(io, allocator, &fake_args, &out_w.interface, &err_w.interface, true);
    try std.testing.expectEqual(@as(u8, 0), code);
}

test "--verbose flag is parsed and does not crash" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const null_file = try std.Io.Dir.openFileAbsolute(io, "/dev/null", .{ .mode = .write_only });
    defer null_file.close(io);

    var out_buf: [4096]u8 = undefined;
    var err_buf: [4096]u8 = undefined;
    var out_w = null_file.writer(io, &out_buf);
    var err_w = null_file.writer(io, &err_buf);

    // --verbose with no command prints help (exit 0).
    const fake_args = [_][]const u8{ "zr", "--verbose" };
    const code = try run(io, allocator, &fake_args, &out_w.interface, &err_w.interface, false);
    try std.testing.expectEqual(@as(u8, 0), code);
}

test "--version flag prints version and exits successfully" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const null_file = try std.Io.Dir.openFileAbsolute(io, "/dev/null", .{ .mode = .write_only });
    defer null_file.close(io);

    var out_buf: [4096]u8 = undefined;
    var err_buf: [4096]u8 = undefined;
    var out_w = null_file.writer(io, &out_buf);
    var err_w = null_file.writer(io, &err_buf);

    // --version should print version info and exit 0.
    const fake_args = [_][]const u8{ "zr", "--version" };
    const code = try run(io, allocator, &fake_args, &out_w.interface, &err_w.interface, false);
    try std.testing.expectEqual(@as(u8, 0), code);
}

test "--config flag missing value returns error" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const null_file = try std.Io.Dir.openFileAbsolute(io, "/dev/null", .{ .mode = .write_only });
    defer null_file.close(io);

    var out_buf: [4096]u8 = undefined;
    var err_buf: [4096]u8 = undefined;
    var out_w = null_file.writer(io, &out_buf);
    var err_w = null_file.writer(io, &err_buf);

    // --config without a value should return exit code 1.
    const fake_args = [_][]const u8{ "zr", "--config" };
    const code = try run(io, allocator, &fake_args, &out_w.interface, &err_w.interface, false);
    try std.testing.expectEqual(@as(u8, 1), code);
}

test "--jobs with invalid value returns error" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const null_file = try std.Io.Dir.openFileAbsolute(io, "/dev/null", .{ .mode = .write_only });
    defer null_file.close(io);

    var out_buf: [4096]u8 = undefined;
    var err_buf: [4096]u8 = undefined;
    var out_w = null_file.writer(io, &out_buf);
    var err_w = null_file.writer(io, &err_buf);

    // --jobs with non-numeric value should return exit code 1.
    const fake_args = [_][]const u8{ "zr", "--jobs", "notanumber" };
    const code = try run(io, allocator, &fake_args, &out_w.interface, &err_w.interface, false);
    try std.testing.expectEqual(@as(u8, 1), code);
}

test "--format json is parsed and does not crash" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const null_file = try std.Io.Dir.openFileAbsolute(io, "/dev/null", .{ .mode = .write_only });
    defer null_file.close(io);

    var out_buf: [4096]u8 = undefined;
    var err_buf: [4096]u8 = undefined;
    var out_w = null_file.writer(io, &out_buf);
    var err_w = null_file.writer(io, &err_buf);

    // --format json with no command prints help (exit 0).
    const fake_args = [_][]const u8{ "zr", "--format", "json" };
    const code = try run(io, allocator, &fake_args, &out_w.interface, &err_w.interface, false);
    try std.testing.expectEqual(@as(u8, 0), code);
}

test "--format text is parsed and does not crash" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const null_file = try std.Io.Dir.openFileAbsolute(io, "/dev/null", .{ .mode = .write_only });
    defer null_file.close(io);

    var out_buf: [4096]u8 = undefined;
    var err_buf: [4096]u8 = undefined;
    var out_w = null_file.writer(io, &out_buf);
    var err_w = null_file.writer(io, &err_buf);

    const fake_args = [_][]const u8{ "zr", "--format", "text" };
    const code = try run(io, allocator, &fake_args, &out_w.interface, &err_w.interface, false);
    try std.testing.expectEqual(@as(u8, 0), code);
}

test "--format unknown value returns error" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const null_file = try std.Io.Dir.openFileAbsolute(io, "/dev/null", .{ .mode = .write_only });
    defer null_file.close(io);

    var out_buf: [4096]u8 = undefined;
    var err_buf: [4096]u8 = undefined;
    var out_w = null_file.writer(io, &out_buf);
    var err_w = null_file.writer(io, &err_buf);

    const fake_args = [_][]const u8{ "zr", "--format", "yaml" };
    const code = try run(io, allocator, &fake_args, &out_w.interface, &err_w.interface, false);
    try std.testing.expectEqual(@as(u8, 1), code);
}

test "--format missing value returns error" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const null_file = try std.Io.Dir.openFileAbsolute(io, "/dev/null", .{ .mode = .write_only });
    defer null_file.close(io);

    var out_buf: [4096]u8 = undefined;
    var err_buf: [4096]u8 = undefined;
    var out_w = null_file.writer(io, &out_buf);
    var err_w = null_file.writer(io, &err_buf);

    const fake_args = [_][]const u8{ "zr", "--format" };
    const code = try run(io, allocator, &fake_args, &out_w.interface, &err_w.interface, false);
    try std.testing.expectEqual(@as(u8, 1), code);
}

test "writeJsonString escapes special characters" {
    var buf: [4096]u8 = undefined;
    var stream: std.Io.Writer = .fixed(&buf);
    const writer = &stream;

    // Test basic string
    try common.writeJsonString(writer, "hello world");
    try std.testing.expectEqualStrings("\"hello world\"", stream.buffered());

    // Test quotes
    stream.end = 0;
    try common.writeJsonString(writer, "with \"quotes\"");
    try std.testing.expectEqualStrings("\"with \\\"quotes\\\"\"", stream.buffered());

    // Test newline
    stream.end = 0;
    try common.writeJsonString(writer, "with\nnewline");
    try std.testing.expectEqualStrings("\"with\\nnewline\"", stream.buffered());

    // Test backslash
    stream.end = 0;
    try common.writeJsonString(writer, "with\\backslash");
    try std.testing.expectEqualStrings("\"with\\\\backslash\"", stream.buffered());
}

test "cmdList --format json returns valid JSON with tasks field" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const null_file = try std.Io.Dir.openFileAbsolute(io, "/dev/null", .{ .mode = .write_only });
    defer null_file.close(io);

    var out_buf: [4096]u8 = undefined;
    var err_buf: [4096]u8 = undefined;
    var out_w = null_file.writer(io, &out_buf);
    var err_w = null_file.writer(io, &err_buf);

    // Without a real config file this succeeds with empty task list.
    // This test verifies flag parsing works and the command doesn't crash/panic.
    const fake_args = [_][]const u8{ "zr", "--format", "json", "list" };
    const code = try run(io, allocator, &fake_args, &out_w.interface, &err_w.interface, false);
    // Exit 0 expected (command succeeds even without zr.toml, shows empty list)
    try std.testing.expectEqual(@as(u8, 0), code);
}

test "workspace command: missing subcommand returns error" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const null_file = try std.Io.Dir.openFileAbsolute(io, "/dev/null", .{ .mode = .write_only });
    defer null_file.close(io);

    var out_buf: [4096]u8 = undefined;
    var err_buf: [4096]u8 = undefined;
    var out_w = null_file.writer(io, &out_buf);
    var err_w = null_file.writer(io, &err_buf);

    // "workspace" with unknown subcommand returns 1
    const fake_args = [_][]const u8{ "zr", "workspace", "unknown" };
    const code = try run(io, allocator, &fake_args, &out_w.interface, &err_w.interface, false);
    try std.testing.expectEqual(@as(u8, 1), code);
}

test "workspace command: run missing task name returns error" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const null_file = try std.Io.Dir.openFileAbsolute(io, "/dev/null", .{ .mode = .write_only });
    defer null_file.close(io);

    var out_buf: [4096]u8 = undefined;
    var err_buf: [4096]u8 = undefined;
    var out_w = null_file.writer(io, &out_buf);
    var err_w = null_file.writer(io, &err_buf);

    // "workspace run" without task name returns 1
    const fake_args = [_][]const u8{ "zr", "workspace", "run" };
    const code = try run(io, allocator, &fake_args, &out_w.interface, &err_w.interface, false);
    try std.testing.expectEqual(@as(u8, 1), code);
}
