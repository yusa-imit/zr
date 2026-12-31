//! What `zr run` says about its tasks: a line for each, `--summary`, `--format json` and `--junit`.

const std = @import("std");
const helpers = @import("helpers.zig");

const gpa = std.testing.allocator;
const io = std.testing.io;

const SETTINGS =
    \\[tasks.off]
    \\cmd = "echo off"
    \\condition = 'env.NONE == "1"'
    \\
    \\[tasks.over]
    \\cmd = "echo over"
    \\skip_if = 'env.NONE != "1"'
    \\
    \\[tasks.ask]
    \\cmd = "echo ask"
    \\confirm = true
    \\
    \\[tasks.made]
    \\cmd = "echo made > made"
    \\sources = ["zr.toml"]
    \\generates = ["made"]
    \\
    \\[tasks.kept]
    \\cmd = "echo kept"
    \\cache = true
    \\sources = ["zr.toml"]
    \\
    \\[tasks.all]
    \\cmd = "echo all"
    \\deps_serial = ["off", "over", "ask", "made", "kept"]
    \\
    \\[tasks."bad<1>"]
    \\cmd = "exit 3"
    \\
    \\[tasks.after]
    \\cmd = "echo after"
    \\deps = ["bad<1>"]
    \\
;

const Project = struct {
    tmp: std.testing.TmpDir,

    fn init() !Project {
        const tmp = std.testing.tmpDir(.{});
        try tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data = SETTINGS });
        return .{ .tmp = tmp };
    }

    /// Runs zr, and compares both outputs, with N for each number of milliseconds.
    fn expect(
        self: *Project,
        args: []const []const u8,
        stdout: []const u8,
        stderr: []const u8,
    ) !void {
        const path = try self.tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(path);
        var result = try helpers.runZr(gpa, args, path);
        defer result.deinit();
        errdefer std.debug.print("{s}\n{s}\n", .{ result.stdout, result.stderr });
        try expectTimeless(stdout, result.stdout);
        try expectTimeless(stderr, result.stderr);
    }
};

fn expectTimeless(expected: []const u8, text: []const u8) !void {
    const copy = try gpa.dupe(u8, text);
    defer gpa.free(copy);
    var len: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const start = i;
        while (i < text.len and std.ascii.isDigit(text[i])) i += 1;
        const before = text[0..start];
        const is_time = i > start and (std.mem.startsWith(u8, text[i..], "ms") or
            std.mem.endsWith(u8, before, "_ms\":") or std.mem.endsWith(u8, before, "time=\"0."));
        if (is_time) {
            copy[len] = 'N';
            len += 1;
            continue;
        }
        if (i == start) i += 1;
        @memcpy(copy[len..][0 .. i - start], text[start..i]);
        len += i - start;
    }
    try std.testing.expectEqualStrings(expected, copy[0..len]);
}

const NO_YES = "⚠ run: 'ask' is left out, because it needs a yes\n\n  Hint: --yes\n";

test "run report: why a task did not run" {
    var project: Project = try .init();
    defer project.tmp.cleanup();
    const args = [_][]const u8{ "run", "all", "--non-interactive" };
    try project.expect(&args,
        \\kept
        \\all
        \\- off (its condition is false)
        \\- over (its skip_if is true)
        \\- ask (left out)
        \\✓ made (Nms)
        \\✓ kept (Nms)
        \\✓ all (Nms)
        \\6 tasks  v 3 passed  - 3 skipped  (Nms)
        \\
    , NO_YES);
    try project.expect(&.{ "run", "all", "--non-interactive", "--skip=off" },
        \\kept
        \\all
        \\- off (left out)
        \\- over (its skip_if is true)
        \\- ask (left out)
        \\- made (up to date)
        \\- kept (from the cache)
        \\✓ all (Nms)
        \\6 tasks  v 1 passed  - 5 skipped  (Nms)
        \\
    , NO_YES);
    // One alone says it too.
    try project.expect(&.{ "run", "made" }, "- made (up to date)\n", "");
    try project.expect(&.{ "run", "made", "--quiet" }, "", "");
}

test "run report: --summary" {
    var project: Project = try .init();
    defer project.tmp.cleanup();
    try project.expect(&.{ "run", "after,off", "--summary" },
        \\Running 2 task(s):
        \\  - after
        \\  - off
        \\
        \\- off (its condition is false)
        \\3 tasks  x 1 failed  - 2 skipped  (Nms)
        \\Run Summary
        \\  ✗ bad<1>  exit: 3
        \\  ✗ after   not run, because a task that it needs has failed
        \\  - off     its condition is false
        \\
    ,
        \\✗ bad<1> (exit: 3)
        \\✗ after (not run, because a task that it needs has failed)
        \\
    );
}

test "run report: JSON and XML" {
    var project: Project = try .init();
    defer project.tmp.cleanup();
    try project.expect(&.{ "run", "after,off", "--json", "--junit=out.xml", "--jobs=1" },
        \\{"success":false,"elapsed_ms":N,"tasks":[
    ++
        \\{"name":"bad<1>","success":false,"exit_code":3,"duration_ms":N,"skipped":false},
    ++
        \\{"name":"after","success":false,"exit_code":1,"duration_ms":N,"skipped":true,
    ++
        \\"reason":"not run, because a task that it needs has failed"},
    ++
        \\{"name":"off","success":true,"exit_code":0,"duration_ms":N,"skipped":true,
    ++
        \\"reason":"its condition is false"}]}
        \\
    , "");
    const xml = try project.tmp.dir.readFileAlloc(io, "out.xml", gpa, .limited(10_000));
    defer gpa.free(xml);
    const suite = "tests=\"3\" failures=\"1\" errors=\"0\" skipped=\"2\" time=\"0.N\">\n";
    try expectTimeless("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n" ++
        "<testsuites name=\"zr\" " ++ suite ++
        "  <testsuite name=\"after,off\" " ++ suite ++
        "    <testcase name=\"bad&lt;1&gt;\" classname=\"zr.task\" time=\"0.N\">\n" ++
        "      <failure message=\"exit: 3\" type=\"ExecutionFailure\"/>\n    </testcase>\n" ++
        "    <testcase name=\"after\" classname=\"zr.task\" time=\"0.N\">\n" ++
        "      <skipped message=\"not run, because a task that it needs has failed\"/>\n" ++
        "    </testcase>\n" ++
        "    <testcase name=\"off\" classname=\"zr.task\" time=\"0.N\">\n" ++
        "      <skipped message=\"its condition is false\"/>\n" ++
        "    </testcase>\n  </testsuite>\n</testsuites>\n", xml);
}
