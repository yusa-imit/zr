//! Values of a zr.toml that may be written in more than one way, and tables whose keys are free.
//! Each of them reads itself, as sigil's `sigilParse` wants.

const std = @import("std");
const sigil = @import("sigil");
const types = @import("types.zig");

pub const Context = sigil.reflect.Context;
pub const ParseError = sigil.reflect.ParseError;
const StringifyError = sigil.reflect.StringifyError;
pub const Value = sigil.core.Value;

const Text = []const u8;
const Texts = [][]const u8;

/// sigil wants both directions of a type that reads itself.
pub fn neverWritten(comptime T: type) fn (*const T, *Context) StringifyError!Value {
    return struct {
        fn stringify(_: *const T, _: *Context) StringifyError!Value {
            unreachable; // proof: zr reads its settings and never writes them.
        }
    }.stringify;
}

/// Reads `value` as a `T`, at the place where `context` is.
pub fn read(comptime T: type, context: *Context, value: Value) ParseError!T {
    return sigil.reflect.parse.parse_value(T, context, value);
}

/// The table that `value` is.
pub fn tableOf(context: *Context, value: Value) ParseError!sigil.core.Map {
    if (value == .map) return value.map;
    return context.fail(error.TypeMismatch, "expected a table, found {t}", .{value});
}

/// A text, or a number or boolean, which stands for its text: `PORT = 8080`.
pub const Scalar = struct {
    text: Text,

    pub const examples = [_]Text{"\"text\""};

    pub fn sigilParse(context: *Context, value: Value) ParseError!Scalar {
        const arena = context.tree.arena.allocator();
        return switch (value) {
            .string => |text| .{ .text = text },
            .bool => |is_set| .{ .text = if (is_set) "true" else "false" },
            .int => |number| .{ .text = try std.fmt.allocPrint(arena, "{d}", .{number}) },
            .uint => |number| .{ .text = try std.fmt.allocPrint(arena, "{d}", .{number}) },
            // 1.20 is the same number as 1.2.
            .float => context.fail(error.TypeMismatch, "write this number in quotes", .{}),
            else => context.fail(error.TypeMismatch, "expected a text, found {t}", .{value}),
        };
    }

    pub const sigilStringify = neverWritten(Scalar);
};

/// One of the names of the enum `T`.
pub fn OneOf(comptime T: type) type {
    return struct {
        is: T,

        const Name = @This();
        pub const examples = quoted: {
            const names = @typeInfo(T).@"enum".field_names;
            var result: [names.len]Text = undefined;
            for (&result, names) |*text, name| text.* = "\"" ++ name ++ "\"";
            break :quoted result;
        };

        pub fn sigilParse(context: *Context, value: Value) ParseError!Name {
            const text = if (value == .string) value.string else "";
            if (std.meta.stringToEnum(T, text)) |name| return .{ .is = name };
            comptime var message: Text = "expected one of " ++ examples[0];
            inline for (examples[1..]) |other| message = message ++ ", " ++ other;
            return context.fail(error.InvalidValue, message, .{});
        }

        pub const sigilStringify = neverWritten(Name);
    };
}

/// "500ms", "30s", "5m" or "2h".
pub const Duration = struct {
    ms: u64,

    pub const examples = [_]Text{ "\"30s\"", "\"500ms\"", "\"5m\"", "\"2h\"" };

    pub fn sigilParse(context: *Context, value: Value) ParseError!Duration {
        const text = if (value == .string) value.string else "";
        if (types.parseDurationMs(text)) |ms| return .{ .ms = ms };
        const expected = "expected a time such as \"500ms\", \"30s\", \"5m\" or \"2h\"";
        return context.fail(error.InvalidValue, expected, .{});
    }

    pub const sigilStringify = neverWritten(Duration);
};

