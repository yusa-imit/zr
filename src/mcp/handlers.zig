// src/mcp/handlers.zig
//
// MCP tool handlers - maps MCP tool calls to existing CLI functions
// All 9 MCP tools have real implementations

const std = @import("std");
const fs_util = @import("../util/fs_util.zig");
const list = @import("../cli/list.zig");
const show = @import("../cli/show.zig");
const validate = @import("../cli/validate.zig");
const graph = @import("../cli/graph.zig");
const run = @import("../cli/run.zig");
const workflow = @import("../cli/run.zig"); // workflow is in run.zig
const estimate = @import("../cli/estimate.zig");
const init_cli = @import("../cli/init.zig");

/// Tool handler result
pub const ToolResult = struct {
    /// JSON string result (owned by caller)
    json: []const u8,
    /// Exit code
    exit_code: u8,

    pub fn deinit(self: *ToolResult, allocator: std.mem.Allocator) void {
        allocator.free(self.json);
    }
};

/// Handle MCP tool call
pub fn handleTool(
    io: std.Io,
    allocator: std.mem.Allocator,
    tool_name: []const u8,
    params_json: ?[]const u8,
) !ToolResult {
    if (std.mem.eql(u8, tool_name, "run_task")) {
        return try handleRunTask(io, allocator, params_json orelse "{}");
    } else if (std.mem.eql(u8, tool_name, "list_tasks")) {
        return try handleListTasks(io, allocator, params_json orelse "{}");
    } else if (std.mem.eql(u8, tool_name, "show_task")) {
        return try handleShowTask(io, allocator, params_json orelse "{}");
    } else if (std.mem.eql(u8, tool_name, "validate_config")) {
        return try handleValidateConfig(io, allocator, params_json orelse "{}");
    } else if (std.mem.eql(u8, tool_name, "show_graph")) {
        return try handleShowGraph(io, allocator, params_json orelse "{}");
    } else if (std.mem.eql(u8, tool_name, "run_workflow")) {
        return try handleRunWorkflow(io, allocator, params_json orelse "{}");
    } else if (std.mem.eql(u8, tool_name, "task_history")) {
        return try handleTaskHistory(io, allocator, params_json orelse "{}");
    } else if (std.mem.eql(u8, tool_name, "estimate_duration")) {
        return try handleEstimateDuration(io, allocator, params_json orelse "{}");
    } else if (std.mem.eql(u8, tool_name, "generate_config")) {
        return try handleGenerateConfig(io, allocator, params_json orelse "{}");
    }

    return error.MethodNotFound;
}

/// Parse JSON string field from params
fn parseStringParam(params_json: []const u8, field_name: []const u8, default_value: []const u8) []const u8 {
    const search = std.fmt.allocPrint(std.heap.page_allocator, "\"{s}\":", .{field_name}) catch return default_value;
    defer std.heap.page_allocator.free(search);

    if (std.mem.indexOf(u8, params_json, search)) |start_idx| {
        const value_start = start_idx + search.len;
        if (value_start >= params_json.len) return default_value;

        // Skip whitespace
        var i = value_start;
        while (i < params_json.len and (params_json[i] == ' ' or params_json[i] == '\t')) : (i += 1) {}

        if (i >= params_json.len) return default_value;

        // String value: extract between quotes
        if (params_json[i] == '"') {
            i += 1;
            const str_start = i;
            while (i < params_json.len and params_json[i] != '"') : (i += 1) {}
            if (i > str_start) {
                return params_json[str_start..i];
            }
        }
    }

    return default_value;
}

/// Create a buffered writer for an ArrayList
fn createBufferedWriter(buf: *std.ArrayList(u8)) std.io.FixedBufferStream([]u8) {
    // Use a FixedBufferStream to write to a dynamically growing buffer
    // We'll use the ArrayList's internal buffer
    return std.io.fixedBufferStream(@as([]u8, buf.items[0..buf.items.len]));
}

// ────────────────────────────────────────────────────────────────────────────
// Individual tool handlers
// ────────────────────────────────────────────────────────────────────────────

