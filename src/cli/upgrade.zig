//! `zr upgrade`: replaces zr by its latest version. `curl` gets what GitHub has of it, because it
//! knows the certificates and the proxies of the system.

const std = @import("std");
const builtin = @import("builtin");
const color = @import("../output/color.zig");
const common = @import("common.zig");
const options = @import("options.zig");
const subprocess = @import("../util/subprocess.zig");
const RunOptions = @import("run_options.zig").RunOptions;

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Text = []const u8;
const Version = std.SemanticVersion;

pub const SYNTAX: options.Syntax = .{
    .command = "upgrade",
    .help =
    \\Usage: zr upgrade [options]
    \\
    \\Replaces zr by its latest version, after a question. Needs the program curl.
    \\
    \\Options:
    \\  --check            Only say whether there is a newer version
    \\  --version <ver>    Take this version, as in 1.114.0
    \\  --prerelease       Also look at versions that are not final
    \\  -h, --help         Show this help
    \\
    ,
    .flags = &.{
        .{ .name = "check", .type = .bool },
        .{ .name = "version", .type = .string },
        .{ .name = "prerelease", .type = .bool },
    },
};

const own_version = @import("build_options").version;

const releases_url = "https://api.github.com/repos/yusa-imit/zr/releases";
const files_url = "https://github.com/yusa-imit/zr/releases/download";

/// The program for this system among the files of a release, and the file with their checksums.
const program_name = "zr-" ++ @tagName(builtin.cpu.arch) ++ "-" ++ @tagName(builtin.os.tag) ++
    builtin.target.exeFileExt();
const checksums_name = "checksums-sha256.txt";

const reply_bytes_max = 8 << 20;
const program_bytes_max = 256 << 20;

/// What zr needs to know of a release.
const Release = struct {
    tag_name: Text,
    published_at: Text = "",

    fn version(release: Release) Text {
        return withoutV(release.tag_name);
    }
};

pub fn run(
    io: Io,
    gpa: Allocator,
    args: []const Text,
    settings: *const RunOptions,
    w: *Io.Writer,
    ew: *Io.Writer,
) !u8 {
    var given: options.Args(SYNTAX) = .init(gpa);
    defer given.deinit();
    if (try given.read(args, w, ew, settings.use_color)) |code| return code;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const upgrade: Upgrade = .{
        .io = io,
        .arena = arena.allocator(),
        .w = w,
        .ew = ew,
        .use_color = settings.use_color,
    };
    const wanted = if (given.text("version")) |name| withoutV(name) else null;
    const code = upgrade.run(wanted, given.has("prerelease"), given.has("check"));
    return code catch |err| switch (err) {
        error.Refused => 1,
        else => err,
    };
}

fn withoutV(name: Text) Text {
    return std.mem.cutPrefix(u8, name, "v") orelse name;
}

