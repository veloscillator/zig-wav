//! build script for zig-wav module
const std = @import("std");

pub fn build(
    b: *std.Build,
) void 
{
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const test_filter = b.option(
        []const u8,
        "test-filter",
        "filter for tests to run",
    ) orelse &.{};

    // for zls
    const check_step = b.step(
        "check",
        "Check if everything compiles",
    );

    // Make module available as dependency.
    const mod_wav = b.addModule(
        "wav",
        .{
            .root_source_file = b.path("src/wav.zig"),
            .target = target,
            .optimize = optimize,
        }
    );

    const test_step = b.step(
        "test",
        "Run library tests",
    );

    const test_wav = b.addTest(
        .{
            .name = "test_wav",
            .root_module = mod_wav,
            .filters = &.{ test_filter },
        },
    );
    // install test binary for console debugging
    const install_test_bin = b.addInstallArtifact(
        test_wav, 
        .{}
    );
    test_step.dependOn(&install_test_bin.step);
    const run_test_wav = b.addRunArtifact(test_wav);
    test_step.dependOn(&run_test_wav.step);

    check_step.dependOn(test_step);
}
