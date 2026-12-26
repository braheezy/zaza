const std = @import("std");
const gba = @import("../lib.zig");
const testing = std.testing;

test "wireless Ice Climber connects and plays a two-cartridge game" {
    const path = @import("test_options").wireless_rom orelse return error.SkipZigTest;
    const a = testing.allocator;
    const rom = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, a, .limited(gba.max_rom_size));
    defer a.free(rom);
    const players = try a.alloc(gba.Emulator, 2);
    defer a.free(players);
    for (players) |*player| try player.init(rom, .{});
    var session = try gba.LinkCable.connectWireless(&.{ &players[0], &players[1] });
    defer session.disconnect();

    // Both open Linked Play with L+R, then choose 1P and 2P respectively.
    const Button = gba.input.Button;
    const menu = Button.l.mask() | Button.r.mask();
    const down = Button.down.mask();
    const confirm = Button.a.mask();
    for (0..790) |frame| {
        const keys: [2]gba.input.Buttons = switch (frame) {
            140...144 => .{ menu, menu },
            175...177, 188...190 => .{ down, down },
            201...203, 254...256, 335...337, 732...734 => .{ confirm, confirm },
            322...324 => .{ 0, Button.right.mask() },
            503...506 => .{ Button.start.mask(), 0 },
            672...731 => .{ Button.right.mask(), Button.left.mask() },
            else => .{ 0, 0 },
        };
        try session.runFrame(keys);
        if (frame == 502) {
            const peers = session.wireless.?.stations;
            try testing.expectEqual(.closed, peers[0].role);
            try testing.expectEqual(.connected, peers[1].role);
            try testing.expectEqual(0, peers[1].parent.?);
        }
    }
    // Native RGB frames at the bonus stage. The two displays differ slightly.
    for (players, [_]u32{ 0x960a2a1d, 0xdeae72e8 }) |*player, expected| {
        var pixels: gba.video.Frame = undefined;
        try player.snapshotFrame(&pixels);
        try testing.expectEqual(expected, std.hash.Crc32.hash(std.mem.asBytes(&pixels)));
    }
}

const Serial = @import("../hardware/serial.zig");
const ready = 0x80000000;
const login = [_]u32{
    0x7fff494e, 0xffff494e, 0xb6b1494e, 0xb6b1544e, 0xabb1544e,
    0xabb14e45, 0xb1ba4e45, 0xb1ba4f44, 0xb0bb4f44, 0xb0bb8001,
};
const answers = [_]u32{
    0,          0x494eb6b1, 0x494eb6b1, 0x544eb6b1, 0x544eabb1,
    0x4e45abb1, 0x4e45b1ba, 0x4f44b1ba, 0x4f44b0bb, 0x8001b0bb,
};

test "wireless link guest ROMs sign in simultaneously and receive serial IRQs" {
    // Load the serial base and control words, select normal mode and stream
    // the login words and Hello command from ROM. Save each response in EWRAM.
    const program = [_]u32{
        0xe59f0048, 0xe3a01000, 0xe1c011b4, // r0 = SIO, RCNT = 0
        0xe59f1040, 0xe1c010b8, 0xe3811080, // SIOCNT, r1 = start
        0xe28f2038, 0xe3a03402, 0xe3a0400c, // r2 = data, r3 = EWRAM, r4 = 12
        0xe4925004, 0xe5805000, 0xe1c010b8, // write word, start
        0xe1d050b8, 0xe3150080, 0x1afffffc, // wait for transfer
        0xe5905000, 0xe4835004, 0xe2544001, // store result, decrement
        0x1afffff5,  0xeafffffe, // loop then spin
        Serial.base, 0x5001,
    } ++ login ++ [_]u32{ 0x99660010, ready };
    var rom: [program.len * 4]u8 = undefined;
    for (program, 0..) |op, i| std.mem.writeInt(u32, rom[4 * i ..][0..4], op, .little);
    const players = try testing.allocator.alloc(gba.Emulator, 2);
    defer testing.allocator.free(players);
    for (players) |*p| try p.init(&rom, .{});
    var session = try gba.LinkCable.connectWireless(&.{ &players[0], &players[1] });
    defer session.disconnect();
    try session.runFrame(.{ 0, 0 });
    for (players) |*p| {
        try testing.expect(p.machine.bus.irq_flags & 0x80 != 0);
        for (answers ++ [_]u32{ ready, 0x99660090 }, 0..) |word, i|
            try testing.expectEqual(word, std.mem.readInt(u32, p.workRam(.ewram)[4 * i ..][0..4], .little));
    }
}

