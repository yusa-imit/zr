//! The conditions of a zr.toml, such as `env.CI == 'true' && !git.dirty`.
//!
//!     either = both { "||" both }
//!     both   = one { "&&" one }
//!     one    = "!" one | "(" either ")" | value [ sign right ]
//!     value  = text | name [ "(" text [ "," text ] ")" ] | name "[" text "]" "." name
//!            | "{{" name "}}"
//!     right  = text | "env." name | "params." name | "{{" name "}}" | word
//!
//! An expression is evaluated while it is read. What does not matter any more, such as the right
//! side of `true || ...`, is only read.

const std = @import("std");
const builtin = @import("builtin");
const environ = @import("../util/environ.zig");
const placeholders = @import("placeholders.zig");
const semver = @import("../util/semver.zig");
const subprocess = @import("../util/subprocess.zig");
const Allocator = std.mem.Allocator;
const Text = []const u8;
const Texts = []const Text;

/// What has run so far, for `tasks['name']` and `stages['name']`.
pub const RuntimeState = struct {
    tasks: std.StringHashMap(TaskState),
    stages: std.StringHashMap(StageState),

    pub const TaskState = struct { success: bool, duration_ms: u64 };
    pub const StageState = struct { success: bool };

    pub fn init(gpa: Allocator) RuntimeState {
        return .{ .tasks = .init(gpa), .stages = .init(gpa) };
    }

    pub fn deinit(self: *RuntimeState) void {
        self.tasks.deinit();
        self.stages.deinit();
    }
};

/// What an expression can ask for.
pub const Facts = struct {
    /// They come before the variables of zr itself.
    env: []const [2]Text = &.{},
    /// For `params.NAME` and `{{NAME}}`.
    values: placeholders.Values = .{},
    tags: Texts = &.{},
    /// A task or stage that is not in it counts as if the expression were true.
    state: ?*const RuntimeState = null,
    /// The folder of the project.
    root: Text = ".",
};

/// Whether `text` holds. `check` has to have found nothing wrong with it.
pub fn holds(
    io: std.Io,
    gpa: Allocator,
    text: Text,
    facts: *const Facts,
) error{OutOfMemory}!bool {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var reader: Reader = .{
        .text = text,
        .arena = arena.allocator(),
        .io = io,
        .facts = facts,
        .is_live = true,
    };
    return reader.read() catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.Wrong => unreachable, // proof: the settings are checked when they are read.
    };
}

/// What is wrong with `text`, or null.
pub fn check(arena: Allocator, text: Text) error{OutOfMemory}!?Text {
    var reader: Reader = .{
        .text = text,
        .arena = arena,
        // Only what is live asks for it.
        .io = undefined,
        .facts = &.{},
        .is_live = false,
    };
    _ = reader.read() catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.Wrong => return reader.problem,
    };
    return null;
}

const Error = error{ OutOfMemory, Wrong };

const Value = union(enum) {
    is: bool,
    number: f64,
    text: Text,
    /// As `text`, but `false` is false.
    param: Text,
    /// One of them has to be what stands on the right side, where `*` stands for anything.
    names: Texts,
    /// Nobody can say, so all that is said of it counts as true.
    unknown,

    fn isTrue(self: Value) bool {
        return switch (self) {
            .is => |is| is,
            .number => |number| number > 0,
            .text => |text| text.len > 0,
            .param => |text| text.len > 0 and !std.mem.eql(u8, text, "false"),
            .names => |names| names.len > 0,
            .unknown => true,
        };
    }
};

const Sign = enum { @"==", @"!=", @"<=", @">=", @"<", @">" };

const Name = enum {
    true,
    false,
    platform,
    @"platform.is_linux",
    @"platform.is_macos",
    @"platform.is_windows",
    arch,
    @"arch.is_x86_64",
    @"arch.is_aarch64",
    @"git.branch",
    @"git.tag",
    @"git.dirty",
};

const Function = enum {
    @"file.exists",
    @"file.changed",
    @"file.newer",
    @"semver.gte",
    has_tag,
    shell,

    fn takesTwo(self: Function) bool {
        return self == .@"file.newer" or self == .@"semver.gte";
    }
};

const Property = enum { @"tasks.success", @"tasks.duration", @"stages.success" };

const depth_max = 100;

