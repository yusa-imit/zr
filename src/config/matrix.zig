//! A task with a matrix is a task for each combination of the values in it, and one with its own
//! name that needs all of them. A workflow with a matrix runs once for each combination.

const std = @import("std");
const owned = @import("owned.zig");
const placeholders = @import("placeholders.zig");
const types = @import("types.zig");
const values = @import("file_values.zig");

const Allocator = std.mem.Allocator;
const MatrixDim = types.MatrixDim;

/// The tasks that `task` with a matrix stands for: "test:arch=arm64:os=linux" and so on, and one
/// with its own name. Each of the first has all settings of `task`, with the value for each
/// `${matrix.NAME}` in them. Without a command or a matrix, it is `task` alone.
pub fn variants(
    arena: Allocator,
    task: types.Task,
    matrix: *const values.Matrix,
) error{OutOfMemory}![]const types.Task {
    if (matrix.dimensions.len == 0 or task.cmd.len == 0) return arena.dupe(types.Task, &.{task});
    const dims = try arena.dupe(MatrixDim, matrix.dimensions);
    std.mem.sort(MatrixDim, dims, {}, isBefore);
    const choices = try arena.alloc(usize, dims.len);
    @memset(choices, 0);
    const combination: Combination = .{ .dims = dims, .choices = choices };
    var tasks: std.ArrayList(types.Task) = .empty;
    var names: std.ArrayList([]const u8) = .empty;
    while (true) {
        if (!combination.isOneOf(matrix.exclude)) {
            const name = try combination.nameOf(arena, task.name);
            try names.append(arena, name);
            var variant = try owned.copyWith(arena, task, combination);
            variant.name = name;
            variant.aliases = &.{};
            variant.variant_of = task.name;
            try tasks.append(arena, variant);
        }
        if (!combination.advance()) break;
    }
    try tasks.append(arena, .{
        .name = task.name,
        .cmd = try std.fmt.allocPrint(arena, "echo \"Matrix task: {s}\"", .{task.name}),
        .description = task.description,
        .aliases = task.aliases,
        .deps = names.items,
    });
    return tasks.items;
}

/// The variables of each combination, by name. The variable that stands last in the file has
/// another value each time. Without a matrix there is one combination, with nothing in it.
pub fn combinations(
    arena: Allocator,
    matrix: *const values.Matrix,
) error{OutOfMemory}![]const []const [2][]const u8 {
    const choices = try arena.alloc(usize, matrix.dimensions.len);
    @memset(choices, 0);
    const combination: Combination = .{ .dims = matrix.dimensions, .choices = choices };
    var all: std.ArrayList([]const [2][]const u8) = .empty;
    while (true) {
        if (!combination.isOneOf(matrix.exclude)) {
            const pairs = try arena.alloc([2][]const u8, choices.len);
            for (pairs, matrix.dimensions, choices) |*pair, dim, choice| {
                pair.* = .{ dim.key, dim.values[choice] };
            }
            std.mem.sort([2][]const u8, pairs, {}, isPairBefore);
            try all.append(arena, pairs);
        }
        if (!combination.advance()) break;
    }
    return all.items;
}

fn isPairBefore(_: void, a: [2][]const u8, b: [2][]const u8) bool {
    return std.mem.lessThan(u8, a[0], b[0]);
}

fn isBefore(_: void, a: MatrixDim, b: MatrixDim) bool {
    return std.mem.lessThan(u8, a.key, b.key);
}

