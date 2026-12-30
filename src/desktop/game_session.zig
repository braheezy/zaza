//! Gameplay shared by the desktop hosts. The cartridge arena owns the session,
//! machine, ROM, BIOS and paths. Deinit releases resources outside that arena.
const std = @import("std");
const gba = @import("libzaza");
const Allocator = std.mem.Allocator;
const Session = @This();
const Cartridge = @import("../cartridge/cartridge.zig");
const Hardware = @import("save_hardware.zig");
const Prefs = @import("preferences.zig");
const Battery = @import("../state/save_file.zig");
const Cheats = @import("../cheats/cheats.zig");
const Input = @import("gameplay_input.zig");
const Named = @import("../state/named_states.zig");

const History = @import("../state/rewind.zig");
const Achievements = @import("achievements.zig");
const Keychain = @import("achievement_keychain.zig");
const RomIdentity = @import("speedrun/autosplitter.zig").Identity;
const RunMonitor = @import("speedrun/monitor.zig");
achievements: ?*Achievements = null,
data_root: ?[]const u8 = null,
keychain_job: ?*Keychain = null,
keychain_backend: ?Keychain.Backend = null,
signing_out: bool = false,
hardcore_boot: bool = false,
history: History,
next_rewind_ns: ?i96 = null,
speed: @import("desktop_config.zig").Speed = .normal,
gpa: Allocator,
machine: *gba.Emulator,
boot: gba.Options,
rom_hash: [32]u8,
rom_identity: RomIdentity,
observation_epoch: u64 = 0,
run_monitor: ?*RunMonitor = null,
states: @import("../state/state_file.zig"),
save: ?Battery.Session = null,
clock_path: ?[]const u8 = null,
saved_clock: ?gba.Rtc.Data = null,
cheats: Cheats,
cheat_path: []const u8,
catalog_loaded: bool = false,
run_ahead: ?*gba.Emulator = null,

pub fn imageHash(rom: []const u8) [32]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.Blake3.hash(rom, &digest, .{});
    return digest;
}

pub const Paths = struct { root: ?[]const u8 = null, states: []const u8, cheats: []const u8 };
pub const Startup = struct {
    rom: []const u8,
    digest: [32]u8,
    options: Cartridge.Options,
    preferences: ?*const Prefs,
    paths: Paths,
    rewind_seconds: u8 = 10,
};

pub fn create(gpa: Allocator, arena: Allocator, io: std.Io, start: Startup) !*Session {
    const machine = try arena.create(gba.Emulator);
    var boot = try start.options.emulatorOptions(io, arena);
    if (start.preferences) |prefs| boot.peripherals = Hardware.peripheralOverrides(prefs, start.digest);
    try machine.init(start.rom, boot);
    if (machine.machine.bus.solar) |*solar| {
        if (start.preferences) |prefs| solar.level = @min(100, prefs.number(start.digest, "sunlight") orelse solar.level);
    }
    const memory = machine.saveMemory();
    memory.kind = Hardware.resolve(start.preferences, start.digest, start.options.save.kind, memory.kind);
    const self = try arena.create(Session);
    self.* = .{
        .data_root = start.paths.root,
        .history = try History.init(arena, start.rewind_seconds),
        .gpa = gpa,
        .machine = machine,
        .boot = boot,
        .rom_hash = start.digest,
        .rom_identity = RomIdentity.fromRom(start.digest, start.rom),
        .states = try .init(arena, io, start.paths.states, machine, memory.kind),
        .cheat_path = try std.fmt.allocPrint(arena, "{s}/{x}.json", .{ start.paths.cheats, &start.digest }),
        .cheats = Cheats.empty(gpa),
    };
    return self;
}

fn finishAccount(self: *Session, io: std.Io) void {
    self.finishKeychain(io, true);
    if (self.keychain_backend != null and self.achievements != null and self.achievements.?.keychain_action != null) {
        self.syncAccount(io, self.keychain_backend.?);
        self.finishKeychain(io, true);
    }
}

/// Detach only a live account. A sign-out or rejected token must never
/// follow the player into the next game.
pub fn takeAccount(self: *Session, io: std.Io) ?*Achievements {
    self.finishAccount(io);
    const client = self.achievements orelse return null;
    if (self.signing_out or client.login_failed or client.credentials() == null) return null;
    self.achievements = null;
    client.unloadGame();
    return client;
}

pub fn configureBoot(self: *Session, requested: bool, resumed: bool) void {
    self.hardcore_boot = requested and !resumed and self.cheats.active.len == 0;
}

pub fn attachAccount(self: *Session, client: *Achievements) void {
    client.setMode(self.hardcore_boot);
    self.achievements = client;
    if (client.credentials() != null) client.loadGame(self.machine);
}

pub fn restartAchievements(self: *Session) void {
    const client = self.achievements orelse return;
    if (self.signing_out) return;
    if (client.hardcore() == self.hardcore_boot) {
        client.clearRewind();
        client.machine = self.machine;
        client.reset();
    } else {
        client.unloadGame();
        client.machine = self.machine;
        self.attachAccount(client);
    }
}

pub fn switchAchievements(self: *Session, io: std.Io, next: *Session) void {
    if (!self.signing_out and std.mem.eql(u8, &self.rom_hash, &next.rom_hash)) {
        if (self.achievements) |client| {
            self.finishKeychain(io, false);
            self.achievements = null;
            next.achievements = client;
            next.restartAchievements();
        }
    } else if (self.takeAccount(io)) |client| {
        next.attachAccount(client);
    }
}

/// A restricted action before keychain lookup finishes disqualifies this boot.
pub fn allowAssist(self: *Session) bool {
    if (self.achievements) |client| {
        if (client.hardcore() and !self.signing_out and (!client.login_failed or client.reconnecting())) {
            client.restricted();
            return false;
        }
    }
    self.hardcore_boot = false;
    return true;
}

pub fn bindRunMonitor(self: *Session, monitor: *RunMonitor, resumed: bool) void {
    self.run_monitor = monitor;
    monitor.boot();
    if (resumed) monitor.note(.state_load);
    if (self.cheats.active.len != 0) monitor.note(.cheats);
}

pub fn noteAssist(self: *Session, assist: RunMonitor.Assist) void {
    if (self.run_monitor) |monitor| monitor.note(assist);
}

pub fn deinit(self: *Session, io: std.Io) void {
    self.finishAccount(io);
    self.disconnect();
    if (self.save) |file| file.close(io);
    if (self.run_ahead) |scratch| self.gpa.destroy(scratch);
    self.cheats.deinit();
}