fn handleListTasks(io: std.Io, allocator: std.mem.Allocator, params_json: []const u8) !ToolResult {
    const config_path = parseStringParam(params_json, "config_path", "zr.toml");
    const filter_pattern_str = parseStringParam(params_json, "filter_pattern", "");
    const filter_pattern = if (filter_pattern_str.len > 0) filter_pattern_str else null;

    // Create temporary file for stdout/stderr
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const stdout_path = "mcp_stdout.txt";
    const stderr_path = "mcp_stderr.txt";

    const stdout_file = try tmp_dir.dir.createFile(io, stdout_path, .{ .read = true });
    defer stdout_file.close(io);
    const stderr_file = try tmp_dir.dir.createFile(io, stderr_path, .{ .read = true });
    defer stderr_file.close(io);

    var stdout_buf: [8192]u8 = undefined;
    var stderr_buf: [4096]u8 = undefined;
    var stdout_writer = stdout_file.writer(io, &stdout_buf);
    var stderr_writer = stderr_file.writer(io, &stderr_buf);

    // Call real CLI function with JSON output enabled
    const exit_code = list.cmdList(
        io,
        allocator,
        config_path,
        true, // json_output = true
        false, // tree_mode = false
        filter_pattern,
        null, // filter_tags
        null, // exclude_tags
        false, // profiles_only = false
        false, // members_only = false
        false, // fuzzy_search = false
        false, // group_by_tags = false
        null, // recent_count = null
        null, // frequent_count = null
        null, // slow_threshold_ms = null
        null, // search_description = null
        false, // show_status = false (not relevant for MCP JSON output)
        false, // show_cache = false (not relevant for MCP JSON output)
        false, // show_env = false (not relevant for MCP JSON output)
        false, // verbose = false (not relevant for MCP JSON output)
        null, // sort_by = null (not relevant for MCP JSON output)
        false, // show_all = false (not relevant for MCP JSON output)
        null, // group_filter = null
        false, // show_source = false (not relevant for MCP JSON output)
        false, // show_last_run_tags = false (not relevant for MCP JSON output)
        &stdout_writer.interface,
        &stderr_writer.interface,
        false, // use_color = false
    ) catch |err| {
        const error_json = try std.fmt.allocPrint(allocator,
            \\{{"success":false,"error":"{s}"}}
        , .{@errorName(err)});
        return ToolResult{ .json = error_json, .exit_code = 1 };
    };

    // Flush writers
    stdout_writer.interface.flush() catch {};
    stderr_writer.interface.flush() catch {};

    // Read back the output
    try stdout_file.seekTo(0);
    const output = try fs_util.readToEndAlloc(io, stdout_file, allocator, 1024 * 1024); // 1MB max
    errdefer allocator.free(output);

    // cmdList returns JSON directly, so just return it
    if (exit_code == 0 and output.len > 0) {
        return ToolResult{
            .json = output,
            .exit_code = exit_code,
        };
    } else {
        allocator.free(output);
        try stderr_file.seekTo(0);
        const err_output = try fs_util.readToEndAlloc(io, stderr_file, allocator, 64 * 1024); // 64KB max
        defer allocator.free(err_output);

        const error_json = try std.fmt.allocPrint(allocator,
            \\{{"success":false,"message":"{s}"}}
        , .{if (err_output.len > 0) err_output else "Command failed"});
        return ToolResult{ .json = error_json, .exit_code = exit_code };
    }
}

