const std = @import("std");
const fs_util = @import("../util/fs_util.zig");
const semver = @import("../util/semver.zig");
const constraint = @import("constraint.zig");
const stdx = @import("../stdx.zig");
const assert = stdx.assert;

const Version = semver.Version;
const VersionConstraint = constraint.VersionConstraint;

/// Metadata about the lock file itself.
pub const LockFileMetadata = struct {
    generated: []const u8, // ISO 8601 timestamp, e.g., "2026-05-04T15:50:00Z"
    zr_version: []const u8, // zr version that generated the lock, e.g., "1.82.0"

    pub fn deinit(self: *LockFileMetadata, allocator: std.mem.Allocator) void {
        allocator.free(self.generated);
        allocator.free(self.zr_version);
    }
};

/// A single resolved dependency entry.
pub const LockFileDependency = struct {
    tool: []const u8, // e.g., "node", "python", "zig"
    constraint: []const u8, // Original constraint string, e.g., ">=18.0.0"
    resolved: []const u8, // Resolved version, e.g., "18.17.0"
    detected_at: []const u8, // ISO 8601 timestamp when detected

    pub fn deinit(self: *LockFileDependency, allocator: std.mem.Allocator) void {
        allocator.free(self.tool);
        allocator.free(self.constraint);
        allocator.free(self.resolved);
        allocator.free(self.detected_at);
    }
};

/// Complete lock file structure.
pub const LockFile = struct {
    metadata: LockFileMetadata,
    dependencies: []LockFileDependency,

    pub fn deinit(self: *LockFile, allocator: std.mem.Allocator) void {
        self.metadata.deinit(allocator);
        for (self.dependencies) |*dep| {
            dep.deinit(allocator);
        }
        allocator.free(self.dependencies);
    }
};

// ───────────────────────────────────────────────────────────────────────────
// Public API Functions (Stubs for tests)
// ───────────────────────────────────────────────────────────────────────────

/// Generate a lock file from task constraints.
/// Writes a .zr-lock.toml file with resolved versions.
pub fn generateLockFile(
    io: std.Io,
    allocator: std.mem.Allocator,
    output_path: []const u8,
    dependencies: []const LockFileDependency,
    zr_version: []const u8,
) !void {
    // Build TOML content
    var content: std.Io.Writer.Allocating = .init(allocator);
    defer content.deinit();

    const writer = &content.writer;

    // Write metadata section
    try writer.print("[metadata]\n", .{});
    const timestamp = try getCurrentTimestamp(io, allocator);
    defer allocator.free(timestamp);
    try writer.print("generated = \"{s}\"\n", .{timestamp});
    try writer.print("zr_version = \"{s}\"\n", .{zr_version});
    try writer.print("\n", .{});

    // Write dependencies section
    for (dependencies) |dep| {
        try writer.print("[[dependencies]]\n", .{});
        try writer.print("tool = \"{s}\"\n", .{dep.tool});
        try writer.print("constraint = \"{s}\"\n", .{dep.constraint});
        try writer.print("resolved = \"{s}\"\n", .{dep.resolved});
        try writer.print("detected_at = \"{s}\"\n", .{dep.detected_at});
        try writer.print("\n", .{});
    }

    // Write to file
    var file = try std.Io.Dir.cwd().createFile(io, output_path, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, content.written());
}

