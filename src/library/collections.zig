//! User-named sets of ROM and patch content fingerprints, stored with portable preferences.
const std = @import("std");
const Prefs = @import("../desktop/preferences.zig");
const Group = struct { name: []const u8, games: []const []const u8 };
const key = "library_collections";
pub const Request = struct {
    op: enum { list, create, add, remove, rename, delete },
    name: []const u8 = "",
    new_name: []const u8 = "",
    row: ?usize = null,
};

fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 160 or !std.unicode.utf8ValidateSlice(name)) return false;
    if (!std.mem.eql(u8, name, std.mem.trim(u8, name, " \t\r\n"))) return false;
    for (name) |c| if (std.ascii.isControl(c)) return false;
    return true;
}

pub fn apply(a: std.mem.Allocator, store: *Prefs, request: Request, hash: ?[]const u8) ![]const Group {
    try store.reload();
    const original = store.get(null, key);
    const groups = if (original) |text| try std.json.parseFromSliceLeaky([]Group, a, text, .{ .allocate = .alloc_always }) else &[_]Group{};
    if (request.op == .list) return groups;
    if (!validName(request.name)) return error.InvalidCollectionName;
    var list = try std.ArrayList(Group).initCapacity(a, groups.len + 1);
    try list.appendSlice(a, groups);
    var at: ?usize = null;
    for (groups, 0..) |group, i| {
        if (std.mem.eql(u8, group.name, request.name)) at = i;
        if (request.op == .rename and std.mem.eql(u8, group.name, request.new_name) and !std.mem.eql(u8, request.name, request.new_name)) return error.CollectionExists;
    }
    switch (request.op) {
        .list => unreachable,
        .create, .add, .remove => {
            const game = hash orelse return error.InvalidGame;
            if (game.len != 40) return error.InvalidGame;
            for (game) |c| if (!std.ascii.isHex(c)) return error.InvalidGame;
            if (request.op == .create) {
                if (at != null) return error.CollectionExists;
                at = list.items.len;
                try list.append(a, .{ .name = request.name, .games = &.{} });
            }
            const group = &list.items[at orelse return error.CollectionMissing];
            var games = try std.ArrayList([]const u8).initCapacity(a, group.games.len + 1);
            for (group.games) |member| {
                if (!std.mem.eql(u8, member, game)) try games.append(a, member);
            }
            if (request.op != .remove) try games.append(a, game);
            group.games = games.items;
        },
        .rename => {
            if (!validName(request.new_name)) return error.InvalidCollectionName;
            list.items[at orelse return error.CollectionMissing].name = request.new_name;
        },
        .delete => _ = list.orderedRemove(at orelse return error.CollectionMissing),
    }
    // INI treats # and ; as comments. JSON escapes keep arbitrary names round-trippable.
    const json = try std.json.Stringify.valueAlloc(a, list.items, .{});
    const hashes = try std.mem.replaceOwned(u8, a, json, "#", "\\u0023");
    const value = try std.mem.replaceOwned(u8, a, hashes, ";", "\\u003b");
    try store.save(&.{.{ .rom = null, .key = key, .value = value, .expected = .{ .value = original } }});
    return list.items;
}

test "custom collections keep independent fingerprint memberships and survive reopening" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    const path = try std.fs.path.join(a, &.{ dir, "zaza.ini" });
    var first: Prefs = .{ .io = io, .allocator = a, .path = path };
    var other = first;
    const rom = "a" ** 40;
    const patch = "b" ** 40;
    const name = "Done; #1 🎮";
    _ = try apply(a, &first, .{ .op = .create, .name = name }, rom);
    _ = try apply(a, &other, .{ .op = .create, .name = "Favorites" }, rom);
    try std.testing.expectError(error.CollectionExists, apply(a, &first, .{ .op = .create, .name = name }, patch));
    _ = try apply(a, &first, .{ .op = .add, .name = name }, patch);
    _ = try apply(a, &other, .{ .op = .add, .name = name }, patch);
    const saved = try apply(a, &first, .{ .op = .list }, null);
    try std.testing.expectEqual(2, saved.len);
    try std.testing.expectEqualStrings(name, saved[0].name);
    try std.testing.expectEqual(2, saved[0].games.len);
    _ = try apply(a, &other, .{ .op = .rename, .name = name, .new_name = "Finished" }, null);
    _ = try apply(a, &other, .{ .op = .remove, .name = "Finished" }, rom);
    const empty = try apply(a, &first, .{ .op = .remove, .name = "Finished" }, patch);
    try std.testing.expectEqual(0, empty[0].games.len);
    const kept = try apply(a, &first, .{ .op = .delete, .name = "Finished" }, null);
    try std.testing.expectEqual(1, kept.len);
    try std.testing.expectEqualStrings(rom, kept[0].games[0]);
    try std.testing.expectError(error.InvalidCollectionName, apply(a, &first, .{ .op = .create, .name = "   " }, patch));
    try std.testing.expectError(error.PreferencesChanged, first.save(&.{.{ .rom = null, .key = key, .value = null, .expected = .{ .value = null } }}));
}
