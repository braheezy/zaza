//! Evaluates GBA sprites for one scanline, including clipping, tile fetches and priority ties.

const std = @import("std");
const video = @import("video.zig");
const Sprites = @This();
const pixels_shared = @import("pixels.zig");
const background_vram_size = pixels_shared.background_vram_size;
const object_vram_size = pixels_shared.object_vram_size;
const backdrop_rank = pixels_shared.backdrop_rank;
const decodeTileRow = pixels_shared.decodeTileRow;
const readHalf = pixels_shared.readHalf;
const mosaicSize = pixels_shared.mosaicSize;
const tilePixel = pixels_shared.tilePixel;

control: u16,
oam: *const [1024]u8,
vram: *const [background_vram_size + object_vram_size]u8,

/// Tracks the sprite coverage and palette banks of the composited row snapshot.
pub const ObjectSnapshot = struct {
    oam: [1024]u8 = undefined,
    palette_banks: [video.height]u16 = undefined,
    candidates: [video.height][2]u64 = undefined,
    state: enum { empty, unchecked, matching, changed, checked_rows } = .empty,
    matching_rows: std.StaticBitSet(video.height) = .initEmpty(),

    pub fn update(self: *ObjectSnapshot, oam: *const [1024]u8) void {
        self.oam = oam.*;
        collectCoverage(oam, &self.palette_banks, &self.candidates);
        self.state = .matching;
    }

    /// A fresh latch can contain the same bytes, including after an identical DMA write.
    pub fn onLatch(self: *ObjectSnapshot) void {
        if (self.state != .empty) self.state = .unchecked;
    }

    pub fn matches(self: *ObjectSnapshot, oam: *const [1024]u8) bool {
        if (self.state == .unchecked)
            self.state = if (std.mem.eql(u8, &self.oam, oam)) .matching else .changed;
        return self.state == .matching;
    }

    /// A mid-frame OAM update can leave other scanlines identical to the snapshot.
    pub fn matchesRow(self: *ObjectSnapshot, oam: *const [1024]u8, y: usize) bool {
        if (self.matches(oam)) return true;
        if (self.state == .changed) {
            self.matching_rows = .initFull();
            invalidateObjectRows(&self.matching_rows, &self.oam, oam, 0);
            self.state = .checked_rows;
        }
        return self.state == .checked_rows and self.matching_rows.isSet(y);
    }

    pub fn hasCandidates(self: *ObjectSnapshot, oam: *const [1024]u8, y: usize) bool {
        // Every sprite that covers this row contributes at least one palette bank.
        if (self.matches(oam)) return self.palette_banks[y] != 0;
        return hasObjectCandidates(oam, y);
    }
};

pub fn hasObjectCandidates(oam: *const [1024]u8, y: usize) bool {
    for (0..16) |group| {
        if (objectCandidates(oam, group * 8, @intCast(y), false) != 0) return true;
    }
    return false;
}

pub fn objectPaletteBanks(oam: *const [1024]u8, banks: *[video.height]u16) void {
    collectCoverage(oam, banks, null);
}

fn collectCoverage(oam: *const [1024]u8, banks: *[video.height]u16, candidates: ?*[video.height][2]u64) void {
    banks.* = @splat(0);
    if (candidates) |rows| rows.* = @splat(@splat(0));
    for (0..128) |i| {
        const y: u8 = @truncate(readHalf(oam, i * 8));
        const obj = Object.onLine(oam, i, y) orelse continue;
        const bit = @as(u64, 1) << @as(u6, @truncate(i));
        const mask = if (obj.eight_bit) @as(u16, 0xffff) else @as(u16, 1) << @intCast(obj.third >> 12);
        for (0..obj.canvas_height) |dy| {
            const line = (@as(usize, y) + dy) & 255;
            if (line < video.height) {
                banks[line] |= mask;
                if (candidates) |rows| rows[line][i / 64] |= bit;
            }
        }
    }
}

