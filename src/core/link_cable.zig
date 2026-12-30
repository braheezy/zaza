//! Two to four endpoints on one local emulated timeline. The earlier endpoint steps first.
const std = @import("std");
const Emulator = @import("../lib.zig").Emulator;
const Buttons = @import("input.zig").Buttons;
const timing = @import("timing.zig");
const Cable = @This();

pub const capacity = 4;

players: [capacity]*Emulator,
count: usize,
clocks: [capacity]u64 = @splat(0),
target: u64 = 0,
transfer: ?Transfer = null,
wireless: ?@import("wireless.zig") = null,

const Transfer = struct {
    mode: u2,
    parent: usize,
    participants: [capacity]bool = @splat(false),
    words: [capacity]u32 = @splat(0xffffffff),
    end: u64,
};

pub fn connect(first: *Emulator, second: *Emulator) !Cable {
    return connectPlayers(&.{ first, second });
}

pub fn connectPlayers(players: []const *Emulator) !Cable {
    if (players.len < 2 or players.len > capacity) return error.InvalidPlayerCount;
    for (players, 0..) |player, i| {
        if (player.machine.bus.serial.gate != null or player.machine.bus.serial.link != null or std.mem.indexOfScalar(*Emulator, players[0..i], player) != null)
            return error.AlreadyLinked;
    }
    var cable: Cable = .{ .players = undefined, .count = players.len };
    @memcpy(cable.players[0..players.len], players);
    for (players, 0..) |player, i| {
        player.machine.bus.serial.link = .{ .child = i != 0 };
        player.machine.bus.serial.remaining = 0;
        player.machine.bus.serial.registers[8] &= 0x7f;
    }
    cable.lines();
    return cable;
}

pub fn connectWireless(players: []const *Emulator) !Cable {
    var session = try connectPlayers(players);
    session.wireless = .{};
    for (players) |p| p.machine.bus.serial.link = .{ .child = false };
    return session;
}

pub fn disconnect(self: *Cable) void {
    for (self.players[0..self.count]) |player| {
        const port = &player.machine.bus.serial;
        port.link = null;
        port.registers[8] &= 0x7f;
    }
    self.transfer = null;
    self.wireless = null;
}

fn mode(player: *Emulator) ?u2 {
    const port = &player.machine.bus.serial;
    return if (port.registers[0x15] & 0x80 == 0) port.mode() else null;
}

// A two-player normal-mode cable crosses the data lines. The e-Reader
// uses the GBA multiplayer cable even during the 32-bit download phase.
// Its parent SI stays grounded and each child receives the preceding SO.
fn normalInput(self: *const Cable, station: usize) ?usize {
    if (self.count == 2 and self.players[1].machine.bus.e_reader == null) return 1 - station;
    return if (station == 0) null else station - 1;
}

fn lines(self: *Cable) void {
    var ready = true;
    for (self.players[0..self.count]) |p| ready = ready and mode(p) == 2;
    for (self.players[0..self.count], 0..) |p, i| {
        const port = &p.machine.bus.serial;
        if (mode(p) == 2) {
            const identity: u8 = @intCast(i << 4);
            port.link.?.status = identity | (if (i != 0) @as(u8, 4) else 0) |
                (if (ready) @as(u8, 8) else 0) | (port.link.?.status & 0x40);
        } else port.link.?.status = if (self.normalInput(i)) |source| (self.players[source].machine.bus.serial.registers[8] & 8) >> 1 else 0;
    }
}

