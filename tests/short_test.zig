//! Short ways to call zr: without a command, `!!` for the last run, and `w/` for a workflow.

const Folder = @import("folder.zig").Folder;
const expectAll = @import("folder.zig").expectAll;

/// What `zr --help` prints.
const OVERVIEW =
    \\zr v1.114.0
    \\
    \\Runs the tasks in a zr.toml.
    \\
    \\Usage:
    \\  zr [options] <command> [arguments]
    \\  zr             Run the task `default`, or the only one
    \\  zr <alias>     Run what `zr alias` has a short name for
    \\  zr w/<name>    Short for zr workflow <name>
    \\  zr !!, zr !-2  Run the last task again, or the one before it
    \\
    \\Tasks:
    \\  run <task> [parameter]...   Runs a task and what it depends on, side by side if possible
    \\  watch <task> [path]...      Runs a task, and again each time a file changes
    \\  workflow <name>             Runs a workflow of the settings
    \\  list [pattern]              Lists the tasks and workflows of the project
    \\  show <task>                 Shows the settings of a task, or what is in its `output_file`
    \\  which <task>                Shows which file a task is in, and its settings
    \\  explain <task>...           Shows what would run for these tasks, and in which order
    \\  graph                       Shows what needs what: members of a workspace, or tasks
    \\  tags [tag]                  Lists all tags, or the tasks with one tag
    \\  status                      Shows the number of tasks, and how the last run went
    \\  history [stats|clear]       Shows what has run in this project
    \\  env                         Shows the environment that a task gets
    \\  export                      Prints the environment as commands for a shell
    \\  help <task>                 Shows what a task does, with parameters and examples
    \\  man <task>                  Prints a man page for a task, with parameters and examples
    \\
    \\Several folders:
    \\  workspace list|run|sync     Several projects in one folder, the members of a workspace
    \\  affected <task>             Runs a task in the workspace members that have changed
    \\  cd <member>                 Prints the path of a workspace member
    \\  repo graph|run|status|sync  Several repositories, which a zr-repos.toml names
    \\
    \\Settings:
    \\  init                        Makes a zr.toml in this folder
    \\  validate                    Checks the settings, and says what is wrong with them
    \\  alias add|list|remove|show  Short names for commands of zr
    \\  completion <bash|zsh|fish|powershell>
    \\                              Prints what a shell needs to complete the words of zr
    \\  shell-hook <bash|zsh|fish>  Prints what a shell needs to load a project's environment
    \\
    \\zr itself:
    \\  cache clear|status          What is kept of the tasks with `cache = true`
    \\  clean                       Deletes what zr has written down
    \\  upgrade                     Replaces zr by its latest version, after a question
    \\  version                     Shows the version of zr
    \\
    \\Options of all commands:
    \\  -p, --profile <name>        Use the settings of a profile
    \\  -n, --dry-run               Show what would run
    \\  --force                     Run tasks that are up to date too
    \\  --no-color                  Print no colors
    \\  -q, --quiet                 Print only errors
    \\  -v, --verbose               Show more, such as each command that runs
    \\  -s, --silent                Show only the output of failures
    \\  -f, --format <text|json>    Print text or JSON
    \\  -j, --jobs <n>              Run at most n tasks at once
    \\  --config <path>             Read the settings from this file
    \\  --affected <ref>            Only members changed since this commit
    \\  --show-env                  Show the variables of each task
    \\  --show-outputs              Show the outputs that tasks share
    \\  --grep <text>               Show only lines with this
    \\  --grep-v <text>             Show only lines without this
    \\  --highlight <text>          Mark this in the output
    \\  -C, --context <n>           Show n lines around these
    \\  -h, --help                  Show this help, or the one of a command
    \\  --version                   Show the version of zr
    \\
    \\The variable ZR_PROFILE names a profile too.
    \\
;

test "zr alone runs the task called default" {
    const settings =
        \\[tasks.default]
        \\cmd = "echo default $KIND"
        \\env = { KIND = "plain" }
        \\[tasks.build]
        \\cmd = "echo builds"
        \\[profiles.live]
        \\env = { KIND = "live" }
        \\
    ;
    try expectAll(settings, &.{
        .{ .args = &.{}, .stdout =
        \\default plain
        \\✓ default (Nms)
        \\
        },
        .{ .args = &.{"--dry-run"}, .stdout =
        \\Dry run — execution plan:
        \\  Level 0  → default  [~Nms (avg), N-Nms range]
        \\
        \\Estimated total time: → Nms
        \\
        \\No tasks were executed.
        \\
        },
        .{ .args = &.{ "--profile", "live" }, .stdout =
        \\default live
        \\✓ default (Nms)
        \\
        },
        .{ .args = &.{"-q"}, .stdout = "default plain\n" },
    });
}

