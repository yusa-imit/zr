//! Reads the Taskfile.yml of Task for `zr init --from-task`. What zr cannot say, such as `status`,
//! stays with Task: the task calls it.

const std = @import("std");
const Plan = @import("plan.zig");
const toml = @import("toml.zig");
const yaml = @import("yaml.zig");

const Allocator = std.mem.Allocator;
const Node = yaml.Node;
const Text = []const u8;
const Texts = []const Text;

pub const FILES = [_]Text{
    "Taskfile.yml",
    "taskfile.yml",
    "Taskfile.yaml",
    "taskfile.yaml",
    "Taskfile.dist.yml",
    "taskfile.dist.yml",
    "Taskfile.dist.yaml",
    "taskfile.dist.yaml",
};

/// What `text` becomes. If zr cannot read it, `line` is the number of the line that is the reason.
pub fn read(arena: Allocator, text: Text, line: *usize) yaml.Error!Plan {
    const root = try yaml.read(arena, text, line);
    line.* = 1;
    if (root != .table and root != .nothing) return error.InvalidFile;
    var reader: Reader = .{ .arena = arena, .plan = .{ .tool = "task", .arena = arena } };
    if (root == .table) for (root.table) |entry| try reader.readSection(entry);
    for (reader.tasks.keys(), reader.tasks.values()) |name, node| try reader.addTask(name, node);
    return reader.plan;
}

/// The value of a variable. Null if zr cannot work it out.
const Definition = ?union(enum) {
    text: Text,
    /// Its output is the value.
    command: Text,
    /// The value if none is given: `{{.NAME | default "…"}}`.
    default: Text,
    /// As it stands in the file, with parts that are only known when a task runs.
    mixed: Text,
};

const Definitions = std.array_hash_map.String(Definition);

/// Where a text stands in the zr.toml.
const Place = enum {
    /// Where zr puts no values in.
    fixed,
    /// In `cmd`, so a shell reads it.
    command,
    /// In `env` or `cwd`, where `${NAME}` is a variable of the environment.
    value,
};

const TranslateError = error{ OutOfMemory, Untranslatable };

