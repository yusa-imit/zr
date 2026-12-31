//! `zr list`: which tasks it shows, in which order, and what of them. And `zr graph` in levels.

const std = @import("std");
const Folder = @import("folder.zig").Folder;

const Text = []const u8;
const Texts = []const Text;

const SETTINGS =
    \\include = ["more/shared.toml"]
    \\
    \\[tasks.build]
    \\cmd = "make"
    \\description = "Build it"
    \\tags = ["ci", "fast"]
    \\aliases = ["b", "mk"]
    \\sources = ["src/a.c"]
    \\generates = ["a.out"]
    \\
    \\[tasks.test]
    \\cmd = "pytest -q"
    \\tags = ["ci"]
    \\deps = ["build"]
    \\priority = 5
    \\
    \\[tasks.deploy]
    \\cmd = "ship docker"
    \\description = "To the servers"
    \\tags = ["ops"]
    \\deps = ["build", "test"]
    \\deps_serial = ["lint", "clean", "db.up"]
    \\params = [{ name = "stage", default = "dev" }, { name = "region" }]
    \\examples = ["zr run deploy stage=live", "zr run deploy"]
    \\outputs = { url = "string", id = "number", who = "string" }
    \\
    \\[tasks.lint]
    \\cmd = "lint ."
    \\sources = ["src/a.c"]
    \\generates = ["nowhere"]
    \\
    \\[tasks.clean]
    \\cmd = "rm -rf out"
    \\internal = true
    \\
    \\[tasks.db]
    \\cwd = "sub"
    \\timeout = "30s"
    \\env = { A = "1", B = "2" }
    \\
    \\[tasks.db.up]
    \\cmd = "start"
    \\sources = ["in"]
    \\generates = ["out"]
    \\
    \\[tasks.db.down]
    \\cmd = "stop"
    \\tags = ["ops", "ci"]
    \\
    \\[workflows.release]
    \\description = "All of it"
    \\[[workflows.release.stages]]
    \\name = "one"
    \\tasks = ["build"]
    \\[[workflows.release.stages]]
    \\name = "two"
    \\tasks = ["deploy"]
    \\
    \\[workflows.nightly]
    \\[[workflows.nightly.stages]]
    \\name = "one"
    \\tasks = ["test"]
    \\
    \\[profiles.quick]
    \\env = { X = "1" }
    \\
    \\[profiles.dev]
    \\env = { X = "2" }
    \\
;

const SHARED =
    \\[tasks.shared]
    \\cmd = "echo shared"
    \\description = "From elsewhere"
    \\
;

/// When, which tasks, how it ended, for how many ms, how many tasks, and at the end the tags.
const HISTORY =
    "100\tbuild\tok\t1000\t1\t0\t0\t0\t\t\n" ++
    "101\ttest\tfail\t250\t1\t1\t0\t0\t\t\n" ++
    "102\tbuild\tok\t3000\t1\t0\t0\t0\t\t\n" ++
    "103\tdeploy\tok\t90000\t3\t0\t0\t0\tlive,eu\tstage=live\n" ++
    "104\ttest\tok\t750\t1\t0\t0\t0\tnightly\t\n" ++
    "105\ttest\tok\t500\t1\t0\t0\t0\t\t\n" ++
    "106\tgone\tok\t5\t1\t0\t0\t0\t\t\n" ++
    "107\tlint\tok\t40\t1\t0\t0\t0\t\t\n" ++
    "108\tclean\tok\t7\t1\t0\t0\t0\t\t\n";

const WORKFLOWS =
    \\
    \\Workflows:
    \\  → nightly              (1 stages)
    \\  → release              All of it (2 stages)
    \\
;

const BUILD = "  [b] → build                Build it [aliases: b, mk]" ++
    "  [~2.0s (avg), 1.0-3.0s range]\n";
