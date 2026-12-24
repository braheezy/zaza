//! Composes GBA background and sprite scanlines with window masks and color effects.

const Sprites = @import("sprite_scanline.zig");
const PalettePixel = Sprites.PalettePixel;
const AffineLine = @import("affine_background.zig");
const pixels_shared = @import("pixels.zig");
const background_vram_size = pixels_shared.background_vram_size;
const object_vram_size = pixels_shared.object_vram_size;
const backdrop_rank = pixels_shared.backdrop_rank;
const TextFetch = @import("text_background.zig");
const Background = TextFetch.Background;
const readHalf = pixels_shared.readHalf;
const mosaicSize = pixels_shared.mosaicSize;
const std = @import("std");
const video = @import("video.zig");
const TextRow = @import("text_rows.zig");
const DisplayRegisters = @import("registers.zig");

const object_layer = 4;
const backdrop_layer = 5;
const absent_rank: u8 = 255;

pub const VerticalWindows = struct {
    active: [2]bool = @splat(false),

    pub fn beginLine(self: *VerticalWindows, line: usize, registers: *const DisplayRegisters) void {
        for (&self.active, 0..) |*active, index| {
            const limits = registers.stored(0x0400_0044 + @as(u32, @intCast(index * 2)));
            // VCOUNT visits 0..227. An unreachable end leaves the window open across frames.
            if (line == limits & 0xFF) {
                active.* = false;
            } else if (line == limits >> 8) {
                active.* = true;
            }
        }
    }
};

