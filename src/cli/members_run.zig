//! One task in several folders that have settings of their own: the members of a workspace, or
//! repositories.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const color = @import("../output/color.zig");
const columns = @import("../output/columns.zig");
const command_options = @import("options.zig");
const loader = @import("../config/loader.zig");
const run_answers = @import("run_answers.zig");
const run_options = @import("run_options.zig");
const scheduler = @import("../exec/scheduler.zig");
const common = @import("common.zig");
const Plan = @import("../exec/plan.zig");

/// What the commands that run a task here take for it.
pub const flags = run_answers.flags ++ [_]command_options.Flag{
    .{ .name = "param", .type = .string },
};

pub const Options = struct {
    task: []const u8,
    /// The folders of the members.
    members: []const []const u8,
    /// Their names, if these are not their folders.
    names: ?[]const []const u8 = null,
    /// What the texts call the members.
    noun: []const u8 = "member",
    /// What to say about a member that has no settings.
    hint: []const u8 = "",
    /// Whose members they are, for the tasks that these share.
    workspace: ?*const loader.Workspace = null,
    /// Its path of the settings does not count.
    settings: run_options.RunOptions,
};

pub const Outcome = struct { path: []const u8, success: bool };

const Member = struct { name: []const u8, folder: []const u8 };

/// `absent`: the member does not have the task. `refused`: the task needs a yes and got none.
const State = enum { passed, failed, absent, refused };

/// Runs a task in one member after the other, and leaves out those that do not have it.
pub fn run(io: Io, gpa: Allocator, options: Options, w: *Io.Writer, ew: *Io.Writer) !u8 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var group: Group = .{
        .io = io,
        .gpa = gpa,
        .arena = arena_state.allocator(),
        .options = options,
        .settings = options.settings,
        .w = w,
        .ew = ew,
    };
    var outcomes: std.ArrayList(Outcome) = .empty;
    var absent: usize = 0;
    var success = true;
    for (options.members, options.names orelse options.members) |folder, name| {
        const member: Member = .{ .name = name, .folder = folder };
        const state = group.runOne(member) catch |err| switch (err) {
            error.OutOfMemory, error.WriteFailed => |e| return e,
            else => failed: {
                try printFailure(options, member, err, ew);
                break :failed .failed;
            },
        };
        switch (state) {
            .absent => absent += 1,
            .refused => {},
            .passed, .failed => {
                const has_passed = state == .passed;
                try outcomes.append(group.arena, .{ .path = folder, .success = has_passed });
                success = success and has_passed;
            },
        }
    }
    // If nobody has the task, its name is wrong.
    if (absent == options.members.len) success = false;

    // A plan is always text.
    if (options.settings.as_json and !options.settings.is_dry) {
        const skipped = options.members.len - outcomes.items.len;
        try printOutcomes(options.task, outcomes.items, skipped, success, w);
    } else {
        try printSummary(options, outcomes.items.len, absent, success, w, ew);
    }
    return if (success) 0 else 1;
}

fn printFailure(options: Options, member: Member, err: anyerror, ew: *Io.Writer) !void {
    const use_color = options.settings.use_color;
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
        const nobody = "no {s} has the task '{s}'\n";
        const words = .{ options.noun, options.task };
        return color.printError(ew, options.settings.use_color, nobody, words);
    }
    const is_plan = options.settings.is_dry;
    if (skipped > 0 or !is_plan) try w.writeByte('\n');
    if (skipped > 0) {
        const left_out = "  ({f} without the task '{s}')\n";
        const words = .{ columns.counted(skipped, options.noun), options.task };
        try color.printDim(w, options.settings.use_color, left_out, words);
    }
    if (success) {
        if (passed == 0 or is_plan) return;
        const all = columns.counted(passed, options.noun);
        try color.printSuccess(w, options.settings.use_color, "{f} succeeded\n", .{all});
    } else {
        const some = "one or more {f} failed\n";
        try color.printError(ew, options.settings.use_color, some, .{columns.plural(options.noun)});
    }
}

