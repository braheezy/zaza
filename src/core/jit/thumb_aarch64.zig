//! AArch64 lowering for Thumb low-register arithmetic and SP-relative word loads.
//! x0 points to registers, w1 holds CPSR and x2 points to the checked stack window.
const max_ops = @import("groups.zig").max_ops;

/// Return the NZCV bits written by a supported guest instruction.
pub fn flags(w: u16) ?u4 {
    if (w >> 11 == 19) return 0;
    if (w < 0x1800) return if (w < 0x0800 and w & 0x7c0 == 0) 12 else 14;
    if (w < 0x2000 or (w >= 0x2800 and w < 0x4000)) return 15;
    if (w < 0x2800) return 12;
    if (w & 0xfc00 == 0x4000) return switch ((w >> 6) & 15) {
        0, 1, 8, 12, 14, 15 => 12,
        9, 10, 11 => 15,
        else => null,
    };
    return null;
}
pub const Builder = struct {
    code: [max_ops * 16 + 32]u32 = undefined,
    len: usize = 0,
    loaded: u8 = 0,
    dirty: u8 = 0,
    pub fn emit(e: *Builder, w: u32) void {
        e.code[e.len] = w;
        e.len += 1;
    }
    pub fn reg(e: *Builder, g: u32, read: bool) u32 {
        const bit = @as(u8, 1) << @intCast(g);
        if (read and e.loaded & bit == 0) e.emit(0xb9400000 | (g << 10) | (g + 3));
        if (!read) e.dirty |= bit;
        e.loaded |= bit;
        return g + 3;
    }
    /// Emit one Thumb operation, materializing only flags observed after this instruction.
    pub fn lower(e: *Builder, op: u16, live: u4) void {
        const w: u32 = op;
        const g = w & 7;
        if (w >> 11 == 19) {
            e.emit(0xb9400040 | ((w & 255) << 10) | e.reg(w >> 8 & 7, false));
            return;
        }
        var dst: u32 = undefined;
        if (w < 0x1800) {
            const src = e.reg(w >> 3 & 7, true);
            dst = e.reg(g, false);
            const shift = w >> 11;
            const n = w >> 6 & 31;
            if (live & 2 != 0) {
                const bit = if (shift == 0) 32 - n else (n + 31) & 31;
                e.emit(0x5300000b | (bit << 16) | (bit << 10) | (src << 5));
                e.emit(0x33000000 | (3 << 16) | (11 << 5) | 1); // bfi w1,w11,#29,#1
            }
            if (shift == 1 and n == 0) {
                e.emit(0x2a1f03e0 | dst); // LSR #32 yields zero.
            } else {
                const amount = if (shift == 2 and n == 0) @as(u32, 31) else n;
                e.emit(0x2a0003e0 | (src << 16) | (shift << 22) | (amount << 10) | dst);
            }
        } else if (w < 0x2000) {
            const a = e.reg(w >> 3 & 7, true);
            const arg = w >> 6 & 7;
            const b = if (w & 0x400 == 0) e.reg(arg, true) else arg;
            dst = e.reg(g, false);
            const base: u32 = if (w & 0x400 == 0) 0x0b000000 | (b << 16) else 0x11000000 | (b << 10);
            e.emit(base | ((w & 0x200) << 21) | (@as(u32, @intFromBool(live != 0)) << 29) | (a << 5) | dst);
        } else if (w < 0x4000) {
            const kind = w >> 11 & 3;
            const r = w >> 8 & 7;
            if (kind == 0) {
                dst = e.reg(r, false);
                e.emit(0x52800000 | ((w & 255) << 5) | dst);
            } else {
                const a = e.reg(r, true);
                dst = if (kind == 1) 31 else e.reg(r, false);
                e.emit(0x11000000 | (@as(u32, @intFromBool(kind != 2)) << 30) | (@as(u32, @intFromBool(live != 0)) << 29) | ((w & 255) << 10) | (a << 5) | dst);
            }
        } else {
            const kind = w >> 6 & 15;
            const b = e.reg(w >> 3 & 7, true);
            const a = if (kind == 9 or kind == 15) @as(u32, 31) else e.reg(g, true);
            dst = if (kind == 8) 11 else if (kind == 10 or kind == 11) 31 else e.reg(g, false);
            var base: u32 = switch (kind) {
                0, 8 => 0x0a000000,
                1 => 0x4a000000,
                9, 10 => 0x4b000000,
                11 => 0x0b000000,
                12 => 0x2a000000,
                14 => 0x0a200000,
                15 => 0x2a200000,
                else => unreachable,
            };
            if (live != 0 and flags(op).? == 15) base |= 1 << 29;
            e.emit(base | (b << 16) | (a << 5) | dst);
        }
        const mask: u32 = if (flags(op).? == 15) live else live & 12;
        if (mask != 0) {
            if (flags(op).? != 15) e.emit(0x6a00001f | (dst << 16) | (dst << 5));
            e.emit(0xd53b420c);
            e.emit(0x4a01018c); // eor w12,w12,w1
            e.emit(0x52a0000d | (mask << 17));
            e.emit(0x0a0d018c);
            e.emit(0x4a0c0021);
        }
    }
    pub fn finish(e: *Builder) void {
        for (0..8) |i| {
            const g: u32 = @intCast(i);
            if (e.dirty & (@as(u8, 1) << @intCast(i)) != 0)
                e.emit(0xb9000000 | (g << 10) | (g + 3));
        }
        e.emit(0x2a0103e0); // MOV w0,w1 (updated CPSR)
        e.emit(0xd65f03c0);
    }
};
