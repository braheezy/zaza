//! Machine-level display regression tests using guest instructions and emulated hardware.

const std = @import("std");
const Bus = @import("../core/bus.zig");
const Machine = @import("../core/machine.zig");
const video = @import("../display/video.zig");
const timing = @import("../core/timing.zig");
const vblank_start = timing.vblank_start;

test "Mode 0 scrolls and flips 8bpp tiles across a four-block text map" {
    var machine: Machine = undefined;
    machine.initCartridge(&.{});
    const bus = &machine.bus;
    bus.writeData(u16, Bus.dispcnt_address, 0x0100);
    // BG0 uses a 512×512 map at block 4, with both scroll offsets at the wrap point.
    bus.writeData(u32, 0x0400_0008, 0xC480);
    bus.writeData(u32, 0x0400_0010, 0x01FF_01FF);
    bus.writeData(u16, Bus.vram_base + 0x3FFE, 0xFC01);
    bus.writeData(u16, Bus.vram_base + 0x37C0, 2);
    bus.writeData(u16, Bus.vram_base + 64, 1);
    bus.writeData(u16, Bus.vram_base + 128 + 7 * 8, 2);
    bus.writeData(u16, Bus.palette_base + 2, 0x03E0);
    bus.writeData(u16, Bus.palette_base + 4, 0x001F);

    var frame: video.Frame = undefined;
    try machine.snapshotBitmap(&frame);
    try std.testing.expectEqual(video.decodeColor(0x03E0), frame[0][0]);
    try std.testing.expectEqual(video.decodeColor(0x001F), frame[0][1]);
    try std.testing.expectEqual(video.decodeColor(0), frame[1][0]);
    // A two-dot mosaic repeats the sample before the scroll coordinate wraps.
    bus.writeData(u16, 0x0400_0008, 0xC4C0);
    bus.writeData(u16, 0x0400_004C, 0x0011);
    try machine.snapshotBitmap(&frame);
    try std.testing.expectEqual(video.decodeColor(0x03E0), frame[1][1]);
}

test "Mode 0 replay samples visible lines before HBlank DMA updates the backdrop" {
    var machine: Machine = undefined;
    machine.initCartridge(&.{ 0xFE, 0xFF, 0xFF, 0xEA }); // B to self.
    const bus = &machine.bus;
    bus.writeData(u32, Bus.iwram_base, 0x03E0_001F);
    bus.writeData(u32, 0x0400_00D4, Bus.iwram_base);
    bus.writeData(u32, 0x0400_00D8, Bus.palette_base);
    bus.writeData(u32, 0x0400_00DC, 0xA240_0001);
    try machine.runFrame(0);

    var frame: video.Frame = undefined;
    try machine.snapshotFrame(&frame);
    try std.testing.expectEqual(video.decodeColor(0), frame[0][0]);
    try std.testing.expectEqual(video.decodeColor(0x001F), frame[1][0]);
    try std.testing.expectEqual(video.decodeColor(0x03E0), frame[2][0]);
}

test "HBlank VRAM DMA invalidates a cached text row before the next line" {
    var machine: Machine = undefined;
    machine.initCartridge(&.{ 0xFE, 0xFF, 0xFF, 0xEA }); // B to self.
    const bus = &machine.bus;
    bus.writeData(u16, Bus.dispcnt_address, 0x0100);
    bus.writeData(u16, 0x0400_0008, 31 << 8);
    bus.writeData(u16, Bus.palette_base + 2, 0x001F);
    bus.writeData(u16, Bus.palette_base + 4, 0x03E0);
    bus.writeData(u32, Bus.vram_base, 0x1111_1111);
    bus.writeData(u32, Bus.vram_base + 4, 0x1111_1111);
    const red = video.decodeColor(0x001F);
    const green = video.decodeColor(0x03E0);
    try machine.runFrame(0); // Allow the BG enable to latch.
    try machine.runFrame(0);
    try std.testing.expectEqual(red, machine.rendered_frame[1][0]);
    try std.testing.expect(machine.scanline_cache.aligned_text[1] != null);

    // DMA3 replaces the second tile row at HBlank 0.
    bus.writeData(u32, Bus.iwram_base, 0x2222_2222);
    bus.writeData(u32, 0x0400_00D4, Bus.iwram_base);
    bus.writeData(u32, 0x0400_00D8, Bus.vram_base + 4);
    bus.writeData(u32, 0x0400_00DC, 0xA400_0001);
    try machine.runFrame(0);
    try std.testing.expectEqual(red, machine.rendered_frame[0][0]);
    try std.testing.expectEqual(green, machine.rendered_frame[1][0]);
}

