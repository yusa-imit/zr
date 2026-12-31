//! Reads the scripts of a package.json for `zr init --from-npm`.

const std = @import("std");
const Plan = @import("plan.zig");
const toml = @import("toml.zig");

const Allocator = std.mem.Allocator;
const Text = []const u8;
const Texts = []const Text;
const Scripts = std.array_hash_map.String(Text);

pub const FILES = [_]Text{"package.json"};

/// What `text` becomes.
pub fn read(arena: Allocator, text: Text) (Plan.Error || error{InvalidFile})!Plan {
    const Value = std.json.Value;
    const root = std.json.parseFromSliceLeaky(Value, arena, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return error.InvalidFile,
    };
    if (root != .object) return error.InvalidFile;
    var scripts: Scripts = .empty;
    const table = root.object.get("scripts") orelse Value{ .object = .empty };
    if (table != .object) return error.InvalidFile;
    for (table.object.keys(), table.object.values()) |name, script| {
        if (script == .string) try scripts.put(arena, name, script.string);
    }

    var plan: Plan = .{ .tool = "npm run", .arena = arena };
    for (scripts.keys(), scripts.values()) |name, script| {
        // It is a part of the script that it follows.
        if (baseOf(&scripts, name, "post") != null) continue;
        try plan.tasks.append(arena, try taskOf(arena, &scripts, name, script));
    }
    return plan;
}

/// The script that `name` runs before or after, if it starts with `prefix`.
fn baseOf(scripts: *const Scripts, name: Text, prefix: Text) ?Text {
    const base = std.mem.cutPrefix(u8, name, prefix) orelse return null;
    return if (scripts.contains(base)) base else null;
}

fn taskOf(
    arena: Allocator,
    scripts: *const Scripts,
    name: Text,
    script: Text,
) Plan.Error!toml.Task {
    var task: toml.Task = .{ .name = name };
    var first: std.ArrayList(Text) = .empty;
    const before = try std.mem.concat(arena, u8, &.{ "pre", name });
    if (scripts.contains(before)) try first.append(arena, before);

    // What a script calls at its start can run as tasks.
    var rest = script;
    while (rest.len > 0) {
        const end = std.mem.find(u8, rest, "&&") orelse rest.len;
        const call = try callOf(arena, scripts, std.mem.trim(u8, rest[0..end], " \t")) orelse break;
        if (call.is_parallel) {
            // Tasks that run at once are all that there is in it.
            if (end < rest.len or first.items.len > 0) break;
            task.deps = call.names;
        } else {
            try first.appendSlice(arena, call.names);
        }
        rest = if (end < rest.len) std.mem.trim(u8, rest[end + 2 ..], " \t") else "";
    }
    task.deps_serial = first.items;

    var commands: std.ArrayList(Text) = .empty;
    if (rest.len > 0) try commands.append(arena, rest);
    const after = try std.mem.concat(arena, u8, &.{ "post", name });
    if (scripts.get(after)) |command| try commands.append(arena, command);
    if (commands.items.len == 0) return task;
    task.cmd = try Plan.join(arena, commands.items);
    // npm finds the programs of the packages there.
    task.env = &.{.{ "PATH", "node_modules/.bin:${PATH}" }};
    return task;
}

const Call = struct { names: Texts, is_parallel: bool };

