//! `cache = true`: a task that ran with the same command, variables and sources before does not run
//! again. What it printed and made then is there as if it had.

const std = @import("std");
const io = std.testing.io;
const gpa = std.testing.allocator;
const helpers = @import("helpers.zig");

/// Each run of a task here writes a line into `runs.txt`.
const Project = struct {
    tmp: std.testing.TmpDir,

    fn init(settings: []const u8) !Project {
        var self: Project = .{ .tmp = std.testing.tmpDir(.{}) };
        try self.write("zr.toml", settings);
        try self.write("in.txt", "one");
        return self;
    }

    fn deinit(self: *Project) void {
        self.tmp.cleanup();
    }

    fn write(self: *Project, path: []const u8, text: []const u8) !void {
        if (std.fs.path.dirname(path)) |folder| try self.tmp.dir.createDirPath(io, folder);
        try self.tmp.dir.writeFile(io, .{ .sub_path = path, .data = text });
    }

    fn zr(self: *Project, args: []const []const u8) !helpers.ZrResult {
        const path = try self.tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(path);
        return helpers.runZr(gpa, args, path);
    }

    /// Runs zr and fails unless `stdout` is what it prints there.
    fn expect(self: *Project, args: []const []const u8, stdout: []const u8) !void {
        var result = try self.zr(args);
        defer result.deinit();
        errdefer std.debug.print("{s}|{s}\n", .{ result.stdout, result.stderr });
        try std.testing.expectEqual(0, result.exit_code);
        try std.testing.expect(std.mem.startsWith(u8, result.stdout, stdout));
    }

    fn expectFile(self: *Project, path: []const u8, text: []const u8) !void {
        const found = try self.tmp.dir.readFileAlloc(io, path, gpa, .limited(1 << 16));
        defer gpa.free(found);
        try std.testing.expectEqualStrings(text, found);
    }

    fn expectRuns(self: *Project, count: usize) !void {
        const path = "runs.txt";
        const found = self.tmp.dir.readFileAlloc(io, path, gpa, .limited(1 << 16)) catch "";
        defer gpa.free(found);
        try std.testing.expectEqual(count, std.mem.count(u8, found, "\n"));
    }

    fn has(self: *Project, path: []const u8) bool {
        return if (self.tmp.dir.access(io, path, .{})) true else |_| false;
    }
};

const COPY =
    \\[tasks.t]
    \\cmd = "echo >> runs.txt; echo made $(cat in.txt); cp in.txt out.txt; chmod +x out.txt"
    \\cache = true
    \\sources = ["in.txt"]
    \\generates = ["out.txt"]
    \\
;

test "cache: the result fits the contents of the sources" {
    var project: Project = try .init(COPY);
    defer project.deinit();
    try project.expect(&.{ "run", "t" }, "made one\n");
    try project.expect(&.{ "run", "t" }, "made one\n");
    try project.expectRuns(1);
    try project.write("in.txt", "two");
    try project.expect(&.{ "run", "t" }, "made two\n");
    try project.expectFile("out.txt", "two");
    try project.expectRuns(2);

    // The older result comes back, with its file.
    try project.write("in.txt", "one");
    try project.expect(&.{ "run", "t" }, "made one\n");
    try project.expectFile("out.txt", "one");
    try project.tmp.dir.deleteFile(io, "out.txt");
    try project.expect(&.{ "run", "t" }, "made one\n");
    try project.expectFile("out.txt", "one");
    try project.write("out.txt", "changed by hand");
    try project.expect(&.{ "run", "t" }, "made one\n");
    try project.expectFile("out.txt", "one");
    try project.expectRuns(2);
    if (@import("builtin").os.tag == .windows) return;
    const stat = try project.tmp.dir.statFile(io, "out.txt", .{});
    try std.testing.expect(stat.permissions.toMode() & 0o100 != 0);
}

