//! All commands of zr, with what each can take.

const std = @import("std");
const Io = std.Io;
const color = @import("../output/color.zig");
const alias = @import("alias.zig");
const cache = @import("cache.zig");
const help = @import("help.zig");
const options = @import("options.zig");
const repo = @import("repo.zig");
const history = @import("history.zig");
const workflow = @import("workflow.zig");
const run_command = @import("run_command.zig");
const run_options = @import("run_options.zig");
const workspace = @import("workspace.zig");
const Syntax = options.Syntax;

/// `cache clear` stands here beside `cache`.
pub const all = [_]Syntax{
    @import("affected.zig").SYNTAX,
    .{ .command = "alias", .help = alias.HELP },
    .{ .command = "alias add", .help = alias.HELP, .words = &.{ "name", "command" } },
    .{ .command = "alias list", .help = alias.HELP },
    .{ .command = "alias remove", .help = alias.HELP, .words = &.{"alias"} },
    .{ .command = "alias show", .help = alias.HELP, .words = &.{"alias"} },
    .{ .command = "cache", .help = cache.HELP },
    cache.CLEAR,
    cache.STATUS,
    @import("cd.zig").SYNTAX,
    @import("clean.zig").SYNTAX,
    @import("completion.zig").SYNTAX,
    @import("env.zig").SYNTAX,
    @import("explain.zig").SYNTAX,
    @import("export.zig").SYNTAX,
    @import("graph.zig").SYNTAX,
    help.syntaxOf(.help),
    history.SYNTAX,
    .{ .command = "history clear", .help = history.SYNTAX.help },
    .{ .command = "history stats", .help = history.SYNTAX.help },
    @import("init.zig").SYNTAX,
    @import("list.zig").SYNTAX,
    help.syntaxOf(.man),
    .{ .command = "repo", .help = repo.HELP },
    repo.GRAPH,
    repo.RUN,
    repo.STATUS,
    repo.SYNC,
    .{
        .command = "run",
        .help = run_command.HELP,
        .flags = &run_options.flags,
        .words = &.{"task name"},
    },
    @import("shell_hook.zig").SYNTAX,
    @import("show.zig").SYNTAX,
    @import("status.zig").SYNTAX,
    @import("tags.zig").SYNTAX,
    @import("upgrade.zig").SYNTAX,
    @import("validate.zig").SYNTAX,
    .{ .command = "version", .help = "Usage: zr version\n\nShows the version of zr.\n" },
    @import("watch.zig").SYNTAX,
    @import("which.zig").SYNTAX,
    workflow.SYNTAX,
    .{ .command = "workspace", .help = workspace.HELP },
    workspace.LIST,
    workspace.RUN,
    workspace.SYNC,
};

/// How a command starts. `args` are the words after its name.
pub const Run = *const fn (
    io: Io,
    gpa: std.mem.Allocator,
    args: []const []const u8,
    settings: *const run_options.RunOptions,
    w: *Io.Writer,
    ew: *Io.Writer,
) anyerror!u8;

pub const Group = enum {
    tasks,
    folders,
    settings,
    zr,

    pub fn title(group: Group) []const u8 {
        return switch (group) {
            .tasks => "Tasks",
            .folders => "Several folders",
            .settings => "Settings",
            .zr => "zr itself",
        };
    }
};

/// A command without the ones that belong to it, such as `cache`.
pub const Command = struct {
    name: []const u8,
    group: Group,
    run: Run,
    /// Whether `--format json` means something to it.
    has_json: bool = false,
    /// Whether `--affected` does.
    has_members: bool = false,
    /// When `--dry-run` is safe, because it only shows what it would do, or only reads anyway.
    has_preview: Subcommands = .none,
    /// When it has nothing to do with a zr.toml that is there.
    is_outside: Subcommands = .none,
};

const Subcommands = union(enum) {
    all,
    none,
    only: []const []const u8,

    /// `args` are the words after the command.
    pub fn have(self: Subcommands, args: []const []const u8) bool {
        const names_with_it = switch (self) {
            .all => return true,
            .none => return false,
            .only => |some| some,
        };
        if (args.len == 0) return false;
        for (names_with_it) |name| if (std.mem.eql(u8, name, args[0])) return true;
        return false;
    }
};

