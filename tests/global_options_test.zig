//! What stands around a command: the options that all of them have, and `zr` without a command.

const Folder = @import("folder.zig").Folder;
const expectAll = @import("folder.zig").expectAll;

const version = "zr v" ++ @import("build_options").version ++ "\n";

/// What `zr --help` prints.
const overview = version ++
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

const no_profile =
    \\✗ profile: 'nobody' not found in FOLDER/zr.toml
    \\
    \\  Hint: Add [profiles.nobody] to your zr.toml
    \\
;

const no_config =
    \\✗ Config: zr.toml not found
    \\
    \\  Hint: Run 'zr init' to create a new configuration file
    \\
;

test "zr --help" {
    var folder: Folder = try .init(&.{});
    defer folder.deinit();
    try folder.expectAll(&.{
        .{ .args = &.{"--help"}, .stdout = overview },
        .{ .args = &.{ "-h", "list" }, .stdout = overview },
        .{ .args = &.{"help"}, .stdout = overview },
        .{ .args = &.{"--version"}, .stdout = version },
        .{ .args = &.{"version"}, .stdout = version },
        .{ .args = &.{ "version", "3" }, .code = 1, .stderr =
        \\✗ version: '3': it only shows the version of zr since 2.0.0
        \\
        \\  Hint: zr 1.114.0 is the last version that can raise the one of a package
        \\
        },
    });
}

test "zr without a command" {
    var folder: Folder = try .init(&.{
        .{
            "one.toml",
            \\[tasks.only]
            \\cmd = "echo only"
            \\
        },
        .{
            "default.toml",
            \\[tasks.default]
            \\cmd = "echo by default"
            \\
            \\[tasks.other]
            \\cmd = "false"
            \\
        },
        .{
            "several.toml",
            \\[tasks.a]
            \\cmd = "false"
            \\
            \\[tasks.b]
            \\cmd = "false"
            \\
        },
        .{
            "wrong.toml",
            \\[tasks.a]
            \\cmd = 3
            \\
        },
        .{ "empty/file", "" },
    });
    defer folder.deinit();
    try folder.expectAll(&.{
        .{ .args = &.{ "--config", "one.toml" }, .stdout =
        \\only
        \\✓ only (Nms)
        \\
        },
        .{ .args = &.{ "--config", "one.toml", "--dry-run" }, .stdout =
        \\Dry run — execution plan:
        \\  Level 0  [?] → only  [~Nms (avg), N-Nms range]
        \\
        \\Estimated total time: → Nms
        \\
        \\No tasks were executed.
        \\
        },
        .{ .args = &.{ "--config", "default.toml", "-q" }, .stdout = "by default\n" },
        // Several tasks, and none of them is the default.
        .{ .args = &.{ "--config", "several.toml" }, .stdout = overview },
        .{ .args = &.{ "--config", "wrong.toml" }, .code = 1, .stderr =
        \\error: wrong.toml:2:1: tasks.a.cmd: expected string, found int
        \\✗ Config: Failed to load wrong.toml: TypeMismatch
        \\
        },
        .{ .args = &.{ "--config", "none.toml" }, .code = 1, .stderr =
        \\✗ Config: none.toml not found
        \\
        \\  Hint: Run 'zr init' to create a new configuration file
        \\
        },
        .{ .args = &.{ "--config", "default.toml", "--jobs" }, .code = 1, .stderr =
        \\✗ --jobs: missing value
        \\
        \\  Hint: zr --jobs <n> <command>
        \\
        },
    });
}

