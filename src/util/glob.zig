const std = @import("std");
const zuda = @import("zuda");

/// Match a pattern against a string using glob syntax.
/// Migrated to zuda v1.15.0 for improved glob matching with character classes.
/// Supports: * (any chars), ? (one char), [abc] (char class), [a-z] (range), [^abc] (negation), \c (escape)
pub fn match(pattern: []const u8, str: []const u8) bool {
    return zuda.algorithms.string.globMatch(pattern, str);
}

/// Find all files matching a glob pattern in a directory.
/// Pattern should be relative to base_dir.
/// Returns an array of paths relative to base_dir.
/// Caller owns the returned array and all path strings.
/// Supports wildcards in both directory and filename components.
pub fn find(
    io: std.Io,
    allocator: std.mem.Allocator,
    base_dir: std.Io.Dir,
    pattern: []const u8,
) ![][]const u8 {
    var results = std.ArrayList([]const u8).empty;
    errdefer {
        for (results.items) |item| allocator.free(item);
        results.deinit(allocator);
    }

    // Split pattern into directory and filename parts
    const sep_idx = std.mem.lastIndexOfScalar(u8, pattern, std.fs.path.sep);

    if (sep_idx) |idx| {
        // Pattern has directory component (e.g., "src/*.zig" or "packages/*/src")
        const dir_pattern = pattern[0..idx];
        const file_pattern = pattern[idx + 1 ..];

        // Check if directory pattern contains wildcards
        const has_wildcards = std.mem.indexOfAny(u8, dir_pattern, "*?") != null;

        if (has_wildcards) {
            // Recursively find matching directories, then search for files
            const matching_dirs = try findDirs(io, allocator, base_dir, dir_pattern);
            defer {
                for (matching_dirs) |d| allocator.free(d);
                allocator.free(matching_dirs);
            }

            for (matching_dirs) |dir_path| {
                var dir = base_dir.openDir(io, dir_path, .{ .iterate = true }) catch continue;
                defer dir.close(io);

                var iter = dir.iterate();
                while (try iter.next(io)) |entry| {
                    if (entry.kind != .file) continue;

                    if (match(file_pattern, entry.name)) {
                        const full_path = try std.fs.path.join(allocator, &[_][]const u8{ dir_path, entry.name });
                        try results.append(allocator, full_path);
                    }
                }
            }
        } else {
            // Literal directory path (no wildcards in dirs)
            var dir = base_dir.openDir(io, dir_pattern, .{ .iterate = true }) catch return results.toOwnedSlice(allocator);
            defer dir.close(io);

            var iter = dir.iterate();
            while (try iter.next(io)) |entry| {
                if (entry.kind != .file) continue;

                if (match(file_pattern, entry.name)) {
                    const full_path = try std.fs.path.join(allocator, &[_][]const u8{ dir_pattern, entry.name });
                    try results.append(allocator, full_path);
                }
            }
        }
    } else {
        // Pattern is just filename (e.g., "*.zig")
        // NOTE: We reopen base_dir with explicit .iterate = true permission
        // to avoid EBADF on Linux when the dir fd is in an unexpected state.
        // This fixes a race condition in CI where tmpDir's fd isn't iterable.
        var iter_dir = try base_dir.openDir(io, ".", .{ .iterate = true });
        defer iter_dir.close(io);

        var iter = iter_dir.iterate();
        while (try iter.next(io)) |entry| {
            if (entry.kind != .file) continue;

            if (match(pattern, entry.name)) {
                const path = try allocator.dupe(u8, entry.name);
                try results.append(allocator, path);
            }
        }
    }

    return results.toOwnedSlice(allocator);
}

