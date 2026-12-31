const std = @import("std");
const fs_util = @import("../util/fs_util.zig");

/// A single execution history record.
pub const Record = struct {
    /// Unix timestamp (seconds since epoch) of when the run started.
    timestamp: i64,
    /// The tasks that were asked for, with commas between them, without what they need.
    task_name: []const u8,
    /// Whether all tasks in the run succeeded.
    success: bool,
    /// Total wall-clock duration in milliseconds.
    duration_ms: u64,
    /// Number of tasks that ran (including deps).
    task_count: u32,
    /// Total number of retry attempts across all tasks (0 if all succeeded on first try).
    retry_count: u32,
    /// Runtime tags added with --add-tag (comma-separated, owned if non-null).
    runtime_tags: ?[]const u8 = null,
    /// The values of the parameters, from `joinParams` (owned if non-null).
    params: ?[]const u8 = null,

    /// The names in `task_name`, the last one first.
    pub fn tasks(self: *const Record) std.mem.SplitBackwardsIterator(u8, .scalar) {
        return std.mem.splitBackwardsScalar(u8, self.task_name, ',');
    }

    pub fn deinit(self: Record, allocator: std.mem.Allocator) void {
        allocator.free(self.task_name);
        if (self.runtime_tags) |t| allocator.free(t);
        if (self.params) |p| allocator.free(p);
    }
};

/// History store backed by a line-delimited text file.
/// Each line: `<timestamp>\t<task_name>\t<ok|fail>\t<duration_ms>\t<task_count>\t<retry_count>\t0\t0\t<tags>\t<params>`.
/// The two zeros were the memory and the processor time of a run, up to 1.114.0.
pub const Store = struct {
    path: []const u8, // owned
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, path: []const u8) !Store {
        return Store{
            .allocator = allocator,
            .path = try allocator.dupe(u8, path),
        };
    }

    pub fn deinit(self: Store) void {
        self.allocator.free(self.path);
    }

    /// Append a record to the history file. Creates the file if it doesn't exist.
    pub fn append(self: *const Store, io: std.Io, record: Record) !void {
        const file = std.Io.Dir.cwd().openFile(
            io,
            self.path,
            .{ .mode = .read_write },
        ) catch |err| blk: {
            if (err == error.FileNotFound) {
                break :blk try std.Io.Dir.cwd().createFile(io, self.path, .{});
            }
            return err;
        };
        defer file.close(io);

        // Seek to end for appending
        try fs_util.seekToEnd(io, file);

        const text = "{d}\t{s}\t{s}\t{d}\t{d}\t{d}\t0\t0\t{s}\t{s}\n";
        const line = try std.fmt.allocPrint(self.allocator, text, .{
            record.timestamp,
            record.task_name,
            if (record.success) "ok" else "fail",
            record.duration_ms,
            record.task_count,
            record.retry_count,
            record.runtime_tags orelse "",
            record.params orelse "",
        });
        defer self.allocator.free(line);
        try file.writeStreamingAll(io, line);
    }

    /// Load the last `limit` records from the history file.
    /// Returns an owned ArrayList; caller must deinit each Record and the list.
    pub fn loadLast(self: *const Store, io: std.Io, allocator: std.mem.Allocator, limit: usize) !std.ArrayList(Record) {
        var records = std.ArrayList(Record).empty;
        errdefer {
            for (records.items) |r| r.deinit(allocator);
            records.deinit(allocator);
        }

        const content = fs_util.readFileAlloc(io, std.Io.Dir.cwd(), allocator, self.path, 10 * 1024 * 1024) catch |err| {
            if (err == error.FileNotFound) return records;
            return err;
        };
        defer allocator.free(content);

        // Parse all lines and collect the last `limit`
        var line_it = std.mem.splitScalar(u8, content, '\n');
        // Collect all valid records first (may be more than limit)
        var all = std.ArrayList(Record).empty;
        defer {
            // Only free the ones NOT transferred to `records`
            // (we transfer all, then trim below)
            for (all.items) |r| r.deinit(allocator);
            all.deinit(allocator);
        }

        while (line_it.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \t\r");
            if (trimmed.len == 0) continue;
            const record = parseLine(allocator, trimmed) catch continue;
            try all.append(allocator, record);
        }

        // Take the last `limit` records
        const start = if (all.items.len > limit) all.items.len - limit else 0;
        const slice = all.items[start..];

        for (slice) |r| {
            // Dupe task_name so it's independent of `all`'s memory
            const owned = Record{
                .timestamp = r.timestamp,
                .task_name = try allocator.dupe(u8, r.task_name),
                .success = r.success,
                .duration_ms = r.duration_ms,
                .task_count = r.task_count,
                .retry_count = r.retry_count,
                .runtime_tags = if (r.runtime_tags) |t| try allocator.dupe(u8, t) else null,
                .params = if (r.params) |p| try allocator.dupe(u8, p) else null,
            };
            try records.append(allocator, owned);
        }

        // all.items will be freed by errdefer/defer above (they still own their copies)
        return records;
    }

    /// Delete all history records by removing the history file.
    /// Returns true if the file existed and was removed; false if there was nothing to clear.
    pub fn clear(self: *const Store, io: std.Io) !bool {
        std.Io.Dir.cwd().deleteFile(io, self.path) catch |err| {
            if (err == error.FileNotFound) return false;
            return err;
        };
        return true;
    }
};

