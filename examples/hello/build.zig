const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{
        .default_target = .{ .cpu_arch = .x86_64, .os_tag = .windows, .abi = .gnu },
    });
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .ReleaseSmall });

    // `.module("zfly-ui")` is the facade module; system libraries and C sources are
    // attached to it, so nothing else has to be declared here.
    const zfly = b.dependency("zfly", .{});

    const exe = b.addExecutable(.{
        .name = "hello",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    exe.root_module.addImport("zfly", zfly.module("zfly-ui"));

    b.installArtifact(exe);
    const run = b.addRunArtifact(exe);
    b.step("run", "build and run hello").dependOn(&run.step);
}
