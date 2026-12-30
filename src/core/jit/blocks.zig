//! Thread-owned native blocks for ARM and Thumb in immutable BIOS and cartridge memory.
//! Native tails jump to validated successors. Compilation and arena reuse happen off-stack.
const std = @import("std");
const Machine = @import("../machine.zig");
const Bus = @import("../bus.zig");
const arm = @import("../arm.zig");
const thumb = @import("../thumb.zig");
const groups = @import("groups.zig");
const Native = @import("cache.zig");

const max_ops = groups.max_ops;
const arena_bytes = 2 * 1024 * 1024;
const Body = *const fn (*Context) callconv(.c) void;
const Step = *const fn (*Context, u32) callconv(.c) void;
const platform = @import("platform.zig");

threadlocal var epoch: u64 = 0;
pub fn beginFrame() u64 {
    if (epoch == std.math.maxInt(u64)) return 0;
    epoch += 1;
    return epoch;
}

const Entry = struct {
    key: u32 = 0,
    epoch: u64 = 0,
    group: groups.Group = .{},
    visits: u8 = 0,
    n: u8 = 0,
    body: ?Body = null,
    successors: [2]?*Entry = @splat(null),
    bytes: [(max_ops + 2) * 4]u8 = undefined,
};

pub const Store = struct {
    const Table = [1024]Entry;
    entries: ?*Table = null,
    code: ?[*]u32 = null,
    used: usize = 0,
    disabled: bool = false,

    pub fn deinit(s: *Store) void {
        if (s.entries) |entries| std.heap.page_allocator.destroy(entries);
        if (s.code) |code| platform.free(code, arena_bytes);
    }
};

const Context = struct {
    m: *Machine,
    remaining: usize,
    epoch: u64,
    previous: ?*Entry = null,
    stopped: bool = false,
};

fn key(m: *const Machine) u32 {
    return m.cpu.instruction_address | @intFromBool(!m.cpu.inArmState());
}

fn queued(m: *Machine, e: *const Entry) bool {
    const queue = m.cpu.pipeline orelse return false;
    if (e.key & 1 != 0) {
        const pair = std.mem.readInt(u32, e.bytes[0..4], .little);
        return queue[0] == pair & 0xffff and queue[1] == pair >> 16;
    }
    return queue[0] == std.mem.readInt(u32, e.bytes[0..4], .little) and
        queue[1] == std.mem.readInt(u32, e.bytes[4..8], .little);
}

fn source(m: *Machine) ?[]const u8 {
    const pc = m.cpu.instruction_address;
    if (pc < Bus.bios_size_bytes) return (m.bus.bios orelse return null)[pc..];
    if (pc >> 24 < 8 or pc >> 24 > 13 or m.bus.matrix != null) return null;
    const off = pc & 0x01ffffff;
    const bytes = m.bus.codeMapping(.rom).bytes;
    if (off >= bytes.len) return null;
    return bytes[off..];
}

/// Return the next native address while the machine and validated mapping still match.
fn successor(ctx: *Context, from: *Entry) callconv(.c) ?Body {
    if (ctx.stopped) return null;
    for (from.successors) |slot| {
        const dest = slot orelse continue;
        if (dest.key == key(ctx.m) and dest.epoch == ctx.epoch and dest.body != null and
            (from.group.count != 0 or dest.group.count != 0) and queued(ctx.m, dest))
            return dest.body;
    }
    ctx.previous = from;
    return null;
}

fn grouped(ctx: *Context, e: *Entry) callconv(.c) u32 {
    if (!groups.run(ctx.m, &e.group, ctx.remaining)) {
        // Resume through the scheduler when a deadline or memory guard fails.
        ctx.stopped = true;
        return 0;
    }
    ctx.remaining -= e.group.count;
    if (ctx.remaining != 0) return 1;
    ctx.stopped = true;
    return 0;
}

fn stepFn(comptime is_thumb: bool, comptime opcode: u16) Step {
    return &struct {
        fn run(ctx: *Context, word: u32) callconv(.c) void {
            const m = ctx.m;
            if (m.needsBoundedDma()) {
                ctx.stopped = true;
                return;
            }
            const bus = &m.bus;
            const before_bus = bus.bus_cycles;
            const before_cpu = m.cpu.internal_cycles;
            m.beginTimedBus();
            bus.executing_bios = m.cpu.instruction_address < Bus.bios_size_bytes;
            if (is_thumb)
                thumb.stepThumbDecoded(&m.cpu, bus, opcode, @truncate(word))
            else
                arm.stepArmDecoded(&m.cpu, bus, opcode, word);
            bus.executing_bios = false;
            bus.dma_bus_word = null;
            const internal = m.cpu.internal_cycles - before_cpu;
            const idle = bus.finishCpuInternalCycles(internal);
            m.endTimedBus();
            ctx.remaining -= 1;
            if (m.retireTimedInstruction(bus.bus_cycles - before_bus + idle) or ctx.remaining == 0 or
                (bus.irqLine() and !m.cpu.irqMasked()))
            {
                ctx.stopped = true;
            }
        }
    }.run;
}

