//! Batch RAM polls that increment an independent halfword counter.
const std = @import("std");
const Cpu = @import("cpu.zig");
const timing = @import("timing.zig");

pub const cartridge_candidate = 5;
pub const back_edge = 0xd0f7;
const steps = 8;

pub inline fn startsCartridge(rom: []const u8, pc: u32) bool {
    const offset = pc & 0x01ff_ffff;
    const pair = std.mem.readInt(u32, rom[offset..][0..4], .little);
    return pair & 0xffff_ffc7 == 0x3001_8800;
}

pub noinline fn repeatCartridge(cpu: *Cpu, bus: anytype, pc: u32, limit: usize, budget: u64, first: u8, sequential: u8) struct {
    steps: usize = 0,
    cycles: u64 = 0,
    fetch: u64 = 0,
} {
    const offset = pc & 0x01ff_ffff;
    const fetch_span = steps * 2 + 4;
    if (limit < 2 * steps or offset + fetch_span > bus.rom.len or (pc & 0x1_ffff) + fetch_span > 0x2_0000 or
        bus.observed_read != null or bus.immediate_dma_at != null or bus.dma_active or
        bus.rtcMinuteIrqEnabled()) return .{};
    const code = bus.rom[offset..][0 .. steps * 2];
    if (!startsCartridge(bus.rom, pc)) return .{};
    const counter_register: u3 = @truncate(code[0] >> 3);
    const flag_register: u3 = @truncate(code[6] >> 3);
    if (counter_register < 2 or flag_register < 2 or
        std.mem.readInt(u16, code[4..6], .little) != 0x8000 | (@as(u16, counter_register) << 3) or
        std.mem.readInt(u16, code[6..8], .little) != 0x8801 | (@as(u16, flag_register) << 3) or
        std.mem.readInt(u64, code[8..16], .little) != 0xd0f7_2800_4008_2001) return .{};

    const counter_address = cpu.registers[counter_register];
    const flag_address = cpu.registers[flag_register];
    if ((counter_address | flag_address) & 1 != 0) return .{};
    const counter = bus.workRamBytes(u16, counter_address) orelse return .{};
    const flag = bus.workRamBytes(u16, flag_address) orelse return .{};
    const bits = std.mem.readInt(u16, flag, .little);
    if (counter == flag or bits & 1 != 0) return .{};

    const counter_region: u8 = @truncate(counter_address >> 24);
    const flag_region: u8 = @truncate(flag_address >> 24);
    const counter_bus = timing.ramAccessCycles(u16, counter_region);
    const flag_bus = timing.ramAccessCycles(u16, flag_region);
    const internal = 2;
    const data = 2 * @as(u64, counter_bus) + flag_bus;
    var fetch: u64 = 4 * @as(u64, first) + 6 * @as(u64, sequential);
    if (bus.prefetchEnabled()) {
        var fifo = bus.cartridge_prefetch;
        fetch = 0;
        const costs = [steps]u8{ counter_bus + 1, 0, counter_bus, flag_bus + 1, 0, 0, 0, 0 };
        for (costs, 0..) |cost, index| {
            fetch += fifo.consume(u16, pc + 4 + 2 * @as(u32, @intCast(index)), first);
            fifo.advance(cost);
        }
        fetch += fifo.refill(u16, pc, first, sequential);
        if (!std.meta.eql(fifo, bus.cartridge_prefetch)) return .{};
    }
    const cycles = fetch + data + internal;
    const count = @min(limit / steps, budget / cycles);
    if (count < 2) return .{};
    std.mem.writeInt(u16, counter, std.mem.readInt(u16, counter, .little) +% @as(u16, @truncate(count)), .little);
    cpu.registers[0] = 0;
    cpu.registers[1] = bits;
    cpu.writeFlags(Cpu.addWithCarry(0, ~@as(u32, 0), true).flags);
    cpu.internal_cycles += count * internal;
    if (counter_region == 3) {
        bus.iwram_data_cycles += count * 2;
        bus.noteIwramAccess(u16, counter_address, std.mem.readInt(u16, counter, .little));
    }
    if (flag_region == 3) {
        bus.iwram_data_cycles += count;
        bus.noteIwramAccess(u16, flag_address, bits);
    }
    return .{ .steps = count * steps, .cycles = count * cycles, .fetch = count * fetch };
}