test "cache: the result fits the command and its variables" {
    var project: Project = try .init(
        \\[tasks.t]
        \\cmd = "echo >> runs.txt; echo hello {{who}} $FROM_FILE $FROM_SHELL"
        \\params = [{ name = "who", default = "you" }]
        \\cache = true
        \\sources = ["in.txt"]
        \\required_env = ["PATH"]
        \\
    );
    defer project.deinit();
    try project.expect(&.{ "run", "t", "who=ann" }, "hello ann\n");
    try project.expect(&.{ "run", "t", "who=bob" }, "hello bob\n");
    try project.expect(&.{ "run", "t", "who=ann" }, "hello ann\n");
    try project.expectRuns(2);
    try project.write(".env", "FROM_FILE=file\n");
    try project.expect(&.{ "run", "t", "who=ann" }, "hello ann file\n");
    try project.expect(&.{ "run", "t", "who=ann", "--env", "FROM_SHELL=x" }, "hello ann file x\n");
    try project.expectRuns(4);
}

test "cache: without sources, the task runs and zr says why" {
    for ([_][]const u8{ "", "sources = [\"absent/*.txt\"]\n" }) |sources| {
        const task = "[tasks.t]\ncmd = \"echo >> runs.txt; echo hi\"\ncache = true\n";
        const settings = try std.mem.concat(gpa, u8, &.{ task, sources });
        defer gpa.free(settings);
        var project: Project = try .init(settings);
        defer project.deinit();
        for (0..2) |_| {
            var result = try project.zr(&.{ "run", "t" });
            defer result.deinit();
            try std.testing.expectEqual(0, result.exit_code);
            try std.testing.expect(std.mem.find(u8, result.stderr, "sources") != null);
        }
        try project.expectRuns(2);
        try std.testing.expect(!project.has(".zr/cache"));
    }
}

test "cache: what the tasks before it make counts too" {
    var project: Project = try .init(
        \\[tasks.gen]
        \\cmd = "cp seed.txt gen.txt"
        \\generates = ["gen.txt"]
        \\[tasks.all-gen]
        \\deps = ["gen"]
        \\[tasks.t]
        \\cmd = "echo >> runs.txt; cat gen.txt"
        \\deps = ["all-gen"]
        \\cache = true
        \\sources = ["in.txt"]
        \\
    );
    defer project.deinit();
    try project.write("seed.txt", "a\n");
    try project.expect(&.{ "run", "t", "--force" }, "a\n");
    try project.expect(&.{ "run", "t" }, "a\n");
    try project.expectRuns(1);
    try project.write("seed.txt", "b\n");
    try project.tmp.dir.deleteFile(io, "gen.txt");
    try project.expect(&.{ "run", "t" }, "b\n");
    try project.expectRuns(2);
}

test "cache: results that are not kept" {
    // Fails, does not make what it names, changes a source, and has too much to say.
    const commands = [_][]const u8{
        "echo >> runs.txt; touch out.txt; exit 1",
        "echo >> runs.txt",
        "echo >> runs.txt; touch out.txt; echo >> in.txt",
        "echo >> runs.txt; touch out.txt; yes 0123456789abcdef | head -n 700000",
    };
    for (commands) |command| {
        const more = "cache = true\nsources = [\"in.txt\"]\ngenerates = [\"out.txt\"]\n";
        const parts = [_][]const u8{ "[tasks.t]\ncmd = '", command, "'\n", more };
        const settings = try std.mem.concat(gpa, u8, &parts);
        defer gpa.free(settings);
        var project: Project = try .init(settings);
        defer project.deinit();
        errdefer std.debug.print("{s}\n", .{command});
        for (0..2) |_| {
            var result = try project.zr(&.{ "run", "t" });
            defer result.deinit();
        }
        try project.expectRuns(2);
        var names = try project.tmp.dir.openDir(io, ".", .{ .iterate = true });
        defer names.close(io);
        var walker = try names.walk(gpa);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            try std.testing.expect(std.mem.find(u8, entry.path, "manifest") == null);
        }
    }
}

