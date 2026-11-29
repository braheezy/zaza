//! GBA CodeBreaker 48-bit permutation and stream initialization.
//! Based on mGBA's codebreaker.c, Copyright (c) 2013-2016 Jeffrey Pfau.
//! This file is available under the Mozilla Public License 2.0, https://mozilla.org/MPL/2.0/.
const std = @import("std");
const Cipher = @This();
pub const Line = struct { word: u32, value: u16 };
table: [48]u8,
keys: [4]u32,
master: u32,

fn random(state: *u32) u32 {
    const a = state.* *% 0x41c64e6d +% 0x3039;
    const b = a *% 0x41c64e6d +% 0x3039;
    const c = b *% 0x41c64e6d +% 0x3039;
    state.* = c;
    return (a << 14 & 0xc0000000) | (b >> 1 & 0x3fff8000) | (c >> 16 & 0x7fff);
}

pub fn init(seed: Line) Cipher {
    var cipher: Cipher = .{ .table = undefined, .keys = undefined, .master = seed.word };
    var state: u32 = (seed.value & 255) ^ 0x1111;
    for (&cipher.table, 0..) |*v, i| v.* = @intCast(i);
    for (0..80) |_| {
        const x = random(&state) % 48;
        const y = random(&state) % 48;
        std.mem.swap(u8, &cipher.table[x], &cipher.table[y]);
    }
    state = 0x4efad1c3;
    for (0..(seed.word >> 24 & 15)) |_| state = random(&state);
    cipher.keys[2] = random(&state);
    cipher.keys[3] = random(&state);
    state = (seed.value >> 8) ^ @as(u32, 0xf254);
    for (0..seed.value >> 8) |_| state = random(&state);
    cipher.keys[0] = random(&state);
    cipher.keys[1] = random(&state);
    return cipher;
}

pub fn decrypt(self: Cipher, line: Line) Line {
    var bytes: [6]u8 = undefined;
    std.mem.writeInt(u32, bytes[0..4], line.word, .big);
    std.mem.writeInt(u16, bytes[4..6], line.value, .big);
    var i: usize = 48;
    while (i > 0) {
        i -= 1;
        const j = self.table[i];
        const a = @as(u8, 1) << @truncate(i);
        const b = @as(u8, 1) << @truncate(j);
        if ((bytes[i / 8] & a != 0) != (bytes[j / 8] & b != 0)) {
            bytes[i / 8] ^= a;
            bytes[j / 8] ^= b;
        }
    }
    std.mem.writeInt(u32, bytes[0..4], std.mem.readInt(u32, bytes[0..4], .big) ^ self.keys[0], .big);
    std.mem.writeInt(u16, bytes[4..6], std.mem.readInt(u16, bytes[4..6], .big) ^ @as(u16, @truncate(self.keys[1])), .big);
    for (0..6) |k| bytes[k] ^= @as(u8, @truncate(self.master >> 8)) ^ (if (k < 5) bytes[k + 1] else 0);
    for (0..6) |n| {
        const k = 5 - n;
        bytes[k] ^= @as(u8, @truncate(self.master)) ^ (if (k > 0) bytes[k - 1] else 0);
    }
    return .{ .word = std.mem.readInt(u32, bytes[0..4], .big) ^ self.keys[2], .value = std.mem.readInt(u16, bytes[4..6], .big) ^ @as(u16, @truncate(self.keys[3])) };
}
