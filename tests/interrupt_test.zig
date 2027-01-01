//! What happens to the tasks when someone ends zr: with Ctrl+C, with `kill`, or by closing the
//! terminal. The tasks do it themselves here, as `$PPID` is the zr that runs them.

const std = @import("std");
const helpers = @import("helpers.zig");
const Folder = @import("folder.zig").Folder;
const Session = @import("session.zig");

const gpa = std.testing.allocator;
const io = std.testing.io;
const SIG = std.posix.SIG;

const settings =
    \\[tasks.cleans]
    \\cmd = """
    \\echo up >> log
    \\trap 'sleep 0.3; echo cleaned >> log; exit 1' HUP INT TERM
    \\kill -$SIGNAL $PPID
    \\while :; do sleep 0.02; done
    \\"""
    \\retry = { max = 3 }
    \\hooks = [
    \\  { point = "before", cmd = "echo before >> log" },
    \\  { point = "after", cmd = "echo after >> log" },
    \\]
    \\
    \\[tasks.last]
    \\cmd = "echo last >> log"
    \\deps = ["cleans"]
    \\
    \\[tasks.patient]
    \\cmd = "(sleep 0.3; kill $PPID) & exit 1"
    \\retry = { max = 1, delay = "1m" }
    \\
    \\[tasks.early]
    \\cmd = "echo task >> log"
    \\hooks = [{ point = "before", cmd = "trap '' TERM; kill $PPID; sleep 0.2" }]
    \\
    \\[tasks.family]
    \\cmd = "echo up; (sleep 1; echo late >> log) & (sleep 1; echo late >> log); echo late >> log"
    \\
    \\[tasks.stubborn]
    \\cmd = """
    \\trap 'echo no >> log' TERM
    \\echo up
    \\while :; do sleep 0.02; done
    \\"""
    \\
    \\[tasks.counts]
    \\cmd = """
    \\trap 'echo int >> log' INT
    \\echo up
    \\for i in 1 2 3 4 5 6 7 8 9; do sleep 0.1; done
    \\"""
    \\
    \\[tasks.hangup]
    \\cmd = "kill -HUP $PPID; sleep 0.2; echo went on"
    \\
;

fn start(folder: *Folder, args: []const []const u8) !Session {
    return Session.start(folder.tmp.dir, args);
}

/// The signal by which zr ends, as whoever has started it has to see it.
fn expectEnd(session: *Session, signal: SIG) !void {
    const term = try session.child.wait(io);
    try std.testing.expectEqual(std.process.Child.Term{ .signal = signal }, term);
}

test "a task can clean up before zr ends, and nothing else starts" {
    for ([_]SIG{ .HUP, .INT, .TERM }, [_][]const u8{ "HUP", "INT", "TERM" }) |signal, name| {
        var folder: Folder = try .init(&.{.{ "zr.toml", settings }});
        defer folder.deinit();
        const variable = try std.mem.concat(gpa, u8, &.{ "SIGNAL=", name });
        defer gpa.free(variable);
        var session = try start(&folder, &.{ "run", "last", "--env", variable });
        defer session.deinit();
        try expectEnd(&session, signal);
        try folder.expectFile("log", "before\nup\ncleaned\nafter\n");
    }
}

test "the wait before another try ends" {
    var folder: Folder = try .init(&.{.{ "zr.toml", settings }});
    defer folder.deinit();
    var session = try start(&folder, &.{ "run", "patient" });
    defer session.deinit();
    const before = std.Io.Timestamp.now(io, .awake);
    try expectEnd(&session, .TERM);
    try std.testing.expect(before.durationTo(.now(io, .awake)).toSeconds() < 20);
}

test "a task does not start after its `before`" {
    var folder: Folder = try .init(&.{.{ "zr.toml", settings }});
    defer folder.deinit();
    var session = try start(&folder, &.{ "run", "early" });
    defer session.deinit();
    try expectEnd(&session, .TERM);
    try folder.expectNoFile("log");
}

