//! What zr says about a task without running it: `zr show`, `zr which` and `zr explain`.

const Folder = @import("folder.zig").Folder;
const expectAll = @import("folder.zig").expectAll;

// What is shown could stand in a zr.toml.
test "zr show" {
    const settings =
        \\[tasks.dep]
        \\cmd = "true"
        \\
        \\[tasks."a.b c"]
        \\cmd = "echo \"x\\y\"\n# 한글"
        \\cwd = "/tmp"
        \\description = { short = "One", long = "One\nand two" }
        \\outputs = { "x/y" = "z" }
        \\deps_serial = ["dep"]
        \\deps_if = [{ task = "dep", condition = "env.X == \"1\"" }]
        \\env = { A = "1", "B C" = "\"" }
        \\env_file = [".env"]
        \\timeout_ms = 5000
        \\allow_failure = true
        \\retry_max = 2
        \\retry_delay_ms = 1000
        \\retry_backoff = true
        \\retry_backoff_multiplier = 1.5
        \\retry_on_codes = [3, 4]
        \\cache = true
        \\tags = ["ci", "test"]
        \\watch = { debounce_ms = 50, patterns = ["*.c"] }
        \\hooks = [{ cmd = "true", point = "before", failure_strategy = "abort_task" }]
        \\output_mode = "buffer"
        \\task_params = [{ name = "p", type = "number", default = "3" }]
        \\notify_on = "failure"
        \\input_prompt = [{ name = "q", choices = ["a", "b"], secret = true }]
        \\confirm = true
        \\share_output = true
        \\priority = -3
        \\
    ;
    try expectAll(settings, &.{
        .{ .args = &.{ "show", "dep" }, .stdout =
        \\[tasks.dep]
        \\cmd = "true"
        \\
        },
        .{ .args = &.{ "show", "a.b c" }, .stdout =
        \\[tasks."a.b c"]
        \\cmd = "echo \"x\\y\"\n# 한글"
        \\cwd = "/tmp"
        \\description = { short = "One", long = "One\nand two" }
        \\outputs = { "x/y" = "z" }
        \\deps_serial = ["dep"]
        \\deps_if = [{ task = "dep", condition = "env.X == \"1\"" }]
        \\env = { A = "1", "B C" = "\"" }
        \\env_file = [".env"]
        \\share_output = true # in ZR_OUTPUT_A_B_C
        \\timeout_ms = 5000
        \\allow_failure = true
        \\retry_max = 2
        \\retry_delay_ms = 1000
        \\retry_backoff = true
        \\retry_backoff_multiplier = 1.5
        \\retry_on_codes = [3, 4]
        \\cache = true
        \\tags = ["ci", "test"]
        \\watch = { debounce_ms = 50, patterns = ["*.c"] }
        \\hooks = [{ cmd = "true", point = "before", failure_strategy = "abort_task" }]
        \\output_mode = "buffer"
        \\task_params = [{ name = "p", type = "number", default = "3" }]
        \\notify_on = "failure"
        \\input_prompt = [{ name = "q", prompt = "q", choices = ["a", "b"], secret = true }]
        \\confirm = true
        \\priority = -3
        \\
        },
        .{ .args = &.{ "show", "deb" }, .code = 1, .stderr =
        \\✗ show: Task 'deb' not found
        \\
        \\  Did you mean?
        \\    dep
        \\
        \\
        },
        .{ .args = &.{"show"}, .code = 1, .stderr =
        \\✗ show: missing task name
        \\
        \\  Hint: zr show --help
        \\
        },
        .{ .args = &.{ "show", "--help" }, .stdout =
        \\Usage: zr show <task> [options]
        \\
        \\Shows all settings of a task, or what it has written into its `output_file`.
        \\
        \\The settings have the form of a zr.toml, with those from a template or a mixin.
        \\
        \\Options:
        \\  --output           Show what the task has written
        \\  -h, --help         Show this help
        \\
        \\Options for --output:
        \\  --search <text>    Only lines with this text, and mark it
        \\  --filter <text>    Only lines with this text
        \\  --head <n>         Only the first n lines
        \\  --tail <n>         Only the last n lines
        \\  --follow           Go on while the file grows
        \\  --no-pager         Print a long text at once
        \\
        },
    });
}

