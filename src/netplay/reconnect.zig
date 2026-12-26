//! Desktop sessions keep their local checkpoints across TCP connections.
//! No machine memory, ROMs or controller history are sent during a retry.
const std = @import("std");
const Io = std.Io;
const Peer = @import("peer.zig");
const Recovery = @import("recovery.zig");
const Control = @import("control.zig");
const Session = @This();
const gba = @import("libzaza");
const Cable = gba.LinkCable;
pub const retry_ms = 20_000;

identity: [32]u8,
bound_port: std.atomic.Value(u16) = .init(0),
control: *Control,
persistent: bool = false,
recovery: ?Recovery = null,
boot: ?Recovery.LinkSlot = null,

pub fn init(peer: Peer, control: *Control) !Session {
    // Each launch contributes a fresh nonce. Matching cartridges alone
    // must never let an unrelated new game resume this one.
    var nonce: [32]u8 = undefined;
    peer.io.random(&nonce);
    const remote = try peer.exchange(nonce.len, nonce);
    var hash = std.crypto.hash.Blake3.init(.{});
    hash.update("zaza desktop reconnect 1");
    hash.update(if (peer.host) &nonce else &remote);
    hash.update(if (peer.host) &remote else &nonce);
    var identity: [32]u8 = undefined;
    hash.final(&identity);
    return .{ .identity = identity, .control = control };
}

pub fn deinit(self: *Session) void {
    if (self.recovery) |*history| {
        if (self.boot) |boot| history.allocator.free(boot.players);
        history.deinit();
    }
}

pub fn prepare(self: *Session, allocator: std.mem.Allocator, cable: *Cable, peer: Peer) !*Recovery {
    if (self.recovery == null) {
        var recovery = try Recovery.init(allocator, cable, 0, peer);
        errdefer recovery.deinit();
        try recovery.retainPrevious();
        self.boot = .{ .cable = undefined, .frame = 0, .players = try allocator.alloc(gba.Emulator.Checkpoint, 2) };
        self.boot.?.capture(cable, 0);
        self.recovery = recovery;
    }
    return &self.recovery.?;
}

// Both windows report whether the pair of battery images matches the
// verified checkpoint. Dirty flags must stay intact until the files close.
pub fn updateSaveStatus(self: *Session, io: Io, cable: *Cable) void {
    if (!self.persistent) return;
    var status: Control.SaveStatus = .idle;
    for (cable.players[0..2], self.recovery.?.slot.players) |player, *saved| {
        const current = player.saveMemory();
        if (!current.dirty) continue;
        const verified = &saved.state.state.bus.save;
        if (!std.mem.eql(u8, current.bytes(), verified.bytes())) {
            status = .pending;
            break;
        }
        status = .confirmed;
    }
    self.control.mutex.lockUncancelable(io);
    defer self.control.mutex.unlock(io);
    self.control.state.save = status;
}

// Restore the agreed power-on state, including BIOS and device settings.
// Preserve battery contents and the cartridge clock across the power cycle.
fn restart(self: *Session, cable: *Cable) void {
    const boot = &self.boot.?;
    cable.* = boot.cable;
    for (cable.players[0..2], boot.players) |player, *initial| {
        const save = player.saveMemory().*;
        const rtc = player.machine.bus.rtc;
        player.restore(initial);
        player.saveMemory().* = .{ .kind = save.kind, .storage = save.storage, .dirty = save.dirty };
        player.machine.bus.rtc = rtc;
    }
}

pub fn resetIfApproved(self: *Session, peer: Peer, game: anytype) !void {
    if (self.control.status(peer.io).reset != .approved) return;
    const history = &self.recovery.?;
    self.restart(game.cable);
    // Give the new checkpoint a distinct frame number, so a missed
    // confirmation can still fall back to the pre-reset state.
    try game.advance(.{ 0, 0 });
    if (!try peer.agrees(try gba.StateCodec.linkDigest(history.allocator, game.cable))) return error.NetplayRecoveryFailed;
    history.commit(game.cable, history.slot.frame + 1);
    self.control.resetComplete(peer.io);
}

fn attempt(self: *Session, io: Io, endpoint: Peer.Endpoint, cable: *Cable) anyerror!Peer {
    const peer = try Peer.openReporting(io, endpoint, self.identity, &self.bound_port);
    errdefer peer.close();
    const history = &self.recovery.?;
    var offer: [8]u8 = undefined;
    std.mem.writeInt(u64, &offer, history.slot.frame, .little);
    const other = try peer.exchange(offer.len, offer);
    const frame = @min(history.slot.frame, std.mem.readInt(u64, &other, .little));
    try history.rewindTo(cable, frame);
    const digest = try gba.StateCodec.linkDigest(history.allocator, cable);
    if (!try peer.agrees(digest)) return error.NetplayInitialStateMismatch;
    return peer;
}

const Outcome = union(enum) { connection: anyerror!Peer, expired: void };

fn timeout(io: Io, ms: u32) void {
    io.sleep(.fromMilliseconds(ms), .awake) catch {};
}

// Bound accept, connect and the entire handshake, including a silent peer.
fn timedAttempt(self: *Session, io: Io, endpoint: Peer.Endpoint, cable: *Cable, ms: u32) !Peer {
    var events: [2]Outcome = undefined;
    var race = Io.Select(Outcome).init(io, &events);
    defer while (race.cancel()) |event| {
        if (event == .connection) {
            if (event.connection) |peer| peer.close() else |_| {}
        }
    };
    try race.concurrent(.connection, attempt, .{ self, io, endpoint, cable });
    try race.concurrent(.expired, timeout, .{ io, ms });
    return switch (try race.await()) {
        .connection => |result| result,
        .expired => error.ReconnectAttemptTimeout,
    };
}

