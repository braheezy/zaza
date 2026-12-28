//! Batch Thumb word copies and fills between device events.
const std = @import("std");
const Cpu = @import("cpu.zig");
const timing = @import("timing.zig");

pub const copy_branch = 0xd1fa;
pub const fill_branch = 0xd1fb;
pub const cartridge_bytes = 10;

/// The branch already verified that both refill halfwords are backed by ROM.
pub inline fn startsCartridge(rom: []const u8, pc: u32) bool {
    const offset = pc & 0x01ff_ffff;
    const pair = std.mem.readInt(u32, rom[offset..][0..4], .little);
    return pair & 0xf800_f800 == 0xc000_c800;
}

const CartridgeRun = struct { steps: usize = 0, cycles: u64 = 0, fetch: u64 = 0 };

/// Fold taken `LDMIA; STMIA; SUBS; CMP; BNE` iterations from IWRAM to VRAM.
pub noinline fn repeatCartridge(
    cpu: *Cpu,
    bus: anytype,
    pc: u32,
    limit: usize,
    budget: u64,
    clock: struct { first: u8, sequential: u8, fifo: timing.CartridgePrefetch },
) CartridgeRun {
    const steps = 5;
    const offset = pc & 0x01ff_ffff;
    // All lookahead and refill fetches must use the same Game Pak wait states.
    if (offset + 14 > bus.rom.len or (pc & 0x1_ffff) + 14 > 0x2_0000) return .{};
    const code = bus.rom[offset..][0..cartridge_bytes];
    const load = std.mem.readInt(u16, code[0..2], .little);
    const store = std.mem.readInt(u16, code[2..4], .little);
    const list: u8 = @truncate(load);
    if (load & 0xf800 != 0xc800 or store & 0xf8ff != 0xc000 | @as(u16, list)) return .{};
    if (@popCount(list) != 2) return .{};
    const subtract = std.mem.readInt(u16, code[4..6], .little);
    const counter: u3 = @truncate(subtract >> 8);
    if (subtract & 0xf8ff != 0x3801) return .{};
    if (std.mem.readInt(u16, code[6..8], .little) != 0x2800 | (@as(u16, counter) << 8)) return .{};
    if (std.mem.readInt(u16, code[8..10], .little) != copy_branch) return .{};

    const source: u3 = @truncate(load >> 8);
    const destination: u3 = @truncate(store >> 8);
    const cursor_mask = (@as(u8, 1) << source) | (@as(u8, 1) << destination) |
        (@as(u8, 1) << counter);
    if (@popCount(cursor_mask) != 3 or list & cursor_mask != 0) return .{};
    const remaining = cpu.registers[counter];
    const from = cpu.registers[source];
    const to = cpu.registers[destination];
    if (remaining < 3 or from >> 24 != 3 or to >> 24 != 6 or (from | to) & 3 != 0) return .{};

    // Two IWRAM beats and an internal clock for the load, four VRAM store clocks.
    const data = [_]u8{ 3, 4, 0, 0, 0 };
    var fetch: u64 = 3 * @as(u64, clock.first) + 4 * @as(u64, clock.sequential);
    if (bus.prefetchEnabled()) {
        var fifo = clock.fifo;
        var address = pc + 4;
        var nonsequential = false;
        fetch = 0;
        for (data) |cycles| {
            const miss = if (nonsequential) clock.first else clock.sequential;
            fetch += fifo.fetch(u16, address, .sequential, miss, clock.sequential, clock.first, nonsequential);
            fifo.advance(cycles);
            nonsequential = cycles != 0;
            address += 2;
        }
        fetch += fifo.refill(u16, pc, clock.first, clock.sequential);
        std.debug.assert(std.meta.eql(fifo, clock.fifo));
    }
    const cycles = fetch + 7;
    const copies: u32 = @intCast(@min(limit / steps, budget / cycles, remaining - 1));
    if (copies < 2) return .{};
    const input = bus.ramWordSpan(from, copies * 2) orelse return .{};
    const output = bus.ramWordSpan(to, copies * 2) orelse return .{};
    bus.copyMappedVram(u32, to, output, input);
    const low: u3 = @intCast(@ctz(list));
    const high: u3 = @intCast(7 - @clz(list));
    const bytes = copies * 8;
    cpu.registers[low] = std.mem.readInt(u32, input[bytes - 8 ..][0..4], .little);
    cpu.registers[high] = std.mem.readInt(u32, input[bytes - 4 ..][0..4], .little);
    cpu.registers[source] = from + bytes;
    cpu.registers[destination] = to + bytes;
    cpu.registers[counter] = remaining - copies;
    cpu.writeFlags(Cpu.addWithCarry(remaining - copies, ~@as(u32, 0), true).flags);
    cpu.internal_cycles += copies;
    bus.iwram_data_cycles += 2 * @as(u64, copies);
    bus.iwram_bus_word = cpu.registers[high];
    return .{ .steps = copies * steps, .cycles = copies * cycles, .fetch = copies * fetch };
}

