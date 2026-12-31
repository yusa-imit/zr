//! `zr repo`: several repositories, which a zr-repos.toml names.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Parser = @import("sailor").arg.Parser;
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
const Repo = types.RepoConfig;

const REPOS_FILE = "zr-repos.toml";

/// The options that zr reads for all commands.
pub const Globals = struct {
    config: ?[]const u8 = null,
    max_jobs: u32 = 0,
    is_verbose: bool = false,
    as_json: bool = false,
    use_color: bool,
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
    const sub = if (args.len == 0) "" else args[0];
    const rest = if (args.len == 0) args else args[1..];
    for (rest) |arg| {
        if (!std.mem.eql(u8, arg, "--help") and !std.mem.eql(u8, arg, "-h")) continue;
        return cmdRepo(io, gpa, &.{ "help", sub }, globals, w, ew);
    }
    const commands = .{
        .{ "sync", cmdRepoSync, printSyncHelp },
        .{ "status", cmdRepoStatus, printStatusHelp },
        .{ "graph", cmdRepoGraph, printGraphHelp },
        .{ "run", cmdRepoRun, printRunHelp },
    };
    inline for (commands) |command| {
        const name, const run, const printHelpOf = command;
        if (std.mem.eql(u8, sub, name)) return run(io, gpa, rest, globals, w, ew);
        const is_help = std.mem.eql(u8, sub, "help") and rest.len > 0;
        if (is_help and std.mem.eql(u8, rest[0], name)) {
            try printHelpOf(w, globals.use_color);
            return 0;
        }
    }
    for ([_][]const u8{ "", "help", "--help", "-h" }) |name| {
        if (!std.mem.eql(u8, sub, name)) continue;
        try printHelp(w, globals.use_color);
        return 0;
    }
    try color.printError(
        ew,
        globals.use_color,
        "repo: unknown subcommand '{s}'\n\n" ++
            "  Hint: zr repo sync | zr repo status | zr repo graph | zr repo run\n",
        .{sub},
    );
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
    var parser: Parser(&.{
        .{ .name = "clone-missing", .type = .bool },
        .{ .name = "no-pull", .type = .bool },
        .{ .name = "config", .short = 'c', .type = .string },
    }) = .init(gpa);
    defer parser.deinit();
    if (!try options.read(&parser, args, "repo sync", ew, globals.use_color)) return 1;
    const how: sync.SyncOptions = .{
        .clone_missing = parser.getBool("clone-missing", false),
        .pull = !parser.getBool("no-pull", false),
        .verbose = globals.is_verbose,
    };
    const given = if (parser.get("config")) |value| try value.asString() else globals.config;
    var config = try load(io, gpa, given, ew, globals.use_color) orelse return 1;
    defer config.deinit(gpa);

    // Sync repos
    const statuses = sync.syncRepos(io, gpa, &config, how) catch |err| {
        try color.printError(ew, globals.use_color, "Sync failed: {s}\n", .{@errorName(err)});
        return 1;
    };
    defer {
        for (statuses) |*s| {
            if (s.message) |msg| gpa.free(msg);
        }
        gpa.free(statuses);
    }

    // Print results
    try color.printBold(w, globals.use_color, "\nRepository Sync Results:\n", .{});
    try w.print("\n", .{});

    var cloned: u32 = 0;
    var pulled: u32 = 0;
    var unchanged: u32 = 0;
    var skipped: u32 = 0;
    var failed: u32 = 0;

    for (statuses) |s| {
        const icon = switch (s.state) {
            .cloned => "✓",
            .pulled => "↑",
            .unchanged => "=",
            .skipped => "-",
            .failed => "✗",
        };

        const state_code = switch (s.state) {
            .cloned => color.Code.green,
            .pulled => color.Code.cyan,
            .unchanged => color.Code.dim,
            .skipped => color.Code.yellow,
            .failed => color.Code.red,
        };

        if (globals.use_color) try w.writeAll(state_code);
        try w.print("  {s} ", .{icon});
        if (globals.use_color) try w.writeAll(color.Code.reset);

        try color.printBold(w, globals.use_color, "{s:<20}", .{s.name});

        const state_str = switch (s.state) {
            .cloned => "cloned",
            .pulled => "pulled",
            .unchanged => "up-to-date",
            .skipped => "skipped",
            .failed => "failed",
        };

        if (globals.use_color) try w.writeAll(state_code);
        try w.print(" {s}", .{state_str});
        if (globals.use_color) try w.writeAll(color.Code.reset);

        if (s.message) |msg| {
            try color.printDim(w, globals.use_color, " ({s})", .{msg});
        }
        try w.print("\n", .{});

        switch (s.state) {
            .cloned => cloned += 1,
            .pulled => pulled += 1,
            .unchanged => unchanged += 1,
            .skipped => skipped += 1,
            .failed => failed += 1,
        }
    }

    try w.print("\n", .{});
    try color.printDim(w, globals.use_color, "Summary: ", .{});
    if (cloned > 0) {
        if (globals.use_color) try w.writeAll(color.Code.green);
        try w.print("{d} cloned  ", .{cloned});
        if (globals.use_color) try w.writeAll(color.Code.reset);
    }
    if (pulled > 0) {
        if (globals.use_color) try w.writeAll(color.Code.cyan);
        try w.print("{d} pulled  ", .{pulled});
        if (globals.use_color) try w.writeAll(color.Code.reset);
    }
    if (unchanged > 0) try color.printDim(w, globals.use_color, "{d} unchanged  ", .{unchanged});
    if (skipped > 0) {
        if (globals.use_color) try w.writeAll(color.Code.yellow);
        try w.print("{d} skipped  ", .{skipped});
        if (globals.use_color) try w.writeAll(color.Code.reset);
    }
    if (failed > 0) {
        if (globals.use_color) try ew.writeAll(color.Code.red);
        try ew.print("{d} failed  ", .{failed});
        if (globals.use_color) try ew.writeAll(color.Code.reset);
    }
    try w.print("\n", .{});

    return if (failed > 0) 1 else 0;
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
    var parser: Parser(&.{.{ .name = "config", .short = 'c', .type = .string }}) = .init(gpa);
    defer parser.deinit();
    if (!try options.read(&parser, args, "repo status", ew, globals.use_color)) return 1;
    const given = if (parser.get("config")) |value| try value.asString() else globals.config;
    var config = try load(io, gpa, given, ew, globals.use_color) orelse return 1;
    defer config.deinit(gpa);

    // Get statuses
    const statuses = status.getRepoStatuses(io, gpa, &config) catch |err| {
        try color.printError(ew, globals.use_color, "Status check failed: {s}\n", .{@errorName(err)});
        return 1;
    };
    defer {
        for (statuses) |*s| {
            var s_mut = s.*;
            s_mut.deinit(gpa);
        }
        gpa.free(statuses);
    }

    // Print results
    try color.printBold(w, globals.use_color, "\nRepository Status:\n", .{});
    try w.print("\n", .{});

    var has_issues = false;

    for (statuses) |s| {
        if (!s.exists) {
            if (globals.use_color) try w.writeAll(color.Code.red);
            try w.print("  ✗ {s:<20} not found\n", .{s.name});
            if (globals.use_color) try w.writeAll(color.Code.reset);
            has_issues = true;
            continue;
        }

        const icon: []const u8 = if (s.clean) "✓" else "⚠";
        const icon_code = if (s.clean) color.Code.green else color.Code.yellow;

        if (globals.use_color) try w.writeAll(icon_code);
        try w.print("  {s} ", .{icon});
        if (globals.use_color) try w.writeAll(color.Code.reset);

        try color.printBold(w, globals.use_color, "{s:<20}", .{s.name});

        if (s.branch) |branch| {
            if (globals.use_color) try w.writeAll(color.Code.cyan);
            try w.print(" {s}", .{branch});
            if (globals.use_color) try w.writeAll(color.Code.reset);
        }

        if (s.ahead > 0 or s.behind > 0) {
            try w.print(" [", .{});
            if (s.ahead > 0) {
                if (globals.use_color) try w.writeAll(color.Code.green);
                try w.print("↑{d}", .{s.ahead});
                if (globals.use_color) try w.writeAll(color.Code.reset);
            }
            if (s.ahead > 0 and s.behind > 0) try w.print(" ", .{});
            if (s.behind > 0) {
                if (globals.use_color) try w.writeAll(color.Code.red);
                try w.print("↓{d}", .{s.behind});
                if (globals.use_color) try w.writeAll(color.Code.reset);
            }
            try w.print("]", .{});
        }

        if (globals.is_verbose or !s.clean) {
            if (s.modified > 0) {
                if (globals.use_color) try w.writeAll(color.Code.yellow);
                try w.print(" {d} modified", .{s.modified});
                if (globals.use_color) try w.writeAll(color.Code.reset);
            }
            if (s.untracked > 0) {
                try color.printDim(w, globals.use_color, " {d} untracked", .{s.untracked});
            }
        }

        try w.print("\n", .{});

        if (!s.clean) {
            has_issues = true;
        }
    }

    try w.print("\n", .{});

    return if (has_issues) 1 else 0;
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
    var parser: Parser(&.{
        .{ .name = "format", .short = 'f', .type = .string },
        .{ .name = "tags", .type = .string },
        .{ .name = "config", .short = 'c', .type = .string },
    }) = .init(gpa);
    defer parser.deinit();
    if (!try options.read(&parser, args, "repo graph", ew, globals.use_color)) return 1;
    const Format = enum { ascii, dot, json };
    const name = parser.getString("format", if (globals.as_json) "json" else "ascii");
    const format = std.meta.stringToEnum(Format, name) orelse {
        const unknown = "Unknown format: {s} (use ascii, dot, or json)\n";
        try color.printError(ew, globals.use_color, unknown, .{name});
        return 1;
    };
    const given = if (parser.get("config")) |value| try value.asString() else globals.config;
    var config = try load(io, gpa, given, ew, globals.use_color) orelse return 1;
    defer config.deinit(gpa);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const filter: Filter = .{ .tags = parser.getString("tags", "") };
    const repos = try choose(arena.allocator(), &config, filter, ew, globals.use_color) orelse
        return 1;
    switch (format) {
        .ascii => try printAsciiGraph(w, &config, repos, globals.use_color),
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
    var parser: Parser(&.{
        .{ .name = "affected", .type = .string },
        .{ .name = "repos", .type = .string },
        .{ .name = "tags", .type = .string },
        .{ .name = "dry-run", .short = 'n', .type = .bool },
        .{ .name = "config", .short = 'c', .type = .string },
    }) = .init(gpa);
    defer parser.deinit();
    const all = try withBase(arena.allocator(), args);
    if (!try options.read(&parser, all, "repo run", ew, globals.use_color)) return 1;
    if (parser.positional.items.len != 1) {
        const usage = "repo run: one task is needed\n\n  Hint: zr repo run <task> [options]\n";
        try color.printError(ew, globals.use_color, usage, .{});
        return 1;
    }
    const given = if (parser.get("config")) |value| try value.asString() else globals.config;
    var config = try load(io, gpa, given, ew, globals.use_color) orelse return 1;
    defer config.deinit(gpa);

    const filter: Filter = .{
        .repos = parser.getString("repos", ""),
        .tags = parser.getString("tags", ""),
    };
    const chosen = try choose(arena.allocator(), &config, filter, ew, globals.use_color) orelse
        return 1;
    var folders: std.ArrayList([]const u8) = .empty;
    var names: std.ArrayList([]const u8) = .empty;
    for (chosen) |repo| {
        // The run says it if there is no such folder.
        const is_there = if (Io.Dir.cwd().access(io, repo.path, .{})) true else |_| false;
        if (is_there) if (parser.get("affected")) |value| {
            const base = try value.asString();
            const has_changed = affected.hasChanged(io, gpa, base, repo.path) catch |err| {
                const failed = "{s}: cannot compare with {s}: {s}\n";
                const words = .{ repo.name, base, @errorName(err) };
                try color.printError(ew, globals.use_color, failed, words);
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
        .task = parser.positional.items[0],
        .members = folders.items,
        .names = names.items,
        .noun = "repositories",
        .hint = "\n  Hint: zr repo sync --clone-missing\n",
        .max_jobs = globals.max_jobs,
        .is_dry = parser.getBool("dry-run", false),
        .as_json = globals.as_json,
        .use_color = globals.use_color,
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

fn printHelp(w: *Io.Writer, use_color: bool) !void {
    try color.printBold(w, use_color, "zr repo", .{});
    try w.print(" - Multi-repository management\n\n", .{});
    try color.printBold(w, use_color, "Usage:\n", .{});
    try w.print("  zr repo <command> [options]\n\n", .{});
    try color.printBold(w, use_color, "Commands:\n", .{});
    try w.print("  sync         Sync all repositories (clone missing, pull updates)\n", .{});
    try w.print("  status       Show git status of all repositories\n", .{});
    try w.print("  graph        Show cross-repo dependency graph\n", .{});
    try w.print("  run          Run a task across multiple repositories\n", .{});
    try w.print("\n", .{});
    try color.printDim(w, use_color, "For more help on a command: zr repo <command> --help\n", .{});
}

fn printSyncHelp(w: *Io.Writer, use_color: bool) !void {
    try color.printBold(w, use_color, "zr repo sync", .{});
    try w.print(" - Sync all repositories\n\n", .{});
    try color.printBold(w, use_color, "Usage:\n", .{});
    try w.print("  zr repo sync [options]\n\n", .{});
    try color.printBold(w, use_color, "Options:\n", .{});
    try w.print("  --clone-missing     Only clone repos that don't exist (skip pull)\n", .{});
    try w.print("  --no-pull           Don't pull updates for existing repos\n", .{});
    try w.print("  --verbose, -v       Show detailed output\n", .{});
    try w.print("  --config, -c <path> Path to zr-repos.toml (default: zr-repos.toml)\n", .{});
    try w.print("  --help, -h          Show this help message\n", .{});
}

fn printStatusHelp(w: *Io.Writer, use_color: bool) !void {
    try color.printBold(w, use_color, "zr repo status", .{});
    try w.print(" - Show git status of all repositories\n\n", .{});
    try color.printBold(w, use_color, "Usage:\n", .{});
    try w.print("  zr repo status [options]\n\n", .{});
    try color.printBold(w, use_color, "Options:\n", .{});
    try w.print("  --verbose, -v       Show detailed file counts for all repos\n", .{});
    try w.print("  --config, -c <path> Path to zr-repos.toml (default: zr-repos.toml)\n", .{});
    try w.print("  --help, -h          Show this help message\n", .{});
}

fn printGraphHelp(w: *Io.Writer, use_color: bool) !void {
    try color.printBold(w, use_color, "zr repo graph", .{});
    try w.print(" - Show cross-repo dependency graph\n\n", .{});
    try color.printBold(w, use_color, "Usage:\n", .{});
    try w.print("  zr repo graph [options]\n\n", .{});
    try color.printBold(w, use_color, "Options:\n", .{});
    try w.print("  --format, -f <fmt>  Output format: ascii (default), dot, json\n", .{});
    try w.print("  --tags <tags>       Filter repos by tags (comma-separated)\n", .{});
    try w.print("  --config, -c <path> Path to zr-repos.toml (default: zr-repos.toml)\n", .{});
    try w.print("  --help, -h          Show this help message\n", .{});
    try w.print("\n", .{});
    try color.printBold(w, use_color, "Examples:\n", .{});
    try w.print("  zr repo graph              # ASCII tree view\n", .{});
    try w.print("  zr repo graph -f dot       # Graphviz DOT format\n", .{});
    try w.print("  zr repo graph -f json      # JSON format\n", .{});
    try w.print("  zr repo graph --tags=api   # Only repos tagged 'api'\n", .{});
}

fn printRunHelp(w: *Io.Writer, use_color: bool) !void {
    try color.printBold(w, use_color, "zr repo run", .{});
    try w.print(" - Run a task across multiple repositories\n\n", .{});
    try color.printBold(w, use_color, "Usage:\n", .{});
    try w.print("  zr repo run <task> [options]\n\n", .{});
    try color.printBold(w, use_color, "Options:\n", .{});
    try w.print("  --affected [ref]    Only run on affected repositories (git diff-based)\n", .{});
    try w.print("  --repos <list>      Filter to specific repositories (comma-separated)\n", .{});
    try w.print("  --tags <tags>       Filter by tags (comma-separated)\n", .{});
    try w.print("  --jobs, -j <n>      Number of parallel jobs (default: auto)\n", .{});
    try w.print("  --dry-run, -n       Show execution plan without running\n", .{});
    try w.print("  --verbose, -v       Show detailed output\n", .{});
    try w.print("  --config, -c <path> Path to zr-repos.toml (default: zr-repos.toml)\n", .{});
    try w.print("  --help, -h          Show this help message\n", .{});
    try w.print("\n", .{});
    try color.printBold(w, use_color, "Examples:\n", .{});
    try w.print("  zr repo run build                        # Run 'build' in all repos\n", .{});
    try w.print("  zr repo run test --affected              # Run 'test' only in affected repos\n", .{});
    try w.print("  zr repo run lint --repos=api,frontend    # Run 'lint' in specific repos\n", .{});
    try w.print("  zr repo run deploy --tags=backend        # Run 'deploy' in repos tagged 'backend'\n", .{});
    try w.print("  zr repo run build --dry-run              # Show execution order without running\n", .{});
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

    const result = try cmdRepo(io, t.allocator, &.{"help"}, .{ .use_color = false }, &writer.interface, &err_writer.interface);

    // Verify successful exit (exit code 0 means help was printed)
    try t.expectEqual(@as(u8, 0), result);
}
