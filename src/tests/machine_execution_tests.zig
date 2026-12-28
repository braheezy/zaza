//! Machine-level execution regression tests using guest instructions and emulated hardware.

const std = @import("std");
const Bus = @import("../core/bus.zig");
const Machine = @import("../core/machine.zig");
const vblank_start = @import("../core/timing.zig").vblank_start;

test "MSR can leave and reenter a register bank without losing its contents" {
    const rom = [_]u8{
        0x00, 0xF0, 0x21, 0xE1, // MSR CPSR_c, r0 (reserved mode)
        0x07, 0xD0, 0xA0, 0xE3, // MOV sp, #7
        0x0D, 0x20, 0xA0, 0xE1, // MOV r2, sp
        0x01, 0xF0, 0x21, 0xE1, // MSR CPSR_c, r1 (back to Supervisor)
    };
    var machine: Machine = undefined;
    machine.initCartridge(&rom);
    machine.cpu.registers[0] = 0x04;
    machine.cpu.registers[1] = 0x13;
    machine.cpu.banked.supervisor[0] = 0x0300_7FE0;
    try machine.stepTimed();
    try std.testing.expectEqual(@as(u32, 0x14), machine.cpu.cpsr);
    for (0..3) |_| try machine.stepTimed();
    try std.testing.expectEqual(@as(u32, 0), machine.cpu.readRegister(2));
    try std.testing.expectEqual(@as(u32, 0x13), machine.cpu.cpsr);
    try std.testing.expectEqual(@as(u32, 0x0300_7FE0), machine.cpu.readRegister(13));
}

test "ARM compare with Rd set to PC restores status and continues sequentially" {
    const rom = [_]u8{
        0x00, 0xF0, 0x5F, 0x01, // CMPEQ with Rd = PC, skipped with Z clear.
        0x00, 0xF0, 0x5F, 0xE1, // CMP with Rd = PC, restores the FIQ SPSR.
        0x08, 0x00, 0xA0, 0xE1, // MOV r0, r8
    };
    var machine: Machine = undefined;
    machine.initCartridge(&rom);
    machine.cpu.cpsr = 0x11;
    machine.cpu.spsr[0] = 0x2000_001F;
    machine.cpu.registers[8] = 32;
    machine.cpu.banked.fiq[0] = 64;

    try machine.stepTimed();
    try std.testing.expectEqual(@as(u32, 0x11), machine.cpu.cpsr);
    try machine.stepTimed();
    try std.testing.expectEqual(@as(u32, 0x2000_001F), machine.cpu.cpsr);
    try std.testing.expectEqual(Bus.rom_base + 8, machine.cpu.instruction_address);
    try machine.stepTimed();
    try std.testing.expectEqual(@as(u32, 32), machine.cpu.readRegister(0));
}

test "ARM word and byte swaps preserve aliased register inputs and charge one internal cycle each" {
    const rom = [_]u8{
        0x90, 0x00, 0x01, 0xE1, // SWP r0, r0, [r1]
        0x92, 0x10, 0x41, 0xE1, // SWPB r1, r2, [r1]
    };
    var machine: Machine = undefined;
    machine.initCartridge(&rom);
    machine.cpu.registers[0] = 0x4433_2211;
    machine.cpu.registers[1] = Bus.iwram_base + 1;
    machine.cpu.registers[2] = 0xAABB_CC99;
    machine.bus.writeData(u32, Bus.iwram_base, 0xDDCC_BBAA);

    try machine.stepTimed();
    try std.testing.expectEqual(@as(u32, 0xAADD_CCBB), machine.cpu.readRegister(0));
    try std.testing.expectEqual(@as(u32, 0x4433_2211), machine.bus.readData(u32, Bus.iwram_base));
    try machine.stepTimed();
    try std.testing.expectEqual(@as(u32, 0x22), machine.cpu.readRegister(1));
    try std.testing.expectEqual(@as(u32, 0x4433_9911), machine.bus.readData(u32, Bus.iwram_base));
    try std.testing.expectEqual(@as(u64, 2), machine.cpu.internal_cycles);
}

