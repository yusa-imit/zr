//! `zr repo`: several repositories, which a zr-repos.toml names.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const color = @import("../output/color.zig");
const repos_parser = @import("../config/repos.zig");
const types = @import("../config/types.zig");
const affected = @import("../util/affected.zig");
const order = @import("../multirepo/order.zig");
const sync = @import("../multirepo/sync.zig");
const status = @import("../multirepo/status.zig");
const members_run = @import("members_run.zig");
const options = @import("options.zig");
const project = @import("project.zig");
const run_answers = @import("run_answers.zig");
const RunOptions = @import("run_options.zig").RunOptions;
const Repo = types.RepoConfig;

const REPOS_FILE = "zr-repos.toml";

/// The options that zr reads for all commands.
pub const Globals = struct {
    config: ?[]const u8 = null,
    settings: *const RunOptions,
};

pub const HELP =
    \\Usage: zr repo <command> [options]
    \\
    \\Several repositories, which a zr-repos.toml names.
    \\
    \\  sync      Clone those that are missing, and pull the others
    \\  status    Show the state of all of them
    \\  graph     Show how they depend on each other
    \\  run       Run a task in all of them
    \\
    \\`zr repo <command> --help` tells more about one.
    \\
;

pub const SYNC: options.Syntax = .{
    .command = "repo sync",
    .help =
    \\Usage: zr repo sync [options]
    \\
    \\Clones the repositories that are missing, and pulls the others.
    \\
    \\Options:
    \\  --clone-missing        Leave those alone that are there
    \\  --no-pull              Pull nothing
    \\  -c, --config <path>    The file with the repositories (default: zr-repos.toml)
    \\  -h, --help             Show this help
    \\
    ,
    .flags = &.{
        .{ .name = "clone-missing", .type = .bool },
        .{ .name = "no-pull", .type = .bool },
        .{ .name = "config", .short = 'c', .type = .string },
    },
};

pub const STATUS: options.Syntax = .{
    .command = "repo status",
    .help =
    \\Usage: zr repo status [options]
    \\
    \\Shows the branch and the changes of every repository.
    \\
    \\Options:
    \\  -c, --config <path>    The file with the repositories (default: zr-repos.toml)
    \\  -h, --help             Show this help
    \\
    ,
    .flags = &.{.{ .name = "config", .short = 'c', .type = .string }},
};

const GraphFormat = enum { ascii, dot, json };

pub const GRAPH: options.Syntax = .{
    .command = "repo graph",
    .help =
    \\Usage: zr repo graph [options]
    \\
    \\Shows how the repositories depend on each other.
    \\
    \\Options:
    \\  -f, --format <name>    ascii (default), dot or json
    \\  --tags <tags>          Only those with one of these tags, which have commas between them
    \\  -c, --config <path>    The file with the repositories (default: zr-repos.toml)
    \\  -h, --help             Show this help
    \\
    ,
    .flags = &.{
        .{ .name = "format", .short = 'f', .type = .string },
        .{ .name = "tags", .type = .string },
        .{ .name = "config", .short = 'c', .type = .string },
    },
    .choices = &.{.{ .flag = "format", .names = std.meta.fieldNames(GraphFormat) }},
};

pub const RUN: options.Syntax = .{
    .command = "repo run",
    .help =
    \\Usage: zr repo run <task> [options]
    \\
    \\Runs a task in the repositories, in the order of their dependencies.
    \\
    \\Options:
    \\  --affected [<ref>]     Only those that have changed since this commit or branch
    \\  --repos <names>        Only these, which have commas between them
    \\  --tags <tags>          Only those with one of these tags
    \\  --param <name=value>   Give a parameter of the task a value
    \\  --input <name=value>   Answer a question of a task beforehand
    \\  --yes                  Say yes to all tasks that ask first
    \\  --non-interactive      Ask nothing. What needs a yes is left out
    \\  -j, --jobs <n>         Run at most n tasks of a repository at once
    \\  -n, --dry-run          Show what would run, and run nothing
    \\  -c, --config <path>    The file with the repositories (default: zr-repos.toml)
    \\  -h, --help             Show this help
    \\
    ,
    .flags = &members_run.flags ++ [_]options.Flag{
        .{ .name = "affected", .type = .string },
        .{ .name = "repos", .type = .string },
        .{ .name = "tags", .type = .string },
        .{ .name = "dry-run", .short = 'n', .type = .bool },
        .{ .name = "config", .short = 'c', .type = .string },
    },
    .words = &.{"task name"},
};

