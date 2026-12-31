const std = @import("std");
const color = @import("../output/color.zig");
const platform = @import("../util/platform.zig");
const cache = @import("../exec/cache.zig");
const history = @import("../history/store.zig");
const multirepo_synthetic = @import("../multirepo/synthetic.zig");

pub const CleanOptions = struct {
    all: bool = false,
    cache: bool = false,
    history: bool = false,
    toolchains: bool = false,
    plugins: bool = false,
    synthetic: bool = false,
    dry_run: bool = false,
};

pub fn cmdClean(
    io: std.Io,
    allocator: std.mem.Allocator,
    args: []const []const u8,
    w: *std.Io.Writer,
    ew: *std.Io.Writer,
    use_color: bool,
) !u8 {
    var opts = CleanOptions{};

    // Parse args
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--all") or std.mem.eql(u8, arg, "-a")) {
            opts.all = true;
        } else if (std.mem.eql(u8, arg, "--cache")) {
            opts.cache = true;
        } else if (std.mem.eql(u8, arg, "--history")) {
            opts.history = true;
        } else if (std.mem.eql(u8, arg, "--toolchains")) {
            opts.toolchains = true;
        } else if (std.mem.eql(u8, arg, "--plugins")) {
            opts.plugins = true;
        } else if (std.mem.eql(u8, arg, "--synthetic")) {
            opts.synthetic = true;
        } else if (std.mem.eql(u8, arg, "--dry-run") or std.mem.eql(u8, arg, "-n")) {
            opts.dry_run = true;
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            try printHelp(w, use_color);
            return 0;
        } else {
            try color.printError(ew, use_color, "✗ [clean]: Unknown option: {s}\n\n  Hint: Run 'zr clean --help' to see available options\n", .{arg});
            return 1;
        }
    }

    // If --all is specified, enable all clean targets
    if (opts.all) {
        opts.cache = true;
        opts.history = true;
        opts.toolchains = true;
        opts.plugins = true;
        opts.synthetic = true;
    }

    // If no specific targets, show help
    if (!opts.cache and !opts.history and !opts.toolchains and !opts.plugins and !opts.synthetic) {
        try printHelp(w, use_color);
        return 0;
    }

    if (opts.dry_run) {
        try color.printDim(w, use_color, "[DRY RUN MODE - No files will be deleted]\n\n", .{});
    }

    var total_removed: usize = 0;
    var total_size: usize = 0;

    // Clean cache
    if (opts.cache) {
        const size = try cleanCache(io, allocator, opts.dry_run, w, use_color);
        total_removed += size.entries;
        if (opts.dry_run) total_size += size.size_bytes;
    }

    // Clean history
    if (opts.history) {
        try color.printBold(w, use_color, "Cleaning execution history...\n", .{});

        const home = platform.getenv("HOME") orelse platform.getenv("USERPROFILE") orelse {
            try color.printError(ew, use_color, "clean: Failed to get home directory\n", .{});
            return 1;
        };

        const history_path = try std.fs.path.join(allocator, &[_][]const u8{ home, ".zr_history" });
        defer allocator.free(history_path);

        if (opts.dry_run) preview: {
            std.Io.Dir.cwd().access(io, history_path, .{}) catch {
                try color.printDim(w, use_color, "  No history file found\n", .{});
                break :preview;
            };

            const file = try std.Io.Dir.cwd().openFile(io, history_path, .{});
            defer file.close(io);
            const size = try file.length(io);

            try color.printDim(w, use_color, "  Would remove history file ({d} bytes)\n", .{size});
            total_size += size;
        } else {
            std.Io.Dir.cwd().deleteFile(io, history_path) catch |err| switch (err) {
                error.FileNotFound => {
                    try color.printDim(w, use_color, "  No history file found\n", .{});
                },
                else => {
                    try color.printError(ew, use_color, "clean: Failed to delete history: {}\n", .{err});
                    return 1;
                },
            };

            try color.printSuccess(w, use_color, "  Removed history file\n", .{});

            // Also clean local project history (ignore if doesn't exist)
            _ = std.Io.Dir.cwd().deleteTree(io, ".zr/history") catch {};
        }
    }

    // Clean toolchains
    if (opts.toolchains) {
        try color.printBold(w, use_color, "Cleaning toolchains...\n", .{});

        const home = platform.getenv("HOME") orelse platform.getenv("USERPROFILE") orelse {
            try color.printError(ew, use_color, "clean: Failed to get home directory\n", .{});
            return 1;
        };

        const toolchains_path = try std.fs.path.join(allocator, &[_][]const u8{ home, ".zr", "toolchains" });
        defer allocator.free(toolchains_path);

        if (opts.dry_run) preview: {
            var dir = std.Io.Dir.cwd().openDir(io, toolchains_path, .{ .iterate = true }) catch {
                try color.printDim(w, use_color, "  No toolchains directory found\n", .{});
                break :preview;
            };
            defer dir.close(io);

            var count: usize = 0;
            var size_total: usize = 0;
            var iter = dir.iterate();
            while (try iter.next(io)) |entry| {
                if (entry.kind == .directory) {
                    count += 1;
                    // Estimate size by walking the directory
                    var subdir = try dir.openDir(io, entry.name, .{ .iterate = true });
                    defer subdir.close(io);
                    size_total += try estimateDirSize(io, subdir);
                }
            }

            try color.printDim(w, use_color, "  Would remove {d} toolchain(s) (~{d} bytes)\n", .{count, size_total});
            total_size += size_total;
        } else {
            std.Io.Dir.cwd().deleteTree(io, toolchains_path) catch |err| {
                try color.printError(ew, use_color, "clean: Failed to delete toolchains: {}\n", .{err});
                return 1;
            };

            try color.printSuccess(w, use_color, "  Removed all toolchains\n", .{});
        }
    }

    // Clean plugins
    if (opts.plugins) {
        try color.printBold(w, use_color, "Cleaning plugins...\n", .{});

        const home = platform.getenv("HOME") orelse platform.getenv("USERPROFILE") orelse {
            try color.printError(ew, use_color, "clean: Failed to get home directory\n", .{});
            return 1;
        };

        const plugins_path = try std.fs.path.join(allocator, &[_][]const u8{ home, ".zr", "plugins" });
        defer allocator.free(plugins_path);

        if (opts.dry_run) preview: {
            var dir = std.Io.Dir.cwd().openDir(io, plugins_path, .{ .iterate = true }) catch {
                try color.printDim(w, use_color, "  No plugins directory found\n", .{});
                break :preview;
            };
            defer dir.close(io);

            var count: usize = 0;
            var size_total: usize = 0;
            var iter = dir.iterate();
            while (try iter.next(io)) |entry| {
                if (entry.kind == .directory) {
                    count += 1;
                    var subdir = try dir.openDir(io, entry.name, .{ .iterate = true });
                    defer subdir.close(io);
                    size_total += try estimateDirSize(io, subdir);
                }
            }

            try color.printDim(w, use_color, "  Would remove {d} plugin(s) (~{d} bytes)\n", .{count, size_total});
            total_size += size_total;
        } else {
            std.Io.Dir.cwd().deleteTree(io, plugins_path) catch |err| {
                try color.printError(ew, use_color, "clean: Failed to delete plugins: {}\n", .{err});
                return 1;
            };

            try color.printSuccess(w, use_color, "  Removed all plugins\n", .{});
        }
    }

    // Clean synthetic workspace
    if (opts.synthetic) {
        try color.printBold(w, use_color, "Cleaning synthetic workspace...\n", .{});

        if (opts.dry_run) {
            if (try multirepo_synthetic.hasMetadata(io, allocator)) {
                try color.printDim(w, use_color, "  Would clear synthetic workspace metadata\n", .{});
            } else {
                try color.printDim(w, use_color, "  No synthetic workspace active\n", .{});
            }
        } else {
            if (try multirepo_synthetic.hasMetadata(io, allocator)) {
                multirepo_synthetic.clearSyntheticWorkspace(io, allocator) catch |err| {
                    try color.printError(ew, use_color, "clean: Failed to clear synthetic workspace: {}\n", .{err});
                    return 1;
                };
                try color.printSuccess(w, use_color, "  Cleared synthetic workspace metadata\n", .{});
            } else {
                try color.printDim(w, use_color, "  No synthetic workspace active\n", .{});
            }
        }
    }

    // Print summary
    if (opts.dry_run and (total_removed > 0 or total_size > 0)) {
        try color.printBold(w, use_color, "\nSummary:\n", .{});
        if (total_removed > 0) {
            try color.printDim(w, use_color, "  Would remove {d} item(s)\n", .{total_removed});
        }
        if (total_size > 0) {
            try color.printDim(w, use_color, "  Would free ~{d} bytes\n", .{total_size});
        }
        try color.printDim(w, use_color, "\nRun without --dry-run to actually delete files.\n", .{});
    }

    return 0;
}

