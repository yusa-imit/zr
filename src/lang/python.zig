const std = @import("std");
const fs_util = @import("../util/fs_util.zig");
const provider = @import("provider.zig");
const types = @import("../toolchain/types.zig");
const ToolVersion = types.ToolVersion;
const LanguageProvider = provider.LanguageProvider;
const DownloadSpec = provider.DownloadSpec;
const ArchiveType = provider.ArchiveType;
const PlatformInfo = provider.PlatformInfo;
const ProjectInfo = provider.ProjectInfo;

pub const PythonProvider: LanguageProvider = .{
    .name = "python",
    .resolveDownloadUrl = resolveDownloadUrl,
    .fetchLatestVersion = fetchLatestVersion,
    .getBinaryPath = getBinaryPath,
    .getEnvironmentVars = null,
    .detectProject = detectProject,
    .extractTasks = extractTasks,
};

fn resolveDownloadUrl(allocator: std.mem.Allocator, version: ToolVersion, platform: PlatformInfo) !DownloadSpec {
    const version_str = try version.toString(allocator);
    defer allocator.free(version_str);

    const pbs_platform = if (std.mem.eql(u8, platform.os, "darwin"))
        "apple-darwin"
    else if (std.mem.eql(u8, platform.os, "linux"))
        "unknown-linux-gnu"
    else if (std.mem.eql(u8, platform.os, "win"))
        "pc-windows-msvc-shared"
    else
        return error.UnsupportedPlatform;

    const pbs_arch = if (std.mem.eql(u8, platform.arch, "x64"))
        "x86_64"
    else if (std.mem.eql(u8, platform.arch, "arm64"))
        "aarch64"
    else
        return error.UnsupportedArchitecture;

    const tag = "20240107";
    const url = try std.fmt.allocPrint(allocator, "https://github.com/indygreg/python-build-standalone/releases/download/{s}/cpython-{s}+{s}-{s}-{s}.tar.gz", .{
        tag,
        version_str,
        tag,
        pbs_arch,
        pbs_platform,
    });

    return .{ .url = url, .archive_type = .tar_gz };
}

fn fetchLatestVersion(_: std.Io, allocator: std.mem.Allocator) !ToolVersion {
    _ = allocator;
    return ToolVersion{ .major = 3, .minor = 12, .patch = 7 };
}

fn getBinaryPath(allocator: std.mem.Allocator, platform: PlatformInfo) ![]const u8 {
    if (std.mem.eql(u8, platform.os, "win")) {
        return try allocator.dupe(u8, "python.exe");
    } else {
        return try allocator.dupe(u8, "bin/python3");
    }
}

