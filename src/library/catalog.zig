//! An immutable SQLite snapshot shared by the launcher and desktop cheat editor.
const std = @import("std");
const Cheats = @import("../cheats/cheats.zig");
const Catalog = @This();
const Database = opaque {};
const Statement = opaque {};
extern "c" fn sqlite3_open(name: [*:0]const u8, db: *?*Database) c_int;
extern "c" fn sqlite3_open_v2(name: [*:0]const u8, db: *?*Database, flags: c_int, vfs: ?[*:0]const u8) c_int;
extern "c" fn sqlite3_close(db: *Database) c_int;
extern "c" fn sqlite3_deserialize(db: *Database, schema: [*:0]const u8, data: [*]u8, size: i64, capacity: i64, flags: c_uint) c_int;
extern "c" fn sqlite3_prepare_v2(db: *Database, sql: [*:0]const u8, len: c_int, stmt: *?*Statement, tail: ?*anyopaque) c_int;
extern "c" fn sqlite3_bind_text(stmt: *Statement, index: c_int, data: [*]const u8, len: c_int, destructor: ?*anyopaque) c_int;
extern "c" fn sqlite3_step(stmt: *Statement) c_int;
extern "c" fn sqlite3_finalize(stmt: *Statement) c_int;
extern "c" fn sqlite3_column_int(stmt: *Statement, index: c_int) c_int;
extern "c" fn sqlite3_column_text(stmt: *Statement, index: c_int) ?[*:0]const u8;
extern "c" fn sqlite3_column_blob(stmt: *Statement, index: c_int) ?[*]const u8;
extern "c" fn sqlite3_column_bytes(stmt: *Statement, index: c_int) c_int;
const row = 100;
const done = 101;
db: *Database,

// Set once during desktop startup, before library workers are started.
pub var local_path: ?[:0]const u8 = null;

pub fn open() !Catalog {
    const bundled = try openBundled();
    errdefer bundled.close();
    const path = local_path orelse return bundled;
    if (openUpdate(path, try bundled.scalar("SELECT revision FROM release"))) |update| {
        bundled.close();
        return update;
    } else |_| return bundled;
}

fn openUpdate(path: [:0]const u8, minimum_revision: c_int) !Catalog {
    var handle: ?*Database = null;
    errdefer if (handle) |db| {
        _ = sqlite3_close(db);
    };
    if (sqlite3_open_v2(path.ptr, &handle, 1, null) != 0) return error.CatalogOpen;
    const candidate: Catalog = .{ .db = handle.? };
    if (try candidate.scalar("PRAGMA application_id") != 1514232385 or
        try candidate.scalar("PRAGMA user_version") != 5 or
        try candidate.scalar("SELECT revision FROM release") < minimum_revision) return error.IncompatibleCatalog;
    return candidate;
}

fn scalar(self: Catalog, sql: [:0]const u8) !c_int {
    const stmt = try self.query(sql, null);
    defer _ = sqlite3_finalize(stmt);
    if (sqlite3_step(stmt) != row) return error.CatalogQuery;
    const value = sqlite3_column_int(stmt, 0);
    if (sqlite3_step(stmt) != done) return error.CatalogQuery;
    return value;
}

fn openBundled() !Catalog {
    var db: ?*Database = null;
    const rc = sqlite3_open(":memory:", &db);
    errdefer if (db) |handle| {
        _ = sqlite3_close(handle);
    };
    if (rc != 0) return error.CatalogOpen;
    const data = @embedFile("catalog.sqlite");
    // SQLITE_DESERIALIZE_READONLY. SQLite borrows the embedded bytes until close.
    if (sqlite3_deserialize(db.?, "main", @constCast(data.ptr), data.len, data.len, 4) != 0) return error.CatalogOpen;
    return .{ .db = db.? };
}
pub fn close(self: Catalog) void {
    _ = sqlite3_close(self.db);
}

