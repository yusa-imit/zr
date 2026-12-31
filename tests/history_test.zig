//! `zr history`: what has run in a project, and what zr keeps of it in `.zr_history`.

const std = @import("std");
const Folder = @import("folder.zig").Folder;

const gpa = std.testing.allocator;
const io = std.testing.io;

const Text = []const u8;
const Texts = []const Text;

const EMPTY = "No history yet. Run a task with 'zr run <task>'.\n";

test "the last runs, how long ago they were, and what was given to them" {
    var folder: Folder = try .init(&.{.{ "zr.toml", "" }});
    defer folder.deinit();
    const now = std.Io.Timestamp.now(io, .real).toSeconds();
    const ages = [_]i64{ 15 * DAY, 3 * DAY + 60, 5 * 3600 + 60, 5 * 60 + 20, 50, 1 };
    var history: std.ArrayList(u8) = .empty;
    defer history.deinit(gpa);
    for (ages, [_]Text{
        "build\tok\t1000\t1\t0\t0\t0\t\t",
        "test\tfail\t250\t2\t1\t0\t0\tlive,eu\t",
        "test\tok\t750\t2\t0\t0\t0\tnightly\tstage=live,note=a%2Cb",
        "build,test\tok\t3000\t3\t0\t0\t0\t\t",
        // From an old zr
        "build\tok\t2000\t1",
        "build\tok\t3000\t1\t0\t0\t0\teu\t",
    }) |age, rest| {
        // What is no run is left out
        try history.print(gpa, "{d}\t{s}\nsoon\t{s}\n\n", .{ now - age, rest, rest });
    }
    const file: std.Io.Dir.WriteFileOptions = .{ .sub_path = ".zr_history", .data = history.items };
    try folder.tmp.dir.writeFile(io, file);

    const first = "✓  → build                 1000ms  (1 task(s))  2w ago\n";
    const failed = "✗  → test                  250ms  (2 task(s))  3d ago  [live,eu]\n";
    const nightly = "✓  → test                  750ms  (2 task(s))  5h ago" ++
        "  [nightly]  (stage=live,note=a%2Cb)\n";
    const both = "✓  → build,test            3000ms  (3 task(s))  5m ago\n";
    const old = "✓  → build                 2000ms  (1 task(s))  just now\n";
    const last = "✓  → build                 3000ms  (1 task(s))  just now  [eu]\n";
    const cases = [_]struct { Texts, Text }{
        .{ &.{"history"}, first ++ failed ++ nightly ++ both ++ old ++ last },
        .{ &.{ "history", "--limit=2" }, old ++ last },
        .{ &.{ "history", "--limit", "1" }, last },
        .{ &.{ "history", "--tag=eu" }, failed ++ last },
        .{ &.{ "history", "--tag=eu", "--limit=1" }, last },
        .{ &.{ "history", "--limit=1", "--tag=live" }, failed },
    };
    for (cases) |case| {
        const args, const runs = case;
        errdefer std.debug.print("zr {f}\n", .{std.json.fmt(args, .{})});
        const stdout = try std.mem.concat(gpa, u8, &.{ "Recent Runs:\n\n", runs });
        defer gpa.free(stdout);
        try folder.expect(args, 0, stdout, "");
    }
    try folder.expect(&.{ "history", "--limit=0" }, 0, "No such runs.\n", "");
    try folder.expect(&.{ "history", "--tag=e" }, 0, "No such runs.\n", "");
}

const DAY = 24 * 3600;

test "as JSON" {
    var folder: Folder = try .init(&.{ .{ "zr.toml", "" }, .{
        ".zr_history",
        "100\ttest\tfail\t250\t2\t1\t0\t0\tlive,eu\t\n" ++
            "101\ttest\tok\t750\t2\t0\t0\t0\t\tstage=live,note=a%2Cb\n",
    } });
    defer folder.deinit();
    const first =
        \\{"task":"test","success":false,"duration_ms":250,"task_count":2,"timestamp":100,
    ++
        \\"tags":["live","eu"]}
    ;
    const second =
        \\{"task":"test","success":true,"duration_ms":750,"task_count":2,"timestamp":101,
    ++
        \\"tags":[],"params":"stage=live,note=a%2Cb"}
    ;
    const both = "{\"runs\":[" ++ first ++ "," ++ second ++ "]}\n";
    try folder.expect(&.{ "history", "--json" }, 0, both, "");
    try folder.expect(&.{ "--format=json", "history" }, 0, both, "");
    const one = "{\"runs\":[" ++ first ++ "]}\n";
    try folder.expect(&.{ "history", "--json", "--tag=eu" }, 0, one, "");
    try folder.expect(&.{ "history", "--json", "--tag=i" }, 0, "{\"runs\":[]}\n", "");
}

