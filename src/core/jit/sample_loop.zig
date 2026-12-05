//! Translate a signed sample multiply-add loop with a halfword accumulator and two exits.
const timing = @import("../timing.zig");
const arm = @import("../arm.zig");
const native = @import("memory_trace.zig");
const Emitter = @import("aarch64.zig").TraceEmitter;

pub fn starts(q: [2]u32) bool {
    return q[0] & 0xffff0070 == 0xe1a00040 and q[1] & 0xfff00ff0 == 0xe19000d0;
}

pub const Loop = struct {
    source: u4,
    cursor: u4,
    position: u4,
    shift: u5,

    pub fn run(loop: Loop, t: *const native.Trace, cpu: anytype, bus: anytype, q: *[2]u32, limit: usize, budget: u64) ?native.Run {
        const pc = cpu.instruction_address;
        const side = arm.armBranchTarget(pc + 36, t.words[9]);
        if (side >> 24 != 3 or (side +% 4) >> 24 != 3 or bus.matrix != null or bus.rtc != null) return null;
        var result = native.Run{ .steps = 0, .cycles = 0 };
        while (limit - result.steps >= 12) {
            const pos: i32 = @bitCast(cpu.registers[loop.position]);
            const index: u32 = @bitCast(pos >> loop.shift);
            const address = cpu.registers[loop.source] +% index;
            const offset = address -% 0x08000000;
            if (offset >= @min(bus.rom.len, 0x02000000)) break;
            const dst = cpu.registers[loop.cursor];
            if (dst & 1 != 0) break;
            const ptr = bus.workRamBytes(u16, dst) orelse break;
            const iwram = dst >> 24 == 3;
            if (iwram and (dst & 0x7fff) >= (pc & 0x7fff) and (dst & 0x7fff) < (pc & 0x7fff) + 56) break;
            const ram = timing.ramAccessCycles(u16, @truncate(dst >> 24));
            const data: u32 = timing.gamePakAccessCycles(u8, .nonsequential, bus.waitcnt, 0) + @as(u32, ram) * 2;
            if (budget - result.cycles < data + 20) break; // 12 fetches, 2 refill, 2 loads, up to 4 MUL cycles.
            const value = t.function(&cpu.registers, bus.rom.ptr + offset, 0, ptr, null);
            const early = value & 256 != 0;
            const internal: u32 = 2 + @as(u8, @truncate(value));
            cpu.cpsr = (cpu.cpsr & 0x0fffffff) | @as(u32, @truncate(value >> 32));
            const back = !early and arm.nativeCondition(cpu, t.words[11]);
            const steps: u32 = if (early) 10 else 12;
            result.steps += steps;
            result.cycles += steps + data + internal + @as(u32, @intFromBool(early or back)) * 2;
            cpu.internal_cycles += internal;
            if (iwram) bus.iwram_data_cycles += 2 * @as(u32, ram);
            cpu.instruction_address = if (early) side else if (back) pc else pc + 48;
            if (!back or bus.iwramWord(pc) != q[0] or bus.iwramWord(pc + 4) != q[1]) break;
        }
        if (result.steps == 0) return null;
        const dest = cpu.instruction_address;
        q.* = .{ bus.iwramWord(dest), bus.iwramWord(dest + 4) };
        return result;
    }
};

