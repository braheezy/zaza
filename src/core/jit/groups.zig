//! Groups directly lowered instructions when every fetch and stack beat fits before the next event.
const std = @import("std");
const Machine = @import("../machine.zig");
const timing = @import("../timing.zig");
const Arm = @import("aarch64.zig").Emitter;
const Thumb = @import("thumb_aarch64.zig");
pub const max_ops = 16;

/// Reject cold entry points before accessing the native block table.
pub inline fn mayStart(word: u32, is_thumb: bool) bool {
    if (is_thumb) return Thumb.flags(@truncate(word)) != null;
    return word >> 28 == 14 and word & 0x0c000000 == 0 and word >> 12 & 15 != 15;
}

pub const Group = struct {
    count: u8 = 0,
    loads: u8 = 0,
    last_load: bool = false,
    largest_offset: u16 = 0,
    last_load_offset: u16 = 0,
    touched: u16 = 0,
    arm_flags: bool = false,
    body: ?*align(4) const anyopaque = null,
};

pub const Lowering = struct {
    code: [max_ops * 16 + 32]u32 = undefined,
    len: usize = 0,

    /// Lower arithmetic and checked stack loads into a register-resident prefix.
    pub fn compile(out: *Lowering, group: *Group, bytes: []const u8, is_thumb: bool) void {
        group.* = .{};
        if (!is_thumb) {
            var emit = Arm{};
            while (group.count < max_ops and 4 * (@as(usize, group.count) + 3) <= bytes.len) {
                const w = std.mem.readInt(u32, bytes[4 * @as(usize, group.count) ..][0..4], .little);
                // Multiplication has operand-dependent internal cycles.
                if (w & 0x0fc000f0 == 0x00000090) break;
                // A rejected instruction may have already emitted operand loads.
                const len = emit.len;
                const loaded = emit.loaded;
                const dirty = emit.dirty;
                if (!emit.lower(w)) {
                    emit.len = len;
                    emit.loaded = loaded;
                    emit.dirty = dirty;
                    break;
                }
                group.count += 1;
            }
            if (group.count < 2) {
                group.count = 0;
                return;
            }
            group.arm_flags = emit.flags;
            group.touched = emit.loaded;
            emit.finish();
            @memcpy(out.code[0..emit.len], emit.code[0..emit.len]);
            out.len = emit.len;
            return;
        }
        var words: [max_ops]u16 = undefined;
        while (group.count < max_ops and 2 * (@as(usize, group.count) + 3) <= bytes.len) {
            const word = std.mem.readInt(u16, bytes[2 * @as(usize, group.count) ..][0..2], .little);
            _ = Thumb.flags(word) orelse break;
            words[group.count] = word;
            group.last_load = word >> 11 == 19;
            if (group.last_load) {
                group.loads += 1;
                group.last_load_offset = (word & 255) * 4;
                group.largest_offset = @max(group.largest_offset, (word & 255) * 4);
            }
            group.count += 1;
        }
        if (group.count < 2) {
            group.count = 0;
            return;
        }
        var lives: [max_ops]u4 = undefined;
        var needed: u4 = 15;
        for (0..group.count) |j| {
            const i = group.count - 1 - j;
            const changed = Thumb.flags(words[i]).?;
            lives[i] = needed & changed;
            needed &= ~changed;
        }
        var emit = Thumb.Builder{};
        for (words[0..group.count], lives[0..group.count]) |word, live| emit.lower(word, live);
        emit.finish();
        @memcpy(out.code[0..emit.len], emit.code[0..emit.len]);
        out.len = emit.len;
    }
};

