const std = @import("std");
const fs_util = @import("../util/fs_util.zig");
const types = @import("types.zig");
const downloader = @import("downloader.zig");
const ToolKind = types.ToolKind;
const ToolVersion = types.ToolVersion;
const InstalledTool = types.InstalledTool;
const builtin = @import("builtin");
const platform = @import("../util/platform.zig");

/// Get the base directory for toolchain installations.
/// Returns ~/.zr/toolchains
pub fn getToolchainsDir(allocator: std.mem.Allocator) ![]u8 {
    const home = platform.getHome();
    return std.fmt.allocPrint(allocator, "{s}/.zr/toolchains", .{home});
}

/// Get the installation directory for a specific tool version.
/// e.g., ~/.zr/toolchains/node/20.11.1
pub fn getToolDir(allocator: std.mem.Allocator, kind: ToolKind, version: ToolVersion) ![]u8 {
    const base = try getToolchainsDir(allocator);
    defer allocator.free(base);

    const minor = version.minor orelse 0;
    if (version.patch) |p| {
        return std.fmt.allocPrint(allocator, "{s}/{s}/{d}.{d}.{d}", .{
            base,
            kind.toString(),
            version.major,
            minor,
            p,
        });
    } else if (version.minor != null) {
        return std.fmt.allocPrint(allocator, "{s}/{s}/{d}.{d}", .{
            base,
            kind.toString(),
            version.major,
            minor,
        });
    } else {
        return std.fmt.allocPrint(allocator, "{s}/{s}/{d}", .{
            base,
            kind.toString(),
            version.major,
        });
    }
}

/// Check if a specific tool version is already installed.
pub fn isInstalled(
    io: std.Io,
    allocator: std.mem.Allocator,
    kind: ToolKind,
    version: ToolVersion,
) !bool {
    const tool_dir = try getToolDir(allocator, kind, version);
    defer allocator.free(tool_dir);

    std.Io.Dir.accessAbsolute(io, tool_dir, .{}) catch return false;
    return true;
}

/// List all installed versions of a specific tool.
/// Returns array of InstalledTool structs.
/// Caller owns the returned array and all strings.
pub fn listInstalled(io: std.Io, allocator: std.mem.Allocator, kind: ToolKind) ![]InstalledTool {
    const base = try getToolchainsDir(allocator);
    defer allocator.free(base);

    const tool_base_dir = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ base, kind.toString() });
    defer allocator.free(tool_base_dir);

    var dir = std.Io.Dir.openDirAbsolute(io, tool_base_dir, .{ .iterate = true }) catch |err| {
        if (err == error.FileNotFound) return &.{};
        return err;
    };
    defer dir.close(io);

    var result = std.ArrayList(InstalledTool).empty;
    errdefer {
        for (result.items) |*item| item.deinit(allocator);
        result.deinit(allocator);
    }

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory) continue;

        // Parse version from directory name (e.g., "20.11.1" or "20.11")
        const version = ToolVersion.parse(entry.name) catch continue;

        const install_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ tool_base_dir, entry.name });
        errdefer allocator.free(install_path);

        try result.append(allocator, .{
            .kind = kind,
            .version = version,
            .install_path = install_path,
        });
    }

    return result.toOwnedSlice(allocator);
}

/// Download and install a specific tool version.
/// Downloads from official sources and extracts to ~/.zr/toolchains/{kind}/{version}
pub fn install(
    io: std.Io,
    allocator: std.mem.Allocator,
    kind: ToolKind,
    version: ToolVersion,
) !void {
    const tool_dir = try getToolDir(allocator, kind, version);
    defer allocator.free(tool_dir);

    // Check if already installed
    if (try isInstalled(io, allocator, kind, version)) {
        return error.AlreadyInstalled;
    }

    // Ensure parent directories exist
    const base = try getToolchainsDir(allocator);
    defer allocator.free(base);
    std.Io.Dir.createDirAbsolute(io, base, .default_dir) catch |err| {
        if (err != error.PathAlreadyExists) return err;
    };
    const tool_kind_dir = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ base, kind.toString() });
    defer allocator.free(tool_kind_dir);
    std.Io.Dir.createDirAbsolute(io, tool_kind_dir, .default_dir) catch |err| {
        if (err != error.PathAlreadyExists) return err;
    };

    // Create final version directory
    try std.Io.Dir.createDirAbsolute(io, tool_dir, .default_dir);

    // Resolve download URL
    const spec = try downloader.resolveDownloadUrl(allocator, kind, version);
    defer allocator.free(spec.url);

    // Create temporary download path
    const tmp_dir = try std.fmt.allocPrint(allocator, "{s}/tmp", .{base});
    defer allocator.free(tmp_dir);
    std.Io.Dir.createDirAbsolute(io, tmp_dir, .default_dir) catch |err| {
        if (err != error.PathAlreadyExists) return err;
    };

    const version_str = try version.toString(allocator);
    defer allocator.free(version_str);

    const archive_name = try std.fmt.allocPrint(allocator, "{s}-{s}.{s}", .{
        kind.toString(),
        version_str,
        switch (spec.archive_type) {
            .tar_gz => "tar.gz",
            .tar_xz => "tar.xz",
            .zip => "zip",
        },
    });
    defer allocator.free(archive_name);
    const archive_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ tmp_dir, archive_name });
    defer allocator.free(archive_path);

    // Download the archive
    std.debug.print("Downloading {s} {s} from {s}...\n", .{ kind.toString(), version_str, spec.url });
    try downloader.downloadFile(io, allocator, spec.url, archive_path);

    // Extract to tool directory
    std.debug.print("Extracting to {s}...\n", .{tool_dir});
    try downloader.extractArchive(io, allocator, archive_path, tool_dir, spec.archive_type);

    // Clean up temporary archive
    std.Io.Dir.deleteFileAbsolute(io, archive_path) catch {};

    std.debug.print("✓ Installed {s} {s}\n", .{ kind.toString(), version_str });
}

