//! Lower counted Thumb loops with ROM byte reads and a work-RAM accumulator.
//! Guards precede all externally visible writes. A rejected iteration resumes at its first opcode.
const std = @import("std");
const timing = @import("../timing.zig");
const Thumb = @import("thumb_aarch64.zig");
const Native = @import("cache.zig");
pub const min_ops = 6;
pub const max_ops = 24;
const Beat = enum { alu, rom_byte, ram_load, ram_store, multiply };
const Body = *const fn (*[15]u32, u32, *[4]u8, [*]const u8, u32) callconv(.c) u64;
const Cost = struct { fetch: u16 = 0, total: u16 = 0 };
pub const Entry = struct {
    bytes: [2 * max_ops]u8 = undefined,
    len: usize = 0,
    body: ?Body = null,
    beats: [max_ops]Beat = undefined,
    base: u3 = 0,
    waitcnt: ?u16 = null,
    costs: [2][4]Cost = undefined,
};

fn compile(entry: *Entry, cache: *Native.Cache, bytes: []const u8) void {
    var plan: Entry = .{};
    const n = bytes.len / 2;
    var e = Thumb.Builder{};
    e.emit(0xaa0303ee); // Preserve the ROM base and length outside the guest registers.
    e.emit(0x2a0403ef);
    var failure: [2]usize = undefined;
    var sample = false;
    var multiply = false;
    var load = false;
    var store = false;
    for (0..n) |i| {
        const w: u32 = std.mem.readInt(u16, bytes[2 * i ..][0..2], .little);
        const g = w & 7;
        const base = w >> 3 & 7;
        plan.beats[i] = .alu;
        if (i == n - 1) {
            if (w >> 8 != 0xd1 or !sample or !load or !store or !multiply) break;
            e.emit(0xb9000051); // STR w17,[x2] (commit the deferred store)
            e.finish();
            e.len -= 1;
            e.emit(0xaa108000); // ORR x0,x0,x16,LSL #32 (original MUL operand)
            e.emit(0xd65f03c0);
            for (failure) |branch| e.code[branch] |= @as(u32, @intCast(e.len - branch)) << 5;
            e.emit(0x52800000);
            e.emit(0xd65f03c0);
            plan.body = @ptrCast(cache.publish(e.code[0..e.len]) orelse break);
        } else if (i == n - 2) {
            if (w & 0xf8ff != 0x2800 or !sample) break;
            const r = e.reg(w >> 8 & 7, true);
            failure[1] = e.len;
            e.emit(0x34000000 | r); // The interpreter handles the untaken exit.
            e.lower(@intCast(w), 15);
        } else if (w & 0xffc0 == 0x7800 and !sample) {
            const addr = e.reg(base, true);
            e.emit(0x5205000b | (addr << 5)); // EOR w11,addr,#0x08000000
            e.emit(0x6b0f017f);
            failure[0] = e.len;
            e.emit(0x54000002);
            e.emit(0x386b49c0 | e.reg(g, false));
            sample = true;
            plan.beats[i] = .rom_byte;
        } else if (w & 0xffc0 == 0x6800 and !load and !store) {
            if (e.dirty & (@as(u8, 1) << @intCast(base)) != 0) break;
            plan.base = @intCast(base);
            e.emit(0xb9400040 | e.reg(g, false));
            load = true;
            plan.beats[i] = .ram_load;
        } else if ((w & 0xffc0 == 0x6000 or w & 0xf800 == 0xc000) and load and !store) {
            const multiple = w & 0xf800 == 0xc000;
            const b = if (multiple) w >> 8 & 7 else base;
            if (b != plan.base or e.dirty & (@as(u8, 1) << @intCast(b)) != 0) break;
            const list: u8 = @truncate(w);
            if (multiple and @popCount(list) != 1) break;
            const r = e.reg(if (multiple) @ctz(list) else g, true);
            e.emit(0x2a0003f1 | (r << 16)); // Preserve the stored word until every guard passes.
            if (multiple) {
                const src = e.reg(b, true);
                e.emit(0x11001000 | (src << 5) | e.reg(b, false));
            }
            store = true;
            plan.beats[i] = .ram_store;
        } else if (w & 0xffc0 == 0x4340 and !multiply) {
            const a = e.reg(g, true);
            const b = e.reg(base, true);
            e.emit(0x2a0003f0 | (a << 16));
            e.emit(0x1b007c00 | (b << 16) | (a << 5) | e.reg(g, false));
            multiply = true;
            plan.beats[i] = .multiply;
        } else if (w < 0x4000 or (w & 0xfc00 == 0x4000 and Thumb.flags(@intCast(w)) != null)) {
            e.lower(@intCast(w), 0);
        } else break;
    }
    plan.len = bytes.len;
    @memcpy(plan.bytes[0..bytes.len], bytes);
    entry.* = plan;
}

