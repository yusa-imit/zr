//! What zr tells about a task, for a terminal and as a man page.

const std = @import("std");
const color = @import("color.zig");
const columns = @import("columns.zig");
const stdx = @import("../stdx.zig");
const types = @import("../config/types.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Error = Writer.Error;
const Text = []const u8;

const Page = @This();

name: Text,
description: ?types.TaskDescription,
params: []const types.TaskParam,
sections: []const Section,

const Section = struct {
    title: Text,
    entries: []const Entry,
    /// Whether the entries are commands to copy.
    is_code: bool = false,
};

const Entry = struct {
    name: Text,
    about: Text = "",
};

/// The page of `task`, whose texts it needs. What is new in it is in `arena`.
pub fn of(arena: Allocator, task: *const types.Task) error{OutOfMemory}!Page {
    var sections: std.ArrayList(Section) = .empty;
    const command = [_]Text{std.mem.trimEnd(u8, task.cmd, "\n")};
    const outputs = if (task.outputs) |all| try stdx.sortedKeys(arena, all) else &.{};
    const files = try arena.alloc(Entry, outputs.len);
    for (files, outputs) |*file, name| {
        file.* = .{ .name = name, .about = task.outputs.?.get(name).? };
    }
    const params = try arena.alloc(Entry, task.task_params.len);
    for (params, task.task_params) |*entry, *param| {
        entry.* = try entryOf(arena, param, param.description, &.{});
    }
    const questions = try arena.alloc(Entry, task.input_prompts.len);
    for (questions, task.input_prompts) |*entry, *question| {
        const text = question.description orelse question.prompt;
        const is_new = !std.mem.eql(u8, text, question.name);
        entry.* = try entryOf(arena, question, if (is_new) text else null, question.choices);
    }
    const examples = try entriesOf(arena, task.examples orelse &.{}, "");
    for ([_]Section{
        .{ .title = "Parameters", .entries = params },
        .{ .title = "Questions", .entries = questions },
        .{ .title = "Examples", .entries = examples, .is_code = true },
        .{
            .title = "Command",
            .entries = try entriesOf(arena, if (task.cmd.len > 0) &command else &.{}, ""),
            .is_code = true,
        },
        .{ .title = "Dependencies", .entries = try dependencies(arena, task) },
        .{ .title = "Outputs", .entries = files },
        .{ .title = "Other names", .entries = try entriesOf(arena, task.aliases, "") },
        .{ .title = "See also", .entries = try entriesOf(arena, task.see_also orelse &.{}, "") },
    }) |section| {
        if (section.entries.len > 0) try sections.append(arena, section);
    }
    return .{
        .name = task.name,
        .description = task.description,
        .params = task.task_params,
        .sections = sections.items,
    };
}

fn entriesOf(arena: Allocator, names: []const Text, about: Text) error{OutOfMemory}![]Entry {
    const entries = try arena.alloc(Entry, names.len);
    for (entries, names) |*entry, name| entry.* = .{ .name = name, .about = about };
    return entries;
}

/// For a parameter or a question.
fn entryOf(
    arena: Allocator,
    value: anytype,
    description: ?Text,
    choices: []const Text,
) error{OutOfMemory}!Entry {
    var about: std.ArrayList(u8) = .empty;
    if (description) |text| try about.print(arena, "{s} ", .{text});
    try about.append(arena, '(');
    if (value.type != .string) try about.print(arena, "{t}, ", .{value.type});
    for (choices, 0..) |choice, index| {
        try about.print(arena, "{s}{s}", .{ if (index > 0) " or " else "", choice });
    }
    if (choices.len > 0) try about.appendSlice(arena, ", ");
    const is_secret = @hasField(@TypeOf(value.*), "secret") and value.secret;
    if (value.default) |default| {
        const shown = if (is_secret) "***" else if (default.len == 0) "\"\"" else default;
        try about.print(arena, "default: {s})", .{shown});
    } else {
        try about.appendSlice(arena, "required)");
    }
    return .{ .name = value.name, .about = about.items };
}

fn dependencies(arena: Allocator, task: *const types.Task) error{OutOfMemory}![]const Entry {
    const all = [_][]const Entry{
        try entriesOf(arena, task.deps, ""),
        try entriesOf(arena, task.deps_serial, "one after the other"),
        try entriesOf(arena, task.deps_optional, "if there is such a task"),
    };
    var entries: std.ArrayList(Entry) = .empty;
    for (all) |some| try entries.appendSlice(arena, some);
    for (task.deps_if) |dep| {
        const about = try std.fmt.allocPrint(arena, "if {s}", .{dep.condition});
        try entries.append(arena, .{ .name = dep.task, .about = about });
    }
    return entries.items;
}

/// For a terminal.
pub fn write(self: *const Page, w: *Writer, use_color: bool) Error!void {
    try w.print("Usage: zr run {s}", .{self.name});
    for (self.params) |param| {
        const is_optional = param.default != null;
        const around: [2]Text = if (is_optional) .{ "[", "]" } else .{ "", "" };
        try w.print(" {s}{s}=<{s}>{s}", .{ around[0], param.name, param.name, around[1] });
    }
    try w.writeByte('\n');
    if (self.description) |description| {
        for ([_]?Text{ description.getShort(), description.getLong() }) |text| {
            const trimmed = std.mem.trimEnd(u8, text orelse continue, "\n");
            if (trimmed.len > 0) try w.print("\n{s}\n", .{trimmed});
        }
    }
    for (self.sections) |section| {
        try color.printBold(w, use_color, "\n{s}:\n", .{section.title});
        var width: usize = 0;
        for (section.entries) |entry| width = @max(width, columns.widthOf(entry.name));
        for (section.entries) |entry| {
            if (section.is_code) {
                var lines = std.mem.splitScalar(u8, entry.name, '\n');
                while (lines.next()) |line| {
                    try w.print("{s}{s}\n", .{ if (line.len > 0) "  " else "", line });
                }
            } else if (entry.about.len > 0) {
                try w.print("  {f}  {s}\n", .{ columns.pad(entry.name, width), entry.about });
            } else {
                try w.print("  {s}\n", .{entry.name});
            }
        }
    }
}

/// In the language of groff. The page has no date: zr does not know when the task was last
/// changed, and without one the same settings give the same page.
pub fn writeMan(self: *const Page, w: *Writer) Error!void {
    try w.writeAll(".TH \"ZR\\-");
    for (self.name) |c| try w.print("{f}", .{inLine(&.{std.ascii.toUpper(c)})});
    try w.writeAll("\" 1 \"\" \"\" \"ZR Manual\"\n");
    try w.print(".SH NAME\nzr\\-{f}", .{inLine(self.name)});
    if (self.description) |description| {
        const line = std.mem.sliceTo(description.getShort(), '\n');
        try w.print(" \\- {f}", .{inLine(line)});
    }
    try w.print("\n.SH SYNOPSIS\n\\fBzr run\\fR {f}", .{inLine(self.name)});
    for (self.params) |param| {
        const is_optional = param.default != null;
        const around: [2]Text = if (is_optional) .{ "[", "]" } else .{ "", "" };
        const name = inLine(param.name);
        try w.print(" {s}{f}=\\fI{f}\\fR{s}", .{ around[0], name, name, around[1] });
    }
    try w.writeByte('\n');
    if (self.description) |description| {
        try w.print(".SH DESCRIPTION\n{f}\n", .{asLines(description.getShort())});
        if (description.getLong()) |long| {
            try w.print(".PP\n{f}\n", .{asLines(std.mem.trimEnd(u8, long, "\n"))});
        }
    }
    for (self.sections) |section| {
        try w.writeAll(".SH ");
        for (section.title) |c| try w.writeByte(std.ascii.toUpper(c));
        try w.writeByte('\n');
        const has_about = for (section.entries) |entry| {
            if (entry.about.len > 0) break true;
        } else false;
        for (section.entries) |entry| {
            if (section.is_code) {
                try w.print(".PP\n.nf\n.RS\n{f}\n.RE\n.fi\n", .{asLines(entry.name)});
            } else if (has_about) {
                // Without a line below it, the next name would stand there.
                try w.print(".TP\n\\fB{f}\\fR\n\\&{f}\n", .{
                    inLine(entry.name),
                    asLines(entry.about),
                });
            } else {
                try w.print("\\fB{f}\\fR\n.br\n", .{inLine(entry.name)});
            }
        }
    }
}

/// A text with lines of its own.
fn asLines(text: Text) Escaped {
    return .{ .text = text, .is_start = true };
}

/// A text after something else in the same line.
fn inLine(text: Text) Escaped {
    return .{ .text = text, .is_start = false };
}

/// Prints a text so that groff shows it as it is.
const Escaped = struct {
    text: Text,
    is_start: bool,

    pub fn format(self: Escaped, w: *Writer) Error!void {
        var is_start = self.is_start;
        for (self.text) |c| {
            switch (c) {
                // A command of groff, at the start of a line.
                '.' => try w.writeAll(if (is_start) "\\&." else "."),
                '\\' => try w.writeAll("\\e"),
                '-' => try w.writeAll("\\-"),
                '"' => try w.writeAll("\\(dq"),
                '\'' => try w.writeAll("\\(aq"),
                '`' => try w.writeAll("\\(ga"),
                '^' => try w.writeAll("\\(ha"),
                '~' => try w.writeAll("\\(ti"),
                else => try w.writeByte(c),
            }
            is_start = c == '\n';
        }
    }
};
