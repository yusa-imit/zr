//! Reads the part of YAML that a Taskfile.yml is written in: tables, lists and texts, with quotes,
//! braces, brackets or `|` and `>`. Anchors, tags and several documents are not in it.

const std = @import("std");

const Allocator = std.mem.Allocator;
const Text = []const u8;

pub const Error = error{ OutOfMemory, InvalidFile };

pub const Node = union(enum) {
    nothing,
    text: Text,
    list: []const Node,
    table: []const Entry,

    pub const Entry = struct { key: Text, value: Node };

    /// The value of `key`, if this is a table that has it.
    pub fn get(self: Node, key: Text) ?Node {
        if (self != .table) return null;
        for (self.table) |entry| if (std.mem.eql(u8, entry.key, key)) return entry.value;
        return null;
    }
};

/// What stands in `text`. If zr cannot read it, `line` is the number of the line that is the
/// reason.
pub fn read(arena: Allocator, text: Text, line: *usize) Error!Node {
    var lines: std.ArrayList([]u8) = .empty;
    var each = std.mem.splitScalar(u8, text, '\n');
    while (each.next()) |one| {
        // A dash before an item of a list becomes a space, once the item is read.
        try lines.append(arena, try arena.dupe(u8, std.mem.trimEnd(u8, one, " \t\r")));
    }
    var reader: Reader = .{ .arena = arena, .lines = lines.items };
    errdefer line.* = reader.index + 1;
    reader.skipEmpty();
    if (reader.peek()) |first| if (std.mem.eql(u8, first, "---")) {
        reader.index += 1;
    };
    const node = try reader.readBlock(0);
    reader.skipEmpty();
    if (reader.peek() != null) return error.InvalidFile;
    return node;
}

const depth_max = 100;