const Reader = struct {
    arena: Allocator,
    plan: Plan,
    variables: Definitions = .empty,
    env: []const Node.Entry = &.{},
    dotenv: Node = .nothing,
    tasks: std.array_hash_map.String(Node) = .empty,
    /// Each with the name of its task.
    aliases: std.array_hash_map.String(Text) = .empty,

    /// The task that is read at the moment.
    task: toml.Task = .{ .name = "" },
    own: Definitions = .empty,
    params: std.ArrayList(toml.Param) = .empty,
    /// What `error.Untranslatable` is about.
    problem: Text = "",
    /// How many variables stand in each other at the moment.
    depth: usize = 0,

    fn readSection(self: *Reader, entry: Node.Entry) Plan.Error!void {
        const Section = enum { vars, env, dotenv, tasks, includes, set, shopt };
        switch (std.meta.stringToEnum(Section, entry.key) orelse return) {
            .vars => if (entry.value == .table) for (entry.value.table) |variable| {
                const definition = try self.define(variable);
                try self.variables.put(self.arena, variable.key, definition);
            },
            .env => if (entry.value == .table) {
                self.env = entry.value.table;
            },
            .dotenv => self.dotenv = entry.value,
            .tasks => if (entry.value == .table) for (entry.value.table) |task| {
                try self.readName(task.key, task.value);
            },
            .includes => if (entry.value == .table) for (entry.value.table) |include| {
                const format = "the tasks of `{s}`, which are in another file";
                try self.plan.addMissing(format, .{include.key});
            },
            .set, .shopt => try self.plan.addMissing("the setting `{s}`", .{entry.key}),
        }
    }

    fn readName(self: *Reader, name: Text, node: Node) Plan.Error!void {
        if (std.mem.findScalar(u8, name, '*') != null) {
            return self.plan.addMissing("the task `{s}`, which stands for any name", .{name});
        }
        try self.tasks.put(self.arena, name, node);
        const aliases = node.get("aliases") orelse return;
        if (aliases == .list) for (aliases.list) |alias| {
            if (alias == .text) try self.aliases.put(self.arena, alias.text, name);
        };
    }

    fn addTask(self: *Reader, name: Text, node: Node) Plan.Error!void {
        self.task = .{ .name = name };
        self.own = .empty;
        self.params = .empty;
        self.readTask(node) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.Untranslatable => {
                const more = if (mentions(node, "CLI_ARGS")) " -- $ZR_ARGS" else " $ZR_ARGS";
                return self.plan.addCall(self.task, self.problem, more);
            },
        };
        self.task.params = self.params.items;
        try self.plan.tasks.append(self.arena, self.task);
    }

    fn readTask(self: *Reader, given: Node) TranslateError!void {
        const task = &self.task;
        // `build: make` is short for `build: { cmds: make }`.
        const short: []const Node.Entry = &.{.{ .key = "cmds", .value = given }};
        const node: Node = if (given == .table) given else .{ .table = short };
        const description = node.get("desc") orelse node.get("summary") orelse Node.nothing;
        if (description == .text) task.description = firstLine(description.text);
        task.internal = isTrue(node.get("internal"));
        var aliases: std.ArrayList(Text) = .empty;
        for (self.aliases.keys(), self.aliases.values()) |alias, name| {
            if (std.mem.eql(u8, name, task.name)) try aliases.append(self.arena, alias);
        }
        task.aliases = aliases.items;

        for (node.table) |entry| if (!isKnown(entry)) {
            return self.fail("It has `{s}`.", .{entry.key});
        };
        // The others may use them.
        try self.readParams(node.get("requires") orelse .nothing);
        const own = node.get("vars") orelse Node.nothing;
        if (own == .table) for (own.table) |variable| {
            try self.own.put(self.arena, variable.key, try self.define(variable));
        };

        if (node.get("prompt")) |prompt| {
            if (prompt != .text) return self.fail("It has several questions.", .{});
            task.confirm = try self.expand(prompt.text, .fixed);
        }
        if (node.get("dir")) |folder| {
            if (folder != .text) return self.fail("It has no name for its folder.", .{});
            task.cwd = try self.expand(folder.text, .value);
        }
        try self.readFiles(node);
        task.deps = try self.readNeeds(node.get("deps") orelse .nothing);
        const commands = node.get("cmds") orelse node.get("cmd") orelse Node.nothing;
        try self.readCommands(commands, isTrue(node.get("ignore_error")));
        if (task.cmd.len == 0) return;
        task.env = try self.readEnv(node.get("env") orelse .nothing);
        task.env_file = try self.readEnvFiles(node.get("dotenv") orelse .nothing);
    }

    /// The variables that have to be given.
    fn readParams(self: *Reader, node: Node) TranslateError!void {
        const names = node.get("vars") orelse return;
        if (names != .list) return;
        for (names.list) |item| {
            const name = if (item == .table) item.get("name") orelse Node.nothing else item;
            if (name != .text) return self.fail("It has `requires` without a name.", .{});
            if (self.variables.contains(name.text)) continue;
            try self.addParam(.{ .name = name.text });
        }
    }

    fn addParam(self: *Reader, param: toml.Param) Plan.Error!void {
        for (self.params.items) |known| if (std.mem.eql(u8, known.name, param.name)) return;
        try self.params.append(self.arena, param);
    }

    fn readEnv(self: *Reader, own: Node) TranslateError![]const toml.Pair {
        var pairs: std.ArrayList(toml.Pair) = .empty;
        for (self.env) |entry| {
            if (own.get(entry.key) == null) try pairs.append(self.arena, try self.readPair(entry));
        }
        if (own == .table) for (own.table) |entry| {
            try pairs.append(self.arena, try self.readPair(entry));
        };
        return pairs.items;
    }

    fn readPair(self: *Reader, entry: Node.Entry) TranslateError!toml.Pair {
        const value = switch (entry.value) {
            .nothing => "",
            .text => |text| try self.expand(text, .value),
            else => value: {
                const definition = try self.define(entry) orelse
                    return self.fail("It has a value for {s} that zr does not know.", .{entry.key});
                break :value try self.useCommand(entry.key, definition.command);
            },
        };
        return .{ entry.key, value };
    }

    fn readEnvFiles(self: *Reader, own: Node) TranslateError!Texts {
        var files: std.ArrayList(Text) = .empty;
        // For Task the first one wins, and for zr the last.
        for ([_]Node{ self.dotenv, own }) |node| {
            if (node != .list) continue;
            var left = node.list.len;
            while (left > 0) : (left -= 1) {
                const file = node.list[left - 1];
                if (file == .text) try files.append(self.arena, try self.expand(file.text, .fixed));
            }
        }
        // zr reads this one by itself.
        const is_usual = files.items.len == 1 and std.mem.eql(u8, files.items[0], ".env");
        return if (is_usual) &.{} else files.items;
    }

    fn readFiles(self: *Reader, node: Node) TranslateError!void {
        const method = node.get("method") orelse Node.nothing;
        if (method == .text and std.mem.eql(u8, method.text, "none")) return;
        const generates = try self.readPatterns(node.get("generates")) orelse return;
        const sources = try self.readPatterns(node.get("sources")) orelse return;
        self.task.sources = sources;
        self.task.generates = generates;
    }

    /// Null if zr cannot work them out. Then the task runs every time.
    fn readPatterns(self: *Reader, given: ?Node) Plan.Error!?Texts {
        const node = given orelse return &.{};
        if (node != .list) return &.{};
        var patterns: std.ArrayList(Text) = .empty;
        // One that is left out by `exclude` makes the task run more often, but not less.
        for (node.list) |item| if (item == .text) {
            const pattern = self.expand(item.text, .fixed) catch |err| switch (err) {
                error.OutOfMemory => |e| return e,
                error.Untranslatable => return null,
            };
            try patterns.append(self.arena, pattern);
        };
        return patterns.items;
    }

    fn readNeeds(self: *Reader, node: Node) TranslateError!Texts {
        if (node != .list) return &.{};
        var needs: std.ArrayList(Text) = .empty;
        for (node.list) |item| {
            const name = if (item == .table) try self.nameOfCall(item) else item;
            if (name != .text) return self.fail("It needs a task without a name.", .{});
            try needs.append(self.arena, try self.resolve(name.text));
        }
        return needs.items;
    }

    /// The name in `task: NAME`, if there is nothing else that counts.
    fn nameOfCall(self: *Reader, node: Node) TranslateError!Node {
        for (node.table) |entry| {
            const Known = enum { task, silent };
            if (std.meta.stringToEnum(Known, entry.key) == null) {
                return self.fail("It calls a task with `{s}`.", .{entry.key});
            }
        }
        return node.get("task") orelse .nothing;
    }

    /// The task that Task finds under `name`.
    fn resolve(self: *Reader, name: Text) TranslateError!Text {
        const given = std.mem.trimStart(u8, try self.expand(name, .fixed), ":");
        const real = self.aliases.get(given) orelse given;
        if (self.tasks.contains(real)) return real;
        return self.fail("It needs {s}, which is not in this file.", .{given});
    }

    fn readCommands(self: *Reader, node: Node, ignores_all: bool) TranslateError!void {
        const items: []const Node = if (node == .list) node.list else &.{node};
        var first: std.ArrayList(Text) = .empty;
        var lines: std.ArrayList(Text) = .empty;
        for (items) |item| {
            if (item == .table and item.get("task") != null) {
                const name = try self.nameOfCall(item);
                if (name != .text) return self.fail("It calls a task without a name.", .{});
                const real = try self.resolve(name.text);
                if (lines.items.len > 0) {
                    return self.fail("It calls {s} after another command.", .{real});
                }
                try first.append(self.arena, real);
                continue;
            }
            const command = if (item == .table) try self.commandOf(item) else item;
            if (command == .nothing) continue;
            if (command != .text) return self.fail("It has a list as a command.", .{});
            const line = try self.expand(command.text, .command);
            const may_fail = ignores_all or isTrue(item.get("ignore_error"));
            const own = if (may_fail) try Plan.ignoreFailure(self.arena, line) else line;
            try lines.append(self.arena, own);
        }
        const task = &self.task;
        if (first.items.len > 0) {
            // Those that could run at once come before.
            task.deps_serial = try std.mem.concat(self.arena, Text, &.{ task.deps, first.items });
            task.deps = &.{};
        }
        if (lines.items.len > 0) task.cmd = try Plan.join(self.arena, lines.items);
    }

    fn commandOf(self: *Reader, node: Node) TranslateError!Node {
        for (node.table) |entry| {
            const Known = enum { cmd, silent, ignore_error };
            if (std.meta.stringToEnum(Known, entry.key) == null) {
                return self.fail("It has a command with `{s}`.", .{entry.key});
            }
        }
        return node.get("cmd") orelse .nothing;
    }

    fn define(self: *Reader, variable: Node.Entry) Plan.Error!Definition {
        switch (variable.value) {
            .nothing => return .{ .text = "" },
            .text => |text| {
                if (std.mem.startsWith(u8, text, "{{") and std.mem.endsWith(u8, text, "}}")) {
                    if (withDefault(text[2 .. text.len - 2])) |pair| {
                        const is_own = std.mem.eql(u8, pair[0], variable.key);
                        if (is_own) return .{ .default = pair[1] };
                    }
                }
                return if (try self.expandOrNull(text)) |known|
                    .{ .text = known }
                else
                    .{ .mixed = text };
            },
            .list => return null,
            .table => |entries| {
                const is_command = entries.len == 1 and std.mem.eql(u8, entries[0].key, "sh");
                if (!is_command or entries[0].value != .text) return null;
                const command = try self.expandOrNull(entries[0].value.text) orelse return null;
                return .{ .command = command };
            },
        }
    }

    fn expandOrNull(self: *Reader, text: Text) Plan.Error!?Text {
        return self.expand(text, .fixed) catch |err| switch (err) {
            error.OutOfMemory => |e| e,
            error.Untranslatable => null,
        };
    }

    /// `text` with what zr has in place of `{{.NAME}}`.
    fn expand(self: *Reader, text: Text, place: Place) TranslateError!Text {
        var result: std.ArrayList(u8) = .empty;
        var rest = text;
        while (std.mem.find(u8, rest, "{{")) |start| {
            try self.appendText(&result, rest[0..start], place);
            rest = std.mem.trimStart(u8, rest[start + 2 ..], " ");
            const is_quoted = rest.len > 0 and (rest[0] == '"' or rest[0] == '`');
            const from = if (is_quoted) endOfQuote(rest) orelse 0 else 0;
            const end = std.mem.findPos(u8, rest, from, "}}") orelse
                return self.fail("It has braces without an end.", .{});
            const inner = std.mem.trimEnd(u8, rest[0..end], " ");
            rest = rest[end + 2 ..];
            if (is_quoted and from == inner.len) {
                try result.appendSlice(self.arena, inner[1 .. inner.len - 1]);
            } else {
                try result.appendSlice(self.arena, try self.valueOf(inner, place));
            }
        }
        try self.appendText(&result, rest, place);
        return result.items;
    }

    fn appendText(self: *Reader, result: *std.ArrayList(u8), text: Text, place: Place) !void {
        const own = if (place == .value)
            try std.mem.replaceOwned(u8, self.arena, text, "${", "\\${")
        else
            text;
        try result.appendSlice(self.arena, own);
    }

    /// What stands for `{{inner}}`.
    fn valueOf(self: *Reader, inner: Text, place: Place) TranslateError!Text {
        const pair: toml.Pair = withDefault(inner) orelse .{ inner, "" };
        const is_name = pair[0].len > 1 and pair[0][0] == '.' and isName(pair[0][1..]);
        const has_default = pair[0].ptr != inner.ptr or pair[0].len != inner.len;
        if (!has_default and !is_name) return self.fail("It uses {{{{{s}}}}}.", .{inner});
        const name = if (has_default) pair[0] else pair[0][1..];
        const Special = enum {
            TASK,
            CLI_ARGS,
            ALIAS,
            ARG,
            CHECKSUM,
            CLI_ARGS_LIST,
            CLI_FORCE,
            EXIT_CODE,
            ITEM,
            KEY,
            MATCH,
            ROOT_DIR,
            ROOT_TASKFILE,
            TASKFILE,
            TASKFILE_DIR,
            TASK_DIR,
            TASK_EXE,
            TASK_VERSION,
            TIMESTAMP,
            USER_WORKING_DIR,
        };
        if (std.meta.stringToEnum(Special, name)) |special| {
            if (special == .TASK) return self.task.name;
            if (special == .CLI_ARGS and place == .command and !has_default) return "$ZR_ARGS";
            return self.fail("It uses {{{{{s}}}}}.", .{inner});
        }
        for (self.params.items) |param| {
            if (std.mem.eql(u8, param.name, name)) return self.useParam(param, place);
        }
        if (self.own.get(name) orelse self.variables.get(name)) |definition| {
            const known = definition orelse
                return self.fail("It uses {{{{{s}}}}}, whose value zr cannot work out.", .{inner});
            const is_own = self.own.contains(name);
            return switch (known) {
                .default => |text| self.useParam(.{ .name = name, .default = text }, place),
                .command => |command| if (place == .fixed)
                    self.fail("It uses {{{{{s}}}}} where zr has no variables.", .{inner})
                else
                    self.useCommand(name, command),
                .mixed => |text| {
                    self.depth += 1;
                    defer self.depth -= 1;
                    // A variable may stand in its own value.
                    if (self.depth <= 20) return self.expand(text, place);
                    return self.fail("It uses {{{{.{s}}}}} without an end.", .{name});
                },
                .text => |text| if (is_own or place == .fixed) text else self.useText(name, text),
            };
        }
        if (has_default) return self.useParam(.{ .name = name, .default = pair[1] }, place);
        if (place == .value) return std.fmt.allocPrint(self.arena, "${{{s}}}", .{name});
        // It may be in the environment, or `task NAME=…` gives it.
        const default = try std.mem.concat(self.arena, u8, &.{ "$", name });
        return self.useParam(.{ .name = name, .default = default }, place);
    }

    fn useParam(self: *Reader, param: toml.Param, place: Place) TranslateError!Text {
        if (place == .fixed) {
            return self.fail("It uses {{{{.{s}}}}} where zr has no parameters.", .{param.name});
        }
        try self.addParam(param);
        return std.fmt.allocPrint(self.arena, "{{{{{s}}}}}", .{param.name});
    }

    fn useText(self: *Reader, name: Text, text: Text) Plan.Error!Text {
        try self.plan.vars.put(self.arena, name, .{ .text = text });
        return std.fmt.allocPrint(self.arena, "{{{{{s}}}}}", .{name});
    }

    fn useCommand(self: *Reader, name: Text, command: Text) TranslateError!Text {
        const place = try self.plan.vars.getOrPut(self.arena, name);
        if (!place.found_existing) place.value_ptr.* = .{ .command = command };
        const is_same = place.value_ptr.* == .command and
            std.mem.eql(u8, place.value_ptr.command, command);
        if (!is_same) return self.fail("It has another {s} than other tasks.", .{name});
        return std.fmt.allocPrint(self.arena, "{{{{{s}}}}}", .{name});
    }

    fn fail(self: *Reader, comptime format: Text, args: anytype) TranslateError {
        self.problem = try std.fmt.allocPrint(self.arena, format, args);
        return error.Untranslatable;
    }
};

