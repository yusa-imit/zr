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

    /// `expect` with `input` as the answers of the user, and `Nms` for each time in what zr prints.
    pub fn expectAsking(
        self: *Folder,
        args: Texts,
        input: Text,
        code: u8,
        stdout: Text,
        stderr: Text,
    ) !void {
        var result = try helpers.runZrWithStdin(gpa, self.tmp.dir, args, input);
        defer result.deinit();
        errdefer std.debug.print("zr {f}\n", .{std.json.fmt(args, .{})});
        errdefer std.debug.print("{s}\n{s}\n", .{ result.stdout, result.stderr });
        try expectWithoutTimes(stdout, result.stdout);
        try expectWithoutTimes(stderr, result.stderr);
        try std.testing.expectEqual(code, result.exit_code);
    }

    fn expectWithoutTimes(expected: Text, found: Text) !void {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(gpa);
        var parts = std.mem.splitSequence(u8, found, "ms");
        var part = parts.first();
        while (parts.next()) |next| : (part = next) {
            const without = std.mem.trimEnd(u8, part, "0123456789");
            const has_time = without.len < part.len;
            try text.print(gpa, "{s}{s}ms", .{ without, if (has_time) "N" else "" });
        }
        try text.appendSlice(gpa, part);
        try std.testing.expectEqualStrings(expected, text.items);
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

    /// Writes `content` into a file that may be there.
    pub fn write(self: *Folder, name: Text, content: Text) !void {
        try self.tmp.dir.writeFile(io, .{ .sub_path = name, .data = content });
    }

    /// Makes the folder a repository of git, and commits all that is in it.
    pub fn commit(self: *Folder) !void {
        for ([_]Texts{
            &.{ "git", "init", "-q", "." },
            &.{ "git", "add", "." },
            &.{ "git", "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "all" },
        }) |argv| {
            const result =
                try std.process.run(gpa, io, .{ .argv = argv, .cwd = .{ .path = self.path } });
            defer gpa.free(result.stdout);
            defer gpa.free(result.stderr);
            try std.testing.expectEqual(0, result.term.exited);
        }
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
