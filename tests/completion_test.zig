//! What the shells offer after `zr` when the user presses the tab key.

const std = @import("std");
const io = std.testing.io;
const gpa = std.testing.allocator;
const helpers = @import("helpers.zig");

const Args = []const []const u8;

const SETTINGS =
    \\[tasks.build]
    \\cmd = "make"
    \\description = "Builds it"
    \\tags = ["ci"]
    \\
    \\[tasks."build:docs"]
    \\cmd = "make docs"
    \\tags = ["docs"]
    \\
    \\[tasks.test]
    \\cmd = "make test"
    \\
    \\[tasks.secret]
    \\cmd = "true"
    \\internal = true
    \\
    \\[workflows.release]
    \\stages = [{ name = "all", tasks = ["build"] }]
    \\
    \\[profiles.fast]
    \\env = { FAST = "1" }
    \\
    \\[workspace]
    \\members = ["packages/*"]
    \\
;

const Project = struct {
    tmp: std.testing.TmpDir,
    path: [:0]u8,
    env: std.process.Environ.Map,

    fn init() !Project {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(io, "packages/web");
        try tmp.dir.createDirPath(io, ".zr");
        const files = [_][2][]const u8{
            .{ "zr.toml", SETTINGS },
            .{ "packages/web/zr.toml", "[tasks.build]\ncmd = \"true\"\n" },
            .{ "other.toml", "[tasks.elsewhere]\ncmd = \"true\"\n" },
            .{ ".zr/aliases.toml", "prod = \"run build\"\n" },
        };
        for (files) |file| try tmp.dir.writeFile(io, .{ .sub_path = file[0], .data = file[1] });
        const path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        errdefer gpa.free(path);
        var env: std.process.Environ.Map = .init(gpa);
        errdefer env.deinit();
        try env.put("HOME", path);
        const bin = try std.Io.Dir.cwd().realPathFileAlloc(io, helpers.ZR_BIN, gpa);
        defer gpa.free(bin);
        const folders = try std.fmt.allocPrint(gpa, "{s}:/usr/local/bin:/usr/bin:/bin", .{
            std.fs.path.dirname(bin).?,
        });
        defer gpa.free(folders);
        try env.put("PATH", folders);
        return .{ .tmp = tmp, .path = path, .env = env };
    }

    fn deinit(project: *Project) void {
        project.env.deinit();
        gpa.free(project.path);
        project.tmp.cleanup();
    }

    /// The names that zr offers for `typed` after the words `before`, with a space between them.
    fn offer(project: *Project, before: Args, typed: []const u8) ![]u8 {
        const word = try std.fmt.allocPrint(gpa, "--word={s}", .{typed});
        defer gpa.free(word);
        const parts = [_]Args{ &.{ "completion", word, "--" }, before };
        const args = try std.mem.concat(gpa, []const u8, &parts);
        defer gpa.free(args);
        var result = try helpers.runZrEnv(gpa, args, project.path, &project.env);
        defer result.deinit();
        errdefer std.debug.print("{s}|{s}\n", .{ result.stdout, result.stderr });
        try std.testing.expectEqual(0, result.exit_code);
        var names: std.ArrayList(u8) = .empty;
        errdefer names.deinit(gpa);
        var lines = std.mem.tokenizeScalar(u8, result.stdout, '\n');
        while (lines.next()) |line| {
            if (names.items.len > 0) try names.append(gpa, ' ');
            const end = std.mem.findScalar(u8, line, '\t') orelse line.len;
            try names.appendSlice(gpa, line[0..end]);
        }
        return names.toOwnedSlice(gpa);
    }

    /// Runs `script` in `shell`. Skips the test if there is no such shell.
    fn expectScript(
        project: *Project,
        shell: Args,
        script: []const u8,
        expected: []const u8,
    ) !void {
        const argv = try std.mem.concat(gpa, []const u8, &.{ shell, &.{script} });
        defer gpa.free(argv);
        const result = std.process.run(gpa, io, .{
            .argv = argv,
            .cwd = .{ .path = project.path },
            .environ_map = &project.env,
        }) catch |err| switch (err) {
            error.FileNotFound => return error.SkipZigTest,
            else => |e| return e,
        };
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        errdefer std.debug.print("{s}\n", .{result.stderr});
        try std.testing.expectEqualStrings(expected, result.stdout);
    }
};