// Changing a descriptor can reveal sprites later in the same line's cycle
// budget. Invalidate every row covered by either its old or new canvas.
pub fn invalidateObjectRows(valid: *std.StaticBitSet(video.height), old: *const [1024]u8, new: *const [1024]u8, pages: u32) void {
    var matrices: u32 = 0;
    for (0..128) |i| {
        if (readHalf(old, i * 8 + 6) != readHalf(new, i * 8 + 6)) matrices |= @as(u32, 1) << @intCast(i / 4);
    }
    for (0..128) |i| {
        const changed = !std.mem.eql(u8, old[i * 8 ..][0..6], new[i * 8 ..][0..6]);
        if (!changed and pages == 0 and matrices == 0) continue;
        const y: u8 = @truncate(readHalf(old, i * 8));
        if (Object.onLine(old, i, y)) |obj| {
            const matrix = @as(u32, 1) << @intCast((obj.second >> 9) & 31);
            // Cover both tile mappings with the larger 2D stride and 8bpp
            // width. OBJ addresses wrap after the last 1 KiB page.
            const tile: u32 = obj.third & 1023;
            const start = (tile & ~@as(u32, 1)) / 32;
            const last = (tile + @as(u32, @intCast(obj.height / 8 - 1)) * 32 + @as(u32, @intCast(obj.width / 8 * 2)) - 1) / 32;
            const relevant = std.math.rotl(u32, (@as(u32, 1) << @intCast(last - start + 1)) - 1, start);
            if (changed or (obj.matrix != null and matrix & matrices != 0) or pages & relevant != 0)
                invalidateCanvas(valid, y, obj.canvas_height);
        }
        if (changed) {
            const next_y: u8 = @truncate(readHalf(new, i * 8));
            if (Object.onLine(new, i, next_y)) |obj| invalidateCanvas(valid, next_y, obj.canvas_height);
        }
    }
}

fn invalidateCanvas(valid: *std.StaticBitSet(video.height), y: usize, height: usize) void {
    const end = y + height;
    if (y < video.height) valid.setRangeValue(.{ .start = y, .end = @min(end, video.height) }, false);
    if (end > 256) valid.setRangeValue(.{ .start = 0, .end = end - 256 }, false);
}

/// Evaluate OAM in order until the scanline cycle budget is exhausted.
pub fn drawObjects(self: Sprites, y: usize, mosaic: u16, row: *[video.width]PalettePixel, snapshot: ?*ObjectSnapshot) void {
    var cycles: usize = if (self.control & (1 << 5) != 0) 954 else 1210;
    if (snapshot) |objects| {
        if (objects.matchesRow(self.oam, y)) {
            for (objects.candidates[y], 0..) |bits, group| {
                var mask = bits;
                while (mask != 0) : (mask &= mask - 1) {
                    if (cycles == 0) return;
                    self.drawCandidate(y, mosaic, row, group * 64 + @as(usize, @ctz(mask)), &cycles);
                }
            }
            return;
        }
    }
    for (0..16) |group| {
        var mask = objectCandidates(self.oam, group * 8, @intCast(y), false);
        while (mask != 0) : (mask &= mask - 1) {
            if (cycles == 0) return;
            self.drawCandidate(y, mosaic, row, group * 8 + @as(usize, @ctz(mask)), &cycles);
        }
    }
}

inline fn drawCandidate(self: Sprites, y: usize, mosaic: u16, row: *[video.width]PalettePixel, index: usize, cycles: *usize) void {
    const attributes = Object.onLine(self.oam, index, y) orelse return;
    // Invisible columns still consume the hardware scanline budget.
    const overhead: usize = if (attributes.matrix != null) 10 else 0;
    const pixel_cycles: usize = if (attributes.matrix != null) 2 else 1;
    cycles.* -|= overhead;
    const pixels = @min(attributes.canvas_width, cycles.* / pixel_cycles);
    cycles.* -|= attributes.canvas_width * pixel_cycles;
    self.drawObjectRow(attributes, mosaic, pixels, row);
}

