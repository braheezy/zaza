//! Compare the two software drawing paths from the same cartridge checkpoint.
const std = @import("std");
const gba = @import("libzaza");
const video = gba.video;
const trials = 3;

pub fn main(init: std.process.Init) !void {
    defer gba.releaseThreadCache();
    const a = init.arena.allocator();
    const args = (try init.minimal.args.toSlice(a))[1..];
    const affine = args.len > 0 and std.mem.eql(u8, args[args.len - 1], "--affine");
    const positional = args.len - @as(usize, @intFromBool(affine));
    const demo = positional == 0;
    if (!demo and positional != 3) {
        std.debug.print("Usage: bench-video [ROM WARMUP_FRAMES FRAMES] [--affine]\n", .{});
        return error.InvalidArguments;
    }
    const warmup = if (demo) 4 else try std.fmt.parseInt(u32, args[1], 10);
    const frames = if (demo) 600 else try std.fmt.parseInt(u32, args[2], 10);
    if (frames == 0) return error.InvalidFrameCount;
    if (demo) std.debug.print("Synthetic ARM scroll with two affine layers, mosaic and alpha blending\n", .{});
    const rom = if (demo) &scroll_rom else try std.Io.Dir.cwd().readFileAlloc(init.io, args[0], a, .limited(gba.max_rom_size));
    const reference = try a.create(gba.Emulator);
    const candidate = try a.create(gba.Emulator);
    const checkpoint = try a.create(gba.Emulator.Checkpoint);
    try reference.init(rom, .{});
    for (0..warmup) |_| try reference.runFrame(0);
    reference.checkpoint(checkpoint);
    try candidate.init(rom, .{});
    candidate.restore(checkpoint);

    const worker = try gba.VideoWorker.start(init.io, init.gpa);
    defer worker.stop();
    const samples = try a.create([2]video.AffineFrame);
    const pixels = try a.create([2]video.Frame);
    var enhanced_rows: usize = 0;
    for (0..frames) |index| {
        for ([_]*gba.Emulator{ reference, candidate }, 0..) |emu, i| {
            if (i == 1) worker.bind();
            defer if (i == 1) worker.unbind();
            samples[i].rows = .initEmpty();
            emu.machine.affine_output = if (affine) &samples[i] else null;
            try emu.runFrame(0);
            if (emu.machine.bus.waitingInStop()) return error.Stopped;
            try emu.snapshotFrame(&pixels[i]);
        }
        if (!std.mem.eql(u8, std.mem.asBytes(&pixels[0]), std.mem.asBytes(&pixels[1])) or
            !sameSamples(samples) or reference.machine.text_bg_latch != candidate.machine.text_bg_latch)
        {
            std.log.err("video diverged at frame {d}", .{warmup + index + 1});
            return error.VideoMismatch;
        }
        enhanced_rows += samples[0].rows.count();
    }
    std.debug.print("Verified {d} frames after {d} warmup frames ({d} enhanced rows, {d} worker rows)\n", .{ frames, warmup, enhanced_rows, worker.submitted_rows });

    var times: [2][trials]i96 = undefined;
    for (0..trials) |trial| {
        for (0..2) |order| {
            const mode = (trial + order) % 2;
            candidate.restore(checkpoint);
            candidate.machine.affine_output = if (affine) &samples[1] else null;
            if (mode == 1) worker.bind();
            defer if (mode == 1) worker.unbind();
            const start = std.Io.Clock.awake.now(init.io);
            for (0..frames) |_| {
                if (affine) samples[1].rows = .initEmpty();
                try candidate.runFrame(0);
            }
            times[mode][trial] = std.Io.Clock.awake.now(init.io).nanoseconds - start.nanoseconds;
        }
    }
    var fps: [2]f64 = undefined;
    for (&times, &fps) |*runs, *rate| {
        std.mem.sort(i96, runs, {}, std.sort.asc(i96));
        rate.* = @as(f64, @floatFromInt(frames)) * std.time.ns_per_s / @as(f64, @floatFromInt(runs[trials / 2]));
    }
    std.debug.print("Median of {d} pairs: single {d:.0} FPS, threaded {d:.0} FPS, {d:.3}x\n", .{ trials, fps[0], fps[1], fps[1] / fps[0] });
}

fn sameSamples(pair: *const [2]video.AffineFrame) bool {
    if (!pair[0].rows.eql(pair[1].rows)) return false;
    var it = pair[0].rows.iterator(.{});
    while (it.next()) |y| {
        for (0..3) |phase| {
            if (!std.mem.eql(u8, std.mem.asBytes(&pair[0].samples[phase][y]), std.mem.asBytes(&pair[1].samples[phase][y]))) return false;
        }
    }
    return true;
}

// A cartridge-entry workload with sustained CPU activity during scanout.
// Stream address/value pairs to the bus, then scroll BG2 over a mosaic BG3.
// Both wrap and use the same tile with distinct sampling and equal alpha.
const scroll_rom = blk: {
    const program = [_]u32{
        0xe28f001c, // ADD r0, pc, #28 (table)
        0xe8b00006, // LDMIA r0!, {r1,r2}
        0xe3510000, // CMP r1, #0
        0x15812000, // STRNE r2, [r1]
        0x1afffffb, // BNE to LDMIA
        0xe3a00301, // MOV r0, #0x04000000
        0xe2822001, // ADD r2, r2, #1
        0xe5802028, // STR r2, [r0, #BG2X]
        0xeafffffc, // B to ADD
    };
    const setup = [_]u32{
        0x04000000, 0x0c02, // Mode 2
        0x0400000c, 0x3c413c00, // wrap, screen block 28
        0x0400004c, 0x11, // 2x2 mosaic
        0x04000050, 0x08080844, // blend BG2 and BG3
        0x05000000, 0x001f0000,
        0x05000004, 0x03e07c00,
    };
    var tiles: [32]u32 = undefined;
    for (0..16) |i| {
        tiles[2 * i] = 0x06000000 + 4 * i;
        tiles[2 * i + 1] = if (i % 2 == 0) 0x02020301 else 0x03020101;
    }
    const words = program ++ setup ++ tiles ++ [_]u32{ 0, 0 };
    var bytes: [words.len * 4]u8 = undefined;
    for (words, 0..) |word, i| std.mem.writeInt(u32, bytes[i * 4 ..][0..4], word, .little);
    break :blk bytes;
};