/// Reusing a lock is transactional. The old session remains its sole owner
/// until the host has restored the checkpoint and accepted the replacement.
pub fn openBattery(self: *Session, arena: Allocator, io: std.Io, directory: []const u8, override: ?[]const u8, previous: ?Battery.Session) !?Battery.Session {
    const memory = self.machine.saveMemory();
    var options: Battery.Options = .{ .kind = memory.kind, .path = override };
    if (override == null and memory.kind != .none) {
        try std.Io.Dir.cwd().createDirPath(io, directory);
        options.path = try std.fmt.allocPrint(arena, "{s}/{x}.sav", .{ directory, &self.rom_hash });
    }
    if (previous) |file| {
        if (options.path) |path| {
            if (std.mem.eql(u8, file.path, path)) return try file.reload(arena, io, memory);
        }
    }
    self.save = options.open(io, arena, memory) catch |err| switch (err) {
        error.WouldBlock => return error.SaveAlreadyOpen,
        else => return err,
    };
    return null;
}

pub fn openClock(self: *Session, allocator: Allocator, io: std.Io, reused: ?Battery.Session, use_wall_clock: bool, comptime localOffset: fn (std.Io) i64) !void {
    const machine = self.machine;
    if (machine.machine.bus.rtc) |*rtc| {
        if (use_wall_clock) {
            self.syncWallClock(io);
            self.clock_path = if (reused orelse self.save) |file|
                try std.fmt.allocPrint(allocator, "{s}.rtc", .{file.path})
            else
                try std.fs.path.join(allocator, &.{ self.states.directory, "clock.json" });
            const bytes = std.Io.Dir.cwd().readFileAlloc(io, self.clock_path.?, allocator, .limited(512)) catch |err| switch (err) {
                error.FileNotFound => null,
                else => return err,
            };
            if (bytes) |data| {
                const saved = try std.json.parseFromSliceLeaky(gba.Rtc.Data, allocator, data, .{});
                if (saved.weekday_adjust >= 7) return error.InvalidClockData;
                self.saved_clock = saved;
                rtc.battery = saved;
            } else rtc.battery.offset = localOffset(io);
        }
    }
}

pub fn syncWallClock(self: *Session, io: std.Io) void {
    const machine = self.machine;
    const rtc = &machine.machine.bus.rtc.?;
    rtc.host_driven = true;
    const ns = std.Io.Clock.real.now(io).nanoseconds;
    if (rtc.setSeconds(@intCast(@divFloor(ns, std.time.ns_per_s)))) machine.machine.bus.requestInterrupt(1 << 13);
    rtc.phase = @intCast(@divFloor(@mod(ns, std.time.ns_per_s) * (1 << 24), std.time.ns_per_s));
}

pub fn flush(self: *Session, io: std.Io) !void {
    if (self.clock_path) |path| {
        const battery = self.machine.machine.bus.rtc.?.battery;
        if (self.saved_clock == null or !std.meta.eql(battery, self.saved_clock.?)) {
            const dir = try std.Io.Dir.cwd().createDirPathOpen(io, std.fs.path.dirname(path) orelse ".", .{});
            defer dir.close(io);
            var file = try dir.createFileAtomic(io, std.fs.path.basename(path), .{ .replace = true });
            defer file.deinit(io);
            var buffer: [256]u8 = undefined;
            var writer = file.file.writer(io, &buffer);
            try std.json.Stringify.value(battery, .{}, &writer.interface);
            try writer.interface.flush();
            try file.file.sync(io);
            try file.replace(io);
            self.saved_clock = battery;
        }
    }

    if (self.save) |*file| try file.flush(io);
}

pub fn setRunAhead(self: *Session, enabled: bool) !void {
    if (enabled == (self.run_ahead != null)) return;
    if (enabled) {
        self.run_ahead = try self.gpa.create(gba.Emulator);
    } else {
        self.gpa.destroy(self.run_ahead.?);
        self.run_ahead = null;
    }
}

pub fn cheatGameId(self: *const Session) Cheats.GameId {
    return .fromRom(self.machine.machine.bus.rom);
}

/// Direct launches without saved cheats can defer the catalog until the editor opens.
pub fn loadCheats(self: *Session, io: std.Io, sha1: ?*const [40]u8) !void {
    if (self.catalog_loaded) return;
    const rom = self.machine.machine.bus.rom;
    var pool = std.heap.ArenaAllocator.init(self.gpa);
    defer pool.deinit();
    const catalog = try @import("../library/catalog.zig").open(io);
    defer catalog.close();
    var hash: [40]u8 = undefined;
    const available = try catalog.available(pool.allocator(), if (sha1) |id| id else @import("../library/library.zig").fingerprint(rom, &hash));
    const id = self.cheatGameId();
    var loaded = Cheats.open(self.gpa, io, self.cheat_path, id, available) catch |err| blk: {
        std.log.warn("Could not load cheats from {s} ({s})", .{ self.cheat_path, @errorName(err) });
        break :blk try Cheats.restore(self.gpa, "[]", id, available);
    };
    errdefer loaded.deinit();
    if (loaded.active.len != 0 and !self.allowAssist()) return error.HardcoreRestricted;
    try loaded.patches.rebuild(loaded.arena.allocator(), rom, loaded.active);
    self.cheats.deinit();
    self.cheats = loaded;
    self.catalog_loaded = true;
    if (self.cheats.active.len != 0) self.noteAssist(.cheats);
}

/// Takes ownership only after both the patched image and the file are ready.
pub fn replaceCheats(self: *Session, io: std.Io, edited: *Cheats) !void {
    if (edited.active.len != 0 and !self.allowAssist()) return error.HardcoreRestricted;
    try edited.patches.rebuild(edited.arena.allocator(), self.machine.machine.bus.rom, edited.active);
    try edited.save(io, self.cheat_path);
    self.cheats.deinit();
    self.cheats = edited.*;
    self.catalog_loaded = true;
    if (self.cheats.active.len != 0) self.noteAssist(.cheats);
}

pub fn canRewind(self: *Session) bool {
    return self.history.count != 0 and self.history.cursor == null and self.allowAssist();
}

pub fn beginRewind(self: *Session, automatic_start_ns: ?i96) void {
    if (!self.allowAssist()) return;
    self.history.begin(self.machine);
    if (self.history.cursor != null) self.noteAssist(.rewind);
    self.next_rewind_ns = if (automatic_start_ns) |now| now + 350 * std.time.ns_per_ms else null;
}

pub fn moveRewind(self: *Session, direction: History.Direction) bool {
    self.next_rewind_ns = null;
    return self.history.move(self.machine, direction);
}

