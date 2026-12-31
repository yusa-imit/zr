//! Which tasks run at the same time, and which of them begins.

const Folder = @import("folder.zig").Folder;
const expectAll = @import("folder.zig").expectAll;

// Two tasks with `meet` pass only if they run at the same time, and those with `alone` only if not.
test "how many at once" {
    var folder: Folder = try .init(&.{
        .{
            "meet",
            \\mkdir -p "$1"
            \\touch "$1/$2"
            \\for i in $(seq 100); do
            \\  test "$(ls "$1" | wc -l)" -gt 1 && echo met && exit 0
            \\  sleep 0.1
            \\done
            \\exit 1
            \\
        },
        .{
            "alone",
            \\mkdir lock || exit 1
            \\sleep 0.1
            \\rmdir lock
            \\echo alone
            \\
        },
        .{
            "zr.toml",
            \\[concurrency_groups.gpu]
            \\max_workers = 1
            \\
            \\[concurrency_groups.net]
            \\max_workers = 2
            \\
            \\[concurrency_groups.any]
            \\
            \\[tasks]
            \\a = { cmd = "sh meet free a" }
            \\b = { cmd = "sh meet free b" }
            \\c = { cmd = "sh alone" }
            \\d = { cmd = "sh alone" }
            \\gpu1 = { cmd = "sh alone", concurrency_group = "gpu" }
            \\gpu2 = { cmd = "sh alone", concurrency_group = "gpu" }
            \\net1 = { cmd = "sh meet net 1", concurrency_group = "net" }
            \\net2 = { cmd = "sh meet net 2", concurrency_group = "net" }
            \\any1 = { cmd = "sh meet any 1", concurrency_group = "any" }
            \\any2 = { cmd = "sh meet any 2", concurrency_group = "any" }
            \\mixed1 = { cmd = "sh meet mixed 1", concurrency_group = "gpu" }
            \\mixed2 = { cmd = "sh meet mixed 2" }
            \\free = { deps = ["a", "b"] }
            \\one-job = { deps = ["c", "d"] }
            \\gpu = { deps = ["gpu1", "gpu2"] }
            \\net = { deps = ["net1", "net2"] }
            \\no-limit = { deps = ["any1", "any2"] }
            \\mixed = { deps = ["mixed1", "mixed2"] }
            \\serial = { deps_serial = ["c", "d"] }
            \\
            \\[tasks.each]
            \\cmd = "sh alone"
            \\matrix = { n = ["1", "2"] }
            \\max_concurrent = 1
            \\
            \\[tasks.pair.left]
            \\cmd = "sh meet pair left"
            \\
            \\[tasks.pair.right]
            \\cmd = "sh meet pair right"
            \\
            \\[tasks.stage1]
            \\cmd = "sh meet stage 1"
            \\
            \\[tasks.stage2]
            \\cmd = "sh meet stage 2"
            \\
            \\[[workflows.gpu.stages]]
            \\tasks = ["gpu1", "gpu2"]
            \\
            \\[[workflows.free.stages]]
            \\tasks = ["stage1", "stage2"]
            \\
        },
    });
    defer folder.deinit();
    try folder.expectAll(&.{
        .{ .args = &.{ "run", "free", "-j2", "-q" }, .stdout =
        \\met
        \\met
        \\
        },
        .{ .args = &.{ "run", "one-job", "-j1", "-q" }, .stdout =
        \\alone
        \\alone
        \\
        },
        .{ .args = &.{ "run", "gpu", "-j2", "-q" }, .stdout =
        \\alone
        \\alone
        \\
        },
        .{ .args = &.{ "run", "net", "-j2", "-q" }, .stdout =
        \\met
        \\met
        \\
        },
        .{ .args = &.{ "run", "no-limit", "-j2", "-q" }, .stdout =
        \\met
        \\met
        \\
        },
        .{ .args = &.{ "run", "mixed", "-j2", "-q" }, .stdout =
        \\met
        \\met
        \\
        },
        .{ .args = &.{ "run", "serial", "-j2", "-q" }, .stdout =
        \\alone
        \\alone
        \\
        },
        .{ .args = &.{ "run", "each", "-j2", "-q" }, .stdout =
        \\alone
        \\alone
        \\
        },
        .{ .args = &.{ "run", "pair.*", "-j2", "-q" }, .stdout =
        \\met
        \\met
        \\
        },
        .{ .args = &.{ "run", "c,d", "-j2", "-q" }, .stdout =
        \\alone
        \\alone
        \\
        },
        .{ .args = &.{ "workflow", "gpu", "-j2", "-q" }, .stdout =
        \\alone
        \\alone
        \\
        },
        .{ .args = &.{ "workflow", "free", "-j2", "-q" }, .stdout =
        \\met
        \\met
        \\
        },
    });
}

