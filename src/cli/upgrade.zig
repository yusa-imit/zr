//! `zr upgrade`: checks for a newer release, asks for confirmation, and installs it.
//!
//! Options: `--check`, `--version <ver>`, `--prerelease`, `--verbose`, `--help`. An unknown
//! option or a `--version` without a value prints a hint to `ew` and returns exit code 1.
//! Known gaps: the confirmation reads stdin once into a 256-byte buffer (EOF or any reply other
//! than `y`/`Y` cancels). `--version <ver>` installs that exact release, older or newer than
//! the running one; when it is missing from the release list or already running, the command
//! says so and exits 0. A release without an asset for this platform fails the command.

const std = @import("std");
const fs_util = @import("../util/fs_util.zig");
const output = @import("../output/color.zig");
const checker = @import("../upgrade/checker.zig");
const installer = @import("../upgrade/installer.zig");
const types = @import("../upgrade/types.zig");

pub fn cmdUpgrade(io: std.Io, allocator: std.mem.Allocator, args: []const []const u8, w: *std.Io.Writer, ew: *std.Io.Writer) !u8 {
    var options = types.UpgradeOptions{};

    // Parse arguments
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            try printHelp(ew);
            return 0;
        } else if (std.mem.eql(u8, arg, "--check")) {
            options.check_only = true;
        } else if (std.mem.eql(u8, arg, "--version")) {
            if (i + 1 >= args.len) {
                try ew.print("✗ [Upgrade]: --version requires a value\n", .{});
                return 1;
            }
            i += 1;
            options.version = args[i];
        } else if (std.mem.eql(u8, arg, "--prerelease")) {
            options.include_prerelease = true;
        } else if (std.mem.eql(u8, arg, "--verbose") or std.mem.eql(u8, arg, "-v")) {
            options.verbose = true;
        } else {
            try ew.print("✗ [Upgrade]: Unknown option '{s}'\n\n  Hint: Run 'zr upgrade --help' to see valid options\n", .{arg});
            return 1;
        }
    }

    return try runUpgrade(io, allocator, options, w, ew);
}

fn runUpgrade(io: std.Io, allocator: std.mem.Allocator, options: types.UpgradeOptions, w: *std.Io.Writer, ew: *std.Io.Writer) !u8 {
    _ = ew; // Not used in runUpgrade
    // Check for updates
    try w.print("Checking for updates...\n", .{});

    const maybe_release = try checker.checkForUpdate(io, allocator, .{
        .include_prerelease = options.include_prerelease,
        .version = options.version,
    });

    if (maybe_release) |release| {
        defer {
            var mutable_release = release;
            mutable_release.deinit();
        }

        const green = output.Code.green;
        const bold = output.Code.bold;
        const reset = output.Code.reset;

        try w.print("{s}{s}Update available:{s}\n", .{ green, bold, reset });
        try w.print("  Current: {s}\n", .{checker.CURRENT_VERSION});
        try w.print("  Latest:  {s}\n", .{release.version});
        try w.print("  Released: {s}\n\n", .{release.created_at});

        if (options.check_only) {
            try w.print("Run 'zr upgrade' to install the update.\n", .{});
            return 0;
        }

        // Confirm before installing
        try w.print("Do you want to upgrade? [y/N]: ", .{});

        const stdin_file = std.Io.File.stdin();
        var buf: [256]u8 = undefined;
        const bytes_read = try fs_util.read(io, stdin_file, &buf);
        const input = std.mem.trim(u8, buf[0..bytes_read], " \t\r\n");

        if (!std.mem.eql(u8, input, "y") and !std.mem.eql(u8, input, "Y")) {
            try w.print("Upgrade cancelled.\n", .{});
            return 0;
        }

        // Install the update
        try installer.installRelease(io, allocator, release, options.verbose);

        try w.print("\n{s}{s}✓ Upgrade complete!{s}\n", .{ green, bold, reset });
        try w.print("Run 'zr --version' to verify.\n", .{});

        return 0;
    } else if (options.version) |version| {
        try w.print("Version {s} was not found or is already installed.\n", .{version});
        return 0;
    } else {
        const green = output.Code.green;
        const bold = output.Code.bold;
        const reset = output.Code.reset;

        try w.print("{s}{s}✓ You are already on the latest version ({s}){s}\n", .{
            green,
            bold,
            checker.CURRENT_VERSION,
            reset,
        });
        return 0;
    }
}

fn printHelp(ew: *std.Io.Writer) !void {
    try ew.print(
        \\Usage: zr upgrade [OPTIONS]
        \\
        \\Upgrade zr to the latest version.
        \\
        \\Options:
        \\  --help, -h         Show this help message
        \\  --check            Check for updates without installing
        \\  --version <ver>    Upgrade to specific version (e.g., 0.0.5)
        \\  --prerelease       Include prerelease versions
        \\  --verbose, -v      Show detailed progress
        \\
        \\Examples:
        \\  zr upgrade                    # Upgrade to latest stable version
        \\  zr upgrade --check            # Check for updates only
        \\  zr upgrade --version 0.0.5    # Upgrade to specific version
        \\  zr upgrade --prerelease       # Include beta/rc versions
        \\
    , .{});
}

test "cmdUpgrade help" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var out_buf: [4096]u8 = undefined;
    var err_buf: [1024]u8 = undefined;
    const stdout = std.Io.File.stdout();
    var out_w = stdout.writer(io, &out_buf);
    const stderr_f = std.Io.File.stderr();
    var err_w = stderr_f.writer(io, &err_buf);
    const args = [_][]const u8{"--help"};
    const exit_code = try cmdUpgrade(io, allocator, &args, &out_w.interface, &err_w.interface);
    try std.testing.expectEqual(@as(u8, 0), exit_code);
}

test "UpgradeOptions defaults" {
    const options = types.UpgradeOptions{};
    try std.testing.expect(!options.check_only);
    try std.testing.expect(!options.include_prerelease);
    try std.testing.expect(!options.verbose);
    try std.testing.expect(options.version == null);
}

test "cmdUpgrade writes help to writer when --help provided" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var out_buf: [4096]u8 = undefined;
    var err_buf: [1024]u8 = undefined;
    const stdout = std.Io.File.stdout();
    var out_w = stdout.writer(io, &out_buf);
    const stderr_f = std.Io.File.stderr();
    var err_w = stderr_f.writer(io, &err_buf);

    const args = &[_][]const u8{"--help"};

    // This should FAIL until cmdUpgrade is refactored to accept writers
    const code = try cmdUpgrade(io, allocator, args, &out_w.interface, &err_w.interface);
    try std.testing.expectEqual(@as(u8, 0), code);
}

test "cmdUpgrade writes error to ew when unknown option provided" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var out_buf: [4096]u8 = undefined;
    var err_buf: [1024]u8 = undefined;
    const stdout = std.Io.File.stdout();
    var out_w = stdout.writer(io, &out_buf);
    const stderr_f = std.Io.File.stderr();
    var err_w = stderr_f.writer(io, &err_buf);

    const args = &[_][]const u8{"--unknown-option"};

    // This should FAIL until cmdUpgrade is refactored to accept writers
    const code = try cmdUpgrade(io, allocator, args, &out_w.interface, &err_w.interface);
    try std.testing.expectEqual(@as(u8, 1), code);
}
