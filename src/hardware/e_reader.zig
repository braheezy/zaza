//! GBA e-Reader cartridge. See GBATEK, GBA Cart e-Reader I/O Ports and Dotcode Format.
//! The cartridge firmware processes a sliding camera window, including error correction.
const std = @import("std");
const Reader = @This();

pub const max_file = 8192;
const max_raw = 28 * 104;
const line_period = 1032;
const lines = 246;
const pitch = 35;
const columns = 28 * pitch + 5;
const Strip = [columns]u64;

camera: Camera = .{},
registers: [64]u8 = @splat(0),
reset: u16 = 4,
aux: u4 = 0,
remaining: u32 = line_period,
line: u16 = 0,
pixels: [40]u8 = @splat(0xff),
dots: Strip = @splat(0),
width: u16 = 0,
position: i16 = 0,

pub fn detect(rom: []const u8) ?Reader {
    if (rom.len < 0xb0) return null;
    if (std.mem.eql(u8, rom[0xac..0xb0], "PSAE")) return .{};
    return null;
}

fn address(index: usize) u16 {
    var code: u16 = 0x3ff;
    for (1..index + 1) |i| {
        code ^= @intCast((i & (0 -% i)) * 0x769);
        if (i % 8 == 0) code ^= 0x769;
        if (i % 16 == 0) code ^= 0x769 * 2;
        if (i % 32 == 0) code ^= (0x769 * 4) ^ 0x769;
    }
    return code;
}

pub fn scan(self: *Reader, raw: []const u8) !void {
    if (self.width != 0) return error.ScannerBusy;
    if (raw.len != 18 * 104 and raw.len != max_raw) return self.scanBitmap(raw);
    const count = raw.len / 104;
    self.width = @intCast(count * pitch + 5);
    self.position = -200;
    self.dots = @splat(0);
    for (0..count + 1) |block| {
        const x = block * pitch;
        for (0..5) |i| {
            const mark: u64 = if (i == 0 or i == 4) 0b01110 else 0b11111;
            self.dots[x + i] |= mark | (mark << 35);
        }
        const label = address((if (count == 18) @as(usize, 1) else 25) + block);
        self.dots[x + 2] |= (1 << 7) | (@as(u64, @bitReverse(label)) << 16);
        if (block == count) break;
        for (0..6) |i| {
            self.dots[x + 8 + 2 * i] |= (1 << 2) | (1 << 37);
            self.dots[x + 31 - 2 * i] |= (1 << 2) | (1 << 37);
        }
        const symbols = [_]u5{ 0, 1, 2, 18, 4, 5, 6, 22, 8, 9, 10, 20, 12, 13, 17, 16 };
        var n: usize = 0;
        for (4..36) |y| {
            const margin: usize = if (y < 7 or y >= 33) 4 else 0;
            for (3 + margin..37 - margin) |col| {
                const byte = raw[block * 104 + n / 10];
                const code = symbols[if (n % 10 < 5) byte >> 4 else byte & 15];
                if (code & (@as(u5, 16) >> @intCast(n % 5)) != 0)
                    self.dots[x + col] |= @as(u64, 1) << @intCast(y);
                n += 1;
            }
        }
        std.debug.assert(n == 1040);
    }
}

