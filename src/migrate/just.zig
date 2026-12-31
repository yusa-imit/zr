//! Reads a justfile for `zr init --from-just`. What zr cannot say, such as a function of just,
//! stays with just: the task calls it.

const std = @import("std");
const Plan = @import("plan.zig");
const toml = @import("toml.zig");

const Allocator = std.mem.Allocator;
const Text = []const u8;

pub const FILES = [_]Text{ "justfile", "Justfile", ".justfile" };

/// What `text` becomes.
pub fn read(arena: Allocator, text: Text) Plan.Error!Plan {
    var reader: Reader = .{ .arena = arena, .plan = .{ .tool = "just", .arena = arena } };
    try reader.readLines(text);
    for (reader.recipes.keys(), reader.recipes.values()) |name, *recipe| {
        var aliases: std.ArrayList(Text) = .empty;
        for (reader.aliases.items) |alias| {
            if (std.mem.eql(u8, alias[1], name)) try aliases.append(arena, alias[0]);
        }
        recipe.task.aliases = aliases.items;
        try reader.addTask(recipe);
    }
    return reader.plan;
}

const Recipe = struct {
    task: toml.Task,
    lines: std.ArrayList(Text) = .empty,
    /// Why zr cannot do it.
    problem: ?Text = null,
    /// Whether its parameters are not those of `task`.
    has_other_params: bool = false,
};

const TranslateError = error{ OutOfMemory, Untranslatable };

