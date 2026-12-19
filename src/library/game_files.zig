//! The file index remembers external destinations and cartridge configurations across launches.
//! Save states and replay bundles remain authoritative on disk.
const Layout = @import("../desktop/profile_layout.zig").Layout;
const std = @import("std");
const zaza = @import("libzaza");
const State = @import("../state/state_file.zig");
const Source = @import("library_archive.zig").Source;
pub const Capture = enum { screenshot, movie };

pub const Location = struct {
    root: []const u8,
    image: [32]u8,

    pub fn rememberGame(self: Location, io: std.Io, source: []const u8, state: [32]u8, save: ?[]const u8, base: []const u8) !void {
        const image_hex = std.fmt.bytesToHex(self.image, .lower);
        const state_hex = std.fmt.bytesToHex(state, .lower);
        var games = [_]Inventory.Game{.{ .source = source, .image = &image_hex, .state = &state_hex, .save = save orelse "", .base = base }};
        try (Inventory{ .games = &games }).update(io, self.root);
    }

    pub fn rememberCapture(self: Location, io: std.Io, kind: Capture, path: []const u8) void {
        self.putCapture(io, kind, path) catch |err|
            std.log.warn("indexing exported file {s}: {s}", .{ path, @errorName(err) });
    }

    pub fn putCapture(self: Location, io: std.Io, kind: Capture, path: []const u8) !void {
        const hex = std.fmt.bytesToHex(self.image, .lower);
        var media = [_]Inventory.Media{.{ .image = &hex, .kind = kind, .path = path }};
        try (Inventory{ .media = &media }).update(io, self.root);
    }
};

pub const File = struct { replay_state: ?[]const u8 = null, kind: enum { save, state, screenshot, recording }, name: []const u8, path: []const u8 };
pub const Variant = struct {
    peripherals: ?std.EnumArray(zaza.Peripheral, bool) = null,
    detected_save: ?zaza.SaveMemory.Kind = null,
    hash: [32]u8,
    base: []const u8,
    files: std.ArrayList(File) = .empty,
    state_ids: std.ArrayList([]const u8) = .empty,

    fn add(self: *Variant, a: std.mem.Allocator, io: std.Io, file: File) !void {
        for (self.files.items) |other| {
            if (std.mem.eql(u8, other.path, file.path)) return;
        }
        const stat = std.Io.Dir.cwd().statFile(io, file.path, .{}) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return,
            else => return err,
        };
        if (stat.kind != .file) return;
        try self.files.append(a, .{
            .kind = file.kind,
            .replay_state = file.replay_state,
            .name = try a.dupe(u8, file.name),
            .path = try a.dupe(u8, file.path),
        });
    }

    fn configuration(self: *Variant, a: std.mem.Allocator, io: std.Io, root: []const u8, layout: Layout, state: []const u8, save: []const u8) !void {
        if (save.len != 0) try self.add(a, io, .{ .kind = .save, .name = std.fs.path.basename(save), .path = save });
        for (self.state_ids.items) |seen| if (std.mem.eql(u8, seen, state)) return;
        var id: [32]u8 = undefined;
        if (state.len != 64) return error.InvalidStateIdentity;
        _ = try std.fmt.hexToBytes(&id, state);
        try self.state_ids.append(a, try a.dupe(u8, state));
        const dir = try std.fs.path.join(a, &.{ root, layout.folder(.States), state });
        const store: State = .{ .identity = id, .directory = dir, .occupied = @splat(false) };
        for (State.names) |name| {
            try self.add(a, io, .{ .kind = .state, .name = name, .path = try std.fs.path.join(a, &.{ dir, name }) });
        }
        for (try @import("../state/named_states.zig").list(a, io, store)) |named| {
            try self.add(a, io, .{ .kind = .state, .name = named.name, .path = try std.fs.path.join(a, &.{ dir, named.dir, "game.state" }) });
        }
    }
};

fn variant(list: *std.ArrayList(Variant), a: std.mem.Allocator, hash: [32]u8, base: []const u8) !*Variant {
    for (list.items) |*v| if (std.mem.eql(u8, &v.hash, &hash)) return v;
    const v = try list.addOne(a);
    v.* = .{ .hash = hash, .base = try a.dupe(u8, base) };
    return v;
}

pub const Collection = struct {
    variants: []Variant,
    source_error: ?anyerror,
};

