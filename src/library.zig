//! Read-only library index. File paths stay local; only verified catalog titles select art.
const std = @import("std");
const gba = @import("libzaza");
pub const Media = struct { front: []const u8 = "", back: []const u8 = "", cart: []const u8 = "", spine: []const u8 = "" };

pub const Entry = struct {
    media: Media = .{},
    path: []const u8, // relative to the selected folder
    title: []const u8,
    kind: enum { rom, patch },
    cover: ?[]const u8 = null,
    base_title: ?[]const u8 = null,
};

pub fn scan(arena: std.mem.Allocator, io: std.Io, folder: []const u8, cancel: *std.atomic.Value(bool)) ![]Entry {
    var directory = try std.Io.Dir.cwd().openDir(io, folder, .{ .iterate = true });
    defer directory.close(io);
    var walker = try directory.walkSelectively(arena);
    defer walker.deinit();
    var catalog: std.StringHashMapUnmanaged([]const u8) = .empty;
    var lines = std.mem.tokenizeScalar(u8, @embedFile("gba_titles.tsv"), '\n');
    while (lines.next()) |line| try catalog.put(arena, line[0..40], line[41..]);
    var media_index: std.StringHashMapUnmanaged(Media) = .empty;
    var media_lines = std.mem.tokenizeScalar(u8, @embedFile("gba_media.tsv"), '\n');
    while (media_lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, '\t');
        const hash = fields.next().?;
        try media_index.put(arena, hash, .{ .front = fields.next().?, .back = fields.next().?, .cart = fields.next().?, .spine = fields.next().? });
    }
    var entries: std.ArrayList(Entry) = .empty;
    while (!cancel.load(.acquire)) {
        const file = (walker.next(io) catch |err| switch (err) {
            error.AccessDenied => continue,
            else => return err,
        }) orelse break;
        if (file.basename[0] == '.') continue;
        if (file.kind == .directory) {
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
        if (is_patch) {
            var header: [5]u8 = undefined;
            const head = file.dir.readFile(io, file.basename, &header) catch continue;
            if (!std.mem.eql(u8, head, "PATCH")) continue;
        } else {
            const rom = file.dir.readFileAlloc(io, file.basename, std.heap.page_allocator, .limited(gba.max_rom_size)) catch continue;
            defer std.heap.page_allocator.free(rom);
            gba.validateRom(rom) catch continue;
            // Retail images carry the fixed header byte and complement. Headerless
            // development images commonly start with an unconditional ARM branch.
            if (!hasHeader(rom) and rom[3] != 0xea) continue;
            var digest: [20]u8 = undefined;
            std.crypto.hash.Sha1.hash(rom, &digest, .{});
            const hash = std.fmt.bytesToHex(digest, .lower);
            cover = catalog.get(&hash);
            media = media_index.get(&hash) orelse .{};
        }
        const path = try arena.dupe(u8, file.path);
        try entries.append(arena, .{
            .path = path,
            .title = cover orelse std.fs.path.stem(path),
            .cover = cover,
            .media = media,
            .kind = if (is_patch) .patch else .rom,
        });
    }
    std.mem.sort(Entry, entries.items, {}, struct {
        fn less(_: void, a: Entry, b: Entry) bool {
            const order = std.ascii.orderIgnoreCase(a.title, b.title);
            return if (order == .eq) std.mem.lessThan(u8, a.path, b.path) else order == .lt;
        }
    }.less);
    return entries.items;
}

fn hasHeader(rom: []const u8) bool {
    if (rom.len < 0xc0 or rom[0xb2] != 0x96) return false;
    var checksum: u8 = 0 -% @as(u8, 0x19);
    for (rom[0xa0..0xbd]) |byte| checksum -%= byte;
    return checksum == rom[0xbd];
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
    const games = try scan(a, io, try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path}), &cancel);
    try std.testing.expectEqual(3, games.len);
    try std.testing.expectEqual(.rom, games[0].kind);
    try std.testing.expectEqual(@as(?usize, 0), pairedBase(games, games[1], null));
    try std.testing.expectEqual(null, pairedBase(games, games[2], null));
    try std.testing.expectEqual(@as(?usize, 0), pairedBase(games, games[2], "Game.GBA"));
    try std.testing.expectEqual(null, pairedBase(games, games[2], "missing.gba"));
}