/// Parse an existing lock file from disk.
pub fn parseLockFile(io: std.Io, allocator: std.mem.Allocator, path: []const u8) !LockFile {
    const file_data = try fs_util.readFileAlloc(
        io,
        std.Io.Dir.cwd(),
        allocator,
        path,
        10 * 1024 * 1024,
    );
    defer allocator.free(file_data);

    // Simple TOML parsing for lock file structure
    var metadata: LockFileMetadata = undefined;
    var dependencies: std.ArrayList(LockFileDependency) = .empty;
    errdefer {
        for (dependencies.items) |*dep| {
            dep.deinit(allocator);
        }
        dependencies.deinit(allocator);
    }

    var lines = std.mem.splitScalar(u8, file_data, '\n');
    var in_metadata = false;
    var in_dependency = false;
    var current_dep: LockFileDependency = undefined;
    var dep_fields: u8 = 0;

    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;

        if (std.mem.eql(u8, trimmed, "[metadata]")) {
            in_metadata = true;
            in_dependency = false;
        } else if (std.mem.eql(u8, trimmed, "[[dependencies]]")) {
            if (in_dependency and dep_fields == 4) {
                try dependencies.append(allocator, current_dep);
            }
            in_metadata = false;
            in_dependency = true;
            dep_fields = 0;
            current_dep = undefined;
        } else if (in_metadata) {
            if (std.mem.startsWith(u8, trimmed, "generated = \"")) {
                const value = extractQuotedValue(trimmed["generated = ".len..]);
                metadata.generated = try allocator.dupe(u8, value);
            } else if (std.mem.startsWith(u8, trimmed, "zr_version = \"")) {
                const value = extractQuotedValue(trimmed["zr_version = ".len..]);
                metadata.zr_version = try allocator.dupe(u8, value);
            }
        } else if (in_dependency) {
            if (std.mem.startsWith(u8, trimmed, "tool = \"")) {
                const value = extractQuotedValue(trimmed["tool = ".len..]);
                current_dep.tool = try allocator.dupe(u8, value);
                dep_fields += 1;
            } else if (std.mem.startsWith(u8, trimmed, "constraint = \"")) {
                const value = extractQuotedValue(trimmed["constraint = ".len..]);
                current_dep.constraint = try allocator.dupe(u8, value);
                dep_fields += 1;
            } else if (std.mem.startsWith(u8, trimmed, "resolved = \"")) {
                const value = extractQuotedValue(trimmed["resolved = ".len..]);
                current_dep.resolved = try allocator.dupe(u8, value);
                dep_fields += 1;
            } else if (std.mem.startsWith(u8, trimmed, "detected_at = \"")) {
                const value = extractQuotedValue(trimmed["detected_at = ".len..]);
                current_dep.detected_at = try allocator.dupe(u8, value);
                dep_fields += 1;
            }
        }
    }

    // Add final dependency if complete
    if (in_dependency and dep_fields == 4) {
        try dependencies.append(allocator, current_dep);
    }

    return LockFile{
        .metadata = metadata,
        .dependencies = try dependencies.toOwnedSlice(allocator),
    };
}

/// Verify if a lock file is valid for the current constraints.
/// Returns true if all constraints are satisfied by resolved versions.
pub fn verifyLockFile(
    allocator: std.mem.Allocator,
    lock: LockFile,
    constraints: []const ConstraintEntry,
) !bool {
    for (constraints) |constraint_entry| {
        const resolved_version_str = getResolvedVersion(lock, constraint_entry.tool) orelse return false;

        // Parse resolved version
        const resolved_version = Version.parse(resolved_version_str) catch return false;

        // Parse and check constraint
        var constraint_parsed = try constraint.parseConstraint(allocator, constraint_entry.constraint);
        defer constraint_parsed.deinit(allocator);

        const satisfies = constraint.satisfies(resolved_version, constraint_parsed);
        if (!satisfies) return false;
    }

    return true;
}

/// Check if a lock file needs updating based on new constraints.
pub fn needsUpdate(
    lock: LockFile,
    constraints: []const ConstraintEntry,
) bool {
    for (constraints) |constraint_entry| {
        const resolved = getResolvedVersion(lock, constraint_entry.tool);
        if (resolved == null) return true; // Tool missing from lock
    }

    // Check if lock has tools not in constraints (orphaned entries)
    for (lock.dependencies) |dep| {
        var found = false;
        for (constraints) |constraint_entry| {
            if (std.mem.eql(u8, dep.tool, constraint_entry.tool)) {
                found = true;
                break;
            }
        }
        if (!found) return true; // Orphaned tool in lock file
    }

    return false;
}

/// A constraint entry in verification.
pub const ConstraintEntry = struct {
    tool: []const u8,
    constraint: []const u8,
};

// ───────────────────────────────────────────────────────────────────────────
// Helper Functions
// ───────────────────────────────────────────────────────────────────────────

/// Extract value from quoted TOML string (e.g., "\"foo\"" -> "foo")
fn extractQuotedValue(s: []const u8) []const u8 {
    if (std.mem.startsWith(u8, s, "\"")) {
        if (std.mem.indexOfScalar(u8, s[1..], '"')) |end_idx| {
            return s[1 .. end_idx + 1];
        }
    }
    return s;
}

/// Bound on how many years the day-to-year loop below will walk before giving up. Any real
/// system clock stays far under this; it exists so a corrupted timestamp fails loudly instead
/// of spinning.
const years_since_epoch_max: u32 = 100_000;

