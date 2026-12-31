//! `zr export`: the variables of zr, or those of a task, as commands for a shell.

const std = @import("std");
const common = @import("common.zig");
const env = @import("env.zig");
const environ = @import("../util/environ.zig");
const options = @import("options.zig");
const shell_text = @import("shell_text.zig");
const stdx = @import("../stdx.zig");
const task_env = @import("../config/task_env.zig");
const RunOptions = @import("run_options.zig").RunOptions;

pub const SYNTAX: options.Syntax = .{
    .command = "export",
    .help =
    \\Usage: zr export [options]
    \\
    \\Prints the environment as commands for a shell.
    \\
    \\Options:
    \\  --task <name>     With the variables of this task
    \\  --shell <name>    bash (default), zsh, fish or powershell
    \\  -h, --help        Show this help
    \\
    \\Examples:
    \\  zr export --task build > env.sh
    \\  zr export --shell powershell > env.ps1
    \\
    ,
    .flags = &.{ .{ .name = "task", .type = .string }, .{ .name = "shell", .type = .string } },
    .choices = &.{.{ .flag = "shell", .names = std.meta.fieldNames(shell_text.Shell) }},
};

pub fn run(
    io: std.Io,
    gpa: std.mem.Allocator,
    args: []const []const u8,
    settings: *const RunOptions,
    w: *std.Io.Writer,
    ew: *std.Io.Writer,
) !u8 {
    return print(.of(io, gpa, settings, w, ew), args);
}

fn print(command: env.Command, args: []const []const u8) !u8 {
    var arena_state: std.heap.ArenaAllocator = .init(command.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var given: options.Args(SYNTAX) = .init(command.gpa);
    defer given.deinit();
    const use_color = command.settings.use_color;
    if (try given.read(args, command.w, command.ew, use_color)) |code| return code;

    var all = try environ.createMap(arena);
    if (given.text("task")) |name| {
        var config = try command.loadConfig() orelse return 1;
        defer config.deinit();
        const context = try env.contextOf(command, arena, &config, name) orelse return 1;
        const variables = try env.variablesOf(command, arena, &context) orelse return 1;
        for (try task_env.pairsOf(arena, &variables)) |pair| try all.put(pair[0], pair[1]);
    }
    const names = try arena.dupe([]const u8, all.keys());
    std.mem.sort([]const u8, names, {}, stdx.isBefore);
    const shell = given.choice(shell_text.Shell, "shell") orelse .bash;
    for (names) |name| try shell_text.writeVariable(command.w, shell, name, all.get(name).?);
    return 0;
}
