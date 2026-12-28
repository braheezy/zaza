//! Execute the BIOS software-interrupt wrapper around a Thumb cartridge call.
const std = @import("std");
const Bus = @import("bus.zig");
const Cpu = @import("cpu.zig");
const timing = @import("timing.zig");

pub const vector = 0x08;
pub const entry = 0x140;
pub const exit = 0x170;
const status_fields = 0xff00_00ff;

const prologue = encode(&.{
    0xe92d_5800, // PUSH {r11,r12,lr}
    0xe55e_c002, // LDRB r12,[lr,#-2]
    0xe08f_b08c, // ADD r11,pc,r12,LSL #1
    0xe1db_c6b8, // LDRH r12,[r11,#0x68]
    0xe14f_b000, // MRS r11,SPSR
    0xe92d_0800, // PUSH {r11}
    0xe20b_b0c0, // AND r11,r11,#0xc0
    0xe38b_b01f, // ORR r11,r11,#0x1f
    0xe129_f00b, // MSR CPSR_fc,r11
    0xe92d_4004, // PUSH {r2,lr}
    0xe1a0_e00f, // MOV lr,pc
    0xe12f_ff1c, // BX r12
});
const epilogue = encode(&.{
    0xe8bd_4004, // POP {r2,lr}
    0xe3a0_c0d3, // MOV r12,#0xd3
    0xe129_f00c, // MSR CPSR_fc,r12
    0xe8bd_0800, // POP {r11}
    0xe169_f00b, // MSR SPSR_fc,r11
    0xe8bd_5800, // POP {r11,r12,lr}
    0xe1b0_f00e, // MOVS pc,lr
});

fn encode(comptime words: []const u32) [words.len * 4]u8 {
    var bytes: [words.len * 4]u8 = undefined;
    for (words, 0..) |instruction, i|
        std.mem.writeInt(u32, bytes[i * 4 ..][0..4], instruction, .little);
    return bytes;
}

pub noinline fn run(cpu: *Cpu, bus: *Bus, limit: usize, budget: u64) Cpu.InstructionRun {
    if (bus.dma_active or bus.immediate_dma_at != null or bus.observed_read != null or
        bus.irqLine() or bus.matrix != null) return .{};
    const bios = bus.bios orelse return .{};
    const queue = cpu.pipeline orelse return .{};
    const pc = cpu.instruction_address;
    if (pc == exit) {
        if (cpu.mode() != .system or !matches(bios, exit, queue, &epilogue)) return .{};
        return restore(cpu, bus, bios, limit, budget);
    }
    if (cpu.mode() != .supervisor) return .{};
    if (pc == vector) {
        if (queue[0] != 0xea00_004c or !std.mem.eql(u8, bios[entry..][0..prologue.len], &prologue))
            return .{};
    } else if (pc != entry or !matches(bios, entry, queue, &prologue)) return .{};
    return dispatch(cpu, bus, bios, limit, budget, pc == vector);
}

fn matches(bios: *const [Bus.bios_size_bytes]u8, pc: u32, queue: [2]u32, encoded: []const u8) bool {
    return queue[0] == word(encoded, 0) and queue[1] == word(encoded, 1) and
        std.mem.eql(u8, bios[pc + 8 ..][0 .. encoded.len - 8], encoded[8..]);
}

