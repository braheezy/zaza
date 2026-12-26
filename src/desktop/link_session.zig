//! Local cable or wireless session with independent battery slots for each station.
//! The caller keeps the arena and cartridge images alive until close.
const std = @import("std");
const zaza = @import("libzaza");
const cartridge = @import("../cartridge/cartridge.zig");
const saves = @import("../state/save_file.zig");
const Prefs = @import("preferences.zig");
const Playtime = @import("../library/playtime.zig").Timer;
const Link = @This();
const Live = @import("../netplay/live.zig");
const capacity = zaza.LinkCable.capacity;

io: std.Io,
profile: []const u8,
cable: zaza.LinkCable,
files: [capacity]?saves.Session = @splat(null),
timers: [capacity]Playtime = @splat(.{}),
hashes: [capacity][40]u8 = undefined,
games: usize = 0,
next_flush: i96 = 0,

pub const Connection = enum { cable, wireless, network };

pub fn open(a: std.mem.Allocator, io: std.Io, profile: []const u8, options: cartridge.Options, prefs: *const Prefs, roms: []const ?[]const u8, connection: Connection) !Link {
    const count = roms.len;
    if (count < 2 or count > capacity or roms[0] == null) return error.InvalidLinkSession;
    if (connection == .network and count != 2) return error.InvalidLinkSession;
    if (connection != .cable) for (roms) |rom| {
        if (rom == null) return error.InvalidLinkSession;
    };
    const directory = try std.fs.path.join(a, &.{ profile, if (@import("builtin").os.tag == .linux) "saves" else "Saves" });
    var slots: [capacity]*zaza.Emulator = undefined;
    const stations = slots[0..count];
    var host_bios: *const zaza.Bios = zaza.bundled_bios;
    var self: Link = .{ .io = io, .profile = profile, .cable = undefined };
    errdefer for (self.files) |f| {
        if (f) |session| session.close(io);
    };
    for (stations, roms, 0..) |*slot_player, image, i| {
        const p = try a.create(zaza.Emulator);
        slot_player.* = p;
        const rom = image orelse {
            p.initMultibootGuest(host_bios);
            continue;
        };
        var hash: [32]u8 = undefined;
        std.crypto.hash.Blake3.hash(rom, &hash, .{});
        const startup = try @import("bios_settings.zig").resolve(a, profile, prefs, hash, options);
        const config = try startup.emulatorOptions(io, a);
        try p.init(rom, config);
        if (i == 0) host_bios = config.bios;
        if (connection == .network or p.saveMemory().kind == .none) continue;
        try std.Io.Dir.cwd().createDirPath(io, directory);
        const slot = try std.fmt.allocPrint(a, "{s}/{x}.link{d}.sav", .{ directory, &hash, i + 1 });
        self.files[i] = try (saves.Options{ .path = slot }).open(io, a, p.saveMemory());
        if (!self.files[i].?.exists) {
            const original = try std.fmt.allocPrint(a, "{s}/{x}.sav", .{ directory, &hash });
            if ((saves.Options{ .path = original }).loadInitial(io, a, p.saveMemory())) {
                p.saveMemory().dirty = true;
            } else |err| if (err != error.FileNotFound) return err;
        }
    }
    self.cable = switch (connection) {
        .cable, .network => try zaza.LinkCable.connectPlayers(stations),
        .wireless => try zaza.LinkCable.connectWireless(stations),
    };
    if (prefs.trackPlaytime()) for (stations) |player| {
        if (player.machine.bus.rom.len == 0) continue;
        var hash: [40]u8 = undefined;
        _ = @import("../library/library.zig").fingerprint(player.machine.bus.rom, &hash);
        for (self.hashes[0..self.games]) |*known| {
            if (std.mem.eql(u8, known, &hash)) break;
        } else {
            self.hashes[self.games] = hash;
            self.games += 1;
        }
    };
    self.next_flush = std.Io.Clock.awake.now(io).nanoseconds + std.time.ns_per_min;
    return self;
}