test "ARM reads from unused memory take their lanes from the lookahead opcode" {
    const rom = [_]u8{
        0x00, 0x00, 0x91, 0xE5, // LDR r0, [r1]
        0x01, 0x20, 0xD1, 0xE5, // LDRB r2, [r1, #1]
        0x00, 0xFF, 0x2F, 0xE1, // First read sees this word.
        0x11, 0x22, 0x33, 0x44, // Second read sees byte lane 1 of this word.
    };
    var machine: Machine = undefined;
    machine.initCartridge(&rom);
    machine.cpu.registers[1] = 0x8000_0000;
    try machine.stepTimed();
    try std.testing.expectEqual(@as(u32, 0xE12F_FF00), machine.cpu.readRegister(0));
    try machine.stepTimed();
    try std.testing.expectEqual(@as(u32, 0x22), machine.cpu.readRegister(2));
}

test "timed cartridge branch loop raises VBlank IF even with IRQ delivery masked" {
    const rom = [_]u8{
        0xFE, 0xFF, 0xFF, 0xEA, // B to self (20 cycles per iteration).
        0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00,
    };
    var machine: Machine = undefined;
    machine.initCartridge(&rom);
    // Seed hardware state directly so inspection does not interrupt the Game Pak burst.
    machine.bus.dispstat |= 1 << 3;
    for (0..vblank_start / 20 - 1) |_| try machine.stepTimed();
    try std.testing.expectEqual(@as(u64, vblank_start - 20), machine.elapsed_cycles);
    try std.testing.expectEqual(@as(u16, 0), machine.bus.irq_flags);
    try machine.stepTimed();
    try std.testing.expectEqual(@as(u64, vblank_start), machine.elapsed_cycles);
    try std.testing.expectEqual(@as(u16, 9), machine.bus.dispstat);
    // VBlank becomes visible two clocks before its IF bit.
    try std.testing.expectEqual(@as(u16, 0), machine.bus.irq_flags);
    try machine.stepTimed();
    try std.testing.expectEqual(@as(u16, 1), machine.bus.irq_flags);
    try std.testing.expect(!machine.bus.irqLine());

    machine.bus.writeData(u16, Bus.if_address, 1);
    try machine.stepTimed();
    try std.testing.expectEqual(@as(u16, 0), machine.bus.irq_flags);
}

test "IWRAM ARM shifts and multiplies preserve register banks, PC operands and internal cycles" {
    const words = [_]u32{
        0xE28D_8001, // ADD r8, sp, #1
        0xE1B0_911F, // MOVS r9, pc, LSL r1 (sees PC + 12)
        0xE002_0192, // MUL r2, r2, r1 (aliased destination)
        0x1008_029D, // MULNE r8, sp, r2 (banked registers, variable cycles)
        0x1022_2192, // MLANE r2, r2, r1, r2 (aliased sources and accumulator)
        0x0022_2192, // MLAEQ skips when Z is clear.
        0xE004_029F, // MUL r4, pc, r2 (also sees PC + 12)
        0xE0F7_6294, // SMLALS r6, r7, r4, r2
        0xE089_A008, // ADD r10, r9, r8
        0xE1A0_CD12, // MOV r12, r2, LSL sp (banked shift count in IRQ and FIQ)
        0xE15C_0002, // CMP r12, r2 (shared r12 in IRQ, banked in FIQ)
        0xE28D_E003, // ADD lr, sp, #3
        0xE28E_D005, // ADD sp, lr, #5
    };
    for ([_]u32{ 0x10, 0x1F, 0x12, 0x11 }) |mode| {
        var batched: Machine = undefined;
        batched.initCartridge(&.{});
        batched.cpu.cpsr = mode;
        batched.cpu.registers[13] = 8;
        batched.cpu.banked.irq[0] = 20;
        batched.cpu.banked.fiq[5] = 32;
        batched.cpu.registers[1] = 1;
        batched.cpu.registers[2] = 0x1234_5678;
        for (words, 0..) |word, i| batched.bus.writeData(u32, Bus.iwram_base + @as(u32, @intCast(i * 4)), word);
        batched.cpu.instruction_address = Bus.iwram_base;
        batched.cpu.refillArmPipeline(&batched.bus);
        var reference = batched;
        const run = batched.cpu.runMappedArm(&batched.bus, batched.bus.codeMapping(.iwram), words.len, 40, false);
        try std.testing.expectEqual(words.len, run.steps);
        for (words) |_| try reference.stepTimed();
        try std.testing.expectEqual(reference.elapsed_cycles, run.cycles);
        try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
        try std.testing.expectEqual(reference.bus.bus_cycles, batched.bus.bus_cycles);
        try std.testing.expectEqual(reference.bus.cpu_internal_cycles, batched.bus.cpu_internal_cycles);
    }
}

