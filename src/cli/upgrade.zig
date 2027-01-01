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
const color = @import("../output/color.zig");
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
    }, w, use_color);
}

const good: color.Style = .{ .fg = .green, .bold = true };

fn runUpgrade(
    io: std.Io,
    allocator: std.mem.Allocator,
    options: types.UpgradeOptions,
    w: *std.Io.Writer,
    use_color: bool,
) !u8 {
    try w.writeAll("Checking for updates...\n");
    var release = try checker.checkForUpdate(io, allocator, .{
        .include_prerelease = options.include_prerelease,
        .version = options.version,
    }) orelse {
        if (options.version) |version| {
            try w.print("Version {s} was not found or is already installed.\n", .{version});
        } else {
            const text = "✓ You are already on the latest version ({s})";
            try color.print(w, use_color, good, text, .{checker.CURRENT_VERSION});
            try w.writeByte('\n');
        }
        return 0;
    };
    defer release.deinit();

    try color.print(w, use_color, good, "Update available:", .{});
    try w.print("\n  Current: {s}\n", .{checker.CURRENT_VERSION});
    try w.print("  Latest:  {s}\n", .{release.version});
    try w.print("  Released: {s}\n\n", .{release.created_at});
    if (options.check_only) {
        try w.writeAll("Run 'zr upgrade' to install the update.\n");
        return 0;
    }

    try w.writeAll("Do you want to upgrade? [y/N]: ");
    var buffer: [common.ANSWER_BYTES_MAX]u8 = undefined;
    const answer = try common.readAnswer(io, w, &buffer);
    if (!std.ascii.eqlIgnoreCase(answer, "y")) {
        try w.writeAll("Upgrade cancelled.\n");
        return 0;
    }
    try installer.installRelease(io, allocator, release, options.verbose);
    try w.writeByte('\n');
    try color.print(w, use_color, good, "✓ Upgrade complete!", .{});
    try w.writeAll("\nRun 'zr --version' to verify.\n");
    return 0;
}

test "UpgradeOptions defaults" {
    const options = types.UpgradeOptions{};
    try std.testing.expect(!options.check_only);
    try std.testing.expect(!options.include_prerelease);
    try std.testing.expect(!options.verbose);
    try std.testing.expect(options.version == null);
}
