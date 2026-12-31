const std = @import("std");
const fs_util = @import("../util/fs_util.zig");
const provider = @import("provider.zig");
const LanguageProvider = provider.LanguageProvider;
const ProjectInfo = provider.ProjectInfo;

pub const BunProvider: LanguageProvider = .{
    .name = "bun",
    .detectProject = detectProject,
    .extractTasks = extractTasks,
};

fn detectProject(io: std.Io, allocator: std.mem.Allocator, dir_path: []const u8) !ProjectInfo {
    var dir = std.Io.Dir.openDirAbsolute(io, dir_path, .{}) catch {
        return .{ .detected = false, .confidence = 0, .files_found = &.{} };
    };
    defer dir.close(io);

    var confidence: u8 = 0;
    var files = std.ArrayList([]const u8).empty;
    defer files.deinit(allocator);

    const markers = [_]struct { file: []const u8, points: u8 }{
        .{ .file = "bun.lockb", .points = 60 },
        .{ .file = "bunfig.toml", .points = 40 },
    };

    for (markers) |marker| {
        if (dir.access(io, marker.file, .{})) |_| {
            confidence += marker.points;
            try files.append(allocator, marker.file);
        } else |err| {
            if (err != error.FileNotFound) return err;
        }
    }

    // Also check for package.json (but lower confidence)
    if (dir.access(io, "package.json", .{})) |_| {
        if (confidence == 0) confidence = 20; // Only if no bun-specific files
        try files.append(allocator, "package.json");
    } else |err| {
        if (err != error.FileNotFound) return err;
    }

    return .{
        .detected = confidence > 0,
        .confidence = @min(confidence, 100),
        .files_found = try files.toOwnedSlice(allocator),
    };
}

/// Extract npm scripts from package.json (like Node, but using bun commands)
fn extractTasks(io: std.Io, allocator: std.mem.Allocator, dir_path: []const u8) ![]LanguageProvider.TaskSuggestion {
    var dir = std.Io.Dir.openDirAbsolute(io, dir_path, .{}) catch return &.{};
    defer dir.close(io);

    const file = dir.openFile(io, "package.json", .{}) catch return &.{};
    defer file.close(io);

    const content = try fs_util.readToEndAlloc(io, file, allocator, 1024 * 1024); // 1MB max
    defer allocator.free(content);

    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, content, .{});
    defer parsed.deinit();

    const root = parsed.value;
    if (root != .object) return &.{};

    const scripts_obj = root.object.get("scripts") orelse return &.{};
    if (scripts_obj != .object) return &.{};

    var tasks = std.ArrayList(LanguageProvider.TaskSuggestion).empty;
    errdefer {
        for (tasks.items) |task| {
            allocator.free(task.name);
            allocator.free(task.command);
            allocator.free(task.description);
        }
        tasks.deinit(allocator);
    }

    var iter = scripts_obj.object.iterator();
    while (iter.next()) |entry| {
        if (entry.value_ptr.* != .string) continue;

        const name = try allocator.dupe(u8, entry.key_ptr.*);
        const cmd = try std.fmt.allocPrint(allocator, "bun run {s}", .{entry.key_ptr.*});
        const desc = try std.fmt.allocPrint(allocator, "Run bun script: {s}", .{entry.value_ptr.string});

        try tasks.append(allocator, .{
            .name = name,
            .command = cmd,
            .description = desc,
        });
    }

    return try tasks.toOwnedSlice(allocator);
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

test "BunProvider name" {
    try testing.expectEqualStrings("bun", BunProvider.name);
}
