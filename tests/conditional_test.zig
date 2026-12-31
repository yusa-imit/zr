//! `condition`, `skip_if`, `output_if`, `confirm_if` and `deps_if`, with all that they can ask for.

const std = @import("std");
const helpers = @import("helpers.zig");

const gpa = std.testing.allocator;
const io = std.testing.io;

const Text = []const u8;

const Project = struct {
    tmp: std.testing.TmpDir,
    path: [:0]u8,

    /// A folder with `settings` as its zr.toml.
    fn init(settings: Text) !Project {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data = settings });
        return .{ .tmp = tmp, .path = try tmp.dir.realPathFileAlloc(io, ".", gpa) };
    }

    fn deinit(self: *Project) void {
        gpa.free(self.path);
        self.tmp.cleanup();
    }

    fn git(self: *const Project, args: []const Text) !void {
        const who = [_]Text{ "git", "-c", "user.name=T", "-c", "user.email=t@example.com" };
        const argv = try std.mem.concat(gpa, Text, &.{ &who, args });
        defer gpa.free(argv);
        var result = try helpers.runCommand(gpa, argv, self.path);
        defer result.deinit();
        try std.testing.expectEqual(0, result.exit_code);
    }

    /// The tasks that `zr run` runs, and those of the plan, both in alphabetical order.
    fn expectTasks(self: *const Project, args: []const Text, expected: Text) !void {
        for ([_]Text{ "run", "--dry-run" }) |mode| {
            const all = try std.mem.concat(gpa, Text, &.{ &.{ "run", mode }, args });
            defer gpa.free(all);
            const is_dry = all[1][0] == '-';
            var result = try helpers.runZr(gpa, if (is_dry) all else all[1..], self.path);
            defer result.deinit();
            errdefer std.debug.print("{s}\n{s}\n", .{ result.stdout, result.stderr });
            try std.testing.expectEqual(0, result.exit_code);
            var found: std.ArrayList(u8) = .empty;
            defer found.deinit(gpa);
            var lines = std.mem.splitScalar(u8, result.stdout, '\n');
            while (lines.next()) |line| {
                const marked = std.mem.cut(u8, line, if (is_dry) "→" else ">") orelse continue;
                var words = std.mem.tokenizeAny(u8, marked[1], " [],");
                while (words.next()) |word| if (word.len == 1) try found.append(gpa, word[0]);
            }
            std.mem.sort(u8, found.items, {}, std.sort.asc(u8));
            try std.testing.expectEqualStrings(expected, found.items);
        }
    }
};

/// Runs zr with `args` in `dir`, and compares the lines that start with ">" with `expected`.
fn expectMarked(dir: std.Io.Dir, args: []const Text, stdin: Text, expected: Text) !void {
    var result = try helpers.runZrWithStdin(gpa, dir, args, stdin);
    defer result.deinit();
    errdefer std.debug.print("{s}\n{s}\n", .{ result.stdout, result.stderr });
    try std.testing.expectEqual(0, result.exit_code);
    var marked: std.ArrayList(u8) = .empty;
    defer marked.deinit(gpa);
    var lines = std.mem.splitScalar(u8, result.stdout, '\n');
    while (lines.next()) |line| {
        const start = std.mem.findScalar(u8, line, '>') orelse continue;
        try marked.print(gpa, "{s} ", .{line[start + 1 ..]});
    }
    try std.testing.expectEqualStrings(expected, std.mem.trim(u8, marked.items, " "));
}

