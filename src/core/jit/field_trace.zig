//! Translates ARM blocks that load a RAM record, sample a cartridge byte and update its fields.
const std = @import("std");
const arm = @import("../arm.zig");
const timing = @import("../timing.zig");
const native = @import("memory_trace.zig");
const Emitter = @import("aarch64.zig").TraceEmitter;

pub const Fields = struct {
    load: native.Transfer,
    pointer_offset: u8,
    // Data bus cycles for IWRAM and EWRAM, respectively.
    ram_cycles: [2]u16,
    conditional_cycles: [2]u8 = .{ 0, 0 },
    conditional_store: u32 = 0,
    accumulates: u8 = 0,
    branch: u32 = 0,
    cursor: ?u4 = null,

    pub fn run(fields: Fields, trace: *const native.Trace, cpu: anytype, bus: anytype, queue: *[2]u32, limit: usize, budget: u64) ?native.Run {
        if (bus.matrix != null) return null;
        var total = native.Run{ .steps = 0, .cycles = 0 };
        const start = cpu.instruction_address;
        while (total.steps < limit) {
            const part = fields.iteration(trace, cpu, bus, limit - total.steps, budget - total.cycles) orelse break;
            total.steps += part.steps;
            total.cycles += part.cycles;
            total.last_iwram_bus = part.last_iwram_bus;
            if (fields.cursor == null or part.steps != trace.length or cpu.instruction_address != start) break;
            // The first two words can be stale on entry. A taken branch refetches them.
            if (total.steps == trace.length and
                (bus.iwramWord(start) != queue[0] or bus.iwramWord(start + 4) != queue[1])) break;
        }
        if (total.steps == 0) return null;
        queue.* = .{ bus.iwramWord(cpu.instruction_address), bus.iwramWord(cpu.instruction_address + 4) };
        return total;
    }

    fn iteration(fields: Fields, trace: *const native.Trace, cpu: anytype, bus: anytype, limit: usize, budget: u64) ?native.Run {
        var address = cpu.registers[fields.load.base];
        var cursor_cycles: u32 = 0;
        var cursor_iwram = false;
        if (fields.cursor) |cursor| {
            const ptr = cpu.registers[cursor];
            const region = ptr >> 24;
            if ((region != 2 and region != 3) or ptr & 3 != 0 or limit < 3) return null;
            const word = bus.ramWordSpan(ptr, 1) orelse return null;
            address = std.mem.readInt(u32, word[0..4], .little);
            cursor_cycles = timing.ramAccessCycles(u32, @intCast(region));
            cursor_iwram = region == 3;
            if (address == 0) {
                const cycles = 3 + cursor_cycles + 1 + 2;
                const dest = arm.armBranchTarget(cpu.instruction_address + 8, trace.words[2]);
                if (budget < cycles or dest >> 24 != 3 or (dest +% 4) >> 24 != 3) return null;
                cpu.registers[cursor] +%= 4;
                cpu.registers[fields.load.base] = 0;
                cpu.cpsr = (cpu.cpsr & 0x0fff_ffff) | 0x6000_0000; // CMP 0,#0.
                cpu.instruction_address = dest;
                cpu.internal_cycles += 1;
                if (cursor_iwram) bus.iwram_data_cycles += cursor_cycles;
                return .{ .steps = 3, .cycles = cycles };
            }
        }
        if (limit < trace.length) return null;
        const region = address >> 24;
        if ((region != 2 and region != 3) or address & 3 != 0) return null;
        const record = bus.ramWordSpan(address, fields.load.count) orelse return null;
        const pc = cpu.instruction_address;
        if (region == 3) {
            // Stores must leave both live code and prefetched instructions intact.
            const dst = address & 0x7fff;
            const code = pc & 0x7fff;
            if (dst < code + 4 * @as(u32, trace.length) + 8 and dst + record.len > code) return null;
        }
        const pointer = std.mem.readInt(u32, record[fields.pointer_offset..][0..4], .little);
        const offset = pointer -% @TypeOf(bus.*).rom_base;
        if (offset >= 0x0200_0000 or offset >= bus.rom.len or bus.gpioRegister(pointer)) return null;
        const end = pc + 4 * @as(u32, trace.length);
        const target = arm.armBranchTarget(end - 4, fields.branch);
        if (fields.branch != 0 and (target >> 24 != 3 or (target +% 4) >> 24 != 3)) return null;
        const bank = @intFromBool(region == 2);
        const rom_cycles = timing.gamePakAccessCycles(u8, .nonsequential, bus.waitcnt, 0);
        const loads: u32 = 2 + @as(u32, @intFromBool(fields.cursor != null));
        const fixed: u32 = @as(u32, trace.length) + rom_cycles + loads + fields.accumulates + cursor_cycles;
        const ram = fields.ram_cycles[bank];
        const conditional = fields.conditional_cycles[bank];
        const refill: u32 = if (fields.branch != 0) 2 else 0;
        if (budget < fixed + ram + conditional + refill + 4 * @as(u32, trace.multiplies)) return null;

        if (fields.cursor) |cursor| {
            cpu.registers[cursor] +%= 4;
            cpu.registers[fields.load.base] = address;
            cpu.cpsr = (cpu.cpsr & 0x0fff_ffff) | 0x2000_0000; // The backed RAM address is positive.
            if (cursor_iwram) bus.iwram_data_cycles += cursor_cycles;
        }
        const result = trace.function(&cpu.registers, bus.rom.ptr + offset, 0, record.ptr, null);
        const mul: u32 = @truncate(result);
        if (trace.flags) cpu.cpsr = (cpu.cpsr & 0x0fff_ffff) | @as(u32, @truncate(result >> 32));
        const wrote = conditional != 0 and arm.nativeCondition(cpu, fields.conditional_store);
        const data: u32 = ram + @as(u32, if (wrote) conditional else 0);
        const taken = fields.branch != 0 and arm.nativeCondition(cpu, fields.branch);
        const final_opcode = trace.words[trace.length - 1];
        var last_iwram_bus: ?u32 = null;
        if (region == 3 and (final_opcode >> 28 == 14 or wrote)) {
            if (Store.decode(final_opcode, fields.load)) |store| {
                if (store.half) {
                    const shift: u5 = @intCast(((address + store.offset) & 2) * 8);
                    const mask = @as(u32, 0xffff) << shift;
                    const value = std.mem.readInt(u16, record[store.offset..][0..2], .little);
                    last_iwram_bus = (bus.iwramWord(end + 4) & ~mask) | (@as(u32, value) << shift);
                } else last_iwram_bus = std.mem.readInt(u32, record[store.offset..][0..4], .little);
            }
        }
        cpu.internal_cycles += loads + @as(u32, fields.accumulates) + mul;
        if (region == 3) bus.iwram_data_cycles += data;
        cpu.instruction_address = if (taken) target else end;
        return .{ .steps = trace.length, .cycles = fixed + mul + data + @as(u32, if (taken) 2 else 0), .last_iwram_bus = last_iwram_bus };
    }
};