pub fn advanceRewind(self: *Session, now_ns: i96) bool {
    const next = self.next_rewind_ns orelse return false;
    if (now_ns < next) return false;
    const moved = self.history.move(self.machine, .older);
    self.next_rewind_ns = if (self.history.cursor == 0) null else now_ns + 250 * std.time.ns_per_ms;
    return moved;
}

/// Only the desktop gameplay loops call this. Replay and headless sessions
/// never read credentials or start network requests.
pub fn pollAchievements(self: *Session, io: std.Io) void {
    if (self.achievements) |client| {
        if (self.data_root) |root| client.sync.enable(root, Keychain.system);
    }
    self.pollClient(io);
    self.syncAccount(io, Keychain.system);
}

fn pollClient(self: *Session, io: std.Io) void {
    if (self.achievements) |client| {
        if (!self.signing_out) {
            if (!client.login_failed or client.retry_at != null) client.poll();
            if (self.data_root) |root| client.cache.update(self.gpa, io, root, self.rom_hash, client.handle) catch {};
        }
    }
}

fn syncAccount(self: *Session, io: std.Io, backend: Keychain.Backend) void {
    if (self.keychain_job) |job| {
        if (!job.done.load(.acquire)) return;
        self.finishKeychain(io, false);
    }
    if (self.keychain_backend == null) {
        self.keychain_backend = backend;
        if (self.achievements == null) {
            self.keychain_job = Keychain.start(io, backend, .read, null) catch null;
            return;
        }
    }
    const client = self.achievements orelse return;
    const op = client.keychain_action orelse return;
    client.keychain_action = null;
    self.keychain_job = Keychain.start(io, backend, op, if (op == .save) client.credentials() else null) catch {
        self.keychainError(op);
        return;
    };
}

fn keychainError(self: *Session, op: Keychain.Operation) void {
    const client = self.achievements orelse return;
    client.keychain_warning = switch (op) {
        .read => {
            if (client.login_failed and !self.signing_out) client.retryLogin(null);
            return;
        },
        .save => "Couldn’t save the login in your keychain. You’re signed in for this window only.",
        .remove => "Couldn’t remove the saved login. Unlock your keychain and try signing out again.",
    };
    if (op == .remove and self.signing_out) {
        // Stay offline if the OS denied deletion, even if a login request
        // was still in flight. The menu can accept a fresh sign-in.
        client.login_failed = true;
        client.status = "Tracking stopped.";
    }
    if (op == .remove) self.signing_out = false;
}

fn finishKeychain(self: *Session, io: std.Io, closing: bool) void {
    const job = self.keychain_job orelse return;
    defer job.deinit();
    self.keychain_job = null;
    job.wait() catch {
        self.keychainError(job.op);
        return;
    };
    switch (job.op) {
        .read => {
            // A manual sign-in always wins a race with the background lookup.
            if (closing or self.signing_out) return;
            if (self.achievements) |client| {
                client.retryLogin(job.credentials());
                return;
            }
            const login = job.credentials() orelse return;
            self.attachAccount(Achievements.loginToken(self.gpa, io, self.machine, login) catch return);
        },
        .save => {},
        .remove => if (self.signing_out) self.disconnect(),
    }
}

pub fn needsLogin(self: *Session) bool {
    return if (self.achievements) |client| client.login_failed and !client.reconnecting() and !self.signing_out else true;
}

pub fn signOut(self: *Session) void {
    const client = self.achievements orelse return;
    if (self.signing_out) return;
    client.cancelRetry();
    client.overlay_enabled = false;
    client.ready = false;
    client.status = "Signing out…";
    client.keychain_warning = null;
    self.signing_out = true;
    client.keychain_action = .remove;
}

pub fn disconnect(self: *Session) void {
    if (self.achievements) |client| client.destroy();
    self.achievements = null;
    self.signing_out = false;
}

pub fn finishRewind(self: *Session) void {
    if (self.history.cursor != null) self.observation_epoch +%= 1;
    if (self.achievements) |client| {
        if (self.history.cursor) |pos| {
            if (pos < self.history.count) client.restoreRewind(&self.history.slots[(self.history.oldest + pos) % self.history.slots.len]);
        }
    }
    self.history.finish();
    self.next_rewind_ns = null;
}

pub fn clearHistory(self: *Session) void {
    self.observation_epoch +%= 1;
    if (self.achievements) |client| client.clearRewind();
    self.history.clear();
    self.next_rewind_ns = null;
}

pub fn runFrame(self: *Session, buttons: gba.input.Buttons, cheat_button: bool) !void {
    if (self.cheats.active.len != 0) self.noteAssist(.cheats);
    const machine = self.machine;
    const checkpoint = self.history.frames_until_capture == 0;
    self.history.beforeFrame(machine, .{
        .cheat_button = cheat_button,
        .buttons = buttons,
        .clock = if (machine.machine.bus.rtc) |rtc| if (rtc.host_driven) .{ .seconds = rtc.seconds, .phase = rtc.phase } else null else null,
        .gyro = if (machine.machine.bus.gyro) |g| g.rate else null,
        .tilt = if (machine.machine.bus.tilt) |t| t.input else null,
        .battle_chip = machine.machine.bus.serial.selection(),
        .sunlight = if (machine.machine.bus.solar) |s| s.level else null,
        .log_position = @import("../cli/logging.zig").guestPosition(),
    });
    if (checkpoint) {
        if (self.achievements) |client| client.rememberRewind(self.history.latestCheckpoint());
    }
    try Cheats.Operation.runFrame(self.cheats.active, self.cheats.patches.image, self.machine, buttons, cheat_button);
    if (self.achievements) |client| client.frame();
}

pub fn preview(self: *Session, keys: Input, pad: Input.Pad, frame: *gba.video.Frame) !void {
    var predicted = keys;
    try @import("run_ahead.zig").preview(self.run_ahead.?, self.machine, self.cheats.active, self.cheats.patches.image, predicted.sample(pad), predicted.sampleCheatButton(pad), frame);
}

pub const StateChoice = struct { action: enum { create, load, load_slot, save_slot, delete_slot, rename, delete }, row: usize, name: []const u8, replace: bool = false };

pub fn validateChoice(self: *Session, entries: []const Named.Entry, choice: StateChoice) !void {
    if ((choice.action == .load or choice.action == .load_slot) and !self.allowAssist()) return error.HardcoreRestricted;
    switch (choice.action) {
        .create => {},
        .delete_slot => if (choice.row == 0 or choice.row >= self.states.occupied.len) return error.InvalidStateSelection,
        .save_slot, .load_slot => if (choice.row >= self.states.occupied.len) return error.InvalidStateSelection,
        else => if (choice.row >= entries.len) return error.InvalidStateSelection,
    }
}

