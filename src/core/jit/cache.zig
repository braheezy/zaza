//! Discovers hot IWRAM sequences and validates pipeline, memory and timing before entry.
const std = @import("std");
const arm = @import("../arm.zig");
const Emitter = @import("aarch64.zig").Emitter;
const trace = @import("memory_trace.zig");
const phase_mix = @import("../arm_phase_mix.zig");
const division = @import("../arm_bios_div.zig");
const capacity = 512 * 1024;
pub const max_words = 20;
// Generated arithmetic sees R0–R14 of the active bank. Its low return word
// counts internal MUL cycles. The high word carries NZCV after a flag write.
const Function = *const fn (*[15]u32) callconv(.c) u64;
const platform = @import("platform.zig");
// Darwin's 64-bit pthread_once_t and PTHREAD_ONCE_INIT from the SDK.
const PthreadOnce = extern struct {
    signature: c_long = 0x30B1BCBA,
    opaque_bytes: [8]u8 = @splat(0),
};
extern "c" fn pthread_once(*PthreadOnce, *const fn () callconv(.c) void) c_int;

var cache_once: PthreadOnce = .{};
var cache_key: std.c.pthread_key_t = undefined;
var cache_key_error: std.c.E = .SUCCESS;

fn releaseMacosCache(ptr: *anyopaque) callconv(.c) void {
    const cache: *Cache = @ptrCast(@alignCast(ptr));
    cache.deinit();
    std.c.free(ptr);
}

fn createCacheKey() callconv(.c) void {
    cache_key_error = std.c.pthread_key_create(&cache_key, releaseMacosCache);
}

fn allocMacosCache() ?*Cache {
    if (pthread_once(&cache_once, createCacheKey) != 0) return null;
    if (cache_key_error != .SUCCESS) return null;
    const ptr = std.c.calloc(1, @sizeOf(Cache)) orelse return null;
    if (std.c.pthread_setspecific(cache_key, ptr) != 0) {
        std.c.free(ptr);
        return null;
    }
    return @ptrCast(@alignCast(ptr));
}

// A thread shares its arena across machines. Entries contain no guest pointers and
// validate the live instruction bytes when switching machines or checkpoints.
threadlocal var initialized = false;
threadlocal var local: ?*Cache = null;
pub fn current() ?*Cache {
    if (!initialized) {
        initialized = true;
        const code = platform.alloc(capacity) orelse return null;
        // Both calloc and anonymous mappings provide zeroed cache tables
        // without putting a multi-megabyte Cache temporary on the stack.
        const storage: ?*Cache = if (@import("builtin").os.tag == .macos)
            allocMacosCache()
        else
            @ptrCast(@alignCast(platform.alloc(@sizeOf(Cache))));
        const cache = storage orelse {
            platform.free(code, capacity);
            return null;
        };
        cache.code = code;
        local = cache;
    }
    return local;
}

pub fn releaseThreadCache() void {
    if (@import("builtin").os.tag != .linux or !@import("target.zig").supported) return;
    if (local) |cache| {
        cache.deinit();
        platform.free(@ptrCast(cache), @sizeOf(Cache));
    }
    local = null;
    initialized = false;
}