fn handleShowTask(io: std.Io, allocator: std.mem.Allocator, params_json: []const u8) !ToolResult {
    const task_name = parseStringParam(params_json, "task", "");
    const config_path = parseStringParam(params_json, "config_path", "zr.toml");

    if (task_name.len == 0) {
        const error_json = try allocator.dupe(u8,
            \\{"success":false,"error":"task parameter is required"}
        );
        return ToolResult{ .json = error_json, .exit_code = 1 };
    }

    // Create temporary file for stdout/stderr
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const stdout_path = "mcp_stdout.txt";
    const stderr_path = "mcp_stderr.txt";

    const stdout_file = try tmp_dir.dir.createFile(io, stdout_path, .{ .read = true });
    defer stdout_file.close(io);
    const stderr_file = try tmp_dir.dir.createFile(io, stderr_path, .{ .read = true });
    defer stderr_file.close(io);

    var stdout_buf: [8192]u8 = undefined;
    var stderr_buf: [4096]u8 = undefined;
    var stdout_writer = stdout_file.writer(io, &stdout_buf);
    var stderr_writer = stderr_file.writer(io, &stderr_buf);

    const output_opts = show.ShowOutputOptions{};
    const exit_code = show.cmdShow(
        io,
        allocator,
        task_name,
        config_path,
        &stdout_writer.interface,
        &stderr_writer.interface,
        false, // use_color = false
        false, // output_flag = false (MCP always shows metadata, not output)
        output_opts,
    ) catch |err| {
        const error_json = try std.fmt.allocPrint(allocator,
            \\{{"success":false,"error":"{s}"}}
        , .{@errorName(err)});
        return ToolResult{ .json = error_json, .exit_code = 1 };
    };

    // Flush writers
    stdout_writer.interface.flush() catch {};
    stderr_writer.interface.flush() catch {};

    if (exit_code == 0) {
        try stdout_file.seekTo(0);
        const output_text = try fs_util.readToEndAlloc(io, stdout_file, allocator, 1024 * 1024); // 1MB max
        defer allocator.free(output_text);

        // Simple JSON escaping for newlines and quotes
        var escaped = std.ArrayList(u8).empty;
        defer escaped.deinit(allocator);
        for (output_text) |c| {
            switch (c) {
                '"' => try escaped.appendSlice(allocator, "\\\""),
                '\\' => try escaped.appendSlice(allocator, "\\\\"),
                '\n' => try escaped.appendSlice(allocator, "\\n"),
                '\r' => try escaped.appendSlice(allocator, "\\r"),
                '\t' => try escaped.appendSlice(allocator, "\\t"),
                else => try escaped.append(allocator, c),
            }
        }

        const result_json = try std.fmt.allocPrint(allocator,
            \\{{"success":true,"task":"{s}","output":"{s}"}}
        , .{ task_name, escaped.items });
        return ToolResult{ .json = result_json, .exit_code = exit_code };
    } else {
        const error_json = try std.fmt.allocPrint(allocator,
            \\{{"success":false,"error":"Task '{s}' not found"}}
        , .{task_name});
        return ToolResult{ .json = error_json, .exit_code = exit_code };
    }
}

// Stub implementations for remaining handlers (to be implemented in future commits)

fn handleRunTask(io: std.Io, allocator: std.mem.Allocator, params_json: []const u8) !ToolResult {
    const task_name = parseStringParam(params_json, "task", "");
    const config_path = parseStringParam(params_json, "config_path", "zr.toml");

    if (task_name.len == 0) {
        const error_json = try allocator.dupe(u8,
            \\{"success":false,"error":"task parameter is required"}
        );
        return ToolResult{ .json = error_json, .exit_code = 1 };
    }

    // Create temporary file for stdout/stderr
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const stdout_path = "mcp_stdout.txt";
    const stderr_path = "mcp_stderr.txt";

    const stdout_file = try tmp_dir.dir.createFile(io, stdout_path, .{ .read = true });
    defer stdout_file.close(io);
    const stderr_file = try tmp_dir.dir.createFile(io, stderr_path, .{ .read = true });
    defer stderr_file.close(io);

    var stdout_buf: [8192]u8 = undefined;
    var stderr_buf: [4096]u8 = undefined;
    var stdout_writer = stdout_file.writer(io, &stdout_buf);
    var stderr_writer = stderr_file.writer(io, &stderr_buf);

    // Call run command
    var empty_params = std.StringHashMap([]const u8).init(allocator);
    defer empty_params.deinit();
    var empty_cli_env = std.StringHashMap([]const u8).init(allocator);
    defer empty_cli_env.deinit();
    const exit_code = run.cmdRun(
        io,
        allocator,
        task_name,
        null, // profile_name
        false, // dry_run
        false, // force_run
        0, // max_jobs (0 = use all cores)
        config_path,
        false, // json_output
        false, // monitor
        &stdout_writer.interface,
        &stderr_writer.interface,
        false, // use_color
        null, // task_control
        .{}, // filter_options
        false, // silent_override
        false, // show_env
        empty_params,
        &.{},
        false, // notify_override
        false, // only_mode
        false, // show_outputs
        std.StringHashMap([]const u8).init(allocator),
        false, // non_interactive
        false, // yes_confirm
        empty_cli_env,
        &.{}, // cli_env_files
        &.{}, // runtime_tags
        null, // junit_path
        false, // output_on_failure
        true,
        false, // show_summary
    ) catch |err| {
        const error_json = try std.fmt.allocPrint(allocator,
            \\{{"success":false,"error":"{s}"}}
        , .{@errorName(err)});
        return ToolResult{ .json = error_json, .exit_code = 1 };
    };

    // Flush writers
    stdout_writer.interface.flush() catch {};
    stderr_writer.interface.flush() catch {};

    if (exit_code == 0) {
        try stdout_file.seekTo(0);
        const output_text = try fs_util.readToEndAlloc(io, stdout_file, allocator, 1024 * 1024); // 1MB max
        defer allocator.free(output_text);

        // Escape output for JSON
        var escaped = std.ArrayList(u8).empty;
        defer escaped.deinit(allocator);
        for (output_text) |c| {
            switch (c) {
                '"' => try escaped.appendSlice(allocator, "\\\""),
                '\\' => try escaped.appendSlice(allocator, "\\\\"),
                '\n' => try escaped.appendSlice(allocator, "\\n"),
                '\r' => try escaped.appendSlice(allocator, "\\r"),
                '\t' => try escaped.appendSlice(allocator, "\\t"),
                else => try escaped.append(allocator, c),
            }
        }

        const result_json = try std.fmt.allocPrint(allocator,
            \\{{"success":true,"task":"{s}","output":"{s}"}}
        , .{ task_name, escaped.items });
        return ToolResult{ .json = result_json, .exit_code = exit_code };
    } else {
        try stderr_file.seekTo(0);
        const err_output = try fs_util.readToEndAlloc(io, stderr_file, allocator, 64 * 1024); // 64KB max
        defer allocator.free(err_output);

        const error_json = try std.fmt.allocPrint(allocator,
            \\{{"success":false,"task":"{s}","error":"Task execution failed"}}
        , .{task_name});
        return ToolResult{ .json = error_json, .exit_code = exit_code };
    }
}

