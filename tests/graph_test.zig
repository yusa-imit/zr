//! `zr graph`: what needs what, of tasks and of the members of a workspace.

const std = @import("std");
const Folder = @import("folder.zig").Folder;
const helpers = @import("helpers.zig");

const gpa = std.testing.allocator;
const Text = []const u8;
const Texts = []const Text;

const TASKS =
    \\[tasks.build]
    \\cmd = "make"
    \\description = "Build \"all\" of it"
    \\
    \\[tasks.build-fast]
    \\cmd = "make -j"
    \\
    \\[tasks.build_fast]
    \\cmd = "make -j"
    \\
    \\[tasks."db.up"]
    \\cmd = "up"
    \\cwd = "db"
    \\tags = ["slow"]
    \\timeout = "2s"
    \\
    \\[tasks.test]
    \\cmd = "make test"
    \\deps = ["build"]
    \\env = { TOKEN = "s3cret", KEY = "s3cret", GREETING = "say \"hi\"" }
    \\secrets = ["TOKEN"]
    \\redact = ["KEY"]
    \\
    \\[tasks.deploy]
    \\cmd = "true"
    \\deps = ["test"]
    \\deps_serial = ["build-fast"]
    \\deps_if = [{ task = "db.up", condition = "env.ZR_GRAPH == \"1\"" }]
    \\deps_optional = ["build_fast", "smoke"]
    \\
;

const Case = struct { args: Texts, code: u8 = 0, stdout: Text = "", stderr: Text = "" };

fn expectAll(folder: *Folder, cases: []const Case) !void {
    for (cases) |case| {
        errdefer std.debug.print("zr {f}\n", .{std.json.fmt(case.args, .{})});
        try folder.expect(case.args, case.code, case.stdout, case.stderr);
    }
}