// One pixel per dot, with either no border or a two-dot quiet zone.
// Only uncompressed monochrome Windows bitmaps are accepted.
fn scanBitmap(self: *Reader, bmp: []const u8) !void {
    if (bmp.len < 62 or !std.mem.eql(u8, bmp[0..2], "BM") or
        std.mem.readInt(u32, bmp[14..18], .little) != 40 or
        std.mem.readInt(u16, bmp[26..28], .little) != 1 or
        std.mem.readInt(u16, bmp[28..30], .little) != 1 or
        std.mem.readInt(u32, bmp[30..34], .little) != 0) return error.InvalidDotCode;
    const offset = std.mem.readInt(u32, bmp[10..14], .little);
    const w = std.mem.readInt(u32, bmp[18..22], .little);
    const h = std.mem.readInt(i32, bmp[22..26], .little);
    const border: usize = switch (@abs(h)) {
        40 => 0,
        44 => 2,
        else => return error.InvalidDotCode,
    };
    if (w != 635 + 2 * border and w != columns + 2 * border) return error.InvalidDotCode;
    const stride = (w + 31) / 32 * 4;
    if (offset < 62 or offset > bmp.len or bmp.len - offset < stride * @abs(h)) return error.InvalidDotCode;
    const ink: u1 = @intFromBool(bmp[54] > bmp[58]);
    self.width = @intCast(w - 2 * border);
    self.position = -200;
    self.dots = @splat(0);
    for (0..40) |y| {
        const row = offset + (border + if (h > 0) 39 - y else y) * stride;
        for (0..self.width) |x| {
            const bit = x + border;
            const color: u1 = @truncate(bmp[row + bit / 8] >> @intCast(7 - bit % 8));
            if (color == ink) self.dots[x] |= @as(u64, 1) << @intCast(y);
        }
    }
}

pub fn active(self: *const Reader) bool {
    return self.registers[48] & 0x78 == 0x78;
}

fn capture(self: *Reader) void {
    // The US firmware sees ink as set bits, starting at the last byte.
    // Two-pixel dots on a three-pixel grid, with solid registration marks.
    self.pixels = @splat(0);
    if (self.width == 0 or self.line < 63 or self.line >= 183) return;
    const y = self.line - 63;
    const dy = y / 3;
    for (0..320) |x| {
        const sx = self.position + @as(i16, @intCast(x));
        if (sx < 0 or sx >= self.width * 3) continue;
        const dx: usize = @intCast(@divTrunc(sx, 3));
        if ((self.dots[dx] >> @intCast(dy)) & 1 == 0) continue;
        const mark = (dx % 35 < 5) and (dy < 5 or dy >= 35);
        if (!mark and (@rem(sx, 3) == 2 or y % 3 == 2)) continue;
        self.pixels[39 - x / 8] |= @as(u8, 1) << @intCast(x % 8);
    }
}

pub fn advance(self: *Reader, cycles: u64) bool {
    if (!self.active()) return false;
    if (cycles < self.remaining) {
        self.remaining -= @intCast(cycles);
        return false;
    }
    self.remaining = line_period;
    if (self.registers[49] & 2 != 0) return false;
    self.capture();
    self.line += 1;
    if (self.line == lines) {
        self.line = 0;
        self.remaining += 60000;
        if (self.width != 0) {
            self.position += 70;
            if (self.position >= self.width * 3) self.width = 0;
        }
    }
    self.registers[49] |= 2;
    return true;
}

pub fn read(self: *const Reader, addr: u32) u8 {
    const i = addr & 63;
    return switch (i) {
        48 => if (self.registers[i] & 4 == 0) (self.registers[i] & 0xfe) | self.camera.data else self.registers[i],
        49 => self.registers[i] | 0x80,
        else => self.registers[i],
    };
}

pub fn write(self: *Reader, addr: u32, value: u8) void {
    const i = addr & 63;
    switch (i) {
        0...47 => self.registers[i] = value & 0x7f,
        48 => {
            self.camera.update(self.registers[i], value);
            if (value & 16 != 0 and self.registers[i] & 16 == 0) {
                self.line = 0;
                self.remaining = line_period;
            }
            self.registers[i] = value & 0x7f;
        },
        49 => self.registers[i] = (value & 0x30) | (self.registers[i] & value & 2),
        50, 51 => self.registers[i] = value,
        else => {},
    }
}

