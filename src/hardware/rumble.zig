//! The cartridge motor is driven by Game Pak GPIO pin 3.
const std = @import("std");
const Rumble = @This();

latch: u4 = 0,
direction: u4 = 0,
readable: bool = false,
// Hosts can observe a pulse even if it starts and ends between video frames.
starts: u32 = 0,

pub fn detect(rom: []const u8) bool {
    if (rom.len < 0xb0) return false;
    const code = rom[0xac..0xb0];
    return std.mem.startsWith(u8, code, "V49") or std.mem.startsWith(u8, code, "RZW") or
        std.mem.eql(u8, code, "2GBP");
}

pub fn active(self: Rumble) bool {
    return self.latch & self.direction & 8 != 0;
}

pub fn write(self: *Rumble, offset: u32, value: u16) void {
    const was_on = self.active();
    switch (offset) {
        0xc4 => self.latch = @truncate(value),
        0xc6 => self.direction = @truncate(value),
        0xc8 => self.readable = value & 1 != 0,
        else => return,
    }
    if (!was_on and self.active()) self.starts +%= 1;
}

pub fn reg(self: Rumble, offset: u32) u16 {
    return switch (offset) {
        0xc4 => self.latch & self.direction,
        0xc6 => self.direction,
        0xc8 => @intFromBool(self.readable),
        else => 0,
    };
}
