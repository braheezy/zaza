const std = @import("std");
const Gate = @import("battle_chip_gate.zig");
const Serial = @This();

pub const base: u32 = 0x0400_0120;
pub const rcnt_address: u32 = base + 0x14;
// A disconnected port receives high bits on its serial input.
remaining: u32 = 0,
gate: ?Gate = null,
// Cable-owned line levels and player identity, excluded from single-machine states.
link: ?struct { child: bool, status: u8 = 0, changed: bool = false } = null,
registers: [0x16]u8 = @splat(0),
joy_control: u8 = 0,
joy_status: u8 = 0,
joy_receive: [4]u8 = @splat(0),
joy_transmit: [4]u8 = @splat(0),

pub const joycnt_address: u32 = 0x0400_0140;
const joy_receive_address: u32 = 0x0400_0150;
const joy_transmit_address: u32 = 0x0400_0154;
const joystat_address: u32 = 0x0400_0158;
// Effective fixed overhead calibrated against the normal-mode SIO timing ROM.
// Its timer includes BIOS Halt and IRQ return, so it cannot isolate the wire delay.
const normal_transfer_overhead: u32 = 6;
const joy_irq_enable: u8 = 1 << 6;
const joy_event_flags: u8 = 0x07;
const joy_transmit_pending: u8 = 1 << 1;
const joy_receive_pending: u8 = 1 << 3;
const joy_status_writable: u8 = 0x30;

pub fn contains(address: u32) bool {
    return switch (address) {
        base...base + 0xB, base + 0x14...base + 0x17 => true,
        joycnt_address...joystat_address + 3 => true,
        else => false,
    };
}

pub fn read(self: *Serial, comptime T: type, address: u32) T {
    comptime std.debug.assert(T == u8 or T == u16 or T == u32);
    std.debug.assert(contains(address));
    var value: T = 0;
    for (0..@sizeOf(T)) |index| {
        const byte_address = address + @as(u32, @intCast(index));
        // A word access to RCNT includes an unused upper halfword.
        if (contains(byte_address)) {
            const byte = self.readByte(byte_address);
            value |= @as(T, byte) << @intCast(index * 8);
        }
    }
    return value;
}

pub fn write(self: *Serial, comptime T: type, address: u32, value: T) void {
    comptime std.debug.assert(T == u8 or T == u16 or T == u32);
    std.debug.assert(contains(address));
    const was_busy = self.registers[8] & 0x80 != 0;
    for (0..@sizeOf(T)) |index| {
        const byte_address = address + @as(u32, @intCast(index));
        if (contains(byte_address)) {
            const byte: u8 = @truncate(value >> @intCast(index * 8));
            self.writeByte(byte_address, byte);
        }
    }
    // Reserved control bits do not retain writes (GBATEK SIO register map).
    self.registers[9] &= 0x7F;
    self.registers[0x15] &= 0xC1;
    if (self.link) |*lines| {
        lines.changed = true;
        if (lines.child and self.mode() == 2 and self.registers[0x15] & 0x80 == 0)
            self.registers[8] = (self.registers[8] & 0x7f) | @as(u8, if (was_busy) 0x80 else 0);
    }
    const control = self.registers[8];
    if (self.gateActive() and control & 0x80 != 0) {
        if (!was_busy or self.remaining == 0) {
            self.gate.?.command = std.mem.readInt(u16, self.registers[10..12], .little);
            @memset(self.registers[0..8], 0xff);
            self.remaining = multiplayerDuration(@truncate(control), 2);
        }
    } else if (self.link != null or control & 0x80 == 0 or !self.normalInternalClock()) {
        self.remaining = 0;
    } else if (!was_busy) {
        self.remaining = self.normalDuration();
    }
}

pub fn multiplayerDuration(baud: u2, stations: usize) u32 {
    const cycles = [4][4]u32{
        .{ 31976, 63427, 94884, 125829 }, .{ 8378, 16241, 24104, 31457 },
        .{ 5750, 10998, 16241, 20972 },   .{ 3140, 5755, 8376, 10486 },
    };
    return cycles[baud][stations - 1];
}