/// Names with a text each, in a table, `{ KEY = "value" }`, or in an array, `[["KEY", "value"]]`.
pub const Pairs = struct {
    items: [][2]Text = &.{},

    pub const examples = [_]Text{"{ NAME = \"text\" }"};

    pub fn sigilParse(context: *Context, value: Value) ParseError!Pairs {
        if (value == .array) return .{ .items = try read([][2]Text, context, value) };
        const map = try tableOf(context, value);
        const items = try context.tree.arena.allocator().alloc([2]Text, map.count);
        for (items, map.items()) |*item, entry| {
            const scalar = try context.parse_child(Scalar, .{ .key = entry.key }, entry.value);
            item.* = .{ entry.key, scalar.text };
        }
        return .{ .items = items };
    }

    pub const sigilStringify = neverWritten(Pairs);
};

/// The same for variables of a process, whose names can't be anything.
pub const Variables = struct {
    items: [][2]Text = &.{},

    pub const examples = Pairs.examples;

    pub fn sigilParse(context: *Context, value: Value) ParseError!Variables {
        const pairs = try Pairs.sigilParse(context, value);
        for (pairs.items) |pair| {
            if (std.process.Environ.Map.validateKeyForPut(pair[0])) continue;
            const text = "\"{s}\" can't be the name of a variable";
            return context.fail(error.InvalidValue, text, .{pair[0]});
        }
        return .{ .items = pairs.items };
    }

    pub const sigilStringify = neverWritten(Variables);
};

/// ".env", or [".env", ".env.local"].
pub const OneOrMore = struct {
    items: Texts = &.{},

    pub const examples = [_]Text{ "[\"text\"]", "\"text\"" };

    pub fn sigilParse(context: *Context, value: Value) ParseError!OneOrMore {
        if (value != .string) return .{ .items = try read(Texts, context, value) };
        const items = try context.tree.arena.allocator().alloc(Text, 1);
        items[0] = value.string;
        return .{ .items = items };
    }

    pub const sigilStringify = neverWritten(OneOrMore);
};

/// Exit codes.
pub const Codes = struct {
    items: []const u8 = &.{},

    pub const examples = [_]Text{"[1]"};

    pub fn sigilParse(context: *Context, value: Value) ParseError!Codes {
        if (value != .array) return context.fail(error.TypeMismatch, "expected an array", .{});
        const items = try context.tree.arena.allocator().alloc(u8, value.array.len);
        for (items, value.array, 0..) |*item, code, index| {
            item.* = try context.parse_child(u8, .{ .index = index }, code);
        }
        return .{ .items = items };
    }

    pub const sigilStringify = neverWritten(Codes);
};

/// "exponential" or true if the time between two tries doubles, and otherwise "linear" or false.
pub const Backoff = struct {
    multiplier: f64,

    pub const examples = [_]Text{ "\"exponential\"", "\"linear\"" };

    pub fn sigilParse(context: *Context, value: Value) ParseError!Backoff {
        if (value == .bool) return .{ .multiplier = if (value.bool) 2 else 1 };
        const text = if (value == .string) value.string else "";
        if (std.mem.eql(u8, text, "exponential")) return .{ .multiplier = 2 };
        if (std.mem.eql(u8, text, "linear")) return .{ .multiplier = 1 };
        const expected = "expected \"exponential\", \"linear\", true or false";
        return context.fail(error.InvalidValue, expected, .{});
    }

    pub const sigilStringify = neverWritten(Backoff);
};

/// By what a time is multiplied.
pub const Multiplier = struct {
    is: f64,

    pub const examples = [_]Text{"2.0"};

    pub fn sigilParse(context: *Context, value: Value) ParseError!Multiplier {
        const number = try read(f64, context, value);
        // `nan` is not at least 0 either.
        if (number >= 0) return .{ .is = number };
        return context.fail(error.InvalidValue, "expected 0 or a number above it", .{});
    }

    pub const sigilStringify = neverWritten(Multiplier);
};

/// A text, or a short and a long one.
pub const Description = struct {
    own: types.TaskDescription,

    pub const examples = [_]Text{ "\"text\"", "{ short = \"text\", long = \"text\" }" };

    pub fn sigilParse(context: *Context, value: Value) ParseError!Description {
        if (value == .string) return .{ .own = .{ .string = value.string } };
        const Rich = @FieldType(types.TaskDescription, "rich");
        return .{ .own = .{ .rich = try read(Rich, context, value) } };
    }

    pub const sigilStringify = neverWritten(Description);
};