// What a task has from other sections, and what a profile changes.
test "the settings of a task from everywhere" {
    var folder: Folder = try .init(&.{
        .{
            "zr.toml",
            \\include = ["more/tasks.toml"]
            \\
            \\[vars]
            \\who = "nobody"
            \\
            \\[tasks.login]
            \\cmd = "login {{token}}"
            \\input_prompt = [{ name = "token", default = "geheim", secret = true }]
            \\hooks = [{ cmd = "true", point = "before", env = { Q = "r" } }]
            \\
            \\[mixins.slow]
            \\timeout = "2m"
            \\env = { TOKEN = "geheim", KEY = "geheim", PLACE = "far" }
            \\
            \\[templates.say]
            \\cmd = "echo {{word}}"
            \\params = ["word"]
            \\
            \\[tasks.greet]
            \\template = "say"
            \\params = { word = "hello" }
            \\mixins = ["slow"]
            \\secrets = ["TOKEN"]
            \\redact = ["KEY"]
            \\aliases = ["hi"]
            \\
            \\[tasks.path]
            \\cmd = "echo $PLACE"
            \\cwd = "/tmp"
            \\env = { PLACE = "home" }
            \\
            \\[profiles.prod]
            \\vars = { who = "all", what = "it" }
            \\env = { PLACE = "${PLACE}/prod" }
            \\
            \\[profiles.prod.tasks.path]
            \\cmd = "echo prod $PLACE"
            \\cwd = "/"
            \\env = { PLACE = "${PLACE}/path" }
            \\
        },
        .{
            "more/tasks.toml",
            \\include = ["../last.toml"]
            \\[tasks.included]
            \\cmd = "echo included"
            \\deps = ["last"]
            \\
        },
        .{
            "last.toml",
            \\[tasks.last]
            \\cmd = "echo last"
            \\
        },
    });
    defer folder.deinit();
    try folder.expectAll(&.{
        .{ .args = &.{ "show", "hi" }, .stdout =
        \\[tasks.greet]
        \\cmd = "echo hello"
        \\env = { TOKEN = "***", KEY = "***", PLACE = "far" }
        \\secrets = ["TOKEN"]
        \\timeout_ms = 120000
        \\template = "say"
        \\params = { word = "hello" }
        \\mixins = ["slow"]
        \\aliases = ["hi"]
        \\redact = ["KEY"]
        \\
        },
        .{ .args = &.{ "show", "login" }, .stdout =
        \\[tasks.login]
        \\cmd = "login {{token}}"
        \\hooks = [{ cmd = "true", point = "before", env = { Q = "r" } }]
        \\input_prompt = [{ name = "token", prompt = "token", default = "***", secret = true }]
        \\
        },
        .{ .args = &.{ "show", "path" }, .stdout =
        \\[tasks.path]
        \\cmd = "echo $PLACE"
        \\cwd = "/tmp"
        \\env = { PLACE = "home" }
        \\
        },
        .{ .args = &.{ "--profile", "prod", "show", "path" }, .stdout =
        \\[tasks.path]
        \\cmd = "echo prod $PLACE"
        \\cwd = "/"
        \\env = { PLACE = "home/prod/path" }
        \\
        },
        .{ .args = &.{ "--profile", "prod", "explain", "path" }, .stdout =
        \\1 task for path:
        \\
        \\1. path
        \\   cmd = "echo prod $PLACE"
        \\   cwd = "/"
        \\   env = { PLACE = "home/prod/path" }
        \\
        },
        .{ .args = &.{ "--profile=none", "which", "path" }, .code = 1, .stderr =
        \\✗ profile: 'none' not found in FOLDER/zr.toml
        \\
        \\  Hint: Add [profiles.none] to your zr.toml
        \\
        },
        .{
            .args = &.{ "which", "gree" },
            .stdout =
            \\FOLDER/zr.toml
            \\
            \\[tasks.greet]
            \\cmd = "echo hello"
            \\env = { TOKEN = "***", KEY = "***", PLACE = "far" }
            \\secrets = ["TOKEN"]
            \\timeout_ms = 120000
            \\template = "say"
            \\params = { word = "hello" }
            \\mixins = ["slow"]
            \\aliases = ["hi"]
            \\redact = ["KEY"]
            \\
            ,
            .stderr = "Resolved 'gree' → 'greet'\n",
        },
        .{ .args = &.{ "which", "included" }, .stdout =
        \\FOLDER/more/tasks.toml
        \\
        \\[tasks.included]
        \\cmd = "echo included"
        \\deps = ["last"]
        \\
        },
        .{ .args = &.{ "which", "last" }, .stdout =
        \\FOLDER/last.toml
        \\
        \\[tasks.last]
        \\cmd = "echo last"
        \\
        },
        .{ .args = &.{ "which", "none" }, .code = 1, .stderr =
        \\✗ which: Task 'none' not found
        \\
        \\  Hint: Run 'zr list' to see available tasks
        \\
        },
        .{ .args = &.{ "list", "--source" }, .stdout =
        \\Tasks:
        \\  [g] → greet                [aliases: hi]
        \\  [i] → included             [more/tasks.toml]
        \\  [la] → last                 [last.toml]
        \\  [lo] → login
        \\  [p] → path
        \\
        },
    });
}

