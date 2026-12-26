//! The caller owns the emulation clock. A receiver can fill at most one
//! delay window ahead, and never touches the machines or samples controls.
const std = @import("std");
const Io = std.Io;
const zaza = @import("libzaza");
const Peer = @import("peer.zig");
const Buttons = zaza.input.Buttons;
const Recovery = @import("recovery.zig");
const Session = @import("reconnect.zig");
const Control = @import("control.zig");
const Packet = [10]u8;
pub const max_delay = 8;
const window = max_delay + 1;
const Queue = Io.Queue(Packet);
const period = zaza.cycles_per_frame * std.time.ns_per_s / (1 << 24);

fn readAhead(peer: Peer, queue: *Queue, count: u32, control: ?*Control) void {
    for (0..count) |_| {
        const packet = (if (control) |live| live.receive(peer) else peer.receive(@sizeOf(Packet))) catch return queue.close(peer.io);
        queue.putOne(peer.io, packet) catch return;
    }
}

// Shut down the socket to wake either a blocked read or a blocked write.
const Watch = struct {
    progress: std.atomic.Value(u64) = .init(0),
    expired: std.atomic.Value(bool) = .init(false),

    fn monitor(self: *Watch, peer: Peer) void {
        var last = self.progress.load(.monotonic);
        var idle: u8 = 0;
        while (true) {
            peer.io.sleep(.fromMilliseconds(250), .awake) catch return;
            const current = self.progress.load(.monotonic);
            idle = if (current == last) idle + 1 else 0;
            if (idle == 20) {
                self.expired.store(true, .release);
                peer.stream.shutdown(peer.io, .both) catch {};
                return;
            }
            last = current;
        }
    }
};

pub fn play(allocator: std.mem.Allocator, peer: Peer, start: u64, count: u32, delay: u8, game: anytype, session: ?*Session) !void {
    if (count == 0 or delay > max_delay) return error.InvalidNetplayRange;
    var watch: Watch = .{};
    var timer = try peer.io.concurrent(Watch.monitor, .{ &watch, peer });
    defer timer.cancel(peer.io);
    run(allocator, peer, start, count, delay, game, &watch, session) catch |err| {
        if (watch.expired.load(.acquire)) return error.NetplayTimeout;
        return switch (err) {
            error.EndOfStream, error.ReadFailed, error.WriteFailed, error.Closed => error.NetplayDisconnected,
            else => err,
        };
    };
}

fn run(allocator: std.mem.Allocator, peer: Peer, start: u64, count: u32, delay: u8, game: anytype, watch: *Watch, session: ?*Session) !void {
    try peer.beginPlay(start, count, delay);
    var storage: [window]Packet = undefined;
    var queue = Queue.init(&storage);
    const control = if (session) |live| live.control else null;
    var local_recovery: Recovery = undefined;
    const recovery = if (session) |live| try live.prepare(allocator, game.cable, peer) else blk: {
        local_recovery = try Recovery.init(allocator, game.cable, start, peer);
        break :blk &local_recovery;
    };
    defer if (session == null) local_recovery.deinit();
    if (session) |live| live.updateSaveStatus(peer.io, game.cable);
    var history: [window]Packet = undefined;
    var deadline = Io.Clock.awake.now(peer.io).nanoseconds;
    const total = @as(usize, count) + delay;
    var first: usize = 0;
    while (first < total) {
        const end = @min(first + Recovery.interval, total);
        // Pause the reader at the digest boundary. The queue retains up to
        // delay future inputs across intervals, including during a replay.
        const incoming = @min(end, count) - @min(first, count);
        var receiver = try peer.io.concurrent(readAhead, .{ peer, &queue, @as(u32, @intCast(incoming)), control });
        defer receiver.cancel(peer.io);
        for (first..end) |tick| {
            if (tick < count) {
                const packet = &history[tick % window];
                std.mem.writeInt(u64, packet[0..8], start + tick + delay, .little);
                std.mem.writeInt(u16, packet[8..10], game.sample(@intCast(tick)), .little);
                if (control) |live| try live.send(peer, packet) else try peer.send(packet.len, packet.*);
            }
            var paused = if (tick < delay and control != null) control.?.status(peer.io).paused else false;
            var keys: [2]Buttons = .{ 0, 0 };
            if (tick >= delay) {
                const local = history[(tick - delay) % window];
                const remote = try queue.getOne(peer.io);
                if (!std.mem.eql(u8, local[0..8], remote[0..8])) return error.NetplayFrameMismatch;
                var local_bits = std.mem.readInt(u16, local[8..10], .little);
                var other_bits = std.mem.readInt(u16, remote[8..10], .little);
                if (control) |live| paused = try live.apply(peer.io, &local_bits, &other_bits);
                keys = peer.order(@intCast(local_bits), std.math.cast(Buttons, other_bits) orelse return error.InvalidButtons);
            }
            if (!paused) {
                try game.advance(keys);
                recovery.record(keys);
                if (session) |live| live.updateSaveStatus(peer.io, game.cable);
            }
            watch.progress.store(tick + 1, .monotonic);
            // Freeze on the same input tick and drain the remaining records
            // without pacing. Only then can the digest use the same stream.
            if (control != null and control.?.finishing) continue;
            const now = Io.Clock.awake.now(peer.io).nanoseconds;
            // Rebase after stalls instead of racing through missed deadlines.
            deadline = @max(deadline + period, now);
            if (deadline > now) try peer.io.sleep(.fromNanoseconds(deadline - now), .awake);
        }
        receiver.await(peer.io);
        try recovery.confirm(game.cable, peer);
        if (session) |live| {
            if (!live.control.finishing) try live.resetIfApproved(peer, game);
            live.updateSaveStatus(peer.io, game.cable);
            if (live.control.finishing) return;
        }
        first = end;
    }
}
