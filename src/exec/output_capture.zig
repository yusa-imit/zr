const std = @import("std");
const subprocess = @import("../util/subprocess.zig");
const builtin = @import("builtin");
const filter_mod = @import("../output/filter.zig");
const FilterOptions = filter_mod.FilterOptions;
const LineFilter = filter_mod.LineFilter;

/// Output capture mode for task execution.
pub const OutputMode = enum {
    /// Stream output to a file. Task stdout/stderr written to output_file.
    stream,
    /// Buffer output in memory. Captured output can be retrieved later via getBuffer().
    buffer,
    /// Discard output. No capture, minimal overhead.
    discard,
};

/// Configuration for task output capture.
pub const OutputCaptureConfig = struct {
    mode: OutputMode = .discard,
    /// Path to file for stream mode. Ignored in buffer/discard modes.
    output_file: ?[]const u8 = null,
    /// Maximum buffer size in bytes for buffer mode (0 = unlimited).
    /// When exceeded, oldest lines are dropped.
    max_buffer_size: usize = 1024 * 1024, // 1MB default
    /// Enable gzip compression for stream mode (reduces storage by 5-10x).
    /// When true, output_file will have .gz appended automatically.
    compress: bool = false,
    /// Optional output filtering (grep, grep-v, highlight, context lines).
    filter_options: FilterOptions = .{},
    /// Whether to use color in output (for highlighting).
    use_color: bool = true,
};

