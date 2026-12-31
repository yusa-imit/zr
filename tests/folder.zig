//! A folder with files in it, for a test to run zr there.

const std = @import("std");
const io = std.testing.io;
const gpa = std.testing.allocator;
const helpers = @import("helpers.zig");

const Text = []const u8;
const Texts = []const Text;

pub const Folder = struct {
    tmp: std.testing.TmpDir,
    path: [:0]u8,

    pub fn init(files: []const [2]Text) !Folder {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        for (files) |file| {
            if (std.fs.path.dirname(file[0])) |parent| try tmp.dir.createDirPath(io, parent);
            try tmp.dir.writeFile(io, .{ .sub_path = file[0], .data = file[1] });
        }
        return .{ .tmp = tmp, .path = try tmp.dir.realPathFileAlloc(io, ".", gpa) };
    }

    pub fn deinit(self: *Folder) void {
        gpa.free(self.path);
        self.tmp.cleanup();
    }

    pub fn expect(self: *Folder, args: Texts, code: u8, stdout: Text, stderr: Text) !void {
        var result = try helpers.runZr(gpa, args, self.path);
        defer result.deinit();
        errdefer std.debug.print("{s}\n{s}\n", .{ result.stdout, result.stderr });
        try std.testing.expectEqualStrings(stdout, result.stdout);
        try std.testing.expectEqualStrings(stderr, result.stderr);
        try std.testing.expectEqual(code, result.exit_code);
    }

    /// Runs `args` and compares what the tasks print.
    pub fn expectOutput(self: *Folder, args: Texts, output: Text) !void {
        var result = try helpers.runZr(gpa, args, self.path);
        defer result.deinit();
        errdefer std.debug.print("{s}\n{s}\n", .{ result.stdout, result.stderr });
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(gpa);
        var lines = std.mem.splitScalar(u8, result.stdout, '\n');
        while (lines.next()) |line| {
            const is_own = line.len == 0 or std.mem.startsWith(u8, line, "✓") or
                std.mem.find(u8, line, " passed  (") != null;
            if (!is_own) try text.print(gpa, "{s}\n", .{line});
        }
        try std.testing.expectEqualStrings(output, text.items);
        try std.testing.expectEqual(0, result.exit_code);
    }

    pub fn expectFile(self: *Folder, name: Text, content: Text) !void {
        const found = try self.tmp.dir.readFileAlloc(io, name, gpa, .limited(1 << 20));
        defer gpa.free(found);
        try std.testing.expectEqualStrings(content, found);
    }

    /// Makes an empty file that was written at `seconds` after 1970.
    pub fn makeFileAt(self: *Folder, name: Text, seconds: i64) !void {
        const file = try self.tmp.dir.createFile(io, name, .{});
        defer file.close(io);
        const time: std.Io.Timestamp = .fromNanoseconds(@as(i96, seconds) * std.time.ns_per_s);
        try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = time } });
    }

    pub fn expectNoFile(self: *Folder, name: Text) !void {
        try std.testing.expectError(error.FileNotFound, self.tmp.dir.access(io, name, .{}));
    }
};
