//! Batch a straight-line VCOUNT-indexed scroll update and BIOS IRQ flag write.
const std = @import("std");
const Bus = @import("bus.zig");
const Cpu = @import("cpu.zig");
const timing = @import("timing.zig");

const instructions = [_]u32{
    0xe1d0_20b6, // LDRH r2, [r0, #6] (VCOUNT).
    0xe59f_3028, // LDR r3, [pc, #40] (table base).
    0xe3a0_1fce, // MOV r1, #824.
    0xe083_3082, // ADD r3, r3, r2, LSL #1.
    0xe281_1002, // ADD r1, r1, #2.
    0xe193_20b1, // LDRH r2, [r3, r1].
    0xe3a0_1403, // MOV r1, #0x03000000.
    0xe1c0_21b0, // STRH r2, [r0, #16] (BG0HOFS).
    0xe281_1c7f, // ADD r1, r1, #0x7f00.
    0xe1d1_3fb8, // LDRH r3, [r1, #248] (BIOS IRQ flags).
    0xe383_3002, // ORR r3, r3, #2.
    0xe1c1_3fb8, // STRH r3, [r1, #248].
};

pub noinline fn run(cpu: *Cpu, bus: *Bus, limit: usize, budget: u64) Cpu.InstructionRun {
    const size: u32 = instructions.len * 4;
    const pair = cpu.pipeline orelse return .{};
    if (limit < instructions.len or budget < size or cpu.registers[0] != Bus.dispcnt_address or
        pair[0] != instructions[0] or pair[1] != instructions[1] or
        bus.matrix != null or bus.immediate_dma_at != null or bus.dma_active or
        bus.rtc != null or bus.observed_read != null) return .{};

    const pc = cpu.instruction_address;
    const offset = pc & 0x01ff_ffff;
    // Leave boundary fetches to the ordinary runner. The literal is the second lookahead.
    if (offset + size + 8 > bus.rom.len or pc & 0x1ffff >= 0x20000 - size - 4 or
        bus.gpioRegister(pc + size + 4)) return .{};
    const code = bus.rom[offset..][0 .. size + 8];
    const encoded = comptime blk: {
        var bytes: [size]u8 = undefined;
        for (instructions, 0..) |word, i| {
            std.mem.writeInt(u32, bytes[i * 4 ..][0..4], word, .little);
        }
        break :blk bytes;
    };
    if (!std.mem.eql(u8, code[8..size], encoded[8..])) return .{};

    const literal = std.mem.readInt(u32, code[size + 4 ..][0..4], .little);
    const table_address = literal +% (2 * @as(u32, bus.vcount) + 826);
    if (table_address & 1 != 0) return .{};
    const table = bus.workRamBytes(u16, table_address) orelse return .{};
    const table_region: u8 = @truncate(table_address >> 24);
    const table_cycles = timing.ramAccessCycles(u16, table_region);
    const window: u2 = @truncate(pc >> 25);
    const first = timing.gamePakAccessCycles(u32, .nonsequential, bus.waitcnt, window);
    const sequential = timing.gamePakAccessCycles(u32, .sequential, bus.waitcnt, window);
    var fifo = bus.cartridge_prefetch;
    var literal_cycles: u64 = first;
    var fetch: u64 = 0;
    if (bus.prefetchEnabled()) {
        const internal_and_data = [_]u8{ 2, 0, 0, 0, 0, table_cycles + 1, 0, 1, 0, 2, 0, 1 };
        var nonsequential = bus.next_fetch_nonsequential;
        for (internal_and_data, 0..) |cycles, index| {
            const miss = if (nonsequential) first else sequential;
            const address = pc + 8 + @as(u32, @intCast(index * 4));
            fetch += fifo.fetch(u32, address, .sequential, miss, sequential / 2, first, nonsequential);
            if (index == 1) literal_cycles += fifo.stop();
            fifo.advance(cycles);
            nonsequential = cycles != 0 or index == 1;
        }
    } else {
        const first_fetch = if (bus.next_fetch_nonsequential) first else sequential;
        // Five of the remaining fetches follow data accesses.
        fetch = @as(u64, first_fetch) + 5 * @as(u64, first) + 6 * @as(u64, sequential);
    }
    // VCOUNT, the ROM literal, the scroll entry and the IRQ flags are loads.
    const internal = 4;
    const cycles = fetch + literal_cycles + table_cycles + 4 + internal;
    if (cycles > budget) return .{};

    const scroll = std.mem.readInt(u16, table, .little);
    const flags = bus.iwram[0x7ff8..][0..2];
    const updated_flags = std.mem.readInt(u16, flags, .little) | 2;
    bus.display_registers.write(Bus.dispcnt_address + 16, scroll);
    std.mem.writeInt(u16, flags, updated_flags, .little);
    cpu.registers[1..4].* = .{ Bus.iwram_base + 0x7f00, scroll, updated_flags };
    cpu.instruction_address = pc + size;
    cpu.pipeline = .{
        std.mem.readInt(u32, code[size..][0..4], .little),
        literal,
    };
    cpu.internal_cycles += internal;
    bus.bus_cycles += cycles - internal;
    bus.cpu_internal_cycles += internal;
    bus.rom_fetch_cycles += fetch;
    bus.iwram_data_cycles += 2 + @as(u64, @intFromBool(table_region == 3));
    if (table_region == 3) bus.noteIwramAccess(u16, table_address, scroll);
    bus.noteIwramAccess(u16, Bus.iwram_base + 0x7ff8, updated_flags);
    bus.cartridge_prefetch = fifo;
    bus.next_fetch_nonsequential = true;
    bus.next_rom_data_address = null;
    bus.prefetch_word = literal;
    bus.dma_bus_word = null;
    return .{ .steps = instructions.len, .cycles = cycles };
}

