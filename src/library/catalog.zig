//! Immutable, versioned lookup snapshot shared by the library and cheat editor.
const std = @import("std");
const Cheats = @import("../cheats/cheats.zig");
const Catalog = @This();
const Allocator = std.mem.Allocator;
const Text = []const u8;
const Hack = struct { u32, Text, Text, Text, Text };
const Snapshot = struct {
    revision: u32,
    roms: std.json.ArrayHashMap([5]Text),
    hacks: []const Hack,
    aliases: std.json.ArrayHashMap(Text),
    bases: std.json.ArrayHashMap(Text),
    images: std.json.ArrayHashMap(Text),
    labels: std.json.ArrayHashMap([3]Text) = .{},
    cheats: std.json.ArrayHashMap([]const [3]Text),
};
data: std.json.Parsed(Snapshot),
pub var local_path: ?[:0]const u8 = null;

pub fn open(io: std.Io) !Catalog {
    if (local_path) |path| {
        const minimum = std.mem.readInt(u32, @embedFile("catalog.zcat")[5..9], .big);
        if (openUpdate(io, path, minimum)) |updated| return updated else |_| {}
    }
    return openBundled();
}

fn openBundled() !Catalog {
    return decode(@embedFile("catalog.zcat"));
}

fn openUpdate(io: std.Io, path: Text, minimum_revision: u32) !Catalog {
    const a = std.heap.page_allocator;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(32 * 1024 * 1024));
    defer a.free(bytes);
    const catalog = try decode(bytes);
    errdefer catalog.close();
    if (catalog.data.value.revision < minimum_revision) return error.IncompatibleCatalog;
    return catalog;
}

fn decode(bytes: Text) !Catalog {
    if (bytes.len < 41 or !std.mem.startsWith(u8, bytes, "ZCAT1")) return error.CatalogQuery;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes[41..], &digest, .{});
    if (!std.mem.eql(u8, bytes[9..41], &digest)) return error.CatalogQuery;
    const parsed = try std.json.parseFromSlice(Snapshot, std.heap.page_allocator, bytes[41..], .{ .allocate = .alloc_always });
    errdefer parsed.deinit();
    if (parsed.value.revision != std.mem.readInt(u32, bytes[5..9], .big)) return error.IncompatibleCatalog;
    return .{ .data = parsed };
}

pub fn close(self: Catalog) void {
    self.data.deinit();
}

pub const Media = struct { front: Text = "", back: Text = "", cart: Text = "", spine: Text = "", label: ?struct { contributor: Text, source: Text } = null };
pub const Rom = struct { title: Text, media: Media };
pub const HackBase = struct { title: Text, sha1: Text, revision: Text };

pub fn rom(self: Catalog, a: Allocator, sha1: Text) !?Rom {
    const row = self.data.value.roms.map.get(sha1) orelse return null;
    return .{ .title = try a.dupe(u8, row[0]), .media = .{
        .label = if (self.data.value.labels.map.get(sha1)) |credit| .{
            .contributor = try a.dupe(u8, credit[0]),
            .source = try a.dupe(u8, credit[1]),
        } else null,
        .front = try a.dupe(u8, row[1]),
        .back = try a.dupe(u8, row[2]),
        .cart = try a.dupe(u8, row[3]),
        .spine = try a.dupe(u8, row[4]),
    } };
}

pub fn screenshot(self: Catalog, a: Allocator, alias: Text) !?Text {
    return try a.dupe(u8, self.data.value.aliases.map.get(alias) orelse return null);
}

pub fn hackBase(self: Catalog, a: Allocator, id: u32, screenshot_file: ?Text) !?HackBase {
    for (self.data.value.hacks) |h| {
        if (id != 0) {
            if (h[0] != id) continue;
        } else if (!std.mem.eql(u8, h[3], screenshot_file orelse return null)) continue;
        var buf: [10]u8 = undefined;
        const key = try std.fmt.bufPrint(&buf, "{d}", .{h[0]});
        const sha = self.data.value.bases.map.get(key) orelse "";
        const revision = if (self.data.value.roms.map.get(sha)) |r| r[0] else "";
        return .{ .title = try a.dupe(u8, h[2]), .sha1 = try a.dupe(u8, sha), .revision = try a.dupe(u8, revision) };
    }
    return null;
}

pub fn labelBytes(self: Catalog, io: std.Io, a: Allocator, sha: Text) ![]u8 {
    const credit = self.data.value.labels.map.get(sha) orelse return error.MissingArt;
    const catalog_path = local_path orelse return error.MissingArt;
    const digest = credit[2];
    if (digest.len != 64) return error.BadArt;
    var expected: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&expected, digest) catch return error.BadArt;
    const filename = try std.fmt.allocPrint(a, "{s}.jpg", .{digest});
    defer a.free(filename);
    const path = try std.fs.path.join(a, &.{ std.fs.path.dirname(catalog_path) orelse ".", "labels", filename });
    defer a.free(path);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(8 * 1024 * 1024));
    errdefer a.free(bytes);
    var actual: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &actual, .{});
    if (!std.mem.eql(u8, &expected, &actual)) return error.BadArt;
    return bytes;
}