fn service(self: *Cable, earliest: u64) void {
    self.lines();
    if (self.transfer) |t| {
        const parent = self.players[t.parent];
        if (mode(parent) != t.mode or parent.machine.bus.serial.registers[8] & 0x80 == 0) {
            for (self.players[0..self.count], 0..) |p, i| {
                if (t.participants[i] and mode(p) == t.mode) p.machine.bus.serial.registers[8] &= 0x7f;
            }
            self.transfer = null;
        } else if (earliest >= t.end) {
            self.complete(t);
            self.transfer = null;
        } else if (t.mode == 1 and t.parent == 0 and self.count == 2 and self.normalInput(0) == null) {
            // The cable models whole words, not individual clock edges. The
            // e-Reader can rearm its external clock in the previous IRQ while
            // the next word is in flight. It has no return data line to sample.
            const child = self.players[1];
            if (mode(child) == 1 and child.machine.bus.serial.registers[8] & 0x81 == 0x80)
                self.transfer.?.participants[1] = true;
        }
        return;
    }

    for (self.players[0..self.count], 0..) |player, i| {
        const m = mode(player) orelse continue;
        const port = &player.machine.bus.serial;
        const control = port.registers[8];
        if (control & 0x80 == 0 or m == 3) continue;
        if (if (m == 2) i != 0 else control & 1 == 0) continue;
        var transfer: Transfer = .{ .mode = m, .parent = i, .end = self.clocks[i] };
        if (m == 2) {
            var joined: usize = 0;
            // The multiplayer line follows the cable chain in player order.
            for (self.players[0..self.count], 0..) |p, n| {
                if (mode(p) != 2) break;
                const serial = &p.machine.bus.serial;
                transfer.participants[n] = true;
                transfer.words[n] = std.mem.readInt(u16, serial.registers[10..12], .little);
                @memset(serial.registers[0..8], 0xff);
                serial.registers[8] |= 0x80;
                serial.link.?.status &= ~@as(u8, 0x40);
                joined += 1;
            }
            // CPU cycles by baud rate and number of stations (mGBA GBASIOCyclesPerTransfer).
            transfer.end += @TypeOf(port.*).multiplayerDuration(@truncate(control), joined);
        } else {
            transfer.end += port.normalDuration();
            for (self.players[0..self.count], 0..) |p, n| {
                const regs = &p.machine.bus.serial.registers;
                if (n != i and (mode(p) != m or regs[8] & 0x81 != 0x80)) continue;
                transfer.participants[n] = true;
                transfer.words[n] = if (m == 0) regs[10] else std.mem.readInt(u32, regs[0..4], .little);
            }
        }
        self.transfer = transfer;
        return;
    }
}

fn complete(self: *Cable, t: Transfer) void {
    var words = t.words;
    var receiving = t.participants;
    for (self.players[0..self.count], 0..) |p, i| {
        receiving[i] = receiving[i] and mode(p) == t.mode and p.machine.bus.serial.registers[8] & 0x80 != 0;
        if (!receiving[i]) words[i] = 0xffffffff;
    }
    for (self.players[0..self.count], 0..) |p, i| {
        if (!receiving[i]) continue;
        const port = &p.machine.bus.serial;
        if (t.mode == 2) {
            for (words, 0..) |word, n| std.mem.writeInt(u16, port.registers[n * 2 ..][0..2], @truncate(word), .little);
            if (std.mem.indexOfScalar(bool, receiving[0..self.count], false) != null) port.link.?.status |= 0x40;
        } else {
            const peer_word = if (self.normalInput(i)) |source| words[source] else 0;
            if (t.mode == 0) port.registers[10] = @truncate(peer_word) else std.mem.writeInt(u32, port.registers[0..4], peer_word, .little);
        }
        port.registers[8] &= 0x7f;
        if (port.registers[9] & 0x40 != 0) p.machine.bus.requestInterrupt(1 << 7);
    }
}

pub fn runFrame(self: *Cable, buttons: [2]Buttons) !void {
    return self.runPlayersFrame(&buttons);
}

pub fn runPlayersFrame(self: *Cable, buttons: []const Buttons) !void {
    if (buttons.len != self.count) return error.InvalidPlayerCount;
    self.target += if (self.target == 0) @as(u64, timing.cyclesUntil(self.players[0].machine.elapsed_cycles % timing.cycles_per_frame, timing.vblank_start, timing.cycles_per_frame)) else timing.cycles_per_frame;
    for (self.players[0..self.count], buttons) |p, keys| {
        p.machine.bus.setPressedButtons(keys);
        p.machine.bus.oam_latch = .dirty;
    }
    defer for (self.players[0..self.count]) |p| {
        p.machine.bus.oam_latch = .untracked;
    };
    // Service once on entry, then only after register writes or at the
    // transfer deadline. Keep the same instruction ordering across stations.
    var next_service: u64 = 0;
    while (true) {
        var i: usize = 0;
        for (self.clocks[1..self.count], 1..) |clock, n| {
            if (clock < self.clocks[i]) i = n;
        }
        if (self.clocks[i] >= next_service) {
            if (self.wireless) |*network| {
                next_service = network.service(self.players[0..self.count], self.clocks[0..self.count], self.clocks[i]);
            } else {
                const busy = self.transfer != null;
                self.service(self.clocks[i]);
                // After completion or cancellation another parent may be waiting.
                next_service = if (self.transfer) |t| t.end else if (busy) 0 else std.math.maxInt(u64);
            }
        }
        if (self.clocks[i] >= self.target) break;
        const m = &self.players[i].machine;
        const before = m.elapsed_cycles;
        try m.stepTimedUntil(before + self.target - self.clocks[i]);
        const port = &m.bus.serial.link.?;
        if (port.changed) {
            port.changed = false;
            next_service = 0;
        }
        const elapsed = m.elapsed_cycles - before;
        // STOP freezes the guest oscillator while the other endpoint keeps running.
        self.clocks[i] += if (elapsed != 0) elapsed else @min(64, self.target - self.clocks[i]);
    }
    for (self.players[0..self.count]) |p| if (p.machine.bus.audio.capture) |sink| if (sink.failure) |err| return err;
}