const Reader = struct {
    text: Text,
    pos: usize = 0,
    depth: usize = 0,
    arena: Allocator,
    io: std.Io,
    facts: *const Facts,
    /// Whether the result still matters.
    is_live: bool,
    /// What `error.Wrong` is about.
    problem: Text = "",

    fn read(self: *Reader) Error!bool {
        const result = try self.either();
        if (self.peek().len > 0) return self.fail("\"{s}\" is too much", .{self.peek()});
        return result;
    }

    fn either(self: *Reader) Error!bool {
        const was_live = self.is_live;
        defer self.is_live = was_live;
        var result = try self.both();
        while (self.take("||")) {
            self.is_live = was_live and !result;
            const next = try self.both();
            result = result or next;
        }
        return result;
    }

    fn both(self: *Reader) Error!bool {
        const was_live = self.is_live;
        defer self.is_live = was_live;
        var result = try self.one();
        while (self.take("&&")) {
            self.is_live = was_live and result;
            const next = try self.one();
            result = result and next;
        }
        return result;
    }

    fn one(self: *Reader) Error!bool {
        self.depth += 1;
        defer self.depth -= 1;
        if (self.depth > depth_max) return self.fail("there are too many parentheses", .{});
        if (self.take("!")) return !try self.one();
        if (self.take("(")) {
            const result = try self.either();
            if (!self.take(")")) return self.fail("a \")\" is missing", .{});
            return result;
        }
        const left = try self.value();
        inline for (@typeInfo(Sign).@"enum".field_names) |name| {
            if (self.take(name)) return self.compare(left, @field(Sign, name), try self.right());
        }
        return left.isTrue();
    }

    fn compare(self: *Reader, left: Value, sign: Sign, other: Text) Error!bool {
        const is_same = switch (left) {
            .number => |number| return self.compareNumbers(number, sign, other),
            .is => |is| std.mem.eql(u8, other, if (is) "true" else "false"),
            .text, .param => |text| std.mem.eql(u8, other, text),
            .names => |names| for (names) |name| {
                if (fits(other, name)) break true;
            } else false,
            .unknown => return true,
        };
        return switch (sign) {
            .@"==" => is_same,
            .@"!=" => !is_same,
            else => self.fail("{t} is only for a duration", .{sign}),
        };
    }

    fn compareNumbers(self: *Reader, number: f64, sign: Sign, right_side: Text) Error!bool {
        const other = std.fmt.parseFloat(f64, right_side) catch
            return self.fail("\"{s}\" is no number", .{right_side});
        return switch (sign) {
            .@"==" => number == other,
            .@"!=" => number != other,
            .@"<=" => number <= other,
            .@">=" => number >= other,
            .@"<" => number < other,
            .@">" => number > other,
        };
    }

    /// What a value is compared with. A word stands for itself, as in `platform == linux`.
    fn right(self: *Reader) Error!Text {
        const left = self.peek();
        for ([_]Text{ "env.", "params.", "{{", "'", "\"" }) |start| {
            if (std.mem.startsWith(u8, left, start)) switch (try self.value()) {
                .text, .param => |text| return text,
                else => unreachable, // proof: these are what `value` makes of such a start.
            };
        }
        const word = self.takeWord();
        return if (word.len > 0) word else self.failMissing();
    }

    fn value(self: *Reader) Error!Value {
        if (try self.takeText()) |text| return .{ .text = text };
        if (self.take("{{")) {
            const name = self.takeWord();
            if (!self.take("}}")) return self.fail("a \"}}}}\" is missing", .{});
            return .{ .param = self.facts.values.get(name) orelse "" };
        }
        const word = self.takeWord();
        if (word.len == 0) return self.failMissing();
        if (std.mem.cutPrefix(u8, word, "env.")) |name| {
            return .{ .text = try self.variable(name) };
        }
        if (std.mem.cutPrefix(u8, word, "params.")) |name| return .{ .param = self.param(name) };
        if (std.meta.stringToEnum(Function, word)) |function| return self.call(function);
        if (std.meta.stringToEnum(Name, word)) |name| return self.valueOf(name);
        const has_properties = std.mem.eql(u8, word, "tasks") or std.mem.eql(u8, word, "stages");
        if (has_properties) return self.property(word);
        return self.fail("there is no \"{s}\", and a text needs quotes", .{word});
    }

    /// `['name'].success` and the like, after `kind`.
    fn property(self: *Reader, kind: Text) Error!Value {
        const name = if (self.take("[")) try self.takeText() else null;
        if (name == null or !self.take("]")) return self.fail("write {s}['name']", .{kind});
        const end = self.takeWord();
        const word = try std.mem.concat(self.arena, u8, &.{ kind, end });
        const wanted = std.meta.stringToEnum(Property, word) orelse
            return self.fail("{s}['{s}'] has no \"{s}\"", .{ kind, name.?, end });
        // What it is compared with is looked at.
        if (!self.is_live) {
            return if (wanted == .@"tasks.duration") .{ .number = 0 } else .{ .is = false };
        }
        const state = self.facts.state orelse return .unknown;
        if (wanted == .@"stages.success") {
            const stage = state.stages.get(name.?) orelse return .unknown;
            return .{ .is = stage.success };
        }
        const task = state.tasks.get(name.?) orelse return .unknown;
        if (wanted == .@"tasks.success") return .{ .is = task.success };
        return .{ .number = @as(f64, @floatFromInt(task.duration_ms)) / 1000 };
    }

    fn call(self: *Reader, function: Function) Error!Value {
        const first = if (self.take("(")) try self.takeText() else null;
        const second = if (function.takesTwo() and self.take(",")) try self.takeText() else null;
        const is_complete = first != null and function.takesTwo() == (second != null);
        if (!is_complete or !self.take(")")) {
            const more = if (function.takesTwo()) ", 'text'" else "";
            return self.fail("write {t}('text'{s})", .{ function, more });
        }
        if (!self.is_live) return .{ .is = false };
        return .{ .is = switch (function) {
            .@"file.exists" => try self.modified(first.?) != null,
            .@"file.changed" => (try self.git(&.{ "status", "--porcelain", "--", first.? })).len > 0,
            .@"file.newer" => try self.isNewer(first.?, second.?),
            .@"semver.gte" => isAtLeast(first.?, second.?),
            .has_tag => for (self.facts.tags) |tag| {
                if (std.mem.eql(u8, tag, first.?)) break true;
            } else false,
            .shell => self.succeeds(first.?),
        } };
    }

    fn valueOf(self: *Reader, name: Name) error{OutOfMemory}!Value {
        const os = builtin.os.tag;
        const arch = builtin.cpu.arch;
        return switch (name) {
            .true => .{ .is = true },
            .false => .{ .is = false },
            .platform => .{ .text = if (os == .macos) "darwin" else @tagName(os) },
            .@"platform.is_linux" => .{ .is = os == .linux },
            .@"platform.is_macos" => .{ .is = os == .macos },
            .@"platform.is_windows" => .{ .is = os == .windows },
            .arch => .{ .text = @tagName(arch) },
            .@"arch.is_x86_64" => .{ .is = arch == .x86_64 },
            .@"arch.is_aarch64" => .{ .is = arch == .aarch64 },
            .@"git.branch" => self.gitNames(&.{ "rev-parse", "--abbrev-ref", "HEAD" }),
            .@"git.tag" => self.gitNames(&.{ "tag", "--points-at", "HEAD" }),
            .@"git.dirty" => .{ .is = (try self.git(&.{ "status", "--porcelain" })).len > 0 },
        };
    }

    fn param(self: *const Reader, name: Text) Text {
        const params = self.facts.values.params orelse return "";
        return params.get(name) orelse "";
    }

    fn variable(self: *const Reader, name: Text) error{OutOfMemory}!Text {
        for (self.facts.env) |pair| if (std.mem.eql(u8, pair[0], name)) return pair[1];
        return environ.getOwned(self.arena, name) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.EnvironmentVariableNotFound, error.InvalidWtf8 => "",
        };
    }

    fn isNewer(self: *Reader, name: Text, other: Text) error{OutOfMemory}!bool {
        const time = try self.modified(name) orelse return false;
        const other_time = try self.modified(other) orelse return false;
        return time > other_time;
    }

    /// When a file was written, or the newest one in a folder. Null if there is no such thing.
    fn modified(self: *Reader, name: Text) error{OutOfMemory}!?i96 {
        const path = try std.fs.path.resolve(self.arena, &.{ self.facts.root, name });
        const cwd = std.Io.Dir.cwd();
        const stat = cwd.statFile(self.io, path, .{}) catch return null;
        if (stat.kind != .directory) return stat.mtime.nanoseconds;
        var newest: i96 = 0;
        var dir = cwd.openDir(self.io, path, .{ .iterate = true }) catch return newest;
        defer dir.close(self.io);
        var walker = try dir.walk(self.arena);
        while (walker.next(self.io) catch null) |entry| {
            if (entry.kind != .file) continue;
            const one_stat = entry.dir.statFile(self.io, entry.basename, .{}) catch continue;
            newest = @max(newest, one_stat.mtime.nanoseconds);
        }
        return newest;
    }

    fn gitNames(self: *Reader, args: Texts) error{OutOfMemory}!Value {
        var names: std.ArrayList(Text) = .empty;
        var lines = std.mem.tokenizeAny(u8, try self.git(args), "\r\n");
        while (lines.next()) |line| try names.append(self.arena, line);
        return .{ .names = names.items };
    }

    /// What git prints, or nothing if it fails, as it does outside of a repository.
    fn git(self: *Reader, args: Texts) error{OutOfMemory}!Text {
        if (!self.is_live) return "";
        const result = subprocess.run(self.io, self.arena, .{
            .argv = try std.mem.concat(self.arena, Text, &.{ &.{"git"}, args }),
            .cwd = self.facts.root,
            .max_output_bytes = 64 << 20,
        }) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => return "",
        };
        return if (isSuccess(result.term)) result.stdout else "";
    }

    fn succeeds(self: *Reader, command: Text) bool {
        return isSuccess(subprocess.spawnAndWait(self.io, self.arena, .{
            .argv = &.{ "sh", "-c", command },
            .cwd = self.facts.root,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        }) catch return false);
    }

    fn fail(self: *Reader, comptime format: Text, args: anytype) Error {
        self.problem = try std.fmt.allocPrint(self.arena, format, args);
        return error.Wrong;
    }

    fn failMissing(self: *Reader) Error {
        if (self.peek().len == 0) return self.fail("something is missing at the end", .{});
        return self.fail("something is missing before \"{s}\"", .{self.peek()});
    }

    /// What is left, from the next character on that is no space.
    fn peek(self: *Reader) Text {
        while (self.pos < self.text.len and std.ascii.isWhitespace(self.text[self.pos])) {
            self.pos += 1;
        }
        return self.text[self.pos..];
    }

    fn take(self: *Reader, sign: Text) bool {
        if (!std.mem.startsWith(u8, self.peek(), sign)) return false;
        self.pos += sign.len;
        return true;
    }

    /// The characters up to a space or a sign, maybe none.
    fn takeWord(self: *Reader) Text {
        const left = self.peek();
        const end = std.mem.findAny(u8, left, " \t\r\n()[]{}'\"!=<>&|,") orelse left.len;
        self.pos += end;
        return left[0..end];
    }

    /// The text between two quotes, with the value for each `{{NAME}}` and `${matrix.NAME}`. Null
    /// if there is no quote.
    fn takeText(self: *Reader) Error!?Text {
        const left = self.peek();
        if (left.len == 0 or (left[0] != '\'' and left[0] != '"')) return null;
        const end = std.mem.findScalarPos(u8, left, 1, left[0]) orelse
            return self.fail("{s} has no end", .{left});
        self.pos += end + 1;
        var values = self.facts.values;
        values.env = self.facts.env;
        return try placeholders.fill(self.arena, left[1..end], values);
    }
};