/// Given a day count since 1970-01-01, returns the calendar year it falls in and the number
/// of days remaining within that year (0-indexed day-of-year).
fn yearFromDaysSinceEpoch(days_since_epoch: u64) struct { year: u64, days_left: u64 } {
    var year: u64 = 1970;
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

/// Get current timestamp in ISO 8601 format
fn getCurrentTimestamp(io: std.Io, allocator: std.mem.Allocator) ![]const u8 {
    const ts = std.Io.Timestamp.now(io, .real).toSeconds();
    const epoch_seconds = @as(u64, @intCast(ts));

    // Calculate date components from Unix timestamp
    const days_since_epoch = epoch_seconds / 86400;
    const seconds_today = epoch_seconds % 86400;

    // Calculate year, month, day (simplified algorithm)
    // Days since 1970-01-01
    const year_result = yearFromDaysSinceEpoch(days_since_epoch);
    const year = year_result.year;
    var days_left = year_result.days_left;

    const days_in_months: [12]u64 = if (isLeapYear(year))
        .{ 31, 29, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 }
    else
        .{ 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };

    var month: u64 = 1;
    for (days_in_months) |days_in_month| {
        if (days_left < days_in_month) break;
        days_left -= days_in_month;
        month += 1;
    }
    const day = days_left + 1;

    // Calculate time components
    const hour = seconds_today / 3600;
    const minute = (seconds_today % 3600) / 60;
    const second = seconds_today % 60;

    // Format as ISO 8601: YYYY-MM-DDTHH:MM:SSZ
    return try std.fmt.allocPrint(allocator, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        year, month, day, hour, minute, second,
    });
}

fn isLeapYear(year: u64) bool {
    return (year % 4 == 0 and year % 100 != 0) or (year % 400 == 0);
}

/// Get a resolved version from lock file for a tool.
pub fn getResolvedVersion(
    lock: LockFile,
    tool: []const u8,
) ?[]const u8 {
    for (lock.dependencies) |dep| {
        if (std.mem.eql(u8, dep.tool, tool)) {
            return dep.resolved;
        }
    }
    return null;
}

// ───────────────────────────────────────────────────────────────────────────
// Test Suite
// ───────────────────────────────────────────────────────────────────────────

test "LockFileDependency initialization and cleanup" {
    const dep = LockFileDependency{
        .tool = try std.testing.allocator.dupe(u8, "node"),
        .constraint = try std.testing.allocator.dupe(u8, ">=18.0.0"),
        .resolved = try std.testing.allocator.dupe(u8, "18.17.0"),
        .detected_at = try std.testing.allocator.dupe(u8, "2026-05-04T15:50:00Z"),
    };
    var mut_dep = dep;
    defer mut_dep.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("node", dep.tool);
    try std.testing.expectEqualStrings(">=18.0.0", dep.constraint);
    try std.testing.expectEqualStrings("18.17.0", dep.resolved);
    try std.testing.expectEqualStrings("2026-05-04T15:50:00Z", dep.detected_at);
}

test "LockFileMetadata initialization and cleanup" {
    const metadata = LockFileMetadata{
        .generated = try std.testing.allocator.dupe(u8, "2026-05-04T15:50:00Z"),
        .zr_version = try std.testing.allocator.dupe(u8, "1.82.0"),
    };
    var mut_metadata = metadata;
    defer mut_metadata.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("2026-05-04T15:50:00Z", metadata.generated);
    try std.testing.expectEqualStrings("1.82.0", metadata.zr_version);
}

test "LockFile initialization with single dependency" {
    const deps = try std.testing.allocator.alloc(LockFileDependency, 1);
    deps[0] = .{
        .tool = try std.testing.allocator.dupe(u8, "node"),
        .constraint = try std.testing.allocator.dupe(u8, ">=18.0.0"),
        .resolved = try std.testing.allocator.dupe(u8, "18.17.0"),
        .detected_at = try std.testing.allocator.dupe(u8, "2026-05-04T15:50:00Z"),
    };

    var lock = LockFile{
        .metadata = .{
            .generated = try std.testing.allocator.dupe(u8, "2026-05-04T15:50:00Z"),
            .zr_version = try std.testing.allocator.dupe(u8, "1.82.0"),
        },
        .dependencies = deps,
    };
    defer lock.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), lock.dependencies.len);
    try std.testing.expectEqualStrings("node", lock.dependencies[0].tool);
}

