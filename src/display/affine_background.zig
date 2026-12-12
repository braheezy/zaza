//! Samples tiled and bitmap backgrounds using the GBA's fixed-point affine coordinates.

const std = @import("std");
const video = @import("video.zig");
const Display = @import("compositor.zig").Display;
const DisplayRegisters = @import("registers.zig");
const Sprites = @import("sprite_scanline.zig");
const ScanlineSpan = Sprites.ScanlineSpan;
const PalettePixel = Sprites.PalettePixel;
const pixels_shared = @import("pixels.zig");
const background_vram_size = pixels_shared.background_vram_size;
const object_vram_size = pixels_shared.object_vram_size;
const backdrop_rank = pixels_shared.backdrop_rank;
const readHalf = pixels_shared.readHalf;
const mosaicSize = pixels_shared.mosaicSize;
const AffineLine = @This();

start_x: i32,
start_y: i32,
dx: i16,
dy: i16,
mosaic_width: usize,
rank: u5,

control: u16,

/// Resolve the affine origin and source increments for one screen row.
pub fn init(regs: *const DisplayRegisters, index: usize, y: usize, mosaic: u16, bias: [2]i32) AffineLine {
    const offset: u32 = @intCast(index * 16);
    const control = regs.stored(0x0400_000C + @as(u32, @intCast(index * 2)));
    const use_mosaic = control & (1 << 6) != 0;
    const line: i32 = @intCast(if (use_mosaic) y - y % mosaicSize(mosaic, 4) else y);
    const pb: i16 = @bitCast(regs.stored(0x0400_0022 + offset));
    const pd: i16 = @bitCast(regs.stored(0x0400_0026 + offset));
    return .{
        .start_x = regs.affineReference(0x0400_0028 + offset) + pb * line + bias[0],
        .start_y = regs.affineReference(0x0400_002C + offset) + pd * line + bias[1],
        .dx = @bitCast(regs.stored(0x0400_0020 + offset)),
        .dy = @bitCast(regs.stored(0x0400_0024 + offset)),
        .mosaic_width = if (use_mosaic) mosaicSize(mosaic, 0) else 1,
        .rank = @intCast((control & 3) * 5 + 3 + index),
        .control = control,
    };
}

/// Unwrapped samples outside the map leave a transparent palette index.
pub fn fetchIndices(
    self: AffineLine,
    vram: *const [background_vram_size + object_vram_size]u8,
    indices: *[video.width]u8,
) void {
    const tiles = AffineTiles.init(self.control);
    const span = self.tileSpan(tiles.size);
    @memset(indices[0..span.first], 0);
    @memset(indices[span.end..], 0);
    const first: i32 = @intCast(span.first);
    var sx = self.start_x + self.dx * first;
    var sy = self.start_y + self.dy * first;
    for (indices[span.first..span.end]) |*index| {
        index.* = tiles.index(vram, sx >> 8, sy >> 8);
        sx += self.dx;
        sy += self.dy;
    }
}

fn tileSpan(self: AffineLine, size: usize) ScanlineSpan {
    var span: ScanlineSpan = .{ .first = 0, .end = video.width };
    if (self.control & (1 << 13) == 0) {
        if (!span.clipAxis(self.start_x, self.dx, size) or
            !span.clipAxis(self.start_y, self.dy, size)) return .{ .first = 0, .end = 0 };
    }
    return span;
}

/// Apply nontransparent tiled samples that outrank the current pixel.
pub fn composeTiles(
    self: AffineLine,
    vram: *const [background_vram_size + object_vram_size]u8,
    pixels: *[video.width]PalettePixel,
) void {
    std.debug.assert(self.mosaic_width == 1);
    const tiles = AffineTiles.init(self.control);
    const span = self.tileSpan(tiles.size);

    // Advance in source space and keep the palette index until final composition.
    const first: i32 = @intCast(span.first);
    var source_x = self.start_x + self.dx * first;
    var source_y = self.start_y + self.dy * first;
    for (pixels[span.first..span.end]) |*pixel_out| {
        if (self.rank < pixel_out.rank) {
            const index = tiles.index(vram, source_x >> 8, source_y >> 8);
            if (index != 0) pixel_out.* = .{ .index = index, .rank = self.rank };
        }
        source_x += self.dx;
        source_y += self.dy;
    }
}