/// Parse a single history line.
fn parseLine(allocator: std.mem.Allocator, line: []const u8) !Record {
    var it = std.mem.splitScalar(u8, line, '\t');

    const ts_str = it.next() orelse return error.InvalidFormat;
    const name_str = it.next() orelse return error.InvalidFormat;
    const status_str = it.next() orelse return error.InvalidFormat;
    const dur_str = it.next() orelse return error.InvalidFormat;
    const count_str = it.next() orelse return error.InvalidFormat;
    const retry_str = it.next(); // Optional for backward compatibility
    _ = it.next(); // The memory of the run, up to 1.114.0
    _ = it.next(); // Its processor time, too
    const tags_str = it.next(); // Optional (v1.102.0+)
    const params_str = it.next(); // Optional (params-in-history feature)

    const timestamp = std.fmt.parseInt(i64, ts_str, 10) catch return error.InvalidFormat;
    const duration_ms = std.fmt.parseInt(u64, dur_str, 10) catch return error.InvalidFormat;
    const task_count = std.fmt.parseInt(u32, count_str, 10) catch return error.InvalidFormat;
    const retry_count = if (retry_str) |s| std.fmt.parseInt(u32, s, 10) catch 0 else 0;
    const success = std.mem.eql(u8, status_str, "ok");
    const runtime_tags = if (tags_str) |s| (if (s.len > 0) try allocator.dupe(u8, s) else null) else null;
    const params = if (params_str) |s| (if (s.len > 0) try allocator.dupe(u8, s) else null) else null;

    return Record{
        .timestamp = timestamp,
        .task_name = try allocator.dupe(u8, name_str),
        .success = success,
        .duration_ms = duration_ms,
        .task_count = task_count,
        .retry_count = retry_count,
        .runtime_tags = runtime_tags,
        .params = params,
    };
}

/// `pairs` as one text for a record, or null if there are none: `count=3,unit=km`. A character of a
/// value that ends the pair or the line, or a `%`, is written as `%` and two digits. The caller owns
/// the result.
pub fn joinParams(
    gpa: std.mem.Allocator,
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
    arena: std.mem.Allocator,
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

/// Where the history of a project is, in its folder.
pub const PATH = ".zr_history";

/// Caller owns the result.
pub fn defaultHistoryPath(allocator: std.mem.Allocator) error{OutOfMemory}![]const u8 {
    return allocator.dupe(u8, PATH);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test {
    // Include stats.zig tests in test compilation
    _ = @import("stats.zig");
}

test "parseLine: valid line with retry_count" {
    const allocator = std.testing.allocator;
    const line = "1700000000\tbuild\tok\t1234\t3\t2";
    const record = try parseLine(allocator, line);
    defer record.deinit(allocator);

    try std.testing.expectEqual(@as(i64, 1700000000), record.timestamp);
    try std.testing.expectEqualStrings("build", record.task_name);
    try std.testing.expect(record.success);
    try std.testing.expectEqual(@as(u64, 1234), record.duration_ms);
    try std.testing.expectEqual(@as(u32, 3), record.task_count);
    try std.testing.expectEqual(@as(u32, 2), record.retry_count);
}

test "parseLine: backward compatibility (no retry_count)" {
    const allocator = std.testing.allocator;
    const line = "1700000000\tbuild\tok\t1234\t3";
    const record = try parseLine(allocator, line);
    defer record.deinit(allocator);

    try std.testing.expectEqual(@as(i64, 1700000000), record.timestamp);
    try std.testing.expectEqualStrings("build", record.task_name);
    try std.testing.expect(record.success);
    try std.testing.expectEqual(@as(u64, 1234), record.duration_ms);
    try std.testing.expectEqual(@as(u32, 3), record.task_count);
    try std.testing.expectEqual(@as(u32, 0), record.retry_count); // defaults to 0
}

test "parseLine: fail status" {
    const allocator = std.testing.allocator;
    const line = "1700000001\ttest\tfail\t500\t1\t0";
    const record = try parseLine(allocator, line);
    defer record.deinit(allocator);

    try std.testing.expect(!record.success);
    try std.testing.expectEqual(@as(u32, 0), record.retry_count);
}

test "parseLine: invalid format returns error" {
    const allocator = std.testing.allocator;
    const result = parseLine(allocator, "not-a-valid-line");
    try std.testing.expectError(error.InvalidFormat, result);
}

test "Store: append and loadLast round-trip" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    // Use a temp file
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const tmp_path = try tmp_dir.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const hist_path = try std.fmt.allocPrint(allocator, "{s}/test_history.log", .{tmp_path});
    defer allocator.free(hist_path);

    var store = try Store.init(allocator, hist_path);
    defer store.deinit();

    // Append two records
    const r1 = Record{
        .timestamp = 1000,
        .task_name = "build",
        .success = true,
        .duration_ms = 200,
        .task_count = 2,
        .retry_count = 1,
    };
    const r2 = Record{
        .timestamp = 2000,
        .task_name = "test",
        .success = false,
        .duration_ms = 50,
        .task_count = 1,
        .retry_count = 3,
    };

    try store.append(io, r1);
    try store.append(io, r2);

    // Load last 2
    var loaded = try store.loadLast(io, allocator, 2);
    defer {
        for (loaded.items) |r| r.deinit(allocator);
        loaded.deinit(allocator);
    }

    try std.testing.expectEqual(@as(usize, 2), loaded.items.len);
    try std.testing.expectEqualStrings("build", loaded.items[0].task_name);
    try std.testing.expect(loaded.items[0].success);
    try std.testing.expectEqualStrings("test", loaded.items[1].task_name);
    try std.testing.expect(!loaded.items[1].success);
}

test "Store: loadLast with limit smaller than total" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const tmp_path = try tmp_dir.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const hist_path = try std.fmt.allocPrint(allocator, "{s}/test_history2.log", .{tmp_path});
    defer allocator.free(hist_path);

    var store = try Store.init(allocator, hist_path);
    defer store.deinit();

    // Append 5 records
    var i: i64 = 0;
    while (i < 5) : (i += 1) {
        try store.append(io, Record{
            .timestamp = i * 100,
            .task_name = "task",
            .success = true,
            .duration_ms = 10,
            .task_count = 1,
            .retry_count = 0,
        });
    }

    // Load only last 3
    var loaded = try store.loadLast(io, allocator, 3);
    defer {
        for (loaded.items) |r| r.deinit(allocator);
        loaded.deinit(allocator);
    }

    try std.testing.expectEqual(@as(usize, 3), loaded.items.len);
    // The last 3 have timestamps 200, 300, 400
    try std.testing.expectEqual(@as(i64, 200), loaded.items[0].timestamp);
    try std.testing.expectEqual(@as(i64, 400), loaded.items[2].timestamp);
}

