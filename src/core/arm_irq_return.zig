//! Restore an ARM interrupt frame through a system-mode callback epilogue.
const std = @import("std");
const Bus = @import("bus.zig");
const Cpu = @import("cpu.zig");
const timing = @import("timing.zig");

const mode_switch = [_]u32{
    0xe8bd_4000, // LDMIA sp!,{lr}.
    0xe10f_3000, // MRS r3,CPSR.
    0xe3c3_30df, // BIC r3,r3,#0xdf.
    0xe383_3092, // ORR r3,r3,#0x92.
    0xe129_f003, // MSR CPSR_fc,r3.
};
const epilogue = mode_switch ++ [_]u32{
    0xe8bd_4007, // LDMIA sp!,{r0,r1,r2,lr}.
    0xe1c2_10b8, // STRH r1,[r2,#8] (IME).
    0xe169_f000, // MSR SPSR_fc,r0.
    0xe12f_ff1e, // BX lr.
};
const enable_epilogue = mode_switch ++ [_]u32{
    0xe8bd_400f, // LDMIA sp!,{r0,r1,r2,r3,lr}.
    0xe1c3_20b0, // STRH r2,[r3] (IE).
    0xe1c3_10b8, // STRH r1,[r3,#8] (IME).
    0xe169_f000, // MSR SPSR_fc,r0.
    0xe12f_ff1e, // BX lr.
};
const enable_only_epilogue = mode_switch ++ [_]u32{
    0xe8bd_400b, // LDMIA sp!,{r0,r1,r3,lr}.
    0xe1c3_10b0, // STRH r1,[r3] (IE).
    0xe169_f000, // MSR SPSR_fc,r0.
    0xe12f_ff1e, // BX lr.
};
const bios_return = [_]u32{
    0xe8bd_500f, // LDMIA sp!,{r0,r1,r2,r3,r12,lr}.
    0xe25e_f004, // SUBS pc,lr,#4.
};
fn encode(comptime words: []const u32) [words.len * 4]u8 {
    var bytes: [words.len * 4]u8 = undefined;
    for (words, 0..) |word, i| std.mem.writeInt(u32, bytes[i * 4 ..][0..4], word, .little);
    return bytes;
}
const encoded = encode(&epilogue);
const encoded_enable = encode(&enable_epilogue);
const encoded_ie = encode(&enable_only_epilogue);
const steps = epilogue.len + bios_return.len;

pub inline fn starts(queue: [2]u32) bool {
    return queue[0] == epilogue[0] and queue[1] == epilogue[1];
}

/// Run the callback epilogue within one device interval.
pub noinline fn run(cpu: *Cpu, bus: *Bus, limit: usize, budget: u64) Cpu.InstructionRun {
    if (cpu.mode() != .system or !cpu.inArmState() or bus.hasEnabledInterrupt() or
        bus.rtcMinuteIrqEnabled() or bus.observed_read != null or bus.immediate_dma_at != null or bus.dma_active) return .{};
    const pc = cpu.instruction_address;
    const offset = pc % bus.iwram.len;
    const queue = cpu.pipeline orelse return .{};
    if (pc >> 24 != 3 or !starts(queue) or offset + encoded.len + 8 > bus.iwram.len) return .{};
    if (!std.mem.eql(u8, bus.iwram[offset..][0..encoded.len], &encoded)) {
        if (std.mem.eql(u8, bus.iwram[offset..][0..encoded_ie.len], &encoded_ie)) {
            return restoreEnable(cpu, bus, limit, budget, false);
        }
        if (offset + encoded_enable.len + 8 <= bus.iwram.len and
            std.mem.eql(u8, bus.iwram[offset..][0..encoded_enable.len], &encoded_enable))
        {
            return restoreEnable(cpu, bus, limit, budget, true);
        }
        return .{};
    }
    if (limit < steps) return .{};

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
    // The callback's last BX fetch precedes the BIOS LDM.
    bus.iwram_bus_word = bus.iwramWord(pc + @as(u32, epilogue.len + 1) * 4);
    if (irq_region == 3) bus.iwram_bus_word = saved_lr;
    // The final BIOS refill supplies the visible pipeline and fetch latches.
    bus.finishRamCodeRun(cycles - internal - 2, internal, 0);
    cpu.refillArmPipeline(bus);
    bus.iwram_data_cycles += @as(u64, if (system_region == 3) system_cycles else 0) +
        (if (irq_region == 3) @as(u64, irq_cycles) else 0);
    return .{ .steps = steps, .cycles = cycles };
}