fn drawObjectRow(self: Sprites, attributes: Object, mosaic: u16, pixels: usize, row: *[video.width]PalettePixel) void {
    const relative_y = attributes.line_y;
    const use_mosaic = attributes.first & (1 << 12) != 0;
    const sample_y = if (use_mosaic) relative_y - relative_y % mosaicSize(mosaic, 12) else relative_y;
    const line = ObjectLine.init(attributes, sample_y);
    const mosaic_width = if (use_mosaic) mosaicSize(mosaic, 8) else 1;
    if (mosaic_width == 1) {
        // A sprite is at most 128 pixels wide, so only one visible span can wrap in.
        var span: ScanlineSpan = if (attributes.x < video.width)
            .{ .first = 0, .end = @min(pixels, video.width - attributes.x) }
        else
            .{ .first = 512 - attributes.x, .end = pixels };
        if (span.first >= span.end) return;
        if (attributes.matrix == null) {
            if (attributes.eight_bit) {
                self.drawRegularTiles(8, attributes, @intCast(line.start_y >> 8), span, row);
            } else {
                self.drawRegularTiles(4, attributes, @intCast(line.start_y >> 8), span, row);
            }
            return;
        }
        if (!span.clipAxis(line.start_x, line.dx, attributes.width)) return;
        if (!span.clipAxis(line.start_y, line.dy, attributes.height)) return;
        const dest = (attributes.x + span.first) & 511;
        for (span.first..span.end, row[dest..][0 .. span.end - span.first]) |column, *pixel| {
            const x: i32 = @intCast(column);
            const tx: usize = @intCast((line.start_x + line.dx * x) >> 8);
            const ty: usize = @intCast((line.start_y + line.dy * x) >> 8);
            const index = self.objectTexel(attributes, tx, ty) orelse continue;
            pixel.plot(attributes, index);
        }
    } else {
        var start: usize = 0;
        while (start < pixels) : (start += mosaic_width) {
            const index = self.objectLinePixel(attributes, line, start) orelse continue;
            for (start..@min(pixels, start + mosaic_width)) |relative_x| {
                const x = (attributes.x + relative_x) & 511;
                if (x < video.width) row[x].plot(attributes, index);
            }
        }
    }
}

// A regular sprite walks contiguous texels within each tile, even when flipped.
fn drawRegularTiles(
    self: Sprites,
    comptime bits: usize,
    object: Object,
    y: usize,
    span: ScanlineSpan,
    row: *[video.width]PalettePixel,
) void {
    const linear = self.control & (1 << 6) != 0;
    const stride = if (linear) object.width * bits else 1024;
    var tile: usize = object.third & 1023;
    if (bits == 8 and !linear) tile &= ~@as(usize, 1);
    const base = tile * 32 + (y / 8) * stride + (y & 7) * bits;
    const flip = object.second & (1 << 12) != 0;
    const bank: u8 = @truncate((object.third >> 8) & 0xF0);
    var x = span.first;
    while (x < span.end) {
        const tile_x = if (flip) (object.width - 1 - x) / 8 else x / 8;
        const address = (base + tile_x * 8 * bits) % object_vram_size;
        const first = x & 7;
        const count = @min(span.end - x, 8 - first);
        if (self.control & 7 < 3 or address >= object_vram_size / 2) {
            const bytes = self.vram[background_vram_size + address ..][0..bits];
            const indices = decodeTileRow(bits, bytes, flip, bank);
            const dest = (object.x + x) & 511;
            if (count == 8) {
                PalettePixel.plotTile(row[dest..][0..8], object, indices);
            } else {
                for (row[dest..][0..count], indices[first..][0..count]) |*pixel, index| {
                    if (index != 0) pixel.plot(object, index);
                }
            }
        }
        x += count;
    }
}

fn objectLinePixel(self: Sprites, object: Object, line: ObjectLine, x: usize) ?usize {
    const column: i32 = @intCast(x);
    const sx = (line.start_x + line.dx * column) >> 8;
    const sy = (line.start_y + line.dy * column) >> 8;
    if (sx < 0 or sy < 0 or sx >= object.width or sy >= object.height) return null;
    return self.objectTexel(object, @intCast(sx), @intCast(sy));
}

fn objectTexel(self: Sprites, object: Object, tx: usize, ty: usize) ?usize {
    const tile_units: usize = if (object.eight_bit) 2 else 1;
    const one_dimensional = self.control & (1 << 6) != 0;
    const stride = if (one_dimensional) object.width / 8 * tile_units else 32;
    var tile: usize = object.third & 0x03FF;
    if (object.eight_bit and !one_dimensional) tile &= ~@as(usize, 1);
    tile += ty / 8 * stride + tx / 8 * tile_units;
    // A 256-color tile spans two 32-byte character units, including at wraparound.
    const tile_y = ty & 7;
    if (object.eight_bit) tile += tile_y / 4;
    tile &= 0x3FF;
    if (self.control & 7 >= 3 and tile < 512) return null;
    const tile_base = background_vram_size + tile * 32;
    const index = tilePixel(self.vram, tile_base, tx & 7, if (object.eight_bit) tile_y & 3 else tile_y, object.eight_bit);
    if (index == 0) return null;
    const bank: usize = if (object.eight_bit) 0 else (object.third >> 12) * 16;
    return bank + index;
}

