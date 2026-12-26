//! Desktop controls travel on the input timeline. Keep exchanging records
//! during a pause so resume, latency sampling and disconnect detection work.
const std = @import("std");
const Io = std.Io;
const Peer = @import("peer.zig");
const Control = @This();
const pause: u16 = 1 << 10;
const resume_flag: u16 = 1 << 11;
const reset_flag: u16 = 1 << 12;
const leave_flag: u16 = 1 << 13;
const keys: u16 = 0x3ff;
const stale_us = 250_000;

pub const SaveStatus = enum { idle, pending, confirmed };

pub const Status = struct {
    save: SaveStatus = .idle,
    paused: bool = false,
    reset: enum { idle, waiting, invited, approved, complete } = .idle,
    peer_left: bool = false,
    retry_seconds: u8 = 0,
    reconnects: u32 = 0,
    requested: bool = false,
    stalled: bool = false,
    rtt_ms: ?u32 = null,
    stalls: u32 = 0,
};

mutex: Io.Mutex = .init,
state: Status = .{},
leaving: std.atomic.Value(bool) = .init(false),
// Only the scheduler sets this, when the delayed departure takes effect.
finishing: bool = false,
vote_pending: bool = false,
last_arrival: u64 = 0,
last_stamp: u64 = 0,
last_echo: u64 = 0,
smoothed_us: ?u64 = null,

fn now(io: Io) u64 {
    return @intCast(@divTrunc(Io.Clock.awake.now(io).nanoseconds, std.time.ns_per_us));
}

pub fn status(self: *Control, io: Io) Status {
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);
    var result = self.state;
    result.stalled = self.last_arrival != 0 and now(io) -| self.last_arrival >= stale_us;
    return result;
}

pub fn request(self: *Control, io: Io) void {
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);
    if (self.state.retry_seconds == 0 and self.state.reset != .approved) self.state.requested = true;
}

pub fn voteReset(self: *Control, io: Io) void {
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);
    if (!self.state.paused or self.state.requested or self.state.retry_seconds != 0) return;
    if (self.state.reset == .idle or self.state.reset == .invited) self.vote_pending = true;
}

pub fn resetComplete(self: *Control, io: Io) void {
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);
    self.state.reset = .complete;
    self.vote_pending = false;
}

pub fn retrying(self: *Control, io: Io, seconds: u8) void {
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);
    self.state.retry_seconds = seconds;
    self.vote_pending = false;
    self.state.reset = .idle;
    self.state.requested = false;
    self.state.paused = true;
}

pub fn restored(self: *Control, io: Io) void {
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);
    self.state.retry_seconds = 0;
    self.state.reconnects +|= 1;
    self.state.rtt_ms = null;
    self.last_stamp = 0;
    self.last_arrival = 0;
    self.last_echo = 0;
    self.smoothed_us = null;
}

// The echoed timestamp is always from our clock. Remove the peer's wait
// for its next send opportunity without comparing clocks across machines.
fn observe(self: *Control, arrival: u64, stamp: u64, echo: u64, held: u64) void {
    if (self.last_arrival != 0 and arrival -| self.last_arrival >= stale_us) self.state.stalls +|= 1;
    self.last_arrival = arrival;
    self.last_stamp = stamp;
    if (echo <= self.last_echo or echo > arrival or held > arrival - echo) return;
    const sample = arrival - echo - held;
    if (sample > 5 * std.time.us_per_s) return;
    self.last_echo = echo;
    const average = if (self.smoothed_us) |previous| (previous * 7 + sample) / 8 else sample;
    self.smoothed_us = average;
    self.state.rtt_ms = @intCast((average + 500) / 1000);
}