fn cleanCache(
    io: std.Io,
    allocator: std.mem.Allocator,
    is_dry: bool,
    w: *std.Io.Writer,
    use_color: bool,
) !cache.Size {
    try color.printBold(w, use_color, "Cleaning cache...\n", .{});
    const size = try cache.sizeOf(io, allocator, ".");
    // Up to 1.114.0, zr had a second one for all projects.
    const old_path = try std.fs.path.join(allocator, &.{ platform.getHome(), ".zr", "cache" });
    defer allocator.free(old_path);
    if (is_dry) {
        const text = "  Would remove {d} cache entries ({d} bytes)\n";
        try color.printDim(w, use_color, text, .{ size.entries, size.size_bytes });
        std.Io.Dir.cwd().access(io, old_path, .{}) catch return size;
        const old_text = "  Would remove {s}, which only an older zr uses\n";
        try color.printDim(w, use_color, old_text, .{old_path});
        return size;
    }
    _ = try cache.clear(io, allocator, ".", null);
    try std.Io.Dir.cwd().deleteTree(io, old_path);
    try color.printSuccess(w, use_color, "  Removed {d} cache entries\n", .{size.entries});
    return size;
}

fn estimateDirSize(io: std.Io, dir: std.Io.Dir) !usize {
    var total: usize = 0;
    var iter = dir.iterate();
    while (try iter.next(io)) |entry| {
        if (entry.kind == .file) {
            const file = try dir.openFile(io, entry.name, .{});
            defer file.close(io);
            total += try file.length(io);
        } else if (entry.kind == .directory) {
            var subdir = try dir.openDir(io, entry.name, .{ .iterate = true });
            defer subdir.close(io);
            total += try estimateDirSize(io, subdir);
        }
    }
    return total;
}