pub const Display = struct {
    pub const objectPaletteBanks = Sprites.objectPaletteBanks;
    pub const invalidateObjectRows = Sprites.invalidateObjectRows;
    control: u16,
    bg_pixel_mask: ?*const [video.width]u8 = null,
    green_swap: bool,
    vertical_windows: VerticalWindows,
    registers: *const DisplayRegisters,
    vram: *const [background_vram_size + object_vram_size]u8,
    palette: *const [1024]u8,
    oam: *const [1024]u8,
    affine_bias: [2][2]i32 = @splat(@splat(0)),

    text_generation: ?u64 = null,
    objects: ?*Sprites.ObjectSnapshot = null,
    effects_row: ?*EffectsCache.Lookup = null,

    const FadedPalette = struct {
        source: [1024]u8 = undefined,
        colors: [512]video.Rgb = undefined,
        fade: ?i8 = null,
        ready: bool = false,

        fn lookup(cache: *FadedPalette, palette: *const [1024]u8, fade: i8) ?*const [512]video.Rgb {
            if (cache.fade != fade or !std.mem.eql(u8, &cache.source, palette)) {
                // A raster effect can change the palette or fade on every line.
                // Expand all 512 entries only once a second row can use them.
                cache.source = palette.*;
                cache.fade = fade;
                cache.ready = false;
                return null;
            }
            if (!cache.ready) {
                for (&cache.colors, 0..) |*rgb, i| rgb.* = video.decodeColor(readHalf(palette, i * 2));
                adjustBrightness(&cache.colors, fade);
                cache.ready = true;
            }
            return &cache.colors;
        }
    };

    // The RGB output remains in the framebuffer. Compare the resolved inputs so
    // writes to unrelated tiles and offscreen sprites can still reuse the row.
    pub const EffectsCache = struct {
        const Entry = struct {
            backgrounds: [4][video.width]u8,
            ranks: [4]u8,
            objects: [video.width]PalettePixel,
            masks: [video.width]u8,
            effect: Effects,
        };

        valid: std.StaticBitSet(video.height) = .initEmpty(),
        // Each row is last drawn by one compositor. Both can use the same storage.
        entries: [video.height]union(enum) { empty, text: TextRow, effects: Entry } = @splat(.empty),
        palette: [1024]u8 = @splat(0),

        faded_palette: FadedPalette = .{},

        pub const Lookup = struct {
            cache: *EffectsCache,
            y: usize,
            was_valid: bool,

            fn reuse(
                lookup: Lookup,
                palette: *const [1024]u8,
                ranks: [4]u8,
                indices: *const [4][video.width]u8,
                objects: *const [video.width]PalettePixel,
                masks: *const [video.width]u8,
                effect: Effects,
            ) bool {
                const cache = lookup.cache;
                const same_palette = std.mem.eql(u8, &cache.palette, palette);
                if (!same_palette) {
                    cache.palette = palette.*;
                    cache.valid = .initEmpty();
                }
                const stored = &cache.entries[lookup.y];
                if (!lookup.was_valid) stored.* = .{ .effects = undefined };
                const entry = &stored.effects;
                cache.valid.set(lookup.y);
                if (lookup.was_valid and same_palette and std.meta.eql(entry.effect, effect) and
                    std.mem.eql(u8, &entry.ranks, &ranks) and std.mem.eql(u8, &entry.masks, masks) and
                    std.mem.eql(u8, std.mem.asBytes(&entry.objects), std.mem.asBytes(objects)))
                {
                    for (ranks, 0..) |rank, i| {
                        if (rank != absent_rank and !std.mem.eql(u8, &entry.backgrounds[i], &indices[i])) break;
                    } else return true;
                }
                entry.ranks = ranks;
                entry.effect = effect;
                entry.masks = masks.*;
                entry.objects = objects.*;
                for (ranks, 0..) |rank, i| {
                    if (rank != absent_rank) entry.backgrounds[i] = indices[i];
                }
                return false;
            }
        };

        pub fn begin(self: *EffectsCache, y: usize) Lookup {
            const valid = self.valid.isSet(y);
            // A different compositor can overwrite the RGB row on this draw.
            self.valid.unset(y);
            return .{ .cache = self, .y = y, .was_valid = valid };
        }
    };

    pub fn renderLine(self: Display, y: usize, row: *[video.width]video.Rgb, latch: *u16) void {
        self.renderSample(y, row, latch, false, 0);
    }

    pub fn renderAffineSamples(self: Display, y: usize, out: *video.AffineFrame, latch: u16) void {
        const mode = self.control & 7;
        const enabled = self.control & @as(u16, if (mode == 1) 0x400 else 0xc00);
        if ((mode != 1 and mode != 2) or enabled == 0 or self.green_swap or self.bg_pixel_mask != null) return;
        for (0..2) |i| {
            if (enabled & (@as(u16, 0x400) << @intCast(i)) == 0) continue;
            const offset: u32 = @intCast(i * 16);
            if (self.registers.stored(0x0400_000c + @as(u32, @intCast(i * 2))) & 0x40 != 0) continue;
            // Integer-aligned, untransformed artwork has no additional texels to reveal.
            if (self.registers.stored(0x0400_0020 + offset) != 256 or self.registers.stored(0x0400_0022 + offset) != 0 or
                self.registers.stored(0x0400_0024 + offset) != 0 or self.registers.stored(0x0400_0026 + offset) != 256 or
                (self.registers.affineReference(0x0400_0028 + offset) + self.affine_bias[i][0]) & 0xff != 0 or
                (self.registers.affineReference(0x0400_002c + offset) + self.affine_bias[i][1]) & 0xff != 0) break;
        } else return;
        for (1..4) |phase| {
            var private_latch = latch;
            self.renderSample(y, &out.samples[phase - 1][y], &private_latch, true, @intCast(phase));
        }
        out.rows.set(y);
    }

    fn textBackgrounds(self: Display, y: usize, mosaic: u16, backgrounds: *[4]?Background) usize {
        const mode = self.control & 7;
        const text_count: usize = switch (mode) {
            0 => 4,
            1 => 2,
            else => 0,
        };
        for (backgrounds[0..text_count], 0..) |*background, index| {
            if (self.control & (@as(u16, 0x100) << @intCast(index)) != 0) {
                background.* = self.backgroundForLine(index, y, mosaic);
            }
        }
        return text_count;
    }

    // Hidden text layers still drive the VRAM bus. A zero visibility mask
    // fetches only the last bus word per layer for backed screen maps.
    pub fn advanceTextLatch(self: Display, y: usize, latch: *u16) void {
        if (self.control & 7 > 1 or self.control & 0x0F00 == 0) return;
        var backgrounds: [4]?Background = @splat(null);
        const count = self.textBackgrounds(y, self.registers.stored(0x0400_004C), &backgrounds);
        var scratch: [4][video.width]u8 = undefined;
        self.textFetch().fetchTextLine(backgrounds[0..count], &scratch, latch, 0);
    }

    fn renderSample(self: Display, y: usize, row: *[video.width]video.Rgb, latch: *u16, comptime enhanced: bool, phase: u2) void {
        if (self.control & (1 << 7) != 0) {
            row.* = @splat(video.decodeColor(0x7FFF));
            return;
        }

        const mosaic = self.registers.stored(0x0400_004C);
        var backgrounds: [4]?Background = @splat(null);
        const mode = self.control & 7;
        const text_count = self.textBackgrounds(y, mosaic, &backgrounds);
        const effect = Effects.init(self.registers);
        if (mode == 3 and self.drawFadedBitmap(row, y, mosaic, effect)) return;
        const front = self.frontRow(effect, y);
        const front_mask = if (front) |plan| plan.mask else null;
        var bg_indices: [4][video.width]u8 = undefined;
        var pixels: [video.width]PalettePixel = undefined;
        const text_key: ?TextRow.Key = if (self.text_generation != null and front_mask != null and
            mode == 0 and self.control & 0x0F00 != 0 and !(front.?.brightness and effect.brightness == 16)) .{
            .vram_generation = self.text_generation.?,
            .registers = self.registers.values[0..12].*,
            .enabled = @intCast((self.control >> 8) & 15),
            .visible = front_mask.? & 15,
            .mosaic = @truncate(mosaic),
            .incoming_latch = latch.*,
        } else null;
        const reused_text = if (text_key) |key| switch (self.effects_row.?.cache.entries[y]) {
            .text => |*text| text.reuse(key, &pixels, latch),
            else => false,
        } else false;
        if (!reused_text and text_count != 0 and self.control & 0x0F00 != 0) {
            self.textFetch().fetchTextLine(backgrounds[0..text_count], &bg_indices, latch, front_mask orelse 0x0F);
        }
        // Text fetches still drive the bus when a full fade makes every output identical.
        const brightness = if (front) |plan| plan.brightness else false;
        if (brightness and effect.brightness == 16) {
            row.* = @splat(video.decodeColor(if (effect.control & 0x40 == 0) 0x7FFF else 0));
            return;
        }
        var affine: [2]?AffineLine = @splat(null);
        for (&affine, 0..) |*layer, i| {
            if (mode == 0 or (i == 1 and mode != 2)) continue;
            if (self.control & (@as(u16, 0x400) << @intCast(i)) != 0) {
                var bg = AffineLine.init(self.registers, i, y, mosaic, self.affine_bias[i]);
                if (enhanced and bg.control & 0x40 == 0) {
                    const offset: u32 = @intCast(i * 16);
                    const pb: i16 = @bitCast(self.registers.stored(0x0400_0022 + offset));
                    const pd: i16 = @bitCast(self.registers.stored(0x0400_0026 + offset));
                    const right: i32 = phase & 1;
                    const down: i32 = phase >> 1;
                    bg.start_x += @divFloor(right * bg.dx + down * pb, 2);
                    bg.start_y += @divFloor(right * bg.dy + down * pd, 2);
                }
                layer.* = bg;
            }
        }

        const front_only = front_mask != null;
        if (front_mask) |mask| {
            // Windows affect composition after the text fetches update the bus latch.
            for (&backgrounds, 0..) |*bg, i| {
                if (mask & (@as(u8, 1) << @intCast(i)) == 0) bg.* = null;
            }
            for (&affine, 0..) |*bg, i| {
                if (mask & (@as(u8, 4) << @intCast(i)) == 0) bg.* = null;
            }
        }
        const bitmap_row = mode == 4 and front_only and AffineLine.fetchMode4Row(self, affine[0], &pixels);
        if (!bitmap_row and !reused_text) {
            pixels = @splat(.{});
            if (front_only) {
                for (backgrounds[0..text_count], 0..) |layer, i| {
                    if (layer) |bg| composeTextRow(&pixels, &bg_indices[i], bg);
                }
            }
            if (text_key) |key| self.effects_row.?.cache.entries[y] = .{
                .text = .{ .key = key, .pixels = pixels, .outgoing_latch = latch.* },
            };
        }
        if (self.control & (1 << 12) != 0 and (front_mask orelse 0x1F) & 0x10 != 0) {
            const sprites: Sprites = .{ .control = self.control, .oam = self.oam, .vram = self.vram };
            sprites.drawObjects(y, mosaic, &pixels, self.objects);
        }

        if (front_only) {
            const level: i8 = if (brightness) @intCast(effect.brightness) else 0;
            const fade = if (effect.control & 0x40 != 0) -level else level;
            const tiled_affine_row = (mode == 1 or mode == 2) and
                (affine[0] == null or affine[0].?.mosaic_width == 1) and
                (affine[1] == null or affine[1].?.mosaic_width == 1);
            if (tiled_affine_row) {
                for (affine) |layer| {
                    if (layer) |bg| bg.composeTiles(self.vram, &pixels);
                }
            }
            if (tiled_affine_row or bitmap_row or (affine[0] == null and affine[1] == null)) {
                self.drawIndexedRow(row, &pixels, fade);
            } else {
                self.composeAffineRow(row, &pixels, affine);
                if (fade != 0) adjustBrightness(row, fade);
            }
        } else {
            const backdrop: Pixel = .{
                .color = readHalf(self.palette, 0),
                .rank = backdrop_rank,
                .layer = backdrop_layer,
            };
            self.composeEffects(row, backgrounds[0..text_count], &bg_indices, affine, &pixels, backdrop, effect);
        }
        if (self.green_swap) video.swapGreen(row);
    }

    fn drawIndexedRow(self: Display, row: *[video.width]video.Rgb, pixels: *const [video.width]PalettePixel, fade: i8) void {
        const faded_row = if (fade != 0) self.effects_row else null;
        if (faded_row) |lookup| {
            if (lookup.cache.faded_palette.lookup(self.palette, fade)) |colors| {
                for (row, pixels) |*output, pixel| output.* = colors[pixel.index];
                return;
            }
        }
        for (0..video.width / 8) |group| {
            const x = group * 8;
            var colors: @Vector(8, u16) = undefined;
            inline for (0..8) |i| colors[i] = pixels[x + i].color(self.palette);
            video.decodeColors(row[x..][0..8], colors);
        }
        if (fade != 0) adjustBrightness(row, fade);
    }

    // RGB expansion preserves the original five bits in the high bits of each channel.
    noinline fn adjustBrightness(colors: []video.Rgb, fade: i8) void {
        const factor: u16 = @abs(fade);
        for (std.mem.sliceAsBytes(colors)) |*component| {
            const channel: u16 = component.* >> 3;
            const adjusted = if (fade > 0)
                channel + (((31 - channel) * factor) >> 4)
            else
                channel - ((channel * factor) >> 4);
            component.* = video.expandChannel(@intCast(adjusted));
        }
    }

    // Text backgrounds and sprites share a palette address space. Carry the winning
    // index through both passes so each output pixel needs just one palette lookup.
    fn composeTextRow(
        pixels: *[video.width]PalettePixel,
        indices: *const [video.width]u8,
        bg: Background,
    ) void {
        if (bg.mosaic_width == 1) {
            // Before sprites are drawn the high bits contain only the BG rank.
            // Ranks are distinct across layers, so the smaller packed pixel wins.
            const lanes = 8;
            const Words = @Vector(lanes, u16);
            const rank: Words = @splat(@as(u16, @bitCast(PalettePixel{ .rank = bg.rank })));
            const backdrop: Words = @splat(@as(u16, @bitCast(PalettePixel{})));
            for (0..@divExact(video.width, lanes)) |group| {
                const x = group * lanes;
                const bytes: @Vector(lanes, u8) = indices[x..][0..lanes].*;
                const index: Words = bytes;
                const transparent = index == @as(Words, @splat(0));
                const candidates = @select(u16, transparent, backdrop, rank | index);
                const previous: Words = @bitCast(pixels[x..][0..lanes].*);
                pixels[x..][0..lanes].* = @bitCast(@min(previous, candidates));
            }
        } else {
            var x: usize = 0;
            while (x < video.width) : (x += bg.mosaic_width) {
                const index = indices[x];
                if (index == 0) continue;
                for (pixels[x..@min(video.width, x + bg.mosaic_width)]) |*pixel| {
                    if (bg.rank < pixel.rank) pixel.* = .{ .index = index, .rank = bg.rank };
                }
            }
        }
    }

    fn composeAffineRow(
        self: Display,
        row: *[video.width]video.Rgb,
        pixels: *const [video.width]PalettePixel,
        affine: [2]?AffineLine,
    ) void {
        for (row, pixels, 0..) |*output, pixel, x| {
            var rank = pixel.rank;
            var color = pixel.color(self.palette);
            for (affine) |layer| {
                const bg = layer orelse continue;
                if (bg.rank >= rank) continue;
                color = bg.pixel(self, x) orelse continue;
                rank = bg.rank;
            }
            output.* = video.decodeColor(color);
        }
    }

    pub const RowSource = union(enum) {
        direct: *const [video.width * @sizeOf(u16)]u8,
        indexed: *const [video.width]u8,
    };

    pub const AlignedTextRow = TextFetch.AlignedTextRow;
    pub const TextRowCache = TextFetch.TextRowCache;

    const backdrop_indices: [video.width]u8 = @splat(0);

    /// Return the source when at most one layer supplies the row without effects.
    pub fn plainRowSource(
        self: Display,
        y: usize,
        text_pixels: *[4][video.width]u8,
        latch: *u16,
        cache: *TextRowCache,
        objects: *Sprites.ObjectSnapshot,
    ) ?RowSource {
        const mode = self.control & 7;
        const enabled: u4 = @truncate(self.control >> 8);
        if (mode == 0) {
            if (@popCount(enabled) > 1) return null;
        } else {
            if ((mode != 3 and mode != 4) or enabled & 4 == 0) return null;
        }
        if (self.control & 0xE080 != 0 or self.green_swap) return null;
        if (self.control & 0x1000 != 0 and objects.hasCandidates(self.oam, y)) return null;
        const front = self.frontRow(Effects.init(self.registers), y) orelse return null;
        if (front.brightness) return null;
        if (mode == 0 and enabled == 0) return .{ .indexed = &backdrop_indices };
        const mosaic = self.registers.stored(0x0400_004C);
        if (mode == 0) {
            const layer = @ctz(enabled);
            const bg = self.backgroundForLine(layer, y, mosaic);
            if (bg.mosaic_width != 1) return null;
            // The visible tiles and final bus fetch must fit in one screen block.
            if (!bg.eight_bit and !bg.wide and bg.scroll_x & 255 <= 8 and bg.scroll_x & 7 == 0) {
                if (self.textFetch().fetchAlignedText4(bg, &text_pixels[layer], latch, cache)) |pixels| {
                    return .{ .indexed = pixels };
                }
            }
            var backgrounds: [4]?Background = @splat(null);
            backgrounds[layer] = bg;
            // Even a reused RGB row must drive the text VRAM bus in fetch order.
            self.textFetch().fetchTextLine(&backgrounds, text_pixels, latch, enabled);
            return .{ .indexed = &text_pixels[layer] };
        }
        return self.bitmapRowSource(AffineLine.init(self.registers, 0, y, mosaic, self.affine_bias[0]));
    }

    /// Return a contiguous source row for a unit-step Mode 3 or Mode 4 background.
    fn bitmapRowSource(self: Display, bg: AffineLine) ?RowSource {
        if (bg.dx != 256 or bg.dy != 0 or bg.mosaic_width != 1) return null;
        const source_y = bg.start_y >> 8;
        if (bg.start_x >> 8 != 0 or source_y < 0 or source_y >= video.height) return null;
        const row: usize = @intCast(source_y);
        if (self.control & 7 == 3) {
            const row_bytes = video.width * @sizeOf(u16);
            return .{ .direct = self.vram[row * row_bytes ..][0..row_bytes] };
        }
        return .{ .indexed = AffineLine.mode4SourceRow(self, row) };
    }

    /// Apply a fade to the whole row when the opaque bitmap supplies every pixel.
    noinline fn drawFadedBitmap(
        self: Display,
        row: *[video.width]video.Rgb,
        y: usize,
        mosaic: u16,
        effect: Effects,
    ) bool {
        if (effect.control & 0x84 != 0x84 or effect.brightness == 0) return false;
        if (self.control & 0xE400 != 0x0400 or self.bg_pixel_mask != null) return false;
        const source = self.bitmapRowSource(AffineLine.init(self.registers, 0, y, mosaic, self.affine_bias[0])) orelse return false;
        if (self.control & 0x1000 != 0 and Sprites.hasObjectCandidates(self.oam, y)) return false;

        const brighten = effect.control & 0x40 == 0;
        if (effect.brightness == 16) {
            row.* = @splat(video.decodeColor(if (brighten) 0x7FFF else 0));
        } else {
            self.renderPlainRow(row, source);
            const level: i8 = @intCast(effect.brightness);
            adjustBrightness(row, if (brighten) level else -level);
            if (self.green_swap) video.swapGreen(row);
        }
        return true;
    }

    pub fn renderPlainRow(self: Display, row: *[video.width]video.Rgb, source: RowSource) void {
        switch (source) {
            .direct => |bytes| for (row, 0..) |*pixel, x| {
                pixel.* = video.decodeColor(readHalf(bytes, x * 2));
            },
            .indexed => |indices| for (row, indices) |*pixel, index| {
                pixel.* = video.decodeColor(readHalf(self.palette, @as(usize, index) * 2));
            },
        }
    }

    fn composeEffects(
        self: Display,
        row: *[video.width]video.Rgb,
        backgrounds: []const ?Background,
        bg_indices: *[4][video.width]u8,
        affine: [2]?AffineLine,
        objects: *const [video.width]PalettePixel,
        backdrop: Pixel,
        effect: Effects,
    ) void {
        const mode = self.control & 7;
        if (mode <= 2) indexed: {
            var ranks: [4]u8 = @splat(absent_rank);
            for (backgrounds, 0..) |layer, i| {
                if (layer) |bg| {
                    if (bg.mosaic_width != 1) break :indexed;
                    ranks[i] = bg.rank;
                }
            }
            for (affine, 2..) |layer, i| {
                if (layer) |bg| {
                    if (bg.mosaic_width != 1) break :indexed;
                    bg.fetchIndices(self.vram, &bg_indices[i]);
                    ranks[i] = bg.rank;
                }
            }
            self.composeIndexedEffects(row, ranks, bg_indices, objects, effect);
            return;
        }
        if (mode == 4) {
            if (affine[0]) |bg| {
                if (self.bitmapRowSource(bg)) |source| {
                    bg_indices[2] = source.indexed.*;
                    self.composeIndexedEffects(row, .{ absent_rank, absent_rank, bg.rank, absent_rank }, bg_indices, objects, effect);
                    return;
                }
            }
        }
        for (row, objects, 0..) |*output, object, x| {
            var mask = self.windowMask(x, object.window);
            if (self.bg_pixel_mask) |pixels| mask &= 0xF0 | pixels[x];
            var layers: Layers = .{ .front = backdrop, .behind = backdrop };
            for (backgrounds, 0..) |maybe_background, index| {
                if (mask & (@as(u8, 1) << @intCast(index)) == 0) continue;
                const bg = maybe_background orelse continue;
                const palette_index = bg_indices[index][x - x % bg.mosaic_width];
                if (palette_index == 0) continue;
                const color = readHalf(self.palette, @as(usize, palette_index) * 2);
                layers.insert(.{ .color = color, .rank = bg.rank, .layer = @intCast(index) });
            }
            for (affine, 0..) |maybe_bg, i| {
                const bg = maybe_bg orelse continue;
                const index: u3 = @intCast(2 + i);
                if (mask & (@as(u8, 1) << index) == 0) continue;
                if (bg.pixel(self, x)) |color| layers.insert(.{ .color = color, .layer = index, .rank = bg.rank });
            }
            output.* = self.finishEffects(layers, object, mask, effect);
        }
    }

    const IndexedEffectLayer = struct {
        indices: *const [video.width]u8,
        enabled: @Vector(8, u8),
        priority: @Vector(8, u16),
    };

    noinline fn composeIndexedEffects(
        self: Display,
        row: *[video.width]video.Rgb,
        ranks: [4]u8,
        bg_indices: *const [4][video.width]u8,
        objects: *const [video.width]PalettePixel,
        effect: Effects,
    ) void {
        if (effect.control & 0x80 != 0) {
            const enabled: u4 = @truncate(self.control >> 8);
            if (@popCount(enabled) == 1 and effect.control & enabled != 0) {
                const layer = @ctz(enabled);
                if (ranks[layer] != absent_rank and
                    self.drawFadedBackground(row, enabled, &bg_indices[layer], objects, effect)) return;
            }
        }
        var masks: [video.width]u8 = undefined;
        if (self.control & 0xE000 == 0x8000 and self.bg_pixel_mask == null) {
            // With only OBJ windows, each pixel selects one byte from WINOUT.
            const outside = self.registers.stored(0x0400_004A);
            const ordinary: @Vector(8, u8) = @splat(@truncate(outside));
            const object: @Vector(8, u8) = @splat(@truncate(outside >> 8));
            const window: @Vector(8, u16) = @splat(0x8000);
            for (0..video.width / 8) |group| {
                const x = group * 8;
                const pixels: @Vector(8, u16) = @bitCast(objects[x..][0..8].*);
                const inside = pixels & window != @as(@Vector(8, u16), @splat(0));
                masks[x..][0..8].* = @select(u8, inside, object, ordinary);
            }
        } else {
            for (&masks, objects, 0..) |*mask, obj, x| {
                mask.* = self.windowMask(x, obj.window);
                if (self.bg_pixel_mask) |pixels| mask.* &= 0xF0 | pixels[x];
            }
        }

        if (self.effects_row) |lookup| {
            // Green swap runs after composition and must never be applied twice.
            if (!self.green_swap and lookup.reuse(self.palette, ranks, bg_indices, objects, &masks, effect)) return;
        }
        var layers: [4]IndexedEffectLayer = undefined;
        var count: usize = 0;
        for (ranks, 0..) |rank, i| {
            if (rank == absent_rank) continue;
            layers[count] = .{
                .indices = &bg_indices[i],
                .enabled = @splat(@as(u8, 1) << @intCast(i)),
                .priority = @splat(IndexedEffectGroup.entry(@intCast(rank), effect, @intCast(i))),
            };
            count += 1;
        }
        for (0..video.width / 8) |group| {
            const x = group * 8;
            IndexedEffectGroup.draw(row[x..][0..8], self.palette, layers[0..count], x, objects[x..][0..8], masks[x..][0..8].*, effect);
        }
    }

    /// Resolve a single faded background directly when all pixels share the same window.
    noinline fn drawFadedBackground(
        self: Display,
        row: *[video.width]video.Rgb,
        enabled: u8,
        pixels: *const [video.width]u8,
        objects: *const [video.width]PalettePixel,
        effect: Effects,
    ) bool {
        if (self.bg_pixel_mask != null) return false;
        const mask = self.uniformWindowMask() orelse return false;
        const required = 0x20 | enabled;
        if (mask & required != required) return false;
        if (self.control & 0x1000 != 0 and mask & 0x10 != 0) {
            // A transparent OBJ texel leaves the evaluated scanline at its initial value.
            const empty: [video.width]PalettePixel = @splat(.{});
            if (!std.mem.eql(u8, std.mem.asBytes(objects), std.mem.asBytes(&empty))) return false;
        }

        const backdrop = readHalf(self.palette, 0);
        const lookup = self.effects_row orelse return false;
        const level: i8 = @intCast(effect.brightness);
        const fade = if (effect.control & 0x40 == 0) level else -level;
        const colors = lookup.cache.faded_palette.lookup(self.palette, fade) orelse return false;
        const transparent = if (effect.control & (1 << backdrop_layer) != 0)
            colors[0]
        else
            video.decodeColor(backdrop);
        for (row, pixels) |*out, index| out.* = if (index == 0) transparent else colors[index];
        return true;
    }

    const IndexedEffectGroup = struct {
        const Bytes = @Vector(8, u8);
        const Words = @Vector(8, u16);
        const Flags = @Vector(8, bool);
        const palette_mask: Words = @splat(0x1FF);
        const obj_bank: Words = @splat(0x100);
        const second_target: Words = @splat(0x200);
        const first_target: Words = @splat(0x400);
        const zero: Words = @splat(0);

        // The high five bits sort by hardware priority. The two BLDCNT bits
        // and the nine-bit palette index travel with the winning layer.
        fn entry(rank: u5, effect: Effects, layer: u3) u16 {
            const targets = effect.control >> layer;
            return (@as(u16, rank) << 11) | ((targets & 1) << 10) | ((targets & 0x100) << 1);
        }

        inline fn draw(
            row: *[8]video.Rgb,
            palette: *const [1024]u8,
            layers: []const IndexedEffectLayer,
            x: usize,
            objects: *const [8]PalettePixel,
            mask: Bytes,
            effect: Effects,
        ) void {
            const empty: Words = @splat(entry(backdrop_rank, effect, backdrop_layer));
            const obj: Words = @bitCast(objects.*);
            const index = obj & palette_mask;
            const enabled = (mask & @as(Bytes, @splat(0x10))) != @as(Bytes, @splat(0));
            // PalettePixel stores rank in bits 9–13, followed by semitransparency and OBJ window.
            const rank = (obj & @as(Words, @splat(0x3E00))) << @splat(2);
            const sprite_flags: Words = @splat(entry(0, effect, object_layer));
            const sprite = @select(u16, enabled & (index != zero), rank | index | sprite_flags, empty);
            var top = sprite;
            var candidates: [4]Words = undefined;
            for (layers, 0..) |bg, i| {
                const indices: Bytes = bg.indices[x..][0..8].*;
                const visible = (mask & bg.enabled) != @as(Bytes, @splat(0));
                candidates[i] = @select(u16, visible & (indices != @as(Bytes, @splat(0))), bg.priority | @as(Words, indices), empty);
                top = @min(top, candidates[i]);
            }

            const effects_enabled = (mask & @as(Bytes, @splat(0x20))) != @as(Bytes, @splat(0));
            const first = (top & first_target) != zero;
            const semi = ((top & obj_bank) != zero) & ((obj & @as(Words, @splat(0x4000))) != zero);
            const mode: u2 = @truncate(effect.control >> 6);
            const can_blend = effects_enabled & (semi | (first & @as(Flags, @splat(mode == 1))));
            var below = empty;
            var alpha: Flags = @splat(false);
            if (@reduce(.Or, can_blend)) {
                // BG and OBJ ranks are distinct. Excluding the winner leaves
                // the nearest visible layer underneath, including the backdrop.
                below = @select(u16, sprite != top, sprite, empty);
                for (candidates[0..layers.len]) |candidate| {
                    below = @min(below, @select(u16, candidate != top, candidate, empty));
                }
                alpha = can_blend & ((below & second_target) != zero) & (top != below);
            }
            const fade = effects_enabled & first & @as(Flags, @splat(mode >= 2));
            var colors: Words = undefined;
            inline for (0..8) |lane| colors[lane] = readHalf(palette, (top[lane] & 0x1FF) * 2);
            if (@reduce(.Or, alpha | fade)) {
                var others: Words = @splat(0);
                inline for (0..8) |lane| {
                    if (alpha[lane]) others[lane] = readHalf(palette, (below[lane] & 0x1FF) * 2);
                }
                var result: Words = @splat(0);
                inline for (.{ 0, 5, 10 }) |shift| {
                    const channel = (colors >> @splat(shift)) & @as(Words, @splat(31));
                    const other = (others >> @splat(shift)) & @as(Words, @splat(31));
                    const blend = effect.blendChannels(channel, other);
                    const bright = effect.fadeChannels(channel);
                    result |= @select(u16, alpha, blend, @select(u16, fade, bright, channel)) << @splat(shift);
                }
                colors = result;
            }
            video.decodeColors(row, colors);
        }
    };

    inline fn finishEffects(self: Display, backgrounds: Layers, object: PalettePixel, mask: u8, effect: Effects) video.Rgb {
        var layers = backgrounds;
        if (mask & (1 << object_layer) != 0 and object.index != 0) layers.insert(.{
            .color = object.color(self.palette),
            .rank = object.rank,
            .layer = object_layer,
            .semitransparent = object.semitransparent,
        });
        return video.decodeColor(if (mask & (1 << 5) != 0) effect.apply(layers) else layers.front.color);
    }

    fn textFetch(self: Display) TextFetch {
        return .{ .vram = self.vram[0..background_vram_size] };
    }

    fn backgroundForLine(self: Display, index: usize, y: usize, mosaic: u16) Background {
        const offset: u32 = @intCast(index * 2);
        const control = self.registers.stored(0x0400_0008 + offset);
        const use_mosaic = control & (1 << 6) != 0;
        const horizontal = self.registers.stored(0x0400_0010 + offset * 2);
        const vertical = self.registers.stored(0x0400_0012 + offset * 2);
        const step_y = mosaicSize(mosaic, 4);
        return .{
            .character_base = @as(usize, (control >> 2) & 3) * 0x4000,
            .screen_base = @as(usize, (control >> 8) & 31) * 0x800,
            .wide = control & (1 << 14) != 0,
            .tall = control & (1 << 15) != 0,
            .eight_bit = control & (1 << 7) != 0,
            .scroll_x = horizontal,
            .sample_y = (if (use_mosaic) y - y % step_y else y) + vertical,
            .mosaic_width = if (use_mosaic) mosaicSize(mosaic, 0) else 1,
            .rank = @intCast((control & 3) * 5 + 1 + index),
        };
    }

    const FrontRow = struct { mask: u8, brightness: bool = false };

    fn frontRow(self: Display, effect: Effects, y: usize) ?FrontRow {
        if (self.bg_pixel_mask != null) return null;
        const mask = self.uniformWindowMask() orelse return null;
        if (mask & 0x20 == 0) return .{ .mask = mask };
        const visible = ((self.control >> 8) & mask & 0x1F) | (1 << backdrop_layer);
        const first = effect.control & visible;
        const mode: u2 = @truncate(effect.control >> 6);
        const brightness = mode >= 2 and effect.brightness != 0 and first != 0;
        // A uniform fade can follow front-layer composition when every possible
        // winner, including the backdrop, is a brightness target.
        const display_mode = self.control & 7;
        if (brightness and ((display_mode != 1 and display_mode != 4) or first != visible)) return null;
        const front: FrontRow = .{ .mask = mask, .brightness = brightness };
        const second = (effect.control >> 8) & visible;
        // Even identity alpha takes precedence over brightness on a semitransparent OBJ.
        if (second == 0 or (!brightness and effect.first == 16 and effect.second == 0)) return front;
        if (mode == 1 and first != 0) return null;

        // Only a semitransparent OBJ could still blend. Its second pixel must be
        // a background or the backdrop because OBJ priority is resolved first.
        const obj = 1 << object_layer;
        if (visible & obj != 0 and second & ~@as(u16, obj) != 0) {
            for (0..16) |group| {
                if (Sprites.objectCandidates(self.oam, group * 8, @intCast(y), true) != 0) return null;
            }
        }
        return front;
    }

    // The first covering window decides visibility for the entire row.
    // A partial window needs per-pixel priority resolution.
    fn uniformWindowMask(self: Display) ?u8 {
        if (self.control & 0xE000 == 0) return 0x3F;
        for (0..2) |i| {
            if (!self.vertical_windows.active[i]) continue;
            if (self.control & (@as(u16, 0x2000) << @intCast(i)) == 0) continue;
            const limits = self.registers.stored(0x0400_0040 + @as(u32, @intCast(i * 2)));
            const start = @min(limits >> 8, video.width);
            const end = @min(limits & 255, video.width);
            // Clip both limits, preserving whether the original interval wraps.
            const wraps = (limits >> 8) > (limits & 255);
            const inside = if (wraps) video.width - start + end else end - start;
            if (inside == 0) continue;
            if (inside < video.width) return null;
            return @truncate(self.registers.stored(0x0400_0048) >> @intCast(i * 8));
        }
        if (self.control & 0x8000 != 0) return null;
        return @truncate(self.registers.stored(0x0400_004A));
    }

    fn windowMask(self: Display, x: usize, object_window: bool) u8 {
        if (self.control & 0xE000 == 0) return 0x3F;
        for (0..2) |index| {
            if (self.control & (@as(u16, 0x2000) << @intCast(index)) == 0) continue;
            const offset: u32 = @intCast(index * 2);
            const horizontal = self.registers.stored(0x0400_0040 + offset);
            if (self.vertical_windows.active[index] and insideWindow(x, horizontal)) {
                return @truncate(self.registers.stored(0x0400_0048) >> @intCast(index * 8));
            }
        }
        const outside = self.registers.stored(0x0400_004A);
        return @truncate(if (self.control & 0x8000 != 0 and object_window) outside >> 8 else outside);
    }

    pub const BgBlocks = [32]u32;

    pub const RowDependencies = struct {
        bg: u32 = 0,
        palette: u16 = 1, // backdrop

        fn includeBg(self: *RowDependencies, blocks: *BgBlocks, address: usize) void {
            const page: u5 = @intCast(address / 2048);
            const block: u5 = @truncate(address / 64);
            self.bg |= @as(u32, 1) << page;
            blocks[page] |= @as(u32, 1) << block;
        }
    };

    fn includeMapBlock(
        deps: *RowDependencies,
        blocks: *BgBlocks,
        changes: ?*const BgBlocks,
        address: usize,
    ) bool {
        if (address >= background_vram_size) return false;
        if (changes) |dirty| {
            const bit = @as(u32, 1) << @as(u5, @truncate(address / 64));
            if (dirty[address / 2048] & bit != 0) return false;
        }
        deps.includeBg(blocks, address);
        return true;
    }

    // Check each map row before following live tile indices. A changed or
    // unbacked entry can redirect a fetch, including the one past pixel 239.
    pub fn rowDependencies(
        self: Display,
        y: usize,
        blocks: *BgBlocks,
        changes: ?*const BgBlocks,
    ) ?RowDependencies {
        const mode = self.control & 7;
        if ((mode == 1 and self.control & 0x0400 != 0) or (mode == 2 and self.control & 0x0c00 != 0)) {
            blocks.* = @splat(0xffffffff);
            return .{ .bg = 0xffffffff, .palette = 0xffff };
        }
        blocks.* = @splat(0);
        var deps: RowDependencies = .{};
        const count: usize = if (mode == 0) 4 else if (mode == 1) 2 else 0;
        const mosaic = self.registers.stored(0x0400_004c);
        for (0..count) |layer| {
            if (self.control & (@as(u16, 0x100) << @intCast(layer)) == 0) continue;
            const bg = self.backgroundForLine(layer, y, mosaic);
            const sy = bg.sample_y & bg.yMask();
            const map = bg.screen_base + (sy >> 8) * @as(usize, if (bg.wide) 4096 else 2048) + ((sy >> 3) & 31) * 64;
            const first_tile = bg.scroll_x >> 3;
            const first_block = if (bg.wide) (first_tile >> 5) & 1 else 0;
            if (!includeMapBlock(&deps, blocks, changes, map + first_block * 2048)) {
                return null;
            }
            if (bg.wide and first_tile & 31 != 0) {
                if (!includeMapBlock(&deps, blocks, changes, map + (first_block ^ 1) * 2048)) {
                    return null;
                }
            }
            for (0..32) |i| {
                const tile_x = first_tile + i;
                const addr = map + (if (bg.wide) ((tile_x >> 5) & 1) * 2048 else 0) + (tile_x & 31) * 2;
                const entry = readHalf(self.vram, addr);
                const tile = bg.character_base + @as(usize, entry & 1023) * @as(usize, if (bg.eight_bit) 64 else 32);
                if (tile < background_vram_size) deps.includeBg(blocks, tile);
                deps.palette |= if (bg.eight_bit) @as(u16, 0xffff) else @as(u16, 1) << @intCast(entry >> 12);
            }
        }
        return deps;
    }
};

