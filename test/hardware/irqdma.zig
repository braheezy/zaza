const std = @import("std");
const gba = @import("gba");
const ui = @import("common.zig");

export var header linksection(".gbaheader") = gba.Header.init("IRQDMA", "ZIRQ", "00", 0);

const Capture = extern struct {
    slot: u32 = 0xffff_ffff,
    flags: u32 = 0,
};
extern fn irqDmaHandler() void;
extern fn irqNop(timer: u32, dma: u32, capture: *Capture) void;
extern fn irqMultiply(timer: u32, dma: u32, capture: *Capture) void;
extern fn irqLoad(timer: u32, dma: u32, capture: *Capture) void;

const Case = enum { nop, multiply, load };
const DmaMode = enum { off, ram, flags };
const missing: u8 = 0xff;
const invalid: u8 = 0xfe;
const Observation = struct {
    slot: u8,
    first_if: u8,
};

const irq_bit = 8;
const dma_samples = 16;
const phases = [_]u16{ 5, 6, 7, 8, 9, 10, 11, 12, 13, 14 };

fn trial(ticks: u16, case: Case, dma: DmaMode) Observation {
    const io = 0x0400_0000;
    ui.reg(u16, io + 0x208).* = 0;
    ui.reg(u32, io + 0x100).* = 0;
    ui.reg(u32, io + 0xb8).* = 0;
    ui.reg(u16, io + 0x202).* = 0x3fff;
    ui.reg(u16, io + 0x200).* = irq_bit;

    var capture: Capture = .{};
    var samples: [dma_samples]u16 align(4) = @splat(0xffff);
    var ram_sample: u16 = undefined;
    @as(*volatile u16, &ram_sample).* = 0x5a5a;
    // Compare fixed-source IWRAM DMA with the same transfer reading IF.
    ui.reg(u32, io + 0xb0).* = if (dma == .flags) io + 0x202 else @intFromPtr(&ram_sample);
    ui.reg(u32, io + 0xb4).* = @intFromPtr(&samples);
    const control: u32 = if (dma != .off) 0x8100_0000 | dma_samples else 0;
    const start: u32 = 0x00c0_0000 | (0x10000 - @as(u32, ticks));
    ui.reg(u16, io + 0x208).* = 1;
    switch (case) {
        .nop => irqNop(start, control, &capture),
        .multiply => irqMultiply(start, control, &capture),
        .load => irqLoad(start, control, &capture),
    }
    ui.reg(u16, io + 0x208).* = 0;
    ui.reg(u16, io + 0x202).* = 0x3fff;
    var first: u8 = missing;
    if (dma != .off) {
        const observed: *volatile [dma_samples]u16 = &samples;
        for (0..dma_samples) |i| {
            const sample = observed[i];
            if (dma == .ram) {
                if (sample == 0x5a5a) continue;
                first = invalid;
                break;
            }
            if (sample == 0xffff) {
                first = invalid;
                break;
            }
            if (sample & irq_bit != 0) {
                if (first == missing) first = @intCast(i);
            } else if (first != missing) {
                first = invalid;
                break;
            }
        }
    }
    // Two NOPs, DMA enable, two test instructions and 32 trailing NOPs.
    const slot: u8 = if (capture.slot < 37 and capture.flags & irq_bit != 0) @intCast(capture.slot) else invalid;
    return .{ .slot = slot, .first_if = first };
}

fn cell(row: usize, column: usize, text: []const u8) void {
    gba.display.getMode3Surface().draw().text(text, .init(.white), .{
        .x = @intCast(4 + column * 18),
        .y = @intCast(18 + row * 12),
        .pad_character_width = 5,
    });
}

fn value(row: usize, column: usize, number: u8) void {
    var buf: [4]u8 = undefined;
    const text = switch (number) {
        missing => "--",
        invalid => "??",
        else => std.fmt.bufPrint(&buf, "{d:0>2}", .{number}) catch unreachable,
    };
    cell(row, column, text);
}

pub export fn main() void {
    ui.start("IRQ DMA  RUN");
    ui.reg(u32, 0x0300_7ffc).* = @intFromPtr(&irqDmaHandler);
    ui.reg(u16, 0x0400_0084).* = 0;
    const cases = [_]Case{ .nop, .multiply, .load };
    const modes = [_]DmaMode{ .off, .ram, .flags };
    var readings: [phases.len][cases.len][modes.len]Observation = undefined;
    var unstable: usize = 0;
    var bad: usize = 0;

    // Repeat in different LCD intervals to check independence from display phase.
    for ([_]u16{ 0, 79, 160 }, 0..) |line, pass| {
        while (ui.reg(u16, 0x0400_0006).* != line) {}
        for (phases, 0..) |ticks, row| {
            for (cases, 0..) |case, column| {
                for (modes, 0..) |mode, index| {
                    const result = trial(ticks, case, mode);
                    if (pass == 0) {
                        readings[row][column][index] = result;
                    } else if (!std.meta.eql(readings[row][column][index], result)) {
                        unstable += 1;
                    }
                    if (result.slot == invalid or result.first_if == invalid) bad += 1;
                }
            }
        }
    }

    const labels = [_][]const u8{ "T", "N0", "NR", "ND", "NF", "M0", "MR", "MD", "MF", "L0", "LR", "LD", "LF" };
    for (labels, 0..) |label, column| cell(0, column, label);
    for (phases, 0..) |ticks, row| {
        value(row + 1, 0, @intCast(ticks));
        for (readings[row], 0..) |results, column| {
            value(row + 1, 1 + column * 4, results[0].slot);
            value(row + 1, 2 + column * 4, results[1].slot);
            value(row + 1, 3 + column * 4, results[2].slot);
            value(row + 1, 4 + column * 4, results[2].first_if);
        }
    }
    gba.display.getMode3Surface().draw().fillRect(0, 0, 240, 18, .black);
    ui.line(0, "IRQ DMA DONE D{d} E{d}", .{ unstable, bad });
    ui.finish();
}
