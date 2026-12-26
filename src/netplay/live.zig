//! The network worker exclusively advances both machines. The UI exchanges
//! local controls, the newest local picture and a short PCM queue under a lock.
const std = @import("std");
const Io = std.Io;
const gba = @import("libzaza");
const Peer = @import("peer.zig");
pub const Control = @import("control.zig");
const Saves = @import("saves.zig");
const Session = @import("reconnect.zig");
const scheduler = @import("scheduler.zig");
const Live = @This();
const Buttons = gba.input.Buttons;

pub const Config = struct {
    endpoint: Peer.Endpoint,
    delay: u8,
    same: bool,
    saves: Saves.Policy = .temporary,

    pub fn parse(a: std.mem.Allocator, json: []const u8) !Config {
        const form = try std.json.parseFromSliceLeaky(struct {
            role: []const u8,
            address: []const u8,
            port: []const u8,
            delay: u8,
            same: bool,
            saves: Saves.Policy = .temporary,
        }, a, json, .{});
        const endpoint = try Peer.Endpoint.parse(form.role, form.address, form.port);
        if (endpoint.address.getPort() == 0 or form.delay > scheduler.max_delay) return error.InvalidNetplaySettings;
        return .{ .endpoint = endpoint, .delay = form.delay, .same = form.same, .saves = form.saves };
    }

    pub fn index(self: Config) usize {
        return if (self.endpoint.host) 0 else 1;
    }
};

io: Io,
config: Config,
cable: *gba.LinkCable,
muted_channels: u6,
control: Control = .{},
was_paused: bool = false,
worker: Io.Future(void) = undefined,
mutex: Io.Mutex = .init,
failure: ?anyerror = null,
active: ?Peer = null,

flush_audio: bool = false,
held: Buttons = 0,
pending: Buttons = 0,
frame: gba.video.Frame = undefined,
presented: u64 = 0,
pcm: [16384]u8 = undefined,
used: usize = 0,
port: std.atomic.Value(u16) = .init(0),

pub fn start(a: std.mem.Allocator, io: Io, config: Config, cable: *gba.LinkCable, muted_channels: u6) !*Live {
    if (cable.count != 2 or cable.wireless != null) return error.InvalidCable;
    const self = try a.create(Live);
    self.* = .{ .io = io, .config = config, .cable = cable, .muted_channels = muted_channels };
    self.worker = try io.concurrent(work, .{self});
    return self;
}

pub fn stop(self: *Live) void {
    // Let the scheduler send the departure in order with the input stream.
    // Do not hold up window closure indefinitely if the peer is unreachable.
    self.control.leaving.store(true, .release);
    for (0..400) |_| {
        self.mutex.lockUncancelable(self.io);
        const playing = self.active != null;
        self.mutex.unlock(self.io);
        if (!playing) break;
        self.io.sleep(.fromMilliseconds(5), .awake) catch break;
    }
    self.mutex.lockUncancelable(self.io);
    if (self.active) |peer| peer.stream.shutdown(self.io, .both) catch {};
    self.mutex.unlock(self.io);
    self.worker.cancel(self.io);
}

fn work(self: *Live) void {
    defer gba.releaseThreadCache();
    self.run() catch |err| {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.failure = err;
    };
}