// A taken branch resets the fetch stream. Tabulate one full iteration for each MUL latency and RAM bank.
fn costs(e: *Entry, pc: u32, waitcnt: u16, first: u8, seq: u8) void {
    for (&e.costs, 0..) |*bank, region| for (bank, 1..) |*out, mul| {
        const ram: u8 = if (region == 0) 6 else 1;
        const prefetch = waitcnt & 0x4000 != 0;
        var fifo: timing.CartridgePrefetch = if (prefetch) .{ .next_address = pc + 4, .halfword_cycles = seq } else .{};
        var nonseq = false;
        out.* = .{};
        for (e.beats[0 .. e.len / 2], 0..) |beat, i| {
            const addr = pc + 4 + @as(u32, @intCast(i * 2));
            var fetch = if (nonseq) first else seq;
            if (prefetch) fetch = fifo.fetch(u16, addr, .sequential, fetch, seq, first, nonseq);
            if (i + 1 == e.len / 2) fetch += if (prefetch) fifo.refill(u16, pc, first, seq) else first + seq;
            const other: u8 = switch (beat) {
                .alu => 0,
                .multiply => @intCast(mul),
                .ram_load => ram + 1,
                .ram_store => ram,
                .rom_byte => 1 + fifo.stop() + first,
            };
            fifo.advance(other);
            nonseq = other != 0;
            out.fetch += fetch;
            out.total += fetch + other;
        }
    };
    e.waitcnt = waitcnt;
}

pub const Run = struct { steps: usize = 0, cycles: u64 = 0, fetch: u64 = 0 };

pub noinline fn run(cpu: anytype, bus: anytype, pc: u32, bytes: []const u8, limit: usize, budget: u64, first: u8, seq: u8) Run {
    const n = bytes.len / 2;
    if (n < min_ops or n > max_ops or limit < n or budget < n or pc >> 25 != 4 or
        (pc & 0x1ffff) + bytes.len + 4 >= 0x20000 or bus.hasCartridgeGpio() or bus.matrix != null) return .{};
    const cache = Native.current() orelse return .{};
    if (cache.disabled) return .{};
    const e = &cache.thumb_loops[(pc >> 1) % cache.thumb_loops.len];
    if (e.len != bytes.len or !std.mem.eql(u8, e.bytes[0..bytes.len], bytes)) compile(e, cache, bytes);
    const body = e.body orelse return .{};
    if (e.waitcnt != bus.waitcnt) costs(e, pc, bus.waitcnt, first, seq);
    var r: Run = .{};
    while (limit - r.steps >= n) {
        const addr = cpu.registers[e.base];
        const region = addr >> 24;
        if ((region != 2 and region != 3) or addr & 3 != 0) break;
        const row = &e.costs[region - 2];
        var bound: u16 = 0;
        for (row) |cost| bound = @max(bound, cost.total);
        if (budget - r.cycles <= bound) break;
        const ptr = bus.workRamBytes(u32, addr) orelse break;
        const result = body(&cpu.registers, cpu.cpsr, ptr, bus.rom.ptr, @intCast(@min(bus.rom.len, 0x02000000)));
        if (result == 0) break;
        cpu.cpsr = @truncate(result);
        const mul = timing.multiplyCycles(@truncate(result >> 32), true);
        const cost = row[mul - 1];
        cpu.internal_cycles += 2 + mul;
        if (region == 3) {
            bus.iwram_data_cycles += 2;
            bus.iwram_bus_word = std.mem.readInt(u32, ptr, .little);
        }
        r.steps += n;
        r.cycles += cost.total;
        r.fetch += cost.fetch;
    }
    return r;
}
