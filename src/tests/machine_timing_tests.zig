//! Machine-level timing regression tests using guest instructions and emulated hardware.

const std = @import("std");
const Bus = @import("../core/bus.zig");
const Machine = @import("../core/machine.zig");
const Serial = @import("../hardware/serial.zig");

test "timed ROM fetches use WAITCNT even with prefetch enabled" {
    const rom = [_]u8{
        0xFE, 0xFF, 0xFF, 0xEA, // B to self.
        0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00,
    };
    var machine: Machine = undefined;
    machine.initCartridge(&rom);
    try machine.stepTimed();
    try std.testing.expectEqual(@as(u64, 20), machine.elapsed_cycles);

    machine.bus.writeData(u16, Bus.waitcnt_address, 0x0018);
    try machine.stepTimed();
    // The register write breaks the sequence, then the branch breaks it again.
    try std.testing.expectEqual(@as(u64, 20 + 5 + 5 + 4), machine.elapsed_cycles);
    try machine.stepTimed();
    try std.testing.expectEqual(@as(u64, 34 + 4 + 5 + 4), machine.elapsed_cycles);

    machine.bus.writeData(u16, Bus.waitcnt_address, 0x4018);
    try machine.stepTimed();
    try std.testing.expectEqual(@as(u64, 47 + 5 + 5 + 4), machine.elapsed_cycles);
}

test "timed IWRAM store charges one data cycle and breaks the next ROM fetch" {
    const rom = [_]u8{
        0x00, 0x00, 0x81, 0xE5, // STR r0, [r1]
        0x01, 0x20, 0xA0, 0xE3, // MOV r2, #1
        0x02, 0x20, 0xA0, 0xE3, // MOV r2, #2
        0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00,
    };
    var machine: Machine = undefined;
    machine.initCartridge(&rom);
    machine.cpu.registers[0] = 42;
    machine.cpu.registers[1] = Bus.iwram_base;

    try machine.stepTimed();
    try std.testing.expectEqualSlices(u8, &.{ 42, 0, 0, 0 }, machine.bus.iwram[0..4]);
    try std.testing.expectEqual(@as(u64, 0), machine.cpu.internal_cycles);
    try std.testing.expectEqual(@as(u64, 6 + 1), machine.elapsed_cycles);

    try machine.stepTimed();
    try std.testing.expectEqual(@as(u64, 7 + 8), machine.elapsed_cycles);
    try machine.stepTimed();
    try std.testing.expectEqual(@as(u64, 15 + 6), machine.elapsed_cycles);
}

test "timed IWRAM load charges a data cycle and an internal cycle" {
    const rom = [_]u8{
        0x00, 0x00, 0x91, 0xE5, // LDR r0, [r1]
        0x01, 0x20, 0xA0, 0xE3, // MOV r2, #1
        0x02, 0x20, 0xA0, 0xE3, // MOV r2, #2
        0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00,
    };
    var machine: Machine = undefined;
    machine.initCartridge(&rom);
    machine.cpu.registers[1] = Bus.iwram_base;
    // Seed the bytes without issuing a bus transaction before the load.
    std.mem.writeInt(u32, machine.bus.iwram[0..4], 42, .little);

    try machine.stepTimed();
    try std.testing.expectEqual(@as(u32, 42), machine.cpu.registers[0]);
    try std.testing.expectEqual(@as(u64, 1), machine.bus.iwram_data_cycles);
    try std.testing.expectEqual(@as(u64, 1), machine.cpu.internal_cycles);
    try std.testing.expectEqual(@as(u64, 6 + 1 + 1), machine.elapsed_cycles);

    try machine.stepTimed();
    try std.testing.expectEqual(@as(u64, 8 + 8), machine.elapsed_cycles);
    try machine.stepTimed();
    try std.testing.expectEqual(@as(u64, 16 + 6), machine.elapsed_cycles);
}

