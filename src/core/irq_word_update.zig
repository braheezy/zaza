//! Proves when an IRQ prefix can update a live RAM word and reuse its remaining recorded effects.
const std = @import("std");
const Bus = @import("bus.zig");
const Cpu = @import("cpu.zig");
const memory = @import("irq_memory.zig");

pub const Update = struct {
    offset: u32,
    increment: u8,
    flags: u4,
    step: u8,

    /// Commit only if the live addition produces the flags used by the recorded suffix.
    pub fn apply(self: Update, bus: *Bus) bool {
        const bytes = memory.wordBytes(bus, self.offset);
        const sum = Cpu.addWithCarry(std.mem.readInt(u32, bytes, .little), self.increment, false);
        if (@as(u4, @bitCast(sum.flags)) != self.flags) return false;
        std.mem.writeInt(u32, bytes, sum.value, .little);
        return true;
    }
};

/// Record ROM Thumb operations with aligned word loads so the value needs no rotation.
pub fn instruction(cpu: *Cpu) u16 {
    if (cpu.inArmState() or cpu.instruction_address >> 24 < 8 or cpu.instruction_address >> 24 > 12) return 0xffff;
    const op: u16 = @truncate((cpu.pipeline orelse return 0xffff)[0]);
    if (op & 0xf800 == 0x6800 and cpu.registers[(op >> 3) & 7] & 3 != 0) return 0xffff;
    return op;
}

fn regBit(op: u16) u8 {
    return @as(u8, 1) << @as(u3, @truncate(op));
}

/// After the store, every changing register must be overwritten before it affects any observable state.
fn inputsDie(ops: []const u16, initial: u8) bool {
    var live = initial;
    for (ops) |op| {
        if (op & 0xf800 == 0x4800 or op & 0xf800 == 0x2000) {
            live &= ~regBit(op >> 8); // PC-relative load or move immediate.
        } else if (op & 0xe000 == 0x6000 or op & 0xf000 == 0x8000) {
            if (live & regBit(op >> 3) != 0) return false;
            if (op & 0x0800 != 0) {
                live &= ~regBit(op);
            } else if (live & regBit(op) != 0) return false;
        } else return false;
        if (live == 0) return true;
    }
    return false;
}

fn provenIncrement(ops: []const u16) ?u8 {
    const load = ops[0];
    const add = ops[1];
    const store = ops[2];
    if (load & 0xf800 != 0x6800 or store & 0xf800 != 0x6000) return null;
    const original = regBit(load);
    const result = regBit(store);
    const imm: u8 = if (add & 0xfe00 == 0x1c00 and regBit(add >> 3) == original and regBit(add) == result)
        @truncate(add >> 6 & 7)
    else if (add & 0xf800 == 0x3000 and original == result and regBit(add >> 8) == result)
        @truncate(add)
    else
        return null;
    const live = original | result;
    if (live & regBit(store >> 3) != 0 or !inputsDie(ops[3..], live)) return null;
    return imm;
}

/// Replace an isolated Thumb load/add/store with a live update after proving that both values die.
pub fn extract(ops: []const u16, log: []const memory.AccessLog, effects: *memory.Effects) ?Update {
    for (log, 0..) |read, i| {
        const step: usize = read.step;
        if (read.write or read.mask != 0xffffffff or step + 3 >= ops.len or i + 1 >= log.len) continue;
        const imm = provenIncrement(ops[step..]) orelse continue;
        const write = log[i + 1];
        if (!write.write or write.step != step + 2 or write.mask != 0xffffffff or write.offset != read.offset) continue;
        // Include mirrored accesses and instruction fetches in the alias check.
        for (log, 0..) |access, j| {
            if (access.offset == read.offset and j != i and j != i + 1) break;
        } else {
            const sum = Cpu.addWithCarry(read.value, imm, false);
            if (sum.value != write.value) continue;
            effects.removeUpdatedWord(read.offset);
            return .{ .offset = read.offset, .increment = imm, .flags = @bitCast(sum.flags), .step = read.step };
        }
    }
    return null;
}