test "or the only one" {
    const settings =
        \\[tasks.build]
        \\cmd = "echo builds"
        \\
    ;
    try expectAll(settings, &.{
        .{ .args = &.{}, .stdout =
        \\builds
        \\✓ build (Nms)
        \\
        },
        .{ .args = &.{"-n"}, .stdout =
        \\Dry run — execution plan:
        \\  Level 0  → build  [~Nms (avg), N-Nms range]
        \\
        \\Estimated total time: → Nms
        \\
        \\No tasks were executed.
        \\
        },
    });
}

test "or shows the help" {
    var folder: Folder = try .init(&.{
        .{
            "several.toml",
            \\[tasks.a]
            \\cmd = "echo a"
            \\[tasks.b]
            \\cmd = "echo b"
            \\
        },
        .{
            "none.toml",
            \\[vars]
            \\a = "b"
            \\
        },
        .{ "wrong.toml", "[tasks\n" },
    });
    defer folder.deinit();
    try folder.expectAll(&.{
        .{ .args = &.{ "--config", "several.toml" }, .stdout = OVERVIEW },
        .{ .args = &.{ "--config", "none.toml" }, .stdout = OVERVIEW },
        .{ .args = &.{ "--config", "wrong.toml" }, .code = 1, .stderr =
        \\error: wrong.toml:1:7: unexpected token
        \\✗ Config: Failed to load wrong.toml: UnexpectedToken
        \\
        },
        .{ .args = &.{ "--config", "gone.toml" }, .code = 1, .stderr =
        \\✗ Config: gone.toml not found
        \\
        \\  Hint: Run 'zr init' to create a new configuration file
        \\
        },
    });
}

test "away from any project" {
    var folder: Folder = try .initAway();
    defer folder.deinit();
    try folder.expectAll(&.{
        .{ .args = &.{}, .stdout = OVERVIEW },
    });
}

test "the last run again, or one before it" {
    var folder: Folder = try .init(&.{
        .{
            "zr.toml",
            \\[tasks.add]
            \\cmd = "echo $COUNT $UNIT"
            \\env = { COUNT = "{{count}}", UNIT = "{{unit}}" }
            \\params = [{ name = "count" }, { name = "unit", default = "m" }]
            \\[tasks.all]
            \\cmd = "echo all"
            \\deps = ["one"]
            \\[tasks.one]
            \\cmd = "echo one"
            \\
        },
        .{ "deep/down/x", "" },
    });
    defer folder.deinit();
    try folder.expectAll(&.{
        .{ .args = &.{"!!"}, .code = 1, .stderr =
        \\✗ No task history found
        \\
        \\  Hint: Run a task first to populate history
        \\
        },
        .{ .args = &.{ "run", "add", "3", "unit=km" }, .stdout =
        \\3 km
        \\✓ add (Nms)
        \\
        },
        .{ .args = &.{ "run", "all" }, .stdout =
        \\one
        \\all
        \\✓ one (Nms)
        \\✓ all (Nms)
        \\2 tasks  v 2 passed  (Nms)
        \\
        },
        .{ .args = &.{"!!"}, .stdout =
        \\→ Re-running: all
        \\one
        \\all
        \\✓ one (Nms)
        \\✓ all (Nms)
        \\2 tasks  v 2 passed  (Nms)
        \\
        },
        // The one just before is `!!` itself.
        .{ .args = &.{"!-3"}, .folder = "deep/down", .stdout =
        \\→ Re-running: add count=3 unit=km
        \\3 km
        \\✓ add (Nms)
        \\
        },
        .{
            .args = &.{"!-5"},
            .code = 1,
            .stderr = "✗ History index out of range: only 4 tasks in history\n",
        },
        .{ .args = &.{ "!!", "--only" }, .stdout =
        \\→ Re-running: add count=3 unit=km
        \\3 km
        \\✓ add (Nms)
        \\
        },
        .{ .args = &.{ "!!", "--dry-run" }, .stdout =
        \\→ Re-running: add count=3 unit=km
        \\Dry run — execution plan:
        \\  Level 0  → add  [~Nms (avg), N-Nms range]
        \\
        \\Estimated total time: → Nms
        \\
        \\No tasks were executed.
        \\
        },
        .{
            .args = &.{ "!!", "--onyl" },
            .code = 1,
            .stdout = "→ Re-running: add count=3 unit=km\n",
            .stderr =
            \\✗ run: there is no option --onyl. Did you mean --only?
            \\
            \\  Hint: zr run --help
            \\
            ,
        },
        .{ .args = &.{"!-0"}, .code = 1, .stderr =
        \\✗ Invalid history index: !-0
        \\
        \\  Hint: Use !! for the last task or !-N for the Nth-to-last (e.g., !-2)
        \\
        },
        .{ .args = &.{"!-x"}, .code = 1, .stderr =
        \\✗ Invalid history index: !-x
        \\
        \\  Hint: Use !! for the last task or !-N for the Nth-to-last (e.g., !-2)
        \\
        },
        .{ .args = &.{"!all"}, .code = 1, .stderr =
        \\✗ Unknown history syntax: !all
        \\
        \\  Hint: Use !! for the last task or !-N for the Nth-to-last (e.g., !-2)
        \\
        },
        .{ .args = &.{ "run", "add", "count=a,unit=b" }, .stdout =
        \\a,unit=b m
        \\✓ add (Nms)
        \\
        },
        .{ .args = &.{"!!"}, .stdout =
        \\→ Re-running: add count=a,unit=b
        \\a,unit=b m
        \\✓ add (Nms)
        \\
        },
        .{ .args = &.{ "run", "add", "count=50%, 2%2C" }, .stdout =
        \\50%, 2%2C m
        \\✓ add (Nms)
        \\
        },
        .{ .args = &.{"!!"}, .stdout =
        \\→ Re-running: add count=50%, 2%2C
        \\50%, 2%2C m
        \\✓ add (Nms)
        \\
        },
        .{ .args = &.{ "run", "add", "count=" }, .stdout =
        \\m
        \\✓ add (Nms)
        \\
        },
        .{ .args = &.{"!!"}, .stdout =
        \\→ Re-running: add count=
        \\m
        \\✓ add (Nms)
        \\
        },
    });
}

