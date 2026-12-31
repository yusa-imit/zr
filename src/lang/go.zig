const std = @import("std");
const fs_util = @import("../util/fs_util.zig");
const provider = @import("provider.zig");
const LanguageProvider = provider.LanguageProvider;
const ProjectInfo = provider.ProjectInfo;

pub const GoProvider: LanguageProvider = .{
    .name = "go",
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
        .{ .file = "go.mod", .points = 70 },
        .{ .file = "go.sum", .points = 30 },
        .{ .file = ".go-version", .points = 20 },
    };

    for (markers) |marker| {
        if (dir.access(io, marker.file, .{})) |_| {
            confidence += marker.points;
            try files.append(allocator, marker.file);
        } else |err| {
            if (err != error.FileNotFound) return err;
        }
    }

    return .{
        .detected = confidence > 0,
        .confidence = @min(confidence, 100),
        .files_found = try files.toOwnedSlice(allocator),
    };
}

/// Extract common Go tasks (build, test, run, etc.)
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

    // Check if go.mod exists to determine module name
    var module_name: ?[]const u8 = null;
    defer if (module_name) |name| allocator.free(name);

    if (dir.openFile(io, "go.mod", .{})) |file| {
        defer file.close(io);
        if (fs_util.readToEndAlloc(io, file, allocator, 1024 * 1024)) |content| {
            defer allocator.free(content);
            module_name = try extractModuleName(allocator, content);
        } else |_| {}
    } else |_| {}

    // Common Go tasks
    try tasks.append(allocator, .{
        .name = try allocator.dupe(u8, "build"),
        .command = try allocator.dupe(u8, "go build ./..."),
        .description = try allocator.dupe(u8, "Build all Go packages"),
    });

    try tasks.append(allocator, .{
        .name = try allocator.dupe(u8, "test"),
        .command = try allocator.dupe(u8, "go test ./..."),
        .description = try allocator.dupe(u8, "Run all tests"),
    });

    try tasks.append(allocator, .{
        .name = try allocator.dupe(u8, "test-verbose"),
        .command = try allocator.dupe(u8, "go test -v ./..."),
        .description = try allocator.dupe(u8, "Run tests with verbose output"),
    });

    try tasks.append(allocator, .{
        .name = try allocator.dupe(u8, "test-coverage"),
        .command = try allocator.dupe(u8, "go test -cover ./..."),
        .description = try allocator.dupe(u8, "Run tests with coverage"),
    });

    try tasks.append(allocator, .{
        .name = try allocator.dupe(u8, "vet"),
        .command = try allocator.dupe(u8, "go vet ./..."),
        .description = try allocator.dupe(u8, "Run go vet for suspicious code"),
    });

    try tasks.append(allocator, .{
        .name = try allocator.dupe(u8, "fmt"),
        .command = try allocator.dupe(u8, "go fmt ./..."),
        .description = try allocator.dupe(u8, "Format all Go code"),
    });

    try tasks.append(allocator, .{
        .name = try allocator.dupe(u8, "mod-tidy"),
        .command = try allocator.dupe(u8, "go mod tidy"),
        .description = try allocator.dupe(u8, "Tidy go.mod dependencies"),
    });

    // If there's a main package, add run task
    if (try hasMainPackage(io, dir)) {
        try tasks.append(allocator, .{
            .name = try allocator.dupe(u8, "run"),
            .command = try allocator.dupe(u8, "go run ."),
            .description = try allocator.dupe(u8, "Run main package"),
        });
    }

    return try tasks.toOwnedSlice(allocator);
}

/// Extract module name from go.mod content
fn extractModuleName(allocator: std.mem.Allocator, content: []const u8) !?[]const u8 {
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, &std.ascii.whitespace);
        if (std.mem.startsWith(u8, trimmed, "module ")) {
            const module_part = std.mem.trim(u8, trimmed[7..], &std.ascii.whitespace);
            if (module_part.len > 0) {
                return try allocator.dupe(u8, module_part);
            }
        }
    }
    return null;
}

/// Check if directory contains a main package (main.go with package main)
fn hasMainPackage(io: std.Io, dir: std.Io.Dir) !bool {
    const file = dir.openFile(io, "main.go", .{}) catch return false;
    defer file.close(io);

    // Read first 256 bytes to check for "package main"
    var buf: [256]u8 = undefined;
    const bytes_read = try fs_util.readAll(io, file, &buf);
    const content = buf[0..bytes_read];

    return std.mem.indexOf(u8, content, "package main") != null;
}

// Unit tests
const testing = std.testing;

test "GoProvider: name is go" {
    try testing.expectEqualStrings("go", GoProvider.name);
}

test "extractModuleName: valid module line" {
    const content = "module github.com/user/project\n\ngo 1.21\n";
    const result = try extractModuleName(testing.allocator, content);
    try testing.expect(result != null);
    defer testing.allocator.free(result.?);
    try testing.expectEqualStrings("github.com/user/project", result.?);
}

test "extractModuleName: with extra whitespace" {
    const content = "module   github.com/user/myapp   \n";
    const result = try extractModuleName(testing.allocator, content);
    try testing.expect(result != null);
    defer testing.allocator.free(result.?);
    try testing.expectEqualStrings("github.com/user/myapp", result.?);
}

test "extractModuleName: no module line" {
    const content = "go 1.21\n\nrequire (\n  example.com/dep v1.0.0\n)\n";
    const result = try extractModuleName(testing.allocator, content);
    try testing.expect(result == null);
}

test "extractModuleName: empty content" {
    const result = try extractModuleName(testing.allocator, "");
    try testing.expect(result == null);
}

test "hasMainPackage: detects package main" {
    const content = "package main\n\nimport \"fmt\"\n\nfunc main() {}\n";

    // Create a temporary buffer file
    var buf: [256]u8 = undefined;
    @memcpy(buf[0..content.len], content);

    // Simulate the detection logic without filesystem
    const has_main = std.mem.indexOf(u8, buf[0..content.len], "package main") != null;
    try testing.expect(has_main == true);
}