fn run(self: *Live) !void {
    var hash = std.crypto.hash.Blake3.init(.{});
    hash.update("zaza desktop cable 6");
    hash.update(&.{ @intFromEnum(self.config.saves), self.config.delay });
    for (self.cable.players[0..2]) |player| {
        hash.update(&gba.StateCodec.cartridgeIdentity(player, Saves.family(player.saveMemory().kind)));
    }
    var identity: [32]u8 = undefined;
    hash.final(&identity);
    var endpoint = self.config.endpoint;
    var peer = try Peer.openReporting(self.io, endpoint, identity, &self.port);
    if (endpoint.host) endpoint.address.setPort(self.port.load(.acquire));
    var session = Session.init(peer, &self.control) catch |err| {
        peer.close();
        return err;
    };
    defer session.deinit();
    session.persistent = self.config.saves != .temporary;
    // The UI closes battery handles only after joining this worker. Never
    // publish an unconfirmed frame, even on timeout or local cancellation.
    defer if (self.config.saves != .temporary) {
        if (session.recovery) |*history| _ = history.slot.restore(self.cable);
    };
    Saves.sync(peer, self.config.saves, self.cable) catch |err| {
        peer.close();
        return err;
    };
    var first: u64 = 0;
    while (true) {
        self.mutex.lockUncancelable(self.io);
        self.active = peer;
        self.mutex.unlock(self.io);
        const result = scheduler.play(std.heap.page_allocator, peer, first, std.math.maxInt(u32), self.config.delay, self, &session);
        self.mutex.lockUncancelable(self.io);
        self.active = null;
        peer.close();
        self.mutex.unlock(self.io);
        if (self.control.leaving.load(.acquire) or self.status().peer_left) return;
        if (result) |_| return else |err| switch (err) {
            error.NetplayDisconnected, error.NetplayTimeout => if (session.recovery == null) return err,
            else => return err,
        }
        self.control.retrying(self.io, Session.retry_ms / 1000);
        self.mutex.lockUncancelable(self.io);
        self.flush_audio = true;
        self.used = 0;
        self.held = 0;
        self.pending = 0;
        self.mutex.unlock(self.io);
        peer = try session.reconnect(self.io, endpoint, self.cable, Session.retry_ms);
        first = session.recovery.?.slot.frame;
        self.mutex.lockUncancelable(self.io);
        self.presented = first;
        self.cable.players[self.config.index()].snapshotFrame(&self.frame) catch {
            @memset(std.mem.asBytes(&self.frame), 0);
        };
        self.mutex.unlock(self.io);
        self.control.restored(self.io);
    }
}

pub fn sample(self: *Live, _: u32) Buttons {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    const keys = self.held | self.pending;
    self.pending = 0;
    return keys;
}

pub fn advance(self: *Live, keys: [2]Buttons) !void {
    const local = self.cable.players[self.config.index()];
    var storage: [4096]u8 = undefined;
    var writer = Io.Writer.fixed(&storage);
    var capture: gba.AudioCapture = .{ .writer = &writer, .muted_channels = self.muted_channels };
    local.setAudioCapture(&capture);
    defer local.setAudioCapture(null);
    try self.cable.runFrame(keys);
    if (capture.failure) |err| return err;
    var pixels: gba.video.Frame = undefined;
    try local.snapshotFrame(&pixels);
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    self.frame = pixels;
    self.presented += 1;
    if (self.used + writer.end > self.pcm.len) self.used = 0;
    @memcpy(self.pcm[self.used..][0..writer.end], storage[0..writer.end]);
    self.used += writer.end;
}

pub fn status(self: *Live) Control.Status {
    return self.control.status(self.io);
}

pub fn requestPause(self: *Live) void {
    self.control.request(self.io);
}

pub fn poll(self: *Live, buttons: Buttons, focused: bool, frame: *gba.video.Frame, buffer: ?*@import("../desktop/playback_buffer.zig")) !u64 {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    if (self.failure) |err| return err;
    const state = self.status();
    const paused = state.paused;
    if (paused or self.flush_audio) {
        self.used = 0;
        if (!self.was_paused or self.flush_audio) {
            self.flush_audio = false;
            if (buffer) |out| out.discardQueued();
        }
    }
    self.was_paused = paused;
    self.pending = if (focused and !paused) self.pending | (buttons & ~self.held) else 0;
    self.held = if (focused and !paused) buttons else 0;
    if (self.presented > 0 or state.reconnects != 0) frame.* = self.frame;
    if (buffer) |out| {
        if (self.used > 0) _ = out.publish(self.pcm[0..self.used]);
    }
    self.used = 0;
    return self.presented;
}

