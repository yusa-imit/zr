const std = @import("std");
const builtin = @import("builtin");
const io = std.testing.io;
const helpers = @import("helpers.zig");
const Session = @import("session.zig");
const runZr = helpers.runZr;
const writeTmpConfig = helpers.writeTmpConfig;

test "watch: missing task name shows error" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const config_content =
        \\[tasks.build]
        \\cmd = "echo building"
        \\
    ;
    const config = try writeTmpConfig(allocator, tmp.dir, config_content);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "watch" }, null);
    defer result.deinit();

    try std.testing.expectEqual(@as(u8, 1), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "missing task name") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "Hint: zr watch --help") != null);
}

test "watch: nonexistent task shows error" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const config_content =
        \\[tasks.build]
        \\cmd = "echo building"
        \\
    ;
    const config = try writeTmpConfig(allocator, tmp.dir, config_content);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "watch", "nonexistent" }, null);
    defer result.deinit();

    try std.testing.expectEqual(@as(u8, 1), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "Task not found") != null or
        std.mem.indexOf(u8, result.stderr, "not found") != null);
}

test "watch: no config file shows error" {
    const allocator = std.testing.allocator;

    // Use /tmp to avoid zr's parent-dir config traversal finding the project's zr.toml
    const tmp_path = try std.fmt.allocPrint(allocator, "/tmp/zr_watch_test_{d}", .{std.Io.Timestamp.now(io, .real).toMilliseconds()});
    defer allocator.free(tmp_path);
    try std.Io.Dir.createDirAbsolute(io, tmp_path, .default_dir);
    defer std.Io.Dir.cwd().deleteTree(io, tmp_path) catch {};

    var result = try runZr(allocator, &.{ "watch", "build" }, tmp_path);
    defer result.deinit();

    try std.testing.expectEqual(@as(u8, 1), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "zr.toml") != null or
        std.mem.indexOf(u8, result.stderr, "config") != null or
        std.mem.indexOf(u8, result.stderr, "not found") != null or
        std.mem.indexOf(u8, result.stderr, "FileNotFound") != null);
}

test "watch: its settings" {
    const gpa = std.testing.allocator;
    const cases = [_]struct { []const u8, u8, []const u8 }{
        .{ "debounce_ms = 500", 0, "" },
        .{ "debounce = \"1s\"", 0, "" },
        .{ "patterns = [\"src/**/*.zig\"]\nexclude_patterns = [\"src/b\"]", 0, "" },
        .{ "mode = \"native\"", 1, "\"mode\" never had an effect. Take it out" },
    };
    // The section may stand before its task.
    const task = "[tasks.build]\ncmd = \"make\"\n";
    for (cases) |case| for ([_][2][]const u8{ .{ task, "" }, .{ "", task } }) |around| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const settings = try std.mem.concat(gpa, u8, &.{
            around[0], "[tasks.build.watch]\n", case[0], "\n", around[1],
        });
        defer gpa.free(settings);
        try tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data = settings });
        const path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(path);
        var result = try runZr(gpa, &.{"validate"}, path);
        defer result.deinit();
        errdefer std.debug.print("{s}{s}\n", .{ settings, result.stderr });
        try std.testing.expectEqual(case[1], result.exit_code);
        try std.testing.expect(std.mem.find(u8, result.stderr, case[2]) != null);
    };
}

test "watch --help: exits 0 and shows focused watch usage" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "watch", "--help" }, tmp_path);
    defer result.deinit();

    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    // Must show watch-specific usage, not the global help
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "Usage: zr watch <task>") != null);
    // Must not show unrelated command descriptions
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "zr run <task>") == null);
}