test "cache: what the task printed comes back as it was shown" {
    var project: Project = try .init(
        \\[tasks.a]
        \\cmd = "echo >> runs.txt; echo out; echo err >&2; echo key=$KEY"
        \\env = { KEY = "hidden-value" }
        \\secrets = ["KEY"]
        \\cache = true
        \\sources = ["in.txt"]
        \\[tasks.b]
        \\cmd = "echo >> runs.txt; echo shared"
        \\share_output = true
        \\silent = true
        \\cache = true
        \\sources = ["in.txt"]
        \\[tasks.c]
        \\cmd = "echo got $ZR_OUTPUT_B"
        \\deps = ["b"]
        \\
    );
    defer project.deinit();
    for (0..2) |_| {
        var result = try project.zr(&.{ "run", "a" });
        defer result.deinit();
        try std.testing.expect(std.mem.startsWith(u8, result.stdout, "out\nkey=***\n"));
        try std.testing.expect(std.mem.startsWith(u8, result.stderr, "err\n"));
        try project.expect(&.{ "run", "c" }, "got shared\n");
    }
    try project.expectRuns(2);
    try project.expect(&.{ "run", "a", "--grep=key" }, "key=***\n");
    var tree = try project.tmp.dir.openDir(io, ".zr", .{ .iterate = true });
    defer tree.close(io);
    var walker = try tree.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const text = try tree.readFileAlloc(io, entry.path, gpa, .limited(1 << 16));
        defer gpa.free(text);
        try std.testing.expect(std.mem.find(u8, text, "hidden-value") == null);
    }
}

test "cache: --force runs, and `enabled = false` turns it off" {
    var project: Project = try .init(COPY);
    defer project.deinit();
    try project.expect(&.{ "run", "t" }, "made one\n");
    try project.expect(&.{ "run", "t", "--force" }, "made one\n");
    try project.expectRuns(2);
    try project.write("zr.toml", "[cache]\nenabled = false\n" ++ COPY);
    try project.write("in.txt", "two");
    try project.expect(&.{ "run", "t" }, "made two\n");
    try project.write("zr.toml", COPY);
    try project.write("out.txt", "changed by hand");
    try project.expect(&.{ "run", "t" }, "made two\n");
    try project.expectRuns(4);
}

test "cache: an entry that zr can't read is as good as none" {
    var project: Project = try .init(COPY);
    defer project.deinit();
    try project.expect(&.{ "run", "t" }, "made one\n");
    var folder = try project.tmp.dir.openDir(io, ".zr/cache/t", .{ .iterate = true });
    defer folder.close(io);
    var entries = folder.iterate();
    const name = try gpa.dupe(u8, (try entries.next(io)).?.name);
    defer gpa.free(name);
    const manifest = try std.fs.path.join(gpa, &.{ name, "manifest.json" });
    defer gpa.free(manifest);
    try folder.writeFile(io, .{ .sub_path = manifest, .data = "{\"files\":[" });
    try project.expect(&.{ "run", "t" }, "made one\n");
    try project.expect(&.{ "run", "t" }, "made one\n");
    try project.expectRuns(2);
}

test "cache: the last ten results of a task stay" {
    var project: Project = try .init(COPY);
    defer project.deinit();
    for (0..12) |number| {
        var buffer: [8]u8 = undefined;
        try project.write("in.txt", try std.fmt.bufPrint(&buffer, "{d}", .{number}));
        try project.expect(&.{ "run", "t" }, "made ");
    }
    try project.expectRuns(12);
    try project.write("in.txt", "2");
    try project.expect(&.{ "run", "t" }, "made 2\n");
    try project.expectRuns(12);
    try project.write("in.txt", "0");
    try project.expect(&.{ "run", "t" }, "made 0\n");
    try project.expectRuns(13);
}