/// The scripts that `command` runs, if it does nothing else.
fn callOf(arena: Allocator, scripts: *const Scripts, command: Text) Plan.Error!?Call {
    var is_parallel = false;
    const starts = [_][2]Text{
        .{ "npm run ", "" },     .{ "yarn run ", "" },      .{ "pnpm run ", "" },
        .{ "run-s ", "serial" }, .{ "run-p ", "parallel" }, .{ "npm-run-all ", "serial" },
    };
    const start = for (starts) |start| {
        if (std.mem.startsWith(u8, command, start[0])) break start;
    } else return null;
    is_parallel = std.mem.eql(u8, start[1], "parallel");
    var names: std.ArrayList(Text) = .empty;
    var words = std.mem.tokenizeAny(u8, command[start[0].len..], " \t");
    while (words.next()) |word| {
        const is_run_all = std.mem.eql(u8, start[0], "npm-run-all ");
        const ParallelFlag = enum { @"-p", @"--parallel" };
        const is_flag = std.meta.stringToEnum(ParallelFlag, word) != null;
        if (is_run_all and names.items.len == 0 and is_flag) {
            is_parallel = true;
        } else if (scripts.contains(word)) {
            try names.append(arena, word);
        } else return null;
    }
    const takes_one = start[1].len == 0;
    if (names.items.len == 0 or (takes_one and names.items.len > 1)) return null;
    return .{ .names = names.items, .is_parallel = is_parallel };
}

test read {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const plan = try read(arena.allocator(),
        \\{ "name": "x", "scripts": {
        \\  "prebuild": "rm -rf dist",
        \\  "build": "tsc && node 'a b.js'",
        \\  "postbuild": "cp README.md dist",
        \\  "prettier": "prettier --check .",
        \\  "ci": "npm run lint && npm run build && echo \"done\"",
        \\  "lint": "eslint . --ext .ts",
        \\  "all": "run-p lint prettier",
        \\  "both": "npm-run-all --parallel lint build",
        \\  "one": "npm-run-all lint build",
        \\  "watch": "run-p watch:*",
        \\  "fix": "npm run lint -- --fix",
        \\  "late": "tsc && npm run lint"
        \\} }
    );
    var output: std.Io.Writer.Allocating = .init(arena.allocator());
    try plan.write("package.json", &output.writer);
    try std.testing.expectEqualStrings(
        \\# Made from package.json by `zr init`
        \\# Docs: https://github.com/yusa-imit/zr
        \\
        \\[tasks.prebuild]
        \\env = { PATH = "node_modules/.bin:${PATH}" }
        \\cmd = "rm -rf dist"
        \\
        \\[tasks.build]
        \\deps_serial = ["prebuild"]
        \\env = { PATH = "node_modules/.bin:${PATH}" }
        \\cmd = '''
        \\(tsc && node 'a b.js') &&
        \\cp README.md dist
        \\'''
        \\
        \\[tasks.prettier]
        \\env = { PATH = "node_modules/.bin:${PATH}" }
        \\cmd = "prettier --check ."
        \\
        \\[tasks.ci]
        \\deps_serial = ["lint", "build"]
        \\env = { PATH = "node_modules/.bin:${PATH}" }
        \\cmd = "echo \"done\""
        \\
        \\[tasks.lint]
        \\env = { PATH = "node_modules/.bin:${PATH}" }
        \\cmd = "eslint . --ext .ts"
        \\
        \\[tasks.all]
        \\deps = ["lint", "prettier"]
        \\
        \\[tasks.both]
        \\deps = ["lint", "build"]
        \\
        \\[tasks.one]
        \\deps_serial = ["lint", "build"]
        \\
        \\[tasks.watch]
        \\env = { PATH = "node_modules/.bin:${PATH}" }
        \\cmd = "run-p watch:*"
        \\
        \\[tasks.fix]
        \\env = { PATH = "node_modules/.bin:${PATH}" }
        \\cmd = "npm run lint -- --fix"
        \\
        \\[tasks.late]
        \\env = { PATH = "node_modules/.bin:${PATH}" }
        \\cmd = "tsc && npm run lint"
        \\
        \\
    , output.written());
}

test "read: files without scripts, and wrong ones" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const plan = try read(arena.allocator(), "{}");
    try std.testing.expectEqual(0, plan.tasks.items.len);
    for ([_]Text{ "{", "[]", "{ \"scripts\": 1 }" }) |text| {
        try std.testing.expectError(error.InvalidFile, read(arena.allocator(), text));
    }
}