test "LockFile with multiple dependencies" {
    var deps = try std.testing.allocator.alloc(LockFileDependency, 3);

    deps[0] = .{
        .tool = try std.testing.allocator.dupe(u8, "node"),
        .constraint = try std.testing.allocator.dupe(u8, ">=18.0.0"),
        .resolved = try std.testing.allocator.dupe(u8, "18.17.0"),
        .detected_at = try std.testing.allocator.dupe(u8, "2026-05-04T15:50:00Z"),
    };

    deps[1] = .{
        .tool = try std.testing.allocator.dupe(u8, "python"),
        .constraint = try std.testing.allocator.dupe(u8, "~3.11"),
        .resolved = try std.testing.allocator.dupe(u8, "3.11.4"),
        .detected_at = try std.testing.allocator.dupe(u8, "2026-05-04T15:50:00Z"),
    };

    deps[2] = .{
        .tool = try std.testing.allocator.dupe(u8, "zig"),
        .constraint = try std.testing.allocator.dupe(u8, "0.15.2"),
        .resolved = try std.testing.allocator.dupe(u8, "0.15.2"),
        .detected_at = try std.testing.allocator.dupe(u8, "2026-05-04T15:50:00Z"),
    };

    var lock = LockFile{
        .metadata = .{
            .generated = try std.testing.allocator.dupe(u8, "2026-05-04T15:50:00Z"),
            .zr_version = try std.testing.allocator.dupe(u8, "1.82.0"),
        },
        .dependencies = deps,
    };
    defer lock.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 3), lock.dependencies.len);
    try std.testing.expectEqualStrings("node", lock.dependencies[0].tool);
    try std.testing.expectEqualStrings("python", lock.dependencies[1].tool);
    try std.testing.expectEqualStrings("zig", lock.dependencies[2].tool);
}

test "getResolvedVersion returns correct version for tool" {
    var deps = try std.testing.allocator.alloc(LockFileDependency, 2);

    deps[0] = .{
        .tool = try std.testing.allocator.dupe(u8, "node"),
        .constraint = try std.testing.allocator.dupe(u8, ">=18.0.0"),
        .resolved = try std.testing.allocator.dupe(u8, "18.17.0"),
        .detected_at = try std.testing.allocator.dupe(u8, "2026-05-04T15:50:00Z"),
    };

    deps[1] = .{
        .tool = try std.testing.allocator.dupe(u8, "python"),
        .constraint = try std.testing.allocator.dupe(u8, "~3.11"),
        .resolved = try std.testing.allocator.dupe(u8, "3.11.4"),
        .detected_at = try std.testing.allocator.dupe(u8, "2026-05-04T15:50:00Z"),
    };

    var lock = LockFile{
        .metadata = .{
            .generated = try std.testing.allocator.dupe(u8, "2026-05-04T15:50:00Z"),
            .zr_version = try std.testing.allocator.dupe(u8, "1.82.0"),
        },
        .dependencies = deps,
    };
    defer lock.deinit(std.testing.allocator);

    const node_version = getResolvedVersion(lock, "node");
    const python_version = getResolvedVersion(lock, "python");
    const go_version = getResolvedVersion(lock, "go");

    try std.testing.expectEqualStrings("18.17.0", node_version.?);
    try std.testing.expectEqualStrings("3.11.4", python_version.?);
    try std.testing.expect(go_version == null);
}

test "getResolvedVersion returns null for missing tool" {
    var deps = try std.testing.allocator.alloc(LockFileDependency, 1);

    deps[0] = .{
        .tool = try std.testing.allocator.dupe(u8, "node"),
        .constraint = try std.testing.allocator.dupe(u8, ">=18.0.0"),
        .resolved = try std.testing.allocator.dupe(u8, "18.17.0"),
        .detected_at = try std.testing.allocator.dupe(u8, "2026-05-04T15:50:00Z"),
    };

    var lock = LockFile{
        .metadata = .{
            .generated = try std.testing.allocator.dupe(u8, "2026-05-04T15:50:00Z"),
            .zr_version = try std.testing.allocator.dupe(u8, "1.82.0"),
        },
        .dependencies = deps,
    };
    defer lock.deinit(std.testing.allocator);

    const result = getResolvedVersion(lock, "nonexistent");
    try std.testing.expect(result == null);
}

test "Lock file with empty dependencies list" {
    const deps = try std.testing.allocator.alloc(LockFileDependency, 0);

    var lock = LockFile{
        .metadata = .{
            .generated = try std.testing.allocator.dupe(u8, "2026-05-04T15:50:00Z"),
            .zr_version = try std.testing.allocator.dupe(u8, "1.82.0"),
        },
        .dependencies = deps,
    };
    defer lock.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 0), lock.dependencies.len);
    try std.testing.expect(getResolvedVersion(lock, "node") == null);
}

