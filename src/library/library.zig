//! Read-only library index. File paths stay local; only verified catalog titles select art.
const std = @import("std");
const Catalog = @import("catalog.zig");
const gba = @import("libzaza");
pub const Cache = @import("library_cache.zig");
const Archive = @import("library_archive.zig").Archive;
const Cover = @import("library_cover.zig");
const bps = @import("../patches/bps.zig");
pub const Format = enum {
    gba,
    ips,
    bps,
    ups,
    xdelta,
    pub fn checksBase(format: Format) bool {
        return format == .ups or format == .bps;
    }

    fn from(name: []const u8) ?Format {
        const ext = std.fs.path.extension(name);
        if (ext.len == 0) return null;
        for (std.enums.values(Format)) |tag| if (std.ascii.eqlIgnoreCase(ext[1..], @tagName(tag))) return tag;
        return null;
    }
};
pub const Media = Catalog.Media;

pub const Face = enum { front, back, left, right, top, bottom, cart, label };
pub const Overrides = std.EnumArray(Face, ?[:0]const u8);

pub const Entry = struct {
    overrides: Overrides = Overrides.initFill(null),
    chosen_cover: ?usize = null,
    cover_images: []const Cover.Source = &.{},
    media: Media = .{},
    path: []const u8, // relative to the selected folder
    title: []const u8,
    kind: enum { rom, patch },
    cover: ?[]const u8 = null,
    content_hash: []const u8 = "",
    favorite: bool = false,
    last_played: i64 = 0,
    playtime_ms: u64 = 0,
    can_continue: bool = false,
    rhdn_id: u32 = 0,
    screenshot: ?[]const u8 = null,
    format: Format = .gba,
    source_info: ?bps.Info = null,
    archive_path: ?[]const u8 = null,
    member: ?[]const u8 = null,
    base_row: ?usize = null,

    pub fn setCover(entry: *Entry, name: ?[]const u8) void {
        entry.chosen_cover = null;
        const saved = name orelse return;
        for (entry.cover_images, 0..) |source, i| {
            if (std.mem.eql(u8, Cover.imageName(source), saved)) {
                entry.chosen_cover = i;
                return;
            }
        }
    }
};

pub fn scan(arena: std.mem.Allocator, io: std.Io, folder: []const u8, cancel: *std.atomic.Value(bool), cache: ?*Cache) ![]Entry {
    return scanProgressively(arena, io, folder, cancel, cache, null);
}

// A single worker writes immutable discovery snapshots. The UI copies at most one
// batch under the lock; later artwork and pairing updates use the finished index.
pub const Discoveries = struct {
    mutex: std.Io.Mutex = .init,
    rows: std.ArrayList(Entry) = .empty,

    fn publish(self: *Discoveries, arena: std.mem.Allocator, io: std.Io, entry: Entry) !void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        try self.rows.append(arena, entry);
    }

    pub fn copy(self: *Discoveries, io: std.Io, start: usize, out: []Entry) usize {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const count = @min(self.rows.items.len - start, out.len);
        @memcpy(out[0..count], self.rows.items[start..][0..count]);
        return count;
    }
};

