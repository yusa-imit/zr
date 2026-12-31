//! Reads a Makefile for `zr init --from-make`. What zr cannot say, such as a function of make,
//! stays with make: the task calls it.

const std = @import("std");
const Plan = @import("plan.zig");
const toml = @import("toml.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Text = []const u8;
const Texts = []const Text;

pub const FILES = [_]Text{ "GNUmakefile", "makefile", "Makefile" };

/// What `text` in `folder` becomes.
pub fn read(io: Io, arena: Allocator, folder: Io.Dir, text: Text) Plan.Error!Plan {
    var reader: Reader = .{
        .io = io,
        .arena = arena,
        .folder = folder,
        .plan = .{ .tool = "make", .arena = arena },
    };
    try reader.readLines(text);
    try reader.addVars();
    for (reader.rules.keys(), reader.rules.values()) |name, *rule| try reader.addTask(name, rule);
    return reader.plan;
}

const Rule = struct {
    needs: std.ArrayList(Text) = .empty,
    /// They have to be there first, but the target may be older.
    needs_first: std.ArrayList(Text) = .empty,
    commands: std.ArrayList(Text) = .empty,
    description: Text = "",
    /// Why zr cannot do it.
    problem: ?Text = null,
};

/// The value of a variable. Null if zr cannot work it out.
const Definition = ?Known;

const Known = union(enum) {
    /// As it stands in the file.
    text: Text,
    /// The output of this command is the value, as it stands in the file.
    shell: Text,
    /// The same, but for zr.
    command: Text,
    /// A text, as it stands in the file, with parts that are only known when a task runs.
    mixed: Text,
};

/// What make knows without a definition.
const built_in = [_][2]Text{
    .{ "AR", "ar" }, .{ "CC", "cc" }, .{ "CXX", "g++" }, .{ "MAKE", "make" }, .{ "RM", "rm -f" },
};

const TranslateError = error{ OutOfMemory, Untranslatable };

const Reader = struct {
    io: Io,
    arena: Allocator,
    folder: Io.Dir,
    plan: Plan,
    definitions: std.array_hash_map.String(Definition) = .empty,
    exported: std.ArrayList(Text) = .empty,
    rules: std.array_hash_map.String(Rule) = .empty,
    phony: std.array_hash_map.String(void) = .empty,
    /// The rules that the commands after them belong to.
    current: []const usize = &.{},
    /// How many `ifeq` and the like are open.
    condition_count: usize = 0,
    in_define: bool = false,
    /// The variables that a command needs.
    used: std.array_hash_map.String(void) = .empty,
    /// What `error.Untranslatable` is about.
    problem: Text = "",
    /// How many variables stand in each other at the moment.
    depth: usize = 0,

    fn readLines(self: *Reader, text: Text) Plan.Error!void {
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |first| {
            var line = std.mem.trimEnd(u8, first, "\r");
            while (std.mem.endsWith(u8, line, "\\")) {
                const next = std.mem.trimEnd(u8, lines.next() orelse "", "\r");
                line = try std.mem.concat(self.arena, u8, &.{ line, "\n", next });
            }
            if (std.mem.startsWith(u8, line, "\t") and self.current.len > 0) {
                try self.addCommand(line[1..]);
                continue;
            }
            var joined: std.ArrayList(u8) = .empty;
            var parts = std.mem.splitSequence(u8, line, "\\\n");
            while (parts.next()) |part| {
                if (joined.items.len > 0) try joined.append(self.arena, ' ');
                try joined.appendSlice(self.arena, std.mem.trim(u8, part, " \t"));
            }
            const trimmed = std.mem.trim(u8, joined.items, " \t");
            if (trimmed.len == 0 or trimmed[0] == '#') continue;
            if (!try self.readDirective(trimmed)) try self.readDefinitionOrRule(trimmed);
        }
    }

    fn addCommand(self: *Reader, line: Text) Plan.Error!void {
        const joined = try std.mem.replaceOwned(u8, self.arena, line, "\\\n\t", "\\\n");
        const command = std.mem.trim(u8, joined, " \t");
        if (command.len == 0 or command[0] == '#') return;
        for (self.current) |index| {
            try self.rules.values()[index].commands.append(self.arena, command);
        }
    }

    /// Returns false if `line` is no directive.
    fn readDirective(self: *Reader, line: Text) Plan.Error!bool {
        const end = std.mem.findAny(u8, line, " \t(") orelse line.len;
        const Directive = enum {
            ifeq,
            ifneq,
            ifdef,
            ifndef,
            @"else",
            endif,
            define,
            endef,
            include,
            sinclude,
            vpath,
            unexport,
        };
        const word = std.mem.trimStart(u8, line[0..end], "-");
        const directive = std.meta.stringToEnum(Directive, word) orelse return self.in_define;
        const rest = std.mem.trim(u8, line[end..], " \t");
        switch (directive) {
            .ifeq, .ifneq, .ifdef, .ifndef => self.condition_count += 1,
            .endif => self.condition_count -|= 1,
            .define => {
                self.in_define = true;
                const name = std.mem.trimEnd(u8, rest, "=: \t");
                try self.definitions.put(self.arena, name, null);
            },
            .endef => self.in_define = false,
            .include, .sinclude => try self.plan.addMissing("the rules in {s}", .{rest}),
            .@"else", .vpath, .unexport => {},
        }
        return true;
    }

    fn readDefinitionOrRule(self: *Reader, line: Text) Plan.Error!void {
        const colon = std.mem.findScalar(u8, line, ':') orelse line.len;
        const equals = std.mem.findScalar(u8, line, '=') orelse line.len;
        const is_definition = equals < colon or
            std.mem.startsWith(u8, line[colon..], ":=") or
            std.mem.startsWith(u8, line[colon..], "::=");
        self.current = if (is_definition) self.current else &.{};
        if (is_definition) return self.readDefinition(line, equals);
        if (colon < line.len) return self.readRule(line, colon);
        const word = "export ";
        if (!std.mem.startsWith(u8, line, word)) return;
        var names = std.mem.tokenizeAny(u8, line[word.len..], " \t");
        while (names.next()) |name| try self.exported.append(self.arena, name);
    }

    fn readDefinition(self: *Reader, line: Text, equals: usize) Plan.Error!void {
        var name = line[0..equals];
        const kind = if (name.len > 0) name[name.len - 1] else ' ';
        name = std.mem.trim(u8, std.mem.trimEnd(u8, name, ":?+!"), " \t");
        for ([_]Text{ "override ", "export " }) |word| {
            const rest = std.mem.cutPrefix(u8, name, word) orelse continue;
            name = std.mem.trim(u8, rest, " \t");
            if (word[0] == 'e') try self.exported.append(self.arena, name);
        }
        const comment = std.mem.find(u8, line, " #") orelse line.len;
        const value = std.mem.trim(u8, line[equals + 1 .. @max(comment, equals + 1)], " \t");
        const place = try self.definitions.getOrPut(self.arena, name);
        const old: Definition = if (place.found_existing) place.value_ptr.* else null;
        place.value_ptr.* = if (self.condition_count > 0) null else switch (kind) {
            '!' => .{ .shell = value },
            '+' => if (!place.found_existing) .{ .text = value } else more: {
                const before = old orelse break :more null;
                if (before != .text) break :more null;
                const parts = [_]Text{ before.text, " ", value };
                break :more .{ .text = try std.mem.concat(self.arena, u8, &parts) };
            },
            '?' => command: {
                // The environment comes first.
                const shell = "printf %s \"${{{s}:-{s}}}\"";
                if (std.mem.findAny(u8, value, "$\"\\`}") != null) break :command null;
                const text = try std.fmt.allocPrint(self.arena, shell, .{ name, value });
                break :command .{ .command = text };
            },
            else => .{ .text = value },
        };
    }

    fn readRule(self: *Reader, line: Text, colon: usize) Plan.Error!void {
        const names = self.expand(line[0..colon], null) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.Untranslatable => {
                return self.plan.addMissing("the rule \"{s}\": {s}", .{ line, self.problem });
            },
        };
        const is_double = std.mem.startsWith(u8, line[colon..], "::");
        var rest = line[colon + @as(usize, if (is_double) 2 else 1) ..];
        var indexes: std.ArrayList(usize) = .empty;
        const help = std.mem.find(u8, rest, "##");
        const description = if (help) |start| std.mem.trim(u8, rest[start + 2 ..], " \t") else "";
        rest = rest[0 .. std.mem.findScalar(u8, rest, '#') orelse rest.len];
        const semicolon = std.mem.findScalar(u8, rest, ';') orelse rest.len;
        const own_needs = rest[0..semicolon];

        if (std.mem.findScalar(u8, names, '%') != null) {
            return self.plan.addMissing("the rule \"{s}\", which stands for many files", .{line});
        }
        var each = std.mem.tokenizeAny(u8, names, " \t");
        while (each.next()) |name| {
            if (std.mem.eql(u8, name, ".PHONY")) try self.addPhony(own_needs);
            const is_special = name.len > 1 and name[0] == '.' and std.ascii.isUpper(name[1]);
            if (is_special) return;
            const place = try self.rules.getOrPut(self.arena, name);
            if (!place.found_existing) place.value_ptr.* = .{};
            const rule = place.value_ptr;
            if (description.len > 0) rule.description = description;
            if (is_double) rule.problem = "It has a double colon.";
            if (self.condition_count > 0) rule.problem = "It stands in a condition.";
            if (std.mem.findScalar(u8, own_needs, '=') != null) {
                rule.problem = "It has a variable of its own.";
            } else if (self.expand(own_needs, null)) |needs| {
                const bar = std.mem.findScalar(u8, needs, '|') orelse needs.len;
                var words = std.mem.tokenizeAny(u8, needs[0..bar], " \t");
                while (words.next()) |word| try rule.needs.append(self.arena, word);
                words = std.mem.tokenizeAny(u8, needs[bar..], " \t|");
                while (words.next()) |word| try rule.needs_first.append(self.arena, word);
            } else |err| switch (err) {
                error.OutOfMemory => |e| return e,
                error.Untranslatable => rule.problem = self.problem,
            }
            try indexes.append(self.arena, place.index);
        }
        self.current = indexes.items;
        if (semicolon < rest.len) try self.addCommand(rest[semicolon + 1 ..]);
    }

    fn addPhony(self: *Reader, names: Text) Plan.Error!void {
        const text = self.expand(names, null) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.Untranslatable => return,
        };
        var each = std.mem.tokenizeAny(u8, text, " \t");
        while (each.next()) |name| try self.phony.put(self.arena, name, {});
    }

    /// Works out the variables that the tasks need.
    fn addVars(self: *Reader) Plan.Error!void {
        for (self.definitions.keys(), self.definitions.values()) |name, *definition| {
            const given = definition.* orelse continue;
            definition.* = self.valueOf(given) catch |err| switch (err) {
                error.OutOfMemory => |e| return e,
                error.Untranslatable => if (given == .text) .{ .mixed = given.text } else null,
            };
            if (!std.mem.eql(u8, name, "SHELL")) continue;
            const shell = if (definition.*.? == .text) definition.*.?.text else "another shell";
            if (std.mem.eql(u8, shell, "/bin/sh")) continue;
            try self.plan.addMissing("SHELL: the commands ran in {s}, and zr has sh", .{shell});
        }
    }

    fn valueOf(self: *Reader, definition: Known) TranslateError!Known {
        const command = switch (definition) {
            .command, .mixed => return definition,
            .shell => |command| command,
            .text => |text| command: {
                const start = "$(shell ";
                const is_command = std.mem.startsWith(u8, text, start) and
                    endOf(text, 1) == text.len - 1;
                if (!is_command) return .{ .text = try self.expand(text, null) };
                break :command text[start.len .. text.len - 1];
            },
        };
        return .{ .command = try self.expand(command, null) };
    }

    fn addTask(self: *Reader, name: Text, rule: *const Rule) Plan.Error!void {
        const task = self.taskOf(name, rule) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.Untranslatable => {
                const known: toml.Task = .{ .name = name, .description = rule.description };
                return self.plan.addCall(known, self.problem, "");
            },
        };
        try self.plan.tasks.append(self.arena, task);
    }

    fn taskOf(self: *Reader, name: Text, rule: *const Rule) TranslateError!toml.Task {
        if (rule.problem) |problem| {
            self.problem = problem;
            return error.Untranslatable;
        }
        var task: toml.Task = .{ .name = name, .description = rule.description };
        var deps: std.ArrayList(Text) = .empty;
        var files: std.ArrayList(Text) = .empty;
        var is_ordered = false;
        const lists = [_]Texts{ rule.needs.items, rule.needs_first.items };
        const all = try std.mem.concat(self.arena, Text, &lists);
        for (all, 0..) |need, index| {
            const is_file = !self.phony.contains(need);
            if (is_file and index < rule.needs.items.len) try files.append(self.arena, need);
            if (self.rules.contains(need)) {
                try deps.append(self.arena, need);
                is_ordered = is_ordered or !is_file;
            } else if (is_file and std.mem.findScalar(u8, need, '*') == null) {
                self.folder.access(self.io, need, .{}) catch {
                    return self.fail("It needs {s}, which is no file and has no rule.", .{need});
                };
            }
        }
        // make goes through them one by one, and `rebuild: clean build` counts on that.
        const is_serial = is_ordered and deps.items.len > 1;
        if (is_serial) task.deps_serial = deps.items else task.deps = deps.items;

        var lines: std.ArrayList(Text) = .empty;
        for (rule.commands.items) |text| {
            const command = std.mem.trimStart(u8, text, "@-+ \t");
            const may_fail = std.mem.findScalar(u8, text[0 .. text.len - command.len], '-') != null;
            const own = try self.expand(command, .{ .name = name, .needs = rule.needs.items });
            const line = if (may_fail) try Plan.ignoreFailure(self.arena, own) else own;
            try lines.append(self.arena, line);
        }
        if (lines.items.len == 0) return task;
        task.cmd = try Plan.join(self.arena, lines.items);
        task.env = try self.exportedPairs();
        const is_path = std.mem.findAny(u8, name, "/.") != null;
        if (!self.phony.contains(name) and (files.items.len > 0 or is_path)) {
            task.sources = files.items;
            task.generates = try self.arena.dupe(Text, &.{name});
        }
        return task;
    }

    fn exportedPairs(self: *Reader) TranslateError![]const toml.Pair {
        const pairs = try self.arena.alloc(toml.Pair, self.exported.items.len);
        for (pairs, self.exported.items) |*pair, name| {
            pair.* = .{ name, try self.valueInCommand(name, .{ .name = "", .needs = &.{} }) };
        }
        return pairs;
    }

    fn fail(self: *Reader, comptime format: Text, args: anytype) TranslateError {
        self.problem = try std.fmt.allocPrint(self.arena, format, args);
        return error.Untranslatable;
    }

    const Target = struct { name: Text, needs: Texts };

    /// `text` without the `$` of make. In a command of `target`, zr or the shell puts in the values
    /// of the variables, and elsewhere they are put in here.
    fn expand(self: *Reader, text: Text, target: ?Target) TranslateError!Text {
        var result: std.ArrayList(u8) = .empty;
        var rest = text;
        while (std.mem.findScalar(u8, rest, '$')) |start| {
            try result.appendSlice(self.arena, rest[0..start]);
            if (start + 1 == rest.len) return self.fail("It has a $ at its end.", .{});
            const has_sign = rest[start + 1] == '(' or rest[start + 1] == '{';
            const end = if (has_sign) endOf(rest, start + 1) orelse
                return self.fail("It has a parenthesis without an end.", .{}) else start + 1;
            const name = if (has_sign) rest[start + 2 .. end] else rest[start + 1 .. end + 1];
            try result.appendSlice(self.arena, try self.expandName(name, target));
            rest = rest[end + 1 ..];
        }
        try result.appendSlice(self.arena, rest);
        return result.items;
    }

    fn expandName(self: *Reader, name: Text, target: ?Target) TranslateError!Text {
        if (std.mem.eql(u8, name, "$")) return "$";
        if (std.mem.cutPrefix(u8, name, "shell ")) |command| if (target != null) {
            const parts = [_]Text{ "$(", try self.expand(command, target), ")" };
            return std.mem.concat(self.arena, u8, &parts);
        };
        if (target) |own| {
            const Automatic = enum { @"@", @"<", @"^", @"@D", @"@F" };
            if (std.meta.stringToEnum(Automatic, name)) |automatic| return switch (automatic) {
                .@"@" => own.name,
                .@"<" => if (own.needs.len > 0) own.needs[0] else "",
                .@"^" => std.mem.join(self.arena, " ", own.needs),
                .@"@D" => std.fs.path.dirname(own.name) orelse ".",
                .@"@F" => std.fs.path.basename(own.name),
            };
        }
        for (name) |char| switch (char) {
            'A'...'Z', 'a'...'z', '0'...'9', '_', '-', '.' => {},
            else => {
                const end = std.mem.findAny(u8, name, " ,") orelse name.len;
                const dots = if (end < name.len) " …" else "";
                return self.fail("It uses $({s}{s}).", .{ name[0..end], dots });
            },
        };
        if (target) |own| return self.valueInCommand(name, own);
        // One that is nowhere is empty.
        const definition = self.definitions.get(name) orelse return builtIn(name) orelse "";
        if (definition == null) return self.failUnknown(name);
        return switch (definition.?) {
            .text, .mixed => |text| self.expandValue(name, text, null),
            .shell, .command => self.failUnknown(name),
        };
    }

    fn expandValue(self: *Reader, name: Text, value: Text, target: ?Target) TranslateError!Text {
        self.depth += 1;
        defer self.depth -= 1;
        // A variable may stand in its own value.
        if (self.depth > 20) return self.failUnknown(name);
        return self.expand(value, target);
    }

    fn valueInCommand(self: *Reader, name: Text, target: Target) TranslateError!Text {
        const definition = self.definitions.get(name) orelse {
            // The shell knows it if it is in the environment.
            return builtIn(name) orelse std.fmt.allocPrint(self.arena, "${{{s}}}", .{name});
        };
        if (definition == null) return self.failUnknown(name);
        const value: toml.Var = switch (definition.?) {
            .mixed => |text| return self.expandValue(name, text, target),
            .text => |text| .{ .text = text },
            .shell, .command => |command| .{ .command = command },
        };
        try self.plan.vars.put(self.arena, name, value);
        return std.fmt.allocPrint(self.arena, "{{{{{s}}}}}", .{name});
    }

    fn failUnknown(self: *Reader, name: Text) TranslateError {
        return self.fail("It uses $({s}), whose value zr cannot work out.", .{name});
    }
};