// Drive the same SIO registers as a guest with precise control of the clock.
const Fixture = struct {
    session: gba.LinkCable,
    now: u64 = 0,

    fn service(self: *Fixture) u64 {
        const s = &self.session;
        @memset(&s.clocks, self.now);
        return s.wireless.?.service(s.players[0..s.count], s.clocks[0..s.count], self.now);
    }

    fn word(self: *Fixture, i: usize, value: u32, response: u32, internal: bool) !void {
        const port = &self.session.players[i].machine.bus.serial;
        const control: u16 = if (internal) 0x1003 else 0x1002;
        port.write(u16, Serial.base + 8, control);
        port.write(u32, Serial.base, value);
        port.write(u16, Serial.base + 8, control | 0x80);
        const end = self.service();
        try testing.expectEqual(self.now + 262, end);
        self.now = end - 1;
        _ = self.service();
        try testing.expect(port.read(u16, Serial.base + 8) & 0x80 != 0);
        self.now = end;
        _ = self.service();
        try testing.expect(port.read(u16, Serial.base + 8) & 0x80 == 0);
        try testing.expectEqual(response, port.read(u32, Serial.base));
    }

    fn command(self: *Fixture, i: usize, cmd: u32, params: []const u32, result: []const u32) !void {
        const request = 0x99660000 | @as(u32, @intCast(params.len << 8)) | cmd;
        const ack = 0x99660080 | @as(u32, @intCast(result.len << 8)) | cmd;
        try self.word(i, request, ready, true);
        for (params) |value| try self.word(i, value, ready, true);
        try self.word(i, ready, ack, true);
        for (result) |value| try self.word(i, ready, value, true);
    }
};

test "wireless link search, connection slots, bidirectional packets and disconnect" {
    const players = try testing.allocator.alloc(gba.Emulator, 4);
    defer testing.allocator.free(players);
    for (players) |*p| try p.init("\xfe\xff\xff\xea\x00\x00\x00\x00", .{});
    var f: Fixture = .{ .session = try gba.LinkCable.connectWireless(&.{ &players[0], &players[1], &players[2], &players[3] }) };
    defer f.session.disconnect();
    for (players, 0..) |*p, i| {
        p.machine.bus.serial.write(u16, Serial.rcnt_address, 0);
        for (login, answers) |request, reply| try f.word(i, request, reply, true);
        try f.command(i, 0x10, &.{}, &.{});
    }
    // Player three hosts a three-player room. The last station sees it full.
    try f.command(2, 0x17, &.{0x003e0420}, &.{});
    try f.command(2, 0x16, &.{ 1, 2, 3, 4, 5, 6 }, &.{});
    try f.command(2, 0x19, &.{}, &.{});
    for ([_]usize{ 0, 1, 3 }, [_]u32{ 0, 1, 0xff }) |i, slot| {
        try f.command(i, 0x1c, &.{}, &.{});
        try f.command(i, 0x1e, &.{}, &.{ 0x61f3 | (slot << 16), 1, 2, 3, 4, 5, 6 });
        try f.command(i, 0x1f, &.{0x61f3}, &.{});
        const status: u32 = if (i == 3) 0x01000000 else (slot << 16) | (0x61f1 + slot);
        try f.command(i, 0x20, &.{}, &.{status});
        try f.command(i, 0x21, &.{}, &.{status});
    }
    try f.command(2, 0x1a, &.{}, &.{ 0x61f1, 0x161f2 });
    try f.command(1, 0x24, &.{ 2 << 13, 0x5544 }, &.{});
    try f.command(0, 0x25, &.{ 3 << 8, 0xff332211 }, &.{});
    try f.command(2, 0x26, &.{}, &.{});
    try f.command(2, 0x24, &.{ 3, 0xdeadbeef }, &.{});
    try f.word(0, ready, 0x99660028, false);
    try f.word(0, 0x996600a8, ready, false);
    try f.command(0, 0x26, &.{}, &.{ 3, 0xadbeef });
    try f.command(2, 0x26, &.{}, &.{ 0x4300, 0x44332211, 0x55 });
    try f.command(2, 0x26, &.{}, &.{});
    try f.command(2, 0x30, &.{1}, &.{});
    try f.command(2, 0x1a, &.{}, &.{0x161f2});
    try f.command(0, 0x13, &.{}, &.{0});
}