fn readImage(gpa: std.mem.Allocator, io: std.Io, base: Source, patch: ?Source, expected: []const u8) ![]u8 {
    const original = try base.read(io, gpa, zaza.max_rom_size);
    errdefer gpa.free(original);
    var fingerprint: [40]u8 = undefined;
    if (patch) |p| {
        const data = try p.read(io, gpa, 64 * 1024 * 1024);
        defer gpa.free(data);
        if (!std.mem.eql(u8, @import("library.zig").fingerprint(data, &fingerprint), expected))
            return error.LibraryFileChanged;
        const bytes = try @import("../desktop/last_session.zig").applyPatch(gpa, original, data);
        gpa.free(original);
        return bytes;
    }
    if (!std.mem.eql(u8, @import("library.zig").fingerprint(original, &fingerprint), expected))
        return error.LibraryFileChanged;
    return original;
}

pub fn collect(a: std.mem.Allocator, io: std.Io, root: []const u8, source_hash: []const u8, rom: ?Source, patch: ?Source) !Collection {
    return collectWithLayout(a, io, root, source_hash, rom, patch, .standard);
}

pub fn collectWithLayout(a: std.mem.Allocator, io: std.Io, root: []const u8, source_hash: []const u8, rom: ?Source, patch: ?Source, layout: Layout) !Collection {
    var variants: std.ArrayList(Variant) = .empty;
    const index = try Inventory.read(a, io, root);
    var source_error: ?anyerror = null;
    var default_hex: [64]u8 = undefined;
    const gpa = std.heap.page_allocator;
    const current = if (rom) |base| readImage(gpa, io, base, patch, source_hash) catch |err| failed: {
        source_error = err;
        break :failed null;
    } else null;
    if (current) |bytes| {
        defer gpa.free(bytes);
        var hash: [32]u8 = undefined;
        std.crypto.hash.Blake3.hash(bytes, &hash, .{});
        default_hex = std.fmt.bytesToHex(hash, .lower);
        const v = try variant(&variants, a, hash, rom.?.name());
        v.peripherals = comptime .initFill(false);
        for (std.meta.tags(zaza.Peripheral)) |device| v.peripherals.?.set(device, device.detected(bytes));
        v.detected_save = zaza.SaveMemory.Kind.detect(bytes);
        const default_save = try std.fmt.allocPrint(a, "{s}/{s}/{x}.sav", .{ root, layout.folder(.Saves), &hash });
        // An older replay can identify a different save chip than the ROM signature,
        // including EEPROM whose size was discovered while the game was running.
        for (std.enums.values(zaza.SaveMemory.Kind)) |kind| {
            const state = State.imageIdentity(bytes, zaza.bundled_bios, kind);
            try v.configuration(a, io, root, layout, &std.fmt.bytesToHex(state, .lower), default_save);
        }
    }
    var images: std.StringHashMapUnmanaged(void) = .empty;
    if (current != null) try images.put(a, &default_hex, {});
    for (index.games) |g| {
        if (std.mem.eql(u8, g.source, source_hash)) try images.put(a, g.image, {});
    }
    for (index.games) |g| {
        if (!images.contains(g.image)) continue;
        var hash: [32]u8 = undefined;
        if (g.image.len != 64) return error.InvalidCartridgeIdentity;
        _ = try std.fmt.hexToBytes(&hash, g.image);
        const v = try variant(&variants, a, hash, g.base);
        try v.configuration(a, io, root, layout, g.state, g.save);
    }
    for (variants.items) |*v| {
        const hex = std.fmt.bytesToHex(v.hash, .lower);
        for (index.media) |m| {
            if (!std.mem.eql(u8, m.image, &hex)) continue;
            try v.add(a, io, .{ .kind = if (m.kind == .movie) .recording else .screenshot, .name = std.fs.path.basename(m.path), .path = m.path });
        }
    }
    try findReplays(a, io, root, layout, variants.items);
    return .{ .variants = variants.items, .source_error = source_error };
}

