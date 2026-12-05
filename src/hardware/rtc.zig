//! S-3511A cartridge calendar and three-wire serial interface.
const std = @import("std");
const Rtc = @This();
pub const epoch: i64 = 946684800; // 2000-01-01 UTC.
const century: i64 = 36525 * 86400;
pub const Data = struct { offset: i64 = 0, status: u8 = 0x40, weekday_adjust: u3 = 0 };

battery: Data = .{},
// The desktop supplies wall time outside recordings. Other hosts advance by CPU clocks.
host_driven: bool = false,
seconds: i64 = epoch,
phase: u24 = 0,
direction: u4 = 0,
latch: u4 = 0,
readable: bool = false,
pins: u4 = 0,
output: u1 = 1,
command: u8 = 0,
mode: enum { command, read, write, idle } = .command,
bit: u3 = 0,
index: u3 = 0,
bytes: [7]u8 = @splat(0),

pub fn detect(rom: []const u8) bool {
    if (rom.len >= 0xb0) {
        for ([_][]const u8{ "AXV", "AXP", "BPE", "U3I", "U32", "U33", "BR4", "BLJ", "BLV", "BKA" }) |code| {
            if (std.mem.eql(u8, rom[0xac..0xaf], code)) return true;
        }
    }
    return std.mem.indexOf(u8, rom, "SIIRTC_V") != null;
}

pub noinline fn advance(self: *Rtc, cycles: u64) bool {
    if (self.host_driven) return false;
    const ticks = @as(u64, self.phase) + cycles;
    self.phase = @truncate(ticks);
    if (ticks >> 24 == 0) return false;
    return self.setSeconds(self.seconds +| @as(i64, @intCast(ticks >> 24)));
}

pub fn minuteIrqEnabled(self: *const Rtc) bool {
    return self.battery.status & 8 != 0;
}

pub fn setSeconds(self: *Rtc, seconds: i64) bool {
    const previous = self.seconds;
    self.seconds = seconds;
    if (!self.minuteIrqEnabled() or seconds <= previous) return false;
    const adjustment: i128 = self.battery.offset;
    return @divFloor(@as(i128, previous) + adjustment, 60) !=
        @divFloor(@as(i128, seconds) + adjustment, 60);
}

fn leap(year: u8) bool {
    return year % 4 == 0;
}

fn monthDays(year: u8, month: u8) u8 {
    return switch (month) {
        2 => if (leap(year)) 29 else 28,
        4, 6, 9, 11 => 30,
        else => 31,
    };
}

fn bcd(n: u8) u8 {
    return n / 10 * 16 + n % 10;
}

fn decimal(raw: u8, max: u8) ?u8 {
    const n = (raw >> 4) * 10 + (raw & 15);
    return if (raw & 15 <= 9 and n <= max) n else null;
}

fn elapsed(self: *const Rtc) i128 {
    return @as(i128, self.seconds) + self.battery.offset - epoch;
}

fn calendar(self: *const Rtc) [7]u8 {
    const timestamp: i64 = @intCast(@mod(self.elapsed(), century));
    var day: u32 = @intCast(@divTrunc(timestamp, 86400));
    var year: u8 = 0;
    while (day >= @as(u32, 365) + @intFromBool(leap(year))) : (year += 1)
        day -= @as(u32, 365) + @intFromBool(leap(year));
    var month: u8 = 1;
    while (day >= monthDays(year, month)) : (month += 1) day -= monthDays(year, month);
    const hour: u8 = @intCast(@mod(@divTrunc(timestamp, 3600), 24));
    const h = bcd(if (self.battery.status & 0x40 != 0) hour else hour % 12) | (@as(u8, @intFromBool(hour >= 12)) << 7);
    const weekday = @mod(@divFloor(self.elapsed(), 86400) + 6 + self.battery.weekday_adjust, 7);
    return .{
        bcd(year),                                         bcd(month),                         bcd(@intCast(day + 1)), @intCast(weekday), h,
        bcd(@intCast(@mod(@divTrunc(timestamp, 60), 60))), bcd(@intCast(@mod(timestamp, 60))),
    };
}

