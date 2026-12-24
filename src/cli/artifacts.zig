const std = @import("std");
const fs_util = @import("../util/fs_util.zig");
const sailor = @import("sailor");

/// Handle `zr artifacts` subcommands
pub fn handle(
    io: std.Io,
    allocator: std.mem.Allocator,
    args: []const []const u8,
    w: *std.Io.Writer,
    ew: *std.Io.Writer,
) !void {
    if (args.len < 2) {
        try printUsage(w);
        return error.MissingSubcommand;
    }

    const subcommand = args[1];

    if (std.mem.eql(u8, subcommand, "get")) {
        try handleGet(io, allocator, args[2..], w, ew);
    } else if (std.mem.eql(u8, subcommand, "clean")) {
        try handleClean(io, allocator, args[2..], w, ew);
    } else if (std.mem.eql(u8, subcommand, "help") or
        std.mem.eql(u8, subcommand, "--help") or
        std.mem.eql(u8, subcommand, "-h"))
    {
        try printUsage(w);
    } else {
        try ew.print("✗ Unknown subcommand '{s}'\n\n", .{subcommand});
        return error.UnknownSubcommand;
    }
}

fn handleGet(io: std.Io, allocator: std.mem.Allocator, args: []const []const u8, w: *std.Io.Writer, ew: *std.Io.Writer) !void {
    if (args.len < 1) {
        try ew.print("✗ Get requires a task name\n\n", .{});
        return error.MissingTaskName;
    }

    const task_name = args[0];
    var show_latest = false;

    if (args.len > 1) {
        if (std.mem.eql(u8, args[1], "--latest")) {
            show_latest = true;
        }
    }

    const artifacts_base = try std.fmt.allocPrint(allocator, ".zr/artifacts/{s}", .{task_name});
    defer allocator.free(artifacts_base);

    var dir = std.Io.Dir.cwd().openDir(io, artifacts_base, .{ .iterate = true }) catch {
        try w.print("No artifacts found for task '{s}'\n", .{task_name});
        return;
    };
    defer dir.close(io);

    // Collect all artifact directories
    var artifact_list = std.ArrayList(struct {
        name: []const u8,
        timestamp: i64,
    }).empty;
    defer {
        for (artifact_list.items) |item| {
            allocator.free(item.name);
        }
        artifact_list.deinit(allocator);
    }

    var iter = dir.iterate();
    while (try iter.next(io)) |entry| {
        if (entry.kind == .directory) {
            const timestamp = std.fmt.parseInt(i64, entry.name, 10) catch continue;
            const name = try allocator.dupe(u8, entry.name);
            try artifact_list.append(allocator, .{ .name = name, .timestamp = timestamp });
        }
    }

    // Sort by timestamp (newest first)
    std.mem.sort(@TypeOf(artifact_list.items[0]), artifact_list.items, {}, struct {
        fn lessThan(_: void, a: @TypeOf(artifact_list.items[0]), b: @TypeOf(artifact_list.items[0])) bool {
            return a.timestamp > b.timestamp;
        }
    }.lessThan);

    if (show_latest) {
        // Show only the latest artifact with detailed info
        if (artifact_list.items.len == 0) {
            try w.print("No artifacts found for task '{s}'\n", .{task_name});
            return;
        }

        const latest = artifact_list.items[0];
        const manifest_path = try std.fmt.allocPrint(allocator, "{s}/{s}/manifest.json", .{ artifacts_base, latest.name });
        defer allocator.free(manifest_path);

        // Read and display manifest
        const manifest_data = fs_util.readFileAlloc(io, std.Io.Dir.cwd(), allocator, manifest_path, 1024 * 1024) catch |err| {
            try w.print("Latest artifact: {s} (no manifest: {})\n", .{ latest.name, err });
            return;
        };
        defer allocator.free(manifest_data);

        try w.print("Latest artifact for task '{s}':\n", .{task_name});
        try w.print("  Timestamp: {d}\n", .{latest.timestamp});
        try w.print("  Manifest:\n{s}\n", .{manifest_data});
    } else {
        // List all artifacts
        if (artifact_list.items.len == 0) {
            try w.print("No artifacts found for task '{s}'\n", .{task_name});
            return;
        }

        try w.print("Artifacts for task '{s}' ({d} artifact run(s)):\n", .{ task_name, artifact_list.items.len });
        for (artifact_list.items) |item| {
            try w.print("  [{s}]\n", .{item.name});
            // Show files from manifest if available
            const manifest_path = try std.fmt.allocPrint(allocator, "{s}/{s}/manifest.json", .{ artifacts_base, item.name });
            defer allocator.free(manifest_path);
            if (fs_util.readFileAlloc(io, std.Io.Dir.cwd(), allocator, manifest_path, 1024 * 1024)) |manifest_data| {
                defer allocator.free(manifest_data);
                // Extract "files" array from manifest JSON to show filenames
                if (std.mem.indexOf(u8, manifest_data, "\"files\"")) |_| {
                    var line_it = std.mem.splitScalar(u8, manifest_data, '\n');
                    var in_files = false;
                    while (line_it.next()) |line| {
                        const trimmed = std.mem.trim(u8, line, " \t\r");
                        if (std.mem.indexOf(u8, trimmed, "\"files\"") != null) {
                            in_files = true;
                            continue;
                        }
                        if (in_files) {
                            if (std.mem.startsWith(u8, trimmed, "]")) break;
                            if (std.mem.startsWith(u8, trimmed, "\"") and trimmed.len > 2) {
                                const fname = std.mem.trim(u8, trimmed, "\",");
                                if (fname.len > 0) try w.print("      • {s}\n", .{fname});
                            }
                        }
                    }
                }
            } else |_| {}
        }
    }
}