fn findReplays(a: std.mem.Allocator, io: std.Io, root: []const u8, layout: Layout, variants: []Variant) !void {
    const recordings = try std.fs.path.join(a, &.{ root, layout.folder(.Recordings) });
    const dir = std.Io.Dir.cwd().openDir(io, recordings, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |item| {
        if (item.kind != .directory) continue;
        const bundle = dir.openDir(io, item.name, .{}) catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.AccessDenied => continue,
            else => return err,
        };
        defer bundle.close(io);
        for (variants) |*v| {
            for (v.state_ids.items) |id| {
                var buf: [80]u8 = undefined;
                const quick = try std.fmt.bufPrint(&buf, "{s}/Quick.state", .{id});
                bundle.access(io, quick, .{}) catch continue;
                const path = try std.fs.path.join(a, &.{ recordings, item.name, "recording.zaza-session" });
                try v.add(a, io, .{ .kind = .recording, .name = try std.fmt.allocPrint(a, "Input recording · {s}", .{item.name}), .path = path, .replay_state = if (@import("../desktop/shared_replay.zig").finished(io, path)) id else null });
                break;
            }
        }
    }
}

test "game details find existing states, saves and replays and keep exports with their game" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const bytes = "\xfe\xff\xff\xea" ** 2;
    try tmp.dir.writeFile(io, .{ .sub_path = "First.gba", .data = bytes });
    var first_hex: [40]u8 = undefined;
    const first_key = @import("library.zig").fingerprint(bytes, &first_hex);
    const base: Source = .{ .path = try std.fs.path.join(a, &.{ root, "First.gba" }) };
    const emu = try a.create(zaza.Emulator);
    try emu.init(bytes, .{});
    emu.saveMemory().kind = .sram;
    var store = try State.init(a, io, try std.fs.path.join(a, &.{ root, "States" }), emu, .sram);
    try store.save(a, io, 0, emu);
    try @import("../state/named_states.zig").create(a, io, store, emu, "Before battle");
    const bundle = try std.fs.path.join(a, &.{ root, "Recordings", "123" });
    var recording = try @import("../desktop/desktop_recording.zig").start(a, io, bundle, emu);
    defer recording.close(io);
    try recording.finish(io, emu);
    var hash: [32]u8 = undefined;
    std.crypto.hash.Blake3.hash(bytes, &hash, .{});
    try tmp.dir.createDirPath(io, "Saves");
    const default_save = try std.fmt.allocPrint(a, "Saves/{x}.sav", .{&hash});
    try tmp.dir.writeFile(io, .{ .sub_path = default_save, .data = "save" });
    const old = (try collect(a, io, root, first_key, base, null)).variants;
    try std.testing.expectEqual(1, old.len);
    try std.testing.expectEqual(4, old[0].files.items.len);
    try std.testing.expectEqualSlices(u8, &hash, &old[0].hash);

    const first: Location = .{ .root = root, .image = hash };
    const custom = try std.fs.path.join(a, &.{ root, "custom.sav" });
    try tmp.dir.writeFile(io, .{ .sub_path = "custom.sav", .data = "save" });
    try first.rememberGame(io, first_key, store.identity, custom, "First.gba");
    const export_path = try std.fs.path.join(a, &.{ root, "export.png" });
    const movie = try std.fs.path.join(a, &.{ root, "movie.mov" });
    try tmp.dir.writeFile(io, .{ .sub_path = "export.png", .data = "export" });
    try tmp.dir.writeFile(io, .{ .sub_path = "movie.mov", .data = "movie" });
    try first.putCapture(io, .screenshot, export_path);
    try first.putCapture(io, .movie, movie);
    const indexed = (try collect(a, io, root, first_key, base, null)).variants;
    try std.testing.expectEqual(7, indexed[0].files.items.len);

    const patch: Source = .{ .path = try std.fs.path.join(a, &.{ root, "hack.ips" }) };
    const patch_bytes = "PATCH\x00\x00\x00\x00\x01zEOF";
    var patch_hex: [40]u8 = undefined;
    const patch_key = @import("library.zig").fingerprint(patch_bytes, &patch_hex);
    try tmp.dir.writeFile(io, .{ .sub_path = "hack.ips", .data = patch_bytes });
    const patched = (try collect(a, io, root, patch_key, base, patch)).variants;
    try std.testing.expectEqual(1, patched.len);
    try std.testing.expectEqual(0, patched[0].files.items.len);
    const second: Location = .{ .root = root, .image = patched[0].hash };
    try second.rememberGame(io, patch_key, [_]u8{1} ** 32, null, "First.gba");
    try second.putCapture(io, .screenshot, export_path);
    try tmp.dir.deleteFile(io, "movie.mov");
    const remaining = (try collect(a, io, root, first_key, base, null)).variants;
    try std.testing.expectEqual(5, remaining[0].files.items.len);
    const remembered_patch = (try collect(a, io, root, patch_key, null, patch)).variants;
    try std.testing.expectEqual(1, remembered_patch.len);
    try std.testing.expectEqual(1, remembered_patch[0].files.items.len);
    try std.testing.expectEqual(.screenshot, remembered_patch[0].files.items[0].kind);
    try std.testing.expectEqualStrings(export_path, remembered_patch[0].files.items[0].path);
    try tmp.dir.writeFile(io, .{ .sub_path = "First.gba", .data = "different image" });
    const changed = try collect(a, io, root, first_key, base, null);
    try std.testing.expectEqual(error.LibraryFileChanged, changed.source_error.?);
    try std.testing.expectEqual(1, changed.variants.len);
    try std.testing.expectEqualSlices(u8, &hash, &changed.variants[0].hash);
}

