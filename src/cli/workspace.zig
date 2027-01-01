//! `zr workspace`: several projects in one folder, which are the members of a workspace.

const std = @import("std");
const affected = @import("affected.zig");
const color = @import("../output/color.zig");
const environ = @import("../util/environ.zig");
const members = @import("members.zig");
const members_run = @import("members_run.zig");
const options = @import("options.zig");
const project = @import("project.zig");
const run_answers = @import("run_answers.zig");
const synthetic = @import("../multirepo/synthetic.zig");
const RunOptions = @import("run_options.zig").RunOptions;

const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const HELP =
    \\Usage: zr workspace list
    \\       zr workspace run <task>
    \\       zr workspace sync [path]
    \\
    \\Several projects in one folder, the members of a workspace.
    \\
    \\  list    Show the folders of the members
    \\  run     Run a task in every member that has it
    \\  sync    Get the repositories of a zr-repos.toml, and make a workspace of them
    \\
    \\`zr --affected <ref> workspace run <task>` leaves out the members that have not changed.
    \\
;

pub const LIST: options.Syntax = .{ .command = "workspace list", .help = HELP };
pub const RUN: options.Syntax = .{
    .command = "workspace run",
    .help =
    \\Usage: zr workspace run <task> [options]
    \\
    \\Runs a task in every member of the workspace that has it.
    \\
    \\Options:
    \\  --param <name=value>   Give a parameter of the task a value
    \\  --input <name=value>   Answer a question of a task beforehand
    \\  --yes                  Say yes to all tasks that ask first
    \\  --non-interactive      Ask nothing. What needs a yes is left out
    \\  -j, --jobs <n>         Run at most n tasks of a member at once
    \\  -n, --dry-run          Show what would run, and run nothing
    \\  -h, --help             Show this help
    \\
    \\`zr --affected <ref> workspace run <task>` leaves out the members that have not changed.
    \\
    ,
    .flags = &members_run.flags,
    .words = &.{"task name"},
};
pub const SYNC: options.Syntax =
    .{ .command = "workspace sync", .help = HELP, .words = &.{"path"}, .optional = 1 };

/// `zr workspace`. `all` begins with the subcommand.
pub fn run(
    io: std.Io,
    allocator: std.mem.Allocator,
    all: []const []const u8,
    settings: *const RunOptions,
    w: *std.Io.Writer,
    ew: *std.Io.Writer,
) !u8 {
    const use_color = settings.use_color;
    if (all.len == 0 or options.isHelp(all[0])) {
        try w.writeAll(HELP);
        return if (all.len == 0) 1 else 0;
    }
    const args = all[1..];
    const Subcommand = enum { list, run, sync };
    const subcommand = std.meta.stringToEnum(Subcommand, all[0]) orelse {
        const text = "workspace: unknown subcommand '{s}'\n\n  Hint: list, run or sync\n";
        try color.printError(ew, use_color, text, .{all[0]});
        return 1;
    };
    switch (subcommand) {
        inline else => |sub| {
            const syntax = switch (sub) {
                .list => LIST,
                .run => RUN,
                .sync => SYNC,
            };
            var given: options.Args(syntax) = .init(allocator);
            defer given.deinit();
            if (try given.read(args, w, ew, use_color)) |code| return code;
            return switch (sub) {
                .list => list(io, allocator, settings, w, ew),
                .sync => cmdWorkspaceSync(io, allocator, given.word(0), w, ew, use_color),
                .run => {
                    var arena: std.heap.ArenaAllocator = .init(allocator);
                    defer arena.deinit();
                    var own = settings.*;
                    const name = syntax.command;
                    const is_right =
                        try run_answers.takeFlags(arena.allocator(), given, args, &own, name, ew);
                    if (!is_right) return 1;
                    const task = given.word(0).?;
                    const base = settings.affected;
                    return runTask(io, allocator, arena.allocator(), task, &own, base, w, ew);
                },
            };
        },
    }
}