test "Lock file constraint strings preserve exact format" {
    var deps = try std.testing.allocator.alloc(LockFileDependency, 4);

    deps[0] = .{
        .tool = try std.testing.allocator.dupe(u8, "node"),
        .constraint = try std.testing.allocator.dupe(u8, ">=18.0.0"),
        .resolved = try std.testing.allocator.dupe(u8, "18.17.0"),
        .detected_at = try std.testing.allocator.dupe(u8, "2026-05-04T15:50:00Z"),
    };

    deps[1] = .{
        .tool = try std.testing.allocator.dupe(u8, "python"),
        .constraint = try std.testing.allocator.dupe(u8, "~3.11"),
        .resolved = try std.testing.allocator.dupe(u8, "3.11.4"),
        .detected_at = try std.testing.allocator.dupe(u8, "2026-05-04T15:50:00Z"),
    };

    deps[2] = .{
        .tool = try std.testing.allocator.dupe(u8, "zig"),
        .constraint = try std.testing.allocator.dupe(u8, "^0.15.0"),
        .resolved = try std.testing.allocator.dupe(u8, "0.15.2"),
        .detected_at = try std.testing.allocator.dupe(u8, "2026-05-04T15:50:00Z"),
    };

    deps[3] = .{
        .tool = try std.testing.allocator.dupe(u8, "go"),
        .constraint = try std.testing.allocator.dupe(u8, "1.x"),
        .resolved = try std.testing.allocator.dupe(u8, "1.21.5"),
        .detected_at = try std.testing.allocator.dupe(u8, "2026-05-04T15:50:00Z"),
    };

    var lock = LockFile{
        .metadata = .{
            .generated = try std.testing.allocator.dupe(u8, "2026-05-04T15:50:00Z"),
            .zr_version = try std.testing.allocator.dupe(u8, "1.82.0"),
        },
        .dependencies = deps,
    };
    defer lock.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings(">=18.0.0", lock.dependencies[0].constraint);
    try std.testing.expectEqualStrings("~3.11", lock.dependencies[1].constraint);
    try std.testing.expectEqualStrings("^0.15.0", lock.dependencies[2].constraint);
    try std.testing.expectEqualStrings("1.x", lock.dependencies[3].constraint);
}

test "Lock file resolved versions are preserved exactly" {
    var deps = try std.testing.allocator.alloc(LockFileDependency, 3);

    deps[0] = .{
        .tool = try std.testing.allocator.dupe(u8, "node"),
        .constraint = try std.testing.allocator.dupe(u8, ">=18.0.0"),
        .resolved = try std.testing.allocator.dupe(u8, "18.17.0"),
        .detected_at = try std.testing.allocator.dupe(u8, "2026-05-04T15:50:00Z"),
    };

    deps[1] = .{
        .tool = try std.testing.allocator.dupe(u8, "python"),
        .constraint = try std.testing.allocator.dupe(u8, "~3.11"),
        .resolved = try std.testing.allocator.dupe(u8, "3.11.4"),
        .detected_at = try std.testing.allocator.dupe(u8, "2026-05-04T15:50:00Z"),
    };

    deps[2] = .{
        .tool = try std.testing.allocator.dupe(u8, "zig"),
        .constraint = try std.testing.allocator.dupe(u8, "0.15.2"),
        .resolved = try std.testing.allocator.dupe(u8, "0.15.2"),
        .detected_at = try std.testing.allocator.dupe(u8, "2026-05-04T15:50:00Z"),
    };

    var lock = LockFile{
        .metadata = .{
            .generated = try std.testing.allocator.dupe(u8, "2026-05-04T15:50:00Z"),
            .zr_version = try std.testing.allocator.dupe(u8, "1.82.0"),
        },
        .dependencies = deps,
    };
    defer lock.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("18.17.0", lock.dependencies[0].resolved);
    try std.testing.expectEqualStrings("3.11.4", lock.dependencies[1].resolved);
    try std.testing.expectEqualStrings("0.15.2", lock.dependencies[2].resolved);
}

test "Lock file metadata timestamp is ISO 8601 format" {
    const metadata = LockFileMetadata{
        .generated = try std.testing.allocator.dupe(u8, "2026-05-04T15:50:00Z"),
        .zr_version = try std.testing.allocator.dupe(u8, "1.82.0"),
    };
    var mut_metadata = metadata;
    defer mut_metadata.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("2026-05-04T15:50:00Z", metadata.generated);
    try std.testing.expect(std.mem.indexOf(u8, metadata.generated, "T") != null);
    try std.testing.expect(std.mem.indexOf(u8, metadata.generated, "Z") != null);
}