fn gateActive(self: *const Serial) bool {
    return self.gate != null and self.link == null and self.registers[0x15] & 0x80 == 0 and self.mode() == 2;
}

pub fn chip(self: *const Serial) ?u16 {
    return if (self.gate) |g| g.chip else null;
}

pub fn selection(self: *const Serial) ?Gate.Selection {
    const gate = self.gate orelse return null;
    return .{ .kind = gate.kind, .id = gate.chip };
}

pub fn setChip(self: *Serial, id: ?u16) void {
    self.selectGate(if (id) |value| .{ .kind = .original, .id = value } else null);
}

pub fn selectGate(self: *Serial, selected: ?Gate.Selection) void {
    if (self.gate) |*gate| {
        if (selected) |value| {
            if (value.kind == gate.kind) {
                gate.chip = value.id;
                return;
            }
        }
        if (self.gateActive()) {
            self.remaining = 0;
            self.registers[8] &= 0x7f;
        }
    }
    self.gate = if (selected) |value| .{ .kind = value.kind, .chip = value.id } else null;
}

pub fn normalDuration(self: *const Serial) u32 {
    const bits: u32 = if (self.mode() == 1) 32 else 8;
    const period: u32 = if (self.registers[8] & 2 == 0) 64 else 8;
    return normal_transfer_overhead + bits * period;
}

pub fn mode(self: *const Serial) u2 {
    return @truncate(self.registers[9] >> 4);
}

fn normalInternalClock(self: *const Serial) bool {
    return self.registers[0x15] & 0x80 == 0 and self.mode() < 2 and self.registers[8] & 1 != 0;
}

pub fn cyclesUntilCompletion(self: *const Serial) u64 {
    return if (self.remaining == 0) std.math.maxInt(u64) else self.remaining;
}

pub fn advance(self: *Serial, cycles: u64) u14 {
    if (self.remaining == 0) return 0;
    self.remaining -= @intCast(@min(cycles, self.remaining));
    if (self.remaining != 0) return 0;
    self.registers[8] &= ~@as(u8, 0x80);
    if (self.gateActive()) {
        const gate = &self.gate.?;
        std.mem.writeInt(u16, self.registers[0..2], gate.command, .little);
        std.mem.writeInt(u16, self.registers[2..4], gate.exchange(), .little);
    } else if (self.mode() == 1) {
        // BN6 probes a connected Gate in normal 32-bit mode before multiplayer polling.
        @memset(self.registers[0..4], if (self.gate != null) 0 else 0xff);
    } else self.registers[10] = 0xff;
    return if (self.registers[9] & 0x40 != 0) 1 << 7 else 0;
}

fn readByte(self: *Serial, address: u32) u8 {
    if (address < joycnt_address) {
        const offset = address - base;
        return switch (offset) {
            0...3 => if (self.mode() == 1 or self.mode() == 2) self.registers[offset] else 0,
            4...7 => if (self.gateActive() or (self.link != null and self.mode() == 2)) self.registers[offset] else 0,
            0x16, 0x17 => 0,
            8 => if (self.gateActive()) (self.registers[8] & 0x83) | 8 else if (self.link != null and self.mode() == 2)
                (self.registers[8] & 0x83) | self.link.?.status
            else if (self.link != null and self.mode() < 2)
                (self.registers[8] & 0x8b) | (self.link.?.status & 4)
            else
                (self.registers[8] & @as(u8, if (self.mode() == 3) 0xAF else 0x8B)) | 4,
            10, 11 => if (self.mode() == 3) 0 else self.registers[offset],
            0x14 => switch (self.registers[0x15] >> 6) {
                3 => self.registers[offset] & 0xFC,
                2 => self.registers[offset],
                else => if (self.gateActive())
                    (self.registers[offset] & 0xf0) | 2 | @intFromBool(self.remaining == 0)
                else if (self.link != null and self.mode() == 2)
                    (self.registers[offset] & 0xf0) | (self.link.?.status & 4) | ((self.link.?.status & 8) >> 2) | @intFromBool(self.registers[8] & 0x80 == 0)
                else
                    (self.registers[offset] & 0xF0) | @as(u8, if (self.mode() < 2) 5 else 15),
            },
            else => self.registers[offset],
        };
    }
    return switch (address) {
        joycnt_address => self.joy_control,
        joy_receive_address...joy_receive_address + 3 => result: {
            self.joy_status &= ~joy_receive_pending;
            break :result self.joy_receive[address - joy_receive_address];
        },
        // The link master reads the outgoing payload. Local reads return zero.
        joy_transmit_address...joy_transmit_address + 3 => 0,
        joystat_address => self.joy_status,
        // BIOS word accesses include unused lanes. Open-bus reads remain unmodeled.
        else => 0,
    };
}