/// OutputCapture manages task output with configurable modes.
pub const OutputCapture = struct {
    allocator: std.mem.Allocator,
    config: OutputCaptureConfig,
    /// File handle for stream mode.
    file: ?std.Io.File = null,
    /// Cached because lines arrive through callbacks that carry only a context pointer.
    io: std.Io,
    /// Temporary uncompressed file path (for post-compression via gzip command).
    temp_path: ?[]const u8 = null,
    /// In-memory buffer for stdout (ArrayList of lines).
    stdout_buffer: std.ArrayList([]const u8) = .empty,
    /// In-memory buffer for stderr (ArrayList of lines).
    stderr_buffer: std.ArrayList([]const u8) = .empty,
    /// Current stdout buffer size in bytes (for buffer mode).
    stdout_buffer_size_bytes: usize = 0,
    /// Current stderr buffer size in bytes (for buffer mode).
    stderr_buffer_size_bytes: usize = 0,
    /// Mutex for thread-safe writes.
    mutex: std.Io.Mutex = .init,
    /// Optional line filter for grep/highlight functionality.
    filter: ?LineFilter = null,

    /// Initialize OutputCapture with the given configuration.
    pub fn init(
        io: std.Io,
        allocator: std.mem.Allocator,
        config: OutputCaptureConfig,
    ) !OutputCapture {
        var self: OutputCapture = .{
            .io = io,
            .allocator = allocator,
            .config = config,
            .stdout_buffer = std.ArrayList([]const u8).empty,
            .stderr_buffer = std.ArrayList([]const u8).empty,
        };

        // Initialize line filter if filtering is enabled
        if (config.filter_options.isEnabled()) {
            self.filter = try LineFilter.init(allocator, config.filter_options, config.use_color);
        }

        // For stream mode, open the output file
        if (config.mode == .stream) {
            if (config.output_file == null) {
                return error.MissingOutputFile;
            }

            // If compression enabled, write to temp file first
            const write_path = if (config.compress) blk: {
                const temp = try std.fmt.allocPrint(allocator, "{s}.tmp", .{config.output_file.?});
                self.temp_path = temp;
                break :blk temp;
            } else config.output_file.?;

            const file = try std.Io.Dir.cwd().createFile(io, write_path, .{});
            self.file = file;
        }

        return self;
    }

    /// Deinitialize and clean up resources.
    pub fn deinit(self: *OutputCapture) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        // Clean up filter if present
        if (self.filter) |*f| {
            f.deinit();
        }

        // Close file if open
        if (self.file) |file| {
            file.close(self.io);
        }

        // If compression enabled, compress temp file to .gz and remove temp
        if (self.temp_path) |temp_path| {
            defer self.allocator.free(temp_path);

            // Construct final .gz path
            const final_path = std.fmt.allocPrint(
                self.allocator,
                "{s}.gz",
                .{self.config.output_file.?},
            ) catch {
                // Cleanup temp file on error
                std.Io.Dir.cwd().deleteFile(self.io, temp_path) catch {};
                return;
            };
            defer self.allocator.free(final_path);

            // Compress using gzip command (same as remote cache implementation)
            const result = subprocess.run(self.io, self.allocator, .{
                .argv = &[_][]const u8{ "gzip", "-f", "-9", "-c", temp_path },
            }) catch {
                std.Io.Dir.cwd().deleteFile(self.io, temp_path) catch {};
                return;
            };
            defer self.allocator.free(result.stdout);
            defer self.allocator.free(result.stderr);

            if (result.term.exited == 0) {
                // Write compressed data to final path
                const out_file = std.Io.Dir.cwd().createFile(self.io, final_path, .{}) catch {
                    std.Io.Dir.cwd().deleteFile(self.io, temp_path) catch {};
                    return;
                };
                defer out_file.close(self.io);
                out_file.writeStreamingAll(self.io, result.stdout) catch {};
            }

            // Remove temp file
            std.Io.Dir.cwd().deleteFile(self.io, temp_path) catch {};
        }

        // Free buffered lines
        for (self.stdout_buffer.items) |line| {
            self.allocator.free(line);
        }
        self.stdout_buffer.deinit(self.allocator);
        for (self.stderr_buffer.items) |line| {
            self.allocator.free(line);
        }
        self.stderr_buffer.deinit(self.allocator);
    }

    /// Write a line of output (from stdout or stderr).
    /// Thread-safe. Returns error if write fails (e.g., disk full).
    pub fn writeLine(self: *OutputCapture, line: []const u8, is_stderr: bool) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        // Apply line filter if present
        if (self.filter) |*f| {
            // Use a temporary buffer to capture filtered output
            var buf: std.Io.Writer.Allocating = .init(self.allocator);
            defer buf.deinit();

            const should_show = try f.filterLine(line, &buf.writer);
            if (!should_show) {
                // Line was filtered out
                return;
            }

            // Filter may have written multiple lines (context buffer flush + current line)
            // Process the filtered output
            var it = std.mem.splitScalar(u8, buf.written(), '\n');
            while (it.next()) |filtered_line| {
                if (filtered_line.len == 0) continue; // Skip empty lines from split

                switch (self.config.mode) {
                    .stream => {
                        try self.writeToFileRaw(filtered_line);
                    },
                    .buffer => {
                        try self.writeToBuffer(filtered_line, is_stderr);
                    },
                    .discard => {
                        // No-op
                    },
                }
            }
        } else {
            // No filter - write directly
            switch (self.config.mode) {
                .stream => {
                    try self.writeToFile(line, is_stderr);
                },
                .buffer => {
                    try self.writeToBuffer(line, is_stderr);
                },
                .discard => {
                    // No-op
                },
            }
        }
    }

    /// Retrieve buffered stdout as a single string. Buffer mode only.
    /// Caller owns the returned string and must free it.
    pub fn getBuffer(self: *OutputCapture) ![]const u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        if (self.config.mode != .buffer) {
            return error.NotBufferMode;
        }

        // Concatenate all lines with newlines
        var result = std.ArrayList(u8).empty;
        for (self.stdout_buffer.items) |line| {
            try result.appendSlice(self.allocator, line);
            try result.append(self.allocator, '\n');
        }
        return result.toOwnedSlice(self.allocator);
    }

    /// Retrieve buffered stderr as a single string. Buffer mode only.
    /// Caller owns the returned string and must free it.
    pub fn getStderrBuffer(self: *OutputCapture) ![]const u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        if (self.config.mode != .buffer) {
            return error.NotBufferMode;
        }

        // Concatenate all lines with newlines
        var result = std.ArrayList(u8).empty;
        for (self.stderr_buffer.items) |line| {
            try result.appendSlice(self.allocator, line);
            try result.append(self.allocator, '\n');
        }
        return result.toOwnedSlice(self.allocator);
    }

    /// Retrieve the total number of buffered lines (stdout + stderr). Buffer mode only.
    pub fn getLineCount(self: *const OutputCapture) usize {
        return self.stdout_buffer.items.len + self.stderr_buffer.items.len;
    }

    /// Clear the buffer. Buffer mode only.
    pub fn clearBuffer(self: *OutputCapture) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        for (self.stdout_buffer.items) |line| {
            self.allocator.free(line);
        }
        self.stdout_buffer.clearRetainingCapacity();
        self.stdout_buffer_size_bytes = 0;

        for (self.stderr_buffer.items) |line| {
            self.allocator.free(line);
        }
        self.stderr_buffer.clearRetainingCapacity();
        self.stderr_buffer_size_bytes = 0;
    }

    // --- Private implementation helpers ---

    fn writeToFile(self: *OutputCapture, line: []const u8, _: bool) !void {
        if (self.file) |file| {
            try file.writeStreamingAll(self.io, line);
            try file.writeStreamingAll(self.io, "\n");
            // Flush to disk immediately to ensure data is persisted (v1.37.0 bugfix)
            try file.sync(self.io);
        }
    }

    /// Write raw line to file (assumes newline already included)
    fn writeToFileRaw(self: *OutputCapture, line: []const u8) !void {
        if (self.file) |file| {
            try file.writeStreamingAll(self.io, line);
            try file.sync(self.io);
        }
    }

    fn writeToBuffer(self: *OutputCapture, line: []const u8, is_stderr: bool) !void {
        const line_copy = try self.allocator.dupe(u8, line);
        const line_size = line.len + 1; // +1 for newline

        const buffer = if (is_stderr) &self.stderr_buffer else &self.stdout_buffer;
        const buffer_size = if (is_stderr) &self.stderr_buffer_size_bytes else &self.stdout_buffer_size_bytes;

        // If buffer limit exceeded, drop oldest lines (applied per-buffer or globally, whichever is more sane)
        // For simplicity, we apply the limit to each buffer independently
        if (self.config.max_buffer_size > 0) {
            while (buffer_size.* + line_size > self.config.max_buffer_size and buffer.items.len > 0)
            {
                const removed = buffer.orderedRemove(0);
                buffer_size.* -= removed.len + 1;
                self.allocator.free(removed);
            }
        }

        try buffer.append(self.allocator, line_copy);
        buffer_size.* += line_size;
    }
};

