//! Two endpoints on one local emulated timeline. The earlier endpoint steps first.
const std = @import("std");
const Emulator = @import("../lib.zig").Emulator;
const Buttons = @import("input.zig").Buttons;
const timing = @import("timing.zig");
const Cable = @This();

players: [2]*Emulator,
clocks: [2]u64 = .{ 0, 0 },
target: u64 = 0,
transfer: ?Transfer = null,

const Transfer = struct {
    mode: u2,
    parent: u1,
    with_peer: bool,
    words: [2]u32,
    end: u64,
};

pub fn connect(first: *Emulator, second: *Emulator) !Cable {
    if (first == second or first.machine.bus.serial.link != null or second.machine.bus.serial.link != null) return error.AlreadyLinked;
    var cable: Cable = .{ .players = .{ first, second } };
    for (cable.players, 0..) |player, i| {
        player.machine.bus.serial.link = .{ .child = i == 1 };
        player.machine.bus.serial.remaining = 0;
        player.machine.bus.serial.registers[8] &= 0x7f;
    }
    cable.lines();
    return cable;
}

pub fn disconnect(self: *Cable) void {
    for (self.players) |player| {
        const port = &player.machine.bus.serial;
        port.link = null;
        port.registers[8] &= 0x7f;
    }
    self.transfer = null;
}

fn mode(player: *Emulator) ?u2 {
    const port = &player.machine.bus.serial;
    return if (port.registers[0x15] & 0x80 == 0) port.mode() else null;
}

fn lines(self: *Cable) void {
    const ready = mode(self.players[0]) == 2 and mode(self.players[1]) == 2;
    for (self.players, 0..) |p, i| {
        const port = &p.machine.bus.serial;
        if (mode(p) == 2) {
            port.link.?.status = (if (i == 1) @as(u8, 0x14) else 0) | (if (ready) @as(u8, 8) else 0) | (port.link.?.status & 0x40);
        } else port.link.?.status = (self.players[1 - i].machine.bus.serial.registers[8] & 8) >> 1;
    }
}

fn service(self: *Cable) void {
    self.lines();
    if (self.transfer) |t| {
        const p = self.players[t.parent];
        if (mode(p) != t.mode or p.machine.bus.serial.registers[8] & 0x80 == 0) {
            if (t.with_peer) self.players[1 - t.parent].machine.bus.serial.registers[8] &= 0x7f;
            self.transfer = null;
            return;
        }
        if (@min(self.clocks[0], self.clocks[1]) < t.end) return;
        const peer = self.players[1 - t.parent];
        const connected = t.with_peer and mode(peer) == t.mode and peer.machine.bus.serial.registers[8] & 0x80 != 0;
        for (self.players, 0..) |player, i| {
            if (i != t.parent and !connected) continue;
            const port = &player.machine.bus.serial;
            const received = if (connected) t.words[1 - i] else 0xffffffff;
            switch (t.mode) {
                0 => port.registers[10] = @truncate(received),
                1 => std.mem.writeInt(u32, port.registers[0..4], received, .little),
                2 => {
                    std.mem.writeInt(u16, port.registers[0..2], @truncate(t.words[0]), .little);
                    std.mem.writeInt(u16, port.registers[2..4], if (connected) @truncate(t.words[1]) else 0xffff, .little);
                    if (!connected) port.link.?.status |= 0x40;
                },
                3 => unreachable,
            }
            port.registers[8] &= 0x7f;
            if (port.registers[9] & 0x40 != 0) player.machine.bus.requestInterrupt(1 << 7);
        }
        self.transfer = null;
        return;
    }
    for (self.players, 0..) |player, i| {
        const m = mode(player) orelse continue;
        const port = &player.machine.bus.serial;
        const control = port.registers[8];
        if (control & 0x80 == 0 or m == 3) continue;
        if (if (m == 2) i != 0 else control & 1 == 0) continue;
        const peer = self.players[1 - i];
        const other = &peer.machine.bus.serial;
        const connected = mode(peer) == m and (m == 2 or other.registers[8] & 0x81 == 0x80);
        var words: [2]u32 = undefined;
        for (self.players, 0..) |p, n| {
            const regs = &p.machine.bus.serial.registers;
            words[n] = switch (m) {
                0 => regs[10],
                1 => std.mem.readInt(u32, regs[0..4], .little),
                2 => std.mem.readInt(u16, regs[10..12], .little),
                3 => unreachable,
            };
            if (m == 2 and (n == i or connected)) {
                @memset(regs[0..8], 0xff);
                regs[8] |= 0x80;
                p.machine.bus.serial.link.?.status &= ~@as(u8, 0x40);
            }
        }
        // Multiplayer timings for a parent alone or with one child, in CPU
        // cycles (mGBA GBASIOCyclesPerTransfer, src/gba/sio.c).
        const duration: u64 = if (m == 2)
            ([_][2]u32{ .{ 31976, 63427 }, .{ 8378, 16241 }, .{ 5750, 10998 }, .{ 3140, 5755 } })[control & 3][@intFromBool(connected)]
        else
            port.normalDuration();
        self.transfer = .{ .mode = m, .parent = @intCast(i), .with_peer = connected, .words = words, .end = self.clocks[i] + duration };
        return;
    }
}

