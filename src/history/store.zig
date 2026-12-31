//! What has run in a project: a file with a line for each run, the last run at the end.
//!
//! A line has these parts, with tabs between them: when the run started, in seconds after 1970, the
//! tasks that were asked for, with commas between them, `ok` or `fail`, for how many ms it ran, how
//! many tasks, how many retries, two zeros, the tags of `--add-tag`, and what `joinParams` makes of
//! the parameters. The zeros were memory and processor time, up to 1.114.0. The lines of older
//! versions end after how many tasks there were, or later.

const std = @import("std");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Text = []const u8;

/// Where the history of a project is, in its folder.
pub const PATH = ".zr_history";

pub const Record = struct {
    timestamp: i64,
    /// The tasks that were asked for, with commas between them, without what they need.
    task_name: Text,
    success: bool,
    duration_ms: u64,
    /// With what the tasks need.
    task_count: u32,
    retry_count: u32 = 0,
    /// With commas between them.
    runtime_tags: Text = "",
    params: ?Text = null,

    /// The names in `task_name`, the last one first.
    pub fn tasks(self: *const Record) std.mem.SplitBackwardsIterator(u8, .scalar) {
        return std.mem.splitBackwardsScalar(u8, self.task_name, ',');
    }

    pub fn tags(self: *const Record) std.mem.TokenIterator(u8, .scalar) {
        return std.mem.tokenizeScalar(u8, self.runtime_tags, ',');
    }

    fn parse(line: Text) ?Record {
        var parts = std.mem.splitScalar(u8, line, '\t');
        const timestamp = numberIn(i64, parts.next()) orelse return null;
        const task_name = parts.next() orelse return null;
        const outcome = parts.next() orelse return null;
        const duration_ms = numberIn(u64, parts.next()) orelse return null;
        const task_count = numberIn(u32, parts.next()) orelse return null;
        const retry_count = numberIn(u32, parts.next()) orelse 0;
        _ = parts.next();
        _ = parts.next();
        const runtime_tags = parts.next() orelse "";
        const params = parts.next() orelse "";
        return .{
            .timestamp = timestamp,
            .task_name = task_name,
            .success = std.mem.eql(u8, outcome, "ok"),
            .duration_ms = duration_ms,
            .task_count = task_count,
            .retry_count = retry_count,
            .runtime_tags = runtime_tags,
            .params = if (params.len > 0) params else null,
        };
    }

    fn numberIn(T: type, text: ?Text) ?T {
        return std.fmt.parseInt(T, text orelse return null, 10) catch null;
    }
};

pub fn append(io: Io, arena: Allocator, record: *const Record) !void {
    const line = try std.fmt.allocPrint(arena, "{d}\t{s}\t{s}\t{d}\t{d}\t{d}\t0\t0\t{s}\t{s}\n", .{
        record.timestamp,
        record.task_name,
        if (record.success) "ok" else "fail",
        record.duration_ms,
        record.task_count,
        record.retry_count,
        record.runtime_tags,
        record.params orelse "",
    });
    // Another zr may be writing at the same time.
    const options: Io.Dir.CreateFileOptions = .{ .truncate = false, .lock = .exclusive };
    const file = try Io.Dir.cwd().createFile(io, PATH, options);
    defer file.close(io);
    try file.writePositionalAll(io, line, try file.length(io));
}

/// More than this at the end of the file is not looked at. It has room for tens of thousands of
/// runs.
const bytes_max = 4 << 20;

/// The last `count_max` runs, the last one at the end. What is no run is left out.
pub fn readLast(io: Io, arena: Allocator, count_max: usize) ![]const Record {
    const file = Io.Dir.cwd().openFile(io, PATH, .{}) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => |e| return e,
    };
    defer file.close(io);
    const length = try file.length(io);
    const buffer = try arena.alloc(u8, @min(length, bytes_max));
    const read_len = try file.readPositionalAll(io, buffer, length - buffer.len);
    var text: Text = buffer[0..read_len];
    if (length > buffer.len) {
        // The first line is not whole.
        const end = std.mem.findScalar(u8, text, '\n') orelse text.len;
        text = text[end..];
    }

    var records: std.ArrayList(Record) = .empty;
    var lines = std.mem.splitBackwardsScalar(u8, text, '\n');
    while (records.items.len < count_max) {
        const line = lines.next() orelse break;
        if (Record.parse(std.mem.trimEnd(u8, line, "\r"))) |record| {
            try records.append(arena, record);
        }
    }
    std.mem.reverse(Record, records.items);
    return records.items;
}

/// Whether there was a history.
pub fn clear(io: Io) !bool {
    Io.Dir.cwd().deleteFile(io, PATH) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => |e| return e,
    };
    return true;
}

/// `pairs` as one text for a record, or null if there are none: `count=3,unit=km`. A character of a
/// value that ends the pair or the line, or a `%`, is written as `%` and two digits. The caller
/// owns the result.
pub fn joinParams(
    gpa: Allocator,
    pairs: []const [2][]const u8,
) error{OutOfMemory}!?[]const u8 {
    if (pairs.len == 0) return null;
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(gpa);
    for (pairs, 0..) |pair, index| {
        if (index > 0) try text.append(gpa, ',');
        try text.appendSlice(gpa, pair[0]);
        try text.append(gpa, '=');
        for (pair[1]) |byte| switch (byte) {
            0...31, ',', '%' => try text.print(gpa, "%{X:0>2}", .{byte}),
            else => try text.append(gpa, byte),
        };
    }
    return try text.toOwnedSlice(gpa);
}

/// What `joinParams` has joined, each pair as `name=value`.
pub fn splitParams(
    arena: Allocator,
    text: []const u8,
) error{OutOfMemory}![]const []const u8 {
    var pairs: std.ArrayList([]const u8) = .empty;
    var parts = std.mem.splitScalar(u8, text, ',');
    while (parts.next()) |part| {
        const pair = try arena.dupe(u8, part);
        // It gets only shorter, so it can be done in place.
        const decoded = std.Uri.percentDecodeInPlace(pair);
        const is_new = pairs.items.len == 0 or std.mem.findScalar(u8, part, '=') != null;
        if (is_new) {
            try pairs.append(arena, decoded);
        } else {
            // Up to 1.114.0, a comma in a value was written as it is.
            const last = &pairs.items[pairs.items.len - 1];
            last.* = try std.mem.concat(arena, u8, &.{ last.*, ",", decoded });
        }
    }
    return pairs.items;
}

test "splitParams: takes apart what joinParams joined, and older texts" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const pairs = [_][2][]const u8{ .{ "a", "1,b=2" }, .{ "c", "%2C\t\n" }, .{ "d", "" } };
    const text = (try joinParams(arena, &pairs)).?;
    try std.testing.expectEqualStrings("a=1%2Cb=2,c=%252C%09%0A,d=", text);
    const cases = [_]struct { []const u8, []const []const u8 }{
        .{ text, &.{ "a=1,b=2", "c=%2C\t\n", "d=" } },
        .{ "a=1,2,b=50%", &.{ "a=1,2", "b=50%" } },
    };
    for (cases) |case| {
        try std.testing.expectEqualDeep(case[1], try splitParams(arena, case[0]));
    }
    try std.testing.expectEqual(null, try joinParams(arena, &.{}));
}
