const std = @import("std");
const environ = @import("util/environ.zig");
const fs_util = @import("util/fs_util.zig");
const sailor = @import("sailor");
const loader = @import("config/loader.zig");
const parser = @import("config/parser.zig");
const expr = @import("config/expr.zig");
const expr_diagnostics = @import("config/expr_diagnostics.zig");
const matrix = @import("config/matrix.zig");
const dag_mod = @import("graph/dag.zig");
const topo_sort = @import("graph/topo_sort.zig");
const graph_ascii = @import("graph/ascii.zig");
const scheduler = @import("exec/scheduler.zig");
const process = @import("exec/process.zig");
const notification = @import("exec/notification.zig");
const task_output = @import("exec/task_output.zig");
const retry_strategy = @import("exec/retry_strategy.zig");
const color = @import("output/color.zig");
const progress = @import("output/progress.zig");
const filter_mod = @import("output/filter.zig");
const history = @import("history/store.zig");
const watcher = @import("watch/watcher.zig");
const debounce = @import("watch/debounce.zig");
const cache = @import("exec/cache.zig");
const types = @import("config/types.zig");
const toml_highlight = @import("config/toml_highlight.zig");
const error_display = @import("config/error_display.zig");
const project = @import("cli/project.zig");
const common = @import("cli/common.zig");
const completion = @import("cli/completion.zig");
const init = @import("cli/init.zig");
const workspace = @import("cli/workspace.zig");
const run_cmd = @import("cli/run.zig");
const run_command = @import("cli/run_command.zig");
const run_options = @import("cli/run_options.zig");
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
const abbreviations = @import("cli/abbreviations.zig");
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
pub const config_expr = expr;
pub const config_parser = parser;

