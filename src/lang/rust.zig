const std = @import("std");
const provider = @import("provider.zig");
const LanguageProvider = provider.LanguageProvider;
const ProjectInfo = provider.ProjectInfo;

pub const RustProvider: LanguageProvider = .{
    .name = "rust",
    .detectProject = detectProject,
    .extractTasks = extractTasks,
};

fn detectProject(io: std.Io, allocator: std.mem.Allocator, dir_path: []const u8) !ProjectInfo {
    var dir = std.Io.Dir.openDirAbsolute(io, dir_path, .{}) catch {
        return .{ .detected = false, .confidence = 0, .files_found = &.{} };
    };
    defer dir.close(io);

    var confidence: u8 = 0;
    var files = std.ArrayList([]const u8).empty;
    defer files.deinit(allocator);

    const markers = [_]struct { file: []const u8, points: u8 }{
        .{ .file = "Cargo.toml", .points = 70 },
        .{ .file = "Cargo.lock", .points = 30 },
        .{ .file = "rust-toolchain.toml", .points = 20 },
    };

    for (markers) |marker| {
        if (dir.access(io, marker.file, .{})) |_| {
            confidence += marker.points;
            try files.append(allocator, marker.file);
        } else |err| {
            if (err != error.FileNotFound) return err;
        }
    }

    return .{
        .detected = confidence > 0,
        .confidence = @min(confidence, 100),
        .files_found = try files.toOwnedSlice(allocator),
    };
}

/// Extract common Rust/Cargo tasks
fn extractTasks(_: std.Io, allocator: std.mem.Allocator, dir_path: []const u8) ![]LanguageProvider.TaskSuggestion {
    _ = dir_path;

    var tasks = std.ArrayList(LanguageProvider.TaskSuggestion).empty;
    errdefer {
        for (tasks.items) |task| {
            allocator.free(task.name);
            allocator.free(task.command);
            allocator.free(task.description);
        }
        tasks.deinit(allocator);
    }

    // Common Cargo tasks
    try tasks.append(allocator, .{
        .name = try allocator.dupe(u8, "build"),
        .command = try allocator.dupe(u8, "cargo build"),
        .description = try allocator.dupe(u8, "Build the project"),
    });

    try tasks.append(allocator, .{
        .name = try allocator.dupe(u8, "build-release"),
        .command = try allocator.dupe(u8, "cargo build --release"),
        .description = try allocator.dupe(u8, "Build with optimizations"),
    });

    try tasks.append(allocator, .{
        .name = try allocator.dupe(u8, "test"),
        .command = try allocator.dupe(u8, "cargo test"),
        .description = try allocator.dupe(u8, "Run all tests"),
    });

    try tasks.append(allocator, .{
        .name = try allocator.dupe(u8, "test-verbose"),
        .command = try allocator.dupe(u8, "cargo test -- --nocapture"),
        .description = try allocator.dupe(u8, "Run tests with output"),
    });

    try tasks.append(allocator, .{
        .name = try allocator.dupe(u8, "check"),
        .command = try allocator.dupe(u8, "cargo check"),
        .description = try allocator.dupe(u8, "Check for errors without building"),
    });

    try tasks.append(allocator, .{
        .name = try allocator.dupe(u8, "clippy"),
        .command = try allocator.dupe(u8, "cargo clippy"),
        .description = try allocator.dupe(u8, "Run Clippy linter"),
    });

    try tasks.append(allocator, .{
        .name = try allocator.dupe(u8, "fmt"),
        .command = try allocator.dupe(u8, "cargo fmt"),
        .description = try allocator.dupe(u8, "Format code with rustfmt"),
    });

    try tasks.append(allocator, .{
        .name = try allocator.dupe(u8, "fmt-check"),
        .command = try allocator.dupe(u8, "cargo fmt --check"),
        .description = try allocator.dupe(u8, "Check formatting without changing files"),
    });

    try tasks.append(allocator, .{
        .name = try allocator.dupe(u8, "doc"),
        .command = try allocator.dupe(u8, "cargo doc --no-deps"),
        .description = try allocator.dupe(u8, "Build documentation"),
    });

    try tasks.append(allocator, .{
        .name = try allocator.dupe(u8, "run"),
        .command = try allocator.dupe(u8, "cargo run"),
        .description = try allocator.dupe(u8, "Build and run the project"),
    });

    try tasks.append(allocator, .{
        .name = try allocator.dupe(u8, "clean"),
        .command = try allocator.dupe(u8, "cargo clean"),
        .description = try allocator.dupe(u8, "Remove build artifacts"),
    });

    return try tasks.toOwnedSlice(allocator);
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

test "RustProvider name" {
    try testing.expectEqualStrings("rust", RustProvider.name);
}
