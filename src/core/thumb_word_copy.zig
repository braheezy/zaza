//! Batch BIOS Thumb word copies and fills between device events.
const std = @import("std");
const Cpu = @import("cpu.zig");
const timing = @import("timing.zig");

pub const copy_branch = 0xd1fa;
pub const fill_branch = 0xd1fb;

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
    bus.noteWordWrites(to);
    return .{ .steps = count * step_count, .cycles = count * cycles };
}