fn builtIn(name: Text) ?Text {
    for (built_in) |pair| if (std.mem.eql(u8, pair[0], name)) return pair[1];
    return null;
}

/// Where the parenthesis at `start` ends.
fn endOf(text: Text, start: usize) ?usize {
    const close: u8 = if (text[start] == '(') ')' else '}';
    var depth: usize = 0;
    for (text[start..], start..) |char, index| {
        if (char == text[start]) depth += 1;
        if (char == close) depth -= 1;
        if (depth == 0) return index;
    }
    return null;
}

test read {
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "main.c", .data = "" });
    // `> ` stands for a tab, which cannot be in a text of Zig.
    const text = try std.mem.replaceOwned(u8, arena.allocator(),
        \\CC := gcc
        \\DIR = out
        \\APP = $(DIR)/app
        \\CFLAGS = \
        \\  -Wall
        \\CFLAGS += -I$(DIR)
        \\SRC = $(wildcard *.c)
        \\NOW = $(shell date +%s)
        \\MODE ?= debug
        \\LOG = $(DIR)/$(MODE)/$(@F).log
        \\LOOP = x$(LOOP)
        \\export LEVEL = 3
        \\SHELL := /bin/bash
        \\
        \\.PHONY: all clean test \
        \\  list hook
        \\all: $(APP) $(MORE) ## Builds all
        \\
        \\$(APP): main.o | $(DIR)
        \\> $(CC) -o $@ main.o # link
        \\> @echo "$(MODE) $$HOME ${USER} $(NOW)"
        \\
        \\main.o: main.c
        \\> $(CC) $(CFLAGS) -c $< -o $(@F) > $(LOG)
        \\
        \\out:
        \\> mkdir -p $@
        \\
        \\%.o: %.c
        \\> $(CC) -c $<
        \\
        \\clean:
        \\> -rm -r out
        \\> cd . && rm -f \
        \\>   *.o
        \\rebuild: clean all hook
        \\list: ; @echo $(SRC)
        \\loop: ; $(LOOP)
        \\lib: foo.o
        \\> ar x
        \\ifdef DEBUG
        \\test: all
        \\> ./test
        \\endif
        \\include more.mk
        \\
    , "\n> ", "\n\t");
    const plan = try read(io, arena.allocator(), tmp.dir, text);
    var output: std.Io.Writer.Allocating = .init(arena.allocator());
    try plan.write("Makefile", &output.writer);
    try std.testing.expectEqualStrings(
        \\# Made from Makefile by `zr init`
        \\# Docs: https://github.com/yusa-imit/zr
        \\
        \\[vars]
        \\CC = "gcc"
        \\MODE = { cmd = "printf %s \"${MODE:-debug}\"" }
        \\NOW = { cmd = "date +%s" }
        \\LEVEL = "3"
        \\CFLAGS = "-Wall -Iout"
        \\DIR = "out"
        \\
        \\[tasks.all]
        \\description = "Builds all"
        \\deps = ["out/app"]
        \\
        \\[tasks."out/app"]
        \\deps = ["main.o", "out"]
        \\sources = ["main.o"]
        \\generates = ["out/app"]
        \\env = { LEVEL = "{{LEVEL}}" }
        \\cmd = '''
        \\({{CC}} -o out/app main.o # link
        \\) &&
        \\echo "{{MODE}} $HOME ${USER} {{NOW}}"
        \\'''
        \\
        \\[tasks."main.o"]
        \\sources = ["main.c"]
        \\generates = ["main.o"]
        \\env = { LEVEL = "{{LEVEL}}" }
        \\cmd = "{{CC}} {{CFLAGS}} -c main.c -o main.o > {{DIR}}/{{MODE}}/main.o.log"
        \\
        \\[tasks.out]
        \\env = { LEVEL = "{{LEVEL}}" }
        \\cmd = "mkdir -p out"
        \\
        \\[tasks.clean]
        \\env = { LEVEL = "{{LEVEL}}" }
        \\cmd = '''
        \\(rm -r out || true) &&
        \\(cd . && rm -f \
        \\  *.o)
        \\'''
        \\
        \\[tasks.rebuild]
        \\deps_serial = ["clean", "all"]
        \\
        \\# It uses $(wildcard …).
        \\[tasks.list]
        \\cmd = "make list"
        \\
        \\# It uses $(LOOP), whose value zr cannot work out.
        \\[tasks.loop]
        \\cmd = "make loop"
        \\
        \\# It needs foo.o, which is no file and has no rule.
        \\[tasks.lib]
        \\cmd = "make lib"
        \\
        \\# It stands in a condition.
        \\[tasks.test]
        \\cmd = "make test"
        \\
        \\
    , output.written());
    const missing = [_]Text{
        "the rule \"%.o: %.c\", which stands for many files",
        "the rules in more.mk",
        "SHELL: the commands ran in /bin/bash, and zr has sh",
    };
    try std.testing.expectEqualDeep(&missing, plan.missing.items);
}