pub fn applyStateChoice(self: *Session, arena: Allocator, io: std.Io, entries: []const Named.Entry, choice: StateChoice) !void {
    try self.validateChoice(entries, choice);
    switch (choice.action) {
        .create => try Named.create(arena, io, self.states, self.machine, choice.name),
        .rename => try Named.rename(arena, io, self.states, entries[choice.row], choice.name),
        .delete => try Named.remove(arena, io, self.states, entries[choice.row]),
        .load => try Named.load(arena, io, self.states, entries[choice.row], self.machine),
        .load_slot => try self.states.load(arena, io, choice.row, self.machine),
        .save_slot => try self.states.saveSlot(arena, io, choice.row, self.machine, if (choice.row == 0 or choice.replace) .replace else .exclusive),
        .delete_slot => try self.states.remove(io, choice.row),
    }
    if (choice.action == .load or choice.action == .load_slot) self.noteAssist(.state_load);
    if (self.achievements) |client| switch (choice.action) {
        .create, .save_slot => client.rememberSave(),
        .load, .load_slot => client.restoreSave(),
        else => {},
    };
}

fn testSession(a: Allocator, root: []const u8) !*Session {
    // An ARM branch to itself keeps the cartridge running without guest writes.
    const rom = &[_]u8{ 0xfe, 0xff, 0xff, 0xea, 0, 0, 0, 0 };
    return create(std.testing.allocator, a, std.testing.io, .{
        .rom = rom,
        .digest = imageHash(rom),
        .preferences = null,
        .options = .{ .save = .{ .kind = .sram } },
        .paths = .{ .root = root, .states = root, .cheats = root },
    });
}

test "desktop session saves, loads and deletes numbered slots independently of named states and records speedrun assists" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const session = try testSession(a, try tmp.dir.realPathFileAlloc(io, ".", a));
    defer session.deinit(io);
    var monitor: RunMonitor = .{};
    session.bindRunMonitor(&monitor, false);
    monitor.begin();
    try session.runFrame(0, false);
    const cycles = session.machine.machine.elapsed_cycles;
    try session.applyStateChoice(a, io, &.{}, .{ .action = .save_slot, .row = 2, .name = "" });
    try session.runFrame(0, false);
    try session.applyStateChoice(a, io, &.{}, .{ .action = .load_slot, .row = 2, .name = "" });
    try std.testing.expectEqual(RunMonitor.Assist.state_load.mask(), monitor.flags(false));
    try std.testing.expectEqual(cycles, session.machine.machine.elapsed_cycles);
    try std.testing.expectError(error.InvalidStateSelection, session.applyStateChoice(a, io, &.{}, .{ .action = .save_slot, .row = session.states.occupied.len, .name = "" }));
    try std.testing.expectError(error.InvalidStateSelection, session.applyStateChoice(a, io, &.{}, .{ .action = .delete_slot, .row = 0, .name = "" }));
    try session.applyStateChoice(a, io, &.{}, .{ .action = .delete_slot, .row = 2, .name = "" });
    session.states.refresh(io);
    try std.testing.expect(!session.states.occupied[2]);
}

test "desktop session keeps the original battery lock until a replacement succeeds" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const first = try testSession(a, root);
    defer first.deinit(io);
    try std.testing.expect(try first.openBattery(a, io, root, null, null) == null);
    first.machine.saveMemory().writeParallel(0, 42);
    try first.flush(io);
    {
        const discarded = try testSession(a, root);
        defer discarded.deinit(io);
        try std.testing.expect(try discarded.openBattery(a, io, root, null, first.save) != null);
        try std.testing.expect(discarded.save == null);
    }
    const second = try testSession(a, root);
    defer second.deinit(io);
    try std.testing.expectError(error.SaveAlreadyOpen, second.openBattery(a, io, root, null, null));
    const reused = (try second.openBattery(a, io, root, null, first.save)).?;
    try std.testing.expectEqual(@as(u8, 42), second.machine.saveMemory().readParallel(0));
    second.save = reused;
    first.save = null;
}

test "desktop session commits cheats, predicts without advancing and restores named states" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const session = try testSession(a, root);
    defer session.deinit(io);
    {
        var problem: Cheats.Problem = .{};
        var edited = try Cheats.parse(std.testing.allocator,
            \\[{"name":"Freeze","enabled":true,"code":"32000000 002a"}]
        , &problem, session.cheatGameId());
        errdefer edited.deinit();
        try session.replaceCheats(io, &edited);
    }
    try session.runFrame(0, false);
    try std.testing.expectEqual(@as(u8, 42), session.machine.machine.bus.ewram[0]);
    const cycles = session.machine.machine.elapsed_cycles;
    try session.setRunAhead(true);
    var frame: gba.video.Frame = undefined;
    try session.preview(.{}, .{}, &frame);
    try session.setRunAhead(false);
    try std.testing.expectEqual(cycles, session.machine.machine.elapsed_cycles);
    try session.applyStateChoice(a, io, &.{}, .{ .action = .create, .row = 0, .name = "Test" });
    const entries = try Named.list(a, io, session.states);
    try std.testing.expectEqual(1, entries.len);
    try session.runFrame(0, false);
    try std.testing.expectError(error.InvalidStateSelection, session.applyStateChoice(a, io, entries, .{ .action = .load, .row = 1, .name = "" }));
    try session.applyStateChoice(a, io, entries, .{ .action = .load, .row = 0, .name = "" });
    try std.testing.expectEqual(cycles, session.machine.machine.elapsed_cycles);
    const reopened = try testSession(a, root);
    defer reopened.deinit(io);
    try reopened.loadCheats(io, null);
    try std.testing.expectEqual(1, reopened.cheats.active.len);
    reopened.configureBoot(true, false);
    try std.testing.expect(!reopened.hardcore_boot);
}

test "desktop session rewinds automatically until manual selection and branches on release" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const session = try testSession(a, root);
    defer session.deinit(io);
    try std.testing.expect(!session.canRewind());
    for (0..History.interval_frames) |_| try session.runFrame(0, false);
    const branch_cycles = session.machine.machine.elapsed_cycles;
    try session.runFrame(0, false);
    session.beginRewind(0);
    try std.testing.expect(!session.advanceRewind(349 * std.time.ns_per_ms));
    try std.testing.expect(session.advanceRewind(350 * std.time.ns_per_ms));
    var frame: gba.video.Frame = undefined;
    try session.machine.snapshotFrame(&frame);
    const original = frame;
    try std.testing.expect(session.history.drawStrip(&frame) != null);
    try std.testing.expect(!std.mem.eql(u8, std.mem.asBytes(&original), std.mem.asBytes(&frame)));
    try std.testing.expect(session.moveRewind(.newer));
    try std.testing.expect(!session.advanceRewind(std.time.ns_per_s));
    session.finishRewind();
    try std.testing.expectEqual(branch_cycles, session.machine.machine.elapsed_cycles);
    try std.testing.expectEqual(1, session.history.count);
    try session.runFrame(0, false);
    session.clearHistory();
    try std.testing.expect(!session.canRewind());
}