const Reader = struct {
    arena: Allocator,
    plan: Plan,
    /// Null stands for a value that zr cannot work out.
    variables: std.array_hash_map.String(?toml.Var) = .empty,
    exported: std.ArrayList(Text) = .empty,
    exports_all: bool = false,
    recipes: std.array_hash_map.String(Recipe) = .empty,
    /// Each with the recipe that it stands for.
    aliases: std.ArrayList(toml.Pair) = .empty,
    /// The comment and the attributes before a recipe.
    comment: Text = "",
    attributes: std.ArrayList(Text) = .empty,
    /// What `error.Untranslatable` is about.
    problem: Text = "",

    fn readLines(self: *Reader, text: Text) Plan.Error!void {
        var current: ?usize = null;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |first| {
            var line = std.mem.trimEnd(u8, first, " \t\r");
            while (std.mem.endsWith(u8, line, "\\")) {
                const next = std.mem.trim(u8, lines.next() orelse "", " \t\r");
                line = try std.mem.concat(self.arena, u8, &.{ line, "\n  ", next });
            }
            if (line.len == 0) {
                self.comment = "";
            } else if (line[0] == ' ' or line[0] == '\t') {
                const command = std.mem.trimStart(u8, line, " \t");
                const recipe = &self.recipes.values()[current orelse continue];
                try recipe.lines.append(self.arena, command);
            } else if (line[0] == '#') {
                current = null;
                self.comment = std.mem.trim(u8, line, "# \t");
            } else if (line[0] == '[') {
                current = null;
                try self.attributes.append(self.arena, std.mem.trim(u8, line, "[] \t"));
            } else {
                current = if (try self.readStatement(line)) null else try self.readHeader(line);
                self.comment = "";
                self.attributes = .empty;
            }
        }
    }

    /// `set`, `alias`, `import`, `mod` and variables. Returns false for anything else.
    fn readStatement(self: *Reader, line: Text) Plan.Error!bool {
        var words = std.mem.tokenizeAny(u8, line, " \t");
        const word = std.mem.trimEnd(u8, words.next().?, "?");
        const Word = enum { set, import, mod, alias, @"export" };
        const known = std.meta.stringToEnum(Word, word);
        const assignment = std.mem.find(u8, line, ":=");
        if (known == .set) {
            try self.readSetting(std.mem.trim(u8, line[word.len..], " \t"));
        } else if (assignment) |start| {
            const value = line[start + 2 ..];
            var name = std.mem.trim(u8, line[0..start], " \t");
            if (known != null) name = std.mem.trim(u8, name[word.len..], " \t");
            if (known == .alias) {
                const recipe = std.mem.trim(u8, value, " \t");
                try self.aliases.append(self.arena, .{ name, recipe });
                return true;
            }
            if (known == .@"export") try self.exported.append(self.arena, name);
            try self.variables.put(self.arena, name, try self.valueOf(value));
        } else if (known == .import or known == .mod) {
            try self.plan.addMissing("the recipes of `{s}`", .{line});
        } else return false;
        return true;
    }

    fn readSetting(self: *Reader, text: Text) Plan.Error!void {
        const end = std.mem.findAny(u8, text, " \t:") orelse text.len;
        const Setting = enum {
            shell,
            @"export",
            @"dotenv-filename",
            @"dotenv-path",
            @"positional-arguments",
            @"working-directory",
        };
        switch (std.meta.stringToEnum(Setting, text[0..end]) orelse return) {
            .shell => {
                const format = "the setting `{s}`: zr runs all commands with sh";
                try self.plan.addMissing(format, .{text});
            },
            .@"export" => self.exports_all = true,
            else => try self.plan.addMissing("the setting `{s}`", .{text}),
        }
    }

    /// The value of an expression, or null if there is more in it than texts and variables.
    fn valueOf(self: *Reader, expression: Text) Plan.Error!?toml.Var {
        var result: std.ArrayList(u8) = .empty;
        var rest = std.mem.trim(u8, expression, " \t");
        while (rest.len > 0) {
            var end: usize = 0;
            if (rest[0] == '\'' or rest[0] == '"' or rest[0] == '`') {
                end = std.mem.findScalarPos(u8, rest, 1, rest[0]) orelse return null;
                const text = rest[1..end];
                const is_long = text.len == 0 and rest.len > end + 1 and rest[end + 1] == rest[0];
                if (is_long) return null;
                if (rest[0] == '"' and std.mem.findScalar(u8, text, '\\') != null) return null;
                end += 1;
                if (rest[0] == '`') {
                    const is_alone = result.items.len == 0 and isEnd(rest[end..]);
                    return if (is_alone) .{ .command = text } else null;
                }
                try result.appendSlice(self.arena, text);
            } else {
                end = lengthOfName(rest);
                const variable = self.variables.get(rest[0..end]) orelse return null;
                const value = variable orelse return null;
                if (value != .text) return null;
                try result.appendSlice(self.arena, value.text);
            }
            if (isEnd(rest[end..])) return .{ .text = result.items };
            rest = std.mem.trimStart(u8, rest[end..], " \t");
            if (rest[0] != '/' and rest[0] != '+') return null;
            if (rest[0] == '/') try result.append(self.arena, '/');
            rest = std.mem.trimStart(u8, rest[1..], " \t");
        }
        return null;
    }

    /// The first line of a recipe. Returns the place of the recipe, or null if it is known already.
    fn readHeader(self: *Reader, line: Text) Plan.Error!?usize {
        const header = std.mem.trimStart(u8, line, "@");
        const name = header[0..lengthOfName(header)];
        if (name.len == 0) {
            try self.plan.addMissing("the line `{s}`", .{line});
            return null;
        }
        const place = try self.recipes.getOrPut(self.arena, name);
        if (place.found_existing) {
            place.value_ptr.problem = "There are several of this name.";
            return null;
        }
        place.value_ptr.* = .{ .task = .{ .name = name, .description = self.comment } };
        const recipe = place.value_ptr;
        recipe.task.internal = name[0] == '_';
        for (self.attributes.items) |list| try self.readAttributes(recipe, list);
        const rest = try self.readParams(recipe, header[name.len..]);
        const comment = std.mem.findScalar(u8, rest, '#') orelse rest.len;
        if (std.mem.findAny(u8, rest[0..comment], "(&") != null) {
            recipe.problem = "One that it needs gets values, or runs after it.";
        }
        var needs: std.ArrayList(Text) = .empty;
        var words = std.mem.tokenizeAny(u8, rest[0..comment], " \t");
        while (words.next()) |word| try needs.append(self.arena, word);
        recipe.task.deps_serial = needs.items;
        return place.index;
    }

    fn readAttributes(self: *Reader, recipe: *Recipe, list: Text) Plan.Error!void {
        const end = std.mem.findAny(u8, list, "(:") orelse list.len;
        const value = std.mem.trim(u8, list[end..], "(): \t");
        const Attribute = enum { private, confirm, doc, group, @"no-exit-message" };
        // One with a value stands alone.
        var names = std.mem.tokenizeAny(u8, list[0..end], ", \t");
        while (names.next()) |name| switch (std.meta.stringToEnum(Attribute, name) orelse {
            recipe.problem = try std.fmt.allocPrint(self.arena, "It has [{s}].", .{name});
            continue;
        }) {
            .private => recipe.task.internal = true,
            .confirm => {
                const question = std.mem.trim(u8, value, "'\"");
                recipe.task.confirm = if (question.len > 0) question else "Run this task?";
            },
            .doc => recipe.task.description = std.mem.trim(u8, value, "'\""),
            .group, .@"no-exit-message" => {},
        };
    }

    /// Reads the parameters at the start of `text`, and returns what comes after the colon.
    fn readParams(self: *Reader, recipe: *Recipe, text: Text) Plan.Error!Text {
        var params: std.ArrayList(toml.Param) = .empty;
        var rest = std.mem.trimStart(u8, text, " \t");
        while (rest.len > 0 and rest[0] != ':') {
            const is_other = rest[0] == '$' or rest[0] == '+' or rest[0] == '*';
            if (is_other) rest = rest[1..];
            const name = rest[0..lengthOfName(rest)];
            rest = rest[name.len..];
            var default: ?Text = null;
            var is_known = name.len > 0 and !is_other;
            if (rest.len > 0 and rest[0] == '=') {
                const end = endOfValue(rest[1..]) + 1;
                const value = try self.valueOf(rest[1..end]);
                is_known = is_known and value != null and value.? == .text;
                if (is_known) default = value.?.text;
                rest = rest[end..];
            }
            if (!is_known) {
                recipe.problem = "It has a parameter that zr does not have.";
                recipe.has_other_params = true;
                if (name.len == 0) return "";
            }
            try params.append(self.arena, .{ .name = name, .default = default });
            rest = std.mem.trimStart(u8, rest, " \t");
        }
        if (!recipe.has_other_params) recipe.task.params = params.items;
        return if (rest.len > 0) rest[1..] else "";
    }

    fn addTask(self: *Reader, recipe: *Recipe) Plan.Error!void {
        self.translate(recipe) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.Untranslatable => {
                var words: std.ArrayList(u8) = .empty;
                if (recipe.has_other_params) try words.appendSlice(self.arena, " $ZR_ARGS");
                for (recipe.task.params) |param| {
                    try words.print(self.arena, " \"{{{{{s}}}}}\"", .{param.name});
                }
                return self.plan.addCall(recipe.task, self.problem, words.items);
            },
        };
        try self.plan.tasks.append(self.arena, recipe.task);
    }

    fn translate(self: *Reader, recipe: *Recipe) TranslateError!void {
        if (recipe.problem) |problem| return self.fail("{s}", .{problem});
        var lines: std.ArrayList(Text) = .empty;
        for (recipe.lines.items, 0..) |text, index| {
            if (index == 0 and std.mem.startsWith(u8, text, "#!")) {
                return self.fail("It is a script.", .{});
            }
            if (text[0] == '#') continue;
            const command = std.mem.trimStart(u8, text, "@-");
            const may_fail = std.mem.findScalar(u8, text[0 .. text.len - command.len], '-') != null;
            const own = try self.interpolate(command, recipe.task.params);
            const line = if (may_fail) try Plan.ignoreFailure(self.arena, own) else own;
            try lines.append(self.arena, line);
        }
        if (lines.items.len == 0) return;
        recipe.task.cmd = try Plan.join(self.arena, lines.items);
        const names = if (self.exports_all) self.variables.keys() else self.exported.items;
        const env = try self.arena.alloc(toml.Pair, names.len);
        for (env, names) |*pair, name| pair.* = .{ name, try self.useVariable(name) };
        recipe.task.env = env;
    }

    /// `text` with the names of zr in place of `{{ name }}`.
    fn interpolate(self: *Reader, text: Text, params: []const toml.Param) TranslateError!Text {
        var result: std.ArrayList(u8) = .empty;
        var rest = text;
        while (std.mem.find(u8, rest, "{{")) |start| {
            try result.appendSlice(self.arena, rest[0..start]);
            rest = rest[start + 2 ..];
            if (std.mem.startsWith(u8, rest, "{{")) {
                // Four of them stand for two.
                try result.appendSlice(self.arena, "{{");
                rest = rest[2..];
                continue;
            }
            const end = std.mem.find(u8, rest, "}}") orelse
                return self.fail("It has braces without an end.", .{});
            const name = std.mem.trim(u8, rest[0..end], " \t");
            rest = rest[end + 2 ..];
            const is_param = for (params) |param| {
                if (std.mem.eql(u8, param.name, name)) break true;
            } else false;
            const value = if (is_param)
                try std.fmt.allocPrint(self.arena, "{{{{{s}}}}}", .{name})
            else
                try self.useVariable(name);
            try result.appendSlice(self.arena, value);
        }
        try result.appendSlice(self.arena, rest);
        return result.items;
    }

    fn useVariable(self: *Reader, name: Text) TranslateError!Text {
        const variable = self.variables.get(name) orelse
            return self.fail("It uses {{{{{s}}}}}.", .{name});
        const value = variable orelse
            return self.fail("It uses {{{{{s}}}}}, whose value zr cannot work out.", .{name});
        try self.plan.vars.put(self.arena, name, value);
        return std.fmt.allocPrint(self.arena, "{{{{{s}}}}}", .{name});
    }

    fn fail(self: *Reader, comptime format: Text, args: anytype) TranslateError {
        self.problem = try std.fmt.allocPrint(self.arena, format, args);
        return error.Untranslatable;
    }
};

