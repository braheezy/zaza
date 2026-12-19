//! Linux System V leaf compiler. Only the integer operations emitted by the
//! trace builders are accepted. No guest instruction decoding happens here.
const std = @import("std");
const max_words = @import("aarch64.zig").max_trace_words * 12 + 24;

pub const Code = struct {
    data: [max_words * 16]u32 = undefined,
    len: usize = 0,

    fn byte(c: *Code, b: u8) void {
        std.mem.asBytes(&c.data)[c.len] = b;
        c.len += 1;
    }
    fn put(c: *Code, bytes: []const u8) void {
        @memcpy(std.mem.asBytes(&c.data)[c.len..][0..bytes.len], bytes);
        c.len += bytes.len;
    }
    fn imm(c: *Code, n: u32) void {
        c.put(std.mem.asBytes(&n));
    }
    // r10 points into the middle of a private frame so all slots fit disp8.
    // Slots 23 and 24 hold pointers spilled by the memory traces.
    fn slot(r: u32) u8 {
        return @truncate(r * 8 -% 96);
    }
    fn load(c: *Code, reg: u8, r: u32, wide: bool) void {
        if (r == 31) {
            c.put(&.{ 0x31, 0xc0 + 9 * reg });
        } else c.put(&.{ if (wide) 0x49 else 0x41, 0x8b, 0x42 + reg * 8, slot(r) });
    }
    fn store(c: *Code, r: u32) void {
        if (r != 31) c.put(&.{ 0x49, 0x89, 0x42, slot(r) });
    }
    // Save x86 flags in r11 with CF = !C so unsigned predicates use Jcc.
    fn flags(c: *Code, subtract: bool) void {
        if (!subtract) c.byte(0xf5);
        c.put(&.{ 0x9c, 0x41, 0x5b });
    }
    fn restore(c: *Code) void {
        c.put(&.{ 0x41, 0x53, 0x9d });
    }
    fn nzcv(c: *Code) void {
        // Pack SF, ZF, inverted CF and OF into bits 31..28.
        c.put(&.{ 0x31, 0xc0 });
        inline for (.{ 8, 4, 3, 0 }) |cc| {
            c.restore();
            c.put(&.{ 0x0f, 0x90 + cc, 0xc1, 0x00, 0xc0, 0x08, 0xc8 });
        }
        c.put(&.{ 0xc1, 0xe0, 28 });
    }
    fn transfer(c: *Code, w: u32, indexed: bool) void {
        const size = w >> 30;
        const kind = w >> 22 & 3;
        const d = w & 31;
        c.load(1, w >> 5 & 31, true);
        if (indexed) {
            c.load(2, w >> 16 & 31, w & 0x2000 != 0);
            c.put(&.{ 0x48, 0x01, 0xd1 });
        }
        if (kind == 0) {
            c.load(0, d, false);
            if (size == 1) c.byte(0x66);
            c.byte(if (size == 0) 0x88 else 0x89);
        } else if (size == 2) c.byte(0x8b) else c.put(&.{ 0x0f, @intCast((if (kind == 3) @as(u32, 0xbe) else 0xb6) + size) });
        c.byte(0x81);
        c.imm(if (indexed) 0 else (w >> 10 & 4095) << @intCast(size));
        if (kind != 0) c.store(d);
    }
    fn op(c: *Code, w: u32) bool {
        const d = w & 31;
        const a = w >> 5 & 31;
        const b = w >> 16 & 31;
        const wide = w >> 31 != 0;
        const top = w >> 24;
        const amount: u8 = @intCast(w >> 10 & 63);
        const sub = w & 0x40000000 != 0;
        const set = w & 0x20000000 != 0;
        switch (w) {
            // Virtual registers are private, so no host callee saves are needed.
            0xd503201f, 0xa9be53f3, 0xa9bf53f3, 0xa9015bf5, 0xa9415bf5, 0xa8c153f3, 0xa8c253f3, 0x910043ff => return true,
            0xf81f0fe3, 0xa90113e3 => {
                c.load(0, 3, true);
                c.store(23);
                if (w == 0xa90113e3) {
                    c.load(0, 4, true);
                    c.store(24);
                }
                return true;
            },
            0xf94003f0, 0xf9400bf0, 0xf9400ff0 => c.load(0, if (w == 0xf9400ff0) 24 else 23, true),
            0xd65f03c0 => {
                c.load(0, 0, true);
                c.put(&.{ 0x48, 0x81, 0xc4 });
                c.imm(200);
                c.byte(0xc3);
                return true;
            },
            0xd53b420c, 0xd53b4210 => c.nzcv(),
            0x92800000 => c.put(&.{ 0x48, 0xc7, 0xc0, 255, 255, 255, 255 }),
            0x5ac01210 => {
                // The multiplier timing sequence sets bit zero before CLZ.
                c.load(0, a, false);
                c.put(&.{ 0x0f, 0xbd, 0xc0, 0x83, 0xf0, 31 });
            },
            0x1a8b018b, 0x9a8201ec => {
                c.load(0, b, wide);
                c.load(1, a, wide);
                c.restore();
                c.put(&.{ 0x48, 0x0f, 0x44, 0xc1 });
            },
            0xb2600000, 0xb2780000 => {
                c.load(0, a, true);
                c.put(&.{ 0x48, 0x0f, 0xba, 0xe8, if (w == 0xb2600000) 32 else 8 });
            },
            else => switch (top) {
                0x38, 0x39, 0x79, 0xb9 => {
                    c.transfer(w, top == 0x38);
                    return true;
                },
                0x1b => {
                    c.load(0, a, false);
                    c.load(1, b, false);
                    c.put(&.{ 0x0f, 0xaf, 0xc1 });
                    if (amount != 31) {
                        c.load(1, amount, false);
                        c.put(&.{ 0x01, 0xc8 });
                    }
                },
                0x53 => {
                    c.load(0, a, false);
                    c.put(&.{ 0xc1, 0xe8, @intCast(b) });
                    if (amount != 31) c.put(&.{ 0x83, 0xe0, 1 });
                },
                0x33 => {
                    c.load(0, d, false);
                    c.byte(0x25);
                    c.imm(0xdfffffff);
                    c.load(1, a, false);
                    c.put(&.{ 0xc1, 0xe1, 29, 0x09, 0xc8 });
                },
                0x52, 0x72, 0x32, 0x12 => {
                    if (w & 0x800000 != 0) {
                        const value = (w >> 5 & 65535) << @intCast((w >> 21 & 1) * 16);
                        if (top == 0x72) {
                            c.load(0, d, false);
                            c.byte(0x0d);
                        } else c.byte(0xb8);
                        c.imm(value);
                    } else {
                        c.load(0, a, false);
                        c.byte(switch (top) {
                            0x12 => 0x25,
                            0x32 => 0x0d,
                            else => 0x35,
                        });
                        c.imm(std.math.rotr(u32, (@as(u32, 2) << @intCast(amount)) - 1, b));
                    }
                },
                0x11, 0x31, 0x51, 0x71, 0xf1 => {
                    c.load(0, a, wide);
                    if (wide) c.byte(0x48);
                    c.byte(if (sub) 0x2d else 0x05);
                    c.imm((w >> 10 & 4095) << @intCast(if (w & 0x400000 != 0) @as(u32, 12) else 0));
                    if (set) c.flags(sub);
                },
                0x0a, 0x2a, 0x4a, 0x6a, 0xaa, 0x0b, 0x2b, 0x4b, 0x6b, 0x8b, 0xcb => {
                    const arithmetic = top & 1 != 0;
                    c.load(0, a, wide);
                    c.load(1, b, wide);
                    if (amount != 0) {
                        if (wide) c.byte(0x48);
                        c.put(&.{ 0xc1, switch (w >> 22 & 3) {
                            0 => 0xe1,
                            1 => 0xe9,
                            2 => 0xf9,
                            else => 0xc9,
                        }, amount });
                    }
                    if (!arithmetic and w & 0x200000 != 0) c.put(&.{ 0xf7, 0xd1 });
                    if (wide) c.byte(0x48);
                    c.put(&.{ if (arithmetic) (if (sub) @as(u8, 0x29) else 0x01) else switch (top & 0x60) {
                        0, 0x60 => 0x21,
                        0x20 => 0x09,
                        else => 0x31,
                    }, 0xc8 });
                    if ((arithmetic and set) or top == 0x6a) c.flags(arithmetic and sub);
                },
                else => return false,
            },
        }
        c.store(d);
        return true;
    }
    pub fn lower(c: *Code, words: []const u32) ?[]const u32 {
        if (words.len > max_words) return null;
        c.len = 0;
        c.put(&.{ 0x48, 0x81, 0xec });
        c.imm(200);
        c.put(&.{ 0x4c, 0x8d, 0x54, 0x24, 96 });
        inline for (.{ 7, 6, 2, 1, 8, 9 }, 0..) |reg, i| c.put(&.{ if (reg >= 8) 0x4d else 0x49, 0x89, 0x42 + (reg % 8) * 8, slot(i) });
        var offsets: [max_words + 1]usize = undefined;
        for (words, 0..) |w, i| {
            offsets[i] = c.len;
            if (c.len + 80 > @sizeOf(@TypeOf(c.data))) return null;
            const cond: u8 = switch (w >> 24) {
                0x54 => blk: {
                    const conditions = [_]u8{ 4, 5, 3, 2, 8, 9, 0, 1, 7, 6, 13, 12, 15, 14 };
                    if (w & 15 >= conditions.len) return null;
                    c.restore();
                    break :blk conditions[w & 15];
                },
                0x34 => blk: {
                    c.load(0, w & 31, false);
                    c.put(&.{ 0x85, 0xc0 });
                    break :blk 4;
                },
                0xb6 => blk: {
                    c.load(0, w & 31, true);
                    c.put(&.{ 0x48, 0x85, 0xc0 });
                    break :blk 9;
                },
                else => {
                    if (!c.op(w)) return null;
                    continue;
                },
            };
            c.put(&.{ 0x0f, 0x80 + cond });
            c.imm(0);
        }
        offsets[words.len] = c.len;
        for (words, 0..) |w, i| switch (w >> 24) {
            0x54, 0x34, 0xb6 => {
                const target = i + ((w >> 5) & 0x3fff);
                if (target <= i or target >= words.len) return null;
                const end = offsets[i + 1];
                std.mem.writeInt(u32, std.mem.asBytes(&c.data)[end - 4 ..][0..4], @intCast(offsets[target] - end), .little);
            },
            else => {},
        };
        while (c.len % 4 != 0) c.byte(0x90);
        return c.data[0 .. c.len / 4];
    }
};

