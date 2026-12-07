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
    offset_register: ?u4,
    position: u4,
    shift: u5,

    pub fn run(loop: Loop, t: *const native.Trace, cpu: anytype, bus: anytype, q: *[2]u32, limit: usize, budget: u64) ?native.Run {
        const pc = cpu.instruction_address;
        const length: u32 = t.length;
        const side = arm.armBranchTarget(pc + 4 * (length - 3), t.words[length - 3]);
        if (side >> 24 != 3 or (side +% 4) >> 24 != 3 or bus.matrix != null or bus.hasCartridgeGpio()) return null;
        var result = native.Run{ .steps = 0, .cycles = 0 };
        while (limit - result.steps >= length) {
            const pos: i32 = @bitCast(cpu.registers[loop.position]);
            const index: u32 = @bitCast(pos >> loop.shift);
            const address = cpu.registers[loop.source] +% index;
            const offset = address -% 0x08000000;
            if (offset >= @min(bus.rom.len, 0x02000000)) break;
            const dst = cpu.registers[loop.cursor] +% if (loop.offset_register) |reg| cpu.registers[reg] else @as(u32, 0);
            if (dst & 1 != 0) break;
            const ptr = bus.workRamBytes(u16, dst) orelse break;
            const iwram = dst >> 24 == 3;
            if (iwram and (dst & 0x7fff) >= (pc & 0x7fff) and (dst & 0x7fff) < (pc & 0x7fff) + 4 * length + 8) break;
            const ram = timing.ramAccessCycles(u16, @truncate(dst >> 24));
            const data: u32 = timing.gamePakAccessCycles(u8, .nonsequential, bus.waitcnt, 0) + @as(u32, ram) * 2;
            if (budget - result.cycles < data + length + 8) break; // Two refill cycles, two loads and up to four MUL cycles.
            const value = t.function(&cpu.registers, bus.rom.ptr + offset, 0, ptr, null);
            const early = value & 256 != 0;
            const internal: u32 = 2 + @as(u8, @truncate(value));
            cpu.cpsr = (cpu.cpsr & 0x0fffffff) | @as(u32, @truncate(value >> 32));
            const back = !early and arm.nativeCondition(cpu, t.words[length - 1]);
            const steps: u32 = if (early) length - 2 else length;
            result.steps += steps;
            result.cycles += steps + data + internal + @as(u32, @intFromBool(early or back)) * 2;
            cpu.internal_cycles += internal;
            if (iwram) bus.iwram_data_cycles += 2 * @as(u32, ram);
            cpu.instruction_address = if (early) side else if (back) pc else pc + 4 * length;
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
    const indexed = bus.iwramWord(pc + 16) & 0xfff00ff0 == 0xe19000f0;
    return if (indexed) compileForm(true, e, bus, pc, q) else compileForm(false, e, bus, pc, q);
}

fn compileForm(comptime indexed: bool, e: *Emitter, bus: anytype, pc: u32, q: [2]u32) ?native.Trace {
    // Each set bit marks an operand nibble in Rm, Rs, Rd, Rn order. Only
    // these operands, the two shifts and the forward exit offset can vary.
    const Word = struct { encoding: u32, operands: u4 };
    const pattern = [_]Word{
        .{ .encoding = 0xe1a065c2, .operands = 0b0101 }, // MOV sample, position, ASR #index_shift
        .{ .encoding = 0xe19060d6, .operands = 0b1101 }, // LDRSB sample, [source, sample]
        .{ .encoding = 0xe0060697, .operands = 0b1011 }, // MUL sample, gain, sample
        .{ .encoding = 0xe1a06446, .operands = 0b0101 }, // MOV sample, sample, ASR #scale_shift
    } ++ (if (indexed) [_]Word{
        .{ .encoding = 0xe19190f5, .operands = 0b1101 }, // LDRSH accum, [base, offset]
        .{ .encoding = 0xe0866009, .operands = 0b1101 },
        .{ .encoding = 0xe18160b5, .operands = 0b1101 }, // STRH sample, [base, offset]
        .{ .encoding = 0xe2855002, .operands = 0b1100 }, // ADD offset, offset, #2
    } else [_]Word{
        .{ .encoding = 0xe1d190f0, .operands = 0b1100 }, // LDRSH accum, [cursor]
        .{ .encoding = 0xe0866009, .operands = 0b1101 }, // ADD sample, sample, accum
        .{ .encoding = 0xe0c160b2, .operands = 0b1100 }, // STRH sample, [cursor], #2
    }) ++ [_]Word{
        .{ .encoding = 0xe0822008, .operands = 0b1101 }, // ADD position, position, stride
        .{ .encoding = if (indexed) 0xe1550004 else 0xe1510004, .operands = 0b1001 }, // CMP cursor, buffer_end
        .{ .encoding = 0xaa000000, .operands = 0 }, // BGE exit
        .{ .encoding = 0xe1520003, .operands = 0b1001 }, // CMP position, sample_end
        .{ .encoding = if (indexed) 0xbafffff2 else 0xbafffff3, .operands = 0 }, // BLT loop
    };
    if ((pc & 0x7fff) + 4 * pattern.len + 8 > 0x8000) return null;
    var roles = [_]u4{15} ** 10;
    var used: u16 = 0;
    var t = native.Trace{ .length = pattern.len };
    for (pattern, 0..) |word, i| {
        const w = if (i < 2) q[i] else bus.iwramWord(pc + @as(u32, @intCast(4 * i)));
        t.words[i] = w;
        var mask: u32 = if (i == pattern.len - 3) 0xff000000 else if (i == 0 or i == 3) 0xfffff07f else 0xffffffff;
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
        // Mixers may patch the phase update and loop direction between voices.
        const reverse_update = i == pattern.len - 5 and w & mask == 0xe0422008 & mask;
        const reverse_branch = i == pattern.len - 1 and w == (word.encoding ^ 0x70000000);
        if (w & mask != word.encoding & mask and !reverse_update and !reverse_branch) return null;
    }
    const shift: u5 = @truncate(t.words[0] >> 7);
    t.sample = .{ .source = roles[0], .position = roles[2], .cursor = roles[1], .offset_register = if (indexed) roles[5] else null, .shift = if (shift == 0) 31 else shift };
    // Preserve the accumulator pointer before mapping guest registers to host registers.
    e.emit(0xaa0303ef); // mov x15,x3 (guest registers stop at r12)
    const tmp = e.reg(roles[6], false);
    e.emit(0x39c00020 | tmp); // ldrsb Wtmp,[x1]
    if (!e.lower(t.words[2]) or !e.lower(t.words[3])) return null;
    const accum = e.reg(roles[9], false);
    e.emit(0x79c001e0 | accum); // ldrsh Waccum,[x15]
    if (!e.lower(t.words[5])) return null;
    e.emit(0x790001e0 | tmp); // strh Wtmp,[x15]
    const advancing = if (indexed) roles[5] else roles[1];
    const cursor = e.reg(advancing, true);
    _ = e.reg(advancing, false);
    e.emit(0x11000800 | (cursor << 5) | cursor); // add Wcursor,Wcursor,#2
    if (!e.lower(t.words[pattern.len - 5]) or !e.lower(t.words[pattern.len - 4])) return null;
    const branch = e.len;
    e.emit(0x5400000a); // b.ge side
    if (!e.lower(t.words[pattern.len - 2])) return null;
    e.finish();
    e.code[branch] |= @as(u32, @intCast(e.len - branch)) << 5;
    e.finish();
    e.len -= 1;
    e.emit(0xb2780000); // orr x0,x0,#0x100
    e.emit(0xd65f03c0);
    return t;
}
