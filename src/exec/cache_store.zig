const std = @import("std");
const fs_util = @import("../util/fs_util.zig");
const cache_key_mod = @import("cache_key.zig");
const stdx = @import("../stdx.zig");
const assert = stdx.assert;

/// Cache storage for task execution results (Phase 2 - Cache Key Generation).
/// Stores task outputs (stdout, stderr) and metadata in .zr/cache/<cache_key>/
/// with ISO 8601 timestamps and manifest.json for metadata tracking.
pub const CacheStore = struct {
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) CacheStore {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *CacheStore) void {
        _ = self;
    }

    /// Cache manifest metadata stored in manifest.json
    pub const Manifest = struct {
        timestamp: []const u8, // ISO 8601 format
        task_name: []const u8,
        cache_key: []const u8,
        exit_code: u8,
        duration_ms: u64,
    };

    /// Store task execution result in cache.
    /// Creates .zr/cache/<cache_key>/ directory with:
    /// - manifest.json (metadata)
    /// - stdout (stdout output)
    /// - stderr (stderr output)
    pub fn store(
        self: *CacheStore,
        io: std.Io,
        cache_key: []const u8,
        task_name: []const u8,
        exit_code: u8,
        duration_ms: u64,
        stdout: []const u8,
        stderr: []const u8,
    ) !void {
        // Create cache directory structure: .zr/cache/<cache_key>/
        const cache_dir = try std.fmt.allocPrint(
            self.allocator,
            ".zr/cache/{s}",
            .{cache_key},
        );
        defer self.allocator.free(cache_dir);

        // Ensure parent directories exist
        try std.Io.Dir.cwd().createDirPath(io, cache_dir);

        // Generate ISO 8601 timestamp
        const timestamp = try self.generateTimestamp(io);
        defer self.allocator.free(timestamp);

        // Create manifest
        const manifest = Manifest{
            .timestamp = timestamp,
            .task_name = task_name,
            .cache_key = cache_key,
            .exit_code = exit_code,
            .duration_ms = duration_ms,
        };

        // Write manifest.json
        const manifest_path = try std.fmt.allocPrint(
            self.allocator,
            "{s}/manifest.json",
            .{cache_dir},
        );
        defer self.allocator.free(manifest_path);

        try self.writeManifest(io, manifest, manifest_path);

        // Write stdout file
        const stdout_path = try std.fmt.allocPrint(
            self.allocator,
            "{s}/stdout",
            .{cache_dir},
        );
        defer self.allocator.free(stdout_path);

        try std.Io.Dir.cwd().writeFile(io, .{
            .sub_path = stdout_path,
            .data = stdout,
        });

        // Write stderr file
        const stderr_path = try std.fmt.allocPrint(
            self.allocator,
            "{s}/stderr",
            .{cache_dir},
        );
        defer self.allocator.free(stderr_path);

        try std.Io.Dir.cwd().writeFile(io, .{
            .sub_path = stderr_path,
            .data = stderr,
        });
    }

    /// Retrieve cached entry by cache_key.
    /// Returns null if cache entry doesn't exist.
    pub fn retrieve(self: *CacheStore, io: std.Io, cache_key: []const u8) !?CachedEntry {
        const cache_dir = try std.fmt.allocPrint(
            self.allocator,
            ".zr/cache/{s}",
            .{cache_key},
        );
        defer self.allocator.free(cache_dir);

        // Try to open cache directory
        var dir = std.Io.Dir.cwd().openDir(io, cache_dir, .{}) catch {
            return null; // Cache entry doesn't exist
        };
        defer dir.close(io);

        // Try to read manifest.json
        const manifest = self.readManifest(io, dir) catch {
            return null; // Corrupted or missing manifest
        };

        // Try to read stdout
        const stdout = fs_util.readFileAlloc(
            io,
            dir,
            self.allocator,
            "stdout",
            1024 * 1024,
        ) catch |err| {
            self.allocator.free(manifest.task_name);
            self.allocator.free(manifest.cache_key);
            self.allocator.free(manifest.timestamp);
            return err;
        };

        // Try to read stderr
        const stderr = fs_util.readFileAlloc(
            io,
            dir,
            self.allocator,
            "stderr",
            1024 * 1024,
        ) catch |err| {
            self.allocator.free(stdout);
            self.allocator.free(manifest.task_name);
            self.allocator.free(manifest.cache_key);
            self.allocator.free(manifest.timestamp);
            return err;
        };

        return CachedEntry{
            .manifest = manifest,
            .stdout = stdout,
            .stderr = stderr,
        };
    }

    /// Invalidate (clear) cache entry for a specific cache_key.
    pub fn invalidate(self: *CacheStore, io: std.Io, cache_key: []const u8) !void {
        const cache_dir = try std.fmt.allocPrint(
            self.allocator,
            ".zr/cache/{s}",
            .{cache_key},
        );
        defer self.allocator.free(cache_dir);

        std.Io.Dir.cwd().deleteTree(io, cache_dir) catch |err| {
            if (err != error.FileNotFound) {
                return err;
            }
        };
    }

    /// Clear all cache entries (removes entire .zr/cache directory).
    /// Returns number of entries cleared.
    pub fn clearAll(self: *CacheStore, io: std.Io) !usize {
        var count: usize = 0;
        var dir = std.Io.Dir.cwd().openDir(io, ".zr/cache", .{ .iterate = true }) catch |err| {
            if (err == error.FileNotFound) return 0;
            return err;
        };
        defer dir.close(io);
        var it = dir.iterate();
        var names = std.ArrayList([]u8).empty;
        defer names.deinit(self.allocator);
        while (try it.next(io)) |entry| {
            if (entry.kind != .directory) continue;
            const name_copy = try self.allocator.dupe(u8, entry.name);
            try names.append(self.allocator, name_copy);
        }
        for (names.items) |name| {
            defer self.allocator.free(name);
            dir.deleteTree(io, name) catch continue;
            count += 1;
        }
        return count;
    }

    pub const LocalStats = struct {
        cache_dir: []const u8, // owned by allocator
        total_entries: usize,
        total_size_bytes: u64,
        allocator: std.mem.Allocator,

        pub fn deinit(self: *const LocalStats) void {
            self.allocator.free(self.cache_dir);
        }
    };

    /// Collect statistics about the local .zr/cache directory.
    pub fn getLocalStats(self: *const CacheStore, io: std.Io) !LocalStats {
        const cwd_path = try fs_util.realpathAlloc(io, std.Io.Dir.cwd(), self.allocator, ".");
        defer self.allocator.free(cwd_path);
        const cache_dir_path = try std.fs.path.join(self.allocator, &[_][]const u8{ cwd_path, ".zr", "cache" });

        var total_entries: usize = 0;
        var total_size: u64 = 0;

        var cache_dir = std.Io.Dir.cwd().openDir(io, ".zr/cache", .{ .iterate = true }) catch {
            return LocalStats{
                .cache_dir = cache_dir_path,
                .total_entries = 0,
                .total_size_bytes = 0,
                .allocator = self.allocator,
            };
        };
        defer cache_dir.close(io);

        var it = cache_dir.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind != .directory) continue;
            total_entries += 1;
            // Walk the entry subdirectory to sum file sizes
            var sub_dir = cache_dir.openDir(io, entry.name, .{ .iterate = true }) catch continue;
            defer sub_dir.close(io);
            var sub_it = sub_dir.iterate();
            while (try sub_it.next(io)) |sub_entry| {
                if (sub_entry.kind != .file) continue;
                const stat = sub_dir.statFile(io, sub_entry.name, .{}) catch continue;
                total_size += stat.size;
            }
        }

        return LocalStats{
            .cache_dir = cache_dir_path,
            .total_entries = total_entries,
            .total_size_bytes = total_size,
            .allocator = self.allocator,
        };
    }

    // ─── Private helper functions ───

    /// Generate ISO 8601 timestamp (caller owns memory).
    fn generateTimestamp(self: *CacheStore, io: std.Io) ![]const u8 {
        const now = std.Io.Timestamp.now(io, .real).toNanoseconds();
        const seconds = @divTrunc(now, 1_000_000_000);
        const nanos = @mod(now, 1_000_000_000);

        // Days since Unix epoch (1970-01-01)
        const seconds_u64 = @as(u64, @intCast(if (seconds < 0) 0 else seconds));
        const days_since_epoch = seconds_u64 / (24 * 60 * 60);

        // Compute year, month, day (simplified Gregorian calendar)
        const year_result = yearFromDaysSinceEpoch(days_since_epoch);
        const year = year_result.year;
        var days_left = year_result.days_left;

        const days_in_months = [_]u32{
            if (isLeapYear(year)) 29 else 28, // February
            31, // January (reordered for loop)
            31, // March
            30, // April
            31, // May
            30, // June
            31, // July
            31, // August
            30, // September
            31, // October
            30, // November
            31, // December
        };

        var month: u32 = 1;
        var day: u32 = 1;

        for (days_in_months) |month_days| {
            if (days_left < month_days) {
                day = @as(u32, @intCast(days_left)) + 1;
                break;
            }
            days_left -= month_days;
            month += 1;
        }

        // Compute hour, minute, second
        const secs_in_day = @mod(seconds, 24 * 60 * 60);
        const secs_in_day_u32 = @as(u32, @intCast(secs_in_day));
        const hour = secs_in_day_u32 / 3600;
        const minute = (secs_in_day_u32 % 3600) / 60;
        const second = secs_in_day_u32 % 60;
        const millis_u64 = @as(u64, @intCast(if (nanos < 0) 0 else nanos));
        const millis = @as(u32, @intCast(millis_u64 / 1_000_000));

        return std.fmt.allocPrint(
            self.allocator,
            "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z",
            .{ year, month, day, hour, minute, second, millis },
        );
    }

    fn isLeapYear(year: u32) bool {
        return (year % 4 == 0 and year % 100 != 0) or (year % 400 == 0);
    }

    /// Bound on how many years the day-to-year loop below will walk before giving up. Any
    /// real system clock stays far under this; it exists so a corrupted timestamp fails
    /// loudly instead of spinning.
    const years_since_epoch_max: u32 = 100_000;

    /// Given a day count since 1970-01-01, returns the calendar year it falls in and the
    /// number of days remaining within that year (0-indexed day-of-year).
    fn yearFromDaysSinceEpoch(days_since_epoch: u64) struct { year: u32, days_left: u64 } {
        var year: u32 = 1970;
        var days_left = days_since_epoch;

        var iterations: u32 = 0;
        while (iterations < years_since_epoch_max) : (iterations += 1) {
            const days_in_year: u64 = if (isLeapYear(year)) 366 else 365;
            if (days_left < days_in_year) break;
            days_left -= days_in_year;
            year += 1;
        }
        stdx.assert_always(iterations < years_since_epoch_max);

        assert(days_left < 366); // Postcondition: remaining days always fit within one year.
        return .{ .year = year, .days_left = days_left };
    }

    /// Write manifest as JSON to manifest.json file.
    fn writeManifest(self: *CacheStore, io: std.Io, manifest: Manifest, path: []const u8) !void {
        var json_buf: std.Io.Writer.Allocating = .init(self.allocator);
        defer json_buf.deinit();

        const writer = &json_buf.writer;
        try writer.print("{{", .{});
        try writer.print("\"timestamp\":\"{s}\",", .{manifest.timestamp});
        try writer.print("\"task_name\":\"{s}\",", .{manifest.task_name});
        try writer.print("\"cache_key\":\"{s}\",", .{manifest.cache_key});
        try writer.print("\"exit_code\":{},", .{manifest.exit_code});
        try writer.print("\"duration_ms\":{}", .{manifest.duration_ms});
        try writer.print("}}", .{});

        try std.Io.Dir.cwd().writeFile(io, .{
            .sub_path = path,
            .data = json_buf.written(),
        });
    }

    /// Read and parse manifest.json from cache directory.
    /// Caller owns returned Manifest fields.
    fn readManifest(self: *CacheStore, io: std.Io, dir: std.Io.Dir) !Manifest {
        const manifest_data = try fs_util.readFileAlloc(
            io,
            dir,
            self.allocator,
            "manifest.json",
            8192,
        );
        defer self.allocator.free(manifest_data);

        // Simple JSON parsing (not using std.json due to complexity)
        var manifest = Manifest{
            .timestamp = "",
            .task_name = "",
            .cache_key = "",
            .exit_code = 0,
            .duration_ms = 0,
        };

        // Extract "timestamp" value
        if (self.extractJsonString(manifest_data, "timestamp")) |value| {
            manifest.timestamp = try self.allocator.dupe(u8, value);
        }

        // Extract "task_name" value
        if (self.extractJsonString(manifest_data, "task_name")) |value| {
            manifest.task_name = try self.allocator.dupe(u8, value);
        }

        // Extract "cache_key" value
        if (self.extractJsonString(manifest_data, "cache_key")) |value| {
            manifest.cache_key = try self.allocator.dupe(u8, value);
        }

        // Extract "exit_code" value
        if (self.extractJsonNumber(manifest_data, "exit_code")) |value| {
            manifest.exit_code = @as(u8, @intCast(value));
        }

        // Extract "duration_ms" value
        if (self.extractJsonNumber(manifest_data, "duration_ms")) |value| {
            manifest.duration_ms = @as(u64, @intCast(value));
        }

        return manifest;
    }

    /// Extract a JSON string value by key (simple parser for our use case).
    fn extractJsonString(_: *CacheStore, json: []const u8, key: []const u8) ?[]const u8 {
        // Build search string on stack (max key length ~100)
        var search_buf: [256]u8 = undefined;
        const search = std.fmt.bufPrint(&search_buf, "\"{s}\":\"", .{key}) catch return null;

        const start_idx = std.mem.indexOf(u8, json, search) orelse return null;
        const value_start = start_idx + search.len;

        // Find closing quote
        var idx = value_start;
        while (idx < json.len) : (idx += 1) {
            if (json[idx] == '"' and (idx == 0 or json[idx - 1] != '\\')) {
                return json[value_start..idx];
            }
        }

        return null;
    }

    /// Extract a JSON number value by key.
    fn extractJsonNumber(_: *CacheStore, json: []const u8, key: []const u8) ?i64 {
        // Build search string on stack
        var search_buf: [256]u8 = undefined;
        const search = std.fmt.bufPrint(&search_buf, "\"{s}\":", .{key}) catch return null;

        const start_idx = std.mem.indexOf(u8, json, search) orelse return null;
        var idx = start_idx + search.len;

        // Skip whitespace
        while (idx < json.len and (json[idx] == ' ' or json[idx] == '\t')) : (idx += 1) {}

        // Find end of number
        const num_start = idx;
        while (idx < json.len and (std.ascii.isDigit(json[idx]) or json[idx] == '-')) : (idx += 1) {}

        if (idx > num_start) {
            return std.fmt.parseInt(i64, json[num_start..idx], 10) catch null;
        }

        return null;
    }
};