const thumb_steps = blk: {
    @setEvalBranchQuota(10000);
    var table: [1024]Step = undefined;
    for (&table, 0..) |*s, i| s.* = stepFn(true, thumb.thumbOpcode(@as(u16, @intCast(i)) << 6));
    break :blk table;
};
const arm_steps = blk: {
    var table: [256]Step = undefined;
    for (&table, 0..) |*s, i| s.* = stepFn(false, @intCast(i));
    break :blk table;
};

// A control transfer can link arithmetic blocks even when it starts a new block.
fn terminal(word: u32, is_thumb: bool) bool {
    if (is_thumb) return word >= 0xd000 or word & 0xfc00 == 0x4400 or word & 0xff00 == 0xbd00;
    return word >> 25 & 7 == 5 or word >> 24 & 15 == 15 or word >> 12 & 15 == 15 or
        word & 0x0ffffff0 == 0x012fff10 or (word >> 25 & 7 == 4 and word & 0x00108000 == 0x00108000);
}

const target = @import("target.zig");
const Builder = switch (target.backend) {
    .x86_64 => @import("x86_64.zig").Block,
    else => @import("aarch64.zig").Block,
};

fn compile(s: *Store, e: *Entry, bytes: []const u8, is_thumb: bool) bool {
    const width: usize = if (is_thumb) 2 else 4;
    var b: Builder = .{};
    b.start();
    var leaf: groups.Lowering = .{};
    leaf.compile(&e.group, bytes, is_thumb);
    // Enter native code for arithmetic, or follow its exits through a branch.
    // Leave stretches made entirely of interpreter calls to the ordinary runner.
    if (e.group.count == 0) {
        if (bytes.len < 2 * width) return false;
        const first: u32 = if (is_thumb) std.mem.readInt(u16, bytes[0..2], .little) else std.mem.readInt(u32, bytes[0..4], .little);
        if (!terminal(first, is_thumb)) return false;
    }
    var guard: ?usize = null;
    if (e.group.count != 0) {
        b.invoke(&grouped, @intFromPtr(e));
        guard = b.guardExit();
    }
    // One ordinary instruction can end the group with a load, store, branch or ISA exchange.
    var n: usize = e.group.count;
    if ((n + 2) * width <= bytes.len) {
        const off = n * width;
        const word: u32 = if (is_thumb) std.mem.readInt(u16, bytes[off..][0..2], .little) else std.mem.readInt(u32, bytes[off..][0..4], .little);
        b.invoke(if (is_thumb) thumb_steps[word >> 6] else arm_steps[word >> 20 & 255], word);
        n += 1;
    }
    b.invoke(&successor, @intFromPtr(e));
    b.finish(guard);
    var buffer: target.Code = .{};
    const native = if (leaf.len == 0) &[_]u32{} else buffer.lower(leaf.code[0..leaf.len]) orelse return false;
    const arena = s.code orelse platform.alloc(arena_bytes) orelse {
        s.disabled = true;
        return false;
    };
    s.code = arena;
    if (s.used + b.len + native.len > arena_bytes / 4) {
        // No generated function is on the stack during compilation.
        for (s.entries.?) |*slot| slot.* = .{};
        s.used = 0;
        return false;
    }
    const body = arena + s.used;
    if (!platform.publish(body, b.code[0..b.len], arena, arena_bytes)) {
        s.disabled = true;
        return false;
    }
    s.used += b.len;
    if (native.len != 0) {
        const leaf_code = arena + s.used;
        if (!platform.publish(leaf_code, native, arena, arena_bytes)) {
            s.disabled = true;
            return false;
        }
        e.group.body = @ptrCast(leaf_code);
        s.used += native.len;
    }
    @memcpy(e.bytes[0 .. (n + 1) * width], bytes[0 .. (n + 1) * width]);
    e.n = @intCast(n);
    e.body = @ptrCast(body);
    return true;
}

