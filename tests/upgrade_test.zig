//! `zr upgrade`, with a program in place of curl that has the releases in a folder.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const helpers = @import("helpers.zig");

const gpa = std.testing.allocator;
const io = std.testing.io;

const Text = []const u8;
const own_version = build_options.version;
const program_name =
    "zr-" ++ @tagName(builtin.cpu.arch) ++ "-" ++ @tagName(builtin.os.tag);

/// The last argument is the address. What comes after the last `/` is the name of the file here.
const curl =
    \\#!/bin/sh
    \\out=/dev/stdout
    \\while [ $# -gt 1 ]; do
    \\  if [ "$1" = -o ]; then out=$2; fi
    \\  shift
    \\done
    \\echo "$1" >> "$RELEASES/asked"
    \\if [ -f "$RELEASES/${1##*/}" ]; then
    \\  cat "$RELEASES/${1##*/}" > "$out"
    \\else
    \\  echo 'curl: (22) The requested URL returned error: 404' >&2
    \\  exit 22
    \\fi
;

const new_program = "#!/bin/sh\necho 'the new one'\n";

const Case = struct {
    args: []const Text = &.{},
    input: Text = "",
    code: u8 = 0,
    stdout: Text = "Checking for updates...\n",
    stderr: Text = "",
};

const Place = struct {
    tmp: std.testing.TmpDir,
    path: [:0]u8,

    fn init(files: []const [2]Text) !Place {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(io, "bin");
        try tmp.dir.createDirPath(io, "releases");
        const executable: std.Io.Dir.WriteFileOptions = .{
            .sub_path = "bin/curl",
            .data = curl,
            .flags = .{ .permissions = .executable_file },
        };
        try tmp.dir.writeFile(io, executable);
        const cwd = std.Io.Dir.cwd();
        try cwd.copyFile(build_options.zr_bin_path, tmp.dir, "zr", io, .{});
        var releases = try tmp.dir.openDir(io, "releases", .{});
        defer releases.close(io);
        for (files) |file| try releases.writeFile(io, .{ .sub_path = file[0], .data = file[1] });
        return .{ .tmp = tmp, .path = try tmp.dir.realPathFileAlloc(io, ".", gpa) };
    }

    fn deinit(self: *Place) void {
        gpa.free(self.path);
        self.tmp.cleanup();
    }

    fn expect(self: *Place, case: Case) !void {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var env: std.process.Environ.Map = .init(arena);
        try env.put("PATH", try std.mem.concat(arena, u8, &.{ self.path, "/bin:/usr/bin:/bin" }));
        try env.put("RELEASES", try std.mem.concat(arena, u8, &.{ self.path, "/releases" }));
        const zr = try std.mem.concat(arena, u8, &.{ self.path, "/zr" });
        const argv = try std.mem.concat(arena, Text, &.{ &.{ zr, "upgrade" }, case.args });
        var child = try std.process.spawn(io, .{
            .argv = argv,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
            .cwd = .{ .path = self.path },
            .environ_map = &env,
        });
        try child.stdin.?.writeStreamingAll(io, case.input);
        child.stdin.?.close(io);
        child.stdin = null;
        var result = try helpers.collectAndWait(gpa, &child);
        defer result.deinit();
        errdefer std.debug.print("{s}\n{s}\n", .{ result.stdout, result.stderr });
        const replace = std.mem.replaceOwned;
        const stdout = try replace(u8, arena, result.stdout, self.path, "FOLDER");
        try std.testing.expectEqualStrings(case.stdout, stdout);
        const stderr = try replace(u8, arena, result.stderr, self.path, "FOLDER");
        try std.testing.expectEqualStrings(case.stderr, stderr);
        try std.testing.expectEqual(case.code, result.exit_code);
    }

    /// What `zr` in the folder prints for `--version`.
    fn expectProgram(self: *Place, name: Text, output: Text) !void {
        const path = try std.fs.path.join(gpa, &.{ self.path, name });
        defer gpa.free(path);
        var result = try helpers.runCommand(gpa, &.{ path, "--version" }, self.path);
        defer result.deinit();
        try std.testing.expectEqualStrings(output, result.stdout);
    }

    fn expectNoNewFile(self: *Place) !void {
        try std.testing.expectError(error.FileNotFound, self.tmp.dir.access(io, "zr.new", .{}));
    }
};

inline fn release(comptime version: Text) Text {
    return comptime "{ \"tag_name\": \"v" ++ version ++ "\", " ++
        "\"published_at\": \"2030-01-02T03:04:05Z\", " ++
        "\"assets\": [{ \"name\": \"" ++ program_name ++ "\" }] }";
}

inline fn found(comptime version: Text) Text {
    return comptime "Checking for updates...\n" ++
        "  Current:  " ++ own_version ++ "\n" ++
        "  New:      " ++ version ++ "\n" ++
        "  Released: 2030-01-02T03:04:05Z\n\n";
}

const question = "Do you want to install it? [y/N]: ";

test "upgrade: what there is" {
    var place: Place = try .init(&.{
        .{ "latest", release("99.1.0") },
        .{ "releases", "[" ++ release("99.2.0-rc.1") ++ ", " ++ release("99.1.0") ++ "]" },
        .{ "v1.0.0", release("1.0.0") },
        .{ "v1.0.1", "[]" },
        .{ "v1.0.2", "{ \"tag_name\": \"v1.0.2/../..\" }" },
    });
    defer place.deinit();
    const hint = "Without --check, zr can install it.\n";
    for ([_]Case{
        .{ .args = &.{"--check"}, .stdout = found("99.1.0") ++ hint },
        .{ .args = &.{ "--check", "--prerelease" }, .stdout = found("99.2.0-rc.1") ++ hint },
        // An older one is there only for who asks for it.
        .{ .args = &.{ "--check", "--version", "v1.0.0" }, .stdout = found("1.0.0") ++ hint },
        .{
            .args = &.{ "--version", own_version },
            .stdout = "zr is " ++ own_version ++ " already.\n",
        },
        .{ .input = "\n", .stdout = found("99.1.0") ++ question ++ "\nNothing was changed.\n" },
        .{ .args = &.{ "--version", "2.0.0" }, .code = 1, .stderr =
        \\✗ upgrade: https://api.github.com/repos/yusa-imit/zr/releases/tags/v2.0.0
        \\  curl: (22) The requested URL returned error: 404
        \\
        },
        .{ .args = &.{ "--version", "../latest" }, .code = 1, .stdout = "", .stderr =
        \\✗ upgrade: "../latest" is no version
        \\
        },
        .{ .args = &.{ "--version", "1.0.1" }, .code = 1, .stderr =
        \\✗ upgrade: GitHub has sent something else than a release
        \\
        },
        .{ .args = &.{ "--version", "1.0.2" }, .code = 1, .stderr =
        \\✗ upgrade: "v1.0.2/../.." is no version
        \\
        },
    }) |case| try place.expect(case);
    try place.expectProgram("zr", "zr v" ++ own_version ++ "\n");

    for ([_]Text{ own_version, "0.1.0" }) |version| {
        const text = try std.mem.concat(gpa, u8, &.{ "{\"tag_name\":\"v", version, "\"}" });
        defer gpa.free(text);
        try place.tmp.dir.writeFile(io, .{ .sub_path = "releases/latest", .data = text });
        try place.expect(.{ .stdout = "Checking for updates...\n" ++
            "✓ You are already on the latest version (" ++ own_version ++ ")\n" });
    }
}

test "upgrade: takes the place of the program if the checksum is right" {
    var place: Place = try .init(&.{
        .{ "latest", release("99.1.0") },
        .{ program_name, new_program },
    });
    defer place.deinit();
    const files = "https://github.com/yusa-imit/zr/releases/download/v99.1.0/";
    const asked = found("99.1.0") ++ question ++ "\n";
    try place.expect(.{ .input = "y\n", .code = 1, .stdout = asked, .stderr = "✗ upgrade: " ++
        files ++ "checksums-sha256.txt\n  curl: (22) The requested URL returned error: 404\n" });
    try place.expectNoNewFile();

    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash("another program", &hash, .{});
    for ([_]bool{ false, true }) |is_right| {
        if (is_right) std.crypto.hash.sha2.Sha256.hash(new_program, &hash, .{});
        const line = std.fmt.bytesToHex(hash, .lower) ++ "  " ++ program_name ++ "\n";
        try place.tmp.dir.writeFile(io, .{
            .sub_path = "releases/checksums-sha256.txt",
            .data = line,
        });
        if (is_right) break;
        try place.expect(.{ .input = "y\n", .code = 1, .stdout = asked, .stderr = "✗ upgrade: " ++
            files ++ program_name ++ " has another checksum than the release says\n" });
        try place.expectNoNewFile();
        try place.expectProgram("zr", "zr v" ++ own_version ++ "\n");
    }

    try place.expect(.{ .input = "y\n", .stdout = asked ++
        "✓ zr is 99.1.0 now\nThe one before is FOLDER/zr.backup\n" });
    try place.expectNoNewFile();
    try place.expectProgram("zr", "the new one\n");
    try place.expectProgram("zr.backup", "zr v" ++ own_version ++ "\n");
}
