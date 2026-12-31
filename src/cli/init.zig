//! `zr init`: a new zr.toml, from nothing or from the file of another tool.

const std = @import("std");
const color = @import("../output/color.zig");
const common = @import("common.zig");
const just = @import("../migrate/just.zig");
const make = @import("../migrate/make.zig");
const npm = @import("../migrate/npm.zig");
const registry = @import("../lang/registry.zig");
const task_file = @import("../migrate/task.zig");
const toml = @import("../migrate/toml.zig");
const Plan = @import("../migrate/plan.zig");
const Args = @import("options.zig").Args;
const Syntax = @import("options.zig").Syntax;

const Io = std.Io;
const Allocator = std.mem.Allocator;
const Text = []const u8;

pub const SYNTAX: Syntax = .{
    .command = "init",
    .help =
    \\Usage: zr init [options]
    \\
    \\Makes a zr.toml in this folder.
    \\
    \\Options:
    \\  --detect           Make tasks that fit the languages in the folder
    \\  --from-npm         Take over the scripts of package.json
    \\  --from-make        Take over the targets of a Makefile
    \\  --from-just        Take over the recipes of a justfile
    \\  --from-task        Take over the tasks of a Taskfile.yml
    \\  --config <path>    The file to make (default: zr.toml)
    \\  -n, --dry-run      Print what would be in the file, and make none
    \\  -h, --help         Show this help
    \\
    ,
    .flags = &.{
        .{ .name = "detect", .type = .bool },
        .{ .name = "from-npm", .type = .bool },
        .{ .name = "from-make", .type = .bool },
        .{ .name = "from-just", .type = .bool },
        .{ .name = "from-task", .type = .bool },
    },
};

const EXAMPLE =
    \\# Made by `zr init`
    \\# Docs: https://github.com/yusa-imit/zr
    \\
    \\[tasks.hello]
    \\description = "Print a greeting"
    \\cmd = "echo Hello from zr!"
    \\
    \\[tasks.build]
    \\description = "Build the project"
    \\cmd = "echo Building..."
    \\deps = ["hello"]
    \\
    \\[tasks.test]
    \\description = "Run tests"
    \\cmd = "echo Testing..."
    \\deps = ["build"]
    \\
    \\[tasks.clean]
    \\description = "Remove build artifacts"
    \\cmd = "echo Cleaning..."
    \\
;

const file_bytes_max = 10 * 1024 * 1024;

pub fn run(
    io: Io,
    gpa: Allocator,
    args: []const Text,
    config_path: Text,
    is_dry: bool,
    w: *Io.Writer,
    ew: *Io.Writer,
    use_color: bool,
) !u8 {
    var given: Args(SYNTAX) = .init(gpa);
    defer given.deinit();
    if (try given.read(args, w, ew, use_color)) |code| return code;
    var source: Source = .example;
    inline for ([_]struct { Text, Source }{
        .{ "detect", .languages },
        .{ "from-npm", .npm },
        .{ "from-make", .make },
        .{ "from-just", .just },
        .{ "from-task", .task },
    }) |option| if (given.has(option[0])) {
        if (source != .example) {
            try color.printError(ew, use_color, "init: only one of the options can count\n", .{});
            return 1;
        }
        source = option[1];
    };

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var folder = Io.Dir.cwd().openDir(io, common.folderOf(config_path), .{}) catch |err| {
        try color.printError(ew, use_color, "init: {s}: {t}\n", .{ config_path, err });
        return 1;
    };
    defer folder.close(io);
    var maker: Maker = .{ .io = io, .arena = arena.allocator(), .folder = folder };
    return maker.perform(source, config_path, is_dry, w, ew, use_color);
}

const Source = enum { example, languages, npm, make, just, task };

