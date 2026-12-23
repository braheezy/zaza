const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const zaza = b.dependency("zaza", .{ .target = target, .optimize = optimize });
    const mod = b.createModule(.{
        .root_source_file = b.path("main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    mod.addImport("libzaza", zaza.module("libzaza"));
    // The disk codec is shared with the desktop player but is not exported yet.
    const states = b.createModule(.{ .root_source_file = zaza.path("src/state/state_file.zig") });
    states.addImport("libzaza", zaza.module("libzaza"));
    mod.addImport("states", states);
    mod.linkSystemLibrary("sdl3", .{ .use_pkg_config = .force });
    // Match the root build's workaround for Zig's Linux x86_64 Debug backend.
    const linux_x64 = target.result.os.tag == .linux and target.result.cpu.arch == .x86_64;
    const exe = b.addExecutable(.{
        .name = "zaza-sdl3",
        .root_module = mod,
        .use_llvm = if (linux_x64 and optimize == .Debug) true else null,
    });
    b.installArtifact(exe);
    const run = b.addRunArtifact(exe);
    if (b.args) |args| run.addArgs(args);
    b.step("run", "Play a GBA cartridge").dependOn(&run.step);
}
