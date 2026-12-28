//! Batch indexed halfword copies from work RAM to VRAM in Thumb firmware.
const std = @import("std");
const Cpu = @import("cpu.zig");
const timing = @import("timing.zig");

// BNE back to the first instruction of this six-instruction sequence.
pub const back_edge = 0xd1f9;

/// Enter after a taken BNE. Each batched iteration returns to the same pipeline.
pub fn repeat(cpu: *Cpu, bus: anytype, code: anytype, pc: u32, pair: [2]u32, limit: usize, budget: u64) Cpu.InstructionRun {
    // ADDS index,#2; CMP index,end; LDRH tmp,[src,index]; STRH tmp,[dst,index]; NOP; BNE.
    const index: u3 = @truncate(pair[0] >> 8);
    if (pair[0] & 0xf8ff != 0x3002 or pair[1] & 0xff87 != 0x4500 | @as(u32, index) or
        code.read(u16, pc + 8) != 0x46c0 or code.read(u16, pc + 10) != back_edge) return .{};
    const load = code.read(u16, pc + 4);
    const store = code.read(u16, pc + 6);
    if (load & 0xffc0 != 0x5a00 | (@as(u16, index) << 6) or
        store & 0xffc7 != 0x5200 | (load & 0x1c7)) return .{};
    const src: u3 = @truncate(load >> 3);
    const dst: u3 = @truncate(store >> 3);
    const tmp: u3 = @truncate(load);
    const end: u4 = @truncate(pair[1] >> 3);
    if (end == Cpu.program_counter or end == tmp or end == index or tmp == index or
        src == index or src == tmp or dst == index or dst == tmp) return .{};

    const offset = cpu.registers[index];
    const last = cpu.readRegister(end);
    if (last <= offset or (last - offset) & 1 != 0) return .{};
    const from = cpu.registers[src] +% offset +% 2;
    const to = cpu.registers[dst] +% offset +% 2;
    const region: u8 = @truncate(from >> 24);
    if ((from | to) & 1 != 0 or (region != 2 and region != 3) or to >> 24 != 6) return .{};
    // Six BIOS fetches, two refill fetches, a load-internal cycle and both data beats.
    const read = timing.ramAccessCycles(u16, region);
    const cycles: u64 = 6 + 2 + 1 + timing.ramAccessCycles(u16, 6) + @as(u64, read);
    // Leave the final iteration, whose branch falls through, to the interpreter.
    const count: u32 = @intCast(@min(limit / 6, budget / cycles, (last - offset) / 2 - 1));
    if (count < 2) return .{};
    const source = bus.ramTransferSpan(u16, from, count) orelse return .{};
    const target = bus.ramTransferSpan(u16, to, count) orelse return .{};
    bus.copyMappedVram(u16, to, target, source);
    cpu.registers[tmp] = std.mem.readInt(u16, source[source.len - 2 ..][0..2], .little);
    cpu.registers[index] = offset + count * 2;
    cpu.writeFlags(Cpu.addWithCarry(cpu.registers[index], ~last, true).flags);
    cpu.internal_cycles += count;
    if (region == 3) {
        bus.iwram_data_cycles += count * @as(u64, read);
        bus.noteIwramSpan(u16, from, source);
    }
    return .{ .steps = count * 6, .cycles = count * cycles };
}
