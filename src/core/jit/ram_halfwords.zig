//! Translate ARM arithmetic on a work-RAM halfword stream with an optional cartridge byte input.
const timing = @import("../timing.zig");
const native = @import("memory_trace.zig");
const Emitter = @import("aarch64.zig").TraceEmitter;

pub const Block = struct {
    base: u4 = 15,
    span: u16 = 0,
    loads: u8 = 0,
    stores: u8 = 0,

    pub fn run(block: Block, trace: *const native.Trace, cpu: anytype, bus: anytype, queue: *[2]u32, limit: usize, budget: u64) ?native.Run {
        const addr = cpu.registers[block.base];
        const region = addr >> 24;
        if (limit < trace.length or addr & 1 != 0 or (region != 2 and region != 3)) return null;
        const ram = if (region == 3) bus.iwram[0..] else bus.ewram[0..];
        const offset = addr & (ram.len - 1);
        if (offset + block.span > ram.len) return null;
        const pc = cpu.instruction_address;
        const code = pc & 0x7fff;
        const length: u32 = trace.length;
        // Stores cannot change this block or either prefetched successor through a mirror.
        if (region == 3 and offset < code + length * 4 + 8 and code < offset + block.span) return null;
        const data: u32 = (@as(u32, block.loads) + block.stores) * timing.ramAccessCycles(u16, @intCast(region));
        var input: [*]const u8 = ram.ptr;
        var cycles = length + data + block.loads;
        if (trace.reads != 0) {
            const word = trace.words[0];
            const address = cpu.registers[(word >> 16) & 15] +% immediateOffset(word);
            const index = address -% 0x08000000;
            if (index >= @min(bus.rom.len, 0x02000000) or bus.matrix != null or bus.gpioRegister(address)) return null;
            input = bus.rom.ptr + index;
            cycles += 1 + @as(u32, timing.gamePakAccessCycles(u8, .nonsequential, bus.waitcnt, 0));
        }
        if (budget < cycles + 4 * @as(u32, trace.multiplies)) return null;
        const result = trace.function(&cpu.registers, input, ram.len, ram.ptr + offset, null);
        const multiply: u32 = @truncate(result);
        if (trace.flags) cpu.cpsr = (cpu.cpsr & 0x0fff_ffff) | @as(u32, @truncate(result >> 32));
        cpu.internal_cycles += block.loads + trace.reads + @as(u64, multiply);
        if (region == 3) bus.iwram_data_cycles += data;
        cpu.instruction_address = pc + 4 * length;
        queue.* = .{ bus.iwramWord(cpu.instruction_address), bus.iwramWord(cpu.instruction_address + 4) };
        return .{ .steps = length, .cycles = cycles + multiply };
    }
};

pub fn starts(word: u32) bool {
    const op = word & 0xfff0_00f0;
    return op == 0xe1d0_00f0 or op == 0xe1d0_00b0;
}

pub fn startsWithByte(word: u32) bool {
    return word & 0xfff0_00f0 == 0xe1d0_00d0 and (word >> 16) & 15 != 15 and (word >> 12) & 15 != 15;
}

fn immediateOffset(word: u32) u32 {
    return (word >> 4 & 0xf0) | (word & 15);
}

pub fn compile(e: *Emitter, bus: anytype, pc: u32, queue: [2]u32) ?native.Trace {
    var block = Block{};
    var trace = native.Trace{};
    var cursor: u32 = 0;
    e.emit(0xa9bf53f3); // STP x19,x20,[sp,#-16]!
    e.emit(0xaa0303f3); // MOV x19,x3 (checked RAM span)
    if (startsWithByte(queue[0])) {
        e.emit(0x39c00020 | e.reg((queue[0] >> 12) & 15, false)); // LDRSB Wd,[x1]
        trace.words[0] = queue[0];
        trace.length = 1;
        trace.reads = 1;
    }
    while (trace.length < trace.words.len and (pc & 0x7fff) + 4 * @as(u32, trace.length) + 12 <= 0x8000) {
        const i: u32 = trace.length;
        const w = if (i < 2) queue[i] else bus.iwramWord(pc + 4 * i);
        const op = w & 0xfff0_00f0;
        const post = op == 0xe0c0_00b0;
        const load = starts(w);
        if (load or post or op == 0xe1c0_00b0) {
            const rd = (w >> 12) & 15;
            const rn: u4 = @truncate(w >> 16);
            if (rn == 15 or rd == 15 or (load and rd == rn)) break;
            if (block.base == 15) {
                if (e.dirty & (@as(u16, 1) << rn) != 0) break;
                block.base = rn;
            }
            if (rn != block.base) break;
            const imm = immediateOffset(w);
            const offset = cursor + (if (post) 0 else imm);
            if (offset & 1 != 0 or offset / 2 > 0xfff) break;
            block.span = @max(block.span, @as(u16, @intCast(offset + 2)));
            const insn: u32 = if (!load) 0x79000000 else if (op == 0xe1d0_00f0) 0x79c00000 else 0x79400000;
            e.emit(insn | ((offset / 2) << 10) | (19 << 5) | e.reg(rd, !load));
            if (load) block.loads += 1 else block.stores += 1;
            if (post) {
                const base = e.reg(block.base, true);
                e.emit(0x11000000 | (imm << 10) | (base << 5) | base);
                cursor += imm;
            }
        } else if (!e.lower(w)) break;
        trace.words[i] = w;
        trace.length += 1;
        if (e.dirty & (@as(u16, 1) << block.base) != 0) break;
    }
    if (block.stores == 0 or trace.length < 3) return null;
    // Mark writeback at the end so the check above detects unrelated changes to the base.
    if (cursor != 0) _ = e.reg(block.base, false);
    trace.halfwords = block;
    trace.flags = e.flags;
    trace.multiplies = @intCast(e.multiplies);
    e.finish();
    e.len -= 1;
    e.emit(0xa8c153f3); // LDP x19,x20,[sp],#16
    e.emit(0xd65f03c0);
    return trace;
}