/// LDMIA without writeback supplies the pointer for a following unindexed byte load.
pub fn starts(queue: [2]u32) bool {
    const load = queue[0];
    const read = queue[1];
    if (load & 0xfff0_0000 != 0xe890_0000 or (read >> 12) & 15 == 15) return false;
    if (read & 0xfff0_0fff != 0xe1d0_00d0 and read & 0xfff0_0fff != 0xe5d0_0000) return false;
    return load & (@as(u32, 1) << @as(u5, @truncate((read >> 16) & 15))) != 0;
}

const Store = struct {
    offset: u32,
    half: bool,

    fn decode(word: u32, load: native.Transfer) ?Store {
        if ((word >> 16) & 15 != load.base or (word >> 12) & 15 == 15) return null;
        const half = word & 0x0ff0_00f0 == 0x01c0_00b0;
        if (!half and word & 0x0ff0_0000 != 0x0580_0000) return null;
        const offset = if (half) (word >> 4 & 0xf0) | (word & 15) else word & 0xfff;
        const size: u32 = if (half) 2 else 4;
        if (offset % size != 0 or offset + size > 4 * @as(u32, load.count)) return null;
        return .{ .offset = offset, .half = half };
    }
};

pub fn compile(e: *Emitter, bus: anytype, pc: u32, queue: [2]u32) ?native.Trace {
    const load = native.Transfer.decode(queue[0]) orelse return null;
    const pointer: u4 = @truncate(queue[1] >> 16);
    const lower_mask = (@as(u16, 1) << pointer) - 1;
    var fields = Fields{
        .load = load,
        .pointer_offset = 4 * @as(u8, @popCount(@as(u16, @truncate(queue[0])) & lower_mask)),
        .ram_cycles = .{ load.count, @as(u16, load.count) * timing.ramAccessCycles(u32, 2) },
    };
    var trace = native.Trace{ .length = 2 };
    trace.words[0..2].* = queue;
    // Save the checked record pointer before guest registers reuse x1 and x3.
    e.emit(0xf81f0fe3); // STR x3,[sp,#-16]!
    e.emit(0xaa0303f0); // MOV x16,x3
    e.emit(if (queue[1] & (1 << 26) == 0) 0x39c00031 else 0x39400031); // LDRSB/LDRB w17,[x1]
    load.lowerRegisters(e, queue[0], true);
    const dest = e.reg((queue[1] >> 12) & 15, false);
    e.emit(0x2a1103e0 | dest); // MOV Wd,w17
    var stored = false;
    const bound = @min(trace.words.len, (0x7ff8 - (pc & 0x7fff)) / 4);
    while (trace.length < bound) {
        const word = bus.iwramWord(pc + 4 * @as(u32, trace.length));
        const cond = word >> 28;
        if (cond == 15 or (cond != 14 and !e.flags)) break;
        if (word & 0x0f00_0000 == 0x0a00_0000) {
            fields.branch = word;
        } else if (fields.conditional_store != 0) {
            // The final NZCV must still describe whether the conditional store ran.
            break;
        } else if (Store.decode(word, load)) |store| {
            if (e.dirty & (@as(u16, 1) << load.base) != 0) break;
            const reg = e.reg((word >> 12) & 15, true);
            e.emit(0xf94003f0); // LDR x16,[sp]
            const cost = if (store.half) timing.ramAccessCycles(u16, 2) else timing.ramAccessCycles(u32, 2);
            if (cond != 14) {
                e.emit(0x54000040 | (cond ^ 1));
                fields.conditional_store = word;
                fields.conditional_cycles = .{ 1, cost };
            } else {
                fields.ram_cycles[0] += 1;
                fields.ram_cycles[1] += cost;
            }
            const op: u32 = if (store.half) 0x79000200 else 0xb9000200;
            const scale: u32 = if (store.half) 2 else 4;
            e.emit(op | ((store.offset / scale) << 10) | reg);
            stored = true;
        } else if (e.lowerAccumulate(word)) {
            fields.accumulates += 1;
        } else if (!e.lower(word)) break;
        trace.words[trace.length] = word;
        trace.length += 1;
        if (fields.branch != 0) break;
    }
    if (!stored) return null;
    trace.fields = fields;
    trace.flags = e.flags;
    trace.multiplies = @intCast(e.multiplies);
    e.emit(0x910043ff); // ADD sp,sp,#16
    e.finish();
    return trace;
}

