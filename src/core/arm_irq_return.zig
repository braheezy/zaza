//! Restore an ARM interrupt frame through a system-mode callback epilogue.
const std = @import("std");
const Bus = @import("bus.zig");
const Cpu = @import("cpu.zig");
const timing = @import("timing.zig");

const epilogue = [_]u32{
    0xe8bd_4000, // LDMIA sp!,{lr}.
    0xe10f_3000, // MRS r3,CPSR.
    0xe3c3_30df, // BIC r3,r3,#0xdf.
    0xe383_3092, // ORR r3,r3,#0x92.
    0xe129_f003, // MSR CPSR_fc,r3.
    0xe8bd_4007, // LDMIA sp!,{r0,r1,r2,lr}.
    0xe1c2_10b8, // STRH r1,[r2,#8] (IME).
    0xe169_f000, // MSR SPSR_fc,r0.
    0xe12f_ff1e, // BX lr.
};
const bios_return = [_]u32{
    0xe8bd_500f, // LDMIA sp!,{r0,r1,r2,r3,r12,lr}.
    0xe25e_f004, // SUBS pc,lr,#4.
};
const encoded = blk: {
    var bytes: [epilogue.len * 4]u8 = undefined;
    for (epilogue, 0..) |word, i| std.mem.writeInt(u32, bytes[i * 4 ..][0..4], word, .little);
    break :blk bytes;
};
const steps = epilogue.len + bios_return.len;

pub inline fn starts(queue: [2]u32) bool {
    return queue[0] == epilogue[0] and queue[1] == epilogue[1];
}

/// Run both epilogues within one device interval when the interrupt returns to ARM BIOS code.
pub noinline fn run(cpu: *Cpu, bus: *Bus, limit: usize, budget: u64) Cpu.InstructionRun {
    if (limit < steps or cpu.mode() != .system or !cpu.inArmState() or bus.hasEnabledInterrupt() or
        bus.rtc != null or bus.observed_read != null or bus.immediate_dma_at != null or bus.dma_active) return .{};
    const pc = cpu.instruction_address;
    const offset = pc % bus.iwram.len;
    const queue = cpu.pipeline orelse return .{};
    if (pc >> 24 != 3 or !starts(queue) or offset + encoded.len + 8 > bus.iwram.len or
        !std.mem.eql(u8, bus.iwram[offset..][0..encoded.len], &encoded)) return .{};

    const system_sp = cpu.registers[Cpu.stack_pointer];
    const irq_sp = cpu.banked.irq[0];
    const system_region: u8 = @truncate(system_sp >> 24);
    const irq_region: u8 = @truncate(irq_sp >> 24);
    if ((system_sp | irq_sp) & 3 != 0 or
        (system_region != 2 and system_region != 3) or (irq_region != 2 and irq_region != 3)) return .{};
    const system_stack = bus.ramWordSpan(system_sp, 1) orelse return .{};
    const irq_stack = bus.ramWordSpan(irq_sp, 10) orelse return .{};
    const irq_cycles = 10 * timing.ramAccessCycles(u32, irq_region);
    const system_cycles = timing.ramAccessCycles(u32, system_region);
    // Both branch refills fetch two words. Each LDM completes internally.
    const internal = 3;
    const cycles: u64 = steps + 4 + 1 + internal + irq_cycles + system_cycles;
    if (budget < cycles) return .{};

    const image = bus.bios orelse return .{};
    if (readWord(irq_stack, 2) != Bus.ie_address) return .{};
    const bios_pc = readWord(irq_stack, 3);
    if (bios_pc & 3 != 0 or bios_pc > image.len - 16 or
        std.mem.readInt(u32, image[bios_pc..][0..4], .little) != bios_return[0] or
        std.mem.readInt(u32, image[bios_pc + 4 ..][0..4], .little) != bios_return[1]) return .{};
    const spsr = (cpu.spsr[3] & 0x00ff_ff00) | (readWord(irq_stack, 0) & 0xff00_00ff);
    const saved_lr = readWord(irq_stack, 9);
    const target = (saved_lr -% 4) & ~@as(u32, 3);
    if (spsr & Cpu.thumb_bit != 0 or target > image.len - 8) return .{};

    cpu.registers[Cpu.stack_pointer] = system_sp + 4;
    cpu.registers[Cpu.link_register] = readWord(system_stack, 0);
    cpu.banked.irq = .{ irq_sp + 40, saved_lr };
    cpu.spsr[3] = spsr;
    cpu.cpsr = spsr | 0x10;
    cpu.registers[0] = readWord(irq_stack, 4);
    cpu.registers[1] = readWord(irq_stack, 5);
    cpu.registers[2] = readWord(irq_stack, 6);
    cpu.registers[3] = readWord(irq_stack, 7);
    cpu.registers[12] = readWord(irq_stack, 8);
    cpu.instruction_address = target;
    cpu.internal_cycles += internal;
    bus.ime_enabled = readWord(irq_stack, 1) & 1 != 0;
    // The final BIOS refill supplies the visible pipeline and fetch latches.
    bus.finishRamCodeRun(cycles - internal - 2, internal, 0);
    cpu.refillArmPipeline(bus);
    bus.iwram_data_cycles += @as(u64, if (system_region == 3) system_cycles else 0) +
        (if (irq_region == 3) @as(u64, irq_cycles) else 0);
    return .{ .steps = steps, .cycles = cycles };
}

inline fn readWord(stack: []const u8, comptime index: usize) u32 {
    return std.mem.readInt(u32, stack[index * 4 ..][0..4], .little);
}

test "ARM callback and BIOS epilogues match timed execution through both stack mappings" {
    const Machine = @import("machine.zig");
    for ([_]u32{ Bus.iwram_base, Bus.ewram_base }) |base| {
        var machine: Machine = undefined;
        machine.initCartridgeWithBios(&.{}, @embedFile("emibios"));
        const bus = &machine.bus;
        @memcpy(bus.iwram[0..encoded.len], &encoded);
        const system_sp = base + 0x300;
        const irq_sp = base + 0x400;
        const saved = [_]u32{
            0xa000_0013, 1,      Bus.ie_address, 0x138,
            0x10,        0x11,   0x12,           0x13,
            0x1c,        0x17b0,
        };
        bus.writeData(u32, system_sp, 0x0800_0200);
        for (saved, 0..) |word, i| bus.writeData(u32, irq_sp + @as(u32, @intCast(4 * i)), word);
        machine.cpu.cpsr = 0x4000_001f;
        machine.cpu.registers[Cpu.stack_pointer] = system_sp;
        machine.cpu.banked.irq[0] = irq_sp;
        machine.cpu.spsr[3] = 0x0012_3400;
        machine.cpu.instruction_address = Bus.iwram_base;
        machine.cpu.refillArmPipeline(bus);
        var reference = machine;
        for (0..steps) |_| try reference.stepTimed();
        const budget = reference.elapsed_cycles - machine.elapsed_cycles;

        try std.testing.expectEqual(0, run(&machine.cpu, bus, steps, budget - 1).steps);
        bus.iwram[8] ^= 1;
        try std.testing.expectEqual(0, run(&machine.cpu, bus, steps, budget).steps);
        bus.iwram[8] ^= 1;
        const batch = run(&machine.cpu, bus, steps, budget);
        try std.testing.expectEqual(steps, batch.steps);
        try std.testing.expectEqual(budget, batch.cycles);
        bus.advanceWithinDisplayInterval(batch.cycles);
        try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
        try std.testing.expectEqualDeep(reference.bus, machine.bus);
    }
}
