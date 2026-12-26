//! Local cable or wireless session with independent battery slots for each station.
//! The caller keeps the arena and cartridge images alive until close.
const std = @import("std");
const zaza = @import("libzaza");
const cartridge = @import("../cartridge/cartridge.zig");
const saves = @import("../state/save_file.zig");
const Prefs = @import("preferences.zig");
const Playtime = @import("../library/playtime.zig").Timer;
const Link = @This();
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