pub const Cache = struct {
    const warm_threshold = 7;
    const trace_tag = 253;
    const rejected_tag = 254;
    const compiled_tag = 255;
    // Cold slots count visits. A rejected pair is reconsidered when its queue changes.
    tags: [8192]u8 = @splat(0),
    rejected: [8192][2]u32 = undefined,
    entries: [8192]Entry = undefined,
    traces: [64][2]trace.Trace = @splat(@splat(.{})),
    thumb_loops: [32]@import("thumb_loop.zig").Entry = @splat(.{}),
    conditional_loops: [32]@import("conditional_loop.zig").Entry = @splat(.{}),
    blocks: @import("blocks.zig").Store = .{},
    code: [*]u32,
    used: usize = 0,
    published: [4096]u32 = @splat(0),
    disabled: bool = false,

    pub fn init() ?Cache {
        return .{ .code = platform.alloc(capacity) orelse return null };
    }

    pub fn deinit(c: *Cache) void {
        c.blocks.deinit();
        platform.free(c.code, capacity);
    }

    pub noinline fn discover(c: *Cache, bus: anytype, pc: u32, q: [2]u32, slot: usize) void {
        const voices = @import("../arm_stereo_voices.zig");
        // Keep the loop entry queued for the mapped voice batch.
        if (voices.starts(q) and voices.matches(bus, pc)) {
            c.rejected[slot] = q;
            c.tags[slot] = rejected_tag;
            return;
        }
        if ((trace.mayStart(q[0]) or @import("sample_loop.zig").starts(q)) and c.discoverTrace(bus, pc, q, slot)) return;
        c.discoverOrdinary(bus, pc, q, slot);
    }

    noinline fn discoverOrdinary(c: *Cache, bus: anytype, pc: u32, q: [2]u32, slot: usize) void {
        const off = pc & 0x7fff;
        var emitter = Emitter{};
        var words: [max_words]u32 = undefined;
        var n: u32 = 0;
        var head: u32 = 0;
        var tail: u32 = 0;
        var branch: u32 = 0;
        var flag_mask: u32 = 0;
        var accumulates: u32 = 0;
        // A load can reject its address or budget, so it must precede all
        // register writes. A scalar ALU tail can only be followed by a branch.
        while (n < max_words and off + 4 * n + 8 < 0x8000) : (n += 1) {
            const w = if (n < 2) q[n] else bus.iwramWord(pc + 4 * n);
            if (w >> 28 == 15) break;
            if (w & 0x0e000000 == 0x0a000000) {
                branch = w;
                words[n] = w;
                n += 1;
                break;
            }
            if (tail != 0) break;
            if (n == 0 and w & (1 << 20) != 0 and (w >> 12) & 15 != 15 and
                ((w & 0x0c000000 == 0x04000000 and w & 0x02000010 != 0x02000010) or
                    (w & 0x0e000090 == 0x90 and w & 0x60 != 0)))
            {
                head = w;
            } else if (emitter.lowerAccumulate(w)) {
                accumulates += 1;
            } else if (!emitter.lowerOrdinary(w, &flag_mask)) {
                if (!arm.nativeAluTail(w)) break;
                tail = w;
            }
            words[n] = w;
        }
        if (n < 2) {
            c.rejected[slot] = q;
            c.tags[slot] = rejected_tag;
            return;
        }
        const body = emitter.len != 0;
        const function = if (body) function: {
            emitter.finishWithInternalCycles(accumulates);
            break :function @as(Function, @ptrCast(c.publish(emitter.code[0..emitter.len]) orelse return));
        } else null;
        c.entries[slot] = .{
            .words = words,
            .length = n,
            .max_cycles = n + 4 * emitter.multiplies + accumulates + @as(u32, @intFromBool(branch != 0)) * 2,
            .flag_mask = flag_mask,
            .head = head,
            .tail = tail,
            .branch = branch,
            .call = function,
        };
        c.tags[slot] = compiled_tag;
    }

    noinline fn discoverTrace(c: *Cache, bus: anytype, pc: u32, queue: [2]u32, slot: usize) bool {
        var emitter = @import("aarch64.zig").TraceEmitter{};
        const compiled = trace.compile(&emitter, bus, pc, queue) orelse return false;
        const dest = c.publish(emitter.code[0..emitter.len]) orelse return true;
        // Keep both recent versions of code that a guest patches between calls.
        const pair = &c.traces[slot % c.traces.len];
        pair[1] = pair[0];
        pair[0] = compiled;
        pair[0].function = @ptrCast(dest);
        c.tags[slot] = trace_tag;
        return true;
    }

    pub fn publish(c: *Cache, words: []const u32) ?[*]u32 {
        var buffer: @import("target.zig").Code = .{};
        const code = buffer.lower(words) orelse return null;
        // Patched guest blocks can lower to the same native body. The hash
        // only selects a candidate. Compare every word before reusing it.
        const index = std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(code)) % c.published.len;
        const end = c.published[index];
        if (end != 0 and end >= code.len) {
            const previous = c.code[end - code.len .. end];
            if (std.mem.eql(u32, previous, code)) return previous.ptr;
        }
        if (c.used + code.len > capacity / 4) {
            // No generated calls are active during discovery.
            @memset(&c.tags, 0);
            @memset(&c.published, 0);
            for (&c.traces) |*pair| for (pair) |*t| {
                t.length = 0;
            };
            @memset(&c.thumb_loops, .{});
            @memset(&c.conditional_loops, .{});
            c.used = 0;
        }
        const dest = c.code[c.used..][0..code.len];
        if (!platform.publish(dest.ptr, code, c.code, capacity)) {
            @memset(&c.tags, 0);
            c.disabled = true;
            return null;
        }
        c.used += dest.len;
        c.published[index] = @intCast(c.used);
        return dest.ptr;
    }
};

