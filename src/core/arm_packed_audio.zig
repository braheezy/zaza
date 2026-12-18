//! Mix interpolated samples into a rotating word in the ARM work RAM runner.
const std = @import("std");
const Bus = @import("bus.zig");
const Cpu = @import("cpu.zig");
const timing = @import("timing.zig");

const words = [_]u32{
    0xe009_019e, // MUL r9, lr, r1.
    0xe080_9bc9, // ADD r9, r0, r9, ASR #23.
    0xe00c_099a, // MUL r12, r10, r9.
    0xe3cc_c8ff, // BIC r12, r12, #0xff0000.
    0xe08c_6466, // ADD r6, r12, r6, ROR #8.
    0xe08e_e004, // ADD lr, lr, r4.
    0xe1b0_9bae, // LSRS r9, lr, #23.
    0x0a00_0007, // BEQ to the output advance.
    0xe3ce_e5fe, // BIC lr, lr, #0x3f800000.
    0xe052_2009, // SUBS r2, r2, r9.
    0xdaff_ffd4, // BLE to the sample boundary handler.
    0xe259_9001, // SUBS r9, r9, #1.
    0x0080_0001, // ADDEQ r0, r0, r1.
    0x11b3_00d9, // LDRSBNE r0, [r3, r9]!
    0xe1f3_10d1, // LDRSB r1, [r3, #1]!
    0xe041_1000, // SUB r1, r1, r0.
    0xe295_5101, // ADDS r5, r5, #0x40000000.
    0x3aff_ffed, // BLO to the first multiply.
};
pub const entry = words[0];
pub const backedge = words[words.len - 1];
// Stereo inserts a second gain and rotate, shifting both backward branches.
const stereo_words = words[0..5].* ++ [_]u32{
    0xe00c_099b, // MUL r12, r11, r9.
    0xe3cc_c8ff,
    0xe08c_7467, // ADD r7, r12, r7, ROR #8.
} ++ words[5..10].* ++ [_]u32{0xdaff_ffce} ++ words[11..17].* ++ [_]u32{0x3aff_ffea};

fn encode(comptime instructions: []const u32) [instructions.len * 4]u8 {
    var bytes: [instructions.len * 4]u8 = undefined;
    for (instructions, 0..) |word, index| std.mem.writeInt(u32, bytes[index * 4 ..][0..4], word, .little);
    return bytes;
}

const mono = encode(&words);
const stereo = encode(&stereo_words);

pub inline fn starts(queue: [2]u32) bool {
    return queue[0] == words[0] and queue[1] == words[1];
}