const CLEAN = "  [c] → clean                (internal)  [~7ms (avg), 7-7ms range]\n";
const DEPLOY = "  [de] → deploy               (stage=dev, region) To the servers" ++
    "  [~1.5m (avg), 1.5-1.5m range]\n";
const DOWN = "  [db.d] → db.down\n";
const LINT = "  [l] → lint                  [~40ms (avg), 40-40ms range]\n";
const SHARED_TASK = "  [s] → shared               From elsewhere\n";
const TEST = "  [t] → test                 [p:5]  [~500ms (avg), 250-750ms range]\n";
const UP = "  [db.u] → db.up\n";

const Case = struct { Texts, Text };

fn makeFolder() !Folder {
    var folder: Folder = try .init(&.{
        .{ "zr.toml", SETTINGS },
        .{ "more/shared.toml", SHARED },
        .{ ".zr_history", HISTORY },
        .{ "src/a.c", "" },
        .{ "sub/in", "" },
    });
    errdefer folder.deinit();
    try folder.makeFileAt("src/a.c", 1000);
    try folder.makeFileAt("a.out", 1001);
    try folder.makeFileAt("sub/in", 1000);
    try folder.makeFileAt("sub/out", 1001);
    return folder;
}

test "which tasks, and in which order" {
    const all = BUILD ++ DOWN ++ UP ++ DEPLOY ++ LINT ++ SHARED_TASK ++ TEST;
    const with_workflows = [_]Case{
        .{ &.{}, all },
        .{ &.{"--all"}, BUILD ++ CLEAN ++ DOWN ++ UP ++ DEPLOY ++ LINT ++ SHARED_TASK ++ TEST },
        .{ &.{"--tags=ci"}, BUILD ++ DOWN ++ TEST },
        .{ &.{"--tags=ci, fast"}, BUILD },
        .{ &.{"--tags=nobody"}, "" },
        .{ &.{"--exclude-tags=fast,ops"}, UP ++ LINT ++ SHARED_TASK ++ TEST },
        .{ &.{ "--tags=ci", "--exclude-tags=ops" }, BUILD ++ TEST },
        // In the name, the description and the command, also if there is a description
        .{ &.{"--search=db"}, DOWN ++ UP },
        .{ &.{"--search=server"}, DEPLOY },
        .{ &.{"--search=docker"}, DEPLOY },
        .{ &.{"--search=pytest"}, TEST },
        // Those that ran last, or most often. Tasks that are not shown are not counted
        .{ &.{"--recent"}, LINT ++ TEST ++ DEPLOY ++ BUILD },
        .{ &.{"--recent=2"}, LINT ++ TEST },
        .{ &.{ "--recent=2", "--all" }, CLEAN ++ LINT },
        .{ &.{ "--recent=1", "--tags=ci" }, TEST },
        .{ &.{"--frequent"}, TEST ++ BUILD ++ DEPLOY ++ LINT },
        .{ &.{"--frequent=1"}, TEST },
        .{ &.{"--slow=2000"}, BUILD ++ DEPLOY },
        .{ &.{"--slow"}, DEPLOY },
        .{ &.{"--sort=name"}, all },
        .{ &.{ "--sort", "freq" }, TEST ++ BUILD ++ DEPLOY ++ LINT ++ DOWN ++ UP ++ SHARED_TASK },
        .{ &.{"--sort=time"}, DEPLOY ++ BUILD ++ TEST ++ LINT ++ DOWN ++ UP ++ SHARED_TASK },
        .{ &.{"--sort=recent"}, LINT ++ TEST ++ DEPLOY ++ BUILD ++ DOWN ++ UP ++ SHARED_TASK },
        .{ &.{"--sort=priority"}, TEST ++ BUILD ++ DOWN ++ UP ++ DEPLOY ++ LINT ++ SHARED_TASK },
        .{ &.{ "--recent=3", "--sort=name" }, DEPLOY ++ LINT ++ TEST },
        // What the tasks of a group have in common
        .{
            &.{"--group=db"},
            "  → db                   (group)  cwd: sub  timeout: 30s  env: 2 var(s)\n" ++
                DOWN ++ UP,
        },
        .{ &.{"--group=d"}, "" },
    };
    var folder = try makeFolder();
    defer folder.deinit();
    for (with_workflows) |case| {
        const args, const tasks = case;
        try expectList(&folder, args, tasks, WORKFLOWS);
    }
    // Workflows too have to fit a pattern
    const with_pattern = [_]Case{
        .{ &.{"b"}, BUILD ++ DOWN ++ UP },
        .{ &.{"nothing"}, "" },
        .{ &.{ "biuld", "--fuzzy" }, BUILD },
        // The name that is most like it is the first
        .{ &.{ "lest", "--fuzzy" }, TEST ++ LINT },
        .{ &.{ "lest", "--fuzzy", "--sort=name" }, LINT ++ TEST },
    };
    for (with_pattern) |case| {
        const args, const tasks = case;
        try expectList(&folder, args, tasks, "");
    }
    try expectList(&folder, &.{"night"}, "", "\nWorkflows:\n  → nightly              (1 stages)\n");
}

