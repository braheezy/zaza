const std = @import("std");
const Registers = @This();
const base: u32 = 0x0400_0008;

// Storage for display configuration beyond DISPCNT/DISPSTAT/VCOUNT.
values: [0x28]u16 = blk: {
    var values: [0x28]u16 = @splat(0);
    // BG2 and BG3 start with an identity transform (PA = PD = 1.0).
    for ([_]u32{ 0x0400_0020, 0x0400_0026, 0x0400_0030, 0x0400_0036 }) |address| {
        values[(address - base) / 2] = 0x0100;
    }
    break :blk values;
},
// Difference between the live origins and the origins projected from line zero.
affine_bias: [2][2]i32 = @splat(@splat(0)),

pub fn contains(address: u32) bool {
    return address >= base and address < 0x0400_0058;
}

// Internal register access for the renderer and byte-write merging.
pub fn stored(self: *const Registers, address: u32) u16 {
    std.debug.assert(contains(address));
    std.debug.assert(address & 1 == 0);
    return self.values[(address - base) / 2];
}

pub fn affineReference(self: *const Registers, address: u32) i32 {
    const raw = @as(u32, self.stored(address)) | (@as(u32, self.stored(address + 2)) << 16);
    const signed: i28 = @bitCast(@as(u28, @truncate(raw)));
    return signed;
}

/// Reference writes reload the internal coordinate. PB/PD writes change only
/// subsequent increments, so keep the origin already reached on this line.
pub fn writeAtLine(self: *Registers, address: u32, value: u16, line: i32) void {
    std.debug.assert(address >= 0x0400_0020);
    std.debug.assert(address < 0x0400_0040);
    const layer = (address - 0x0400_0020) / 16;
    const axis = (address & 4) >> 2;
    switch (address & 15) {
        2, 6 => {
            const before: i16 = @bitCast(self.stored(address));
            const after: i16 = @bitCast(value);
            self.affine_bias[layer][axis] += (@as(i32, before) - after) * line;
        },
        8...14 => {
            const increment: i16 = @bitCast(self.stored(0x0400_0022 + layer * 16 + axis * 4));
            self.affine_bias[layer][axis] = -@as(i32, increment) * line;
        },
        else => {},
    }
    self.write(address, value);
}

pub fn readable(self: *const Registers, address: u32) ?u16 {
    return switch (address) {
        0x0400_0008,
        0x0400_000A,
        0x0400_000C,
        0x0400_000E,
        0x0400_0048,
        0x0400_004A,
        0x0400_0050,
        0x0400_0052,
        => self.stored(address),
        else => null,
    };
}

pub fn write(self: *Registers, address: u32, value: u16) void {
    std.debug.assert(contains(address));
    std.debug.assert(address & 1 == 0);
    const offset = address - base;
    const mask: u16 = switch (address) {
        0x0400_0008, 0x0400_000A => 0xDFFF,
        0x0400_000C, 0x0400_000E => 0xFFFF,
        0x0400_0010...0x0400_001E => 0x01FF,
        0x0400_002A, 0x0400_002E, 0x0400_003A, 0x0400_003E => 0x0FFF,
        0x0400_0048, 0x0400_004A => 0x3F3F,
        0x0400_004E, 0x0400_0056 => 0,
        0x0400_0050 => 0x3FFF,
        0x0400_0052 => 0x1F1F,
        0x0400_0054 => 0x001F,
        else => 0xFFFF,
    };
    self.values[offset / 2] = value & mask;
}

test "display configuration masks scroll affine and blend reserved bits" {
    // Check distinct register groups used by the BIOS display reset loop.
    var registers: Registers = .{};
    registers.write(0x0400_0010, 0xFFFF);
    registers.write(0x0400_002A, 0xFFFF);
    registers.write(0x0400_0052, 0xFFFF);
    try std.testing.expectEqual(@as(u16, 0x01FF), registers.values[4]);
    try std.testing.expectEqual(@as(u16, 0x0FFF), registers.values[17]);
    try std.testing.expectEqual(@as(u16, 0x1F1F), registers.values[37]);
}