fn lookup(s: *Store, ctx: *Context) ?*Entry {
    const m = ctx.m;
    const tag = key(m);
    const entries = s.entries.?;
    const e = &entries[((tag >> 1) ^ (tag >> 12) ^ tag) % entries.len];
    if (e.key != tag) e.* = .{ .key = tag };
    if (e.body == null and e.epoch == ctx.epoch) return null;
    if (e.body == null or e.epoch != ctx.epoch) {
        const bytes = source(m) orelse return null;
        const size = (@as(usize, e.n) + 1) * (if (m.cpu.inArmState()) @as(usize, 4) else 2);
        if (e.body == null or bytes.len < size or !std.mem.eql(u8, e.bytes[0..size], bytes[0..size])) {
            e.body = null;
            e.successors = @splat(null);
            if (e.visits < 4) {
                e.visits += 1;
                return null;
            }
            if (!compile(s, e, bytes, !m.cpu.inArmState())) {
                e.epoch = ctx.epoch;
                return null;
            }
        }
        e.epoch = ctx.epoch;
    }
    // Let the interpreter recognize idle loops. A branch-only block may bridge
    // a lowered sequence to its successor, but cannot start or sustain a chain.
    if (e.group.count == 0 and (ctx.previous == null or ctx.previous.?.group.count == 0)) return null;
    return if (queued(m, e)) e else null;
}

/// Enter from the ordinary scheduler. New code is published only after a native chain returns.
pub fn execute(m: *Machine, limit: usize, generation: u64) !usize {
    const queue = m.cpu.pipeline orelse return 0;
    const is_thumb = !m.cpu.inArmState();
    if (!groups.mayStart(queue[0], is_thumb) or !groups.mayStart(queue[1], is_thumb)) return 0;
    if (m.cpu.instruction_address >= Bus.rom_base and m.bus.prefetchEnabled()) return 0;
    const cache = Native.current() orelse return 0;
    const store = &cache.blocks;
    if (store.disabled) return 0;
    if (store.entries == null) {
        const entries = std.heap.page_allocator.create(Store.Table) catch {
            store.disabled = true;
            return 0;
        };
        for (entries) |*e| e.* = .{};
        store.entries = entries;
    }
    var ctx: Context = .{ .m = m, .remaining = limit, .epoch = generation };
    while (!ctx.stopped) {
        const e = lookup(store, &ctx) orelse break;
        if (ctx.previous) |from| {
            if (from.successors[0] != e) {
                from.successors[1] = from.successors[0];
                from.successors[0] = e;
            }
        }
        ctx.previous = null;
        e.body.?(&ctx);
    }
    return limit - ctx.remaining;
}

test "linked blocks preserve timed ARM and Thumb execution across deadlines and cartridge changes" {
    if (!@import("target.zig").supported) return error.SkipZigTest;
    var rom: [64]u8 = @splat(0);
    for ([_]bool{ false, true, false }) |is_thumb| {
        // Change ROM bytes behind a previously compiled address, including a word
        // beyond the live pipeline. BX and the backward branch form two native edges.
        const words = [_]u32{ 0xe2800001, 0xe2511001, 0xe2800000 | @as(u32, rom[8] +% 3), 0xe12fff12 };
        for (words, 0..) |word, i| std.mem.writeInt(u32, rom[i * 4 ..][0..4], word, .little);
        std.mem.writeInt(u32, rom[32..36], 0xeafffff6, .little);
        if (is_thumb) {
            const halves = [_]u16{ 0x9800, 0x3001, 0x1041, 0x4710 };
            for (halves, 0..) |half, i| std.mem.writeInt(u16, rom[i * 2 ..][0..2], half, .little);
            std.mem.writeInt(u16, rom[32..34], 0xe7ee, .little);
        }
        var machine: Machine = undefined;
        machine.initCartridge(&rom);
        machine.cpu.cpsr = 0x1f; // Use the system SP for the Thumb stack load.
        machine.cpu.instruction_address = Bus.rom_base;
        machine.cpu.registers[2] = Bus.rom_base + 32 + @as(u32, @intFromBool(is_thumb));
        machine.cpu.registers[13] = Bus.iwram_base;
        machine.bus.writeData(u32, Bus.iwram_base, 0xfffffffd);
        if (is_thumb) {
            machine.cpu.cpsr |= 0x20;
            machine.cpu.refillThumbPipeline(&machine.bus);
        } else machine.cpu.refillArmPipeline(&machine.bus);
        var reference = machine;
        const generation = beginFrame();
        var native_steps: usize = 0;
        for (0..90) |i| {
            machine.bus.batch_deadline = @min(machine.next_display_edge, machine.elapsed_cycles + (i % 3 + 1) * 64);
            const steps = try execute(&machine, 1 + i % 37, generation);
            machine.bus.flushDeferred();
            machine.bus.batch_deadline = 0;
            native_steps += steps;
            if (steps == 0) try machine.stepTimed();
            for (0..@max(steps, 1)) |_| try reference.stepTimed();
            try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
            try std.testing.expectEqualDeep(reference.bus, machine.bus);
            try std.testing.expectEqual(reference.elapsed_cycles, machine.elapsed_cycles);
        }
        try std.testing.expect(native_steps > 100);
    }
}

