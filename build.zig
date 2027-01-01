const std = @import("std");

// Build steps:
//   zig build                           # Debug build (7.3MB, with symbols)
//   zig build -Doptimize=ReleaseFast    # Fast release (2.3MB)
//   zig build -Doptimize=ReleaseSafe    # Safe release (1.9MB)
//   zig build -Doptimize=ReleaseSmall   # Small release (1.2MB)
//
// Test targets:
//   zig build test                      # Run unit tests
//   zig build integration-test          # Run integration tests (black-box CLI tests)
//   zig build test-all                  # Run all tests (unit + integration)
//
// Fuzz targets (run indefinitely until Ctrl+C):
//   zig build fuzz-toml                 # TOML parser fuzzer

/// Wires the Tiger Style `tidy` lint (`tools/tidy.zig`, vendored from the kingdom's
/// `citadel/templates/tidy` reference) as its own `zig build tidy` step and returns the
/// underlying run step so `test` can also depend on it.
fn addTidyStep(b: *std.Build) *std.Build.Step.Run {
    const tidy_exe = b.addExecutable(.{
        .name = "tidy",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/tidy.zig"),
            .target = b.graph.host,
        }),
    });
    const run_tidy = b.addRunArtifact(tidy_exe);
    run_tidy.addArg("--root");
    run_tidy.addDirectoryArg2(b.path("."), .{ .make_absolute = true });

    const tidy_step = b.step("tidy", "Run the tidy lint on its own");
    tidy_step.dependOn(&run_tidy.step);
    return run_tidy;
}

/// The version from `build.zig.zon`, for `zr --version`.
fn versionOptions(b: *std.Build) *std.Build.Step.Options {
    const version: []const u8 = comptime blk: {
        const zon = @embedFile("build.zig.zon");
        const needle = ".version = \"";
        const start = std.mem.indexOf(u8, zon, needle).? + needle.len;
        const end = std.mem.indexOfPos(u8, zon, start, "\"").?;
        break :blk zon[start..end];
    };
    const options = b.addOptions();
    options.addOption([]const u8, "version", version);
    return options;
}

const TestOptions = struct {
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    filters: []const []const u8,
};

/// Runs the tests without the protocol of the build system, `--listen=-`: many of them write to
/// stdout, or start zr and read what it prints.
fn addTestRun(b: *std.Build, name: []const u8, tests: *std.Build.Step.Compile) *std.Build.Step.Run {
    const run = std.Build.Step.Run.create(b, name);
    run.addArtifactArg(tests);
    run.has_side_effects = true;
    return run;
}

/// The tests in `tests/`, which run the installed `zr`.
fn addIntegrationTests(
    b: *std.Build,
    options: TestOptions,
    zr: *std.Build.Module,
) *std.Build.Step.Run {
    const paths = versionOptions(b);
    paths.addOption([]const u8, "zr_bin_path", "zig-out/bin/zr");

    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/integration.zig"),
            .target = options.target,
            .optimize = options.optimize,
            .link_libc = zr.link_libc,
        }),
        .filters = options.filters,
    });
    tests.root_module.addOptions("build_options", paths);

    const run = addTestRun(b, "run integration tests", tests);
    run.step.dependOn(b.getInstallStep());
    b.step("integration-test", "Run integration tests").dependOn(&run.step);
    return run;
}

/// `zig build fuzz-toml` gives the reader of `zr.toml` random input until it is stopped.
fn addFuzzStep(b: *std.Build, options: TestOptions, zr: *std.Build.Module) void {
    const fuzz_toml = b.addExecutable(.{
        .name = "fuzz_toml",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/fuzz_toml.zig"),
            .target = options.target,
            .optimize = options.optimize,
            .link_libc = zr.link_libc,
        }),
    });
    fuzz_toml.root_module.addImport("zr", zr);
    const step = b.step("fuzz-toml", "Run TOML parser fuzz test (runs until Ctrl+C)");
    step.dependOn(&b.addRunArtifact(fuzz_toml).step);
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const filters = b.option(
        []const []const u8,
        "test-filter",
        "Run only the tests with this in their name",
    ) orelse &.{};
    const options: TestOptions = .{ .target = target, .optimize = optimize, .filters = filters };

    const root = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        // Zig has no libc for Windows to link with when it builds for it on another system.
        .link_libc = if (target.result.os.tag != .windows) true else null,
        .strip = optimize != .debug,
    });
    for ([_][]const u8{ "sailor", "sigil", "zuda" }) |name| {
        const dependency = b.dependency(name, .{ .target = target, .optimize = optimize });
        root.addImport(name, dependency.module(name));
    }
    root.addOptions("build_options", versionOptions(b));

    const exe = b.addExecutable(.{ .name = "zr", .root_module = root });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    b.step("run", "Run the app").dependOn(&run_cmd.step);

    const unit_tests = b.addTest(.{ .root_module = root, .filters = filters });
    const run_unit_tests = addTestRun(b, "run unit tests", unit_tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&addTidyStep(b).step);
    test_step.dependOn(&run_unit_tests.step);

    const run_integration_tests = addIntegrationTests(b, options, root);
    const test_all_step = b.step("test-all", "Run all tests (unit + integration)");
    test_all_step.dependOn(&run_unit_tests.step);
    test_all_step.dependOn(&run_integration_tests.step);

    addFuzzStep(b, options, root);
}