pub fn scanProgressively(arena: std.mem.Allocator, io: std.Io, folder: []const u8, cancel: *std.atomic.Value(bool), cache: ?*Cache, discoveries: ?*Discoveries) ![]Entry {
    var directory = try std.Io.Dir.cwd().openDir(io, folder, .{ .iterate = true });
    defer directory.close(io);
    const catalog = try Catalog.open(io);
    defer catalog.close();
    var walker = try directory.walkSelectively(arena);
    defer walker.deinit();
    const Group = struct { images: std.ArrayList(Cover.Source) = .empty, patches: usize = 0 };
    var groups: std.StringHashMapUnmanaged(Group) = .empty;
    var art: std.StringHashMapUnmanaged(Overrides) = .empty;
    var entries: std.ArrayList(Entry) = .empty;
    var scratch = ScanBuffer{ .cancel = cancel };
    defer scratch.storage.deinit(std.heap.page_allocator);
    while (!cancel.load(.acquire)) {
        const file = (walker.next(io) catch |err| switch (err) {
            error.AccessDenied => continue,
            else => return err,
        }) orelse break;
        if (file.basename[0] == '.') continue;
        if (file.kind == .directory) {
            if (std.mem.endsWith(u8, file.basename, ".art")) {
                const owner = file.path[0 .. file.path.len - ".art".len];
                if (Format.from(owner) != null) {
                    const overrides = readOverrides(arena, io, folder, file) catch |err| switch (err) {
                        error.AccessDenied, error.FileNotFound => continue,
                        else => return err,
                    };
                    try art.put(arena, try arena.dupe(u8, owner), overrides);
                    continue;
                }
            }
            walker.enter(io, file) catch |err| switch (err) {
                error.AccessDenied, error.FileNotFound => continue,
                else => return err,
            };
            continue;
        }
        if (file.kind != .file or !std.unicode.utf8ValidateSlice(file.path)) continue;
        const ext = std.fs.path.extension(file.basename);
        const is_archive = std.ascii.eqlIgnoreCase(ext, ".rar") or std.ascii.eqlIgnoreCase(ext, ".zip") or std.ascii.eqlIgnoreCase(ext, ".7z");
        if (!is_archive and Format.from(file.basename) == null and Cover.mime(file.basename) == null) continue;
        const stamp = Cache.Stamp.from(file.dir.statFile(io, file.basename, .{}) catch continue);
        if (is_archive) {
            const full = try std.fs.path.join(arena, &.{ folder, file.path });
            const cached = if (cache) |c| try c.lookup(file.path, stamp) else null;
            const members = if (cached) |record| record.members else null;
            var archive: ?Archive = if (members == null) Archive.open(io, full) catch continue else null;
            defer if (archive) |reader| reader.close();
            var inventory: std.ArrayList(Archive.Member) = .empty;
            var cacheable = cache != null and members == null;
            var release_art: ?[]const u8 = null;
            var checked_release = false;
            var position: usize = 0;
            const first = entries.items.len;
            var images: std.ArrayList(Cover.Source) = .empty;
            var seen: std.StringHashMapUnmanaged(void) = .empty;
            while (!cancel.load(.acquire)) {
                const member = if (members) |list| cached_member: {
                    if (position == list.len) break;
                    position += 1;
                    break :cached_member list[position - 1];
                } else (archive.?.next() catch {
                    cacheable = false;
                    break;
                }) orelse break;
                if (member.name.len == 0) continue;
                if (Cover.mime(member.name) != null and member.size > 0 and member.size <= Cover.max_bytes) {
                    if (!std.mem.startsWith(u8, std.fs.path.basename(member.name), ".") and !std.mem.startsWith(u8, member.name, "__MACOSX/")) {
                        const name = try arena.dupe(u8, member.name);
                        try images.append(arena, .{ .path = full, .member = name });
                        if (cacheable) try inventory.append(arena, .{ .name = name, .size = member.size });
                    }
                    continue;
                }
                const format = Format.from(member.name) orelse continue;
                const path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ file.path, member.name });
                if ((try seen.getOrPut(arena, path)).found_existing) continue;
                const before = if (cache) |c| c.current.items.len else 0;
                const found = try entryFor(catalog, arena, io, &scratch, path, format, stamp, cache, if (archive) |reader| .{ .archive = .{ .reader = reader, .member = member } } else .cached);
                if (cacheable) {
                    if (cache.?.current.items.len == before) cacheable = false else try inventory.append(arena, .{ .name = path[file.path.len + 1 ..], .size = member.size });
                }
                const entry = found orelse continue;
                var archived = entry;
                if (archived.kind == .patch and archived.screenshot == null) {
                    if (!checked_release) {
                        release_art = try hackScreenshot(catalog, arena, std.fs.path.stem(file.basename));
                        checked_release = true;
                    }
                    archived.screenshot = release_art;
                }
                archived.archive_path = try arena.dupe(u8, file.path);
                archived.member = try arena.dupe(u8, member.name);
                try entries.append(arena, archived);
                if (discoveries) |stream| try stream.publish(arena, io, archived);
            }
            if (cacheable and !cancel.load(.acquire)) try cache.?.current.append(arena, .{
                .path = try arena.dupe(u8, file.path),
                .stamp = stamp,
                .hash = "",
                .members = inventory.items,
            });
            for (entries.items[first..]) |*entry| {
                if (entry.kind == .patch) entry.cover_images = try Cover.ranked(arena, images.items, entry.member.?, false);
            }
        } else if (Cover.mime(file.basename) != null and stamp.size > 0 and stamp.size <= Cover.max_bytes) {
            const dir = std.fs.path.dirname(file.path) orelse "";
            const group = try groups.getOrPut(arena, try arena.dupe(u8, dir));
            if (!group.found_existing) group.value_ptr.* = .{};
            try group.value_ptr.images.append(arena, .{ .path = try std.fs.path.join(arena, &.{ folder, file.path }) });
        } else if (Format.from(file.basename)) |format| {
            if (try entryFor(catalog, arena, io, &scratch, file.path, format, stamp, cache, .{ .file = .{ .dir = file.dir, .name = file.basename } })) |entry| {
                try entries.append(arena, entry);
                if (discoveries) |stream| try stream.publish(arena, io, entry);
            }
        }
    }
    if (cancel.load(.acquire)) {
        if (cache) |c| c.checkpoint(io) catch |err| std.log.warn("saving partial library index: {s}", .{@errorName(err)});
        return error.Canceled;
    }
    var archived_patches: std.StringHashMapUnmanaged(*const Entry) = .empty;
    for (entries.items) |*entry| {
        if (entry.kind == .patch and entry.member != null) try archived_patches.put(arena, entry.content_hash, entry);
        if (entry.kind == .patch and entry.member == null) {
            if (groups.getPtr(std.fs.path.dirname(entry.path) orelse "")) |group| group.patches += 1;
        }
    }
    for (entries.items) |*entry| {
        if (entry.kind == .patch and entry.member == null) {
            if (groups.get(std.fs.path.dirname(entry.path) orelse "")) |group|
                entry.cover_images = try Cover.ranked(arena, group.images.items, entry.path, group.patches > 1);
            if (archived_patches.get(entry.content_hash)) |original| {
                if (entry.screenshot == null) entry.screenshot = original.screenshot;
                if (entry.cover_images.len == 0) entry.cover_images = original.cover_images;
            }
        }
        if (art.get(entry.path)) |overrides| entry.overrides = overrides;
    }
    if (discoveries == null) std.mem.sort(Entry, entries.items, {}, struct {
        fn less(_: void, a: Entry, b: Entry) bool {
            const order = std.ascii.orderIgnoreCase(a.title, b.title);
            return if (order == .eq) std.mem.lessThan(u8, a.path, b.path) else order == .lt;
        }
    }.less);
    if (!cancel.load(.acquire)) {
        if (cache) |c| c.save(io) catch |err| std.log.warn("saving library index: {s}", .{@errorName(err)});
    }
    return entries.items;
}

