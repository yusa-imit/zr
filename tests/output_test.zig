//! What a task prints: whose output is shown, which lines of it, and which tasks can use it.

const Folder = @import("folder.zig").Folder;
const expectAll = @import("folder.zig").expectAll;

// A task finds what those before it have printed on stdout in a variable and in `{{output.NAME}}`.
test "what tasks hand on" {
    const settings =
        \\[tasks.version]
        \\cmd = "printf ' 1.2  3 \n\n'; echo err >&2"
        \\share_output = true
        \\
        \\[tasks."make:the.one-two"]
        \\cmd = "echo made; echo more"
        \\share_output = true
        \\
        \\[tasks.chain]
        \\cmd = "echo after $ZR_OUTPUT_VERSION"
        \\share_output = true
        \\deps = ["version"]
        \\
        \\[tasks.nothing]
        \\cmd = "true"
        \\share_output = true
        \\
        \\[tasks.own]
        \\cmd = "echo own"
        \\
        \\[tasks.uses]
        \\cmd = """
        \\echo "[$ZR_OUTPUT_VERSION] [{{output.version}}] [$FROM] [$ZR_OUTPUT_CHAIN]"
        \\echo "[$ZR_OUTPUT_MAKE_THE_ONE_TWO] [${ZR_OUTPUT_NOTHING-unset}] [${ZR_OUTPUT_OWN-unset}]"
        \\"""
        \\env = { FROM = "<{{output.version}}>" }
        \\deps_serial = ["version", "make:the.one-two", "chain", "nothing", "own"]
        \\
        \\[tasks.fails]
        \\cmd = "echo partial; exit 1"
        \\share_output = true
        \\allow_failure = true
        \\
        \\[tasks.skipped]
        \\cmd = "echo skipped"
        \\share_output = true
        \\skip_if = "true"
        \\
        \\[tasks.last]
        \\cmd = "echo ${ZR_OUTPUT_FAILS-unset} ${ZR_OUTPUT_SKIPPED-unset} {{output.skipped}}"
        \\deps_serial = ["fails", "skipped"]
        \\
    ;
    try expectAll(settings, &.{
        .{
            .args = &.{ "run", "uses" },
            .stdout =
            \\ 1.2  3 
            \\
            \\made
            \\more
            \\after 1.2 3
            \\own
            \\[ 1.2  3] [ 1.2  3] [< 1.2  3>] [after 1.2 3]
            \\[made
            \\more] [] [unset]
            \\✓ version (Nms)
            \\✓ make:the.one-two (Nms)
            \\✓ chain (Nms)
            \\✓ nothing (Nms)
            \\✓ own (Nms)
            \\✓ uses (Nms)
            \\6 tasks  v 6 passed  (Nms)
            \\
            ,
            .stderr = "err\n",
        },
        .{ .args = &.{ "run", "uses", "--show-outputs", "--grep=nobody" }, .stdout =
        \\✓ version (Nms)
        \\✓ make:the.one-two (Nms)
        \\✓ chain (Nms)
        \\✓ nothing (Nms)
        \\✓ own (Nms)
        \\✓ uses (Nms)
        \\6 tasks  v 6 passed  (Nms)
        \\
        \\Captured outputs:
        \\  chain: after 1.2 3
        \\  make:the.one-two: made
        \\more
        \\  nothing: 
        \\  version:  1.2  3
        \\
        },
        .{ .args = &.{ "run", "own", "--show-outputs" }, .stdout =
        \\own
        \\✓ own (Nms)
        \\
        },
        .{
            .args = &.{ "run", "last", "--show-outputs" },
            .stdout =
            \\partial
            \\unset unset {{output.skipped}}
            \\- skipped (its skip_if is true)
            \\✓ last (Nms)
            \\3 tasks  v 1 passed  x 1 failed  - 1 skipped  (Nms)
            \\
            ,
            .stderr = "✗ fails (exit: 1)\n",
        },
    });
}