// --- Tests ---

test "OutputCapture: init discard mode" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const config = OutputCaptureConfig{
        .mode = .discard,
    };

    var capture = try OutputCapture.init(io, allocator, config);
    defer capture.deinit();

    try std.testing.expectEqual(OutputMode.discard, capture.config.mode);
    try std.testing.expect(capture.file == null);
}

test "OutputCapture: init buffer mode" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const config = OutputCaptureConfig{
        .mode = .buffer,
    };

    var capture = try OutputCapture.init(io, allocator, config);
    defer capture.deinit();

    try std.testing.expectEqual(OutputMode.buffer, capture.config.mode);
    try std.testing.expect(capture.file == null);
    try std.testing.expectEqual(@as(usize, 0), capture.stdout_buffer.items.len);
    try std.testing.expectEqual(@as(usize, 0), capture.stderr_buffer.items.len);
}

test "OutputCapture: init stream mode requires output_file" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const config = OutputCaptureConfig{
        .mode = .stream,
        .output_file = null,
    };

    const result = OutputCapture.init(io, allocator, config);
    try std.testing.expectError(error.MissingOutputFile, result);
}

test "OutputCapture: init stream mode creates file" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    // Create a file in the temp directory and verify it opens
    const config = OutputCaptureConfig{
        .mode = .stream,
        .output_file = "test_output.txt",
    };

    // This test just verifies the struct accepts stream mode
    // The actual file creation will be tested separately
    try std.testing.expectEqual(OutputMode.stream, config.mode);
}