fn handleClean(io: std.Io, allocator: std.mem.Allocator, args: []const []const u8, w: *std.Io.Writer, ew: *std.Io.Writer) !void {
    if (args.len < 1) {
        try ew.print("✗ Clean requires --older-than or --task flag\n\n", .{});
        return error.MissingCleanFlag;
    }

    var i: usize = 0;
    var older_than: ?[]const u8 = null;
    var task_name: ?[]const u8 = null;

    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--older-than")) {
            if (i + 1 < args.len) {
                older_than = args[i + 1];
                i += 1;
            }
        } else if (std.mem.eql(u8, args[i], "--task")) {
            if (i + 1 < args.len) {
                task_name = args[i + 1];
                i += 1;
            }
        }
    }

    if (older_than) |time_str| {
        // Parse time string (e.g., "30d")
        if (time_str.len < 2 or time_str[time_str.len - 1] != 'd') {
            try ew.print("✗ --older-than format must be like '30d' (days)\n\n", .{});
            return error.InvalidTimeFormat;
        }

        const days_str = time_str[0 .. time_str.len - 1];
        const days = try std.fmt.parseInt(i64, days_str, 10);
        const now = std.Io.Timestamp.now(io, .real).toMilliseconds();
        const cutoff = now - (days * 24 * 60 * 60 * 1000);

        var deleted_count: usize = 0;

        // If task_name is specified, clean only that task's old artifacts
        // Otherwise, clean old artifacts for all tasks
        if (task_name) |tn| {
            deleted_count = try cleanTaskArtifacts(io, allocator, tn, cutoff);
        } else {
            // Clean all tasks
            var artifacts_dir = std.Io.Dir.cwd().openDir(
                io,
                ".zr/artifacts",
                .{ .iterate = true },
            ) catch {
                try w.print("No artifacts directory found\n", .{});
                return;
            };
            defer artifacts_dir.close(io);

            var iter = artifacts_dir.iterate();
            while (try iter.next(io)) |entry| {
                if (entry.kind == .directory) {
                    deleted_count += try cleanTaskArtifacts(io, allocator, entry.name, cutoff);
                }
            }
        }

        try w.print("Cleaned {d} artifacts older than {s}\n", .{ deleted_count, time_str });
    } else if (task_name) |tn| {
        const artifacts_base = try std.fmt.allocPrint(allocator, ".zr/artifacts/{s}", .{tn});
        defer allocator.free(artifacts_base);

        _ = std.Io.Dir.cwd().deleteTree(io, artifacts_base) catch |err| {
            if (err != error.FileNotFound) {
                return err;
            }
        };
        try w.print("Cleaned all artifacts for task '{s}'\n", .{tn});
    }
}