test "Store: loadLast on missing file returns empty list" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var store = try Store.init(allocator, "/tmp/zr_test_nonexistent_history_12345.log");
    defer store.deinit();

    var loaded = try store.loadLast(io, allocator, 10);
    defer loaded.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 0), loaded.items.len);
}

test "Store.clear: removes existing history file and returns true" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const tmp_path = try tmp_dir.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const hist_path = try std.fmt.allocPrint(allocator, "{s}/test_history_clear.log", .{tmp_path});
    defer allocator.free(hist_path);

    var store = try Store.init(allocator, hist_path);
    defer store.deinit();

    // Write a record so the file exists
    try store.append(io, Record{
        .timestamp = 1000,
        .task_name = "build",
        .success = true,
        .duration_ms = 100,
        .task_count = 1,
        .retry_count = 0,
    });

    // Verify file exists
    {
        var loaded = try store.loadLast(io, allocator, 10);
        defer {
            for (loaded.items) |r| r.deinit(allocator);
            loaded.deinit(allocator);
        }
        try std.testing.expectEqual(@as(usize, 1), loaded.items.len);
    }

    // Clear should return true (file existed and was removed)
    const cleared = try store.clear(io);
    try std.testing.expect(cleared);

    // After clear, loadLast should return empty list
    var after = try store.loadLast(io, allocator, 10);
    defer after.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), after.items.len);
}

test "Store.clear: returns false when no history file exists" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var store = try Store.init(allocator, "/tmp/zr_test_nonexistent_clear_12345.log");
    defer store.deinit();

    // Clear on non-existent file returns false
    const cleared = try store.clear(io);
    try std.testing.expect(!cleared);
}

test "Store.clear: double clear returns false on second call" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const tmp_path = try tmp_dir.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const hist_path = try std.fmt.allocPrint(allocator, "{s}/test_history_double_clear.log", .{tmp_path});
    defer allocator.free(hist_path);

    var store = try Store.init(allocator, hist_path);
    defer store.deinit();

    // Write a record so the file exists
    try store.append(io, Record{
        .timestamp = 5000,
        .task_name = "test",
        .success = false,
        .duration_ms = 50,
        .task_count = 1,
        .retry_count = 0,
    });

    // First clear: file exists
    try std.testing.expect(try store.clear(io));
    // Second clear: file already gone
    try std.testing.expect(!(try store.clear(io)));
}
