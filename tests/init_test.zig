//! `zr init`: a new zr.toml, from nothing or from the file of another tool.

const std = @import("std");
const helpers = @import("helpers.zig");

const gpa = std.testing.allocator;
const io = std.testing.io;

const Text = []const u8;
const Texts = []const Text;

/// A folder with files.
const Folder = struct {
    tmp: std.testing.TmpDir,
    path: [:0]u8,

    fn init(files: []const [2]Text) !Folder {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        for (files) |file| {
            if (std.fs.path.dirname(file[0])) |parent| try tmp.dir.createDirPath(io, parent);
            try tmp.dir.writeFile(io, .{ .sub_path = file[0], .data = file[1] });
        }
        return .{ .tmp = tmp, .path = try tmp.dir.realPathFileAlloc(io, ".", gpa) };
    }

    fn deinit(self: *Folder) void {
        gpa.free(self.path);
        self.tmp.cleanup();
    }

    fn expect(self: *Folder, args: Texts, code: u8, stdout: Text, stderr: Text) !void {
        var result = try helpers.runZr(gpa, args, self.path);
        defer result.deinit();
        errdefer std.debug.print("{s}\n{s}\n", .{ result.stdout, result.stderr });
        try std.testing.expectEqualStrings(stdout, result.stdout);
        try std.testing.expectEqualStrings(stderr, result.stderr);
        try std.testing.expectEqual(code, result.exit_code);
    }

    /// Runs `args` and compares what the tasks print.
    fn expectOutput(self: *Folder, args: Texts, output: Text) !void {
        var result = try helpers.runZr(gpa, args, self.path);
        defer result.deinit();
        errdefer std.debug.print("{s}\n{s}\n", .{ result.stdout, result.stderr });
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(gpa);
        var lines = std.mem.splitScalar(u8, result.stdout, '\n');
        while (lines.next()) |line| {
            const is_own = line.len == 0 or std.mem.startsWith(u8, line, "✓") or
                std.mem.find(u8, line, " passed  (") != null;
            if (!is_own) try text.print(gpa, "{s}\n", .{line});
        }
        try std.testing.expectEqualStrings(output, text.items);
        try std.testing.expectEqual(0, result.exit_code);
    }

    fn expectFile(self: *Folder, name: Text, content: Text) !void {
        const found = try self.tmp.dir.readFileAlloc(io, name, gpa, .limited(1 << 20));
        defer gpa.free(found);
        try std.testing.expectEqualStrings(content, found);
    }

    fn expectNoFile(self: *Folder, name: Text) !void {
        try std.testing.expectError(error.FileNotFound, self.tmp.dir.access(io, name, .{}));
    }
};

test "a new file" {
    var folder: Folder = try .init(&.{});
    defer folder.deinit();
    try folder.expect(&.{"init"}, 0,
        \\✓ Made zr.toml with an example.
        \\  zr list         what is in it
        \\  zr run hello    the first task
        \\
    , "");
    try folder.expectOutput(&.{ "run", "hello" }, "Hello from zr!\n");
    try folder.expect(&.{"validate"}, 0, "✓ Configuration valid: 4 tasks\n", "");
    try folder.expect(&.{"init"}, 1, "",
        \\✗ init: zr.toml is there already
        \\
        \\  Hint: change it, or delete it first
        \\
    );
}

test "a file with another name, in another folder" {
    var folder: Folder = try .init(&.{.{ "sub/Makefile", "all:\n\t@echo from sub\n" }});
    defer folder.deinit();
    try folder.expect(&.{ "--config", "sub/my.toml", "init", "--from-make" }, 0,
        \\✓ Made sub/my.toml with 1 task from Makefile.
        \\
    , "");
    try folder.expectOutput(&.{ "--config", "sub/my.toml", "run", "all" }, "from sub\n");
    try folder.expectNoFile("zr.toml");
    try folder.expect(&.{ "--config", "gone/my.toml", "init" }, 1, "",
        \\✗ init: gone/my.toml: FileNotFound
        \\
    );
}