pub fn send(self: *Control, peer: Peer, packet: *[10]u8) !void {
    var wire: [34]u8 = undefined;
    {
        self.mutex.lockUncancelable(peer.io);
        defer self.mutex.unlock(peer.io);
        const stamp = now(peer.io);
        var value = if (self.state.paused) @as(u16, 0) else std.mem.readInt(u16, packet[8..10], .little);
        if (self.state.requested) value |= if (self.state.paused) resume_flag else pause;
        if (self.vote_pending) {
            value |= reset_flag;
            self.vote_pending = false;
        }
        if (self.leaving.load(.acquire)) value = leave_flag;
        std.mem.writeInt(u16, packet[8..10], value, .little);
        wire[0..10].* = packet.*;
        std.mem.writeInt(u64, wire[10..18], stamp, .little);
        std.mem.writeInt(u64, wire[18..26], self.last_stamp, .little);
        std.mem.writeInt(u64, wire[26..34], if (self.last_arrival == 0) 0 else stamp -| self.last_arrival, .little);
    }
    try peer.send(wire.len, wire);
}

pub fn receive(self: *Control, peer: Peer) ![10]u8 {
    const wire = try peer.receive(34);
    const arrival = now(peer.io);
    self.mutex.lockUncancelable(peer.io);
    defer self.mutex.unlock(peer.io);
    // A socket may close before the delayed input leaves the queue.
    if (std.mem.readInt(u16, wire[8..10], .little) == leave_flag) self.state.peer_left = true;
    self.observe(arrival, std.mem.readInt(u64, wire[10..18], .little), std.mem.readInt(u64, wire[18..26], .little), std.mem.readInt(u64, wire[26..34], .little));
    return wire[0..10].*;
}

// Requests specify the destination state. Simultaneous presses count once.
pub fn apply(self: *Control, io: Io, local: *u16, remote: *u16) !bool {
    const command = (local.* | remote.*) & ~(keys | reset_flag);
    const local_vote = local.* & reset_flag != 0;
    const remote_vote = remote.* & reset_flag != 0;
    local.* &= keys;
    remote.* &= keys;
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);
    if (command & leave_flag != 0) self.finishing = true;
    if (self.finishing) return true;
    if (self.state.reset == .approved) return true;
    const target = switch (command) {
        0 => self.state.paused,
        pause => true,
        resume_flag => false,
        else => return error.InvalidNetplayControl,
    };
    if (target != self.state.paused) {
        self.state.reset = .idle;
        self.vote_pending = false;
        self.state.paused = target;
        self.state.requested = false;
    }
    // Only votes delivered on this shared tick count. A resume cancels
    // outstanding votes. Both peers stay paused through the reset barrier.
    if (target and self.state.reset != .complete) {
        const mine = local_vote or self.state.reset == .waiting;
        const theirs = remote_vote or self.state.reset == .invited;
        if (mine and theirs) {
            self.state.reset = .approved;
            self.state.requested = false;
        } else if (mine) {
            self.state.reset = .waiting;
        } else if (theirs) {
            self.state.reset = .invited;
        }
    }
    return target;
}

test "desktop netplay measures round trips excluding remote scheduling and counts stalls" {
    var control: Control = .{};
    control.observe(50000, 777, 10000, 16000);
    try std.testing.expectEqual(24, control.state.rtt_ms.?);
    control.observe(350000, 778, 10000, 0);
    try std.testing.expectEqual(24, control.state.rtt_ms.?);
    try std.testing.expectEqual(1, control.state.stalls);
}

test "netplay reset requires both votes during the same pause" {
    const io = std.testing.io;
    var control: Control = .{};
    var local: u16 = pause;
    var remote: u16 = 0;
    try std.testing.expect(try control.apply(io, &local, &remote));
    local = reset_flag;
    try std.testing.expect(try control.apply(io, &local, &remote));
    try std.testing.expect(control.state.reset == .waiting);
    remote = resume_flag;
    try std.testing.expect(!try control.apply(io, &local, &remote));
    try std.testing.expect(control.state.reset == .idle);
    remote = pause;
    try std.testing.expect(try control.apply(io, &local, &remote));
    remote = reset_flag;
    try std.testing.expect(try control.apply(io, &local, &remote));
    try std.testing.expect(control.state.reset == .invited);
    local = reset_flag;
    try std.testing.expect(try control.apply(io, &local, &remote));
    try std.testing.expect(control.state.reset == .approved);
    control.retrying(io, 20);
    try std.testing.expect(control.state.reset == .idle);
}
