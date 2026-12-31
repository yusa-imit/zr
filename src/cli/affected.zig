//! `zr affected`: a task in the members of a workspace that have changed.

const std = @import("std");
const color = @import("../output/color.zig");
const members = @import("members.zig");
const members_run = @import("members_run.zig");
const options = @import("options.zig");
const run_answers = @import("run_answers.zig");
const RunOptions = @import("run_options.zig").RunOptions;

const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const SYNTAX: options.Syntax = .{
    .command = "affected",
    .help =
    \\Usage: zr affected <task> [options]
    \\       zr affected --list [options]
    \\
    \\Runs a task in the workspace members that have changed.
    \\
    \\Options:
    \\  --base <ref>              Compare with this commit or branch (default: HEAD)
    \\  --include-dependents      Also the members that depend on a changed one
    \\  --include-dependencies    Also the members that a changed one depends on
    \\  --exclude-self            Not the changed ones themselves
    \\  --list                    Only list the members
    \\  --param <name=value>      Give a parameter of the task a value
    \\  --input <name=value>      Answer a question of a task beforehand
    \\  --yes                     Say yes to all tasks that ask first
    \\  --non-interactive         Ask nothing. What needs a yes is left out
    \\  -h, --help                Show this help
    \\
    \\Examples:
    \\  zr affected test --base origin/main
    \\  zr affected lint --include-dependents
    \\  zr affected --list --base main
    \\
    ,
    .flags = &members_run.flags ++ [_]options.Flag{
        .{ .name = "base", .type = .string },
        .{ .name = "include-dependents", .type = .bool },
        .{ .name = "include-dependencies", .type = .bool },
        .{ .name = "exclude-self", .type = .bool },
        .{ .name = "list", .type = .bool },
    },
    .words = &.{"task name"},
    .optional = 1,
};

/// Which members.
pub const Wanted = struct {
    /// A commit or a branch.
    base: []const u8,
    has_dependents: bool = false,
    has_needed: bool = false,
    has_changed: bool = true,
};

/// `zr affected`.
pub fn run(
    io: Io,
    gpa: Allocator,
    args: []const []const u8,
    globals: *const RunOptions,
    w: *Io.Writer,
    ew: *Io.Writer,
) !u8 {
    var given: options.Args(SYNTAX) = .init(gpa);
    defer given.deinit();
    if (try given.read(args, w, ew, globals.use_color)) |code| return code;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var settings = globals.*;
    if (!try run_answers.takeFlags(arena, given, args, &settings, "affected", ew)) return 1;
    const task = if (given.has("list")) null else given.word(0) orelse {
        const text = "affected: missing task name\n\n  Hint: zr affected --help\n";
        try color.printError(ew, settings.use_color, text, .{});
        return 1;
    };
    return runTask(io, gpa, arena, "affected", task, .{
        .base = given.text("base") orelse "HEAD",
        .has_dependents = given.has("include-dependents") or given.has("exclude-self"),
        .has_needed = given.has("include-dependencies"),
        .has_changed = !given.has("exclude-self"),
    }, &settings, w, ew);
}

/// Runs `task` in the members that are `wanted`. Without a task, lists them.
pub fn runTask(
    io: Io,
    gpa: Allocator,
    arena: Allocator,
    command: []const u8,
    task: ?[]const u8,
    wanted: Wanted,
    settings: *const RunOptions,
    w: *Io.Writer,
    ew: *Io.Writer,
) !u8 {
    const use_color = settings.use_color;
    var workspace = try members.load(io, gpa, arena, command, settings, ew) orelse return 1;
    defer workspace.deinit();
    const all = try workspace.members(io, arena);
    const base = wanted.base;
    const marks = try members.markChanged(io, arena, all, base, command, use_color, ew) orelse
        return 1;
    const has_changed = try arena.dupe(bool, marks);
    if (wanted.has_dependents) members.markDependents(all, marks);
    if (!wanted.has_changed) unmark(marks, has_changed);
    if (wanted.has_needed) members.markNeeded(all, marks);
    // One that has changed can be needed too.
    if (!wanted.has_changed) unmark(marks, has_changed);
    var folders: std.ArrayList([]const u8) = .empty;
    for (all, marks) |member, mark| if (mark) try folders.append(arena, member.folder);

    const as_json = settings.as_json;
    const name = task orelse {
        if (as_json) {
            try w.print("{f}\n", .{std.json.fmt(.{ .affected = folders.items }, .{})});
        } else if (folders.items.len == 0) {
            try color.printSuccess(w, use_color, "No affected projects found\n", .{});
        } else {
            try printFolders(folders.items, use_color, w);
        }
        return 0;
    };
    if (folders.items.len == 0) {
        if (as_json) {
            try members_run.printOutcomes(name, &.{}, 0, true, w);
        } else {
            const text = "No affected projects — nothing to run\n";
            try color.printSuccess(w, use_color, text, .{});
        }
        return 0;
    }
    if (!as_json) try printFolders(folders.items, use_color, w);
    return members_run.run(io, gpa, .{
        .task = name,
        .members = folders.items,
        .workspace = if (workspace.config) |*config| config else null,
        .settings = settings.*,
    }, w, ew);
}

fn unmark(marks: []bool, others: []const bool) void {
    for (marks, others) |*mark, other| mark.* = mark.* and !other;
}

fn printFolders(folders: []const []const u8, use_color: bool, w: *Io.Writer) !void {
    try color.printHeader(w, use_color, "Affected projects ({d}):\n", .{folders.len});
    for (folders) |folder| try w.print("  • {s}\n", .{folder});
}
