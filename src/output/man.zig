//! The man page of a task, in the language of groff.

const std = @import("std");
const types = @import("../config/types.zig");
const Writer = std.Io.Writer;
const Error = Writer.Error;

/// The page has no date: zr does not know when the task was last changed, and without one the
/// same settings give the same page.
pub fn writePage(w: *Writer, task: *const types.Task) Error!void {
    try w.writeAll(".TH \"ZR\\-");
    for (task.name) |*c| {
        const upper = [_]u8{std.ascii.toUpper(c.*)};
        try w.print("{f}", .{Text{ .text = &upper, .is_inside = true }});
    }
    try w.writeAll("\" 1 \"\" \"\" \"ZR Manual\"\n");
    try w.print(".SH NAME\nzr\\-{f}", .{of(task.name)});
    if (task.description) |description| {
        const line = std.mem.sliceTo(description.getShort(), '\n');
        try w.print(" \\- {f}", .{of(line)});
    }
    try w.print("\n.SH SYNOPSIS\n\\fBzr run\\fR {f}", .{of(task.name)});
    for (task.task_params) |param| {
        const is_optional = param.default != null;
        const around: [2][]const u8 = if (is_optional) .{ "[", "]" } else .{ "", "" };
        const name = of(param.name);
        try w.print(" {s}{f}=\\fI{f}\\fR{s}", .{ around[0], name, name, around[1] });
    }
    try w.writeByte('\n');
    if (task.description) |description| {
        try w.print(".SH DESCRIPTION\n{f}\n", .{of(description.getShort())});
        if (description.getLong()) |long| try w.print(".PP\n{f}\n", .{of(long)});
    }
    try writeParams(w, task.task_params);
    if (task.examples) |examples| if (examples.len > 0) {
        try w.writeAll(".SH EXAMPLES\n");
        for (examples) |example| try writeCode(w, example);
    };
    if (task.cmd.len > 0) {
        try w.writeAll(".SH COMMAND\n");
        try writeCode(w, task.cmd);
    }
    try writeDependencies(w, task);
    if (task.outputs) |outputs| if (outputs.count() > 0) {
        try w.writeAll(".SH OUTPUTS\n");
        var each = outputs.iterator();
        while (each.next()) |output| {
            const name = of(output.key_ptr.*);
            try w.print(".TP\n\\fB{f}\\fR\n{f}\n", .{ name, of(output.value_ptr.*) });
        }
    };
    if (task.see_also) |names| if (names.len > 0) {
        try w.writeAll(".SH SEE ALSO\n");
        for (names, 1..) |name, count| {
            const comma = if (count < names.len) "," else "";
            try w.print("\\fBzr\\-{f}\\fR(1){s}\n", .{ of(name), comma });
        }
    };
}

fn writeParams(w: *Writer, params: []const types.TaskParam) Error!void {
    if (params.len == 0) return;
    try w.writeAll(".SH PARAMETERS\n");
    for (params) |param| {
        try w.print(".TP\n\\fB{f}\\fR", .{of(param.name)});
        if (param.default) |default| {
            try w.print(" (default: \\fI{f}\\fR)\n", .{of(default)});
        } else {
            try w.writeAll(" (required)\n");
        }
        if (param.description) |description| try w.print("{f}\n", .{of(description)});
    }
}

fn writeCode(w: *Writer, code: []const u8) Error!void {
    try w.print(".PP\n.nf\n.RS\n{f}\n.RE\n.fi\n", .{of(code)});
}

fn writeDependencies(w: *Writer, task: *const types.Task) Error!void {
    const kinds = [_]struct { []const u8, []const []const u8 }{
        .{ "At the same time", task.deps },
        .{ "One after the other", task.deps_serial },
        .{ "If there is such a task", task.deps_optional },
    };
    const count = task.deps.len + task.deps_serial.len + task.deps_optional.len;
    if (count + task.deps_if.len == 0) return;
    try w.writeAll(".SH DEPENDENCIES\n");
    for (kinds) |kind| {
        if (kind[1].len == 0) continue;
        try w.print(".TP\n{s}\n", .{kind[0]});
        for (kind[1], 1..) |name, number| {
            const end = if (number < kind[1].len) "," else "";
            try w.print("{f}{s}\n", .{ of(name), end });
        }
    }
    for (task.deps_if) |dep| {
        try w.print(".TP\nIf {f}\n{f}\n", .{ of(dep.condition), of(dep.task) });
    }
}

fn of(text: []const u8) Text {
    return .{ .text = text };
}

/// Prints a text so that groff shows it as it is.
const Text = struct {
    text: []const u8,
    /// Whether something stands before it in the line.
    is_inside: bool = false,

    pub fn format(self: Text, w: *Writer) Error!void {
        var is_start = !self.is_inside;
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

test "writePage" {
    const gpa = std.testing.allocator;
    const task: types.Task = .{
        .name = "make.all",
        .cmd = "echo 'a\\b' \"c\"\n.x --y `z`",
        .description = .{ .rich = .{ .short = "Makes it", .long = ".all of it\n\nand more" } },
        .examples = &.{"zr run make.all v=1"},
        .see_also = &.{ "a-b", "c" },
        .deps = &.{ "one", "two" },
        .deps_if = &.{.{ .task = "three", .condition = "env.CI == \"1\"" }},
        .task_params = &.{
            .{ .name = "v", .description = "Which" }, .{ .name = "w", .default = "~/x" },
        },
    };
    const expected =
        \\.TH "ZR\-MAKE.ALL" 1 "" "" "ZR Manual"
        \\.SH NAME
        \\zr\-make.all \- Makes it
        \\.SH SYNOPSIS
        \\\fBzr run\fR make.all v=\fIv\fR [w=\fIw\fR]
        \\.SH DESCRIPTION
        \\Makes it
        \\.PP
        \\\&.all of it
        \\
        \\and more
        \\.SH PARAMETERS
        \\.TP
        \\\fBv\fR (required)
        \\Which
        \\.TP
        \\\fBw\fR (default: \fI\(ti/x\fR)
        \\.SH EXAMPLES
        \\.PP
        \\.nf
        \\.RS
        \\zr run make.all v=1
        \\.RE
        \\.fi
        \\.SH COMMAND
        \\.PP
        \\.nf
        \\.RS
        \\echo \(aqa\eb\(aq \(dqc\(dq
        \\\&.x \-\-y \(gaz\(ga
        \\.RE
        \\.fi
        \\.SH DEPENDENCIES
        \\.TP
        \\At the same time
        \\one,
        \\two
        \\.TP
        \\If env.CI == \(dq1\(dq
        \\three
        \\.SH SEE ALSO
        \\\fBzr\-a\-b\fR(1),
        \\\fBzr\-c\fR(1)
        \\
    ;
    var page: Writer.Allocating = .init(gpa);
    defer page.deinit();
    try writePage(&page.writer, &task);
    try std.testing.expectEqualStrings(expected, page.written());
}