// A regular sprite can cover at most 64 lines, a double-size affine sprite 128.
// Test eight Y coordinates together. Bit zero is the earliest sprite in OAM.
pub fn objectCandidates(oam: *const [1024]u8, first: usize, y: u8, comptime semitransparent_only: bool) u8 {
    const Lanes = @Vector(8, u16);
    var attr: Lanes = undefined;
    inline for (0..8) |i| attr[i] = readHalf(oam, (first + i) * 8);
    const style = (attr >> @splat(8)) & @as(Lanes, @splat(3));
    const distance = (@as(Lanes, @splat(y)) -% attr) & @as(Lanes, @splat(255));
    const bound = @select(u16, style == @as(Lanes, @splat(3)), @as(Lanes, @splat(128)), @as(Lanes, @splat(64)));
    const height = @select(u16, style == @as(Lanes, @splat(2)), @as(Lanes, @splat(0)), bound);
    const bits: Lanes = .{ 1, 2, 4, 8, 16, 32, 64, 128 };
    const selected = if (semitransparent_only)
        @select(u16, (attr & @as(Lanes, @splat(0xC00))) == @as(Lanes, @splat(0x400)), bits, @as(Lanes, @splat(0)))
    else
        bits;
    return @intCast(@reduce(.Or, @select(u16, distance < height, selected, @as(Lanes, @splat(0)))));
}

/// OAM geometry before windowing, transparency and scanline cycle limits.
pub const Descriptor = struct {
    id: usize,
    x: i32,
    y: i32,
    width: usize,
    height: usize,
    tile: u16,
    priority: u16,
    mode: u2,
    affine: bool,
    palette: ?u16,

    pub fn read(oam: *const [1024]u8, index: usize) ?Descriptor {
        if (index >= 128) return null;
        const top = oam[index * 8];
        const obj = Object.onLine(oam, index, top) orelse return null;
        // Coordinates wrap at 512x256. Keep partially clipped canvases.
        if (obj.x >= video.width and obj.x + obj.canvas_width <= 512) return null;
        if (top >= video.height and @as(usize, top) + obj.canvas_height <= 256) return null;
        return .{
            .id = index,
            .x = @as(i32, @intCast(obj.x)) - @as(i32, if (obj.x >= video.width) 512 else 0),
            .y = @as(i32, top) - @as(i32, if (top >= video.height) 256 else 0),
            .width = obj.canvas_width,
            .height = obj.canvas_height,
            .tile = obj.third & 0x3ff,
            .priority = (obj.third >> 10) & 3,
            .mode = obj.mode,
            .affine = obj.matrix != null,
            .palette = if (obj.eight_bit) null else obj.third >> 12,
        };
    }
};

