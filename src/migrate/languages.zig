//! What `zr init --detect` makes: the tasks that are usual in the languages of a folder.

const std = @import("std");
const npm = @import("npm.zig");
const sigil = @import("sigil");
const toml = @import("toml.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Text = []const u8;
const Texts = []const Text;

const file_bytes_max = 1 << 20;

const Language = struct {
    name: Text,
    /// Files, each with how much it says that a project is in this language. A `*` stands for any
    /// beginning.
    signs: []const struct { Text, u32 },
    /// The file with tasks that the project itself has.
    own: enum { none, package_json, pyproject } = .none,
    /// What comes before each command if the file is there. The first one that fits counts, and an
    /// empty name always does.
    prefixes: []const [2]Text = &.{},
    groups: []const Group = &.{},
};

/// Tasks for a folder that has one of the files, or for each if there are none.
const Group = struct {
    files: Texts = &.{},
    prefixes: []const [2]Text = &.{},
    /// Name, command and description.
    tasks: []const [3]Text,
};

const all = [_]Language{
    .{
        .name = "node",
        .signs = &.{
            .{ "package.json", 50 }, .{ "node_modules", 30 },
            .{ ".nvmrc", 10 },       .{ ".node-version", 10 },
        },
        .own = .package_json,
    },
    .{
        .name = "python",
        .signs = &.{
            .{ "requirements.txt", 40 }, .{ "setup.py", 40 }, .{ "pyproject.toml", 40 },
            .{ ".python-version", 20 },  .{ "Pipfile", 30 },  .{ "poetry.lock", 30 },
            .{ "uv.lock", 30 },
        },
        .own = .pyproject,
        .prefixes = &.{ .{ "uv.lock", "uv run " }, .{ "poetry.lock", "poetry run " } },
        .groups = &.{.{ .tasks = &.{
            .{ "test", "python -m pytest", "Run tests with pytest" },
            .{ "lint", "python -m ruff check .", "Lint code with ruff" },
            .{ "format", "python -m black .", "Format code with black" },
        } }},
    },
    .{
        .name = "zig",
        .signs = &.{ .{ "build.zig", 70 }, .{ "build.zig.zon", 30 } },
        .groups = &.{.{ .tasks = &.{
            .{ "build", "zig build", "Build the Zig project" },
            .{ "test", "zig build test", "Run Zig tests" },
        } }},
    },
    .{
        .name = "go",
        .signs = &.{ .{ "go.mod", 70 }, .{ "go.sum", 30 }, .{ ".go-version", 20 } },
        .groups = &.{
            .{ .tasks = &.{
                .{ "build", "go build ./...", "Build all Go packages" },
                .{ "test", "go test ./...", "Run all tests" },
                .{ "test-verbose", "go test -v ./...", "Run tests with verbose output" },
                .{ "test-coverage", "go test -cover ./...", "Run tests with coverage" },
                .{ "vet", "go vet ./...", "Run go vet for suspicious code" },
                .{ "fmt", "go fmt ./...", "Format all Go code" },
                .{ "mod-tidy", "go mod tidy", "Tidy go.mod dependencies" },
            } },
            .{
                .files = &.{"main.go"},
                .tasks = &.{.{ "run", "go run .", "Run main package" }},
            },
        },
    },
    .{
        .name = "rust",
        .signs = &.{ .{ "Cargo.toml", 70 }, .{ "Cargo.lock", 30 }, .{ "rust-toolchain.toml", 20 } },
        .groups = &.{.{ .tasks = &.{
            .{ "build", "cargo build", "Build the project" },
            .{ "build-release", "cargo build --release", "Build with optimizations" },
            .{ "test", "cargo test", "Run all tests" },
            .{ "test-verbose", "cargo test -- --nocapture", "Run tests with output" },
            .{ "check", "cargo check", "Check for errors without building" },
            .{ "clippy", "cargo clippy", "Run Clippy linter" },
            .{ "fmt", "cargo fmt", "Format code with rustfmt" },
            .{ "fmt-check", "cargo fmt --check", "Check formatting without changing files" },
            .{ "doc", "cargo doc --no-deps", "Build documentation" },
            .{ "run", "cargo run", "Build and run the project" },
            .{ "clean", "cargo clean", "Remove build artifacts" },
        } }},
    },
    .{
        .name = "deno",
        .signs = &.{ .{ "deno.json", 70 }, .{ "deno.jsonc", 70 }, .{ "deno.lock", 30 } },
        .groups = &.{
            .{ .tasks = &.{.{ "test", "deno test", "Run Deno tests" }} },
            .{
                .files = &.{"main.ts"},
                .tasks = &.{.{ "run", "deno run main.ts", "Run Deno project" }},
            },
        },
    },
    .{
        // More than there can be for Node, which has the same tasks
        .name = "bun",
        .signs = &.{ .{ "bun.lock", 110 }, .{ "bun.lockb", 110 }, .{ "bunfig.toml", 110 } },
        .own = .package_json,
    },
    .{
        .name = "java",
        .signs = &.{
            .{ "pom.xml", 60 },             .{ "build.gradle", 60 },
            .{ "build.gradle.kts", 60 },    .{ "settings.gradle", 60 },
            .{ "settings.gradle.kts", 60 },
        },
        .groups = &.{
            .{
                .files = &.{"pom.xml"},
                .prefixes = &.{ .{ "mvnw", "./mvnw " }, .{ "", "mvn " } },
                .tasks = &.{
                    .{ "build", "clean package", "Build project with Maven" },
                    .{ "test", "test", "Run tests with Maven" },
                    .{ "clean", "clean", "Clean build artifacts" },
                    .{ "install", "install", "Install to local Maven repository" },
                    .{ "verify", "verify", "Run integration tests and verification" },
                    .{ "run", "exec:java", "Execute main class" },
                },
            },
            .{
                .files = &.{
                    "build.gradle", "build.gradle.kts", "settings.gradle", "settings.gradle.kts",
                },
                .prefixes = &.{ .{ "gradlew", "./gradlew " }, .{ "", "gradle " } },
                .tasks = &.{
                    .{ "build", "build", "Build project with Gradle" },
                    .{ "test", "test", "Run tests with Gradle" },
                    .{ "clean", "clean", "Clean build artifacts" },
                    .{ "assemble", "assemble", "Assemble project artifacts" },
                    .{ "check", "check", "Run all checks (tests, linting, etc.)" },
                    .{ "run", "run", "Run the application" },
                },
            },
        },
    },
    .{
        .name = "csharp",
        .signs = &.{ .{ "*.csproj", 70 }, .{ "*.sln", 60 }, .{ "*.slnx", 60 } },
        .groups = &.{.{ .tasks = &.{
            .{ "build", "dotnet build", "Build the .NET project" },
            .{ "test", "dotnet test", "Run .NET tests" },
            .{ "run", "dotnet run", "Run the .NET application" },
            .{ "clean", "dotnet clean", "Clean build artifacts" },
            .{ "restore", "dotnet restore", "Restore NuGet packages" },
            .{ "publish", "dotnet publish -c Release", "Publish release build" },
        } }},
    },
    .{
        .name = "ruby",
        .signs = &.{
            .{ "Gemfile", 70 },       .{ "Gemfile.lock", 30 }, .{ "Rakefile", 40 },
            .{ ".ruby-version", 30 }, .{ ".ruby-gemset", 20 }, .{ "config.ru", 25 },
        },
        .groups = &.{
            .{
                .files = &.{"Gemfile"},
                .tasks = &.{
                    .{ "install", "bundle install", "Install Ruby gem dependencies" },
                    .{ "update", "bundle update", "Update Ruby gems" },
                },
            },
            .{
                .files = &.{"Rakefile"},
                .tasks = &.{
                    .{ "rake", "rake", "Run default Rake task" },
                    .{ "test", "rake test", "Run tests with Rake" },
                },
            },
            .{
                .files = &.{"spec"},
                .tasks = &.{.{ "spec", "bundle exec rspec", "Run RSpec tests" }},
            },
            .{
                .files = &.{"bin/rails"},
                .tasks = &.{
                    .{ "server", "bundle exec rails server", "Start Rails development server" },
                    .{ "console", "bundle exec rails console", "Start Rails console" },
                    .{ "db-migrate", "bundle exec rails db:migrate", "Run database migrations" },
                },
            },
        },
    },
};

pub const Found = struct {
    language: Text,
    points: u32,
    /// Some may have the same name.
    tasks: []const toml.Task,
};

pub const Finder = struct {
    io: Io,
    /// All that is found is in it.
    arena: Allocator,
    /// It has to be open for a look at the names in it.
    folder: Io.Dir,
    /// What `error.Refused` is about.
    problem: Text = "",

    pub const Error = error{ OutOfMemory, Refused };

    /// The languages that there is a sign of, first the one with the most.
    pub fn find(self: *Finder) Error![]const Found {
        var found: std.ArrayList(Found) = .empty;
        for (&all) |*language| {
            var points: u32 = 0;
            for (language.signs) |sign| {
                if (try self.has(sign[0])) points += sign[1];
            }
            if (points == 0) continue;
            const tasks = try self.tasksOf(language);
            try found.append(self.arena, .{
                .language = language.name,
                .points = points,
                .tasks = tasks,
            });
        }
        std.mem.sort(Found, found.items, {}, isLikelier);
        return found.items;
    }

    fn isLikelier(_: void, a: Found, b: Found) bool {
        return a.points > b.points;
    }

    fn has(self: *Finder, name: Text) Error!bool {
        const ending = std.mem.cutPrefix(u8, name, "*") orelse {
            self.folder.access(self.io, name, .{}) catch |err| switch (err) {
                error.FileNotFound => return false,
                else => return self.refuse("{s}: {t}", .{ name, err }),
            };
            return true;
        };
        var entries = self.folder.iterate();
        while (entries.next(self.io) catch |err| {
            return self.refuse("the folder: {t}", .{err});
        }) |entry| {
            if (std.mem.endsWith(u8, entry.name, ending)) return true;
        }
        return false;
    }

    fn tasksOf(self: *Finder, language: *const Language) Error![]const toml.Task {
        var tasks: std.ArrayList(toml.Task) = .empty;
        const prefix = try self.prefixOf(language.prefixes);
        switch (language.own) {
            .none => {},
            .package_json => if (try self.read("package.json")) |text| {
                const read_it = npm.read(self.io, self.arena, self.folder, text);
                const plan = read_it catch |err| switch (err) {
                    error.OutOfMemory => |e| return e,
                    error.InvalidFile => {
                        return self.refuse("package.json is no JSON with scripts", .{});
                    },
                };
                try tasks.appendSlice(self.arena, plan.tasks.items);
            },
            .pyproject => if (try self.read("pyproject.toml")) |text| {
                try self.addPythonScripts(&tasks, text, prefix);
            },
        }
        for (language.groups) |*group| {
            const fits = for (group.files) |name| {
                if (try self.has(name)) break true;
            } else group.files.len == 0;
            if (!fits) continue;
            const more = try self.prefixOf(group.prefixes);
            for (group.tasks) |task| try tasks.append(self.arena, .{
                .name = task[0],
                .cmd = try std.mem.concat(self.arena, u8, &.{ prefix, more, task[1] }),
                .description = task[2],
            });
        }
        return tasks.items;
    }

    fn prefixOf(self: *Finder, prefixes: []const [2]Text) Error!Text {
        for (prefixes) |prefix| {
            if (prefix[0].len == 0 or try self.has(prefix[0])) return prefix[1];
        }
        return "";
    }

    /// The programs that a Python package installs.
    fn addPythonScripts(
        self: *Finder,
        tasks: *std.ArrayList(toml.Task),
        text: Text,
        prefix: Text,
    ) Error!void {
        const tree = try self.arena.create(sigil.core.ValueTree);
        tree.init(self.arena);
        var problem: sigil.core.Diagnostics = undefined; // Only set with an error
        const limits: sigil.toml.ParseOptions = .{ .depth_max = 64, .bytes_max = file_bytes_max };
        const root = sigil.toml.parse_value(self.arena, tree, text, limits, &problem) catch |err|
            switch (err) {
                error.OutOfMemory => |e| return e,
                else => return self.refuse("pyproject.toml is no TOML", .{}),
            };
        const paths = [_]Texts{ &.{ "project", "scripts" }, &.{ "tool", "poetry", "scripts" } };
        for (paths) |path| {
            const scripts = scriptsAt(&root, path) orelse continue;
            for (scripts.entries[0..scripts.count]) |*script| try tasks.append(self.arena, .{
                .name = script.key,
                .cmd = try std.mem.concat(self.arena, u8, &.{ prefix, script.key }),
            });
        }
    }

    fn scriptsAt(root: *const sigil.core.Value, path: Texts) ?*const sigil.core.value.Map {
        var value = root;
        for (path) |name| {
            if (value.* != .map) return null;
            value = value.map.get(name) orelse return null;
        }
        return if (value.* == .map) &value.map else null;
    }

    /// Returns null if there is no such file.
    fn read(self: *Finder, name: Text) Error!?Text {
        const limit: Io.Limit = .limited(file_bytes_max);
        return self.folder.readFileAlloc(self.io, name, self.arena, limit) catch |err| {
            return switch (err) {
                error.FileNotFound => null,
                error.OutOfMemory => |e| e,
                else => self.refuse("{s}: {t}", .{ name, err }),
            };
        };
    }

    fn refuse(self: *Finder, comptime format: Text, args: anytype) Error {
        self.problem = try std.fmt.allocPrint(self.arena, format, args);
        return error.Refused;
    }
};