fn readOverrides(arena: std.mem.Allocator, io: std.Io, folder: []const u8, entry: std.Io.Dir.Walker.Entry) !Overrides {
    var overrides = Overrides.initFill(null);
    const dir = try entry.dir.openDir(io, entry.basename, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |file| {
        if (file.kind != .file) continue;
        const face = std.meta.stringToEnum(Face, std.fs.path.stem(file.name)) orelse continue;
        const ext = std.fs.path.extension(file.name);
        if (!std.mem.eql(u8, ext, ".png") and !std.mem.eql(u8, ext, ".jpg") and !std.mem.eql(u8, ext, ".jpeg")) continue;
        // Prefer PNG, then JPG, then JPEG, independent of directory iteration order.
        if (overrides.get(face)) |previous| {
            if (std.mem.order(u8, std.fs.path.extension(previous), ext) != .lt) continue;
        }
        overrides.set(face, try std.fmt.allocPrintSentinel(arena, "{s}/{s}/{s}", .{ folder, entry.path, file.name }, 0));
    }
    return overrides;
}

const ScanFile = union(enum) {
    cached,
    file: struct { dir: std.Io.Dir, name: []const u8 },
    archive: struct { reader: Archive, member: Archive.Member },
};

// Keep at most one cartridge payload resident across the whole scan. Both digests
// use the same bytes, and closing the shelf interrupts reads between chunks.
const ScanBuffer = struct {
    storage: std.ArrayList(u8) = .empty,
    cancel: *std.atomic.Value(bool),

    fn read(self: *ScanBuffer, io: std.Io, source: ScanFile, file_size: u64, limit: usize) ![]const u8 {
        const size = switch (source) {
            .cached => return error.MissingRecord,
            .file => file_size,
            .archive => |a| a.member.size,
        };
        if (size > limit) return error.StreamTooLong;
        try self.storage.ensureTotalCapacityPrecise(std.heap.page_allocator, @intCast(size));
        const bytes = self.storage.allocatedSlice()[0..@intCast(size)];
        switch (source) {
            .cached => unreachable,
            .archive => |a| try a.reader.readInto(bytes, self.cancel),
            .file => |f| {
                const file = try f.dir.openFile(io, f.name, .{});
                defer file.close(io);
                var pos: usize = 0;
                while (pos < bytes.len) {
                    if (self.cancel.load(.acquire)) return error.Canceled;
                    const chunk = bytes[pos..][0..@min(bytes.len - pos, 256 * 1024)];
                    const n = try file.readPositional(io, &.{chunk}, pos);
                    if (n == 0) return error.ShortRead;
                    pos += n;
                }
            },
        }
        return bytes;
    }
};

fn entryFor(catalog: Catalog, arena: std.mem.Allocator, io: std.Io, scratch: *ScanBuffer, path: []const u8, format: Format, stamp: Cache.Stamp, cache: ?*Cache, source: ScanFile) !?Entry {
    var hex: [40]u8 = undefined;
    var info: ?bps.Info = null;
    const cached = if (cache) |c| try c.lookup(path, stamp) else null;
    const hash = if (cached) |record| cached_hash: {
        info = record.source;
        break :cached_hash record.hash;
    } else identify: {
        const limit: usize = if (format == .gba) gba.max_rom_size else 64 * 1024 * 1024;
        const bytes = scratch.read(io, source, stamp.size, limit) catch return null;
        const value = switch (format) {
            .gba => identifyRom(bytes, &hex),
            .bps, .ups => valid: {
                info = (if (format == .ups) @import("../patches/ups.zig").source(bytes) else bps.source(bytes)) catch break :valid "";
                break :valid fingerprint(bytes, &hex);
            },
            .ips => if (std.mem.startsWith(u8, bytes, "PATCH")) fingerprint(bytes, &hex) else "",
            .xdelta => if (std.mem.startsWith(u8, bytes, "\xd6\xc3\xc4\x00")) fingerprint(bytes, &hex) else "",
        };
        if (format == .gba and value.len != 0) info = .{ .size = bytes.len, .crc32 = std.hash.Crc32.hash(bytes) };
        if (cache) |c| try c.remember(path, stamp, value, info);
        break :identify value;
    };
    if (hash.len == 0) return null;
    const metadata = if (format == .gba) try catalog.rom(arena, hash) else null;
    const cover = if (metadata) |m| m.title else null;
    const media: Media = if (metadata) |m| m.media else .{};
    const owned = try arena.dupe(u8, path);
    return .{ .path = owned, .title = cover orelse std.fs.path.stem(owned), .cover = cover, .media = media, .content_hash = try arena.dupe(u8, hash), .screenshot = if (format != .gba) try hackScreenshot(catalog, arena, std.fs.path.stem(owned)) else null, .kind = if (format == .gba) .rom else .patch, .format = format, .source_info = info };
}

fn identifyRom(rom: []const u8, hex: *[40]u8) []const u8 {
    gba.validateRom(rom) catch return "";
    if (!hasHeader(rom) and rom[3] != 0xea) return "";
    return fingerprint(rom, hex);
}

pub fn extractPatch(a: std.mem.Allocator, io: std.Io, folder: []const u8, entry: Entry) !Entry {
    const archive = entry.archive_path orelse return error.InvalidPatch;
    const source: Cover.Source = .{ .path = try std.fs.path.join(a, &.{ folder, archive }), .member = entry.member orelse return error.InvalidPatch };
    if (entry.kind != .patch or Format.from(source.name()) == null) return error.InvalidPatch;
    const hash = entry.content_hash;
    const bytes = try source.read(io, a, 64 * 1024 * 1024);
    var hex: [40]u8 = undefined;
    if (!std.mem.eql(u8, hash, fingerprint(bytes, &hex))) return error.PatchChanged;
    const directory = try std.fmt.allocPrint(a, "{s}.patches/{s}", .{ archive, hash });
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, try std.fs.path.join(a, &.{ folder, directory }));
    const relative = try std.fs.path.join(a, &.{ directory, source.name() });
    const path = try std.fs.path.join(a, &.{ folder, relative });
    var output = try cwd.createFileAtomic(io, path, .{ .replace = false });
    defer output.deinit(io);
    try output.file.writeStreamingAll(io, bytes);
    output.link(io) catch |err| switch (err) {
        error.PathAlreadyExists => {
            const old = try cwd.readFileAlloc(io, path, a, .limited(bytes.len + 1));
            if (!std.mem.eql(u8, old, bytes)) return error.DestinationOccupied;
        },
        else => return err,
    };
    var loose = entry;
    loose.path = relative;
    loose.archive_path = null;
    loose.member = null;
    return loose;
}