test "ARM scroll batch matches timed execution for live values and wait states" {
    const Machine = @import("machine.zig");
    const count = instructions.len;
    var rom: [(count + 2) * 4]u8 = @splat(0);
    for (instructions, 0..) |word, index| {
        std.mem.writeInt(u32, rom[index * 4 ..][0..4], word, .little);
    }
    std.mem.writeInt(u32, rom[count * 4 ..][0..4], 0xe12f_ff1e, .little);

    const waits = [_]u16{ 0, 0x001c, 0x4000, 0x401c };
    for (waits, 0..) |waitcnt, index| {
        const table = if (index % 2 == 0) Bus.ewram_base else Bus.iwram_base;
        std.mem.writeInt(u32, rom[(count + 1) * 4 ..][0..4], table, .little);
        var batch: Machine = undefined;
        batch.initCartridge(&rom);
        batch.cpu.registers[0] = Bus.dispcnt_address;
        batch.bus.writeData(u16, Bus.waitcnt_address, waitcnt);
        batch.bus.advanceDevices(0, 63 * timing.cycles_per_line);
        batch.elapsed_cycles = batch.bus.display_phase;
        batch.next_display_edge = batch.elapsed_cycles + timing.hblank_start;
        const table_entry = batch.bus.workRamBytes(u16, table + 826 + 2 * 63).?;
        std.mem.writeInt(u16, table_entry, 0x3210, .little);
        std.mem.writeInt(u16, batch.bus.iwram[0x7ff8..][0..2], 0xab01, .little);
        var reference = batch;
        for (0..count) |_| try reference.stepTimed();
        const exact = reference.elapsed_cycles - batch.elapsed_cycles;
        try std.testing.expectEqual(0, run(&batch.cpu, &batch.bus, count - 1, exact).steps);
        try std.testing.expectEqual(0, run(&batch.cpu, &batch.bus, count, exact - 1).steps);
        const changed = rom[12];
        rom[12] ^= 1;
        try std.testing.expectEqual(0, run(&batch.cpu, &batch.bus, count, exact).steps);
        rom[12] = changed;
        const span = run(&batch.cpu, &batch.bus, count, exact);
        try std.testing.expectEqual(count, span.steps);
        try std.testing.expectEqual(exact, span.cycles);
        batch.bus.advanceWithinDisplayInterval(span.cycles);
        try std.testing.expectEqualDeep(reference.cpu, batch.cpu);
        try std.testing.expectEqualDeep(reference.bus, batch.bus);
    }
}