/// Uninstall a specific tool version.
pub fn uninstall(
    io: std.Io,
    allocator: std.mem.Allocator,
    kind: ToolKind,
    version: ToolVersion,
) !void {
    const tool_dir = try getToolDir(allocator, kind, version);
    defer allocator.free(tool_dir);

    try fs_util.deleteTreeAbsolute(io, tool_dir);
}

/// Find the best matching installed version for a requirement.
/// Returns null if no matching version is installed.
pub fn findInstalledMatch(io: std.Io, allocator: std.mem.Allocator, kind: ToolKind, required: ToolVersion) !?InstalledTool {
    const installed = try listInstalled(io, allocator, kind);
    defer {
        for (installed) |*tool| tool.deinit(allocator);
        allocator.free(installed);
    }

    // Find exact match first
    for (installed) |tool| {
        if (tool.version.matches(required)) {
            // Clone the result since we're freeing the original
            const path_copy = try allocator.dupe(u8, tool.install_path);
            return InstalledTool{
                .kind = tool.kind,
                .version = tool.version,
                .install_path = path_copy,
            };
        }
    }

    return null;
}

test "getToolchainsDir" {
    const allocator = std.testing.allocator;
    const dir = try getToolchainsDir(allocator);
    defer allocator.free(dir);

    try std.testing.expect(std.mem.endsWith(u8, dir, "/.zr/toolchains"));
}

test "getToolDir with patch version" {
    const allocator = std.testing.allocator;
    const version = try ToolVersion.parse("20.11.1");
    const dir = try getToolDir(allocator, .node, version);
    defer allocator.free(dir);

    try std.testing.expect(std.mem.endsWith(u8, dir, "/.zr/toolchains/node/20.11.1"));
}

test "getToolDir without patch version" {
    const allocator = std.testing.allocator;
    const version = try ToolVersion.parse("3.12");
    const dir = try getToolDir(allocator, .python, version);
    defer allocator.free(dir);

    try std.testing.expect(std.mem.endsWith(u8, dir, "/.zr/toolchains/python/3.12"));
}

test "isInstalled returns false for non-existent tool" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const version = try ToolVersion.parse("999.999.999");
    const installed = try isInstalled(io, allocator, .node, version);

    try std.testing.expect(!installed);
}

test "install and uninstall creates/removes directory" {
    const io = std.testing.io;
    try platform.createZrHomeForTest(io);
    // Skipping actual install test since it requires network access
    // The install function is tested via integration tests with actual downloads
    // Here we just verify the directory creation logic via uninstall
    const allocator = std.testing.allocator;
    const version = try ToolVersion.parse("99.99.99");

    // Manually create a test installation directory
    const tool_dir = try getToolDir(allocator, .zig, version);
    defer allocator.free(tool_dir);

    // Ensure parent directories exist
    const base = try getToolchainsDir(allocator);
    defer allocator.free(base);
    std.Io.Dir.createDirAbsolute(io, base, .default_dir) catch |err| {
        if (err != error.PathAlreadyExists) return err;
    };
    const tool_kind_dir = try std.fmt.allocPrint(allocator, "{s}/zig", .{base});
    defer allocator.free(tool_kind_dir);
    std.Io.Dir.createDirAbsolute(io, tool_kind_dir, .default_dir) catch |err| {
        if (err != error.PathAlreadyExists) return err;
    };

    // Create test directory
    std.Io.Dir.createDirAbsolute(io, tool_dir, .default_dir) catch |err| {
        if (err != error.PathAlreadyExists) return err;
    };

    // Verify installed
    const installed = try isInstalled(io, allocator, .zig, version);
    try std.testing.expect(installed);

    // Cleanup
    try uninstall(io, allocator, .zig, version);

    // Verify removed
    const still_installed = try isInstalled(io, allocator, .zig, version);
    try std.testing.expect(!still_installed);
}

test "listInstalled returns empty array for tool with no installations" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const installed = try listInstalled(io, allocator, .deno);
    defer allocator.free(installed);

    // Should return empty array (or potentially existing installations)
    // We can't assert zero because the system might have real installations
    // Just verify it doesn't crash
}

test "findInstalledMatch returns null when no match" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const required = try ToolVersion.parse("999.999.999");
    const match = try findInstalledMatch(io, allocator, .node, required);

    try std.testing.expectEqual(@as(?InstalledTool, null), match);
}