const Group = struct {
    io: Io,
    gpa: Allocator,
    arena: Allocator,
    options: Options,
    /// With the answers to all questions so far, which count for the next members too.
    settings: run_options.RunOptions,
    w: *Io.Writer,
    ew: *Io.Writer,

    fn runOne(self: *Group, member: Member) !State {
        const io = self.io;
        const gpa = self.gpa;
        const w = self.w;
        const ew = self.ew;
        const task = self.options.task;
        const settings = &self.settings;
        const use_color = settings.use_color;
        settings.config_path =
            try std.fs.path.join(self.arena, &.{ member.folder, common.CONFIG_FILE });
        var config = try self.load(settings.config_path);
        defer config.deinit();
        if (self.options.workspace) |above| try loader.takeSharedTasks(&config, above);
        if (!config.tasks.contains(task)) return .absent;

        if (settings.is_dry) {
            try color.printBold(w, use_color, "\n── {s} (dry-run) ──\n", .{member.name});
        } else if (!settings.as_json) {
            try color.printBold(w, use_color, "\n── {s} ──\n", .{member.name});
        }
        const asks_on = if (settings.as_json) ew else w;
        const groups = [_]run_answers.Group{.{ .names = &.{task} }};
        const answers = try run_answers.collect(
            io,
            self.arena,
            &config,
            &groups,
            settings,
            member.name,
            asks_on,
            ew,
        ) orelse return .failed;
        if (settings.is_dry) {
            try self.printPlan(&config, answers.steps, member.folder);
            return .passed;
        }
        try self.keepAnswers(&answers);
        for (answers.refused) |name| if (std.mem.eql(u8, name, task)) {
            try color.printDim(asks_on, use_color, "  - {s} (left out)\n", .{member.name});
            return .refused;
        };

        try common.showSoFar(w, ew);
        const how = try answers.schedulerOptions(self.arena, &config, settings);
        var result = try scheduler.runSteps(io, gpa, &config, answers.steps, how);
        defer result.deinit(gpa);
        const has_passed = result.total_success;
        if (!settings.as_json) try printState(member, has_passed, use_color, w, ew);
        return if (has_passed) .passed else .failed;
    }

    /// The settings of a member. The profile of this run counts in those that have it.
    fn load(self: *const Group, path: []const u8) !loader.Config {
        const name = common.profileOf(self.arena, self.settings.profile) orelse
            return loader.load(self.io, self.gpa, path, .default);
        return loader.load(self.io, self.gpa, path, .{ .name = name }) catch |err| switch (err) {
            error.ProfileNotFound => loader.loadFromFile(self.io, self.gpa, path),
            else => err,
        };
    }

    fn keepAnswers(self: *Group, answers: *const run_answers.Answers) error{OutOfMemory}!void {
        var given = answers.given.iterator();
        while (given.next()) |one| {
            const name = try self.arena.dupe(u8, one.key_ptr.*);
            const value = try self.arena.dupe(u8, one.value_ptr.*);
            try self.settings.inputs.put(self.arena, name, value);
        }
    }

    fn printPlan(
        self: *const Group,
        config: *const loader.Config,
        steps: []const scheduler.Step,
        folder: []const u8,
    ) !void {
        const w = self.w;
        const plan: Plan = try .of(self.io, self.arena, config, steps, .{ .root = folder });
        for (plan.levels, 0..) |level, number| {
            try w.print("  Level {d}: ", .{number});
            for (level, 0..) |task, index| {
                if (index > 0) try w.writeAll(", ");
                try w.writeAll(task.name);
                if (task.skipped) |reason| try w.print(" ({s})", .{reason.text()});
            }
            try w.writeByte('\n');
        }
    }
};

fn printState(
    member: Member,
    has_passed: bool,
    use_color: bool,
    w: *Io.Writer,
    ew: *Io.Writer,
) !void {
    if (has_passed) {
        if (use_color) try w.writeAll(color.Code.bright_green);
        try w.print("  ✓ {s}\n", .{member.name});
        if (use_color) try w.writeAll(color.Code.reset);
    } else {
        if (use_color) try ew.writeAll(color.Code.bright_red);
        try ew.print("  ✗ {s}: task failed\n", .{member.name});
        if (use_color) try ew.writeAll(color.Code.reset);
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
