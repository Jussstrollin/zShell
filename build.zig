const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.graph.host;
    const optimize = b.standardOptimizeOption(.{});

    const zshell_mod = b.addModule("zshell", .{
        .root_source_file = b.path("src/zshell.zig"),
        .target = target,
        .optimize = optimize,
    });

    const logger_dep = b.dependency("logger", .{});
    zshell_mod.addImport("logger", logger_dep.module("logger"));

    const exe = b.addExecutable(.{
        .name = "zShellDemo",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    exe.root_module.addImport("zshell", zshell_mod);
    exe.root_module.addImport("logger", logger_dep.module("logger"));

    b.installArtifact(exe);
}