fn handleValidateConfig(io: std.Io, allocator: std.mem.Allocator, params_json: []const u8) !ToolResult {
    const config_path = parseStringParam(params_json, "config_path", "zr.toml");

    // Create temporary file for stdout/stderr
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const stdout_path = "mcp_stdout.txt";
    const stderr_path = "mcp_stderr.txt";

    const stdout_file = try tmp_dir.dir.createFile(io, stdout_path, .{ .read = true });
    defer stdout_file.close(io);
    const stderr_file = try tmp_dir.dir.createFile(io, stderr_path, .{ .read = true });
    defer stderr_file.close(io);

    var stdout_buf: [8192]u8 = undefined;
    var stderr_buf: [4096]u8 = undefined;
    var stdout_writer = stdout_file.writer(io, &stdout_buf);
    var stderr_writer = stderr_file.writer(io, &stderr_buf);

    const exit_code = validate.cmdValidate(
        io,
        allocator,
        config_path,
        .{ .strict = false, .show_schema = false },
        &stdout_writer.interface,
        &stderr_writer.interface,
        false, // use_color = false
    ) catch |err| {
        const error_json = try std.fmt.allocPrint(allocator,
            \\{{"success":false,"error":"{s}"}}
        , .{@errorName(err)});
        return ToolResult{ .json = error_json, .exit_code = 1 };
    };

    // Flush writers
    stdout_writer.interface.flush() catch {};
    stderr_writer.interface.flush() catch {};

    if (exit_code == 0) {
        const result_json = try allocator.dupe(u8,
            \\{"success":true,"message":"Configuration is valid"}
        );
        return ToolResult{ .json = result_json, .exit_code = exit_code };
    } else {
        try stderr_file.seekTo(0);
        const err_output = try fs_util.readToEndAlloc(io, stderr_file, allocator, 64 * 1024); // 64KB max
        defer allocator.free(err_output);

        // Escape the error output for JSON
        var escaped = std.ArrayList(u8).empty;
        defer escaped.deinit(allocator);
        for (err_output) |c| {
            switch (c) {
                '"' => try escaped.appendSlice(allocator, "\\\""),
                '\\' => try escaped.appendSlice(allocator, "\\\\"),
                '\n' => try escaped.appendSlice(allocator, "\\n"),
                '\r' => try escaped.appendSlice(allocator, "\\r"),
                '\t' => try escaped.appendSlice(allocator, "\\t"),
                else => try escaped.append(allocator, c),
            }
        }

        const error_json = try std.fmt.allocPrint(allocator,
            \\{{"success":false,"errors":"{s}"}}
        , .{escaped.items});
        return ToolResult{ .json = error_json, .exit_code = exit_code };
    }
}

