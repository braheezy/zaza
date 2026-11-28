//! An immutable SQLite snapshot shared by the launcher and desktop cheat editor.
const std = @import("std");
const Cheats = @import("cheats.zig");
const Catalog = @This();
const Database = opaque {};
const Statement = opaque {};
extern "c" fn sqlite3_open(name: [*:0]const u8, db: *?*Database) c_int;
extern "c" fn sqlite3_close(db: *Database) c_int;
extern "c" fn sqlite3_deserialize(db: *Database, schema: [*:0]const u8, data: [*]u8, size: i64, capacity: i64, flags: c_uint) c_int;
extern "c" fn sqlite3_prepare_v2(db: *Database, sql: [*:0]const u8, len: c_int, stmt: *?*Statement, tail: ?*anyopaque) c_int;
extern "c" fn sqlite3_bind_text(stmt: *Statement, index: c_int, data: [*]const u8, len: c_int, destructor: ?*anyopaque) c_int;
extern "c" fn sqlite3_step(stmt: *Statement) c_int;
extern "c" fn sqlite3_finalize(stmt: *Statement) c_int;
extern "c" fn sqlite3_column_text(stmt: *Statement, index: c_int) ?[*:0]const u8;
const row = 100;
const done = 101;
db: *Database,

pub fn open() !Catalog {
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

fn query(self: Catalog, sql: [:0]const u8, sha1: []const u8) !*Statement {
    var stmt: ?*Statement = null;
    if (sqlite3_prepare_v2(self.db, sql.ptr, -1, &stmt, null) != 0) return error.CatalogQuery;
    errdefer _ = sqlite3_finalize(stmt.?);
    if (sqlite3_bind_text(stmt.?, 1, sha1.ptr, @intCast(sha1.len), null) != 0) return error.CatalogQuery;
    return stmt.?;
}

fn column(stmt: *Statement, index: c_int) ![]const u8 {
    return std.mem.span(sqlite3_column_text(stmt, index) orelse return error.CatalogQuery);
}

pub fn title(self: Catalog, a: std.mem.Allocator, sha1: []const u8) !?[]const u8 {
    const stmt = try self.query("SELECT title FROM rom WHERE sha1=?1", sha1);
    defer _ = sqlite3_finalize(stmt);
    return switch (sqlite3_step(stmt)) {
        row => try a.dupe(u8, try column(stmt, 0)),
        done => null,
        else => error.CatalogQuery,
    };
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

test "catalog resolves the exact revision and restores cheat selections alongside legacy custom codes" {
    const db = try open();
    defer db.close();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sha1 = "f3ae088181bf583e55daf962a92bb46f4f1d07b7";
    try std.testing.expectEqualStrings("Pokemon - Emerald Version (USA, Europe)", (try db.title(a, sha1)).?);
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