test "tiled rows follow wrapped OBJ tiles, palette banks, movement and HBlank DMA" {
    var machine: Machine = undefined;
    machine.initCartridge(&.{ 0xFE, 0xFF, 0xFF, 0xEA });
    const bus = &machine.bus;
    // BG0 behind an 8bpp OBJ. With 1D mapping the bottom half of tile 1023
    // wraps through the OBJ VRAM mirror to tile 0.
    bus.writeData(u16, Bus.dispcnt_address, 0x1140);
    bus.writeData(u16, 0x0400_0008, 31 << 8);
    for (0..128) |i| bus.writeData(u16, Bus.oam_base + @as(u32, @intCast(i)) * 8, 0x0200);
    bus.writeData(u16, Bus.oam_base, 0x2000);
    bus.writeData(u16, Bus.oam_base + 4, 1023);
    bus.writeData(u32, Bus.vram_base + 0x18008, 0x1111_1111);
    bus.writeData(u16, Bus.palette_base + 0x222, 0x001F);
    bus.writeData(u16, Bus.palette_base + 0x244, 0x03E0);
    for (0..3) |_| try machine.runFrame(0);
    const red = video.decodeColor(0x001F);
    const green = video.decodeColor(0x03E0);
    try std.testing.expect(machine.scanline_cache.tiled.valid.isSet(5));
    try std.testing.expectEqual(red, machine.rendered_frame[5][0]);

    bus.writeData(u32, Bus.vram_base + 0x18008, 0x2222_2222);
    try machine.runFrame(0);
    try std.testing.expectEqual(green, machine.rendered_frame[5][0]);
    bus.writeData(u16, Bus.palette_base + 0x244, 0x001F);
    try machine.runFrame(0);
    try std.testing.expectEqual(red, machine.rendered_frame[5][0]);

    // Move the same OBJ to Y=255 so its canvas crosses line 0.
    bus.writeData(u16, Bus.oam_base, 0x20ff);
    bus.writeData(u16, Bus.oam_base + 2, 8);
    try machine.runFrame(0);
    try std.testing.expectEqual(video.decodeColor(0), machine.rendered_frame[5][0]);
    try std.testing.expectEqual(red, machine.rendered_frame[4][8]);

    bus.writeData(u32, Bus.iwram_base, 0x1111_1111);
    bus.writeData(u16, Bus.palette_base + 0x222, 0x03E0);
    bus.writeData(u32, 0x0400_00D4, Bus.iwram_base);
    bus.writeData(u32, 0x0400_00D8, Bus.vram_base + 0x18008);
    bus.writeData(u32, 0x0400_00DC, 0xA400_0001);
    try machine.runFrame(0);
    try std.testing.expectEqual(green, machine.rendered_frame[4][8]);
}

test "HBlank DMA changes latched OAM on the following evaluation" {
    var machine: Machine = undefined;
    machine.initCartridge(&.{ 0xfe, 0xff, 0xff, 0xea });
    const bus = &machine.bus;
    bus.writeData(u16, Bus.dispcnt_address, 0x1000);
    for (0..128) |i| bus.writeData(u16, Bus.oam_base + @as(u32, @intCast(i)) * 8, 0x0200);
    bus.writeData(u16, Bus.oam_base, 0);
    @memset(bus.vram[0x10000..0x10020], 0x11);
    bus.writeData(u16, Bus.palette_base + 0x202, 0x001f);
    try machine.runFrame(0);
    try machine.runFrame(0);

    // DMA moves sprite 0 to X=8 at HBlank 0, after line 1 has latched OAM.
    bus.writeData(u16, Bus.iwram_base, 8);
    bus.writeData(u32, 0x0400_00D4, Bus.iwram_base);
    bus.writeData(u32, 0x0400_00D8, Bus.oam_base + 2);
    bus.writeData(u32, 0x0400_00DC, 0xA000_0001);
    try machine.runFrame(0);
    const red = video.decodeColor(0x001f);
    try std.testing.expectEqual(red, machine.rendered_frame[1][0]);
    try std.testing.expectEqual(video.decodeColor(0), machine.rendered_frame[2][0]);
    try std.testing.expectEqual(red, machine.rendered_frame[2][8]);

    // A host can also edit the backing memory between frame calls.
    bus.oam[2] = 16;
    try machine.runFrame(0);
    try std.testing.expectEqual(red, machine.rendered_frame[2][16]);
}