test "files that zr cannot use" {
    const cases = [_]struct { []const [2]Text, Texts, Text }{
        .{ &.{}, &.{"--from-make"}, "there is no Makefile in this folder" },
        .{ &.{}, &.{"--from-just"}, "there is no justfile in this folder" },
        .{ &.{}, &.{"--from-task"}, "there is no Taskfile.yml in this folder" },
        .{ &.{}, &.{"--from-npm"}, "there is no package.json in this folder" },
        .{ &.{.{ "package.json", "{" }}, &.{"--from-npm"}, "package.json is no JSON with scripts" },
        .{ &.{.{ "package.json", "{" }}, &.{"--detect"}, "package.json is no JSON with scripts" },
        .{ &.{.{ "pyproject.toml", "[" }}, &.{"--detect"}, "pyproject.toml is no TOML" },
        .{
            &.{.{ "Taskfile.yml", "tasks:\n  a: &x b\n" }},
            &.{"--from-task"},
            "Taskfile.yml:2: zr can't read this line",
        },
        .{ &.{}, &.{ "--from-just", "--from-make" }, "only one of the options can count" },
    };
    for (cases) |case| {
        var folder: Folder = try .init(case[0]);
        defer folder.deinit();
        const args = try std.mem.concat(gpa, Text, &.{ &.{"init"}, case[1] });
        defer gpa.free(args);
        const message = try std.fmt.allocPrint(gpa, "✗ init: {s}\n", .{case[2]});
        defer gpa.free(message);
        try folder.expect(args, 1, "", message);
        try folder.expectNoFile("zr.toml");
    }
}

test "from make" {
    const makefile =
        \\CFLAGS := -O2
        \\OUT = out/$(MODE)
        \\MODE ?= debug
        \\.PHONY: all test clean lint
        \\
        \\all: out/app test ## Everything
        \\
        \\out/app: main.txt
        \\> @mkdir -p $(@D)
        \\> cat $< > $@
        \\
        \\test: all_files
        \\> @echo "test $(CFLAGS) $(OUT)"
        \\> @cd / && true
        \\> @pwd | sed 's|.*/||'
        \\
        \\all_files:
        \\> -@false
        \\
        \\lint:
        \\> @echo $(words a b c)
        \\
        \\%.o: %.c
        \\> $(CC) -c $<
        \\
    ;
    const with_tabs = try std.mem.replaceOwned(u8, gpa, makefile, "\n> ", "\n\t");
    defer gpa.free(with_tabs);
    var folder: Folder = try .init(&.{ .{ "p/Makefile", with_tabs }, .{ "p/main.txt", "hi\n" } });
    defer folder.deinit();
    const args = [_]Text{ "--config", "p/zr.toml" };
    try folder.expect(&(args ++ .{ "init", "--from-make" }), 0,
        \\✓ Made p/zr.toml with 5 tasks from Makefile.
        \\
        \\These call make, because zr can't do them itself:
        \\  lint    It uses $(words …).
        \\
        \\Not taken over:
        \\  the rule "%.o: %.c", which stands for many files
        \\
    , "");
    try folder.expect(&(args ++ .{"validate"}), 0, "✓ Configuration valid: 5 tasks\n", "");
    try folder.expectOutput(&(args ++ .{ "run", "all" }), "test -O2 out/debug\np\n");
    try folder.expectFile("p/out/app", "hi\n");
    try folder.expectOutput(&(args ++ .{ "run", "lint" }), "3\n");
}

test "from just" {
    var folder: Folder = try .init(&.{.{
        "justfile",
        \\name := "zr"
        \\
        \\# Says hello
        \\hello who=name: _before
        \\    @echo "hello {{who}}"
        \\
        \\_before:
        \\    @echo before
        \\
        \\up:
        \\    @echo {{uppercase(name)}}
        \\
    }});
    defer folder.deinit();
    try folder.expect(&.{ "init", "--from-just" }, 0,
        \\✓ Made zr.toml with 3 tasks from justfile.
        \\
        \\These call just, because zr can't do them itself:
        \\  up    It uses {{uppercase(name)}}.
        \\
    , "");
    try folder.expectOutput(&.{ "run", "hello" }, "before\nhello zr\n");
    try folder.expectOutput(&.{ "run", "hello", "who=you" }, "before\nhello you\n");
}

test "from Task" {
    var folder: Folder = try .init(&.{
        .{
            "Taskfile.yml",
            \\version: '3'
            \\vars:
            \\  WHO: world
            \\  COUNT: { sh: echo 3 }
            \\tasks:
            \\  build:
            \\    deps: [prepare]
            \\    dir: sub
            \\    env: { LEVEL: 'l{{.COUNT}}' }
            \\    cmds:
            \\      - cat file
            \\      - 'echo "{{.WHO}} $LEVEL {{.TAG | default "none"}} {{.CLI_ARGS}}"'
            \\  prepare: echo {{.TASK}}
            \\  check: { cmds: [exit 0], status: ['true'] }
            \\
        },
        .{ "sub/file", "in sub\n" },
    });
    defer folder.deinit();
    try folder.expect(&.{ "init", "--from-task" }, 0,
        \\✓ Made zr.toml with 3 tasks from Taskfile.yml.
        \\
        \\These call task, because zr can't do them itself:
        \\  check    It has `status`.
        \\
    , "");
    try folder.expectOutput(&.{ "run", "build" }, "prepare\nin sub\nworld l3 none \n");
    const args = [_]Text{ "run", "build", "TAG=v1", "--", "-x" };
    try folder.expectOutput(&args, "prepare\nin sub\nworld l3 v1 -x\n");
}