// Register roles are bound across instructions so a write cannot invalidate a guarded pointer.
pub fn compile(e: *Emitter, bus: anytype, pc: u32, q: [2]u32) ?native.Trace {
    if ((pc & 0x7fff) + 56 > 0x8000) return null;
    // Each set bit marks an operand nibble in Rm, Rs, Rd, Rn order. Only
    // these operands, the two shifts and the forward exit offset can vary.
    const Word = struct { encoding: u32, operands: u4 };
    const pattern = [_]Word{
        .{ .encoding = 0xe1a065c2, .operands = 0b0101 }, // MOV sample, position, ASR #index_shift
        .{ .encoding = 0xe19060d6, .operands = 0b1101 }, // LDRSB sample, [source, sample]
        .{ .encoding = 0xe0060697, .operands = 0b1011 }, // MUL sample, gain, sample
        .{ .encoding = 0xe1a06446, .operands = 0b0101 }, // MOV sample, sample, ASR #scale_shift
        .{ .encoding = 0xe1d190f0, .operands = 0b1100 }, // LDRSH accum, [cursor]
        .{ .encoding = 0xe0866009, .operands = 0b1101 }, // ADD sample, sample, accum
        .{ .encoding = 0xe0c160b2, .operands = 0b1100 }, // STRH sample, [cursor], #2
        .{ .encoding = 0xe0822008, .operands = 0b1101 }, // ADD position, position, stride
        .{ .encoding = 0xe1510004, .operands = 0b1001 }, // CMP cursor, buffer_end
        .{ .encoding = 0xaa000000, .operands = 0 }, // BGE exit
        .{ .encoding = 0xe1520003, .operands = 0b1001 }, // CMP position, sample_end
        .{ .encoding = 0xbafffff3, .operands = 0 }, // BLT loop
    };
    var roles = [_]u4{15} ** 10;
    var used: u16 = 0;
    var t = native.Trace{ .length = 12 };
    for (pattern, 0..) |word, i| {
        const w = if (i < 2) q[i] else bus.iwramWord(pc + @as(u32, @intCast(4 * i)));
        t.words[i] = w;
        var mask: u32 = if (i == 9) 0xff000000 else if (i == 0 or i == 3) 0xfffff07f else 0xffffffff;
        for ([_]u5{ 0, 8, 12, 16 }, 0..) |shift, bit| {
            if (word.operands & (@as(u4, 1) << @intCast(bit)) == 0) continue;
            mask &= ~(@as(u32, 15) << shift);
            const role: u4 = @truncate(word.encoding >> shift);
            const reg: u4 = @truncate(w >> shift);
            if (reg >= 13) return null;
            if (roles[role] == 15) {
                if (used & (@as(u16, 1) << reg) != 0) return null;
                roles[role] = reg;
                used |= @as(u16, 1) << reg;
            } else if (roles[role] != reg) return null;
        }
        if (w & mask != word.encoding & mask) return null;
    }
    const shift: u5 = @truncate(t.words[0] >> 7);
    t.sample = .{ .source = roles[0], .position = roles[2], .cursor = roles[1], .shift = if (shift == 0) 31 else shift };
    // Preserve the accumulator pointer before mapping guest registers to host registers.
    e.emit(0xaa0303ef); // mov x15,x3 (guest registers stop at r12)
    const tmp = e.reg(roles[6], false);
    e.emit(0x39c00020 | tmp); // ldrsb Wtmp,[x1]
    if (!e.lower(t.words[2]) or !e.lower(t.words[3])) return null;
    const accum = e.reg(roles[9], false);
    e.emit(0x79c001e0 | accum); // ldrsh Waccum,[x15]
    if (!e.lower(t.words[5])) return null;
    e.emit(0x790001e0 | tmp); // strh Wtmp,[x15]
    const cursor = e.reg(roles[1], true);
    _ = e.reg(roles[1], false);
    e.emit(0x11000800 | (cursor << 5) | cursor); // add Wcursor,Wcursor,#2
    if (!e.lower(t.words[7]) or !e.lower(t.words[8])) return null;
    const branch = e.len;
    e.emit(0x5400000a); // b.ge side
    if (!e.lower(t.words[10])) return null;
    e.finish();
    e.code[branch] |= @as(u32, @intCast(e.len - branch)) << 5;
    e.finish();
    e.len -= 1;
    e.emit(0xb2780000); // orr x0,x0,#0x100
    e.emit(0xd65f03c0);
    return t;
}