fn dispatch(
    cpu: *Cpu,
    bus: *Bus,
    bios: *const [Bus.bios_size_bytes]u8,
    limit: usize,
    budget: u64,
    from_vector: bool,
) Cpu.InstructionRun {
    const steps = prologue.len / 4 + @as(usize, @intFromBool(from_vector));
    if (limit < steps) return .{};
    const saved_status = cpu.readSpsr();
    if (!returnsToThumb(saved_status)) return .{};
    const link = cpu.banked.supervisor[1];
    const address = link -% 2;
    const rom_offset = romThumbOffset(bus, address) orelse return .{};
    if (bus.rom[rom_offset + 1] != 0xdf or bus.gpioRegister(address)) return .{};
    const handler_offset = 0x1b8 + 2 * @as(u32, bus.rom[rom_offset]);
    const handler = std.mem.readInt(u16, bios[handler_offset..][0..2], .little);
    const thumb = handler & 1 != 0;
    const target: u32 = handler & ~@as(u32, if (thumb) 1 else 3);
    if (target > bios.len - 8) return .{};

    const supervisor = stack(bus, cpu.banked.supervisor[0] -% 16, 4) orelse return .{};
    const system = stack(bus, cpu.registers[13] -% 8, 2) orelse return .{};
    const cartridge = timing.gamePakAccessCycles(u8, .nonsequential, bus.waitcnt, @truncate(address >> 25));
    const internal = 2;
    // The vector branch and handler exchange each refill two instructions.
    const fetches = steps + 2 * @as(u64, @intFromBool(from_vector)) + 2;
    const cycles = fetches + supervisor.cycles + system.cycles + cartridge + 1 + internal;
    if (cycles > budget) return .{};

    writeWord(supervisor.bytes, 1, cpu.registers[11]);
    writeWord(supervisor.bytes, 2, cpu.registers[12]);
    writeWord(supervisor.bytes, 3, link);
    writeWord(supervisor.bytes, 0, saved_status);
    writeWord(system.bytes, 0, cpu.registers[2]);
    writeWord(system.bytes, 1, cpu.registers[14]);
    const control = saved_status & 0xc0 | 0x1f;
    cpu.registers[11] = control;
    cpu.registers[12] = handler;
    cpu.registers[13] -%= 8;
    cpu.registers[14] = exit;
    cpu.banked.supervisor[0] -%= 16;
    cpu.cpsr = (cpu.cpsr & ~@as(u32, status_fields)) | control |
        (@as(u32, @intFromBool(thumb)) << 5);
    cpu.instruction_address = target;
    cpu.internal_cycles += internal;
    bus.iwram_data_cycles += @as(u64, supervisor.iwram_cycles) + system.iwram_cycles;
    if (supervisor.iwram_cycles != 0) bus.iwram_bus_word = saved_status;
    if (system.iwram_cycles != 0) bus.iwram_bus_word = word(system.bytes, 1);
    bus.finishRamCodeRun(cycles - internal - 2, internal, 0);
    if (thumb) cpu.refillThumbPipeline(bus) else cpu.refillArmPipeline(bus);
    return .{ .steps = steps, .cycles = cycles };
}

fn restore(
    cpu: *Cpu,
    bus: *Bus,
    bios: *const [Bus.bios_size_bytes]u8,
    limit: usize,
    budget: u64,
) Cpu.InstructionRun {
    const steps = epilogue.len / 4;
    if (limit < steps) return .{};
    const supervisor = stack(bus, cpu.banked.supervisor[0], 4) orelse return .{};
    const system = stack(bus, cpu.registers[13], 2) orelse return .{};
    const status = (cpu.spsr[1] & ~@as(u32, status_fields)) |
        (word(supervisor.bytes, 0) & status_fields);
    if (!returnsToThumb(status)) return .{};
    const link = word(supervisor.bytes, 3);
    const target = link & ~@as(u32, 1);
    _ = romThumbOffset(bus, target) orelse return .{};
    if (target & 0x1_ffff == 0x1_fffe) return .{};

    const window: u2 = @truncate(target >> 25);
    const refill = timing.gamePakAccessCycles(u32, .nonsequential, bus.waitcnt, window);
    const internal = 3;
    const cycles = steps + @as(u64, supervisor.cycles) + system.cycles + refill + internal;
    if (cycles > budget) return .{};

    cpu.registers[2] = word(system.bytes, 0);
    cpu.registers[11] = word(supervisor.bytes, 1);
    cpu.registers[12] = word(supervisor.bytes, 2);
    cpu.registers[13] +%= 8;
    cpu.registers[14] = word(system.bytes, 1);
    cpu.banked.supervisor[0] +%= 16;
    cpu.banked.supervisor[1] = link;
    cpu.spsr[1] = status;
    cpu.cpsr = status | 0x10;
    cpu.instruction_address = target;
    cpu.internal_cycles += internal;
    bus.iwram_data_cycles += @as(u64, supervisor.iwram_cycles) + system.iwram_cycles;
    if (system.iwram_cycles != 0) bus.iwram_bus_word = word(system.bytes, 1);
    if (supervisor.iwram_cycles != 0) bus.iwram_bus_word = link;
    bus.finishRamCodeRun(cycles - internal - refill, internal, 0);
    // The exception return fetches one last BIOS word before refilling from ROM.
    bus.bios_fetch_word = word(bios, (exit + epilogue.len + 4) / 4);
    cpu.refillThumbPipeline(bus);
    return .{ .steps = steps, .cycles = cycles };
}

fn returnsToThumb(status: u32) bool {
    const mode = status & 0x1f;
    return status & Cpu.thumb_bit != 0 and (mode == 0x1f or mode == 0x10);
}