test "timed Game Pak data load pays the nonsequential data access cost" {
    const rom = [_]u8{ 0x00, 0x00, 0x91, 0xE5, 0, 0, 0, 0, 0, 0, 0, 0 }; // LDR r0, [r1]
    var machine: Machine = undefined;
    machine.initCartridge(&rom);
    machine.cpu.registers[1] = Bus.rom_base;
    try machine.stepTimed();
    try std.testing.expectEqual(@as(u32, 0xE591_0000), machine.cpu.registers[0]);
    try std.testing.expectEqual(@as(u64, 6 + 8 + 1), machine.elapsed_cycles);
}

test "fast boot starts with RCNT in the BIOS serial mode" {
    var machine: Machine = undefined;
    const bios: [Bus.bios_size_bytes]u8 = @splat(0);
    machine.initCartridgeWithBios(&.{}, &bios);
    try @import("std").testing.expectEqual(
        @as(u16, 0x8000),
        machine.bus.readData(u16, Serial.rcnt_address),
    );
}

test "direct cartridge boot exposes the handoff scanline and schedules its HBlank" {
    var machine: Machine = undefined;
    const bios: [Bus.bios_size_bytes]u8 = @splat(0);
    machine.initCartridgeWithBios(&.{}, &bios);
    try std.testing.expectEqual(126, machine.bus.readData(u16, Bus.vcount_address));
    try std.testing.expectEqual(117, machine.next_display_edge - machine.elapsed_cycles);
}

test "cold boot executes BIOS reset code before the cartridge reads POSTFLG and the latch" {
    const rom = [_]u8{
        0x00, 0x20, 0xD1, 0xE5, // LDRB r2, [r1] (POSTFLG)
        0x00, 0x30, 0x94, 0xE5, // LDR r3, [r4] (protected BIOS)
    };
    const bios = comptime blk: {
        var bytes: [Bus.bios_size_bytes]u8 = @splat(0);
        std.mem.writeInt(u32, bytes[0..4], 0xE59F_100C, .little); // LDR r1, [pc, #12]
        std.mem.writeInt(u32, bytes[4..8], 0xE3A0_0001, .little); // MOV r0, #1
        std.mem.writeInt(u32, bytes[8..12], 0xE5C1_0000, .little); // STRB r0, [r1]
        std.mem.writeInt(u32, bytes[12..16], 0xE3A0_0302, .little); // MOV r0, #0x08000000
        std.mem.writeInt(u32, bytes[16..20], 0xE12F_FF10, .little); // BX r0
        std.mem.writeInt(u32, bytes[20..24], 0x0400_0300, .little);
        std.mem.writeInt(u32, bytes[24..28], 0xE1A0_0000, .little); // Last BIOS fetch.
        break :blk bytes;
    };
    var machine: Machine = undefined;
    machine.initBios(&rom, &bios);
    try std.testing.expectEqual(@as(u32, 0), machine.cpu.instruction_address);
    try std.testing.expectEqual(@as(u8, 0), machine.bus.readData(u8, 0x0400_0300));
    for (0..5) |_| try machine.stepTimed();
    try std.testing.expectEqual(Bus.rom_base, machine.cpu.instruction_address);
    try machine.stepTimed();
    try std.testing.expectEqual(@as(u32, 1), machine.cpu.readRegister(2));
    try machine.stepTimed();
    try std.testing.expectEqual(@as(u32, 0xE1A0_0000), machine.cpu.readRegister(3));
}