const Maker = struct {
    io: Io,
    arena: Allocator,
    folder: Io.Dir,
    /// What `error.Refused` is about.
    problem: Text = "",

    const Error = error{ OutOfMemory, Refused, WriteFailed };

    /// The content of the zr.toml and what to say about it.
    const Result = struct { content: Text, summary: Text };

    fn perform(
        self: *Maker,
        source: Source,
        path: Text,
        is_dry: bool,
        w: *Io.Writer,
        ew: *Io.Writer,
        use_color: bool,
    ) !u8 {
        const result = self.write(source, path, is_dry) catch |err| switch (err) {
            error.Refused => {
                try color.printError(ew, use_color, "init: {s}\n", .{self.problem});
                return 1;
            },
            else => |e| return e,
        };
        if (is_dry) {
            try w.writeAll(result.content);
            try ew.writeAll(result.summary);
        } else {
            try color.printSuccess(w, use_color, "Made {s} {s}", .{ path, result.summary });
        }
        return 0;
    }

    fn write(self: *Maker, source: Source, path: Text, is_dry: bool) Error!Result {
        const name = std.fs.path.basename(path);
        if (!is_dry) if (self.folder.access(self.io, name, .{})) {
            const format = "{s} is there already\n\n  Hint: change it, or delete it first";
            return self.refuse(format, .{path});
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return self.refuse("{s}: {t}", .{ path, err }),
        };
        const result = switch (source) {
            .example => example("with an example"),
            .languages => try self.fromLanguages(),
            .npm, .make, .just, .task => try self.fromTool(source, is_dry),
        };
        if (!is_dry) try self.writeFile(name, path, result.content);
        return result;
    }

    fn example(comptime reason: Text) Result {
        return .{ .content = EXAMPLE, .summary = reason ++
            ".\n  zr list         what is in it\n  zr run hello    the first task\n" };
    }

    fn writeFile(self: *Maker, name: Text, path: Text, content: Text) Error!void {
        const file = self.folder.createFile(self.io, name, .{ .exclusive = true }) catch |err| {
            return self.refuse("{s}: {t}", .{ path, err });
        };
        const result = file.writeStreamingAll(self.io, content);
        file.close(self.io);
        result catch |err| {
            // A part of it would be in the way of the next try.
            self.folder.deleteFile(self.io, name) catch {};
            return self.refuse("{s}: {t}", .{ path, err });
        };
    }

    fn fromTool(self: *Maker, source: Source, is_dry: bool) Error!Result {
        const names: []const Text, const usual: Text = switch (source) {
            .npm => .{ &npm.FILES, "package.json" },
            .make => .{ &make.FILES, "Makefile" },
            .just => .{ &just.FILES, "justfile" },
            else => .{ &task_file.FILES, "Taskfile.yml" },
        };
        const name, const text = for (names) |name| {
            const limit: Io.Limit = .limited(file_bytes_max);
            if (self.folder.readFileAlloc(self.io, name, self.arena, limit)) |text| {
                break .{ name, text };
            } else |err| switch (err) {
                error.FileNotFound => continue,
                error.OutOfMemory => |e| return e,
                else => return self.refuse("{s}: {t}", .{ name, err }),
            }
        } else return self.refuse("there is no {s} in this folder", .{usual});

        var line: usize = 0;
        const plan: Plan = switch (source) {
            .npm => npm.read(self.arena, text),
            .make => make.read(self.io, self.arena, self.folder, text),
            .just => just.read(self.arena, text),
            else => task_file.read(self.arena, text, &line),
        } catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.InvalidFile => if (line == 0)
                return self.refuse("{s} is no JSON with scripts", .{name})
            else
                return self.refuse("{s}:{d}: zr can't read this line", .{ name, line }),
        };
        var content: Io.Writer.Allocating = .init(self.arena);
        plan.write(name, &content.writer) catch |err| switch (err) {
            error.WriteFailed => |e| return e,
            else => return self.refuse("{s}: {t}", .{ name, err }),
        };
        const summary = try self.summaryOf(&plan, name, is_dry);
        return .{ .content = content.written(), .summary = summary };
    }

    fn summaryOf(self: *Maker, plan: *const Plan, name: Text, is_dry: bool) Error!Text {
        var summary: Io.Writer.Allocating = .init(self.arena);
        const w = &summary.writer;
        const count = plan.tasks.items.len;
        const plural = if (count == 1) "" else "s";
        if (!is_dry) try w.writeAll("with ");
        try w.print("{d} task{s} from {s}.\n", .{ count, plural, name });
        var width: usize = 0;
        for (plan.tasks.items) |task| {
            if (task.comment.len > 0) width = @max(width, task.name.len);
        }
        if (width > 0) {
            const tool = std.mem.cutSuffix(u8, plan.tool, " run") orelse plan.tool;
            try w.print("\nThese call {s}, because zr can't do them itself:\n", .{tool});
        }
        for (plan.tasks.items) |task| if (task.comment.len > 0) {
            try w.print("  {s}", .{task.name});
            try w.splatByteAll(' ', width - task.name.len + 4);
            try w.print("{s}\n", .{task.comment});
        };
        if (plan.missing.items.len > 0) try w.writeAll("\nNot taken over:\n");
        for (plan.missing.items) |missing| try w.print("  {s}\n", .{missing});
        return summary.written();
    }

    fn fromLanguages(self: *Maker) Error!Result {
        const path = self.folder.realPathFileAlloc(self.io, ".", self.arena) catch |err| {
            return self.refuse("the folder: {t}", .{err});
        };
        const found = registry.detectProjectLanguages(self.io, self.arena, path) catch |err| {
            return self.refuse("the languages: {t}", .{err});
        };
        var tasks: std.array_hash_map.String(toml.Task) = .empty;
        var summary: std.ArrayList(u8) = .empty;
        for (found) |language| {
            const makeTasks = language.provider.extractTasks orelse continue;
            const suggested = makeTasks(self.io, self.arena, path) catch |err| {
                return self.refuse("the tasks for {s}: {t}", .{ language.provider.name, err });
            };
            const count_before = tasks.count();
            for (suggested) |task| {
                const place = try tasks.getOrPut(self.arena, task.name);
                if (!place.found_existing) place.value_ptr.* = .{
                    .name = task.name,
                    .description = task.description,
                    .cmd = task.command,
                };
            }
            // Bun also fits where there is a package.json, but Node has the same tasks.
            if (tasks.count() == count_before) continue;
            const word = if (summary.items.len == 0) "for" else " and";
            try summary.print(self.arena, "{s} {s}", .{ word, language.provider.name });
        }
        if (tasks.count() == 0) {
            return example("with an example, because zr knows nothing in this folder");
        }
        try summary.appendSlice(self.arena, ".\n");
        var content: Io.Writer.Allocating = .init(self.arena);
        try content.writer.writeAll("# Made by `zr init --detect`\n");
        try content.writer.writeAll("# Docs: https://github.com/yusa-imit/zr\n\n");
        for (tasks.values()) |*task| {
            toml.write(&content.writer, task) catch |err| switch (err) {
                error.WriteFailed => |e| return e,
                else => return self.refuse("the task {s}: {t}", .{ task.name, err }),
            };
        }
        return .{ .content = content.written(), .summary = summary.items };
    }

    fn refuse(self: *Maker, comptime format: Text, args: anytype) Error {
        self.problem = try std.fmt.allocPrint(self.arena, format, args);
        return error.Refused;
    }
};