fn handleShowGraph(io: std.Io, allocator: std.mem.Allocator, params_json: []const u8) !ToolResult {
    const config_path = parseStringParam(params_json, "config_path", "zr.toml");
    const format_str = parseStringParam(params_json, "format", "ascii");

    // Create temporary file for stdout/stderr
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const stdout_path = "mcp_stdout.txt";
    const stderr_path = "mcp_stderr.txt";

    const stdout_file = try tmp_dir.dir.createFile(io, stdout_path, .{ .read = true });
    defer stdout_file.close(io);
    const stderr_file = try tmp_dir.dir.createFile(io, stderr_path, .{ .read = true });
    defer stderr_file.close(io);

    var stdout_buf: [8192]u8 = undefined;
    var stderr_buf: [4096]u8 = undefined;
    var stdout_writer = stdout_file.writer(io, &stdout_buf);
    var stderr_writer = stderr_file.writer(io, &stderr_buf);

    // Build args array with format flag
    const format_arg = try std.fmt.allocPrint(allocator, "--format={s}", .{format_str});
    defer allocator.free(format_arg);
    const config_arg = try std.fmt.allocPrint(allocator, "--config={s}", .{config_path});
    defer allocator.free(config_arg);
    const args = [_][]const u8{ format_arg, config_arg };

    const exit_code = graph.graphCommand(
        io,
        allocator,
        &args,
        &stdout_writer.interface,
        &stderr_writer.interface,
        false, // use_color = false
    ) catch |err| {
        const error_json = try std.fmt.allocPrint(allocator,
            \\{{"success":false,"error":"{s}"}}
        , .{@errorName(err)});
        return ToolResult{ .json = error_json, .exit_code = 1 };
    };

    // Flush writers
    stdout_writer.interface.flush() catch {};
    stderr_writer.interface.flush() catch {};

    if (exit_code == 0) {
        try stdout_file.seekTo(0);
        const output_text = try fs_util.readToEndAlloc(io, stdout_file, allocator, 1024 * 1024); // 1MB max
        defer allocator.free(output_text);

        // Escape the graph output for JSON
        var escaped = std.ArrayList(u8).empty;
        defer escaped.deinit(allocator);
        for (output_text) |c| {
            switch (c) {
                '"' => try escaped.appendSlice(allocator, "\\\""),
                '\\' => try escaped.appendSlice(allocator, "\\\\"),
                '\n' => try escaped.appendSlice(allocator, "\\n"),
                '\r' => try escaped.appendSlice(allocator, "\\r"),
                '\t' => try escaped.appendSlice(allocator, "\\t"),
                else => try escaped.append(allocator, c),
            }
        }

        const result_json = try std.fmt.allocPrint(allocator,
            \\{{"success":true,"graph":"{s}","format":"{s}"}}
        , .{ escaped.items, format_str });
        return ToolResult{ .json = result_json, .exit_code = exit_code };
    } else {
        try stderr_file.seekTo(0);
        const err_output = try fs_util.readToEndAlloc(io, stderr_file, allocator, 64 * 1024); // 64KB max
        defer allocator.free(err_output);

        const error_json = try std.fmt.allocPrint(allocator,
            \\{{"success":false,"error":"{s}"}}
        , .{if (err_output.len > 0) err_output else "Graph generation failed"});
        return ToolResult{ .json = error_json, .exit_code = exit_code };
    }
}