fn list(
    io: Io,
    gpa: Allocator,
    settings: *const RunOptions,
    w: *Io.Writer,
    ew: *Io.Writer,
) !u8 {
    const use_color = settings.use_color;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const workspace = try members.load(io, arena, "workspace", settings, ew) orelse return 1;
    const folders = workspace.folders;
    if (settings.as_json) {
        const paths = try arena.alloc(struct { path: []const u8 }, folders.len);
        for (paths, folders) |*path, folder| path.* = .{ .path = folder };
        try w.print("{f}\n", .{std.json.fmt(.{ .members = paths }, .{})});
        return 0;
    }
    const kind = if (workspace.config == null) " [synthetic]" else "";
    try color.printBold(w, use_color, "Workspace Members ({d}){s}:\n", .{ folders.len, kind });
    for (folders) |folder| try w.print("  {s}\n", .{folder});
    if (folders.len > 0) return 0;
    try color.printDim(w, use_color, "  (no members found — check your glob patterns)\n", .{});
    return 0;
}

fn runTask(
    io: Io,
    gpa: Allocator,
    arena: Allocator,
    task: []const u8,
    settings: *const RunOptions,
    base: ?[]const u8,
    w: *Io.Writer,
    ew: *Io.Writer,
) !u8 {
    const command = "workspace";
    if (base) |commit| {
        const wanted: affected.Wanted = .{ .base = commit, .has_dependents = true };
        return affected.runTask(io, gpa, arena, command, task, wanted, settings, w, ew);
    }
    var workspace = try members.load(io, arena, command, settings, ew) orelse return 1;
    if (workspace.folders.len == 0) {
        const text = "workspace: no member directories found\n\n" ++
            "  Hint: Check your [workspace] members patterns\n";
        try color.printError(ew, settings.use_color, text, .{});
        return 1;
    }
    const all = try workspace.members(io, arena);
    const folders = try arena.alloc([]const u8, all.len);
    for (folders, all) |*folder, member| folder.* = member.folder;
    return members_run.run(io, gpa, .{
        .task = task,
        .members = folders,
        .workspace = workspace.settings(),
        .settings = settings.*,
    }, w, ew);
}

/// `zr workspace sync`: makes a workspace of the repositories in a zr-repos.toml.
fn cmdWorkspaceSync(
    io: std.Io,
    gpa: std.mem.Allocator,
    given: ?[]const u8,
    w: *std.Io.Writer,
    ew: *std.Io.Writer,
    use_color: bool,
) !u8 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = try project.enter(io, arena, given, "zr-repos.toml");
    std.Io.Dir.cwd().access(io, path, .{}) catch {
        const text = "workspace sync: {s} not found\n\n" ++
            "  Hint: Create a zr-repos.toml file with a section [repos.NAME] for each\n";
        try color.printError(ew, use_color, text, .{path});
        return 1;
    };
    const home = try environ.home(arena) orelse {
        try color.printError(ew, use_color, "workspace sync: " ++ environ.no_home ++ "\n", .{});
        return 1;
    };
    const first = "Building synthetic workspace from {s}...\n";
    try color.printBold(w, use_color, first, .{path});

    const workspace = synthetic.make(io, arena, path) catch |err| {
        const text = "workspace sync: failed to build synthetic workspace: {t}\n";
        try color.printError(ew, use_color, text, .{err});
        return 1;
    };
    synthetic.save(io, arena, home, &workspace) catch |err| {
        const text = "workspace sync: failed to save workspace metadata: {t}\n";
        try color.printError(ew, use_color, text, .{err});
        return 1;
    };
    const done = "\nSynthetic workspace '{s}' created successfully\n";
    try color.printSuccess(w, use_color, done, .{workspace.name});
    try w.print("  Root: {s}\n", .{workspace.root_path});
    try w.print("  Members: {d}\n", .{workspace.members.len});
    const last = "\nYou can now use 'zr graph', 'zr affected', etc. across all repos.\n";
    try color.printDim(w, use_color, last, .{});
    return 0;
}