/// Sample one screen column with the active tile or bitmap addressing rules.
pub fn pixel(self: AffineLine, display: Display, x: usize) ?u16 {
    const screen_x: i32 = @intCast(x - x % self.mosaic_width);
    const sx = (self.start_x + self.dx * screen_x) >> 8;
    const sy = (self.start_y + self.dy * screen_x) >> 8;
    const mode = display.control & 7;
    if (mode <= 2) {
        const tiles = AffineTiles.init(self.control);
        if (self.control & (1 << 13) == 0) {
            if (sx < 0 or sy < 0 or sx >= tiles.size or sy >= tiles.size) return null;
        }
        const index = tiles.index(display.vram, sx, sy);
        return if (index == 0) null else readHalf(display.palette, @as(usize, index) * 2);
    }
    const width: usize = if (mode == 5) 160 else video.width;
    const height: usize = if (mode == 5) 128 else video.height;
    if (sx < 0 or sy < 0 or sx >= width or sy >= height) return null;
    const offset = @as(usize, @intCast(sy)) * width + @as(usize, @intCast(sx));
    const page: usize = if (mode != 3 and display.control & (1 << 4) != 0) 0xA000 else 0;
    if (mode == 4) {
        const index = display.vram[page + offset];
        return if (index == 0) null else readHalf(display.palette, @as(usize, index) * 2);
    }
    return readHalf(display.vram, page + offset * 2);
}

pub fn mode4SourceRow(self: Display, y: usize) *const [video.width]u8 {
    const page: usize = if (self.control & (1 << 4) != 0) 0xA000 else 0;
    return self.vram[page + y * video.width ..][0..video.width];
}

// A horizontal affine span samples a single palette-indexed row. Check both
// ends once so negative steps and fractional scaling use the same inner loop.
pub fn fetchMode4Row(self: Display, background: ?AffineLine, pixels: *[video.width]PalettePixel) bool {
    const bg = background orelse {
        pixels.* = @splat(.{});
        return true;
    };
    if (bg.dy != 0 or bg.mosaic_width != 1) return false;
    const sy = bg.start_y >> 8;
    const last_x = bg.start_x + @as(i32, bg.dx) * @as(i32, video.width - 1);
    if (sy < 0 or sy >= video.height or @min(bg.start_x, last_x) < 0 or
        @max(bg.start_x, last_x) >= video.width << 8) return false;

    const source = mode4SourceRow(self, @intCast(sy));
    var sx = bg.start_x;
    for (pixels) |*pixel_out| {
        const index = source[@intCast(sx >> 8)];
        pixel_out.* = .{ .index = index, .rank = if (index == 0) backdrop_rank else bg.rank };
        sx += bg.dx;
    }
    return true;
}

const AffineTiles = struct {
    size: usize,
    screen_base: usize,
    character_base: usize,

    fn init(control: u16) AffineTiles {
        return .{
            .size = @as(usize, 128) << @intCast(control >> 14),
            .screen_base = @as(usize, (control >> 8) & 31) * 0x800,
            .character_base = @as(usize, (control >> 2) & 3) * 0x4000,
        };
    }

    inline fn index(
        self: AffineTiles,
        vram: *const [background_vram_size + object_vram_size]u8,
        source_x: i32,
        source_y: i32,
    ) u8 {
        const x = @as(u32, @bitCast(source_x)) & (self.size - 1);
        const y = @as(u32, @bitCast(source_y)) & (self.size - 1);
        const entry = self.screen_base + (y / 8) * (self.size / 8) + x / 8;
        const tile = vram[entry % background_vram_size];
        return vram[self.character_base + @as(usize, tile) * 64 + (y % 8) * 8 + x % 8];
    }
};