/// A taken BNE refills the queue at NOP; CMP dest,end; [LDMIA]; STMIA; BNE.
pub fn repeat(cpu: *Cpu, bus: anytype, code: anytype, pc: u32, queue: [2]u32, branch: u16, limit: usize, budget: u64) Cpu.InstructionRun {
    const copy = branch == copy_branch;
    if (queue[0] != 0x46c0 or queue[1] & 0xff80 != 0x4500) return .{};
    const dst: u3 = @truncate(queue[1]);
    const end: u4 = @truncate(queue[1] >> 3);
    const step_count: u32 = if (copy) 5 else 4;
    const store = code.read(u16, pc + (step_count - 2) * 2);
    const list: u8 = @truncate(store);
    if (store & 0xff00 != 0xc000 | (@as(u16, dst) << 8) or @popCount(list) != 1 or
        code.read(u16, pc + (step_count - 1) * 2) != branch) return .{};
    const tmp: u3 = @intCast(@ctz(list));
    if (dst == tmp or dst == end or end == Cpu.program_counter) return .{};

    const to = cpu.registers[dst];
    const last = cpu.readRegister(end);
    if ((to | last) & 3 != 0 or last <= to) return .{};
    const dst_region: u8 = @truncate(to >> 24);
    if (dst_region != 2 and dst_region != 3 and dst_region != 5 and dst_region != 6 and dst_region != 7) return .{};
    const write_cycles = timing.ramAccessCycles(u32, dst_region);
    var from: u32 = 0;
    var src: u3 = 0;
    var read_cycles: u8 = 0;
    if (copy) {
        const load = code.read(u16, pc + 4);
        if (load & 0xf8ff != 0xc800 | @as(u16, list)) return .{};
        src = @truncate(load >> 8);
        if (src == dst or src == end or src == tmp or tmp == end) return .{};
        from = cpu.registers[src];
        const src_region: u8 = @truncate(from >> 24);
        if (from & 3 != 0 or (src_region != 2 and src_region != 3)) return .{};
        read_cycles = timing.ramAccessCycles(u32, src_region);
    }
    // One BIOS fetch per instruction, two refill fetches, and an internal cycle for LDM.
    const cycles: u64 = step_count + 2 + write_cycles + read_cycles + @intFromBool(copy);
    // CMP precedes the store. Stop with dst == end so the falling-through iteration runs normally.
    const count: u32 = @intCast(@min(limit / step_count, budget / cycles, (last - to) / 4));
    if (count < 2) return .{};
    const output = bus.mappedWordSpan(to, count) orelse return .{};
    if (copy) {
        const source = bus.ramWordSpan(from, count) orelse return .{};
        // Mirrored guest addresses can alias even when the address ranges are disjoint.
        if (@intFromPtr(output.ptr) < @intFromPtr(source.ptr) + source.len and
            @intFromPtr(source.ptr) < @intFromPtr(output.ptr) + output.len) return .{};
        if (dst_region == 6) {
            bus.copyMappedVram(u32, to, output, source);
        } else {
            @memcpy(output, source);
        }
        cpu.registers[tmp] = std.mem.readInt(u32, output[output.len - 4 ..][0..4], .little);
        cpu.registers[src] += count * 4;
        cpu.internal_cycles += count;
        if (from >> 24 == 3) bus.iwram_data_cycles += @as(u64, count) * read_cycles;
    } else if (dst_region == 6) {
        for (0..count) |index| {
            const offset: u32 = @as(u32, @intCast(index)) * 4;
            bus.storeMappedVram(u32, to + offset, output[offset..][0..4], cpu.registers[tmp]);
        }
    } else {
        const pattern = std.mem.toBytes(std.mem.nativeToLittle(u32, cpu.registers[tmp]));
        @memset(std.mem.bytesAsSlice([4]u8, output), pattern);
    }
    cpu.registers[dst] += count * 4;
    cpu.writeFlags(Cpu.addWithCarry(cpu.registers[dst] - 4, ~last, true).flags);
    if (dst_region == 3) bus.iwram_data_cycles += @as(u64, count) * write_cycles;
    if (from >> 24 == 3 or dst_region == 3) bus.iwram_bus_word = cpu.registers[tmp];
    bus.noteWordWrites(to);
    return .{ .steps = count * step_count, .cycles = count * cycles };
}
