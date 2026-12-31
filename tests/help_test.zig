//! What zr tells about a task: `zr help`, `zr run TASK --help` and `zr man`.

const Folder = @import("folder.zig").Folder;
const expectAll = @import("folder.zig").expectAll;

test "all that a task can have" {
    const settings =
        \\[tasks.deploy]
        \\cmd = """
        \\./build.sh --release
        \\  ./upload.sh {{env}}
        \\"""
        \\params = [
        \\  { name = "env", description = "Where it goes" },
        \\  { name = "count", type = "number", default = "2" },
        \\  { name = "note", default = "" },
        \\]
        \\input_prompt = [
        \\  { name = "user", prompt = "Who are you?" },
        \\  { name = "size", choices = ["s", "l"], default = "s", description = "Of the machine" },
        \\  { name = "key", default = "sesame", secret = true },
        \\]
        \\examples = ["zr run deploy env=live", "zr run deploy live 3"]
        \\aliases = ["ship"]
        \\see_also = ["build", "gone"]
        \\deps = ["build"]
        \\deps_serial = ["a", "b"]
        \\deps_optional = ["lint"]
        \\deps_if = [{ task = "test", condition = "env.CI == 'true'" }]
        \\
        \\[tasks.deploy.description]
        \\short = "Puts it on a server"
        \\long = """
        \\Needs a key for the server.
        \\
        \\  Two lines.
        \\"""
        \\
        \\[tasks.deploy.outputs]
        \\"dist/app.tar.gz" = "The program"
        \\"dist/a.log" = "What it did"
        \\"dist/빌드" = ""
        \\
        \\[tasks.build]
        \\cmd = "make"
        \\description = "Builds it"
        \\
        \\[tasks.a]
        \\[tasks.b]
        \\deps = ["a"]
        \\
        \\[tasks.test]
        \\cmd = "true"
        \\examples = []
        \\see_also = []
        \\outputs = {}
        \\
    ;
    try expectAll(settings, &.{
        .{ .args = &.{ "help", "deploy" }, .stdout =
        \\Usage: zr run deploy env=<env> [count=<count>] [note=<note>]
        \\
        \\Puts it on a server
        \\
        \\Needs a key for the server.
        \\
        \\  Two lines.
        \\
        \\Parameters:
        \\  env    Where it goes (required)
        \\  count  (number, default: 2)
        \\  note   (default: "")
        \\
        \\Questions:
        \\  user  Who are you? (required)
        \\  size  Of the machine (s or l, default: s)
        \\  key   (default: ***)
        \\
        \\Examples:
        \\  zr run deploy env=live
        \\  zr run deploy live 3
        \\
        \\Command:
        \\  ./build.sh --release
        \\    ./upload.sh {{env}}
        \\
        \\Dependencies:
        \\  build
        \\  a      one after the other
        \\  b      one after the other
        \\  lint   if there is such a task
        \\  test   if env.CI == 'true'
        \\
        \\Outputs:
        \\  dist/a.log       What it did
        \\  dist/app.tar.gz  The program
        \\  dist/빌드
        \\
        \\Other names:
        \\  ship
        \\
        \\See also:
        \\  build
        \\  gone
        \\
        },
        .{ .args = &.{ "run", "deploy", "--help" }, .stdout =
        \\Usage: zr run deploy env=<env> [count=<count>] [note=<note>]
        \\
        \\Puts it on a server
        \\
        \\Needs a key for the server.
        \\
        \\  Two lines.
        \\
        \\Parameters:
        \\  env    Where it goes (required)
        \\  count  (number, default: 2)
        \\  note   (default: "")
        \\
        \\Questions:
        \\  user  Who are you? (required)
        \\  size  Of the machine (s or l, default: s)
        \\  key   (default: ***)
        \\
        \\Examples:
        \\  zr run deploy env=live
        \\  zr run deploy live 3
        \\
        \\Command:
        \\  ./build.sh --release
        \\    ./upload.sh {{env}}
        \\
        \\Dependencies:
        \\  build
        \\  a      one after the other
        \\  b      one after the other
        \\  lint   if there is such a task
        \\  test   if env.CI == 'true'
        \\
        \\Outputs:
        \\  dist/a.log       What it did
        \\  dist/app.tar.gz  The program
        \\  dist/빌드
        \\
        \\Other names:
        \\  ship
        \\
        \\See also:
        \\  build
        \\  gone
        \\
        },
        .{ .args = &.{ "run", "deploy", "-h" }, .stdout =
        \\Usage: zr run deploy env=<env> [count=<count>] [note=<note>]
        \\
        \\Puts it on a server
        \\
        \\Needs a key for the server.
        \\
        \\  Two lines.
        \\
        \\Parameters:
        \\  env    Where it goes (required)
        \\  count  (number, default: 2)
        \\  note   (default: "")
        \\
        \\Questions:
        \\  user  Who are you? (required)
        \\  size  Of the machine (s or l, default: s)
        \\  key   (default: ***)
        \\
        \\Examples:
        \\  zr run deploy env=live
        \\  zr run deploy live 3
        \\
        \\Command:
        \\  ./build.sh --release
        \\    ./upload.sh {{env}}
        \\
        \\Dependencies:
        \\  build
        \\  a      one after the other
        \\  b      one after the other
        \\  lint   if there is such a task
        \\  test   if env.CI == 'true'
        \\
        \\Outputs:
        \\  dist/a.log       What it did
        \\  dist/app.tar.gz  The program
        \\  dist/빌드
        \\
        \\Other names:
        \\  ship
        \\
        \\See also:
        \\  build
        \\  gone
        \\
        },
        .{ .args = &.{ "help", "build" }, .stdout =
        \\Usage: zr run build
        \\
        \\Builds it
        \\
        \\Command:
        \\  make
        \\
        },
        .{ .args = &.{ "help", "b" }, .stdout =
        \\Usage: zr run b
        \\
        \\Dependencies:
        \\  a
        \\
        },
        .{ .args = &.{ "help", "a" }, .stdout = "Usage: zr run a\n" },
        .{ .args = &.{ "help", "test" }, .stdout =
        \\Usage: zr run test
        \\
        \\Command:
        \\  true
        \\
        },
    });
}

