const std = @import("std");
const fs_util = @import("../util/fs_util.zig");
const provider = @import("provider.zig");
const LanguageProvider = provider.LanguageProvider;
const ProjectInfo = provider.ProjectInfo;

/// Node.js toolchain provider
pub const NodeProvider: LanguageProvider = .{
    .name = "node",
    .detectProject = detectProject,
    .extractTasks = extractTasks,
};

/// Detect if Node.js is used in the project
fn detectProject(io: std.Io, allocator: std.mem.Allocator, dir_path: []const u8) !ProjectInfo {
    var dir = std.Io.Dir.openDirAbsolute(io, dir_path, .{}) catch {
        return .{ .detected = false, .confidence = 0, .files_found = &.{} };
    };
    defer dir.close(io);

    var confidence: u8 = 0;
    var files = std.ArrayList([]const u8).empty;
    defer files.deinit(allocator);

    // Check for package.json
    if (dir.access(io, "package.json", .{})) |_| {
        confidence += 50;
        try files.append(allocator, "package.json");
    } else |err| {
        if (err != error.FileNotFound) return err;
    }

    // Check for node_modules
    if (dir.access(io, "node_modules", .{})) |_| {
        confidence += 30;
        try files.append(allocator, "node_modules/");
    } else |err| {
        if (err != error.FileNotFound) return err;
    }

    // Check for .nvmrc or .node-version
    if (dir.access(io, ".nvmrc", .{})) |_| {
        confidence += 10;
        try files.append(allocator, ".nvmrc");
    } else |err| {
        if (err != error.FileNotFound) return err;
    }

    if (dir.access(io, ".node-version", .{})) |_| {
        confidence += 10;
        try files.append(allocator, ".node-version");
    } else |err| {
        if (err != error.FileNotFound) return err;
    }

    return .{
        .detected = confidence > 0,
        .confidence = @min(confidence, 100),
        .files_found = try files.toOwnedSlice(allocator),
    };
}

/// Extract npm scripts from package.json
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
    errdefer tasks.deinit(allocator);

    var iter = scripts_obj.object.iterator();
    while (iter.next()) |entry| {
        if (entry.value_ptr.* != .string) continue;

        const name = try allocator.dupe(u8, entry.key_ptr.*);
        const cmd = try std.fmt.allocPrint(allocator, "npm run {s}", .{entry.key_ptr.*});
        const desc = try std.fmt.allocPrint(allocator, "Run npm script: {s}", .{entry.value_ptr.string});

        try tasks.append(allocator, .{
            .name = name,
            .command = cmd,
            .description = desc,
        });
    }

    return try tasks.toOwnedSlice(allocator);
}
