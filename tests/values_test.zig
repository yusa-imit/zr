//! What a task gets from the one who runs it: values for its parameters, the words after `--`,
//! answers to its questions, and a yes.

const expectAll = @import("folder.zig").expectAll;

test "the parameters of a task" {
    const settings =
        \\[tasks.deploy]
        \\description = "Send it out"
        \\cmd = "echo $STAGE {{region}} {{count}}; echo {{region}} > last.txt"
        \\env = { STAGE = "{{stage}}" }
        \\params = [
        \\    { name = "stage", description = "Where to" },
        \\    { name = "region", default = "eu", description = "Which region" },
        \\    { name = "count", type = "number", default = "1" },
        \\    { name = "fast", type = "bool", default = "false" },
        \\]
        \\
        \\[tasks.plain]
        \\cmd = "echo plain"
        \\params = []
        \\
    ;
    try expectAll(settings, &.{
        .{ .args = &.{"list"}, .stdout =
        \\Tasks:
        \\  [d] → deploy               (stage, region=eu, count=1, fast=false) Send it out
        \\  [p] → plain
        \\
        },
        .{ .args = &.{ "run", "deploy", "--help" }, .stdout =
        \\Usage: zr run deploy stage=<stage> [region=<region>] [count=<count>] [fast=<fast>]
        \\
        \\Send it out
        \\
        \\Parameters:
        \\  stage   Where to (required)
        \\  region  Which region (default: eu)
        \\  count   (number, default: 1)
        \\  fast    (bool, default: false)
        \\
        \\Command:
        \\  echo $STAGE {{region}} {{count}}; echo {{region}} > last.txt
        \\
        },
        .{ .args = &.{ "run", "deploy" }, .code = 1, .stderr =
        \\✗ run: Required parameter 'stage' not provided
        \\
        \\  Hint: Where to
        \\
        },
        .{ .args = &.{ "run", "deploy", "test" }, .stdout =
        \\test eu 1
        \\✓ deploy (Nms)
        \\
        },
        .{ .args = &.{ "run", "deploy", "stage=test" }, .stdout =
        \\test eu 1
        \\✓ deploy (Nms)
        \\
        },
        .{ .args = &.{ "run", "deploy", "test", "us", "3" }, .stdout =
        \\test us 3
        \\✓ deploy (Nms)
        \\
        },
        // A word goes to the first parameter that has no name=value.
        .{ .args = &.{ "run", "deploy", "us", "stage=test", "count=3" }, .stdout =
        \\test us 3
        \\✓ deploy (Nms)
        \\
        },
        .{ .args = &.{ "run", "deploy", "--param", "stage=test", "--param=region=us" }, .stdout =
        \\test us 1
        \\✓ deploy (Nms)
        \\
        },
        .{ .args = &.{ "run", "deploy", "stage=in two words", "region=a=b" }, .stdout =
        \\in two words a=b 1
        \\✓ deploy (Nms)
        \\
        },
        .{
            .args = &.{ "run", "deploy", "test", "count=many" },
            .code = 1,
            .stderr =
            \\✗ run: Invalid value for parameter 'count': expected type 'number', got 'many'
            \\
            ,
        },
        .{
            .args = &.{ "run", "deploy", "test", "eu", "many" },
            .code = 1,
            .stderr =
            \\✗ run: Invalid value for parameter 'count': expected type 'number', got 'many'
            \\
            ,
        },
        .{
            .args = &.{ "run", "deploy", "test", "fast=maybe" },
            .code = 1,
            .stderr =
            \\✗ run: Invalid value for parameter 'fast': expected type 'bool', got 'maybe'
            \\
            ,
        },
        .{ .args = &.{ "run", "deploy", "test", "fast=true" }, .stdout =
        \\test eu 1
        \\✓ deploy (Nms)
        \\
        },
        .{
            .args = &.{ "run", "deploy", "stage=test", "colour=red" },
            .code = 1,
            .stderr = "✗ run: Unknown parameter 'colour' for task 'deploy'\n",
        },
        .{
            .args = &.{ "run", "deploy", "test", "eu", "1", "true", "more" },
            .code = 1,
            .stderr = "✗ run: 'deploy' takes no value 'more'\n",
        },
        .{
            .args = &.{ "run", "deploy", "--param", "stage" },
            .code = 1,
            .stderr = "✗ run: --param needs name=value, not 'stage'\n",
        },
        .{ .args = &.{ "run", "plain" }, .stdout =
        \\plain
        \\✓ plain (Nms)
        \\
        },
        .{
            .args = &.{ "run", "plain", "test" },
            .code = 1,
            .stderr = "✗ run: 'plain' takes no value 'test'\n",
        },
        .{
            .args = &.{ "run", "deploy,plain", "test" },
            .code = 1,
            .stdout =
            \\Running 2 task(s):
            \\  - deploy
            \\  - plain
            \\
            \\
            ,
            .stderr =
            \\✗ run: with 2 tasks, 'test' needs the name of a parameter
            \\
            \\  Hint: name=value
            \\
            ,
        },
        .{ .args = &.{ "run", "deploy,plain", "stage=test" }, .stdout =
        \\Running 2 task(s):
        \\  - deploy
        \\  - plain
        \\
        \\test eu 1
        \\plain
        \\✓ deploy (Nms)
        \\✓ plain (Nms)
        \\2 tasks  v 2 passed  (Nms)
        \\
        },
        .{ .args = &.{ "history", "--limit", "1" }, .stdout =
        \\Recent Runs:
        \\
        \\✓  → deploy,plain          Nms  (2 task(s))  just now  (stage=test)
        \\
        },
    });
}

