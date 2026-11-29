//! Fetches GBA text-background tiles and tracks the bus word shared by all text layers.

const std = @import("std");
const video = @import("video.zig");
const pixels_shared = @import("display_pixels.zig");
const background_vram_size = pixels_shared.background_vram_size;
const readHalf = pixels_shared.readHalf;
const decodeTileRow = pixels_shared.decodeTileRow;
const TextFetch = @This();

vram: *const [background_vram_size]u8,

// The final screen-entry fetch can outlive the last tile-data fetch.
const text_entry_cutoff = 1007;
const text_data_cutoff = 1004;

pub const Background = struct {
    character_base: usize,
    screen_base: usize,
    wide: bool,
    tall: bool,
    eight_bit: bool,
    scroll_x: usize,
    sample_y: usize,
    mosaic_width: usize,
    rank: u5,

    fn xMask(self: Background) usize {
        return if (self.wide) 511 else 255;
    }

    pub fn yMask(self: Background) usize {
        return if (self.tall) 511 else 255;
    }
};

pub const AlignedTextRow = struct {
    revision: u64,
    start: u16,
    character_base: u16,
    tile_y: u3,
    latch: u16,
};

pub const TextRowCache = struct {
    revision: u64,
    previous: ?AlignedTextRow,
    pixels: *const [video.width]u8,
    next: ?AlignedTextRow = null,
};

/// Reuse or decode an aligned 4bpp row when every fetch is backed by VRAM.
pub fn fetchAlignedText4(
    self: TextFetch,
    bg: Background,
    pixels: *[video.width]u8,
    latch: *u16,
    cache: *TextRowCache,
) ?*const [video.width]u8 {
    const y = bg.sample_y & bg.yMask();
    const map = bg.screen_base + (y >> 8) * 0x800 + ((y >> 3) & 31) * 64;
    if (map >= background_vram_size) return null;
    const start = map + ((bg.scroll_x & 255) >> 3) * 2;
    const tile_y: u3 = @truncate(y);
    if (cache.previous) |previous| {
        if (previous.revision == cache.revision and previous.start == start and
            previous.character_base == bg.character_base and previous.tile_y == tile_y)
        {
            // A fully backed row drives the same final word regardless of the incoming latch.
            latch.* = previous.latch;
            cache.next = previous;
            return cache.pixels;
        }
    }
    for (0..video.width / 8) |column| {
        const entry = readHalf(self.vram, start + column * 2);
        const bytes = self.textRowBytes(4, bg.character_base, y, entry) orelse return null;
        pixels[column * 8 ..][0..8].* = decodeTextRow(4, bytes, entry);
    }
    // The last bus drive comes from the tile fetched beyond the visible row.
    const last = readHalf(self.vram, start + (video.width / 8) * 2);
    const bytes = self.textRowBytes(4, bg.character_base, y, last) orelse return null;
    latch.* = readHalf(bytes, if (last & 0x400 == 0) 2 else 0);
    cache.next = .{
        .revision = cache.revision,
        .start = @intCast(start),
        .character_base = @intCast(bg.character_base),
        .tile_y = tile_y,
        .latch = latch.*,
    };
    return pixels;
}

fn fetchBackgroundHalf(self: TextFetch, address: usize, latch: *u16) u16 {
    if (address < background_vram_size) latch.* = readHalf(self.vram, address);
    return latch.*;
}

/// Fetch visible indices and update the shared bus latch in hardware slot order.
pub fn fetchTextLine(self: TextFetch, backgrounds: []const ?Background, pixels: *[4][video.width]u8, latch: *u16, visible_layers: u8) void {
    // Mapped fetches are independent. An unmapped read needs the bus value
    // from the immediately preceding slot, which may belong to another BG.
    if (self.fetchMappedMaps(backgrounds, pixels, latch, visible_layers, null)) return;
    var only_layer: ?usize = null;
    for (backgrounds, 0..) |background, layer| {
        if (background == null) continue;
        if (only_layer != null) {
            self.fetchMixedTextLine(backgrounds, pixels, latch);
            return;
        }
        only_layer = layer;
    }
    const layer = only_layer.?;
    const bg = backgrounds[layer].?;
    if (bg.eight_bit) {
        self.fetchSingleTextLine(8, bg, layer, &pixels[layer], latch);
    } else {
        self.fetchSingleTextLine(4, bg, layer, &pixels[layer], latch);
    }
}