test "zr explain" {
    const settings =
        \\[tasks.setup]
        \\cmd = "echo setup"
        \\
        \\[tasks.first]
        \\cmd = "echo first"
        \\
        \\[tasks.generate]
        \\cmd = "echo generate"
        \\share_output = true
        \\
        \\[tasks.build]
        \\cmd = "echo build $API_KEY"
        \\description = "Build it"
        \\deps = ["generate", "setup"]
        \\deps_serial = ["first"]
        \\timeout = "90s"
        \\env = { API_KEY = "geheim", MODE = "fast" }
        \\redact = ["API_KEY"]
        \\required_env = ["HOME"]
        \\skip_if = "env.CI == 'never'"
        \\sources = ["src/**"]
        \\
        \\[tasks.test]
        \\cmd = "echo test {{stage}}"
        \\deps = ["build"]
        \\deps_if = [{ task = "extra", condition = "params.stage == 'live'" }]
        \\deps_optional = ["lint", "missing"]
        \\params = [{ name = "stage" }]
        \\
        \\[tasks.lint]
        \\cmd = "echo lint"
        \\priority = 5
        \\
        \\[tasks.extra]
        \\cmd = "echo extra"
        \\
        \\[tasks.left]
        \\cmd = "echo left"
        \\deps = ["right"]
        \\
        \\[tasks.right]
        \\cmd = "echo right"
        \\deps = ["left"]
        \\
    ;
    try expectAll(settings, &.{
        .{ .args = &.{ "explain", "setup" }, .stdout =
        \\1 task for setup:
        \\
        \\1. setup
        \\   cmd = "echo setup"
        \\
        },
        .{ .args = &.{ "explain", "test" }, .stdout =
        \\6 tasks for test:
        \\
        \\1. lint
        \\   cmd = "echo lint"
        \\   priority = 5
        \\
        \\2. first
        \\   cmd = "echo first"
        \\
        \\3. generate
        \\   cmd = "echo generate"
        \\   share_output = true # in ZR_OUTPUT_GENERATE
        \\
        \\4. setup
        \\   cmd = "echo setup"
        \\
        \\5. build
        \\   cmd = "echo build $API_KEY"
        \\   description = "Build it"
        \\   deps = ["generate", "setup"]
        \\   deps_serial = ["first"]
        \\   env = { API_KEY = "***", MODE = "fast" }
        \\   required_env = ["HOME"]
        \\   timeout_ms = 90000
        \\   skip_if = "env.CI == 'never'"
        \\   sources = ["src/**"]
        \\   redact = ["API_KEY"]
        \\
        \\6. test
        \\   cmd = "echo test {{stage}}"
        \\   deps = ["build"]
        \\   deps_if = [{ task = "extra", condition = "params.stage == 'live'" }]
        \\   deps_optional = ["lint", "missing"]
        \\   task_params = [{ name = "stage" }]
        \\
        },
        .{
            .args = &.{ "explain", "tes", "buil", "--tree" },
            .stdout =
            \\test
            \\├── build
            \\│   ├── generate
            \\│   ├── setup
            \\│   └── first
            \\└── lint
            \\build (see above)
            \\
            ,
            .stderr =
            \\Resolved 'tes' → 'test'
            \\Resolved 'buil' → 'build'
            \\
            ,
        },
        .{ .args = &.{ "explain", "lint", "setup" }, .stdout =
        \\2 tasks for lint, setup:
        \\
        \\1. lint
        \\   cmd = "echo lint"
        \\   priority = 5
        \\
        \\2. setup
        \\   cmd = "echo setup"
        \\
        },
        .{
            .args = &.{ "explain", "test", "--json" },
            .stdout = "{\"tasks\":[{\"name\":\"lint\",\"cmd\":\"echo lint\",\"deps\":[]}," ++
                "{\"name\":\"first\",\"cmd\":\"echo first\",\"deps\":[]}," ++
                "{\"name\":\"generate\",\"cmd\":\"echo generate\",\"deps\":[]," ++
                "\"share_output_env_var\":\"ZR_OUTPUT_GENERATE\"}," ++
                "{\"name\":\"setup\",\"cmd\":\"echo setup\",\"deps\":[]}," ++
                "{\"name\":\"build\",\"cmd\":\"echo build $API_KEY\"," ++
                "\"deps\":[\"generate\",\"setup\",\"first\"],\"redact\":[\"API_KEY\"]}," ++
                "{\"name\":\"test\",\"cmd\":\"echo test {{stage}}\"," ++
                "\"deps\":[\"build\",\"lint\"]}],\"total\":6}\n",
        },
        .{ .args = &.{ "run", "test", "--explain" }, .stdout =
        \\6 tasks for test:
        \\
        \\1. lint
        \\   cmd = "echo lint"
        \\   priority = 5
        \\
        \\2. first
        \\   cmd = "echo first"
        \\
        \\3. generate
        \\   cmd = "echo generate"
        \\   share_output = true # in ZR_OUTPUT_GENERATE
        \\
        \\4. setup
        \\   cmd = "echo setup"
        \\
        \\5. build
        \\   cmd = "echo build $API_KEY"
        \\   description = "Build it"
        \\   deps = ["generate", "setup"]
        \\   deps_serial = ["first"]
        \\   env = { API_KEY = "***", MODE = "fast" }
        \\   required_env = ["HOME"]
        \\   timeout_ms = 90000
        \\   skip_if = "env.CI == 'never'"
        \\   sources = ["src/**"]
        \\   redact = ["API_KEY"]
        \\
        \\6. test
        \\   cmd = "echo test {{stage}}"
        \\   deps = ["build"]
        \\   deps_if = [{ task = "extra", condition = "params.stage == 'live'" }]
        \\   deps_optional = ["lint", "missing"]
        \\   task_params = [{ name = "stage" }]
        \\
        },
        // A value can bring in another task.
        .{ .args = &.{ "run", "test", "live", "--explain" }, .stdout =
        \\7 tasks for test:
        \\
        \\1. lint
        \\   cmd = "echo lint"
        \\   priority = 5
        \\
        \\2. extra
        \\   cmd = "echo extra"
        \\
        \\3. first
        \\   cmd = "echo first"
        \\
        \\4. generate
        \\   cmd = "echo generate"
        \\   share_output = true # in ZR_OUTPUT_GENERATE
        \\
        \\5. setup
        \\   cmd = "echo setup"
        \\
        \\6. build
        \\   cmd = "echo build $API_KEY"
        \\   description = "Build it"
        \\   deps = ["generate", "setup"]
        \\   deps_serial = ["first"]
        \\   env = { API_KEY = "***", MODE = "fast" }
        \\   required_env = ["HOME"]
        \\   timeout_ms = 90000
        \\   skip_if = "env.CI == 'never'"
        \\   sources = ["src/**"]
        \\   redact = ["API_KEY"]
        \\
        \\7. test
        \\   cmd = "echo test {{stage}}"
        \\   deps = ["build"]
        \\   deps_if = [{ task = "extra", condition = "params.stage == 'live'" }]
        \\   deps_optional = ["lint", "missing"]
        \\   task_params = [{ name = "stage" }]
        \\
        },
        .{
            .args = &.{ "run", "test", "stage=live", "fast=1", "--explain" },
            .code = 1,
            .stderr = "✗ run: Unknown parameter 'fast' for task 'test'\n",
        },
        .{ .args = &.{ "run", "test", "--explain", "--only" }, .stdout =
        \\1 task for test:
        \\
        \\1. test
        \\   cmd = "echo test {{stage}}"
        \\   deps = ["build"]
        \\   deps_if = [{ task = "extra", condition = "params.stage == 'live'" }]
        \\   deps_optional = ["lint", "missing"]
        \\   task_params = [{ name = "stage" }]
        \\
        },
        .{ .args = &.{ "run", "setup,lint", "--explain" }, .stdout =
        \\2 tasks for setup, lint:
        \\
        \\1. setup
        \\   cmd = "echo setup"
        \\
        \\2. lint
        \\   cmd = "echo lint"
        \\   priority = 5
        \\
        },
        .{ .args = &.{ "explain", "left" }, .code = 1, .stderr =
        \\✗ explain: circular dependency: left → right → left
        \\
        \\  Hint: Take one of these dependencies out
        \\
        },
        .{ .args = &.{ "explain", "nothing" }, .code = 1, .stderr =
        \\✗ explain: Task 'nothing' not found
        \\
        \\  Hint: Run 'zr list' to see available tasks
        \\
        },
        .{ .args = &.{ "explain", "setup", "nothing" }, .code = 1, .stderr =
        \\✗ explain: Task 'nothing' not found
        \\
        \\  Hint: Run 'zr list' to see available tasks
        \\
        },
        .{ .args = &.{"explain"}, .code = 1, .stderr =
        \\✗ explain: missing task name
        \\
        \\  Hint: zr explain --help
        \\
        },
        .{ .args = &.{ "run", "--explain" }, .code = 1, .stderr =
        \\✗ run: missing task name
        \\
        \\  Hint: zr run <task-name> --explain
        \\
        },
        .{ .args = &.{ "explain", "--help" }, .stdout =
        \\Usage: zr explain <task>... [options]
        \\
        \\Shows what would run for these tasks, with all that they need, in the order of the runs.
        \\
        \\Options:
        \\  --tree        Show only the names, each above those that it needs
        \\  --json        Print JSON
        \\  -h, --help    Show this help
        \\
        },
    });
}

test "the time that all would take" {
    const settings =
        \\[tasks.setup]
        \\cmd = "sleep 0.05"
        \\
        \\[tasks.build]
        \\cmd = "sleep 0.05"
        \\deps = ["setup"]
        \\
    ;
    try expectAll(settings, &.{
        .{ .args = &.{ "run", "setup", "--quiet" } },
        .{ .args = &.{ "explain", "build" }, .stdout =
        \\2 tasks for build:
        \\
        \\1. setup  [~Nms (avg), N-Nms range]
        \\   cmd = "sleep 0.05"
        \\
        \\2. build
        \\   cmd = "sleep 0.05"
        \\   deps = ["setup"]
        \\
        \\Estimated total time: → Nms
        \\
        },
        .{
            .args = &.{ "explain", "setup", "--json" },
            .stdout =
            \\{"tasks":[{"name":"setup","cmd":"sleep 0.05","deps":[]}],"total":1}
            \\
            ,
        },
    });
}