test "no such command" {
    const settings =
        \\[tasks.build]
        \\cmd = "false"
        \\
    ;
    try expectAll(settings, &.{
        .{ .args = &.{ "rnu", "build" }, .code = 1, .stderr =
        \\✗ Unknown command: rnu
        \\
        \\  Did you mean?
        \\    zr run
        \\    zr env
        \\
        \\  Hint: zr --help shows all commands
        \\
        },
        .{ .args = &.{"wrkflow"}, .code = 1, .stderr =
        \\✗ Unknown command: wrkflow
        \\
        \\  Did you mean?
        \\    zr workflow
        \\
        \\  Hint: zr --help shows all commands
        \\
        },
        .{ .args = &.{"한글"}, .code = 1, .stderr =
        \\✗ Unknown command: 한글
        \\
        \\  Hint: zr --help shows all commands
        \\
        },
        .{ .args = &.{"Xq9"}, .code = 1, .stderr =
        \\✗ Unknown command: Xq9
        \\
        \\  Hint: zr --help shows all commands
        \\
        },
        .{ .args = &.{"--lst"}, .code = 1, .stderr =
        \\✗ Unknown option: --lst
        \\
        \\  Hint: zr --help shows the options of all commands
        \\
        },
        .{ .args = &.{"-x"}, .code = 1, .stderr =
        \\✗ Unknown option: -x
        \\
        \\  Hint: zr --help shows the options of all commands
        \\
        },
        .{ .args = &.{"--"}, .code = 1, .stderr =
        \\✗ Unknown option: --
        \\
        \\  Hint: zr --help shows the options of all commands
        \\
        },
    });
}

test "where the options can stand" {
    var folder: Folder = try .init(&.{
        .{
            "zr.toml",
            \\[tasks.say]
            \\cmd = "echo \"said: $ZR_ARGS\""
            \\
            \\[tasks.build]
            \\cmd = "false"
            \\
            \\[profiles.live]
            \\
        },
        .{
            "other.toml",
            \\[tasks.say]
            \\cmd = "echo \"another: $ZR_ARGS\""
            \\
        },
    });
    defer folder.deinit();
    try folder.expectAll(&.{
        .{ .args = &.{ "--config", "other.toml", "run", "say" }, .stdout =
        \\another: 
        \\✓ say (Nms)
        \\
        },
        .{ .args = &.{ "run", "--config=other.toml", "say" }, .stdout =
        \\another: 
        \\✓ say (Nms)
        \\
        },
        .{ .args = &.{ "run", "say", "--config", "other.toml" }, .stdout =
        \\another: 
        \\✓ say (Nms)
        \\
        },
        .{ .args = &.{ "run", "say", "-j2", "-plive", "-ftext" }, .stdout =
        \\said: 
        \\✓ say (Nms)
        \\
        },
        .{ .args = &.{ "-flist", "run", "say" }, .code = 1, .stderr =
        \\✗ --format: unknown format 'list'
        \\
        \\  Hint: text or json
        \\
        },
        // After `--` they are for the task.
        .{ .args = &.{ "run", "say", "--", "--config", "other.toml", "-n", "--jobs=0" }, .stdout =
        \\said: --config other.toml -n --jobs=0
        \\✓ say (Nms)
        \\
        },
        .{ .args = &.{ "run", "say", "-n", "--", "--quiet" }, .stdout =
        \\Dry run — execution plan:
        \\  Level 0  [?] → say  [~Nms (avg), N-Nms range]
        \\
        \\Estimated total time: → Nms
        \\
        \\No tasks were executed.
        \\
        \\CLI env overrides:
        \\  ZR_ARGS=--quiet
        \\
        },
        // A shell function with "$*" makes one word of all.
        .{ .args = &.{"run say"}, .stdout =
        \\said: 
        \\✓ say (Nms)
        \\
        },
        .{ .args = &.{ "run  say", "--config", "other.toml" }, .stdout =
        \\another: 
        \\✓ say (Nms)
        \\
        },
        .{ .args = &.{ "--config", "other.toml", "run say -n" }, .stdout =
        \\Dry run — execution plan:
        \\  Level 0  [?] → say  [~Nms (avg), N-Nms range]
        \\
        \\Estimated total time: → Nms
        \\
        \\No tasks were executed.
        \\
        },
        .{ .args = &.{"foo bar"}, .code = 1, .stderr =
        \\✗ Unknown command: foo
        \\
        \\  Hint: zr --help shows all commands
        \\
        },
        // An option that the command has too is the one of the command.
        .{ .args = &.{ "workspace", "run", "--affected", "main" }, .code = 1, .stderr =
        \\✗ workspace run: missing task name
        \\
        \\  Hint: zr workspace run --help
        \\
        },
    });
}