/// Keep the context in callee-saved RBX. Pushing it aligns RSP for C calls.
pub const Block = struct {
    code: [64]u32 = undefined,
    len: usize = 0,

    fn put(b: *Block, bytes: []const u8) void {
        @memcpy(std.mem.asBytes(&b.code)[b.len..][0..bytes.len], bytes);
        b.len += bytes.len;
    }
    pub fn start(b: *Block) void {
        b.put(&.{ 0x53, 0x48, 0x89, 0xfb });
    }
    pub fn invoke(b: *Block, function: anytype, arg: usize) void {
        b.put(&.{ 0x48, 0x89, 0xdf, 0x48, 0xbe }); // rdi = context, rsi = argument
        b.put(std.mem.asBytes(&arg));
        b.put(&.{ 0x48, 0xb8 });
        const ptr = @intFromPtr(function);
        b.put(std.mem.asBytes(&ptr));
        b.put(&.{ 0xff, 0xd0 });
    }
    pub fn guardExit(b: *Block) usize {
        b.put(&.{ 0x85, 0xc0, 0x74, 0 });
        return b.len - 1;
    }
    pub fn finish(b: *Block, guard: ?usize) void {
        // Restore RBX before the tail jump or return.
        b.put(&.{ 0x48, 0x89, 0xdf, 0x5b, 0x48, 0x85, 0xc0, 0x74, 2, 0xff, 0xe0, 0xc3 });
        if (guard) |at| {
            std.mem.asBytes(&b.code)[at] = @intCast(b.len - at - 1);
            b.put(&.{ 0x5b, 0xc3 });
        }
        while (b.len % 4 != 0) b.put(&.{0x90});
        b.len /= 4;
    }
};