fn detectProject(io: std.Io, allocator: std.mem.Allocator, dir_path: []const u8) !ProjectInfo {
    var dir = std.Io.Dir.openDirAbsolute(io, dir_path, .{}) catch {
        return .{ .detected = false, .confidence = 0, .files_found = &.{} };
    };
    defer dir.close(io);

    var confidence: u8 = 0;
    var files = std.ArrayList([]const u8).empty;
    defer files.deinit(allocator);

    const markers = [_]struct { file: []const u8, points: u8 }{
        .{ .file = "requirements.txt", .points = 40 },
        .{ .file = "setup.py", .points = 40 },
        .{ .file = "pyproject.toml", .points = 40 },
        .{ .file = ".python-version", .points = 20 },
        .{ .file = "Pipfile", .points = 30 },
        .{ .file = "poetry.lock", .points = 30 },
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

/// Extract common Python tasks from pyproject.toml, setup.py, or infer from requirements.txt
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

    // Try pyproject.toml (Poetry/Hatch/PDM scripts)
    if (dir.openFile(io, "pyproject.toml", .{})) |file| {
        defer file.close(io);
        if (fs_util.readToEndAlloc(io, file, allocator, 1024 * 1024)) |content| {
            defer allocator.free(content);
            try extractFromPyprojectToml(allocator, content, &tasks);
        } else |_| {
            // File exists but can't read, skip
        }
    } else |_| {}

    // Always add common Python tasks if not already present
    const has_test = for (tasks.items) |t| {
        if (std.mem.eql(u8, t.name, "test")) break true;
    } else false;

    if (!has_test) {
        try tasks.append(allocator, .{
            .name = try allocator.dupe(u8, "test"),
            .command = try allocator.dupe(u8, "python -m pytest"),
            .description = try allocator.dupe(u8, "Run tests with pytest"),
        });
    }

    const has_lint = for (tasks.items) |t| {
        if (std.mem.eql(u8, t.name, "lint")) break true;
    } else false;

    if (!has_lint) {
        try tasks.append(allocator, .{
            .name = try allocator.dupe(u8, "lint"),
            .command = try allocator.dupe(u8, "python -m ruff check ."),
            .description = try allocator.dupe(u8, "Lint code with ruff"),
        });
    }

    const has_format = for (tasks.items) |t| {
        if (std.mem.eql(u8, t.name, "format")) break true;
    } else false;

    if (!has_format) {
        try tasks.append(allocator, .{
            .name = try allocator.dupe(u8, "format"),
            .command = try allocator.dupe(u8, "python -m black ."),
            .description = try allocator.dupe(u8, "Format code with black"),
        });
    }

    return try tasks.toOwnedSlice(allocator);
}

/// Extract scripts from pyproject.toml [tool.poetry.scripts] or [project.scripts]
fn extractFromPyprojectToml(allocator: std.mem.Allocator, content: []const u8, tasks: *std.ArrayList(LanguageProvider.TaskSuggestion)) !void {
    // Simple line-by-line parser for [tool.poetry.scripts] or [project.scripts] sections
    var in_scripts_section = false;
    var lines = std.mem.splitScalar(u8, content, '\n');

    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, &std.ascii.whitespace);

        // Detect section headers
        if (std.mem.startsWith(u8, trimmed, "[tool.poetry.scripts]") or
            std.mem.startsWith(u8, trimmed, "[project.scripts]"))
        {
            in_scripts_section = true;
            continue;
        }

        // Exit section on new header
        if (std.mem.startsWith(u8, trimmed, "[") and in_scripts_section) {
            in_scripts_section = false;
            continue;
        }

        if (!in_scripts_section) continue;

        // Parse script lines: name = "command" or name = "module:function"
        if (std.mem.indexOfScalar(u8, trimmed, '=')) |eq_pos| {
            const name_part = std.mem.trim(u8, trimmed[0..eq_pos], &std.ascii.whitespace);
            const value_part = std.mem.trim(u8, trimmed[eq_pos + 1 ..], &std.ascii.whitespace);

            if (name_part.len == 0 or value_part.len == 0) continue;

            // Remove quotes from value
            const unquoted = if (std.mem.startsWith(u8, value_part, "\"") and std.mem.endsWith(u8, value_part, "\""))
                value_part[1 .. value_part.len - 1]
            else if (std.mem.startsWith(u8, value_part, "'") and std.mem.endsWith(u8, value_part, "'"))
                value_part[1 .. value_part.len - 1]
            else
                value_part;

            const name = try allocator.dupe(u8, name_part);
            const cmd = try std.fmt.allocPrint(allocator, "python -m {s}", .{unquoted});
            const desc = try std.fmt.allocPrint(allocator, "Run Python script: {s}", .{unquoted});

            try tasks.append(allocator, .{
                .name = name,
                .command = cmd,
                .description = desc,
            });
        }
    }
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

test "PythonProvider name" {
    try testing.expectEqualStrings("python", PythonProvider.name);
}

test "resolveDownloadUrl linux-x64" {
    const allocator = testing.allocator;
    const version = ToolVersion{ .major = 3, .minor = 12, .patch = 1 };
    const platform = PlatformInfo{ .os = "linux", .arch = "x64" };

    const spec = try resolveDownloadUrl(allocator, version, platform);
    defer allocator.free(spec.url);

    try testing.expectEqualStrings("https://github.com/indygreg/python-build-standalone/releases/download/20240107/cpython-3.12.1+20240107-x86_64-unknown-linux-gnu.tar.gz", spec.url);
    try testing.expectEqual(ArchiveType.tar_gz, spec.archive_type);
}