test "a wrong value, or none" {
    const settings =
        \\[tasks.build]
        \\cmd = "false"
        \\
    ;
    try expectAll(settings, &.{
        .{
            .args = &.{ "run", "build", "--jobs=0" },
            .code = 1,
            .stderr = "✗ --jobs: it needs a number of 1 or more, not '0'\n",
        },
        .{
            .args = &.{ "run", "build", "--jobs", "x" },
            .code = 1,
            .stderr = "✗ --jobs: it needs a number of 1 or more, not 'x'\n",
        },
        .{
            .args = &.{ "run", "build", "-j", "-1" },
            .code = 1,
            .stderr = "✗ --jobs: it needs a number of 1 or more, not '-1'\n",
        },
        .{ .args = &.{ "run", "build", "--jobs" }, .code = 1, .stderr =
        \\✗ --jobs: missing value
        \\
        \\  Hint: zr --jobs <n> <command>
        \\
        },
        .{
            .args = &.{ "run", "build", "-j0" },
            .code = 1,
            .stderr = "✗ --jobs: it needs a number of 1 or more, not '0'\n",
        },
        .{ .args = &.{ "run", "build", "-qn" } },
        .{ .args = &.{ "run", "build", "-j" }, .code = 1, .stderr =
        \\✗ --jobs: missing value
        \\
        \\  Hint: zr --jobs <n> <command>
        \\
        },
        .{ .args = &.{"--profile"}, .code = 1, .stderr =
        \\✗ --profile: missing value
        \\
        \\  Hint: zr --profile <name> <command>
        \\
        },
        .{ .args = &.{ "list", "--config" }, .code = 1, .stderr =
        \\✗ --config: missing value
        \\
        \\  Hint: zr --config <path> <command>
        \\
        },
        .{ .args = &.{ "list", "--affected" }, .code = 1, .stderr =
        \\✗ --affected: missing value
        \\
        \\  Hint: zr --affected <ref> <command>
        \\
        },
        .{ .args = &.{ "list", "--format", "yaml" }, .code = 1, .stderr =
        \\✗ --format: unknown format 'yaml'
        \\
        \\  Hint: text or json
        \\
        },
        .{ .args = &.{ "list", "-f" }, .code = 1, .stderr =
        \\✗ --format: missing value
        \\
        \\  Hint: zr --format <text|json> <command>
        \\
        },
        .{
            .args = &.{ "list", "--context", "101" },
            .code = 1,
            .stderr = "✗ --context: it needs a number from 0 to 100, not '101'\n",
        },
        .{
            .args = &.{ "list", "-C", "few" },
            .code = 1,
            .stderr = "✗ --context: it needs a number from 0 to 100, not 'few'\n",
        },
        .{ .args = &.{ "list", "--grep" }, .code = 1, .stderr =
        \\✗ --grep: missing value
        \\
        \\  Hint: zr --grep <text> <command>
        \\
        },
        .{ .args = &.{ "list", "--grep-v" }, .code = 1, .stderr =
        \\✗ --grep-v: missing value
        \\
        \\  Hint: zr --grep-v <text> <command>
        \\
        },
        .{ .args = &.{ "list", "--highlight" }, .code = 1, .stderr =
        \\✗ --highlight: missing value
        \\
        \\  Hint: zr --highlight <text> <command>
        \\
        },
        .{ .args = &.{ "list", "--quiet=yes" }, .code = 1, .stderr =
        \\✗ list: unknown option --quiet=yes
        \\
        \\  Hint: zr list --help
        \\
        },
        .{ .args = &.{ "--quiet=yes", "list" }, .code = 1, .stderr =
        \\✗ Unknown option: --quiet=yes
        \\
        \\  Hint: zr --help shows the options of all commands
        \\
        },
    });
}