const Object = struct {
    first: u16,
    second: u16,
    third: u16,
    x: usize,
    width: usize,
    height: usize,
    canvas_width: usize,
    canvas_height: usize,
    line_y: usize,
    rank: u5,
    matrix: ?[4]i16,
    eight_bit: bool,
    mode: u2,

    fn onLine(oam: []const u8, index: usize, y: usize) ?Object {
        const first = readHalf(oam, index * 8);
        const second = readHalf(oam, index * 8 + 2);
        const third = readHalf(oam, index * 8 + 4);
        const affine = first & (1 << 8) != 0;
        const double_or_hidden = first & (1 << 9) != 0;
        const mode: u2 = @truncate(first >> 10);
        const shape = first >> 14;
        if ((!affine and double_or_hidden) or shape == 3 or mode == 3) return null;
        const sizes = [3][4][2]usize{
            .{ .{ 8, 8 }, .{ 16, 16 }, .{ 32, 32 }, .{ 64, 64 } },
            .{ .{ 16, 8 }, .{ 32, 8 }, .{ 32, 16 }, .{ 64, 32 } },
            .{ .{ 8, 16 }, .{ 8, 32 }, .{ 16, 32 }, .{ 32, 64 } },
        };
        const width, const height = sizes[shape][second >> 14];
        const scale: usize = if (double_or_hidden) 2 else 1;
        const relative_y = (y -% @as(usize, @as(u8, @truncate(first)))) & 255;
        if (relative_y >= height * scale) return null;
        const matrix_offset = @as(usize, (second >> 9) & 31) * 32;
        return .{
            .first = first,
            .line_y = relative_y,
            .second = second,
            .third = third,
            .x = second & 511,
            .width = width,
            .height = height,
            .canvas_width = width * scale,
            .canvas_height = height * scale,
            .rank = @intCast(((third >> 10) & 3) * 5),
            .matrix = if (affine) .{
                @bitCast(readHalf(oam, matrix_offset + 6)),
                @bitCast(readHalf(oam, matrix_offset + 14)),
                @bitCast(readHalf(oam, matrix_offset + 22)),
                @bitCast(readHalf(oam, matrix_offset + 30)),
            } else null,
            .eight_bit = first & (1 << 13) != 0,
            .mode = mode,
        };
    }
};

pub const ScanlineSpan = struct {
    first: usize,
    end: usize,

    /// Intersect the half-open column span with 0 <= origin + step * column < size * 256.
    pub fn clipAxis(span: *ScanlineSpan, origin: i32, step: i32, size: usize) bool {
        const limit = @as(i32, @intCast(size)) << 8;
        // Reflect negative steps so both endpoints can use the same inequalities.
        const start = if (step < 0) limit - 1 - origin else origin;
        const delta: i32 = @intCast(@abs(step));
        const left = start + delta * @as(i32, @intCast(span.first));
        const right = start + delta * @as(i32, @intCast(span.end - 1));
        if (right < 0 or left >= limit) return false;
        if (left < 0) span.first += @intCast(1 + @divTrunc(-1 - left, delta));
        if (right >= limit) span.end -= @intCast(1 + @divTrunc(right - limit, delta));
        return span.first < span.end;
    }
};

// Starting texel and horizontal steps use 8 fractional bits, including for flipped sprites.
const ObjectLine = struct {
    start_x: i32,
    start_y: i32,
    dx: i32,
    dy: i32,

    fn init(object: Object, sample_y: usize) ObjectLine {
        const y: i32 = @intCast(sample_y);
        const w: i32 = @intCast(object.width);
        const h: i32 = @intCast(object.height);
        if (object.matrix) |matrix| {
            const left = -@as(i32, @intCast(object.canvas_width / 2));
            const line_y = y - @as(i32, @intCast(object.canvas_height / 2));
            const pa, const pb, const pc, const pd = matrix;
            return .{
                .start_x = w * 128 + pa * left + pb * line_y,
                .start_y = h * 128 + pc * left + pd * line_y,
                .dx = pa,
                .dy = pc,
            };
        }
        const flip_x = object.second & (1 << 12) != 0;
        return .{
            .start_x = if (flip_x) (w - 1) << 8 else 0,
            .start_y = (if (object.second & (1 << 13) != 0) h - 1 - y else y) << 8,
            .dx = if (flip_x) -256 else 256,
            .dy = 0,
        };
    }
};

// The two palette banks share a nine-bit index. Keep the winning index until composition.
pub const PalettePixel = packed struct(u16) {
    index: u9 = 0,
    rank: u5 = backdrop_rank,
    semitransparent: bool = false,
    window: bool = false,

    fn plot(self: *PalettePixel, object: Object, index: usize) void {
        if (object.mode == 2) {
            self.window = true;
        } else if (object.rank < self.rank) {
            self.* = .{
                .index = 0x100 | @as(u9, @intCast(index)),
                .rank = object.rank,
                .semitransparent = object.mode == 1,
                .window = self.window,
            };
        }
    }

    inline fn plotTile(pixels: *[8]PalettePixel, object: Object, indices: @Vector(8, u8)) void {
        const Words = @Vector(8, u16);
        const previous: Words = @bitCast(pixels.*);
        const visible = indices != @as(@Vector(8, u8), @splat(0));
        const window: Words = @splat(@as(u16, @bitCast(PalettePixel{ .rank = 0, .window = true })));
        if (object.mode == 2) {
            pixels.* = @bitCast(previous | @select(u16, visible, window, @as(Words, @splat(0))));
            return;
        }
        const rank_mask: Words = @splat(@as(u16, @bitCast(PalettePixel{ .rank = 31 })));
        const attr: Words = @splat(@as(u16, @bitCast(PalettePixel{
            .index = 0x100,
            .rank = object.rank,
            .semitransparent = object.mode == 1,
        })));
        const wins = (attr & rank_mask) < (previous & rank_mask);
        pixels.* = @bitCast(@select(u16, visible & wins, (previous & window) | attr | @as(Words, indices), previous));
    }

    pub fn color(self: PalettePixel, palette: *const [1024]u8) u16 {
        return readHalf(palette, @as(usize, self.index) * 2);
    }
};