test "what a condition sees" {
    var project: Project = try .init(
        \\[vars]
        \\place = "here"
        \\[templates.t]
        \\params = ["to"]
        \\cmd = "echo '>template {{to}}'"
        \\condition = "'{{to}}' != 'nowhere'"
        \\[tasks]
        \\t1 = { template = "t", params = { to = "a" } }
        \\t2 = { template = "t", params = { to = "nowhere" } }
        \\t3 = { cmd = "echo '>env'", env = { A = "a || b" }, condition = "env.A == 'a || b'" }
        \\t4 = { cmd = "echo '>place'", condition = "{{place}} == 'here'" }
        \\t5 = { cmd = "echo '>param'", params = [{ name = "x" }], condition = "params.x == 'y'" }
        \\t6 = { cmd = "echo '>tag'", tags = ["ci"], condition = "has_tag('ci') && !has_tag('cd')" }
        \\t7 = { cmd = "echo '>skipped'", skip_if = "env.NONE == 'a' || !(false || false)" }
        \\t8 = { cmd = "echo '>not skipped'", skip_if = "env.NONE" }
        \\t9 = { cmd = "echo '>hidden'", output_if = "params.x == 'z'" }
        \\t10 = { cmd = "echo '>shown'", output_if = "params.x == 'y'" }
        \\[tasks.m]
        \\cmd = "echo '>${matrix.os}'"
        \\condition = "'${matrix.os}' != 'bsd'"
        \\matrix = { os = ["bsd", "linux"] }
        \\[tasks.all]
        \\deps_serial = ["t1", "t2", "t3", "t4", "t5", "t6", "t7", "t8", "t9", "t10", "m"]
        \\
    );
    defer project.deinit();
    const expected = "template a env place param tag not skipped shown linux";
    try expectMarked(project.tmp.dir, &.{ "run", "all", "x=y" }, "", expected);
}

test "conditions on files and git count from the folder of the project" {
    var project: Project = try .init(
        \\[tasks]
        \\t1 = { cmd = "echo '>main'", condition = "git.branch == 'main' && git.branch != 'm'" }
        \\t2 = { cmd = "echo '>tag'", condition = "git.tag == 'v1.*' && git.tag == 'other'" }
        \\t3 = { cmd = "echo '>no tag'", condition = "git.tag == 'v2*'" }
        \\t4 = { cmd = "echo '>dirty'", condition = "git.dirty" }
        \\t5 = { cmd = "echo '>changed'", condition = "file.changed('src')" }
        \\t6 = { cmd = "echo '>not changed'", condition = "!file.changed('zr.toml')" }
        \\t7 = { cmd = "echo '>there'", condition = "file.exists('src') && shell('ls src/new')" }
        \\all = { deps_serial = ["t1", "t2", "t3", "t4", "t5", "t6", "t7"] }
        \\
    );
    defer project.deinit();
    try project.git(&.{ "init", "-q", "-b", "main" });
    try project.git(&.{ "add", "zr.toml" });
    try project.git(&.{ "commit", "-q", "-m", "one" });
    try project.git(&.{ "tag", "v1.0" });
    try project.git(&.{ "tag", "other" });
    try project.tmp.dir.createDirPath(io, "src");
    try project.tmp.dir.createDirPath(io, "elsewhere");
    try project.tmp.dir.writeFile(io, .{ .sub_path = "src/new", .data = "" });
    const expected = "main tag dirty changed not changed there";
    try expectMarked(project.tmp.dir, &.{ "run", "all" }, "", expected);

    // From another folder, too.
    var elsewhere = try project.tmp.dir.openDir(io, "elsewhere", .{});
    defer elsewhere.close(io);
    const config = try std.fs.path.join(gpa, &.{ project.path, "zr.toml" });
    defer gpa.free(config);
    try expectMarked(elsewhere, &.{ "--config", config, "run", "all" }, "", expected);
}

test "deps_if sees the parameters of the run" {
    var project: Project = try .init(
        \\[vars]
        \\place = "here"
        \\[tasks.a]
        \\cmd = "echo '>a'"
        \\params = [{ name = "mode", default = "slow" }, { name = "is_full", default = "false" }]
        \\tags = ["ci"]
        \\env = { A = "1" }
        \\deps_if = [
        \\  { task = "b", condition = "params.mode == 'fast' || params.is_full" },
        \\  { task = "c", condition = "has_tag('ci') && env.A == '1' && {{place}} == 'here'" },
        \\  { task = "d", condition = "!has_tag('ci') || env.A != '1' || env.NONE" },
        \\]
        \\[tasks.b]
        \\cmd = "echo '>b'"
        \\params = [{ name = "mode", default = "fast" }, { name = "size" }]
        \\deps_if = [{ task = "e", condition = "params.mode == 'fast'" }]
        \\[tasks.c]
        \\cmd = "echo '>c'"
        \\[tasks.d]
        \\cmd = "echo '>d'"
        \\[tasks.e]
        \\cmd = "echo '>e'"
        \\
    );
    defer project.deinit();
    try project.expectTasks(&.{"a"}, "ac");
    try project.expectTasks(&.{ "a", "size=1" }, "ac");
    try project.expectTasks(&.{ "a", "mode=fast", "size=1" }, "abce");
    // `b` has the value of `a`, and not its own default.
    try project.expectTasks(&.{ "a", "is_full=true", "size=1" }, "abc");
    try project.expectTasks(&.{ "b", "size=1" }, "be");
    try project.expectTasks(&.{ "a,b", "size=1" }, "abce");
}