test "tasks, as text and in the formats of other tools" {
    var folder: Folder = try .init(&.{.{ "zr.toml", TASKS }});
    defer folder.deinit();
    const tree =
        \\Dependency Graph:
        \\
        \\├── build
        \\│   └── test
        \\│       └── deploy
        \\├── build-fast
        \\│   └── deploy (see above)
        \\├── build_fast
        \\│   └── deploy (see above)
        \\└── db.up
        \\
    ;
    try expectAll(&folder, &.{
        .{ .args = &.{"graph"}, .stdout =
        \\Dependency Graph:
        \\
        \\  Level 0:
        \\    → build
        \\    → build-fast
        \\    → build_fast
        \\    → db.up
        \\  Level 1:
        \\    → test -> [build]
        \\  Level 2:
        \\    → deploy -> [test, build-fast (serial), db.up (if: env.ZR_GRAPH == "1"),
        ++ " build_fast (optional), smoke (optional)]\n" },
        .{ .args = &.{ "graph", "--ascii" }, .stdout = tree },
        .{ .args = &.{ "graph", "--type=tasks", "--format=ascii" }, .stdout = tree },
        .{ .args = &.{ "graph", "--format=dot" }, .stdout =
        \\digraph tasks {
        \\  rankdir=LR;
        \\  node [shape=box, style=rounded];
        \\
        \\  "build" [label="build\nBuild \"all\" of it"];
        \\  "build-fast";
        \\  "build_fast";
        \\  "db.up";
        \\  "deploy";
        \\  "test";
        \\
        \\  "test" -> "deploy";
        \\  "build-fast" -> "deploy" [style=bold, label="serial"];
        \\  "db.up" -> "deploy" [style=dashed, label="if: env.ZR_GRAPH == \"1\""];
        \\  "build_fast" -> "deploy" [style=dotted, label="optional"];
        \\  "build" -> "test";
        \\}
        \\
        },
        .{ .args = &.{ "graph", "--format=mermaid" }, .stdout =
        \\flowchart LR
        \\    n0["build<br>Build #quot;all#quot; of it"]
        \\    n1["build-fast"]
        \\    n2["build_fast"]
        \\    n3["db.up"]
        \\    n4["deploy"]
        \\    n5["test"]
        \\
        \\    n5 --> n4
        \\    n1 -->|"serial"| n4
        \\    n3 -.->|"if: env.ZR_GRAPH == #quot;1#quot;"| n4
        \\    n2 -.->|"optional"| n4
        \\    n0 --> n5
        \\
        },
    });
}

test "tasks as JSON, with all that they need and with their levels" {
    var folder: Folder = try .init(&.{
        .{ "zr.toml", TASKS },
        .{ "none.toml", "[vars]\nx = \"1\"\n" },
    });
    defer folder.deinit();
    const none = "\"deps_serial\":[],\"deps_if\":[],\"deps_optional\":[]";
    const json = "{\"tasks\":[" ++
        "{\"name\":\"build\",\"cmd\":\"make\",\"description\":\"Build \\\"all\\\" of it\"," ++
        "\"deps\":[]," ++ none ++ ",\"tags\":[],\"env\":{}}," ++
        "{\"name\":\"build-fast\",\"cmd\":\"make -j\",\"deps\":[]," ++ none ++
        ",\"tags\":[],\"env\":{}}," ++
        "{\"name\":\"build_fast\",\"cmd\":\"make -j\",\"deps\":[]," ++ none ++
        ",\"tags\":[],\"env\":{}}," ++
        "{\"name\":\"db.up\",\"cmd\":\"up\",\"cwd\":\"db\",\"deps\":[]," ++ none ++
        ",\"tags\":[\"slow\"],\"env\":{},\"timeout_ms\":2000}," ++
        "{\"name\":\"deploy\",\"cmd\":\"true\",\"deps\":[\"test\"]," ++
        "\"deps_serial\":[\"build-fast\"]," ++
        "\"deps_if\":[{\"task\":\"db.up\",\"condition\":\"env.ZR_GRAPH == \\\"1\\\"\"}]," ++
        "\"deps_optional\":[\"build_fast\",\"smoke\"],\"tags\":[],\"env\":{}}," ++
        "{\"name\":\"test\",\"cmd\":\"make test\",\"deps\":[\"build\"]," ++ none ++
        ",\"tags\":[],\"env\":{\"TOKEN\":\"***\",\"KEY\":\"***\",\"GREETING\":\"say \\\"hi\\\"\"}}]," ++
        "\"levels\":[{\"index\":0,\"tasks\":[{\"name\":\"build\",\"deps\":[]}," ++
        "{\"name\":\"build-fast\",\"deps\":[]},{\"name\":\"build_fast\",\"deps\":[]}," ++
        "{\"name\":\"db.up\",\"deps\":[]}]}," ++
        "{\"index\":1,\"tasks\":[{\"name\":\"test\",\"deps\":[\"build\"]}]}," ++
        "{\"index\":2,\"tasks\":[{\"name\":\"deploy\",\"deps\":[\"test\"]}]}]}\n";
    try expectAll(&folder, &.{
        .{ .args = &.{ "graph", "--json" }, .stdout = json },
        .{ .args = &.{ "--format=json", "graph" }, .stdout = json },
        .{ .args = &.{ "--format=json", "graph", "--type=tasks" }, .stdout = json },
        .{
            .args = &.{ "--config=none.toml", "graph", "--json" },
            .stdout = "{\"tasks\":[],\"levels\":[]}\n",
        },
        .{ .args = &.{ "--config=none.toml", "graph" }, .stdout = "Dependency Graph:\n\n" },
        .{ .args = &.{ "--config=missing.toml", "graph" }, .code = 1, .stderr =
        \\✗ Config: missing.toml not found
        \\
        \\  Hint: Run 'zr init' to create a new configuration file
        \\
        },
    });
}

test "only some of the tasks" {
    var folder: Folder = try .init(&.{.{
        "zr.toml",
        \\[tasks.a]
        \\cmd = "a"
        \\
        \\[tasks."a.one"]
        \\cmd = "a"
        \\deps = ["a"]
        \\
        \\[tasks."a.two"]
        \\cmd = "a"
        \\deps = ["a.one"]
        \\
        \\[tasks.b]
        \\cmd = "b"
        \\deps_serial = ["a.two"]
        \\
        \\[tasks.ab]
        \\cmd = "ab"
        \\deps = ["b"]
        \\
    }});
    defer folder.deinit();
    const Some = struct { Texts, Text };
    inline for ([_]Some{
        .{ &.{"--group=a"}, "a a.one a.two" },
        .{ &.{"--from=a.two"}, "a.two b ab" },
        .{ &.{ "--from=a.two", "--depth=1" }, "a.two b" },
        .{ &.{ "--from=a.two", "--depth=0" }, "a.two" },
        .{ &.{"--to=a.two"}, "a a.one a.two" },
        .{ &.{ "--to=b", "--depth=2" }, "a.one a.two b" },
        .{ &.{ "--from=a.one", "--to=b" }, "a.one a.two b" },
        .{ &.{ "--from=a.one", "--group=a" }, "a.one a.two" },
    }) |case| {
        const args = &[_]Text{ "graph", "--format=dot" } ++ case[0];
        errdefer std.debug.print("zr {f}\n", .{std.json.fmt(args, .{})});
        try expectNames(&folder, args, case[1]);
    }

    const hint = "\n\n  Hint: Run 'zr list' to see the tasks\n";
    try expectAll(&folder, &.{
        .{
            .args = &.{ "graph", "--from=typo" },
            .code = 1,
            .stderr = "✗ graph: task 'typo' not found" ++ hint,
        },
        .{
            .args = &.{ "graph", "--to=typo", "--json" },
            .code = 1,
            .stderr = "✗ graph: task 'typo' not found" ++ hint,
        },
        .{
            .args = &.{ "graph", "--group=typo" },
            .code = 1,
            .stderr = "✗ graph: group 'typo' not found" ++ hint,
        },
        .{
            .args = &.{ "graph", "--depth=1" },
            .code = 1,
            .stderr = "✗ graph: --depth counts from a task\n\n  Hint: Add --from or --to\n",
        },
        .{
            .args = &.{ "graph", "--affected=HEAD" },
            .code = 1,
            .stderr = "✗ graph: --affected is for the members of a workspace\n",
        },
        .{ .args = &.{ "--config=zr.toml", "graph", "--type=workspace" }, .code = 1, .stderr =
        \\✗ graph: no [workspace] section in zr.toml
        \\
        \\  Hint: Add [workspace] members = ["packages/*"] to your zr.toml
        \\
        },
    });
}

/// Runs `args`, which draw a graph for Graphviz, and compares the names in it, each after those
/// that it needs.
fn expectNames(folder: *Folder, args: Texts, names: Text) !void {
    var stdout: std.Io.Writer.Allocating = .init(gpa);
    defer stdout.deinit();
    const w = &stdout.writer;
    try w.writeAll("digraph tasks {\n  rankdir=LR;\n  node [shape=box, style=rounded];\n\n");
    const in_order = [_]Text{ "a", "a.one", "a.two", "ab", "b" };
    for (in_order) |name| if (isIn(name, names)) try w.print("  \"{s}\";\n", .{name});
    try w.writeByte('\n');
    const edges = [_][3]Text{
        .{ "a", "a.one", "" },
        .{ "a.one", "a.two", "" },
        .{ "b", "ab", "" },
        .{ "a.two", "b", " [style=bold, label=\"serial\"]" },
    };
    for (edges) |edge| if (isIn(edge[0], names) and isIn(edge[1], names)) {
        try w.print("  \"{s}\" -> \"{s}\"{s};\n", .{ edge[0], edge[1], edge[2] });
    };
    try w.writeAll("}\n");
    try folder.expect(args, 0, stdout.written(), "");
}

fn isIn(name: Text, names: Text) bool {
    var all = std.mem.splitScalar(u8, names, ' ');
    while (all.next()) |other| if (std.mem.eql(u8, other, name)) return true;
    return false;
}

test "tasks that need each other can be drawn, but have no levels" {
    var folder: Folder = try .init(&.{
        .{
            "zr.toml",
            "[tasks.a]\ncmd = \"a\"\ndeps = [\"b\"]\n\n[tasks.b]\ncmd = \"b\"\ndeps = [\"a\"]\n",
        },
        .{ "good.toml", "[tasks.a]\ncmd = \"a\"\ndeps = [\"b\"]\n\n[tasks.b]\ncmd = \"b\"\n" },
    });
    defer folder.deinit();
    const circle =
        \\✗ graph: circular dependency: a → b → a
        \\
        \\  Hint: Take one of these dependencies out
        \\
    ;
    try expectAll(&folder, &.{
        .{ .args = &.{"graph"}, .code = 1, .stderr = circle },
        .{ .args = &.{ "graph", "--ascii" }, .code = 1, .stderr = circle },
        .{ .args = &.{ "graph", "--json" }, .code = 1, .stderr = circle },
        .{ .args = &.{ "graph", "--cycles-only" }, .code = 1, .stderr = circle },
        .{ .args = &.{ "graph", "--format=mermaid" }, .stdout =
        \\flowchart LR
        \\    n0["a"]
        \\    n1["b"]
        \\
        \\    n1 --> n0
        \\    n0 --> n1
        \\
        },
        .{
            .args = &.{ "--config=good.toml", "graph", "--cycles-only" },
            .stdout = "No cycles detected.\n",
        },
    });
}

test "the members of a workspace" {
    var folder: Folder = try .init(&.{
        .{ "zr.toml", "[workspace]\nmembers = [\"p/*\"]\n\n[tasks.own]\ncmd = \"true\"\n" },
        .{ "p/app/zr.toml", "[workspace]\ndependencies = [\"p/core\", \"p/gone\"]\n" },
        .{ "p/core/zr.toml", "[tasks.build]\ncmd = \"true\"\n" },
        .{ "p/web/zr.toml", "[workspace]\ndependencies = [\"p/app\"]\n" },
    });
    defer folder.deinit();
    try folder.commit();
    try folder.write("p/app/new.c", "x");
    const nodes = "{{\"nodes\":[" ++
        "{{\"path\":\"p/app\",\"dependencies\":[\"p/core\",\"p/gone\"],\"affected\":{}}}," ++
        "{{\"path\":\"p/core\",\"dependencies\":[],\"affected\":false}}," ++
        "{{\"path\":\"p/web\",\"dependencies\":[\"p/app\"],\"affected\":false}}]}}\n";
    try expectAll(&folder, &.{
        .{ .args = &.{ "graph", "--affected=HEAD" }, .stdout =
        \\Dependency Graph:
        \\
        \\  Level 0:
        \\    → p/core
        \\  Level 1:
        \\    → p/app -> [p/core, p/gone] (affected)
        \\  Level 2:
        \\    → p/web -> [p/app]
        \\
        },
        .{ .args = &.{ "graph", "--ascii", "--affected=HEAD" }, .stdout =
        \\Dependency Graph:
        \\
        \\└── p/core
        \\    └── p/app (affected)
        \\        └── p/web
        \\
        },
        .{ .args = &.{ "graph", "--format=dot", "--affected=HEAD" }, .stdout =
        \\digraph workspace {
        \\  rankdir=LR;
        \\  node [shape=box, style=rounded];
        \\
        \\  "p/app" [fillcolor=lightgreen, style="rounded,filled"];
        \\  "p/core";
        \\  "p/web";
        \\
        \\  "p/app" -> "p/core";
        \\  "p/web" -> "p/app";
        \\}
        \\
        },
        .{ .args = &.{ "graph", "--format=mermaid", "--affected=HEAD" }, .stdout =
        \\flowchart LR
        \\    n0["p/app"]:::marked
        \\    n1["p/core"]
        \\    n2["p/web"]
        \\
        \\    n0 --> n1
        \\    n2 --> n0
        \\
        \\    classDef marked fill:lightgreen
        \\
        },
        .{
            .args = &.{ "graph", "--json", "--affected=HEAD" },
            .stdout = std.fmt.comptimePrint(nodes, .{true}),
        },
        .{ .args = &.{ "graph", "--json" }, .stdout = std.fmt.comptimePrint(nodes, .{false}) },
        .{ .args = &.{ "graph", "--group=p", "--to=p/app", "--format=dot" }, .stdout =
        \\digraph workspace {
        \\  rankdir=LR;
        \\  node [shape=box, style=rounded];
        \\
        \\  "p/app";
        \\  "p/core";
        \\
        \\  "p/app" -> "p/core";
        \\}
        \\
        },
        .{ .args = &.{ "graph", "--from=p" }, .code = 1, .stderr =
        \\✗ graph: member 'p' not found
        \\
        \\  Hint: Run 'zr workspace list' to see the members
        \\
        },
        .{ .args = &.{ "graph", "--affected=none" }, .code = 1, .stderr =
        \\✗ graph: can't tell what has changed since none: GitDiffFailed
        \\
        \\  Hint: Is this a repository of git, and is none a commit or a branch in it?
        \\
        },
        .{ .args = &.{ "graph", "--type=tasks" }, .stdout =
        \\Dependency Graph:
        \\
        \\  Level 0:
        \\    → own
        \\
        },
    });
}

test "the repositories of a project" {
    var folder: Folder = try .init(&.{
        .{
            "zr-repos.toml",
            \\[repos.app]
            \\url = "none"
            \\path = "code/app"
            \\tags = ["service", "zig"]
            \\[repos.lib]
            \\url = "none"
            \\path = "code/lib"
            \\[deps]
            \\app = ["lib"]
            \\
        },
        .{
            "circle.toml",
            \\[repos.A]
            \\url = "none"
            \\path = "a"
            \\[repos.B]
            \\url = "none"
            \\path = "b"
            \\[deps]
            \\A = ["B"]
            \\B = ["A"]
            \\
        },
    });
    defer folder.deinit();
    const json =
        \\{
        \\  "repositories": [
        \\    {
        \\      "name": "app",
        \\      "path": "code/app",
        \\      "tags": [
        \\        "service",
        \\        "zig"
        \\      ],
        \\      "dependencies": [
        \\        "lib"
        \\      ],
        \\      "dependents": []
        \\    }
        \\  ]
        \\}
        \\
    ;
    try expectAll(&folder, &.{
        .{ .args = &.{ "repo", "graph" }, .stdout =
        \\Dependency Graph:
        \\
        \\  Level 0:
        \\    → lib
        \\  Level 1:
        \\    → app -> [lib]
        \\
        },
        .{ .args = &.{ "repo", "graph", "-f", "dot" }, .stdout =
        \\digraph repos {
        \\  rankdir=LR;
        \\  node [shape=box, style=rounded];
        \\
        \\  "lib";
        \\  "app" [label="app\nservice, zig"];
        \\
        \\  "app" -> "lib";
        \\}
        \\
        },
        .{ .args = &.{ "repo", "graph", "--tags=zig", "--format=json" }, .stdout = json },
        .{ .args = &.{ "--format=json", "repo", "graph", "--tags=zig" }, .stdout = json },
        .{
            .args = &.{ "repo", "graph", "--config=circle.toml", "--format=json" },
            .code = 1,
            .stderr = "✗ Repositories depend on each other: A → B → A\n",
        },
        .{ .args = &.{ "repo", "graph", "--config=none.toml" }, .code = 1, .stderr =
        \\✗ Failed to load none.toml: FileNotFound
        \\
        \\  Hint: zr-repos.toml has a section [repos.NAME] for each repository
        \\
        },
    });
}

test "a page with the graph" {
    var folder: Folder = try .init(&.{.{
        "zr.toml",
        \\[tasks.a]
        \\cmd = "a"
        \\description = "</script><b>\"x\""
        \\
        \\[tasks.b]
        \\cmd = "b"
        \\deps_serial = ["a"]
        \\
    }});
    defer folder.deinit();
    var result = try helpers.runZr(gpa, &.{ "graph", "--format=html" }, folder.path);
    defer result.deinit();
    try std.testing.expectEqual(0, result.exit_code);
    try std.testing.expect(std.mem.startsWith(u8, result.stdout, "<!DOCTYPE html>\n"));
    const before = "const data = ";
    const at = std.mem.find(u8, result.stdout, before).? + before.len;
    const end = std.mem.findScalarPos(u8, result.stdout, at, '\n').?;
    const data = "{\"nodes\":[" ++
        "{\"name\":\"a\",\"about\":\"\\u003c/script>\\u003cb>\\\"x\\\"\",\"is_marked\":false}," ++
        "{\"name\":\"b\",\"about\":\"\",\"is_marked\":false}]," ++
        "\"links\":[{\"source\":\"a\",\"target\":\"b\",\"label\":\"serial\"}]};";
    try std.testing.expectEqualStrings(data, result.stdout[at..end]);
}