pub const CachedEntry = struct {
    manifest: CacheStore.Manifest,
    stdout: []const u8,
    stderr: []const u8,

    pub fn deinit(self: *CachedEntry, allocator: std.mem.Allocator) void {
        allocator.free(self.manifest.timestamp);
        allocator.free(self.manifest.task_name);
        allocator.free(self.manifest.cache_key);
        allocator.free(self.stdout);
        allocator.free(self.stderr);
    }
};

// ─── Tests ───

test "CacheStore.yearFromDaysSinceEpoch: day 0 is 1970-01-01" {
    const result = CacheStore.yearFromDaysSinceEpoch(0);
    try std.testing.expectEqual(@as(u32, 1970), result.year);
    try std.testing.expectEqual(@as(u64, 0), result.days_left);
}

test "CacheStore.yearFromDaysSinceEpoch: day 365 rolls over into 1971" {
    const result = CacheStore.yearFromDaysSinceEpoch(365);
    try std.testing.expectEqual(@as(u32, 1971), result.year);
    try std.testing.expectEqual(@as(u64, 0), result.days_left);
}

test "CacheStore.yearFromDaysSinceEpoch: a huge day count still terminates within the bound" {
    const result = CacheStore.yearFromDaysSinceEpoch(365 * 50_000);
    try std.testing.expect(result.year > 1970);
    try std.testing.expect(result.days_left < 366);
}

