//! Compile counted work-RAM gathers with a leading word load and two post-indexed output streams.
const std = @import("std");
const native = @import("memory_trace.zig");
const timing = @import("../timing.zig");
const Emitter = @import("aarch64.zig").TraceEmitter;

pub const Loop = struct {
    input: native.Transfer,
    outputs: [2]u4,

    /// Check memory mappings and charge only whole iterations before the next device event.
    pub fn run(loop: Loop, t: *const native.Trace, cpu: anytype, bus: anytype, q: *[2]u32, limit: usize, budget: u64) ?native.Run {
        comptime std.debug.assert(@typeInfo(@TypeOf(bus.ewram)).array.len == 0x40000);
        const start = cpu.instruction_address;
        const internal = 1 + @as(u32, t.reads); // LDM and byte-load completions.
        const fixed = t.length + internal + @as(u32, t.reads) * timing.ramAccessCycles(u8, 2) + 2 * timing.ramAccessCycles(u32, 2);
        var result = native.Run{ .steps = 0, .cycles = 0 };
        while (limit - result.steps >= t.length) {
            const input = loop.input.span(cpu, bus) orelse break;
            const first = cpu.registers[loop.outputs[0]];
            const second = cpu.registers[loop.outputs[1]];
            if (first >> 24 != 2 or second >> 24 != 2 or (first | second) & 3 != 0) break;
            const cycles = fixed + input.cycles;
            if (budget - result.cycles < cycles + 2) break;
            const value = t.function(
                &cpu.registers,
                &bus.ewram,
                @intFromPtr(input.bytes.ptr),
                bus.workRamBytes(u32, first).?,
                bus.workRamBytes(u32, second).?,
            );
            if (value == std.math.maxInt(u64)) break;
            cpu.cpsr = (cpu.cpsr & 0x0fffffff) | @as(u32, @truncate(value >> 32));
            const back = cpu.cpsr & (1 << 30) == 0; // BNE
            result.steps += t.length;
            result.cycles += cycles + 2 * @as(u32, @intFromBool(back));
            cpu.internal_cycles += internal;
            if (input.iwram) bus.iwram_data_cycles += input.cycles;
            cpu.instruction_address = if (back) start else start + 4 * @as(u32, t.length);
            if (!back or bus.iwramWord(start) != q[0] or bus.iwramWord(start + 4) != q[1]) break;
        }
        if (result.steps == 0) return null;
        const dest = cpu.instruction_address;
        q.* = .{ bus.iwramWord(dest), bus.iwramWord(dest + 4) };
        return result;
    }
};

/// Accept ordinary integer operations between the LDM, indexed reads, stores and backedge.
pub fn compile(e: *Emitter, bus: anytype, pc: u32, q: [2]u32) ?native.Trace {
    const input = native.Transfer.decode(q[0]) orelse return null;
    var loop = Loop{ .input = input, .outputs = undefined };
    var t = native.Trace{};
    var guards: [2 * @import("aarch64.zig").max_trace_words]usize = undefined;
    var guard_count: usize = 0;
    var stores: usize = 0;
    e.emit(0xa9be53f3); // Save x19–x22. x19 holds the EWRAM base.
    e.emit(0xa9015bf5);
    e.emit(0xaa0103f3);
    e.emit(0xaa0203f0); // Transfer.lowerRegisters takes its source pointer in x16.
    e.emit(0xaa0303f4); // x20 and x21 point to the two output words.
    e.emit(0xaa0403f5);
    input.lowerRegisters(e, q[0], true);
    t.words[0] = q[0];
    const bound = @min(t.words.len, (0x7ff8 - (pc & 0x7fff)) / 4);
    for (1..bound) |i| {
        const w = if (i == 1) q[1] else bus.iwramWord(pc + @as(u32, @intCast(i * 4)));
        t.words[i] = w;
        if (e.flags) {
            if (stores != 2 or t.reads == 0 or w != 0x1afffffe - @as(u32, @intCast(i))) return null;
            // All guards passed. Committing in guest order also handles equal output pointers.
            e.emit(0xb9000296); // STR w22,[x20]
            e.emit(0xb90002b1); // STR w17,[x21]
            e.finish();
            e.len -= 1;
            restore(e);
            const fail = e.len;
            e.emit(0x92800000); // -1 leaves memory and guest registers untouched.
            restore(e);
            for (guards[0..guard_count]) |at| e.code[at] |= @as(u32, @intCast(fail - at)) << 5;
            t.lookup = loop;
            t.length = @intCast(i + 1);
            return t;
        }
        if (w & 0xfff00070 == 0xe7d00040) { // LDRB Rd,[Rn,Rm,ASR #imm]
            if (stores == 2) return null;
            const rn = (w >> 16) & 15;
            const rd = (w >> 12) & 15;
            const rm = w & 15;
            if (rn == 15 or rd == 15 or rm == 15) return null;
            const base = e.reg(rn, true);
            const index = e.reg(rm, true);
            const shift = (w >> 7) & 31;
            e.emit(0x0b800010 | (index << 16) | ((if (shift == 0) @as(u32, 31) else shift) << 10) | (base << 5));
            e.emit(0x53187e11); // LSR w17,w16,#24
            e.emit(0x71000a3f); // CMP w17,#2
            guards[guard_count] = e.len;
            guard_count += 1;
            e.emit(0x54000001); // B.NE fail
            e.emit(0x12004610); // AND w16,w16,#0x3ffff (physical EWRAM offset)
            e.emit(0x8b100270); // ADD x16,x19,x16
            if (stores == 1) {
                // A later lookup must see an overlapping earlier store. Replay that iteration normally.
                e.emit(0xcb140211); // SUB x17,x16,x20
                e.emit(0xf1000e3f); // CMP x17,#3
                guards[guard_count] = e.len;
                guard_count += 1;
                e.emit(0x54000009); // B.LS fail
            }
            e.emit(0x39400200 | e.reg(rd, false));
            t.reads += 1;
        } else if (w & 0xfff00fff == 0xe4800004) { // STR Rd,[Rn],#4
            const rn: u4 = @truncate(w >> 16);
            const rd: u4 = @truncate(w >> 12);
            if (stores == 2 or rn == rd or rn == 15 or rd == 15 or e.dirty & (@as(u16, 1) << rn) != 0) return null;
            loop.outputs[stores] = rn;
            const src = e.reg(rd, true);
            e.emit(0x2a0003e0 | (src << 16) | (if (stores == 0) @as(u32, 22) else 17));
            const base = e.reg(rn, true);
            _ = e.reg(rn, false);
            e.emit(0x11001000 | (base << 5) | base);
            stores += 1;
        } else {
            // The deferred second value lives in w17 until commit. Only an unconditional
            // SUBS and the backedge may follow it; neither uses w17 before the stores.
            if (stores == 2) {
                if (w & 0xfff00fff != 0xe2500001) return null;
            } else if (w >> 28 != 14 or w & (1 << 20) != 0) return null;
            if (!e.lower(w) or e.multiplies != 0) return null;
        }
    }
    return null;
}

fn restore(e: *Emitter) void {
    e.emit(0xa9415bf5); // LDP x21,x22,[sp,#16]
    e.emit(0xa8c253f3); // LDP x19,x20,[sp],#32
    e.emit(0xd65f03c0);
}