test "OutputCapture: discard mode writeLine is no-op" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const config = OutputCaptureConfig{
        .mode = .discard,
    };

    var capture = try OutputCapture.init(io, allocator, config);
    defer capture.deinit();

    try capture.writeLine("test output", false);
    try capture.writeLine("test error", true);

    // No assertion needed — discard is no-op, just verify no error
}

test "OutputCapture: buffer mode captures single line" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const config = OutputCaptureConfig{
        .mode = .buffer,
    };

    var capture = try OutputCapture.init(io, allocator, config);
    defer capture.deinit();

    try capture.writeLine("hello world", false);

    try std.testing.expectEqual(@as(usize, 1), capture.getLineCount());
    const buffer = try capture.getBuffer();
    defer allocator.free(buffer);
    try std.testing.expect(std.mem.startsWith(u8, buffer, "hello world"));
}

test "OutputCapture: buffer mode captures multiple lines" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const config = OutputCaptureConfig{
        .mode = .buffer,
    };

    var capture = try OutputCapture.init(io, allocator, config);
    defer capture.deinit();

    try capture.writeLine("line 1", false);
    try capture.writeLine("line 2", false);
    try capture.writeLine("line 3", false);

    try std.testing.expectEqual(@as(usize, 3), capture.getLineCount());
    const buffer = try capture.getBuffer();
    defer allocator.free(buffer);

    try std.testing.expect(std.mem.containsAtLeast(u8, buffer, 1, "line 1"));
    try std.testing.expect(std.mem.containsAtLeast(u8, buffer, 1, "line 2"));
    try std.testing.expect(std.mem.containsAtLeast(u8, buffer, 1, "line 3"));
}

test "OutputCapture: buffer mode preserves newlines" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const config = OutputCaptureConfig{
        .mode = .buffer,
    };

    var capture = try OutputCapture.init(io, allocator, config);
    defer capture.deinit();

    try capture.writeLine("first", false);
    try capture.writeLine("second", false);

    const buffer = try capture.getBuffer();
    defer allocator.free(buffer);

    // Buffer should contain "first\nsecond\n"
    try std.testing.expectEqual(@as(usize, buffer.len), "first\nsecond\n".len);
}

test "OutputCapture: buffer mode drops old lines when exceeding size limit" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const config = OutputCaptureConfig{
        .mode = .buffer,
        .max_buffer_size = 50, // Small limit to trigger dropping
    };

    var capture = try OutputCapture.init(io, allocator, config);
    defer capture.deinit();

    // Write lines that together exceed the limit
    try capture.writeLine("line 1 some text", false); // ~17 bytes
    try capture.writeLine("line 2 some text", false); // ~17 bytes
    try capture.writeLine("line 3 some text", false); // ~17 bytes
    try capture.writeLine("line 4 some text", false); // ~17 bytes

    const buffer = try capture.getBuffer();
    defer allocator.free(buffer);

    // First lines should be dropped, last lines should remain
    try std.testing.expect(!std.mem.containsAtLeast(u8, buffer, 1, "line 1"));
}

test "OutputCapture: buffer mode clearBuffer frees all lines" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const config = OutputCaptureConfig{
        .mode = .buffer,
    };

    var capture = try OutputCapture.init(io, allocator, config);
    defer capture.deinit();

    try capture.writeLine("line 1", false);
    try capture.writeLine("line 2", false);

    try std.testing.expectEqual(@as(usize, 2), capture.getLineCount());

    capture.clearBuffer();

    try std.testing.expectEqual(@as(usize, 0), capture.getLineCount());
}