fn lengthOfName(text: Text) usize {
    for (text, 0..) |char, index| switch (char) {
        'A'...'Z', 'a'...'z', '0'...'9', '_', '-' => {},
        else => return index,
    };
    return text.len;
}

/// Where the default of a parameter ends: at a space or a colon that is not between quotes.
fn endOfValue(text: Text) usize {
    var quote: ?u8 = null;
    for (text, 0..) |char, index| {
        if (quote) |open| {
            if (char == open) quote = null;
        } else switch (char) {
            '\'', '"', '`' => quote = char,
            ' ', '\t', ':' => return index,
            else => {},
        }
    }
    return text.len;
}

/// Whether nothing but a comment is left.
fn isEnd(text: Text) bool {
    const rest = std.mem.trimStart(u8, text, " \t");
    return rest.len == 0 or rest[0] == '#';
}

test read {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const plan = try read(arena.allocator(),
        \\set shell := ["bash", "-uc"]
        \\set dotenv-load
        \\version := "1.2"
        \\out := 'out' / "v" + version # where it goes
        \\commit := `git rev-parse HEAD`
        \\home := env_var('HOME')
        \\export LEVEL := "3"
        \\alias b := build
        \\import 'more.just'
        \\
        \\# Not about a recipe
        \\
        \\# Builds it
        \\@build target="all" mode='fast one': clean _prepare # not this
        \\    # a comment
        \\    echo {{target}} {{ mode }} {{version}} $HOME
        \\    -rm {{out}}/x
        \\    cd {{out}} && \
        \\        make {{commit}}
        \\
        \\clean:
        \\    rm -rf {{out}}
        \\
        \\_prepare:
        \\
        \\[confirm("Really?")]
        \\[private, no-exit-message]
        \\drop: (build "x")
        \\  echo drop
        \\
        \\[group('all')]
        \\test +names: build
        \\    ./test {{names}}
        \\
        \\show who=home:
        \\    echo {{who}}
        \\
        \\where:
        \\    echo {{home}} {{arch()}}
        \\script a:
        \\    #!/usr/bin/env python3
        \\    print(1)
        \\format:
        \\    docker ps --format '{{{{.ID}}'
        \\
    );
    var output: std.Io.Writer.Allocating = .init(arena.allocator());
    try plan.write("justfile", &output.writer);
    try std.testing.expectEqualStrings(
        \\# Made from justfile by `zr init`
        \\# Docs: https://github.com/yusa-imit/zr
        \\
        \\[vars]
        \\version = "1.2"
        \\out = "out/v1.2"
        \\commit = { cmd = "git rev-parse HEAD" }
        \\LEVEL = "3"
        \\
        \\[tasks.build]
        \\description = "Builds it"
        \\aliases = ["b"]
        \\params = [{ name = "target", default = "all" }, { name = "mode", default = "fast one" }]
        \\deps_serial = ["clean", "_prepare"]
        \\env = { LEVEL = "{{LEVEL}}" }
        \\cmd = '''
        \\echo {{target}} {{mode}} {{version}} $HOME &&
        \\(rm {{out}}/x || true) &&
        \\(cd {{out}} && \
        \\  make {{commit}})
        \\'''
        \\
        \\[tasks.clean]
        \\env = { LEVEL = "{{LEVEL}}" }
        \\cmd = "rm -rf {{out}}"
        \\
        \\[tasks._prepare]
        \\internal = true
        \\cmd = "true"
        \\
        \\# One that it needs gets values, or runs after it.
        \\[tasks.drop]
        \\internal = true
        \\cmd = "just drop"
        \\
        \\# It has a parameter that zr does not have.
        \\[tasks.test]
        \\cmd = "just test $ZR_ARGS"
        \\
        \\# It has a parameter that zr does not have.
        \\[tasks.show]
        \\cmd = "just show $ZR_ARGS"
        \\
        \\# It uses {{home}}, whose value zr cannot work out.
        \\[tasks.where]
        \\cmd = "just where"
        \\
        \\# It is a script.
        \\[tasks.script]
        \\params = [{ name = "a" }]
        \\cmd = "just script \"{{a}}\""
        \\
        \\[tasks.format]
        \\env = { LEVEL = "{{LEVEL}}" }
        \\cmd = "docker ps --format '{{.ID}}'"
        \\
        \\
    , output.written());
    const missing = [_]Text{
        "the setting `shell := [\"bash\", \"-uc\"]`: zr runs all commands with sh",
        "the recipes of `import 'more.just'`",
    };
    try std.testing.expectEqualDeep(&missing, plan.missing.items);
}