// What is shared is all of the last try, whatever is shown.
test "the output of more than one try" {
    const settings =
        \\[tasks.version]
        \\cmd = "echo one; echo two; test -e again || { touch again; exit 1; }"
        \\share_output = true
        \\retry = { max = 1, delay = "1ms" }
        \\
        \\[tasks.uses]
        \\cmd = "echo \"[$ZR_OUTPUT_VERSION]\""
        \\deps = ["version"]
        \\
        \\[tasks.connect]
        \\cmd = "echo try >> tries; echo connection refused >&2; test $(wc -l < tries) = 3"
        \\retry = { max = 5, delay = "1ms", on_patterns = ["refused", "reset"] }
        \\
        \\[tasks.other]
        \\cmd = "echo connection refused >&2; exit 1"
        \\retry = { max = 5, delay = "1ms", on_patterns = ["timeout"] }
        \\
    ;
    try expectAll(settings, &.{
        .{ .args = &.{ "run", "uses", "--grep=one" }, .stdout =
        \\one
        \\one
        \\[one
        \\✓ version (Nms, 2 tries)
        \\✓ uses (Nms)
        \\2 tasks  v 2 passed  (Nms)
        \\
        },
        .{
            .args = &.{ "run", "connect" },
            .stdout = "✓ connect (Nms, 3 tries)\n",
            .stderr =
            \\connection refused
            \\connection refused
            \\connection refused
            \\
            ,
        },
        .{ .args = &.{ "run", "other" }, .code = 1, .stderr =
        \\connection refused
        \\✗ other (exit: 1)
        \\
        },
    });
}

// Also what another task has from the one with the secret.
test "a secret is hidden in all tasks of the run" {
    const settings =
        \\[tasks.login]
        \\cmd = "echo {{token}}, $KEY and $MORE"
        \\share_output = true
        \\secrets = ["KEY"]
        \\redact = ["MORE", "NOT_THERE"]
        \\input_prompt = [{ name = "token", prompt = "Token", type = "secret" }]
        \\
        \\[tasks.after]
        \\cmd = "echo after $T, $ZR_OUTPUT_LOGIN >&2"
        \\env = { T = "-{{token}}-" }
        \\deps = ["login"]
        \\
        \\[tasks.other]
        \\cmd = "echo $KEY"
        \\
    ;
    try expectAll(settings, &.{
        .{
            .args = &.{ "run", "after", "--input", "token=sesame", "--show-outputs" },
            .env = &.{ .{ "KEY", "open" }, .{ "MORE", "wide" } },
            .stdout =
            \\***, *** and ***
            \\✓ login (Nms)
            \\✓ after (Nms)
            \\2 tasks  v 2 passed  (Nms)
            \\
            \\Captured outputs:
            \\  login: ***, *** and ***
            \\
            ,
            .stderr = "after -***-, ***, *** and ***\n",
        },
        .{
            .args = &.{ "run", "after", "--input", "token=sesame", "--json" },
            .env = &.{ .{ "KEY", "open" }, .{ "MORE", "wide" } },
            .stdout = "{\"success\":true,\"elapsed_ms\":N,\"tasks\":[{\"name\":\"login\"," ++
                "\"success\":true,\"exit_code\":0,\"duration_ms\":N,\"skipped\":false}," ++
                "{\"name\":\"after\",\"success\":true,\"exit_code\":0," ++
                "\"duration_ms\":N,\"skipped\":false}]}\n",
            .stderr =
            \\***, *** and ***
            \\after -***-, ***, *** and ***
            \\
            ,
        },
        .{
            .args = &.{ "run", "other" },
            .env = &.{ .{ "KEY", "open" }, .{ "MORE", "wide" } },
            .stdout =
            \\open
            \\✓ other (Nms)
            \\
            ,
        },
    });
}

// With `output_file` nothing is shown. With `silent` it is if the task fails. Both streams are read
// at the same time, so there is a pause between them where they come together.
test "whose output is shown" {
    var folder: Folder = try .init(&.{
        .{
            "zr.toml",
            \\[tasks.good]
            \\cmd = "echo out; echo err >&2"
            \\
            \\[tasks.bad]
            \\cmd = "echo out; sleep 0.1; echo err >&2; exit 2"
            \\
            \\[tasks.silent]
            \\cmd = "echo out; echo err >&2"
            \\silent = true
            \\
            \\[tasks.silent-bad]
            \\cmd = "echo out; sleep 0.1; echo err >&2; exit 1"
            \\silent = true
            \\
            \\[tasks.buffer-bad]
            \\cmd = "echo out; sleep 0.1; echo err >&2; exit 1"
            \\output_mode = "buffer"
            \\output_file = "logs/buffer.log"
            \\
            \\[tasks.discard-bad]
            \\cmd = "echo out; echo err >&2; exit 1"
            \\output_mode = "discard"
            \\
            \\[tasks.file]
            \\cmd = "echo out; sleep 0.1; echo err >&2"
            \\output_file = "logs/file.log"
            \\
            \\[tasks.stream]
            \\cmd = "echo out; echo err >&2"
            \\output_mode = "stream"
            \\output_file = "stream.log"
            \\
            \\[tasks.hidden]
            \\cmd = "echo out; echo err >&2"
            \\output_if = "env.OUTPUT_IS_SHOWN"
            \\
            \\[tasks.nowhere]
            \\cmd = "echo out"
            \\cwd = "nowhere"
            \\
            \\[tasks.lost]
            \\cmd = "touch ran"
            \\output_file = "absent/file.log"
            \\
        },
        .{ "logs/before", "" },
    });
    defer folder.deinit();
    try folder.expectAll(&.{
        .{
            .args = &.{ "run", "good" },
            .stdout =
            \\out
            \\✓ good (Nms)
            \\
            ,
            .stderr = "err\n",
        },
        .{
            .args = &.{ "run", "bad" },
            .code = 1,
            .stdout = "out\n",
            .stderr =
            \\err
            \\✗ bad (exit: 2)
            \\
            ,
        },
        .{ .args = &.{ "run", "silent" }, .stdout = "✓ silent (Nms)\n" },
        .{ .args = &.{ "run", "silent-bad" }, .code = 1, .stderr =
        \\out
        \\err
        \\✗ silent-bad (exit: 1)
        \\
        },
        .{ .args = &.{ "run", "buffer-bad" }, .code = 1, .stderr =
        \\out
        \\err
        \\✗ buffer-bad (exit: 1)
        \\
        },
        .{ .args = &.{ "run", "discard-bad" }, .code = 1, .stderr = "✗ discard-bad (exit: 1)\n" },
        .{ .args = &.{ "run", "file" }, .stdout = "✓ file (Nms)\n" },
        .{ .args = &.{ "run", "stream" }, .stdout = "✓ stream (Nms)\n" },
        .{ .args = &.{ "run", "hidden" }, .stdout = "✓ hidden (Nms)\n" },
        .{
            .args = &.{ "run", "hidden", "--env", "OUTPUT_IS_SHOWN=1" },
            .stdout =
            \\out
            \\✓ hidden (Nms)
            \\
            ,
            .stderr = "err\n",
        },
        .{ .args = &.{ "run", "lost" }, .code = 1, .stderr =
        \\✗ [lost]: FOLDER/absent/file.log: FileNotFound
        \\✗ lost (exit: 1)
        \\
        },
        .{ .args = &.{ "run", "nowhere" }, .code = 1, .stderr =
        \\✗ [nowhere]: the folder FOLDER/nowhere can't be used: FileNotFound
        \\✗ nowhere (exit: 1)
        \\
        },
        .{ .args = &.{ "run", "good", "--silent" }, .stdout = "✓ good (Nms)\n" },
        .{ .args = &.{ "run", "bad", "--silent" }, .code = 1, .stderr =
        \\out
        \\err
        \\✗ bad (exit: 2)
        \\
        },
        .{
            .args = &.{ "run", "good,silent-bad", "--output-on-failure" },
            .code = 1,
            .stdout =
            \\Running 2 task(s):
            \\  - good
            \\  - silent-bad
            \\
            \\✓ good (Nms)
            \\2 tasks  v 1 passed  x 1 failed  (Nms)
            \\
            ,
            .stderr =
            \\Output (silent-bad):
            \\out
            \\err
            \\✗ silent-bad (exit: 1)
            \\
            ,
        },
        .{
            .args = &.{ "run", "bad", "--output-on-failure", "--json" },
            .code = 1,
            .stdout = "{\"success\":false,\"elapsed_ms\":N,\"tasks\":[{\"name\":\"bad\"," ++
                "\"success\":false,\"exit_code\":2,\"duration_ms\":N," ++
                "\"skipped\":false}]}\n",
            .stderr =
            \\Output (bad):
            \\out
            \\err
            \\
            ,
        },
        .{ .args = &.{ "run", "good", "--output-on-failure", "-n" }, .stdout =
        \\Dry run — execution plan:
        \\  Level 0  [?] → good  [~Nms (avg), N-Nms range]
        \\
        \\Estimated total time: → Nms
        \\
        \\No tasks were executed.
        \\
        },
    });
    try folder.expectFile("logs/buffer.log", "out\nerr\n");
    try folder.expectFile("logs/file.log", "out\nerr\n");
    try folder.expectNoFile("ran");
}

test "lines that are shown" {
    const settings =
        \\[tasks.lines]
        \\cmd = "printf 'one\ntwo error\nthree\nfour warning\nfive\nsix\nseven error\n'"
        \\
        \\[tasks.other]
        \\cmd = "echo other; echo an error >&2; echo last; echo fine >&2"
        \\
    ;
    try expectAll(settings, &.{
        .{ .args = &.{ "run", "lines", "--grep=error" }, .stdout =
        \\two error
        \\seven error
        \\✓ lines (Nms)
        \\
        },
        .{ .args = &.{ "run", "lines", "--grep=error|warn" }, .stdout =
        \\two error
        \\four warning
        \\seven error
        \\✓ lines (Nms)
        \\
        },
        .{ .args = &.{ "run", "lines", "--grep-v=error" }, .stdout =
        \\one
        \\three
        \\four warning
        \\five
        \\six
        \\✓ lines (Nms)
        \\
        },
        .{ .args = &.{ "run", "lines", "--grep=error", "--grep-v=two" }, .stdout =
        \\seven error
        \\✓ lines (Nms)
        \\
        },
        .{ .args = &.{ "run", "lines", "--grep=error", "-C1" }, .stdout =
        \\one
        \\two error
        \\three
        \\six
        \\seven error
        \\✓ lines (Nms)
        \\
        },
        .{ .args = &.{ "run", "lines", "--grep=three", "--context=9" }, .stdout =
        \\one
        \\two error
        \\three
        \\four warning
        \\five
        \\six
        \\seven error
        \\✓ lines (Nms)
        \\
        },
        .{ .args = &.{ "run", "lines", "--grep=nothing" }, .stdout = "✓ lines (Nms)\n" },
        .{ .args = &.{ "run", "lines", "--grep=" }, .stdout =
        \\one
        \\two error
        \\three
        \\four warning
        \\five
        \\six
        \\seven error
        \\✓ lines (Nms)
        \\
        },
        .{ .args = &.{ "run", "lines", "--grep=e", "--highlight=error", "--no-color" }, .stdout =
        \\one
        \\two error
        \\three
        \\five
        \\seven error
        \\✓ lines (Nms)
        \\
        },
        .{
            .args = &.{ "run", "lines,other", "--grep=error" },
            .stdout =
            \\Running 2 task(s):
            \\  - lines
            \\  - other
            \\
            \\two error
            \\seven error
            \\✓ lines (Nms)
            \\✓ other (Nms)
            \\2 tasks  v 2 passed  (Nms)
            \\
            ,
            .stderr = "an error\n",
        },
        .{ .args = &.{ "run", "other", "--grep=other", "-C1" }, .stdout =
        \\other
        \\last
        \\✓ other (Nms)
        \\
        },
        .{
            .args = &.{ "run", "other", "--grep=error", "-C1" },
            .stdout = "✓ other (Nms)\n",
            .stderr =
            \\an error
            \\fine
            \\
            ,
        },
        .{
            .args = &.{ "run", "lines", "--context=x", "--grep=o" },
            .code = 1,
            .stderr = "✗ --context: it needs a number from 0 to 100, not 'x'\n",
        },
    });
}
