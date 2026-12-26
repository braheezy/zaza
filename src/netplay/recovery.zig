const std = @import("std");
const zaza = @import("libzaza");
const Recovery = @This();

// The players stay allocated for the session. Copying the cable preserves
// its scheduler and any pending transfer, but only pointers to the players.
pub const LinkSlot = struct {
    cable: zaza.LinkCable,
    players: []zaza.Emulator.Checkpoint,
    frame: u64,

    pub fn capture(self: *LinkSlot, cable: *const zaza.LinkCable, frame: u64) void {
        self.cable = cable.*;
        self.frame = frame;
        for (cable.players[0..cable.count], self.players) |player, *saved| {
            player.checkpoint(saved);
        }
    }

    pub fn restore(self: *const LinkSlot, cable: *zaza.LinkCable) u64 {
        cable.* = self.cable;
        for (cable.players[0..cable.count], self.players) |player, *saved| {
            player.restore(saved);
        }
        return self.frame;
    }
};

pub const interval = 60;
const Keys = [2]zaza.input.Buttons;

allocator: std.mem.Allocator,
slot: LinkSlot,
previous: ?LinkSlot = null,
inputs: [interval]Keys = undefined,
used: usize = 0,

pub fn init(allocator: std.mem.Allocator, cable: *zaza.LinkCable, start: u64, peer: anytype) !Recovery {
    if (!try peer.agrees(try zaza.StateCodec.linkDigest(allocator, cable))) return error.NetplayInitialStateMismatch;
    var self: Recovery = .{
        .allocator = allocator,
        .slot = .{ .players = try allocator.alloc(zaza.Emulator.Checkpoint, 2), .frame = undefined, .cable = undefined },
    };
    self.slot.capture(cable, start);
    return self;
}

/// Desktop peers can be one confirmation apart if the socket breaks
/// during the digest exchange. Rotate two fixed allocations in that case.
pub fn retainPrevious(self: *Recovery) !void {
    const players = try self.allocator.alloc(zaza.Emulator.Checkpoint, self.slot.players.len);
    self.previous = .{ .players = players, .frame = self.slot.frame, .cable = self.slot.cable };
    @memcpy(players, self.slot.players);
}

pub fn rewindTo(self: *Recovery, cable: *zaza.LinkCable, frame: u64) !void {
    if (self.slot.frame != frame) {
        const previous = if (self.previous) |*slot| slot else return error.NoSharedCheckpoint;
        if (previous.frame != frame) return error.NoSharedCheckpoint;
        // Discard the newer branch, including its input history.
        _ = previous.restore(cable);
        self.slot.capture(cable, frame);
    } else {
        _ = self.slot.restore(cable);
    }
    self.used = 0;
}

pub fn deinit(self: *Recovery) void {
    if (self.previous) |previous| self.allocator.free(previous.players);
    self.allocator.free(self.slot.players);
}

pub fn record(self: *Recovery, keys: Keys) void {
    self.inputs[self.used] = keys;
    self.used += 1;
}

// Include applied inputs so different histories cannot pass just because
// both games currently ignore the affected button.
fn digest(self: *Recovery, cable: *zaza.LinkCable) ![32]u8 {
    var hash = std.crypto.hash.Blake3.init(.{});
    hash.update(&try zaza.StateCodec.linkDigest(self.allocator, cable));
    var frame: [8]u8 = undefined;
    std.mem.writeInt(u64, &frame, self.slot.frame + self.used, .little);
    hash.update(&frame);
    for (self.inputs[0..self.used]) |pair| {
        for (pair) |buttons| {
            var bytes: [2]u8 = undefined;
            std.mem.writeInt(u16, &bytes, buttons, .little);
            hash.update(&bytes);
        }
    }
    var result: [32]u8 = undefined;
    hash.final(&result);
    return result;
}

pub fn confirm(self: *Recovery, cable: *zaza.LinkCable, peer: anytype) !void {
    const end = self.slot.frame + self.used;
    if (!try peer.agrees(try self.digest(cable))) {
        _ = self.slot.restore(cable);
        // Reuse already ordered inputs. Never sample the controller twice.
        for (self.inputs[0..self.used]) |keys| try cable.runFrame(keys);
        if (!try peer.agrees(try self.digest(cable))) {
            _ = self.slot.restore(cable);
            return error.NetplayRecoveryFailed;
        }
        std.debug.print("Netplay recovered at frame {d}\n", .{end});
    }
    self.commit(cable, end);
}

pub fn commit(self: *Recovery, cable: *zaza.LinkCable, end: u64) void {
    if (self.previous) |*previous| {
        if (end != self.slot.frame) std.mem.swap(LinkSlot, previous, &self.slot);
    }
    self.slot.capture(cable, end);
    self.used = 0;
}

test "netplay recovery repairs invisible RAM and cable drift and rejects conflicting inputs" {
    const Reference = struct {
        expected: [32]u8,
        checks: usize = 0,

        pub fn agrees(self: *@This(), value: [32]u8) !bool {
            self.checks += 1;
            return std.mem.eql(u8, &self.expected, &value);
        }
    };
    const a = std.testing.allocator;
    const machines = try a.alloc(zaza.Emulator, 2);
    defer a.free(machines);
    const rom = [_]u8{ 0xfe, 0xff, 0xff, 0xea } ** 64;
    for (machines) |*machine| try machine.init(&rom, .{});
    var cable = try zaza.LinkCable.connect(&machines[0], &machines[1]);
    defer cable.disconnect();
    var reference: Reference = .{ .expected = try zaza.StateCodec.linkDigest(a, &cable) };
    var recovery = try Recovery.init(a, &cable, 0, &reference);
    defer recovery.deinit();

    const keys: Keys = .{ 1, 2 };
    try cable.runFrame(keys);
    recovery.record(keys);
    reference.expected = try recovery.digest(&cable);
    machines[1].machine.bus.ewram[23] ^= 1;
    try std.testing.expect(!std.mem.eql(u8, &reference.expected, &try recovery.digest(&cable)));
    machines[1].machine.bus.ewram[23] ^= 1;
    cable.clocks[1] += 1;
    try std.testing.expect(!std.mem.eql(u8, &reference.expected, &try recovery.digest(&cable)));
    machines[1].machine.bus.ewram[23] ^= 1;
    try recovery.confirm(&cable, &reference);
    try std.testing.expectEqual(3, reference.checks);
    try std.testing.expectEqual(1, recovery.slot.frame);

    const agreed = try zaza.StateCodec.linkDigest(a, &cable);
    try cable.runFrame(keys);
    recovery.record(keys);
    reference.expected = try recovery.digest(&cable);
    recovery.inputs[0][0] ^= 1;
    try std.testing.expectError(error.NetplayRecoveryFailed, recovery.confirm(&cable, &reference));
    try std.testing.expectEqualSlices(u8, &agreed, &try zaza.StateCodec.linkDigest(a, &cable));
}