// Commands that would ignore an option say so.
test "an option that means nothing to a command" {
    const settings =
        \\[tasks.build]
        \\cmd = "false"
        \\
        \\[workflows.all]
        \\stages = [{ name = "one", tasks = ["build"] }]
        \\
    ;
    try expectAll(settings, &.{
        .{ .args = &.{ "--affected", "main", "run", "build" }, .code = 1, .stderr =
        \\✗ run: --affected is for workspaces and repositories
        \\
        \\  Hint: zr --affected origin/main workspace run <task>
        \\
        },
        .{ .args = &.{ "--affected", "main", "list" }, .code = 1, .stderr =
        \\✗ list: --affected is for workspaces and repositories
        \\
        \\  Hint: zr --affected origin/main workspace run <task>
        \\
        },
        .{ .args = &.{ "--affected", "main" }, .code = 1, .stderr =
        \\✗ run: --affected is for workspaces and repositories
        \\
        \\  Hint: zr --affected origin/main workspace run <task>
        \\
        },
        .{ .args = &.{ "--affected", "main", "w/all" }, .code = 1, .stderr =
        \\✗ workflow: --affected is for workspaces and repositories
        \\
        \\  Hint: zr --affected origin/main workspace run <task>
        \\
        },
        .{ .args = &.{ "--affected", "main", "!!" }, .code = 1, .stderr =
        \\✗ run: --affected is for workspaces and repositories
        \\
        \\  Hint: zr --affected origin/main workspace run <task>
        \\
        },
        .{ .args = &.{ "run", "build", "--dry-run" }, .stdout =
        \\Dry run — execution plan:
        \\  Level 0  [?] → build
        \\
        \\No tasks were executed.
        \\
        },
        .{ .args = &.{ "watch", "build", "--dry-run" }, .code = 1, .stderr =
        \\✗ watch: this command has no preview for --dry-run, so nothing was run or changed
        \\
        \\  Hint: Run it without --dry-run to do it for real
        \\
        },
        .{ .args = &.{ "history", "--dry-run" }, .code = 1, .stderr =
        \\✗ history: this command has no preview for --dry-run, so nothing was run or changed
        \\
        \\  Hint: Run it without --dry-run to do it for real
        \\
        },
        .{ .args = &.{ "history", "clear", "--dry-run" }, .code = 1, .stderr =
        \\✗ history: this command has no preview for --dry-run, so nothing was run or changed
        \\
        \\  Hint: Run it without --dry-run to do it for real
        \\
        },
        .{ .args = &.{ "alias", "add", "b", "build", "--dry-run" }, .code = 1, .stderr =
        \\✗ alias: this command has no preview for --dry-run, so nothing was run or changed
        \\
        \\  Hint: Run it without --dry-run to do it for real
        \\
        },
        .{ .args = &.{ "cd", "build", "--dry-run" }, .code = 1, .stderr =
        \\✗ cd: this command has no preview for --dry-run, so nothing was run or changed
        \\
        \\  Hint: Run it without --dry-run to do it for real
        \\
        },
        .{ .args = &.{ "cache", "clear", "--dry-run" }, .code = 1, .stderr =
        \\✗ cache: this command has no preview for --dry-run, so nothing was run or changed
        \\
        \\  Hint: Run it without --dry-run to do it for real
        \\
        },
        .{ .args = &.{ "workspace", "sync", "--dry-run" }, .code = 1, .stderr =
        \\✗ workspace: this command has no preview for --dry-run, so nothing was run or changed
        \\
        \\  Hint: Run it without --dry-run to do it for real
        \\
        },
        .{ .args = &.{ "workspace", "--dry-run" }, .code = 1, .stderr =
        \\✗ workspace: this command has no preview for --dry-run, so nothing was run or changed
        \\
        \\  Hint: Run it without --dry-run to do it for real
        \\
        },
        .{ .args = &.{ "repo", "sync", "--dry-run" }, .code = 1, .stderr =
        \\✗ repo: this command has no preview for --dry-run, so nothing was run or changed
        \\
        \\  Hint: Run it without --dry-run to do it for real
        \\
        },
        .{ .args = &.{ "upgrade", "--dry-run" }, .code = 1, .stderr =
        \\✗ upgrade: this command has no preview for --dry-run, so nothing was run or changed
        \\
        \\  Hint: Run it without --dry-run to do it for real
        \\
        },
        .{ .args = &.{ "completion", "bash", "--dry-run" }, .code = 1, .stderr =
        \\✗ completion: this command has no preview for --dry-run, so nothing was run or changed
        \\
        \\  Hint: Run it without --dry-run to do it for real
        \\
        },
        .{ .args = &.{ "shell-hook", "bash", "--dry-run" }, .code = 1, .stderr =
        \\✗ shell-hook: this command has no preview for --dry-run, so nothing was run or changed
        \\
        \\  Hint: Run it without --dry-run to do it for real
        \\
        },
        .{
            .args = &.{ "show", "build", "--format", "json" },
            .code = 1,
            .stderr = "✗ show: this command prints no JSON\n",
        },
        .{
            .args = &.{ "which", "build", "--format", "json" },
            .code = 1,
            .stderr = "✗ which: this command prints no JSON\n",
        },
        .{
            .args = &.{ "w/all", "--format", "json" },
            .code = 1,
            .stderr = "✗ workflow: this command prints no JSON\n",
        },
        .{
            .args = &.{ "workflow", "all", "--format", "json" },
            .code = 1,
            .stderr = "✗ workflow: this command prints no JSON\n",
        },
        .{
            .args = &.{ "watch", "build", "--format", "json" },
            .code = 1,
            .stderr = "✗ watch: this command prints no JSON\n",
        },
        .{
            .args = &.{ "validate", "--format", "json" },
            .code = 1,
            .stderr = "✗ validate: this command prints no JSON\n",
        },
        .{
            .args = &.{ "env", "--format", "json" },
            .code = 1,
            .stderr = "✗ env: this command prints no JSON\n",
        },
        .{
            .args = &.{ "version", "--format=json" },
            .code = 1,
            .stderr = "✗ version: this command prints no JSON\n",
        },
    });
}

