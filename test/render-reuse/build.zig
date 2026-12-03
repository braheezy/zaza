const std = @import("std");
const GbaBuild = @import("ziggba").GbaBuild;

pub fn build(b: *std.Build) void {
    const gba = GbaBuild.create(b);
    _ = gba.addExecutable(.{
        .name = "render-reuse",
        .root_source_file = b.path("main.zig"),
    });
}
