//! Translates IWRAM loops with checked ROM byte reads, RAM block transfers and conditional side exits.
const std = @import("std");
const timing = @import("../timing.zig");
const Emitter = @import("aarch64.zig").TraceEmitter;
const halfwords = @import("ram_halfwords.zig");
const ram_spans = @import("ram_spans.zig");
const field_trace = @import("field_trace.zig");
const max_words = @import("aarch64.zig").max_trace_words;

pub const Function = *const fn (*[15]u32, [*]const u8, usize, ?[*]u8, ?[*]u8) callconv(.c) u64;
pub const Run = struct { steps: usize, cycles: u64, last_iwram_bus: ?u32 = null };
pub const Trace = struct {
    words: [max_words]u32 = undefined,
    length: u8 = 0,
    consecutive_misses: u8 = 0,
    reads: u8 = 0,
    multiplies: u8 = 0,
    accumulates: u8 = 0,
    flags: bool = false,
    loop: ?Loop = null,
    lookup: ?@import("lookup_loop.zig").Loop = null,
    sample: ?@import("sample_loop.zig").Loop = null,
    halfwords: ?halfwords.Block = null,
    ram_spans: ?ram_spans.Block = null,
    fields: ?field_trace.Fields = null,
    function: Function = undefined,

    pub fn matches(self: *const Trace, queue: [2]u32, following: []const u8) bool {
        const length = self.length;
        if (length == 0 or following.len < 4 * @as(usize, length)) return false;
        if (queue[0] != self.words[0] or queue[1] != self.words[1]) return false;
        return std.mem.eql(u8, std.mem.sliceAsBytes(self.words[2..length]), following[0 .. 4 * @as(usize, length - 2)]);
    }

    pub fn run(self: *const Trace, cpu: anytype, bus: anytype, queue: *[2]u32, limit: usize, budget: u64) ?Run {
        if (self.halfwords) |block| return block.run(self, cpu, bus, queue, limit, budget);
        if (self.ram_spans) |block| return block.run(self, cpu, bus, queue, limit, budget);
        if (self.lookup) |loop| return loop.run(self, cpu, bus, queue, limit, budget);
        if (self.sample) |loop| return loop.run(self, cpu, bus, queue, limit, budget);
        if (self.fields) |fields| return fields.run(self, cpu, bus, queue, limit, budget);
        if (limit < self.length or (self.reads != 0 and (bus.matrix != null or bus.hasCartridgeGpio()))) return null;
        const data = @as(u32, self.reads) * timing.gamePakAccessCycles(u8, .nonsequential, bus.waitcnt, 0);
        const base = @as(u32, self.length) + data + self.reads + self.accumulates;
        if (budget < base + 4 * @as(u32, self.multiplies)) return null;
        const len = @min(bus.rom.len, 0x0200_0000);
        const start = cpu.instruction_address;
        const end = start + 4 * @as(u32, self.length);
        var run_result = Run{ .steps = 0, .cycles = 0 };
        while (limit - run_result.steps >= self.length) {
            var source: ?[*]u8 = null;
            var dest_bytes: ?[*]u8 = null;
            var transfer_cycles: u32 = 0;
            var iwram_data: u32 = 0;
            if (self.loop) |out| {
                const read = out.load.span(cpu, bus) orelse break;
                const write = out.store.span(cpu, bus) orelse break;
                if (write.iwram) {
                    // A store may patch the loop or its two prefetched successors through an IWRAM mirror.
                    const dst = cpu.registers[out.store.base] & 0x7ffc;
                    const code = start & 0x7fff;
                    if (dst < code + 4 * @as(u32, self.length) + 8 and dst + write.bytes.len > code) break;
                }
                source = read.bytes.ptr;
                dest_bytes = write.bytes.ptr;
                transfer_cycles = read.cycles + write.cycles;
                if (read.iwram) iwram_data += read.cycles;
                if (write.iwram) iwram_data += write.cycles;
            }
            const loop_cost: u32 = if (self.loop != null) 3 else 0; // LDM completion and taken branch refill.
            if (budget - run_result.cycles < base + 4 * @as(u32, self.multiplies) + transfer_cycles + loop_cost) break;
            const result = self.function(&cpu.registers, bus.rom.ptr + len, len, source, dest_bytes);
            if (result == std.math.maxInt(u64)) break;
            const multiply: u32 = @truncate(result);
            const load_completion = @intFromBool(self.loop != null);
            cpu.internal_cycles += multiply + self.reads + self.accumulates + load_completion;
            if (self.flags) cpu.cpsr = (cpu.cpsr & 0x0fff_ffff) | @as(u32, @truncate(result >> 32));
            bus.iwram_data_cycles += iwram_data;
            run_result.steps += self.length;
            run_result.cycles += base + multiply + transfer_cycles + load_completion;
            cpu.instruction_address = end;
            const out = self.loop orelse break;
            if (!@import("../arm.zig").nativeCondition(cpu, out.branch)) break;
            run_result.cycles += 2;
            cpu.instruction_address = start;
            // A taken backedge refetches both instructions, even when the entry queue was stale.
            if (run_result.steps == self.length and
                (bus.iwramWord(start) != queue[0] or bus.iwramWord(start + 4) != queue[1])) break;
        }
        if (run_result.steps == 0) return null;
        const dest = cpu.instruction_address;
        queue.* = .{ bus.iwramWord(dest), bus.iwramWord(dest + 4) };
        return run_result;
    }
};