const Reader = struct {
    arena: Allocator,
    lines: []const []u8,
    index: usize = 0,
    depth: usize = 0,

    fn peek(self: *const Reader) ?[]u8 {
        return if (self.index < self.lines.len) self.lines[self.index] else null;
    }

    fn skipEmpty(self: *Reader) void {
        while (self.peek()) |line| : (self.index += 1) {
            const text = std.mem.trimStart(u8, line, " ");
            if (text.len > 0 and text[0] != '#') return;
        }
    }

    /// The tables, lists or texts from this line on that are indented by `indent_min` or more.
    fn readBlock(self: *Reader, indent_min: usize) Error!Node {
        self.depth += 1;
        defer self.depth -= 1;
        if (self.depth > depth_max) return error.InvalidFile;
        self.skipEmpty();
        const line = self.peek() orelse return .nothing;
        const indent = indentOf(line);
        if (indent < indent_min) return .nothing;
        if (isItem(line[indent..])) return self.readList(indent);
        if (endOfKey(line[indent..]) != null) return self.readTable(indent);
        self.index += 1;
        return self.readValue(line[indent..], indent_min);
    }

    fn readList(self: *Reader, indent: usize) Error!Node {
        var items: std.ArrayList(Node) = .empty;
        while (true) {
            self.skipEmpty();
            const line = self.peek() orelse break;
            if (indentOf(line) != indent or !isItem(line[indent..])) break;
            line[indent] = ' ';
            if (indentOf(line) == line.len) self.index += 1;
            try items.append(self.arena, try self.readBlock(indent + 1));
        }
        return .{ .list = items.items };
    }

    fn readTable(self: *Reader, indent: usize) Error!Node {
        var entries: std.ArrayList(Node.Entry) = .empty;
        while (true) {
            self.skipEmpty();
            const line = self.peek() orelse break;
            if (indentOf(line) < indent or isItem(line[indent..])) break;
            if (indentOf(line) > indent) return error.InvalidFile;
            const end = endOfKey(line[indent..]) orelse return error.InvalidFile;
            const key = line[indent..][0..end];
            const rest = std.mem.trimStart(u8, line[indent + end + 1 ..], " ");
            self.index += 1;
            const value = if (rest.len > 0 and rest[0] != '#')
                try self.readValue(rest, indent + 1)
            else below: {
                self.skipEmpty();
                const next = self.peek() orelse break :below Node.nothing;
                // The items of a list may stand below the first letter of the key.
                const is_list = indentOf(next) == indent and isItem(next[indent..]);
                if (is_list) break :below try self.readList(indent);
                break :below try self.readBlock(indent + 1);
            };
            const name = if (key[0] == '"' or key[0] == '\'') try self.unquote(key) else key;
            try entries.append(self.arena, .{ .key = name, .value = value });
        }
        return .{ .table = entries.items };
    }

    /// The value that starts with `first`, the rest of the line before this one. More of it may
    /// stand in lines that are indented by `indent_min` or more.
    fn readValue(self: *Reader, first: Text, indent_min: usize) Error!Node {
        const start = self.index - 1;
        errdefer self.index = start;
        switch (first[0]) {
            '|', '>' => return .{ .text = try self.readLines(first, indent_min) },
            '&', '*', '!', '%', '@', '`' => return error.InvalidFile,
            else => {},
        }
        var text: std.ArrayList(u8) = .empty;
        try text.appendSlice(self.arena, first);
        const is_flow = first[0] == '[' or first[0] == '{' or first[0] == '"' or first[0] == '\'';
        while (true) {
            if (is_flow) {
                var flow: Flow = .{ .reader = self, .text = text.items };
                if (try flow.readValue()) |node| {
                    const rest = std.mem.trimStart(u8, flow.text[flow.index..], " ");
                    if (rest.len > 0 and rest[0] != '#') return error.InvalidFile;
                    return node;
                }
            }
            const line = self.peek() orelse break;
            // Between brackets or quotes the indent says nothing.
            if (!is_flow and (line.len == 0 or indentOf(line) < indent_min)) break;
            self.index += 1;
            try text.append(self.arena, ' ');
            try text.appendSlice(self.arena, std.mem.trimStart(u8, line, " "));
        }
        // An end that is missing, or a key within a value.
        if (is_flow or endOfKey(text.items) != null) return error.InvalidFile;
        return textOf(withoutComment(text.items));
    }

    /// The lines after `|` or `>`.
    fn readLines(self: *Reader, sign: Text, indent_min: usize) Error!Text {
        var indent: ?usize = null;
        var text: std.ArrayList(u8) = .empty;
        while (self.peek()) |line| : (self.index += 1) {
            if (line.len > 0) {
                const own = indentOf(line);
                if (own < (indent orelse indent_min)) break;
                indent = indent orelse own;
            }
            const is_joined = sign[0] == '>' and text.items.len > 0 and line.len > 0 and
                text.items[text.items.len - 1] == '\n';
            if (is_joined) text.items[text.items.len - 1] = ' ';
            if (line.len > 0) try text.appendSlice(self.arena, line[indent.?..]);
            try text.append(self.arena, '\n');
        }
        return std.mem.trimEnd(u8, text.items, "\n");
    }

    fn unquote(self: *Reader, text: Text) Error!Text {
        var flow: Flow = .{ .reader = self, .text = text };
        const node = try flow.readValue() orelse return error.InvalidFile;
        return if (node == .text) node.text else error.InvalidFile;
    }
};

