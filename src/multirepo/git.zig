//! Runs git for the commands that look after several repositories.

const std = @import("std");
const Allocator = std.mem.Allocator;
const environ = @import("../util/environ.zig");
const subprocess = @import("../util/subprocess.zig");

const output_size_max = 10 * 1024 * 1024;

pub const Outcome = union(enum) {
    /// What git printed, without the space around it.
    output: []const u8,
    /// Why it failed, in a line.
    problem: []const u8,
};

/// `git <args>` in `folder`. Everything in the result belongs to `arena`.
pub fn run(
    io: std.Io,
    arena: Allocator,
    folder: []const u8,
    args: []const []const u8,
) !Outcome {
    var variables = try environ.createMap(arena);
    // `reason` looks for words that git translates.
    try variables.put("LC_ALL", "C.UTF-8");
    const argv = try std.mem.concat(arena, []const u8, &.{ &.{"git"}, args });
    const result = subprocess.run(io, arena, .{
        .argv = argv,
        .cwd = folder,
        .env_map = &variables,
        .max_output_bytes = output_size_max,
    }) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return .{ .problem = try std.fmt.allocPrint(arena, "git: {t}", .{err}) },
    };
    const has_passed = result.term == .exited and result.term.exited == 0;
    if (!has_passed) return .{ .problem = reason(result.stderr) };
    return .{ .output = std.mem.trim(u8, result.stdout, " \r\n") };
}

/// The line that tells most of what git says about a failure.
fn reason(text: []const u8) []const u8 {
    var last: []const u8 = "git failed";
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |line| {
        for ([_][]const u8{ "fatal: ", "error: " }) |start| {
            if (std.mem.startsWith(u8, line, start)) return line[start.len..];
        }
        last = line;
    }
    return last;
}

/// Whether `folder` is a repository itself. In any other folder, git goes to the one around it.
pub fn isRepository(io: std.Io, folder: []const u8) bool {
    var dir = std.Io.Dir.cwd().openDir(io, folder, .{}) catch return false;
    defer dir.close(io);
    return if (dir.access(io, ".git", .{})) true else |_| false;
}

test "reason" {
    const text = "Cloning into 'x'...\nfatal: no access\n\nPlease make sure.\n";
    try std.testing.expectEqualStrings("no access", reason(text));
    try std.testing.expectEqualStrings("b", reason("a\nb\n"));
    try std.testing.expectEqualStrings("git failed", reason(""));
}