// Each load uses an ordinary guest base and a register shifted by an immediate.
fn byteRead(word: u32) bool {
    return word & 0xff70_0010 == 0xe750_0000 and (word >> 16) & 15 != 15 and
        (word >> 12) & 15 != 15 and word & 15 != 15 and (word >> 5) & 3 != 3;
}

// Positive immediate LDRSB, either pre-indexed or post-indexed with writeback.
fn signedByteRead(word: u32) bool {
    const op = word & 0xfff0_00f0;
    const rn = (word >> 16) & 15;
    const rd = (word >> 12) & 15;
    return (op == 0xe1d0_00d0 or (op == 0xe0d0_00d0 and rd != rn)) and rn != 15 and rd != 15;
}

fn lowerRead(e: *Emitter, word: u32) void {
    const base = e.reg((word >> 16) & 15, true);
    const index = e.reg(word & 15, true);
    const dest = e.reg((word >> 12) & 15, false);
    const shift = (word >> 5) & 3;
    var amount = (word >> 7) & 31;
    var operand = index;
    if (amount == 0 and shift == 1) operand = 31; // LSR #32 produces zero.
    if (amount == 0 and shift == 2) amount = 31; // ASR #32 replicates the sign bit.
    const sub = word & (1 << 23) == 0;
    e.emit(0x0b000010 | (@as(u32, @intFromBool(sub)) << 30) | (shift << 22) | (operand << 16) | (amount << 10) | (base << 5));
    checkedByte(e, dest, false);
}

fn checkedByte(e: *Emitter, dest: u32, signed: bool) void {
    // XOR the window base, then subtract the ROM size in 64 bits. A negative
    // offset indexes backwards from the end pointer. The bound check preserves NZCV.
    e.emit(0x52050210);
    e.emit(0xcb140210);
    e.emit(0xb6f80010); // TBZ x16,#63,fail
    e.emit(@as(u32, if (signed) 0x38f06a60 else 0x38706a60) | dest); // LDRSB/LDRB Wd,[x19,x16]
}

