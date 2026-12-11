//! Batch ARM scanline polls within one device interval.
const Bus = @import("bus.zig");
const Cpu = @import("cpu.zig");

pub const load_mask = 0xfff0_00f0;
pub const load_opcode = 0xe1d0_00b0;

/// Enter at a queued LDRH that the work RAM transfer handler could not complete.
pub noinline fn repeat(
    cpu: *Cpu,
    bus: *const Bus,
    target: u32,
    queue: [2]u32,
    limit: usize,
    budget: u64,
) Cpu.InstructionRun {
    // LDRH value,[base,#imm]; optional AND value,value,#255; CMP; branch.
    const load = queue[0];
    const value_register: u4 = @truncate(load >> 12);
    const base_register: u4 = @truncate(load >> 16);
    if (value_register == 15 or base_register == 15 or value_register == base_register) return .{};
    const masked = queue[1] == 0xe200_00ff | (@as(u32, value_register) * 0x0001_1000);
    const steps: u32 = if (masked) 4 else 3;
    // One IWRAM fetch per instruction, two refill fetches, one I/O read and one load completion cycle.
    const cycles = steps + 4;
    const repetitions: usize = @intCast(@min(limit / steps, budget / cycles));
    if (repetitions < 2) return .{};

    const offset = (load >> 4 & 0xf0) | (load & 0xf);
    if (cpu.readRegister(base_register) +% offset != Bus.vcount_address) return .{};
    if (bus.rtc != null or bus.observed_read != null or bus.dma_active or
        bus.immediate_dma_at != null) return .{};
    // Keep even the discarded lookahead fetches inside this IWRAM mirror.
    if (target % bus.iwram.len + (steps + 2) * @sizeOf(u32) > bus.iwram.len) return .{};
    // A branch refill must see the same instructions as the current pipeline.
    if (bus.iwramWord(target) != load or bus.iwramWord(target + 4) != queue[1]) return .{};
    const compare = if (masked) bus.iwramWord(target + 8) else queue[1];
    if (compare & 0xffff_ff00 != 0xe350_0000 | (@as(u32, value_register) << 16)) return .{};
    const branch = bus.iwramWord(target + (steps - 1) * @sizeOf(u32));
    const backedge = if (masked) @as(u32, 0x9aff_fffb) else 0x9aff_fffc;
    if (branch | 0x1000_0000 != backedge) return .{};

    // VCOUNT stays constant because the caller ends the budget before the next LCD edge.
    const line: u32 = bus.vcount;
    const flags = Cpu.addWithCarry(line, ~(compare & 0xff), true).flags;
    if (!Cpu.conditionPassed(@truncate(branch >> 28), flags)) return .{};

    cpu.writeGeneralRegister(value_register, line);
    cpu.writeFlags(flags);
    cpu.internal_cycles += repetitions;
    return .{ .steps = repetitions * steps, .cycles = @as(u64, repetitions) * cycles };
}