fn query(self: Catalog, sql: [:0]const u8, key: ?[]const u8) !*Statement {
    var stmt: ?*Statement = null;
    if (sqlite3_prepare_v2(self.db, sql.ptr, -1, &stmt, null) != 0) return error.CatalogQuery;
    errdefer _ = sqlite3_finalize(stmt.?);
    if (key) |value| {
        if (sqlite3_bind_text(stmt.?, 1, value.ptr, @intCast(value.len), null) != 0) return error.CatalogQuery;
    }
    return stmt.?;
}

fn column(stmt: *Statement, index: c_int) ![]const u8 {
    return std.mem.span(sqlite3_column_text(stmt, index) orelse return error.CatalogQuery);
}

pub const Media = struct { front: []const u8 = "", back: []const u8 = "", cart: []const u8 = "", spine: []const u8 = "" };
pub const Rom = struct { title: []const u8, media: Media };

pub fn rom(self: Catalog, arena: std.mem.Allocator, sha1: []const u8) !?Rom {
    const stmt = try self.query("SELECT title,front,back,cart,spine FROM rom WHERE sha1=?1", sha1);
    defer _ = sqlite3_finalize(stmt);
    return switch (sqlite3_step(stmt)) {
        row => .{ .title = try arena.dupe(u8, try column(stmt, 0)), .media = .{
            .front = try arena.dupe(u8, try column(stmt, 1)),
            .back = try arena.dupe(u8, try column(stmt, 2)),
            .cart = try arena.dupe(u8, try column(stmt, 3)),
            .spine = try arena.dupe(u8, try column(stmt, 4)),
        } },
        done => null,
        else => error.CatalogQuery,
    };
}

pub fn screenshot(self: Catalog, a: std.mem.Allocator, alias: []const u8) !?[]const u8 {
    const stmt = try self.query("SELECT screenshot FROM hack_alias JOIN hack ON hack.id=hack_id WHERE name=?1", alias);
    defer _ = sqlite3_finalize(stmt);
    return switch (sqlite3_step(stmt)) {
        row => try a.dupe(u8, try column(stmt, 0)),
        done => null,
        else => error.CatalogQuery,
    };
}

pub const HackBase = struct { title: []const u8, sha1: []const u8, revision: []const u8 };

pub fn hackBase(self: Catalog, arena: std.mem.Allocator, id: u32, screenshot_file: ?[]const u8) !?HackBase {
    const sql = "SELECT h.base_title,coalesce(h.base_sha1,''),coalesce(r.title,'') " ++
        "FROM hack h LEFT JOIN rom r ON r.sha1=h.base_sha1 WHERE ";
    var buf: [10]u8 = undefined;
    const stmt = if (id != 0)
        try self.query(sql ++ "h.id=?1", try std.fmt.bufPrint(&buf, "{d}", .{id}))
    else
        try self.query(sql ++ "h.screenshot=?1", screenshot_file orelse return null);
    defer _ = sqlite3_finalize(stmt);
    return switch (sqlite3_step(stmt)) {
        row => .{
            .title = try arena.dupe(u8, try column(stmt, 0)),
            .sha1 = try arena.dupe(u8, try column(stmt, 1)),
            .revision = try arena.dupe(u8, try column(stmt, 2)),
        },
        done => null,
        else => error.CatalogQuery,
    };
}

pub fn titlePng(self: Catalog, allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const stmt = try self.query("SELECT png FROM title_art WHERE path=?1", path);
    defer _ = sqlite3_finalize(stmt);
    switch (sqlite3_step(stmt)) {
        row => {
            const data = sqlite3_column_blob(stmt, 0) orelse return error.MissingArt;
            const len = std.math.cast(usize, sqlite3_column_bytes(stmt, 0)) orelse
                return error.CatalogQuery;
            if (len == 0 or len > @import("library_cover.zig").max_bytes) return error.BadArt;
            return allocator.dupe(u8, data[0..len]);
        },
        done => return error.MissingArt,
        else => return error.CatalogQuery,
    }
}

