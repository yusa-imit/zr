//! What zr says about the tasks that it has run: a line for each, a table, JSON, or XML for JUnit.

const std = @import("std");
const color = @import("../output/color.zig");
const columns = @import("../output/columns.zig");
const printSummary = @import("../output/progress.zig").printSummary;
const TaskResult = @import("../exec/scheduler.zig").TaskResult;
const Writer = std.Io.Writer;
const Error = Writer.Error;
const Report = @This();

results: []const TaskResult,
is_success: bool,
elapsed_ms: u64,

const Counts = struct { passed: usize = 0, failed: usize = 0, skipped: usize = 0 };

fn count(self: *const Report) Counts {
    var counts: Counts = .{};
    for (self.results) |result| {
        const counter = if (result.skipped != null)
            &counts.skipped
        else if (result.success) &counts.passed else &counts.failed;
        counter.* += 1;
    }
    return counts;
}

/// A line for each task, after `indent`, and one for all if there are more. What went wrong goes to
/// `ew`, where it is to be seen with `--quiet` too.
pub fn printLines(
    self: *const Report,
    comptime indent: []const u8,
    w: *Writer,
    ew: *Writer,
    use_color: bool,
) Error!void {
    for (self.results) |*result| {
        const out = if (result.success) w else ew;
        try out.writeAll(indent);
        try printMark(result, out, use_color);
        try out.print("{s} ", .{result.task_name});
        try color.printDim(out, use_color, "({f})\n", .{Reason{ .result = result }});
    }
    if (self.results.len < 2) return;
    const counts = self.count();
    const elapsed = self.elapsed_ms;
    try w.writeAll(indent);
    try printSummary(w, use_color, counts.passed, counts.failed, counts.skipped, elapsed);
}

/// The same in columns.
pub fn printTable(self: *const Report, w: *Writer, use_color: bool) Error!void {
    try color.printBold(w, use_color, "Run Summary\n", .{});
    var width: usize = 0;
    for (self.results) |*result| width = @max(width, columns.widthOf(result.task_name));
    for (self.results) |*result| {
        try w.writeAll("  ");
        try printMark(result, w, use_color);
        try w.print("{f}  ", .{columns.pad(result.task_name, width)});
        try color.printDim(w, use_color, "{f}\n", .{Reason{ .result = result }});
    }
}

fn printMark(result: *const TaskResult, w: *Writer, use_color: bool) Error!void {
    if (!result.success) return color.printError(w, use_color, "", .{});
    if (result.skipped != null) return color.printDim(w, use_color, "- ", .{});
    try color.printSuccess(w, use_color, "", .{});
}

/// How the task ended, or why it did not run.
const Reason = struct {
    result: *const TaskResult,

    pub fn format(self: Reason, w: *Writer) Error!void {
        const result = self.result;
        if (result.skipped) |skipped| return w.writeAll(skipped.text());
        if (result.success) {
            try w.print("{d}ms", .{result.duration_ms});
        } else {
            try w.print("exit: {d}", .{result.exit_code});
        }
        if (result.retry_count > 0) try w.print(", {d} tries", .{result.retry_count + 1});
    }
};

pub fn writeJson(self: *const Report, w: *Writer) Error!void {
    var json: std.json.Stringify = .{ .writer = w };
    try json.beginObject();
    try json.objectField("success");
    try json.write(self.is_success);
    try json.objectField("elapsed_ms");
    try json.write(self.elapsed_ms);
    try json.objectField("tasks");
    try json.beginArray();
    for (self.results) |result| {
        try json.beginObject();
        try json.objectField("name");
        try json.write(result.task_name);
        try json.objectField("success");
        try json.write(result.success);
        try json.objectField("exit_code");
        try json.write(result.exit_code);
        try json.objectField("duration_ms");
        try json.write(result.duration_ms);
        if (result.retry_count > 0) {
            try json.objectField("tries");
            try json.write(result.retry_count + 1);
        }
        try json.objectField("skipped");
        try json.write(result.skipped != null);
        if (result.skipped) |skipped| {
            try json.objectField("reason");
            try json.write(skipped.text());
        }
        try json.endObject();
    }
    try json.endArray();
    try json.endObject();
    try w.writeByte('\n');
}

/// `title` is what was asked for.
pub fn writeXml(self: *const Report, w: *Writer, title: []const u8) Error!void {
    const counts = self.count();
    const numbers = "tests=\"{d}\" failures=\"{d}\" errors=\"0\" skipped=\"{d}\" time=\"{f}\">\n";
    const all: Seconds = .{ .ms = self.elapsed_ms };
    const args = .{ self.results.len, counts.failed, counts.skipped, all };
    try w.writeAll("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n");
    try w.print("<testsuites name=\"zr\" " ++ numbers, args);
    try w.print("  <testsuite name=\"{f}\" " ++ numbers, .{Escaped{ .text = title }} ++ args);
    for (self.results) |*result| {
        const name: Escaped = .{ .text = result.task_name };
        const seconds: Seconds = .{ .ms = result.duration_ms };
        const start = "    <testcase name=\"{f}\" classname=\"zr.task\" time=\"{f}\"";
        try w.print(start, .{ name, seconds });
        const reason: Reason = .{ .result = result };
        if (result.skipped != null) {
            try w.print(">\n      <skipped message=\"{f}\"/>\n    </testcase>\n", .{reason});
        } else if (!result.success) {
            const failure = ">\n      <failure message=\"{f}\" type=\"ExecutionFailure\"/>\n";
            try w.print(failure ++ "    </testcase>\n", .{reason});
        } else {
            try w.writeAll("/>\n");
        }
    }
    try w.writeAll("  </testsuite>\n</testsuites>\n");
}

const Seconds = struct {
    ms: u64,

    pub fn format(self: Seconds, w: *Writer) Error!void {
        try w.print("{d}.{d:0>3}", .{ self.ms / 1000, self.ms % 1000 });
    }
};

/// A text in an attribute of XML.
const Escaped = struct {
    text: []const u8,

    pub fn format(self: Escaped, w: *Writer) Error!void {
        for (self.text) |c| switch (c) {
            '&' => try w.writeAll("&amp;"),
            '<' => try w.writeAll("&lt;"),
            '>' => try w.writeAll("&gt;"),
            '"' => try w.writeAll("&quot;"),
            // XML has no way to write the others below a space.
            '\t', '\n', '\r' => try w.print("&#{d};", .{c}),
            0...8, 11, 12, 14...31 => try w.writeByte('?'),
            else => try w.writeByte(c),
        };
    }
};