/// Find all directories matching a glob pattern.
/// Pattern can contain wildcards (*,?) and path separators (/).
/// Returns an array of directory paths relative to base_dir.
/// Caller owns the returned array and all path strings.
pub fn findDirs(
    io: std.Io,
    allocator: std.mem.Allocator,
    base_dir: std.Io.Dir,
    pattern: []const u8,
) ![][]const u8 {
    var results = std.ArrayList([]const u8).empty;
    errdefer {
        for (results.items) |item| allocator.free(item);
        results.deinit(allocator);
    }

    // Split pattern by first path separator to process path component by component
    const sep_idx = std.mem.indexOfScalar(u8, pattern, std.fs.path.sep);

    if (sep_idx) |idx| {
        // Pattern has multiple components (e.g., "packages/*/src")
        const first_component = pattern[0..idx];
        const rest_pattern = pattern[idx + 1 ..];

        // Check if first component has wildcards
        const has_wildcards = std.mem.indexOfAny(u8, first_component, "*?") != null;

        if (has_wildcards) {
            // Match directories against first component pattern
            var iter_dir = try base_dir.openDir(io, ".", .{ .iterate = true });
            defer iter_dir.close(io);

            var iter = iter_dir.iterate();
            while (try iter.next(io)) |entry| {
                if (entry.kind != .directory) continue;
                if (entry.name[0] == '.') continue; // Skip hidden dirs

                if (match(first_component, entry.name)) {
                    // Recursively search in matched directory
                    var subdir = base_dir.openDir(
                        io,
                        entry.name,
                        .{ .iterate = true },
                    ) catch continue;
                    defer subdir.close(io);

                    const sub_results = try findDirs(io, allocator, subdir, rest_pattern);
                    defer {
                        for (sub_results) |r| allocator.free(r);
                        allocator.free(sub_results);
                    }

                    // Prepend current directory name to all sub-results
                    for (sub_results) |sub_path| {
                        const full_path = try std.fs.path.join(allocator, &[_][]const u8{ entry.name, sub_path });
                        try results.append(allocator, full_path);
                    }
                }
            }
        } else {
            // Literal directory name - open it and continue recursively
            var subdir = base_dir.openDir(io, first_component, .{ .iterate = true }) catch return results.toOwnedSlice(allocator);
            defer subdir.close(io);

            const sub_results = try findDirs(io, allocator, subdir, rest_pattern);
            defer {
                for (sub_results) |r| allocator.free(r);
                allocator.free(sub_results);
            }

            for (sub_results) |sub_path| {
                const full_path = try std.fs.path.join(allocator, &[_][]const u8{ first_component, sub_path });
                try results.append(allocator, full_path);
            }
        }
    } else {
        // Pattern is a single component (e.g., "*" or "src")
        // This is the final component - match directories
        const has_wildcards = std.mem.indexOfAny(u8, pattern, "*?") != null;

        if (has_wildcards) {
            var iter_dir = try base_dir.openDir(io, ".", .{ .iterate = true });
            defer iter_dir.close(io);

            var iter = iter_dir.iterate();
            while (try iter.next(io)) |entry| {
                if (entry.kind != .directory) continue;
                if (entry.name[0] == '.') continue; // Skip hidden dirs

                if (match(pattern, entry.name)) {
                    const path = try allocator.dupe(u8, entry.name);
                    try results.append(allocator, path);
                }
            }
        } else {
            // Literal directory name - just check if it exists
            base_dir.access(io, pattern, .{}) catch return results.toOwnedSlice(allocator);
            const path = try allocator.dupe(u8, pattern);
            try results.append(allocator, path);
        }
    }

    return results.toOwnedSlice(allocator);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "match - literal" {
    try std.testing.expect(match("hello", "hello"));
    try std.testing.expect(!match("hello", "world"));
    try std.testing.expect(!match("hello", "hell"));
    try std.testing.expect(!match("hello", "hello!"));
}

test "match - single wildcard *" {
    try std.testing.expect(match("*.txt", "file.txt"));
    try std.testing.expect(match("*.txt", ".txt"));
    try std.testing.expect(!match("*.txt", "file.zig"));
    try std.testing.expect(match("test*", "test"));
    try std.testing.expect(match("test*", "test123"));
    try std.testing.expect(match("*test", "mytest"));
    try std.testing.expect(match("*", "anything"));
}

test "match - question mark ?" {
    try std.testing.expect(match("file?.txt", "file1.txt"));
    try std.testing.expect(match("file?.txt", "fileX.txt"));
    try std.testing.expect(!match("file?.txt", "file.txt"));
    try std.testing.expect(!match("file?.txt", "file12.txt"));
}

test "match - combined wildcards" {
    try std.testing.expect(match("*.??g", "test.zig"));
    try std.testing.expect(match("*.??g", "main.log"));
    try std.testing.expect(!match("*.??g", "file.z"));
    try std.testing.expect(match("test*.txt", "test123.txt"));
    try std.testing.expect(match("*test*", "mytestfile"));
}

test "match - edge cases" {
    try std.testing.expect(match("", ""));
    try std.testing.expect(!match("", "x"));
    try std.testing.expect(match("*", ""));
    try std.testing.expect(match("**", "anything"));
}

test "find - basic pattern matching" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    // Create test files
    try tmp_dir.dir.writeFile(io, .{ .sub_path = "test1.txt", .data = "content" });
    try tmp_dir.dir.writeFile(io, .{ .sub_path = "test2.txt", .data = "content" });
    try tmp_dir.dir.writeFile(io, .{ .sub_path = "other.zig", .data = "content" });

    // Find *.txt files
    const results = try find(io, allocator, tmp_dir.dir, "*.txt");
    defer {
        for (results) |r| allocator.free(r);
        allocator.free(results);
    }

    try std.testing.expectEqual(@as(usize, 2), results.len);
}

test "find - no matches" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(io, .{ .sub_path = "file.txt", .data = "content" });

    const results = try find(io, allocator, tmp_dir.dir, "*.zig");
    defer allocator.free(results);

    try std.testing.expectEqual(@as(usize, 0), results.len);
}

