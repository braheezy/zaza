//! Translate counted Thumb loops with conditional byte stores or read-only work RAM scans.
//! Each path charges its own fetches and refills. Guard failures leave the iteration unstarted.
const std = @import("std");
const timing = @import("../timing.zig");
const Thumb = @import("thumb_aarch64.zig");
const Native = @import("cache.zig");
const Loop = @import("thumb_loop.zig");
pub const Body = *const fn (*[15]u32, u32, [*]u8, [*]const u8, u32, [*]const u8) callconv(.c) u64;
const Path = struct { steps: u16 = 0, fetch: u16 = 0, cycles: u16 = 0, internal: u16 = 0 };
pub const Entry = struct {
    bytes: [2 * Loop.max_ops]u8 = undefined,
    len: usize = 0,
    body: ?Body = null,
    costs: [2]Path = undefined,
    pc: u32 = 0,
    // For a scan, costs are indexed by RAM bank and literals are relative to aligned PC.
    literal_end: ?usize = null,
    waitcnt: ?u16 = null,
};

fn word(bytes: []const u8, i: usize) u16 {
    return std.mem.readInt(u16, bytes[2 * i ..][0..2], .little);
}

pub fn candidate(bytes: []const u8) bool {
    const first = word(bytes, 0) & 0xf800;
    return (first == 0x4800 or first == 0x7800 or word(bytes, 1) & 0xf800 == 0x7800) and
        compare(word(bytes, bytes.len / 2 - 2));
}

fn compare(op: u16) bool {
    return op & 0xf800 == 0x2800 or op & 0xffc0 == 0x4280;
}

fn patchBranch(e: *Thumb.Builder, at: usize) void {
    e.code[at] |= @as(u32, @intCast(e.len - at)) << 5;
}

const Guards = struct {
    sites: [4]usize = undefined, // One ROM bound, one RAM bound, and two alternative loop exits.
    count: usize = 0,

    fn reject(g: *Guards, e: *Thumb.Builder, cond: u32) void {
        g.sites[g.count] = e.len;
        g.count += 1;
        e.emit(0x54000000 | cond);
    }
};

/// Generate both sides of a forward conditional branch, sharing the registers loaded before it.
fn compile(bytes: []const u8, cache: *Native.Cache) ?Body {
    const n = bytes.len / 2;
    const last = word(bytes, n - 1);
    if (last & 255 != 255 - n or (last >> 8 != 0xdb and last >> 8 != 0xd3)) return null;
    var e: Thumb.Builder = .{};
    var guards: Guards = .{};
    e.emit(0xaa0303ee); // x14 = cartridge base
    e.emit(0x2a0403ef); // w15 = cartridge length
    var load = false;
    var store = false;
    var split: ?usize = null;
    var join: usize = 0;
    var loaded: u8 = 0;
    var dirty: u8 = 0;
    var skipped = false;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const op = word(bytes, i);
        if (i == n - 1) {
            if (!store or split == null) return null;
            guards.reject(&e, (op >> 8 & 15) ^ 1); // Let the stream retire the untaken loop exit.
            if (!skipped) e.emit(0x38314850); // STRB w16,[x2,w17,UXTW]
            e.finish();
            if (skipped) {
                e.len -= 1;
                e.emit(0xb2600000); // ORR x0,x0,#0x100000000 (taken inner branch)
                e.emit(0xd65f03c0);
                break;
            }
            patchBranch(&e, split.?);
            e.loaded = loaded;
            e.dirty = dirty;
            i = join - 1;
            skipped = true;
        } else if (op & 0xf000 == 0xd000) {
            if (!load or split != null or !compare(word(bytes, i - 1)) or op >> 8 & 15 >= 14) return null;
            join = i + 2 + (op & 255);
            if (join > n - 2) return null;
            loaded = e.loaded;
            dirty = e.dirty;
            split = e.len;
            e.emit(0x54000000 | @as(u32, op >> 8 & 15));
        } else if (op & 0xf800 == 0x7800) {
            if (load or split != null) return null;
            load = true;
            const base = e.reg(op >> 3 & 7, true);
            e.emit(0x1100000b | (@as(u32, op >> 6 & 31) << 10) | (base << 5)); // ADD w11,base,#offset
            e.emit(0x5205016b); // EOR w11,w11,#0x08000000
            e.emit(0x6b0f017f); // CMP w11,w15
            guards.reject(&e, 2);
            e.emit(0x386b49c0 | e.reg(op & 7, false)); // LDRB dst,[x14,w11,UXTW]
        } else if (op & 0xf800 == 0x7000) {
            if (store or split == null or i >= join) return null;
            store = true;
            const base = e.reg(op >> 3 & 7, true);
            e.emit(0x11000011 | (@as(u32, op >> 6 & 31) << 10) | (base << 5));
            e.emit(0x52070231); // EOR w17,w17,#0x02000000
            e.emit(0x7141023f); // CMP w17,#0x40,LSL #12 (canonical 256 KiB EWRAM)
            guards.reject(&e, 2);
            e.emit(0x2a0003f0 | (e.reg(op & 7, true) << 16)); // Hold the byte until the exit guard passes.
        } else {
            if (op >= 0x4400 or Thumb.flags(op) == null) return null;
            // Both branches immediately follow a compare which completely defines NZCV.
            const feeds_branch = word(bytes, i + 1) & 0xf000 == 0xd000;
            if (feeds_branch and !compare(op)) return null;
            e.lower(op, if (feeds_branch) 15 else 0);
        }
    }
    for (guards.sites[0..guards.count]) |site| patchBranch(&e, site);
    e.emit(0x52800000);
    e.emit(0xd65f03c0);
    return @ptrCast(cache.publish(e.code[0..e.len]) orelse return null);
}

