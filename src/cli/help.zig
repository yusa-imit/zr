//! `zr help <task>` and `zr man <task>`: renders one task's documentation from the loaded
//! config (description, command, examples, parameters, outputs, dependencies, related tasks),
//! or its man page through `output/man.zig`.
//!
//! Contract: writes the document to `w`; an unknown task name writes a hint to `ew` and returns
//! `error.TaskNotFound`. `cmdHelp` ignores its color flag. Neither function stores the config
//! or retains an allocation.

const std = @import("std");
const sailor = @import("sailor");
const config_types = @import("../config/types.zig");
const man_gen = @import("../output/man.zig");
const common = @import("common.zig");
const options = @import("options.zig");
const overview = @import("overview.zig");
const RunOptions = @import("run_options.zig").RunOptions;

const Config = config_types.Config;
const Task = config_types.Task;

pub const Command = enum { help, man };

pub fn syntaxOf(comptime command: Command) options.Syntax {
    const what = if (command == .help) "Shows what a task does" else "Prints a man page for a task";
    const name = @tagName(command);
    return .{
        .command = name,
        .help = "Usage: zr " ++ name ++ " <task>\n\n" ++ what ++
            ", with parameters and examples.\n",
        .words = &.{"task name"},
    };
}

/// `zr help`.
pub fn run(
    io: std.Io,
    gpa: std.mem.Allocator,
    args: []const []const u8,
    settings: *const RunOptions,
    w: *std.Io.Writer,
    ew: *std.Io.Writer,
) !u8 {
    if (args.len > 0) return document(io, gpa, .help, args, settings, w, ew);
    try overview.print(w, settings.use_color);
    return 0;
}

/// `zr man`.
pub fn runMan(
    io: std.Io,
    gpa: std.mem.Allocator,
    args: []const []const u8,
    settings: *const RunOptions,
    w: *std.Io.Writer,
    ew: *std.Io.Writer,
) !u8 {
    return document(io, gpa, .man, args, settings, w, ew);
}

fn document(
    io: std.Io,
    allocator: std.mem.Allocator,
    comptime command: Command,
    args: []const []const u8,
    settings: *const RunOptions,
    w: *std.Io.Writer,
    ew: *std.Io.Writer,
) !u8 {
    const use_color = settings.use_color;
    var given: options.Args(syntaxOf(command)) = .init(allocator);
    defer given.deinit();
    if (try given.read(args, w, ew, use_color)) |code| return code;
    var config = try common.loadConfig(io, allocator, settings, ew) orelse return 1;
    defer config.deinit();
    const task_name = given.word(0).?;
    const result = switch (command) {
        .help => cmdHelp(&config, task_name, use_color, w, ew),
        .man => cmdMan(&config, task_name, w, ew),
    };
    result catch |err| switch (err) {
        // It has said so.
        error.TaskNotFound => return 1,
        else => |e| return e,
    };
    return 0;
}

pub fn cmdHelp(
    config: *const Config,
    task_name: []const u8,
    _use_color: bool,
    w: anytype,
    ew: anytype,
) !void {
    _ = _use_color; // Unused for now
    // Find the task
    const task = config.tasks.get(task_name) orelse {
        try ew.print("✗ [Help]: task '{s}' not found\n\n  Hint: Run 'zr list' to see available tasks\n", .{task_name});
        return error.TaskNotFound;
    };

    // Print task name
    try w.print("{s}", .{task.name});
    try w.writeAll("\n\n");

    // Print description if available
    if (task.description) |desc| {
        const short = desc.getShort();
        try w.print("{s}", .{short});

        if (desc.getLong()) |long| {
            try w.print("\n\n{s}", .{long});
        }
        try w.writeAll("\n\n");
    }

    // Print command
    try w.writeAll("Command:");
    try w.print("\n  {s}\n\n", .{task.cmd});

    // Print examples if available
    if (task.examples) |examples| {
        if (examples.len > 0) {
            try w.writeAll("Examples:");
            try w.writeAll("\n");
            for (examples) |example| {
                try w.print("  {s}\n", .{example});
            }
            try w.writeAll("\n");
        }
    }

    // Print parameters if available
    if (task.task_params.len > 0) {
        try w.writeAll("Parameters:");
        try w.writeAll("\n");
        for (task.task_params) |param| {
            try w.print("  {s}", .{param.name});
            if (param.default == null) {
                try w.writeAll(" (required)");
            } else if (param.default) |default| {
                try w.print(" [default: {s}]", .{default});
            }
            if (param.description) |pdesc| {
                try w.print(" — {s}", .{pdesc});
            }
            try w.writeAll("\n");
        }
        try w.writeAll("\n");
    }

    // Print outputs if available
    if (task.outputs) |outputs| {
        if (outputs.count() > 0) {
            try w.writeAll("Outputs:");
            try w.writeAll("\n");

            var iter = outputs.iterator();
            while (iter.next()) |entry| {
                try w.print("  {s}", .{entry.key_ptr.*});
                try w.print(" — {s}\n", .{entry.value_ptr.*});
            }
            try w.writeAll("\n");
        }
    }

    // Print dependencies if available
    if (task.deps.len > 0) {
        try w.writeAll("Dependencies:");
        try w.writeAll("\n");
        for (task.deps) |dep| {
            try w.print("  {s}\n", .{dep});
        }
        try w.writeAll("\n");
    }

    // Print related tasks if available
    if (task.see_also) |see_also| {
        if (see_also.len > 0) {
            try w.writeAll("See also:");
            try w.writeAll("\n");
            for (see_also) |related| {
                try w.print("  {s}\n", .{related});
            }
            try w.writeAll("\n");
        }
    }
}

pub fn cmdMan(
    config: *const Config,
    task_name: []const u8,
    w: anytype,
    ew: anytype,
) !void {
    // Find the task
    const task = config.tasks.getPtr(task_name) orelse {
        try ew.print("✗ [Help]: task '{s}' not found\n\n  Hint: Run 'zr list' to see available tasks\n", .{task_name});
        return error.TaskNotFound;
    };
    try man_gen.writePage(w, task);
}

// Integration tests for help.zig exist in tests/task_documentation_test.zig
// Unit tests below verify formatting logic in isolation

test "cmdHelp returns error for non-existent task" {
    const allocator = std.testing.allocator;
    var config = Config.init(allocator);
    defer config.deinit();

    var buf: std.Io.Writer.Allocating = .init(allocator);
    defer buf.deinit();
    var err_buf: std.Io.Writer.Allocating = .init(allocator);
    defer err_buf.deinit();

    const result = cmdHelp(&config, "nonexistent", true, &buf.writer, &err_buf.writer);
    try std.testing.expectError(error.TaskNotFound, result);

    const err_output = err_buf.written();
    try std.testing.expect(std.mem.indexOf(u8, err_output, "task 'nonexistent' not found") != null);
}

test "cmdMan returns error for non-existent task" {
    const allocator = std.testing.allocator;
    var config = Config.init(allocator);
    defer config.deinit();

    var buf: std.Io.Writer.Allocating = .init(allocator);
    defer buf.deinit();
    var err_buf: std.Io.Writer.Allocating = .init(allocator);
    defer err_buf.deinit();

    const result = cmdMan(&config, "nonexistent", &buf.writer, &err_buf.writer);
    try std.testing.expectError(error.TaskNotFound, result);

    const err_output = err_buf.written();
    try std.testing.expect(std.mem.indexOf(u8, err_output, "task 'nonexistent' not found") != null);
}
