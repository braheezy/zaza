//! Translate arithmetic and ordered transfers through checked work RAM spans.
const timing = @import("../timing.zig");
const arm = @import("../arm.zig");
const native = @import("memory_trace.zig");
const Emitter = @import("aarch64.zig").TraceEmitter;

const Width = enum(u3) { byte = 1, halfword = 2, word = 4 };

const Transfer = struct {
    base: u4,
    register: u4,
    width: Width,
    load: bool,
    signed: bool = false,
    post: bool,
    offset: u16,

    fn decode(word: u32) ?Transfer {
        // AL, positive immediate offset, no explicit writeback or translated access.
        if (word & 0xf0a0_0000 != 0xe080_0000) return null;
        const base: u4 = @truncate(word >> 16);
        const register: u4 = @truncate(word >> 12);
        const load = word & (1 << 20) != 0;
        if (base == 15 or register == 15 or (load and base == register)) return null;
        const post = word & (1 << 24) == 0;
        if (word & 0x0e00_0000 == 0x0400_0000) return .{
            .base = base,
            .register = register,
            .load = load,
            .width = if (word & (1 << 22) != 0) .byte else .word,
            .post = post,
            .offset = @as(u12, @truncate(word)),
        };
        if (word & 0x0e40_0090 != 0x0040_0090) return null;
        const extension: u2 = @truncate(word >> 5);
        if (extension == 0 or (extension != 1 and !load)) return null;
        return .{
            .base = base,
            .register = register,
            .load = load,
            .width = if (extension == 2) .byte else .halfword,
            .signed = extension != 1,
            .post = post,
            .offset = @intCast((word >> 4 & 0xf0) | (word & 15)),
        };
    }

    fn lower(transfer: Transfer, emitter: *Emitter, pointer: u32, offset: u32) void {
        const instruction: u32 = switch (transfer.width) {
            .byte => if (!transfer.load) 0x3900_0000 else if (transfer.signed) 0x39c0_0000 else 0x3940_0000,
            .halfword => if (!transfer.load) 0x7900_0000 else if (transfer.signed) 0x79c0_0000 else 0x7940_0000,
            .word => if (transfer.load) 0xb940_0000 else 0xb900_0000,
        };
        const register = emitter.reg(transfer.register, !transfer.load);
        emitter.emit(instruction | ((offset / @intFromEnum(transfer.width)) << 10) | (pointer << 5) | register);
        if (transfer.post and transfer.offset != 0) {
            const base = emitter.reg(transfer.base, true);
            emitter.emit(0x1100_0000 | (@as(u32, transfer.offset) << 10) | (base << 5) | base);
        }
    }
};

const Span = struct {
    base: u4 = 15,
    alignment: u3 = 1,
    bytes: u16 = 0,
    transfers: u8 = 0,
    words: u8 = 0,
    writes: bool = false,
};

pub const Block = struct {
    spans: [2]Span = @splat(.{}),
    span_count: u2 = 0,
    loads: u8 = 0,
    backedge: u32 = 0,

    pub fn run(block: Block, trace: *const native.Trace, cpu: anytype, bus: anytype, queue: *[2]u32, limit: usize, budget: u64) ?native.Run {
        if (bus.observed_read != null or bus.dma_active or bus.immediate_dma_at != null) return null;
        const start = cpu.instruction_address;
        const length: u32 = trace.length;
        const code = start & 0x7fff;
        const refill = 2;
        const load_cycles: u32 = block.loads;
        const fixed_cycles = length + load_cycles + trace.accumulates;
        const maximum = fixed_cycles + 4 * @as(u32, trace.multiplies) + refill;
        var total: native.Run = .{ .steps = 0, .cycles = 0 };
        iterations: while (limit - total.steps >= length and budget - total.cycles >= maximum) {
            var pointers: [2]?[*]u8 = @splat(null);
            var iwram_data: u32 = 0;
            var ram_cycles: u32 = 0;
            for (block.spans[0..block.span_count], pointers[0..block.span_count]) |span, *pointer| {
                const address = cpu.registers[span.base];
                const region = address >> 24;
                if (address & (span.alignment - 1) != 0 or (region != 2 and region != 3)) break :iterations;
                const ram = if (region == 3) bus.iwram[0..] else bus.ewram[0..];
                const offset = address & (ram.len - 1);
                if (offset + span.bytes > ram.len or
                    (region == 3 and span.writes and offset < code + length * 4 + 8 and code < offset + span.bytes)) break :iterations;
                pointer.* = ram.ptr + offset;
                if (region == 3) {
                    iwram_data += span.transfers;
                    ram_cycles += span.transfers;
                } else {
                    ram_cycles += @as(u32, span.transfers) * timing.ramAccessCycles(u16, 2) +
                        @as(u32, span.words) * (timing.ramAccessCycles(u32, 2) - timing.ramAccessCycles(u16, 2));
                }
            }
            if (budget - total.cycles < maximum + ram_cycles) break;
            const result = trace.function(&cpu.registers, bus.rom.ptr, 0, pointers[0], pointers[1]);
            const multiply: u32 = @truncate(result);
            if (trace.flags) cpu.cpsr = (cpu.cpsr & 0x0fff_ffff) | @as(u32, @truncate(result >> 32));
            cpu.internal_cycles += load_cycles + trace.accumulates + multiply;
            bus.iwram_data_cycles += iwram_data;
            total.steps += length;
            total.cycles += fixed_cycles + ram_cycles + multiply;
            if (!arm.nativeCondition(cpu, block.backedge)) {
                cpu.instruction_address = start + 4 * length;
                break;
            }
            total.cycles += refill;
            // A taken branch refetches both words even if the entry queue was stale.
            if (total.steps == length and
                (bus.iwramWord(start) != queue[0] or bus.iwramWord(start + 4) != queue[1])) break;
        }
        if (total.steps == 0) return null;
        const end = cpu.instruction_address;
        queue.* = .{ bus.iwramWord(end), bus.iwramWord(end + 4) };
        return total;
    }
};