test "cache: paths count from the folder of the task and its settings" {
    var project: Project = try .init("[workspace]\nmembers = [\"app\", \"lib\"]\n");
    defer project.deinit();
    const task = "[tasks.\"a:b\"]\ncwd = \"sub\"\n" ++ COPY["[tasks.t]\n".len..];
    for ([_][2][]const u8{
        .{ "app/zr.toml", task }, .{ "app/sub/in.txt", "one" },
        .{ "lib/zr.toml", task }, .{ "lib/sub/in.txt", "one" },
    }) |file| try project.write(file[0], file[1]);
    for (0..2) |_| try project.expect(&.{ "workspace", "run", "a:b" }, "");
    try project.expectFile("app/sub/runs.txt", "\n");
    try project.expectFile("lib/sub/out.txt", "one");
    try std.testing.expect(project.has("app/.zr/cache") and !project.has(".zr/cache"));

    try project.expect(&.{ "cache", "clear", "--member", "app" }, "");
    try std.testing.expect(!project.has("app/.zr/cache") and project.has("lib/.zr/cache"));
    try project.expect(&.{ "cache", "clear", "--workspace" }, "");
    try std.testing.expect(!project.has("lib/.zr/cache"));
}

test "cache: status and clear" {
    var project: Project = try .init(COPY ++
        \\[tasks.other]
        \\cmd = "echo other"
        \\cache = true
        \\sources = ["in.txt"]
        \\
    );
    defer project.deinit();
    try project.expect(&.{ "cache", "status" }, "");
    try project.expect(&.{ "run", "t" }, "made one\n");
    try project.expect(&.{ "run", "other" }, "other\n");
    var status = try project.zr(&.{ "cache", "status", "--format", "json" });
    defer status.deinit();
    const Status = struct { location: []const u8, entries: usize, size_bytes: u64 };
    const parsed = try std.json.parseFromSlice(Status, gpa, status.stdout, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(2, parsed.value.entries);
    try std.testing.expect(parsed.value.size_bytes > 0);

    var list = try project.zr(&.{ "list", "--show-cache" });
    defer list.deinit();
    try std.testing.expectEqual(2, std.mem.count(u8, list.stdout, "cached"));

    // What it does not know clears nothing.
    for ([_][]const u8{ "typo", "--typo", "../cache" }) |word| {
        var result = try project.zr(&.{ "cache", "clear", word });
        defer result.deinit();
        try std.testing.expectEqual(1, result.exit_code);
        try std.testing.expect(std.mem.find(u8, result.stderr, word) != null);
    }
    try project.expect(&.{ "cache", "clear", "t" }, "");
    try std.testing.expect(!project.has(".zr/cache/t") and project.has(".zr/cache/other"));
    try project.expect(&.{ "clean", "--cache", "--dry-run" }, "");
    try std.testing.expect(project.has(".zr/cache/other"));
    try project.expect(&.{ "clean", "--cache" }, "");
    try std.testing.expect(!project.has(".zr/cache"));
    try project.expect(&.{ "cache", "clear" }, "");

    try project.write("in.txt", "two");
    var none = try project.zr(&.{ "list", "--show-cache" });
    defer none.deinit();
    try std.testing.expectEqual(0, std.mem.count(u8, none.stdout, "cached"));
}

test "cache: tasks side by side" {
    var settings: std.Io.Writer.Allocating = .init(gpa);
    defer settings.deinit();
    for (0..8) |number| {
        const task = "[tasks.t{d}]\ncmd = \"echo >> runs.txt; echo {d}\"\ncache = true\n" ++
            "sources = [\"in.txt\"]\n";
        try settings.writer.print(task, .{ number, number });
    }
    try settings.writer.writeAll("[tasks.all]\ndeps = [");
    for (0..8) |number| try settings.writer.print("\"t{d}\",", .{number});
    try settings.writer.writeAll("]\n");
    var project: Project = try .init(settings.written());
    defer project.deinit();
    for (0..2) |_| {
        var result = try project.zr(&.{ "run", "all" });
        defer result.deinit();
        try std.testing.expectEqual(0, result.exit_code);
        for ("01234567") |digit| {
            const line = [_]u8{ digit, '\n' };
            try std.testing.expect(std.mem.find(u8, result.stdout, &line) != null);
        }
    }
    try project.expectRuns(8);
}