test "the words after --" {
    const settings =
        \\[tasks.count]
        \\cmd = "eval \"set -- $ZR_ARGS\"; echo $#: \"$1\", {{name}}"
        \\params = [{ name = "name", default = "nobody" }]
        \\
        \\[tasks.asks]
        \\cmd = "echo ${ZR_ARGS-unset}."
        \\
    ;
    try expectAll(settings, &.{
        .{ .args = &.{ "run", "count" }, .stdout =
        \\0: , nobody
        \\✓ count (Nms)
        \\
        },
        .{ .args = &.{ "run", "count", "--", "two words", "--dry-run" }, .stdout =
        \\2: two words, nobody
        \\✓ count (Nms)
        \\
        },
        .{ .args = &.{ "run", "count", "name=me", "--", "--param", "name=you" }, .stdout =
        \\2: --param, me
        \\✓ count (Nms)
        \\
        },
        .{ .args = &.{ "run", "asks" }, .stdout =
        \\unset.
        \\✓ asks (Nms)
        \\
        },
        .{ .args = &.{ "run", "asks", "--" }, .stdout =
        \\.
        \\✓ asks (Nms)
        \\
        },
        .{ .args = &.{ "run", "asks", "--", "it's", "a \"b\"", "$HOME" }, .stdout =
        \\'it'\''s' 'a "b"' '$HOME'.
        \\✓ asks (Nms)
        \\
        },
    });
}