/// Link a pointer-list traversal when the record update branches back to its load.
pub fn compileList(e: *Emitter, bus: anytype, pc: u32, queue: [2]u32) ?native.Trace {
    const cursor: u4 = @truncate(queue[0] >> 16);
    const record: u4 = @truncate(queue[0] >> 12);
    if (cursor == 15 or record == 15 or cursor == record or pc & 0x7fff > 0x7fe0) return null;
    if (queue[1] != (0xe350_0000 | (@as(u32, record) << 16))) return null; // CMP record,#0
    const branch = bus.iwramWord(pc + 8);
    if (branch >> 24 != 0x0a) return null; // BEQ list end
    const body = [2]u32{ bus.iwramWord(pc + 12), bus.iwramWord(pc + 16) };
    if (!starts(body) or (body[0] >> 16) & 15 != record) return null;
    var trace = compile(e, bus, pc + 12, body) orelse return null;
    const length: usize = trace.length;
    if (length + 3 > trace.words.len or trace.fields.?.branch == 0 or
        arm.armBranchTarget(pc + 8 + @as(u32, trace.length) * 4, trace.fields.?.branch) != pc) return null;
    std.mem.copyBackwards(u32, trace.words[3..][0..length], trace.words[0..length]);
    trace.words[0..2].* = queue;
    trace.words[2] = branch;
    trace.length += 3;
    trace.fields.?.cursor = cursor;
    return trace;
}

pub fn listLoad(word: u32) bool {
    return word & 0xfff0_0fff == 0xe490_0004; // LDR record,[cursor],#4
}