fn handleRunWorkflow(io: std.Io, allocator: std.mem.Allocator, params_json: []const u8) !ToolResult {
    const workflow_name = parseStringParam(params_json, "workflow", "");
    const config_path = parseStringParam(params_json, "config_path", "zr.toml");

    if (workflow_name.len == 0) {
        const error_json = try allocator.dupe(u8,
            \\{"success":false,"error":"workflow parameter is required"}
        );
        return ToolResult{ .json = error_json, .exit_code = 1 };
    }

    // Create temporary file for stdout/stderr
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const stdout_path = "mcp_stdout.txt";
    const stderr_path = "mcp_stderr.txt";

    const stdout_file = try tmp_dir.dir.createFile(io, stdout_path, .{ .read = true });
    defer stdout_file.close(io);
    const stderr_file = try tmp_dir.dir.createFile(io, stderr_path, .{ .read = true });
    defer stderr_file.close(io);

    var stdout_buf: [8192]u8 = undefined;
    var stderr_buf: [4096]u8 = undefined;
    var stdout_writer = stdout_file.writer(io, &stdout_buf);
    var stderr_writer = stderr_file.writer(io, &stderr_buf);

    // Call workflow command
    const exit_code = run.cmdWorkflow(
        io,
        allocator,
        workflow_name,
        null, // profile_name
        false, // dry_run
        0, // max_jobs (0 = use all cores)
        config_path,
        false, // matrix_show
        &stdout_writer.interface,
        &stderr_writer.interface,
        false, // use_color
        .{}, // filter_options
        false, // silent_override
        &.{},
    ) catch |err| {
        const error_json = try std.fmt.allocPrint(allocator,
            \\{{"success":false,"error":"{s}"}}
        , .{@errorName(err)});
        return ToolResult{ .json = error_json, .exit_code = 1 };
    };

    // Flush writers
    stdout_writer.interface.flush() catch {};
    stderr_writer.interface.flush() catch {};

    if (exit_code == 0) {
        try stdout_file.seekTo(0);
        const output_text = try fs_util.readToEndAlloc(io, stdout_file, allocator, 1024 * 1024); // 1MB max
        defer allocator.free(output_text);

        // Escape output for JSON
        var escaped = std.ArrayList(u8).empty;
        defer escaped.deinit(allocator);
        for (output_text) |c| {
            switch (c) {
                '"' => try escaped.appendSlice(allocator, "\\\""),
                '\\' => try escaped.appendSlice(allocator, "\\\\"),
                '\n' => try escaped.appendSlice(allocator, "\\n"),
                '\r' => try escaped.appendSlice(allocator, "\\r"),
                '\t' => try escaped.appendSlice(allocator, "\\t"),
                else => try escaped.append(allocator, c),
            }
        }

        const result_json = try std.fmt.allocPrint(allocator,
            \\{{"success":true,"workflow":"{s}","output":"{s}"}}
        , .{ workflow_name, escaped.items });
        return ToolResult{ .json = result_json, .exit_code = exit_code };
    } else {
        try stderr_file.seekTo(0);
        const err_output = try fs_util.readToEndAlloc(io, stderr_file, allocator, 64 * 1024); // 64KB max
        defer allocator.free(err_output);

        const error_json = try std.fmt.allocPrint(allocator,
            \\{{"success":false,"workflow":"{s}","error":"Workflow execution failed"}}
        , .{workflow_name});
        return ToolResult{ .json = error_json, .exit_code = exit_code };
    }
}

fn handleTaskHistory(io: std.Io, allocator: std.mem.Allocator, params_json: []const u8) !ToolResult {
    _ = params_json; // history doesn't take parameters

    // Create temporary file for stdout/stderr
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const stdout_path = "mcp_stdout.txt";
    const stderr_path = "mcp_stderr.txt";

    const stdout_file = try tmp_dir.dir.createFile(io, stdout_path, .{ .read = true });
    defer stdout_file.close(io);
    const stderr_file = try tmp_dir.dir.createFile(io, stderr_path, .{ .read = true });
    defer stderr_file.close(io);

    var stdout_buf: [8192]u8 = undefined;
    var stderr_buf: [4096]u8 = undefined;
    var stdout_writer = stdout_file.writer(io, &stdout_buf);
    var stderr_writer = stderr_file.writer(io, &stderr_buf);

    // Call history command with JSON output
    const exit_code = run.cmdHistory(
        io,
        allocator,
        &.{}, // no extra args
        true, // json_output
        &stdout_writer.interface,
        &stderr_writer.interface,
        false, // use_color
    ) catch |err| {
        const error_json = try std.fmt.allocPrint(allocator,
            \\{{"success":false,"error":"{s}"}}
        , .{@errorName(err)});
        return ToolResult{ .json = error_json, .exit_code = 1 };
    };

    // Flush writers
    stdout_writer.interface.flush() catch {};
    stderr_writer.interface.flush() catch {};

    if (exit_code == 0) {
        try stdout_file.seekTo(0);
        const output_text = try fs_util.readToEndAlloc(io, stdout_file, allocator, 1024 * 1024); // 1MB max
        defer allocator.free(output_text);

        // History already returns JSON, so just wrap it in success envelope
        const result_json = try std.fmt.allocPrint(allocator,
            \\{{"success":true,"history":{s}}}
        , .{output_text});
        return ToolResult{ .json = result_json, .exit_code = exit_code };
    } else {
        const error_json = try allocator.dupe(u8,
            \\{"success":false,"error":"Failed to load history"}
        );
        return ToolResult{ .json = error_json, .exit_code = exit_code };
    }
}