test "linked blocks cross from ARM BIOS into Thumb cartridge code and reject a stale pipeline" {
    if (!@import("target.zig").supported) return error.SkipZigTest;
    var bios: [Bus.bios_size_bytes]u8 = @splat(0);
    var rom: [32]u8 = @splat(0);
    for ([_]u32{ 0xe2800001, 0xe2811002, 0xe12fff12 }, 0..) |word, i|
        std.mem.writeInt(u32, bios[i * 4 ..][0..4], word, .little);
    for ([_]u16{ 0x3003, 0x3104, 0x4718 }, 0..) |word, i|
        std.mem.writeInt(u16, rom[i * 2 ..][0..2], word, .little);
    var machine: Machine = undefined;
    machine.initBios(&rom, &bios);
    machine.cpu.registers[2] = Bus.rom_base | 1;
    machine.cpu.registers[3] = 0;
    var reference = machine;
    const generation = beginFrame();
    // Three six-instruction round trips end exactly between native prefixes.
    const limit = 18;
    var longest: usize = 0;
    for (0..50) |_| {
        machine.bus.batch_deadline = machine.next_display_edge;
        const steps = try execute(&machine, limit, generation);
        machine.bus.flushDeferred();
        machine.bus.batch_deadline = 0;
        longest = @max(steps, longest);
        if (steps == 0) try machine.stepTimed();
        for (0..@max(steps, 1)) |_| try reference.stepTimed();
        try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
        try std.testing.expectEqualDeep(reference.bus, machine.bus);
        try std.testing.expectEqual(reference.elapsed_cycles, machine.elapsed_cycles);
    }
    try std.testing.expectEqual(@as(usize, limit), longest);
    machine.cpu.instruction_address = 0;
    machine.cpu.cpsr &= ~@as(u32, 0x20);
    machine.cpu.refillArmPipeline(&machine.bus);
    machine.cpu.pipeline.?[1] ^= 1;
    machine.bus.batch_deadline = machine.next_display_edge;
    try std.testing.expectEqual(@as(usize, 0), try execute(&machine, limit, generation));
}

test "linked block load tail overlaps a ready display DMA startup" {
    const timing = @import("../timing.zig");
    const Dma = @import("../../hardware/dma.zig");
    const instruction: u32 = 0xE5901000; // LDR r1, [r0]
    var machine: Machine = undefined;
    machine.initCartridge(&.{});
    machine.cpu.cpsr = 0x1f;
    machine.cpu.instruction_address = Bus.iwram_base;
    const bus = &machine.bus;
    bus.writeData(u32, Bus.iwram_base, instruction);
    machine.cpu.refillArmPipeline(bus);
    machine.cpu.registers[0] = Bus.ewram_base;
    bus.writeData(u32, Bus.ewram_base, 0x12345678);
    bus.writeData(u32, Bus.iwram_base + 0x100, 0x87654321);
    bus.writeData(u32, Dma.base, Bus.iwram_base + 0x100);
    bus.writeData(u32, Dma.base + 4, Bus.ewram_base);
    bus.writeData(u32, Dma.base + 8, 0xA4000001);
    machine.elapsed_cycles = timing.hblank_start - 5;
    bus.display_phase = machine.elapsed_cycles;
    machine.next_display_edge = timing.hblank_start;
    var reference = machine;
    try reference.stepTimed();
    var ctx: Context = .{ .m = &machine, .remaining = 1, .epoch = 0 };
    machine.bus.batch_deadline = machine.next_display_edge;
    stepFn(false, @as(u8, @truncate(instruction >> 20)))(&ctx, instruction);
    try std.testing.expectEqual(@as(u32, 0x12345678), machine.cpu.registers[1]);
    try std.testing.expectEqual(@as(u64, timing.hblank_start + 11), machine.elapsed_cycles);
    try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
    try std.testing.expectEqualDeep(reference.bus, machine.bus);
    try std.testing.expectEqual(reference.elapsed_cycles, machine.elapsed_cycles);
}
