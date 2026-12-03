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
