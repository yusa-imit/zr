//! File helpers whose result differs from the closest `std.Io` call in a way callers rely on:
//! end of file is a zero length read, a size limit is inclusive, and paths carry no sentinel.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const fs_util = @This();

/// Reads at the current position. Returns 0 at end of file, where std returns an error.
pub fn read(io: Io, file: Io.File, buffer: []u8) Io.File.Reader.Error!usize {
    if (buffer.len == 0) return 0;
    return file.readStreaming(io, &.{buffer}) catch |err| switch (err) {
        error.EndOfStream => 0,
        else => |e| e,
    };
}

/// Gives a file the one method that zr's bounded readers ask of their source, `read(buffer)`.
pub const Source = struct {
    io: Io,
    file: Io.File,

    pub fn read(source: Source, buffer: []u8) Io.File.Reader.Error!usize {
        return fs_util.read(source.io, source.file, buffer);
    }
};

/// True if `file` is a terminal. A cancelation request stays pending for the next `io` call that
/// can report it, because callers only choose an output style here.
pub fn isTty(io: Io, file: Io.File) bool {
    return file.isTty(io) catch |err| switch (err) {
        error.Canceled => {
            io.recancel();
            return false;
        },
    };
}

/// Reads until `buffer` is full or the file ends. Returns the number of bytes read.
pub fn readAll(io: Io, file: Io.File, buffer: []u8) Io.File.Reader.Error!usize {
    var index: usize = 0;
    while (index < buffer.len) {
        const n = try read(io, file, buffer[index..]);
        if (n == 0) break;
        index += n;
    }
    return index;
}

pub const ReadToEndError = Io.File.Reader.Error || error{ OutOfMemory, FileTooBig };

/// Reads the rest of the file from the current position. A file of exactly `max_bytes` is
/// accepted; one byte more is `error.FileTooBig`. Caller owns the returned memory.
pub fn readToEndAlloc(
    io: Io,
    file: Io.File,
    gpa: Allocator,
    max_bytes: usize,
) ReadToEndError![]u8 {
    var reader = file.readerStreaming(io, &.{});
    // One byte over the limit is enough to know that the file is too big.
    const limit: Io.Limit = .limited(max_bytes +| 1);
    const bytes = reader.interface.allocRemaining(gpa, limit) catch |err| switch (err) {
        error.ReadFailed => return reader.err.?,
        error.StreamTooLong => return error.FileTooBig,
        error.OutOfMemory => return error.OutOfMemory,
    };
    // std 0.17.1 does not report a file that ends exactly at the limit.
    if (bytes.len > max_bytes) {
        gpa.free(bytes);
        return error.FileTooBig;
    }
    return bytes;
}

pub const ReadFileError = Io.File.OpenError || ReadToEndError;

/// `readToEndAlloc` for the file at `path`. Caller owns the returned memory.
pub fn readFileAlloc(
    io: Io,
    dir: Io.Dir,
    gpa: Allocator,
    path: []const u8,
    max_bytes: usize,
) ReadFileError![]u8 {
    const file = try dir.openFile(io, path, .{});
    defer file.close(io);
    return readToEndAlloc(io, file, gpa, max_bytes);
}

/// Moves the position that `read`, `readToEndAlloc` and `File.writeStreamingAll` use.
pub fn seekTo(io: Io, file: Io.File, offset: u64) Io.File.SeekError!void {
    return io.vtable.fileSeekTo(io.userdata, file, offset);
}

/// Moves the position to the end of the file, so that the next streaming write appends.
pub fn seekToEnd(io: Io, file: Io.File) (Io.File.SeekError || Io.File.LengthError)!void {
    return seekTo(io, file, try file.length(io));
}

/// Deletes the file or directory tree at `absolute_path`. A missing entry is not an error, but a
/// missing parent directory is `error.FileNotFound`.
pub fn deleteTreeAbsolute(io: Io, absolute_path: []const u8) !void {
    std.debug.assert(std.fs.path.isAbsolute(absolute_path));
    const parent = std.fs.path.dirname(absolute_path) orelse return error.CannotDeleteRootDirectory;
    const dir = try Io.Dir.cwd().openDir(io, parent, .{});
    defer dir.close(io);
    return dir.deleteTree(io, std.fs.path.basename(absolute_path));
}

