//! Reads the options of a command and says what is wrong with them.

const std = @import("std");
const sailor = @import("sailor");
const color = @import("../output/color.zig");

/// The commands of zr.
pub const commands = [_][]const u8{
    "run",     "watch",      "workflow", "list",     "graph",      "history",   "init",
    "cache",   "completion", "validate", "repo",     "version",    "workspace", "cd",
    "env",     "shell-hook", "affected", "clean",    "upgrade",    "alias",     "show",
    "explain", "export",     "which",    "tags",     "status",     "help",      "man",
};

pub fn isHelp(word: []const u8) bool {
    return std.mem.eql(u8, word, "--help") or std.mem.eql(u8, word, "-h");
}

/// The options that every command has. main.zig reads them before the command gets its own.
pub const global_flags = [_]sailor.arg.FlagDef{
    .{ .name = "profile", .short = 'p', .type = .string },
    .{ .name = "dry-run", .short = 'n', .type = .bool },
    .{ .name = "force", .type = .bool },
    .{ .name = "no-color", .type = .bool },
    .{ .name = "quiet", .short = 'q', .type = .bool },
    .{ .name = "verbose", .short = 'v', .type = .bool },
    .{ .name = "silent", .short = 's', .type = .bool },
    .{ .name = "format", .short = 'f', .type = .string, .default = "text" },
    .{ .name = "jobs", .short = 'j', .type = .int },
    .{ .name = "config", .type = .string },
    .{ .name = "affected", .type = .string },
    .{ .name = "show-env", .type = .bool },
    .{ .name = "show-outputs", .type = .bool },
    .{ .name = "grep", .type = .string },
    .{ .name = "grep-v", .type = .string },
    .{ .name = "highlight", .type = .string },
    .{ .name = "context", .short = 'C', .type = .int },
};

/// Lets `parser`, one of sailor, read `args`. If something is wrong, says what and returns false.
pub fn read(
    parser: anytype,
    args: []const []const u8,
    command: []const u8,
    ew: *std.Io.Writer,
    use_color: bool,
) !bool {
    const err = if (parser.parse(args)) return true else |err| err;
    const text = switch (err) {
        error.OutOfMemory => |e| return e,
        error.UnknownFlag => "unknown option",
        error.MissingValue => "missing value after",
        else => "wrong value",
    };
    const wrong = try findWrong(@TypeOf(parser.*), parser.allocator, args);
    try color.printError(ew, use_color, "{s}: {s} {s}\n", .{ command, text, wrong });
    if (parser.suggestion) |name| try ew.print("\n  Hint: did you mean --{s}?\n", .{name});
    return false;
}

/// The argument that the parser stumbles over.
fn findWrong(
    comptime Parser: type,
    gpa: std.mem.Allocator,
    args: []const []const u8,
) error{OutOfMemory}![]const u8 {
    for (1..args.len) |count| {
        var parser: Parser = .init(gpa);
        defer parser.deinit();
        parser.parse(args[0..count]) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            // The value is the next one.
            error.MissingValue => {},
            else => return args[count - 1],
        };
    }
    return args[args.len - 1];
}

test "read: names what is wrong" {
    const Parser = sailor.arg.Parser(&.{
        .{ .name = "tags", .type = .string },
        .{ .name = "jobs", .short = 'j', .type = .int },
    });
    const cases = [_]struct { []const []const u8, []const u8 }{
        .{ &.{ "build", "--tags=a", "-j", "2" }, "" },
        .{ &.{ "build", "--tag", "a" }, "run: unknown option --tag" },
        .{ &.{ "--tags", "a", "-x", "build" }, "run: unknown option -x" },
        .{ &.{ "--tags", "a", "--jobs", "many", "b" }, "run: wrong value many" },
        .{ &.{ "--tags", "a", "--jobs" }, "run: missing value after --jobs" },
    };
    for (cases) |case| {
        const args, const expected = case;
        var parser: Parser = .init(std.testing.allocator);
        defer parser.deinit();
        var buffer: [256]u8 = undefined;
        var ew: std.Io.Writer = .fixed(&buffer);
        try std.testing.expectEqual(expected.len == 0, try read(&parser, args, "run", &ew, false));
        try std.testing.expect(std.mem.find(u8, ew.buffered(), expected) != null);
    }
}