test "a Thumb VCOUNT polling loop writes palette RAM once on each VBlank" {
    const rom = [_]u8{
        0x14, 0xFF, 0x2F, 0xE1, // BX r4
        0,    0,    0,    0,
        0,    0,    0,    0,
        0x08, 0x78, // wait_draw: LDRB r0, [r1]
        0xA0, 0x28, // CMP r0, #160
        0xFC, 0xD2, // BHS wait_draw
        0x08, 0x78, // wait_blank: LDRB r0, [r1]
        0xA0, 0x28, // CMP r0, #160
        0xFC, 0xD3, // BLO wait_blank
        0x01, 0x33, // ADDS r3, #1
        0x13, 0x80, // STRH r3, [r2]
        0xF6, 0xE7, // B wait_draw
        0,    0,
        0,    0,
    };
    var machine: Machine = undefined;
    machine.initCartridge(&rom);
    machine.cpu.registers[1] = Bus.vcount_address;
    machine.cpu.registers[2] = Bus.palette_base;
    machine.cpu.registers[4] = Bus.rom_base + 13;
    machine.bus.writeData(u16, Bus.waitcnt_address, 0x4317);

    for (0..3) |frame| {
        try machine.runToVBlank(timing.cycles_per_frame);
        try std.testing.expectEqual(@as(u8, 160), machine.bus.vcount);
        const edge = timing.vblank_start + frame * timing.cycles_per_frame;
        try std.testing.expect(machine.elapsed_cycles >= edge);
        try std.testing.expect(machine.elapsed_cycles < edge + 32);
        // Let the polling branch observe line 160 and execute its palette store.
        for (0..16) |_| try machine.stepTimed();
        const color = std.mem.readInt(u16, machine.bus.palette[0..2], .little);
        try std.testing.expectEqual(@as(u16, @intCast(frame + 1)), color);
    }
}

test "Mode 4 selects the front and back pages and uses the live background palette" {
    var machine: Machine = undefined;
    machine.initCartridge(&.{ 0, 0, 0, 0, 0, 0, 0, 0 });
    const bus = &machine.bus;
    // The default BG2 transform maps bitmap pixels directly to the screen.
    bus.writeData(u16, Bus.palette_base, 0x7C00);
    bus.writeData(u16, Bus.palette_base + 2, 0x001F);
    bus.writeData(u16, Bus.palette_base + 510, 0x03E0);
    bus.writeData(u16, Bus.palette_base + 512, 0x7FFF);
    bus.writeData(u16, Bus.vram_base, 0x0001);
    bus.writeData(u16, Bus.vram_base + 0xA000, 0xFF00);
    bus.writeData(u16, Bus.vram_base + 0xA000 + 0x95FE, 0xFF00);

    const red: video.Rgb = .{ .red = 255, .green = 0, .blue = 0 };
    const green: video.Rgb = .{ .red = 0, .green = 255, .blue = 0 };
    const blue: video.Rgb = .{ .red = 0, .green = 0, .blue = 255 };
    const white: video.Rgb = .{ .red = 255, .green = 255, .blue = 255 };
    var frame: video.Frame = undefined;
    bus.writeData(u16, Bus.dispcnt_address, 6);
    try std.testing.expectError(error.UnsupportedDisplayMode, machine.snapshotBitmap(&frame));
    bus.writeData(u16, Bus.dispcnt_address, 0x0404);
    try machine.snapshotBitmap(&frame);
    try std.testing.expectEqual(red, frame[0][0]);
    try std.testing.expectEqual(blue, frame[0][1]);
    bus.writeData(u8, Bus.dispcnt_address, 0x14);
    try machine.snapshotBitmap(&frame);
    try std.testing.expectEqual(blue, frame[0][0]);
    try std.testing.expectEqual(green, frame[0][1]);
    try std.testing.expectEqual(green, frame[video.height - 1][video.width - 1]);
    bus.writeData(u16, Bus.palette_base + 510, 0x801F);
    try machine.snapshotBitmap(&frame);
    try std.testing.expectEqual(red, frame[0][1]);
    bus.writeData(u16, Bus.palette_base + 510, 0x03E0);
    bus.writeData(u16, Bus.dispcnt_address + 2, 1);
    try machine.snapshotBitmap(&frame);
    try std.testing.expectEqual(video.Rgb{ .red = 0, .green = 255, .blue = 255 }, frame[0][0]);
    try std.testing.expectEqual(video.Rgb{ .red = 0, .green = 0, .blue = 0 }, frame[0][1]);
    bus.writeData(u16, Bus.dispcnt_address + 2, 0);
    bus.writeData(u16, Bus.dispcnt_address, 0x0014);
    try machine.snapshotBitmap(&frame);
    try std.testing.expectEqual(blue, frame[0][1]);
    bus.writeData(u16, Bus.dispcnt_address, 0x0494);
    try machine.snapshotBitmap(&frame);
    try std.testing.expectEqual(white, frame[0][0]);
    try std.testing.expectEqual(white, frame[video.height - 1][video.width - 1]);
}