const Pixel = struct {
    color: u16,
    rank: u5,
    layer: u3,
    semitransparent: bool = false,
};

const Layers = struct {
    front: Pixel,
    behind: Pixel,

    fn insert(self: *Layers, pixel: Pixel) void {
        if (pixel.rank < self.front.rank) {
            self.behind = self.front;
            self.front = pixel;
        } else if (pixel.rank < self.behind.rank) {
            self.behind = pixel;
        }
    }
};

const Effects = struct {
    control: u16,
    first: u16,
    second: u16,
    brightness: u16,

    fn init(registers: *const DisplayRegisters) Effects {
        const alpha = registers.stored(0x0400_0052);
        return .{
            .control = registers.stored(0x0400_0050),
            .first = @min(alpha & 31, 16),
            .second = @min((alpha >> 8) & 31, 16),
            .brightness = @min(registers.stored(0x0400_0054) & 31, 16),
        };
    }

    fn apply(self: Effects, layers: Layers) u16 {
        const top = layers.front;
        const below = layers.behind;
        const first_target = self.control & (@as(u16, 1) << top.layer) != 0;
        const second_target = self.control & (@as(u16, 0x100) << below.layer) != 0;
        const mode: u2 = @truncate(self.control >> 6);
        const alpha = top.rank != below.rank and second_target and
            (top.semitransparent or (mode == 1 and first_target));
        if (!alpha and (!first_target or mode < 2)) return top.color;
        const Channels = @Vector(4, u16);
        const shifts: @Vector(4, u4) = .{ 0, 5, 10, 0 };
        const channels = (@as(Channels, @splat(top.color)) >> shifts) & @as(Channels, @splat(31));
        const values = if (alpha) blk: {
            const other = (@as(Channels, @splat(below.color)) >> shifts) & @as(Channels, @splat(31));
            break :blk self.blendChannels(channels, other);
        } else self.fadeChannels(channels);
        return values[0] | (values[1] << 5) | (values[2] << 10);
    }

    inline fn blendChannels(self: Effects, front: anytype, behind: @TypeOf(front)) @TypeOf(front) {
        const Channels = @TypeOf(front);
        const sum = front * @as(Channels, @splat(self.first)) + behind * @as(Channels, @splat(self.second));
        return @min(@as(Channels, @splat(31)), sum >> @splat(4));
    }

    inline fn fadeChannels(self: Effects, channels: anytype) @TypeOf(channels) {
        const Channels = @TypeOf(channels);
        const factor: Channels = @splat(self.brightness);
        return if (self.control & 0x40 == 0)
            channels + (((@as(Channels, @splat(31)) - channels) * factor) >> @splat(4))
        else
            channels - ((channels * factor) >> @splat(4));
    }
};