test "completion: what can stand at each place" {
    var project: Project = try .init();
    defer project.deinit();
    const cases = [_]struct { Args, []const u8, []const u8 }{
        // Commands and aliases.
        .{ &.{}, "wo", "workflow workspace" },
        .{ &.{}, "pr", "prod" },
        .{ &.{ "--quiet", "--jobs", "2" }, "exp", "explain export" },
        .{ &.{}, "w/", "w/release" },
        // Words.
        .{ &.{"run"}, "", "build build:docs test" },
        .{ &.{"run"}, "b", "build build:docs" },
        .{ &.{ "run", "build" }, "", "" },
        .{ &.{ "run", "--only" }, "t", "test" },
        .{ &.{ "explain", "build" }, "t", "test" },
        .{ &.{"watch"}, "t", "test" },
        .{ &.{ "watch", "test" }, "", "" },
        .{ &.{"workflow"}, "", "release" },
        .{ &.{"cd"}, "", "web" },
        .{ &.{"tags"}, "", "ci docs" },
        .{ &.{"completion"}, "", "bash fish powershell zsh" },
        .{ &.{ "alias", "show" }, "", "prod" },
        .{ &.{"nothing"}, "", "" },
        // Subcommands.
        .{ &.{"cache"}, "", "clear status" },
        .{ &.{ "cache", "clear" }, "t", "test" },
        .{ &.{"repo"}, "s", "status sync" },
        .{ &.{ "workspace", "run" }, "t", "test" },
        // Options.
        .{ &.{"list"}, "--s", "--search --show-cache --show-env --show-outputs --silent --slow" ++
            " --sort --source --status" },
        .{ &.{ "cache", "clear" }, "--mem", "--member" },
        .{ &.{"run"}, "--retry", "--retry-failed" },
        // Values of options.
        .{ &.{ "list", "--sort" }, "", "freq name priority recent time" },
        .{ &.{"list"}, "--sort=f", "--sort=freq" },
        .{ &.{ "--profile", "fast", "run", "--skip" }, "te", "test" },
        .{ &.{"--profile"}, "", "fast" },
        .{ &.{ "graph", "--format" }, "d", "dot" },
        .{ &.{ "list", "--format" }, "", "json text" },
        .{ &.{ "run", "--tag" }, "", "ci docs" },
        .{ &.{ "run", "--junit" }, "", "" },
        // The settings of another file.
        .{ &.{ "--config", "other.toml", "run" }, "", "elsewhere" },
    };
    for (cases) |case| {
        const before, const typed, const expected = case;
        const names = try project.offer(before, typed);
        defer gpa.free(names);
        errdefer std.debug.print("after {d} words, for '{s}'\n", .{ before.len, typed });
        try std.testing.expectEqualStrings(expected, names);
    }
}

test "completion: tells what a task or a command does" {
    var project: Project = try .init();
    defer project.deinit();
    const cases = [_]struct { Args, []const u8 }{
        .{ &.{ "--word=buil", "--", "run" }, "build\tBuilds it\nbuild:docs\n" },
        .{ &.{ "--word=ta", "--" }, "tags\tLists all tags, or the tasks with one tag.\n" },
        .{ &.{ "--word=--tr", "--", "list" }, "--tree\tThe dependencies as a tree\n" },
    };
    for (cases) |case| {
        const args = try std.mem.concat(gpa, []const u8, &.{ &.{"completion"}, case[0] });
        defer gpa.free(args);
        var result = try helpers.runZrEnv(gpa, args, project.path, &project.env);
        defer result.deinit();
        try std.testing.expectEqualStrings(case[1], result.stdout);
    }
}

test "completion: bash" {
    var project: Project = try .init();
    defer project.deinit();
    const script =
        \\eval "$(zr completion bash)"
        \\for line in "zr run t" "zr run " "zr list --sort=f" "zr run build:" "zr --config o"; do
        \\  COMP_LINE="$line"; COMP_POINT=${#line}; COMPREPLY=()
        \\  _zr_completion
        \\  echo "${COMPREPLY[*]}"
        \\done
    ;
    const expected = "test\nbuild build:docs test\nfreq\ndocs\n\n";
    try project.expectScript(&.{ "bash", "-c" }, script, expected);
}

test "completion: zsh" {
    var project: Project = try .init();
    defer project.deinit();
    // The real compadd works only while the user types.
    const script =
        \\compdef() { print "$1 completes $2" }
        \\eval "$(zr completion zsh)"
        \\compadd() { while [[ $1 != -a ]]; do shift; done; print -r -- ${(P)2} }
        \\_files() { print files }
        \\words=(zr run t) CURRENT=3 PREFIX=t; _zr
        \\words=(zr l) CURRENT=2 PREFIX=l; _zr
        \\words=(zr run --junit '') CURRENT=4 PREFIX=''; _zr
    ;
    const expected = "_zr completes zr\ntest\nlist\nfiles\n";
    try project.expectScript(&.{ "zsh", "-f", "-c" }, script, expected);
}

test "completion: fish" {
    var project: Project = try .init();
    defer project.deinit();
    const script =
        \\zr completion fish | source
        \\complete -C 'zr run t'; complete -C 'zr l'; complete -C 'zr --config ot'
    ;
    const expected = "test\nlist\tLists the tasks and workflows of the project.\nother.toml\n";
    try project.expectScript(&.{ "fish", "--no-config", "-c" }, script, expected);
}

test "completion: PowerShell, and a shell that zr does not know" {
    var result = try helpers.runZr(gpa, &.{ "completion", "powershell" }, null);
    defer result.deinit();
    try std.testing.expectEqual(0, result.exit_code);
    const start = "Register-ArgumentCompleter -Native -CommandName zr";
    try std.testing.expect(std.mem.find(u8, result.stdout, start) != null);

    var wrong = try helpers.runZr(gpa, &.{ "completion", "tcsh" }, null);
    defer wrong.deinit();
    try std.testing.expectEqual(1, wrong.exit_code);
    const text = "completion: unknown shell 'tcsh'\n";
    try std.testing.expect(std.mem.find(u8, wrong.stderr, text) != null);
}
