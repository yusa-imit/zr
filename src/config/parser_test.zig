//! What the reader of zr.toml makes of a file.

const std = @import("std");
const parser = @import("parser.zig");
const types = @import("types.zig");
const parseToml = parser.parseToml;

test "retry: of the task, its mixins and its template" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const config = try parseToml(std.testing.io, arena.allocator(),
        \\[tasks.inline]
        \\cmd = "x"
        \\retry = { max = 3, delay = "5s", backoff = "exponential" }
        \\
        \\[tasks.old]
        \\cmd = "x"
        \\retry_max = 1
        \\retry_backoff = false
        \\retry = { max = 3, delay_ms = 7, backoff = true }
        \\
        \\[templates.t]
        \\cmd = "x"
        \\[templates.t.retry]
        \\max = 3
        \\delay = "2s"
        \\backoff_multiplier = 2.5
        \\jitter = true
        \\max_backoff = "30s"
        \\on_codes = [1, 2]
        \\on_patterns = ["timeout", "connection refused"]
        \\
        \\[tasks.of-template]
        \\template = "t"
        \\
        \\[mixins.m]
        \\retry = { max = 9, delay = "1s", backoff = "linear", on_codes = [7], on_patterns = [] }
        \\
        \\[tasks.of-all]
        \\template = "t"
        \\mixins = ["m"]
        \\retry = { max = 0, jitter = false }
    );
    const Case = struct { []const u8, types.Retry };
    const patterns = [_][]const u8{ "timeout", "connection refused" };
    for ([_]Case{
        .{ "inline", .{ .max = 3, .delay_ms = 5_000, .backoff_multiplier = 2 } },
        .{ "old", .{ .max = 1, .delay_ms = 7, .backoff_multiplier = 1 } },
        .{ "of-template", .{
            .max = 3,
            .delay_ms = 2_000,
            .backoff_multiplier = 2.5,
            .jitter = true,
            .max_backoff_ms = 30_000,
            .on_codes = &.{ 1, 2 },
            .on_patterns = &patterns,
        } },
        .{ "of-all", .{
            .max = 0,
            .delay_ms = 1_000,
            .backoff_multiplier = 1,
            .jitter = false,
            .max_backoff_ms = 30_000,
            .on_codes = &.{7},
            .on_patterns = &.{},
        } },
    }) |case| {
        const found: Case = .{ case[0], config.tasks.get(case[0]).?.retry };
        try std.testing.expectEqualDeep(case, found);
    }
}

test "a comment after a value is not part of it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const config = try parseToml(std.testing.io, arena.allocator(),
        \\[tasks.a] # the first
        \\cmd = "echo '#1'" # says so
        \\deps = ["b"] # needs b
        \\
        \\[tasks.b]
        \\cmd = "true"
    );
    const task = config.tasks.get("a").?;
    try std.testing.expectEqualStrings("echo '#1'", task.cmd);
    try std.testing.expectEqual(1, task.deps.len);
}

test "the lines of a command stay lines" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const config = try parseToml(std.testing.io, arena.allocator(),
        \\[tasks.a]
        \\cmd = """
        \\cd web
        \\npm test"""
        \\[tasks.b]
        \\cmd = '''
        \\echo "a\b" \
        \\  c'''
    );
    try std.testing.expectEqualStrings("cd web\nnpm test", config.tasks.get("a").?.cmd);
    try std.testing.expectEqualStrings("echo \"a\\b\" \\\n  c", config.tasks.get("b").?.cmd);
}

test "a template may stand after the task that uses it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const config = try parseToml(std.testing.io, arena.allocator(),
        \\[tasks.greet]
        \\template = "say"
        \\params = { word = "hi" }
        \\
        \\[templates.say]
        \\cmd = "echo {{word}}"
        \\params = ["word"]
    );
    try std.testing.expectEqualStrings("echo hi", config.tasks.get("greet").?.cmd);
}

test "a task that has its command from a template may set its own env" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const config = try parseToml(std.testing.io, arena.allocator(),
        \\[templates.say]
        \\cmd = "echo $WORD"
        \\
        \\[tasks.greet]
        \\template = "say"
        \\env = { WORD = "hi" }
        \\timeout = "5s"
    );
    const task = config.tasks.get("greet").?;
    try std.testing.expectEqualStrings("echo $WORD", task.cmd);
    try std.testing.expectEqualStrings("hi", task.env[0][1]);
    try std.testing.expectEqual(5_000, task.timeout_ms.?);
    try std.testing.expectEqual(0, config.group_configs.count());
}

