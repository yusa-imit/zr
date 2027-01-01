//! The variables of a task and `[vars]`: where they come from, and what sees them.

const Folder = @import("folder.zig").Folder;
const expectAll = @import("folder.zig").expectAll;

/// What the shell has.
const shell = [_][2][]const u8{ .{ "T_SHELL", "shell" }, .{ "T_PATH", "path" } };

// If several have a variable, the last one of these counts: the shell, .env, env_file, env of the
// task, the profile, --env. In its own value, a name stands for what the task would get otherwise.
test "where a variable comes from" {
    var folder: Folder = try .init(&.{
        .{
            "zr.toml",
            \\[vars]
            \\region = "eu"
            \\
            \\[tasks.show]
            \\cmd = "env | grep '^T_' | sort"
            \\env_file = ["own.env", "more.env"]
            \\secrets = ["T_KEY"]
            \\params = [{ name = "who", default = "me" }]
            \\
            \\[tasks.show.env]
            \\T_SHELL = "/x:${T_SHELL}"
            \\T_FIRST = "1"
            \\T_SECOND = "${T_FIRST}2"
            \\T_THIRD = "${T_SECOND}3"
            \\T_URL = "http://${T_HOST}/"
            \\T_NONE = "[${NO_SUCH_VARIABLE}]"
            \\T_TEXT = "$T_FIRST $$ \\${T_FIRST} `pwd` \"'!"
            \\T_WHO = "{{who}} in {{region}}"
            \\T_PLACE = "task"
            \\T_WITH_KEY = "key=${T_KEY}"
            \\
            \\[tasks.plain]
            \\cmd = "echo \"$T_SHELL $T_SECOND\"; ls"
            \\cwd = "${T_FOLDER}"
            \\
            \\[tasks.plain.env]
            \\T_SHELL = "/x:${T_SHELL}"
            \\T_FIRST = "1"
            \\T_SECOND = "${T_FIRST}2"
            \\T_FOLDER = "below"
            \\
            \\[profiles.far]
            \\env = { T_PLACE = "far" }
            \\
        },
        .{
            ".env",
            \\T_DOTENV=dotenv
            \\T_PLACE=dotenv
            \\T_ONLY=${T_SHELL}
            \\
        },
        .{
            "own.env",
            \\T_HOST=example
            \\T_PLACE=file
            \\T_KEY=geheim
            \\
        },
        .{
            "more.env",
            \\T_FROM=${T_HOST}/${T_DOTENV}
            \\T_PATH=/y:${T_PATH}
            \\T_KEEP=${NOT_THERE}
            \\
        },
        .{ "below/file", "" },
    });
    defer folder.deinit();
    try folder.expectAll(&.{
        .{ .args = &.{ "run", "show" }, .env = &shell, .stdout =
        \\T_DOTENV=dotenv
        \\T_FIRST=1
        \\T_FROM=example/dotenv
        \\T_HOST=example
        \\T_KEEP=${NOT_THERE}
        \\T_KEY=***
        \\T_NONE=[]
        \\T_ONLY=/x:shell
        \\T_PATH=/y:path
        \\T_PLACE=task
        \\T_SECOND=12
        \\T_SHELL=/x:shell
        \\T_TEXT=$T_FIRST $$ ${T_FIRST} `pwd` "'!
        \\T_THIRD=123
        \\T_URL=http://example/
        \\T_WHO=me in eu
        \\T_WITH_KEY=key=***
        \\✓ show (Nms)
        \\
        },
        .{
            .args = &.{ "run", "show", "who=you", "--env", "T_HOST=other", "--profile", "far" },
            .env = &shell,
            .stdout =
            \\T_DOTENV=dotenv
            \\T_FIRST=1
            \\T_FROM=other/dotenv
            \\T_HOST=other
            \\T_KEEP=${NOT_THERE}
            \\T_KEY=***
            \\T_NONE=[]
            \\T_ONLY=/x:shell
            \\T_PATH=/y:path
            \\T_PLACE=far
            \\T_SECOND=12
            \\T_SHELL=/x:shell
            \\T_TEXT=$T_FIRST $$ ${T_FIRST} `pwd` "'!
            \\T_THIRD=123
            \\T_URL=http://other/
            \\T_WHO=you in eu
            \\T_WITH_KEY=key=***
            \\✓ show (Nms)
            \\
            ,
        },
        .{ .args = &.{ "run", "plain" }, .env = &shell, .stdout =
        \\/x:shell 12
        \\file
        \\✓ plain (Nms)
        \\
        },
        .{ .args = &.{ "env", "--task", "show" }, .env = &shell, .stdout =
        \\Environment for task 'show':
        \\  PATH=/usr/bin:/bin
        \\  T_DOTENV=dotenv (.env)
        \\  T_FIRST=1 (env)
        \\  T_FROM=example/dotenv (env_file)
        \\  T_HOST=example (env_file)
        \\  T_KEEP=${NOT_THERE} (env_file)
        \\  T_KEY=*** (env_file)
        \\  T_NONE=[] (env)
        \\  T_ONLY=/x:shell (.env)
        \\  T_PATH=/y:path (env_file)
        \\  T_PLACE=task (env)
        \\  T_SECOND=12 (env)
        \\  T_SHELL=/x:shell (env)
        \\  T_TEXT=$T_FIRST $$ ${T_FIRST} `pwd` "'! (env)
        \\  T_THIRD=123 (env)
        \\  T_URL=http://example/ (env)
        \\  T_WHO=me in eu (env)
        \\  T_WITH_KEY=key=*** (env)
        \\
        },
        .{ .args = &.{ "env", "--task", "plain", "--layers" }, .env = &shell, .stdout =
        \\Environment for task 'plain':
        \\
        \\shell:
        \\  PATH=/usr/bin:/bin
        \\  T_PATH=path
        \\
        \\.env:
        \\  T_DOTENV=dotenv
        \\  T_ONLY=/x:shell
        \\  T_PLACE=dotenv
        \\
        \\env:
        \\  T_FIRST=1
        \\  T_FOLDER=below
        \\  T_SECOND=12
        \\  T_SHELL=/x:shell
        \\
        },
        .{
            .args = &.{ "env", "--task", "show", "--resolve", "T_WITH_KEY" },
            .env = &shell,
            .stdout = "T_WITH_KEY=key=geheim\n",
        },
        .{
            .args = &.{
                "env",       "--task", "show", "--resolve", "T_PLACE", "--layers",
                "--profile", "far",
            },
            .env = &shell,
            .stdout =
            \\T_PLACE=far
            \\  (from: env)
            \\
            ,
        },
        .{
            .args = &.{ "env", "--task", "show", "--resolve", "PATH", "--layers" },
            .env = &shell,
            .stdout =
            \\PATH=/usr/bin:/bin
            \\  (from: shell)
            \\
            ,
        },
        .{
            .args = &.{ "env", "--task", "show", "--resolve", "NOT_THERE" },
            .env = &shell,
            .code = 1,
            .stderr = "✗ Variable 'NOT_THERE' not found in task 'show' environment\n",
        },
        .{
            .args = &.{ "run", "plain", "--show-env", "-n", "--env", "T_FIRST=9" },
            .env = &shell,
            .stdout =
            \\Environment for task 'plain':
            \\  PATH=/usr/bin:/bin
            \\  T_DOTENV=dotenv (.env)
            \\  T_FIRST=9 (this run)
            \\  T_FOLDER=below (env)
            \\  T_ONLY=/x:shell (.env)
            \\  T_PATH=path
            \\  T_PLACE=dotenv (.env)
            \\  T_SECOND=92 (env)
            \\  T_SHELL=/x:shell (env)
            \\Dry run — execution plan:
            \\  Level 0  → plain  [~Nms (avg), N-Nms range]
            \\
            \\Estimated total time: → Nms
            \\
            \\No tasks were executed.
            \\
            \\CLI env overrides:
            \\  T_FIRST=9
            \\
            ,
        },
        .{ .args = &.{ "list", "plain", "--show-env" }, .env = &shell, .stdout =
        \\Tasks:
        \\  [p] → plain                 [~Nms (avg), N-Nms range]
        \\
        \\Environment for task 'plain':
        \\  PATH=/usr/bin:/bin
        \\  T_DOTENV=dotenv (.env)
        \\  T_FIRST=1 (env)
        \\  T_FOLDER=below (env)
        \\  T_ONLY=/x:shell (.env)
        \\  T_PATH=path
        \\  T_PLACE=dotenv (.env)
        \\  T_SECOND=12 (env)
        \\  T_SHELL=/x:shell (env)
        \\
        },
        .{ .args = &.{ "export", "--task", "plain" }, .env = &shell, .stdout =
        \\export PATH="/usr/bin:/bin"
        \\export T_DOTENV="dotenv"
        \\export T_FIRST="1"
        \\export T_FOLDER="below"
        \\export T_ONLY="/x:shell"
        \\export T_PATH="path"
        \\export T_PLACE="dotenv"
        \\export T_SECOND="12"
        \\export T_SHELL="/x:shell"
        \\
        },
        .{ .args = &.{ "env", "--task", "plain", "--export" }, .env = &shell, .stdout =
        \\export T_DOTENV="dotenv"
        \\export T_FIRST="1"
        \\export T_FOLDER="below"
        \\export T_ONLY="/x:shell"
        \\export T_PLACE="dotenv"
        \\export T_SECOND="12"
        \\export T_SHELL="/x:shell"
        \\
        },
        // What stands in zr.toml has no secrets in it.
        .{
            .args = &.{ "show", "show" },
            .env = &shell,
            .stdout = "[tasks.show]\n" ++
                "cmd = \"env | grep '^T_' | sort\"\n" ++
                "env = { T_SHELL = \"/x:${T_SHELL}\", T_FIRST = \"1\"," ++
                " T_SECOND = \"${T_FIRST}2\", T_THIRD = \"${T_SECOND}3\"," ++
                " T_URL = \"http://${T_HOST}/\", T_NONE = \"[${NO_SUCH_VARIABLE}]\"," ++
                " T_TEXT = \"$T_FIRST $$ \\\\${T_FIRST} `pwd` \\\"'!\"," ++
                " T_WHO = \"{{who}} in {{region}}\", T_PLACE = \"task\"," ++
                " T_WITH_KEY = \"key=${T_KEY}\" }\n" ++
                "env_file = [\"own.env\", \"more.env\"]\n" ++
                "secrets = [\"T_KEY\"]\n" ++
                "task_params = [{ name = \"who\", default = \"me\" }]\n",
        },
    });
}