test "affine sprite clipping keeps exactly the columns inside the source axis" {
    const origins = [_]i32{ -16385, -2048, -1, 0, 1, 2047, 2048, 16384 };
    const steps = [_]i32{ -32768, -257, -256, -1, 0, 1, 255, 256, 32767 };
    for (origins) |origin| {
        for (steps) |step| {
            var span: ScanlineSpan = .{ .first = 3, .end = 67 };
            const visible = span.clipAxis(origin, step, 8);
            for (3..67) |x| {
                const source = origin + step * @as(i32, @intCast(x));
                try std.testing.expectEqual(source >= 0 and source < 8 * 256, visible and x >= span.first and x < span.end);
            }
        }
    }
}

test "regular OBJ tiles match individual texels through clipping and priority ties" {
    var random = std.Random.DefaultPrng.init(632);
    var vram: [background_vram_size + object_vram_size]u8 = undefined;
    random.random().bytes(&vram);
    var oam: [1024]u8 = @splat(0);
    var display: Sprites = .{ .control = 0, .vram = &vram, .oam = &oam };
    for ([_]u16{ 0, 0x40, 4, 0x44 }) |control| {
        display.control = control;
        for ([_]u16{ 0, 0x2000 }) |depth| {
            for ([_]u16{ 0, 0x1000, 0x2000, 0x3000 }) |flips| {
                for ([_]u16{ 3, 227, 507 }) |x| {
                    var actual: [video.width]PalettePixel = @splat(.{});
                    var expected = actual;
                    for ([_]u16{ 0x0800, 0x0400, 0, 0 }, [_]u16{ 0x57FF, 0x57FF, 0x23FF, 0x13F1 }) |mode, tile| {
                        std.mem.writeInt(u16, oam[0..2], depth | mode, .little);
                        std.mem.writeInt(u16, oam[2..4], 0x8000 | flips | x, .little);
                        std.mem.writeInt(u16, oam[4..6], tile, .little);
                        const obj = Object.onLine(&oam, 0, 13).?;
                        const line = ObjectLine.init(obj, obj.line_y);
                        // The cycle budget ends in the middle of a tile.
                        display.drawObjectRow(obj, 0, 29, &actual);
                        for (0..29) |col| {
                            const dest = (x + col) & 511;
                            if (dest >= video.width) continue;
                            if (display.objectLinePixel(obj, line, col)) |index| expected[dest].plot(obj, index);
                        }
                        try std.testing.expectEqualSlices(PalettePixel, &expected, &actual);
                    }
                }
            }
        }
    }
}

test "latched sprite lists preserve OAM order and scanline budgets" {
    var random = std.Random.DefaultPrng.init(691);
    var vram: [background_vram_size + object_vram_size]u8 = undefined;
    var oam: [1024]u8 = undefined;
    random.random().bytes(&vram);
    random.random().bytes(&oam);
    var snapshot: ObjectSnapshot = .{};
    snapshot.update(&oam);
    for ([_]u16{ 0, 0x60 }) |control| {
        const sprites = Sprites{ .control = control, .vram = &vram, .oam = &oam };
        for (0..video.height) |y| {
            var expected: [video.width]PalettePixel = @splat(.{});
            var actual = expected;
            sprites.drawObjects(y, 0x4200, &expected, null);
            sprites.drawObjects(y, 0x4200, &actual, &snapshot);
            try std.testing.expectEqualSlices(PalettePixel, &expected, &actual);
        }
    }
}