test "Mode 4 samples signed BG2 coordinates with mosaic and backdrop clipping" {
    var machine: Machine = undefined;
    machine.initCartridge(&.{ 0, 0, 0, 0, 0, 0, 0, 0 });
    const bus = &machine.bus;
    bus.writeData(u16, Bus.dispcnt_address, 0x0404);
    bus.writeData(u16, 0x0400_0020, 0x0100);
    bus.writeData(u16, 0x0400_0026, 0x0100);
    bus.writeData(u32, 0x0400_0028, 0x0FFF_FF00); // BG2X = -1.0.
    bus.writeData(u16, Bus.palette_base + 2, 0x001F);
    bus.writeData(u16, Bus.palette_base + 4, 0x03E0);
    bus.writeData(u16, Bus.palette_base + 6, 0x7C00);
    bus.writeData(u16, Bus.vram_base, 0x0201);
    bus.writeData(u16, Bus.vram_base + video.width, 0x0303);

    const red: video.Rgb = .{ .red = 255, .green = 0, .blue = 0 };
    const green: video.Rgb = .{ .red = 0, .green = 255, .blue = 0 };
    const blue: video.Rgb = .{ .red = 0, .green = 0, .blue = 255 };
    const black: video.Rgb = .{ .red = 0, .green = 0, .blue = 0 };
    var frame: video.Frame = undefined;
    try machine.snapshotBitmap(&frame);
    try std.testing.expectEqual(black, frame[0][0]);
    try std.testing.expectEqual(red, frame[0][1]);
    try std.testing.expectEqual(green, frame[0][2]);
    try std.testing.expectEqual(blue, frame[1][1]);

    bus.writeData(u16, 0x0400_000C, 1 << 6); // Enable BG2 mosaic.
    bus.writeData(u16, 0x0400_004C, 0x0011); // 2 x 2 mosaic blocks.
    try machine.snapshotBitmap(&frame);
    try std.testing.expectEqual(black, frame[0][1]);
    try std.testing.expectEqual(green, frame[0][2]);
    try std.testing.expectEqual(green, frame[1][3]);
}

test "Mode 2 composes two affine tilemaps with signed coordinates, scaling and overflow" {
    var machine: Machine = undefined;
    machine.initCartridge(&.{ 0, 0, 0, 0, 0, 0, 0, 0 });
    const bus = &machine.bus;
    bus.writeData(u16, Bus.dispcnt_address, 0x0C02);
    bus.writeData(u16, 0x0400_000C, 0x0400); // BG2 map at 0x2000.
    bus.writeData(u16, 0x0400_000E, 0x0500); // BG3 map at 0x2800.
    bus.writeData(u16, 0x0400_0020, 0x0200); // Sample every second BG2 texel.
    bus.writeData(u32, 0x0400_0028, 0x0FFF_FF00); // BG2 starts at x = -1.
    bus.writeData(u16, Bus.palette_base + 2, 0x001F);
    bus.writeData(u16, Bus.palette_base + 4, 0x03E0);
    bus.vram[0x2000] = 1;
    bus.vram[0x200F] = 1;
    bus.vram[0x2800] = 2;
    bus.vram[64 + 1] = 1;
    bus.vram[64 + 7] = 1;
    @memset(bus.vram[128..136], 2);

    var frame: video.Frame = undefined;
    try machine.snapshotBitmap(&frame);
    try std.testing.expectEqual(video.decodeColor(0x03E0), frame[0][0]); // BG2 clips.
    try std.testing.expectEqual(video.decodeColor(0x001F), frame[0][1]); // BG2 wins the tie.
    try std.testing.expectEqual(video.decodeColor(0x03E0), frame[0][2]); // Transparent texel.
    bus.writeData(u16, 0x0400_000C, 0x2400); // Wrap x = -1 to 127.
    try machine.snapshotBitmap(&frame);
    try std.testing.expectEqual(video.decodeColor(0x001F), frame[0][0]);
}