fn lowerSignedRead(e: *Emitter, word: u32) void {
    const rn = (word >> 16) & 15;
    const base = e.reg(rn, true);
    const dest = e.reg((word >> 12) & 15, false);
    const offset = ((word >> 4) & 0xf0) | (word & 15);
    if (word & (1 << 24) == 0) {
        e.emit(0x2a0003f0 | (base << 16)); // MOV w16,Wbase
        _ = e.reg(rn, false);
        e.emit(0x11000000 | (offset << 10) | (base << 5) | base);
    } else {
        e.emit(0x11000010 | (offset << 10) | (base << 5)); // ADD w16,Wbase,#offset
    }
    checkedByte(e, dest, true);
}

pub const Transfer = struct {
    base: u4,
    count: u5,

    pub fn decode(word: u32) ?Transfer {
        const base: u4 = @truncate(word >> 16);
        const list: u16 = @truncate(word);
        if (base == 15 or list == 0 or list & ((@as(u16, 1) << base) | 0x8000) != 0) return null;
        return .{ .base = base, .count = @popCount(list) };
    }

    pub fn span(self: Transfer, cpu: anytype, bus: anytype) ?struct { bytes: []u8, cycles: u32, iwram: bool } {
        const address = cpu.registers[self.base];
        const region = address >> 24;
        if (region != 2 and region != 3) return null;
        const bytes = bus.ramWordSpan(address, self.count) orelse return null;
        return .{ .bytes = bytes, .cycles = @as(u32, self.count) * timing.ramAccessCycles(u32, @intCast(region)), .iwram = region == 3 };
    }

    fn lower(self: Transfer, e: *Emitter, word: u32, comptime load: bool) void {
        e.emit(if (load) 0xf9400bf0 else 0xf9400ff0); // LDR x16,[sp,#16 or #24]
        self.lowerRegisters(e, word, load);
    }

    pub fn lowerRegisters(self: Transfer, e: *Emitter, word: u32, comptime load: bool) void {
        var bits: u16 = @truncate(word);
        var index: u32 = 0;
        while (bits != 0) : (bits &= bits - 1) {
            const reg = e.reg(@ctz(bits), !load);
            e.emit(@as(u32, if (load) 0xb9400200 else 0xb9000200) | (index << 10) | reg);
            index += 1;
        }
        if (word & (1 << 21) != 0) {
            const reg = e.reg(self.base, true);
            _ = e.reg(self.base, false);
            e.emit(0x11000000 | (4 * index << 10) | (reg << 5) | reg);
        }
    }
};
const Loop = struct { load: Transfer, store: Transfer, branch: u32 };

/// Extend through a RAM load, arithmetic, RAM store and branch back to the first word.
fn extendLoop(e: *Emitter, trace: *Trace, bus: anytype, pc: u32, queue: [2]u32) void {
    const bound = @min(max_words, (0x7ff8 - (pc & 0x7fff)) / 4);
    var i: u32 = trace.length;
    if (i >= bound) return;
    const first = if (i < 2) queue[i] else bus.iwramWord(pc + 4 * i);
    if (first & 0xffd0_0000 != 0xe890_0000) return; // LDMIA, optional writeback.
    const load = Transfer.decode(first) orelse return;
    if (e.dirty & (@as(u16, 1) << load.base) != 0) return;

    var body = e.*;
    load.lower(&body, first, true);
    trace.words[i] = first;
    var store: ?Transfer = null;
    i += 1;
    while (i < bound) : (i += 1) {
        const word = if (i < 2) queue[i] else bus.iwramWord(pc + 4 * i);
        trace.words[i] = word;
        if (store == null and word & 0xffd0_0000 == 0xe880_0000) {
            const write = Transfer.decode(word) orelse return;
            if (body.dirty & (@as(u16, 1) << write.base) != 0) return;
            write.lower(&body, word, false);
            store = write;
        } else if (store != null and word & 0x0f00_0000 == 0x0a00_0000 and word >> 28 <= 14 and
            word & 0x00ff_ffff == (0x0100_0000 - i - 2) and (body.flags or word >> 28 == 14))
        {
            trace.loop = .{ .load = load, .store = store.?, .branch = word };
            trace.length = @intCast(i + 1);
            e.* = body;
            return;
        } else if (!body.lower(word)) return;
    }
}