pub const Inventory = struct {
    pub const Game = struct { source: []const u8, image: []const u8, state: []const u8, save: []const u8, base: []const u8 };
    pub const Media = struct { image: []const u8, kind: Capture, path: []const u8 };
    games: []Game = &.{},
    media: []Media = &.{},

    pub fn read(a: std.mem.Allocator, io: std.Io, root: []const u8) !Inventory {
        const path = try std.fs.path.join(a, &.{ root, filename });
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(max_bytes)) catch |err| switch (err) {
            error.FileNotFound => return .{},
            else => return err,
        };
        const stored = std.json.parseFromSliceLeaky(Stored, a, bytes, .{}) catch return error.GameFileIndexUnavailable;
        if (stored.version != 1) return error.GameFileIndexUnavailable;
        return .{ .games = stored.games, .media = stored.media };
    }

    const filename = "Game Files.json";
    const max_bytes = 32 * 1024 * 1024;
    const Stored = struct { version: u32, games: []Game, media: []Media };

    // Hold the lock on a separate inode while replacing the index. Readers see
    // a complete snapshot and other players always merge with the latest one.
    fn update(self: Inventory, io: std.Io, root: []const u8) !void {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const dir = try std.Io.Dir.cwd().createDirPathOpen(io, root, .{});
        defer dir.close(io);
        const lock = try dir.createFile(io, "Game Files.lock", .{ .truncate = false, .lock = .exclusive });
        defer lock.close(io);
        const old = try read(a, io, root);
        var games: std.ArrayList(Game) = .empty;
        var media: std.ArrayList(Media) = .empty;
        // Both incoming and existing snapshots are newest first. The first
        // occurrence wins when an export changes owner or a game is reopened.
        var seen_games: std.StringHashMapUnmanaged(void) = .empty;
        var seen_media: std.StringHashMapUnmanaged(void) = .empty;
        for ([_]Inventory{ self, old }) |inventory| {
            for (inventory.games) |g| {
                const key = try std.json.Stringify.valueAlloc(a, .{ g.source, g.image, g.state, g.save }, .{});
                if (!(try seen_games.getOrPut(a, key)).found_existing) try games.append(a, g);
            }
            for (inventory.media) |m| {
                if (!(try seen_media.getOrPut(a, m.path)).found_existing) try media.append(a, m);
            }
        }
        const bytes = try std.json.Stringify.valueAlloc(a, Stored{ .version = 1, .games = games.items, .media = media.items }, .{});
        if (bytes.len > max_bytes) return error.GameFileIndexTooLarge;
        var output = try dir.createFileAtomic(io, filename, .{ .replace = true });
        defer output.deinit(io);
        try output.file.writeStreamingAll(io, bytes);
        try output.file.sync(io);
        try output.replace(io);
    }

    pub fn merge(self: Inventory, a: std.mem.Allocator, io: std.Io, root: []const u8) !void {
        if (self.games.len == 0 and self.media.len == 0) return;
        const games = try a.dupe(Game, self.games);
        const media = try a.dupe(Media, self.media);
        for (games) |*g| {
            if (g.save.len != 0) g.save = try std.fs.path.join(a, &.{ root, g.save });
            g.base = std.fs.path.basename(g.base);
        }
        for (media) |*m| m.path = try std.fs.path.join(a, &.{ root, m.path });
        try (Inventory{ .games = games, .media = media }).update(io, root);
    }
};
