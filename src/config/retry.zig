//! Whether a task that has failed gets another try, and when. A template or a mixin gives a task
//! those of these settings that it doesn't have itself.

const std = @import("std");

const Retry = @This();

/// How long a wait can get if nothing else is said.
const LONGEST_MS = 60_000;

/// The tries after the first one.
max: ?u32 = null,
/// How long to wait before the second one.
delay_ms: ?u64 = null,
/// How many times as long each wait is as the one before.
backoff_multiplier: ?f64 = null,
/// Whether each wait is up to a quarter longer or shorter.
jitter: ?bool = null,
max_backoff_ms: ?u64 = null,
/// If there are some, other exit codes are not worth another try.
on_codes: ?[]const u8 = null,
/// If there are some, the output must have one of these texts.
on_patterns: ?[]const []const u8 = null,

/// Takes the settings of `other` that are not there yet.
pub fn fill(self: *Retry, other: *const Retry) void {
    inline for (@typeInfo(Retry).@"struct".field_names) |name| {
        @field(self, name) = @field(self, name) orelse @field(other, name);
    }
}

/// Whether `isWorthIt` needs the output of the task.
pub fn needsOutput(self: *const Retry) bool {
    return (self.on_patterns orelse return false).len > 0;
}

/// Whether to try again after a failure with this exit code and output, if a try is left.
pub fn isWorthIt(self: *const Retry, exit_code: u8, output: []const u8) bool {
    if (self.on_codes) |codes| {
        if (codes.len > 0 and std.mem.findScalar(u8, codes, exit_code) == null) return false;
    }
    if (!self.needsOutput()) return true;
    for (self.on_patterns.?) |text| if (std.mem.find(u8, output, text) != null) return true;
    return false;
}

/// How long to wait if there have been `count` tries after the first one.
pub fn waitMs(self: *const Retry, count: u32, random: std.Random) u64 {
    const first = self.delay_ms orelse 0;
    const longest = self.max_backoff_ms orelse @max(first, LONGEST_MS);
    const factor = std.math.pow(f64, self.backoff_multiplier orelse 1, @floatFromInt(count));
    const wait = std.math.lossyCast(u64, @as(f64, @floatFromInt(first)) * factor);
    if (!(self.jitter orelse false)) return @min(wait, longest);
    const quarter = @min(wait, longest) / 4;
    return @min(wait - quarter +| random.uintAtMost(u64, 2 * quarter), longest);
}

test "waitMs" {
    const huge = std.math.maxInt(u64);
    // The settings, and the wait after no, one, two and ten tries.
    const Case = struct { Retry, [4]u64 };
    const cases = [_]Case{
        .{ .{}, .{ 0, 0, 0, 0 } },
        .{ .{ .delay_ms = 100 }, .{ 100, 100, 100, 100 } },
        .{ .{ .delay_ms = 100, .backoff_multiplier = 2 }, .{ 100, 200, 400, 60_000 } },
        .{ .{ .delay_ms = 100, .backoff_multiplier = 1.5 }, .{ 100, 150, 225, 5_766 } },
        .{ .{ .delay_ms = 100, .backoff_multiplier = 0 }, .{ 100, 0, 0, 0 } },
        .{
            .{ .delay_ms = 100, .backoff_multiplier = 3, .max_backoff_ms = 500 },
            .{ 100, 300, 500, 500 },
        },
        // A delay of its own counts, however long.
        .{
            .{ .delay_ms = 90_000, .backoff_multiplier = 2 },
            .{ 90_000, 90_000, 90_000, 90_000 },
        },
        .{ .{ .delay_ms = 90_000, .max_backoff_ms = 10 }, .{ 10, 10, 10, 10 } },
        .{
            .{ .delay_ms = 2, .backoff_multiplier = 1e300, .max_backoff_ms = huge },
            .{ 2, huge, huge, huge },
        },
    };
    var generator: std.Random.DefaultPrng = .init(0);
    for (cases) |case| for (case[1], [_]u32{ 0, 1, 2, 10 }) |expected, count| {
        try std.testing.expectEqual(expected, case[0].waitMs(count, generator.random()));
    };
}

test "waitMs: with jitter" {
    var generator: std.Random.DefaultPrng = .init(0);
    var least: u64 = std.math.maxInt(u64);
    var most: u64 = 0;
    const retry: Retry = .{ .delay_ms = 100, .jitter = true };
    for (0..1000) |_| {
        const wait = retry.waitMs(3, generator.random());
        least = @min(least, wait);
        most = @max(most, wait);
    }
    try std.testing.expectEqual([2]u64{ 75, 125 }, [2]u64{ least, most });

    const huge = std.math.maxInt(u64);
    const longest: Retry = .{ .delay_ms = huge, .max_backoff_ms = huge, .jitter = true };
    for (0..100) |_| {
        try std.testing.expect(longest.waitMs(1, generator.random()) >= huge / 4 * 3);
    }
    const limited: Retry = .{ .delay_ms = 100, .max_backoff_ms = 100, .jitter = true };
    for (0..100) |_| try std.testing.expect(limited.waitMs(1, generator.random()) <= 100);
}

test "fill" {
    var retry: Retry = .{ .max = 0, .jitter = false, .on_codes = &.{} };
    retry.fill(&.{ .max = 3, .delay_ms = 5, .jitter = true, .on_codes = &.{1} });
    try std.testing.expectEqualDeep(
        Retry{ .max = 0, .delay_ms = 5, .jitter = false, .on_codes = &.{} },
        retry,
    );
}