fn isSuccess(term: std.process.Child.Term) bool {
    return switch (term) {
        .exited => |code| code == 0,
        else => false,
    };
}

fn isAtLeast(version: Text, least: Text) bool {
    const left = semver.Version.parse(version) catch return false;
    return left.gte(semver.Version.parse(least) catch return false);
}

/// Whether `name` is `pattern`, in which `*` stands for anything.
fn fits(pattern: Text, name: Text) bool {
    const star = std.mem.findScalar(u8, pattern, '*') orelse
        return std.mem.eql(u8, pattern, name);
    if (!std.mem.startsWith(u8, name, pattern[0..star])) return false;
    for (star..name.len + 1) |start| if (fits(pattern[star + 1 ..], name[start..])) return true;
    return false;
}

const testing = std.testing;

/// Evaluates each of `texts`, and its opposite.
fn expectAll(facts: *const Facts, texts: Texts) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for (texts) |text| {
        errdefer std.debug.print("in {s}\n", .{text});
        try testing.expectEqual(null, try check(arena.allocator(), text));
        try testing.expect(try holds(testing.io, testing.allocator, text, facts));
        const opposite = try std.fmt.allocPrint(arena.allocator(), "!({s})", .{text});
        try testing.expect(!try holds(testing.io, testing.allocator, opposite, facts));
    }
}

