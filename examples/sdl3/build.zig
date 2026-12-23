const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const zaza = b.dependency("zaza", .{ .target = target, .optimize = optimize });
    const player = executable(b, target, optimize, zaza, "zaza-sdl3", "main.zig");
    b.installArtifact(player);
    const tutorial = executable(b, target, optimize, zaza, "tutorial", "tutorial.zig");
    const run = b.addRunArtifact(player);
    const demo = b.addRunArtifact(tutorial);
    if (b.args) |args| {
        run.addArgs(args);
        demo.addArgs(args);
    }
    b.step("run", "Play a GBA cartridge").dependOn(&run.step);
    b.step("tutorial", "Run the libzaza guide player").dependOn(&demo.step);
}

fn executable(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    zaza: *std.Build.Dependency,
    name: []const u8,
    source: []const u8,
) *std.Build.Step.Compile {
    const mod = b.createModule(.{
        .root_source_file = b.path(source),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    mod.addImport("libzaza", zaza.module("libzaza"));
    mod.linkSystemLibrary("sdl3", .{ .use_pkg_config = .force });
    // Match the root build's workaround for Zig's Linux x86_64 Debug backend.
    const linux_x64 = target.result.os.tag == .linux and target.result.cpu.arch == .x86_64;
    return b.addExecutable(.{
        .name = name,
        .root_module = mod,
        .use_llvm = if (linux_x64 and optimize == .Debug) true else null,
    });
}
