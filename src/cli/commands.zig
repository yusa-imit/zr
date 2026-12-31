//! All commands of zr, with what each can take.

const std = @import("std");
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

/// The commands that `--format json` is for.
pub const with_json = [_][]const u8{
    "affected", "cache", "explain", "graph", "history",   "list",
    "repo",     "run",   "status",  "tags",  "workspace",
};

/// The commands without what follows them, such as `cache`.
pub const names = names: {
    var found: []const []const u8 = &.{};
    for (all) |one| {
        if (std.mem.findScalar(u8, one.command, ' ') == null) found = found ++ .{one.command};
    }
    break :names found[0..found.len].*;
};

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

test "all: the help of each command says in one line what it does" {
    for (&all) |*one| {
        const summary = summarize(one);
        try std.testing.expect(summary.len > 0 and summary[summary.len - 1] == '.');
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
