const std = @import("std");
const sdk = @import("gba_build.zig");

pub fn build(b: *std.Build) void {
    _ = sdk.GbaBuild.create(b).addExecutable(.{
        .name = b.option([]const u8, "rom", "Cartridge name") orelse "solar-meter",
        .root_source_file = b.path("main.zig"),
    });
}