/// Network slots start empty and never inherit a solo or local cable file.
/// The caller closes the link even when opening the second lock fails.
fn openNetworkFiles(self: *Link, a: std.mem.Allocator, config: Live.Config) !void {
    if (config.saves == .temporary) return;
    const directory = try std.fs.path.join(a, &.{ self.profile, if (@import("builtin").os.tag == .linux) "saves" else "Saves" });
    for (self.players(), 0..) |player, i| {
        if (!config.saves.owns(config.endpoint.host, i)) continue;
        const memory = player.saveMemory();
        if (memory.kind == .none) continue;
        try std.Io.Dir.cwd().createDirPath(self.io, directory);
        var hash: [32]u8 = undefined;
        std.crypto.hash.Blake3.hash(player.machine.bus.rom, &hash, .{});
        const path = try std.fmt.allocPrint(a, "{s}/{x}.netplay{d}.sav", .{ directory, &hash, i + 1 });
        self.files[i] = try (saves.Options{ .path = path }).open(self.io, a, memory);
    }
}

pub fn startNetplay(self: *Link, a: std.mem.Allocator, config: Live.Config, muted: u6) !*Live {
    try self.openNetworkFiles(a, config);
    return Live.start(a, self.io, config, &self.cable, muted);
}

pub fn players(self: *Link) []*zaza.Emulator {
    return self.cable.players[0..self.cable.count];
}

pub fn sample(self: *Link, now: i96, focused: bool) void {
    for (self.timers[0..self.games]) |*timer| timer.sample(now, focused);
    if (now >= self.next_flush) {
        self.flushPlaytime();
        self.next_flush = now + std.time.ns_per_min;
    }
}

fn flushPlaytime(self: *Link) void {
    for (self.timers[0..self.games], self.hashes[0..self.games]) |*timer, *hash| {
        timer.flush(self.io, self.profile, hash) catch |err| std.log.warn("saving link playtime: {s}", .{@errorName(err)});
    }
}

pub fn close(self: *Link) !void {
    self.flushPlaytime();
    defer self.cable.disconnect();
    defer for (self.files) |f| {
        if (f) |session| session.close(self.io);
    };
    var save_error: ?anyerror = null;
    for (self.files[0..self.cable.count]) |*f| if (f.*) |*s| {
        s.flush(self.io) catch |err| {
            save_error = err;
        };
    };
    if (save_error) |err| return err;
}

test "link sessions share player slots across cable and wireless and isolate Single-Pak saves" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const prefs: Prefs = .{ .io = io, .allocator = a, .path = "" };
    const rom = "\xfe\xff\xff\xeaSRAM_V110";
    const roms = [_]?[]const u8{rom} ** capacity;
    var first = try Link.open(a, io, root, .{}, &prefs, &roms, .cable);
    try std.testing.expectEqual(1, first.games);
    for (first.players(), 1..) |player, i| player.saveMemory().writeParallel(0, @intCast(i));
    try first.close();
    var network = try Link.open(a, io, root, .{}, &prefs, roms[0..2], .network);
    for (network.players(), 0..) |player, i| {
        try std.testing.expect(network.files[i] == null);
        try std.testing.expect(player.saveMemory().bytes()[0] != i + 1);
        player.saveMemory().writeParallel(0, 42);
    }
    try network.close();
    try std.testing.expectError(error.InvalidLinkSession, Link.open(a, io, root, .{}, &prefs, &roms, .network));
    try std.testing.expectError(error.InvalidLinkSession, Link.open(a, io, root, .{}, &prefs, &.{ rom, null }, .wireless));
    var resumed = try Link.open(a, io, root, .{}, &prefs, &roms, .wireless);
    try std.testing.expect(resumed.cable.wireless != null);
    for (resumed.players(), 1..) |player, i| try std.testing.expectEqual(i, player.saveMemory().bytes()[0]);
    try resumed.close();
    var single = try Link.open(a, io, root, .{}, &prefs, &.{ rom, null, null }, .cable);
    try std.testing.expectEqual(1, single.games);
    try std.testing.expectEqual(1, single.players()[0].saveMemory().bytes()[0]);
    for (single.players()[1..], 1..) |guest, i| {
        try std.testing.expectEqual(0, guest.machine.bus.rom.len);
        try std.testing.expect(single.files[i] == null);
    }
    try single.cable.runPlayersFrame(&.{ 0, 0, 0 });
    try single.close();
}