pub fn fingerprint(rom: []const u8, hex: *[40]u8) []const u8 {
    var digest: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(rom, &digest, .{});
    hex.* = std.fmt.bytesToHex(digest, .lower);
    return hex;
}

fn hackScreenshot(catalog: Catalog, arena: std.mem.Allocator, name: []const u8) !?[]const u8 {
    var key: [255]u8 = undefined;
    var len: usize = 0;
    for (name) |byte| {
        if (!std.ascii.isAlphanumeric(byte)) continue;
        if (len == key.len) return null;
        key[len] = std.ascii.toLower(byte);
        len += 1;
    }
    return catalog.screenshot(arena, key[0..len]);
}

fn hasHeader(rom: []const u8) bool {
    if (rom.len < 0xc0 or rom[0xb2] != 0x96) return false;
    var checksum: u8 = 0 -% @as(u8, 0x19);
    for (rom[0xa0..0xbd]) |byte| checksum -%= byte;
    return checksum == rom[0xbd];
}

// The path breaks ties between identical copies. A different revision at that path never matches.
pub fn baseByFingerprint(entries: []const Entry, saved: []const u8) ?usize {
    const split = std.mem.indexOfScalar(u8, saved, '\n') orelse return null;
    if (split != 40) return null;
    var first: ?usize = null;
    for (entries, 0..) |entry, i| {
        if (entry.kind != .rom or !std.mem.eql(u8, entry.content_hash, saved[0..split])) continue;
        if (std.mem.eql(u8, entry.path, saved[split + 1 ..])) return i;
        if (first == null) first = i;
    }
    return first;
}