test "holds: values and signs" {
    var params: std.StringHashMap(Text) = .init(testing.allocator);
    defer params.deinit();
    try params.put("mode", "fast");
    try params.put("dry-run", "");
    try params.put("off", "false");
    var vars: std.StringHashMap(Text) = .init(testing.allocator);
    defer vars.deinit();
    try vars.put("place", "here");
    try expectAll(&.{
        .env = &.{ .{ "A", "1" }, .{ "B", "x || y)" }, .{ "EMPTY", "" }, .{ "MATRIX_os", "fast" } },
        .values = .{ .params = &params, .vars = &vars },
        .tags = &.{ "ci", "docker" },
    }, &.{
        "true",
        "!false",
        " ( !!true ) ",
        "false || false || true",
        "true && true && !false",
        "true || false && false",
        "(false || true) && (true || false)",
        "env.A",
        "env.A == '1'",
        "env.A == 1",
        "env.A=='1'&&env.B!='1'",
        "env.B == 'x || y)' && env.B == \"x || y)\"",
        "!env.EMPTY && env.EMPTY == ''",
        "!env.ZR_IS_NOT_SET && env.ZR_IS_NOT_SET != 'a'",
        "env.PATH",
        "params.mode == 'fast' && params.mode == env.MATRIX_os",
        "{{mode}} == fast && {{ mode }} != 'slow' && '{{place}}' == {{place}}",
        "params.place == '' && {{place}} && shell('test {{place}} = here')",
        "!params.dry-run && !params.gone",
        "!params.off && !{{off}} && params.off != ''",
        "'a' == a && '${matrix.os}!' == 'fast!'",
        "has_tag('ci') && has_tag( \"docker\" ) && !has_tag('c')",
        "semver.gte('1.4.0', '1.2.0') && semver.gte('1.2.0','1.2.0')",
        "!semver.gte('1.2.0', '1.4.0') && !semver.gte('x', '1.4.0')",
        "platform != 'plan9' && arch != vax",
        "platform.is_" ++ @tagName(builtin.os.tag) ++ " == true",
        "shell('exit 0') && !shell('exit 1') && !shell('kill $$')",
    });
}

