//! Cached Mode 0 text pixels before sprite composition and palette lookup.
const std = @import("std");
const video = @import("video.zig");
const PalettePixel = @import("sprite_scanline.zig").PalettePixel;

pub const Key = struct {
    vram_generation: u64,
    registers: [12]u16,
    enabled: u8,
    visible: u8,
    mosaic: u8,
    incoming_latch: u16,
};

key: Key,
pixels: [video.width]PalettePixel,
outgoing_latch: u16,

pub fn reuse(self: *const @This(), key: Key, pixels: *[video.width]PalettePixel, latch: *u16) bool {
    if (!std.meta.eql(self.key, key)) return false;
    pixels.* = self.pixels;
    latch.* = self.outgoing_latch;
    return true;
}