test "desktop netplay connects two live controllers and cancels a waiting host" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const machines = try a.alloc(gba.Emulator, 4);
    const rom = [_]u8{ 0xfe, 0xff, 0xff, 0xea } ** 64;
    for (machines) |*machine| try machine.init(&rom, .{});
    var left = try gba.LinkCable.connect(&machines[0], &machines[1]);
    defer left.disconnect();
    var right = try gba.LinkCable.connect(&machines[2], &machines[3]);
    defer right.disconnect();
    const config: Config = .{ .endpoint = try Peer.Endpoint.parse("host", "127.0.0.1", "0"), .delay = 3, .same = true };
    const host = try start(a, io, config, &left, 0);
    defer host.stop();
    var pixels: gba.video.Frame = undefined;
    for (0..300) |_| {
        _ = try host.poll(1, true, &pixels, null);
        if (host.port.load(.acquire) != 0) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    } else return error.ListenerTimeout;
    var join = try Config.parse(a,
        \\{"role":"join","address":"127.0.0.1","port":"8765","delay":3,"same":true}
    );
    try std.testing.expectEqual(1, join.index());
    try std.testing.expectError(error.InvalidNetplaySettings, Config.parse(a,
        \\{"role":"host","address":"127.0.0.1","port":"8765","delay":9,"same":true}
    ));
    var audio: @import("../desktop/playback_buffer.zig") = .{ .rate = 48000, .channels = 2, .volume = .init(100), .muted = .init(false) };
    join.endpoint.address.setPort(host.port.load(.acquire));
    const guest = try start(a, io, join, &right, 0);
    defer guest.stop();
    for (0..600) |_| {
        const h = try host.poll(1, true, &pixels, &audio);
        const g = try guest.poll(2, true, &pixels, null);
        if (@min(h, g) > 62) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    } else return error.PlayTimeout;
    try std.testing.expect(audio.published.load(.acquire) > 0);
    try std.testing.expect(host.status().rtt_ms != null and guest.status().rtt_ms != null);
    // Break the real socket between checks, without tearing down either UI.
    {
        guest.mutex.lockUncancelable(io);
        defer guest.mutex.unlock(io);
        try guest.active.?.stream.shutdown(io, .both);
    }
    for (0..500) |_| {
        _ = try host.poll(1, true, &pixels, &audio);
        _ = try guest.poll(2, true, &pixels, null);
        if (host.status().reconnects == 1 and guest.status().reconnects == 1) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    } else return error.RejoinTimeout;
    try std.testing.expect(host.status().paused and guest.status().paused);
    try std.testing.expectEqual(60, try host.poll(1, true, &pixels, &audio));
    try std.testing.expectEqual(60, try guest.poll(2, true, &pixels, null));
    host.requestPause();
    for (0..400) |_| {
        const h = try host.poll(1, true, &pixels, &audio);
        const g = try guest.poll(2, true, &pixels, null);
        if (@min(h, g) > 122) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    } else return error.RejoinResumeTimeout;
    host.requestPause();
    guest.requestPause();
    for (0..200) |_| {
        if (host.status().paused and guest.status().paused) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    } else return error.PauseTimeout;
    const stopped = try host.poll(1, true, &pixels, &audio);
    try std.testing.expectEqual(stopped, try guest.poll(2, true, &pixels, null));
    // Stay paused past the five-second disconnect watchdog.
    try io.sleep(.fromMilliseconds(5300), .awake);
    try std.testing.expectEqual(stopped, try host.poll(1, true, &pixels, &audio));
    try std.testing.expectEqual(stopped, try guest.poll(2, true, &pixels, null));
    host.control.voteReset(io);
    for (0..200) |_| {
        if (host.status().reset == .waiting and guest.status().reset == .invited) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    } else return error.VoteTimeout;
    try std.testing.expectEqual(stopped, try guest.poll(0, true, &pixels, null));
    guest.control.voteReset(io);
    for (0..300) |_| {
        _ = try host.poll(0, true, &pixels, &audio);
        _ = try guest.poll(0, true, &pixels, null);
        if (host.status().reset == .complete and guest.status().reset == .complete) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    } else return error.ResetTimeout;
    try std.testing.expectEqual(stopped + 1, try host.poll(0, true, &pixels, null));
    try std.testing.expectEqual(stopped + 1, try guest.poll(0, true, &pixels, null));
    try std.testing.expect(host.status().paused and guest.status().paused);
    guest.requestPause();
    for (0..400) |_| {
        const h = try host.poll(1, true, &pixels, &audio);
        const g = try guest.poll(2, true, &pixels, null);
        if (@min(h, g) > stopped + 62) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    } else return error.ResumeTimeout;
    try std.testing.expect(!host.status().paused and !guest.status().paused);
    guest.stop();
    for (0..100) |_| {
        if (host.status().peer_left) break;
        try io.sleep(.fromMilliseconds(5), .awake);
    } else return error.MissedDeparture;
    host.stop();
    try std.testing.expectEqual(0, host.status().retry_seconds);
    try std.testing.expect(host.failure == null and guest.failure == null);
    try std.testing.expect(left.target < gba.cycles_per_frame * 100);
    try std.testing.expect(right.target < gba.cycles_per_frame * 100);
    try std.testing.expectEqual(@as(u16, 1), machines[0].machine.bus.pressed_buttons);
    try std.testing.expectEqual(@as(u16, 2), machines[3].machine.bus.pressed_buttons);
    const waiting = try start(a, io, config, &left, 0);
    defer waiting.stop();
    _ = try waiting.poll(1, true, &pixels, null);
    _ = try waiting.poll(0, true, &pixels, null);
    try std.testing.expectEqual(1, waiting.sample(0));
    try std.testing.expectEqual(0, waiting.sample(1));
    _ = try waiting.poll(2, true, &pixels, null);
    _ = try waiting.poll(2, false, &pixels, null);
    try std.testing.expectEqual(0, waiting.sample(2));
    try io.sleep(.fromMilliseconds(40), .awake);
}