test "render last preserves HBlank DMA, IRQs, text latch, and every audio sample" {
    var full: Machine = undefined;
    full.initCartridge(&.{ 0xFE, 0xFF, 0xFF, 0xEA }); // B to self.
    full.bus.writeData(u16, Bus.dispstat_address, 0x38);
    full.bus.writeData(u16, Bus.dispcnt_address, 0x0100);
    full.bus.writeData(u16, 0x0400_0008, 31 << 8);
    full.bus.audio.master_enabled = true;
    full.bus.audio.bias = 0x0280;
    var last = full;
    var samples: [2][16384]u8 = undefined;
    var outputs = [2]std.Io.Writer{ .fixed(&samples[0]), .fixed(&samples[1]) };
    const Audio = @import("../audio/audio.zig");
    var captures = [2]Audio.Capture{ .{ .writer = &outputs[0] }, .{ .writer = &outputs[1] } };
    for (0..6) |i| {
        const observed = i == 0 or i == 3 or i == 5;
        last.scanline_cache.skip_pixels = !observed;
        for ([_]*Machine{ &full, &last }, &captures) |m, *capture| {
            const bus = &m.bus;
            bus.audio.capture = capture;
            bus.writeData(u16, Bus.vram_base + 30, @intCast(0x1234 + i));
            bus.writeData(u16, Bus.palette_base, @intCast(i + 1));
            if (i == 3) {
                bus.writeData(u32, Bus.iwram_base, 0x03E0_001F);
                bus.writeData(u32, 0x0400_00D4, Bus.iwram_base);
                bus.writeData(u32, 0x0400_00D8, Bus.palette_base);
                bus.writeData(u32, 0x0400_00DC, 0xA240_0001);
            }
            try m.runFrame(@intCast(i));
            bus.audio.capture = null;
        }
        try std.testing.expectEqual(full.elapsed_cycles, last.elapsed_cycles);
        try std.testing.expectEqualDeep(full.cpu, last.cpu);
        try std.testing.expectEqualDeep(full.bus, last.bus);
        try std.testing.expectEqual(full.text_bg_latch, last.text_bg_latch);
        try std.testing.expectEqual(@as(u16, @intCast(0x1234 + i)), last.text_bg_latch);
        try std.testing.expectEqualSlices(u8, outputs[0].buffered(), outputs[1].buffered());
        if (observed) {
            try std.testing.expectEqual(full.rendered_frame_number, last.rendered_frame_number);
            try std.testing.expectEqualDeep(full.rendered_frame, last.rendered_frame);
        } else {
            try std.testing.expect(full.rendered_frame_number != last.rendered_frame_number);
        }
        if (i == 3) try std.testing.expectEqual(video.decodeColor(0x001F), last.rendered_frame[1][0]);
    }
    try std.testing.expect(captures[0].bytes > 0 and captures[0].failure == null);
}