test "find - subdirectory pattern" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    // Create subdirectory
    try tmp_dir.dir.createDir(io, "src", .default_dir);
    try tmp_dir.dir.writeFile(io, .{ .sub_path = "src/main.zig", .data = "content" });
    try tmp_dir.dir.writeFile(io, .{ .sub_path = "src/util.zig", .data = "content" });
    try tmp_dir.dir.writeFile(io, .{ .sub_path = "README.md", .data = "content" });

    // Find src/*.zig files
    const results = try find(io, allocator, tmp_dir.dir, "src/*.zig");
    defer {
        for (results) |r| allocator.free(r);
        allocator.free(results);
    }

    try std.testing.expectEqual(@as(usize, 2), results.len);

    // Check paths start with src<sep>
    const expected_prefix = "src" ++ &[_]u8{std.fs.path.sep};
    for (results) |path| {
        try std.testing.expect(std.mem.startsWith(u8, path, expected_prefix));
    }
}

test "find - empty directory" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const results = try find(io, allocator, tmp_dir.dir, "*.txt");
    defer allocator.free(results);

    try std.testing.expectEqual(@as(usize, 0), results.len);
}

test "findDirs - simple wildcard" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    // Create test directories
    try tmp_dir.dir.createDir(io, "pkg1", .default_dir);
    try tmp_dir.dir.createDir(io, "pkg2", .default_dir);
    try tmp_dir.dir.createDir(io, "other", .default_dir);

    const results = try findDirs(io, allocator, tmp_dir.dir, "pkg*");
    defer {
        for (results) |r| allocator.free(r);
        allocator.free(results);
    }

    try std.testing.expectEqual(@as(usize, 2), results.len);
}

test "findDirs - nested pattern" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    // Create nested structure: packages/pkg1/src, packages/pkg2/src
    try tmp_dir.dir.createDir(io, "packages", .default_dir);
    try tmp_dir.dir.createDir(io, "packages/pkg1", .default_dir);
    try tmp_dir.dir.createDir(io, "packages/pkg1/src", .default_dir);
    try tmp_dir.dir.createDir(io, "packages/pkg2", .default_dir);
    try tmp_dir.dir.createDir(io, "packages/pkg2/src", .default_dir);
    try tmp_dir.dir.createDir(io, "packages/other", .default_dir);

    const results = try findDirs(io, allocator, tmp_dir.dir, "packages/*/src");
    defer {
        for (results) |r| allocator.free(r);
        allocator.free(results);
    }

    try std.testing.expectEqual(@as(usize, 2), results.len);
    // Both paths should start with "packages<sep>" and end with "<sep>src"
    const sep_str = &[_]u8{std.fs.path.sep};
    const expected_prefix = "packages" ++ sep_str;
    const expected_suffix = sep_str ++ "src";
    for (results) |path| {
        try std.testing.expect(std.mem.startsWith(u8, path, expected_prefix));
        try std.testing.expect(std.mem.endsWith(u8, path, expected_suffix));
    }
}

test "findDirs - literal path" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.createDir(io, "src", .default_dir);

    const results = try findDirs(io, allocator, tmp_dir.dir, "src");
    defer {
        for (results) |r| allocator.free(r);
        allocator.free(results);
    }

    try std.testing.expectEqual(@as(usize, 1), results.len);
    try std.testing.expectEqualStrings("src", results[0]);
}

test "findDirs - nonexistent path" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const results = try findDirs(io, allocator, tmp_dir.dir, "nonexistent");
    defer allocator.free(results);

    try std.testing.expectEqual(@as(usize, 0), results.len);
}

test "find - wildcards in directory path" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    // Create structure: packages/pkg1/main.zig, packages/pkg2/main.zig
    try tmp_dir.dir.createDir(io, "packages", .default_dir);
    try tmp_dir.dir.createDir(io, "packages/pkg1", .default_dir);
    try tmp_dir.dir.createDir(io, "packages/pkg2", .default_dir);
    try tmp_dir.dir.writeFile(io, .{ .sub_path = "packages/pkg1/main.zig", .data = "content" });
    try tmp_dir.dir.writeFile(io, .{ .sub_path = "packages/pkg2/main.zig", .data = "content" });
    try tmp_dir.dir.writeFile(io, .{ .sub_path = "packages/pkg1/util.zig", .data = "content" });

    const results = try find(io, allocator, tmp_dir.dir, "packages/*/main.zig");
    defer {
        for (results) |r| allocator.free(r);
        allocator.free(results);
    }

    try std.testing.expectEqual(@as(usize, 2), results.len);
    const expected_suffix = &[_]u8{std.fs.path.sep} ++ "main.zig";
    for (results) |path| {
        try std.testing.expect(std.mem.endsWith(u8, path, expected_suffix));
    }
}

test "findDirs - skips hidden directories" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.createDir(io, "visible", .default_dir);
    try tmp_dir.dir.createDir(io, ".hidden", .default_dir);

    const results = try findDirs(io, allocator, tmp_dir.dir, "*");
    defer {
        for (results) |r| allocator.free(r);
        allocator.free(results);
    }

    // Should only find "visible", not ".hidden"
    try std.testing.expectEqual(@as(usize, 1), results.len);
    try std.testing.expectEqualStrings("visible", results[0]);
}