test "what a task asks for" {
    const settings =
        \\[tasks.tag]
        \\cmd = "echo {{version}} {{channel}}"
        \\input_prompt = [
        \\    { name = "version", prompt = "Which version?", default = "patch" },
        \\    { name = "channel", prompt = "Channel:", default = "beta", choices = ["beta", "rc"] },
        \\]
        \\
        \\[tasks.count]
        \\cmd = "echo {{count}} {{sure}}"
        \\input_prompt = [
        \\    { name = "count", prompt = "How many", type = "number" },
        \\    { name = "sure", prompt = "Sure", type = "bool", default = "true" },
        \\]
        \\
        \\[tasks.login]
        \\cmd = "echo logged in with {{token}}"
        \\input_prompt = [{ name = "token", prompt = "Token", default = "abc", secret = true }]
        \\
        \\[tasks.both]
        \\cmd = "echo {{stage}}"
        \\params = [{ name = "stage", default = "test" }]
        \\input_prompt = [{ name = "stage", prompt = "Where to?" }]
        \\
        \\[tasks.short]
        \\cmd = "echo {{size}}"
        \\input_prompt = [{ name = "size", default = "5" }]
        \\
    ;
    try expectAll(settings, &.{
        .{ .args = &.{ "run", "tag", "--dry-run" }, .stdout =
        \\Dry run — execution plan:
        \\  Level 0  [?] → tag
        \\
        \\No tasks were executed.
        \\
        \\Input prompts:
        \\  version: Which version? [default: patch]
        \\  channel: Channel: [default: beta]
        \\
        },
        .{ .args = &.{ "run", "tag", "--input", "version=2.0", "--dry-run" }, .stdout =
        \\Dry run — execution plan:
        \\  Level 0  [?] → tag
        \\
        \\No tasks were executed.
        \\
        \\Input prompts:
        \\  version: Which version? (value: 2.0)
        \\  channel: Channel: [default: beta]
        \\
        },
        .{ .args = &.{ "run", "login", "--dry-run" }, .stdout =
        \\Dry run — execution plan:
        \\  Level 0  [?] → login
        \\
        \\No tasks were executed.
        \\
        \\Input prompts:
        \\  token: Token [default: [HIDDEN]]
        \\
        },
        .{
            .args = &.{ "explain", "login", "tag", "count" },
            .stdout = "3 tasks for login, tag, count:\n" ++
                "\n" ++
                "1. count\n" ++
                "   cmd = \"echo {{count}} {{sure}}\"\n" ++
                "   input_prompt = [{ name = \"count\", prompt = \"How many\"," ++
                " type = \"number\" }, { name = \"sure\", prompt = \"Sure\"," ++
                " default = \"true\", type = \"bool\" }]\n" ++
                "\n" ++
                "2. login\n" ++
                "   cmd = \"echo logged in with {{token}}\"\n" ++
                "   input_prompt = [{ name = \"token\", prompt = \"Token\"," ++
                " default = \"***\", secret = true }]\n" ++
                "\n" ++
                "3. tag\n" ++
                "   cmd = \"echo {{version}} {{channel}}\"\n" ++
                "   input_prompt = [{ name = \"version\", prompt = \"Which version?\"," ++
                " default = \"patch\" }, { name = \"channel\", prompt = \"Channel:\"," ++
                " default = \"beta\", choices = [\"beta\", \"rc\"] }]\n",
        },
        .{
            .args = &.{ "explain", "login", "tag", "count", "--json" },
            .stdout = "{\"tasks\":[{\"name\":\"count\",\"cmd\":\"echo {{count}} {{sure}}\"," ++
                "\"deps\":[],\"input_prompts\":[{\"name\":\"count\"," ++
                "\"prompt\":\"How many\",\"type\":\"number\"}," ++
                "{\"name\":\"sure\",\"prompt\":\"Sure\",\"default\":\"true\"," ++
                "\"type\":\"bool\"}]},{\"name\":\"login\"," ++
                "\"cmd\":\"echo logged in with {{token}}\",\"deps\":[]," ++
                "\"input_prompts\":[{\"name\":\"token\",\"prompt\":\"Token\"," ++
                "\"default\":\"[HIDDEN]\"}]},{\"name\":\"tag\"," ++
                "\"cmd\":\"echo {{version}} {{channel}}\",\"deps\":[]," ++
                "\"input_prompts\":[{\"name\":\"version\"," ++
                "\"prompt\":\"Which version?\",\"default\":\"patch\"}," ++
                "{\"name\":\"channel\",\"prompt\":\"Channel:\",\"default\":\"beta\"," ++
                "\"choices\":[\"beta\",\"rc\"]}]}],\"total\":3}\n",
        },
        .{ .args = &.{ "run", "tag" }, .input = "2.0\nrc\n", .stdout =
        \\Which version? [patch]: 
        \\Channel [beta]: 
        \\2.0 rc
        \\✓ tag (Nms)
        \\
        },
        .{ .args = &.{ "run", "tag" }, .input = "\n\n", .stdout =
        \\Which version? [patch]: 
        \\Channel [beta]: 
        \\patch beta
        \\✓ tag (Nms)
        \\
        },
        .{ .args = &.{ "run", "tag" }, .stdout =
        \\Which version? [patch]: 
        \\Channel [beta]: 
        \\patch beta
        \\✓ tag (Nms)
        \\
        },
        .{
            .args = &.{ "run", "tag" },
            .input = "2.0\nother\n",
            .code = 1,
            .stdout =
            \\Which version? [patch]: 
            \\Channel [beta]: 
            \\
            ,
            .stderr =
            \\✗ run: Input 'channel': invalid choice 'other'
            \\
            \\  Valid choices: beta rc
            \\  Hint: Use --input channel=<choice>
            \\
            ,
        },
        .{ .args = &.{ "run", "tag", "--input", "version=2.0" }, .input = "rc\n", .stdout =
        \\Channel [beta]: 
        \\2.0 rc
        \\✓ tag (Nms)
        \\
        },
        .{
            .args = &.{
                "run",               "tag", "--input", "version=2.0", "--param", "version=3.0",
                "--non-interactive",
            },
            .stdout =
            \\2.0 beta
            \\✓ tag (Nms)
            \\
            ,
        },
        .{
            .args = &.{ "run", "tag", "--input", "channel=other" },
            .code = 1,
            .stdout = "Which version? [patch]: \n",
            .stderr =
            \\✗ run: Input 'channel': invalid choice 'other'
            \\
            \\  Valid choices: beta rc
            \\  Hint: Use --input channel=<choice>
            \\
            ,
        },
        .{ .args = &.{ "run", "tag", "--non-interactive" }, .stdout =
        \\patch beta
        \\✓ tag (Nms)
        \\
        },
        .{ .args = &.{ "run", "count" }, .input = "3\n\n", .stdout =
        \\How many: 
        \\Sure [true]: 
        \\3 true
        \\✓ count (Nms)
        \\
        },
        .{
            .args = &.{ "run", "count" },
            .input = "many\n",
            .code = 1,
            .stdout = "How many: \n",
            .stderr =
            \\✗ run: Input 'count': expected number, got 'many'
            \\
            \\  Hint: Use --input count=<value>
            \\
            ,
        },
        .{
            .args = &.{ "run", "count" },
            .input = "\n",
            .code = 1,
            .stdout = "How many: \n",
            .stderr =
            \\✗ run: required input 'count' not provided
            \\
            \\  Hint: Use --input count=VALUE
            \\
            ,
        },
        .{ .args = &.{ "run", "count", "--non-interactive" }, .code = 1, .stderr =
        \\✗ run: required input 'count' not provided
        \\
        \\  Hint: Use --input count=VALUE
        \\
        },
        .{
            .args = &.{ "run", "count", "--input", "count=3", "--input", "sure=maybe" },
            .code = 1,
            .stderr =
            \\✗ run: Input 'sure': expected bool, got 'maybe'
            \\
            \\  Hint: Use --input sure=<value>
            \\
            ,
        },
        .{ .args = &.{ "run", "login" }, .code = 1, .stderr =
        \\✗ run: secret input 'token' requires explicit --input flag
        \\
        \\  Hint: Use --input token=VALUE (secret inputs never use defaults automatically)
        \\
        },
        .{ .args = &.{ "run", "login", "--input", "token=secret" }, .stdout =
        \\logged in with ***
        \\✓ login (Nms)
        \\
        },
        .{ .args = &.{ "run", "both" }, .stdout =
        \\test
        \\✓ both (Nms)
        \\
        },
        .{ .args = &.{ "run", "both", "stage=live" }, .stdout =
        \\live
        \\✓ both (Nms)
        \\
        },
        // Without a text, the name is the question.
        .{ .args = &.{ "run", "short" }, .input = "6\n", .stdout =
        \\size [5]: 
        \\6
        \\✓ short (Nms)
        \\
        },
        .{
            .args = &.{ "run", "tag", "--input", "version" },
            .code = 1,
            .stderr = "✗ run: --input needs name=value, not 'version'\n",
        },
        .{
            .args = &.{ "run", "tag", "--input", "colour=red", "--non-interactive" },
            .code = 1,
            .stderr = "✗ run: Unknown input 'colour' for task 'tag'\n",
        },
    });
}