pub fn starts(word: u32) bool {
    const transfer = Transfer.decode(word) orelse return false;
    return transfer.load and !(transfer.signed and transfer.width == .byte);
}

pub fn compile(e: *Emitter, bus: anytype, pc: u32, queue: [2]u32) ?native.Trace {
    var block = Block{};
    var trace = native.Trace{};
    var cursors: [2]u32 = @splat(0);
    var base_mask: u16 = 0;
    var has_store = false;
    e.emit(0xa9bf53f3); // STP x19,x20,[sp,#-16]!
    e.emit(0xaa0303f3); // MOV x19,x3 (first RAM span)
    e.emit(0xaa0403f4); // MOV x20,x4 (second RAM span)
    while (trace.length < trace.words.len and (pc & 0x7fff) + 4 * @as(u32, trace.length) + 12 <= 0x8000) {
        const i: u32 = trace.length;
        const word = if (i < 2) queue[i] else bus.iwramWord(pc + 4 * i);
        if (Transfer.decode(word)) |transfer| {
            const mask = @as(u16, 1) << transfer.base;
            if (e.dirty & mask != 0) break;
            const slot: usize = if (transfer.base == block.spans[0].base)
                0
            else if (transfer.base == block.spans[1].base)
                1
            else
                block.span_count;
            if (slot >= block.spans.len) break;
            const width = @intFromEnum(transfer.width);
            const offset = cursors[slot] + if (transfer.post) @as(u32, 0) else transfer.offset;
            if (offset & (width - 1) != 0 or offset / width > 0xfff) break;
            const span = &block.spans[slot];
            if (slot == block.span_count) {
                block.span_count += 1;
                span.base = transfer.base;
                base_mask |= mask;
            }
            span.alignment = @max(span.alignment, width);
            span.bytes = @max(span.bytes, @as(u16, @intCast(offset + width)));
            span.transfers += 1;
            span.words += @intFromBool(transfer.width == .word);
            span.writes = span.writes or !transfer.load;
            has_store = has_store or !transfer.load;
            block.loads += @intFromBool(transfer.load);
            transfer.lower(e, 19 + @as(u32, @intCast(slot)), offset);
            if (transfer.post) cursors[slot] += transfer.offset;
        } else if (has_store and word & 0x0f00_0000 == 0x0a00_0000 and word >> 28 <= 14 and
            word & 0x00ff_ffff == 0x0100_0000 - i - 2)
        {
            block.backedge = word;
        } else if (e.lowerAccumulate(word)) {
            trace.accumulates += 1;
        } else if (!e.lower(word)) break;
        trace.words[i] = word;
        trace.length += 1;
        if (block.backedge != 0 or e.dirty & base_mask != 0) break;
    }
    if (block.backedge == 0 or trace.length < 8) return null;
    // Late commit of the base writebacks keeps unrelated base changes detectable.
    for (block.spans[0..block.span_count], cursors[0..block.span_count]) |span, cursor| {
        if (cursor != 0) _ = e.reg(span.base, false);
    }
    trace.ram_spans = block;
    trace.flags = e.flags;
    trace.multiplies = @intCast(e.multiplies);
    e.finish();
    e.len -= 1;
    e.emit(0xa8c153f3); // LDP x19,x20,[sp],#16
    e.emit(0xd65f03c0);
    return trace;
}
