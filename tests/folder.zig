//! A folder with files in it, for a test to run zr there.

const std = @import("std");
const io = std.testing.io;
const gpa = std.testing.allocator;
const helpers = @import("helpers.zig");

const Text = []const u8;
const Texts = []const Text;

/// How zr is called, and what it has to print. For the time that a task took there is `Nms`, and
/// for the path of the folder `FOLDER`.
pub const Case = struct {
    args: Texts,
    /// Where, as a path in the folder of the test.
    folder: Text = ".",
    /// All variables of zr, apart from a plain `PATH`. Without them it has those of the tests.
    /// Here `FOLDER` has to stand alone.
    env: ?[]const [2]Text = null,
    /// The answers of the user.
    input: Text = "",
    code: u8 = 0,
    stdout: Text = "",
    stderr: Text = "",
};

/// Runs all `cases` in one folder with `settings`, one after another.
pub fn expectAll(settings: Text, cases: []const Case) !void {
    var folder: Folder = try .init(&.{.{ "zr.toml", settings }});
    defer folder.deinit();
    try folder.expectAll(cases);
}

fn isBefore(_: void, a: Text, b: Text) bool {
    return std.mem.order(u8, a, b) == .lt;
}

pub const Folder = struct {
    tmp: std.testing.TmpDir,
    path: [:0]u8,

    pub fn init(files: []const [2]Text) !Folder {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        for (files) |file| {
            if (std.fs.path.dirname(file[0])) |parent| try tmp.dir.createDirPath(io, parent);
            try tmp.dir.writeFile(io, .{ .sub_path = file[0], .data = file[1] });
        }
        return .{ .tmp = tmp, .path = try tmp.dir.realPathFileAlloc(io, ".", gpa) };
    }

    /// An empty one that is not in a project. From the others, zr finds its own zr.toml.
    pub fn initAway() !Folder {
        const parent = try std.Io.Dir.openDirAbsolute(io, "/tmp", .{});
        errdefer parent.close(io);
        var random: [12]u8 = undefined;
        io.random(&random);
        var tmp: std.testing.TmpDir = undefined;
        tmp.parent_dir = parent;
        _ = std.base64.url_safe.Encoder.encode(&tmp.sub_path, &random);
        try parent.createDir(io, &tmp.sub_path, .default_dir);
        tmp.dir = try parent.openDir(io, &tmp.sub_path, .{ .iterate = true });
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

    pub fn expectAll(self: *Folder, cases: []const Case) !void {
        for (cases) |case| {
            var env =
                if (case.env) |pairs| try self.environOf(pairs) else try helpers.testEnviron(gpa);
            defer env.deinit();
            const place = try std.fs.path.join(gpa, &.{ self.path, case.folder });
            defer gpa.free(place);
            var result = try helpers.runZrWith(gpa, place, case.args, case.input, &env);
            defer result.deinit();
            errdefer std.debug.print("zr {f}\n", .{std.json.fmt(case.args, .{})});
            errdefer std.debug.print("{s}\n{s}\n", .{ result.stdout, result.stderr });
            try self.expectPlain(case.stdout, result.stdout);
            try self.expectPlain(case.stderr, result.stderr);
            try std.testing.expectEqual(case.code, result.exit_code);
        }
    }

    fn environOf(self: *const Folder, pairs: []const [2]Text) !std.process.Environ.Map {
        var env: std.process.Environ.Map = .init(gpa);
        errdefer env.deinit();
        try env.put("PATH", "/usr/bin:/bin");
        for (pairs) |pair| {
            const is_folder = std.mem.eql(u8, pair[1], "FOLDER");
            try env.put(pair[0], if (is_folder) self.path else pair[1]);
        }
        return env;
    }

    const digits = "0123456789";

    fn expectPlain(self: *const Folder, expected: Text, found: Text) !void {
        const moved = try std.mem.replaceOwned(u8, gpa, found, self.path, "FOLDER");
        defer gpa.free(moved);
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(gpa);
        var parts = std.mem.splitSequence(u8, moved, "ms");
        var part = parts.first();
        while (parts.next()) |next| {
            const without = std.mem.trimEnd(u8, part, digits);
            const has_time = without.len < part.len;
            // Two of them, such as `5-10ms`.
            const start = if (std.mem.cutSuffix(u8, without, "-")) |before|
                std.mem.trimEnd(u8, before, digits)
            else
                without;
            const is_range = has_time and start.len + 1 < without.len;
            if (is_range) try text.print(gpa, "{s}N-Nms", .{start});
            if (!is_range) try text.print(gpa, "{s}{s}ms", .{ without, if (has_time) "N" else "" });
            part = next;
            // In JSON the time stands after its name.
            const value = std.mem.cutPrefix(u8, next, "\":") orelse continue;
            part = std.mem.trimStart(u8, value, digits);
            try text.appendSlice(gpa, if (part.len < value.len) "\":N" else "\":");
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

    /// Makes the folder `name` a repository of git, and commits all that is in it.
    pub fn commit(self: *Folder, name: Text) !void {
        const path = try std.fs.path.join(gpa, &.{ self.path, name });
        defer gpa.free(path);
        for ([_]Texts{
            &.{ "git", "init", "-qb", "main" },
            &.{ "git", "add", "." },
            &.{ "git", "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "all" },
        }) |argv| {
            const result =
                try std.process.run(gpa, io, .{ .argv = argv, .cwd = .{ .path = path } });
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

    /// Compares the names of all files there, except those of git, one to a line.
    pub fn expectNames(self: *Folder, names: Text) !void {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var found: std.ArrayList(Text) = .empty;
        var walker = try self.tmp.dir.walk(arena);
        while (try walker.next(io)) |entry| {
            if (entry.kind == .directory or std.mem.find(u8, entry.path, ".git") != null) continue;
            try found.append(arena, try std.fmt.allocPrint(arena, "{s}\n", .{entry.path}));
        }
        std.mem.sort(Text, found.items, {}, isBefore);
        try std.testing.expectEqualStrings(names, try std.mem.concat(arena, u8, found.items));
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