/// A value in quotes, brackets or braces.
const Flow = struct {
    reader: *Reader,
    text: Text,
    index: usize = 0,

    /// Null if the text ends before the value.
    fn readValue(self: *Flow) Error!?Node {
        self.reader.depth += 1;
        defer self.reader.depth -= 1;
        if (self.reader.depth > depth_max) return error.InvalidFile;
        const char = self.next() orelse return null;
        switch (char) {
            '\'', '"' => return .{ .text = try self.readQuoted(char) orelse return null },
            '[' => return self.readItems(']'),
            '{' => return self.readItems('}'),
            else => {
                const start = self.index;
                while (self.index < self.text.len) : (self.index += 1) {
                    const rest = self.text[self.index..];
                    const is_end = std.mem.findScalar(u8, ",[]{}", rest[0]) != null or
                        std.mem.startsWith(u8, rest, ": ");
                    if (is_end) break;
                }
                return textOf(std.mem.trimEnd(u8, self.text[start..self.index], " "));
            },
        }
    }

    /// The next character that is no space.
    fn next(self: *Flow) ?u8 {
        while (self.index < self.text.len) : (self.index += 1) {
            if (self.text[self.index] != ' ') return self.text[self.index];
        }
        return null;
    }

    fn readItems(self: *Flow, close: u8) Error!?Node {
        const arena = self.reader.arena;
        var items: std.ArrayList(Node) = .empty;
        var entries: std.ArrayList(Node.Entry) = .empty;
        self.index += 1;
        while (true) {
            const char = self.next() orelse return null;
            if (char == close) break;
            const item = try self.readValue() orelse return null;
            const has_value = (self.next() orelse return null) == ':';
            if (has_value) self.index += 1;
            const value = if (has_value) try self.readValue() orelse return null else Node.nothing;
            if (close == ']' and !has_value) {
                try items.append(arena, item);
            } else if (item != .text) {
                return error.InvalidFile;
            } else if (close == '}') {
                try entries.append(arena, .{ .key = item.text, .value = value });
            } else {
                // A table with one key needs no braces in a list.
                const entry = try arena.create(Node.Entry);
                entry.* = .{ .key = item.text, .value = value };
                try items.append(arena, .{ .table = entry[0..1] });
            }
            const after = self.next() orelse return null;
            if (after == ',') self.index += 1 else if (after != close) return error.InvalidFile;
        }
        self.index += 1;
        return if (close == ']') .{ .list = items.items } else .{ .table = entries.items };
    }

    fn readQuoted(self: *Flow, quote: u8) Error!?Text {
        const arena = self.reader.arena;
        var result: std.ArrayList(u8) = .empty;
        self.index += 1;
        while (self.index < self.text.len) : (self.index += 1) {
            const char = self.text[self.index];
            const after = if (self.index + 1 < self.text.len) self.text[self.index + 1] else 0;
            if (char == quote) {
                const is_doubled = quote == '\'' and after == '\'';
                self.index += 1;
                if (!is_doubled) return result.items;
                try result.append(arena, '\'');
            } else if (char == '\\' and quote == '"') {
                self.index += 1;
                try result.append(arena, switch (after) {
                    'n' => '\n',
                    't' => '\t',
                    '"', '\\', '/', ' ' => after,
                    else => return error.InvalidFile,
                });
            } else try result.append(arena, char);
        }
        return null;
    }
};

fn indentOf(line: Text) usize {
    return std.mem.findNone(u8, line, " ") orelse line.len;
}

fn isItem(text: Text) bool {
    return std.mem.eql(u8, text, "-") or std.mem.startsWith(u8, text, "- ");
}

/// Where the colon after the key at the start of `text` is. Null if there is no key.
fn endOfKey(text: Text) ?usize {
    var start: usize = 0;
    if (text[0] == '"' or text[0] == '\'') {
        start = (std.mem.findScalarPos(u8, text, 1, text[0]) orelse return null) + 1;
        if (start == text.len or text[start] != ':') return null;
    } else if (std.mem.findScalar(u8, "[{&*!|>%@`#", text[0]) != null) return null;
    for (text[start..], start..) |char, index| {
        const is_end = index + 1 == text.len or text[index + 1] == ' ';
        if (char == ':' and is_end) return index;
        if (char == '#' and text[index - 1] == ' ') return null;
    }
    return null;
}

fn withoutComment(text: Text) Text {
    const end = std.mem.find(u8, text, " #") orelse text.len;
    return std.mem.trimEnd(u8, text[0..end], " ");
}

fn textOf(text: Text) Node {
    const is_nothing = text.len == 0 or std.mem.eql(u8, text, "~") or std.mem.eql(u8, text, "null");
    return if (is_nothing) .nothing else .{ .text = text };
}

const testing = std.testing;