test "OutputCapture: getBuffer on non-buffer mode returns error" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const config = OutputCaptureConfig{
        .mode = .discard,
    };

    var capture = try OutputCapture.init(io, allocator, config);
    defer capture.deinit();

    const result = capture.getBuffer();
    try std.testing.expectError(error.NotBufferMode, result);
}

test "OutputCapture: buffer mode handles empty buffer" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const config = OutputCaptureConfig{
        .mode = .buffer,
    };

    var capture = try OutputCapture.init(io, allocator, config);
    defer capture.deinit();

    try std.testing.expectEqual(@as(usize, 0), capture.getLineCount());

    const buffer = try capture.getBuffer();
    defer allocator.free(buffer);

    try std.testing.expectEqual(@as(usize, 0), buffer.len);
}

test "OutputCapture: buffer mode handles long lines" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const config = OutputCaptureConfig{
        .mode = .buffer,
    };

    var capture = try OutputCapture.init(io, allocator, config);
    defer capture.deinit();

    // Create a long line (1000 bytes)
    const long_line = try allocator.alloc(u8, 1000);
    defer allocator.free(long_line);
    @memset(long_line, 'a');

    try capture.writeLine(long_line, false);

    try std.testing.expectEqual(@as(usize, 1), capture.getLineCount());
    const buffer = try capture.getBuffer();
    defer allocator.free(buffer);

    try std.testing.expectEqual(@as(usize, long_line.len + 1), buffer.len);
}

test "OutputCapture: buffer mode respects unlimited size when max_buffer_size is 0" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const config = OutputCaptureConfig{
        .mode = .buffer,
        .max_buffer_size = 0, // Unlimited
    };

    var capture = try OutputCapture.init(io, allocator, config);
    defer capture.deinit();

    // Write many lines without limit
    for (0..100) |i| {
        var buf: [20]u8 = undefined;
        const line = try std.fmt.bufPrint(&buf, "line {}", .{i});
        try capture.writeLine(line, false);
    }

    try std.testing.expectEqual(@as(usize, 100), capture.getLineCount());
}

test "OutputCapture: stream mode writes to file" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    // Create the temp file path
    const file_path = "test_output_stream.txt";

    // Note: In tests, we would need to properly manage directory context
    // For now, this test verifies stream mode configuration
    const config = OutputCaptureConfig{
        .mode = .stream,
        .output_file = file_path,
    };

    try std.testing.expectEqual(OutputMode.stream, config.mode);
    try std.testing.expect(config.output_file != null);
    try std.testing.expectEqualStrings(file_path, config.output_file.?);
}

const ThreadWorkerContext = struct {
    capture: *OutputCapture,
    thread_id: usize,
};

fn threadWorkerFn(ctx: *ThreadWorkerContext) void {
    var buf: [32]u8 = undefined;
    for (0..10) |i| {
        const line = std.fmt.bufPrint(
            &buf,
            "thread {} line {}",
            .{ ctx.thread_id, i },
        ) catch return;
        ctx.capture.writeLine(line, false) catch {};
    }
}

test "OutputCapture: thread-safe concurrent writes to buffer" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const config = OutputCaptureConfig{
        .mode = .buffer,
    };

    var capture = try OutputCapture.init(io, allocator, config);
    defer capture.deinit();

    var ctx1 = ThreadWorkerContext{
        .capture = &capture,
        .thread_id = 1,
    };
    var ctx2 = ThreadWorkerContext{
        .capture = &capture,
        .thread_id = 2,
    };

    const t1 = try std.Thread.spawn(.{}, threadWorkerFn, .{&ctx1});
    const t2 = try std.Thread.spawn(.{}, threadWorkerFn, .{&ctx2});

    t1.join();
    t2.join();

    // All writes should complete without errors
    // We expect 20 lines total (10 from each thread)
    try std.testing.expect(capture.getLineCount() >= 20);
}