test "from npm" {
    var folder: Folder = try .init(&.{.{
        "package.json",
        \\{ "scripts": {
        \\  "prebuild": "echo before",
        \\  "build": "npm run compile && echo build",
        \\  "postbuild": "echo after",
        \\  "compile": "echo compile",
        \\  "tool": "own-tool"
        \\} }
    }});
    defer folder.deinit();
    try folder.expect(&.{ "init", "--from-npm" }, 0,
        \\✓ Made zr.toml with 4 tasks from package.json.
        \\
    , "");
    try folder.expectOutput(&.{ "run", "build" }, "before\ncompile\nbuild\nafter\n");

    try folder.tmp.dir.createDirPath(io, "node_modules/.bin");
    const tool = try folder.tmp.dir.createFile(io, "node_modules/.bin/own-tool", .{
        .permissions = .executable_file,
    });
    try tool.writeStreamingAll(io, "#!/bin/sh\necho own tool\n");
    tool.close(io);
    try folder.expectOutput(&.{ "run", "tool" }, "own tool\n");
}

test "--dry-run prints the file and makes none" {
    var folder: Folder = try .init(&.{.{ "justfile", "a:\n    echo {{b()}}\n" }});
    defer folder.deinit();
    const content =
        \\# Made from justfile by `zr init`
        \\# Docs: https://github.com/yusa-imit/zr
        \\
        \\# It uses {{b()}}.
        \\[tasks.a]
        \\cmd = "just a"
        \\
        \\
    ;
    const notes =
        \\1 task from justfile.
        \\
        \\These call just, because zr can't do them itself:
        \\  a    It uses {{b()}}.
        \\
    ;
    try folder.expect(&.{ "init", "--from-just", "--dry-run" }, 0, content, notes);
    try folder.expectNoFile("zr.toml");
    try folder.expect(&.{ "init", "--from-just" }, 0, "✓ Made zr.toml with " ++ notes, "");
    try folder.expectFile("zr.toml", content);
    // It is in the way of a new one, but not of a look.
    try folder.expect(&.{ "init", "--from-just", "--dry-run" }, 0, content, notes);
}

test "--detect" {
    const cases = [_]struct { []const [2]Text, Text, Text }{
        .{ &.{}, "with an example, because zr knows nothing in this folder.\n" ++
            "  zr list         what is in it\n  zr run hello    the first task\n", "hello" },
        .{
            &.{.{ "package.json", "{ \"scripts\": { \"one\": \"echo 1\" } }" }},
            "for node.\n",
            "one",
        },
        .{
            &.{ .{ "Cargo.toml", "" }, .{ "go.mod", "module x\n" } },
            "for go and rust.\n",
            "test",
        },
    };
    for (cases) |case| {
        var folder: Folder = try .init(case[0]);
        defer folder.deinit();
        const message = try std.fmt.allocPrint(gpa, "✓ Made zr.toml {s}", .{case[1]});
        defer gpa.free(message);
        try folder.expect(&.{ "init", "--detect" }, 0, message, "");
        var shown = try helpers.runZr(gpa, &.{ "show", case[2] }, folder.path);
        defer shown.deinit();
        try std.testing.expectEqual(0, shown.exit_code);
    }
}

/// The names in `toml`, each with its command.
fn commandsIn(arena: std.mem.Allocator, toml: Text) !Text {
    var text: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, toml, '\n');
    while (lines.next()) |line| {
        if (std.mem.cutPrefix(u8, line, "[tasks.")) |name| {
            try text.print(arena, "{s}:", .{name[0 .. name.len - 1]});
        } else if (std.mem.cutPrefix(u8, line, "cmd = \"")) |command| {
            try text.print(arena, " {s}\n", .{command[0 .. command.len - 1]});
        }
    }
    return text.items;
}