fn fetchSingleTextLine(
    self: TextFetch,
    comptime bits: usize,
    bg: Background,
    layer: usize,
    pixels: *[video.width]u8,
    latch: *u16,
) void {
    // With one layer, each map read is followed by its tile row's data beats.
    const fine = bg.scroll_x & 7;
    const y = bg.sample_y & bg.yMask();
    const block_row = (y >> 8) * @as(usize, if (bg.wide) 2 else 1);
    const map_row = bg.screen_base + block_row * 0x800 + ((y >> 3) & 31) * 64;
    const first_cycle = (8 - fine) * 4 + layer;
    var decoded: [32][8]u8 = undefined;
    const entry_count = (text_entry_cutoff - 1 - first_cycle) / 32 + 1;
    for (0..entry_count) |tile| {
        const tile_x = (bg.scroll_x >> 3) + tile;
        const block = if (bg.wide) (tile_x >> 5) & 1 else 0;
        const entry = self.fetchBackgroundHalf(map_row + block * 0x800 + (tile_x & 31) * 2, latch);
        if (first_cycle + tile * 32 >= text_data_cutoff) break;
        if (self.textRowBytes(bits, bg.character_base, y, entry)) |bytes| {
            decoded[tile] = decodeTextRow(bits, bytes, entry);
            latch.* = readHalf(bytes, if (entry & 0x400 != 0) 0 else bits - 2);
        } else {
            // No other layer can drive the bus between these unmapped beats.
            const words: [bits / 2]u16 = @splat(std.mem.nativeToLittle(u16, latch.*));
            decoded[tile] = decodeTextRow(bits, std.mem.asBytes(&words), entry);
        }
    }
    pixels.* = std.mem.asBytes(&decoded)[fine..][0..video.width].*;
}

fn fetchMappedMaps(self: TextFetch, backgrounds: []const ?Background, pixels: *[4][video.width]u8, latch: *u16, visible_layers: u8, slots: anytype) bool {
    var last: LastFetch = .{ .cycle = 0, .word = latch.* };
    for (backgrounds, 0..) |maybe_bg, layer| {
        const bg = maybe_bg orelse continue;
        const visible = visible_layers & (@as(u8, 1) << @intCast(layer)) != 0;
        const mapped = if (bg.eight_bit)
            self.fetchTileRows(8, bg, layer, &pixels[layer], &last, visible, slots)
        else
            self.fetchTileRows(4, bg, layer, &pixels[layer], &last, visible, slots);
        if (!mapped) return false;
    }
    latch.* = last.word;
    return true;
}

fn fetchMixedTextLine(self: TextFetch, backgrounds: []const ?Background, pixels: *[4][video.width]u8, latch: *u16) void {
    var slots: TextBusDrives = .{};
    if (self.fetchMappedMaps(backgrounds, pixels, latch, 0x0F, &slots)) {
        for (slots.missing[0..slots.count]) |tile| {
            const bg = backgrounds[tile.layer].?;
            const fine = bg.scroll_x & 7;
            if (bg.eight_bit) {
                slots.resolve(8, tile, fine, &pixels[tile.layer]);
            } else {
                slots.resolve(4, tile, fine, &pixels[tile.layer]);
            }
        }
        return;
    }
    // An open-bus map entry determines which tile will be fetched next.
    self.fetchTextBusSlots(backgrounds, pixels, latch);
}