test "Lock file zr_version tracks semantic version" {
    const versions = [_][]const u8{ "1.0.0", "1.82.0", "2.0.0" };

    for (versions) |v| {
        const metadata = LockFileMetadata{
            .generated = try std.testing.allocator.dupe(u8, "2026-05-04T15:50:00Z"),
            .zr_version = try std.testing.allocator.dupe(u8, v),
        };
        var mut_metadata = metadata;
        defer mut_metadata.deinit(std.testing.allocator);

        try std.testing.expectEqualStrings(v, metadata.zr_version);
    }
}

test "Lock file tracks detected_at timestamp for each dependency" {
    var dep1 = LockFileDependency{
        .tool = try std.testing.allocator.dupe(u8, "node"),
        .constraint = try std.testing.allocator.dupe(u8, ">=18.0.0"),
        .resolved = try std.testing.allocator.dupe(u8, "18.17.0"),
        .detected_at = try std.testing.allocator.dupe(u8, "2026-05-04T15:50:00Z"),
    };
    defer dep1.deinit(std.testing.allocator);

    var dep2 = LockFileDependency{
        .tool = try std.testing.allocator.dupe(u8, "python"),
        .constraint = try std.testing.allocator.dupe(u8, "~3.11"),
        .resolved = try std.testing.allocator.dupe(u8, "3.11.4"),
        .detected_at = try std.testing.allocator.dupe(u8, "2026-05-04T16:00:00Z"),
    };
    defer dep2.deinit(std.testing.allocator);

    // Each dependency can have different detection timestamps
    try std.testing.expect(!std.mem.eql(u8, dep1.detected_at, dep2.detected_at));
}

test "Lock file dependency lookup is case-sensitive for tool names" {
    var deps = try std.testing.allocator.alloc(LockFileDependency, 1);

    deps[0] = .{
        .tool = try std.testing.allocator.dupe(u8, "Node"),
        .constraint = try std.testing.allocator.dupe(u8, ">=18.0.0"),
        .resolved = try std.testing.allocator.dupe(u8, "18.17.0"),
        .detected_at = try std.testing.allocator.dupe(u8, "2026-05-04T15:50:00Z"),
    };

    var lock = LockFile{
        .metadata = .{
            .generated = try std.testing.allocator.dupe(u8, "2026-05-04T15:50:00Z"),
            .zr_version = try std.testing.allocator.dupe(u8, "1.82.0"),
        },
        .dependencies = deps,
    };
    defer lock.deinit(std.testing.allocator);

    // Case-sensitive lookup: "Node" is found, "node" is not
    try std.testing.expect(getResolvedVersion(lock, "Node") != null);
    try std.testing.expect(getResolvedVersion(lock, "node") == null);
}

test "Lock file supports various constraint formats" {
    var deps = try std.testing.allocator.alloc(LockFileDependency, 6);

    const constraints = [_][]const u8{ "1.0.0", ">=1.0.0", "~1.2.3", "^1.2.3", "1.x", "^1.0.0 || ^2.0.0" };
    const tools = [_][]const u8{ "tool1", "tool2", "tool3", "tool4", "tool5", "tool6" };

    for (constraints, tools, 0..) |c, t, i| {
        deps[i] = .{
            .tool = try std.testing.allocator.dupe(u8, t),
            .constraint = try std.testing.allocator.dupe(u8, c),
            .resolved = try std.testing.allocator.dupe(u8, "1.0.0"),
            .detected_at = try std.testing.allocator.dupe(u8, "2026-05-04T15:50:00Z"),
        };
    }

    var lock = LockFile{
        .metadata = .{
            .generated = try std.testing.allocator.dupe(u8, "2026-05-04T15:50:00Z"),
            .zr_version = try std.testing.allocator.dupe(u8, "1.82.0"),
        },
        .dependencies = deps,
    };
    defer lock.deinit(std.testing.allocator);

    // Verify different constraint formats are preserved
    for (lock.dependencies, 0..) |dep, idx| {
        if (idx < constraints.len) {
            try std.testing.expectEqualStrings(constraints[idx], dep.constraint);
        }
    }
}