/// In the order in which `zr --help` shows them.
pub const top = [_]Command{
    .{ .name = "run", .group = .tasks, .run = run, .has_json = true, .has_preview = .all },
    .{ .name = "watch", .group = .tasks, .run = @import("watch.zig").run },
    .{ .name = "workflow", .group = .tasks, .run = workflow.run, .has_preview = .all },
    .{
        .name = "list",
        .group = .tasks,
        .run = @import("list.zig").run,
        .has_json = true,
        .has_preview = .all,
    },
    .{ .name = "show", .group = .tasks, .run = @import("show.zig").run, .has_preview = .all },
    .{ .name = "which", .group = .tasks, .run = @import("which.zig").run, .has_preview = .all },
    .{
        .name = "explain",
        .group = .tasks,
        .run = @import("explain.zig").run,
        .has_json = true,
        .has_preview = .all,
    },
    .{
        .name = "graph",
        .group = .tasks,
        .run = @import("graph.zig").run,
        .has_json = true,
        .has_members = true,
        .has_preview = .all,
    },
    .{
        .name = "tags",
        .group = .tasks,
        .run = @import("tags.zig").run,
        .has_json = true,
        .has_preview = .all,
    },
    .{
        .name = "status",
        .group = .tasks,
        .run = @import("status.zig").run,
        .has_json = true,
        .has_preview = .all,
    },
    .{ .name = "history", .group = .tasks, .run = history.run, .has_json = true },
    .{ .name = "env", .group = .tasks, .run = @import("env.zig").run, .has_preview = .all },
    .{ .name = "export", .group = .tasks, .run = @import("export.zig").run, .has_preview = .all },
    .{ .name = "help", .group = .tasks, .run = help.run, .has_preview = .all },
    .{ .name = "man", .group = .tasks, .run = help.runMan, .has_preview = .all },
    .{
        .name = "workspace",
        .group = .folders,
        .run = workspace.run,
        .has_json = true,
        .has_members = true,
        .has_preview = .{ .only = &.{ "run", "list" } },
        .is_outside = .{ .only = &.{"sync"} },
    },
    .{
        .name = "affected",
        .group = .folders,
        .run = @import("affected.zig").run,
        .has_json = true,
        .has_preview = .all,
    },
    .{ .name = "cd", .group = .folders, .run = @import("cd.zig").run },
    .{
        .name = "repo",
        .group = .folders,
        .run = repo.run,
        .has_json = true,
        .has_members = true,
        .has_preview = .{ .only = &.{"run"} },
        .is_outside = .all,
    },
    .{
        .name = "init",
        .group = .settings,
        .run = @import("init.zig").run,
        .has_preview = .all,
        .is_outside = .all,
    },
    .{
        .name = "validate",
        .group = .settings,
        .run = @import("validate.zig").run,
        .has_preview = .all,
    },
    .{ .name = "alias", .group = .settings, .run = alias.run },
    .{ .name = "completion", .group = .settings, .run = @import("completion.zig").run },
    .{ .name = "shell-hook", .group = .settings, .run = @import("shell_hook.zig").run },
    .{ .name = "cache", .group = .zr, .run = cache.run, .has_json = true },
    .{ .name = "clean", .group = .zr, .run = @import("clean.zig").run, .has_preview = .all },
    .{ .name = "upgrade", .group = .zr, .run = @import("upgrade.zig").run },
    .{ .name = "version", .group = .zr, .run = version },
};

fn run(
    io: Io,
    gpa: std.mem.Allocator,
    args: []const []const u8,
    settings: *const run_options.RunOptions,
    w: *Io.Writer,
    ew: *Io.Writer,
) !u8 {
    return run_command.run(io, gpa, args, settings.*, w, ew);
}