test "the tables of a task may stand before and after it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const config = try parseToml(std.testing.io, arena.allocator(),
        \\[tasks.a.env]
        \\WHERE = "before"
        \\
        \\[tasks.a]
        \\cmd = "echo $WHERE"
        \\
        \\[tasks.b]
        \\cmd = "echo $WHERE"
        \\
        \\[tasks.b.env]
        \\WHERE = "after"
    );
    try std.testing.expectEqualStrings("before", config.tasks.get("a").?.env[0][1]);
    try std.testing.expectEqualStrings("after", config.tasks.get("b").?.env[0][1]);
}

test "a dot in the name of a task" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const config = try parseToml(std.testing.io, arena.allocator(),
        \\[tasks.build]
        \\cwd = "src"
        \\env = { MODE = "all" }
        \\
        \\[tasks.build.linux]
        \\cmd = "make linux"
        \\
        \\[tasks."build.mac"]
        \\cmd = "make mac"
        \\env = { MODE = "own" }
    );
    // `[tasks.build]` does nothing by itself, so it is what the tasks below it start from.
    try std.testing.expectEqual(2, config.tasks.count());
    const linux = config.tasks.get("build.linux").?;
    try std.testing.expectEqualStrings("make linux", linux.cmd);
    try std.testing.expectEqualStrings("src", linux.cwd.?);
    try std.testing.expectEqualStrings("all", linux.env[0][1]);
    try std.testing.expectEqualStrings("own", config.tasks.get("build.mac").?.env[1][1]);
}

test "a matrix task keeps its other settings" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const config = try parseToml(std.testing.io, arena.allocator(),
        \\[tasks.test]
        \\cmd = "make test-${matrix.os}"
        \\skip_if = "env.CI == 'true'"
        \\secrets = ["TOKEN"]
        \\matrix = { os = ["linux", "mac"] }
    );
    const task = config.tasks.get("test:os=mac").?;
    try std.testing.expectEqualStrings("make test-mac", task.cmd);
    try std.testing.expectEqualStrings("env.CI == 'true'", task.skip_if.?);
    try std.testing.expectEqualStrings("TOKEN", task.secrets.?[0]);
}

/// Expects that `text` is refused, with `words` about the place `line`:`col`. 0 stands for none.
fn expectProblem(text: []const u8, line: u32, col: u32, words: []const u8) !void {
    var problem: parser.Diagnostics = undefined;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    if (parser.parse(std.testing.io, arena.allocator(), text, &problem)) |_| {
        return error.TestExpectedError;
    } else |_| {}
    try std.testing.expectEqualStrings(words, problem.message());
    try std.testing.expectEqual(.{ line, col }, .{ problem.line, problem.col });
}

test "a key that zr does not know is an error with its place" {
    try expectProblem("[tasks.a]\ncmd = \"true\"\ntimeuot = \"5s\"\n", 3, 1,
        \\tasks.a: unknown field "timeuot"
    );
    // The keys of such a section were once taken for the task before it.
    try expectProblem("[tasks.a]\ncmd = \"echo a\"\n[profile.fast]\ncmd = \"echo b\"\n", 3, 2,
        \\unknown field "profile"
    );
    try expectProblem("[global]\nshell = \"bash\"\n", 1, 2,
        \\"global" never had an effect. Take it out
    );
}

test "a value of the wrong kind is an error with its place" {
    try expectProblem("[tasks.a]\ncmd = \"true\"\nallow_failure = \"yes\"\n", 3, 1,
        \\tasks.a.allow_failure: expected bool, found string
    );
    try expectProblem("[tasks.a]\ncmd = \"true\"\ntimeout = \"5 minutes\"\n", 3, 1,
        \\tasks.a.timeout: expected a time such as "500ms", "30s", "5m" or "2h"
    );
    try expectProblem("[tasks.a]\ncmd = \"true\"\ndeps = [\"b\", 3]\n", 3, 14,
        \\tasks.a.deps[1]: expected string, found int
    );
    try expectProblem("[tasks.a\ncmd = \"true\"\n", 1, 9, "unexpected token");
}