test "Lock file deinit cleans up all allocated memory" {
    var deps = try std.testing.allocator.alloc(LockFileDependency, 2);

    deps[0] = .{
        .tool = try std.testing.allocator.dupe(u8, "node"),
        .constraint = try std.testing.allocator.dupe(u8, ">=18.0.0"),
        .resolved = try std.testing.allocator.dupe(u8, "18.17.0"),
        .detected_at = try std.testing.allocator.dupe(u8, "2026-05-04T15:50:00Z"),
    };

    deps[1] = .{
        .tool = try std.testing.allocator.dupe(u8, "python"),
        .constraint = try std.testing.allocator.dupe(u8, "~3.11"),
        .resolved = try std.testing.allocator.dupe(u8, "3.11.4"),
        .detected_at = try std.testing.allocator.dupe(u8, "2026-05-04T15:50:00Z"),
    };

    var lock = LockFile{
        .metadata = .{
            .generated = try std.testing.allocator.dupe(u8, "2026-05-04T15:50:00Z"),
            .zr_version = try std.testing.allocator.dupe(u8, "1.82.0"),
        },
        .dependencies = deps,
    };

    // This should clean up all strings and arrays
    lock.deinit(std.testing.allocator);

    // No way to verify deallocation directly, but at least test it doesn't crash
}

test "generateLockFile creates valid TOML file" {
    const io = std.testing.io;
    const deps = [_]LockFileDependency{
        .{
            .tool = "node",
            .constraint = ">=18.0.0",
            .resolved = "18.17.0",
            .detected_at = "2026-05-04T15:50:00Z",
        },
    };

    const test_path = "/tmp/zr-test-lock.toml";
    defer std.Io.Dir.cwd().deleteFile(io, test_path) catch {};

    try generateLockFile(io, std.testing.allocator, test_path, &deps, "1.82.0");

    // Verify file exists and has content
    const file_data = try fs_util.readFileAlloc(
        io,
        std.Io.Dir.cwd(),
        std.testing.allocator,
        test_path,
        1024 * 1024,
    );
    defer std.testing.allocator.free(file_data);

    try std.testing.expect(std.mem.indexOf(u8, file_data, "[metadata]") != null);
    try std.testing.expect(std.mem.indexOf(u8, file_data, "[[dependencies]]") != null);
    try std.testing.expect(std.mem.indexOf(u8, file_data, "tool = \"node\"") != null);
}

test "parseLockFile parses generated lock file" {
    const io = std.testing.io;
    const deps = [_]LockFileDependency{
        .{
            .tool = "node",
            .constraint = ">=18.0.0",
            .resolved = "18.17.0",
            .detected_at = "2026-05-04T15:50:00Z",
        },
    };

    const test_path = "/tmp/zr-test-parse-lock.toml";
    defer std.Io.Dir.cwd().deleteFile(io, test_path) catch {};

    try generateLockFile(io, std.testing.allocator, test_path, &deps, "1.82.0");

    var parsed = try parseLockFile(io, std.testing.allocator, test_path);
    defer parsed.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), parsed.dependencies.len);
    try std.testing.expectEqualStrings("node", parsed.dependencies[0].tool);
    try std.testing.expectEqualStrings("18.17.0", parsed.dependencies[0].resolved);
}

test "verifyLockFile validates constraints are satisfied" {
    var lock = LockFile{
        .metadata = .{
            .generated = try std.testing.allocator.dupe(u8, "2026-05-04T15:50:00Z"),
            .zr_version = try std.testing.allocator.dupe(u8, "1.82.0"),
        },
        .dependencies = try std.testing.allocator.alloc(LockFileDependency, 0),
    };
    defer lock.deinit(std.testing.allocator);

    const constraints = [_]ConstraintEntry{};
    const result = try verifyLockFile(std.testing.allocator, lock, &constraints);
    try std.testing.expect(result);
}

test "needsUpdate returns false for valid lock" {
    var lock = LockFile{
        .metadata = .{
            .generated = try std.testing.allocator.dupe(u8, "2026-05-04T15:50:00Z"),
            .zr_version = try std.testing.allocator.dupe(u8, "1.82.0"),
        },
        .dependencies = try std.testing.allocator.alloc(LockFileDependency, 0),
    };
    defer lock.deinit(std.testing.allocator);

    const result = needsUpdate(lock, &[_]ConstraintEntry{});
    try std.testing.expect(!result);
}

test "Lock file with large number of dependencies" {
    const dep_count = 50;
    const deps = try std.testing.allocator.alloc(LockFileDependency, dep_count);

    for (deps, 0..) |*dep, i| {
        const tool_buf = try std.testing.allocator.alloc(u8, 20);
        const tool_str = try std.fmt.bufPrint(tool_buf, "tool{d}", .{i});

        dep.tool = try std.testing.allocator.dupe(u8, tool_str);
        dep.constraint = try std.testing.allocator.dupe(u8, ">=1.0.0");
        dep.resolved = try std.testing.allocator.dupe(u8, "1.5.0");
        dep.detected_at = try std.testing.allocator.dupe(u8, "2026-05-04T15:50:00Z");

        std.testing.allocator.free(tool_buf);
    }

    var lock = LockFile{
        .metadata = .{
            .generated = try std.testing.allocator.dupe(u8, "2026-05-04T15:50:00Z"),
            .zr_version = try std.testing.allocator.dupe(u8, "1.82.0"),
        },
        .dependencies = deps,
    };
    defer lock.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, dep_count), lock.dependencies.len);
}

