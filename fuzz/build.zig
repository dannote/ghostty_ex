const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const lib_dir = b.path("../priv/lib");

    const ghostty_vt = b.addTranslateC(.{
        .root_source_file = b.path("../priv/include/ghostty/vt.h"),
        .target = target,
        .optimize = optimize,
    });
    ghostty_vt.addIncludePath(b.path("../priv/include"));

    const mod = b.createModule(.{
        .root_source_file = b.path("fuzz_vt.zig"),
        .target = target,
        .optimize = optimize,
    });

    mod.addImport("ghostty_vt", ghostty_vt.createModule());
    mod.addLibraryPath(lib_dir);
    mod.addRPath(lib_dir);
    mod.linkSystemLibrary("ghostty-vt", .{});

    const fuzz = b.addTest(.{ .root_module = mod });
    const run = b.addRunArtifact(fuzz);

    const test_step = b.step("test", "Run fuzz sanity tests");
    test_step.dependOn(&run.step);
}