pub fn pairedBase(entries: []const Entry, patch: Entry, saved: ?[]const u8) ?usize {
    for (entries, 0..) |entry, i| {
        if (entry.kind != .rom) continue;
        if (patch.format.checksBase()) {
            if (patch.source_info != null and std.meta.eql(patch.source_info, entry.source_info)) return i;
            continue;
        }
        if (saved) |path| {
            if (std.mem.eql(u8, entry.path, path)) return i;
        } else if (patch.rhdn_id == 0 and patch.screenshot == null and
            std.mem.eql(u8, std.fs.path.dirname(entry.path) orelse "", std.fs.path.dirname(patch.path) orelse "") and
            std.mem.eql(u8, std.fs.path.stem(entry.path), std.fs.path.stem(patch.path))) return i;
    }
    return null;
}

test "library scans nested cartridges, ignores unrelated files, and pairs IPS hacks" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    try tmp.dir.createDir(io, "Translations", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "Game.GBA", .data = "\xfe\xff\xff\xea" ** 2 });
    try tmp.dir.writeFile(io, .{ .sub_path = "Game.IPS", .data = "PATCHEOF" });
    try tmp.dir.writeFile(io, .{ .sub_path = "Translations/Hack.ips", .data = "PATCHEOF" });
    try tmp.dir.writeFile(io, .{ .sub_path = "Fake.gba", .data = "not a cartridge" });
    try tmp.dir.writeFile(io, .{ .sub_path = "Empty.gba", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "Fake.ips", .data = "bogus" });
    var cancel = std.atomic.Value(bool).init(false);
    const games = try scan(a, io, try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path}), &cancel, null);
    try std.testing.expectEqual(3, games.len);
    try std.testing.expectEqual(.rom, games[0].kind);
    try std.testing.expectEqualStrings("06dcdbae455e4d179130db01f2c667ffa7679a0f", games[0].content_hash);
    try std.testing.expectEqualStrings("8927c50687e31267810c772483bfb66f43b582a1", games[1].content_hash);
    try std.testing.expectEqual(@as(?usize, 0), pairedBase(games, games[1], null));
    var catalog_patch = games[1];
    catalog_patch.screenshot = "3900screenshot1.png";
    try std.testing.expectEqual(null, pairedBase(games, catalog_patch, null));
    try std.testing.expectEqual(null, pairedBase(games, games[2], null));
    try std.testing.expectEqual(@as(?usize, 0), pairedBase(games, games[2], "Game.GBA"));
    try std.testing.expectEqual(null, pairedBase(games, games[2], "missing.gba"));
}