test "serial link cable exchanges guest ROM data and interrupts both endpoints" {
    const a = std.testing.allocator;
    const storage = try a.alloc(Emulator, capacity);
    defer a.free(storage);
    var all: [capacity]*Emulator = undefined;
    for (storage, &all) |*p, *slot| slot.* = p;
    const payloads = [4]u32{ 0x1357_2468, 0xabcd_ef01, 0x1234, 0x5678 };
    for (2..capacity + 1) |count| {
        const players = all[0..count];
        for ([_]u2{ 0, 1, 2 }) |m| {
            var roms: [capacity][116]u8 = undefined;
            for (players, roms[0..count], 0..) |p, *rom, i| {
                const ctrl = @as(u32, m) << 12 | 0x4002 | @intFromBool(i == 0);
                const start = ctrl | @as(u32, if (m == 2 and i != 0) 0 else 0x80);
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
            var cable = if (count == 2) try Cable.connect(players[0], players[1]) else try Cable.connectPlayers(players);
            defer cable.disconnect();
            const buttons: [capacity]Buttons = @splat(0);
            if (count == 2) try cable.runFrame(.{ 0, 0 }) else try cable.runPlayersFrame(buttons[0..count]);
            for (players, 0..) |p, i| {
                const port = &p.machine.bus.serial;
                try std.testing.expectEqual(@as(u16, 0x80), p.machine.bus.irq_flags & 0x80);
                try std.testing.expectEqual(@as(u8, 0), port.registers[8] & 0x80);
                const normal_word: u32 = if (count == 2) payloads[1 - i] else if (i > 0) payloads[i - 1] else 0;
                switch (m) {
                    0 => try std.testing.expectEqual(@as(u8, @truncate(normal_word)), @as(u8, @truncate(p.machine.cpu.registers[9]))),
                    1 => try std.testing.expectEqual(normal_word, p.machine.cpu.registers[8]),
                    2 => {
                        try std.testing.expectEqual(@as(u32, 0xef012468), p.machine.cpu.registers[8]);
                        for (2..4) |n| {
                            const expected: u16 = if (n < count) @truncate(payloads[n]) else 0xffff;
                            try std.testing.expectEqual(expected, port.read(u16, 0x04000120 + @as(u32, @intCast(n * 2))));
                        }
                        try std.testing.expectEqual(@as(u8, @intCast((i << 4) | @as(usize, if (i == 0) 8 else 12))), port.read(u8, 0x04000128) & 0x7c);
                    },
                    else => unreachable,
                }
            }
        }
    }
}

test "serial link cable keeps parent SI low during e-Reader normal-mode downloads" {
    const storage = try std.testing.allocator.alloc(Emulator, 2);
    defer std.testing.allocator.free(storage);
    const rom = [_]u8{0} ** 256;
    try storage[0].init(&rom, .{});
    var reader_rom = rom;
    @memcpy(reader_rom[0xac..0xb0], "PSAE");
    try storage[1].init(&reader_rom, .{});
    var cable = try Cable.connect(&storage[0], &storage[1]);
    defer cable.disconnect();
    const parent = &storage[0].machine.bus.serial;
    const child = &storage[1].machine.bus.serial;
    for ([_]@TypeOf(parent){ parent, child }) |port| {
        port.write(u16, 0x04000134, 0);
        port.write(u16, 0x04000128, 0x2003);
    }
    cable.lines();
    try std.testing.expectEqual(8, parent.read(u8, 0x04000128) & 12);
    child.write(u16, 0x04000128, 0x5008);
    parent.write(u16, 0x04000128, 0x5009);
    parent.write(u32, 0x04000120, 0x12345678);
    parent.write(u16, 0x04000128, 0x5089);
    cable.service(0);
    child.write(u16, 0x04000128, 0x5088);
    cable.service(120);
    cable.service(cable.transfer.?.end);
    try std.testing.expectEqual(0, parent.read(u8, 0x04000128) & 4);
    try std.testing.expectEqual(4, child.read(u8, 0x04000128) & 4);
    try std.testing.expectEqual(0x12345678, child.read(u32, 0x04000120));
}

test "serial link latches words before completion and raises IRQs at the deadline" {
    const a = std.testing.allocator;
    const storage = try a.alloc(Emulator, capacity);
    defer a.free(storage);
    const rom = [_]u8{0} ** 256;
    var players: [capacity]*Emulator = undefined;
    for (storage, &players) |*player, *slot| {
        try player.init(&rom, .{});
        slot.* = player;
    }

    const payload = [_]u32{ 0x12345678, 0x9abcdef0, 0x31415926, 0x27182818 };
    // Expected elapsed cycles for 2, 3 and 4 stations, respectively.
    const durations = [_][3]u32{
        .{ 63427, 94884, 125829 },
        .{ 16241, 24104, 31457 },
        .{ 10998, 16241, 20972 },
        .{ 5755, 8376, 10486 },
    };
    for (2..capacity + 1) |count| {
        const active = players[0..count];
        var cable = try Cable.connectPlayers(active);
        defer cable.disconnect();
        for ([_]u2{ 0, 1, 2 }) |m| {
            const multi = m == 2;
            const parent = if (multi) 0 else count - 1;
            for (0..@as(usize, if (multi) 4 else 2)) |speed| {
                const start = cable.clocks[parent];
                const bits: u32 = if (m == 0) 8 else 32;
                const period: u32 = if (speed == 0) 64 else 8;
                const end = start + if (multi) durations[speed][count - 2] else bits * period + 6;
                for (active, 0..) |player, i| {
                    const bus = &player.machine.bus;
                    bus.irq_flags = 0;
                    const port = &bus.serial;
                    port.write(u16, 0x04000134, 0);
                    const clock: u16 = @intCast(if (multi) speed else speed * 2 + @intFromBool(i == parent));
                    const control = 0x4000 | (@as(u16, m) << 12) | clock;
                    port.write(u16, 0x04000128, control);
                    port.write(u16, 0x0400012a, @truncate(payload[i]));
                    port.write(u32, 0x04000120, payload[i]);
                    if (!multi or i == parent) port.write(u16, 0x04000128, control | 0x80);
                }
                cable.service(start);
                try std.testing.expectEqual(parent, cable.transfer.?.parent);
                try std.testing.expectEqual(end, cable.transfer.?.end);
                // Changing the send register must not replace an in-flight word.
                for (active) |player| {
                    const port = &player.machine.bus.serial;
                    port.write(u16, 0x0400012a, 0);
                    port.write(u32, 0x04000120, 0);
                }
                cable.service(end - 1);
                for (active) |player| {
                    const bus = &player.machine.bus;
                    try std.testing.expectEqual(0, bus.irq_flags & 0x80);
                    try std.testing.expectEqual(0x80, bus.serial.read(u16, 0x04000128) & 0x80);
                    if (multi) try std.testing.expectEqual(0xffffffff, bus.serial.read(u32, 0x04000120));
                }
                cable.service(end);
                try std.testing.expect(cable.transfer == null);
                for (active, 0..) |player, i| {
                    const bus = &player.machine.bus;
                    const port = &bus.serial;
                    try std.testing.expectEqual(0x80, bus.irq_flags & 0x80);
                    try std.testing.expectEqual(0, port.read(u16, 0x04000128) & 0x80);
                    if (multi) {
                        for (payload, 0..) |word, n| {
                            const expected: u16 = if (n < count) @truncate(word) else 0xffff;
                            try std.testing.expectEqual(expected, port.read(u16, 0x04000120 + @as(u32, @intCast(n * 2))));
                        }
                    } else {
                        const word = if (count == 2) payload[1 - i] else if (i == 0) 0 else payload[i - 1];
                        if (m == 0) {
                            try std.testing.expectEqual(@as(u8, @truncate(word)), port.read(u8, 0x0400012a));
                        } else try std.testing.expectEqual(word, port.read(u32, 0x04000120));
                    }
                }
                cable.clocks = @splat(end);
            }
        }
    }
}