test "Linux JIT shares a thread cache until explicit release and can restart" {
    if (@import("builtin").os.tag != .linux or !@import("target.zig").supported) return error.SkipZigTest;
    defer releaseThreadCache();
    const first = current() orelse return error.CannotMapNativeCode;
    first.disabled = true;
    try std.testing.expect(current().? == first);
    releaseThreadCache();
    releaseThreadCache();
    try std.testing.expect(local == null);
    const fresh = current() orelse return error.CannotMapNativeCode;
    try std.testing.expect(!fresh.disabled);
    try std.testing.expectEqual(0, fresh.used);
}

test "recycling the native arena invalidates published bodies and both Thumb loop tables" {
    if (!@import("target.zig").supported) return error.SkipZigTest;
    const cache = try std.testing.allocator.create(Cache);
    defer std.testing.allocator.destroy(cache);
    cache.* = Cache.init() orelse return error.CannotMapNativeCode;
    defer cache.deinit();
    const body = [_]u32{ 0x52800000, 0xd65f03c0 };
    const first = cache.publish(&body) orelse return error.CannotPublishNativeCode;
    const size = cache.used;
    const second = cache.publish(&body) orelse return error.CannotPublishNativeCode;
    try std.testing.expect(first == second);
    try std.testing.expectEqual(size, cache.used);
    cache.thumb_loops[1].len = 16;
    cache.conditional_loops[2].len = 18;
    cache.used = capacity / 4;
    _ = cache.publish(&.{0xd65f03c0}) orelse return error.CannotPublishNativeCode;
    const start = cache.used;
    const fresh = cache.publish(&body) orelse return error.CannotPublishNativeCode;
    try std.testing.expect(fresh == cache.code + start);
    try std.testing.expectEqual(size, cache.used - start);
    try std.testing.expectEqual(@as(usize, 0), cache.thumb_loops[1].len);
    try std.testing.expectEqual(@as(usize, 0), cache.conditional_loops[2].len);
}

const Entry = struct {
    words: [max_words]u32,
    length: u32,
    max_cycles: u32,
    head: u32,
    tail: u32,
    branch: u32,
    flag_mask: u32,
    call: ?Function,

    inline fn matches(e: *const Entry, queue: [2]u32, following: []const u8) bool {
        if (@as(u64, @bitCast(queue)) != @as(u64, @bitCast(e.words[0..2].*))) return false;
        const expected = std.mem.asBytes(&e.words);
        switch (e.length) {
            2 => return true,
            inline 3...6 => |length| {
                const bytes = (length - 2) * 4;
                const Word = std.meta.Int(.unsigned, bytes * 8);
                return std.mem.readInt(Word, following[0..bytes], .little) ==
                    std.mem.readInt(Word, expected[8..][0..bytes], .little);
            },
            else => return std.mem.eql(u8, following[0 .. 4 * (e.length - 2)], expected[8..][0 .. 4 * (e.length - 2)]),
        }
    }
};