test "netplay saves require matching policies before transferring EEPROM and flash" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var config = try Config.parse(a,
        \\{"role":"host","address":"127.0.0.1","port":"8765","delay":2,"same":false,"saves":"host"}
    );
    config.endpoint.address.setPort(0);
    for ([_]bool{ false, true }) |match| {
        const machines = try a.alloc(gba.Emulator, 4);
        for (machines, 0..) |*machine, i| {
            try machine.init(if (i % 2 == 0) "\xfe\xff\xff\xeaEEPROM_V110" else "\xfe\xff\xff\xeaFLASH1M_V103", .{});
        }
        try machines[0].saveMemory().load(&([_]u8{7} ** 512));
        machines[1].saveMemory().storage[131071] = 19;
        var left = try gba.LinkCable.connect(&machines[0], &machines[1]);
        defer left.disconnect();
        var right = try gba.LinkCable.connect(&machines[2], &machines[3]);
        defer right.disconnect();
        const host = try start(a, io, config, &left, 0);
        defer host.stop();
        var pixels: gba.video.Frame = undefined;
        for (0..300) |_| {
            _ = try host.poll(0, true, &pixels, null);
            if (host.port.load(.acquire) != 0) break;
            try io.sleep(.fromMilliseconds(10), .awake);
        } else return error.ListenerTimeout;
        var join = config;
        join.endpoint.host = false;
        join.endpoint.address.setPort(host.port.load(.acquire));
        if (!match) join.saves = .temporary;
        const guest = try start(a, io, join, &right, 0);
        defer guest.stop();
        for (0..300) |_| {
            const n = guest.poll(0, true, &pixels, null) catch |err| {
                if (match or err != error.NetplayConfigMismatch) return err;
                break;
            };
            if (n != 0) {
                try std.testing.expect(match);
                break;
            }
            try io.sleep(.fromMilliseconds(10), .awake);
        } else return error.PlayTimeout;
        guest.stop();
        host.stop();
        try std.testing.expectEqual(if (match) gba.SaveMemory.Kind.eeprom512 else .eeprom, machines[2].saveMemory().kind);
        try std.testing.expectEqual(if (match) @as(u8, 7) else 255, machines[2].saveMemory().storage[0]);
        try std.testing.expectEqual(if (match) @as(u8, 19) else 255, machines[3].saveMemory().storage[131071]);
    }
}