fn setTime(self: *Rtc) void {
    const full = self.command == 0x64;
    const t = if (full) self.bytes[4..7] else self.bytes[0..3];
    const hour: u8 = if (self.battery.status & 0x40 != 0)
        decimal(t[0] & 0x7f, 23) orelse return
    else
        (decimal(t[0] & 0x7f, 11) orelse return) + @as(u8, t[0] >> 7) * 12;
    const minute = decimal(t[1], 59) orelse return;
    const second = decimal(t[2], 59) orelse return;
    const daytime = @as(i64, hour) * 3600 + @as(i64, minute) * 60 + second;
    if (full) {
        const year = decimal(self.bytes[0], 99) orelse return;
        const month = decimal(self.bytes[1], 12) orelse return;
        if (month == 0) return;
        const day = decimal(self.bytes[2], monthDays(year, month)) orelse return;
        if (day == 0 or self.bytes[3] > 6) return;
        var days = @as(i64, year) * 365 + @divTrunc(@as(i64, year) + 3, 4);
        for (1..month) |m| days += monthDays(year, @intCast(m));
        days += day - 1;
        self.battery.weekday_adjust = @intCast(@mod(self.bytes[3] - @as(i64, days + 6), 7));
        self.battery.offset = epoch + days * 86400 + daytime -| self.seconds;
    } else {
        const old_daytime: i64 = @intCast(@mod(self.elapsed(), 86400));
        self.battery.offset +|= daytime - old_daytime;
    }
    self.phase = 0;
}

fn begin(self: *Rtc) bool {
    if (self.command >> 4 != 6) self.command = @bitReverse(self.command);
    self.index = 0;
    self.bytes = @splat(0);
    self.mode = switch (self.command) {
        0x62, 0x64, 0x66 => .write,
        0x63, 0x65, 0x67 => .read,
        else => .idle,
    };
    switch (self.command) {
        0x60, 0x61 => {
            self.battery = .{ .status = 0, .weekday_adjust = 1, .offset = epoch -| self.seconds };
            self.phase = 0;
        },
        0x63 => self.bytes[0] = self.battery.status,
        0x65 => self.bytes = self.calendar(),
        0x67 => self.bytes[0..3].* = self.calendar()[4..7].*,
        0x6c, 0x6d => return true, // Force Game Pak IRQ.
        else => {},
    }
    return false;
}

pub fn reg(self: *const Rtc, offset: u32) u16 {
    return switch (offset) {
        0xc4 => self.pins | (@as(u4, self.output) << 1 & ~self.direction),
        0xc6 => self.direction,
        0xc8 => @intFromBool(self.readable),
        else => 0,
    };
}

pub fn write(self: *Rtc, offset: u32, value: u16) bool {
    switch (offset) {
        0xc4 => self.latch = @truncate(value),
        0xc6 => self.direction = @truncate(value),
        0xc8 => {
            self.readable = value & 1 != 0;
            return false;
        },
        else => return false,
    }
    const old = self.pins;
    self.pins = self.latch & self.direction;
    if (self.pins & 4 == 0 or old & 4 == 0) {
        self.mode = .command;
        self.command = 0;
        self.bit = 0;
        self.output = 1;
        return false;
    }
    if ((old ^ self.pins) & 1 == 0) return false;
    const rising = self.pins & 1 != 0;
    const incoming: u8 = (self.pins >> 1) & 1;
    const last = self.bit == 7;
    switch (self.mode) {
        .command => if (rising) {
            self.command |= incoming << self.bit;
            self.bit +%= 1;
            if (last) return self.begin();
        },
        .read, .write => {
            const reading = self.mode == .read;
            if (rising == reading) return false;
            if (reading) {
                self.output = @truncate(self.bytes[self.index] >> self.bit);
            } else self.bytes[self.index] |= incoming << self.bit;
            self.bit +%= 1;
            if (!last) return false;
            self.index += 1;
            const size: u3 = switch (self.command & 0xfe) {
                0x62 => 1,
                0x64 => 7,
                else => 3,
            };
            if (self.index == size) {
                if (!reading) {
                    if (self.command == 0x62) self.battery.status = self.bytes[0] & 0x6a else self.setTime();
                }
                self.index = 0;
                if (!reading) self.mode = .idle;
            }
        },
        .idle => {},
    }
    return false;
}

test "RTC weekday continues through two-digit year wrap, time-only writes preserve the date" {
    var rtc: Rtc = .{ .seconds = epoch + century - 1 };
    const previous = rtc.calendar();
    try std.testing.expectEqualSlices(u8, &.{ 0x99, 0x12, 0x31 }, previous[0..3]);
    _ = rtc.advance(1 << 24);
    const next = rtc.calendar();
    try std.testing.expectEqualSlices(u8, &.{ 0, 1, 1 }, next[0..3]);
    try std.testing.expectEqual((previous[3] + 1) % 7, next[3]);
    rtc.command = 0x66;
    rtc.bytes[0..3].* = .{ 0x12, 0x34, 0x56 };
    rtc.setTime();
    try std.testing.expectEqualSlices(u8, next[0..4], rtc.calendar()[0..4]);
}