pub inline fn execute(c: *Cache, cpu: anytype, bus: anytype, q: *[2]u32, limit: usize, budget: u64) ?trace.Run {
    if (c.disabled) return null;
    const pc = cpu.instruction_address;
    const off = pc & 0x7fff;
    const slot = off >> 2;
    const tag = c.tags[slot];
    if (tag != Cache.compiled_tag) {
        switch (tag) {
            0...Cache.warm_threshold - 1 => c.tags[slot] += 1,
            Cache.warm_threshold => c.discover(bus, pc, q.*, slot),
            Cache.trace_tag => return executeTrace(c, cpu, bus, q, limit, budget, slot),
            Cache.rejected_tag => if (@as(u64, @bitCast(c.rejected[slot])) != @as(u64, @bitCast(q.*))) {
                c.tags[slot] = 0;
            },
            else => unreachable,
        }
        return null;
    }
    const e = &c.entries[slot];
    const n = e.length;
    if (limit < n or budget < e.max_cycles) return null;
    // The first two instructions may already be stale in the guest pipeline.
    if (!e.matches(q.*, bus.iwram[off + 8 ..])) {
        c.tags[slot] = 0;
        return null;
    }
    var dest = pc + 4 * n;
    var taken_dest: u32 = undefined;
    if (e.branch != 0) {
        const offset: i24 = @bitCast(@as(u24, @truncate(e.branch)));
        taken_dest = dest +% 4 +% @as(u32, @bitCast(@as(i32, offset) * 4));
        if (taken_dest >> 24 != 3 or (taken_dest +% 4) >> 24 != 3) return null;
    }
    var extra: u32 = 0;
    if (e.head != 0) extra = arm.nativeLoad(cpu, bus, e.head, budget - e.max_cycles) orelse return null;
    const result: u64 = if (e.call) |function| callArithmetic(cpu, function) else 0;
    const internal: u32 = @truncate(result);
    cpu.cpsr = (cpu.cpsr & ~e.flag_mask) | (@as(u32, @truncate(result >> 32)) & e.flag_mask);
    cpu.internal_cycles += internal;
    if (e.tail != 0) {
        cpu.instruction_address = dest - 4 - @as(u32, @intFromBool(e.branch != 0)) * 4;
        arm.nativeAlu(cpu, e.tail);
    }
    if (e.branch != 0 and arm.nativeCondition(cpu, e.branch)) {
        if (e.branch & (1 << 24) != 0) cpu.writeGeneralRegister(14, dest);
        dest = taken_dest;
        extra += 2;
        if (e.branch == phase_mix.backedge) {
            cpu.instruction_address = dest;
            q.* = .{ bus.iwramWord(dest), bus.iwramWord(dest + 4) };
            const cycles = @as(u64, n) + internal + extra;
            const mixed = phase_mix.repeat(cpu, bus, dest, q.*, limit - n, budget - cycles);
            return .{ .steps = n + mixed.steps, .cycles = cycles + mixed.cycles };
        }
        const target = [2]u32{ bus.iwramWord(dest), bus.iwramWord(dest + 4) };
        if (division.startsUnrolled(target) and cpu.mode() != .irq) {
            cpu.instruction_address = dest;
            q.* = target;
            const cycles = @as(u64, n) + internal + extra;
            const part = division.unrolled(cpu, bus, q, limit - n, budget - cycles);
            return .{ .steps = n + part.steps, .cycles = cycles + part.cycles };
        }
    }
    cpu.instruction_address = dest;
    q.* = .{ bus.iwramWord(dest), bus.iwramWord(dest + 4) };
    return .{ .steps = n, .cycles = n + internal + extra };
}

noinline fn executeTrace(c: *Cache, cpu: anytype, bus: anytype, queue: *[2]u32, limit: usize, budget: u64, slot: usize) ?trace.Run {
    const following = bus.iwram[(cpu.instruction_address & 0x7fff) + 8 ..];
    for (&c.traces[slot % c.traces.len]) |*t| {
        if (!t.matches(queue.*, following)) continue;
        if (runTrace(t, cpu, bus, queue, limit, budget)) |run| {
            t.consecutive_misses = 0;
            return run;
        }
        // The instruction pattern alone cannot tell whether its live addresses and
        // event budgets suit native execution. Reuse the ordinary block for this PC.
        // Keep a validated IRQ trace warm across short device intervals.
        if (cpu.mode() == .irq and limit < t.length) return null;
        if (cpu.mode() == .irq and t.sample != null) return null;
        t.consecutive_misses += 1;
        if (t.consecutive_misses == 32) {
            t.consecutive_misses = 0;
            c.discoverOrdinary(bus, cpu.instruction_address, queue.*, slot);
        }
        return null;
    }
    c.tags[slot] = 0;
    return null;
}

// Generated bodies address a contiguous register file. Expose the IRQ bank only
// while the body runs. Interpreter helpers resolve banked operands themselves.
fn swapIrqBank(cpu: anytype) void {
    const saved = cpu.registers[13..15].*;
    cpu.registers[13..15].* = cpu.banked.irq;
    cpu.banked.irq = saved;
}

inline fn callArithmetic(cpu: anytype, function: Function) u64 {
    if (cpu.mode() != .irq) return function(&cpu.registers);
    swapIrqBank(cpu);
    defer swapIrqBank(cpu);
    return function(&cpu.registers);
}

inline fn runTrace(t: *const trace.Trace, cpu: anytype, bus: anytype, queue: *[2]u32, limit: usize, budget: u64) ?trace.Run {
    if (cpu.mode() != .irq) return t.run(cpu, bus, queue, limit, budget);
    swapIrqBank(cpu);
    defer swapIrqBank(cpu);
    return t.run(cpu, bus, queue, limit, budget);
}
