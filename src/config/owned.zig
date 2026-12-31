//! Copies and frees values that own all their memory: each text, slice and string map in them comes
//! from one allocator. The keys of a map are its own.

const std = @import("std");

const Allocator = std.mem.Allocator;

/// A copy of `value` that shares no memory with it. `free` frees it.
pub fn copy(gpa: Allocator, value: anytype) error{OutOfMemory}!@TypeOf(value) {
    return copyWith(gpa, value, struct {
        fn copyText(gpa_text: Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
            return gpa_text.dupe(u8, text);
        }
    });
}

/// `copy`, with what `texts.copyText(gpa, text)` makes of each text.
pub fn copyWith(gpa: Allocator, value: anytype, texts: anytype) error{OutOfMemory}!@TypeOf(value) {
    const T = @TypeOf(value);
    if (comptime isStringMap(T)) return copyMap(gpa, value, texts);
    switch (@typeInfo(T)) {
        .optional => return if (value) |inner| try copyWith(gpa, inner, texts) else null,
        .pointer => |info| {
            comptime std.debug.assert(info.size == .slice);
            if (info.child == u8) return texts.copyText(gpa, value);
            const items = try gpa.alloc(info.child, value.len);
            var count: usize = 0;
            errdefer {
                for (items[0..count]) |item| free(gpa, item);
                gpa.free(items);
            }
            for (items, value) |*item, original| {
                item.* = try copyWith(gpa, original, texts);
                count += 1;
            }
            return items;
        },
        .array => |info| {
            var result: T = undefined; // Each item is set below, or an error is returned.
            for (0..info.len) |index| {
                errdefer for (result[0..index]) |item| free(gpa, item);
                result[index] = try copyWith(gpa, value[index], texts);
            }
            return result;
        },
        .@"struct" => |info| {
            @setEvalBranchQuota(10_000); // for the largest, `types.Task`
            var result: T = undefined; // As above, for each field.
            inline for (info.field_names, 0..) |name, index| {
                errdefer inline for (info.field_names[0..index]) |done| {
                    free(gpa, @field(result, done));
                };
                @field(result, name) = try copyWith(gpa, @field(value, name), texts);
            }
            return result;
        },
        .@"union" => switch (value) {
            inline else => |payload, tag| {
                return @unionInit(T, @tagName(tag), try copyWith(gpa, payload, texts));
            },
        },
        .int, .float, .bool, .@"enum", .void => return value,
        else => @compileError("no copy of " ++ @typeName(T)),
    }
}

/// Frees what `value` owns.
pub fn free(gpa: Allocator, value: anytype) void {
    const T = @TypeOf(value);
    if (comptime isStringMap(T)) {
        var map = value;
        var entries = map.iterator();
        while (entries.next()) |entry| {
            gpa.free(entry.key_ptr.*);
            free(gpa, entry.value_ptr.*);
        }
        return map.deinit();
    }
    switch (@typeInfo(T)) {
        .optional => if (value) |inner| free(gpa, inner),
        .pointer => {
            for (value) |item| free(gpa, item);
            gpa.free(value);
        },
        .array => for (value) |item| free(gpa, item),
        .@"struct" => |info| inline for (info.field_names) |name| free(gpa, @field(value, name)),
        .@"union" => switch (value) {
            inline else => |payload| free(gpa, payload),
        },
        .int, .float, .bool, .@"enum", .void => {},
        else => @compileError("nothing to free in " ++ @typeName(T)),
    }
}

fn copyMap(gpa: Allocator, map: anytype, texts: anytype) error{OutOfMemory}!@TypeOf(map) {
    var result: @TypeOf(map) = .init(gpa);
    errdefer free(gpa, result);
    try result.ensureTotalCapacity(map.count());
    var entries = map.iterator();
    while (entries.next()) |entry| {
        const key = try gpa.dupe(u8, entry.key_ptr.*);
        errdefer gpa.free(key);
        result.putAssumeCapacityNoClobber(key, try copyWith(gpa, entry.value_ptr.*, texts));
    }
    return result;
}

/// Whether `T` is a `std.StringHashMap`.
fn isStringMap(comptime T: type) bool {
    if (@typeInfo(T) != .@"struct" or !@hasDecl(T, "KV")) return false;
    return T == std.StringHashMap(@FieldType(T.KV, "value"));
}

const testing = std.testing;

const Sample = struct {
    name: []const u8,
    number: ?u32 = null,
    lines: []const []const u8 = &.{},
    pairs: []const [2][]const u8 = &.{},
    kind: union(enum) { none, text: []const u8 } = .none,
    map: std.StringHashMap([]const u8),
};

fn copyAndFree(gpa: Allocator, sample: Sample) !void {
    const result = try copy(gpa, sample);
    defer free(gpa, result);
    try testing.expectEqualDeep(sample.pairs, result.pairs);
    try testing.expectEqualDeep(sample.lines, result.lines);
    try testing.expectEqualStrings("b", result.kind.text);
    try testing.expectEqualStrings("value", result.map.get("key").?);
    try testing.expect(sample.name.ptr != result.name.ptr);
}

test copy {
    var map: std.StringHashMap([]const u8) = .init(testing.allocator);
    defer map.deinit();
    try map.put("key", "value");
    const sample: Sample = .{
        .name = "a",
        .number = 7,
        .lines = &.{ "one", "", "three" },
        .pairs = &.{.{ "k", "v" }},
        .kind = .{ .text = "b" },
        .map = map,
    };
    try copyAndFree(testing.allocator, sample);
    // Nothing leaks wherever the memory ends.
    try testing.checkAllAllocationFailures(testing.allocator, copyAndFree, .{sample});
}
