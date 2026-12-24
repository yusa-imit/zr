const std = @import("std");
const types = @import("../config/types.zig");
const versioning_types = @import("../versioning/types.zig");
const bump = @import("../versioning/bump.zig");
const config_loader = @import("../config/loader.zig");

pub fn cmdVersion(io: std.Io, allocator: std.mem.Allocator, args: []const []const u8) !void {
    var out_buf: [4096]u8 = undefined;
    const stdout_file = std.Io.File.stdout();
    var stdout_writer = stdout_file.writer(io, &out_buf);
    defer stdout_writer.interface.flush() catch {};

    var err_buf: [4096]u8 = undefined;
    const stderr_file = std.Io.File.stderr();
    var stderr_writer = stderr_file.writer(io, &err_buf);
    defer stderr_writer.interface.flush() catch {};

    // Parse command-line arguments
    var bump_type: ?versioning_types.BumpType = null;
    var package_path: ?[]const u8 = null;
    var config_path: []const u8 = "zr.toml";

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--bump") or std.mem.eql(u8, arg, "-b")) {
            if (i + 1 >= args.len) {
                try stderr_writer.interface.print("✗ [Version]: --bump requires a value\n\n  Hint: Use major, minor, or patch\n", .{});
                try stderr_writer.interface.flush();
                std.process.exit(1);
            }
            i += 1;
            bump_type = versioning_types.BumpType.fromString(args[i]);
            if (bump_type == null) {
                try stderr_writer.interface.print("✗ [Version]: invalid bump type '{s}'\n\n  Hint: Use major, minor, or patch\n", .{args[i]});
                try stderr_writer.interface.flush();
                std.process.exit(1);
            }
        } else if (std.mem.eql(u8, arg, "--package") or std.mem.eql(u8, arg, "-p")) {
            if (i + 1 >= args.len) {
                try stderr_writer.interface.print("✗ [Version]: --package requires a path\n", .{});
                try stderr_writer.interface.flush();
                std.process.exit(1);
            }
            i += 1;
            package_path = args[i];
        } else if (std.mem.eql(u8, arg, "--config") or std.mem.eql(u8, arg, "-c")) {
            if (i + 1 >= args.len) {
                try stderr_writer.interface.print("✗ [Version]: --config requires a path\n", .{});
                try stderr_writer.interface.flush();
                std.process.exit(1);
            }
            i += 1;
            config_path = args[i];
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            try printHelp(&stdout_writer.interface);
            return;
        } else {
            try stderr_writer.interface.print("✗ [Version]: unknown argument '{s}'\n", .{arg});
            try printHelp(&stderr_writer.interface);
            try stderr_writer.interface.flush();
            std.process.exit(1);
        }
    }

    // Load config
    var config = config_loader.loadFromFile(io, allocator, config_path) catch |err| {
        try stderr_writer.interface.print("✗ [Version]: failed to load {s}: {}\n\n  Hint: Add a [versioning] section to your zr.toml\n", .{ config_path, err });
        try stderr_writer.interface.flush();
        std.process.exit(1);
    };
    defer config.deinit();

    // Check if versioning is configured
    if (config.versioning == null) {
        try stderr_writer.interface.print("✗ [Version]: [versioning] section not found in zr.toml\n\n  Add the following to your zr.toml:\n\n  [versioning]\n  mode = \"independent\"  # or \"fixed\"\n  convention = \"conventional\"  # or \"manual\"\n", .{});
        try stderr_writer.interface.flush();
        std.process.exit(1);
    }

    const versioning = config.versioning.?;

    // For now, implement simple package.json version bumping
    // In the future, this will handle workspace packages based on mode
    const pkg_path = package_path orelse "package.json";

    // Check if package.json exists
    const pkg_file = std.Io.Dir.cwd().openFile(io, pkg_path, .{}) catch |err| {
        if (err == error.FileNotFound) {
            try stderr_writer.interface.print("✗ [Version]: {s} not found\n\n  Hint: Use --package to specify a different file\n", .{pkg_path});
            try stderr_writer.interface.flush();
            std.process.exit(1);
        }
        return err;
    };
    pkg_file.close(io);

    // Read current version
    const current_version = try bump.readPackageJsonVersion(io, allocator, pkg_path);
    defer allocator.free(current_version);

    if (bump_type == null) {
        // Just display current version and mode
        try stdout_writer.interface.print("Current version: {s}\n", .{current_version});
        try stdout_writer.interface.print("Versioning mode: {s}\n", .{@tagName(versioning.mode)});
        try stdout_writer.interface.print("Convention: {s}\n", .{@tagName(versioning.convention)});
        try stdout_writer.interface.print("\nTo bump version, use:\n", .{});
        try stdout_writer.interface.print("  zr version --bump=patch   # {s} → ", .{current_version});
        const example_patch = try bump.bumpVersion(allocator, current_version, .patch);
        defer allocator.free(example_patch);
        try stdout_writer.interface.print("{s}\n", .{example_patch});
        try stdout_writer.interface.print("  zr version --bump=minor   # {s} → ", .{current_version});
        const example_minor = try bump.bumpVersion(allocator, current_version, .minor);
        defer allocator.free(example_minor);
        try stdout_writer.interface.print("{s}\n", .{example_minor});
        try stdout_writer.interface.print("  zr version --bump=major   # {s} → ", .{current_version});
        const example_major = try bump.bumpVersion(allocator, current_version, .major);
        defer allocator.free(example_major);
        try stdout_writer.interface.print("{s}\n", .{example_major});
        return;
    }

    // Bump the version
    const new_version = try bump.bumpVersion(allocator, current_version, bump_type.?);
    defer allocator.free(new_version);

    // Write back to package.json
    try bump.writePackageJsonVersion(io, allocator, pkg_path, new_version);

    try stdout_writer.interface.print("✓ Version bumped: {s} → {s}\n", .{ current_version, new_version });
    try stdout_writer.interface.print("  Updated: {s}\n", .{pkg_path});
}