test "the name of the task" {
    const settings =
        \\[tasks.build]
        \\cmd = "make"
        \\aliases = ["b"]
        \\
        \\[tasks."빌드:모두"]
        \\cmd = "make all"
        \\
    ;
    try expectAll(settings, &.{
        .{ .args = &.{ "help", "b" }, .stdout =
        \\Usage: zr run build
        \\
        \\Command:
        \\  make
        \\
        \\Other names:
        \\  b
        \\
        },
        .{
            .args = &.{ "help", "bui" },
            .stdout =
            \\Usage: zr run build
            \\
            \\Command:
            \\  make
            \\
            \\Other names:
            \\  b
            \\
            ,
            .stderr = "Resolved 'bui' → 'build'\n",
        },
        .{ .args = &.{ "help", "빌드:모두" }, .stdout =
        \\Usage: zr run 빌드:모두
        \\
        \\Command:
        \\  make all
        \\
        },
        .{ .args = &.{ "help", "biuld" }, .code = 1, .stderr =
        \\✗ help: Task 'biuld' not found
        \\
        \\  Did you mean?
        \\    build
        \\
        },
        .{ .args = &.{ "help", "nobody" }, .code = 1, .stderr =
        \\✗ help: Task 'nobody' not found
        \\
        \\  Hint: Run 'zr list' to see available tasks
        \\
        },
        .{ .args = &.{ "run", "nobody", "--help" }, .code = 1, .stderr =
        \\✗ run: Task 'nobody' not found
        \\
        \\  Hint: Run 'zr list' to see available tasks
        \\
        },
        .{ .args = &.{ "man", "nobody" }, .code = 1, .stderr =
        \\✗ man: Task 'nobody' not found
        \\
        \\  Hint: Run 'zr list' to see available tasks
        \\
        },
        .{
            .args = &.{ "man", "bui" },
            .stdout =
            \\.TH "ZR\-BUILD" 1 "" "" "ZR Manual"
            \\.SH NAME
            \\zr\-build
            \\.SH SYNOPSIS
            \\\fBzr run\fR build
            \\.SH COMMAND
            \\.PP
            \\.nf
            \\.RS
            \\make
            \\.RE
            \\.fi
            \\.SH OTHER NAMES
            \\\fBb\fR
            \\.br
            \\
            ,
            .stderr = "Resolved 'bui' → 'build'\n",
        },
        .{ .args = &.{ "help", "build", "b" }, .code = 1, .stderr =
        \\✗ help: unexpected argument 'b'
        \\
        \\  Hint: zr help --help
        \\
        },
    });
}