test "desktop session persists wall clock settings and ignores them for fixed time" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const offset = struct {
        fn local(_: std.Io) i64 {
            return -3600;
        }
    }.local;
    const rom = &[_]u8{ 0xfe, 0xff, 0xff, 0xea, 0, 0, 0, 0 };
    const startup: Startup = .{
        .rom = rom,
        .digest = imageHash(rom),
        .preferences = null,
        .options = .{ .rtc_enabled = true },
        .paths = .{ .states = root, .cheats = root },
    };
    for (0..3) |pass| {
        const session = try create(std.testing.allocator, a, io, startup);
        defer session.deinit(io);
        try session.openClock(a, io, null, pass != 2, offset);
        const clock = &session.machine.machine.bus.rtc.?;
        if (pass == 2) {
            try std.testing.expect(session.clock_path == null and !clock.host_driven);
        } else if (pass == 0) {
            try std.testing.expectEqual(-3600, clock.battery.offset);
            clock.battery.offset = 7200;
            try session.flush(io);
        } else {
            try std.testing.expectEqual(7200, clock.battery.offset);
            try std.testing.expect(clock.host_driven);
        }
    }
}

const test_definitions =
    \\{"Success":true,"GameId":1234,"Title":"Test GBA","ConsoleId":5,"ImageIconUrl":"https://example.org/Images/1.png",
    \\"RichPresenceGameId":1234,"RichPresencePatch":"","Sets":[{"AchievementSetId":1,"GameId":1234,"Title":null,"Type":"core",
    \\"ImageIconUrl":"https://example.org/Images/1.png","Achievements":[{"ID":5501,"Title":"A < B","Description":"Read RAM",
    \\"Flags":3,"Points":5,"Rarity":37.5,"RarityHardcore":2.25,"MemAddr":"0xH0001=3_0xH008002=7_M:0xH048003=4","Author":"User","BadgeName":"00234",
    \\"Created":1367266583,"Modified":1376929305}],"Leaderboards":[{"ID":4401,"Title":"Coins & Gems","Description":"Get coins","Mem":"STA:0xH000C=1::CAN:0xH000D=1::SUB:0xH000D=2::VAL:0x 000E","Format":"VALUE"}]}]}
;

test "RetroAchievements leaderboards show live attempts, results and player rankings" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const game = try testSession(a, try tmp.dir.realPathFileAlloc(io, ".", a));
    defer game.deinit(io);
    game.configureBoot(true, false);
    const client = try Achievements.loginToken(game.gpa, io, game.machine, .{ .username = "User", .token = "Token" });
    game.attachAccount(client);
    try client.mock("r=login2",
        \\{"Success":true,"User":"User","Token":"Token","Score":0,"Messages":0}
    );
    try client.mock("r=achievementsets", test_definitions);
    try client.mock("r=startsession",
        \\{"Success":true,"Unlocks":[],"HardcoreUnlocks":[]}
    );
    try game.runFrame(0, false);
    const ram = &game.machine.machine.bus.iwram;
    ram[12] = 1;
    ram[14] = 17;
    try game.runFrame(0, false);
    try std.testing.expectEqualStrings("17", std.mem.sliceTo(&client.overlay(0).?.detail, 0));
    var html: std.Io.Writer.Allocating = .init(a);
    try client.markup(&html.writer);
    try std.testing.expect(std.mem.indexOf(u8, html.written(), "Coins &amp; Gems") != null);
    try std.testing.expect(std.mem.indexOf(u8, html.written(), "Live · 17") != null);
    ram[13] = 2;
    try game.runFrame(0, false);
    try client.mock("r=submitlbentry&u=User&t=Token&i=4401&s=17",
        \\{"Success":true,"Response":{"Score":17,"BestScore":23,"TopEntries":[{"User":"User","Score":23,"Rank":2}],"RankInfo":{"Rank":2,"NumEntries":"7"}}}
    );
    try std.testing.expectEqualStrings("17  RANK 2/7", std.mem.sliceTo(&client.overlay(0).?.detail, 0));
    try std.testing.expect(!client.sound_pending);
    const response =
        \\{"Success":true,"LeaderboardData":{"LBID":4401,"GameID":1234,"LowerIsBetter":0,"LBTitle":"Coins","LBDesc":"Get coins","LBFormat":"VALUE","LBMem":"STA:0xH000C=1::CAN:0xH000D=1::SUB:0xH000D=2::VAL:0x 000E","LBAuthor":null,"LBCreated":"2013-10-20 22:12:21","LBUpdated":"2021-06-14 08:18:19","TotalEntries":7,"Entries":[{"User":"A < B","Score":44,"Rank":1,"Index":1,"DateSubmitted":1615654895},{"User":"User","Score":23,"Rank":2,"Index":2,"DateSubmitted":1615654895}]}}
    ;
    client.boards.fetch(client.handle, 4401, false);
    try client.mock("r=lbinfo&i=4401&c=10", response);
    html.writer.end = 0;
    try client.markup(&html.writer);
    try std.testing.expect(std.mem.indexOf(u8, html.written(), "data-me='true'") != null);
    try std.testing.expect(std.mem.indexOf(u8, html.written(), "Best 23") != null);
    client.boards.fetch(client.handle, 4401, true);
    try client.mock("r=lbinfo&i=4401&u=User&c=10", response);
    client.boards.fetch(client.handle, 4401, false);
    client.unloadGame();
    try client.mock("r=lbinfo", response);
    try std.testing.expect(client.boards.scores == null);
}

