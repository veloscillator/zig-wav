const std = @import("std");
const builtin = @import("builtin");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const libwav = b.addLibrary(.{ .name = "wav", .linkage = .static, .root_module = b.createModule(.{
        .root_source_file = b.path("src/wav.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    b.installArtifact(libwav);

    const test_step = b.step("test", "Run library tests");
    const unit_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/wav.zig"),
            .target = target,
        }),
    });

    const run_unit_tests = b.addRunArtifact(unit_tests);
    test_step.dependOn(&run_unit_tests.step);
}