/// Charge predictable bus cycles and publish the live lookahead after the native group.
pub fn run(m: *Machine, g: *const Group, limit: usize) bool {
    const n: u32 = g.count;
    if (limit < n) return false;
    const cpu = &m.cpu;
    const bus = &m.bus;
    const pc = cpu.instruction_address;
    const is_thumb = !cpu.inArmState();
    const width: u32 = if (is_thumb) 2 else 4;
    const end = pc + n * width;
    const bios = pc < @TypeOf(bus.*).bios_size_bytes;
    const rom_offset = pc & 0x01ffffff;
    const backing = if (bios) (bus.bios orelse return false)[pc..] else bus.rom[rom_offset..];
    if (backing.len < width * (n + 2)) return false;
    if (bios and is_thumb) return false;
    if (!is_thumb and cpu.mode() != .user and cpu.mode() != .system) {
        if (g.touched & 0x6000 != 0 or (g.touched & 0x1f00 != 0 and cpu.mode() == .fiq)) return false;
        if (cpu.savedStatusIndex() == null) return false;
    }
    var stack: usize = 0;
    if (g.loads != 0) {
        const sp = cpu.readRegister(13);
        stack = sp & 0x7fff;
        if (sp >> 24 != 3 or sp & 3 != 0 or stack + g.largest_offset + 4 > bus.iwram.len) return false;
    }
    var fetch: u64 = n;
    if (!bios) {
        if (bus.prefetchEnabled() or pc >> 17 != (end + width) >> 17) return false;
        const window: u2 = @truncate(pc >> 25);
        const misses: u32 = @as(u32, g.loads) + @intFromBool(bus.next_fetch_nonsequential) - @intFromBool(g.last_load);
        fetch = if (is_thumb) cost(u16, bus.waitcnt, window, n, misses) else cost(u32, bus.waitcnt, window, n, misses);
    }
    const cycles = fetch + 2 * @as(u64, g.loads);
    if (cycles >= bus.batch_deadline - m.elapsed_cycles) return false;
    if (is_thumb) {
        const body: *const fn (*[15]u32, u32, [*]const u8) callconv(.c) u32 = @ptrCast(g.body.?);
        cpu.cpsr = body(&cpu.registers, cpu.cpsr, bus.iwram[stack..].ptr);
        const pair = std.mem.readInt(u32, backing[n * width ..][0..4], .little);
        cpu.pipeline = .{ pair & 0xffff, pair >> 16 };
        bus.prefetch_word = (pair >> 16) * 0x10001;
    } else {
        const body: *const fn (*[15]u32) callconv(.c) u64 = @ptrCast(g.body.?);
        const result = body(&cpu.registers);
        if (g.arm_flags) cpu.cpsr = cpu.cpsr & 0x0fffffff | @as(u32, @truncate(result >> 32));
        const pair = std.mem.readInt(u64, backing[n * width ..][0..8], .little);
        cpu.pipeline = .{ @truncate(pair), @truncate(pair >> 32) };
        bus.prefetch_word = @truncate(pair >> 32);
    }
    cpu.instruction_address = end;
    if (bios) {
        bus.bios_fetch_word = bus.prefetch_word;
        bus.cartridge_prefetch = .{};
    } else {
        bus.rom_fetch_cycles += fetch;
        bus.cartridge_prefetch.advance(2 * @as(u64, g.loads));
    }
    bus.next_fetch_nonsequential = g.last_load;
    bus.next_rom_data_address = null;
    bus.dma_bus_word = null;
    bus.iwram_data_cycles += g.loads;
    if (g.loads != 0) bus.iwram_bus_word = std.mem.readInt(u32, bus.iwram[stack + g.last_load_offset ..][0..4], .little);
    cpu.internal_cycles += g.loads;
    bus.cpu_internal_cycles += g.loads;
    bus.bus_cycles += fetch + g.loads;
    m.elapsed_cycles += cycles;
    bus.deferred_cycles += cycles;
    return true;
}

fn cost(comptime T: type, waitcnt: u16, window: u2, n: u32, misses: u32) u64 {
    return (n - misses) * timing.gamePakAccessCycles(T, .sequential, waitcnt, window) +
        misses * timing.gamePakAccessCycles(T, .nonsequential, waitcnt, window);
}