test "how often each task has run, and how long it took" {
    var folder: Folder = try .init(&.{ .{ "zr.toml", "" }, .{
        ".zr_history",
        "100\ttest\tok\t200\t1\t0\t0\t0\tci\t\n" ++
            "101\tbuild\tok\t1000\t1\t0\t0\t0\t\t\n" ++
            "102\ttest\tfail\t100\t1\t0\t0\t0\t\t\n" ++
            "103\ttest\tok\t300\t1\t0\t0\t0\tci\t\n",
    } });
    defer folder.deinit();
    const head =
        \\
        \\
        \\  Task                   Runs  Success      Avg      P90      P99
        \\  --------------------  -----  -------  -------  -------  -------
        \\
    ;
    const all = "Task Statistics (4 total runs)" ++ head ++
        \\  build                     1     100%   1000ms   1000ms   1000ms
        \\  test                      3      66%    200ms    280ms    298ms
        \\
    ;
    try folder.expect(&.{ "history", "stats" }, 0, all, "");
    const with_tag = "Task Statistics (2 total runs)" ++ head ++
        \\  test                      2     100%    250ms    290ms    299ms
        \\
    ;
    try folder.expect(&.{ "history", "stats", "--tag=ci" }, 0, with_tag, "");
    try folder.expect(&.{ "history", "stats", "--json", "--limit=2" }, 0,
        \\{"tasks":[{"task":"test","runs":2,"successful_runs":1,"times":{"avg_ms":200,
    ++
        \\"min_ms":100,"max_ms":300,"p50_ms":200,"p90_ms":280,"p99_ms":298}}]}
    ++ "\n", "");
}

test "what a run writes down, and clear" {
    var folder: Folder = try .init(&.{.{
        "zr.toml",
        \\[tasks.good]
        \\cmd = "echo $1"
        \\
        \\[tasks.bad]
        \\cmd = "exit 3"
        \\deps = ["good"]
        \\
    }});
    defer folder.deinit();
    try folder.expect(&.{"history"}, 0, EMPTY, "");
    try folder.expect(&.{ "history", "--json" }, 0, "{\"runs\":[]}\n", "");
    try folder.expect(&.{ "history", "stats" }, 0, EMPTY, "");
    try folder.expect(&.{ "history", "clear" }, 0, "No history to clear.\n", "");
    for ([_]Text{ "good", "bad" }) |name| {
        var result = try @import("helpers.zig").runZr(gpa, &.{ "run", name }, folder.path);
        result.deinit();
    }
    const text = try folder.tmp.dir.readFileAlloc(io, ".zr_history", gpa, .limited(1000));
    defer gpa.free(text);
    var lines = std.mem.splitScalar(u8, text, '\n');
    for ([_][5]Text{
        .{ "good", "ok", "1", "0", "" },
        .{ "bad", "fail", "2", "0", "" },
    }) |expected| {
        errdefer std.debug.print("{s}\n", .{text});
        var parts = std.mem.splitScalar(u8, lines.next().?, '\t');
        _ = try std.fmt.parseInt(i64, parts.next().?, 10);
        try std.testing.expectEqualStrings(expected[0], parts.next().?);
        try std.testing.expectEqualStrings(expected[1], parts.next().?);
        _ = try std.fmt.parseInt(u64, parts.next().?, 10);
        try std.testing.expectEqualStrings(expected[2], parts.next().?);
        try std.testing.expectEqualStrings(expected[3], parts.next().?);
    }
    try folder.expect(&.{ "history", "clear" }, 0, "✓ History cleared.\n", "");
    try folder.expectNoFile(".zr_history");
}

test "a history that has grown for years" {
    // More than the 10 MiB that zr once refused to read
    const line = "100\ta\tok\t1000\t1\t0\t0\t0\t\t\n";
    const history = try gpa.alloc(u8, line.len * 450_000);
    defer gpa.free(history);
    for (0..450_000) |index| @memcpy(history[index * line.len ..][0..line.len], line);
    var folder: Folder = try .init(&.{
        .{ "zr.toml", "[tasks.a]\ncmd = \"echo again\"\n" },
        .{ ".zr_history", history },
    });
    defer folder.deinit();
    try folder.expect(&.{"list"}, 0,
        \\Tasks:
        \\  → a                     [~1.0s (avg), 1.0-1.0s range]
        \\
    , "");
    try folder.expect(&.{ "history", "--limit=1", "--json" }, 0,
        \\{"runs":[{"task":"a","success":true,"duration_ms":1000,"task_count":1,
    ++
        \\"timestamp":100,"tags":[]}]}
    ++ "\n", "");
    try folder.expectOutput(&.{"!!"}, "→ Re-running: a\nagain\n");
}

test "what is no command" {
    var folder: Folder = try .init(&.{.{ "zr.toml", "" }});
    defer folder.deinit();
    try folder.expect(&.{ "history", "nonsense" }, 1, "",
        \\✗ history: unexpected argument 'nonsense'
        \\
        \\  Hint: zr history --help
        \\
    );
}