/// Restore the saved enable registers and leave the BIOS return queued.
fn restoreEnable(
    cpu: *Cpu,
    bus: *Bus,
    limit: usize,
    budget: u64,
    comptime restores_ime: bool,
) Cpu.InstructionRun {
    const count = if (restores_ime) enable_epilogue.len else enable_only_epilogue.len;
    const saved_words = if (restores_ime) 5 else 4;
    if (limit < count or bus.bios == null) return .{};
    const system_sp = cpu.registers[Cpu.stack_pointer];
    const irq_sp = cpu.banked.irq[0];
    const system_region: u8 = @truncate(system_sp >> 24);
    const irq_region: u8 = @truncate(irq_sp >> 24);
    if ((system_sp | irq_sp) & 3 != 0 or
        (system_region != 2 and system_region != 3) or (irq_region != 2 and irq_region != 3)) return .{};
    const system_stack = bus.ramWordSpan(system_sp, 1) orelse return .{};
    const irq_stack = bus.ramWordSpan(irq_sp, saved_words) orelse return .{};
    if (readWord(irq_stack, saved_words - 2) != Bus.ie_address) return .{};
    const link = readWord(irq_stack, saved_words - 1);
    if (link & 3 != 0 or link > Bus.bios_size_bytes - 8) return .{};
    const enable_word = readWord(irq_stack, if (restores_ime) 2 else 1);
    const enabled: u16 = @as(u14, @truncate(enable_word));
    const ime = if (restores_ime) readWord(irq_stack, 1) & 1 != 0 else bus.ime_enabled;
    if ((bus.ime_enabled or ime) and enabled & bus.irq_flags != 0) return .{};
    // Both LDMs complete internally. Each IO write takes one cycle and the BIOS refill takes two.
    const system_cycles = timing.ramAccessCycles(u32, system_region);
    const irq_cycles = saved_words * timing.ramAccessCycles(u32, irq_region);
    const internal = 2;
    const cycles = count + @as(u64, system_cycles) + irq_cycles + internal +
        (if (restores_ime) @as(u64, 4) else 3);
    if (budget < cycles) return .{};

    cpu.registers[Cpu.stack_pointer] = system_sp + 4;
    cpu.registers[Cpu.link_register] = readWord(system_stack, 0);
    cpu.banked.irq = .{ irq_sp + saved_words * 4, link };
    cpu.cpsr = (cpu.cpsr & ~@as(u32, 0xdf)) | 0x92;
    cpu.spsr[3] = (cpu.spsr[3] & 0x00ff_ff00) | (readWord(irq_stack, 0) & 0xff00_00ff);
    cpu.registers[0] = readWord(irq_stack, 0);
    cpu.registers[1] = readWord(irq_stack, 1);
    if (restores_ime) cpu.registers[2] = enable_word;
    cpu.registers[3] = Bus.ie_address;
    bus.irq_enable = enabled;
    bus.ime_enabled = ime;
    bus.iwram_bus_word = bus.iwramWord(cpu.instruction_address + @as(u32, count + 1) * 4);
    cpu.instruction_address = link;
    cpu.internal_cycles += internal;
    bus.finishRamCodeRun(cycles - internal - 2, internal, 0);
    cpu.refillArmPipeline(bus);
    bus.iwram_data_cycles += @as(u64, if (system_region == 3) system_cycles else 0) +
        (if (irq_region == 3) @as(u64, irq_cycles) else 0);
    return .{ .steps = count, .cycles = cycles };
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

test "ARM callback epilogues restore interrupt enables before refilling the BIOS queue" {
    const Machine = @import("machine.zig");
    const cases = [_]struct { base: u32, restores_ime: bool }{
        .{ .base = Bus.iwram_base, .restores_ime = true },
        .{ .base = Bus.ewram_base, .restores_ime = true },
        .{ .base = Bus.iwram_base, .restores_ime = false },
        .{ .base = Bus.ewram_base, .restores_ime = false },
    };
    for (cases) |case| {
        const base = case.base;
        const restores_ime = case.restores_ime;
        const code: []const u8 = if (restores_ime) &encoded_enable else &encoded_ie;
        const count = code.len / 4;
        var machine: Machine = undefined;
        machine.initCartridgeWithBios(&.{}, @embedFile("emibios"));
        const bus = &machine.bus;
        @memcpy(bus.iwram[0..code.len], code);
        const system_sp = base + 0x300;
        const irq_sp = base + 0x400;
        const saved: []const u32 = if (restores_ime)
            &.{ 0xa000_003f, 1, 0xffff_0080, Bus.ie_address, 0x138 }
        else
            &.{ 0xa000_003f, 0xffff_0080, Bus.ie_address, 0x138 };
        bus.writeData(u32, system_sp, Bus.rom_base);
        for (saved, 0..) |word, i| bus.writeData(u32, irq_sp + @as(u32, @intCast(4 * i)), word);
        bus.rtc = .{ .phase = std.math.maxInt(u24) - 4 };
        bus.ime_enabled = !restores_ime;
        machine.cpu.cpsr = 0x4000_005f;
        machine.cpu.registers[2] = 42;
        machine.cpu.registers[Cpu.stack_pointer] = system_sp;
        machine.cpu.banked.irq[0] = irq_sp;
        machine.cpu.spsr[3] = 0x0012_3400;
        machine.cpu.instruction_address = Bus.iwram_base;
        machine.cpu.refillArmPipeline(bus);
        var reference = machine;
        for (0..count) |_| try reference.stepTimed();
        const budget = reference.elapsed_cycles - machine.elapsed_cycles;

        try std.testing.expectEqual(0, run(&machine.cpu, bus, count, budget - 1).steps);
        bus.irq_flags = 1 << 7;
        try std.testing.expectEqual(0, run(&machine.cpu, bus, count, budget).steps);
        bus.irq_flags = 0;
        const batch = run(&machine.cpu, bus, count, budget);
        try std.testing.expectEqual(count, batch.steps);
        try std.testing.expectEqual(budget, batch.cycles);
        bus.advanceWithinDisplayInterval(batch.cycles);
        try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
        try std.testing.expectEqualDeep(reference.bus, machine.bus);
    }
}