fn insideWindow(position: usize, limits: u16) bool {
    const start = limits >> 8;
    const end = limits & 255;
    if (start <= end) return position >= start and position < end;
    return position >= start or position < end;
}

test "Mode 3 bitmap fades match per-pixel effects at every brightness level" {
    var random = std.Random.DefaultPrng.init(211);
    var vram: [background_vram_size + object_vram_size]u8 = undefined;
    random.random().bytes(&vram);
    const palette: [1024]u8 = @splat(0);
    var oam: [1024]u8 = @splat(0);
    for (0..128) |i| oam[i * 8 + 1] = 2;
    var regs: DisplayRegisters = .{};
    const display: Display = .{
        .control = 0x1403,
        .green_swap = true,
        .vertical_windows = .{},
        .registers = &regs,
        .vram = &vram,
        .palette = &palette,
        .oam = &oam,
    };
    // A per-dot BG mask takes the scalar path with the same visible pixels.
    const all_visible: [video.width]u8 = @splat(0x0F);
    var reference = display;
    reference.bg_pixel_mask = &all_visible;
    for ([_]u16{ 0x0084, 0x00FF }) |effect| {
        regs.write(0x0400_0050, effect);
        for (0..17) |level| {
            regs.write(0x0400_0054, @intCast(level));
            var actual: [video.width]video.Rgb = undefined;
            var expected: @TypeOf(actual) = undefined;
            var latch: u16 = 0xA5C3;
            var reference_latch = latch;
            display.renderLine(159, &actual, &latch);
            reference.renderLine(159, &expected, &reference_latch);
            try std.testing.expectEqualSlices(video.Rgb, &expected, &actual);
            try std.testing.expectEqual(reference_latch, latch);
        }
    }
}