fn fetchTextBusSlots(self: TextFetch, backgrounds: []const ?Background, pixels: *[4][video.width]u8, latch: *u16) void {
    // Each dot grants the text layers one bus slot apiece, in BG number order.
    // Fetch ahead of the visible pixels, even for layers hidden by the compositor.
    var entries: [4]u16 = @splat(0);
    var words: [4]u16 = @splat(0);
    var fetching: [4]bool = @splat(false);
    for (0..260) |dot| {
        for (backgrounds, 0..) |maybe_bg, layer| {
            const bg = maybe_bg orelse continue;
            const step = dot + (bg.scroll_x & 7);
            const phase = (step -% 1) & 7;
            const entry = entries[layer];
            const y = bg.sample_y & bg.yMask();
            if (fetching[layer]) {
                const group: usize = if (bg.eight_bit) 2 else 4;
                const tx = if (entry & 0x400 != 0) 7 - phase else phase;
                if (phase % group == 0) {
                    const ty = if (entry & 0x800 != 0) 7 - (y & 7) else y & 7;
                    const tile_row = @as(usize, entry & 1023) * 8 + ty;
                    const address = bg.character_base + (tile_row * 8 + tx) / group * 2;
                    words[layer] = self.fetchBackgroundHalf(address, latch);
                }
                if (dot >= 9 and dot < 9 + video.width) {
                    const bits: usize = 16 / group;
                    const raw = words[layer] >> @intCast(tx % group * bits);
                    const index: u8 = if (bg.eight_bit) @truncate(raw) else @intCast(raw & 15);
                    const bank: u8 = if (bg.eight_bit or index == 0) 0 else @intCast((entry >> 12) * 16);
                    pixels[layer][dot - 9] = bank + index;
                }
                if (phase == 7) fetching[layer] = false;
            }
            const cycle = dot * 4 + layer;
            if (step >= 8 and step & 7 == 0 and cycle < text_entry_cutoff) {
                const x = ((bg.scroll_x & ~@as(usize, 7)) + step - 8) & bg.xMask();
                const block = (x >> 8) + (y >> 8) * @as(usize, if (bg.wide) 2 else 1);
                const tile = ((y >> 3) & 31) * 32 + ((x >> 3) & 31);
                entries[layer] = self.fetchBackgroundHalf(bg.screen_base + block * 0x800 + tile * 2, latch);
                fetching[layer] = cycle < text_data_cutoff;
            }
        }
    }
}

const LastFetch = struct {
    cycle: usize,
    word: u16,
};

// With backed map entries, every tile address is known before resolving open bus.
// Mark the cycles that drove VRAM data so an unmapped read can find its predecessor.
const TextBusDrives = struct {
    const Tile = struct { cycle: u16, entry: u16, layer: u8, index: u8 };
    const cycle_count = 260 * 4;
    words: [cycle_count]u16 = undefined,
    driven: [(cycle_count + 31) / 32 + 1]u32 = @splat(0),
    missing: [4 * 32]Tile = undefined,
    count: usize = 0,

    // Each tile starts 32 cycles after its predecessor, so both halves of
    // its drive mask can be prepared once for the entire background row.
    fn mark(self: *TextBusDrives, cycle: usize, mask: u64) void {
        self.driven[cycle / 32] |= @truncate(mask);
        self.driven[cycle / 32 + 1] |= @truncate(mask >> 32);
    }

    fn previous(self: *const TextBusDrives, cycle: usize) u16 {
        var block = cycle / 32;
        var bits = self.driven[block] & (@as(u32, std.math.maxInt(u32)) >> @as(u5, @intCast(31 - cycle % 32)));
        if (bits == 0) {
            // The tile's own map entry drove the bus within the preceding eight dots.
            block -= 1;
            bits = self.driven[block];
        }
        std.debug.assert(bits != 0);
        return self.words[block * 32 + 31 - @clz(bits)];
    }

    fn resolve(self: *const TextBusDrives, comptime bits: usize, tile: Tile, fine: usize, pixels: *[video.width]u8) void {
        var bytes: [bits]u8 = undefined;
        for (0..bits / 2) |beat| {
            const offset = if (tile.entry & 0x400 == 0) beat * 2 else bits - 2 - beat * 2;
            const cycle = tile.cycle + 4 + beat * (16 / bits) * 4;
            std.mem.writeInt(u16, bytes[offset..][0..2], self.previous(cycle), .little);
        }
        const decoded = decodeTextRow(bits, &bytes, tile.entry);
        const start = @as(usize, tile.index) * 8;
        const lo = @max(start, fine);
        const hi = @min(start + 8, fine + video.width);
        if (lo < hi) @memcpy(pixels[lo - fine .. hi - fine], decoded[lo - start .. hi - start]);
    }
};