/// `args` begins with the subcommand.
pub fn cmdRepo(
    io: Io,
    gpa: Allocator,
    args: []const []const u8,
    globals: Globals,
    w: *Io.Writer,
    ew: *Io.Writer,
) !u8 {
    const sub = if (args.len == 0) "help" else args[0];
    const is_help = std.mem.eql(u8, sub, "help") or options.isHelp(sub);
    if (is_help and args.len < 2) {
        try w.writeAll(HELP);
        return 0;
    }
    if (is_help) return cmdRepo(io, gpa, &.{ args[1], "--help" }, globals, w, ew);
    const commands = .{
        .{ "sync", cmdRepoSync },
        .{ "status", cmdRepoStatus },
        .{ "graph", cmdRepoGraph },
        .{ "run", cmdRepoRun },
    };
    inline for (commands) |command| {
        if (std.mem.eql(u8, sub, command[0])) return command[1](io, gpa, args[1..], globals, w, ew);
    }
    const text = "repo: unknown subcommand '{s}'\n\n  Hint: sync, status, graph or run\n";
    try color.printError(ew, globals.settings.use_color, text, .{sub});
    return 1;
}

/// Goes to the folder of the zr-repos.toml and loads it. Says what is wrong if it cannot.
fn load(
    io: Io,
    gpa: Allocator,
    given: ?[]const u8,
    ew: *Io.Writer,
    use_color: bool,
) !?types.RepoWorkspaceConfig {
    const path = try project.enter(io, gpa, given, REPOS_FILE);
    defer gpa.free(path);
    return repos_parser.loadRepoConfig(io, gpa, path) catch |err| {
        const failed = "Failed to load {s}: {s}\n\n" ++
            "  Hint: zr-repos.toml has a section [repos.NAME] for each repository\n";
        try color.printError(ew, use_color, failed, .{ path, @errorName(err) });
        return null;
    };
}

/// `zr repo sync`: clones the repositories that are not there and pulls the others.
fn cmdRepoSync(
    io: Io,
    gpa: Allocator,
    args: []const []const u8,
    globals: Globals,
    w: *Io.Writer,
    ew: *Io.Writer,
) !u8 {
    var given: options.Args(SYNC) = .init(gpa);
    defer given.deinit();
    if (try given.read(args, w, ew, globals.settings.use_color)) |code| return code;
    const how: sync.Options = .{
        .only_missing = given.has("clone-missing"),
        .should_pull = !given.has("no-pull"),
    };
    const path = given.text("config") orelse globals.config;
    var config = try load(io, gpa, path, ew, globals.settings.use_color) orelse return 1;
    defer config.deinit(gpa);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const use_color = globals.settings.use_color;
    try color.printBold(w, use_color, "\nRepository Sync Results:\n\n", .{});
    const State = @FieldType(sync.Result, "state");
    var counts: std.EnumArray(State, u32) = .initFill(0);
    for (config.repos) |*repo| {
        const result = try sync.sync(io, arena.allocator(), repo, how);
        counts.getPtr(result.state).* += 1;
        const look = syncLook(result.state);
        try printColored(w, use_color, look.code, "  {s} ", .{look.icon});
        try color.printBold(w, use_color, "{s:<20}", .{result.name});
        try printColored(w, use_color, look.code, " {s}", .{look.text});
        try color.printDim(w, use_color, " ({s})\n", .{result.message});
        // The next one can take a while.
        try w.flush();
    }

    try color.printDim(w, use_color, "\nSummary: ", .{});
    var states = counts.iterator();
    while (states.next()) |entry| {
        if (entry.value.* == 0) continue;
        const words = .{ entry.value.*, @tagName(entry.key) };
        try printColored(w, use_color, syncLook(entry.key).code, "{d} {s}  ", words);
    }
    try w.writeByte('\n');
    return if (counts.get(.failed) > 0) 1 else 0;
}

const Look = struct { icon: []const u8, text: []const u8, code: []const u8 };