fn expectList(folder: *Folder, args: Texts, tasks: Text, workflows: Text) !void {
    const gpa = std.testing.allocator;
    errdefer std.debug.print("zr list {f}\n", .{std.json.fmt(args, .{})});
    const all_args = try std.mem.concat(gpa, Text, &.{ &.{"list"}, args });
    defer gpa.free(all_args);
    const stdout = try std.mem.concat(gpa, u8, &.{ "Tasks:\n", tasks, workflows });
    defer gpa.free(stdout);
    try folder.expect(all_args, 0, stdout, "");
}

test "what is shown of a task" {
    var folder = try makeFolder();
    defer folder.deinit();
    // The files of a task are in its own folder
    try expectList(&folder, &.{ "--status", "--exclude-tags=ops,fast" },
        \\  ✓ [db.u] → db.up
        \\  ✗ [l] → lint                  [~40ms (avg), 40-40ms range]
        \\  ? [s] → shared               From elsewhere
        \\  ? [t] → test                 [p:5]  [~500ms (avg), 250-750ms range]
        \\
    , WORKFLOWS);
    try expectList(&folder, &.{ "--source", "--search=sh" }, DEPLOY ++
        \\  [s] → shared               [shared.toml] From elsewhere
        \\
    , WORKFLOWS);
    // Those of the last run, and not of the one before
    try expectList(&folder, &.{ "--last-run-tags", "--tags=ops" }, DOWN ++
        DEPLOY[0 .. DEPLOY.len - 1] ++ " +live +eu\n", WORKFLOWS);
    try expectList(&folder, &.{ "--last-run-tags", "test" }, TEST, "");
    try folder.expect(&.{ "list", "--verbose", "--tags=ops" }, 0, "[verbose mode]\nTasks:\n" ++
        DOWN ++ DEPLOY ++
        \\
        \\      Params: stage=dev, region
        \\      Examples: zr run deploy stage=live (+1 more)
        \\      Depends on: build, test (+3 more)
        \\      Outputs: id, url (+1 more)
        \\
    ++ WORKFLOWS, "");
    const deploy = DEPLOY[2 .. DEPLOY.len - 1] ++ " +live +eu\n";
    try folder.expect(&.{ "list", "--group-by-tags", "--last-run-tags", "--status" }, 0,
        \\Tasks (grouped by tags):
        \\
        \\  [ci]
        \\
    ++ "    ✓ " ++ BUILD[2..] ++ "    ? " ++ DOWN[2..] ++ "    ? " ++ TEST[2..] ++
        \\
        \\  [fast]
        \\
    ++ "    ✓ " ++ BUILD[2..] ++
        \\
        \\  [ops]
        \\
    ++ "    ? " ++ DOWN[2..] ++ "    ? " ++ deploy ++
        \\
        \\  [untagged]
        \\
    ++ "    ✓ " ++ UP[2..] ++ "    ✗ " ++ LINT[2..] ++ "    ? " ++ SHARED_TASK[2..] ++
        WORKFLOWS, "");
}