test "IWRAM multiply and arithmetic retire the live queue within each budget" {
    const words = [_]u32{
        0xE002_0192, // MUL r2, r2, r1
        0xE082_3063, // ADD r3, r2, r3, RRX
        0xE004_0193, // MUL r4, r3, r1
        0xE3C4_48FF, // BIC r4, r4, #0x00FF0000
        0xE084_7467, // ADD r7, r4, r7, ROR #8
        0xE242_2001, // SUB r2, r2, #1
        0xE282_6004, // ADD r6, r2, #4
        0xE092_9003, // ADDS r9, r2, r3
        0x1084_4006, // ADDNE r4, r4, r6
        0xE28F_2000, // ADD r2, pc, #0
    };
    var initial: Machine = undefined;
    initial.initCartridge(&.{});
    initial.cpu.cpsr = 0x2000_001F; // Carry supplies bit 31 of RRX.
    initial.cpu.registers[1] = 0x10203;
    initial.cpu.registers[2] = 0xFFFF_FFE9;
    initial.cpu.registers[3] = 0x789A_BCDE;
    initial.cpu.registers[7] = 0xFFFF_FF01;
    // The third instruction is fetched across the physical IWRAM mirror.
    const start = Bus.iwram_base + @as(u32, initial.bus.iwram.len) - 8;
    for (words, 0..) |word, i| initial.bus.writeData(u32, start + @as(u32, @intCast(4 * i)), word);
    initial.cpu.instruction_address = start;
    initial.cpu.refillArmPipeline(&initial.bus);
    initial.bus.writeData(u32, start + 4, 0xE3A0_3001); // Already prefetched.

    for (1..24) |budget| {
        for (1..words.len + 1) |limit| {
            var batched = initial;
            var reference = initial;
            const run = batched.cpu.runMappedArm(&batched.bus, batched.bus.codeMapping(.iwram), limit, budget, false);
            try std.testing.expect(run.steps <= limit and run.cycles <= budget);
            if (budget == 23) try std.testing.expectEqual(limit, run.steps);
            for (0..run.steps) |_| try reference.stepTimed();
            try std.testing.expectEqual(reference.elapsed_cycles, run.cycles);
            try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
            try std.testing.expectEqual(reference.bus.bus_cycles, batched.bus.bus_cycles);
            try std.testing.expectEqual(reference.bus.cpu_internal_cycles, batched.bus.cpu_internal_cycles);
            try std.testing.expectEqual(reference.bus.prefetch_word, batched.bus.prefetch_word);
        }
    }
}