const Combination = struct {
    dims: []const MatrixDim,
    /// The place of the value of each of `dims`.
    choices: []usize,

    fn nameOf(self: Combination, arena: Allocator, task: []const u8) error{OutOfMemory}![]const u8 {
        var name: std.Io.Writer.Allocating = .init(arena);
        const writer = &name.writer;
        writer.writeAll(task) catch return error.OutOfMemory;
        for (self.dims, self.choices) |dim, choice| {
            writer.print(":{s}={s}", .{ dim.key, dim.values[choice] }) catch
                return error.OutOfMemory;
        }
        return name.written();
    }

    /// For `owned.copyWith`: `text` with the values of this combination.
    pub fn copyText(
        self: Combination,
        arena: Allocator,
        text: []const u8,
    ) error{OutOfMemory}![]const u8 {
        var result: []const u8 = try arena.dupe(u8, text);
        for (self.dims, self.choices) |dim, choice| {
            const value = dim.values[choice];
            result = try placeholders.replace(arena, result, "matrix.", dim.key, value);
        }
        return result;
    }

    /// Whether all values of one of `excluded` are in this combination.
    fn isOneOf(self: Combination, excluded: []const values.Pairs) bool {
        for (excluded) |pairs| {
            for (pairs.items) |pair| {
                if (!self.has(pair[0], pair[1])) break;
            } else return true;
        }
        return false;
    }

    fn has(self: Combination, key: []const u8, value: []const u8) bool {
        for (self.dims, self.choices) |dim, choice| {
            if (std.mem.eql(u8, dim.key, key)) return std.mem.eql(u8, dim.values[choice], value);
        }
        return false;
    }

    /// Goes to the next combination, the last variable first. Returns false after the last one.
    fn advance(self: Combination) bool {
        var place = self.dims.len;
        while (place > 0) {
            place -= 1;
            self.choices[place] += 1;
            if (self.choices[place] < self.dims[place].values.len) return true;
            self.choices[place] = 0;
        }
        return false;
    }
};

test "matrix: simple expansion single dimension" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const loader = @import("loader.zig");
    const toml_content =
        \\[tasks.test]
        \\cmd = "cargo test --target ${matrix.arch}"
        \\matrix = { arch = ["x86_64", "aarch64"] }
    ;
    var config = try loader.parseToml(io, allocator, toml_content);
    defer config.deinit();

    // Should have: meta-task "test" + 2 variants
    try std.testing.expectEqual(@as(usize, 3), config.tasks.count());

    // Meta-task exists
    const meta = config.tasks.get("test").?;
    try std.testing.expectEqual(@as(usize, 2), meta.deps.len);

    // Variants exist with correct names
    try std.testing.expect(config.tasks.get("test:arch=x86_64") != null);
    try std.testing.expect(config.tasks.get("test:arch=aarch64") != null);

    // Variant cmd has substituted value
    const v1 = config.tasks.get("test:arch=x86_64").?;
    try std.testing.expectEqualStrings("cargo test --target x86_64", v1.cmd);
    const v2 = config.tasks.get("test:arch=aarch64").?;
    try std.testing.expectEqualStrings("cargo test --target aarch64", v2.cmd);
}

test "matrix: cartesian product 2x2" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const loader = @import("loader.zig");
    const toml_content =
        \\[tasks.test]
        \\cmd = "test ${matrix.arch} ${matrix.os}"
        \\matrix = { arch = ["x86_64", "aarch64"], os = ["linux", "macos"] }
    ;
    var config = try loader.parseToml(io, allocator, toml_content);
    defer config.deinit();

    // 4 variants + 1 meta-task = 5 total
    try std.testing.expectEqual(@as(usize, 5), config.tasks.count());

    const meta = config.tasks.get("test").?;
    try std.testing.expectEqual(@as(usize, 4), meta.deps.len);

    // All variant combinations must exist
    try std.testing.expect(config.tasks.get("test:arch=x86_64:os=linux") != null);
    try std.testing.expect(config.tasks.get("test:arch=x86_64:os=macos") != null);
    try std.testing.expect(config.tasks.get("test:arch=aarch64:os=linux") != null);
    try std.testing.expect(config.tasks.get("test:arch=aarch64:os=macos") != null);

    // Check cmd substitution
    const v = config.tasks.get("test:arch=x86_64:os=linux").?;
    try std.testing.expectEqualStrings("test x86_64 linux", v.cmd);
}