/// Caller owns the returned memory. std returns a sentinel terminated slice, which must not be
/// freed as a plain `[]u8`: the lengths differ by one.
pub fn realpathAlloc(io: Io, dir: Io.Dir, gpa: Allocator, path: []const u8) ![]u8 {
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const len = try dir.realPathFile(io, path, &buffer);
    return gpa.dupe(u8, buffer[0..len]);
}

/// Caller owns the returned memory.
pub fn cwdAlloc(io: Io, gpa: Allocator) ![]u8 {
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const len = try std.process.currentPath(io, &buffer);
    return gpa.dupe(u8, buffer[0..len]);
}

test "read: end of file is zero bytes, not an error" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "f", .data = "abc" });
    const file = try tmp.dir.openFile(io, "f", .{});
    defer file.close(io);

    var buffer: [8]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 3), try read(io, file, &buffer));
    try std.testing.expectEqualStrings("abc", buffer[0..3]);
    try std.testing.expectEqual(@as(usize, 0), try read(io, file, &buffer));
    try std.testing.expectEqual(@as(usize, 0), try readAll(io, file, &buffer));
}

test "readFileAlloc: a file of exactly max_bytes is accepted, one more is not" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "f", .data = "abcd" });
    try tmp.dir.writeFile(io, .{ .sub_path = "empty", .data = "" });

    const exact = try readFileAlloc(io, tmp.dir, gpa, "f", 4);
    defer gpa.free(exact);
    try std.testing.expectEqualStrings("abcd", exact);
    const unlimited = try readFileAlloc(io, tmp.dir, gpa, "f", std.math.maxInt(usize));
    defer gpa.free(unlimited);
    try std.testing.expectEqualStrings("abcd", unlimited);
    const empty = try readFileAlloc(io, tmp.dir, gpa, "empty", 0);
    defer gpa.free(empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
    try std.testing.expectError(error.FileTooBig, readFileAlloc(io, tmp.dir, gpa, "f", 3));
    try std.testing.expectError(error.FileNotFound, readFileAlloc(io, tmp.dir, gpa, "none", 3));
}

test "seekToEnd: the next write appends, seekTo: the next read starts there" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "f", .data = "one\n" });
    {
        const file = try tmp.dir.openFile(io, "f", .{ .mode = .read_write });
        defer file.close(io);
        try seekToEnd(io, file);
        try file.writeStreamingAll(io, "two\n");
        try file.writeStreamingAll(io, "three\n");
        try seekTo(io, file, 4);
        const tail = try readToEndAlloc(io, file, gpa, 64);
        defer gpa.free(tail);
        try std.testing.expectEqualStrings("two\nthree\n", tail);
    }
    const content = try readFileAlloc(io, tmp.dir, gpa, "f", 64);
    defer gpa.free(content);
    try std.testing.expectEqualStrings("one\ntwo\nthree\n", content);
}

test "realpathAlloc: the result is freed with its own length" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path: []u8 = try realpathAlloc(io, tmp.dir, gpa, ".");
    defer gpa.free(path);
    try std.testing.expect(std.fs.path.isAbsolute(path));
    const cwd: []u8 = try cwdAlloc(io, gpa);
    defer gpa.free(cwd);
    try std.testing.expect(std.mem.startsWith(u8, path, cwd));
}

test "isTty: a regular file is not a terminal" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "f", .{});
    defer file.close(io);
    try std.testing.expect(!isTty(io, file));
}

test "deleteTreeAbsolute: missing entry succeeds, missing parent is an error" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "tree/inner");
    const root = try realpathAlloc(io, tmp.dir, gpa, ".");
    defer gpa.free(root);
    const tree = try std.fs.path.join(gpa, &.{ root, "tree" });
    defer gpa.free(tree);
    const orphan = try std.fs.path.join(gpa, &.{ root, "none", "tree" });
    defer gpa.free(orphan);

    try deleteTreeAbsolute(io, tree);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "tree", .{}));
    try deleteTreeAbsolute(io, tree);
    try std.testing.expectError(error.FileNotFound, deleteTreeAbsolute(io, orphan));
}
