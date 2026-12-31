//! Reads the options of a command and says what is wrong with them.

const std = @import("std");
const color = @import("../output/color.zig");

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
    const Parser = @import("sailor").arg.Parser(&.{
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