/// Every successful iteration starts and ends immediately after a taken cartridge backedge.
fn pathCost(bytes: []const u8, pc: u32, first: u8, seq: u8, prefetch: bool, skip: bool, scan_bank: ?u8) Path {
    var fifo: timing.CartridgePrefetch = if (prefetch) .{ .next_address = pc + 4, .halfword_cycles = seq } else .{};
    var nonseq = false;
    var path: Path = .{};
    var i: usize = 0;
    while (i < bytes.len / 2) {
        const op = word(bytes, i);
        const addr = pc + 4 + @as(u32, @intCast(2 * i));
        const miss = if (nonseq) first else seq;
        var fetch = if (prefetch) fifo.fetch(u16, addr, .sequential, miss, seq, first, nonseq) else miss;
        i += 1;
        if (op & 0xf000 == 0xd000 and (i == bytes.len / 2 or skip)) {
            const target = if (i == bytes.len / 2) pc else blk: {
                i += 1 + (op & 255);
                break :blk pc + @as(u32, @intCast(2 * i));
            };
            fetch += if (prefetch) fifo.refill(u16, target, first, seq) else first + seq;
        }
        const other: u8 = switch (op & 0xf800) {
            0x4800 => first + seq + fifo.stop() + 1,
            0x7800 => if (scan_bank) |bank| timing.ramAccessCycles(u8, bank) + 1 else first + fifo.stop() + 1,
            0x7000 => timing.ramAccessCycles(u8, 2),
            else => 0,
        };
        fifo.advance(other);
        nonseq = other != 0;
        if (op & 0xf800 == 0x7800 or op & 0xf800 == 0x4800) path.internal += 1;
        path.steps += 1;
        path.fetch += fetch;
        path.cycles += fetch + other;
    }
    return path;
}

pub noinline fn run(cpu: anytype, bus: anytype, pc: u32, bytes: []const u8, limit: usize, budget: u64, first: u8, seq: u8) Loop.Run {
    if (pc >> 25 != 4 or (pc & 0x1ffff) + bytes.len + 4 >= 0x20000 or bus.hasCartridgeGpio() or bus.matrix != null or
        limit < bytes.len / 2 or budget <= bytes.len / 2) return .{};
    const cache = Native.current() orelse return .{};
    if (cache.disabled) return .{};
    const e = &cache.conditional_loops[(pc >> 1) % cache.conditional_loops.len];
    if (e.pc != pc or e.len != bytes.len or !std.mem.eql(u8, e.bytes[0..bytes.len], bytes)) {
        const body = compile(bytes, cache); // Publishing can recycle the arena and clear every entry.
        const scan = if (body == null) @import("thumb_scan.zig").compile(pc, bytes, cache) else null;
        e.* = .{
            .pc = pc,
            .len = bytes.len,
            .body = if (scan) |plan| plan.body else body,
            .literal_end = if (scan) |plan| plan.literal_end else null,
        };
        @memcpy(e.bytes[0..bytes.len], bytes);
    }
    const body = e.body orelse return .{};
    const literal_base = pc & 0x01ff_fffc;
    const rom = if (e.literal_end) |end| blk: {
        if (literal_base + end > @min(bus.rom.len, 0x0200_0000)) return .{};
        break :blk bus.rom.ptr + literal_base;
    } else bus.rom.ptr;
    if (e.waitcnt != bus.waitcnt) {
        for (&e.costs, 0..) |*cost, i| {
            const bank: ?u8 = if (e.literal_end != null) @intCast(2 + i) else null;
            cost.* = pathCost(bytes, pc, first, seq, bus.prefetchEnabled(), bank != null or i != 0, bank);
        }
        e.waitcnt = bus.waitcnt;
    }
    var r: Loop.Run = .{};
    while (limit - r.steps >= e.costs[0].steps and budget - r.cycles > @max(e.costs[0].cycles, e.costs[1].cycles)) {
        const result = body(&cpu.registers, cpu.cpsr, &bus.ewram, rom, @intCast(@min(bus.rom.len, 0x02000000)), &bus.iwram);
        if (result == 0) break;
        const path: u1 = @truncate(result >> 32);
        const cost = e.costs[path];
        cpu.cpsr = @truncate(result);
        cpu.internal_cycles += cost.internal;
        if (e.literal_end != null and path == 1) {
            bus.iwram_data_cycles += 1;
            const lane: u2 = @truncate(result >> 33);
            const value: u8 = @truncate(result >> 35);
            bus.noteIwramAccess(u8, lane, value);
        }
        r.cycles += cost.cycles;
        r.fetch += cost.fetch;
        r.steps += cost.steps;
    }
    return r;
}
