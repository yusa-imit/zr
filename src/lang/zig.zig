const std = @import("std");
const provider = @import("provider.zig");
const LanguageProvider = provider.LanguageProvider;
const ProjectInfo = provider.ProjectInfo;

pub const ZigProvider: LanguageProvider = .{
    .name = "zig",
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

    if (dir.access(io, "build.zig", .{})) |_| {
        confidence += 70;
        try files.append(allocator, "build.zig");
    } else |err| {
        if (err != error.FileNotFound) return err;
    }

    if (dir.access(io, "build.zig.zon", .{})) |_| {
        confidence += 30;
        try files.append(allocator, "build.zig.zon");
    } else |err| {
        if (err != error.FileNotFound) return err;
    }

    return .{
        .detected = confidence > 0,
        .confidence = @min(confidence, 100),
        .files_found = try files.toOwnedSlice(allocator),
    };
}

fn extractTasks(_: std.Io, allocator: std.mem.Allocator, dir_path: []const u8) ![]LanguageProvider.TaskSuggestion {
    _ = dir_path;
    // Basic Zig tasks
    var tasks = std.ArrayList(LanguageProvider.TaskSuggestion).empty;
    errdefer tasks.deinit(allocator);

    try tasks.append(allocator, .{
        .name = try allocator.dupe(u8, "build"),
        .command = try allocator.dupe(u8, "zig build"),
        .description = try allocator.dupe(u8, "Build the Zig project"),
    });

    try tasks.append(allocator, .{
        .name = try allocator.dupe(u8, "test"),
        .command = try allocator.dupe(u8, "zig build test"),
        .description = try allocator.dupe(u8, "Run Zig tests"),
    });

    return try tasks.toOwnedSlice(allocator);
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

test "ZigProvider name" {
    try testing.expectEqualStrings("zig", ZigProvider.name);
}