/// A project with a file in `src`, whose task writes `out.txt` and prints `ran` and the file.
const Project = struct {
    tmp: std.testing.TmpDir,

    const SETTINGS =
        \\[tasks.copy]
        \\cmd = "echo ran-$(cat src/a.txt).; cp src/a.txt out.txt; echo x >> runs.txt"
        \\
        \\[tasks.some]
        \\cmd = "echo ran-$(cat src/a.txt).; echo x >> runs.txt"
        \\watch = { patterns = ["src/*.txt"], exclude_patterns = ["src/b*"], debounce = "50ms" }
        \\
        \\[tasks.slow]
        \\cmd = "x=$(cat src/a.txt); echo start-$x.; sleep 0.7; echo ran-$x."
        \\
        \\[tasks.made]
        \\cmd = "echo ran-$(cat src/a.txt).; cp src/a.txt out.txt; echo x >> runs.txt"
        \\sources = ["src"]
        \\generates = ["out.txt", "runs.txt"]
        \\deps = ["before"]
        \\
        \\[tasks.before]
        \\cmd = "date > made.txt"
        \\sources = ["src"]
        \\generates = ["made.txt"]
        \\
    ;

    fn init() !Project {
        const tmp = std.testing.tmpDir(.{});
        try tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data = SETTINGS });
        try tmp.dir.createDir(io, "src", .default_dir);
        try tmp.dir.writeFile(io, .{ .sub_path = "src/a.txt", .data = "one" });
        return .{ .tmp = tmp };
    }

    fn write(self: *Project, path: []const u8, text: []const u8) !void {
        try self.tmp.dir.writeFile(io, .{ .sub_path = path, .data = text });
    }

    /// Fails if the task does not run `count` times, and no more in the second after that.
    fn expectRuns(self: *Project, count: usize) !void {
        for (0..200) |_| {
            if (try self.countRuns() >= count) break;
            try io.sleep(.fromMilliseconds(100), .awake);
        }
        try io.sleep(.fromMilliseconds(1000), .awake);
        try std.testing.expectEqual(count, try self.countRuns());
    }

    /// Each run adds a line to `runs.txt`.
    fn countRuns(self: *Project) !usize {
        const gpa = std.testing.allocator;
        const limit: std.Io.Limit = .limited(1 << 16);
        const found = self.tmp.dir.readFileAlloc(io, "runs.txt", gpa, limit);
        const runs = found catch |err| switch (err) {
            error.FileNotFound => return 0,
            else => return err,
        };
        defer gpa.free(runs);
        return runs.len / 2;
    }
};

test "watch: a task runs again when a file changes, and not because of what it writes" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var project: Project = try .init();
    defer project.tmp.cleanup();
    var watch = try Session.start(project.tmp.dir, &.{ "watch", "copy" });
    defer watch.deinit();
    try watch.expect("ran-one.");
    try project.expectRuns(1);
    try project.write("src/a.txt", "two");
    try watch.expect("Change detected: src/a.txt");
    try watch.expect("ran-two.");
    try project.expectRuns(2);
    // Many editors write a new file and give it the name of the old one.
    try project.write("src/new", "three");
    try project.tmp.dir.rename("src/new", project.tmp.dir, "src/a.txt", io);
    try watch.expect("ran-three.");
    try project.expectRuns(3);
}

test "watch: only the files that patterns names" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var project: Project = try .init();
    defer project.tmp.cleanup();
    var watch = try Session.start(project.tmp.dir, &.{ "watch", "some" });
    defer watch.deinit();
    try watch.expect("ran-one.");
    try project.write("other.txt", "1");
    try project.write("src/b.txt", "1");
    try project.write("src/c.md", "1");
    try project.expectRuns(1);
    try project.write("src/c.txt", "1");
    try watch.expect("Change detected: src/c.txt");
    try project.write("src/a.txt", "two");
    try watch.expect("ran-two.");
}

test "watch: only what is in the folders that are given" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var project: Project = try .init();
    defer project.tmp.cleanup();
    var watch = try Session.start(project.tmp.dir, &.{ "watch", "copy", "src" });
    defer watch.deinit();
    try watch.expect("ran-one.");
    try project.write("other.txt", "1");
    try project.expectRuns(1);
    try project.write("src/a.txt", "two");
    try watch.expect("ran-two.");

    const gpa = std.testing.allocator;
    const path = try project.tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(path);
    var result = try runZr(gpa, &.{ "watch", "copy", "nowhere" }, path);
    defer result.deinit();
    try std.testing.expectEqual(1, result.exit_code);
    try std.testing.expectEqualStrings("✗ watch: nowhere: FileNotFound\n", result.stderr);
}