test "as JSON" {
    const build =
        \\{"name":"build","cmd":"make","description":"Build it","internal":false,"silent":false,
    ++
        \\"priority":0,"source_file":null,"aliases":["b","mk"],"tags":["ci","fast"],"deps_count":0,
    ++
        \\"estimate":{"avg_ms":2000,"min_ms":1000,"max_ms":3000,
    ++
        \\"p50_ms":2000,"p90_ms":2800,"p99_ms":2980}}
    ;
    const shared =
        \\{"name":"shared","cmd":"echo shared","description":"From elsewhere","internal":false,
    ++
        \\"silent":false,"priority":0,"source_file":"shared.toml","aliases":[],"tags":[],
    ++
        \\"deps_count":0,"estimate":null}
    ;
    const workflows =
        \\{"name":"nightly","description":null,"stages":1},
    ++
        \\{"name":"release","description":"All of it","stages":2}
    ;
    const cases = [_]struct { Texts, Text, Text }{
        .{ &.{ "list", "--json", "--search=ma" }, build, workflows },
        .{ &.{ "list", "--format=json", "sha" }, shared, "" },
        .{ &.{ "--format=json", "list", "--search=ake", "--tree" }, build, workflows },
        .{ &.{ "list", "--json", "nothing" }, "", "" },
        // The options that choose and sort count here too
        .{
            &.{ "list", "--json", "--exclude-tags=ops,ci", "--sort=time", "--search=e" },
            shared,
            workflows,
        },
        .{ &.{ "list", "--json", "--frequent", "--slow=1000", "--tags=fast" }, build, workflows },
        .{ &.{ "list", "--json", "--recent=1", "--tags=fast" }, build, workflows },
        .{ &.{ "list", "--json", "--recent=9", "sha" }, "", "" },
    };
    var folder = try makeFolder();
    defer folder.deinit();
    for (cases) |case| {
        const args, const tasks, const flows = case;
        errdefer std.debug.print("zr {f}\n", .{std.json.fmt(args, .{})});
        const gpa = std.testing.allocator;
        const json = "{{\"tasks\":[{s}],\"workflows\":[{s}]}}\n";
        const stdout = try std.fmt.allocPrint(gpa, json, .{ tasks, flows });
        defer gpa.free(stdout);
        try folder.expect(args, 0, stdout, "");
    }
}

test "other things than a list of tasks" {
    var folder = try makeFolder();
    defer folder.deinit();
    try folder.expect(&.{ "list", "--profiles" }, 0, "dev\nquick\n", "");
    try folder.expect(&.{ "list", "--members" }, 0, "", "");
    try folder.expect(&.{ "list", "--show-env", "nothing" }, 1, "Tasks:\n",
        \\✗ No tasks found to show environment for
        \\
        \\  Hint: Use filters to select a specific task
        \\
    );
    try folder.expect(&.{ "list", "--sort=size" }, 1, "",
        \\✗ list: wrong value --sort=size
        \\
        \\  Hint: name, freq, time, recent or priority
        \\
    );
}