fn printHelp(w: *std.Io.Writer, use_color: bool) !void {
    try color.printBold(w, use_color, "Usage: ", .{});
    try w.writeAll("zr clean [options]\n\n");

    try color.printBold(w, use_color, "Options:\n", .{});
    try w.writeAll("  --all, -a          Clean all zr data (cache, history, toolchains, plugins, synthetic)\n");
    try w.writeAll("  --cache            Clean task cache (~/.zr/cache/)\n");
    try w.writeAll("  --history          Clean execution history (~/.zr_history)\n");
    try w.writeAll("  --toolchains       Clean all installed toolchains (~/.zr/toolchains/)\n");
    try w.writeAll("  --plugins          Clean all installed plugins (~/.zr/plugins/)\n");
    try w.writeAll("  --synthetic        Clear synthetic workspace metadata\n");
    try w.writeAll("  --dry-run, -n      Show what would be deleted without actually deleting\n");
    try w.writeAll("  --help, -h         Show this help message\n\n");

    try color.printBold(w, use_color, "Examples:\n", .{});
    try w.writeAll("  zr clean --cache           # Clean only task cache\n");
    try w.writeAll("  zr clean --all --dry-run   # Preview what would be deleted\n");
    try w.writeAll("  zr clean --cache --history # Clean cache and history\n");
}

test "clean help" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var out_buf: [4096]u8 = undefined;
    var err_buf: [1024]u8 = undefined;
    const stdout = std.Io.File.stdout();
    var out_w = stdout.writer(io, &out_buf);
    const stderr_f = std.Io.File.stderr();
    var err_w = stderr_f.writer(io, &err_buf);
    const args = [_][]const u8{"--help"};
    const code = try cmdClean(io, allocator, &args, &out_w.interface, &err_w.interface, false);
    try std.testing.expectEqual(@as(u8, 0), code);
}

test "clean dry run" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var out_buf: [4096]u8 = undefined;
    var err_buf: [1024]u8 = undefined;
    const stdout = std.Io.File.stdout();
    var out_w = stdout.writer(io, &out_buf);
    const stderr_f = std.Io.File.stderr();
    var err_w = stderr_f.writer(io, &err_buf);
    const args = [_][]const u8{ "--cache", "--dry-run" };
    const code = try cmdClean(io, allocator, &args, &out_w.interface, &err_w.interface, false);
    try std.testing.expectEqual(@as(u8, 0), code);
}

test "clean options parsing" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var out_buf: [4096]u8 = undefined;
    var err_buf: [1024]u8 = undefined;

    // Test --all flag
    {
        const stdout = std.Io.File.stdout();
        var out_w = stdout.writer(io, &out_buf);
        const stderr_f = std.Io.File.stderr();
        var err_w = stderr_f.writer(io, &err_buf);
        const args = [_][]const u8{ "--all", "--dry-run" };
        const code = try cmdClean(io, allocator, &args, &out_w.interface, &err_w.interface, false);
        try std.testing.expectEqual(@as(u8, 0), code);
    }

    // Test individual flags
    {
        const stdout = std.Io.File.stdout();
        var out_w = stdout.writer(io, &out_buf);
        const stderr_f = std.Io.File.stderr();
        var err_w = stderr_f.writer(io, &err_buf);
        const args = [_][]const u8{ "--cache", "--history", "--dry-run" };
        const code = try cmdClean(io, allocator, &args, &out_w.interface, &err_w.interface, false);
        try std.testing.expectEqual(@as(u8, 0), code);
    }
}