test "tiled affine scanlines match the effects compositor across clipping and wrapping" {
    var random = std.Random.DefaultPrng.init(112);
    var vram: [background_vram_size + object_vram_size]u8 = undefined;
    var palette: [1024]u8 = undefined;
    random.random().bytes(&vram);
    random.random().bytes(&palette);
    for (vram[0..0x4000], 0..) |*index, i| {
        if (i % 3 == 0) index.* = 0;
    }

    var regs: DisplayRegisters = .{};
    var display: Display = .{
        .control = 0x0C02,
        .green_swap = false,
        .vertical_windows = .{},
        .registers = &regs,
        .vram = &vram,
        .palette = &palette,
        .oam = undefined,
    };
    // BG2 starts left of its map. BG3 crosses it along a different source axis.
    regs.write(0x0400_0028, 0xE000);
    regs.write(0x0400_002A, 0x0FFF);
    regs.write(0x0400_0034, @bitCast(@as(i16, -128)));
    regs.write(0x0400_003C, 96 << 8);
    const mask: [video.width]u8 = @splat(0x0F);
    for ([_]u16{ 0, 0x2000 }) |wrap| {
        for ([_]i16{ -192, 0, 192, 256, 512 }) |step| {
            for ([_]u16{ 0, 2 }) |priority| {
                regs.write(0x0400_000C, 0x5F00 | wrap | priority);
                regs.write(0x0400_000E, 0x1C01);
                regs.write(0x0400_0020, @bitCast(step));
                regs.write(0x0400_0024, 133);
                var actual: [video.width]video.Rgb = undefined;
                var expected: @TypeOf(actual) = undefined;
                var latch: u16 = 0xABCD;
                display.bg_pixel_mask = null;
                display.renderLine(65, &actual, &latch);
                // An all-visible mask keeps the same layers in the effects compositor.
                display.bg_pixel_mask = &mask;
                display.renderLine(65, &expected, &latch);
                try std.testing.expectEqualSlices(video.Rgb, &expected, &actual);
                try std.testing.expectEqual(@as(u16, 0xABCD), latch);
            }
        }
    }
}

test "tiled affine effects match scalar composition across clipping and wrapping" {
    var random = std.Random.DefaultPrng.init(631);
    var vram: [background_vram_size + object_vram_size]u8 = undefined;
    var palette: [1024]u8 = undefined;
    random.random().bytes(&vram);
    random.random().bytes(&palette);
    var regs: DisplayRegisters = .{};
    regs.write(0x0400_004C, 3); // Only horizontal mosaic.
    regs.write(0x0400_0052, 0x080C);
    regs.write(0x0400_0054, 11);
    regs.write(0x0400_000A, 0x0981);
    regs.write(0x0400_0022, @bitCast(@as(i16, -73)));
    regs.write(0x0400_0026, 164);
    regs.write(0x0400_0030, 0); // Constant BG3 source across the row.
    var oam: [1024]u8 = @splat(0);
    for (0..128) |i| oam[8 * i + 1] = 2;
    oam[1] = 4; // Semitransparent OBJ.
    const mask: [video.width]u8 = @splat(0x0E);
    var display: Display = .{
        .control = 0,
        .green_swap = true,
        .vertical_windows = .{},
        .registers = &regs,
        .vram = &vram,
        .palette = &palette,
        .oam = &oam,
        .bg_pixel_mask = &mask,
    };
    for ([_]u16{ 0x1701, 0x1C02 }) |control| {
        display.control = control;
        // BG0 is masked and BG3 samples a constant coordinate. Enabling
        // horizontal mosaic on either selects scalar composition with identical pixels.
        const mosaic_layer: u32 = if (control & 7 == 1) 0x0400_0008 else 0x0400_000E;
        for ([_]u16{ 0x0202, 0x2680 }) |bg2| {
            regs.write(0x0400_000C, bg2);
            for ([_]i16{ -353, 0, 275 }) |dx| {
                regs.write(0x0400_0020, @bitCast(dx));
                regs.write(0x0400_0024, 17);
                regs.write(0x0400_0028, 88 << 8);
                for ([_]u16{ 0x3F7F, 0x3FBF, 0x3FFF }) |effect| {
                    regs.write(0x0400_0050, effect);
                    var actual: [video.width]video.Rgb = undefined;
                    var expected: @TypeOf(actual) = undefined;
                    var latch: u16 = 0xC123;
                    var expected_latch = latch;
                    regs.write(mosaic_layer, 0x0180);
                    display.renderLine(3, &actual, &latch);
                    regs.write(mosaic_layer, 0x01C0);
                    display.renderLine(3, &expected, &expected_latch);
                    try std.testing.expectEqualSlices(video.Rgb, &expected, &actual);
                    try std.testing.expectEqual(expected_latch, latch);
                }
            }
        }
    }
}