fn fetchTileRows(self: TextFetch, comptime bits: usize, bg: Background, layer: usize, pixels: *[video.width]u8, last: *LastFetch, visible: bool, slots: anytype) bool {
    const record_drives = @TypeOf(slots) != @TypeOf(null);
    const fine = bg.scroll_x & 7;
    const y = bg.sample_y & bg.yMask();
    const block_row = (y >> 8) * @as(usize, if (bg.wide) 2 else 1);
    const map_row = bg.screen_base + block_row * 0x800 + ((y >> 3) & 31) * 64;
    const first_cycle = (8 - fine) * 4 + layer;
    const tile_cycles = 8 * 4;
    const entry_mask = @as(u64, 1) << @intCast(first_cycle % tile_cycles);
    const tile_mask = comptime blk: {
        var mask: u64 = 1;
        for (0..bits / 2) |beat| mask |= @as(u64, 1) << (4 + beat * (16 / bits) * 4);
        break :blk mask;
    };
    const entry_count = (text_entry_cutoff - 1 - first_cycle) / tile_cycles + 1;
    const data_count = (text_data_cutoff - 1 - first_cycle) / tile_cycles + 1;
    var decoded: [32][8]u8 = undefined;
    // When visible tiles are backed, only the last drive from a hidden BG
    // can affect the latch. A visible open-bus read retries with every layer.
    var tile: usize = if (visible) 0 else entry_count - 1;
    while (tile < entry_count) {
        // Map entries are contiguous up to the next 32-tile screen block.
        const tile_x = (bg.scroll_x >> 3) + tile;
        const block = if (bg.wide) (tile_x >> 5) & 1 else 0;
        const column = tile_x & 31;
        const map = map_row + block * 0x800 + column * 2;
        if (map >= background_vram_size) return false;
        const end = @min(tile + 32 - column, entry_count);
        const data_end = if (visible) @min(end, data_count) else tile;
        for (tile..data_end, 0..) |i, j| {
            const entry = readHalf(self.vram, map + j * 2);
            const cycle = first_cycle + i * tile_cycles;
            if (record_drives) slots.words[cycle] = entry;
            const bytes = self.textRowBytes(bits, bg.character_base, y, entry) orelse {
                if (!record_drives) return false;
                slots.mark(cycle, entry_mask);
                slots.missing[slots.count] = .{ .cycle = @intCast(cycle), .entry = entry, .index = @intCast(i), .layer = @intCast(layer) };
                slots.count += 1;
                decoded[i] = @splat(0);
                continue;
            };
            if (record_drives) {
                slots.mark(cycle, tile_mask * entry_mask);
                for (0..bits / 2) |beat| {
                    const offset = if (entry & 0x400 == 0) beat * 2 else bits - 2 - beat * 2;
                    slots.words[cycle + 4 + beat * (16 / bits) * 4] = readHalf(bytes, offset);
                }
            }
            decoded[i] = decodeTextRow(bits, bytes, entry);
        }
        if (end == entry_count) {
            // Only the final fetch on this layer can survive in the bus latch.
            const entry = readHalf(self.vram, map + (end - tile - 1) * 2);
            var cycle = first_cycle + (end - 1) * tile_cycles;
            var word = entry;
            if (record_drives and entry_count > data_count) {
                slots.words[cycle] = entry;
                slots.mark(cycle, entry_mask);
            }
            if (entry_count == data_count) {
                if (self.textRowBytes(bits, bg.character_base, y, entry)) |bytes| {
                    cycle += (1 + 8 - 16 / bits) * 4;
                    word = readHalf(bytes, if (entry & 0x400 != 0) 0 else bits - 2);
                }
            }
            if (cycle > last.cycle) last.* = .{ .cycle = cycle, .word = word };
        }
        tile = end;
    }
    if (visible) pixels.* = std.mem.asBytes(&decoded)[fine..][0..video.width].*;
    return true;
}

inline fn textRowBytes(self: TextFetch, comptime bits: usize, base: usize, y: usize, entry: u16) ?*const [bits]u8 {
    const ty = (y & 7) ^ @as(usize, if (entry & 0x800 != 0) 7 else 0);
    const offset = base + (@as(usize, entry & 1023) * 8 + ty) * bits;
    if (offset >= background_vram_size) return null;
    return self.vram[offset..][0..bits];
}