test "what a task wants and the file does not have is an error that names both" {
    try expectProblem("[tasks.a]\ntemplate = \"none\"\n", 0, 0,
        \\tasks.a: there is no template "none"
    );
    try expectProblem(
        \\[templates.say]
        \\cmd = "echo {{word}}"
        \\params = ["word"]
        \\[tasks.a]
        \\template = "say"
    , 0, 0,
        \\tasks.a: the parameter "word" of the template "say" has no value
    );
    try expectProblem(
        \\[tasks]
        \\"a.b" = { cmd = "true" }
        \\a = { b = { cmd = "false" } }
    , 0, 0,
        \\tasks: two are called "a.b"
    );
    try expectProblem("[vars]\nA = { cmd = \"exit 3\", on_error = \"fail\" }\n", 0, 0,
        \\vars.A: the command failed (CommandFailed): exit 3
    );
}

test "a setting with a few words to choose from takes no other" {
    try expectProblem("[tasks.a]\noutput_mode = \"append\"\n", 2, 1,
        \\tasks.a.output_mode: expected one of "stream", "buffer", "discard"
    );
    try expectProblem("[tasks.a]\nnotify_on = \"never\"\n", 2, 1,
        \\tasks.a.notify_on: expected one of "always", "success", "failure"
    );
    try expectProblem(
        \\[tasks.a]
        \\task_params = [{ name = "p", type = "integer" }]
    , 2, 30,
        \\tasks.a.task_params[0].type: expected one of "string", "number", "bool"
    );
    try expectProblem(
        \\[tasks.a]
        \\input_prompt = [{ name = "p", type = "boolean" }]
    , 2, 31,
        \\tasks.a.input_prompt[0].type: expected one of "string", "number", "bool", "secret"
    );
}

test "output_mode and output_file have to fit" {
    try expectProblem("[tasks.a]\noutput_mode = \"stream\"\n", 0, 0,
        \\tasks.a: the output_mode "stream" needs an output_file
    );
    try expectProblem(
        \\[tasks.a]
        \\output_mode = "discard"
        \\output_file = "a.log"
    , 0, 0,
        \\tasks.a: with the output_mode "discard" nothing goes to the output_file
    );
}

/// A file with something of everything.
const everything =
    \\include = ["other.toml"]
    \\load_dotenv = false
    \\[cache]
    \\enabled = true
    \\[settings]
    \\jobs = 3
    \\[vars]
    \\name = "zr"
    \\shout = { cmd = "echo HI" }
    \\[concurrency_groups.db]
    \\max_workers = 1
    \\[templates.say]
    \\cmd = "echo {{word}}"
    \\params = ["word"]
    \\env = { A = "template" }
    \\[mixins.careful]
    \\retry = { max = 2, backoff = "exponential" }
    \\hooks = [{ cmd = "true", point = "before" }]
    \\[profiles.ci]
    \\env = { CI = "1" }
    \\tasks.build.cmd = "make ci"
    \\[workflows.all]
    \\stages = [{ tasks = ["build", { name = "greet", params = { word = "hi" } }] }]
    \\matrix = { os = ["a", "b"], exclude = [{ os = "b" }] }
    \\[workspace]
    \\members = ["web"]
    \\shared_tasks.lint.cmd = "make lint"
    \\[tasks.build]
    \\cmd = "make"
    \\description = "builds"
    \\deps_if = [{ task = "greet", condition = "platform.is_linux" }]
    \\watch = { patterns = ["src/**"], debounce = "1s" }
    \\matrix = { os = ["linux", "mac"] }
    \\outputs = { "bin/a" = "the program" }
    \\task_params = [{ name = "level", default = 3 }]
    \\input_prompt = [{ name = "who", prompt = "Who?", choices = ["a", "b"] }]
    \\[tasks.greet]
    \\template = "say"
    \\params = { word = "hi" }
    \\mixins = ["careful"]
    \\[tasks.group]
    \\cwd = "src"
;

fn parseEverything(gpa: std.mem.Allocator) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var problem: parser.Diagnostics = .init(0, 0, "", null);
    _ = try parser.parse(std.testing.io, arena.allocator(), everything, &problem);
}

test "a file with something of everything, also when memory runs out" {
    try parseEverything(std.testing.allocator);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, parseEverything, .{});
}