fn handleEstimateDuration(io: std.Io, allocator: std.mem.Allocator, params_json: []const u8) !ToolResult {
    const task_name = parseStringParam(params_json, "task", "");
    const config_path = parseStringParam(params_json, "config_path", "zr.toml");

    if (task_name.len == 0) {
        const error_json = try allocator.dupe(u8,
            \\{"success":false,"error":"task parameter is required"}
        );
        return ToolResult{ .json = error_json, .exit_code = 1 };
    }

    // Create temporary file for stdout/stderr
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const stdout_path = "mcp_stdout.txt";
    const stderr_path = "mcp_stderr.txt";

    const stdout_file = try tmp_dir.dir.createFile(io, stdout_path, .{ .read = true });
    defer stdout_file.close(io);
    const stderr_file = try tmp_dir.dir.createFile(io, stderr_path, .{ .read = true });
    defer stderr_file.close(io);

    var stdout_buf: [8192]u8 = undefined;
    var stderr_buf: [4096]u8 = undefined;
    var stdout_writer = stdout_file.writer(io, &stdout_buf);
    var stderr_writer = stderr_file.writer(io, &stderr_buf);

    // Call estimate command with JSON output
    const exit_code = estimate.cmdEstimate(
        io,
        allocator,
        task_name,
        config_path,
        20, // limit (default from main.zig)
        &stdout_writer.interface,
        &stderr_writer.interface,
        false, // use_color
        .json, // output_format
    ) catch |err| {
        const error_json = try std.fmt.allocPrint(allocator,
            \\{{"success":false,"error":"{s}"}}
        , .{@errorName(err)});
        return ToolResult{ .json = error_json, .exit_code = 1 };
    };

    // Flush writers
    stdout_writer.interface.flush() catch {};
    stderr_writer.interface.flush() catch {};

    if (exit_code == 0) {
        try stdout_file.seekTo(0);
        const output_text = try fs_util.readToEndAlloc(io, stdout_file, allocator, 1024 * 1024); // 1MB max
        defer allocator.free(output_text);

        // Estimate already returns JSON, so just wrap it in success envelope
        const result_json = try std.fmt.allocPrint(allocator,
            \\{{"success":true,"estimate":{s}}}
        , .{output_text});
        return ToolResult{ .json = result_json, .exit_code = exit_code };
    } else {
        const error_json = try std.fmt.allocPrint(allocator,
            \\{{"success":false,"error":"Task '{s}' not found or no history available"}}
        , .{task_name});
        return ToolResult{ .json = error_json, .exit_code = exit_code };
    }
}