/// Whether zr does the same for this setting of a task, or needs nothing for it.
fn isKnown(entry: Node.Entry) bool {
    const Known = enum {
        aliases,
        cmd,
        cmds,
        deps,
        desc,
        dir,
        dotenv,
        env,
        generates,
        ignore_error,
        interactive,
        internal,
        label,
        method,
        prefix,
        prompt,
        requires,
        run,
        silent,
        sources,
        summary,
        vars,
    };
    return std.meta.stringToEnum(Known, entry.key) != null;
}

fn isTrue(node: ?Node) bool {
    const value = node orelse return false;
    return value == .text and std.mem.eql(u8, value.text, "true");
}

fn firstLine(text: Text) Text {
    return text[0 .. std.mem.findScalar(u8, text, '\n') orelse text.len];
}

/// Whether `word` is in a text of `node`.
fn mentions(node: Node, word: Text) bool {
    switch (node) {
        .nothing => return false,
        .text => |text| return std.mem.find(u8, text, word) != null,
        .list => |items| for (items) |item| if (mentions(item, word)) return true,
        .table => |entries| for (entries) |entry| if (mentions(entry.value, word)) return true,
    }
    return false;
}

fn isName(text: Text) bool {
    for (text) |char| switch (char) {
        'A'...'Z', 'a'...'z', '0'...'9', '_' => {},
        else => return false,
    };
    return text.len > 0;
}

