//! Global desktop playback preferences. Explicit launch flags only affect this run.
const objc = @import("objc");
const Id = objc.objc.Id;
const send = objc.objc.msgSend;
const string = objc.foundation.String.stringWithUTF8String;
const Settings = @This();

volume: u8 = 30,
muted: bool = false,
muted_channels: u6 = 0,

fn defaults() *Id {
    return send(objc.objc.ExternClass("NSUserDefaults", Id, objc.foundation.ObjectInterface, &.{}).class(), "standardUserDefaults", *Id, .{});
}

fn read(key: [:0]const u8, max: usize, fallback: usize) usize {
    const number = send(defaults(), "objectForKey:", ?*Id, .{string(key)}) orelse return fallback;
    if (!send(number, "isKindOfClass:", bool, .{objc.objc.ExternClass("NSNumber", Id, objc.foundation.ObjectInterface, &.{}).class()})) return fallback;
    const value = send(number, "unsignedIntegerValue", usize, .{});
    return if (value <= max) value else fallback;
}

pub fn load(launch_volume: ?u8) Settings {
    var result: Settings = .{ .volume = @intCast(read("ZazaVolume", 100, 30)), .muted = read("ZazaMuted", 1, 0) != 0, .muted_channels = @intCast(read("ZazaMutedChannels", 63, 0)) };
    if (launch_volume) |v| {
        result.volume = if (v == 0) 30 else v;
        result.muted = v == 0;
    }
    return result;
}

pub fn persistChanges(before: Settings, after: Settings) void {
    if (before.volume != after.volume) store("ZazaVolume", after.volume);
    if (before.muted != after.muted) store("ZazaMuted", @intFromBool(after.muted));
    if (before.muted_channels != after.muted_channels) store("ZazaMutedChannels", after.muted_channels);
}

fn store(key: [:0]const u8, value: isize) void {
    send(defaults(), "setInteger:forKey:", void, .{ value, string(key) });
}
