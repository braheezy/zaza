//! Yoshi / Koro Koro Puzzle cartridge accelerometer on the parallel Game Pak bus.
const std = @import("std");
const Tilt = @This();
pub const Axes = packed struct(u16) { x: i8 = 0, y: i8 = 0 };

input: Axes = .{},
latched_x: u12 = 0xfff,
latched_y: u12 = 0xfff,
armed: bool = false,

pub fn detect(rom: []const u8) bool {
    return rom.len >= 0xb0 and (std.mem.eql(u8, rom[0xac..0xaf], "KYG") or std.mem.eql(u8, rom[0xac..0xaf], "KHP"));
}

fn reading(axis: i8) u12 {
    return @intCast(0x3a0 - @divTrunc(@as(i32, axis) * 224, 100));
}

pub fn write(self: *Tilt, address: u32, value: u8) bool {
    switch (address & 0xffffff) {
        0x8000 => self.armed = value == 0x55,
        0x8100 => {
            if (self.armed and value == 0xaa) {
                self.latched_x = reading(self.input.x);
                self.latched_y = reading(self.input.y);
            }
            self.armed = false;
        },
        else => return false,
    }
    return true;
}

pub fn read(self: Tilt, address: u32) ?u8 {
    return switch (address & 0xffffff) {
        0x8200 => @truncate(self.latched_x),
        0x8300 => @as(u8, @intCast(self.latched_x >> 8)) | 0x80,
        0x8400 => @truncate(self.latched_y),
        0x8500 => @intCast(self.latched_y >> 8),
        else => null,
    };
}