test "resolveDownloadUrl linux-arm64" {
    const allocator = testing.allocator;
    const version = ToolVersion{ .major = 3, .minor = 11, .patch = 7 };
    const platform = PlatformInfo{ .os = "linux", .arch = "arm64" };

    const spec = try resolveDownloadUrl(allocator, version, platform);
    defer allocator.free(spec.url);

    try testing.expectEqualStrings("https://github.com/indygreg/python-build-standalone/releases/download/20240107/cpython-3.11.7+20240107-aarch64-unknown-linux-gnu.tar.gz", spec.url);
    try testing.expectEqual(ArchiveType.tar_gz, spec.archive_type);
}

test "resolveDownloadUrl darwin-x64" {
    const allocator = testing.allocator;
    const version = ToolVersion{ .major = 3, .minor = 10, .patch = 13 };
    const platform = PlatformInfo{ .os = "darwin", .arch = "x64" };

    const spec = try resolveDownloadUrl(allocator, version, platform);
    defer allocator.free(spec.url);

    try testing.expectEqualStrings("https://github.com/indygreg/python-build-standalone/releases/download/20240107/cpython-3.10.13+20240107-x86_64-apple-darwin.tar.gz", spec.url);
    try testing.expectEqual(ArchiveType.tar_gz, spec.archive_type);
}

test "resolveDownloadUrl darwin-arm64" {
    const allocator = testing.allocator;
    const version = ToolVersion{ .major = 3, .minor = 12, .patch = 0 };
    const platform = PlatformInfo{ .os = "darwin", .arch = "arm64" };

    const spec = try resolveDownloadUrl(allocator, version, platform);
    defer allocator.free(spec.url);

    try testing.expectEqualStrings("https://github.com/indygreg/python-build-standalone/releases/download/20240107/cpython-3.12.0+20240107-aarch64-apple-darwin.tar.gz", spec.url);
    try testing.expectEqual(ArchiveType.tar_gz, spec.archive_type);
}

test "resolveDownloadUrl windows-x64" {
    const allocator = testing.allocator;
    const version = ToolVersion{ .major = 3, .minor = 12, .patch = 1 };
    const platform = PlatformInfo{ .os = "win", .arch = "x64" };

    const spec = try resolveDownloadUrl(allocator, version, platform);
    defer allocator.free(spec.url);

    try testing.expectEqualStrings("https://github.com/indygreg/python-build-standalone/releases/download/20240107/cpython-3.12.1+20240107-x86_64-pc-windows-msvc-shared.tar.gz", spec.url);
    try testing.expectEqual(ArchiveType.tar_gz, spec.archive_type);
}

test "resolveDownloadUrl unsupported platform" {
    const allocator = testing.allocator;
    const version = ToolVersion{ .major = 3, .minor = 12, .patch = 1 };
    const platform = PlatformInfo{ .os = "freebsd", .arch = "x64" };

    try testing.expectError(error.UnsupportedPlatform, resolveDownloadUrl(allocator, version, platform));
}

test "getBinaryPath unix" {
    const allocator = testing.allocator;
    const platform = PlatformInfo{ .os = "linux", .arch = "x64" };

    const path = try getBinaryPath(allocator, platform);
    defer allocator.free(path);

    try testing.expectEqualStrings("bin/python3", path);
}

test "getBinaryPath windows" {
    const allocator = testing.allocator;
    const platform = PlatformInfo{ .os = "win", .arch = "x64" };

    const path = try getBinaryPath(allocator, platform);
    defer allocator.free(path);

    try testing.expectEqualStrings("python.exe", path);
}

test "getEnvironmentVars is null" {
    try testing.expect(PythonProvider.getEnvironmentVars == null);
}

test "fetchLatestVersion returns hardcoded 3.12.7" {
    const io = std.testing.io;
    const allocator = testing.allocator;
    const version = try fetchLatestVersion(io, allocator);

    try testing.expectEqual(@as(u32, 3), version.major);
    try testing.expectEqual(@as(u32, 12), version.minor);
    try testing.expectEqual(@as(u32, 7), version.patch);
}