test "netplay saves synchronize owner data and persist only verified local slots" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const prefs: Prefs = .{ .io = io, .allocator = a, .path = "" };
    // Repeat KEYINPUT -> SRAM byte 0. Byte 1 identifies the starting save.
    const words = [_]u32{ 0xe3a00301, 0xe3a0140e, 0xe5902130, 0xe5c12000, 0xeafffffc };
    var rom: [256]u8 = @splat(0);
    for (words, 0..) |word, i| std.mem.writeInt(u32, rom[i * 4 ..][0..4], word, .little);
    rom[64..74].* = "SRAM_V110 ".*;
    const roms = [_]?[]const u8{ &rom, &rom };
    const Policy = @import("../netplay/saves.zig").Policy;
    for ([_]Policy{ .each, .host, .each }, 0..) |policy, scenario| {
        const disconnect = scenario == 2;
        const folder = try std.fs.path.join(a, &.{ root, if (disconnect) "drop" else @tagName(policy) });
        var configs = [_]Live.Config{
            .{ .endpoint = try @import("../netplay/peer.zig").Endpoint.parse("host", "127.0.0.1", "0"), .same = true, .delay = 2, .saves = policy },
            .{ .endpoint = try @import("../netplay/peer.zig").Endpoint.parse("join", "127.0.0.1", "8765"), .same = true, .delay = 2, .saves = policy },
        };
        // Use the same profile to exercise the independent station locks.
        var seed = try Link.open(a, io, folder, .{}, &prefs, &roms, .network);
        var both = configs[0];
        both.saves = .host;
        try seed.openNetworkFiles(a, both);
        for (seed.players(), 0..) |p, i| p.saveMemory().writeParallel(1, @intCast(70 + i));
        try seed.close();
        {
            var host = try Link.open(a, io, folder, .{}, &prefs, &roms, .network);
            defer host.close() catch unreachable;
            var guest = try Link.open(a, io, folder, .{}, &prefs, &roms, .network);
            defer guest.close() catch unreachable;
            const h = try host.startNetplay(a, configs[0], 0);
            defer h.stop();
            var pixels: zaza.video.Frame = undefined;
            for (0..300) |_| {
                _ = try h.poll(1, true, &pixels, null);
                if (h.port.load(.acquire) != 0) break;
                try io.sleep(.fromMilliseconds(10), .awake);
            } else return error.ListenerTimeout;
            configs[1].endpoint.address.setPort(h.port.load(.acquire));
            const g = try guest.startNetplay(a, configs[1], 0);
            defer g.stop();
            try std.testing.expect(host.files[0] != null and guest.files[0] == null);
            try std.testing.expectEqual(policy == .host, host.files[1] != null);
            try std.testing.expectEqual(policy == .each, guest.files[1] != null);
            for (0..600) |_| {
                const frame = try h.poll(1, true, &pixels, null);
                _ = try g.poll(2, true, &pixels, null);
                if (frame > 62 and h.status().save == .confirmed and g.status().save == .confirmed) break;
                try io.sleep(.fromMilliseconds(10), .awake);
            } else return error.PlayTimeout;
            // Change both inputs between periodic checks, then close or cut the connection.
            for (0..200) |_| {
                const frame = try h.poll(4, true, &pixels, null);
                _ = try g.poll(8, true, &pixels, null);
                if (frame > 72 and h.status().save == .pending and g.status().save == .pending) break;
                try io.sleep(.fromMilliseconds(10), .awake);
            } else return error.PlayTimeout;
            if (disconnect) {
                g.mutex.lockUncancelable(io);
                defer g.mutex.unlock(io);
                try g.active.?.stream.shutdown(io, .both);
            }
            g.stop();
            h.stop();
            if (!disconnect) {
                try std.testing.expect(h.status().save == .confirmed);
                try std.testing.expect(g.status().save == .confirmed);
            }
            for ([_]*Link{ &host, &guest }) |link| {
                for (link.players(), 0..) |p, i| try std.testing.expectEqual(70 + i, p.saveMemory().bytes()[1]);
            }
        }
        var loaded = try Link.open(a, io, folder, .{}, &prefs, &roms, .network);
        defer loaded.close() catch unreachable;
        try loaded.openNetworkFiles(a, both);
        for (loaded.players(), 0..) |p, i| {
            const expected = if (disconnect) 254 - i else 251 - 4 * i;
            try std.testing.expectEqual(expected, p.saveMemory().bytes()[0]);
            try std.testing.expectEqual(70 + i, p.saveMemory().bytes()[1]);
        }
    }
}
