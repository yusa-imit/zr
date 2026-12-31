const std = @import("std");
const provider = @import("provider.zig");
const LanguageProvider = provider.LanguageProvider;
const ProjectInfo = provider.ProjectInfo;

// C# (.NET) language provider for .csproj and .sln projects
pub const CSharpProvider: LanguageProvider = .{
    .name = "csharp",
    .detectProject = detectProject,
    .extractTasks = extractTasks,
};

fn detectProject(io: std.Io, allocator: std.mem.Allocator, dir_path: []const u8) !ProjectInfo {
    var dir = std.Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true }) catch {
        return .{ .detected = false, .confidence = 0, .files_found = &.{} };
    };
    defer dir.close(io);

    var confidence: u8 = 0;
    var files = std.ArrayList([]const u8).empty;
    defer files.deinit(allocator);

    const markers = [_]struct { file: []const u8, points: u8 }{
        .{ .file = "*.csproj", .points = 70 },
        .{ .file = "*.sln", .points = 60 },
        .{ .file = "global.json", .points = 30 },
        .{ .file = "nuget.config", .points = 20 },
    };

    for (markers) |marker| {
        // For glob patterns, we'd need to iterate directory
        // For now, check exact file names
        if (std.mem.indexOf(u8, marker.file, "*")) |_| {
            // Glob pattern - iterate to find matching files
            var iter = dir.iterate();
            while (iter.next(io) catch null) |entry| {
                if (entry.kind != .file) continue;

                const ext = std.fs.path.extension(entry.name);
                if (std.mem.eql(u8, marker.file, "*.csproj") and std.mem.eql(u8, ext, ".csproj")) {
                    confidence += marker.points;
                    try files.append(allocator, marker.file);
                    break;
                } else if (std.mem.eql(u8, marker.file, "*.sln") and std.mem.eql(u8, ext, ".sln")) {
                    confidence += marker.points;
                    try files.append(allocator, marker.file);
                    break;
                }
            }
        } else {
            // Exact file name
            if (dir.access(io, marker.file, .{})) |_| {
                confidence += marker.points;
                try files.append(allocator, marker.file);
            } else |err| {
                if (err != error.FileNotFound) return err;
            }
        }
    }

    return .{
        .detected = confidence > 0,
        .confidence = @min(confidence, 100),
        .files_found = try files.toOwnedSlice(allocator),
    };
}

/// Extract common C# tasks (build, test, run, etc.)
fn extractTasks(io: std.Io, allocator: std.mem.Allocator, dir_path: []const u8) ![]LanguageProvider.TaskSuggestion {
    var dir = std.Io.Dir.openDirAbsolute(io, dir_path, .{}) catch return &.{};
    defer dir.close(io);

    var tasks = std.ArrayList(LanguageProvider.TaskSuggestion).empty;
    errdefer {
        for (tasks.items) |task| {
            allocator.free(task.name);
            allocator.free(task.command);
            allocator.free(task.description);
        }
        tasks.deinit(allocator);
    }

    // Common .NET tasks
    try tasks.append(allocator, .{
        .name = try allocator.dupe(u8, "build"),
        .command = try allocator.dupe(u8, "dotnet build"),
        .description = try allocator.dupe(u8, "Build the .NET project"),
    });

    try tasks.append(allocator, .{
        .name = try allocator.dupe(u8, "test"),
        .command = try allocator.dupe(u8, "dotnet test"),
        .description = try allocator.dupe(u8, "Run .NET tests"),
    });

    try tasks.append(allocator, .{
        .name = try allocator.dupe(u8, "run"),
        .command = try allocator.dupe(u8, "dotnet run"),
        .description = try allocator.dupe(u8, "Run the .NET application"),
    });

    try tasks.append(allocator, .{
        .name = try allocator.dupe(u8, "clean"),
        .command = try allocator.dupe(u8, "dotnet clean"),
        .description = try allocator.dupe(u8, "Clean build artifacts"),
    });

    try tasks.append(allocator, .{
        .name = try allocator.dupe(u8, "restore"),
        .command = try allocator.dupe(u8, "dotnet restore"),
        .description = try allocator.dupe(u8, "Restore NuGet packages"),
    });

    try tasks.append(allocator, .{
        .name = try allocator.dupe(u8, "publish"),
        .command = try allocator.dupe(u8, "dotnet publish -c Release"),
        .description = try allocator.dupe(u8, "Publish release build"),
    });

    return try tasks.toOwnedSlice(allocator);
}

test "CSharpProvider basic" {
    try std.testing.expectEqualStrings("csharp", CSharpProvider.name);
}

test "CSharpProvider extractTasks" {
    const allocator = std.testing.allocator;

    // Test with non-existent directory (should return empty array)
    const tasks = try CSharpProvider.extractTasks.?(std.testing.io, allocator, "/nonexistent");
    defer {
        for (tasks) |task| {
            allocator.free(task.name);
            allocator.free(task.command);
            allocator.free(task.description);
        }
        allocator.free(tasks);
    }

    // Should return empty array for non-existent directory
    try std.testing.expect(tasks.len == 0);
}
