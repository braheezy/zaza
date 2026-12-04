//! Tracks which interrupted registers pass through an unconditional ARM IRQ prefix.
//! Saved foreground values are copied into the live stack when the prefix is reused.
const std = @import("std");
const Cpu = @import("cpu.zig");
const memory = @import("irq_memory.zig");
const Bus = @import("bus.zig");

pub const Plan = struct {
    // r0-r12 and IRQ LR initially belong to the interrupted execution context.
    live: u16 = 0x5fff,
    saves: [16]Save = undefined,
    len: usize = 0,

    const Save = struct { address: u32, source: u4 };
    pub const Step = struct {
        killed: u16 = 0,
        stack: u16 = 0,
    };

    fn bit(reg: u4) u16 {
        return @as(u16, 1) << reg;
    }

    /// Admit only instructions whose timing, control flow and addresses are independent of live inputs.
    pub fn decode(self: *const Plan, cpu: *const Cpu) ?Step {
        const queue = cpu.pipeline orelse return null;
        const op = queue[0];
        if (op >> 28 != 14) return null;
        const rn: u4 = @truncate(op >> 16);
        const rd: u4 = @truncate(op >> 12);
        const rm: u4 = @truncate(op);
        // An unconditional B never consults condition flags or writes LR.
        if (op >> 24 == 0xea) return .{};
        if (op >> 16 == 0xe92d) {
            const list: u16 = @truncate(op);
            if (list == 0 or list & bit(rn) != 0 or self.live & bit(rn) != 0) return null;
            const sp = cpu.banked.irq[0];
            const start = sp -% (4 * @as(u32, @popCount(list)));
            const region = start >> 24;
            if ((region != 2 and region != 3) or region != sp >> 24) return null;
            return .{ .stack = list };
        }
        const single = op & 0x0e00_0000 == 0x0400_0000;
        const half = op & 0x0e40_00f0 == 0x0040_00b0;
        if (single or half) {
            const writeback = op & (1 << 21) != 0 or op & (1 << 24) == 0;
            if (self.live & bit(rn) != 0 or (rn == 15 and writeback)) return null;
            const load = op & (1 << 20) != 0;
            if (!load and self.live & bit(rd) != 0) return null;
            return .{ .killed = if (load) bit(rd) else 0 };
        }
        // Unshifted register or rotated-immediate ALU, without flag or carry inputs.
        if (op & 0x0c10_0000 != 0 or rd == 15) return null;
        const opcode: u4 = @truncate(op >> 21);
        switch (opcode) {
            0, 1, 2, 3, 4, 12, 14 => if (self.live & bit(rn) != 0) return null,
            13, 15 => {},
            else => return null,
        }
        if (op & (1 << 25) == 0 and (op & 0xff0 != 0 or self.live & bit(rm) != 0)) return null;
        return .{ .killed = bit(rd) };
    }

    /// A read or overwrite of a parameterized stack word ends this template.
    pub fn record(self: *Plan, step: Step, rec: *const memory.Recorder, first: usize) bool {
        const old_len = self.len;
        var list = step.stack;
        for (rec.log[first..rec.len]) |op| {
            for (self.saves[0..old_len]) |save| if (op.address == save.address) {
                self.len = old_len;
                return false;
            };
            if (list == 0 or !op.write) continue;
            const reg: u4 = @intCast(@ctz(list));
            list &= list - 1;
            if (self.live & bit(reg) == 0) continue;
            if (op.mask != 0xffffffff or self.len == self.saves.len) {
                self.len = old_len;
                return false;
            }
            self.saves[self.len] = .{ .address = op.address, .source = reg };
            self.len += 1;
        }
        if (list != 0) {
            self.len = old_len;
            return false;
        }
        self.live &= ~step.killed;
        return true;
    }

    pub fn apply(self: *const Plan, cpu: *Cpu, bus: *Bus, after: *const Cpu) void {
        for (self.saves[0..self.len]) |save| {
            std.mem.writeInt(u32, bus.workRamBytes(u32, save.address).?, cpu.readRegister(save.source), .little);
        }
        var changed = ~self.live & @as(u16, 0x1fff);
        while (changed != 0) {
            const reg = @ctz(changed);
            changed &= changed - 1;
            cpu.registers[reg] = after.registers[reg];
        }
        cpu.banked.irq[0] = after.banked.irq[0];
        if (self.live & bit(14) == 0) cpu.banked.irq[1] = after.banked.irq[1];
        cpu.pipeline = after.pipeline;
        cpu.instruction_address = after.instruction_address;
    }
};

test "template stops before live addressing, carry inputs, predication and status changes" {
    const plan: Plan = .{};
    var cpu: Cpu = .{};
    for ([_]u32{
        0xe591_0000, // LDR r0,[r1], with foreground r1
        0xe5cd_1000, // STRB r1,[sp], with foreground r1
        0x13a0_1000, // MOVNE r1,#0
        0xe2ad_0000, // ADC r0,sp,#0
        0xe1a0_006d, // MOV r0,sp,RRX
        0xe14f_2000, // MRS r2,SPSR
        0xe129_f003, // MSR CPSR_fc,r3
    }) |op| {
        cpu.pipeline = .{ op, 0 };
        try std.testing.expect(plan.decode(&cpu) == null);
    }
}