test "RetroAchievements Hardcore requires a clean boot and submits an independent unlock" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const game = try testSession(a, root);
    defer game.deinit(io);
    game.configureBoot(true, true);
    try std.testing.expect(!game.hardcore_boot);
    game.configureBoot(true, false);
    try std.testing.expect(game.allowAssist());
    try std.testing.expect(!game.hardcore_boot);
    game.configureBoot(true, false);
    const client = try Achievements.loginToken(game.gpa, io, game.machine, .{ .username = "User", .token = "Token" });
    game.attachAccount(client);
    try std.testing.expect(!game.allowAssist());
    try client.mock("r=login2",
        \\{"Success":true,"User":"User","Token":"Token","Score":0,"Messages":0}
    );
    try client.mock("r=achievementsets", test_definitions);
    try client.mock("r=startsession&u=User&t=Token&g=1234&h=1",
        \\{"Success":true,"Unlocks":[{"ID":5501,"When":1700000000}],"HardcoreUnlocks":[]}
    );
    try std.testing.expect(client.ready and client.hardcore());
    var html: std.Io.Writer.Allocating = .init(a);
    try client.markup(&html.writer);
    try std.testing.expect(std.mem.indexOf(u8, html.written(), "2.25% earned") != null);
    try std.testing.expect(std.mem.indexOf(u8, html.written(), "data-seconds") == null);
    try std.testing.expectEqualStrings("HARDCORE  0/1 UNLOCKED", std.mem.sliceTo(&client.overlay(0).?.title, 0));
    try game.runFrame(0, false);
    var problem: Cheats.Problem = .{};
    var edited = try Cheats.parse(std.testing.allocator,
        \\[{"name":"Freeze","enabled":true,"code":"32000000 002a"}]
    , &problem, game.cheatGameId());
    defer edited.deinit();
    try std.testing.expectError(error.HardcoreRestricted, game.replaceCheats(io, &edited));
    try std.testing.expect(!game.canRewind());
    game.beginRewind(null);
    try std.testing.expect(game.history.cursor == null);
    try game.applyStateChoice(a, io, &.{}, .{ .action = .save_slot, .row = 0, .name = "" });
    try std.testing.expectError(error.HardcoreRestricted, game.applyStateChoice(a, io, &.{}, .{ .action = .load_slot, .row = 0, .name = "" }));
    try std.testing.expectError(error.HardcoreRestricted, game.applyStateChoice(a, io, &.{}, .{ .action = .load, .row = 0, .name = "" }));
    const bus = &game.machine.machine.bus;
    bus.iwram[1] = 3;
    bus.ewram[2] = 7;
    bus.save.storage[3] = 4;
    try game.runFrame(0, false);
    try client.mock("r=awardachievement&u=User&t=Token&a=5501&h=1",
        \\{"Success":true,"AchievementID":5501,"Score":5,"SoftcoreScore":5,"AchievementsRemaining":0}
    );
    try std.testing.expect(client.sound_pending);
    const resumed = try testSession(a, root);
    defer resumed.deinit(io);
    resumed.configureBoot(true, true);
    game.switchAchievements(io, resumed);
    try std.testing.expect(!client.hardcore());
    try client.mock("r=achievementsets", test_definitions);
    try client.mock("r=startsession&u=User&t=Token&g=1234&h=0",
        \\{"Success":true,"Unlocks":[],"HardcoreUnlocks":[]}
    );
    try std.testing.expect(resumed.allowAssist());
}