test "--detect finds the tasks that are usual in a language" {
    const scripts =
        \\{ "scripts": { "compile": "tsc", "build": "npm run compile && vite" } }
    ;
    const pyproject =
        \\[project]
        \\name = "x"
        \\[project.scripts]
        \\serve = "x.cli:main"
        \\[tool.poetry.scripts]
        \\work = { callable = "x.work:main" }
        \\
    ;
    const gradle = "build: ./gradlew build\ntest: ./gradlew test\nclean: ./gradlew clean\n" ++
        "assemble: ./gradlew assemble\ncheck: ./gradlew check\nrun: ./gradlew run\n";
    const maven = "build: mvn clean package\ntest: mvn test\nclean: mvn clean\n" ++
        "install: mvn install\nverify: mvn verify\nrun: mvn exec:java\n";
    const dotnet = "build: dotnet build\ntest: dotnet test\nrun: dotnet run\n" ++
        "clean: dotnet clean\nrestore: dotnet restore\npublish: dotnet publish -c Release\n";
    const go = "build: go build ./...\ntest: go test ./...\ntest-verbose: go test -v ./...\n" ++
        "test-coverage: go test -cover ./...\nvet: go vet ./...\nfmt: go fmt ./...\n" ++
        "mod-tidy: go mod tidy\n";
    const python = "test: python -m pytest\nlint: python -m ruff check .\n" ++
        "format: python -m black .\n";
    // The first files of a folder, then the languages, then the tasks.
    const cases = [_]struct { []const [2]Text, Text, Text }{
        .{ &.{.{ "package.json", scripts }}, "node", "compile: tsc\nbuild: vite\n" },
        .{
            &.{ .{ "package.json", scripts }, .{ "bun.lock", "" }, .{ "node_modules/a", "" } },
            "bun",
            "compile: tsc\nbuild: vite\n",
        },
        .{ &.{.{ "requirements.txt", "" }}, "python", python },
        .{
            &.{.{ "pyproject.toml", pyproject }},
            "python",
            "serve: serve\nwork: work\n" ++ python,
        },
        .{
            &.{ .{ "pyproject.toml", pyproject }, .{ "uv.lock", "" } },
            "python",
            "serve: uv run serve\nwork: uv run work\ntest: uv run python -m pytest\n" ++
                "lint: uv run python -m ruff check .\nformat: uv run python -m black .\n",
        },
        .{ &.{.{ "build.zig", "" }}, "zig", "build: zig build\ntest: zig build test\n" },
        .{ &.{.{ "go.mod", "module x\n" }}, "go", go },
        .{
            &.{ .{ "go.mod", "module x\n" }, .{ "main.go", "package main\n" } },
            "go",
            go ++ "run: go run .\n",
        },
        .{
            &.{.{ "Cargo.toml", "" }},
            "rust",
            "build: cargo build\nbuild-release: cargo build --release\ntest: cargo test\n" ++
                "test-verbose: cargo test -- --nocapture\ncheck: cargo check\n" ++
                "clippy: cargo clippy\nfmt: cargo fmt\nfmt-check: cargo fmt --check\n" ++
                "doc: cargo doc --no-deps\nrun: cargo run\nclean: cargo clean\n",
        },
        .{ &.{.{ "deno.json", "{}" }}, "deno", "test: deno test\n" },
        .{
            &.{ .{ "deno.json", "{}" }, .{ "main.ts", "" } },
            "deno",
            "test: deno test\nrun: deno run main.ts\n",
        },
        .{ &.{.{ "pom.xml", "" }}, "java", maven },
        // The folder of a project with parts has no build.gradle.
        .{ &.{ .{ "settings.gradle.kts", "" }, .{ "gradlew", "" } }, "java", gradle },
        .{ &.{.{ "App.csproj", "" }}, "csharp", dotnet },
        .{ &.{ .{ "App.sln", "" }, .{ "App.csproj", "" } }, "csharp", dotnet },
        .{
            &.{ .{ "Gemfile", "" }, .{ "Rakefile", "" }, .{ "spec/a", "" }, .{ "bin/rails", "" } },
            "ruby",
            "install: bundle install\nupdate: bundle update\nrake: rake\ntest: rake test\n" ++
                "spec: bundle exec rspec\nserver: bundle exec rails server\n" ++
                "console: bundle exec rails console\ndb-migrate: bundle exec rails db:migrate\n",
        },
    };
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (cases) |case| {
        errdefer std.debug.print("with {s}\n", .{case[0][0][0]});
        var folder: Folder = try .init(case[0]);
        defer folder.deinit();
        var result = try helpers.runZr(gpa, &.{ "init", "--detect", "--dry-run" }, folder.path);
        defer result.deinit();
        const languages = try std.fmt.allocPrint(arena, "for {s}.\n", .{case[1]});
        try std.testing.expectEqualStrings(languages, result.stderr);
        try std.testing.expectEqualStrings(case[2], try commandsIn(arena, result.stdout));
    }
}

test "the example says what comes out" {
    const path = "examples/migration-from-make";
    var shown = try helpers.runZr(gpa, &.{ "init", "--from-make", "--dry-run" }, path);
    defer shown.deinit();
    const readme = try std.Io.Dir.cwd().readFileAlloc(io, path ++ "/README.md", gpa, .unlimited);
    defer gpa.free(readme);
    const content = std.mem.trimEnd(u8, shown.stdout, "\n");
    for ([_]Text{ content, shown.stderr }) |text| {
        errdefer std.debug.print("{s}\n", .{text});
        try std.testing.expect(std.mem.find(u8, readme, text) != null);
    }
}