pub fn imageBytes(self: Catalog, a: Allocator, path: Text) ![]u8 {
    const encoded = self.data.value.images.map.get(path) orelse return error.MissingArt;
    const decoder = std.base64.standard.Decoder;
    const len = try decoder.calcSizeForSlice(encoded);
    if (len == 0 or len > @import("library_cover.zig").max_bytes) return error.BadArt;
    const bytes = try a.alloc(u8, len);
    errdefer a.free(bytes);
    try decoder.decode(bytes, encoded);
    return bytes;
}

pub fn writeHackList(self: Catalog, w: *std.Io.Writer) !void {
    try std.json.Stringify.value(self.data.value.hacks, .{}, w);
}

pub fn available(self: Catalog, a: Allocator, sha1: Text) ![]const Cheats.Entry {
    const rows = self.data.value.cheats.map.get(sha1) orelse return &.{};
    const entries = try a.alloc(Cheats.Entry, rows.len);
    for (entries, rows) |*entry, row| entry.* = .{
        .catalog_id = try a.dupe(u8, row[0]),
        .name = try a.dupe(u8, row[1]),
        .code = try a.dupe(u8, row[2]),
        .format = .codebreaker,
        .enabled = false,
    };
    return entries;
}

test "base picker resolves Spooky Mission by alias and honors manual catalog matches" {
    const catalog = try openBundled();
    defer catalog.close();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const image = (try catalog.screenshot(a, "spookymission12")).?;
    const hint = (try catalog.hackBase(a, 0, image)).?;
    try std.testing.expectEqualStrings("Metroid - Zero Mission (USA, Australia)", hint.revision);
    try std.testing.expectEqualStrings("5de8536afe1f0078ee6fe1089f890e8c7aa0a6e8", hint.sha1);
    const assigned = (try catalog.hackBase(a, 9373, image)).?;
    try std.testing.expectEqualStrings("Final Fantasy Tactics Advance", assigned.title);
    try std.testing.expectEqual(null, try catalog.hackBase(a, 0, null));
}

test "catalog serves the Maeson title PNG separately from the hack list" {
    const catalog = try openBundled();
    defer catalog.close();
    const allocator = std.testing.allocator;
    const png = try catalog.imageBytes(allocator, "titles/9373.png");
    defer allocator.free(png);
    try std.testing.expect(std.mem.startsWith(u8, png, "\x89PNG\r\n\x1a\n"));
    try std.testing.expectError(error.MissingArt, catalog.imageBytes(allocator, "titles/0.png"));
}

test "catalog resolves the exact revision and restores cheat selections alongside legacy custom codes" {
    const db = try open(std.testing.io);
    defer db.close();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sha1 = "f3ae088181bf583e55daf962a92bb46f4f1d07b7";
    try std.testing.expectEqualStrings("Pokemon - Emerald Version (USA, Europe)", (try db.rom(a, sha1)).?.title);
    const available_cheats = try db.available(a, sha1);
    try std.testing.expectEqual(2, available_cheats.len);
    try std.testing.expectEqual(0, (try db.available(a, "0" ** 40)).len);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/cheats.json", .{tmp.sub_path});
    const io = std.testing.io;
    const saved =
        \\[{"catalog_id":"emerald-en.safari-balls","enabled":true},{"name":"Custom","code":"32000000 0003","format":"codebreaker","enabled":true}]
    ;
    var set = try Cheats.restore(a, saved, .{ .crc = 0 }, available_cheats);
    defer set.deinit();
    try set.save(io, path);
    const data = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(2048));
    try std.testing.expect(std.mem.indexOf(u8, data, "3203A04C") == null);
    var reopened = try Cheats.open(a, io, path, .{ .crc = 0 }, available_cheats);
    defer reopened.deinit();
    try std.testing.expectEqual(3, reopened.entries.len);
    try std.testing.expectEqual(2, reopened.active.len);
    const machine = try a.create(@import("libzaza").Emulator);
    try machine.init(&([_]u8{0} ** 8), .{});
    Cheats.Operation.run(reopened.active, machine, 0, false);
    try std.testing.expectEqual(30, machine.machine.bus.ewram[0x3a04c]);
    try std.testing.expectEqual(3, machine.machine.bus.ewram[0]);
    try std.testing.expectEqual(0, machine.machine.bus.ewram[0x38c00]);
}

test "local catalog update accepts a compatible snapshot and rejects stale or invalid files" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrintSentinel(std.testing.allocator, ".zig-cache/tmp/{s}/catalog.zcat", .{tmp.sub_path}, 0);
    defer std.testing.allocator.free(path);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "catalog.zcat", .data = @embedFile("catalog.zcat") });
    const bundled = try openBundled();
    defer bundled.close();
    const revision = bundled.data.value.revision;
    const local = try openUpdate(std.testing.io, path, revision);
    defer local.close();
    try std.testing.expectEqual(revision, local.data.value.revision);
    try std.testing.expectError(error.IncompatibleCatalog, openUpdate(std.testing.io, path, revision + 1));
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "invalid.zcat", .data = "invalid" });
    const invalid = try std.fmt.allocPrintSentinel(std.testing.allocator, ".zig-cache/tmp/{s}/invalid.zcat", .{tmp.sub_path}, 0);
    defer std.testing.allocator.free(invalid);
    try std.testing.expectError(error.CatalogQuery, openUpdate(std.testing.io, invalid, revision));
}