fn syncLook(state: @FieldType(sync.Result, "state")) Look {
    return switch (state) {
        .cloned => .{ .icon = "✓", .text = "cloned", .code = color.Code.green },
        .pulled => .{ .icon = "↑", .text = "pulled", .code = color.Code.cyan },
        .unchanged => .{ .icon = "=", .text = "up-to-date", .code = color.Code.dim },
        .skipped => .{ .icon = "-", .text = "skipped", .code = color.Code.yellow },
        .failed => .{ .icon = "✗", .text = "failed", .code = color.Code.red },
    };
}

fn printColored(
    w: *Io.Writer,
    use_color: bool,
    code: []const u8,
    comptime format: []const u8,
    args: anytype,
) !void {
    if (use_color) try w.writeAll(code);
    try w.print(format, args);
    if (use_color) try w.writeAll(color.Code.reset);
}

/// `zr repo status`: what git says of each repository.
fn cmdRepoStatus(
    io: Io,
    gpa: Allocator,
    args: []const []const u8,
    globals: Globals,
    w: *Io.Writer,
    ew: *Io.Writer,
) !u8 {
    var given: options.Args(STATUS) = .init(gpa);
    defer given.deinit();
    if (try given.read(args, w, ew, globals.settings.use_color)) |code| return code;
    const path = given.text("config") orelse globals.config;
    var config = try load(io, gpa, path, ew, globals.settings.use_color) orelse return 1;
    defer config.deinit(gpa);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const statuses = try arena.allocator().alloc(status.Status, config.repos.len);
    var is_all_clean = true;
    for (statuses, config.repos) |*one, *repo| {
        one.* = try status.read(io, arena.allocator(), repo);
        is_all_clean = is_all_clean and one.state == .clean;
    }
    if (globals.settings.as_json) {
        const json = std.json.fmt(.{ .repositories = statuses }, .{ .whitespace = .indent_2 });
        try w.print("{f}\n", .{json});
    } else {
        try color.printBold(w, globals.settings.use_color, "\nRepository Status:\n\n", .{});
        for (statuses) |*one| try printStatus(w, one, globals.settings.use_color);
        try w.writeByte('\n');
    }
    return if (is_all_clean) 0 else 1;
}

fn printStatus(w: *Io.Writer, one: *const status.Status, use_color: bool) !void {
    const code = color.Code;
    const icon, const icon_code = switch (one.state) {
        .unknown => .{ "✗", code.red },
        .clean => .{ "✓", code.green },
        .changed => .{ "⚠", code.yellow },
    };
    try printColored(w, use_color, icon_code, "  {s} ", .{icon});
    try color.printBold(w, use_color, "{s:<20}", .{one.name});
    if (one.problem) |problem| try printColored(w, use_color, code.red, " {s}", .{problem});
    if (one.branch) |branch| try printColored(w, use_color, code.cyan, " {s}", .{branch});
    if (one.ahead > 0 or one.behind > 0) {
        try w.writeAll(" [");
        if (one.ahead > 0) try printColored(w, use_color, code.green, "↑{d}", .{one.ahead});
        if (one.ahead > 0 and one.behind > 0) try w.writeByte(' ');
        if (one.behind > 0) try printColored(w, use_color, code.red, "↓{d}", .{one.behind});
        try w.writeByte(']');
    }
    if (one.modified > 0) {
        try printColored(w, use_color, code.yellow, " {d} modified", .{one.modified});
    }
    if (one.untracked > 0) try color.printDim(w, use_color, " {d} untracked", .{one.untracked});
    try w.writeByte('\n');
}

/// `zr repo graph`: which repository depends on which.
fn cmdRepoGraph(
    io: Io,
    gpa: Allocator,
    args: []const []const u8,
    globals: Globals,
    w: *Io.Writer,
    ew: *Io.Writer,
) !u8 {
    var given: options.Args(GRAPH) = .init(gpa);
    defer given.deinit();
    if (try given.read(args, w, ew, globals.settings.use_color)) |code| return code;
    const default: GraphFormat = if (globals.settings.as_json) .json else .ascii;
    const format = given.choice(GraphFormat, "format") orelse default;
    const path = given.text("config") orelse globals.config;
    var config = try load(io, gpa, path, ew, globals.settings.use_color) orelse return 1;
    defer config.deinit(gpa);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const filter: Filter = .{ .tags = given.text("tags") orelse "" };
    const use_color = globals.settings.use_color;
    const repos = try choose(arena.allocator(), &config, filter, ew, use_color) orelse return 1;
    switch (format) {
        .ascii => try printAsciiGraph(w, &config, repos, use_color),
        .dot => try printDotGraph(w, &config, repos),
        .json => try printJsonGraph(arena.allocator(), w, &config, repos),
    }
    return 0;
}

