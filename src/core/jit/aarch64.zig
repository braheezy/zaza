//! Emits leaf AArch64 functions for unbanked ARM arithmetic.
const std = @import("std");
pub const max_trace_words = 64;
pub const Emitter = Builder(@import("cache.zig").max_words);
pub const TraceEmitter = Builder(max_trace_words);

fn Builder(comptime max_words: usize) type {
    return struct {
        const Self = @This();
        // Each guest register lives in w1..w15. x0 holds the backing array.
        // w16 is scratch, w17 sums timing adjustments. All are caller-saved.
        code: [max_words * 12 + 24]u32 = undefined,
        len: usize = 0,
        loaded: u16 = 0,
        dirty: u16 = 0,
        flags: bool = false,
        multiplies: u32 = 0,

        pub fn emit(e: *Self, word: u32) void {
            e.code[e.len] = word;
            e.len += 1;
        }
        pub fn reg(e: *Self, guest: u32, read: bool) u32 {
            std.debug.assert(guest < 15);
            // Two guest operands may alias the destination. Load inputs before marking a write.
            const bit = @as(u16, 1) << @intCast(guest);
            if (read and e.loaded & bit == 0) e.emit(0xb9400000 | (guest << 10) | (guest + 1));
            e.loaded |= bit;
            if (!read) e.dirty |= bit;
            return guest + 1;
        }
        /// Emit MUL or MLA with the ARM7 multiplier's operand-dependent latency.
        pub fn multiply(e: *Self, w: u32, comptime accumulate: bool) void {
            const rm = w & 15;
            const rs = (w >> 8) & 15;
            const rn = (w >> 16) & 15;
            const a = e.reg(rm, true);
            const b = e.reg(rs, true);
            const addend = if (accumulate) e.reg((w >> 12) & 15, true) else 31;
            const dst = e.reg(rn, false);
            if (e.multiplies == 0) e.emit(0x2a1f03f1); // mov w17,wzr
            e.multiplies += 1;
            // Fold negative multipliers to their complement. OR 1 bounds CLZ at 31.
            e.emit(0x4a807c10 | (b << 16) | (b << 5));
            e.emit(0x32000210);
            e.emit(0x5ac01210);
            e.emit(0x4b500e31); // subtract clz / 8 from the four-cycle maximum
            e.emit(0x1b000000 | (addend << 10) | (b << 16) | (a << 5) | dst);
        }

        /// Lower an unconditional MLA when all four operands are ordinary registers.
        pub fn lowerAccumulate(e: *Self, word: u32) bool {
            if (word & 0xfff0_00f0 != 0xe020_0090) return false;
            inline for (.{ 0, 8, 12, 16 }) |shift| {
                if ((word >> shift) & 15 == 15) return false;
            }
            e.multiply(word, true);
            return true;
        }

        /// Track which guest flags the native block can use and write back.
        pub fn lowerOrdinary(e: *Self, word: u32, mask: *u32) bool {
            const nz: u32 = 0xc000_0000;
            const nzc: u32 = 0xe000_0000;
            const nzcv: u32 = 0xf000_0000;
            if (word & 0xfff0_f0f0 == 0xe010_0090) {
                const dst = (word >> 16) & 15;
                if (dst == 15 or (word >> 8) & 15 == 15 or word & 15 == 15) return false;
                // A prior arithmetic instruction may have produced live C and V in NZCV.
                if (mask.* & 0x3000_0000 != 0) return false;
                e.multiply(word, false);
                const product = e.reg(dst, true);
                e.emit(0x6a00001f | (product << 16) | (product << 5)); // TST Wd,Wd
                e.flags = true;
                mask.* = nz;
                return true;
            }
            // MOVS with a nonzero immediate shift writes NZC, preserving guest V.
            if (word & 0xffff_0010 == 0xe1b0_0000 and mask.* != nzcv) {
                const rd = (word >> 12) & 15;
                const rm = word & 15;
                const amount = (word >> 7) & 31;
                if (amount == 0 or rd == 15 or rm == 15) return false;
                const shift = (word >> 5) & 3;
                const bit = if (shift == 0) 32 - amount else amount - 1;
                const src = e.reg(rm, true);
                const dst = e.reg(rd, false);
                e.emit(0x53000010 | (bit << 16) | (bit << 10) | (src << 5)); // UBFX w16,Ws,#bit,#1
                e.emit(0x2a0003e0 | (shift << 22) | (src << 16) | (amount << 10) | dst);
                e.emit(0x6a00001f | (dst << 16) | (dst << 5)); // TST yields NZ and clears C.
                e.emit(0x34000050); // CBZ w16 over CMP
                e.emit(0x7100001f | (dst << 5)); // CMP Wd,#0 gives the same NZ and sets C.
                e.flags = true;
                mask.* = nzc;
                return true;
            }
            if (mask.* != 0 and mask.* != nzcv) switch (word >> 28) {
                0, 1, 4, 5, 14 => {}, // EQ, NE, MI, PL and unconditional.
                2, 3, 8, 9 => if (mask.* & 0x2000_0000 == 0) return false,
                else => return false, // Other conditions require V.
            };
            if (!e.lower(word)) return false;
            if (e.flags and (mask.* == 0 or word & (1 << 20) != 0)) mask.* = nzcv;
            return true;
        }

        pub fn lower(e: *Self, w: u32) bool {
            const condition = w >> 28;
            // Predicated operations can use NZCV set earlier in this block.
            if (condition == 15 or (condition != 14 and !e.flags)) return false;
            const rm = w & 15;
            const rn = (w >> 16) & 15;
            const rd = (w >> 12) & 15;
            if (w & 0x0ff0_f0f0 == 0x0000_0090) {
                const rs = (w >> 8) & 15;
                if (condition != 14 or rm == 15 or rn == 15 or rs == 15) return false;
                e.multiply(w, false);
                return true;
            }
            if (w & 0x0c000000 != 0 or rd == 15) return false;
            const immediate = w & (1 << 25) != 0;
            if (!immediate and (w & 16 != 0 or rm == 15)) return false;
            const op = (w >> 21) & 15;
            const s = w & (1 << 20) != 0;
            const move = op == 13 or op == 15;
            if ((move and rn != 0) or (!move and rn == 15)) return false;
            const arithmetic = op == 4 or op == 2 or op == 3 or op == 10 or op == 11;
            const compare = op == 10 or op == 11;
            if (condition != 14 and s) return false;
            if ((compare and !s) or (s and !arithmetic)) return false;
            // AArch64 32-bit shifted-register encodings. MOV/MVN use wzr as Rn.
            const base: u32 = switch (op) {
                0 => 0x0a000000,
                1 => 0x4a000000,
                2, 3, 10 => 0x4b000000,
                4, 11 => 0x0b000000,
                12, 13 => 0x2a000000,
                14 => 0x0a200000,
                15 => 0x2a200000,
                else => return false,
            };
            var shift = (w >> 5) & 3;
            var amount = (w >> 7) & 31;
            if (!immediate and shift == 3 and amount == 0) return false; // RRX
            var a = if (move) 31 else e.reg(rn, true);
            var b: u32 = undefined;
            if (immediate) {
                const imm = std.math.rotr(u32, w & 255, ((w >> 8) & 15) * 2);
                e.emit(0x52800010 | ((imm & 0xffff) << 5));
                if (imm >> 16 != 0) e.emit(0x72a00010 | ((imm >> 16) << 5));
                b = 16;
                shift = 0;
                amount = 0;
            } else if (shift == 1 and amount == 0) {
                b = 31; // LSR #32
                shift = 0;
            } else {
                b = e.reg(rm, true);
                if (shift == 2 and amount == 0) amount = 31; // ASR #32
                if (arithmetic and shift == 3) {
                    e.emit(0x2ac003f0 | (b << 16) | (amount << 10));
                    b = 16;
                    shift = 0;
                    amount = 0;
                }
            }
            if (op == 3) {
                // RSB reverses the operands after the barrel shift.
                if (amount != 0) {
                    e.emit(0x2a0003f0 | (shift << 22) | (b << 16) | (amount << 10));
                    b = 16;
                }
                std.mem.swap(u32, &a, &b);
                shift = 0;
                amount = 0;
            }
            if (condition != 14) {
                _ = e.reg(rd, true); // Keep the old destination when the write is skipped.
                e.emit(0x54000040 | (condition ^ 1)); // B.!cond past the result instruction.
            }
            const dst = if (compare) 31 else e.reg(rd, false);
            e.emit(base | (if (s) @as(u32, 1) << 29 else 0) | (shift << 22) | (b << 16) | (amount << 10) | (a << 5) | dst);
            e.flags = e.flags or s;
            return true;
        }

        pub fn finish(e: *Self) void {
            e.finishWithInternalCycles(0);
        }

        pub fn finishWithInternalCycles(e: *Self, cycles: u32) void {
            for (0..15) |i| {
                const g: u32 = @intCast(i);
                if (e.dirty & (@as(u16, 1) << @intCast(i)) != 0) e.emit(0xb9000000 | (g << 10) | (g + 1));
            }
            if (e.multiplies != 0) {
                e.emit(0x11000231 | ((4 * e.multiplies + cycles) << 10));
            } else {
                std.debug.assert(cycles == 0);
                e.emit(0x2a1f03f1);
            }
            if (e.flags) {
                e.emit(0xd53b4210); // mrs x16,nzcv
                e.emit(0xaa108220); // orr x0,x17,x16,lsl #32
            } else e.emit(0x2a1103e0);
            e.emit(0xd65f03c0); // ret
        }
    };
}