test "all that a task has started ends too" {
    var folder: Folder = try .init(&.{.{ "zr.toml", settings }});
    defer folder.deinit();
    var session = try start(&folder, &.{ "run", "family" });
    defer session.deinit();
    try session.expect("up\n");
    try std.posix.kill(session.child.id.?, .TERM);
    try expectEnd(&session, .TERM);
    try io.sleep(.fromMilliseconds(1300), .awake);
    try folder.expectNoFile("log");
}

test "whoever asks twice does not wait for a task" {
    var folder: Folder = try .init(&.{.{ "zr.toml", settings }});
    defer folder.deinit();
    var session = try start(&folder, &.{ "run", "stubborn" });
    defer session.deinit();
    try session.expect("up\n");
    const zr = session.child.id.?;
    // `timeout` and others send a signal to zr and to its group. That is one and not two.
    for (0..2) |_| try std.posix.kill(zr, .TERM);
    try io.sleep(.fromMilliseconds(1000), .awake);
    try folder.expectFile("log", "no\n");
    try std.posix.kill(zr, .TERM);
    try expectEnd(&session, .TERM);
}

test "what ignores a signal goes on ignoring it" {
    var folder: Folder = try .init(&.{.{ "zr.toml", settings }});
    defer folder.deinit();
    const bin = try std.Io.Dir.cwd().realPathFileAlloc(io, helpers.ZR_BIN, gpa);
    defer gpa.free(bin);
    // As nohup does.
    const script = "trap '' HUP; exec \"$0\" run hangup --quiet";
    var result = try helpers.runCommand(gpa, &.{ "sh", "-c", script, bin }, folder.path);
    defer result.deinit();
    try std.testing.expectEqualStrings("went on\n", result.stdout);
    try std.testing.expectEqual(0, result.exit_code);
}

extern "c" fn forkpty(
    terminal: *std.c.fd_t,
    name: ?[*]u8,
    settings: ?*const anyopaque,
    size: ?*const anyopaque,
) std.c.pid_t;

// Many programs do not clean up if they get it a second time.
test "a task gets Ctrl+C only from the terminal" {
    var folder: Folder = try .init(&.{.{ "zr.toml", settings }});
    defer folder.deinit();
    const bin = try std.Io.Dir.cwd().realPathFileAlloc(io, helpers.ZR_BIN, gpa);
    defer gpa.free(bin);
    const home = try std.fmt.allocPrintSentinel(gpa, "HOME={s}", .{folder.path}, 0);
    defer gpa.free(home);
    const args = [_:null]?[*:0]const u8{ bin, "run", "counts" };
    const env = [_:null]?[*:0]const u8{ home, "PATH=/usr/bin:/bin" };
    var terminal: std.c.fd_t = undefined;
    const zr = forkpty(&terminal, null, null, null);
    if (zr == 0) {
        _ = std.c.chdir(folder.path);
        _ = std.c.execve(bin, &args, &env);
        std.c._exit(1);
    }
    try std.testing.expect(zr > 0);
    defer _ = std.c.close(terminal);
    var shown: [1000]u8 = undefined;
    var used: usize = 0;
    // Until nobody has the other end of the terminal any more.
    while (std.posix.read(terminal, shown[used..]) catch null) |count| {
        if (count == 0) break;
        const had = std.mem.find(u8, shown[0..used], "up") != null;
        used += count;
        const has = std.mem.find(u8, shown[0..used], "up") != null;
        if (has and !had) try std.testing.expectEqual(1, std.c.write(terminal, "\x03", 1));
    }
    var status: c_int = undefined;
    try std.testing.expectEqual(zr, std.c.waitpid(zr, &status, 0));
    const end: u32 = @bitCast(status);
    try std.testing.expectEqual(SIG.INT, std.c.W.TERMSIG(end));
    try folder.expectFile("log", "int\n");
}