test "--profile counts for every command" {
    var folder: Folder = try .init(&.{
        .{
            "zr.toml",
            \\include = ["more.toml"]
            \\
            \\[vars]
            \\who = "nobody"
            \\
            \\[tasks.greet]
            \\cmd = "echo hello {{who}} from $PLACE"
            \\env = { PLACE = "here" }
            \\
            \\[tasks.all]
            \\deps = ["greet"]
            \\
            \\[workflows.flow]
            \\stages = [{ name = "one", tasks = ["greet"] }]
            \\
            \\[profiles.live]
            \\description = "For those who pay"
            \\env = { PLACE = "far away" }
            \\vars = { who = "world" }
            \\
            \\[profiles.live.tasks.greet]
            \\env = { MORE = "1" }
            \\
            \\[profiles.quiet.vars]
            \\other = "new"
            \\
        },
        .{
            "more.toml",
            \\[tasks.more]
            \\cmd = "echo {{who}}"
            \\
        },
    });
    defer folder.deinit();
    try folder.expectAll(&.{
        .{ .args = &.{ "list", "--profiles" }, .stdout =
        \\live  For those who pay
        \\quiet
        \\
        },
        .{ .args = &.{ "--profile", "live", "run", "greet" }, .stdout =
        \\hello world from far away
        \\✓ greet (Nms)
        \\
        },
        .{ .args = &.{ "run", "more", "-p", "live" }, .stdout =
        \\world
        \\✓ more (Nms)
        \\
        },
        .{ .args = &.{ "run", "more", "-p", "quiet" }, .stdout =
        \\nobody
        \\✓ more (Nms)
        \\
        },
        .{ .args = &.{ "run", "more" }, .stdout =
        \\nobody
        \\✓ more (Nms)
        \\
        },
        .{ .args = &.{ "-p", "live", "workflow", "flow" }, .stdout =
        \\Workflow: flow
        \\
        \\→ Stage: one
        \\hello world from far away
        \\  ✓ greet (Nms)
        \\  Stage 'one' done (Nms)
        \\
        \\✓ Workflow 'flow' completed (Nms)
        \\
        },
        .{ .args = &.{ "-p", "live", "w/flow" }, .stdout =
        \\Workflow: flow
        \\
        \\→ Stage: one
        \\hello world from far away
        \\  ✓ greet (Nms)
        \\  Stage 'one' done (Nms)
        \\
        \\✓ Workflow 'flow' completed (Nms)
        \\
        },
        .{ .args = &.{ "-p", "live", "explain", "all" }, .stdout =
        \\2 tasks for all:
        \\
        \\1. greet  [~Nms (avg), N-Nms range]
        \\   cmd = "echo hello {{who}} from $PLACE"
        \\   env = { PLACE = "far away", MORE = "1" }
        \\
        \\2. all
        \\   deps = ["greet"]
        \\   env = { PLACE = "far away" }
        \\
        \\Estimated total time: → Nms
        \\
        },
        .{ .args = &.{ "-p", "live", "show", "greet" }, .stdout =
        \\[tasks.greet]
        \\cmd = "echo hello {{who}} from $PLACE"
        \\env = { PLACE = "far away", MORE = "1" }
        \\
        },
        .{ .args = &.{ "-p", "live", "which", "more" }, .stdout =
        \\FOLDER/more.toml
        \\
        \\[tasks.more]
        \\cmd = "echo {{who}}"
        \\env = { PLACE = "far away" }
        \\
        },
        .{ .args = &.{ "-p", "live", "list" }, .stdout =
        \\Tasks:
        \\  [a] → all
        \\  [g] → greet                 [~Nms (avg), N-Nms range]
        \\  [m] → more                  [~Nms (avg), N-Nms range]
        \\
        \\Workflows:
        \\  → flow                 (1 stages)
        \\
        },
        .{ .args = &.{ "-p", "live", "status" }, .stdout =
        \\Settings  FOLDER/zr.toml
        \\Tasks     3
        \\Last run  ✓ more, just now
        \\
        },
        .{
            .args = &.{ "-p", "live", "validate" },
            .stdout = "✓ Configuration valid: 3 tasks, 1 workflow\n",
        },
        .{ .args = &.{ "-p", "live", "graph" }, .stdout =
        \\Dependency Graph:
        \\
        \\  Level 0:
        \\    → greet
        \\    → more
        \\  Level 1:
        \\    → all -> [greet]
        \\
        },
        .{ .args = &.{ "-p", "live", "cache", "status" }, .stdout =
        \\Cache Statistics
        \\
        \\  Location:     FOLDER/.zr/cache
        \\  Entries:      0
        \\  Total Size:   0B
        \\
        },
        .{ .args = &.{ "-p", "live", "tags" }, .stdout = "No tags\n" },
        // One that is not there.
        .{ .args = &.{ "-p", "nobody" }, .code = 1, .stderr = no_profile },
        .{ .args = &.{ "-p", "nobody", "run", "greet" }, .code = 1, .stderr = no_profile },
        .{ .args = &.{ "-p", "nobody", "list" }, .code = 1, .stderr = no_profile },
        .{ .args = &.{ "-p", "nobody", "status" }, .code = 1, .stderr = no_profile },
        .{ .args = &.{ "-p", "nobody", "validate" }, .code = 1, .stderr = no_profile },
        .{ .args = &.{ "-p", "nobody", "graph" }, .code = 1, .stderr = no_profile },
        .{ .args = &.{ "-p", "nobody", "tags" }, .code = 1, .stderr = no_profile },
        .{ .args = &.{ "-p", "nobody", "cd", "more" }, .code = 1, .stderr = no_profile },
        .{ .args = &.{ "-p", "nobody", "w/flow" }, .code = 1, .stderr = no_profile },
        .{ .args = &.{ "-p", "nobody", "show", "greet" }, .code = 1, .stderr = no_profile },
        .{ .args = &.{ "-p", "nobody", "which", "greet" }, .code = 1, .stderr = no_profile },
        .{ .args = &.{ "-p", "nobody", "explain", "greet" }, .code = 1, .stderr = no_profile },
        .{ .args = &.{ "-p", "nobody", "env", "--task", "all" }, .code = 1, .stderr = no_profile },
        .{ .args = &.{ "-p", "nobody", "watch", "greet" }, .code = 1, .stderr = no_profile },
        .{ .args = &.{ "-p", "nobody", "help", "greet" }, .code = 1, .stderr = no_profile },
        .{ .args = &.{ "-p", "nobody", "version" }, .stdout = version },
    });
}