// Ensure tests in all imported modules are included in test binary
comptime {
    _ = aliases;
    _ = alias_cmd;
    _ = loader;
    _ = @import("config/removed_settings.zig");
    _ = parser;
    _ = @import("config/parser_test.zig");
    _ = @import("migrate/toml.zig");
    _ = @import("config/file.zig");
    _ = @import("config/file_values.zig");
    _ = expr;
    _ = expr_diagnostics;
    _ = matrix;
    _ = @import("config/owned.zig");
    _ = dag_mod;
    _ = topo_sort;
    _ = @import("graph/task_graph.zig");
    _ = graph_ascii;
    _ = scheduler;
    _ = process;
    _ = task_output;
    _ = color;
    _ = progress;
    _ = history;
    _ = watcher;
    _ = debounce;
    _ = cache;
    _ = types;
    _ = toml_highlight;
    _ = error_display;
    _ = common;
    _ = completion;
    _ = init;
    _ = workspace;
    _ = run_cmd;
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
    _ = abbreviations;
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

    // Always flush both writers before exiting
    out_writer.interface.flush() catch {};
    err_writer.interface.flush() catch {};

    // Manual cleanup to ensure it happens even on std.process.exit()
    _ = gpa.deinit();

    if (result) |exit_code| {
        if (exit_code != 0) std.process.exit(exit_code);
    } else |err| {
        return err;
    }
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

/// Suggest similar commands using Levenshtein distance.
/// Prints "Did you mean?" suggestions to the error writer if close matches are found.
/// DEPRECATED: Use printUnknownCommandError instead for new code.
fn suggestSimilarCommands(
    allocator: std.mem.Allocator,
    unknown_cmd: []const u8,
    known_commands: []const []const u8,
    ew: *std.Io.Writer,
    use_color: bool,
) !void {
    const suggestions = try levenshtein.findClosestMatches(
        allocator,
        unknown_cmd,
        known_commands,
        3, // max distance: allow up to 3 edits
        3, // max suggestions: show at most 3 alternatives
    );
    defer allocator.free(suggestions);

    if (suggestions.len > 0) {
        try ew.print("\n", .{});
        try color.printInfo(ew, use_color, "Did you mean?\n", .{});
        for (suggestions) |suggestion| {
            try ew.print("    {s}\n", .{suggestion.name});
        }
    }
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
    if (eql(u8, command, "graph") and eql(u8, flag, "--affected")) return true;
    if (eql(u8, command, "doctor") and eql(u8, flag, "--config")) return is_after_command;
    if (!eql(u8, flag, "--format")) return false;
    // Some commands have more formats than all others, such as csv.
    if (eql(u8, command, "graph")) return true;
    return !eql(u8, value, "text") and !eql(u8, value, "json");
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

/// Returns `args` with the element at `index` replaced by `words`. The arguments around it stay
/// where they are, so a flag given with an alias reaches the command behind the alias. The caller
/// owns the slice, not its elements.
fn replaceArg(
    allocator: std.mem.Allocator,
    args: []const []const u8,
    index: usize,
    words: []const []const u8,
    dry_run: bool,
) ![]const []const u8 {
    std.debug.assert(index < args.len);
    // Repeated in front, because `words` can hold a `--` that would hand the flag to the task.
    const front: []const []const u8 = if (dry_run) &.{"--dry-run"} else &.{};
    const parts = [_][]const []const u8{ args[0..index], front, words, args[index + 1 ..] };
    return std.mem.concat(allocator, []const u8, &parts);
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
    if (std.mem.eql(u8, long_name, "--profile")) return "--profile: missing profile name\n\n  Hint: zr --profile <name> run <task>";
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

/// Inner run function that returns an exit code.
/// Returns 0 for success, non-zero for failure.
fn run(
    io: std.Io,
    allocator: std.mem.Allocator,
    args: []const []const u8,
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
            return run_cmd.cmdRun(io, allocator, "default", &settings, true, w, ew);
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
            return run_cmd.cmdRun(io, allocator, name, &settings, true, w, ew);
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
        const split = try replaceArg(allocator, args, top_level_cmd_idx, words.items, false);
        defer allocator.free(split);
        return try run(io, allocator, split, w, ew, use_color);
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

    // Workflow shorthand: w/<workflow> → workflow <workflow>
    // Must run before the is_builtin/alias gate below, since "w/foo" is neither
    // a known command nor an alias and would otherwise hit the unknown-command error.
    if (std.mem.startsWith(u8, cmd, "w/")) {
        const workflow_name = cmd[2..]; // Skip "w/"
        if (workflow_name.len == 0) {
            try color.printError(ew, effective_color, "w/: missing workflow name\n\n  Hint: zr w/<workflow-name>\n", .{});
            return 1;
        }
        return run_cmd.cmdWorkflow(io, allocator, workflow_name, profile_name, dry_run, max_jobs, config_path, false, effective_w, ew, effective_color, filter_options, silent, &.{});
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

    // History-based shortcuts: !! (last task), !-N (Nth-to-last task)
    // Must also run before the is_builtin/alias gate for the same reason as w/ above.
    if (std.mem.startsWith(u8, cmd, "!")) {
        // Validate syntax before touching the history store — a malformed index
        // (e.g. !-0, !-abc) or unknown syntax should fail the same way regardless
        // of whether any history has been recorded yet.
        var target_index: usize = 0;
        if (std.mem.eql(u8, cmd, "!!")) {
            // Last task (index 0 in reverse order)
            target_index = 0;
        } else if (std.mem.startsWith(u8, cmd, "!-")) {
            // !-N → Nth-to-last task
            const offset_str = cmd[2..];
            const offset = std.fmt.parseInt(usize, offset_str, 10) catch {
                try color.printError(ew, effective_color, "Invalid history index: {s}\n\n  Hint: Use !! for last task or !-N for Nth-to-last (e.g., !-2)\n", .{cmd});
                return 1;
            };
            if (offset == 0) {
                try color.printError(ew, effective_color, "Invalid history index: !-0\n\n  Hint: Use !! for last task or !-N for Nth-to-last (e.g., !-2)\n", .{});
                return 1;
            }
            target_index = offset - 1; // !-1 == last (index 0), !-2 == 2nd-to-last (index 1)
        } else {
            // Unknown history syntax
            try color.printError(ew, effective_color, "Unknown history syntax: {s}\n\n  Hint: Use !! for last task or !-N for Nth-to-last (e.g., !-2)\n", .{cmd});
            return 1;
        }

        // Get history file path
        const home = try environ.getOwned(allocator, "HOME");
        defer allocator.free(home);
        const history_path = try std.fs.path.join(allocator, &[_][]const u8{
            home,
            ".zr_history",
        });
        defer allocator.free(history_path);

        const store = try history.Store.init(allocator, history_path);
        defer store.deinit();

        var records = try store.loadLast(io, allocator, 100); // Load last 100 for indexing
        defer {
            for (records.items) |r| r.deinit(allocator);
            records.deinit(allocator);
        }

        if (records.items.len == 0) {
            try color.printError(ew, effective_color, "No task history found\n\n  Hint: Run a task first to populate history\n", .{});
            return 1;
        }

        if (target_index >= records.items.len) {
            try color.printError(ew, effective_color, "History index out of range: only {d} tasks in history\n", .{records.items.len});
            return 1;
        }

        // Reverse index (loadLast returns newest first)
        const task_name = records.items[records.items.len - 1 - target_index].task_name;

        // Print info message
        try color.printInfo(effective_w, effective_color, "Re-running: {s}\n", .{task_name});

        return run_cmd.cmdRun(io, allocator, task_name, &run_settings, true, effective_w, ew);
    }

    // Alias expansion: if cmd is not a known built-in, check if it's an alias
    const known_commands = [_][]const u8{
        "run",        "watch",      "workflow",   "list",
        "graph",      "history",    "init",       "validate",
        "completion", "workspace",  "cache",
        "repo",       "version",
        "cd",         "shell-hook", "env",        "export",
        "affected",   "clean",      "upgrade",    "alias",
        "show",
        "explain",    "which",
        "tags",       "status",     "help",       "man",
    };
    var is_builtin = false;
    for (known_commands) |known| {
        if (std.mem.eql(u8, cmd, known)) {
            is_builtin = true;
            break;
        }
    }

    if (!is_builtin) {
        // First, try abbreviations from ~/.zrconfig
        const abbrev_config_path = abbreviations.getConfigPath(allocator) catch null;
        if (abbrev_config_path) |path| {
            defer allocator.free(path);
            var abbrev_map = abbreviations.parseAbbreviationConfig(io, allocator, path) catch |err| blk: {
                if (err != error.FileNotFound) {
                    try color.printError(ew, effective_color, "Failed to load abbreviations: {}\n", .{err});
                }
                break :blk null;
            };
            if (abbrev_map) |*map| {
                defer {
                    var it = map.iterator();
                    while (it.next()) |entry| {
                        allocator.free(entry.key_ptr.*);
                        allocator.free(entry.value_ptr.*);
                    }
                    map.deinit();
                }

                var maybe_expanded = try abbreviations.expandAbbreviation(allocator, map, cmd);
                if (maybe_expanded) |*expanded| {
                    defer {
                        for (expanded.items) |item| allocator.free(item);
                        expanded.deinit(allocator);
                    }

                    // Recursively call run with the abbreviation expanded in place
                    const words = expanded.items;
                    const new_args =
                        try replaceArg(allocator, args, top_level_cmd_idx, words, dry_run);
                    defer allocator.free(new_args);
                    return try run(io, allocator, new_args, w, ew, use_color);
                }
            }
        }

        // Try to load aliases and expand
        var alias_config = aliases.AliasConfig.load(io, allocator) catch |err| {
            // If alias loading fails, just continue with unknown command error
            if (err != error.FileNotFound) {
                try color.printError(ew, effective_color, "Failed to load aliases: {}\n", .{err});
            }
            try printUnknownCommandError(allocator, cmd, &known_commands, ew, effective_color);
            return 1;
        };
        defer alias_config.deinit();

        if (alias_config.get(cmd)) |alias_command| {
            // Expand the alias: split alias_command by spaces
            // Example: alias_command = "run build && run test"
            // We need to tokenize this properly, handling quoted strings
            var words: std.ArrayListUnmanaged([]const u8) = .empty;
            defer words.deinit(allocator);

            // Simple tokenization (split by spaces, no quote handling for MVP)
            // This is sufficient for most alias use cases
            var tokens = std.mem.tokenizeScalar(u8, alias_command, ' ');
            while (tokens.next()) |token| {
                try words.append(allocator, token);
            }

            // Recursively call run with the alias expanded in place
            const new_args =
                try replaceArg(allocator, args, top_level_cmd_idx, words.items, dry_run);
            defer allocator.free(new_args);
            return try run(io, allocator, new_args, w, ew, use_color);
        } else {
            // Not a builtin and not an alias
            try printUnknownCommandError(allocator, cmd, &known_commands, ew, effective_color);
            return 1;
        }
    }

    if (dry_run and dry_run_support == .none) {
        try color.printError(ew, effective_color,
            "{s}: this command has no preview for --dry-run, so nothing was run or changed\n\n" ++
                "  Hint: Run it without --dry-run to do it for real\n", .{cmd});
        return 1;
    }

    if (std.mem.eql(u8, cmd, "run")) {
        const words = effective_args[2..];
        return run_command.run(io, allocator, words, run_settings, effective_w, ew);
    } else if (std.mem.eql(u8, cmd, "watch")) {
        if (effective_args.len >= 3 and (std.mem.eql(u8, effective_args[2], "--help") or std.mem.eql(u8, effective_args[2], "-h"))) {
            try color.printInfo(effective_w, effective_color,
                "Usage: zr watch <TASK> [PATH...] [OPTIONS]\n\n" ++
                "Watch files for changes and automatically re-run a task.\n\n" ++
                "ARGUMENTS:\n" ++
                "  <task>                Task to run on file changes (required)\n" ++
                "  [path...]             Paths to watch for changes (default: \".\")\n\n" ++
                "GLOBAL OPTIONS:\n" ++
                "  --jobs, -j <N>        Max parallel tasks (default: CPU count)\n" ++
                "  --profile, -p NAME    Activate a named profile\n" ++
                "  --quiet, -q           Suppress non-error output\n" ++
                "  --verbose, -v         Verbose output\n" ++
                "  -h, --help            Show this help\n\n" ++
                "EXAMPLES:\n" ++
                "  zr watch build                  # Watch \".\" and re-run build on changes\n" ++
                "  zr watch test src/ tests/       # Watch specific directories\n" ++
                "  zr watch lint src/              # Watch src/ and re-run lint\n",
                .{},
            );
            return 0;
        }
        if (effective_args.len < 3) {
            try color.printError(ew, effective_color, "watch: missing task name\n\n  Hint: zr watch <task-name> [path...]\n", .{});
            return 1;
        }
        const task_name = effective_args[2];
        var watch_paths: std.ArrayList([]const u8) = .empty;
        for (effective_args[3..]) |path| {
            const from_start = try project.pathOfArgument(arena.allocator(), path);
            try watch_paths.append(arena.allocator(), from_start);
        }
        if (watch_paths.items.len == 0) try watch_paths.append(arena.allocator(), ".");
        return run_cmd.cmdWatch(io, allocator, task_name, watch_paths.items, profile_name, max_jobs, config_path, effective_w, ew, effective_color, filter_options, silent, &.{}, &.{});
    } else if (std.mem.eql(u8, cmd, "workflow")) {
        if (effective_args.len >= 3 and (std.mem.eql(u8, effective_args[2], "--help") or std.mem.eql(u8, effective_args[2], "-h"))) {
            try color.printInfo(effective_w, effective_color,
                "Usage: zr workflow <NAME> [OPTIONS]\n\n" ++
                "Run a named workflow defined in zr.toml.\n\n" ++
                "ARGUMENTS:\n" ++
                "  <name>                Workflow name to run (required)\n\n" ++
                "OPTIONS:\n" ++
                "  --matrix-show         Show matrix expansion steps before running\n\n" ++
                "GLOBAL OPTIONS:\n" ++
                "  --dry-run, -n         Preview what would run without executing\n" ++
                "  --jobs, -j <N>        Max parallel tasks (default: CPU count)\n" ++
                "  --profile, -p NAME    Activate a named profile\n" ++
                "  --quiet, -q           Suppress non-error output\n" ++
                "  --verbose, -v         Verbose output\n" ++
                "  -h, --help            Show this help\n\n" ++
                "EXAMPLES:\n" ++
                "  zr workflow deploy             # Run the deploy workflow\n" ++
                "  zr workflow build --dry-run    # Preview the build workflow\n" ++
                "  zr workflow release --matrix-show  # Show matrix expansion\n",
                .{},
            );
            return 0;
        }
        if (effective_args.len < 3) {
            try color.printError(ew, effective_color, "workflow: missing workflow name\n\n  Hint: zr workflow <name>\n", .{});
            return 1;
        }
        const wf_name = effective_args[2];

        // Parse --matrix-show flag
        var matrix_show = false;
        var i: usize = 3;
        while (i < effective_args.len) : (i += 1) {
            if (std.mem.eql(u8, effective_args[i], "--matrix-show")) {
                matrix_show = true;
            }
        }

        return run_cmd.cmdWorkflow(io, allocator, wf_name, profile_name, dry_run, max_jobs, config_path, matrix_show, effective_w, ew, effective_color, filter_options, silent, &.{});
    } else if (std.mem.eql(u8, cmd, "list")) {
        // Parse list options
        var tree_mode = false;
        var filter_pattern: ?[]const u8 = null;
        var filter_tags: ?[]const u8 = null;
        var exclude_tags: ?[]const u8 = null;
        var profiles_only = false;
        var members_only = false;
        var fuzzy_search = false;
        var group_by_tags = false;
        var recent_count: ?usize = null;
        var frequent_count: ?usize = null;
        var slow_threshold_ms: ?u64 = null;
        var search_description: ?[]const u8 = null;
        var show_status = false;
        var show_cache = false;
        var list_verbose = false;
        var sort_by: ?[]const u8 = null;
        var show_all = false;
        var group_filter: ?[]const u8 = null;
        var show_source = false;
        var show_last_run_tags = false;
        // Quick --help check before full arg parsing
        for (effective_args[2..]) |a| {
            if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
                try color.printInfo(effective_w, effective_color,
                    "Usage: zr list [OPTIONS] [PATTERN]\n\n" ++
                    "List all available tasks and workflows.\n\n" ++
                    "OPTIONS:\n" ++
                    "  --tree               Show dependency tree\n" ++
                    "  --sort=<key>         Sort by: name (default), freq, time, recent\n" ++
                    "  --group=<name>       Show only tasks in namespace group\n" ++
                    "  --group-by-tags      Group tasks by their tags\n" ++
                    "  --tags=<tags>        Filter tasks by tags (comma-separated)\n" ++
                    "  --exclude-tags=<t>   Exclude tasks with these tags\n" ++
                    "  --search=<text>      Full-text search in name, description, command\n" ++
                    "  --fuzzy              Fuzzy-match PATTERN against task names\n" ++
                    "  --recent[=N]         Show N most recently run tasks (default: 10)\n" ++
                    "  --frequent[=N]       Show N most frequently run tasks (default: 10)\n" ++
                    "  --slow[=MS]          Show tasks slower than threshold (default: 30s)\n" ++
                    "  --status             Show up-to-date status for each task\n" ++
                    "  --show-cache         Show cache status for each task\n" ++
                    "  --show-env           Show effective environment variables\n" ++
                    "  --source             Show source file for tasks from includes (v1.99.0)\n" ++
                    "  --last-run-tags      Show runtime tags (+tag) from most recent run per task\n" ++
                    "  --verbose            Show detailed task metadata\n" ++
                    "  --format json        Output as JSON\n" ++
                    "  --json               Shorthand for --format json\n" ++
                    "  --members            List workspace members only\n" ++
                    "  --all, -a            Show all tasks including internal ones\n" ++
                    "  -h, --help           Show this help\n",
                    .{},
                );
                return 0;
            }
        }
        var i: usize = 2;
        while (i < effective_args.len) : (i += 1) {
            const arg = effective_args[i];
            if (std.mem.eql(u8, arg, "--tree")) {
                tree_mode = true;
            } else if (std.mem.eql(u8, arg, "--profiles")) {
                profiles_only = true;
            } else if (std.mem.eql(u8, arg, "--members")) {
                members_only = true;
            } else if (std.mem.eql(u8, arg, "--fuzzy")) {
                fuzzy_search = true;
            } else if (std.mem.eql(u8, arg, "--group-by-tags")) {
                group_by_tags = true;
            } else if (std.mem.eql(u8, arg, "--status")) {
                show_status = true;
            } else if (std.mem.eql(u8, arg, "--show-cache")) {
                show_cache = true;
            } else if (std.mem.eql(u8, arg, "--verbose")) {
                list_verbose = true;
            } else if (std.mem.eql(u8, arg, "--all") or std.mem.eql(u8, arg, "-a")) {
                show_all = true;
            } else if (std.mem.startsWith(u8, arg, "--recent=")) {
                const count_str = arg["--recent=".len..];
                recent_count = std.fmt.parseInt(usize, count_str, 10) catch {
                    try color.printError(ew, effective_color, "list: invalid --recent count: {s}\n", .{count_str});
                    return 1;
                };
            } else if (std.mem.eql(u8, arg, "--recent")) {
                // Default to 10 most recent tasks
                recent_count = 10;
            } else if (std.mem.startsWith(u8, arg, "--frequent=")) {
                const count_str = arg["--frequent=".len..];
                frequent_count = std.fmt.parseInt(usize, count_str, 10) catch {
                    try color.printError(ew, effective_color, "list: invalid --frequent count: {s}\n", .{count_str});
                    return 1;
                };
            } else if (std.mem.eql(u8, arg, "--frequent")) {
                // Default to top 10 most frequent tasks
                frequent_count = 10;
            } else if (std.mem.startsWith(u8, arg, "--slow=")) {
                const threshold_str = arg["--slow=".len..];
                slow_threshold_ms = std.fmt.parseInt(u64, threshold_str, 10) catch {
                    try color.printError(ew, effective_color, "list: invalid --slow threshold: {s}\n", .{threshold_str});
                    return 1;
                };
            } else if (std.mem.eql(u8, arg, "--slow")) {
                // Default to 30 seconds (30000 ms)
                slow_threshold_ms = 30000;
            } else if (std.mem.startsWith(u8, arg, "--search=")) {
                search_description = arg["--search=".len..];
            } else if (std.mem.eql(u8, arg, "--search")) {
                if (i + 1 < effective_args.len) {
                    i += 1;
                    search_description = effective_args[i];
                }
            } else if (std.mem.startsWith(u8, arg, "--tags=")) {
                filter_tags = arg["--tags=".len..];
            } else if (std.mem.eql(u8, arg, "--tags")) {
                if (i + 1 < effective_args.len) {
                    i += 1;
                    filter_tags = effective_args[i];
                }
            } else if (std.mem.startsWith(u8, arg, "--exclude-tags=")) {
                exclude_tags = arg["--exclude-tags=".len..];
            } else if (std.mem.eql(u8, arg, "--exclude-tags")) {
                if (i + 1 < effective_args.len) {
                    i += 1;
                    exclude_tags = effective_args[i];
                }
            } else if (std.mem.startsWith(u8, arg, "--sort=")) {
                sort_by = arg["--sort=".len..];
            } else if (std.mem.eql(u8, arg, "--sort")) {
                if (i + 1 < effective_args.len) {
                    i += 1;
                    sort_by = effective_args[i];
                }
            } else if (std.mem.startsWith(u8, arg, "--group=")) {
                group_filter = arg["--group=".len..];
            } else if (std.mem.eql(u8, arg, "--group")) {
                if (i + 1 < effective_args.len) {
                    i += 1;
                    group_filter = effective_args[i];
                }
            } else if (std.mem.eql(u8, arg, "--source")) {
                show_source = true;
            } else if (std.mem.eql(u8, arg, "--last-run-tags")) {
                show_last_run_tags = true;
            } else if (std.mem.eql(u8, arg, "--json")) {
                json_output = true;
            } else if (std.mem.startsWith(u8, arg, "--format=") or std.mem.eql(u8, arg, "--format")) {
                const format_value = if (std.mem.startsWith(u8, arg, "--format=")) blk: {
                    break :blk arg["--format=".len..];
                } else blk: {
                    i += 1;
                    if (i >= effective_args.len) {
                        try color.printError(ew, effective_color, "list: --format requires a value\n\n  Hint: zr list --format <text|json>\n", .{});
                        return 1;
                    }
                    break :blk effective_args[i];
                };
                if (std.mem.eql(u8, format_value, "json")) {
                    json_output = true;
                } else if (!std.mem.eql(u8, format_value, "text")) {
                    try color.printError(ew, effective_color, "list: unknown format '{s}'\n\n  Hint: Supported formats: text, json\n", .{format_value});
                    return 1;
                }
            } else if (!std.mem.startsWith(u8, arg, "--")) {
                // First non-flag argument is the filter pattern
                filter_pattern = arg;
            }
        }
        return list_cmd.cmdList(io, allocator, config_path, json_output, tree_mode, filter_pattern, filter_tags, exclude_tags, profiles_only, members_only, fuzzy_search, group_by_tags, recent_count, frequent_count, slow_threshold_ms, search_description, show_status, show_cache, show_env, list_verbose, sort_by, show_all, group_filter, show_source, show_last_run_tags, effective_w, ew, effective_color);
    } else if (std.mem.eql(u8, cmd, "help")) {
        if (effective_args.len < 3) {
            try color.printError(ew, effective_color, "help: missing task name\n\n  Usage: zr help <task-name>\n", .{});
            return 1;
        }
        const task_name = effective_args[2];
        var config = (try common.loadConfig(io, allocator, config_path, profile_name, ew, effective_color)) orelse return 1;
        defer config.deinit();
        try help_cmd.cmdHelp(&config, task_name, effective_color, effective_w, ew);
        return 0;
    } else if (std.mem.eql(u8, cmd, "man")) {
        if (effective_args.len < 3) {
            try color.printError(ew, effective_color, "man: missing task name\n\n  Usage: zr man <task-name>\n", .{});
            return 1;
        }
        const task_name = effective_args[2];
        var config = (try common.loadConfig(io, allocator, config_path, profile_name, ew, effective_color)) orelse return 1;
        defer config.deinit();
        try help_cmd.cmdMan(io, allocator, &config, task_name, effective_w, ew);
        return 0;
    } else if (std.mem.eql(u8, cmd, "graph")) {
        // Check if using new graph command flags (--type, --format, etc.)
        // If so, delegate to the full graph_cmd handler
        var use_new_graph = false;
        for (effective_args[2..]) |arg| {
            if (std.mem.startsWith(u8, arg, "--type=") or
                std.mem.eql(u8, arg, "--type") or
                std.mem.startsWith(u8, arg, "--format=") or
                std.mem.eql(u8, arg, "--format") or
                std.mem.eql(u8, arg, "--interactive") or
                std.mem.eql(u8, arg, "--watch") or
                std.mem.startsWith(u8, arg, "--affected") or
                std.mem.startsWith(u8, arg, "--focus=") or
                std.mem.startsWith(u8, arg, "--group=") or
                std.mem.startsWith(u8, arg, "--from=") or
                std.mem.startsWith(u8, arg, "--to=") or
                std.mem.startsWith(u8, arg, "--depth=") or
                std.mem.eql(u8, arg, "--cycles-only") or
                std.mem.eql(u8, arg, "--help") or
                std.mem.eql(u8, arg, "-h")) {
                use_new_graph = true;
                break;
            }
        }

        if (use_new_graph) {
            const graph_args = if (effective_args.len >= 3) effective_args[2..] else &[_][]const u8{};
            return graph_cmd.graphCommand(io, allocator, graph_args, effective_w, ew, effective_color);
        }

        // Legacy graph command (only supports --ascii)
        var ascii_mode = false;
        for (effective_args[2..]) |arg| {
            if (std.mem.eql(u8, arg, "--ascii")) {
                ascii_mode = true;
            } else if (std.mem.eql(u8, arg, "--format")) {
                // A bare --format token here only carries a value that isn't
                // "json"/"text" (those are consumed by the global flag parser
                // above); the legacy graph path has no --format support, and
                // extended formats require the `--format=<value>` spelling.
                try color.printError(ew, effective_color, "graph: unknown format\n\n  Hint: Use --format=<fmt> for dot/mermaid/html formats\n", .{});
                return 1;
            }
        }
        return list_cmd.cmdGraph(io, allocator, config_path, json_output, ascii_mode, effective_w, ew, effective_color);
    } else if (std.mem.eql(u8, cmd, "history")) {
        const history_args = if (effective_args.len >= 3) effective_args[2..] else &[_][]const u8{};
        return run_cmd.cmdHistory(io, allocator, history_args, json_output, effective_w, ew, effective_color);
    } else if (std.mem.eql(u8, cmd, "init")) {
        // Quick --help check before running init
        for (effective_args[2..]) |arg| {
            if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
                try color.printInfo(effective_w, effective_color,
                    "Usage: zr init [OPTIONS]\n\n" ++
                    "Initialize a new zr.toml configuration file in the current directory.\n\n" ++
                    "OPTIONS:\n" ++
                    "  --detect              Auto-detect project type and generate tasks\n" ++
                    "  --from-npm            Migrate scripts from package.json\n" ++
                    "  --from-make           Migrate targets from Makefile\n" ++
                    "  --from-just           Migrate recipes from Justfile\n" ++
                    "  --from-task           Migrate tasks from Taskfile.yml\n" ++
                    "  --dry-run             Preview what would be generated without creating files\n" ++
                    "  -h, --help            Show this help\n\n" ++
                    "EXAMPLES:\n" ++
                    "  zr init                    # Create a minimal zr.toml\n" ++
                    "  zr init --detect           # Auto-detect project and generate tasks\n" ++
                    "  zr init --from-make        # Convert Makefile to zr.toml\n" ++
                    "  zr init --from-npm         # Convert package.json scripts to tasks\n" ++
                    "  zr init --dry-run          # Preview without creating files\n",
                    .{},
                );
                return 0;
            }
        }
        // Parse init options
        var detect_mode = false;
        var migrate_mode = init.MigrateMode.none;
        for (effective_args[2..]) |arg| {
            if (std.mem.eql(u8, arg, "--detect")) {
                detect_mode = true;
            } else if (std.mem.eql(u8, arg, "--from-npm")) {
                migrate_mode = .npm;
            } else if (std.mem.eql(u8, arg, "--from-make")) {
                migrate_mode = .makefile;
            } else if (std.mem.eql(u8, arg, "--from-just")) {
                migrate_mode = .justfile;
            } else if (std.mem.eql(u8, arg, "--from-task")) {
                migrate_mode = .taskfile;
            }
        }
        return init.cmdInit(io, allocator, std.Io.Dir.cwd(), detect_mode, migrate_mode, dry_run, effective_w, ew, effective_color);
    } else if (std.mem.eql(u8, cmd, "validate")) {
        // Parse validate options
        var strict = false;
        var show_schema = false;
        var show_includes = false;
        for (effective_args[2..]) |arg| {
            if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
                try color.printInfo(effective_w, effective_color,
                    "Usage: zr validate [OPTIONS]\n\n" ++
                    "Validate the zr.toml configuration file for syntax and schema errors.\n\n" ++
                    "OPTIONS:\n" ++
                    "  --strict              Treat warnings as errors\n" ++
                    "  --schema              Show the configuration schema\n" ++
                    "  --show-includes       Show include tree with file paths and task counts (v1.99.0)\n" ++
                    "  --config <path>       Config file path (default: zr.toml)\n" ++
                    "  -h, --help            Show this help\n\n" ++
                    "EXAMPLES:\n" ++
                    "  zr validate                     # Validate zr.toml in current directory\n" ++
                    "  zr validate --strict            # Fail on warnings too\n" ++
                    "  zr validate --config other.toml # Validate a specific file\n" ++
                    "  zr validate --show-includes     # Show include tree\n",
                    .{},
                );
                return 0;
            } else if (std.mem.eql(u8, arg, "--strict")) {
                strict = true;
            } else if (std.mem.eql(u8, arg, "--schema")) {
                show_schema = true;
            } else if (std.mem.eql(u8, arg, "--show-includes")) {
                show_includes = true;
            }
        }
        return validate_cmd.cmdValidate(io, allocator, config_path, .{
            .strict = strict,
            .show_schema = show_schema,
            .show_includes = show_includes,
        }, effective_w, ew, effective_color);
    } else if (std.mem.eql(u8, cmd, "completion")) {
        // Check if --install flag is present
        var install_mode = false;
        var shell = if (effective_args.len >= 3) effective_args[2] else "";

        if (effective_args.len >= 3 and std.mem.eql(u8, effective_args[2], "--install")) {
            install_mode = true;
            shell = if (effective_args.len >= 4) effective_args[3] else "";
        }

        if (std.mem.eql(u8, shell, "--help") or std.mem.eql(u8, shell, "-h")) {
            try effective_w.writeAll("Usage: zr completion [--install] <shell>\n\n");
            try effective_w.writeAll("Generate or install shell completion scripts.\n\n");
            try effective_w.writeAll("Shells:\n");
            try effective_w.writeAll("  bash        Generate/install bash completion script\n");
            try effective_w.writeAll("  zsh         Generate/install zsh completion script\n");
            try effective_w.writeAll("  fish        Generate/install fish completion script\n");
            try effective_w.writeAll("  powershell  Generate PowerShell completion script\n\n");
            try effective_w.writeAll("Flags:\n");
            try effective_w.writeAll("  --install   Automatically install completion to shell config file\n\n");
            try effective_w.writeAll("Examples:\n");
            try effective_w.writeAll("  zr completion bash >> ~/.bashrc\n");
            try effective_w.writeAll("  zr completion --install bash\n");
            try effective_w.writeAll("  zr completion --install zsh\n");
            return 0;
        }

        if (install_mode) {
            return try completion.installCompletion(io, allocator, shell, effective_w, ew, effective_color);
        } else {
            return completion.cmdCompletion(shell, effective_w, ew, effective_color);
        }
    } else if (std.mem.eql(u8, cmd, "workspace")) {
        const sub = if (effective_args.len >= 3) effective_args[2] else "";
        if (std.mem.eql(u8, sub, "") or std.mem.eql(u8, sub, "--help") or std.mem.eql(u8, sub, "-h")) {
            try color.printBold(effective_w, effective_color, "zr workspace - Monorepo and multi-repository management\n\n", .{});
            try effective_w.writeAll("Usage:\n");
            try effective_w.writeAll("  zr workspace list              List workspace member directories\n");
            try effective_w.writeAll("  zr workspace run <task>        Run a task across all workspace members\n");
            try effective_w.writeAll("  zr workspace sync [path]       Build synthetic workspace from multi-repo\n");
            return if (std.mem.eql(u8, sub, "")) @as(u8, 1) else @as(u8, 0);
        } else if (std.mem.eql(u8, sub, "list")) {
            return workspace.cmdWorkspaceList(io, allocator, config_path, json_output, effective_w, ew, effective_color);
        } else if (std.mem.eql(u8, sub, "run")) {
            if (effective_args.len < 4) {
                try color.printError(ew, effective_color,
                    "workspace run: missing task name\n\n  Hint: zr workspace run <task-name>\n", .{});
                return 1;
            }
            const task_name = effective_args[3];
            return workspace.cmdWorkspaceRun(io, allocator, task_name, profile_name, dry_run, max_jobs, config_path, json_output, affected_base, effective_w, ew, effective_color);
        } else if (std.mem.eql(u8, sub, "sync")) {
            const repo_config_path: ?[]const u8 = if (effective_args.len >= 4) effective_args[3] else null;
            return workspace.cmdWorkspaceSync(io, allocator, repo_config_path, effective_w, ew, effective_color);
        } else {
            try color.printError(ew, effective_color,
                "workspace: unknown subcommand '{s}'\n\n  Hint: zr workspace list | zr workspace run <task> | zr workspace sync\n", .{sub});
            return 1;
        }
    } else if (std.mem.eql(u8, cmd, "cache")) {
        return cache_cmd.cmdCache(io, allocator, effective_args[2..], config_path, json_output, effective_w, ew, effective_color);
    } else if (std.mem.eql(u8, cmd, "graph")) {
        const graph_args = if (effective_args.len >= 3) effective_args[2..] else &[_][]const u8{};
        return graph_cmd.graphCommand(io, allocator, graph_args, effective_w, ew, effective_color);
    } else if (std.mem.eql(u8, cmd, "repo")) {
        return repo_cmd.cmdRepo(io, allocator, effective_args[2..], .{
            .config = given_config,
            .max_jobs = max_jobs,
            .as_json = json_output,
            .use_color = effective_color,
        }, effective_w, ew);
    } else if (std.mem.eql(u8, cmd, "version")) {
        if (effective_args.len > 2 and !isHelp(effective_args[2])) {
            const text = "version: '{s}': it only shows the version of zr since 2.0.0\n\n" ++
                "  Hint: zr 1.114.0 is the last version that can raise the one of a package\n";
            try color.printError(ew, effective_color, text, .{effective_args[2]});
            return 1;
        }
        try printVersion(effective_w, effective_color);
        return 0;
    } else if (std.mem.eql(u8, cmd, "cd")) {
        if (effective_args.len < 3 or std.mem.eql(u8, effective_args[2], "--help") or std.mem.eql(u8, effective_args[2], "-h")) {
            if (effective_args.len >= 3 and (std.mem.eql(u8, effective_args[2], "--help") or std.mem.eql(u8, effective_args[2], "-h"))) {
                try effective_w.writeAll("Usage: zr cd <member-name>\n\n");
                try effective_w.writeAll("Change directory to a workspace member project.\n\n");
                try effective_w.writeAll("Arguments:\n");
                try effective_w.writeAll("  <member-name>   Name of the workspace member to navigate to\n\n");
                try effective_w.writeAll("Examples:\n");
                try effective_w.writeAll("  zr cd frontend\n");
                try effective_w.writeAll("  zr cd backend/api\n\n");
                try effective_w.writeAll("Note: Use with eval: eval $(zr cd frontend)\n");
                return 0;
            }
            try color.printError(ew, effective_color, "[CD]: missing workspace member name\n\n  Hint: zr cd <member-name>\n", .{});
            return 1;
        }
        const member_name = effective_args[2];
        return cd_cmd.cmdCd(io, allocator, std.Io.Dir.cwd(), member_name, effective_w, ew, effective_color);
    } else if (std.mem.eql(u8, cmd, "shell-hook")) {
        const shell_name = if (effective_args.len >= 3) effective_args[2] else "";
        return shell_hook_cmd.cmdShellHook(allocator, shell_name, effective_w, ew, effective_color);
    } else if (std.mem.eql(u8, cmd, "env")) {
        const env_args = if (effective_args.len >= 3) effective_args[2..] else &[_][]const u8{};
        return env_cmd.cmdEnv(io, allocator, env_args, config_path, effective_w, ew, effective_color);
    } else if (std.mem.eql(u8, cmd, "export")) {
        const export_args = if (effective_args.len >= 3) effective_args[2..] else &[_][]const u8{};
        return export_cmd.cmdExport(io, allocator, export_args, config_path, effective_w, ew, effective_color);
    } else if (std.mem.eql(u8, cmd, "affected")) {
        const affected_args = if (effective_args.len >= 3) effective_args[2..] else &[_][]const u8{};
        return affected_cmd.cmdAffected(io, allocator, affected_args, profile_name, dry_run, max_jobs, config_path, json_output, effective_w, ew, effective_color);
    } else if (std.mem.eql(u8, cmd, "clean")) {
        const clean_args = if (effective_args.len >= 3) effective_args[2..] else &[_][]const u8{};
        return clean_cmd.cmdClean(io, allocator, clean_args, effective_w, ew, effective_color);
    } else if (std.mem.eql(u8, cmd, "upgrade")) {
        const upgrade_args = if (effective_args.len >= 3) effective_args[2..] else &[_][]const u8{};
        return upgrade_cmd.cmdUpgrade(io, allocator, upgrade_args, effective_w, ew);
    } else if (std.mem.eql(u8, cmd, "alias")) {
        const alias_args = if (effective_args.len >= 3) effective_args[2..] else &[_][]const u8{};
        return alias_cmd.cmdAlias(io, allocator, alias_args, effective_w, ew, effective_color);
    } else if (std.mem.eql(u8, cmd, "show")) {
        if (effective_args.len < 3) {
            try color.printError(ew, effective_color, "Usage: zr show <task> [--output]\n", .{});
            try effective_w.writeAll("\n");
            try color.printBold(effective_w, effective_color, "Description:\n", .{});
            try effective_w.writeAll("  Display detailed information about a task\n\n");
            try color.printBold(effective_w, effective_color, "Options:\n", .{});
            try effective_w.writeAll("  --help, -h           Show this help message\n");
            try effective_w.writeAll("  --output             Display captured task output from previous execution\n");
            try effective_w.writeAll("  --search <pattern>   Search for pattern in output (requires --output)\n");
            try effective_w.writeAll("  --filter <pattern>   Filter output to lines matching pattern (requires --output)\n");
            try effective_w.writeAll("  --head <N>           Show only first N lines (requires --output)\n");
            try effective_w.writeAll("  --tail <N>           Show only last N lines (requires --output)\n");
            try effective_w.writeAll("  --follow, -f         Follow output in real-time (tail -f style, requires --output)\n");
            return 1;
        }
        // Parse flags for show command. Flags may appear before or after the
        // task name (e.g. `zr show --no-pager mytask` and `zr show mytask --no-pager`
        // are both valid), so scan generically instead of assuming a fixed position.
        var output_flag = false;
        var output_opts = show_cmd.ShowOutputOptions{};
        var task_name: ?[]const u8 = null;
        var format_value: ?[]const u8 = null;

        var i: usize = 2;
        while (i < effective_args.len) : (i += 1) {
            const arg = effective_args[i];
            if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
                try effective_w.writeAll("Usage: zr show <task> [--output] [OPTIONS]\n\n");
                try color.printBold(effective_w, effective_color, "Description:\n", .{});
                try effective_w.writeAll("  Display detailed information about a task\n\n");
                try color.printBold(effective_w, effective_color, "Options:\n", .{});
                try effective_w.writeAll("  --help, -h           Show this help message\n");
                try effective_w.writeAll("  --output             Display captured task output from previous execution\n");
                try effective_w.writeAll("  --search <pattern>   Search for pattern in output (requires --output)\n");
                try effective_w.writeAll("  --filter <pattern>   Filter output to lines matching pattern (requires --output)\n");
                try effective_w.writeAll("  --head <N>           Show only first N lines (requires --output)\n");
                try effective_w.writeAll("  --tail <N>           Show only last N lines (requires --output)\n");
                try effective_w.writeAll("  --follow, -f         Follow output in real-time (tail -f style, requires --output)\n");
                try effective_w.writeAll("  --no-pager           Disable automatic pager for large output (requires --output)\n");
                return 0;
            } else if (std.mem.eql(u8, arg, "--output")) {
                output_flag = true;
            } else if (std.mem.eql(u8, arg, "--search")) {
                if (i + 1 < effective_args.len) {
                    i += 1;
                    output_opts.search_pattern = effective_args[i];
                }
            } else if (std.mem.eql(u8, arg, "--filter")) {
                if (i + 1 < effective_args.len) {
                    i += 1;
                    output_opts.filter_regex = effective_args[i];
                }
            } else if (std.mem.eql(u8, arg, "--tail")) {
                if (i + 1 < effective_args.len) {
                    i += 1;
                    output_opts.tail_lines = std.fmt.parseInt(usize, effective_args[i], 10) catch null;
                }
            } else if (std.mem.eql(u8, arg, "--head")) {
                if (i + 1 < effective_args.len) {
                    i += 1;
                    output_opts.head_lines = std.fmt.parseInt(usize, effective_args[i], 10) catch null;
                }
            } else if (std.mem.eql(u8, arg, "--follow") or std.mem.eql(u8, arg, "-f")) {
                output_opts.follow = true;
            } else if (std.mem.eql(u8, arg, "--no-pager")) {
                output_opts.no_pager = true;
            } else if (std.mem.eql(u8, arg, "--format")) {
                if (i + 1 < effective_args.len) {
                    i += 1;
                    format_value = effective_args[i];
                }
            } else if (std.mem.startsWith(u8, arg, "--format=")) {
                format_value = arg["--format=".len..];
            } else if (task_name == null) {
                task_name = arg;
            }
        }

        if (format_value) |fmt| {
            if (!std.mem.eql(u8, fmt, "json") and !std.mem.eql(u8, fmt, "text")) {
                try color.printError(ew, effective_color, "show: unsupported format '{s}'\n\n  Hint: supported formats: text, json\n", .{fmt});
                return 1;
            }
        }

        const resolved_task_name = task_name orelse {
            try color.printError(ew, effective_color, "Usage: zr show <task> [--output]\n", .{});
            try effective_w.writeAll("\n");
            try color.printBold(effective_w, effective_color, "Description:\n", .{});
            try effective_w.writeAll("  Display detailed information about a task\n\n");
            try color.printBold(effective_w, effective_color, "Options:\n", .{});
            try effective_w.writeAll("  --help, -h           Show this help message\n");
            try effective_w.writeAll("  --output             Display captured task output from previous execution\n");
            try effective_w.writeAll("  --search <pattern>   Search for pattern in output (requires --output)\n");
            try effective_w.writeAll("  --filter <pattern>   Filter output to lines matching pattern (requires --output)\n");
            try effective_w.writeAll("  --head <N>           Show only first N lines (requires --output)\n");
            try effective_w.writeAll("  --tail <N>           Show only last N lines (requires --output)\n");
            try effective_w.writeAll("  --follow, -f         Follow output in real-time (tail -f style, requires --output)\n");
            return 1;
        };

        return show_cmd.cmdShow(io, allocator, resolved_task_name, config_path, effective_w, ew, effective_color, output_flag, output_opts);
    } else if (std.mem.eql(u8, cmd, "explain")) {
        const explain_args = if (effective_args.len >= 3) effective_args[2..] else &[_][]const u8{};
        return explain_cmd.cmdExplain(io, allocator, explain_args, config_path, effective_w, ew, effective_color);
    } else if (std.mem.eql(u8, cmd, "tags")) {
        const tags_args = if (effective_args.len >= 3) effective_args[2..] else &[_][]const u8{};
        return tags_cmd.cmdTags(io, allocator, tags_args, config_path, effective_w, ew, effective_color);
    } else if (std.mem.eql(u8, cmd, "status")) {
        const status_args = if (effective_args.len >= 3) effective_args[2..] else &[_][]const u8{};
        var status_opts = status_cmd.StatusOptions{
            .use_color = effective_color,
            .config_path = config_path,
        };
        for (status_args) |arg| {
            if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
                try effective_w.writeAll(
                    "Usage: zr status [OPTIONS]\n\n" ++
                    "Show project status: config, task count, and last run failures.\n\n" ++
                    "OPTIONS:\n" ++
                    "  --json           Output JSON format\n" ++
                    "  --config=<path>  Config file path (default: zr.toml)\n" ++
                    "  -h, --help       Show this help\n\n" ++
                    "EXAMPLES:\n" ++
                    "  zr status          # Show status summary\n" ++
                    "  zr status --json   # Output as JSON\n",
                );
                return 0;
            } else if (std.mem.eql(u8, arg, "--json")) {
                status_opts.json_output = true;
            } else if (std.mem.startsWith(u8, arg, "--config=")) {
                status_opts.config_path = arg["--config=".len..];
            }
        }
        return status_cmd.cmdStatus(io, allocator, status_opts, effective_w, ew);
    } else if (std.mem.eql(u8, cmd, "which")) {
        if (effective_args.len < 3 or std.mem.eql(u8, effective_args[2], "--help") or std.mem.eql(u8, effective_args[2], "-h")) {
            if (effective_args.len >= 3 and (std.mem.eql(u8, effective_args[2], "--help") or std.mem.eql(u8, effective_args[2], "-h"))) {
                try color.printInfo(effective_w, effective_color,
                    "Usage: zr which <TASK>\n\n" ++
                    "Show where a task is defined in the configuration.\n\n" ++
                    "ARGUMENTS:\n" ++
                    "  <task>                Task name to locate (required)\n\n" ++
                    "GLOBAL OPTIONS:\n" ++
                    "  --config <path>       Config file path (default: zr.toml)\n" ++
                    "  -h, --help            Show this help\n\n" ++
                    "EXAMPLES:\n" ++
                    "  zr which build                  # Show where 'build' task is defined\n" ++
                    "  zr which test                   # Show config file and line for 'test'\n",
                    .{},
                );
                return 0;
            }
            try color.printError(ew, effective_color, "which: missing task name\n\n  Hint: zr which <task>\n", .{});
            return 1;
        }
        const task_name = effective_args[2];
        return which_cmd.cmdWhich(io, allocator, task_name, config_path, effective_w, ew, effective_color);
    }

    // This should never be reached due to alias expansion logic above
    unreachable;
}

fn isHelp(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h");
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

// So that its tests are found.
comptime {
    _ = notification.NotifyOn;
}