pub fn mayStart(word: u32) bool {
    return ram_spans.starts(word) or field_trace.listLoad(word) or byteRead(word) or signedByteRead(word) or (word & 0xffd0_0000 == 0xe890_0000 and Transfer.decode(word) != null);
}

/// Compile a fallthrough path with all conditional exits ahead of its first guest write.
pub fn compile(e: *Emitter, bus: anytype, pc: u32, queue: [2]u32) ?Trace {
    if (pc & 0x7fff > 0x7ff0) return null;
    if (@import("sample_loop.zig").starts(queue)) return @import("sample_loop.zig").compile(e, bus, pc, queue);
    if (queue[0] & 0xffd00000 == 0xe8900000) {
        if (@import("lookup_loop.zig").compile(e, bus, pc, queue)) |t| return t;
        e.* = .{};
    }
    if (field_trace.listLoad(queue[0])) {
        if (field_trace.compileList(e, bus, pc, queue)) |t| return t;
        e.* = .{};
    }
    if (halfwords.starts(queue[0]) or halfwords.startsWithByte(queue[0])) {
        if (halfwords.compile(e, bus, pc, queue)) |t| return t;
        e.* = .{};
    }
    if (ram_spans.starts(queue[0])) {
        if (ram_spans.compile(e, bus, pc, queue)) |t| return t;
        e.* = .{};
    }
    if (field_trace.starts(queue)) return field_trace.compile(e, bus, pc, queue);
    var trace: Trace = .{};
    var guards: [max_words]usize = undefined;
    var guard_count: usize = 0;
    e.emit(0xa9be53f3); // STP x19,x20,[sp,#-32]!
    e.emit(0xa90113e3); // STP x3,x4,[sp,#16]
    e.emit(0xaa0103f3); // MOV x19,x1 (ROM end)
    e.emit(0xaa0203f4); // MOV x20,x2 (ROM size)
    const offset = pc & 0x7fff;
    while (trace.length < max_words and offset + 4 * @as(u32, trace.length) + 8 < 0x8000) {
        const i = trace.length;
        const word = if (i < 2) queue[i] else bus.iwramWord(pc + 4 * @as(u32, i));
        if (byteRead(word) or signedByteRead(word)) {
            if (signedByteRead(word)) lowerSignedRead(e, word) else lowerRead(e, word);
            guards[guard_count] = e.len - 2;
            guard_count += 1;
            trace.reads += 1;
        } else if (word & 0x0e00_0000 == 0x0a00_0000 and word >> 28 < 14 and e.flags) {
            guards[guard_count] = e.len;
            guard_count += 1;
            e.emit(0x54000000 | (word >> 28)); // B.cond fail, including conditional BL.
        } else if (e.lowerAccumulate(word)) {
            trace.accumulates += 1;
        } else if (!e.lower(word)) break;
        trace.words[i] = word;
        trace.length += 1;
    }
    extendLoop(e, &trace, bus, pc, queue);
    // A subsequent opcode fetch must have closed the data sequence of the last load.
    if (trace.loop == null and (trace.reads < 2 or byteRead(trace.words[trace.length - 1]) or signedByteRead(trace.words[trace.length - 1]))) return null;
    trace.flags = e.flags;
    trace.multiplies = @intCast(e.multiplies);
    e.finish();
    e.len -= 1;
    e.emit(0xa8c253f3); // LDP x19,x20,[sp],#32
    e.emit(0xd65f03c0);
    const fail = e.len;
    e.emit(0x92800000); // MOV x0,#-1
    e.emit(0xa8c253f3);
    e.emit(0xd65f03c0);
    for (guards[0..guard_count]) |at| e.code[at] |= @as(u32, @intCast(fail - at)) << 5;
    return trace;
}
