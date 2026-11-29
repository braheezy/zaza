const std = @import("std");
const video = @import("video.zig");
const DisplayRegisters = @import("display_registers.zig");

const background_vram_size = 64 * 1024;
const object_vram_size = 32 * 1024;
// The final screen-entry fetch can outlive the last tile-data fetch.
const text_entry_cutoff = 1007;
const text_data_cutoff = 1004;
const object_layer = 4;
const backdrop_layer = 5;
const backdrop_rank = 20;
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
    control: u16,
    bg_pixel_mask: ?*const [video.width]u8 = null,
    green_swap: bool,
    vertical_windows: VerticalWindows,
    registers: *const DisplayRegisters,
    vram: *const [background_vram_size + object_vram_size]u8,
    palette: *const [1024]u8,
    oam: *const [1024]u8,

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
        entries: [video.height]Entry = undefined,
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
                const entry = &cache.entries[lookup.y];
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
        if (self.control & (1 << 7) != 0) {
            row.* = @splat(video.decodeColor(0x7FFF));
            return;
        }

        const mosaic = self.registers.stored(0x0400_004C);
        var backgrounds: [4]?Background = @splat(null);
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
        const effect = Effects.init(self.registers);
        const front = self.frontRow(effect, y);
        const front_mask = if (front) |plan| plan.mask else null;
        var bg_indices: [4][video.width]u8 = undefined;
        if (text_count != 0 and self.control & 0x0F00 != 0) {
            self.fetchTextLine(backgrounds[0..text_count], &bg_indices, latch, front_mask orelse 0x0F);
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
                layer.* = AffineLine.init(self, i, y, mosaic);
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
        var pixels: [video.width]PalettePixel = undefined;
        const bitmap_row = mode == 4 and front_only and self.fetchMode4Row(affine[0], &pixels);
        if (!bitmap_row) {
            pixels = @splat(.{});
            if (front_only) {
                for (backgrounds[0..text_count], 0..) |layer, i| {
                    if (layer) |bg| composeTextRow(&pixels, &bg_indices[i], bg);
                }
            }
        }
        if (self.control & (1 << 12) != 0 and (front_mask orelse 0x1F) & 0x10 != 0) self.drawObjects(y, mosaic, &pixels);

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
        for (row, pixels) |*output, pixel| output.* = video.decodeColor(pixel.color(self.palette));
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

    const backdrop_indices: [video.width]u8 = @splat(0);

    /// Return the source when at most one layer supplies the row without effects.
    pub fn plainRowSource(
        self: Display,
        y: usize,
        text_pixels: *[4][video.width]u8,
        latch: *u16,
        cache: *TextRowCache,
    ) ?RowSource {
        const mode = self.control & 7;
        const enabled: u4 = @truncate(self.control >> 8);
        if (mode == 0) {
            if (@popCount(enabled) > 1) return null;
        } else {
            if ((mode != 3 and mode != 4) or enabled & 4 == 0) return null;
        }
        if (self.control & 0xE080 != 0 or self.green_swap) return null;
        const front = self.frontRow(Effects.init(self.registers), y) orelse return null;
        if (front.brightness) return null;
        if (self.control & 0x1000 != 0) {
            // OAM is already latched for this line. The same conservative Y filter
            // used by the compositor can rule out every sprite before cache lookup.
            for (0..16) |group| {
                if (objectCandidates(self.oam, group * 8, @intCast(y), false) != 0) return null;
            }
        }
        if (mode == 0 and enabled == 0) return .{ .indexed = &backdrop_indices };
        const mosaic = self.registers.stored(0x0400_004C);
        if (mode == 0) {
            const layer = @ctz(enabled);
            const bg = self.backgroundForLine(layer, y, mosaic);
            if (bg.mosaic_width != 1) return null;
            // The visible tiles and final bus fetch must fit in one screen block.
            if (!bg.eight_bit and !bg.wide and bg.scroll_x & 255 <= 8 and bg.scroll_x & 7 == 0) {
                if (self.fetchAlignedText4(bg, &text_pixels[layer], latch, cache)) |pixels| {
                    return .{ .indexed = pixels };
                }
            }
            var backgrounds: [4]?Background = @splat(null);
            backgrounds[layer] = bg;
            // Even a reused RGB row must drive the text VRAM bus in fetch order.
            self.fetchTextLine(&backgrounds, text_pixels, latch, enabled);
            return .{ .indexed = &text_pixels[layer] };
        }
        const bg = AffineLine.init(self, 0, y, mosaic);
        if (bg.dx != 256 or bg.dy != 0 or bg.mosaic_width != 1) return null;
        const source_y = bg.start_y >> 8;
        if (bg.start_x >> 8 != 0 or source_y < 0 or source_y >= video.height) return null;
        const row: usize = @intCast(source_y);
        if (mode == 3) {
            const row_bytes = video.width * @sizeOf(u16);
            return .{ .direct = self.vram[row * row_bytes ..][0..row_bytes] };
        }
        return .{ .indexed = self.mode4SourceRow(row) };
    }

    fn fetchAlignedText4(
        self: Display,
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

    fn mode4SourceRow(self: Display, y: usize) *const [video.width]u8 {
        const page: usize = if (self.control & (1 << 4) != 0) 0xA000 else 0;
        return self.vram[page + y * video.width ..][0..video.width];
    }

    // A horizontal affine span samples a single palette-indexed row. Check both
    // ends once so negative steps and fractional scaling use the same inner loop.
    fn fetchMode4Row(self: Display, background: ?AffineLine, pixels: *[video.width]PalettePixel) bool {
        const bg = background orelse {
            pixels.* = @splat(.{});
            return true;
        };
        if (bg.dy != 0 or bg.mosaic_width != 1) return false;
        const sy = bg.start_y >> 8;
        const last_x = bg.start_x + @as(i32, bg.dx) * @as(i32, video.width - 1);
        if (sy < 0 or sy >= video.height or @min(bg.start_x, last_x) < 0 or
            @max(bg.start_x, last_x) >= video.width << 8) return false;

        const source = self.mode4SourceRow(@intCast(sy));
        var sx = bg.start_x;
        for (pixels) |*pixel| {
            const index = source[@intCast(sx >> 8)];
            pixel.* = .{ .index = index, .rank = if (index == 0) backdrop_rank else bg.rank };
            sx += bg.dx;
        }
        return true;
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
        if (self.control & 7 <= 2) indexed: {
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
        var masks: [video.width]u8 = undefined;
        for (&masks, objects, 0..) |*mask, obj, x| {
            mask.* = self.windowMask(x, obj.window);
            if (self.bg_pixel_mask) |pixels| mask.* &= 0xF0 | pixels[x];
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
            inline for (0..8) |lane| row[lane] = video.decodeColor(colors[lane]);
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

    fn fetchBackgroundHalf(self: Display, address: usize, latch: *u16) u16 {
        if (address < background_vram_size) latch.* = readHalf(self.vram, address);
        return latch.*;
    }

    fn fetchTextLine(self: Display, backgrounds: []const ?Background, pixels: *[4][video.width]u8, latch: *u16, visible_layers: u8) void {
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
        self: Display,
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

    fn fetchMappedMaps(self: Display, backgrounds: []const ?Background, pixels: *[4][video.width]u8, latch: *u16, visible_layers: u8, slots: anytype) bool {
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

    fn fetchMixedTextLine(self: Display, backgrounds: []const ?Background, pixels: *[4][video.width]u8, latch: *u16) void {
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

    fn fetchTextBusSlots(self: Display, backgrounds: []const ?Background, pixels: *[4][video.width]u8, latch: *u16) void {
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

    fn fetchTileRows(self: Display, comptime bits: usize, bg: Background, layer: usize, pixels: *[video.width]u8, last: *LastFetch, visible: bool, slots: anytype) bool {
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

    inline fn textRowBytes(self: Display, comptime bits: usize, base: usize, y: usize, entry: u16) ?*const [bits]u8 {
        const ty = (y & 7) ^ @as(usize, if (entry & 0x800 != 0) 7 else 0);
        const offset = base + (@as(usize, entry & 1023) * 8 + ty) * bits;
        if (offset >= background_vram_size) return null;
        return self.vram[offset..][0..bits];
    }

    inline fn decodeTextRow(comptime bits: usize, bytes: *const [bits]u8, entry: u16) [8]u8 {
        return decodeTileRow(bits, bytes, entry & 0x400 != 0, @truncate((entry >> 8) & 0xF0));
    }

    inline fn decodeTileRow(comptime bits: usize, bytes: *const [bits]u8, flip: bool, bank: u8) [8]u8 {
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
        if (brightness and (self.control & 7 != 1 or first != visible)) return null;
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
                if (objectCandidates(self.oam, group * 8, @intCast(y), true) != 0) return null;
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

    pub fn objectPaletteBanks(oam: *const [1024]u8, banks: *[video.height]u16) void {
        banks.* = @splat(0);
        for (0..128) |i| {
            const y: u8 = @truncate(readHalf(oam, i * 8));
            const obj = Object.onLine(oam, i, y) orelse continue;
            const mask = if (obj.eight_bit) @as(u16, 0xffff) else @as(u16, 1) << @intCast(obj.third >> 12);
            for (0..obj.canvas_height) |dy| {
                const line = (@as(usize, y) + dy) & 255;
                if (line < video.height) banks[line] |= mask;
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

    fn drawObjects(self: Display, y: usize, mosaic: u16, row: *[video.width]PalettePixel) void {
        var cycles: usize = if (self.control & (1 << 5) != 0) 954 else 1210;
        for (0..16) |group| {
            var mask = objectCandidates(self.oam, group * 8, @intCast(y), false);
            while (mask != 0) : (mask &= mask - 1) {
                if (cycles == 0) return;
                const oam_index = group * 8 + @as(usize, @ctz(mask));
                const attributes = Object.onLine(self.oam, oam_index, y) orelse continue;
                // Invisible columns still consume the hardware scanline budget.
                const overhead: usize = if (attributes.matrix != null) 10 else 0;
                const pixel_cycles: usize = if (attributes.matrix != null) 2 else 1;
                cycles -|= overhead;
                const pixels = @min(attributes.canvas_width, cycles / pixel_cycles);
                cycles -|= attributes.canvas_width * pixel_cycles;
                self.drawObjectRow(attributes, mosaic, pixels, row);
            }
        }
    }

    fn drawObjectRow(self: Display, attributes: Object, mosaic: u16, pixels: usize, row: *[video.width]PalettePixel) void {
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
        self: Display,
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

    fn objectLinePixel(self: Display, object: Object, line: ObjectLine, x: usize) ?usize {
        const column: i32 = @intCast(x);
        const sx = (line.start_x + line.dx * column) >> 8;
        const sy = (line.start_y + line.dy * column) >> 8;
        if (sx < 0 or sy < 0 or sx >= object.width or sy >= object.height) return null;
        return self.objectTexel(object, @intCast(sx), @intCast(sy));
    }

    fn objectTexel(self: Display, object: Object, tx: usize, ty: usize) ?usize {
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
};

const AffineLine = struct {
    start_x: i32,
    start_y: i32,
    dx: i16,
    dy: i16,
    mosaic_width: usize,
    rank: u5,

    control: u16,

    fn init(display: Display, index: usize, y: usize, mosaic: u16) AffineLine {
        const regs = display.registers;
        const offset: u32 = @intCast(index * 16);
        const control = regs.stored(0x0400_000C + @as(u32, @intCast(index * 2)));
        const use_mosaic = control & (1 << 6) != 0;
        const line: i32 = @intCast(if (use_mosaic) y - y % mosaicSize(mosaic, 4) else y);
        const pb: i16 = @bitCast(regs.stored(0x0400_0022 + offset));
        const pd: i16 = @bitCast(regs.stored(0x0400_0026 + offset));
        return .{
            .start_x = regs.affineReference(0x0400_0028 + offset) + pb * line,
            .start_y = regs.affineReference(0x0400_002C + offset) + pd * line,
            .dx = @bitCast(regs.stored(0x0400_0020 + offset)),
            .dy = @bitCast(regs.stored(0x0400_0024 + offset)),
            .mosaic_width = if (use_mosaic) mosaicSize(mosaic, 0) else 1,
            .rank = @intCast((control & 3) * 5 + 3 + index),
            .control = control,
        };
    }

    // Unwrapped samples outside the map leave a transparent palette index.
    fn fetchIndices(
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

    fn composeTiles(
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

    fn pixel(self: AffineLine, display: Display, x: usize) ?u16 {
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
};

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

const Background = struct {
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

    fn yMask(self: Background) usize {
        return if (self.tall) 511 else 255;
    }
};

// A regular sprite can cover at most 64 lines, a double-size affine sprite 128.
// Test eight Y coordinates together. Bit zero is the earliest sprite in OAM.
fn objectCandidates(oam: *const [1024]u8, first: usize, y: u8, comptime semitransparent_only: bool) u8 {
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

const ScanlineSpan = struct {
    first: usize,
    end: usize,

    // Intersect the half-open column span with 0 <= origin + step * column < size * 256.
    fn clipAxis(span: *ScanlineSpan, origin: i32, step: i32, size: usize) bool {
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
const PalettePixel = packed struct(u16) {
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

    fn color(self: PalettePixel, palette: *const [1024]u8) u16 {
        return readHalf(palette, @as(usize, self.index) * 2);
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

fn readHalf(bytes: []const u8, offset: usize) u16 {
    return std.mem.readInt(u16, bytes[offset..][0..2], .little);
}

fn mosaicSize(register: u16, shift: u4) usize {
    return @as(usize, (register >> shift) & 15) + 1;
}

fn insideWindow(position: usize, limits: u16) bool {
    const start = limits >> 8;
    const end = limits & 255;
    if (start <= end) return position >= start and position < end;
    return position >= start or position < end;
}

fn tilePixel(vram: []const u8, base: usize, x: usize, y: usize, eight_bit: bool) u8 {
    if (eight_bit) return vram[base + y * 8 + x];
    const packed_pixels = vram[base + y * 4 + x / 2];
    return (packed_pixels >> @intCast((x & 1) * 4)) & 15;
}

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

test "tile row fetches match ordered bus slots through the end of the scanline" {
    var vram: [background_vram_size + object_vram_size]u8 = undefined;
    var random = std.Random.DefaultPrng.init(19);
    random.random().bytes(&vram);
    const display: Display = .{
        .control = 0,
        .green_swap = false,
        .vertical_windows = .{},
        .registers = &.{},
        .vram = &vram,
        .palette = undefined,
        .oam = undefined,
    };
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
            display.fetchTextBusSlots(&layers, &expected, &expected_latch);
            for (0..16) |mask| {
                var actual_latch: u16 = 0xABCD;
                display.fetchTextLine(&layers, &actual, &actual_latch, @intCast(mask));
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
    var vram: [background_vram_size + object_vram_size]u8 = undefined;
    var random = std.Random.DefaultPrng.init(39);
    random.random().bytes(&vram);
    const display: Display = .{
        .control = 0,
        .green_swap = false,
        .vertical_windows = .{},
        .registers = &.{},
        .vram = &vram,
        .palette = undefined,
        .oam = undefined,
    };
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
                    display.fetchTextBusSlots(&layers, &expected, &expected_latch);
                    display.fetchTextLine(&layers, &actual, &actual_latch, 0x0F);
                    try std.testing.expectEqualSlices(u8, &expected[layer], &actual[layer]);
                    try std.testing.expectEqual(expected_latch, actual_latch);
                }
            }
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

test "regular OBJ tiles match individual texels through clipping and priority ties" {
    var random = std.Random.DefaultPrng.init(632);
    var vram: [background_vram_size + object_vram_size]u8 = undefined;
    random.random().bytes(&vram);
    var oam: [1024]u8 = @splat(0);
    var display: Display = .{ .control = 0, .registers = &.{}, .vertical_windows = .{}, .green_swap = false, .vram = &vram, .oam = &oam, .palette = undefined };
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