pub noinline fn mix(
    comptime region: Bus.CodeRegion,
    cpu: *Cpu,
    bus: *Bus,
    queue: *[2]u32,
    limit: usize,
    budget: u64,
) Cpu.InstructionRun {
    if (!starts(queue.*) or cpu.mode() == .fiq or bus.hasCartridgeGpio() or
        bus.matrix != null or bus.observed_read != null or bus.dma_active or
        bus.immediate_dma_at != null or limit < 10) return .{};
    const mapping = bus.codeMapping(region);
    const code = mapping.bytes[@TypeOf(mapping).offset(cpu.instruction_address)..];
    const dual = region == .iwram and code.len >= stereo.len + 8 and std.mem.startsWith(u8, code, &stereo);
    if (!dual and (code.len < mono.len + 8 or !std.mem.startsWith(u8, code, &mono))) return .{};
    const size: u32 = if (dual) stereo.len else mono.len;

    const rom = bus.rom[0..@min(bus.rom.len, 0x0200_0000)];
    const rom_access: u64 = timing.gamePakAccessCycles(u8, .nonsequential, bus.waitcnt, 0);
    const fetch = @TypeOf(mapping).fetchCycles(u32);
    var phase = cpu.readRegister(Cpu.link_register);
    var packed_address = cpu.registers[5];
    var sample = cpu.registers[0];
    var difference = cpu.registers[1];
    var remaining = cpu.registers[2];
    var source = cpu.registers[3];
    var mixed = cpu.registers[6];
    var right = cpu.registers[7];
    var output_phase: @TypeOf(cpu.readFlags()) = undefined;
    var scratch = cpu.registers[9];
    var product = cpu.registers[12];
    var internal: u64 = 0;
    var run: Cpu.InstructionRun = .{};
    for (0..4) |_| {
        const interpolation: i32 = @bitCast(phase *% difference);
        const interpolated = sample +% @as(u32, @bitCast(interpolation >> 23));
        var next_phase = phase +% cpu.registers[4];
        const advance = next_phase >> 23;
        const address_step = Cpu.addWithCarry(packed_address, 0x4000_0000, false);
        const repeats = !address_step.flags.carry;
        const steps: usize = (if (advance == 0) @as(usize, 10) else words.len) + @as(usize, if (dual) 3 else 0);
        const refills: u64 = 2 * (@as(u64, @intFromBool(advance == 0)) + @intFromBool(repeats));
        const loads: u64 = if (advance == 0) 0 else if (advance == 1) 1 else 2;
        const extra = @as(u64, timing.multiplyCycles(difference, true)) +
            @as(u64, timing.multiplyCycles(interpolated, true)) * (1 + @as(u64, @intFromBool(dual))) + loads;
        const cycles = (steps + refills) * fetch + loads * rom_access + extra;
        if (steps > limit - run.steps or cycles > budget - run.cycles) break;

        if (advance != 0) {
            const left = remaining -% advance;
            if (@as(i32, @bitCast(remaining)) <= @as(i32, @intCast(advance))) break;
            const next = source +% advance;
            const last = next -% Bus.rom_base;
            if (last >= rom.len or (advance > 1 and last == 0)) break;
            sample = if (advance == 1) sample +% difference else Cpu.signExtendByte(rom[last - 1]);
            difference = Cpu.signExtendByte(rom[last]) -% sample;
            next_phase &= ~@as(u32, 0x3f80_0000);
            source = next;
            remaining = left;
        }
        phase = next_phase;
        product = (interpolated *% cpu.registers[10]) & ~@as(u32, 0x00ff_0000);
        mixed = product +% std.math.rotr(u32, mixed, 8);
        if (dual) {
            product = (interpolated *% cpu.registers[11]) & ~@as(u32, 0x00ff_0000);
            right = product +% std.math.rotr(u32, right, 8);
        }
        scratch = advance -| 1;
        packed_address = address_step.value;
        output_phase = address_step.flags;
        run.steps += steps;
        run.cycles += cycles;
        internal += extra;
        if (!repeats) {
            cpu.instruction_address += size;
            queue.* = .{
                std.mem.readInt(u32, code[size..][0..4], .little),
                std.mem.readInt(u32, code[size + 4 ..][0..4], .little),
            };
            break;
        }
    }
    if (run.steps == 0) return run;
    cpu.registers[0..4].* = .{ sample, difference, remaining, source };
    cpu.registers[5] = packed_address;
    cpu.registers[6] = mixed;
    cpu.registers[7] = right;
    cpu.registers[9] = scratch;
    cpu.registers[12] = product;
    cpu.writeGeneralRegister(Cpu.link_register, phase);
    cpu.writeFlags(output_phase);
    cpu.internal_cycles += internal;
    return run;
}

test "packed ARM mixing matches timed sample advances and the word exit" {
    const Machine = @import("machine.zig");
    const rom = [_]u8{ 1, 0xf0, 4, 5, 0x88, 7, 18, 39, 0xab, 4, 90, 20, 5, 6, 8, 9 };
    inline for ([_]Bus.CodeRegion{ .ewram, .iwram }) |region| {
        inline for (.{ mono, stereo }) |encoded| {
            if (region == .ewram and encoded.len == stereo.len) continue;
            const size = encoded.len;
            for ([_]u32{ 0x0040_0000, 0x0140_0000 }) |stride| {
                var machine: Machine = undefined;
                machine.initCartridge(&rom);
                const bus = &machine.bus;
                const memory: []u8 = if (region == .ewram) &bus.ewram else &bus.iwram;
                @memcpy(memory[0..size], &encoded);
                bus.writeData(u16, Bus.waitcnt_address, 0x4317);
                const pc = @as(u32, @intFromEnum(region)) << 24;
                machine.cpu.cpsr = 0x1f;
                machine.cpu.instruction_address = pc;
                machine.cpu.registers[0..7].* = .{
                    1, 0xffff_ffef, 32, Bus.rom_base + 1, stride, pc + 0x400, 0x2730_4551,
                };
                machine.cpu.registers[10] = 0x676;
                machine.cpu.registers[11] = 0x123;
                machine.cpu.writeGeneralRegister(Cpu.link_register, 0x0060_0000);
                machine.cpu.refillArmPipeline(bus);
                var reference = machine;
                var limit: usize = 0;
                for (0..size) |_| {
                    try reference.stepTimed();
                    limit += 1;
                    if (reference.cpu.instruction_address == pc + size) break;
                }
                try std.testing.expectEqual(pc + size, reference.cpu.instruction_address);
                const budget = reference.elapsed_cycles;
                const run = machine.cpu.runMappedArm(bus, bus.codeMapping(region), limit, budget, false);
                try std.testing.expectEqual(limit, run.steps);
                try std.testing.expectEqual(budget, run.cycles);
                bus.advanceWithinDisplayInterval(run.cycles);
                try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
                try std.testing.expectEqualDeep(reference.bus, bus.*);
            }
        }
    }
}