test "IWRAM signed work RAM loads commit writeback only when the read fits" {
    for ([_]u32{ Bus.ewram_base, Bus.iwram_base + 0x100 }) |base| {
        var initial: Machine = undefined;
        initial.initCartridge(&.{});
        initial.cpu.registers[3] = base;
        initial.cpu.registers[4] = 1;
        initial.bus.writeData(u8, base + 1, 0x80);
        initial.bus.writeData(u32, Bus.iwram_base, 0xE1B3_20D4); // LDRSB r2, [r3, r4]!
        initial.cpu.instruction_address = Bus.iwram_base;
        initial.cpu.refillArmPipeline(&initial.bus);
        var reference = initial;
        try reference.stepTimed();
        try std.testing.expectEqual(@as(u32, 0xFFFF_FF80), reference.cpu.registers[2]);
        try std.testing.expectEqual(base + 1, reference.cpu.registers[3]);
        for (0..2) |short| {
            var batched = initial;
            const run = batched.cpu.runMappedArm(&batched.bus, batched.bus.codeMapping(.iwram), 1, reference.elapsed_cycles - short, false);
            const expected = if (short == 0) &reference else &initial;
            try std.testing.expectEqual(@as(usize, 1) - short, run.steps);
            try std.testing.expectEqualDeep(expected.cpu, batched.cpu);
            try std.testing.expectEqual(expected.bus.bus_cycles, batched.bus.bus_cycles);
            try std.testing.expectEqual(expected.bus.iwram_data_cycles, batched.bus.iwram_data_cycles);
        }
    }
}

test "contiguous ARM register transfers match individual bus beats" {
    var rom: [0x20040]u8 = undefined;
    var random = std.Random.DefaultPrng.init(821);
    random.random().bytes(&rom);
    for ([_]u32{ Bus.ewram_base, Bus.iwram_base + 64, Bus.palette_base + 5, Bus.oam_base + 1020, Bus.vram_base + 0x17FFC, Bus.rom_base + 2, Bus.rom_base + 0x1FFFC }) |address| {
        for ([_]bool{ false, true }) |load| {
            var actual: Machine = undefined;
            actual.initCartridge(&rom);
            const bus = &actual.bus;
            const code = Bus.iwram_base;
            // STMIA/LDMIA r0!, {r2-r9}, as used by software block copies.
            bus.writeData(u32, code, if (load) 0xE8B0_03FC else 0xE8A0_03FC);
            actual.cpu.instruction_address = code;
            actual.cpu.refillArmPipeline(bus);
            actual.cpu.registers[0] = address;
            for (2..10) |r| actual.cpu.registers[r] = random.random().int(u32);
            random.random().bytes(&bus.palette);
            random.random().bytes(&bus.oam);
            random.random().bytes(&bus.vram);
            bus.waitcnt = 0x45B7;
            var reference = actual;
            // An arbitration point beyond the end of this instruction selects per-beat accesses.
            reference.bus.immediate_dma_at = std.math.maxInt(u64);
            try reference.cpu.step(&reference.bus);
            try actual.cpu.step(bus);
            reference.bus.immediate_dma_at = null;
            try std.testing.expectEqualDeep(reference.cpu, actual.cpu);
            try std.testing.expectEqualDeep(reference.bus, bus.*);
        }
    }
}

test "sparse ARM stack transfers preserve banked registers and mirrored IWRAM timing" {
    var random = std.Random.DefaultPrng.init(740);
    for ([_]u32{ 0xe92d_5109, 0xe8bd_5109 }) |instruction| { // r0, r3, r8, r12, lr
        for ([_]u32{ 0x0300_0121, 0x0300_8003, 0x0300_fffd }) |stack| {
            for ([_]u32{ 0x12, 0x11, 0x1f }) |mode| {
                var actual: Machine = undefined;
                var rom: [12]u8 = @splat(0);
                std.mem.writeInt(u32, rom[0..4], instruction, .little);
                actual.initCartridge(&rom);
                random.random().bytes(&actual.bus.iwram);
                actual.cpu.cpsr = mode;
                for ([_]u4{ 0, 3, 8, 12, 14 }) |reg|
                    actual.cpu.writeGeneralRegister(reg, random.random().int(u32));
                actual.cpu.writeGeneralRegister(13, stack);
                var reference = actual;
                reference.bus.immediate_dma_at = std.math.maxInt(u64);
                try reference.cpu.step(&reference.bus);
                try actual.cpu.step(&actual.bus);
                reference.bus.immediate_dma_at = null;
                try std.testing.expectEqualDeep(reference.cpu, actual.cpu);
                try std.testing.expectEqualDeep(reference.bus, actual.bus);
            }
        }
    }
}