/// The place after the quote that ends the text at the start of `text`.
fn endOfQuote(text: Text) ?usize {
    return (std.mem.findScalarPos(u8, text, 1, text[0]) orelse return null) + 1;
}

/// The name and the text in `.NAME | default "text"` or `default "text" .NAME`.
fn withDefault(inner: Text) ?toml.Pair {
    const text = std.mem.trim(u8, inner, " ");
    const middle = std.mem.findScalar(u8, text, '|');
    const call = std.mem.trimStart(u8, text[if (middle) |at| at + 1 else 0..], " ");
    const given = std.mem.cutPrefix(u8, call, "default ") orelse return null;
    const value = std.mem.trimStart(u8, given, " ");
    if (value.len == 0 or (value[0] != '"' and value[0] != '`')) return null;
    const end = endOfQuote(value) orelse return null;
    const after = std.mem.trim(u8, value[end..], " ");
    const name = if (middle) |at| std.mem.trimEnd(u8, text[0..at], " ") else after;
    if (middle != null and after.len > 0) return null;
    if (name.len < 2 or name[0] != '.' or !isName(name[1..])) return null;
    return .{ name[1..], value[1 .. end - 1] };
}

test read {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var line: usize = 0;
    const plan = try read(arena.allocator(),
        \\version: '3'
        \\
        \\includes:
        \\  docker: ./docker
        \\
        \\dotenv: ['.env', '.env.{{.STAGE}}']
        \\
        \\vars:
        \\  STAGE: dev
        \\  OUT: 'out/{{.STAGE}}'
        \\  COMMIT:
        \\    sh: git rev-parse HEAD
        \\  LEVEL: '{{.LEVEL | default "3"}}'
        \\  OS: '{{OS}}'
        \\  LOG: '{{.OUT}}/{{.LEVEL}}.log'
        \\  LOOP: 'x{{.LOOP}}'
        \\  MANY: { map: { a: b } }
        \\
        \\env:
        \\  STAGE: '{{.STAGE}}'
        \\  WHO: { sh: whoami }
        \\
        \\tasks:
        \\  default: task --list
        \\
        \\  build:
        \\    desc: Builds it
        \\    aliases: [b]
        \\    deps: [clean, task: assets]
        \\    dir: '{{.OUT}}'
        \\    env:
        \\      STAGE: build ${X} {{.HOME}}
        \\    vars:
        \\      FLAGS: -s {{.STAGE}}
        \\    sources: ['src/**/*.go', exclude: src/x.go]
        \\    generates:
        \\      - '{{.OUT}}/app'
        \\    cmds:
        \\      - go build {{.FLAGS}} -X {{.COMMIT}} -O{{.LEVEL}} -o {{.OUT}} {{.CLI_ARGS}}
        \\      - cmd: rm x; rm y
        \\        ignore_error: true
        \\      - |
        \\        for f in *; do
        \\          echo $f {{.TASK}}
        \\        done
        \\
        \\  clean:
        \\    - rm -rf {{.OUT}}
        \\  assets:
        \\    internal: true
        \\    prompt: Sure?
        \\    cmds:
        \\      - task: clean
        \\      - docker ps --format '{{"{{"}}.ID{{"}}"}} {{`{{.Names}}`}}'
        \\  ci:
        \\    deps: [b]
        \\    cmds: [task: :clean, task: b]
        \\  release:
        \\    requires: { vars: [VERSION] }
        \\    cmd: ./release {{.VERSION}} {{default "main" .BRANCH}}
        \\  list: { cmds: ['go list {{.CLI_ARGS}}'], status: [test -f x] }
        \\  images: { deps: [docker:build] }
        \\  after: { cmds: [echo 1, task: clean] }
        \\  loop: { cmds: [{ for: [a, b], cmd: 'echo {{.ITEM}}' }] }
        \\  given: { cmds: [{ task: release, vars: { VERSION: 1 } }] }
        \\  where: echo {{.OS}}
        \\  upper: echo {{.OUT | upper}}
        \\  log: cat {{.LOG}} {{.LOG}}
        \\  endless: echo {{.LOOP}}
        \\  given_later: echo {{.TOKEN}}
        \\  many: echo {{.MANY}}
        \\  start:*: echo {{.MATCH}}
        \\
    , &line);
    var output: std.Io.Writer.Allocating = .init(arena.allocator());
    try plan.write("Taskfile.yml", &output.writer);
    try std.testing.expectEqualStrings(
        \\# Made from Taskfile.yml by `zr init`
        \\# Docs: https://github.com/yusa-imit/zr
        \\
        \\[vars]
        \\STAGE = "dev"
        \\WHO = { cmd = "whoami" }
        \\OUT = "out/dev"
        \\COMMIT = { cmd = "git rev-parse HEAD" }
        \\
        \\[tasks.default]
        \\env = { STAGE = "{{STAGE}}", WHO = "{{WHO}}" }
        \\env_file = [".env.dev", ".env"]
        \\cmd = "task --list"
        \\
        \\[tasks.build]
        \\description = "Builds it"
        \\aliases = ["b"]
        \\params = [{ name = "LEVEL", default = "3" }]
        \\deps = ["clean", "assets"]
        \\sources = ["src/**/*.go"]
        \\generates = ["out/dev/app"]
        \\env = { WHO = "{{WHO}}", STAGE = "build \\${X} ${HOME}" }
        \\env_file = [".env.dev", ".env"]
        \\cwd = "{{OUT}}"
        \\cmd = '''
        \\go build -s dev -X {{COMMIT}} -O{{LEVEL}} -o {{OUT}} $ZR_ARGS &&
        \\((rm x; rm y) || true) &&
        \\(for f in *; do
        \\  echo $f build
        \\done)
        \\'''
        \\
        \\[tasks.clean]
        \\env = { STAGE = "{{STAGE}}", WHO = "{{WHO}}" }
        \\env_file = [".env.dev", ".env"]
        \\cmd = "rm -rf {{OUT}}"
        \\
        \\[tasks.assets]
        \\internal = true
        \\confirm = "Sure?"
        \\deps_serial = ["clean"]
        \\env = { STAGE = "{{STAGE}}", WHO = "{{WHO}}" }
        \\env_file = [".env.dev", ".env"]
        \\cmd = "docker ps --format '{{.ID}} {{.Names}}'"
        \\
        \\[tasks.ci]
        \\deps_serial = ["build", "clean", "build"]
        \\
        \\[tasks.release]
        \\params = [{ name = "VERSION" }, { name = "BRANCH", default = "main" }]
        \\env = { STAGE = "{{STAGE}}", WHO = "{{WHO}}" }
        \\env_file = [".env.dev", ".env"]
        \\cmd = "./release {{VERSION}} {{BRANCH}}"
        \\
        \\# It has `status`.
        \\[tasks.list]
        \\cmd = "task list -- $ZR_ARGS"
        \\
        \\# It needs docker:build, which is not in this file.
        \\[tasks.images]
        \\cmd = "task images $ZR_ARGS"
        \\
        \\# It calls clean after another command.
        \\[tasks.after]
        \\cmd = "task after $ZR_ARGS"
        \\
        \\# It has a command with `for`.
        \\[tasks.loop]
        \\cmd = "task loop $ZR_ARGS"
        \\
        \\# It calls a task with `vars`.
        \\[tasks.given]
        \\cmd = "task given $ZR_ARGS"
        \\
        \\# It uses {{OS}}.
        \\[tasks.where]
        \\cmd = "task where $ZR_ARGS"
        \\
        \\# It uses {{.OUT | upper}}.
        \\[tasks.upper]
        \\cmd = "task upper $ZR_ARGS"
        \\
        \\[tasks.log]
        \\params = [{ name = "LEVEL", default = "3" }]
        \\env = { STAGE = "{{STAGE}}", WHO = "{{WHO}}" }
        \\env_file = [".env.dev", ".env"]
        \\cmd = "cat {{OUT}}/{{LEVEL}}.log {{OUT}}/{{LEVEL}}.log"
        \\
        \\# It uses {{.LOOP}} without an end.
        \\[tasks.endless]
        \\cmd = "task endless $ZR_ARGS"
        \\
        \\[tasks.given_later]
        \\params = [{ name = "TOKEN", default = "$TOKEN" }]
        \\env = { STAGE = "{{STAGE}}", WHO = "{{WHO}}" }
        \\env_file = [".env.dev", ".env"]
        \\cmd = "echo {{TOKEN}}"
        \\
        \\# It uses {{.MANY}}, whose value zr cannot work out.
        \\[tasks.many]
        \\cmd = "task many $ZR_ARGS"
        \\
        \\
    , output.written());
    const missing = [_]Text{
        "the tasks of `docker`, which are in another file",
        "the task `start:*`, which stands for any name",
    };
    try std.testing.expectEqualDeep(&missing, plan.missing.items);
}