// The library uses the same records for automatic artwork and manual matches.
pub fn writeHackList(self: Catalog, w: *std.Io.Writer) !void {
    const stmt = try self.query(
        "SELECT id,title,base_title,screenshot,title_image FROM hack ORDER BY display_order",
        null,
    );
    defer _ = sqlite3_finalize(stmt);
    try w.writeByte('[');
    var first = true;
    while (true) switch (sqlite3_step(stmt)) {
        row => {
            if (!first) try w.writeByte(',');
            first = false;
            const id = sqlite3_column_int(stmt, 0);
            try std.json.Stringify.value(.{
                id,                  try column(stmt, 1), try column(stmt, 2), try column(stmt, 3),
                try column(stmt, 4),
            }, .{}, w);
        },
        done => break,
        else => return error.CatalogQuery,
    };
    try w.writeByte(']');
}

pub fn available(self: Catalog, a: std.mem.Allocator, sha1: []const u8) ![]const Cheats.Entry {
    const stmt = try self.query("SELECT id,name,master,code FROM cheat WHERE rom_sha1=?1 ORDER BY name,id", sha1);
    defer _ = sqlite3_finalize(stmt);
    var entries: std.ArrayList(Cheats.Entry) = .empty;
    while (true) switch (sqlite3_step(stmt)) {
        row => {
            const master = try column(stmt, 2);
            const code = try column(stmt, 3);
            try entries.append(a, .{ .catalog_id = try a.dupe(u8, try column(stmt, 0)), .name = try a.dupe(u8, try column(stmt, 1)), .code = if (master.len == 0) try a.dupe(u8, code) else try std.fmt.allocPrint(a, "{s}\n{s}", .{ master, code }), .format = .codebreaker, .enabled = false });
        },
        done => return entries.items,
        else => return error.CatalogQuery,
    };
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
    const png = try catalog.titlePng(allocator, "titles/9373.png");
    defer allocator.free(png);
    try std.testing.expect(std.mem.startsWith(u8, png, "\x89PNG\r\n\x1a\n"));
    try std.testing.expectError(error.MissingArt, catalog.titlePng(allocator, "titles/0.png"));
}

test "catalog resolves the exact revision and restores cheat selections alongside legacy custom codes" {
    const db = try open();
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
    var set = try Cheats.restore(a, saved, 0, available_cheats);
    defer set.deinit();
    try set.save(io, path);
    const data = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(2048));
    try std.testing.expect(std.mem.indexOf(u8, data, "3203A04C") == null);
    var reopened = try Cheats.open(a, io, path, 0, available_cheats);
    defer reopened.deinit();
    try std.testing.expectEqual(3, reopened.entries.len);
    try std.testing.expectEqual(2, reopened.active.len);
    const machine = try a.create(@import("libzaza").Emulator);
    try machine.init(&([_]u8{0} ** 8), .{});
    Cheats.Operation.run(reopened.active, machine, 0);
    try std.testing.expectEqual(30, machine.machine.bus.ewram[0x3a04c]);
    try std.testing.expectEqual(3, machine.machine.bus.ewram[0]);
    try std.testing.expectEqual(0, machine.machine.bus.ewram[0x38c00]);
}

test "local catalog update accepts a compatible snapshot and rejects stale or invalid files" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrintSentinel(std.testing.allocator, ".zig-cache/tmp/{s}/catalog.sqlite", .{tmp.sub_path}, 0);
    defer std.testing.allocator.free(path);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "catalog.sqlite", .data = @embedFile("catalog.sqlite") });
    const bundled = try openBundled();
    defer bundled.close();
    const revision = try bundled.scalar("SELECT revision FROM release");
    const local = try openUpdate(path, revision);
    defer local.close();
    try std.testing.expectEqual(revision, try local.scalar("SELECT revision FROM release"));
    try std.testing.expectError(error.IncompatibleCatalog, openUpdate(path, revision + 1));
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "invalid.sqlite", .data = "invalid" });
    const invalid = try std.fmt.allocPrintSentinel(std.testing.allocator, ".zig-cache/tmp/{s}/invalid.sqlite", .{tmp.sub_path}, 0);
    defer std.testing.allocator.free(invalid);
    try std.testing.expectError(error.CatalogQuery, openUpdate(invalid, revision));
}