test "indexed Mode 4 rows match per-pixel composition at both page and priority boundaries" {
    var random = std.Random.DefaultPrng.init(74);
    var vram: [background_vram_size + object_vram_size]u8 = undefined;
    var palette: [1024]u8 = undefined;
    random.random().bytes(&vram);
    random.random().bytes(&palette);
    for (vram[0..0x14000], 0..) |*index, i| {
        if (i % 3 == 0) index.* = 0;
    }

    var oam: [1024]u8 = @splat(0);
    for (0..128) |i| std.mem.writeInt(u16, oam[8 * i ..][0..2], 0x0200, .little);
    // Overlap translucent and ordinary sprites on the left; the first wins OBJ ties.
    for (0..4) |i| {
        const base = 8 * i;
        std.mem.writeInt(u16, oam[base..][0..2], if (i == 0) 0x0400 else 0, .little);
        std.mem.writeInt(u16, oam[base + 2 ..][0..2], @intCast(0x4000 + i * 4), .little);
        std.mem.writeInt(u16, oam[base + 4 ..][0..2], @intCast(512 + i * 4 + (i / 2) * 1024), .little);
    }
    var regs: DisplayRegisters = .{};
    var display: Display = .{
        .control = 0x1404,
        .green_swap = false,
        .vertical_windows = .{},
        .vram = &vram,
        .palette = &palette,
        .oam = &oam,
        .registers = &regs,
    };
    const mask: [video.width]u8 = @splat(0x0F);
    var latch: u16 = 0xABCD;
    for ([_]u16{ 0x1404, 0x1414, 0x1004, 0x0404 }) |control| {
        display.control = control;
        for ([_]i16{ 0, 171, 256, -256 }) |step| {
            regs.write(0x0400_0020, @bitCast(step));
            regs.write(0x0400_0028, if (step < 0) 239 << 8 else 0);
            for (0..4) |priority| {
                regs.write(0x0400_000C, @intCast(priority));
                display.green_swap = priority & 1 != 0;
                var actual: [video.width]video.Rgb = undefined;
                var expected: @TypeOf(actual) = undefined;
                display.bg_pixel_mask = null;
                display.renderLine(7, &actual, &latch);
                // An all-visible mask selects the general compositor with the same layers.
                display.bg_pixel_mask = &mask;
                display.renderLine(7, &expected, &latch);
                try std.testing.expectEqualSlices(video.Rgb, &expected, &actual);
                try std.testing.expectEqual(@as(u16, 0xABCD), latch);
            }
        }
    }
}