test "matrix: keys sorted alphabetically in variant name" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const loader = @import("loader.zig");
    // Define dimensions in reverse alphabetical order: os before arch
    const toml_content =
        \\[tasks.build]
        \\cmd = "build"
        \\matrix = { os = ["linux"], arch = ["x86_64"] }
    ;
    var config = try loader.parseToml(io, allocator, toml_content);
    defer config.deinit();

    // Keys sorted alphabetically: arch < os, so name is build:arch=x86_64:os=linux
    try std.testing.expect(config.tasks.get("build:arch=x86_64:os=linux") != null);
}

test "matrix: meta-task has no-op cmd" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const loader = @import("loader.zig");
    const toml_content =
        \\[tasks.lint]
        \\cmd = "lint ${matrix.target}"
        \\matrix = { target = ["js", "ts"] }
    ;
    var config = try loader.parseToml(io, allocator, toml_content);
    defer config.deinit();

    const meta = config.tasks.get("lint").?;
    // Meta cmd starts with "echo"
    try std.testing.expect(std.mem.startsWith(u8, meta.cmd, "echo"));
    // Variants have substituted cmds
    const v1 = config.tasks.get("lint:target=js").?;
    try std.testing.expectEqualStrings("lint js", v1.cmd);
}

test variants {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var dims = [_]MatrixDim{
        .{ .key = "os", .values = &.{ "linux", "macos" } },
        .{ .key = "arch", .values = &.{ "arm", "x86" } },
    };
    var left_out = [_][2][]const u8{ .{ "os", "macos" }, .{ "arch", "x86" } };
    var exclude = [_]values.Pairs{.{ .items = &left_out }};
    const tasks = try variants(arena_state.allocator(), .{
        .name = "pack",
        .cmd = "pack ${matrix.os} {{matrix.os}} ${other} {{other}}",
        .skip_if = "platform == '${matrix.os}'",
        .secrets = &.{"TOKEN"},
        .aliases = &.{"p"},
        .output_file = "pack-${matrix.os}.log",
    }, &.{ .dimensions = &dims, .exclude = &exclude });

    try std.testing.expectEqual(4, tasks.len);
    const names = [_][]const u8{
        "pack:arch=arm:os=linux", "pack:arch=arm:os=macos", "pack:arch=x86:os=linux",
    };
    try std.testing.expectEqualDeep(&names, tasks[3].deps);
    // All settings are there, in each of them.
    const macos = tasks[1];
    try std.testing.expectEqualStrings(names[1], macos.name);
    try std.testing.expectEqualStrings("pack macos macos ${other} {{other}}", macos.cmd);
    try std.testing.expectEqualStrings("platform == 'macos'", macos.skip_if.?);
    try std.testing.expectEqualStrings("pack-macos.log", macos.output_file.?);
    try std.testing.expectEqualStrings("TOKEN", macos.secrets.?[0]);
    // Only one task has the other name.
    try std.testing.expectEqual(0, macos.aliases.len);
    try std.testing.expectEqualStrings("p", tasks[3].aliases[0]);
}

test combinations {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dims = [_]MatrixDim{
        .{ .key = "os", .values = &.{ "linux", "macos" } },
        .{ .key = "arch", .values = &.{ "arm", "x86" } },
    };
    var left_out = [_][2][]const u8{ .{ "os", "macos" }, .{ "arch", "x86" } };
    var exclude = [_]values.Pairs{.{ .items = &left_out }};
    const all = try combinations(arena, &.{ .dimensions = &dims, .exclude = &exclude });
    const Pairs = []const [2][]const u8;
    try std.testing.expectEqualDeep(&[_]Pairs{
        &.{ .{ "arch", "arm" }, .{ "os", "linux" } },
        &.{ .{ "arch", "x86" }, .{ "os", "linux" } },
        &.{ .{ "arch", "arm" }, .{ "os", "macos" } },
    }, all);

    const none = try combinations(arena, &.{});
    try std.testing.expectEqualDeep(&[_]Pairs{&.{}}, none);
    var one = [_][2][]const u8{.{ "os", "linux" }};
    exclude[0] = .{ .items = &one };
    dims[0].values = &.{"linux"};
    const nothing = try combinations(arena, &.{ .dimensions = &dims, .exclude = &exclude });
    try std.testing.expectEqual(0, nothing.len);
}
