const std = @import("std");
const provider = @import("provider.zig");
const LanguageProvider = provider.LanguageProvider;
const ProjectInfo = provider.ProjectInfo;

pub const RubyProvider: LanguageProvider = .{
    .name = "ruby",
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
        .{ .file = "Gemfile", .points = 70 },
        .{ .file = "Gemfile.lock", .points = 30 },
        .{ .file = "Rakefile", .points = 40 },
        .{ .file = ".ruby-version", .points = 30 },
        .{ .file = ".ruby-gemset", .points = 20 },
        .{ .file = "config.ru", .points = 25 },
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

/// Extract common Ruby tasks (bundle, rake, test, etc.)
fn extractTasks(io: std.Io, allocator: std.mem.Allocator, dir_path: []const u8) ![]LanguageProvider.TaskSuggestion {
    var dir = std.Io.Dir.openDirAbsolute(io, dir_path, .{}) catch return &.{};
    defer dir.close(io);

    var tasks = std.ArrayList(LanguageProvider.TaskSuggestion).empty;
    errdefer {
        for (tasks.items) |task| {
            allocator.free(task.name);
            allocator.free(task.command);
            allocator.free(task.description);
        }
        tasks.deinit(allocator);
    }

    // Check for Rakefile to extract Rake tasks
    const has_rakefile = blk: {
        dir.access(io, "Rakefile", .{}) catch |err| {
            if (err == error.FileNotFound) break :blk false;
            return err;
        };
        break :blk true;
    };

    const has_gemfile = blk: {
        dir.access(io, "Gemfile", .{}) catch |err| {
            if (err == error.FileNotFound) break :blk false;
            return err;
        };
        break :blk true;
    };

    // Common Ruby tasks
    if (has_gemfile) {
        try tasks.append(allocator, .{
            .name = try allocator.dupe(u8, "install"),
            .command = try allocator.dupe(u8, "bundle install"),
            .description = try allocator.dupe(u8, "Install Ruby gem dependencies"),
        });

        try tasks.append(allocator, .{
            .name = try allocator.dupe(u8, "update"),
            .command = try allocator.dupe(u8, "bundle update"),
            .description = try allocator.dupe(u8, "Update Ruby gems"),
        });
    }

    if (has_rakefile) {
        try tasks.append(allocator, .{
            .name = try allocator.dupe(u8, "rake"),
            .command = try allocator.dupe(u8, "rake"),
            .description = try allocator.dupe(u8, "Run default Rake task"),
        });

        try tasks.append(allocator, .{
            .name = try allocator.dupe(u8, "test"),
            .command = try allocator.dupe(u8, "rake test"),
            .description = try allocator.dupe(u8, "Run tests with Rake"),
        });
    }

    // RSpec tests
    const has_spec = blk: {
        dir.access(io, "spec", .{}) catch |err| {
            if (err == error.FileNotFound) break :blk false;
            return err;
        };
        break :blk true;
    };

    if (has_spec) {
        try tasks.append(allocator, .{
            .name = try allocator.dupe(u8, "spec"),
            .command = try allocator.dupe(u8, "bundle exec rspec"),
            .description = try allocator.dupe(u8, "Run RSpec tests"),
        });
    }

    // Rails-specific tasks
    const has_rails = blk: {
        dir.access(io, "bin/rails", .{}) catch |err| {
            if (err == error.FileNotFound) break :blk false;
            return err;
        };
        break :blk true;
    };

    if (has_rails) {
        try tasks.append(allocator, .{
            .name = try allocator.dupe(u8, "server"),
            .command = try allocator.dupe(u8, "bundle exec rails server"),
            .description = try allocator.dupe(u8, "Start Rails development server"),
        });

        try tasks.append(allocator, .{
            .name = try allocator.dupe(u8, "console"),
            .command = try allocator.dupe(u8, "bundle exec rails console"),
            .description = try allocator.dupe(u8, "Start Rails console"),
        });

        try tasks.append(allocator, .{
            .name = try allocator.dupe(u8, "db-migrate"),
            .command = try allocator.dupe(u8, "bundle exec rails db:migrate"),
            .description = try allocator.dupe(u8, "Run database migrations"),
        });
    }

    return try tasks.toOwnedSlice(allocator);
}

test "RubyProvider basic" {
    try std.testing.expectEqualStrings("ruby", RubyProvider.name);
}

test "RubyProvider extractTasks" {
    const allocator = std.testing.allocator;

    // Test with non-existent directory (should return empty array)
    const tasks = try RubyProvider.extractTasks.?(std.testing.io, allocator, "/nonexistent");
    defer {
        for (tasks) |task| {
            allocator.free(task.name);
            allocator.free(task.command);
            allocator.free(task.description);
        }
        allocator.free(tasks);
    }

    // Should return empty array for non-existent directory
    try std.testing.expect(tasks.len == 0);
}