test "CacheStore: init creates store with correct allocator" {
    const allocator = std.testing.allocator;
    var store = CacheStore.init(allocator);
    defer store.deinit();

    // Verify store is initialized with correct allocator
    try std.testing.expectEqual(allocator, store.allocator);
}

test "CacheStore: store creates cache directory with manifest and output files" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const orig_cwd = std.Io.Dir.cwd();
    var tmp_dir = try orig_cwd.createDirPathOpen(io, ".zr/cache/test", .{ .open_options = .{} });
    defer tmp_dir.close(io);

    var store = CacheStore.init(allocator);
    defer store.deinit();

    const cache_key = "test_cache_key_12345";
    const expected_stdout = "stdout data";
    const expected_stderr = "stderr data";
    try store.store(io, cache_key, "test_task", 0, 100, expected_stdout, expected_stderr);

    // Verify cache directory was created
    const cache_dir = try std.fmt.allocPrint(allocator, ".zr/cache/{s}", .{cache_key});
    defer allocator.free(cache_dir);

    var dir = try std.Io.Dir.cwd().openDir(io, cache_dir, .{});
    defer dir.close(io);

    // Verify manifest.json exists and contains expected metadata
    const manifest_content = try fs_util.readFileAlloc(io, dir, allocator, "manifest.json", 1024);
    defer allocator.free(manifest_content);
    try std.testing.expect(std.mem.indexOf(u8, manifest_content, "test_task") != null);
    try std.testing.expect(std.mem.indexOf(u8, manifest_content, cache_key) != null);
    try std.testing.expect(std.mem.indexOf(u8, manifest_content, "\"exit_code\":0") != null or
        std.mem.indexOf(u8, manifest_content, "\"exit_code\": 0") != null);

    // Verify stdout file contains expected output
    const stdout_content = try fs_util.readFileAlloc(io, dir, allocator, "stdout", 1024);
    defer allocator.free(stdout_content);
    try std.testing.expectEqualStrings(expected_stdout, stdout_content);

    // Verify stderr file contains expected output
    const stderr_content = try fs_util.readFileAlloc(io, dir, allocator, "stderr", 1024);
    defer allocator.free(stderr_content);
    try std.testing.expectEqualStrings(expected_stderr, stderr_content);

    // Cleanup
    try store.invalidate(io, cache_key);
}