test "holds: what has run, and what has not" {
    var state: RuntimeState = .init(testing.allocator);
    defer state.deinit();
    try state.tasks.put("quick", .{ .success = true, .duration_ms = 1500 });
    try state.tasks.put("bad", .{ .success = false, .duration_ms = 0 });
    try state.stages.put("good", .{ .success = true });
    try state.stages.put("bad", .{ .success = false });
    const texts = [_]Text{
        "stages['good'].success && !stages[\"bad\"].success",
        "tasks['quick'].success && !tasks['bad'].success",
        "tasks['quick'].duration > 1 && tasks['quick'].duration < 2",
        "tasks['quick'].duration >= 1.5 && tasks['quick'].duration <= 1.5",
        "tasks['quick'].duration == 1.5 && tasks['quick'].duration != 1",
        "tasks['quick'].duration && !tasks['bad'].duration",
    };
    try expectAll(&.{ .state = &state }, &texts);
    const unknown = [_]Text{ "tasks['new'].duration > 5", "stages['new'].success" };
    try expectAll(&.{ .state = &state }, &unknown);
    try expectAll(&.{}, &unknown);
}

test "holds: files" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src/deep");
    for ([_]Text{ "old", "src/deep/new" }, 0..) |name, index| {
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "" });
        const file = try tmp.dir.openFile(io, name, .{ .mode = .read_write });
        defer file.close(io);
        const time: std.Io.Timestamp = .fromNanoseconds(@intCast(index * 1_000_000_000));
        try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = time } });
    }
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    try expectAll(&.{ .root = root }, &.{
        "file.exists('old') && file.exists('src') && !file.exists('gone')",
        "file.newer('src/deep/new', 'old') && !file.newer('old', 'src/deep/new')",
        "file.newer('src', 'old') && !file.newer('old', 'src')",
        "!file.newer('old', 'old') && !file.newer('gone', 'old') && !file.newer('old', 'gone')",
        "shell('test -e old')",
    });
}