// groff shows each text as it is.
test "a man page" {
    const settings =
        \\[tasks."make.all-of-it"]
        \\cmd = """
        \\echo 'a\\b' "c"
        \\.x --y `z` ^ ~
        \\"""
        \\params = [{ name = "v", description = ".Which" }, { name = "w", default = "~/x" }]
        \\examples = ["zr run make.all-of-it v=1"]
        \\deps = ["one", "two"]
        \\deps_if = [{ task = "three", condition = "env.CI == '1'" }]
        \\see_also = ["a-b", "c"]
        \\
        \\[tasks."make.all-of-it".description]
        \\short = "Makes it\nall"
        \\long = """
        \\.all of it
        \\
        \\and more
        \\"""
        \\
        \\[tasks.one]
        \\[tasks.two]
        \\[tasks.three]
        \\[tasks.plain]
        \\cmd = "true"
        \\
    ;
    try expectAll(settings, &.{
        .{ .args = &.{ "man", "make.all-of-it" }, .stdout =
        \\.TH "ZR\-MAKE.ALL\-OF\-IT" 1 "" "" "ZR Manual"
        \\.SH NAME
        \\zr\-make.all\-of\-it \- Makes it
        \\.SH SYNOPSIS
        \\\fBzr run\fR make.all\-of\-it v=\fIv\fR [w=\fIw\fR]
        \\.SH DESCRIPTION
        \\Makes it
        \\all
        \\.PP
        \\\&.all of it
        \\
        \\and more
        \\.SH PARAMETERS
        \\.TP
        \\\fBv\fR
        \\\&\&.Which (required)
        \\.TP
        \\\fBw\fR
        \\\&(default: \(ti/x)
        \\.SH EXAMPLES
        \\.PP
        \\.nf
        \\.RS
        \\zr run make.all\-of\-it v=1
        \\.RE
        \\.fi
        \\.SH COMMAND
        \\.PP
        \\.nf
        \\.RS
        \\echo \(aqa\eb\(aq \(dqc\(dq
        \\\&.x \-\-y \(gaz\(ga \(ha \(ti
        \\.RE
        \\.fi
        \\.SH DEPENDENCIES
        \\.TP
        \\\fBone\fR
        \\\&
        \\.TP
        \\\fBtwo\fR
        \\\&
        \\.TP
        \\\fBthree\fR
        \\\&if env.CI == \(aq1\(aq
        \\.SH SEE ALSO
        \\\fBa\-b\fR
        \\.br
        \\\fBc\fR
        \\.br
        \\
        },
        .{ .args = &.{ "man", "plain" }, .stdout =
        \\.TH "ZR\-PLAIN" 1 "" "" "ZR Manual"
        \\.SH NAME
        \\zr\-plain
        \\.SH SYNOPSIS
        \\\fBzr run\fR plain
        \\.SH COMMAND
        \\.PP
        \\.nf
        \\.RS
        \\true
        \\.RE
        \\.fi
        \\
        },
    });
}

test "descriptions that are written wrong" {
    var folder: Folder = try .init(&.{
        .{
            "both.toml",
            \\[tasks.a]
            \\description = "x"
            \\[tasks.a.description]
            \\short = "x"
            \\
        },
        .{
            "short.toml",
            \\[tasks.a.description]
            \\long = "x"
            \\
        },
        .{
            "examples.toml",
            \\[tasks.a]
            \\examples = "x"
            \\
        },
        .{
            "outputs.toml",
            \\[tasks.a]
            \\outputs = ["x"]
            \\
        },
        .{
            "see_also.toml",
            \\[tasks.a]
            \\see_also = [1]
            \\
        },
    });
    defer folder.deinit();
    try folder.expectAll(&.{
        .{ .args = &.{ "help", "a", "--config", "both.toml" }, .code = 1, .stderr =
        \\error: both.toml:3:10: `description` is already defined as another kind of value (line 2)
        \\✗ Config: Failed to load both.toml: TypeConflict
        \\
        },
        .{ .args = &.{ "help", "a", "--config", "short.toml" }, .code = 1, .stderr =
        \\error: short.toml:1:10: tasks.a.description: missing field "short"
        \\✗ Config: Failed to load short.toml: MissingField
        \\
        },
        .{ .args = &.{ "help", "a", "--config", "examples.toml" }, .code = 1, .stderr =
        \\error: examples.toml:2:1: tasks.a.examples: expected array, found string
        \\✗ Config: Failed to load examples.toml: TypeMismatch
        \\
        },
        .{ .args = &.{ "help", "a", "--config", "outputs.toml" }, .code = 1, .stderr =
        \\error: outputs.toml:2:12: tasks.a.outputs[0]: expected array, found string
        \\✗ Config: Failed to load outputs.toml: TypeMismatch
        \\
        },
        .{ .args = &.{ "help", "a", "--config", "see_also.toml" }, .code = 1, .stderr =
        \\error: see_also.toml:2:13: tasks.a.see_also[0]: expected string, found int
        \\✗ Config: Failed to load see_also.toml: TypeMismatch
        \\
        },
    });
}