fn writeByte(self: *Serial, address: u32, byte: u8) void {
    if (address < joycnt_address) {
        const offset = address - base;
        if (offset >= self.registers.len or (offset < 8 and (offset >= 4 or self.mode() != 1))) return;
        self.registers[offset] = byte;
        return;
    }
    switch (address) {
        joycnt_address => {
            // Software can acknowledge an event but only the link can raise it.
            const pending = self.joy_control & joy_event_flags & ~byte;
            self.joy_control = pending | (byte & joy_irq_enable);
        },
        // Incoming data belongs to the link master.
        joy_receive_address...joy_receive_address + 3 => {},
        joy_transmit_address...joy_transmit_address + 3 => {
            self.joy_transmit[address - joy_transmit_address] = byte;
            self.joy_status |= joy_transmit_pending;
        },
        joystat_address => {
            self.joy_status = (self.joy_status & ~joy_status_writable) | (byte & joy_status_writable);
        },
        else => {}, // Unused bytes have no write side effects.
    }
}

test "serial byte writes preserve adjacent data and word accesses are little endian" {
    // BIOS uses byte stores even for registers also accessible as halfwords.
    var serial: Serial = .{};
    serial.write(u16, base + 8, 0x1000);
    serial.write(u32, base, 0x4433_2211);
    serial.write(u8, base + 1, 0xAA);
    try std.testing.expectEqual(@as(u32, 0x4433_AA11), serial.read(u32, base));
    serial.write(u16, base + 8, 0);
    serial.write(u32, base + 0x14, 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u32, 0xC1FC), serial.read(u32, base + 0x14));
    try std.testing.expect(!contains(0x0400_0130));
    try std.testing.expect(!contains(base + 0xC));
}

test "JoyBus control writes acknowledge only selected events" {
    var serial: Serial = .{ .joy_control = 0x47 };
    serial.write(u32, joycnt_address, 0xFFFF_FF42);
    try std.testing.expectEqual(@as(u32, 0x45), serial.read(u32, joycnt_address));
    serial.write(u8, joycnt_address + 1, 0xFF);
    try std.testing.expectEqual(@as(u16, 0x45), serial.read(u16, joycnt_address));
    serial.write(u8, joycnt_address, 0x07);
    try std.testing.expectEqual(@as(u8, 0), serial.read(u8, joycnt_address));
}

test "JoyBus data accesses update local status without creating link events" {
    var serial: Serial = .{
        .joy_status = joy_receive_pending,
        .joy_receive = .{ 0x78, 0x56, 0x34, 0x12 },
    };
    serial.write(u32, joy_receive_address, 0xFFFF_FFFF);
    serial.write(u32, joy_transmit_address, 0xABCD_EF12);
    serial.write(u32, joystat_address, 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u32, 0x3A), serial.read(u32, joystat_address));
    try std.testing.expectEqual(@as(u32, 0), serial.read(u32, joy_transmit_address));
    try std.testing.expectEqual(@as(u32, 0xABCD_EF12), std.mem.readInt(u32, &serial.joy_transmit, .little));
    try std.testing.expectEqual(@as(u16, 0x1234), serial.read(u16, joy_receive_address + 2));
    try std.testing.expectEqual(@as(u8, 0x32), serial.read(u8, joystat_address));
    try std.testing.expectEqual(@as(u32, 0), serial.read(u32, joycnt_address));
}