pub fn reconnect(self: *Session, io: Io, endpoint: Peer.Endpoint, cable: *Cable, limit_ms: u32) !Peer {
    const deadline = Io.Clock.awake.now(io).nanoseconds + @as(i96, limit_ms) * std.time.ns_per_ms;
    while (true) {
        const remaining = @divTrunc(deadline - Io.Clock.awake.now(io).nanoseconds, std.time.ns_per_ms);
        if (remaining <= 0) return error.NetplayReconnectTimeout;
        self.control.retrying(io, @intCast(@divTrunc(remaining + 999, 1000)));
        return self.timedAttempt(io, endpoint, cable, @intCast(@min(1000, remaining))) catch |err| switch (err) {
            error.Canceled, error.NoSharedCheckpoint, error.NetplayInitialStateMismatch, error.OutOfMemory, error.ConcurrencyUnavailable => return err,
            else => {
                const left = deadline - Io.Clock.awake.now(io).nanoseconds;
                if (left > 0) try io.sleep(.fromNanoseconds(@min(left, 150 * std.time.ns_per_ms)), .awake);
                continue;
            },
        };
    }
}

test "netplay reconnect falls back after a one-sided confirmation and rejects unrelated sessions" {
    const Agree = struct {
        pub fn agrees(_: @This(), _: [32]u8) !bool {
            return true;
        }
    };
    const io = std.testing.io;
    const a = std.testing.allocator;
    const machines = try a.alloc(gba.Emulator, 4);
    defer a.free(machines);
    const rom = [_]u8{ 0xfe, 0xff, 0xff, 0xea } ** 64;
    for (machines) |*machine| try machine.init(&rom, .{});
    var left = try Cable.connect(&machines[0], &machines[1]);
    defer left.disconnect();
    var right = try Cable.connect(&machines[2], &machines[3]);
    defer right.disconnect();
    var controls = [_]Control{ .{}, .{} };
    var host: Session = .{ .identity = @splat(1), .control = &controls[0] };
    defer host.deinit();
    var guest: Session = .{ .identity = host.identity, .control = &controls[1] };
    defer guest.deinit();
    const before = try gba.StateCodec.linkDigest(a, &left);
    for ([_]*Session{ &host, &guest }, [_]*Cable{ &left, &right }) |session, cable| {
        session.recovery = try Recovery.init(a, cable, 60, Agree{});
        try session.recovery.?.retainPrevious();
        try cable.runFrame(.{ 1, 2 });
        session.recovery.?.record(.{ 1, 2 });
    }
    // Only the host received the other peer's digest.
    try host.recovery.?.confirm(&left, Agree{});
    try std.testing.expectEqual(61, host.recovery.?.slot.frame);
    const listen = try Peer.Endpoint.parse("host", "127.0.0.1", "0");
    var task = try io.concurrent(reconnect, .{ &host, io, listen, &left, 4000 });
    defer if (task.cancel(io)) |p| p.close() else |_| {};
    for (0..200) |_| {
        if (host.bound_port.load(.acquire) != 0) break;
        try io.sleep(.fromMilliseconds(5), .awake);
    } else return error.ListenerTimeout;
    var join = listen;
    join.host = false;
    join.address.setPort(host.bound_port.load(.acquire));
    try std.testing.expectError(error.NetplayConfigMismatch, Peer.open(io, join, @splat(2)));
    // Test hosts use an ephemeral port. Follow the newly bound listener.
    for (0..200) |_| {
        if (host.bound_port.load(.acquire) != join.address.getPort()) break;
        try io.sleep(.fromMilliseconds(5), .awake);
    } else return error.ListenerTimeout;
    join.address.setPort(host.bound_port.load(.acquire));
    const client = try guest.reconnect(io, join, &right, 2000);
    defer client.close();
    _ = try task.await(io);
    try std.testing.expectEqual(60, host.recovery.?.slot.frame);
    try std.testing.expectEqual(0, guest.recovery.?.used);
    try std.testing.expectEqualSlices(u8, &before, &try gba.StateCodec.linkDigest(a, &left));
    try std.testing.expectEqualSlices(u8, &before, &try gba.StateCodec.linkDigest(a, &right));
    try std.testing.expectError(error.NoSharedCheckpoint, host.recovery.?.rewindTo(&left, 59));
    try std.testing.expectError(error.NetplayReconnectTimeout, host.reconnect(io, listen, &left, 100));
}

test "netplay reset preserves separate cartridge saves and clears volatile memory" {
    const a = std.testing.allocator;
    const machines = try a.alloc(gba.Emulator, 2);
    defer a.free(machines);
    const rom = "\xfe\xff\xff\xeaSRAM_V110";
    for (machines) |*machine| try machine.init(rom, .{});
    var cable = try Cable.connect(&machines[0], &machines[1]);
    defer cable.disconnect();
    var control: Control = .{};
    var session: Session = .{ .identity = @splat(0), .control = &control };
    const slots = try a.alloc(gba.Emulator.Checkpoint, 2);
    defer a.free(slots);
    session.boot = .{ .players = slots, .frame = 0, .cable = undefined };
    session.boot.?.capture(&cable, 0);
    try cable.runFrame(.{ 1, 2 });
    for (machines, 1..) |*machine, i| {
        machine.saveMemory().writeParallel(0, @intCast(i));
        machine.machine.bus.ewram[42] = 123;
    }
    session.restart(&cable);
    try std.testing.expectEqual(0, cable.target);
    for (machines, 1..) |*machine, i| {
        try std.testing.expectEqual(i, machine.saveMemory().bytes()[0]);
        try std.testing.expectEqual(0, machine.machine.bus.ewram[42]);
    }
}
