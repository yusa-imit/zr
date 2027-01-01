//! All sections and settings that a zr.toml can have, written as such a file. They are taken from
//! the types that zr reads a file into, so none is missing.

const std = @import("std");
const file = @import("file.zig");

const Text = []const u8;
const Error = std.Io.Writer.Error;

pub fn write(w: *std.Io.Writer) Error!void {
    try w.writeAll(
        \\# All sections and settings, each with an example. NAME is a name of your own.
        \\# What they do: https://github.com/yusa-imit/zr/blob/main/docs/guides/configuration.md
        \\
        \\
    );
    const schema: Schema = .{ .w = w };
    try schema.writeTable(file.File, "");
}

const Form = union(enum) {
    /// `name = value`, with examples of the value.
    value: []const Text,
    /// `[name]`, with the fields of this type.
    table: type,
    /// `[[name]]`
    list: type,
    /// `[name.NAME]`
    tables: type,
    /// `[name]`, with names of the user's own that have such values.
    names: []const Text,
};

fn formOf(comptime T: type) Form {
    if (T == Text) return .{ .value = &.{"\"text\""} };
    switch (@typeInfo(T)) {
        .bool => return .{ .value = &.{"true"} },
        .int => return .{ .value = &.{"1"} },
        .float => return .{ .value = &.{"1.5"} },
        .optional => |optional| return formOf(optional.child),
        .pointer => |list| {
            const Item = formOf(list.child);
            if (Item == .table) return .{ .list = Item.table };
            var examples: [Item.value.len]Text = undefined;
            for (&examples, Item.value) |*example, item| example.* = "[" ++ item ++ "]";
            const result = examples;
            return .{ .value = &result };
        },
        else => {},
    }
    if (@hasDecl(T, "examples")) return .{ .value = &T.examples };
    if (@hasDecl(T, "Table")) return formOf(T.Table);
    if (@hasDecl(T, "Each")) return .{ .tables = T.Each };
    if (!@hasDecl(T, "KV")) return .{ .table = T };
    const Item = formOf(@FieldType(T.KV, "value"));
    return if (Item == .table) .{ .tables = Item.table } else .{ .names = Item.value };
}

const Schema = struct {
    w: *std.Io.Writer,
    /// Which example of each value is the setting. The others stand behind it.
    choice: usize = 0,

    /// Writes the fields of `T`, first those that are no tables. `path` is the name of the table
    /// with a dot at the end.
    fn writeTable(self: Schema, comptime T: type, comptime path: Text) Error!void {
        const fields = @typeInfo(T).@"struct";
        inline for (fields.field_names, fields.field_types) |name, Field| {
            const form = comptime formOf(Field);
            if (form == .value) try self.writeValue(name, form.value);
        }
        inline for (fields.field_names, fields.field_types) |name, Field| {
            const own = path ++ name;
            switch (comptime formOf(Field)) {
                .value => {},
                .table => |Table| {
                    try self.w.writeAll("\n[" ++ own ++ "]\n");
                    try self.writeTable(Table, own ++ ".");
                },
                .list => |Table| {
                    try self.w.writeAll("\n[[" ++ own ++ "]]\n");
                    try self.writeTable(Table, own ++ ".");
                },
                .tables => |Table| {
                    try self.w.writeAll("\n[" ++ own ++ ".NAME]\n");
                    try self.writeTable(Table, own ++ ".NAME.");
                },
                .names => |examples| {
                    try self.w.writeAll("\n[" ++ own ++ "]\n");
                    try self.writeValue("NAME", examples);
                },
            }
        }
    }

    fn writeValue(self: Schema, name: Text, examples: []const Text) Error!void {
        const chosen = self.choice % examples.len;
        try self.w.print("{s} = {s}", .{ name, examples[chosen] });
        for (examples, 0..) |other, index| {
            if (index == chosen) continue;
            const is_first = index == @intFromBool(chosen == 0);
            try self.w.print("{s}{s}", .{ if (is_first) "  # or " else ", ", other });
        }
        try self.w.writeAll("\n");
    }
};

test "zr can read the schema, with each of the examples" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parser = @import("parser.zig");
    for (0..4) |choice| {
        var text: std.Io.Writer.Allocating = .init(arena);
        const schema: Schema = .{ .w = &text.writer, .choice = choice };
        try schema.writeTable(file.File, "");
        var problem: parser.Diagnostics = undefined;
        var source: parser.Source = undefined;
        source.init(arena, text.written(), &problem) catch |err| {
            try std.testing.expectFmt("", "{f}", .{problem});
            return err;
        };
        try std.testing.expectEqualStrings("NAME", source.file.tasks.items[0].name);
    }
}
