const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{
        .default_target = .{},
    });
    const optimize = b.standardOptimizeOption(.{
        .preferred_optimize_mode = .Debug,
    });

    // Library module -- importable by other projects
    const netio_module = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Standalone tool executable
    const exe = b.addExecutable(.{
        .name = "netio-tool",
        .root_module = b.createModule(.{
            .root_source_file = b.path("standalone/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    exe.root_module.addImport("netio", netio_module);

    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    const run_step = b.step("run", "Run netio-tool");
    run_step.dependOn(&run_cmd.step);

    // Expose the module for downstream consumers
    _ = b.addModule("netio", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
}
