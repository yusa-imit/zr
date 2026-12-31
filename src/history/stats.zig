//! How long a task takes, from the times that it has run before.

const std = @import("std");
const Record = @import("store.zig").Record;

const Text = []const u8;

pub const Times = struct {
    avg_ms: u64,
    min_ms: u64,
    max_ms: u64,
    p50_ms: u64,
    p90_ms: u64,
    p99_ms: u64,

    /// Of the runs in which only `task` was asked for, or null if there are none.
    pub fn of(arena: std.mem.Allocator, records: []const Record, task: Text) !?Times {
        var found: std.ArrayList(u64) = .empty;
        var sum: u64 = 0;
        for (records) |*record| {
            if (!std.mem.eql(u8, record.task_name, task)) continue;
            try found.append(arena, record.duration_ms);
            sum +|= record.duration_ms;
        }
        const all = found.items;
        if (all.len == 0) return null;
        std.mem.sort(u64, all, {}, std.sort.asc(u64));
        return .{
            .avg_ms = sum / all.len,
            .min_ms = all[0],
            .max_ms = all[all.len - 1],
            .p50_ms = percentile(all, 0.50),
            .p90_ms = percentile(all, 0.90),
            .p99_ms = percentile(all, 0.99),
        };
    }

    /// `part` of the sorted values are not above the result, which may lie between two of them.
    fn percentile(sorted: []const u64, part: f64) u64 {
        const place = part * @as(f64, @floatFromInt(sorted.len - 1));
        const index: usize = @trunc(place);
        const below: f64 = @floatFromInt(sorted[index]);
        const above: f64 = @floatFromInt(sorted[@min(index + 1, sorted.len - 1)]);
        return @round(below + (place - @floor(place)) * (above - below));
    }

    /// Such as `~1.2s (avg), 0.8-3.5s range`.
    pub fn format(times: Times, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const unit: Unit = .of(times.avg_ms);
        try w.writeByte('~');
        try unit.write(times.avg_ms, w);
        try w.print("{s} (avg), ", .{unit.name});
        try unit.write(times.min_ms, w);
        try w.writeByte('-');
        try unit.write(times.max_ms, w);
        try w.print("{s} range", .{unit.name});
    }
};

/// A time in the largest unit that it has one of, such as `250ms` or `1.5m`.
pub const Duration = struct {
    ms: u64,

    pub fn format(duration: Duration, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const unit: Unit = .of(duration.ms);
        try unit.write(duration.ms, w);
        try w.writeAll(unit.name);
    }
};

const Unit = struct {
    name: Text,
    ms: u64,

    fn of(ms: u64) Unit {
        const units = [_]Unit{
            .{ .name = "h", .ms = 3_600_000 },
            .{ .name = "m", .ms = 60_000 },
            .{ .name = "s", .ms = 1000 },
        };
        for (units) |unit| if (ms >= unit.ms) return unit;
        return .{ .name = "ms", .ms = 1 };
    }

    fn write(unit: Unit, ms: u64, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (unit.ms == 1) return w.print("{d}", .{ms});
        const value = @as(f64, @floatFromInt(ms)) / @as(f64, @floatFromInt(unit.ms));
        try w.print("{d:.1}", .{value});
    }
};

fn runsOf(comptime times: []const u64) [times.len]Record {
    var records: [times.len]Record = undefined;
    for (&records, times) |*record, ms| record.* = .{
        .timestamp = 0,
        .task_name = "a",
        .success = true,
        .duration_ms = ms,
        .task_count = 1,
    };
    return records;
}

test "the times of a task" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { []const Record, Times }{
        .{ &comptime runsOf(&.{7}), .{
            .avg_ms = 7,
            .min_ms = 7,
            .max_ms = 7,
            .p50_ms = 7,
            .p90_ms = 7,
            .p99_ms = 7,
        } },
        .{ &comptime runsOf(&.{ 1000, 200, 300, 100, 500, 400, 900, 800, 700, 600 }), .{
            .avg_ms = 550,
            .min_ms = 100,
            .max_ms = 1000,
            .p50_ms = 550,
            .p90_ms = 910,
            .p99_ms = 991,
        } },
    };
    for (cases) |case| {
        const records, const times = case;
        try std.testing.expectEqual(times, (try Times.of(arena, records, "a")).?);
        // Not of the runs with other tasks
        try std.testing.expectEqual(null, try Times.of(arena, records, "b"));
    }
}

test "in the unit that fits" {
    const cases = [_]struct { [2]u64, Text, Text }{
        .{ .{ 250, 750 }, "~500ms (avg), 250-750ms range", "250ms" },
        .{ .{ 999, 1001 }, "~1.0s (avg), 1.0-1.0s range", "999ms" },
        .{ .{ 30_000, 90_000 }, "~1.0m (avg), 0.5-1.5m range", "30.0s" },
        .{ .{ 5_400_000, 5_400_000 }, "~1.5h (avg), 1.5-1.5h range", "1.5h" },
    };
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    inline for (cases) |case| {
        const records = comptime runsOf(&case[0]);
        const times = (try Times.of(arena_state.allocator(), &records, "a")).?;
        try std.testing.expectFmt(case[1], "{f}", .{times});
        const first: Duration = .{ .ms = case[0][0] };
        try std.testing.expectFmt(case[2], "{f}", .{first});
    }
}