test "library disk cache reuses unchanged ROMs and reconciles modified, added and removed games" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const folder = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const root = try std.fs.path.join(a, &.{ folder, ".cache" });
    const rom = "\xfe\xff\xff\xea" ** 2;
    try tmp.dir.writeFile(io, .{ .sub_path = "one.gba", .data = rom });
    try tmp.dir.writeFile(io, .{ .sub_path = "two.gba", .data = rom });
    var cancel = std.atomic.Value(bool).init(false);
    var cold = try Cache.open(a, io, root, folder);
    try std.testing.expectEqual(2, (try scan(a, io, folder, &cancel, &cold)).len);
    var warm = try Cache.open(a, io, root, folder);
    try std.testing.expectEqual(2, (try scan(a, io, folder, &cancel, &warm)).len);
    try std.testing.expectEqual(2, warm.hits);
    try tmp.dir.writeFile(io, .{ .sub_path = "one.gba", .data = "invalid!" });
    try tmp.dir.deleteFile(io, "two.gba");
    try tmp.dir.writeFile(io, .{ .sub_path = "three.gba", .data = rom });
    var changed = try Cache.open(a, io, root, folder);
    const games = try scan(a, io, folder, &cancel, &changed);
    try std.testing.expectEqual(1, games.len);
    try std.testing.expectEqualStrings("three.gba", games[0].path);
    try std.testing.expectEqual(0, changed.hits);
    const updated = try Cache.open(a, io, root, folder);
    try std.testing.expect(!updated.old.contains("two.gba"));
    try std.testing.expectEqualStrings("", updated.old.get("one.gba").?.hash);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = cold.path, .data = "partial" });
    var repaired = try Cache.open(a, io, root, folder);
    try std.testing.expectEqual(1, (try scan(a, io, folder, &cancel, &repaired)).len);
    try std.testing.expectEqual(0, repaired.hits);
}

