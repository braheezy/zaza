const std = @import("std");
const MatrixMemory = @This();

// Reset mappings and the compatibility aperture follow mGBA's Matrix model.
// The backing image stays immutable so checkpoints only copy sector offsets.

pub const rom_size = 64 * 1024 * 1024;
const trimmed_rom_size = rom_size / 2;
const sector_size = 512;
const sector_count = 16;
const mapped_size = sector_count * sector_size;
pub const visible_size = 16 * 1024 * 1024;

physical_address: u26 = 0x200,
virtual_address: u23 = 0x1000,
sector_count_register: u32 = 8,
command: u32 = 0,
sectors: [sector_count]u32 = initialSectors(),

pub fn detect(rom: []const u8) ?MatrixMemory {
    if (rom.len != rom_size and rom.len != trimmed_rom_size) return null;
    const game_code = std.mem.readInt(u32, rom[0xAC..][0..4], .big);
    // Disney Channel Collection Volume 2 also circulates without its erased upper half.
    if (game_code == code("MDSE")) return .{};
    if (rom.len != rom_size) return null;
    return switch (game_code) {
        // Shrek, Shrek 2, Shark Tale, and Shrek + Shark Tale.
        code("MSKE"), code("M2SE"), code("MSAE"), code("MSTE") => .{},
        else => null,
    };
}

fn code(name: *const [4]u8) u32 {
    return std.mem.readInt(u32, name, .big);
}

fn initialSectors() [sector_count]u32 {
    var sectors: [sector_count]u32 = undefined;
    for (&sectors, 0..) |*sector, index| {
        sector.* = @as(u32, @intCast(if (index < 8) index else index - 7)) * sector_size;
    }
    return sectors;
}

pub fn read(self: *const MatrixMemory, comptime T: type, rom: []const u8, offset: u32) T {
    std.debug.assert(rom.len == rom_size or rom.len == trimmed_rom_size);
    std.debug.assert(offset % @sizeOf(T) == 0);
    // The compatibility aperture beyond the remappable sectors reads as zero.
    if (offset >= mapped_size) return 0;
    const physical_offset = self.sectors[offset / sector_size] + offset % sector_size;
    if (physical_offset >= rom.len) return std.math.maxInt(T);
    return std.mem.readInt(T, rom[physical_offset..][0..@sizeOf(T)], .little);
}

pub fn write(self: *MatrixMemory, comptime T: type, offset: u32, value: T) void {
    if (T == u8) return;
    switch (offset & ~@as(u32, 3)) {
        0x0080_0180 => {
            self.command = writeRegister(u32, T, self.command, offset, value);
            if (self.command == 0x01 or self.command == 0x11) self.mapSectors();
        },
        0x0080_0184 => {
            self.physical_address = writeRegister(u26, T, self.physical_address, offset, value);
        },
        0x0080_0188 => {
            self.virtual_address = writeRegister(u23, T, self.virtual_address, offset, value);
        },
        0x0080_018C => {
            const count = writeRegister(u32, T, self.sector_count_register, offset, value);
            if (count != 0) self.sector_count_register = count;
        },
        else => {},
    }
}

fn writeRegister(comptime Register: type, comptime T: type, old: Register, offset: u32, value: T) Register {
    if (T == u32) return @truncate(value);
    if (T == u16) {
        const shift: u5 = if (offset & 2 == 0) 0 else 16;
        const merged = (@as(u32, old) & ~(@as(u32, 0xFFFF) << shift)) |
            (@as(u32, value) << shift);
        return @truncate(merged);
    }
    unreachable;
}

fn mapSectors(self: *MatrixMemory) void {
    const physical_address: u32 = self.physical_address;
    const virtual_address: u32 = self.virtual_address;
    if (physical_address % sector_size != 0 or virtual_address % sector_size != 0) return;
    if (virtual_address >= mapped_size) return;
    const count = self.sector_count_register;
    if (count > (mapped_size - virtual_address) / sector_size) return;
    if (count > (rom_size - physical_address) / sector_size) return;
    const start = virtual_address / sector_size;
    for (self.sectors[start..][0..count], 0..) |*sector, index| {
        sector.* = physical_address + @as(u32, @intCast(index)) * sector_size;
    }
}

pub fn validMappings(self: *const MatrixMemory) bool {
    for (self.sectors) |sector| {
        if (sector >= rom_size or sector % sector_size != 0) return false;
    }
    return true;
}

test "trimmed Disney ROM keeps Matrix mappings and reads erased padding" {
    const allocator = std.testing.allocator;
    const rom = try allocator.alloc(u8, trimmed_rom_size);
    defer allocator.free(rom);
    rom[0xAC..][0..4].* = "MSKE".*;
    try std.testing.expect(detect(rom) == null);
    rom[0xAC..][0..4].* = "MDSE".*;
    var matrix = detect(rom).?;
    rom[trimmed_rom_size - 4 ..][0..4].* = .{ 0x12, 0x34, 0x56, 0x78 };
    matrix.write(u32, 0x0080_0184, trimmed_rom_size - sector_size);
    matrix.write(u32, 0x0080_0188, 0x1000);
    matrix.write(u32, 0x0080_018C, 2);
    matrix.write(u32, 0x0080_0180, 0x11);
    try std.testing.expectEqual(@as(u32, 0x7856_3412), matrix.read(u32, rom, 0x11FC));
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFF), matrix.read(u32, rom, 0x1200));
}