/// Writes `node` as JSON.
fn print(node: Node, w: *std.Io.Writer) std.Io.Writer.Error!void {
    switch (node) {
        .nothing => try w.writeAll("null"),
        .text => |text| try std.json.Stringify.encodeJsonString(text, .{}, w),
        .list => |items| {
            try w.writeByte('[');
            for (items, 0..) |item, index| {
                if (index > 0) try w.writeByte(',');
                try print(item, w);
            }
            try w.writeByte(']');
        },
        .table => |entries| {
            try w.writeByte('{');
            for (entries, 0..) |entry, index| {
                if (index > 0) try w.writeByte(',');
                try print(.{ .text = entry.key }, w);
                try w.writeByte(':');
                try print(entry.value, w);
            }
            try w.writeByte('}');
        },
    }
}

test read {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_][2]Text{
        .{ "", "null" },
        .{ "# x\n---\na: 1 # b\n", "{'a':'1'}" },
        .{ "a:\nb: ~\nc: null\n'd e': x:y\n", "{'a':null,'b':null,'c':null,'d e':'x:y'}" },
        .{ "- a\n-\n  b: 1\n  c: 2\n- - x\n  - y\n", "['a',{'b':'1','c':'2'},['x','y']]" },
        .{ "a:\n- b\n- c: 1\n  d: 2\ne: f\n", "{'a':['b',{'c':'1','d':'2'}],'e':'f'}" },
        .{ "a:\n  b:\n    c: d\n\n  # x\n  e: f\n", "{'a':{'b':{'c':'d'},'e':'f'}}" },
        .{ "a: |\n  b # c\n    d\n\n  e\n", "{'a':'b # c\\n  d\\n\\ne'}" },
        .{ "a: >-\n  b\n  c\nd: e\n", "{'a':'b c','d':'e'}" },
        .{ "a: b\n  c\n   d # e\n", "{'a':'b c d'}" },
        .{ "a: 'it''s # b' # c\nd: \"e\\t\\\"f\\\"\"\n", "{'a':'it's # b','d':'e\\t\\'f\\''}" },
        .{ "a: ['b, c', {d: e, f: [g]}]\n", "{'a':['b, c',{'d':'e','f':['g']}]}" },
        .{ "a: {}\nb: []\n", "{'a':{},'b':[]}" },
        .{ "[a: b, c]\n", "[{'a':'b'},'c']" },
        .{ "a: [b,\n  c,\n]\nd: 'e\n  f'\n", "{'a':['b','c'],'d':'e f'}" },
        .{ "- echo a: b\n- 'c: d'\n", "[{'echo a':'b'},'c: d']" },
        .{ "a:b: x {{.X}}y\r\nc: '{{.X}}'\r\n", "{'a:b':'x {{.X}}y','c':'{{.X}}'}" },
    }) |case| {
        var line: usize = 0;
        errdefer std.log.err("{s}line {d}", .{ case[0], line });
        var output: std.Io.Writer.Allocating = .init(arena.allocator());
        try print(try read(arena.allocator(), case[0], &line), &output.writer);
        // Without all the backslashes that `"` would need here.
        std.mem.replaceScalar(u8, output.written(), '"', '\'');
        try testing.expectEqualStrings(case[1], output.written());
    }
}

test "read: what is not in it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_]struct { Text, usize }{
        .{ "a: 1\nb: &x\n  c: d\n", 2 },
        .{ "a: *x\n", 1 },
        .{ "a: !!str b\n", 1 },
        .{ "a:\n  b: 1\n   c: 2\n", 2 },
        .{ "a: 1\nb: [b\nc: d\n", 2 },
        .{ "a: 'b\n", 1 },
        .{ "a: b\n---\nc: d\n", 2 },
        .{ "a: \"\\x41\"\n", 1 },
        .{ "a: {{.X}}\n", 1 },
        .{ "a: 'b' c\n", 1 },
    }) |case| {
        var line: usize = 0;
        const result = read(arena.allocator(), case[0], &line);
        try testing.expectError(error.InvalidFile, result);
        try testing.expectEqual(case[1], line);
    }
}
