//! What zr shows at which moment: a person must see a question before zr waits for the answer.

const std = @import("std");
const builtin = @import("builtin");
const io = std.testing.io;
const helpers = @import("helpers.zig");

/// A zr that runs while the test reads what it has shown so far.
const Session = struct {
    child: std.process.Child,
    shown: std.ArrayList(u8) = .empty,

    const wait_ms = 100;
    const waits_max = 200;

    fn start(dir: std.Io.Dir, args: []const []const u8) !Session {
        const gpa = std.testing.allocator;
        const bin = try std.Io.Dir.cwd().realPathFileAlloc(io, helpers.ZR_BIN, gpa);
        defer gpa.free(bin);
        const cwd = try dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(cwd);
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(gpa);
        try argv.append(gpa, bin);
        try argv.appendSlice(gpa, args);
        var env = try helpers.testEnviron(gpa);
        defer env.deinit();
        return .{ .child = try std.process.spawn(io, .{
            .argv = argv.items,
            .stdout = .pipe,
            .stderr = .ignore,
            .stdin = .pipe,
            .cwd = .{ .path = cwd },
            .environ_map = &env,
        }) };
    }

    fn deinit(session: *Session) void {
        session.child.kill(io);
        session.shown.deinit(std.testing.allocator);
    }

    /// Fails if zr does not show `text` within 20 seconds.
    fn expect(session: *Session, text: []const u8) !void {
        for (0..waits_max) |_| {
            if (std.mem.indexOf(u8, session.shown.items, text) != null) return;
            var fds = [_]std.posix.pollfd{.{
                .fd = session.child.stdout.?.handle,
                .events = std.posix.POLL.IN,
                .revents = 0,
            }};
            if (try std.posix.poll(&fds, wait_ms) == 0) continue;
            var buffer: [4096]u8 = undefined;
            const n = try helpers.read(session.child.stdout.?, &buffer);
            if (n == 0) break;
            try session.shown.appendSlice(std.testing.allocator, buffer[0..n]);
        }
        std.debug.print("zr has shown only: {s}\n", .{session.shown.items});
        return error.NotShown;
    }

    fn answer(session: *Session, text: []const u8) !void {
        try session.child.stdin.?.writeStreamingAll(io, text);
    }
};

const SETTINGS =
    \\[tasks.build]
    \\cmd = "echo ran-build"
    \\[tasks.deploy]
    \\cmd = "echo ran-deploy"
    \\confirm = "Deploy it?"
    \\[tasks.tell]
    \\cmd = "echo ran-tell"
    \\confirm = "Tell them?"
    \\deps = ["deploy"]
    \\[tasks.greet]
    \\cmd = "echo hello-{{who}}"
    \\input_prompt = [{ name = "who", prompt = "Greet whom" }]
    \\[[workflows.release.stages]]
    \\name = "first"
    \\tasks = ["build"]
    \\[[workflows.release.stages]]
    \\name = "second"
    \\tasks = ["build"]
    \\approval = true
    \\
;

test "a question is shown before zr waits for the answer" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data = SETTINGS });

    var confirm = try Session.start(tmp.dir, &.{ "run", "deploy" });
    defer confirm.deinit();
    try confirm.expect("Deploy it? [y/N]: ");
    try confirm.answer("y\n");
    try confirm.expect("ran-deploy");

    var input = try Session.start(tmp.dir, &.{ "run", "greet" });
    defer input.deinit();
    try input.expect("Greet whom: ");
    try input.answer("ann\n");
    try input.expect("hello-ann");

    var approval = try Session.start(tmp.dir, &.{ "workflow", "release" });
    defer approval.deinit();
    try approval.expect("Continue? (y/N): ");
    try approval.answer("y\n");
    try approval.expect("Stage 'second' done");
}

test "answers that arrive together go to one question each" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data = SETTINGS });
    const gpa = std.testing.allocator;
    var result = try helpers.runZrWithStdin(gpa, tmp.dir, &.{ "run", "tell" }, "y\ny\n");
    defer result.deinit();
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "ran-deploy") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "ran-tell") != null);
}

test "the name of a stage is shown before its tasks print" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data = SETTINGS });
    const gpa = std.testing.allocator;
    var result = try helpers.runZrWithStdin(gpa, tmp.dir, &.{ "workflow", "release" }, "n\n");
    defer result.deinit();
    const name = std.mem.indexOf(u8, result.stdout, "Stage: first") orelse return error.NoStage;
    const task = std.mem.indexOf(u8, result.stdout, "ran-build") orelse return error.NoTask;
    try std.testing.expect(name < task);
}

test "watch says that it watches, and shows each result" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data = SETTINGS });
    var watch = try Session.start(tmp.dir, &.{ "watch", "build" });
    defer watch.deinit();
    try watch.expect("for changes (Ctrl+C to stop)");
    try watch.expect("ran-build");
    try watch.expect("build (");
}