test "Mode 4 fades preserve backdrop, sprite alpha and window effects" {
    var vram: [background_vram_size + object_vram_size]u8 = @splat(0);
    var palette: [1024]u8 = @splat(0);
    std.mem.writeInt(u16, palette[0..2], 0x41a3, .little);
    std.mem.writeInt(u16, palette[2..4], 0x321f, .little);
    std.mem.writeInt(u16, palette[514..516], 0x7e00, .little);
    // Alternating transparent and opaque BG2 pixels also lie beneath OBJ.
    for (0..video.width) |x| vram[x] = @intCast(x % 2);
    @memset(vram[0x14000..][0..32], 0x11);
    var oam: [1024]u8 = @splat(0);
    for (0..128) |i| oam[8 * i + 1] = 2;
    std.mem.writeInt(u16, oam[0..2], 0x0400, .little); // Semitransparent OBJ.
    std.mem.writeInt(u16, oam[4..6], 512, .little);
    std.mem.writeInt(u16, oam[8..10], 0x0800, .little); // OBJ window.
    std.mem.writeInt(u16, oam[10..12], 4, .little);
    std.mem.writeInt(u16, oam[12..14], 512, .little);
    var regs: DisplayRegisters = .{};
    regs.write(0x0400_000C, 1); // BG2 behind OBJ.
    regs.write(0x0400_0052, 0x0808);
    regs.write(0x0400_0048, 0x34); // Both layers and effects inside WIN0.
    regs.write(0x0400_004A, 0x3414); // Effects allowed in OBJ window, disabled outside.
    const display: Display = .{
        .control = 0xB404,
        .green_swap = true,
        .vertical_windows = .{ .active = .{ true, false } },
        .registers = &regs,
        .vram = &vram,
        .palette = &palette,
        .oam = &oam,
    };
    // Full-width and partial windows exercise uniform and per-pixel masks.
    for ([_]u16{ 240, 5 }) |end| {
        regs.write(0x0400_0040, end);
        for ([_]u16{ 0x00bf, 0x00ff, 0x24ff, 0x00c4, 0x3f40 }) |targets| {
            regs.write(0x0400_0050, targets);
            for (0..17) |level| {
                regs.write(0x0400_0054, @intCast(level));
                regs.write(0x0400_0020, 256);
                regs.write(0x0400_0028, 0);
                var actual: [video.width]video.Rgb = undefined;
                var expected: @TypeOf(actual) = undefined;
                var latch: u16 = 0xabcd;
                display.renderLine(0, &actual, &latch);
                // A step of 255 with this fractional origin samples the same
                // columns but uses the general affine compositor.
                regs.write(0x0400_0020, 255);
                regs.write(0x0400_0028, video.width - 1);
                display.renderLine(0, &expected, &latch);
                try std.testing.expectEqualSlices(video.Rgb, &expected, &actual);
                try std.testing.expectEqual(@as(u16, 0xabcd), latch);
            }
        }
    }
}