test "RetroAchievements desktop session submits a softcore unlock from committed GBA frames" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const session = try testSession(a, try tmp.dir.realPathFileAlloc(io, ".", a));
    defer session.deinit(io);
    const RA = @import("achievements.zig");
    const client = try RA.login(session.gpa, io, session.machine, "User", "Pa$$");
    session.achievements = client;
    try std.testing.expect(client.overlay(0) == null);
    try client.mock("r=login2&u=User&p=Pa%24%24",
        \\{"Success":true,"User":"User","Token":"Token","Score":0,"Messages":0}
    );
    try std.testing.expect(client.overlay(0) == null);
    const hash = "42b6279e1c014d9366795490de956bb5";
    const definitions = test_definitions;
    try client.mock("r=achievementsets&u=User&t=Token&m=" ++ hash, definitions);
    try client.mock("r=startsession&u=User&t=Token&g=1234&h=0&m=" ++ hash,
        \\{"Success":true,"Unlocks":[],"HardcoreUnlocks":[]}
    );
    try std.testing.expect(client.ready);
    try std.testing.expectEqualStrings("0/1 UNLOCKED", std.mem.sliceTo(&client.overlay(0).?.title, 0));
    try session.runFrame(0, false);
    const bus = &session.machine.machine.bus;
    bus.iwram[1] = 3;
    bus.ewram[2] = 7;
    bus.save.storage[3] = 2;
    try session.runFrame(0, false);
    var html: std.Io.Writer.Allocating = .init(a);
    try client.markup(&html.writer);
    try std.testing.expect(std.mem.indexOf(u8, html.written(), "A &lt; B") != null);
    try std.testing.expect(std.mem.indexOf(u8, html.written(), "37.50% earned") != null);
    try std.testing.expect(std.mem.indexOf(u8, html.written(), "2/4") != null);
    try session.applyStateChoice(a, io, &.{}, .{ .action = .save_slot, .row = 0, .name = "" });
    session.beginRewind(null);
    session.finishRewind();
    try session.applyStateChoice(a, io, &.{}, .{ .action = .load_slot, .row = 0, .name = "" });
    session.clearHistory();
    html.writer.end = 0;
    try client.markup(&html.writer);
    try std.testing.expect(std.mem.indexOf(u8, html.written(), "2/4") != null);
    bus.save.storage[3] = 4;
    try session.runFrame(0, false);
    try std.testing.expect(client.sound_pending);
    try client.mock("r=awardachievement&u=User&t=Token&a=5501&h=0&m=" ++ hash,
        \\{"Success":true,"AchievementID":5501,"Score":0,"SoftcoreScore":5,"AchievementsRemaining":0}
    );
    client.poll();
    const now = std.Io.Clock.awake.now(io).nanoseconds;
    const popup = client.overlay(now).?;
    try std.testing.expectEqual(.unlock, popup.kind);
    try std.testing.expectEqualStrings("UNLOCKED +5 PTS", std.mem.sliceTo(&popup.detail, 0));
    try std.testing.expectEqualStrings("A < B", std.mem.sliceTo(&popup.title, 0));
    var pixels: [160][240][4]u8 = @splat(@splat(@splat(0)));
    popup.draw(&pixels, false, false, false, .{});
    try std.testing.expectEqual(@as(u8, 255), pixels[2][4][3]);
    try std.testing.expectEqual(@as(u8, 0), pixels[125][120][3]);
    pixels = @splat(@splat(@splat(0)));
    popup.draw(&pixels, true, true, false, .{});
    try std.testing.expectEqual(@as(u8, 0), pixels[19][4][3]);
    try std.testing.expectEqual(@as(u8, 255), pixels[22][4][3]);
    try std.testing.expect(client.overlay(now + 6 * std.time.ns_per_s) == null);
    html.writer.end = 0;
    try client.markup(&html.writer);
    try std.testing.expect(std.mem.indexOf(u8, html.written(), "1 of 1 unlocked") != null);
    try std.testing.expect(std.mem.indexOf(u8, html.written(), "data-state='earned'") != null);
    try std.testing.expect(std.mem.indexOf(u8, html.written(), "data-seconds='") != null);
    // Finish the cache write as the cartridge goes away. No OS keychain
    // access in this test.
    client.keychain_action = null;
    session.pollClient(io);
    const account = session.takeAccount(io).?;
    try std.testing.expect(account.overlay(now) == null);
    try std.testing.expect(account.machine == null);
    account.loadGame(session.machine);
    session.achievements = account;
    try account.mock("r=achievementsets&u=User&t=Token&m=" ++ hash, definitions);
    try account.mock("r=startsession",
        \\{"Success":true,"Unlocks":[{"ID":5501,"When":1700000000}],"HardcoreUnlocks":[]}
    );
    try std.testing.expectEqualStrings("1/1 UNLOCKED", std.mem.sliceTo(&account.overlay(now).?.title, 0));
    html.writer.end = 0;
    try account.markup(&html.writer);
    try std.testing.expect(std.mem.indexOf(u8, html.written(), "data-seconds='1700000000'") != null);
    session.disconnect();

    const offline = try RA.loginToken(session.gpa, io, session.machine, .{ .username = "User", .token = "Token" });
    session.achievements = offline;
    try offline.mock("r=login2",
        \\{"Success":false,"Error":"Temporarily unavailable","Status":503}
    );
    session.pollClient(io);
    try std.testing.expect(!session.needsLogin());
    try std.testing.expect(!offline.ready);
    html.writer.end = 0;
    try offline.markup(&html.writer);
    try std.testing.expect(std.mem.indexOf(u8, html.written(), "Tracking unavailable") != null);
    try std.testing.expect(std.mem.indexOf(u8, html.written(), "data-seconds='") != null);
    try std.testing.expect(std.mem.indexOf(u8, html.written(), "A &lt; B") != null);
    try std.testing.expect(std.mem.indexOf(u8, html.written(), "37.50% earned") != null);
    try std.testing.expect(std.mem.indexOf(u8, html.written(), "1 of 1 unlocked") != null);

    // Exercise the normal keychain handoff without waiting for a network timer.
    const Vault = struct {
        fn perform(job: *Keychain) !void {
            try std.testing.expectEqual(.read, job.op);
            try job.copy("User\nToken");
        }
    };
    const due = offline.retry_at.?;
    try std.testing.expectEqual(5, offline.retry_seconds);
    offline.retryDue(due - 1);
    try std.testing.expect(offline.keychain_action == null);
    try std.testing.expect(std.mem.indexOf(u8, html.written(), "id=retry") != null);
    offline.retryNow();
    offline.retryNow();
    html.writer.end = 0;
    try offline.markup(&html.writer);
    try std.testing.expect(std.mem.indexOf(u8, html.written(), "Reconnecting") != null);
    try std.testing.expect(std.mem.indexOf(u8, html.written(), "id=retry") == null);
    session.syncAccount(io, Vault.perform);
    session.finishKeychain(io, false);
    try offline.mock("r=login2&u=User&t=Token",
        \\{"Success":true,"User":"User","Token":"Token","Score":0,"Messages":0}
    );
    try offline.mock("r=achievementsets", definitions);
    try offline.mock("r=startsession",
        \\{"Success":false,"Error":"Temporarily unavailable","Status":503}
    );
    try std.testing.expectEqual(10, offline.retry_seconds);
    try std.testing.expect(offline.cache.offline != null);
    try std.testing.expect(!offline.ready);
    offline.retryDue(offline.retry_at.?);
    try offline.mock("r=achievementsets", definitions);
    try offline.mock("r=startsession",
        \\{"Success":true,"Unlocks":[],"HardcoreUnlocks":[]}
    );
    try std.testing.expect(offline.ready);
    try std.testing.expect(!offline.reconnecting());
    try std.testing.expect(offline.cache.offline == null);
    html.writer.end = 0;
    try offline.markup(&html.writer);
    try std.testing.expect(std.mem.indexOf(u8, html.written(), ">Online</span>") != null);
    try std.testing.expectEqualStrings("0/1 UNLOCKED", std.mem.sliceTo(&offline.overlay(0).?.title, 0));
    session.disconnect();
    try session.runFrame(0, false);
}

test "RetroAchievements desktop session failed sign-in, unsupported cartridge and cancellation allow offline play" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const session = try testSession(a, try tmp.dir.realPathFileAlloc(io, ".", a));
    defer session.deinit(io);
    const RA = @import("achievements.zig");
    session.achievements = try RA.login(session.gpa, io, session.machine, "User", "bad");
    try session.achievements.?.mock("r=login2",
        \\{"Success":false,"Error":"Invalid credentials","Code":"invalid_credentials"}
    );
    try std.testing.expect(!session.achievements.?.ready);
    try session.runFrame(0, false);
    session.disconnect();
    const client = try RA.login(session.gpa, io, session.machine, "User", "test");
    session.achievements = client;
    try client.mock("r=login2",
        \\{"Success":true,"User":"User","Token":"Token","Score":0,"Messages":0}
    );
    try client.mock("r=achievementsets",
        \\{"Success":false,"Error":"Unknown game","Code":"not_found","Status":404}
    );
    try std.testing.expect(!client.ready);
    try std.testing.expect(!client.reconnecting());
    try session.runFrame(0, false);
    session.disconnect();
    session.achievements = try RA.login(session.gpa, io, session.machine, "User", "cancel");
    session.disconnect();
    try session.runFrame(0, false);
}

test "RetroAchievements desktop session remembers the server token, restores and signs out" {
    const Vault = struct {
        var value: [256]u8 = undefined;
        var len: usize = 0;
        fn perform(job: *Keychain) !void {
            switch (job.op) {
                .read => if (len > 0) try job.copy(value[0..len]),
                .save => {
                    len = job.data.?.len;
                    @memcpy(value[0..len], job.data.?);
                },
                .remove => len = 0,
            }
        }
        fn restore(session: *Session) void {
            session.keychain_backend = null;
            session.syncAccount(std.testing.io, perform);
            session.finishKeychain(std.testing.io, false);
        }
    };
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const success =
        \\{"Success":true,"User":"Player","Token":"ServerToken","Score":0,"Messages":0}
    ;
    {
        const game = try testSession(a, root);
        defer game.deinit(io);
        Vault.restore(game);
        try std.testing.expect(game.needsLogin());
        game.achievements = try Achievements.login(game.gpa, io, game.machine, "player", "Secret");
        try game.achievements.?.mock("r=login2&u=player&p=Secret", success);
        game.syncAccount(io, Vault.perform);
        // Closing the game joins the pending write without deleting the login.
    }
    try std.testing.expectEqualStrings("Player\nServerToken", Vault.value[0..Vault.len]);
    const game = try testSession(a, root);
    defer game.deinit(io);
    Vault.restore(game);
    try std.testing.expect(!game.needsLogin());
    try game.achievements.?.mock("r=login2&u=Player&t=ServerToken", success);
    try std.testing.expect(game.achievements.?.keychain_action == null);
    game.signOut();
    game.syncAccount(io, Vault.perform);
    game.finishKeychain(io, false);
    try std.testing.expect(game.achievements == null);
    try std.testing.expectEqual(0, Vault.len);
    Vault.restore(game);
    try std.testing.expect(game.needsLogin());
}

