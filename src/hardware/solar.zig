//! Boktai shares cartridge GPIO with the RTC. The solar comparator is selected
//! with pin 2 low. Reset samples the light, then rising clocks count toward it.
const std = @import("std");
const Solar = @This();

level: u8 = 50,
threshold: u8 = 255,
count: u12 = 0,
direction: u4 = 0,
latch: u4 = 0,
readable: bool = false,

pub fn detect(rom: []const u8) bool {
    if (rom.len < 0xb0) return false;
    for ([_][]const u8{ "U3I", "U32", "U33" }) |code| {
        if (std.mem.eql(u8, rom[0xac..0xaf], code)) return true;
    }
    return false;
}

// Interpolate between the ten Boktai meter steps used by mGBA.
fn sample(percent: u8) u8 {
    const counts = [_]u8{ 233, 228, 222, 215, 206, 191, 171, 149, 124, 94, 50 };
    if (percent >= 100) return counts[10];
    const i = percent / 10;
    return counts[i] - @as(u8, @intCast(@as(u16, counts[i] - counts[i + 1]) * (percent % 10) / 10));
}

pub fn reg(self: Solar, offset: u32, rtc_value: u16) u16 {
    const pins = self.latch & self.direction;
    return switch (offset) {
        0xc4 => if (pins & 4 != 0) rtc_value | pins else pins |
            (@as(u4, @intFromBool(self.count >= self.threshold)) << 3 & ~self.direction),
        0xc6 => self.direction,
        0xc8 => @intFromBool(self.readable),
        else => 0,
    };
}

pub fn write(self: *Solar, offset: u32, value: u16) void {
    const old = self.direction & self.latch;
    switch (offset) {
        0xc4 => self.latch = @truncate(value),
        0xc6 => self.direction = @truncate(value),
        0xc8 => {
            self.readable = value & 1 != 0;
            return;
        },
        else => return,
    }
    const pins = self.direction & self.latch;
    if (pins & 4 != 0) return;
    if (pins & 2 != 0) {
        self.count = 0;
        self.threshold = sample(self.level);
    } else if (pins & 1 != 0 and old & 1 == 0) {
        self.count +%= 1;
    }
}