pub fn runFrame(self: *Cable, buttons: [2]Buttons) !void {
    self.target += if (self.target == 0) @as(u64, timing.cyclesUntil(self.players[0].machine.elapsed_cycles % timing.cycles_per_frame, timing.vblank_start, timing.cycles_per_frame)) else timing.cycles_per_frame;
    for (self.players, buttons) |p, keys| {
        p.machine.bus.setPressedButtons(keys);
        p.machine.bus.oam_latch = .dirty;
    }
    defer for (self.players) |p| {
        p.machine.bus.oam_latch = .untracked;
    };
    while (@min(self.clocks[0], self.clocks[1]) < self.target) {
        self.service();
        const i: usize = @intFromBool(self.clocks[1] < self.clocks[0]);
        const m = &self.players[i].machine;
        const before = m.elapsed_cycles;
        try m.stepTimed();
        const elapsed = m.elapsed_cycles - before;
        // STOP freezes the guest oscillator while the other endpoint keeps running.
        self.clocks[i] += if (elapsed != 0) elapsed else @min(64, self.target - self.clocks[i]);
    }
    self.service();
    for (self.players) |p| if (p.machine.bus.audio.capture) |sink| if (sink.failure) |err| return err;
}

test "serial link cable exchanges guest ROM data and interrupts both endpoints" {
    const a = std.testing.allocator;
    const players = [2]*Emulator{ try a.create(Emulator), try a.create(Emulator) };
    defer for (players) |p| a.destroy(p);
    const payloads = [2]u32{ 0x1357_2468, 0xabcd_ef01 };
    for ([_]u2{ 0, 1, 2 }) |m| {
        var roms: [2][116]u8 = undefined;
        for (players, &roms, 0..) |p, *rom, i| {
            const ctrl = @as(u32, m) << 12 | 0x4002 | @intFromBool(i == 0);
            const start = ctrl | @as(u32, if (m == 2 and i == 1) 0 else 0x80);
            const words = [_]u32{
                0xe59f0058, 0xe3a01000, 0xe1c011b4, // Load SIO base and clear RCNT.
                0xe59f2050, 0xe59f3050, 0xe1c020b8, // Select mode.
                0xe1c030ba, 0xe5803000, // Write 8/16- and 32-bit send registers.
                0xe59f4044, 0xe2544001, 0x1afffffd, // Let the external-clock player arm first.
                0xe59f503c, 0xe1c050b8, // Start via SIOCNT.
                0xe1d06eb2, 0xe3160080, 0x0afffffc, // Poll IF until serial completion.
                0xe5908000, 0xe1d090ba, // Read SIOMULTI0/1 or SIODATA into r8/r9.
                0xe3a07405,  0xe1c780b0, // Display the low word as backdrop color.
                0xe3a07301,  0xe3a01000,
                0xe1c710b0,  0xeafffffe,
                0x04000120,  ctrl,
                payloads[i], if (i == 0) 128 else 1,
                start,
            };
            for (words, 0..) |w, n| std.mem.writeInt(u32, rom[n * 4 ..][0..4], w, .little);
            try p.init(rom, .{});
        }
        var cable = try Cable.connect(players[0], players[1]);
        defer cable.disconnect();
        try cable.runFrame(.{ 0, 0 });
        for (players, 0..) |p, i| {
            const port = &p.machine.bus.serial;
            try std.testing.expectEqual(@as(u16, 0x80), p.machine.bus.irq_flags & 0x80);
            try std.testing.expectEqual(@as(u8, 0), port.registers[8] & 0x80);
            switch (m) {
                0 => try std.testing.expectEqual(@as(u8, @truncate(payloads[1 - i])), @as(u8, @truncate(p.machine.cpu.registers[9]))),
                1 => try std.testing.expectEqual(payloads[1 - i], p.machine.cpu.registers[8]),
                2 => {
                    try std.testing.expectEqual(@as(u32, 0xef012468), p.machine.cpu.registers[8]);
                    try std.testing.expectEqual(@as(u32, 0xffffffff), port.read(u32, 0x04000124));
                    try std.testing.expectEqual(@as(u8, if (i == 0) 8 else 0x1c), port.read(u8, 0x04000128) & 0x7c);
                },
                else => unreachable,
            }
        }
    }
}