/// Clean artifacts for a specific task older than the given cutoff timestamp
/// Returns the number of artifacts deleted
fn cleanTaskArtifacts(
    io: std.Io,
    allocator: std.mem.Allocator,
    task_name: []const u8,
    cutoff: i64,
) !usize {
    const artifacts_base = try std.fmt.allocPrint(allocator, ".zr/artifacts/{s}", .{task_name});
    defer allocator.free(artifacts_base);

    var dir = std.Io.Dir.cwd().openDir(io, artifacts_base, .{ .iterate = true }) catch {
        return 0; // No artifacts for this task
    };
    defer dir.close(io);

    var deleted: usize = 0;
    var iter = dir.iterate();
    while (try iter.next(io)) |entry| {
        if (entry.kind == .directory) {
            const timestamp = std.fmt.parseInt(i64, entry.name, 10) catch continue;
            if (timestamp < cutoff) {
                const dir_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ artifacts_base, entry.name });
                defer allocator.free(dir_path);
                std.Io.Dir.cwd().deleteTree(io, dir_path) catch continue;
                deleted += 1;
            }
        }
    }

    return deleted;
}

fn printUsage(w: *std.Io.Writer) !void {
    const usage = "Usage: zr artifacts <subcommand> [options]\n\nSubcommands:\n  get <task>              List artifacts for a task\n    --latest              Show only the most recent artifact\n  clean                   Remove artifacts based on policy\n    --older-than <time>   Remove artifacts older than specified time (e.g., 30d)\n    --task <name>         Remove all artifacts for a specific task\n  help                    Show this help message\n";
    try w.print("{s}", .{usage});
}

test "artifacts: handle missing subcommand" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var out_buf: [4096]u8 = undefined;
    var err_buf: [1024]u8 = undefined;
    const stdout = std.Io.File.stdout();
    var out_w = stdout.writer(io, &out_buf);
    const stderr_f = std.Io.File.stderr();
    var err_w = stderr_f.writer(io, &err_buf);

    const result = handle(io, allocator, &[_][]const u8{"artifacts"}, &out_w.interface, &err_w.interface);
    try std.testing.expectError(error.MissingSubcommand, result);
}

test "handle writes error to ew with missing subcommand" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var out_buf: [4096]u8 = undefined;
    var err_buf: [1024]u8 = undefined;
    const stdout = std.Io.File.stdout();
    var out_w = stdout.writer(io, &out_buf);
    const stderr_f = std.Io.File.stderr();
    var err_w = stderr_f.writer(io, &err_buf);

    const args = [_][]const u8{"artifacts"};

    // This should FAIL until handle is refactored to accept writers
    const result = handle(io, allocator, &args, &out_w.interface, &err_w.interface);

    // Should error with MissingSubcommand
    try std.testing.expectError(error.MissingSubcommand, result);
}

test "handle writes error to ew with unknown subcommand" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var out_buf: [4096]u8 = undefined;
    var err_buf: [1024]u8 = undefined;
    const stdout = std.Io.File.stdout();
    var out_w = stdout.writer(io, &out_buf);
    const stderr_f = std.Io.File.stderr();
    var err_w = stderr_f.writer(io, &err_buf);

    const args = [_][]const u8{ "artifacts", "unknown-sub" };

    // This should FAIL until handle is refactored to accept writers
    const result = handle(io, allocator, &args, &out_w.interface, &err_w.interface);

    // Should error with UnknownSubcommand
    try std.testing.expectError(error.UnknownSubcommand, result);
}