test "holds: what does not matter is not evaluated" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    try expectAll(&.{ .root = root }, &.{
        "true || shell('touch made') || shell('touch made')",
        "!(false && (shell('touch made') || true) && shell('touch made'))",
        "!file.exists('made')",
    });
}

test "check" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const cases = [_][2]Text{
        .{ "", "something is missing at the end" },
        .{ "true &&", "something is missing at the end" },
        .{ "platform == ", "something is missing at the end" },
        .{ "true || && false", "something is missing before \"&& false\"" },
        .{ "platfrom == 'linux'", "there is no \"platfrom\", and a text needs quotes" },
        .{ "true || platform.is_bogus", "there is no \"platform.is_bogus\", and a text needs quotes" },
        .{ "(true", "a \")\" is missing" },
        .{ "true)", "\")\" is too much" },
        .{ "true false", "\"false\" is too much" },
        .{ "env.A = 'b'", "\"= 'b'\" is too much" },
        .{ "env.A == 'b", "'b has no end" },
        .{ "{{a", "a \"}}\" is missing" },
        .{ "env.A > 5", "> is only for a duration" },
        .{ "tasks['a'].duration < x", "\"x\" is no number" },
        .{ "tasks['a'].time", "tasks['a'] has no \".time\"" },
        .{ "stages.a.success", "there is no \"stages.a.success\", and a text needs quotes" },
        .{ "stages[a].success", "write stages['name']" },
        .{ "has_tag(ci)", "write has_tag('text')" },
        .{ "file.exists('a', 'b')", "write file.exists('text')" },
        .{ "file.newer('a')", "write file.newer('text', 'text')" },
        .{ &@as([200]u8, @splat('(')), "there are too many parentheses" },
        .{ &@as([200]u8, @splat('!')), "there are too many parentheses" },
    };
    for (cases) |case| {
        errdefer std.debug.print("in {s}\n", .{case[0]});
        const problem = try check(arena.allocator(), case[0]);
        try testing.expectEqualStrings(case[1], problem orelse "nothing");
    }
}

test "holds: takes whatever check lets pass" {
    const words = [_]Text{
        "(",        ")",            "!",       "&&",                           "||",               "==",                  "!=",       "<",                   ">=",    "'a'",
        "\"b\"",    "1.5",          "env.A",   "true",                         "false",            "arch",                "a",        "'",                   ",",     "[",
        "params",   "{{",           "}}",      "{{a}}",                        "platform",         "tasks['x'].duration", " ",        "stages['x'].success", "tasks", "['x']",
        ".success", "has_tag('a')", "has_tag", "semver.gte('1.0.0', '1.0.0')", "file.exists('a')", "file.newer",          "params.b",
    };
    var prng: std.Random.DefaultPrng = .init(1);
    const random = prng.random();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var passed: usize = 0;
    for (0..50_000) |_| {
        _ = arena.reset(.retain_capacity);
        var text: std.ArrayList(u8) = .empty;
        for (0..random.uintLessThan(usize, 8)) |_| {
            try text.appendSlice(arena.allocator(), words[random.uintLessThan(usize, words.len)]);
        }
        if (try check(arena.allocator(), text.items) != null) continue;
        _ = try holds(testing.io, testing.allocator, text.items, &.{});
        passed += 1;
    }
    try testing.expect(passed > 500);
}

test "fits" {
    for ([_][2]Text{
        .{ "main", "main" },  .{ "*", "" },        .{ "v*", "v1.2" }, .{ "*-rc*", "v1-rc2" },
        .{ "a*b*c", "abbc" }, .{ "f/*", "f/a/b" },
    }) |right| try testing.expect(fits(right[0], right[1]));
    for ([_][2]Text{
        .{ "main", "main2" }, .{ "", "a" }, .{ "v*", "1" }, .{ "*a", "ab" }, .{ "a*a", "a" },
    }) |wrong| try testing.expect(!fits(wrong[0], wrong[1]));
}
