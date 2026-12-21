const std = @import("std");
const ziggba = @import("ziggba");

pub fn build(b: *std.Build) void {
    const rom = ziggba.GbaBuild.create(b).addExecutable(.{
        .name = "sunset",
        .root_source_file = b.path("main.zig"),
        .build_options = .{ .audio = .{ .channels = 8 } },
    });
    const scene = b.addSystemCommand(&.{"node"});
    scene.addFileArg(b.path("scene.mjs"));
    rom.step.root_module.addAnonymousImport("scene", .{ .root_source_file = scene.addOutputFileArg("scene.bin") });
    const songs = rom.createAudioAssetModule();
    songs.addMusic("sunset", b.path("napping_on_a_cloud.xm"));
    songs.addImport("songs");
}
