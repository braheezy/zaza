//! Lower the taken path of a counted Thumb scan over work RAM.
//! A different branch outcome or memory region leaves the whole iteration to the interpreter.

const std = @import("std");
const Builder = @import("thumb_aarch64.zig").Builder;
const Native = @import("cache.zig");
const Body = @import("conditional_loop.zig").Body;

pub const Plan = struct { body: Body, literal_end: usize };

/// Compile one byte read, integer arithmetic, literal loads and forward skips up to the backedge.
pub fn compile(pc: u32, bytes: []const u8, cache: *Native.Cache) ?Plan {
    var e: Builder = .{};
    e.emit(0xaa0303ee); // x14 = aligned literal base
    e.emit(0xaa0503ef); // x15 = IWRAM base
    var guards: [8]usize = undefined;
    var n_guards: usize = 0;
    var literal_end: usize = 0;
    var read = false;
    var skip = false;
    var compared = false;
    var i: usize = 0;
    while (i < bytes.len) {
        const op = std.mem.readInt(u16, bytes[i..][0..2], .little);
        const addr = pc + @as(u32, @intCast(i)) + 4;
        i += 2;
        if (op & 0xf000 == 0xd000) {
            const condition = (op >> 8) & 15;
            if (!compared or condition >= 14 or n_guards == guards.len) return null;
            compared = false;
            guards[n_guards] = e.len;
            n_guards += 1;
            e.emit(0x54000000 | @as(u32, condition ^ 1)); // Exit if the guest falls through.
            const offset: i8 = @bitCast(@as(u8, @truncate(op)));
            if (i == bytes.len) {
                if (!skip or !read or @as(i32, @intCast(i)) + 2 + 2 * @as(i32, offset) != 0) return null;
                e.finish();
                e.len -= 1;
                e.emit(0xaa108000); // Return the work RAM bank alongside CPSR.
                e.emit(0xaa118400); // ORR x0,x0,x17,LSL #33 (byte lane and data).
                e.emit(0xd65f03c0);
                for (guards[0..n_guards]) |site| e.code[site] |= @as(u32, @intCast(e.len - site)) << 5;
                e.emit(0x52800000);
                e.emit(0xd65f03c0);
                const native = cache.publish(e.code[0..e.len]) orelse return null;
                return .{ .body = @ptrCast(native), .literal_end = literal_end };
            }
            if (offset < 0) return null;
            i += 2 + 2 * @as(usize, @intCast(offset));
            skip = true;
            continue;
        }
        compared = false;
        if (op & 0xf800 == 0x4800) {
            const offset = ((addr & ~@as(u32, 3)) - (pc & ~@as(u32, 3))) / 4 + (op & 255);
            literal_end = @max(literal_end, 4 * (offset + 1));
            e.emit(0xb94001c0 | (offset << 10) | e.reg(op >> 8 & 7, false)); // LDR from x14
        } else if (op & 0xf800 == 0x7800) {
            if (read or n_guards == guards.len) return null;
            read = true;
            const base = e.reg(op >> 3 & 7, true);
            e.emit(0x1100000b | (@as(u32, op >> 6 & 31) << 10) | (base << 5)); // Effective address
            e.emit(0x53187d6c); // Region = address >> 24
            e.emit(0x51000990); // w16 = region - 2
            e.emit(0x7100061f); // CMP w16,#1
            guards[n_guards] = e.len;
            n_guards += 1;
            e.emit(0x54000008); // B.HI rejects regions outside work RAM.
            e.emit(0x1200396c); // Mirror IWRAM at 32 KiB and EWRAM at 256 KiB.
            e.emit(0x1200456b);
            e.emit(0x1a8b018b); // CSEL offset by bank
            e.emit(0x9a8201ec); // CSEL base by bank
            const destination = e.reg(op & 7, false);
            e.emit(0x386b4980 | destination); // LDRB from the selected bank
            e.emit(0x12000571); // AND w17,w11,#3 (byte lane).
            e.emit(0x2a000a31 | (destination << 16)); // ORR w17,w17,dst,LSL #2.
        } else {
            if (op >= 0x4400 or @import("thumb_aarch64.zig").flags(op) == null) return null;
            compared = op & 0xf800 == 0x2800 or op & 0xffc0 == 0x4280;
            e.lower(op, if (compared) 15 else 0);
        }
    }
    return null;
}