test "watch: a change while the task runs is not lost" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var project: Project = try .init();
    defer project.tmp.cleanup();
    var watch = try Session.start(project.tmp.dir, &.{ "watch", "slow" });
    defer watch.deinit();
    try watch.expect("start-one.");
    try project.write("src/a.txt", "two");
    try watch.expect("ran-one.");
    try watch.expect("start-two.");
    try project.write("src/a.txt", "three");
    try watch.expect("ran-three.");
}

test "watch: files that were there before and that the task writes" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var project: Project = try .init();
    defer project.tmp.cleanup();
    try project.write("out.txt", "old");
    try project.write("runs.txt", "");
    try project.write("made.txt", "old");
    try io.sleep(.fromMilliseconds(20), .awake);
    try project.write("src/a.txt", "one");
    {
        // `generates` of all the tasks says which they are.
        var watch = try Session.start(project.tmp.dir, &.{ "watch", "made" });
        defer watch.deinit();
        try watch.expect("ran-one.");
        try project.expectRuns(1);
    }
    // Without it, zr finds out: `out.txt` is the same after the second run, and `runs.txt` is
    // another one after each of three.
    var watch = try Session.start(project.tmp.dir, &.{ "watch", "copy" });
    defer watch.deinit();
    try watch.expect("ran-one.");
    try project.expectRuns(4);
    try project.write("src/a.txt", "two");
    try watch.expect("ran-two.");
    try project.expectRuns(5);
}

test "watch: what git ignores" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var project: Project = try .init();
    defer project.tmp.cleanup();
    try project.write("zr.toml",
        \\[tasks.build]
        \\cmd = "echo ran-$(cat src/a.txt).; echo $$ | tee made/all > main.log; echo x >> runs.txt"
        \\
        \\[tasks.look]
        \\cmd = "echo ran-$(cat made/all)."
        \\watch = { patterns = ["made/*", "**/*.log"] }
        \\
    );
    try project.write(".gitignore", "made/\n*.log\n");
    try project.tmp.dir.createDir(io, "made", .default_dir);
    for ([_][]const u8{ "made/all", "main.log" }) |path| try project.write(path, "old");
    const path = try project.tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(path);
    const argv = &.{ "git", "init", "-q" };
    const git = try std.process.run(gpa, io, .{ .argv = argv, .cwd = .{ .path = path } });
    defer gpa.free(git.stdout);
    defer gpa.free(git.stderr);
    try std.testing.expectEqual(0, git.term.exited);
    {
        var watch = try Session.start(project.tmp.dir, &.{ "watch", "build" });
        defer watch.deinit();
        try watch.expect("ran-one.");
        try project.expectRuns(1);
        for ([_][]const u8{ "made/new", "src/new.log" }) |new| try project.write(new, "1");
        try project.expectRuns(1);
        try project.write("src/a.txt", "two");
        try watch.expect("Change detected: src/a.txt");
        try watch.expect("ran-two.");
        try project.expectRuns(2);
    }
    // Who names it wants it.
    try project.write("made/all", "three");
    var watch = try Session.start(project.tmp.dir, &.{ "watch", "look" });
    defer watch.deinit();
    try watch.expect("ran-three.");
    try project.write("main.log", "1");
    try project.write("made/all", "four");
    try watch.expect("Change detected: made/all");
    try watch.expect("ran-four.");
}

/// A server that says when it starts and ends, and has started a process of its own.
const SERVER =
    \\[tasks.serve]
    \\cmd = """
    \\  trap 'echo end-$x.; exit' TERM
    \\  x=$(cat src/a.txt); sleep 1000 & echo $! > made/pid; echo start-$x.; wait
    \\"""
    \\deps = ["before"]
    \\
    \\[tasks.before]
    \\cmd = "mkdir -p made; echo before >> made/all"
    \\generates = ["made"]
    \\
    \\[tasks.stubborn]
    \\cmd = "x=$(cat src/a.txt); [ $x = two ] || trap '' TERM; echo start-$x.; sleep 1000"
    \\watch = { restart = true }
    \\
    \\[tasks.slow]
    \\cmd = """
    \\  sh -c 'trap "sleep 0.7; rmdir port; exit" TERM
    \\    mkdir port && echo start-$(cat src/a.txt).; sleep 1000 & wait'
    \\  true
    \\"""
    \\watch = { restart = true, patterns = ["src/*"] }
    \\
    \\[tasks.short]
    \\cmd = "echo ran-$(cat src/a.txt).; echo x >> runs.txt"
    \\watch = { restart = true }
    \\
    \\[tasks.writes]
    \\cmd = "echo $$ > own.txt; sleep 1000"
    \\
    \\[tasks.after]
    \\cmd = "echo after-all"
    \\
