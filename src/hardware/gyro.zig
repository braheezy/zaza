//! Serial angular-rate sensor used alongside WarioWare: Twisted!'s rumble motor.
//! Pin 0 samples, pin 1 clocks, and pin 2 returns one bit at a time, MSB first.
const std = @import("std");
const Gyro = @This();

rate: i8 = 0,
shift: u16 = 0,
output: u1 = 0,
direction: u4 = 0,
latch: u4 = 0,
readable: bool = false,

pub fn detect(rom: []const u8) bool {
    return rom.len >= 0xb0 and std.mem.eql(u8, rom[0xac..0xaf], "RZW");
}

pub fn write(self: *Gyro, offset: u32, value: u16) void {
    const before = self.latch & self.direction;
    switch (offset) {
        0xc4 => self.latch = @truncate(value),
        0xc6 => self.direction = @truncate(value),
        0xc8 => {
            self.readable = value & 1 != 0;
            return;
        },
        else => return,
    }
    const pins = self.latch & self.direction;
    if (pins & 1 != 0) {
        self.shift = @intCast(0x6c0 + @divTrunc(@as(i32, self.rate) * 0x340, 100));
    } else if (before & 2 == 0 or pins & 2 != 0) return;
    self.output = @truncate(self.shift >> 15);
    self.shift <<= 1;
}

pub fn reg(self: Gyro, offset: u32) u16 {
    return switch (offset) {
        0xc4 => (self.latch & self.direction) | ((@as(u4, self.output) << 2) & ~self.direction),
        0xc6 => self.direction,
        0xc8 => @intFromBool(self.readable),
        else => 0,
    };
}
