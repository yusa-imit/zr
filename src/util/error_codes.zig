/// Error code system for standardized error messages across zr.
/// Each error has a unique code (E001, E002, etc.) for documentation lookup.
const std = @import("std");

/// Error code enum with all known error categories.
pub const ErrorCode = enum(u16) {
    // Config errors (E001-E099)
    config_parse_error = 1,
    config_not_found = 2,
    config_syntax_error = 3,
    config_invalid_field = 4,
    config_missing_required = 5,
    config_circular_dependency = 6,
    config_duplicate_task = 7,
    config_invalid_expression = 8,
    config_import_failed = 9,
    config_invalid_task_name = 10,

    // Task errors (E100-E199)
    task_not_found = 100,
    task_failed = 101,
    task_timeout = 102,
    task_missing_dependency = 103,
    task_invalid_command = 104,
    task_execution_error = 105,

    // Workflow errors (E200-E299)
    workflow_not_found = 200,
    workflow_invalid_stage = 201,
    workflow_matrix_error = 202,

    // System errors (E500-E599)
    system_io_error = 500,
    system_permission_denied = 501,
    system_out_of_memory = 502,

    pub fn format(code: ErrorCode, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("E{d:0>3}", .{@backingInt(code)});
    }
};

/// Error detail with code, message, hint, and optional context.
pub const ErrorDetail = struct {
    code: ErrorCode,
    message: []const u8,
    hint: ?[]const u8 = null,
    context: ?[]const u8 = null,
    file_path: ?[]const u8 = null,
    line: ?usize = null,
    column: ?usize = null,

    /// Format the error detail with colors and structure.
    pub fn print(
        self: ErrorDetail,
        writer: anytype,
        use_color: bool,
    ) !void {
        const color = @import("../output/color.zig");

        // Error symbol and code (build manually to avoid writer type issues)
        if (use_color) {
            try writer.writeAll("\x1b[91m"); // bright red
            try writer.writeAll("✗");
            try writer.writeAll("\x1b[0m"); // reset
            try writer.writeAll(" ");
        } else {
            try writer.writeAll("✗ ");
        }
        // Format error code manually to avoid Zig 0.15 format ambiguity
        try writer.print("[E{d:0>3}]: {s}\n", .{ @backingInt(self.code), self.message });

        // Location info if available
        if (self.file_path) |path| {
            try writer.writeAll("\n  ");
            if (use_color) {
                try writer.writeAll(color.Code.dim);
            }
            try writer.print("at {s}", .{path});
            if (self.line) |line| {
                try writer.print(":{d}", .{line});
                if (self.column) |col| {
                    try writer.print(":{d}", .{col});
                }
            }
            if (use_color) {
                try writer.writeAll(color.Code.reset);
            }
            try writer.writeAll("\n");
        }

        // Context snippet if available
        if (self.context) |ctx| {
            try writer.writeAll("\n  ");
            if (use_color) {
                try writer.writeAll(color.Code.dim);
            }
            try writer.print("{s}", .{ctx});
            if (use_color) {
                try writer.writeAll(color.Code.reset);
            }
            try writer.writeAll("\n");
        }

        // Hint for resolution
        if (self.hint) |hint| {
            try writer.writeAll("\n  ");
            if (use_color) {
                try writer.writeAll(color.Code.cyan);
            }
            try writer.print("Hint: {s}", .{hint});
            if (use_color) {
                try writer.writeAll(color.Code.reset);
            }
            try writer.writeAll("\n");
        }

        try writer.writeAll("\n");
    }
};

// Tests
const testing = std.testing;

test "ErrorCode format" {
    var buf: [256]u8 = undefined;
    // Format using the manual approach to match the actual usage
    const result = try std.fmt.bufPrint(&buf, "E{d:0>3}", .{@backingInt(ErrorCode.task_not_found)});
    try testing.expectEqualStrings("E100", result);

    const result2 = try std.fmt.bufPrint(&buf, "E{d:0>3}", .{@backingInt(ErrorCode.config_parse_error)});
    try testing.expectEqualStrings("E001", result2);
}

test "ErrorDetail print without colors" {
    var buf: [1024]u8 = undefined;
    var stream: std.Io.Writer = .fixed(&buf);
    const writer = &stream;

    const err = ErrorDetail{
        .code = .task_not_found,
        .message = "build",
        .hint = "Run 'zr list' to see all tasks",
    };

    try err.print(writer, false);
    const output = stream.buffered();

    try testing.expect(std.mem.indexOf(u8, output, "E100") != null);
    try testing.expect(std.mem.indexOf(u8, output, "build") != null);
    try testing.expect(std.mem.indexOf(u8, output, "Hint:") != null);
}

test "ErrorDetail print with location" {
    var buf: [1024]u8 = undefined;
    var stream: std.Io.Writer = .fixed(&buf);
    const writer = &stream;

    const err = ErrorDetail{
        .code = .config_syntax_error,
        .message = "Expected '=' after key",
        .file_path = "zr.toml",
        .line = 42,
        .column = 10,
        .context = "tasks.build",
        .hint = "Add '=' between the key and value",
    };

    try err.print(writer, false);
    const output = stream.buffered();

    try testing.expect(std.mem.indexOf(u8, output, "zr.toml:42:10") != null);
    try testing.expect(std.mem.indexOf(u8, output, "tasks.build") != null);
}
