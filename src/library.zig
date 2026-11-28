//! Read-only library index. File paths stay local; only verified catalog titles select art.
const std = @import("std");
const gba = @import("libzaza");
pub const Cache = @import("library_cache.zig");
pub const Media = struct { front: []const u8 = "", back: []const u8 = "", cart: []const u8 = "", spine: []const u8 = "" };

pub const Face = enum { front, back, left, right, top, bottom, cart };
pub const Overrides = std.EnumArray(Face, ?[:0]const u8);

pub const Entry = struct {
    overrides: Overrides = Overrides.initFill(null),
    media: Media = .{},
    path: []const u8, // relative to the selected folder
    title: []const u8,
    kind: enum { rom, patch },
    cover: ?[]const u8 = null,
    content_hash: []const u8 = "",
    rhdn_id: u32 = 0,
    screenshot: ?[]const u8 = null,
    base_row: ?usize = null,
};

pub fn scan(arena: std.mem.Allocator, io: std.Io, folder: []const u8, cancel: *std.atomic.Value(bool), cache: ?*Cache) ![]Entry {
    var directory = try std.Io.Dir.cwd().openDir(io, folder, .{ .iterate = true });
    defer directory.close(io);
    var walker = try directory.walkSelectively(arena);
    defer walker.deinit();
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
                const owner_ext = std.fs.path.extension(owner);
                if (std.ascii.eqlIgnoreCase(owner_ext, ".gba") or std.ascii.eqlIgnoreCase(owner_ext, ".ips")) {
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
        const is_patch = std.ascii.eqlIgnoreCase(ext, ".ips");
        if (!is_patch and !std.ascii.eqlIgnoreCase(ext, ".gba")) continue;
        var media: Media = .{};
        var cover: ?[]const u8 = null;
        const stat = file.dir.statFile(io, file.basename, .{}) catch continue;
        const stamp = Cache.Stamp.from(stat);
        const cached = if (cache) |c| try c.lookup(file.path, stamp) else null;
        var hex: [40]u8 = undefined;
        const hash = cached orelse identify: {
            const limit: usize = if (is_patch) 64 * 1024 * 1024 else gba.max_rom_size;
            const bytes = file.dir.readFileAlloc(io, file.basename, std.heap.page_allocator, .limited(limit)) catch continue;
            defer std.heap.page_allocator.free(bytes);
            const value = if (is_patch) patch: {
                if (!std.mem.startsWith(u8, bytes, "PATCH")) break :patch "";
                break :patch fingerprint(bytes, &hex);
            } else identifyRom(bytes, &hex);
            if (cache) |c| try c.remember(file.path, stamp, value);
            break :identify value;
        };
        if (hash.len == 0) continue;
        if (!is_patch) {
            cover = catalogRow(@embedFile("gba_titles.tsv"), hash);
            if (catalogRow(@embedFile("gba_media.tsv"), hash)) |row| {
                var fields = std.mem.splitScalar(u8, row, '\t');
                media = .{ .front = fields.next().?, .back = fields.next().?, .cart = fields.next().?, .spine = fields.next().? };
            }
        }
        const path = try arena.dupe(u8, file.path);
        try entries.append(arena, .{
            .path = path,
            .title = cover orelse std.fs.path.stem(path),
            .cover = cover,
            .content_hash = try arena.dupe(u8, hash),
            .screenshot = if (is_patch) hackScreenshot(std.fs.path.stem(file.basename)) else null,
            .media = media,
            .kind = if (is_patch) .patch else .rom,
        });
    }
    for (entries.items) |*entry| {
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

fn identifyRom(rom: []const u8, hex: *[40]u8) []const u8 {
    gba.validateRom(rom) catch return "";
    if (!hasHeader(rom) and rom[3] != 0xea) return "";
    return fingerprint(rom, hex);
}

fn fingerprint(rom: []const u8, hex: *[40]u8) []const u8 {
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