fn version(
    _: Io,
    _: std.mem.Allocator,
    args: []const []const u8,
    settings: *const run_options.RunOptions,
    w: *Io.Writer,
    ew: *Io.Writer,
) !u8 {
    if (args.len == 0 or options.isHelp(args[0])) {
        try @import("overview.zig").printVersion(w, settings.use_color);
        return 0;
    }
    const text = "version: '{s}': it only shows the version of zr since 2.0.0\n\n" ++
        "  Hint: zr 1.114.0 is the last version that can raise the one of a package\n";
    try color.printError(ew, settings.use_color, text, .{args[0]});
    return 1;
}

/// The names of `top`.
pub const names = names: {
    var found: [top.len][]const u8 = undefined; // Each is set below.
    for (&found, top) |*name, command| name.* = command.name;
    break :names found;
};

/// The one called `name`, or null.
pub fn get(name: []const u8) ?*const Command {
    for (&top) |*one| if (std.mem.eql(u8, one.name, name)) return one;
    return null;
}

pub fn find(command: []const u8) ?*const Syntax {
    for (&all) |*one| if (std.mem.eql(u8, one.command, command)) return one;
    return null;
}

/// What the help of `syntax` says of `name`, which is an option or the end of the command.
pub fn describe(syntax: *const Syntax, name: []const u8) ?[]const u8 {
    var lines = std.mem.tokenizeScalar(u8, syntax.help, '\n');
    while (lines.next()) |line| {
        const text = std.mem.trimStart(u8, line, " ");
        const gap = std.mem.find(u8, text, "  ") orelse continue;
        var forms = std.mem.splitSequence(u8, text[0..gap], ", ");
        while (forms.next()) |form| {
            const end = std.mem.findAny(u8, form, " =[") orelse form.len;
            if (!std.mem.eql(u8, form[0..end], name)) continue;
            return std.mem.trimStart(u8, text[gap..], " ");
        }
    }
    return null;
}

/// What the command does, which is the first sentence after the usage.
pub fn summarize(syntax: *const Syntax) []const u8 {
    const start = std.mem.find(u8, syntax.help, "\n\n") orelse return "";
    const text = syntax.help[start + 2 ..];
    const line = text[0 .. std.mem.findScalar(u8, text, '\n') orelse text.len];
    return if (std.mem.find(u8, line, ". ")) |end| line[0 .. end + 1] else line;
}

test "top: all commands that stand alone" {
    var count: usize = 0;
    for (all) |one| {
        if (std.mem.findScalar(u8, one.command, ' ') != null) continue;
        count += 1;
        try std.testing.expect(get(one.command) != null);
    }
    try std.testing.expectEqual(top.len, count);
}

test "all: the help of each command says in one line what it does" {
    for (&all) |*one| {
        const summary = summarize(one);
        try std.testing.expect(summary.len > 0 and summary[summary.len - 1] == '.');
        // So that `zr --help` fits into a window.
        try std.testing.expect(summary.len <= 62);
        try std.testing.expectEqual(one, find(one.command).?);
        const space = std.mem.findScalarLast(u8, one.command, ' ') orelse continue;
        try std.testing.expect(find(one.command[0..space]) != null);
    }
    try std.testing.expect(find("cache") != null and find("cach") == null);
}

test "describe and summarize: read the help" {
    const syntax: Syntax = .{
        .command = "find",
        .help =
        \\Usage: zr find
        \\
        \\Finds it. That can take some time, because
        \\
        \\  --name=<text>  With this name
        \\  -a, --all      Hidden ones too
        \\  --slow[=<ms>]  Slow ones
        \\
        ,
    };
    try std.testing.expectEqualStrings("With this name", describe(&syntax, "--name").?);
    try std.testing.expectEqualStrings("Hidden ones too", describe(&syntax, "--all").?);
    try std.testing.expectEqualStrings("Hidden ones too", describe(&syntax, "-a").?);
    try std.testing.expectEqualStrings("Slow ones", describe(&syntax, "--slow").?);
    try std.testing.expect(describe(&syntax, "--al") == null);
    try std.testing.expectEqualStrings("Finds it.", summarize(&syntax));
}