test "BIOS HALT wakes on a cascaded timer interrupt with IME disabled" {
    const rom = [_]u8{
        0x00, 0x00, 0xC1, 0xE5, // STRB r0, [r1] outside BIOS is ignored.
        0x02, 0x00, 0x00, 0xEF, // SWI
        0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00,
    };
    const bios = comptime blk: {
        var bytes: [Bus.bios_size_bytes]u8 = @splat(0);
        std.mem.writeInt(u32, bytes[8..12], 0xE5C1_0000, .little); // STRB r0, [r1]
        std.mem.writeInt(u32, bytes[12..16], 0xE3A0_202A, .little); // MOV r2, #42
        break :blk bytes;
    };
    var machine: Machine = undefined;
    machine.initCartridgeWithBios(&rom, &bios);
    machine.cpu.registers[1] = Bus.haltcnt_address;

    try machine.stepTimed();
    try std.testing.expectEqual(.running, machine.bus.power_mode);
    try machine.stepTimed();
    try machine.stepTimed();
    try std.testing.expectEqual(.halt, machine.bus.power_mode);

    machine.bus.writeData(u16, Bus.ie_address, 1 << 4);
    machine.bus.requestInterrupt(1); // A pending VBlank cannot wake without IE.
    machine.bus.writeData(u32, 0x0400_0100, 0x0081_FFFF); // Timer 0 ticks every 64 cycles.
    machine.bus.writeData(u32, 0x0400_0104, 0x00C4_FFFE); // Timer 1 overflows on the second cascade tick.
    // Timer 0 samples the free-running divider on successive 64-cycle boundaries.
    const first_tick = (machine.elapsed_cycles / 64 + 1) * 64;
    const bus_cycles = machine.bus.bus_cycles;

    try machine.stepTimed();
    try std.testing.expectEqual(first_tick, machine.elapsed_cycles);
    try std.testing.expect(!machine.bus.hasEnabledInterrupt());
    try machine.stepTimed();
    try std.testing.expectEqual(first_tick + 64, machine.elapsed_cycles);
    try machine.stepTimed();
    try std.testing.expectEqual(first_tick + 65, machine.elapsed_cycles);
    try std.testing.expectEqual(@as(u16, 0x11), machine.bus.irq_flags);
    try std.testing.expectEqual(bus_cycles, machine.bus.bus_cycles);
    try std.testing.expectEqual(@as(u32, 12), machine.cpu.instruction_address);

    try machine.stepTimed();
    try std.testing.expectEqual(first_tick + 66, machine.elapsed_cycles);
    try std.testing.expectEqual(.halt, machine.bus.power_mode);
    try machine.stepTimed();
    try std.testing.expectEqual(first_tick + 67, machine.elapsed_cycles);
    try std.testing.expectEqual(.running, machine.bus.power_mode);
    try std.testing.expectEqual(bus_cycles, machine.bus.bus_cycles);
    try std.testing.expectEqual(@as(u32, 12), machine.cpu.instruction_address);
    try machine.stepTimed();
    try std.testing.expectEqual(@as(u32, 42), machine.cpu.registers[2]);
    try std.testing.expectEqual(@as(u16, 0x11), machine.bus.irq_flags);
}

test "BIOS wide POSTFLG writes preserve the boot flag and enter HALT or STOP" {
    const cases = [_]struct { instruction: u32, value: u32, mode: @FieldType(Bus, "power_mode") }{
        .{ .instruction = 0xE1C100B0, .value = 0, .mode = .halt }, // STRH r0,[r1]
        .{ .instruction = 0xE5810000, .value = 0, .mode = .halt }, // STR r0,[r1]
        .{ .instruction = 0xE1C100B0, .value = 0x8000, .mode = .stop },
        .{ .instruction = 0xE5810000, .value = 0x8000, .mode = .stop },
    };
    for (cases) |case| {
        var bios: [Bus.bios_size_bytes]u8 = @splat(0);
        const words = [_]u32{ 0xE5C12000, case.instruction, 0xE1A00000, 0xE1A00000 };
        for (words, 0..) |word, i| std.mem.writeInt(u32, bios[i * 4 ..][0..4], word, .little);
        var machine: Machine = undefined;
        machine.initBios(std.mem.asBytes(&words), &bios);
        machine.cpu.registers[0] = case.value;
        machine.cpu.registers[1] = 0x0400_0300;
        machine.cpu.registers[2] = 1;
        try machine.stepTimed();
        try std.testing.expect(machine.bus.post_boot);
        try machine.stepTimed();
        try std.testing.expectEqual(case.mode, machine.bus.power_mode);
        try std.testing.expect(machine.bus.post_boot);

        machine.initCartridgeWithBios(std.mem.asBytes(&words), &bios);
        machine.cpu.registers[0] = case.value;
        machine.cpu.registers[1] = 0x0400_0300;
        try machine.stepTimed();
        try machine.stepTimed();
        try std.testing.expectEqual(.running, machine.bus.power_mode);
        try std.testing.expect(machine.bus.post_boot);
    }
}