test "a task that needs a yes" {
    const settings =
        \\[tasks.build]
        \\cmd = "echo build"
        \\confirm = true
        \\
        \\[tasks.deploy]
        \\cmd = "echo deploy {{stage}}"
        \\confirm = "Really?"
        \\deps = ["build"]
        \\params = [{ name = "stage", default = "test" }]
        \\
        \\[tasks.sometimes]
        \\cmd = "echo sometimes {{stage}}"
        \\confirm_if = "params.stage == 'live'"
        \\params = [{ name = "stage", default = "test" }]
        \\
        \\[tasks.never]
        \\cmd = "echo never"
        \\confirm = true
        \\confirm_if = "false"
        \\
    ;
    try expectAll(settings, &.{
        .{ .args = &.{"list"}, .stdout =
        \\Tasks:
        \\  [b] → build
        \\  [d] → deploy               (stage=test)
        \\  [n] → never
        \\  [s] → sometimes            (stage=test)
        \\
        },
        .{ .args = &.{ "run", "deploy", "--dry-run" }, .stdout =
        \\Dry run — execution plan:
        \\  Level 0  [?] → build
        \\  Level 1  [?] → deploy
        \\
        \\No tasks were executed.
        \\
        \\Confirmations required:
        \\  deploy: Really?
        \\  build: Run task 'build'?
        \\
        },
        .{ .args = &.{ "explain", "deploy", "sometimes" }, .stdout =
        \\3 tasks for deploy, sometimes:
        \\
        \\1. build
        \\   cmd = "echo build"
        \\   confirm = true
        \\
        \\2. sometimes
        \\   cmd = "echo sometimes {{stage}}"
        \\   task_params = [{ name = "stage", default = "test" }]
        \\   confirm_if = "params.stage == 'live'"
        \\
        \\3. deploy
        \\   cmd = "echo deploy {{stage}}"
        \\   deps = ["build"]
        \\   task_params = [{ name = "stage", default = "test" }]
        \\   confirm = "Really?"
        \\
        },
        .{
            .args = &.{ "explain", "deploy", "sometimes", "--json" },
            .stdout = "{\"tasks\":[{\"name\":\"build\",\"cmd\":\"echo build\",\"deps\":[]," ++
                "\"confirm\":true},{\"name\":\"sometimes\"," ++
                "\"cmd\":\"echo sometimes {{stage}}\",\"deps\":[]," ++
                "\"confirm_if\":\"params.stage == 'live'\"}," ++
                "{\"name\":\"deploy\",\"cmd\":\"echo deploy {{stage}}\"," ++
                "\"deps\":[\"build\"],\"confirm\":\"Really?\"}],\"total\":3}\n",
        },
        .{ .args = &.{ "run", "build" }, .input = "y\n", .stdout =
        \\Run task 'build'? [y/N]: 
        \\build
        \\✓ build (Nms)
        \\
        },
        .{ .args = &.{ "run", "build" }, .input = "YES\n", .stdout =
        \\Run task 'build'? [y/N]: 
        \\build
        \\✓ build (Nms)
        \\
        },
        .{ .args = &.{ "run", "build" }, .input = "n\n", .stdout =
        \\Run task 'build'? [y/N]: 
        \\- build (left out)
        \\
        },
        .{ .args = &.{ "run", "build" }, .stdout =
        \\Run task 'build'? [y/N]: 
        \\- build (left out)
        \\
        },
        .{ .args = &.{ "run", "deploy" }, .input = "y\ny\n", .stdout =
        \\Run task 'build'? [y/N]: 
        \\Really? [y/N]: 
        \\build
        \\deploy test
        \\✓ build (Nms)
        \\✓ deploy (Nms)
        \\2 tasks  v 2 passed  (Nms)
        \\
        },
        .{ .args = &.{ "run", "deploy" }, .input = "y\nn\n", .stdout =
        \\Run task 'build'? [y/N]: 
        \\Really? [y/N]: 
        \\build
        \\✓ build (Nms)
        \\- deploy (left out)
        \\2 tasks  v 1 passed  - 1 skipped  (Nms)
        \\
        },
        // It has no chance without what it needs, so it doesn't ask then.
        .{ .args = &.{ "run", "deploy" }, .input = "n\n", .stdout =
        \\Run task 'build'? [y/N]: 
        \\- build (left out)
        \\- deploy (left out)
        \\2 tasks  - 2 skipped  (Nms)
        \\
        },
        .{ .args = &.{ "run", "deploy", "--yes" }, .stdout =
        \\build
        \\deploy test
        \\✓ build (Nms)
        \\✓ deploy (Nms)
        \\2 tasks  v 2 passed  (Nms)
        \\
        },
        .{ .args = &.{ "run", "deploy", "--no-confirm" }, .stdout =
        \\build
        \\deploy test
        \\✓ build (Nms)
        \\✓ deploy (Nms)
        \\2 tasks  v 2 passed  (Nms)
        \\
        },
        .{
            .args = &.{ "run", "deploy", "--non-interactive" },
            .stdout =
            \\- build (left out)
            \\- deploy (left out)
            \\2 tasks  - 2 skipped  (Nms)
            \\
            ,
            .stderr =
            \\⚠ run: 'build' is left out, because it needs a yes
            \\
            \\  Hint: --yes
            \\
            ,
        },
        .{ .args = &.{ "run", "deploy", "--non-interactive", "--yes" }, .stdout =
        \\build
        \\deploy test
        \\✓ build (Nms)
        \\✓ deploy (Nms)
        \\2 tasks  v 2 passed  (Nms)
        \\
        },
        .{ .args = &.{ "run", "deploy", "--only" }, .input = "y\n", .stdout =
        \\Really? [y/N]: 
        \\deploy test
        \\✓ deploy (Nms)
        \\
        },
        .{ .args = &.{ "run", "deploy", "--skip", "deploy" }, .input = "y\n", .stdout =
        \\Run task 'build'? [y/N]: 
        \\build
        \\✓ build (Nms)
        \\- deploy (left out)
        \\2 tasks  v 1 passed  - 1 skipped  (Nms)
        \\
        },
        .{ .args = &.{ "run", "deploy", "--skip", "build" }, .input = "y\n", .stdout =
        \\Really? [y/N]: 
        \\deploy test
        \\- build (left out)
        \\✓ deploy (Nms)
        \\2 tasks  v 1 passed  - 1 skipped  (Nms)
        \\
        },
        .{ .args = &.{ "run", "sometimes" }, .stdout =
        \\sometimes test
        \\✓ sometimes (Nms)
        \\
        },
        .{ .args = &.{ "run", "sometimes", "stage=live" }, .input = "\n", .stdout =
        \\Run task 'sometimes'? [y/N]: 
        \\- sometimes (left out)
        \\
        },
        .{ .args = &.{ "run", "never" }, .stdout =
        \\never
        \\✓ never (Nms)
        \\
        },
        .{
            .args = &.{ "run", "sometimes,never,build", "--param", "stage=live" },
            .input = "y\nn\n",
            .stdout =
            \\Running 3 task(s):
            \\  - sometimes
            \\  - never
            \\  - build
            \\
            \\Run task 'sometimes'? [y/N]: 
            \\Run task 'build'? [y/N]: 
            \\sometimes live
            \\never
            \\✓ sometimes (Nms)
            \\✓ never (Nms)
            \\- build (left out)
            \\3 tasks  v 2 passed  - 1 skipped  (Nms)
            \\
            ,
        },
    });
}