;

test "watch --restart: a change ends the task that still runs" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var project: Project = try .init();
    defer project.tmp.cleanup();
    try project.write("zr.toml", SERVER ++ "[settings]\nafter_all = [\"after\"]\n" ++
        "on_error = [\"short\"]\n");
    var watch = try Session.start(project.tmp.dir, &.{ "watch", "-r", "serve" });
    defer watch.deinit();
    try watch.expect("start-one.");
    const first = try project.tmp.dir.readFileAlloc(io, "made/pid", gpa, .limited(64));
    defer gpa.free(first);
    for ([_][]const u8{ "two", "three", "four", "five" }) |text| {
        try project.write("src/a.txt", text);
        try watch.expect("Change detected: src/a.txt");
        const shown = try std.fmt.allocPrint(gpa, "start-{s}.", .{text});
        defer gpa.free(shown);
        try watch.expect(shown);
    }
    try watch.expect("end-one.");
    // All that it has started has ended too.
    const pid = try std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, first, "\n"), 10);
    try std.testing.expectError(error.ProcessNotFound, std.posix.kill(pid, @fromBackingInt(0)));
    try watch.expect("after-all");
    // Nothing has failed.
    for ([_][]const u8{ "\u{2717}", "ran-", "hooks failed" }) |text| {
        try std.testing.expect(std.mem.find(u8, watch.shown.items, text) == null);
    }
    try std.testing.expectError(
        error.FileNotFound,
        project.tmp.dir.access(io, ".zr_history", .{}),
    );
}

test "watch --restart: a task that does not want to end, and one that has ended" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var project: Project = try .init();
    defer project.tmp.cleanup();
    try project.write("zr.toml", SERVER);
    {
        var watch = try Session.start(project.tmp.dir, &.{ "watch", "stubborn" });
        defer watch.deinit();
        try watch.expect("start-one.");
        try project.write("src/a.txt", "two");
        try watch.expect("start-two.");
    }
    {
        // Its shell has ended long before the process that has the port.
        try project.write("src/a.txt", "one");
        var watch = try Session.start(project.tmp.dir, &.{ "watch", "slow" });
        defer watch.deinit();
        try watch.expect("start-one.");
        try project.write("src/a.txt", "two");
        try watch.expect("start-two.");
    }
    try project.write("runs.txt", "");
    var watch = try Session.start(project.tmp.dir, &.{ "watch", "short" });
    defer watch.deinit();
    try watch.expect("ran-two.");
    try project.write("src/a.txt", "three");
    try watch.expect("ran-three.");
}

test "watch --restart: a task that changes a file each time says why it starts again" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var project: Project = try .init();
    defer project.tmp.cleanup();
    try project.write("zr.toml", SERVER);
    var watch = try Session.start(project.tmp.dir, &.{ "watch", "--restart", "writes" });
    defer watch.deinit();
    for (0..4) |_| {
        try watch.expect("Change detected: own.txt");
        watch.shown.clearRetainingCapacity();
    }
}

test "watch: settings that can't be read, and then can" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var project: Project = try .init();
    defer project.tmp.cleanup();
    var watch = try Session.start(project.tmp.dir, &.{ "watch", "some" });
    defer watch.deinit();
    try watch.expect("ran-one.");
    try project.write("zr.toml", "[tasks");
    try watch.expect("Change detected: zr.toml");
    try io.sleep(.fromMilliseconds(300), .awake);
    try project.write("zr.toml", "[tasks.some]\ncmd = \"echo new-settings\"\n");
    try watch.expect("new-settings");
}
