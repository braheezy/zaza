//! Batch complete iterations of ARM post-indexed word copies between device events.
const std = @import("std");
const timing = @import("timing.zig");
const Cpu = @import("cpu.zig");

pub const Run = struct { steps: usize = 0, cycles: u64 = 0, fetch: u64 = 0 };

/// Enter after a taken back edge, when the cartridge prefetch queue has just been refilled.
pub fn repeat(cpu: *Cpu, bus: anytype, pc: u32, pair: [2]u32, limit: usize, budget: u64, first: u8, seq: u8, initial: timing.CartridgePrefetch) Run {
    if (pair[0] & 0xfff00fff != 0xe4900004 or pair[1] & 0xfff00fff != 0xe4800004 or
        (pair[0] ^ pair[1]) & 0xf000 != 0 or pc & 0x1ffff > 0x1ffe8) return .{};
    const off = pc & 0x1ffffff;
    const sub = std.mem.readInt(u32, bus.rom[off + 8 ..][0..4], .little);
    if (sub & 0xfff00fff != 0xe2500004 or (sub >> 12 ^ sub >> 16) & 15 != 0) return .{};
    const count: u4 = @truncate(sub >> 12);
    const src: u4 = @truncate(pair[0] >> 16);
    const dst: u4 = @truncate(pair[1] >> 16);
    const tmp: u4 = @truncate(pair[0] >> 12);
    var seen: u16 = 0;
    for ([_]u4{ count, src, dst, tmp }) |r| {
        if (r >= 8 or seen & (@as(u16, 1) << r) != 0) return .{};
        seen |= @as(u16, 1) << r;
    }
    const from = cpu.registers[src];
    const to = cpu.registers[dst];
    const remaining = cpu.registers[count];
    if ((from | to | remaining) & 3 != 0 or remaining <= 4) return .{};
    const sr = from >> 24;
    const dr = to >> 24;
    if ((sr != 2 and sr != 3) or (dr != 2 and dr != 3 and dr != 7)) return .{};
    const read = timing.ramAccessCycles(u32, @intCast(sr));
    const write = timing.ramAccessCycles(u32, @intCast(dr));
    var fifo = initial;
    var fetch: u64 = 0;
    const prefetch = bus.prefetchEnabled();
    for ([_]u8{ read + 1, write, 0, 0 }, 0..) |other, i| {
        const miss = if (i == 1 or i == 2) first else seq;
        fetch += if (prefetch) fifo.fetch(u32, pc + 8 + @as(u32, @intCast(i * 4)), .sequential, miss, seq / 2) else miss;
        if (i == 3) {
            fetch += if (prefetch) fifo.fetch(u32, pc, .nonsequential, first, seq / 2) else first;
            fetch += seq;
            if (prefetch) fifo.next_address = pc + 8;
        }
        fifo.advance(other);
    }
    if (!std.meta.eql(initial, fifo)) return .{};
    const cycles = fetch + read + write + 1;
    const words: u32 = @intCast(@min(limit / 4, budget / cycles, (remaining - 4) / 4));
    if (words < 2) return .{};
    const source = bus.ramWordSpan(from, words) orelse return .{};
    const length = words * 4;
    const output = if (dr == 7) blk: {
        const start = to & 1023;
        if (start + length > 1024) return .{};
        break :blk bus.oam[start..][0..length];
    } else bus.ramWordSpan(to, words) orelse return .{};
    if (@intFromPtr(output.ptr) < @intFromPtr(source.ptr) + length and @intFromPtr(source.ptr) < @intFromPtr(output.ptr) + length) return .{};
    @memcpy(output, source);
    if (dr == 7 and bus.oam_latch == .clean) bus.oam_latch = .dirty;
    cpu.registers[tmp] = std.mem.readInt(u32, source[length - 4 ..][0..4], .little);
    cpu.registers[src] += length;
    cpu.registers[dst] += length;
    cpu.registers[count] -= length;
    cpu.writeFlags(Cpu.addWithCarry(cpu.registers[count] + 4, ~@as(u32, 4), true).flags);
    cpu.internal_cycles += words;
    if (sr == 3) bus.iwram_data_cycles += words;
    if (dr == 3) bus.iwram_data_cycles += words;
    return .{ .steps = words * 4, .cycles = cycles * words, .fetch = fetch * words };
}