test "HALT entry and wake both consume a clock with an already enabled interrupt" {
    const words = [_]u32{
        0xE5C10000, // STRB r0,[r1]
        0xE3A0202A, // MOV r2,#42
        0xE1A00000,
        0xE1A00000,
    };
    var bios: [Bus.bios_size_bytes]u8 = @splat(0);
    @memcpy(bios[0..@sizeOf(@TypeOf(words))], std.mem.asBytes(&words));
    var machine: Machine = undefined;
    machine.initBios(&.{}, &bios);
    machine.cpu.registers[1] = Bus.haltcnt_address;
    machine.bus.irq_enable = 1;
    machine.bus.requestInterrupt(1);
    try machine.stepTimed();
    try std.testing.expectEqual(.halt, machine.bus.power_mode);
    try std.testing.expectEqual(@as(u64, 3), machine.elapsed_cycles);
    try machine.stepTimed();
    try std.testing.expectEqual(.running, machine.bus.power_mode);
    try std.testing.expectEqual(@as(u64, 4), machine.elapsed_cycles);
    try machine.stepTimed();
    try std.testing.expectEqual(@as(u32, 42), machine.cpu.registers[2]);
    try std.testing.expectEqual(@as(u64, 5), machine.elapsed_cycles);
}

test "Machine takes a pending IRQ at a Thumb instruction boundary" {
    const rom = [_]u8{
        0x10, 0xFF, 0x2F, 0xE1, // BX r0
        0x2A, 0x21, 0x00, 0x00, // MOV r1, #42, then Thumb lookahead.
        0x00, 0x00, 0x00, 0x00, // ARM lookahead.
    };
    const bios = comptime blk: {
        var bytes: [Bus.bios_size_bytes]u8 = @splat(0);
        std.mem.writeInt(u32, bytes[0x18..0x1C], 0xE1A0_0000, .little);
        std.mem.writeInt(u32, bytes[0x1C..0x20], 0xE1A0_1001, .little);
        break :blk bytes;
    };
    var machine: Machine = undefined;
    machine.initCartridge(&rom);
    machine.cpu.registers[0] = Bus.rom_base + 5;
    machine.bus.requestInterrupt(1);
    machine.bus.writeData(u16, Bus.ie_address, 1);
    machine.bus.writeData(u16, Bus.ime_address, 1);

    // The initial CPU IRQ mask lets BX execute despite the asserted line.
    try machine.step();
    try std.testing.expectEqual(Bus.rom_base + 4, machine.cpu.instruction_address);
    machine.cpu.cpsr &= ~@as(u32, 1 << 7);
    const interrupted_status = machine.cpu.cpsr;
    try std.testing.expectError(error.IrqNeedsBios, machine.step());
    try std.testing.expectEqual(interrupted_status, machine.cpu.cpsr);

    machine.bus.bios = &bios;
    try machine.step();
    try std.testing.expectEqual(@as(u32, 0), machine.cpu.registers[1]);
    try std.testing.expectEqual(@as(u32, 0x18), machine.cpu.instruction_address);
    try std.testing.expectEqual(@as(u32, 0xD2), machine.cpu.cpsr);
    try std.testing.expectEqual(interrupted_status, machine.cpu.spsr[3]);
    try std.testing.expectEqual(Bus.rom_base + 8, machine.cpu.banked.irq[1]);
    try std.testing.expectEqual([2]u32{ 0xE1A0_0000, 0xE1A0_1001 }, machine.cpu.pipeline.?);
    try std.testing.expect(machine.bus.irqLine());
}
