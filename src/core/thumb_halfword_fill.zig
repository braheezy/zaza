//! Batch Thumb fills of consecutive halfwords.
const std = @import("std");
const Cpu = @import("cpu.zig");
const timing = @import("timing.zig");

pub const back_edge = 0xd1f5;
pub const bios_back_edge = 0xd1fa;
// Reserve a loop candidate value below the shortest native loop.
pub const cartridge_candidate = 2;

const words = [_]u16{
    0x803a, // STRH r2,[r7]
    0x3702, // ADDS r7,#2
    0x0608, // LSLS r0,r1,#24
    0x2180, // MOVS r1,#128
    0x0449, // LSLS r1,r1,#17
    0x1840, // ADDS r0,r0,r1
    0x0e01, // LSRS r1,r0,#24
    0x1600, // ASRS r0,r0,#24
    0x2801, // CMP r0,#1
    back_edge,
};
const code = blk: {
    var bytes: [words.len * 2]u8 = undefined;
    for (words, 0..) |word, index| std.mem.writeInt(u16, bytes[index * 2 ..][0..2], word, .little);
    break :blk bytes;
};

/// The branch already verified that both refill halfwords are backed by ROM.
pub inline fn startsCartridge(rom: []const u8, pc: u32) bool {
    const offset = pc & 0x01ff_ffff;
    const pair = std.mem.readInt(u32, rom[offset..][0..4], .little);
    // STRH with zero offset followed by ADDS #2 to the same base.
    return pair & 0xf8ff_ffc0 == 0x3002_8000 and (pair >> 24) & 7 == (pair >> 3) & 7;
}

pub noinline fn repeatCartridge(
    cpu: *Cpu,
    bus: anytype,
    pc: u32,
    limit: usize,
    budget: u64,
    first: u8,
    sequential: u8,
) struct { steps: usize = 0, cycles: u64 = 0, fetch: u64 = 0 } {
    const offset = pc & 0x01ff_ffff;
    const fetch_span = code.len + 4;
    if (offset + fetch_span > bus.rom.len or (pc & 0x1_ffff) + fetch_span > 0x2_0000) return .{};
    if (bus.hasCartridgeGpio() or !startsCartridge(bus.rom, pc)) return .{};
    const body = bus.rom[offset..][0..code.len];
    const destination: u3 = @truncate(body[0] >> 3);
    const source: u3 = @truncate(body[0]);
    // The value and pointer must survive each iteration. r0 and r1 track the count.
    if (source < 2 or destination < 2 or source == destination) return .{};
    const temp: u3 = @truncate(body[7]);
    if (temp == 0 or temp == destination or temp == source or
        !std.mem.eql(u8, body[4..6], code[4..6]) or body[6] != 0x80 or body[7] != 0x20 | @as(u8, temp) or
        std.mem.readInt(u16, body[8..10], .little) != 0x0440 | (@as(u16, temp) << 3) | temp or
        std.mem.readInt(u16, body[10..12], .little) != 0x1800 | (@as(u16, temp) << 6) or
        !std.mem.eql(u8, body[12..], code[12..])) return .{};
    const address = cpu.registers[destination];
    const region = address >> 24;
    if (region != 2 or address & 1 != 0) return .{};

    // The branch refills the same queue each time. Only STRH occupies the data bus.
    const store = timing.ramAccessCycles(u16, 2);
    var fetch: u64 = 2 * @as(u64, first) + words.len * @as(u64, sequential);
    if (bus.prefetchEnabled()) {
        var fifo = bus.cartridge_prefetch;
        fetch = fifo.consume(u16, pc + 4, first);
        fifo.advance(store);
        for (1..words.len) |index| fetch += fifo.consume(u16, pc + 4 + 2 * @as(u32, @intCast(index)), first);
        fetch += fifo.refill(u16, pc, first, sequential);
        std.debug.assert(std.meta.eql(fifo, bus.cartridge_prefetch));
    }
    const cycles = fetch + store;
    const counter: u8 = @truncate(cpu.registers[1]);
    // The byte counter wraps and the interpreter retires the fall-through iteration.
    const taken = 0 -% counter;
    const count: u32 = @intCast(@min(limit / words.len, budget / cycles, taken));
    if (count < 2) return .{};
    const target = bus.ramTransferSpan(u16, address, count) orelse return .{};
    const value: u16 = @truncate(cpu.registers[source]);
    @memset(std.mem.bytesAsSlice(u16, target), std.mem.nativeToLittle(u16, value));

    const next = counter +% @as(u8, @intCast(count));
    const signed: i8 = @bitCast(next);
    cpu.registers[0] = @bitCast(@as(i32, signed));
    cpu.registers[temp] = 1 << 24;
    cpu.registers[1] = next;
    cpu.registers[destination] = address + count * 2;
    cpu.writeFlags(Cpu.addWithCarry(cpu.registers[0], ~@as(u32, 1), true).flags);
    return .{ .steps = count * words.len, .cycles = count * cycles, .fetch = count * fetch };
}

/// Retire the taken iterations of an indexed firmware fill.
pub fn repeatBios(cpu: *Cpu, bus: anytype, bios: anytype, pc: u32, pair: [2]u32, limit: usize, budget: u64) Cpu.InstructionRun {
    // ADDS index,#2; CMP index,end; STRH tmp,[dst,index]; NOP; BNE.
    const steps = 5;
    const index: u3 = @truncate(pair[0] >> 8);
    if (limit < steps or !bios.contains(pc + 10) or pair[0] & 0xf8ff != 0x3002 or
        pair[1] & 0xff87 != 0x4500 | @as(u32, index) or
        bios.read(u16, pc + 6) != 0x46c0 or bios.read(u16, pc + 8) != bios_back_edge) return .{};
    const store = bios.read(u16, pc + 4);
    if (store & 0xffc0 != 0x5200 | (@as(u16, index) << 6)) return .{};
    const dst: u3 = @truncate(store >> 3);
    const tmp: u3 = @truncate(store);
    const end: u4 = @truncate(pair[1] >> 3);
    if (index == dst or index == tmp or index == end or end == Cpu.program_counter) return .{};

    const offset = cpu.registers[index];
    const last = cpu.readRegister(end);
    if (last <= offset or (last - offset) & 1 != 0) return .{};
    const to = cpu.registers[dst] +% offset +% 2;
    const region: u8 = @truncate(to >> 24);
    if (to & 1 != 0 or (region != 2 and region != 3 and region != 6)) return .{};
    const write = timing.ramAccessCycles(u16, region);
    const cycles = steps + 2 + @as(u64, write);
    const count: u32 = @intCast(@min(limit / steps, budget / cycles, (last - offset) / 2 - 1));
    if (count == 0) return .{};
    const target = bus.ramTransferSpan(u16, to, count) orelse return .{};
    const value: u16 = @truncate(cpu.registers[tmp]);
    if (region == 6) {
        for (0..count) |i| {
            const byte: u32 = @intCast(i * 2);
            bus.storeMappedVram(u16, to + byte, target[byte..][0..2], value);
        }
    } else {
        @memset(std.mem.bytesAsSlice(u16, target), std.mem.nativeToLittle(u16, value));
    }
    cpu.registers[index] = offset + 2 * count;
    cpu.writeFlags(Cpu.addWithCarry(cpu.registers[index], ~last, true).flags);
    if (region == 3) {
        bus.iwram_data_cycles += @as(u64, count) * write;
        bus.noteIwramSpan(u16, to, target);
    }
    return .{ .steps = count * steps, .cycles = count * cycles };
}