test "mapped ARM round trip redirects registers only when the refill fits" {
    for ([_]u32{ 0x112f_ff10, 0x11a0_f000 }) |word| { // BXNE r0, MOVNE pc, r0
        var initial: Machine = undefined;
        initial.initCartridge(&.{});
        const start = Bus.iwram_base;
        const stub = Bus.vram_base + 0x200;
        initial.bus.writeData(u32, start, word);
        initial.bus.writeData(u32, stub, 0xe1a0_f001); // MOV pc, r1
        initial.cpu.registers[0] = stub;
        initial.cpu.registers[1] = start;
        initial.cpu.instruction_address = start;
        initial.cpu.refillArmPipeline(&initial.bus);
        for (0..17) |budget| {
            var batched = initial;
            var reference = initial;
            const cost = batched.cpu.tryMappedArmRedirect(&batched.bus, batched.bus.codeMapping(.iwram), budget, .either);
            try std.testing.expectEqual(budget >= 5, cost != null);
            const cycles = cost orelse 0;
            if (cost != null) try reference.stepTimed();
            try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
            try std.testing.expectEqual(reference.elapsed_cycles, cycles);
            try std.testing.expectEqual(reference.bus.bus_cycles, batched.bus.bus_cycles);
            try std.testing.expectEqual(reference.bus.prefetch_word, batched.bus.prefetch_word);
        }
        if (word == 0x112f_ff10) {
            var thumb = initial;
            thumb.cpu.registers[0] = stub | 1;
            const before = thumb;
            try std.testing.expect(thumb.cpu.tryMappedArmRedirect(&thumb.bus, thumb.bus.codeMapping(.iwram), 40, .either) == null);
            try std.testing.expectEqualDeep(before.cpu, thumb.cpu);
            try std.testing.expectEqualDeep(before.bus, thumb.bus);
        }
        for ([_]u32{ stub, Bus.vram_base + 0x17ffc, Bus.vram_base + 0x18000 }) |target| {
            var declined = initial;
            declined.cpu.registers[0] = target;
            if (target == stub) declined.cpu.cpsr |= 1 << 30; // NE fails.
            const reference = declined;
            const cost = declined.cpu.tryMappedArmRedirect(&declined.bus, declined.bus.codeMapping(.iwram), 40, .either);
            try std.testing.expect(cost == null);
            try std.testing.expectEqualDeep(reference.cpu, declined.cpu);
            try std.testing.expectEqualDeep(reference.bus, declined.bus);
        }
    }
}

test "IWRAM BX refills an ARM target and hands a Thumb target to timed stepping" {
    var machine: Machine = undefined;
    machine.initCartridge(&.{});
    const code = Bus.iwram_base;
    machine.bus.writeData(u32, code, 0xE12F_FF10); // BX r0
    machine.bus.writeData(u32, code + 8, 0xE12F_FF11); // BX r1
    machine.cpu.instruction_address = code;
    machine.cpu.refillArmPipeline(&machine.bus);
    machine.cpu.registers[0] = code + 10;
    machine.cpu.registers[1] = code + 17;
    var reference = machine;
    const short = machine.cpu.runMappedArm(&machine.bus, machine.bus.codeMapping(.iwram), 1, 2, false);
    try std.testing.expectEqual(@as(usize, 0), short.steps);
    const branch = machine.cpu.runMappedArm(&machine.bus, machine.bus.codeMapping(.iwram), 2, 12, false);
    try std.testing.expectEqual(@as(usize, 1), branch.steps);
    try std.testing.expectEqual(@as(u64, 3), branch.cycles);
    try reference.stepTimed();
    try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
    try std.testing.expectEqual(code + 8, machine.cpu.instruction_address);
}