const Upgrade = struct {
    io: Io,
    arena: Allocator,
    w: *Io.Writer,
    ew: *Io.Writer,
    use_color: bool,

    fn run(self: *const Upgrade, wanted: ?Text, with_prerelease: bool, only_check: bool) !u8 {
        const w = self.w;
        if (wanted) |version| {
            if (!isVersion(version)) return self.refuse("\"{s}\" is no version", .{version});
            if (std.mem.eql(u8, version, own_version)) {
                try w.print("zr is {s} already.\n", .{version});
                return 0;
            }
        }
        try w.writeAll("Checking for updates...\n");
        try common.showSoFar(w, self.ew);
        const release = try self.find(wanted, with_prerelease);
        if (wanted == null and !isNewer(release.version())) {
            const text = "✓ You are already on the latest version ({s})";
            try self.printGood(text, .{own_version});
            return 0;
        }
        try w.print("  Current:  {s}\n", .{own_version});
        try w.print("  New:      {s}\n", .{release.version()});
        try w.print("  Released: {s}\n\n", .{release.published_at});
        if (only_check) {
            try w.writeAll("Without --check, zr can install it.\n");
            return 0;
        }

        try w.writeAll("Do you want to install it? [y/N]: ");
        var buffer: [common.ANSWER_BYTES_MAX]u8 = undefined;
        const answer = try common.readAnswer(self.io, w, &buffer);
        if (!std.ascii.eqlIgnoreCase(answer, "y")) {
            try w.writeAll("Nothing was changed.\n");
            return 0;
        }
        const old = try self.install(release);
        try self.printGood("✓ zr is {s} now", .{release.version()});
        try w.print("The one before is {s}\n", .{old});
        return 0;
    }

    fn printGood(self: *const Upgrade, comptime format: Text, args: anytype) !void {
        const good: color.Style = .{ .fg = .green, .bold = true };
        try color.print(self.w, self.use_color, good, format, args);
        try self.w.writeByte('\n');
    }

    const Refused = error{ Refused, WriteFailed };

    fn refuse(self: *const Upgrade, comptime format: Text, args: anytype) Refused {
        try color.printError(self.ew, self.use_color, "upgrade: " ++ format ++ "\n", args);
        return error.Refused;
    }

    fn joined(self: *const Upgrade, parts: []const Text) error{OutOfMemory}!Text {
        return std.mem.concat(self.arena, u8, parts);
    }

    /// The release with the version `wanted`, or the latest one.
    fn find(self: *const Upgrade, wanted: ?Text, with_prerelease: bool) !Release {
        const result = if (wanted) |version|
            parse(Release, self.arena, try self.get(&.{ releases_url, "/tags/v", version }))
        else if (with_prerelease)
            firstOf(self.arena, try self.get(&.{releases_url}))
        else
            parse(Release, self.arena, try self.get(&.{ releases_url, "/latest" }));
        const release = result catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => return self.refuse("GitHub has sent something else than a release", .{}),
        };
        // It goes into an address.
        if (isVersion(release.version())) return release;
        return self.refuse("\"{s}\" is no version", .{release.tag_name});
    }

    fn firstOf(arena: Allocator, reply: Text) !Release {
        const all = try parse([]const Release, arena, reply);
        return if (all.len > 0) all[0] else error.NoRelease;
    }

    fn parse(comptime T: type, arena: Allocator, reply: Text) !T {
        return std.json.parseFromSliceLeaky(T, arena, reply, .{ .ignore_unknown_fields = true });
    }

    /// What is at the address in `parts`.
    fn get(self: *const Upgrade, parts: []const Text) !Text {
        return self.curl(&.{ "--max-time", "60", try self.joined(parts) });
    }

    /// What curl prints for `args`. The last of them is the address.
    fn curl(self: *const Upgrade, args: []const Text) !Text {
        const start = [_]Text{ "curl", "-fsSL", "--proto", "=https", "--connect-timeout", "20" };
        const result = subprocess.run(self.io, self.arena, .{
            .argv = try std.mem.concat(self.arena, Text, &.{ &start, args }),
            .max_output_bytes = reply_bytes_max,
        }) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.FileNotFound => return self.refuse("there is no program called curl", .{}),
            else => return self.refuse("curl: {t}", .{err}),
        };
        if (result.term == .exited and result.term.exited == 0) return result.stdout;
        const problem = std.mem.trim(u8, result.stderr, " \r\n");
        return self.refuse("{s}\n  {s}", .{ args[args.len - 1], problem });
    }

    /// Puts the program of `release` in place of this one, if it has the right checksum. Returns
    /// where the old one is then.
    fn install(self: *const Upgrade, release: Release) !Text {
        const cwd = Io.Dir.cwd();
        const own = try std.process.executablePathAlloc(self.io, self.arena);
        const new = try self.joined(&.{ own, ".new" });
        const old = try self.joined(&.{ own, ".backup" });
        const file = cwd.createFile(self.io, new, .{
            .permissions = .executable_file,
        }) catch |err| return self.refuse("{s}: {t}", .{ new, err });
        file.close(self.io);
        // Once it is in place it has another name.
        defer cwd.deleteFile(self.io, new) catch {};

        const folder = try self.joined(&.{ files_url, "/v", release.version(), "/" });
        const checksums = try self.get(&.{ folder, checksums_name });
        const url = try self.joined(&.{ folder, program_name });
        _ = try self.curl(&.{ "-o", new, url });
        const program =
            try cwd.readFileAlloc(self.io, new, self.arena, .limited(program_bytes_max));
        if (!hasChecksum(checksums, program_name, program)) {
            return self.refuse("{s} has another checksum than the release says", .{url});
        }

        // On Windows, a program that runs can get another name, but no other content.
        cwd.rename(own, cwd, old, self.io) catch |err|
            return self.refuse("{s}: {t}", .{ own, err });
        cwd.rename(new, cwd, own, self.io) catch |err| {
            cwd.rename(old, cwd, own, self.io) catch {};
            return self.refuse("{s}: {t}", .{ own, err });
        };
        return old;
    }
};

fn isVersion(name: Text) bool {
    return if (Version.parse(name)) |_| true else |_| false;
}

/// Whether the version `name` is newer than the one that runs.
fn isNewer(name: Text) bool {
    const running = comptime Version.parse(own_version) catch unreachable; // proof: else no build
    const version = Version.parse(name) catch return false;
    return version.order(running) == .gt;
}

/// Whether `content` has the checksum that `checksums` has for the file `name`, in the form of
/// `sha256sum`.
fn hasChecksum(checksums: Text, name: Text, content: Text) bool {
    var hash: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(content, &hash, .{});
    const found = std.fmt.bytesToHex(hash, .lower);
    var lines = std.mem.tokenizeAny(u8, checksums, "\r\n");
    while (lines.next()) |line| {
        var words = std.mem.tokenizeAny(u8, line, " *");
        const checksum = words.next() orelse continue;
        if (std.mem.eql(u8, words.rest(), name)) return std.mem.eql(u8, checksum, &found);
    }
    return false;
}

test hasChecksum {
    const of_abc = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad";
    const checksums = of_abc ++ "  zr-x86_64-linux\n" ++ of_abc ++ " *zr.exe\n" ++
        "00" ++ of_abc[2..] ++ "  zr-other\n";
    try std.testing.expect(hasChecksum(checksums, "zr-x86_64-linux", "abc"));
    try std.testing.expect(hasChecksum(checksums, "zr.exe", "abc"));
    try std.testing.expect(!hasChecksum(checksums, "zr-x86_64-linux", "abcd"));
    try std.testing.expect(!hasChecksum(checksums, "zr-other", "abc"));
    try std.testing.expect(!hasChecksum(checksums, "zr", "abc"));
    try std.testing.expect(!hasChecksum("", "zr", "abc"));
}