test "zr env and zr export" {
    const settings =
        \\[tasks.build]
        \\cmd = "make"
        \\env = { KEY = "a \"b\" $c `d`" }
        \\
        \\[tasks."test:unit"]
        \\cmd = "make test"
        \\
        \\[tasks."say hi"]
        \\cmd = "echo hi"
        \\
    ;
    try expectAll(settings, &.{
        .{ .args = &.{"env"}, .env = &.{ .{ "A", "1" }, .{ "Z", "2" } }, .stdout =
        \\Environment:
        \\
        \\  A=1
        \\  PATH=/usr/bin:/bin
        \\  Z=2
        \\
        },
        .{ .args = &.{ "env", "--resolve", "A" }, .env = &.{.{ "A", "1" }}, .stdout = "A=1\n" },
        .{
            .args = &.{ "env", "--resolve", "B" },
            .env = &.{.{ "A", "1" }},
            .code = 1,
            .stderr = "✗ Variable 'B' not found in environment\n",
        },
        .{ .args = &.{ "env", "--layers" }, .env = &.{}, .code = 1, .stderr =
        \\✗ env: --layers needs --task
        \\
        \\  Hint: zr env --help
        \\
        },
        .{ .args = &.{ "env", "--task", "build" }, .env = &.{.{ "A", "1" }}, .stdout =
        \\Environment for task 'build':
        \\  A=1
        \\  KEY=a "b" $c `d` (env)
        \\  PATH=/usr/bin:/bin
        \\
        },
        .{ .args = &.{ "env", "--task", "none" }, .env = &.{}, .code = 1, .stderr =
        \\✗ task 'none' not found
        \\
        \\  Hint: use 'zr list' to see available tasks
        \\
        },
        .{
            .args = &.{ "env", "--task", "build", "--export", "bash" },
            .env = &.{},
            .stdout = "export KEY=\"a \\\"b\\\" \\$c \\`d\\`\"\n",
        },
        .{
            .args = &.{ "env", "--task", "build", "--export" },
            .env = &.{.{ "SHELL", "/usr/bin/fish" }},
            .stdout = "set -gx KEY \"a \\\"b\\\" \\$c `d`\"\n",
        },
        .{
            .args = &.{ "env", "--task", "build", "--export", "csh" },
            .env = &.{},
            .code = 1,
            .stderr =
            \\✗ env: unknown shell 'csh'
            \\
            \\  Hint: bash, zsh or fish
            \\
            ,
        },
        .{ .args = &.{ "env", "--task", "build", "bash" }, .env = &.{}, .code = 1, .stderr =
        \\✗ env: unexpected argument 'bash'
        \\
        \\  Hint: zr env --help
        \\
        },
        .{ .args = &.{ "env", "--export" }, .env = &.{}, .code = 1, .stderr =
        \\✗ env: --export needs --task
        \\
        \\  Hint: zr export prints all variables
        \\
        },
        .{
            .args = &.{ "env", "--functions", "zsh" },
            .env = &.{},
            .stdout =
            \\zr_build() { zr run build "$@"; }
            \\zr_test:unit() { zr run test:unit "$@"; }
            \\
            ,
            .stderr = "⚠ env: a function can't have the name of the task 'say hi'\n",
        },
        .{
            .args = &.{ "env", "--functions" },
            .env = &.{.{ "SHELL", "/usr/bin/fish" }},
            .stdout =
            \\function zr_build; zr run build $argv; end
            \\function zr_test:unit; zr run test:unit $argv; end
            \\
            ,
            .stderr = "⚠ env: a function can't have the name of the task 'say hi'\n",
        },
        .{ .args = &.{"export"}, .env = &.{ .{ "A", "1" }, .{ "B-C", "2" } }, .stdout =
        \\export A="1"
        \\export PATH="/usr/bin:/bin"
        \\
        },
        .{
            .args = &.{ "export", "--shell", "powershell", "--task", "build" },
            .env = &.{.{ "A", "1" }},
            .stdout =
            \\$env:A = "1"
            \\$env:KEY = "a `"b`" `$c ``d``"
            \\$env:PATH = "/usr/bin:/bin"
            \\
            ,
        },
        .{ .args = &.{ "export", "--shell", "fish" }, .env = &.{.{ "A", "1" }}, .stdout =
        \\set -gx A "1"
        \\set -gx PATH "/usr/bin:/bin"
        \\
        },
        .{ .args = &.{ "export", "--shell", "csh" }, .env = &.{}, .code = 1, .stderr =
        \\✗ export: --shell needs bash, zsh, fish or powershell, not "csh"
        \\
        \\  Hint: zr export --help
        \\
        },
        .{ .args = &.{ "export", "--task", "none" }, .env = &.{}, .code = 1, .stderr =
        \\✗ task 'none' not found
        \\
        \\  Hint: use 'zr list' to see available tasks
        \\
        },
        .{ .args = &.{ "export", "--task" }, .env = &.{}, .code = 1, .stderr =
        \\✗ export: --task needs a value
        \\
        \\  Hint: zr export --help
        \\
        },
    });
}