/// Whether zr asks before it runs a task: true, or the question.
pub const Confirm = struct {
    /// Empty for zr's own question.
    question: ?Text = null,

    pub const examples = [_]Text{ "true", "\"your own question\"" };

    pub fn sigilParse(context: *Context, value: Value) ParseError!Confirm {
        if (value == .bool) return .{ .question = if (value.bool) "" else null };
        return .{ .question = try read(Text, context, value) };
    }

    pub const sigilStringify = neverWritten(Confirm);
};

/// A variable: its text, or a command that prints it.
pub const Var = union(enum) {
    text: Text,
    command: Command,

    pub const examples = [_]Text{ "\"text\"", "{ cmd = \"text\", on_error = \"empty\" }" };

    pub const Command = struct {
        cmd: Text,
        on_error: OneOf(enum { empty, fail }) = .{ .is = .empty },
    };

    pub fn sigilParse(context: *Context, value: Value) ParseError!Var {
        if (value == .map) return .{ .command = try read(Command, context, value) };
        return .{ .text = (try read(Scalar, context, value)).text };
    }

    pub const sigilStringify = neverWritten(Var);
};

/// The parameters of a task: values for those of its template in a table, or an array with those
/// that the task itself takes.
pub const Params = struct {
    of_template: Pairs = .{},
    own: []Param = &.{},

    pub const examples = [_]Text{ "[" ++ Param.example ++ "]", "{ NAME = \"text\" }" };

    pub const Param = struct {
        name: Text,
        type: OneOf(types.ValueType) = .{ .is = .string },
        default: ?Scalar = null,
        description: ?Text = null,

        const example = "{ name = \"NAME\", type = \"string\", default = \"text\", " ++
            "description = \"text\" }";
    };

    pub fn sigilParse(context: *Context, value: Value) ParseError!Params {
        if (value == .array) return .{ .own = try read([]Param, context, value) };
        return .{ .of_template = try read(Pairs, context, value) };
    }

    pub const sigilStringify = neverWritten(Params);
};

/// The task of a stage: its name, or a table with its name and parameters.
pub const StageTask = struct {
    name: Text,
    params: Pairs = .{},

    pub const examples = [_]Text{ "\"NAME\"", "{ name = \"NAME\", params = { NAME = \"text\" } }" };

    pub fn sigilParse(context: *Context, value: Value) ParseError!StageTask {
        if (value == .string) return .{ .name = value.string };
        const Table = struct { name: Text, params: Pairs = .{} };
        const table = try read(Table, context, value);
        return .{ .name = table.name, .params = table.params };
    }

    pub const sigilStringify = neverWritten(StageTask);
};

/// Variables with the values that they take in turn, and the combinations that are left out.
pub const Matrix = struct {
    dimensions: []types.MatrixDim = &.{},
    exclude: []Pairs = &.{},

    pub const examples = [_]Text{"{ NAME = [\"text\"], exclude = [{ NAME = \"text\" }] }"};

    pub fn sigilParse(context: *Context, value: Value) ParseError!Matrix {
        const map = try tableOf(context, value);
        var dimensions: std.ArrayList(types.MatrixDim) = .empty;
        var exclude: []Pairs = &.{};
        for (map.items()) |entry| {
            const segment: sigil.reflect.Segment = .{ .key = entry.key };
            if (std.mem.eql(u8, entry.key, "exclude")) {
                exclude = try context.parse_child([]Pairs, segment, entry.value);
                continue;
            }
            const scalars = try context.parse_child([]Scalar, segment, entry.value);
            if (scalars.len == 0) {
                return context.fail_entry(error.InvalidValue, segment, "expected a value", .{});
            }
            const arena = context.tree.arena.allocator();
            try dimensions.append(arena, .{
                .key = entry.key,
                .values = try texts(arena, scalars),
            });
        }
        return .{ .dimensions = dimensions.items, .exclude = exclude };
    }

    pub const sigilStringify = neverWritten(Matrix);
};

pub fn texts(arena: std.mem.Allocator, scalars: []const Scalar) error{OutOfMemory}!Texts {
    const result = try arena.alloc(Text, scalars.len);
    for (result, scalars) |*text, scalar| text.* = scalar.text;
    return result;
}
