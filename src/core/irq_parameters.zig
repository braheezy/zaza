//! Tracks live foreground values and flags through a verified ARM IRQ prefix.
//! Stack saves and masked CPSR/SPSR reads use the current interrupted state on replay.
const std = @import("std");
const Cpu = @import("cpu.zig");
const memory = @import("irq_memory.zig");
const Bus = @import("bus.zig");

pub const Plan = struct {
    // r0-r12 and IRQ LR initially belong to the interrupted execution context.
    live: u16 = 0x5fff,
    saves: [16]Save = undefined,
    len: usize = 0,

    // A set bit names a live low or unbanked register derived from CPSR or SPSR.
    status_regs: u16 = 0,
    // Flags set by instructions whose operands the replay guards.
    flag_mask: u32 = 0,
    status: [13]Status = undefined,

    const Status = struct {
        saved: bool,
        keep_mask: u32 = 0xffffffff,
        set_bits: u32 = 0,

        fn value(expr: Status, cpu: *Cpu) u32 {
            const raw = if (expr.saved) cpu.readSpsr() else cpu.cpsr;
            return (raw & expr.keep_mask) | expr.set_bits;
        }
    };
    const Save = struct { offset: u32, source: u4, status: ?Status };
    pub const Step = struct {
        flag_mask: u32 = 0,
        killed: u16 = 0,
        stack: u16 = 0,
        status: ?Status = null,
    };

    fn bit(reg: u4) u16 {
        return @as(u16, 1) << reg;
    }

    /// Admit only instructions whose timing, control flow and addresses are independent of live inputs.
    pub fn decode(self: *const Plan, cpu: *const Cpu) ?Step {
        const queue = cpu.pipeline orelse return null;
        const op = queue[0];
        const opcode: u4 = @truncate(op >> 21);
        if (op >> 28 != 14) {
            // EQ and NE consult only Z. Replay has the same Z for this branch.
            const branch = op & 0x0f00_0000 == 0x0a00_0000;
            if (branch and op >> 28 <= 1 and self.flag_mask & (@as(u32, 1) << 30) != 0) return .{};
            return null;
        }
        const rn: u4 = @truncate(op >> 16);
        const rd: u4 = @truncate(op >> 12);
        const rm: u4 = @truncate(op);
        if (rd < 13 and op & 0x0fbf_0fff == 0x010f_0000) {
            const saved = op & (1 << 22) != 0;
            const fixed = if (saved) 0 else self.flag_mask;
            return .{ .killed = bit(rd), .status = .{ .saved = saved, .keep_mask = ~fixed, .set_bits = cpu.cpsr & fixed } };
        }
        // Fold an immediate mask without baking the interrupted program's flags into the template.
        if (rd < 13 and op & 0x0e10_0000 == 0x0200_0000 and self.status_regs & bit(rn) != 0 and opcode != 13 and opcode != 15) {
            var expr = self.status[rn];
            const imm = @import("arm.zig").armImmediateValue(@truncate(op));
            switch (opcode) {
                0 => {
                    expr.keep_mask &= imm;
                    expr.set_bits &= imm;
                },
                12 => expr.set_bits |= imm,
                14 => {
                    expr.keep_mask &= ~imm;
                    expr.set_bits &= ~imm;
                },
                else => return null,
            }
            return .{ .killed = bit(rd), .status = expr };
        }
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
        // ANDS immediate always replaces N/Z. A rotated immediate also supplies C.
        if (op & 0x0ff0_0000 == 0x0210_0000 and rd < 13 and rn < 13 and self.live & bit(rn) == 0) {
            return .{ .killed = bit(rd), .flag_mask = if (op & 0xf00 == 0) 0xc000_0000 else 0xe000_0000 };
        }
        // Immediate shifts use known registers. RRX consumes the live carry.
        if (op & 0x0c10_0000 != 0 or rd == 15) return null;
        switch (opcode) {
            0, 1, 2, 3, 4, 12, 14 => if (self.live & bit(rn) != 0) return null,
            13, 15 => {},
            else => return null,
        }
        if (op & (1 << 25) == 0 and (op & 0x10 != 0 or op & 0xff0 == 0x60 or self.live & bit(rm) != 0)) return null;
        return .{ .killed = bit(rd) };
    }

    /// A read or overwrite of a parameterized stack word ends this template.
    pub fn record(self: *Plan, step: Step, rec: *const memory.Recorder, first: usize) bool {
        const old_len = self.len;
        var list = step.stack;
        for (rec.log[first..rec.len]) |op| {
            for (self.saves[0..old_len]) |save| if (op.offset == save.offset) {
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
            self.saves[self.len] = .{
                .offset = op.offset,
                .source = reg,
                .status = if (self.status_regs & bit(reg) != 0) self.status[reg] else null,
            };
            self.len += 1;
        }
        if (list != 0) {
            self.len = old_len;
            return false;
        }
        self.flag_mask |= step.flag_mask;
        self.live &= ~step.killed;
        self.status_regs &= ~step.killed;
        if (step.status) |expr| {
            self.status[@ctz(step.killed)] = expr;
            self.live |= step.killed;
            self.status_regs |= step.killed;
        }
        return true;
    }

    /// Drop recorded words that replay will supply from live foreground registers.
    pub fn pruneSavedWords(self: *const Plan, effects: *memory.Effects) void {
        var kept: usize = 0;
        for (effects.outputs[0..effects.writes]) |word| {
            for (self.saves[0..self.len]) |save| {
                if (save.offset == word.offset) break;
            } else {
                effects.outputs[kept] = word;
                kept += 1;
            }
        }
        effects.writes = kept;
    }

    pub fn apply(self: *const Plan, cpu: *Cpu, bus: *Bus, after: *const Cpu) void {
        for (self.saves[0..self.len]) |save| {
            const value = if (save.status) |expr| expr.value(cpu) else cpu.readRegister(save.source);
            std.mem.writeInt(u32, memory.wordBytes(bus, save.offset), value, .little);
        }
        var statuses = self.status_regs;
        while (statuses != 0) {
            const reg = @ctz(statuses);
            statuses &= statuses - 1;
            cpu.registers[reg] = self.status[reg].value(cpu);
        }
        var changed = ~self.live & @as(u16, 0x1fff);
        while (changed != 0) {
            const reg = @ctz(changed);
            changed &= changed - 1;
            cpu.registers[reg] = after.registers[reg];
        }
        cpu.banked.irq[0] = after.banked.irq[0];
        if (self.live & bit(14) == 0) cpu.banked.irq[1] = after.banked.irq[1];
        cpu.cpsr = (cpu.cpsr & ~self.flag_mask) | (after.cpsr & self.flag_mask);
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
        0xe14f_f000, // MRS pc,SPSR redirects execution.
        0xe129_f003, // MSR CPSR_fc,r3
    }) |op| {
        cpu.pipeline = .{ op, 0 };
        try std.testing.expect(plan.decode(&cpu) == null);
    }
}