test "threaded video matches scanout, DMA, IRQs and audio through mid-frame changes" {
    const Worker = @import("../display/worker.zig");
    const worker = try Worker.start(std.testing.io, std.testing.allocator);
    defer worker.stop();
    var reference: Machine = undefined;
    reference.initCartridge(&.{ 0xfe, 0xff, 0xff, 0xea });
    const bus = &reference.bus;
    bus.writeData(u16, Bus.dispstat_address, 0x4038);
    bus.writeData(u16, Bus.dispcnt_address, 0x1100);
    bus.writeData(u16, 0x0400_0008, 31 << 8);
    bus.writeData(u16, Bus.palette_base + 2, 0x001f);
    bus.writeData(u16, Bus.palette_base + 4, 0x03e0);
    bus.writeData(u16, Bus.palette_base + 0x202, 0x7c00);
    @memset(bus.vram[0..32], 0x11);
    @memset(bus.vram[0x10000..0x10020], 0x11);
    for (1..128) |i| bus.writeData(u16, Bus.oam_base + @as(u32, @intCast(i)) * 8, 0x0200);
    bus.audio.master_enabled = true;
    var threaded = reference;
    const Audio = @import("../audio/audio.zig");
    var samples: [2][4096]u8 = undefined;
    var enhanced: [2]video.AffineFrame = @splat(.{});
    // Repeated HBlank DMA to VRAM exceeds the snapshot limit mid-batch.
    const targets = [_]u32{ 0, 0, Bus.oam_base + 2, Bus.palette_base + 2, Bus.vram_base + 4, 0x0400_0020, 0 };
    for (targets, 0..) |target, index| {
        var outputs = [2]std.Io.Writer{ .fixed(&samples[0]), .fixed(&samples[1]) };
        for ([_]*Machine{ &reference, &threaded }, &outputs, &enhanced) |m, *out, *extra| {
            // Exercise the worker even after several cache-only frames.
            m.scanline_cache.light_frames = 0;
            if (m == &threaded) worker.bind();
            defer if (m == &threaded) worker.unbind();
            var capture: Audio.Capture = .{ .writer = out };
            m.bus.audio.capture = &capture;
            defer m.bus.audio.capture = null;
            extra.rows = .initEmpty();
            m.affine_output = extra;
            defer m.affine_output = null;
            m.bus.writeData(u16, 0x0400_00de, 0);
            if (target != 0) {
                for (0..video.height) |i| m.bus.writeData(u16, Bus.iwram_base + @as(u32, @intCast(2 * i)), @intCast(i + 8));
                m.bus.writeData(u32, 0x0400_00d4, Bus.iwram_base);
                m.bus.writeData(u32, 0x0400_00d8, target);
                m.bus.writeData(u32, 0x0400_00dc, 0xe240_0001);
            }
            if (index == 5) m.bus.writeData(u16, Bus.dispcnt_address, 0x0402);
            if (index == 6) m.bus.writeData(u16, Bus.dispcnt_address, 0x80);
            try m.runFrame(@intCast(index));
        }
        try std.testing.expect(threaded.scanline_cache.worker == null);
        if (index == 4) try std.testing.expectEqual(4 * video.height + 3, worker.submitted_rows);
        try std.testing.expectEqual(reference.elapsed_cycles, threaded.elapsed_cycles);
        try std.testing.expectEqual(reference.dma_cycles_pending, threaded.dma_cycles_pending);
        try std.testing.expectEqualDeep(reference.cpu, threaded.cpu);
        try std.testing.expectEqualDeep(reference.bus, threaded.bus);
        try std.testing.expectEqual(reference.text_bg_latch, threaded.text_bg_latch);
        try std.testing.expectEqualDeep(reference.line_oam, threaded.line_oam);
        try std.testing.expectEqualDeep(reference.rendered_frame, threaded.rendered_frame);
        try std.testing.expectEqualDeep(enhanced[0].rows, enhanced[1].rows);
        if (index == 5) try std.testing.expect(enhanced[0].rows.count() > 0);
        var it = enhanced[0].rows.iterator(.{});
        while (it.next()) |y| for (0..3) |phase| {
            try std.testing.expectEqualDeep(enhanced[0].samples[phase][y], enhanced[1].samples[phase][y]);
        };
        try std.testing.expect(outputs[0].buffered().len > 0);
        try std.testing.expectEqualSlices(u8, outputs[0].buffered(), outputs[1].buffered());
    }
}

test "threaded video drains a short frame on budget exhaustion and detects idle scanout" {
    const Worker = @import("../display/worker.zig");
    const worker = try Worker.start(std.testing.io, std.testing.allocator);
    defer worker.stop();
    worker.bind();
    defer worker.unbind();

    var machine: Machine = undefined;
    machine.initCartridge(&.{ 0xfe, 0xff, 0xff, 0xea }); // B to self.
    machine.bus.writeData(u16, Bus.palette_base, 0x001f);
    try std.testing.expectError(error.InstructionBudgetExceeded, machine.runToVBlank(1200));
    const rows = machine.rendered_lines;
    try std.testing.expect(rows > 4 and rows < video.height);
    try std.testing.expectEqual(rows, worker.submitted_rows);
    try std.testing.expectEqual(video.decodeColor(0x001f), machine.rendered_frame[rows - 1][0]);
    try std.testing.expect(machine.scanline_cache.worker == null);

    machine.bus.writeData(u16, Bus.palette_base, 0x03e0);
    try machine.runFrame(0);
    try std.testing.expectEqual(video.height, worker.submitted_rows);
    try std.testing.expectEqual(video.decodeColor(0x03e0), machine.rendered_frame[rows][0]);
    try machine.runFrame(0);
    const submitted = worker.submitted_rows;
    try machine.runFrame(0);
    try std.testing.expectEqual(submitted, worker.submitted_rows);
}