test "no zr.toml" {
    var folder: Folder = try .initAway();
    defer folder.deinit();
    try folder.expectAll(&.{
        .{ .args = &.{"list"}, .code = 1, .stderr = no_config },
        .{ .args = &.{ "run", "build" }, .code = 1, .stderr = no_config },
        .{ .args = &.{"status"}, .code = 1, .stderr = no_config },
        .{ .args = &.{"tags"}, .code = 1, .stderr = no_config },
        .{ .args = &.{"validate"}, .code = 1, .stderr = no_config },
        .{ .args = &.{ "cd", "a" }, .code = 1, .stderr = no_config },
        .{ .args = &.{"w/all"}, .code = 1, .stderr = no_config },
        .{ .args = &.{"-q"} },
    });
}

// They are on stderr, where what the task prints can be told from them.
test "--verbose shows the commands" {
    var folder: Folder = try .init(&.{
        .{
            "zr.toml",
            \\[tasks.setup]
            \\cmd = "echo setup"
            \\
            \\[tasks.build]
            \\cmd = "echo {{key}} $KEY && exit $CODE"
            \\deps = ["setup"]
            \\env = { KEY = "geheim", CODE = "3" }
            \\secrets = ["KEY"]
            \\retry = { max = 1 }
            \\hooks = [{ cmd = "echo started", point = "before" }]
            \\
            \\[tasks.lines]
            \\cmd = """
            \\echo one
            \\echo two
            \\"""
            \\
            \\[tasks.kept]
            \\cmd = "true"
            \\generates = ["made"]
            \\
            \\[vars]
            \\key = "geheim"
            \\
            \\[workflows.all]
            \\stages = [{ name = "one", tasks = ["setup"] }]
            \\
        },
        .{ "made", "" },
    });
    defer folder.deinit();
    try folder.expectAll(&.{
        .{
            .args = &.{ "run", "build", "-v" },
            .code = 1,
            .stdout =
            \\setup
            \\started
            \\*** ***
            \\*** ***
            \\✓ setup (Nms)
            \\2 tasks  v 1 passed  x 1 failed  (Nms)
            \\
            ,
            .stderr =
            \\[setup] $ echo setup
            \\[build] $ echo started
            \\[build] $ echo *** $KEY && exit $CODE
            \\[build] $ echo *** $KEY && exit $CODE
            \\✗ build (exit: 3, 2 tries)
            \\
            ,
        },
        .{
            .args = &.{ "-v", "run", "lines" },
            .stdout =
            \\one
            \\two
            \\✓ lines (Nms)
            \\
            ,
            .stderr =
            \\[lines] $ echo one
            \\echo two
            \\
            ,
        },
        .{ .args = &.{ "-v", "run", "kept" }, .stdout = "- kept (up to date)\n" },
        .{
            .args = &.{ "-v", "workflow", "all" },
            .stdout =
            \\Workflow: all
            \\
            \\→ Stage: one
            \\setup
            \\  ✓ setup (Nms)
            \\  Stage 'one' done (Nms)
            \\
            \\✓ Workflow 'all' completed (Nms)
            \\
            ,
            .stderr = "[setup] $ echo setup\n",
        },
        .{ .args = &.{ "-v", "--dry-run", "run", "build" }, .stdout =
        \\Dry run — execution plan:
        \\  Level 0  [?] → setup
        \\  Level 1  [?] → build  [~Nms (avg), N-Nms range]
        \\
        \\Estimated total time: → Nms
        \\
        \\No tasks were executed.
        \\
        \\Secrets required:
        \\  build: KEY
        \\
        },
        .{
            .args = &.{ "run", "setup", "-v", "--format", "json" },
            .stdout = "{\"success\":true,\"elapsed_ms\":N,\"tasks\":[{\"name\":\"setup\"," ++
                "\"success\":true,\"exit_code\":0,\"duration_ms\":N,\"skipped\":false}]}\n",
            .stderr =
            \\[setup] $ echo setup
            \\setup
            \\
            ,
        },
    });
}
