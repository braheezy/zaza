//! Collection metadata follows the content of a ROM or patch across folders and archives.
const std = @import("std");
const objc = @import("objc");
const Id = objc.objc.Id;
const send = objc.objc.msgSend;
const string = objc.foundation.String.stringWithUTF8String;

fn defaults() *Id {
    const Defaults = objc.objc.ExternClass("NSUserDefaults", Id, objc.foundation.ObjectInterface, &.{});
    return send(Defaults.class(), "standardUserDefaults", *Id, .{});
}

fn key(comptime prefix: []const u8, hash: []const u8) *objc.foundation.String {
    std.debug.assert(hash.len == 40);
    var buffer: [prefix.len + 41]u8 = undefined;
    return string(std.fmt.bufPrintZ(&buffer, prefix ++ "{s}", .{hash}) catch unreachable);
}

pub fn load(entry: *@import("library.zig").Entry) void {
    const prefs = defaults();
    entry.favorite = send(prefs, "boolForKey:", bool, .{key("ZazaFavorite:", entry.content_hash)});
    entry.last_played = send(prefs, "integerForKey:", isize, .{key("ZazaPlayed:", entry.content_hash)});
}

pub fn setFavorite(hash: []const u8, value: bool) void {
    const favorite = key("ZazaFavorite:", hash);
    if (value) {
        send(defaults(), "setBool:forKey:", void, .{ true, favorite });
    } else {
        send(defaults(), "removeObjectForKey:", void, .{favorite});
    }
}

pub fn recordLaunch(io: std.Io, hash: *const [40]u8) void {
    const time: isize = @intCast(@divFloor(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_ms));
    send(defaults(), "setInteger:forKey:", void, .{ time, key("ZazaPlayed:", hash) });
}

const Preference = @import("../desktop/portable_backup.zig").Preference;
const fields = .{
    .{ "ZazaFavorite:", .favorite }, .{ "ZazaPlayed:", .played },
    .{ "ZazaRHDN:", .rhdn },         .{ "ZazaCover:", .cover },
    .{ "ZazaPatchBase:", .base },
};

pub fn snapshot(a: std.mem.Allocator) ![]Preference {
    const prefs = defaults();
    const dictionary = send(prefs, "dictionaryRepresentation", *Id, .{});
    const keys = send(dictionary, "keyEnumerator", *Id, .{});
    var rows: std.ArrayList(Preference) = .empty;
    keys_loop: while (send(keys, "nextObject", ?*Id, .{})) |ns_key| {
        const name = std.mem.span(send(ns_key, "UTF8String", [*:0]const u8, .{}));
        inline for (fields) |field| {
            if (name.len == field[0].len + 40 and std.mem.startsWith(u8, name, field[0])) {
                const hash = name[field[0].len..];
                for (hash) |c| {
                    if (!std.ascii.isHex(c)) break;
                } else {
                    var row: Preference = .{ .game = try a.dupe(u8, hash), .kind = field[1] };
                    switch (field[1]) {
                        .cover, .base => {
                            const value = send(prefs, "stringForKey:", ?*Id, .{ns_key}) orelse continue :keys_loop;
                            row.text = try a.dupe(u8, std.mem.span(send(value, "UTF8String", [*:0]const u8, .{})));
                        },
                        else => row.number = send(prefs, "integerForKey:", isize, .{ns_key}),
                    }
                    try rows.append(a, row);
                }
            }
        }
    }
    return rows.items;
}

pub fn restore(rows: []const Preference) void {
    const prefs = defaults();
    for (rows) |row| {
        inline for (fields) |field| {
            if (row.kind == field[1]) {
                const name = key(field[0], row.game);
                switch (field[1]) {
                    .cover, .base => {
                        var buf: [8193]u8 = undefined;
                        const value = std.fmt.bufPrintZ(&buf, "{s}", .{row.text}) catch unreachable;
                        send(prefs, "setObject:forKey:", void, .{ string(value), name });
                    },
                    else => send(prefs, "setInteger:forKey:", void, .{ @as(isize, @intCast(row.number)), name }),
                }
            }
        }
    }
}