/// `zr repo run <task>`: a task in one repository after the other.
fn cmdRepoRun(
    io: Io,
    gpa: Allocator,
    args: []const []const u8,
    globals: Globals,
    w: *Io.Writer,
    ew: *Io.Writer,
) !u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const all = try withBase(arena.allocator(), args);
    var given: options.Args(RUN) = .init(gpa);
    defer given.deinit();
    if (try given.read(all, w, ew, globals.settings.use_color)) |code| return code;
    var settings = globals.settings.*;
    settings.is_dry = given.has("dry-run");
    if (!try run_answers.takeFlags(arena.allocator(), given, all, &settings, "repo run", ew)) {
        return 1;
    }
    const path = given.text("config") orelse globals.config;
    var config = try load(io, gpa, path, ew, globals.settings.use_color) orelse return 1;
    defer config.deinit(gpa);

    const filter: Filter = .{
        .repos = given.text("repos") orelse "",
        .tags = given.text("tags") orelse "",
    };
    const use_color = settings.use_color;
    const chosen = try choose(arena.allocator(), &config, filter, ew, use_color) orelse return 1;
    var folders: std.ArrayList([]const u8) = .empty;
    var names: std.ArrayList([]const u8) = .empty;
    for (chosen) |repo| {
        // The run says it if there is no such folder.
        const is_there = if (Io.Dir.cwd().access(io, repo.path, .{})) true else |_| false;
        if (is_there) if (given.text("affected")) |base| {
            const has_changed = affected.hasChanged(io, gpa, base, repo.path) catch |err| {
                const failed = "{s}: cannot compare with {s}: {s}\n";
                const words = .{ repo.name, base, @errorName(err) };
                try color.printError(ew, use_color, failed, words);
                return 1;
            };
            if (!has_changed) continue;
        };
        try folders.append(arena.allocator(), repo.path);
        try names.append(arena.allocator(), repo.name);
    }
    if (chosen.len > 0 and folders.items.len == 0) {
        try w.writeAll("No repository has changed\n");
        return 0;
    }
    return members_run.run(io, gpa, .{
        .task = given.word(0).?,
        .members = folders.items,
        .names = names.items,
        .noun = "repositories",
        .hint = "\n  Hint: zr repo sync --clone-missing\n",
        .settings = settings,
    }, w, ew);
}

/// `args` with a base for an `--affected` that has none.
fn withBase(arena: Allocator, args: []const []const u8) error{OutOfMemory}![]const []const u8 {
    var all: std.ArrayList([]const u8) = .empty;
    for (args, 0..) |arg, index| {
        try all.append(arena, arg);
        if (!std.mem.eql(u8, arg, "--affected")) continue;
        const has_base = index + 1 < args.len and !std.mem.startsWith(u8, args[index + 1], "-");
        if (!has_base) try all.append(arena, "origin/main");
    }
    return all.items;
}

/// Names with commas between them. An empty text stands for all.
const Filter = struct { repos: []const u8 = "", tags: []const u8 = "" };

/// The repositories that `filter` lets through, each after those that it depends on. Says what is
/// wrong and returns null if there are none.
fn choose(
    arena: Allocator,
    config: *const types.RepoWorkspaceConfig,
    filter: Filter,
    ew: *Io.Writer,
    use_color: bool,
) !?[]const *const Repo {
    var circle: []const []const u8 = &.{};
    const sorted = order.sort(arena, config, &circle) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.Circle => {
            try color.printError(ew, use_color, "Repositories depend on each other: ", .{});
            for (circle) |name| try ew.print("{s} → ", .{name});
            try ew.print("{s}\n", .{circle[0]});
            return null;
        },
    };
    const names = try split(arena, filter.repos);
    for (names) |name| if (config.find(name) == null) {
        try color.printError(ew, use_color, "There is no repository called \"{s}\"\n", .{name});
        return null;
    };
    const tags = try split(arena, filter.tags);
    var chosen: std.ArrayList(*const Repo) = .empty;
    for (sorted) |repo| {
        const has_tag = for (repo.tags) |tag| {
            if (order.contains(tags, tag)) break true;
        } else false;
        if (tags.len > 0 and !has_tag) continue;
        if (names.len > 0 and !order.contains(names, repo.name)) continue;
        try chosen.append(arena, repo);
    }
    if (tags.len == 0 or chosen.items.len > 0) return chosen.items;
    try color.printError(ew, use_color, "No repository has the tags \"{s}\"\n", .{filter.tags});
    return null;
}

