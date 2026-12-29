//! Pixel and tile operations shared by the background and sprite renderers.

const std = @import("std");
pub const background_vram_size = 64 * 1024;
pub const object_vram_size = 32 * 1024;
pub const backdrop_rank = 20;

pub inline fn decodeTileRow(comptime bits: usize, bytes: *const [bits]u8, flip: bool, bank: u8) [8]u8 {
    var indices: @Vector(8, u8) = undefined;
    if (bits == 8) {
        indices = bytes.*;
    } else {
        const packed_bytes: @Vector(4, u8) = bytes.*;
        const repeated = @shuffle(u8, packed_bytes, undefined, [8]i32{ 0, 0, 1, 1, 2, 2, 3, 3 });
        const raw = (repeated >> @as(@Vector(8, u3), .{ 0, 4, 0, 4, 0, 4, 0, 4 })) & @as(@Vector(8, u8), @splat(15));
        indices = @select(u8, raw == @as(@Vector(8, u8), @splat(0)), raw, raw | @as(@Vector(8, u8), @splat(bank)));
    }
    if (flip) indices = @shuffle(u8, indices, undefined, [8]i32{ 7, 6, 5, 4, 3, 2, 1, 0 });
    return indices;
}

pub fn readHalf(bytes: []const u8, offset: usize) u16 {
    return std.mem.readInt(u16, bytes[offset..][0..2], .little);
}

pub fn mosaicSize(register: u16, shift: u4) usize {
    return @as(usize, (register >> shift) & 15) + 1;
}

pub fn tilePixel(vram: []const u8, base: usize, x: usize, y: usize, eight_bit: bool) u8 {
    if (eight_bit) return vram[base + y * 8 + x];
    const packed_pixels = vram[base + y * 4 + x / 2];
    return (packed_pixels >> @intCast((x & 1) * 4)) & 15;
}

// The prohibited shape encodes an 8x8 evaluation footprint.
pub fn objectDimensions(shape: u2, size: u2) [2]usize {
    const sizes = [4][4][2]usize{
        .{ .{ 8, 8 }, .{ 16, 16 }, .{ 32, 32 }, .{ 64, 64 } },
        .{ .{ 16, 8 }, .{ 32, 8 }, .{ 32, 16 }, .{ 64, 32 } },
        .{ .{ 8, 16 }, .{ 8, 32 }, .{ 16, 32 }, .{ 32, 64 } },
        .{ .{ 8, 8 }, .{ 8, 8 }, .{ 8, 8 }, .{ 8, 8 } },
    };
    return sizes[shape][size];
}