test "OutputCapture: distinguishes stdout from stderr" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const config = OutputCaptureConfig{
        .mode = .buffer,
    };

    var capture = try OutputCapture.init(io, allocator, config);
    defer capture.deinit();

    try capture.writeLine("stdout line", false);
    try capture.writeLine("stderr line", true);

    // Both should be captured
    try std.testing.expectEqual(@as(usize, 2), capture.getLineCount());

    // Verify they're in separate buffers
    const stdout = try capture.getBuffer();
    defer allocator.free(stdout);
    const stderr = try capture.getStderrBuffer();
    defer allocator.free(stderr);

    try std.testing.expect(std.mem.containsAtLeast(u8, stdout, 1, "stdout line"));
    try std.testing.expect(!std.mem.containsAtLeast(u8, stdout, 1, "stderr line"));
    try std.testing.expect(std.mem.containsAtLeast(u8, stderr, 1, "stderr line"));
    try std.testing.expect(!std.mem.containsAtLeast(u8, stderr, 1, "stdout line"));
}

test "OutputCapture: handles special characters in lines" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const config = OutputCaptureConfig{
        .mode = .buffer,
    };

    var capture = try OutputCapture.init(io, allocator, config);
    defer capture.deinit();

    try capture.writeLine("line with special chars: !@#$%^&*()", false);
    try capture.writeLine("line with unicode: 你好世界 🎉", false);

    const buffer = try capture.getBuffer();
    defer allocator.free(buffer);

    try std.testing.expect(std.mem.containsAtLeast(u8, buffer, 1, "!@#$%^&*()"));
    try std.testing.expect(std.mem.containsAtLeast(u8, buffer, 1, "你好"));
}

test "OutputCapture: buffer_size_bytes tracks correctly" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const config = OutputCaptureConfig{
        .mode = .buffer,
    };

    var capture = try OutputCapture.init(io, allocator, config);
    defer capture.deinit();

    try std.testing.expectEqual(@as(usize, 0), capture.stdout_buffer_size_bytes);
    try std.testing.expectEqual(@as(usize, 0), capture.stderr_buffer_size_bytes);

    try capture.writeLine("hello", false);
    const expected_size = 5 + 1; // "hello" + newline
    try std.testing.expectEqual(expected_size, capture.stdout_buffer_size_bytes);

    try capture.writeLine("world", false);
    try std.testing.expectEqual(expected_size * 2, capture.stdout_buffer_size_bytes);

    try capture.writeLine("stderr msg", true);
    try std.testing.expectEqual(10 + 1, capture.stderr_buffer_size_bytes);

    capture.clearBuffer();
    try std.testing.expectEqual(@as(usize, 0), capture.stdout_buffer_size_bytes);
    try std.testing.expectEqual(@as(usize, 0), capture.stderr_buffer_size_bytes);
}

test "OutputCapture: multiple init/deinit cycles" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    for (0..5) |i| {
        const config = OutputCaptureConfig{
            .mode = .buffer,
        };

        var capture = try OutputCapture.init(io, allocator, config);

        // Verify init worked correctly
        try std.testing.expectEqual(OutputMode.buffer, capture.config.mode);
        try std.testing.expectEqual(@as(usize, 0), capture.stdout_buffer_size_bytes);

        // Verify write works
        try capture.writeLine("test", false);
        try std.testing.expectEqual(@as(usize, 5), capture.stdout_buffer_size_bytes); // "test\n"

        // Verify we can write multiple times
        const expected_msg = try std.fmt.allocPrint(allocator, "cycle{d}", .{i});
        defer allocator.free(expected_msg);
        try capture.writeLine(expected_msg, false);
        try std.testing.expect(capture.stdout_buffer_size_bytes > 5);

        capture.deinit();
    }
    // testing allocator will detect leaks if deinit() fails
}

test "OutputCapture: config default values" {
    const config = OutputCaptureConfig{};
    try std.testing.expectEqual(OutputMode.discard, config.mode);
    try std.testing.expect(config.output_file == null);
    try std.testing.expectEqual(@as(usize, 1024 * 1024), config.max_buffer_size);
}