test "RetroAchievements rejects expired tokens but retains the login after a server failure" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const game = try testSession(a, try tmp.dir.realPathFileAlloc(io, ".", a));
    defer game.deinit(io);
    for ([_][]const u8{
        \\{"Success":false,"Error":"Temporarily unavailable","Status":503}
        ,
        \\{"Success":false,"Error":"Expired","Status":401,"Code":"expired_token"}
        ,
    }, 0..) |response, i| {
        const client = try Achievements.loginToken(game.gpa, io, game.machine, .{ .username = "User", .token = "Token" });
        game.achievements = client;
        try client.mock("r=login2&u=User&t=Token", response);
        try std.testing.expectEqual(i == 1, game.needsLogin());
        try std.testing.expectEqual(i == 0, client.retry_at != null);
        try std.testing.expectEqual(@as(?Keychain.Operation, if (i == 0) null else .remove), client.keychain_action);
        if (i == 0) {
            const due = client.retry_at.?;
            game.signOut();
            client.retryDue(due);
            try std.testing.expectEqual(.remove, client.keychain_action.?);
            try std.testing.expect(!client.reconnecting());
        }
        game.disconnect();
    }
}

test "RetroAchievements desktop session handles an unavailable keychain without storing a password" {
    const Denied = struct {
        fn perform(_: *Keychain) !void {
            return error.AccessDenied;
        }
    };
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const game = try testSession(a, try tmp.dir.realPathFileAlloc(io, ".", a));
    defer game.deinit(io);
    game.syncAccount(io, Denied.perform);
    game.finishKeychain(io, false);
    try std.testing.expect(game.needsLogin());
    const client = try Achievements.login(game.gpa, io, game.machine, "User", "Test");
    game.achievements = client;
    try client.mock("r=login2",
        \\{"Success":true,"User":"User","Token":"Token","Score":0,"Messages":0}
    );
    game.syncAccount(io, Denied.perform);
    game.finishKeychain(io, false);
    try std.testing.expect(client.keychain_warning != null);
    try std.testing.expect(!game.needsLogin());
    try game.runFrame(0, false);
    game.signOut();
    game.syncAccount(io, Denied.perform);
    game.finishKeychain(io, false);
    try std.testing.expect(game.needsLogin());
    try std.testing.expect(!client.ready);
}

test "RetroAchievements persists an interrupted award and syncs only for its account" {
    const Vault = struct {
        var bytes: [4096]u8 = undefined;
        var len: usize = 0;
        var entry: [96]u8 = undefined;
        var key_len: usize = 0;

        fn perform(job: *Keychain) !void {
            try std.testing.expectStringStartsWith(job.entry, "PendingAwards-");
            const matches = std.mem.eql(u8, entry[0..key_len], job.entry);
            switch (job.op) {
                .read => if (matches and len > 0) try job.copy(bytes[0..len]),
                .save => {
                    key_len = job.entry.len;
                    @memcpy(entry[0..key_len], job.entry);
                    len = job.data.?.len;
                    @memcpy(bytes[0..len], job.data.?);
                },
                .remove => if (matches) {
                    len = 0;
                },
            }
        }
    };
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    {
        const game = try testSession(a, root);
        defer game.deinit(io);
        const client = try Achievements.loginToken(game.gpa, io, game.machine, .{ .username = "User", .token = "OldToken" });
        client.sync.enable(root, Vault.perform);
        game.attachAccount(client);
        try client.mock("r=login2",
            \\{"Success":true,"User":"User","Token":"OldToken","Score":0,"Messages":0}
        );
        try client.mock("r=achievementsets", test_definitions);
        try client.mock("r=startsession",
            \\{"Success":true,"Unlocks":[],"HardcoreUnlocks":[]}
        );
        try game.runFrame(0, false);
        const bus = &game.machine.machine.bus;
        bus.iwram[1] = 3;
        bus.ewram[2] = 7;
        bus.save.storage[3] = 4;
        try game.runFrame(0, false);
        try std.testing.expect(client.sound_pending);
        // Quit with no HTTP confirmation.
    }
    try std.testing.expect(Vault.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, Vault.bytes[0..Vault.len], "OldToken") == null);
    {
        const game = try testSession(a, root);
        defer game.deinit(io);
        const client = try Achievements.loginToken(game.gpa, io, game.machine, .{ .username = "Other", .token = "OtherToken" });
        client.sync.enable(root, Vault.perform);
        game.attachAccount(client);
        try client.mock("r=login2",
            \\{"Success":true,"User":"Other","Token":"OtherToken","Score":0,"Messages":0}
        );
        client.sync.pump(io, true);
        try std.testing.expectEqual(0, client.sync.recovered.items.len);
    }
    {
        const game = try testSession(a, root);
        defer game.deinit(io);
        const client = try Achievements.loginToken(game.gpa, io, game.machine, .{ .username = "User", .token = "NewToken" });
        client.sync.enable(root, Vault.perform);
        game.attachAccount(client);
        try client.mock("r=login2",
            \\{"Success":true,"User":"User","Token":"NewToken","Score":0,"Messages":0}
        );
        client.sync.pump(io, true);
        try std.testing.expectEqual(1, client.sync.recovered.items.len);
        client.sync.recovered.items[0].earned -= 60;
        try client.recoverAward(0);
        const post = "r=awardachievement&u=User&t=NewToken&a=5501&h=0&m=42b6279e1c014d9366795490de956bb5&o=";
        try client.mock(post,
            \\{"Success":false,"Error":"Server unavailable"}
        );
        try std.testing.expectEqual(1, client.sync.recovered.items.len);
        try client.recoverAward(client.sync.retry_at);
        try client.mock(post,
            \\{"Success":false,"Error":"User already has this achievement awarded."}
        );
        try std.testing.expectEqual(0, client.sync.recovered.items.len);
        try std.testing.expect(!client.sound_pending);
        try client.mock("r=achievementsets", test_definitions);
    }
    try std.testing.expectEqual(0, Vault.len);
}