test "Mode 0 ranks sprites and reads blend colors through windows" {
    var random = std.Random.DefaultPrng.init(184);
    var vram: [background_vram_size + object_vram_size]u8 = undefined;
    var palette: [1024]u8 = undefined;
    random.random().bytes(&vram);
    random.random().bytes(&palette);
    // BG3 is transparent. Enabling horizontal mosaic on it selects the
    // per-pixel compositor without changing any pixel or text fetch.
    @memset(vram[0xF800..0x10000], 0);
    @memset(vram[0xC000..][0..64], 0);
    var regs: DisplayRegisters = .{};
    regs.write(0x0400_004C, 1);
    regs.write(0x0400_0040, (65 << 8) | 183);
    regs.write(0x0400_0048, 0x0037); // WIN0 hides BG3 and allows effects.
    regs.write(0x0400_004A, 0x001F); // Outside WIN0, all layers draw without effects.
    var oam: [1024]u8 = @splat(0);
    for (0..128) |i| oam[i * 8 + 1] = 2;
    for (0..8) |i| {
        const obj = oam[8 * i ..][0..8];
        std.mem.writeInt(u16, obj[0..2], if (i % 2 == 0) 0x0400 else 0, .little);
        std.mem.writeInt(u16, obj[2..4], @intCast(61 + 6 * i), .little);
        std.mem.writeInt(u16, obj[4..6], @intCast(((i % 4) << 10) | i), .little);
    }
    const display: Display = .{
        .control = 0x3F00,
        .green_swap = true,
        .vertical_windows = .{ .active = .{ true, false } },
        .registers = &regs,
        .vram = &vram,
        .palette = &palette,
        .oam = &oam,
    };
    for (0..4) |priority| {
        for (0..3) |i| regs.write(0x0400_0008 + @as(u32, @intCast(i * 2)), @intCast(0x0080 | (i << 8) | ((i + priority) % 4)));
        for ([_]u16{ 0x3F40, 0x3F41, 0x1043, 0x3F7F, 0x2240, 0x3FBF, 0x3FFF, 0 }) |targets| {
            regs.write(0x0400_0050, targets);
            regs.write(0x0400_0052, if (priority == 0) 16 else 0x0C0F);
            regs.write(0x0400_0054, @intCast(priority * 5));
            var actual: [video.width]video.Rgb = undefined;
            var expected: @TypeOf(actual) = undefined;
            var actual_latch: u16 = 0x5A59;
            var expected_latch = actual_latch;
            regs.write(0x0400_000E, 0x1F8C);
            display.renderLine(3, &actual, &actual_latch);
            regs.write(0x0400_000E, 0x1FCC);
            display.renderLine(3, &expected, &expected_latch);
            try std.testing.expectEqualSlices(video.Rgb, &expected, &actual);
            try std.testing.expectEqual(expected_latch, actual_latch);
        }
    }
}