fn handleGenerateConfig(io: std.Io, allocator: std.mem.Allocator, params_json: []const u8) !ToolResult {
    _ = params_json; // generate_config uses current directory, no params needed

    // Create temporary file for stdout/stderr
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const stdout_path = "mcp_stdout.txt";
    const stderr_path = "mcp_stderr.txt";

    const stdout_file = try tmp_dir.dir.createFile(io, stdout_path, .{ .read = true });
    defer stdout_file.close(io);
    const stderr_file = try tmp_dir.dir.createFile(io, stderr_path, .{ .read = true });
    defer stderr_file.close(io);

    var stdout_buf: [8192]u8 = undefined;
    var stderr_buf: [4096]u8 = undefined;
    var stdout_writer = stdout_file.writer(io, &stdout_buf);
    var stderr_writer = stderr_file.writer(io, &stderr_buf);

    // Call init command with detect mode
    const exit_code = init_cli.cmdInit(
        io,
        allocator,
        std.Io.Dir.cwd(),
        true, // detect_mode
        .none, // migrate_mode
        false, // dry_run
        &stdout_writer.interface,
        &stderr_writer.interface,
        false, // use_color
    ) catch |err| {
        const error_json = try std.fmt.allocPrint(allocator,
            \\{{"success":false,"error":"{s}"}}
        , .{@errorName(err)});
        return ToolResult{ .json = error_json, .exit_code = 1 };
    };

    // Flush writers
    stdout_writer.interface.flush() catch {};
    stderr_writer.interface.flush() catch {};

    if (exit_code == 0) {
        try stdout_file.seekTo(0);
        const output_text = try fs_util.readToEndAlloc(io, stdout_file, allocator, 1024 * 1024); // 1MB max
        defer allocator.free(output_text);

        // Escape output for JSON
        var escaped = std.ArrayList(u8).empty;
        defer escaped.deinit(allocator);
        for (output_text) |c| {
            switch (c) {
                '"' => try escaped.appendSlice(allocator, "\\\""),
                '\\' => try escaped.appendSlice(allocator, "\\\\"),
                '\n' => try escaped.appendSlice(allocator, "\\n"),
                '\r' => try escaped.appendSlice(allocator, "\\r"),
                '\t' => try escaped.appendSlice(allocator, "\\t"),
                else => try escaped.append(allocator, c),
            }
        }

        const result_json = try std.fmt.allocPrint(allocator,
            \\{{"success":true,"message":"Config generated successfully","output":"{s}"}}
        , .{escaped.items});
        return ToolResult{ .json = result_json, .exit_code = exit_code };
    } else {
        try stderr_file.seekTo(0);
        const err_output = try fs_util.readToEndAlloc(io, stderr_file, allocator, 64 * 1024); // 64KB max
        defer allocator.free(err_output);

        const error_json = try allocator.dupe(u8,
            \\{"success":false,"error":"Failed to generate config"}
        );
        return ToolResult{ .json = error_json, .exit_code = exit_code };
    }
}

// ────────────────────────────────────────────────────────────────────────────
// Tests
// ────────────────────────────────────────────────────────────────────────────

test "handleTool: unknown tool returns error" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.MethodNotFound, handleTool(io, allocator, "unknown_tool", null));
}

test "handleTool: list_tasks calls real implementation" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    // Note: Will fail without a real zr.toml, but that's expected in test environment
    // The test verifies the handler doesn't crash and returns proper error JSON
    var result = handleTool(io, allocator, "list_tasks", null) catch |err| {
        // Expected to fail - just verify it's a known error type
        try std.testing.expect(err == error.OutOfMemory or err == error.FileNotFound or err == error.AccessDenied);
        return;
    };
    defer result.deinit(allocator);

    // If it succeeded, verify it returns JSON
    try std.testing.expect(result.json.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, result.json, "{") != null);
}

test "handleTool: show_task requires task parameter" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var result = try handleTool(io, allocator, "show_task", "{}");
    defer result.deinit(allocator);

    try std.testing.expectEqual(@as(u8, 1), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.json, "required") != null);
}

test "handleTool: all handlers implemented" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    // All 9 MCP tools should now have real implementations
    // They may fail due to missing files (expected in test environment),
    // but they should NOT return "not yet implemented" errors
    const all_tools = [_][]const u8{
        "run_task",
        "list_tasks",
        "show_task",
        "validate_config",
        "show_graph",
        "run_workflow",
        "task_history",
        "estimate_duration",
        "generate_config",
    };

    for (all_tools) |tool_name| {
        // Call handler - it may fail (FileNotFound, etc.) which is expected
        var result = handleTool(io, allocator, tool_name, null) catch |err| {
            // Expected errors in test environment (no zr.toml, no history, etc.)
            try std.testing.expect(
                err == error.OutOfMemory or
                    err == error.FileNotFound or
                    err == error.AccessDenied or
                    err == error.InvalidCharacter or
                    err == error.UnexpectedEndOfJson,
            );
            continue;
        };
        defer result.deinit(allocator);

        // If it succeeded, verify it returns proper JSON
        try std.testing.expect(result.json.len > 0);
        try std.testing.expect(std.mem.indexOf(u8, result.json, "{") != null);

        // Most importantly: should NOT contain "not yet implemented"
        try std.testing.expect(std.mem.indexOf(u8, result.json, "not yet implemented") == null);
    }
}