test "an answer can bring in another task with a question" {
    var project: Project = try .init(
        \\[tasks.a]
        \\cmd = "echo '>a {{to}}'"
        \\input_prompt = [{ name = "to", prompt = "Where to" }]
        \\deps_if = [{ task = "b", condition = "{{to}} == 'prod'" }]
        \\[tasks.b]
        \\cmd = "echo '>b {{why}}'"
        \\input_prompt = [{ name = "why", prompt = "Why" }]
        \\confirm = "Sure?"
        \\confirm_if = "{{why}} != 'fun' && '{{to}}' == prod"
        \\
    );
    defer project.deinit();
    try expectMarked(project.tmp.dir, &.{ "run", "a" }, "test\n", "a test");
    try expectMarked(project.tmp.dir, &.{ "run", "a" }, "prod\nfun\n", "b fun a prod");
    try expectMarked(project.tmp.dir, &.{ "run", "a" }, "prod\nwork\ny\n", "b work a prod");
    try expectMarked(project.tmp.dir, &.{ "run", "a" }, "prod\nwork\nn\n", "a prod");
}

test "a wrong condition is refused before anything runs" {
    const places = [_][2]Text{
        .{ "[tasks.a]\ncmd = 'echo a'\ncondition = \"", "tasks.a.condition" },
        .{ "[tasks.a]\ncmd = 'echo a'\nskip_if = \"", "tasks.a.skip_if" },
        .{ "[tasks.a]\ncmd = 'echo a'\noutput_if = \"", "tasks.a.output_if" },
        .{ "[tasks.a]\ncmd = 'echo a'\nconfirm_if = \"", "tasks.a.confirm_if" },
        .{
            "[tasks.a]\ntemplate = 't'\n[templates.t]\ncmd = 'b'\ncondition = \"",
            "tasks.a.condition",
        },
        .{
            "[tasks.a]\ndeps_if = [{ task = 'a', condition = \"platfrom == 'a'\" }]\n#",
            "tasks.a.deps_if for \"a\"",
        },
        .{
            "[tasks.a]\n[[workflows.w.stages]]\nname = 's'\ntasks = ['a']\ncondition = \"",
            "workflows.w, stage s: condition",
        },
    };
    for (places) |place| {
        const settings = try std.mem.concat(gpa, u8, &.{ place[0], "platfrom == 'a'\"\n" });
        defer gpa.free(settings);
        var project: Project = try .init(settings);
        defer project.deinit();
        for ([_]Text{ "run a", "validate" }) |command| {
            var args: [2]Text = undefined;
            var count: usize = 0;
            var words = std.mem.splitScalar(u8, command, ' ');
            while (words.next()) |word| : (count += 1) args[count] = word;
            var result = try helpers.runZr(gpa, args[0..count], project.path);
            defer result.deinit();
            errdefer std.debug.print("{s}\n{s}\n", .{ result.stdout, result.stderr });
            try std.testing.expectEqual(1, result.exit_code);
            try std.testing.expect(std.mem.find(u8, result.stdout, "a\n") == null);
            const problem = ": there is no \"platfrom\"";
            const expected = try std.mem.concat(gpa, u8, &.{ place[1], problem });
            defer gpa.free(expected);
            try std.testing.expect(std.mem.find(u8, result.stderr, expected) != null);
        }
    }
}