fn romThumbOffset(bus: *const Bus, address: u32) ?u32 {
    const offset = address & 0x01ff_ffff;
    if (address < Bus.rom_base or address >= 0x0d00_0000 or address & 1 != 0 or
        offset + 4 > bus.rom.len) return null;
    return offset;
}

fn stack(bus: *Bus, address: u32, words: u8) ?struct {
    bytes: []u8,
    cycles: u8,
    iwram_cycles: u8,
} {
    const region: u8 = @truncate(address >> 24);
    if (address & 3 != 0 or (region != 2 and region != 3)) return null;
    const bytes = bus.ramWordSpan(address, words) orelse return null;
    const cycles = words * timing.ramAccessCycles(u32, region);
    return .{ .bytes = bytes, .cycles = cycles, .iwram_cycles = if (region == 3) cycles else 0 };
}

inline fn word(bytes: []const u8, index: usize) u32 {
    return std.mem.readInt(u32, bytes[index * 4 ..][0..4], .little);
}

inline fn writeWord(bytes: []u8, index: usize, value: u32) void {
    std.mem.writeInt(u32, bytes[index * 4 ..][0..4], value, .little);
}

test "BIOS SWI wrapper preserves both stack banks and cartridge fetch state" {
    const Machine = @import("machine.zig");
    const rom = [_]u8{ 6, 0xdf, 0xfe, 0xe7, 0, 0, 0, 0 };
    for ([_]bool{ false, true }) |thumb_handler| {
        var bios: [Bus.bios_size_bytes]u8 = @embedFile("emibios").*;
        if (thumb_handler) {
            std.mem.writeInt(u16, bios[0x1c4..0x1c6], 0x3001, .little);
            std.mem.writeInt(u16, bios[0x3000..0x3002], 0x4770, .little); // BX lr
        }
        var machine: Machine = undefined;
        machine.initBios(&rom, &bios);
        const bus = &machine.bus;
        const system = if (thumb_handler) Bus.ewram_base else Bus.iwram_base;
        const supervisor = if (thumb_handler) Bus.iwram_base else Bus.ewram_base;
        bus.writeData(u16, Bus.waitcnt_address, if (thumb_handler) 0 else 0x45b7);
        machine.cpu.cpsr = 0xa012_343f;
        machine.cpu.registers[0..3].* = .{ 27, 4, 0x8765_4321 };
        machine.cpu.registers[11..15].* = .{ 0x1122, 0x3344, system + 0x100, Bus.rom_base + 7 };
        machine.cpu.banked.supervisor[0] = supervisor + 0x200;
        machine.cpu.instruction_address = Bus.rom_base;
        machine.cpu.refillThumbPipeline(bus);
        try machine.stepTimed(); // Enter SWI.
        if (thumb_handler) try machine.stepTimed(); // Begin at the wrapper instead of the vector.

        const steps = prologue.len / 4 + @as(usize, @intFromBool(!thumb_handler));
        var scalar = machine;
        for (0..steps) |_| try scalar.stepTimed();
        const budget = scalar.elapsed_cycles - machine.elapsed_cycles;
        try std.testing.expectEqual(0, run(&machine.cpu, bus, steps, budget - 1).steps);
        const dispatched = run(&machine.cpu, bus, steps, budget);
        try std.testing.expectEqual(steps, dispatched.steps);
        try std.testing.expectEqual(budget, dispatched.cycles);
        bus.advanceWithinDisplayInterval(dispatched.cycles);
        try std.testing.expectEqualDeep(scalar.cpu, machine.cpu);
        try std.testing.expectEqualDeep(scalar.bus, machine.bus);

        for (0..128) |_| {
            try scalar.stepTimed();
            if (scalar.cpu.instruction_address == exit) break;
        } else return error.ExpectedBiosReturn;
        machine = scalar;
        for (0..epilogue.len / 4) |_| try scalar.stepTimed();
        const return_budget = scalar.elapsed_cycles - machine.elapsed_cycles;
        try std.testing.expectEqual(0, run(&machine.cpu, bus, epilogue.len / 4 - 1, return_budget).steps);
        try std.testing.expectEqual(0, run(&machine.cpu, bus, epilogue.len / 4, return_budget - 1).steps);
        const returned = run(&machine.cpu, bus, epilogue.len / 4, return_budget);
        try std.testing.expectEqual(epilogue.len / 4, returned.steps);
        try std.testing.expectEqual(return_budget, returned.cycles);
        bus.advanceWithinDisplayInterval(returned.cycles);
        try std.testing.expectEqualDeep(scalar.cpu, machine.cpu);
        try std.testing.expectEqualDeep(scalar.bus, machine.bus);
    }
}