fn printHelp(writer: anytype) !void {
    const help_text =
        \\Usage: zr version [options]
        \\
        \\Manage package versions in a workspace.
        \\
        \\Options:
        \\  --bump, -b <type>       Bump version (major|minor|patch)
        \\  --package, -p <path>    Package file to update (default: package.json)
        \\  --help, -h              Show this help message
        \\
        \\Examples:
        \\  zr version                    # Show current version
        \\  zr version --bump=patch       # Bump patch version (1.2.3 → 1.2.4)
        \\  zr version --bump=minor       # Bump minor version (1.2.3 → 1.3.0)
        \\  zr version --bump=major       # Bump major version (1.2.3 → 2.0.0)
        \\  zr version -p pkg/package.json -b patch  # Bump specific package
        \\
    ;
    try writer.print("{s}", .{help_text});
}

test "cmdVersion help does not error" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const args = [_][]const u8{"--help"};
    // Verify --help flag is parsed and returns without error
    // This tests that the help path doesn't crash and exits cleanly
    try cmdVersion(io, allocator, &args);

    // Note: Cannot easily test error paths like "--bump missing_value" or invalid bump types
    // because cmdVersion calls std.process.exit() directly, which terminates the test process.
    // Those error paths are tested via integration tests in tests/version_test.zig
}

test "printHelp writes expected output" {
    var buf: [4096]u8 = undefined;
    var stream = std.io.fixedBufferStream(&buf);
    const writer = stream.writer();

    try printHelp(writer);
    const output = stream.getWritten();

    // Verify help output contains key sections and information
    try std.testing.expect(output.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, output, "Usage:") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "zr version") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "--bump") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "--package") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "Examples:") != null);

    // Verify examples show version bump semantics
    try std.testing.expect(std.mem.indexOf(u8, output, "--bump=patch") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "--bump=minor") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "--bump=major") != null);
}