inline fn decodeTextRow(comptime bits: usize, bytes: *const [bits]u8, entry: u16) [8]u8 {
    return decodeTileRow(bits, bytes, entry & 0x400 != 0, @truncate((entry >> 8) & 0xF0));
}

test "tile row fetches match ordered bus slots through the end of the scanline" {
    var vram: [background_vram_size]u8 = undefined;
    var random = std.Random.DefaultPrng.init(19);
    random.random().bytes(&vram);
    const fetch: TextFetch = .{ .vram = &vram };
    // Four individual layers, all mapped layers, an unmapped screen block, and unmapped tile data.
    for (0..8) |scene| {
        const unmapped_map = scene == 5;
        const start_x: usize = if (scene % 2 == 0 and scene != 4) 504 else 248;
        for (0..8) |fine| {
            var layers: [4]?Background = undefined;
            for (&layers, 0..) |*layer, i| {
                layer.* = .{
                    .character_base = if ((scene == 6 and i == 3) or scene == 7) 0xC000 else 0,
                    .screen_base = if (unmapped_map and i == 0) 0xF800 else i * 0x1000,
                    .wide = i & 1 == 0,
                    .tall = true,
                    .eight_bit = i >= 2,
                    .scroll_x = start_x + ((fine + i) & 7),
                    .sample_y = if (unmapped_map) 3 + i else 259 + i,
                    .mosaic_width = 1,
                    .rank = 0,
                };
            }
            // Isolate each layer so its last map or character fetch decides the latch.
            for (&layers, 0..) |*layer, i| {
                if (scene < layers.len and i != scene) layer.* = null;
            }
            var expected: [4][video.width]u8 = undefined;
            var actual: [4][video.width]u8 = undefined;
            var expected_latch: u16 = 0xABCD;
            fetch.fetchTextBusSlots(&layers, &expected, &expected_latch);
            for (0..16) |mask| {
                var actual_latch: u16 = 0xABCD;
                fetch.fetchTextLine(&layers, &actual, &actual_latch, @intCast(mask));
                try std.testing.expectEqual(expected_latch, actual_latch);
                for (layers, 0..) |layer, i| {
                    if (layer != null and mask & (@as(usize, 1) << @intCast(i)) != 0) {
                        try std.testing.expectEqualSlices(u8, &expected[i], &actual[i]);
                    }
                }
            }
        }
    }
}

test "single text layer preserves open-bus fetch order through the scanline" {
    var vram: [background_vram_size]u8 = undefined;
    var random = std.Random.DefaultPrng.init(39);
    random.random().bytes(&vram);
    const fetch: TextFetch = .{ .vram = &vram };
    const cases = [_]struct { screen: usize, characters: usize, x: usize, y: usize }{
        .{ .screen = 0xF800, .characters = 0x4000, .x = 192, .y = 7 },
        .{ .screen = 0xF800, .characters = 0x4000, .x = 488, .y = 7 },
        .{ .screen = 0xF800, .characters = 0xC000, .x = 0, .y = 263 },
        .{ .screen = 0x1000, .characters = 0xC000, .x = 248, .y = 263 },
    };
    for (cases) |scene| {
        for ([_]bool{ false, true }) |eight_bit| {
            for (0..4) |layer| {
                for (0..8) |fine| {
                    var layers: [4]?Background = @splat(null);
                    layers[layer] = .{
                        .screen_base = scene.screen,
                        .character_base = scene.characters,
                        .wide = true,
                        .tall = true,
                        .eight_bit = eight_bit,
                        .scroll_x = scene.x + fine,
                        .sample_y = scene.y,
                        .mosaic_width = 1,
                        .rank = 0,
                    };
                    var expected: [4][video.width]u8 = undefined;
                    var actual: [4][video.width]u8 = undefined;
                    var expected_latch: u16 = 0xABCD;
                    var actual_latch: u16 = expected_latch;
                    fetch.fetchTextBusSlots(&layers, &expected, &expected_latch);
                    fetch.fetchTextLine(&layers, &actual, &actual_latch, 0x0F);
                    try std.testing.expectEqualSlices(u8, &expected[layer], &actual[layer]);
                    try std.testing.expectEqual(expected_latch, actual_latch);
                }
            }
        }
    }
}