test "library matches archived hack screenshots by exact normalized release title" {
    const db = try Catalog.open(std.testing.io);
    defer db.close();
    const a = std.testing.allocator;
    const match = (try hackScreenshot(db, a, "Final Fantasy VI Advance - Font Facelift v0.5")).?;
    defer a.free(match);
    try std.testing.expectEqualStrings("1086screenshot1.png", match);
    try std.testing.expectEqual(null, try hackScreenshot(db, a, "Final Fantasy VI"));
}

test "library preserves the chosen base revision after moving and prefers the selected identical copy" {
    const hash = "0123456789abcdef0123456789abcdef01234567";
    const entries = [_]Entry{
        .{ .path = "old.gba", .title = "Other revision", .kind = .rom, .content_hash = "f" ** 40 },
        .{ .path = "moved/game.gba", .title = "Base", .kind = .rom, .content_hash = hash },
        .{ .path = "copy.gba", .title = "Base", .kind = .rom, .content_hash = hash },
    };
    try std.testing.expectEqual(@as(?usize, 1), baseByFingerprint(&entries, hash ++ "\nold.gba"));
    try std.testing.expectEqual(@as(?usize, 2), baseByFingerprint(&entries, hash ++ "\ncopy.gba"));
    try std.testing.expectEqual(null, baseByFingerprint(entries[0..1], hash ++ "\nold.gba"));
}

test "library discovers and applies nested archive hacks on cold and cached scans" {
    try checkPatchArchive("Hack.RAR", @embedFile("testdata/hack.rar"));
    try checkPatchArchive("Hack.7Z", @embedFile("testdata/hack.7z"));
    try checkPatchArchive("Hack.ZIP", @embedFile("testdata/hack.zip"));
}

fn checkPatchArchive(filename: []const u8, fixture: []const u8) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = filename, .data = fixture });
    const folder = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const cache_root = try std.fs.path.join(a, &.{ folder, ".cache" });
    var cancel = std.atomic.Value(bool).init(false);
    for (0..2) |pass| {
        var cache = try Cache.open(a, io, cache_root, folder);
        const entries = try scan(a, io, folder, &cancel, &cache);
        try std.testing.expectEqual(1, entries.len);
        const hack = entries[0];
        try std.testing.expectEqual(.ips, hack.format);
        try std.testing.expectEqualStrings("Release/Hack.ips", hack.member.?);
        try std.testing.expectEqual(1, hack.cover_images.len);
        const art = try hack.cover_images[0].read(io, a, Cover.max_bytes);
        try std.testing.expect(std.mem.startsWith(u8, art, "\x89PNG"));
        const patch: Cover.Source = .{ .path = try std.fs.path.join(a, &.{ folder, hack.archive_path.? }), .member = hack.member };
        const image = try @import("../patches/ips.zig").apply(a, "\xfe\xff\xff\xea" ** 2, try patch.read(io, a, 1024));
        try std.testing.expectEqual(@as(u8, 42), image[0]);
        if (pass == 1) {
            try std.testing.expect(cache.hits > 0);
            const extracted = try extractPatch(a, io, folder, hack);
            const repeated = try extractPatch(a, io, folder, hack);
            try std.testing.expectEqualStrings(extracted.path, repeated.path);
            try std.testing.expect(extracted.member == null and extracted.archive_path == null);
            const updated = try scan(a, io, folder, &cancel, null);
            try std.testing.expectEqual(2, updated.len);
            const loose = if (updated[0].member == null) updated[0] else updated[1];
            try std.testing.expectEqualStrings(loose.path, extracted.path);
            try std.testing.expect(loose.member == null);
            try std.testing.expectEqualStrings(hack.content_hash, loose.content_hash);
            try std.testing.expectEqual(1, loose.cover_images.len);
        }
    }
}