test "Lock file constraint and resolved have different values" {
    var deps = try std.testing.allocator.alloc(LockFileDependency, 1);

    deps[0] = .{
        .tool = try std.testing.allocator.dupe(u8, "node"),
        .constraint = try std.testing.allocator.dupe(u8, ">=18.0.0"),
        .resolved = try std.testing.allocator.dupe(u8, "18.17.0"),
        .detected_at = try std.testing.allocator.dupe(u8, "2026-05-04T15:50:00Z"),
    };

    var lock = LockFile{
        .metadata = .{
            .generated = try std.testing.allocator.dupe(u8, "2026-05-04T15:50:00Z"),
            .zr_version = try std.testing.allocator.dupe(u8, "1.82.0"),
        },
        .dependencies = deps,
    };
    defer lock.deinit(std.testing.allocator);

    const dep = lock.dependencies[0];
    try std.testing.expect(!std.mem.eql(u8, dep.constraint, dep.resolved));
    try std.testing.expectEqualStrings(">=18.0.0", dep.constraint);
    try std.testing.expectEqualStrings("18.17.0", dep.resolved);
}

test "getCurrentTimestamp returns valid ISO 8601 format" {
    const io = std.testing.io;
    const timestamp = try getCurrentTimestamp(io, std.testing.allocator);
    defer std.testing.allocator.free(timestamp);

    // ISO 8601 format: YYYY-MM-DDTHH:MM:SSZ
    // Should be exactly 20 characters
    try std.testing.expectEqual(@as(usize, 20), timestamp.len);

    // Check structure: YYYY-MM-DDTHH:MM:SSZ
    try std.testing.expect(timestamp[4] == '-'); // Year separator
    try std.testing.expect(timestamp[7] == '-'); // Month separator
    try std.testing.expect(timestamp[10] == 'T'); // Date/time separator
    try std.testing.expect(timestamp[13] == ':'); // Hour separator
    try std.testing.expect(timestamp[16] == ':'); // Minute separator
    try std.testing.expect(timestamp[19] == 'Z'); // UTC indicator

    // Verify all expected positions are digits
    const digit_positions = [_]usize{ 0, 1, 2, 3, 5, 6, 8, 9, 11, 12, 14, 15, 17, 18 };
    for (digit_positions) |pos| {
        try std.testing.expect(std.ascii.isDigit(timestamp[pos]));
    }

    // Parse year and verify it's reasonable (>= 2024)
    const year = try std.fmt.parseInt(u16, timestamp[0..4], 10);
    try std.testing.expect(year >= 2024);
}

test "isLeapYear identifies leap years correctly" {
    // Standard leap years
    try std.testing.expect(isLeapYear(2024));
    try std.testing.expect(isLeapYear(2020));
    try std.testing.expect(isLeapYear(2000));

    // Non-leap years
    try std.testing.expect(!isLeapYear(2023));
    try std.testing.expect(!isLeapYear(2021));
    try std.testing.expect(!isLeapYear(1900)); // Divisible by 100 but not 400
    try std.testing.expect(!isLeapYear(2100));

    // Century leap years (divisible by 400)
    try std.testing.expect(isLeapYear(2000));
    try std.testing.expect(isLeapYear(2400));
}

test "yearFromDaysSinceEpoch: day 0 is 1970-01-01" {
    const result = yearFromDaysSinceEpoch(0);
    try std.testing.expectEqual(@as(u64, 1970), result.year);
    try std.testing.expectEqual(@as(u64, 0), result.days_left);
}

test "yearFromDaysSinceEpoch: day 365 rolls over into 1971" {
    const result = yearFromDaysSinceEpoch(365);
    try std.testing.expectEqual(@as(u64, 1971), result.year);
    try std.testing.expectEqual(@as(u64, 0), result.days_left);
}

test "yearFromDaysSinceEpoch: a huge day count still terminates within the bound" {
    const result = yearFromDaysSinceEpoch(365 * 50_000);
    try std.testing.expect(result.year > 1970);
    try std.testing.expect(result.days_left < 366);
}