fn split(arena: Allocator, list: []const u8) error{OutOfMemory}![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    var parts = std.mem.tokenizeAny(u8, list, ", ");
    while (parts.next()) |name| try names.append(arena, name);
    return names.items;
}

fn printAsciiGraph(
    w: *Io.Writer,
    config: *const types.RepoWorkspaceConfig,
    repos: []const *const Repo,
    use_color: bool,
) !void {
    try color.printBold(w, use_color, "\nRepository Dependency Graph:\n\n", .{});
    for (repos) |repo| {
        if (use_color) try w.writeAll(color.Code.cyan);
        try w.print("  {s}", .{repo.name});
        if (use_color) try w.writeAll(color.Code.reset);
        if (repo.tags.len > 0) {
            try color.printDim(w, use_color, " [", .{});
            for (repo.tags, 0..) |tag, index| {
                if (index > 0) try w.writeAll(", ");
                try color.printDim(w, use_color, "{s}", .{tag});
            }
            try color.printDim(w, use_color, "]", .{});
        }
        try w.writeByte('\n');

        const wanted = order.dependencies(config, repo.name);
        if (wanted.len == 0) try color.printDim(w, use_color, "    (no dependencies)\n", .{});
        for (wanted, 1..) |name, number| {
            const branch = if (number == wanted.len) "    └─ " else "    ├─ ";
            try color.printDim(w, use_color, "{s}", .{branch});
            try w.print("{s}\n", .{name});
        }
    }
    try w.writeByte('\n');
}

fn printDotGraph(
    w: *Io.Writer,
    config: *const types.RepoWorkspaceConfig,
    repos: []const *const Repo,
) !void {
    try w.writeAll("digraph repos {\n  rankdir=LR;\n  node [shape=box];\n\n");
    for (repos) |repo| {
        try w.print("  \"{s}\"", .{repo.name});
        if (repo.tags.len > 0) {
            try w.print(" [label=\"{s}\\n[", .{repo.name});
            for (repo.tags, 0..) |tag, index| {
                if (index > 0) try w.writeAll(", ");
                try w.writeAll(tag);
            }
            try w.writeAll("]\"]");
        }
        try w.writeAll(";\n");
        for (order.dependencies(config, repo.name)) |name| {
            try w.print("  \"{s}\" -> \"{s}\";\n", .{ repo.name, name });
        }
    }
    try w.writeAll("}\n");
}

fn printJsonGraph(
    arena: Allocator,
    w: *Io.Writer,
    config: *const types.RepoWorkspaceConfig,
    repos: []const *const Repo,
) !void {
    const Node = struct {
        name: []const u8,
        path: []const u8,
        tags: []const []const u8,
        dependencies: []const []const u8,
        dependents: []const []const u8,
    };
    const nodes = try arena.alloc(Node, repos.len);
    for (nodes, repos) |*node, repo| node.* = .{
        .name = repo.name,
        .path = repo.path,
        .tags = repo.tags,
        .dependencies = order.dependencies(config, repo.name),
        .dependents = try order.dependents(arena, config, repo.name),
    };
    const json = std.json.fmt(.{ .repositories = nodes }, .{ .whitespace = .indent_2 });
    try w.print("{f}\n", .{json});
}

// ============================================================================
// Tests
// ============================================================================

test "repo command help returns success" {
    const io = std.testing.io;
    const t = std.testing;

    // Create null file writers to discard output
    const null_file = try std.Io.Dir.openFileAbsolute(io, "/dev/null", .{ .mode = .write_only });
    defer null_file.close(io);

    var buf: [4096]u8 = undefined;
    var writer = null_file.writer(io, &buf);
    var err_buf: [1024]u8 = undefined;
    var err_writer = null_file.writer(io, &err_buf);

    const globals: Globals = .{ .settings = &.{ .config_path = "", .use_color = false } };
    const out = &writer.interface;
    const result = try cmdRepo(io, t.allocator, &.{"help"}, globals, out, &err_writer.interface);

    // Verify successful exit (exit code 0 means help was printed)
    try t.expectEqual(@as(u8, 0), result);
}
