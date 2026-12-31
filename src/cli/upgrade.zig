//! `zr upgrade`: checks for a newer release, asks for confirmation, and installs it.
//!
//! Options: `--check`, `--version <ver>`, `--prerelease`, `--verbose`, `--help`. An unknown
//! option or a `--version` without a value prints a hint to `ew` and returns exit code 1.
//! Any reply other than `y`/`Y` cancels. Known gaps: `--version <ver>` installs that exact release,
//! older or newer than the running one; when it is missing from the release list or already
//! running, the command says so and exits 0. A release without an asset for this platform fails the
//! command.

const std = @import("std");
const common = @import("common.zig");
const output = @import("../output/color.zig");
const checker = @import("../upgrade/checker.zig");
const installer = @import("../upgrade/installer.zig");
const types = @import("../upgrade/types.zig");
const Args = @import("options.zig").Args;
const Syntax = @import("options.zig").Syntax;
const RunOptions = @import("run_options.zig").RunOptions;

pub const SYNTAX: Syntax = .{
    .command = "upgrade",
    .help =
    \\Usage: zr upgrade [options]
    \\
    \\Replaces zr by its latest version, after a question.
    \\
    \\Options:
    \\  --check            Only say whether there is a newer version
    \\  --version <ver>    Take this version, as in 1.114.0
    \\  --prerelease       Also look at versions that are not final
    \\  -h, --help         Show this help
    \\
    ,
    .flags = &.{
        .{ .name = "check", .type = .bool },
        .{ .name = "version", .type = .string },
        .{ .name = "prerelease", .type = .bool },
    },
};

pub fn run(
    io: std.Io,
    allocator: std.mem.Allocator,
    args: []const []const u8,
    settings: *const RunOptions,
    w: *std.Io.Writer,
    ew: *std.Io.Writer,
) !u8 {
    const use_color = settings.use_color;
    var given: Args(SYNTAX) = .init(allocator);
    defer given.deinit();
    if (try given.read(args, w, ew, use_color)) |code| return code;
    return runUpgrade(io, allocator, .{
        .check_only = given.has("check"),
        .version = given.text("version"),
        .include_prerelease = given.has("prerelease"),
        .verbose = settings.is_verbose,
    }, w, ew);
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

        var buf: [common.ANSWER_BYTES_MAX]u8 = undefined;
        const input = try common.readAnswer(io, w, &buf);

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

test "UpgradeOptions defaults" {
    const options = types.UpgradeOptions{};
    try std.testing.expect(!options.check_only);
    try std.testing.expect(!options.include_prerelease);
    try std.testing.expect(!options.verbose);
    try std.testing.expect(options.version == null);
}
