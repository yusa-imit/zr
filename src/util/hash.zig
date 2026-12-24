//! Non-cryptographic 64-bit hashing (Wyhash, seed 0) for cache keys and change detection.
//!
//! `hashString` and `hashStrings` allocate nothing. `hashFile` reads the whole file into memory
//! (at most 100 MiB) with the caller's allocator and frees it before returning. Hashes are not
//! collision-resistant against an adversary; never use them for integrity or security checks.

const std = @import("std");
const fs_util = @import("fs_util.zig");

/// Hash a file's contents using Wyhash and return a 64-bit hash.
/// Returns error.FileNotFound if the file doesn't exist.
/// Returns error.AccessDenied if the file cannot be read.
pub fn hashFile(io: std.Io, allocator: std.mem.Allocator, path: []const u8) !u64 {
    const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return error.FileNotFound,
        error.AccessDenied => return error.AccessDenied,
        else => return err,
    };
    defer file.close(io);

    const contents = fs_util.readToEndAlloc(
        io,
        file,
        allocator,
        100 * 1024 * 1024,
    ) catch |err| switch (err) {
        error.AccessDenied => return error.AccessDenied,
        else => return err,
    };
    defer allocator.free(contents);

    return std.hash.Wyhash.hash(0, contents);
}

/// Hash a string using Wyhash and return a 64-bit hash.
pub fn hashString(s: []const u8) u64 {
    return std.hash.Wyhash.hash(0, s);
}

/// Hash multiple strings together using Wyhash.
pub fn hashStrings(strings: []const []const u8) u64 {
    var hasher = std.hash.Wyhash.init(0);
    for (strings) |s| {
        hasher.update(s);
    }
    return hasher.final();
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "hashString - basic" {
    const h1 = hashString("hello");
    const h2 = hashString("hello");
    const h3 = hashString("world");

    // Verify against known hardcoded hash for "hello"
    // This catches if the hash algorithm changes unexpectedly
    const expected_hello = 0xe24bbd9f93f532d;
    try std.testing.expectEqual(expected_hello, h1);

    // Same input produces same hash
    try std.testing.expectEqual(h1, h2);

    // Different input produces different hash
    try std.testing.expect(h1 != h3);
}

test "hashString - empty" {
    const h = hashString("");
    try std.testing.expect(h != 0);
}

test "hashStrings - multiple inputs" {
    const h1 = hashStrings(&.{ "hello", "world" });
    const h2 = hashStrings(&.{ "hello", "world" });
    const h3 = hashStrings(&.{ "world", "hello" });

    // Same inputs in same order produce same hash
    try std.testing.expectEqual(h1, h2);

    // Different order produces different hash
    try std.testing.expect(h1 != h3);
}

test "hashStrings - empty array" {
    const h = hashStrings(&.{});
    try std.testing.expect(h != 0);
}

test "hashFile - basic" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    // Create a temporary file
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const test_content = "test file content for hashing";
    {
        const file = try tmp_dir.dir.createFile(io, "test.txt", .{});
        defer file.close(io);
        try file.writeStreamingAll(io, test_content);
    }

    // Hash the file
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = path_buf[0..try tmp_dir.dir.realPathFile(io, "test.txt", &path_buf)];
    const hash = try hashFile(io, allocator, path);

    // Hash should be deterministic
    const hash2 = try hashFile(io, allocator, path);
    try std.testing.expectEqual(hash, hash2);

    // Hash should match direct string hash
    const direct_hash = hashString(test_content);
    try std.testing.expectEqual(direct_hash, hash);
}

test "hashFile - nonexistent file" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    try std.testing.expectError(
        error.FileNotFound,
        hashFile(io, allocator, "/nonexistent/file.txt"),
    );
}

test "hashFile - large file" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    // Create a temporary file with larger content
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    {
        const file = try tmp_dir.dir.createFile(io, "large.bin", .{});
        defer file.close(io);

        // Write 1MB of data
        var i: usize = 0;
        while (i < 1024) : (i += 1) {
            try file.writeStreamingAll(io, &@as([1024]u8, @splat(0xAA)));
        }
    }

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = path_buf[0..try tmp_dir.dir.realPathFile(io, "large.bin", &path_buf)];
    const hash = try hashFile(io, allocator, path);

    // Hash should be non-zero
    try std.testing.expect(hash != 0);
}

test "hashFile - empty file" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    {
        const file = try tmp_dir.dir.createFile(io, "empty.txt", .{});
        file.close(io);
    }

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = path_buf[0..try tmp_dir.dir.realPathFile(io, "empty.txt", &path_buf)];
    const hash = try hashFile(io, allocator, path);

    // Empty file should hash to same as empty string
    const empty_hash = hashString("");
    try std.testing.expectEqual(empty_hash, hash);
}