// `$NAME` and `${NAME}` in a command belong to the shell, and in `env` and `cwd` to zr.
test "variables in a command" {
    const settings =
        \\[tasks.loop]
        \\cmd = "for f in one two; do echo \"[${f}]\"; done"
        \\
        \\[tasks.text]
        \\cmd = "echo \"[${TEXT}] [\\${TEXT}]\" '[${TEXT}]'"
        \\env = { TEXT = "it's \"x\"; exit 3" }
        \\
    ;
    try expectAll(settings, &.{
        .{ .args = &.{ "run", "loop" }, .env = &.{}, .stdout =
        \\[one]
        \\[two]
        \\✓ loop (Nms)
        \\
        },
        .{ .args = &.{ "run", "text" }, .env = &.{}, .stdout =
        \\[it's "x"; exit 3] [${TEXT}] [${TEXT}]
        \\✓ text (Nms)
        \\
        },
    });
}

test "files with variables" {
    var folder: Folder = try .init(&.{
        .{
            "zr.toml",
            \\[tasks.dotenv]
            \\cmd = "env | grep '^T_' | sort"
            \\
            \\[tasks.file]
            \\cmd = "env | grep '^T_' | sort"
            \\env_file = "own.env"
            \\
            \\[tasks.both]
            \\cmd = "env | grep '^T_' | sort"
            \\env_file = ["one.env", "none.env", "two.env"]
            \\
            \\[tasks.folder]
            \\cmd = "echo ran"
            \\env_file = "more"
            \\
        },
        .{
            "own.env",
            \\# T_NO = comment
            \\T_HASH=ab#c # comment
            \\T_DOUBLE="a # \"b\" c" # comment
            \\T_SINGLE='a # \t "b"'
            \\export T_EXPORT=yes
            \\T_JSON={"a": "b"}
            \\T_OPEN="a
            \\T_BOTH="a" "b"
            \\T_EMPTY=
            \\no variable
            \\  T_TWICE = 1
            \\T_TWICE=2
            \\
        },
        .{
            "one.env",
            \\T_ONE=1
            \\T_NAME=one
            \\T_SHORT=$T_NAME/$T_ONE$T_NONE
            \\T_LONG=${T_NAME}_x ${T_NONE} ${T_NONE:-x} ${T_EMPTY}.
            \\T_DOLLAR=$$T_NAME $${T_NAME} 5$
            \\T_QUOTED='${T_NAME}'
            \\T_EMPTY=
            \\
        },
        .{
            "two.env",
            \\T_NAME=two
            \\T_BEFORE=${T_LONG}
            \\
        },
        .{ "more/file", "" },
    });
    defer folder.deinit();
    try folder.expectAll(&.{
        .{ .args = &.{ "run", "file" }, .env = &.{}, .stdout =
        \\T_BOTH="a" "b"
        \\T_DOUBLE=a # "b" c
        \\T_EMPTY=
        \\T_EXPORT=yes
        \\T_HASH=ab#c
        \\T_JSON={"a": "b"}
        \\T_OPEN="a
        \\T_SINGLE=a # \t "b"
        \\T_TWICE=2
        \\✓ file (Nms)
        \\
        },
        .{ .args = &.{ "run", "dotenv", "--env-file", "own.env" }, .env = &.{}, .stdout =
        \\T_BOTH="a" "b"
        \\T_DOUBLE=a # "b" c
        \\T_EMPTY=
        \\T_EXPORT=yes
        \\T_HASH=ab#c
        \\T_JSON={"a": "b"}
        \\T_OPEN="a
        \\T_SINGLE=a # \t "b"
        \\T_TWICE=2
        \\✓ dotenv (Nms)
        \\
        },
        .{
            .args = &.{ "run", "both" },
            .env = &.{},
            .stdout =
            \\T_BEFORE=two_x ${T_NONE} ${T_NONE:-x} .
            \\T_DOLLAR=$T_NAME ${T_NAME} 5$
            \\T_EMPTY=
            \\T_LONG=two_x ${T_NONE} ${T_NONE:-x} .
            \\T_NAME=two
            \\T_ONE=1
            \\T_QUOTED=two
            \\T_SHORT=two/1$T_NONE
            \\✓ both (Nms)
            \\
            ,
            .stderr = "✗ [env_file]: file not found: FOLDER/none.env\n",
        },
        .{
            .args = &.{ "run", "folder" },
            .env = &.{},
            .stdout =
            \\ran
            \\✓ folder (Nms)
            \\
            ,
            .stderr = "✗ [env_file]: FOLDER/more: IsDir\n",
        },
        .{
            .args = &.{ "run", "dotenv", "--env-file", "none.env" },
            .env = &.{},
            .stdout = "✓ dotenv (Nms)\n",
            .stderr = "Warning: env file not found: none.env\n",
        },
        .{
            .args = &.{
                "run",   "dotenv",       "--env-file", "one.env", "--env-file", "two.env",
                "--env", "T_NAME=three",
            },
            .env = &.{},
            .stdout =
            \\T_BEFORE=three_x ${T_NONE} ${T_NONE:-x} .
            \\T_DOLLAR=$T_NAME ${T_NAME} 5$
            \\T_EMPTY=
            \\T_LONG=three_x ${T_NONE} ${T_NONE:-x} .
            \\T_NAME=three
            \\T_ONE=1
            \\T_QUOTED=three
            \\T_SHORT=three/1$T_NONE
            \\✓ dotenv (Nms)
            \\
            ,
        },
    });
    try folder.write(".env",
        \\T_DOLLAR=$$
        \\T_ONE=dotenv
        \\T_TWO=${T_ONE}
        \\
    );
    try folder.expectAll(&.{
        .{ .args = &.{ "run", "dotenv" }, .env = &.{}, .stdout =
        \\T_DOLLAR=$$
        \\T_ONE=dotenv
        \\T_TWO=dotenv
        \\✓ dotenv (Nms)
        \\
        },
    });
}

// A value of the task can name the one that its mixin has for the same variable, and so on.
test "each place names the one before it" {
    var folder: Folder = try .init(&.{
        .{
            "zr.toml",
            \\[workspace]
            \\members = ["web"]
            \\
            \\[tasks.ci]
            \\env = { P = "group:${P}", ONLY_GROUP = "yes" }
            \\
            \\[tasks.ci.test]
            \\mixins = ["base", "more"]
            \\cmd = "echo $P $ONLY_GROUP $FULL"
            \\env = { P = "task:${P}", FULL = "${P}!" }
            \\
            \\[mixins.base]
            \\env = { P = "base:${P}" }
            \\
            \\[mixins.more]
            \\env = { P = "more:${P}" }
            \\
            \\[templates.echo]
            \\cmd = "echo $P"
            \\env = { P = "template:${P}" }
            \\
            \\[tasks.from]
            \\template = "echo"
            \\env = { P = "task:${P}" }
            \\
            \\[tasks.plain]
            \\cmd = "echo $P"
            \\
            \\[profiles.far]
            \\env = { P = "profile:${P}" }
            \\
            \\[profiles.far.tasks."ci.test"]
            \\env = { P = "own-profile:${P}" }
            \\
        },
        .{ ".env", "P=dotenv:${P}\n" },
        .{
            "web/zr.toml",
            \\[tasks.plain]
            \\cmd = "echo $P"
            \\
        },
        .{ "web/.env", "P=web:${P}\n" },
    });
    defer folder.deinit();
    try folder.expectAll(&.{
        .{ .args = &.{ "run", "ci.test" }, .env = &.{.{ "P", "shell" }}, .stdout =
        \\task:more:base:group:dotenv:shell yes task:more:base:group:dotenv:shell!
        \\✓ ci.test (Nms)
        \\
        },
        .{
            .args = &.{ "run", "ci.test", "--profile", "far", "--env", "FULL=1" },
            .env = &.{.{ "P", "shell" }},
            .stdout =
            \\own-profile:profile:task:more:base:group:dotenv:shell yes 1
            \\✓ ci.test (Nms)
            \\
            ,
        },
        .{ .args = &.{ "run", "from" }, .env = &.{.{ "P", "shell" }}, .stdout =
        \\task:template:dotenv:shell
        \\✓ from (Nms)
        \\
        },
        .{
            .args = &.{ "show", "ci.test", "--profile", "far" },
            .env = &.{.{ "P", "shell" }},
            .stdout = "[tasks.\"ci.test\"]\n" ++
                "cmd = \"echo $P $ONLY_GROUP $FULL\"\n" ++
                "env = { ONLY_GROUP = \"yes\", FULL = \"${P}!\"," ++
                " P = \"own-profile:profile:task:more:base:group:${P}\" }\n" ++
                "mixins = [\"base\", \"more\"]\n",
        },
        .{
            .args = &.{ "--config", "web/zr.toml", "run", "plain" },
            .env = &.{.{ "P", "shell" }},
            .stdout =
            \\web:dotenv:shell
            \\✓ plain (Nms)
            \\
            ,
        },
        .{ .args = &.{ "run", "plain", "--env", "P=run" }, .env = &.{.{ "P", "shell" }}, .stdout =
        \\run
        \\✓ plain (Nms)
        \\
        },
    });
}

// Also in what stands in zr.toml, `--env` counts for each value that names the variable.
test "a value for this run" {
    var folder: Folder = try .init(&.{
        .{
            "zr.toml",
            \\[tasks.show]
            \\cmd = "echo $URL {{HOST}} {{who}}"
            \\env = { HOST = "localhost", URL = "http://${HOST}/" }
            \\
            \\[tasks.ask]
            \\cmd = "echo ask"
            \\env = { MODE = "${LEVEL}" }
            \\confirm_if = "env.MODE == 'live'"
            \\deps_if = [{ task = "show", condition = "env.MODE == 'live'" }]
            \\
            \\[vars]
            \\HOST = "var"
            \\who = "me"
            \\
        },
        .{
            "run.env",
            \\HOST=example
            \\LEVEL=live
            \\
        },
    });
    defer folder.deinit();
    try folder.expectAll(&.{
        .{ .args = &.{ "run", "show" }, .env = &.{}, .stdout =
        \\http://localhost/ var me
        \\✓ show (Nms)
        \\
        },
        .{ .args = &.{ "run", "show", "--env", "HOST=a=b" }, .env = &.{}, .stdout =
        \\http://a=b/ var me
        \\✓ show (Nms)
        \\
        },
        .{
            .args = &.{
                "run",     "show", "--env", "HOST=one", "--env", "HOST=two", "--env",
                "who=you",
            },
            .env = &.{},
            .stdout =
            \\http://two/ var me
            \\✓ show (Nms)
            \\
            ,
        },
        .{ .args = &.{ "run", "show", "--env-file", "run.env" }, .env = &.{}, .stdout =
        \\http://example/ var me
        \\✓ show (Nms)
        \\
        },
        .{ .args = &.{ "run", "ask" }, .env = &.{}, .stdout =
        \\ask
        \\✓ ask (Nms)
        \\
        },
        .{ .args = &.{ "run", "ask", "--env", "LEVEL=live" }, .env = &.{}, .input = "n\n", .stdout =
        \\Run task 'ask'? [y/N]: 
        \\http://localhost/ var me
        \\✓ show (Nms)
        \\- ask (left out)
        \\2 tasks  v 1 passed  - 1 skipped  (Nms)
        \\
        },
        .{ .args = &.{ "run", "ask", "--env-file", "run.env", "--yes" }, .env = &.{}, .stdout =
        \\http://example/ var me
        \\ask
        \\✓ show (Nms)
        \\✓ ask (Nms)
        \\2 tasks  v 2 passed  (Nms)
        \\
        },
        .{
            .args = &.{ "run", "ask", "-n", "--env", "LEVEL=live", "--env", "ANOTHER=1" },
            .env = &.{},
            .stdout =
            \\Dry run — execution plan:
            \\  Level 0  → show  [~Nms (avg), N-Nms range]
            \\  Level 1  → ask  [~Nms (avg), N-Nms range]
            \\
            \\Estimated total time: → Nms
            \\
            \\No tasks were executed.
            \\
            \\Confirmations required:
            \\  ask: Run task 'ask'? (if env.MODE == 'live')
            \\
            \\CLI env overrides:
            \\  ANOTHER=1
            \\  LEVEL=live
            \\
            ,
        },
        .{
            .args = &.{ "graph", "--format", "json" },
            .env = &.{},
            .stdout = "{\"tasks\":[{\"name\":\"ask\",\"cmd\":\"echo ask\",\"deps\":[]," ++
                "\"deps_serial\":[],\"deps_if\":[{\"task\":\"show\"," ++
                "\"condition\":\"env.MODE == 'live'\"}],\"deps_optional\":[]," ++
                "\"tags\":[],\"env\":{\"MODE\":\"${LEVEL}\"}}," ++
                "{\"name\":\"show\",\"cmd\":\"echo $URL {{HOST}} {{who}}\",\"deps\":[]," ++
                "\"deps_serial\":[],\"deps_if\":[],\"deps_optional\":[],\"tags\":[]," ++
                "\"env\":{\"HOST\":\"localhost\",\"URL\":\"http://${HOST}/\"}}]," ++
                "\"levels\":[{\"index\":0,\"tasks\":[{\"name\":\"ask\",\"deps\":[]}," ++
                "{\"name\":\"show\",\"deps\":[]}]}]}\n",
        },
        .{
            .args = &.{ "run", "show", "--env", "HOST" },
            .env = &.{},
            .code = 1,
            .stderr = "✗ run: --env needs name=value, not 'HOST'\n",
        },
        .{
            .args = &.{ "run", "show", "--env", "=x" },
            .env = &.{},
            .code = 1,
            .stderr = "✗ run: --env needs name=value, not '=x'\n",
        },
    });
}

test "what else sees the variables" {
    var folder: Folder = try .init(&.{
        .{
            "zr.toml",
            \\[tasks.when]
            \\cmd = "echo ran"
            \\condition = "env.HOST == 'example'"
            \\env_file = "own.env"
            \\
            \\[tasks.kept]
            \\cmd = "echo {{region}} $SHELL_HAS"
            \\sources = ["zr.toml"]
            \\cache = true
            \\env = { WHERE = "{{region}}" }
            \\
            \\[vars]
            \\region = "eu"
            \\
        },
        .{ "own.env", "HOST=example\n" },
    });
    defer folder.deinit();
    try folder.expectAll(&.{
        .{ .args = &.{ "run", "when" }, .env = &.{}, .stdout =
        \\ran
        \\✓ when (Nms)
        \\
        },
        .{
            .args = &.{ "run", "when", "--env", "HOST=other" },
            .env = &.{},
            .stdout = "- when (its condition is false)\n",
        },
        .{ .args = &.{ "run", "kept" }, .env = &.{.{ "SHELL_HAS", "1" }}, .stdout =
        \\eu 1
        \\✓ kept (Nms)
        \\
        },
        .{ .args = &.{ "run", "kept" }, .env = &.{.{ "SHELL_HAS", "1" }}, .stdout =
        \\eu 1
        \\- kept (from the cache)
        \\
        },
        .{ .args = &.{ "run", "kept" }, .env = &.{.{ "SHELL_HAS", "2" }}, .stdout =
        \\eu 2
        \\✓ kept (Nms)
        \\
        },
        .{ .args = &.{ "run", "kept", "--env", "SHELL_HAS=1" }, .env = &.{}, .stdout =
        \\eu 1
        \\- kept (from the cache)
        \\
        },
        .{ .args = &.{ "list", "kept", "--show-cache" }, .env = &.{.{ "SHELL_HAS", "1" }}, .stdout =
        \\Tasks:
        \\  [k] → kept                  [~Nms (avg), N-Nms range]  [cached]
        \\
        },
    });
    try folder.write("zr.toml",
        \\[tasks.a]
        \\cmd = "echo a"
        \\env = { "A=B" = "1" }
        \\
    );
    try folder.expectAll(&.{
        .{ .args = &.{ "run", "a" }, .env = &.{}, .code = 1, .stderr =
        \\error: FOLDER/zr.toml:3:1: tasks.a.env: "A=B" can't be the name of a variable
        \\✗ Config: Failed to load FOLDER/zr.toml: InvalidValue
        \\
        },
    });
}

test "values that need each other" {
    var folder: Folder = try .init(&.{
        .{
            "zr.toml",
            \\[tasks.circle]
            \\cmd = "echo ran"
            \\env = { A = "${B}", B = "${A}" }
            \\env_file = "own.env"
            \\
            \\[tasks.fine]
            \\cmd = "echo $A"
            \\
        },
        .{ "own.env", "C=1\n" },
        .{
            "circle.env",
            \\A=$B
            \\B=$A
            \\
        },
    });
    defer folder.deinit();
    try folder.expectAll(&.{
        .{ .args = &.{ "run", "circle" }, .env = &.{}, .code = 1, .stderr =
        \\✗ [env]: the value of A needs itself
        \\✗ circle (exit: 1)
        \\
        },
        .{
            .args = &.{ "env", "--task", "circle" },
            .env = &.{},
            .code = 1,
            .stderr = "✗ [env]: the value of A needs itself\n",
        },
        .{ .args = &.{ "run", "fine" }, .env = &.{}, .stdout =
        \\
        \\✓ fine (Nms)
        \\
        },
        .{
            .args = &.{ "run", "fine", "--env-file", "circle.env" },
            .env = &.{},
            .code = 1,
            .stderr = "✗ run: the value of A needs itself\n",
        },
        .{
            .args = &.{ "run", "fine", "--env-file", "circle.env", "--env", "B=1" },
            .env = &.{},
            .stdout =
            \\1
            \\✓ fine (Nms)
            \\
            ,
        },
    });
    try folder.write("zr.toml",
        \\[tasks.circle]
        \\cmd = "echo ran"
        \\env = { A = "${B}", B = "${A}" }
        \\
    );
    try folder.expectAll(&.{
        .{ .args = &.{"list"}, .env = &.{}, .code = 1, .stderr =
        \\error: FOLDER/zr.toml: tasks.circle: the value of A needs itself
        \\✗ Config: Failed to load FOLDER/zr.toml: CircularReference
        \\
        },
    });
    try folder.write("zr.toml",
        \\load_dotenv = false
        \\
        \\[tasks.fine]
        \\cmd = "echo $A"
        \\
    );
    try folder.write(".env",
        \\A=${B}
        \\B=${A}
        \\
    );
    try folder.expectAll(&.{
        .{ .args = &.{ "run", "fine" }, .env = &.{.{ "A", "shell" }}, .stdout =
        \\shell
        \\✓ fine (Nms)
        \\
        },
    });
    try folder.write("zr.toml",
        \\[tasks.fine]
        \\cmd = "echo $A"
        \\
    );
    try folder.expectAll(&.{
        .{ .args = &.{ "run", "fine" }, .env = &.{.{ "A", "shell" }}, .code = 1, .stderr =
        \\error: FOLDER/zr.toml: tasks.fine: the value of A needs itself
        \\✗ Config: Failed to load FOLDER/zr.toml: CircularReference
        \\
        },
    });
}

test "variables that a task needs" {
    var folder: Folder = try .init(&.{
        .{
            "zr.toml",
            \\[tasks.deploy]
            \\cmd = "echo $TOKEN $PLACE"
            \\required_env = ["PLACE", "REGION"]
            \\secrets = ["TOKEN", "KEY"]
            \\env = { REGION = "eu" }
            \\
            \\[tasks.after]
            \\cmd = "echo after"
            \\deps = ["deploy"]
            \\
        },
    });
    defer folder.deinit();
    try folder.expectAll(&.{
        .{ .args = &.{ "run", "deploy" }, .env = &.{}, .code = 1, .stderr =
        \\
        \\✗ [deploy]: Missing required environment variables:
        \\  - PLACE
        \\
        \\  Hint: Set them in your shell or add to .env file
        \\
        \\✗ deploy (exit: 1)
        \\
        },
        .{ .args = &.{ "run", "after" }, .env = &.{.{ "PLACE", "" }}, .code = 1, .stderr =
        \\
        \\✗ [deploy]: Missing required secrets:
        \\  - TOKEN
        \\  - KEY
        \\
        \\  Hint: Set them in your shell or add to .env file
        \\
        \\✗ deploy (exit: 1)
        \\
        },
        .{
            .args = &.{ "run", "deploy", "--env", "TOKEN=geheim" },
            .env = &.{ .{ "KEY", "1" }, .{ "PLACE", "here" } },
            .stdout =
            \\*** here
            \\✓ deploy (Nms)
            \\
            ,
        },
    });
    try folder.write(".env",
        \\KEY=geheim
        \\TOKEN=token
        \\PLACE=dotenv
        \\
    );
    try folder.expectAll(&.{
        .{ .args = &.{ "run", "after" }, .env = &.{}, .stdout =
        \\*** dotenv
        \\after
        \\✓ deploy (Nms)
        \\✓ after (Nms)
        \\2 tasks  v 2 passed  (Nms)
        \\
        },
        .{ .args = &.{ "run", "deploy", "-n" }, .env = &.{}, .stdout =
        \\Dry run — execution plan:
        \\  Level 0  → deploy  [~Nms (avg), N-Nms range]
        \\
        \\Estimated total time: → Nms
        \\
        \\No tasks were executed.
        \\
        \\Secrets required:
        \\  deploy: TOKEN, KEY
        \\
        },
    });
}

test "[vars]" {
    var folder: Folder = try .init(&.{
        .{
            "zr.toml",
            \\[vars]
            \\name = "zr"
            \\where = "sub"
            \\said = { cmd = "echo ' two words '" }
            \\none = { cmd = "exit 3" }
            \\both = "{{name}}-{{said}}"
            \\
            \\[tasks.show]
            \\cmd = "ls; echo {{name}} {{said}} [{{none}}] {{both}} {{nobody}} $FROM"
            \\cwd = "{{where}}"
            \\env = { FROM = "{{name}}/{{said}}" }
            \\
            \\[tasks.param]
            \\cmd = "echo {{name}}"
            \\params = [{ name = "name", default = "param" }]
            \\
            \\[profiles.far.vars]
            \\name = "far"
            \\new = "x"
            \\
        },
        .{ "sub/a file", "" },
    });
    defer folder.deinit();
    try folder.expectAll(&.{
        .{ .args = &.{ "run", "show" }, .env = &.{}, .stdout =
        \\a file
        \\zr two words [] {{name}}-{{said}} {{nobody}} zr/two words
        \\✓ show (Nms)
        \\
        },
        .{ .args = &.{ "run", "show", "--profile", "far" }, .env = &.{}, .stdout =
        \\a file
        \\far two words [] {{name}}-{{said}} {{nobody}} far/two words
        \\✓ show (Nms)
        \\
        },
        .{ .args = &.{ "run", "show", "--param", "name=you" }, .env = &.{}, .stdout =
        \\a file
        \\you two words [] {{name}}-{{said}} {{nobody}} you/two words
        \\✓ show (Nms)
        \\
        },
        .{ .args = &.{ "run", "param" }, .env = &.{}, .stdout =
        \\param
        \\✓ param (Nms)
        \\
        },
        .{ .args = &.{ "run", "param", "you" }, .env = &.{}, .stdout =
        \\you
        \\✓ param (Nms)
        \\
        },
    });
    try folder.write("zr.toml",
        \\[vars]
        \\gone = { cmd = "echo no >&2; exit 3", on_error = "fail" }
        \\
        \\[tasks.a]
        \\cmd = "echo a"
        \\
    );
    try folder.expectAll(&.{
        .{ .args = &.{ "run", "a" }, .env = &.{}, .code = 1, .stderr =
        \\error: FOLDER/zr.toml: vars.gone: the command failed (CommandFailed): echo no >&2; exit 3
        \\✗ Config: Failed to load FOLDER/zr.toml: VarCommandFailed
        \\
        },
    });
}

test "[settings]" {
    var folder: Folder = try .init(&.{
        .{
            "zr.toml",
            \\[settings]
            \\default_profile = "dev"
            \\default_timeout = 1
            \\jobs = 1
            \\
            \\[vars]
            \\mode = "none"
            \\
            \\[profiles.dev.vars]
            \\mode = "dev"
            \\
            \\[profiles.live.vars]
            \\mode = "live"
            \\place = "tokyo"
            \\
            \\[tasks.show]
            \\cmd = "echo {{mode}}"
            \\
            \\[tasks.where]
            \\cmd = "echo in {{place}}"
            \\
            \\[tasks.slow]
            \\cmd = "sleep 5"
            \\
            \\[tasks.patient]
            \\cmd = "sleep 1.2; echo done"
            \\timeout = "9s"
            \\
            \\[tasks.a]
            \\cmd = "echo a1; sleep 0.1; echo a2"
            \\
            \\[tasks.b]
            \\cmd = "echo b1; sleep 0.1; echo b2"
            \\
        },
    });
    defer folder.deinit();
    try folder.expectAll(&.{
        .{ .args = &.{ "run", "show" }, .env = &.{}, .stdout =
        \\dev
        \\✓ show (Nms)
        \\
        },
        .{ .args = &.{ "run", "show" }, .env = &.{.{ "ZR_PROFILE", "live" }}, .stdout =
        \\live
        \\✓ show (Nms)
        \\
        },
        .{
            .args = &.{ "run", "show", "--profile", "dev" },
            .env = &.{.{ "ZR_PROFILE", "live" }},
            .stdout =
            \\dev
            \\✓ show (Nms)
            \\
            ,
        },
        .{ .args = &.{ "run", "show" }, .env = &.{.{ "ZR_PROFILE", "" }}, .stdout =
        \\dev
        \\✓ show (Nms)
        \\
        },
        .{ .args = &.{ "run", "where", "--profile", "live" }, .env = &.{}, .stdout =
        \\in tokyo
        \\✓ where (Nms)
        \\
        },
        .{ .args = &.{ "run", "where" }, .env = &.{}, .stdout =
        \\in {{place}}
        \\✓ where (Nms)
        \\
        },
        .{ .args = &.{ "run", "slow" }, .env = &.{}, .code = 1, .stderr =
        \\✗ [slow]: stopped after its timeout of 1s
        \\✗ slow (exit: 124)
        \\
        },
        .{ .args = &.{ "run", "patient" }, .env = &.{}, .stdout =
        \\done
        \\✓ patient (Nms)
        \\
        },
        .{ .args = &.{ "run", "a,b" }, .env = &.{}, .stdout =
        \\Running 2 tasks:
        \\  - a
        \\  - b
        \\
        \\a1
        \\a2
        \\b1
        \\b2
        \\✓ a (Nms)
        \\✓ b (Nms)
        \\2 tasks  v 2 passed  (Nms)
        \\
        },
    });
    try folder.write("zr.toml",
        \\[settings]
        \\default_profile = "nobody"
        \\
        \\[tasks.a]
        \\cmd = "echo a"
        \\
    );
    try folder.expectAll(&.{
        .{ .args = &.{ "run", "a" }, .env = &.{}, .code = 1, .stderr =
        \\✗ profile: 'nobody' not found in FOLDER/zr.toml
        \\
        \\  Hint: Add [profiles.nobody] to your zr.toml
        \\
        },
    });
}

// The shell would look for them in the folder that it is in at the moment.
test "a folder in PATH counts from the one where the task runs" {
    var folder: Folder = try .init(&.{
        .{
            "zr.toml",
            \\[tasks.here]
            \\cmd = "cd sub && echo \"$PATH\""
            \\env = { PATH = "tools:/x:../y/./z::${PATH}" }
            \\
            \\[tasks.there]
            \\cmd = "echo \"$PATH\""
            \\cwd = "sub"
            \\env = { PATH = "${PATH}:tools" }
            \\
            \\[tasks.other]
            \\cmd = "echo $MY_PATH"
            \\env = { MY_PATH = "tools" }
            \\
        },
        .{ "sub/file", "" },
    });
    defer folder.deinit();
    try folder.expectAll(&.{
        .{ .args = &.{ "run", "here" }, .env = &.{}, .stdout =
        \\FOLDER/tools:/x:FOLDER/../y/./z::/usr/bin:/bin
        \\✓ here (Nms)
        \\
        },
        .{ .args = &.{ "run", "there" }, .env = &.{}, .stdout =
        \\/usr/bin:/bin:FOLDER/sub/tools
        \\✓ there (Nms)
        \\
        },
        .{ .args = &.{ "run", "other" }, .env = &.{}, .stdout =
        \\tools
        \\✓ other (Nms)
        \\
        },
        .{ .args = &.{ "run", "--env", "PATH=tools:/bin", "there" }, .env = &.{}, .stdout =
        \\tools:/bin
        \\✓ there (Nms)
        \\
        },
    });
}
