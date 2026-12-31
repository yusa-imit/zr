const std = @import("std");
const environ = @import("../util/environ.zig");
const options = @import("options.zig");
const color = @import("../output/color.zig");
const platform = @import("../util/platform.zig");
const loader = @import("../config/loader.zig");
const types = @import("../config/types.zig");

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
    .choices = &.{.{ .flag = "shell", .names = std.meta.fieldNames(ShellFormat) }},
};

/// Export environment variables in shell-sourceable format
pub fn cmdExport(
    io: std.Io,
    allocator: std.mem.Allocator,
    args: []const []const u8,
    config_path: []const u8,
    w: *std.Io.Writer,
    ew: *std.Io.Writer,
    use_color: bool,
) !u8 {
    var given: options.Args(SYNTAX) = .init(allocator);
    defer given.deinit();
    if (try given.read(args, w, ew, use_color)) |code| return code;
    const task_name = given.text("task");
    const shell_format = given.choice(ShellFormat, "shell") orelse .bash;

    // Get system environment
    var env_map = try environ.createMap(allocator);
    defer env_map.deinit();

    // If task specified, load config and merge task env
    if (task_name) |task| {
        var cfg = loader.loadFromFile(io, allocator, config_path) catch |err| {
            try color.printError(ew, use_color, "✗ [export]: failed to load config: {}\n\n  Hint: Ensure a valid zr.toml exists or use --config <path>\n", .{err});
            return 1;
        };
        defer cfg.deinit();

        // Find task
        const task_def = cfg.tasks.get(task) orelse {
            try color.printError(ew, use_color, "✗ [export]: task '{s}' not found\n\n  Hint: Run 'zr list' to see available tasks\n", .{task});
            return 1;
        };

        // Merge task env (env is [][2][]const u8)
        for (task_def.env) |kv| {
            try env_map.put(kv[0], kv[1]);
        }
    }

    // Export in shell format
    try exportShellFormat(allocator, &env_map, shell_format, w);
    return 0;
}

const ShellFormat = enum {
    bash,
    zsh,
    fish,
    powershell,
};

fn exportShellFormat(
    allocator: std.mem.Allocator,
    env_map: *std.process.Environ.Map,
    format: ShellFormat,
    w: anytype,
) !void {
    // Collect and sort keys
    var keys = std.ArrayList([]const u8).empty;
    defer keys.deinit(allocator);

    var it = env_map.iterator();
    while (it.next()) |entry| {
        try keys.append(allocator, entry.key_ptr.*);
    }

    std.mem.sort([]const u8, keys.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);

    // Print in shell format
    for (keys.items) |key| {
        const value = env_map.get(key).?;
        switch (format) {
            .bash, .zsh => {
                // bash/zsh: export KEY="value"
                try w.print("export {s}=\"", .{key});
                try writeEscaped(value, w, .bash);
                try w.writeAll("\"\n");
            },
            .fish => {
                // fish: set -gx KEY "value"
                try w.print("set -gx {s} \"", .{key});
                try writeEscaped(value, w, .fish);
                try w.writeAll("\"\n");
            },
            .powershell => {
                // PowerShell: $env:KEY = "value"
                try w.print("$env:{s} = \"", .{key});
                try writeEscaped(value, w, .powershell);
                try w.writeAll("\"\n");
            },
        }
    }
}

fn writeEscaped(value: []const u8, w: anytype, format: ShellFormat) !void {
    for (value) |c| {
        switch (format) {
            .bash, .zsh => {
                // Escape $ " \ and backticks
                if (c == '$' or c == '"' or c == '\\' or c == '`') {
                    try w.writeByte('\\');
                }
                try w.writeByte(c);
            },
            .fish => {
                // Escape " \ and $
                if (c == '"' or c == '\\' or c == '$') {
                    try w.writeByte('\\');
                }
                try w.writeByte(c);
            },
            .powershell => {
                // Escape " and `
                if (c == '"') {
                    try w.writeByte('`');
                } else if (c == '`') {
                    try w.writeByte('`');
                }
                try w.writeByte(c);
            },
        }
    }
}

test "cmdExport: bash format escaping" {
    const allocator = std.testing.allocator;
    var buf: std.Io.Writer.Allocating = .init(allocator);
    defer buf.deinit();

    const test_value = "hello $USER \"world\" `cmd`";
    try writeEscaped(test_value, &buf.writer, .bash);

    const expected = "hello \\$USER \\\"world\\\" \\`cmd\\`";
    try std.testing.expectEqualStrings(expected, buf.written());
}

test "cmdExport: fish format escaping" {
    const allocator = std.testing.allocator;
    var buf: std.Io.Writer.Allocating = .init(allocator);
    defer buf.deinit();

    const test_value = "value with \"quotes\" and $var";
    try writeEscaped(test_value, &buf.writer, .fish);

    const expected = "value with \\\"quotes\\\" and \\$var";
    try std.testing.expectEqualStrings(expected, buf.written());
}

test "cmdExport: powershell format escaping" {
    const allocator = std.testing.allocator;
    var buf: std.Io.Writer.Allocating = .init(allocator);
    defer buf.deinit();

    const test_value = "value with \"quotes\" and `backticks`";
    try writeEscaped(test_value, &buf.writer, .powershell);

    const expected = "value with `\"quotes`\" and ``backticks``";
    try std.testing.expectEqualStrings(expected, buf.written());
}