pub fn port(self: *const Reader, addr: u32) u16 {
    const offset = addr & 0xfe;
    return switch (addr & 0x60000) {
        0 => self.aux,
        0x20000 => self.reset,
        else => if (offset < 40) std.mem.readInt(u16, self.pixels[offset..][0..2], .little) else if (offset < 0x88) 0x70 else 0,
    };
}
const Camera = struct {
    registers: [256]u8 = @splat(0),
    phase: enum { idle, command, index, write, read } = .idle,
    index: u8 = 0,
    bits: u4 = 0,
    shift: u8 = 0,
    data: u1 = 0,

    fn update(self: *Camera, old: u8, new: u8) void {
        if (old & new & 2 != 0 and new & 4 != 0 and (old ^ new) & 1 != 0) {
            self.phase = if (new & 1 == 0) .command else .idle;
            self.bits = 0;
            self.shift = 0;
            return;
        }
        if (self.phase == .idle or old & 2 != 0 or new & 2 == 0) return;
        self.data = 0;
        if (self.bits < 8) {
            if (self.phase == .read) {
                const val = if (self.index == 0) @as(u8, 0x12) else self.registers[self.index];
                self.data = @truncate(val >> @intCast(7 - self.bits));
            } else self.shift = self.shift << 1 | (new & 1);
            self.bits += 1;
            return;
        }
        switch (self.phase) {
            .command => self.phase = if (self.shift == 0x23) .read else .index,
            .index => {
                self.index = self.shift;
                self.phase = .write;
            },
            .write => {
                self.registers[self.index] = self.shift;
                self.index +%= 1;
            },
            .read => self.index +%= 1,
            .idle => unreachable,
        }
        self.shift = 0;
        self.bits = 0;
    }
};

// Initialize fresh flash before any user save is loaded. The firmware checks
// the factory calibration sector before it will start the DV488800 camera.
pub fn calibrate(storage: []u8) void {
    const cal = storage[0xd000..0xe000];
    @memset(cal, 0);
    @memcpy(cal[0..18], "Card-E Reader 2001");
    @memset(cal[0x16..0x46], 0x30); // Uniform intensity thresholds.
    cal[0x47] = 20;
    cal[0x49] = 8; // LED duration 0x0800.
    cal[0x4e] = 0x77;
    cal[0x52] = 1;
    var sum: u32 = 0;
    for (0..cal.len / 2) |i| sum += std.mem.readInt(u16, cal[i * 2 ..][0..2], .little);
    std.mem.writeInt(u16, cal[0x14..0x16], @truncate(~(sum + (sum >> 16))), .little);
    @memcpy(storage[0xe000..0xf000], cal);
}

pub fn valid(self: *const Reader) bool {
    return (self.width == 0 or self.width == 635 or self.width == columns) and
        self.position >= -320 and self.position <= 3024 and self.line < lines and
        self.remaining > 0 and self.remaining <= line_period + 60000 and self.camera.bits <= 8;
}

test "e-Reader registration marks preserve the preceding block's final data columns" {
    var scanner: Reader = .{};
    var raw: [max_raw]u8 = @splat(0);
    raw[11] = 0x80;
    try scanner.scan(&raw);
    try std.testing.expect(scanner.dots[36] & (1 << 7) != 0);
    try std.testing.expect(scanner.dots[36] & (1 << 2) != 0);
    scanner.position = 105;
    scanner.line = 84;
    scanner.capture();
    try std.testing.expectEqual(0x18, scanner.pixels[39] & 0x3f);
}

test "e-Reader loads a short monochrome bitmap bottom up and rejects truncation" {
    var scanner: Reader = .{};
    var bmp: [62 + 80 * 40]u8 = @splat(0);
    @memcpy(bmp[0..2], "BM");
    bmp[10] = 62;
    bmp[14] = 40;
    std.mem.writeInt(u32, bmp[18..22], 635, .little);
    bmp[22] = 40;
    bmp[26] = 1;
    bmp[28] = 1;
    bmp[54] = 255;
    bmp[62] = 0x80;
    try std.testing.expectError(error.InvalidDotCode, scanner.scan(bmp[0 .. bmp.len - 1]));
    try scanner.scan(&bmp);
    try std.testing.expectEqual(635, scanner.width);
    try std.testing.expectEqual(@as(u64, 1) << 39, scanner.dots[0]);
}
