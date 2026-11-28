//! Read-only library index. File paths stay local; only verified catalog titles select art.
const std = @import("std");
const Catalog = @import("catalog.zig");
const gba = @import("libzaza");
pub const Cache = @import("library_cache.zig");
const Archive = @import("library_archive.zig").Archive;
const Cover = @import("library_cover.zig");
const bps = @import("bps.zig");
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
pub const Media = struct { front: []const u8 = "", back: []const u8 = "", cart: []const u8 = "", spine: []const u8 = "" };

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
    var directory = try std.Io.Dir.cwd().openDir(io, folder, .{ .iterate = true });
    defer directory.close(io);
    const catalog = try Catalog.open();
    defer catalog.close();
    var walker = try directory.walkSelectively(arena);
    defer walker.deinit();
    const Group = struct { images: std.ArrayList(Cover.Source) = .empty, patches: usize = 0 };
    var groups: std.StringHashMapUnmanaged(Group) = .empty;
    var art: std.StringHashMapUnmanaged(Overrides) = .empty;
    var entries: std.ArrayList(Entry) = .empty;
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
        const stamp = Cache.Stamp.from(file.dir.statFile(io, file.basename, .{}) catch continue);
        if (std.ascii.eqlIgnoreCase(ext, ".rar") or std.ascii.eqlIgnoreCase(ext, ".zip")) {
            const full = try std.fs.path.join(arena, &.{ folder, file.path });
            var archive = Archive.open(arena, full) catch continue;
            defer archive.close();
            const first = entries.items.len;
            var images: std.ArrayList(Cover.Source) = .empty;
            var seen: std.StringHashMapUnmanaged(void) = .empty;
            while (!cancel.load(.acquire)) {
                const member = (archive.next() catch break) orelse break;
                if (Cover.mime(member.name) != null and member.size > 0 and member.size <= Cover.max_bytes) {
                    if (std.fs.path.basename(member.name)[0] != '.' and !std.mem.startsWith(u8, member.name, "__MACOSX/"))
                        try images.append(arena, .{ .path = full, .member = try arena.dupe(u8, member.name) });
                    continue;
                }
                const format = Format.from(member.name) orelse continue;
                const path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ file.path, member.name });
                if ((try seen.getOrPut(arena, path)).found_existing) continue;
                const entry = try entryFor(catalog, arena, io, path, format, stamp, cache, .{ .archive = .{ .reader = archive, .member = member } }) orelse continue;
                var archived = entry;
                archived.archive_path = try arena.dupe(u8, file.path);
                archived.member = try arena.dupe(u8, member.name);
                try entries.append(arena, archived);
            }
            for (entries.items[first..]) |*entry| {
                if (entry.kind == .patch) entry.cover_images = try Cover.ranked(arena, images.items, entry.member.?, false);
            }
        } else if (Cover.mime(file.basename) != null and stamp.size > 0 and stamp.size <= Cover.max_bytes) {
            const dir = std.fs.path.dirname(file.path) orelse "";
            const group = try groups.getOrPut(arena, try arena.dupe(u8, dir));
            if (!group.found_existing) group.value_ptr.* = .{};
            try group.value_ptr.images.append(arena, .{ .path = try std.fs.path.join(arena, &.{ folder, file.path }) });
        } else if (Format.from(file.basename)) |format| {
            if (try entryFor(catalog, arena, io, file.path, format, stamp, cache, .{ .file = .{ .dir = file.dir, .name = file.basename } })) |entry|
                try entries.append(arena, entry);
        }
    }
    for (entries.items) |entry| {
        if (entry.kind == .patch and entry.member == null) {
            if (groups.getPtr(std.fs.path.dirname(entry.path) orelse "")) |group| group.patches += 1;
        }
    }
    for (entries.items) |*entry| {
        if (entry.kind == .patch and entry.member == null) {
            if (groups.get(std.fs.path.dirname(entry.path) orelse "")) |group|
                entry.cover_images = try Cover.ranked(arena, group.images.items, entry.path, group.patches > 1);
        }
        if (art.get(entry.path)) |overrides| entry.overrides = overrides;
    }
    std.mem.sort(Entry, entries.items, {}, struct {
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

// CommonCrypto is part of macOS and uses the system's optimized SHA-1 even in debug builds.
extern "c" fn CC_SHA1(data: [*]const u8, len: u32, output: *[20]u8) [*]u8;

const ScanFile = union(enum) {
    file: struct { dir: std.Io.Dir, name: []const u8 },
    archive: struct { reader: Archive, member: Archive.Member },
};

fn entryFor(catalog: Catalog, arena: std.mem.Allocator, io: std.Io, path: []const u8, format: Format, stamp: Cache.Stamp, cache: ?*Cache, source: ScanFile) !?Entry {
    var hex: [40]u8 = undefined;
    var info: ?bps.Info = null;
    const cached = if (cache) |c| try c.lookup(path, stamp) else null;
    const hash = if (cached) |record| cached_hash: {
        info = record.source;
        break :cached_hash record.hash;
    } else identify: {
        const alloc = std.heap.page_allocator;
        const limit: usize = if (format == .gba) gba.max_rom_size else 64 * 1024 * 1024;
        const bytes = switch (source) {
            .file => |f| f.dir.readFileAlloc(io, f.name, alloc, .limited(limit)) catch return null,
            .archive => |a| a.reader.read(alloc, a.member, limit) catch return null,
        };
        defer alloc.free(bytes);
        const value = switch (format) {
            .gba => identifyRom(bytes, &hex),
            .bps, .ups => valid: {
                info = (if (format == .ups) @import("ups.zig").source(bytes) else bps.source(bytes)) catch break :valid "";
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
    var media: Media = .{};
    const cover = if (format == .gba) try catalog.title(arena, hash) else null;
    if (format == .gba) {
        if (catalogRow(@embedFile("gba_media.tsv"), hash)) |row| {
            var fields = std.mem.splitScalar(u8, row, '\t');
            media = .{ .front = fields.next().?, .back = fields.next().?, .cart = fields.next().?, .spine = fields.next().? };
        }
    }
    const owned = try arena.dupe(u8, path);
    return .{ .path = owned, .title = cover orelse std.fs.path.stem(owned), .cover = cover, .media = media, .content_hash = try arena.dupe(u8, hash), .screenshot = if (format != .gba) hackScreenshot(std.fs.path.stem(owned)) else null, .kind = if (format == .gba) .rom else .patch, .format = format, .source_info = info };
}

fn identifyRom(rom: []const u8, hex: *[40]u8) []const u8 {
    gba.validateRom(rom) catch return "";
    if (!hasHeader(rom) and rom[3] != 0xea) return "";
    return fingerprint(rom, hex);
}

pub fn fingerprint(rom: []const u8, hex: *[40]u8) []const u8 {
    var digest: [20]u8 = undefined;
    if (@import("builtin").os.tag == .macos) {
        _ = CC_SHA1(rom.ptr, @intCast(rom.len), &digest);
    } else std.crypto.hash.Sha1.hash(rom, &digest, .{});
    hex.* = std.fmt.bytesToHex(digest, .lower);
    return hex;
}

fn hackScreenshot(name: []const u8) ?[]const u8 {
    var key: [255]u8 = undefined;
    var len: usize = 0;
    for (name) |byte| {
        if (!std.ascii.isAlphanumeric(byte)) continue;
        if (len == key.len) return null;
        key[len] = std.ascii.toLower(byte);
        len += 1;
    }
    return catalogRow(@embedFile("gba_hack_screens.tsv"), key[0..len]);
}

// Search sorted TSV keys directly without allocating a map on each scan.
fn catalogRow(table: []const u8, key: []const u8) ?[]const u8 {
    var rows = std.mem.trimEnd(u8, table, "\n");
    while (rows.len != 0) {
        const mid = rows.len / 2;
        const start = if (std.mem.lastIndexOfScalar(u8, rows[0..mid], '\n')) |n| n + 1 else 0;
        const end = std.mem.indexOfScalarPos(u8, rows, mid, '\n') orelse rows.len;
        const row = rows[start..end];
        const separator = std.mem.indexOfScalar(u8, row, '\t').?;
        switch (std.mem.order(u8, row[0..separator], key)) {
            .eq => return row[separator + 1 ..],
            .lt => rows = rows[@min(end + 1, rows.len)..],
            .gt => rows = rows[0..start -| 1],
        }
    }
    return null;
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
        } else if (std.mem.eql(u8, std.fs.path.dirname(entry.path) orelse "", std.fs.path.dirname(patch.path) orelse "") and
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
    try std.testing.expectEqual(@as(?usize, 0), pairedBase(games, games[1], null));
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
    try std.testing.expectEqualStrings("1086screenshot1.png", hackScreenshot("Final Fantasy VI Advance - Font Facelift v0.5").?);
    try std.testing.expectEqual(null, hackScreenshot("Final Fantasy VI"));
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