test "a workflow" {
    const settings =
        \\[tasks.build]
        \\cmd = "echo builds $KIND"
        \\[tasks.test]
        \\cmd = "echo tests"
        \\[workflows.ci]
        \\tasks = ["build"]
        \\stages = [{ tasks = ["test"] }]
        \\[profiles.live]
        \\env = { KIND = "live" }
        \\
    ;
    try expectAll(settings, &.{
        .{ .args = &.{"w/ci"}, .stdout =
        \\Workflow: ci
        \\
        \\→ Stage: stage-1
        \\builds
        \\  ✓ build (Nms)
        \\  Stage 'stage-1' done (Nms)
        \\
        \\→ Stage: stage-2
        \\tests
        \\  ✓ test (Nms)
        \\  Stage 'stage-2' done (Nms)
        \\
        \\✓ Workflow 'ci' completed (Nms)
        \\
        },
        .{ .args = &.{ "w/ci", "--profile", "live" }, .stdout =
        \\Workflow: ci
        \\
        \\→ Stage: stage-1
        \\builds live
        \\  ✓ build (Nms)
        \\  Stage 'stage-1' done (Nms)
        \\
        \\→ Stage: stage-2
        \\tests
        \\  ✓ test (Nms)
        \\  Stage 'stage-2' done (Nms)
        \\
        \\✓ Workflow 'ci' completed (Nms)
        \\
        },
        .{ .args = &.{ "w/ci", "--dry-run" }, .stdout =
        \\Dry run — workflow: ci
        \\
        \\→ Stage: stage-1
        \\  Level 0  → build
        \\
        \\→ Stage: stage-2
        \\  Level 0  → test
        \\
        \\No tasks were executed.
        \\
        },
        .{ .args = &.{"w/"}, .code = 1, .stderr =
        \\✗ workflow: missing workflow name
        \\
        \\  Hint: zr workflow --help
        \\
        },
        .{ .args = &.{"w/c"}, .code = 1, .stderr =
        \\✗ workflow: 'c' not found
        \\
        \\  Hint: Run 'zr list' to see available workflows
        \\
        },
        .{ .args = &.{"w/gone"}, .code = 1, .stderr =
        \\✗ workflow: 'gone' not found
        \\
        \\  Hint: Run 'zr list' to see available workflows
        \\
        },
    });
}