pub const Block = struct {
    code: [64]u32 = undefined,
    len: usize = 0,

    fn put(b: *Block, value: u32) void {
        b.code[b.len] = value;
        b.len += 1;
    }
    fn constant(b: *Block, reg: u5, value: u64) void {
        b.put(0xd2800000 | (@as(u32, @truncate(value & 0xffff)) << 5) | reg);
        inline for (1..4) |i| {
            const part: u32 = @truncate((value >> (16 * i)) & 0xffff);
            if (part != 0) b.put(0xf2800000 | (@as(u32, i) << 21) | (part << 5) | reg);
        }
    }

    pub fn start(b: *Block) void {
        b.put(0xa9bf7bf3); // STP x19,x30,[sp,#-16]!
        b.put(0xaa0003f3); // MOV x19,x0 (context)

    }
    pub fn invoke(b: *Block, function: anytype, arg: usize) void {
        b.put(0xaa1303e0);
        b.constant(1, arg);
        b.constant(16, @intFromPtr(function));
        b.put(0xd63f0200);
    }
    pub fn guardExit(b: *Block) usize {
        b.put(0);
        return b.len - 1;
    }
    pub fn finish(b: *Block, guard: ?usize) void {
        b.put(0xaa0003f0); // MOV x16,x0
        b.put(0xaa1303e0);
        b.put(0xa8c17bf3); // LDP x19,x30,[sp],#16
        b.put(0xb4000050); // CBZ x16,return
        b.put(0xd61f0200); // BR x16 (tail-link)
        b.put(0xd65f03c0);
        if (guard) |i| {
            b.code[i] = 0x34000000 | (@as(u32, @intCast(b.len - i)) << 5);
            b.put(0xa8c17bf3);
            b.put(0xd65f03c0);
        }
    }
};