test "normal serial transfers need a clock and raise one IRQ at completion" {
    var serial: Serial = .{};
    serial.write(u16, base + 8, 0x4080); // External clock, no peer.
    try std.testing.expectEqual(@as(u14, 0), serial.advance(4096));
    try std.testing.expect(serial.read(u16, base + 8) & 0x80 != 0);

    serial.write(u16, base + 8, 0);
    serial.write(u16, base + 8, 0x4083); // Eight bits at eight CPU clocks per bit.
    try std.testing.expectEqual(@as(u14, 0), serial.advance(69));
    try std.testing.expect(serial.read(u16, base + 8) & 0x80 != 0);
    try std.testing.expectEqual(@as(u14, 1 << 7), serial.advance(1));
    try std.testing.expect(serial.read(u16, base + 8) & 0x80 == 0);
    try std.testing.expectEqual(@as(u8, 0xFF), serial.read(u8, base + 10));
    try std.testing.expectEqual(@as(u14, 0), serial.advance(64));
}

test "BattleChip Gate exchanges timed multiplayer words, reports the chip and resynchronizes" {
    var port: Serial = .{};
    port.setChip(1);
    const words = [_]u16{ 0xa380, 0x8fff, 0xa380, 0, 0, 0xc7d6, 0xa9b8, 0, 0, 0, 0, 0xa380, 0, 0, 0, 0, 0 };
    const replies = [_]u16{ 0xffc6, 0xffc6, 0xffc6, 0xffff, 0xffff, 0xfe, 0xfffe, 1, 0, 0, 0xffc6, 0xffc6, 0xffff, 0xffff, 1, 0xfffb, 0 };
    for (words, replies, 0..) |word, reply, i| {
        if (i == 10) port.setChip(0);
        port.write(u16, base + 10, word);
        port.write(u16, base + 8, 0x6083);
        try std.testing.expectEqual(0x8b, port.read(u8, base + 8));
        try std.testing.expectEqual(0, port.advance(5754));
        try std.testing.expectEqual(1 << 7, port.advance(1));
        try std.testing.expectEqual(0x600b, port.read(u16, base + 8));
        try std.testing.expectEqual(word, port.read(u16, base));
        try std.testing.expectEqual(reply, port.read(u16, base + 2));
        try std.testing.expectEqual(0xffffffff, port.read(u32, base + 4));
    }
    port.write(u16, base + 10, 0xa3d0);
    port.write(u16, base + 8, 0x2083);
    _ = port.advance(5755);
    try std.testing.expectEqual(0xffc6, port.read(u16, base + 2));
    port.setChip(null);
    try std.testing.expectEqual(0, port.read(u16, base + 8) & 8);
}

test "BattleChip Gate regional Beast identities, normal probe and multiplayer chip reply" {
    var rom = [_]u8{0} ** 0xb0;
    for ([_]u8{ 'J', 'E', 'P' }, [_]u16{ 0xffc4, 0xff00, 0xff00 }) |region, expected| {
        rom[0xaf] = region;
        var port: Serial = .{};
        port.selectGate(.{ .kind = Gate.Kind.beastForRom(&rom), .id = 336 });
        port.write(u16, base + 8, 0x1003);
        port.write(u32, base, 0xffffffff);
        port.write(u16, base + 8, 0x5083);
        try std.testing.expectEqual(1 << 7, port.advance(port.normalDuration()));
        try std.testing.expectEqual(0, port.read(u32, base));
        for ([_]u16{ 0x8fff, 0xa3b0, 0, 0, 0, 0, 0 }, [_]u16{ expected, expected, 0xffff, 0xffff, 0xfe, 0xfffe, 336 }) |cmd, reply| {
            port.write(u16, base + 10, cmd);
            port.write(u16, base + 8, 0x6083);
            try std.testing.expectEqual(1 << 7, port.advance(multiplayerDuration(3, 2)));
            try std.testing.expectEqual(reply, port.read(u16, base + 2));
        }
    }
    try std.testing.expectEqual(.beast, Gate.Kind.beastForRom(&.{}));
}
