//! One task in several folders that have settings of their own: the members of a workspace, or
//! repositories.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const color = @import("../output/color.zig");
const loader = @import("../config/loader.zig");
const scheduler = @import("../exec/scheduler.zig");
const common = @import("common.zig");

pub const Options = struct {
    task: []const u8,
    /// The folders of the members.
    members: []const []const u8,
    /// Their names, if these are not their folders.
    names: ?[]const []const u8 = null,
    /// What the texts call the members.
    noun: []const u8 = "member(s)",
    /// What to say about a member that has no settings.
    hint: []const u8 = "",
    /// The settings above the members, for the tasks that they share.
    workspace: ?*const loader.Config = null,
    /// How many tasks of a member run side by side. 0 stands for one on each processor.
    max_jobs: u32,
    is_dry: bool,
    as_json: bool = false,
    use_color: bool,
};

pub const Outcome = struct { path: []const u8, success: bool };

const Member = struct { name: []const u8, folder: []const u8 };

/// Runs a task in one member after the other, and leaves out those that do not have it.
pub fn run(io: Io, gpa: Allocator, options: Options, w: *Io.Writer, ew: *Io.Writer) !u8 {
    var outcomes: std.ArrayList(Outcome) = .empty;
    defer outcomes.deinit(gpa);
    var skipped: usize = 0;
    var success = true;
    for (options.members, options.names orelse options.members) |folder, name| {
        const member: Member = .{ .name = name, .folder = folder };
        const outcome = runOne(io, gpa, options, member, w, ew) catch |err| switch (err) {
            error.OutOfMemory, error.WriteFailed => |e| return e,
            else => failed: {
                try printFailure(options, member, err, ew);
                break :failed false;
            },
        };
        const has_passed = outcome orelse {
            skipped += 1;
            continue;
        };
        try outcomes.append(gpa, .{ .path = folder, .success = has_passed });
        success = success and has_passed;
    }
    // If nobody has the task, its name is wrong.
    if (skipped == options.members.len) success = false;

    // A plan is always text.
    if (options.as_json and !options.is_dry) {
        try printOutcomes(options.task, outcomes.items, skipped, success, w);
    } else {
        try printSummary(options, outcomes.items.len, skipped, success, w, ew);
    }
    return if (success) 0 else 1;
}

fn printFailure(options: Options, member: Member, err: anyerror, ew: *Io.Writer) !void {
    const use_color = options.use_color;
    switch (err) {
        error.FileNotFound => {
            const absent = "{s}: there is no {s}/zr.toml\n{s}";
            const words = .{ member.name, member.folder, options.hint };
            try color.printError(ew, use_color, absent, words);
        },
        else => {
            const failed = "{s}: failed: {s}\n";
            try color.printError(ew, use_color, failed, .{ member.name, @errorName(err) });
        },
    }
}

fn printSummary(
    options: Options,
    passed: usize,
    skipped: usize,
    success: bool,
    w: *Io.Writer,
    ew: *Io.Writer,
) !void {
    if (skipped == options.members.len) {
        const nobody = "no {s} define task '{s}'\n";
        const words = .{ options.noun, options.task };
        return color.printError(ew, options.use_color, nobody, words);
    }
    try w.writeByte('\n');
    if (skipped > 0) {
        const left_out = "  ({d} {s} skipped — task '{s}' not defined)\n";
        const words = .{ skipped, options.noun, options.task };
        try color.printDim(w, options.use_color, left_out, words);
    }
    if (success) {
        const all = "All {d} {s} succeeded\n";
        try color.printSuccess(w, options.use_color, all, .{ passed, options.noun });
    } else {
        try color.printError(ew, options.use_color, "one or more {s} failed\n", .{options.noun});
    }
}

/// Whether the task has passed in `member`. Null if the member does not have it.
fn runOne(
    io: Io,
    gpa: Allocator,
    options: Options,
    member: Member,
    w: *Io.Writer,
    ew: *Io.Writer,
) !?bool {
    const path = try std.fs.path.join(gpa, &.{ member.folder, common.CONFIG_FILE });
    defer gpa.free(path);
    var config = try loader.loadFromFile(io, gpa, path);
    defer config.deinit();
    if (options.workspace) |above| try loader.inheritWorkspaceSharedTasks(gpa, &config, above);
    if (!config.tasks.contains(options.task)) return null;

    if (options.is_dry) {
        try color.printBold(w, options.use_color, "\n── {s} (dry-run) ──\n", .{member.name});
        try printPlan(io, gpa, &config, member.folder, options.task, w);
        return true;
    }
    if (!options.as_json) {
        try color.printBold(w, options.use_color, "\n── {s} ──\n", .{member.name});
    }
    try common.showSoFar(w, ew);
    var result = try scheduler.run(io, gpa, &config, &.{options.task}, .{
        .max_jobs = options.max_jobs,
        .keeps_stdout_clean = options.as_json,
        .project_root = member.folder,
    });
    defer result.deinit(gpa);
    if (options.as_json) return result.total_success;
    if (result.total_success) {
        if (options.use_color) try w.writeAll(color.Code.bright_green);
        try w.print("  ✓ {s}\n", .{member.name});
        if (options.use_color) try w.writeAll(color.Code.reset);
    } else {
        if (options.use_color) try ew.writeAll(color.Code.bright_red);
        try ew.print("  ✗ {s}: task failed\n", .{member.name});
        if (options.use_color) try ew.writeAll(color.Code.reset);
    }
    return result.total_success;
}

fn printPlan(
    io: Io,
    gpa: Allocator,
    config: *const loader.Config,
    folder: []const u8,
    task: []const u8,
    w: *Io.Writer,
) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const step: scheduler.Step = .{ .names = &.{task} };
    const plan = try scheduler.planDryRun(io, arena.allocator(), config, &.{step}, false, folder);
    for (plan.levels, 0..) |level, number| {
        try w.print("  Level {d}: ", .{number});
        for (level.tasks, 0..) |name, index| {
            if (index > 0) try w.writeAll(", ");
            try w.writeAll(name);
        }
        try w.writeByte('\n');
    }
}

pub fn printOutcomes(
    task: []const u8,
    members: []const Outcome,
    skipped: usize,
    success: bool,
    w: *Io.Writer,
) error{WriteFailed}!void {
    const result = .{
        .task = task,
        .members = members,
        .ran = members.len,
        .skipped = skipped,
        .success = success,
    };
    try w.print("{f}\n", .{std.json.fmt(result, .{})});
}