test "how tasks depend on each other" {
    var folder = try makeFolder();
    defer folder.deinit();
    const tree =
        \\Task Dependency Graph
        \\
        \\├── build
        \\│   ├── deploy
        \\│   └── test
        \\│       └── deploy (see above)
        \\├── clean
        \\│   └── deploy (see above)
        \\├── db.down
        \\├── db.up
        \\│   └── deploy (see above)
        \\├── lint
        \\│   └── deploy (see above)
        \\└── shared
        \\
        \\
    ;
    try folder.expect(&.{ "list", "--tree" }, 0, tree, "");
    try folder.expect(&.{ "graph", "--ascii" }, 0, tree, "");
    try folder.expect(&.{"graph"}, 0,
        \\Dependency Graph:
        \\
        \\  Level 0:
        \\    → build
        \\    → clean
        \\    → db.down
        \\    → db.up
        \\    → lint
        \\    → shared
        \\  Level 1:
        \\    → test -> [build]
        \\  Level 2:
        \\    → deploy -> [build, test]
        \\
    , "");
    const first =
        \\{"index":0,"tasks":[{"name":"build","deps":[]},{"name":"clean","deps":[]},
    ++
        \\{"name":"db.down","deps":[]},{"name":"db.up","deps":[]},
    ++
        \\{"name":"lint","deps":[]},{"name":"shared","deps":[]}]}
    ;
    const others =
        \\{"index":1,"tasks":[{"name":"test","deps":["build"]}]},
    ++
        \\{"index":2,"tasks":[{"name":"deploy","deps":["build","test"]}]}
    ;
    const levels = "{\"levels\":[" ++ first ++ "," ++ others ++ "]}\n";
    try folder.expect(&.{ "--format=json", "graph" }, 0, levels, "");
}

test "the short name is one that zr run takes for the task" {
    var folder: Folder = try .init(&.{.{
        "zr.toml",
        \\[tasks.start]
        \\cmd = "echo start"
        \\
        \\[tasks.stop]
        \\cmd = "echo stop"
        \\aliases = ["sta", "halt"]
        \\
        \\[tasks.stopped]
        \\cmd = "echo stopped"
        \\
    }});
    defer folder.deinit();
    try folder.expect(&.{"list"}, 0,
        \\Tasks:
        \\  [star] → start
        \\  → stop                 [aliases: sta, halt]
        \\  [stopp] → stopped
        \\
    , "");
    try folder.expectOutput(&.{ "run", "star" }, "start\n");
    try folder.expectOutput(&.{ "run", "stop" }, "stop\n");
    try folder.expectOutput(&.{ "run", "stopp" }, "stopped\n");
}

test "without tasks, without a file and with a circle" {
    var folder: Folder = try .init(&.{
        .{ "zr.toml", "[vars]\nx = \"1\"\n" },
        .{ "circle.toml", "[tasks.a]\ndeps = [\"b\"]\n\n[tasks.b]\ndeps = [\"a\"]\n" },
    });
    defer folder.deinit();
    try folder.expect(&.{"list"}, 0, "Tasks:\n", "");
    try folder.expect(&.{ "list", "--json" }, 0, "{\"tasks\":[],\"workflows\":[]}\n", "");
    try folder.expect(&.{ "list", "--profiles" }, 0, "", "");
    try folder.expect(&.{ "list", "--tree" }, 0, "No tasks defined.\n", "");
    try folder.expect(&.{"graph"}, 0, "Dependency Graph:\n\n", "");
    const missing =
        \\✗ Config: none.toml not found
        \\
        \\  Hint: Run 'zr init' to create a new configuration file
        \\
    ;
    for ([_]Text{ "list", "graph" }) |command| {
        try folder.expect(&.{ "--config", "none.toml", command }, 1, "", missing);
    }
    try folder.expect(&.{ "--config", "circle.toml", "list" }, 0, "Tasks:\n  → a\n  → b\n", "");
    const cases = [_]struct { Texts, Text }{
        .{ &.{ "--config", "circle.toml", "list", "--tree" }, "list" },
        .{ &.{ "--config", "circle.toml", "graph" }, "graph" },
        .{ &.{ "--config", "circle.toml", "graph", "--ascii" }, "graph" },
    };
    inline for (cases) |case| {
        try folder.expect(case[0], 1, "", "✗ " ++ case[1] ++
            \\: circular dependency: b → a → b
            \\
            \\  Hint: Take one of these dependencies out
            \\
        );
    }
}