test "Mode 1 brightness matches the effects compositor across fade levels and OBJ blending" {
    var random = std.Random.DefaultPrng.init(192);
    var vram: [background_vram_size + object_vram_size]u8 = undefined;
    var palette: [1024]u8 = undefined;
    random.random().bytes(&vram);
    random.random().bytes(&palette);
    var regs: DisplayRegisters = .{};
    var oam: [1024]u8 = @splat(0);
    for (0..128) |i| oam[i * 8 + 1] = 2; // Hide every regular OBJ.
    oam[1] = 4; // One semitransparent OBJ at (0, 0), priority zero.
    @memset(vram[background_vram_size..][0..32], 0x11);
    std.mem.writeInt(u16, palette[0x202..0x204], 0x03E0, .little);
    regs.write(0x0400_0008, 0x0381);
    regs.write(0x0400_000C, 0x2580);
    regs.write(0x0400_0052, 16); // Identity alpha must still suppress the fade on OBJ.

    const display: Display = .{
        .control = 0x1501,
        .green_swap = true,
        .vertical_windows = .{},
        .registers = &regs,
        .vram = &vram,
        .palette = &palette,
        .oam = &oam,
    };
    const all_visible: [video.width]u8 = @splat(0x0F);
    var reference = display;
    reference.bg_pixel_mask = &all_visible; // Force the effects compositor.
    for ([_]u16{ 0x00BF, 0x00FF, 0x3FBF, 0x0095 }) |control| {
        regs.write(0x0400_0050, control);
        for (0..17) |factor| {
            regs.write(0x0400_0054, @intCast(factor));
            var actual: [video.width]video.Rgb = undefined;
            var expected: @TypeOf(actual) = undefined;
            var latch: u16 = 0x59C3;
            var expected_latch = latch;
            display.renderLine(0, &actual, &latch);
            reference.renderLine(0, &expected, &expected_latch);
            try std.testing.expectEqualSlices(video.Rgb, &expected, &actual);
            try std.testing.expectEqual(expected_latch, latch);
            if (control == 0x3FBF) try std.testing.expectEqual(video.decodeColor(0x03E0), actual[0]);
        }
    }
}

test "indexed scanlines pick up live BG and OBJ palette writes and fade changes" {
    var regs: DisplayRegisters = .{};
    var vram: [background_vram_size + object_vram_size]u8 = @splat(0);
    @memset(vram[background_vram_size..][0..32], 0x11);
    var oam: [1024]u8 = @splat(0);
    for (1..128) |i| oam[i * 8 + 1] = 2;
    var palette: [1024]u8 = @splat(0);
    var cache: Display.EffectsCache = .{};
    var lookup = cache.begin(0);
    const display: Display = .{
        .control = 0x1001, // Mode 1 with a regular OBJ over the backdrop.
        .green_swap = true,
        .vertical_windows = .{},
        .registers = &regs,
        .vram = &vram,
        .palette = &palette,
        .oam = &oam,
        .effects_row = &lookup,
    };
    const all_visible: [video.width]u8 = @splat(0x0F);
    var reference = display;
    reference.effects_row = null;
    reference.bg_pixel_mask = &all_visible;
    for ([_]u16{ 0, 0x00BF, 0x00FF }) |control| {
        regs.write(0x0400_0050, control);
        for ([_]u16{ 4, 11 }) |level| {
            regs.write(0x0400_0054, level);
            // Change each bank independently after the cached palette has been used.
            for ([_]?usize{ null, 0, 0x202 }) |write_offset| {
                if (write_offset) |offset| palette[offset] ^= 0xE3;
                for (0..3) |line| {
                    var actual: [video.width]video.Rgb = undefined;
                    var expected: @TypeOf(actual) = undefined;
                    var latch: u16 = 0;
                    var expected_latch = latch;
                    display.renderLine(line, &actual, &latch);
                    reference.renderLine(line, &expected, &expected_latch);
                    try std.testing.expectEqualSlices(video.Rgb, &expected, &actual);
                    try std.testing.expectEqual(expected_latch, latch);
                }
            }
        }
    }
}

test "Mode 0 text fades preserve the backdrop, palette writes and semitransparent OBJ" {
    var regs: DisplayRegisters = .{};
    regs.write(0x0400_000A, 0x1000); // BG1 uses tile zero and a separate screen map.
    regs.write(0x0400_0052, 0x0808);
    var vram: [background_vram_size + object_vram_size]u8 = @splat(0);
    @memset(vram[background_vram_size..][0..32], 0x11);
    var palette: [1024]u8 = @splat(0);
    palette[0..6].* = .{ 0x20, 0x51, 0xD1, 0x13, 0xA6, 0x72 };
    palette[0x202..0x204].* = .{ 0xD4, 0x21 };
    var oam: [1024]u8 = @splat(0);
    for (0..128) |i| oam[i * 8 + 1] = 2;
    var cache: Display.EffectsCache = .{};
    var lookup: Display.EffectsCache.Lookup = undefined;
    const display: Display = .{
        .control = 0x1200,
        .green_swap = true,
        .vertical_windows = .{},
        .registers = &regs,
        .vram = &vram,
        .palette = &palette,
        .oam = &oam,
        .effects_row = &lookup,
    };
    var reference = display;
    reference.effects_row = null;
    const all_visible: [video.width]u8 = @splat(0x0F);
    reference.bg_pixel_mask = &all_visible;
    for ([_]u16{ 0x0282, 0x02C2, 0x02E2 }) |targets| {
        regs.write(0x0400_0050, targets);
        for ([_]u16{ 7, 16 }) |level| {
            regs.write(0x0400_0054, level);
            for (0..6) |y| {
                // Warm the palette, change a BG color, then introduce a blending sprite.
                @memset(vram[y * 4 ..][0..4], @as(u8, 0x11) * @as(u8, @intCast(y % 3)));
                if (y % 3 == 2) vram[y * 4] = 0x10;
                if (y == 2) palette[2] ^= 0x1B;
                oam[1] = if (y == 5) 4 else 2;
                lookup = cache.begin(y);
                var actual: [video.width]video.Rgb = undefined;
                var expected: @TypeOf(actual) = undefined;
                var latch: u16 = 0x78AB;
                var expected_latch = latch;
                display.renderLine(y, &actual, &latch);
                reference.renderLine(y, &expected, &expected_latch);
                try std.testing.expectEqualSlices(video.Rgb, &expected, &actual);
                try std.testing.expectEqual(expected_latch, latch);
            }
        }
    }
}