test "the settings say how many at once, and an option more than them" {
    var folder: Folder = try .init(&.{
        .{
            "alone",
            \\mkdir lock || exit 1
            \\sleep 0.1
            \\rmdir lock
            \\echo alone
            \\
        },
        .{
            "meet",
            \\touch "met-$1"
            \\for i in $(seq 100); do
            \\  test -e met-a && test -e met-b && echo met && exit 0
            \\  sleep 0.1
            \\done
            \\exit 1
            \\
        },
        .{
            "zr.toml",
            \\[settings]
            \\jobs = 1
            \\[tasks]
            \\c = { cmd = "sh alone" }
            \\d = { cmd = "sh alone" }
            \\one-job = { deps = ["c", "d"] }
            \\a = { cmd = "sh meet a" }
            \\b = { cmd = "sh meet b" }
            \\two-jobs = { deps = ["a", "b"] }
            \\
        },
    });
    defer folder.deinit();
    try folder.expectAll(&.{
        .{ .args = &.{ "run", "one-job", "-q" }, .stdout =
        \\alone
        \\alone
        \\
        },
        .{ .args = &.{ "run", "two-jobs", "-q", "-j2" }, .stdout =
        \\met
        \\met
        \\
        },
    });
}

test "a group that is not there" {
    const settings =
        \\[concurrency_groups.none]
        \\max_workers = 0
        \\
        \\[tasks]
        \\a = { cmd = "echo a", concurrency_group = "gone" }
        \\b = { cmd = "echo b", concurrency_group = "none" }
        \\c = { cmd = "echo c", concurrency_group = "" }
        \\d = { cmd = "echo d", max_concurrent = 0 }
        \\
    ;
    try expectAll(settings, &.{
        .{ .args = &.{ "run", "a" }, .stdout =
        \\a
        \\✓ a (Nms)
        \\
        },
        .{ .args = &.{ "run", "b" }, .stdout =
        \\b
        \\✓ b (Nms)
        \\
        },
        .{ .args = &.{ "run", "c" }, .stdout =
        \\c
        \\✓ c (Nms)
        \\
        },
        .{ .args = &.{ "run", "d" }, .stdout =
        \\d
        \\✓ d (Nms)
        \\
        },
        .{ .args = &.{"validate"}, .code = 1, .stderr =
        \\✗ tasks.a.concurrency_group: there is no [concurrency_groups.gone]
        \\✗ tasks.c.concurrency_group: there is no [concurrency_groups.]
        \\✗ Configuration not valid: 2 errors
        \\
        },
    });
}

// Of those that could start now. What another one needs still comes before it.
test "the one with the highest priority begins" {
    const settings =
        \\[tasks]
        \\low = { cmd = "echo low", priority = -5 }
        \\plain = { cmd = "echo plain" }
        \\high = { cmd = "echo high", priority = 10 }
        \\highest = { cmd = "echo highest", priority = 11, deps = ["low"] }
        \\all = { deps = ["low", "plain", "high"] }
        \\more = { deps = ["low", "plain", "high", "highest"] }
        \\
        \\[[workflows.w.stages]]
        \\tasks = ["low", "plain", "high"]
        \\
    ;
    try expectAll(settings, &.{
        .{ .args = &.{ "run", "all", "-j1" }, .stdout =
        \\high
        \\plain
        \\low
        \\✓ high (Nms)
        \\✓ plain (Nms)
        \\✓ low (Nms)
        \\✓ all (Nms)
        \\4 tasks  v 4 passed  (Nms)
        \\
        },
        .{ .args = &.{ "run", "more", "-j1" }, .stdout =
        \\high
        \\plain
        \\low
        \\highest
        \\✓ high (Nms)
        \\✓ plain (Nms)
        \\✓ low (Nms)
        \\✓ highest (Nms)
        \\✓ more (Nms)
        \\5 tasks  v 5 passed  (Nms)
        \\
        },
        .{ .args = &.{ "run", "low,plain,high", "-j1" }, .stdout =
        \\Running 3 task(s):
        \\  - low
        \\  - plain
        \\  - high
        \\
        \\low
        \\plain
        \\high
        \\✓ low (Nms)
        \\✓ plain (Nms)
        \\✓ high (Nms)
        \\3 tasks  v 3 passed  (Nms)
        \\
        },
        .{ .args = &.{ "workflow", "w", "-j1" }, .stdout =
        \\Workflow: w
        \\
        \\→ Stage: stage-1
        \\high
        \\plain
        \\low
        \\  ✓ high (Nms)
        \\  ✓ plain (Nms)
        \\  ✓ low (Nms)
        \\  3 tasks  v 3 passed  (Nms)
        \\
        \\✓ Workflow 'w' completed (Nms)
        \\
        },
        .{ .args = &.{ "run", "all", "-n" }, .stdout =
        \\Dry run — execution plan:
        \\  Level 0  [parallel]
        \\    → high
        \\    → plain
        \\    → low
        \\  Level 1  → all  [~Nms (avg), N-Nms range]
        \\
        \\Estimated total time: → Nms
        \\
        \\No tasks were executed.
        \\
        },
        .{ .args = &.{ "list", "--sort=priority" }, .stdout =
        \\Tasks:
        \\  [highe] → highest              [p:11]
        \\  → high                 [p:10]
        \\  [a] → all                   [~Nms (avg), N-Nms range]
        \\  [m] → more                  [~Nms (avg), N-Nms range]
        \\  [p] → plain
        \\  [l] → low                  [p:-5]
        \\
        \\Workflows:
        \\  → w                    (1 stage)
        \\
        },
    });
}
