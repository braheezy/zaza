const std = @import("std");
const objc = @import("objc");
const Id = objc.objc.Id;
const send = objc.objc.msgSend;
const string = objc.foundation.String.stringWithUTF8String;
const AudioSettings = @import("audio_settings.zig");
const Settings = @This();

// Adding a field includes it in disk lookup, draft validation, inheritance and save.
pub const Field = enum { profile, scaling, filtering, volume, muted, muted_channels };
const Spec = struct { key: [:0]const u8, max: u8, initial: u8 = 0 };
const specs = std.enums.EnumFieldStruct(Field, Spec, null){
    .profile = .{ .key = "ZazaDisplayProfile", .max = 2 },
    .scaling = .{ .key = "ZazaFractionalScaling", .max = 1 },
    .filtering = .{ .key = "ZazaBicubic", .max = 1 },
    .volume = .{ .key = "ZazaVolume", .max = 100, .initial = 30 },
    .muted = .{ .key = "ZazaMuted", .max = 1 },
    .muted_channels = .{ .key = "ZazaMutedChannels", .max = 63 },
};
defaults: std.enums.EnumFieldStruct(Field, u8, null),
overrides: std.enums.EnumFieldStruct(Field, ?u8, null),

pub fn effective(self: Settings, comptime field: Field) u8 {
    return @field(self.overrides, @tagName(field)) orelse @field(self.defaults, @tagName(field));
}

pub fn storeEffective(self: Settings, comptime field: Field, rom: ?[32]u8, value: u8) void {
    store(field, if (@field(self.overrides, @tagName(field)) != null) rom else null, value);
}

pub const Launch = struct {
    volume: ?u8 = null,
    muted: ?bool = null,

    pub fn fromFlag(flag: ?u8) Launch {
        const v = flag orelse return .{};
        return .{ .volume = if (v == 0) 30 else v, .muted = v == 0 };
    }
};

pub fn playback(self: Settings, launch: Launch) AudioSettings {
    return .{ .volume = launch.volume orelse self.effective(.volume), .muted = launch.muted orelse (self.effective(.muted) != 0), .muted_channels = @intCast(self.effective(.muted_channels)) };
}

pub fn preferenceKey(base: [:0]const u8, rom: ?[32]u8, buf: *[96]u8) [:0]const u8 {
    return if (rom) |hash| std.fmt.bufPrintZ(buf, "{s}:{x}", .{ base, &hash }) catch unreachable else base;
}

fn preferences() *Id {
    return send(objc.objc.ExternClass("NSUserDefaults", Id, objc.foundation.ObjectInterface, &.{}).class(), "standardUserDefaults", *Id, .{});
}

fn read(comptime field: Field, rom: ?[32]u8) ?u8 {
    var buf: [96]u8 = undefined;
    const num = send(preferences(), "objectForKey:", ?*Id, .{string(preferenceKey(@field(specs, @tagName(field)).key, rom, &buf))}) orelse return null;
    if (!send(num, "isKindOfClass:", bool, .{objc.objc.ExternClass("NSNumber", Id, objc.foundation.ObjectInterface, &.{}).class()})) return null;
    const n = send(num, "integerValue", isize, .{});
    return if (n >= 0 and n <= @field(specs, @tagName(field)).max) @intCast(n) else null;
}

pub fn load(rom: ?[32]u8) Settings {
    var settings: Settings = undefined;
    inline for (std.enums.values(Field)) |field| {
        const name = @tagName(field);
        @field(settings.defaults, name) = read(field, null) orelse @field(specs, name).initial;
        @field(settings.overrides, name) = if (rom != null) read(field, rom) else null;
    }
    return settings;
}

pub fn store(comptime field: Field, rom: ?[32]u8, value: ?u8) void {
    var buf: [96]u8 = undefined;
    const name = string(preferenceKey(@field(specs, @tagName(field)).key, rom, &buf));
    if (value) |v| send(preferences(), "setInteger:forKey:", void, .{ @as(isize, v), name }) else send(preferences(), "removeObjectForKey:", void, .{name});
}

pub fn commit(before: Settings, after: Settings, rom: ?[32]u8, launch: *Launch) !void {
    inline for (std.enums.values(Field)) |field| {
        const name = @tagName(field);
        const max = @field(specs, name).max;
        if (@field(after.defaults, name) > max or (@field(after.overrides, name) orelse 0) > max) return error.InvalidSetting;
    }
    inline for (std.enums.values(Field)) |field| {
        const name = @tagName(field);
        const changed_default = @field(before.defaults, name) != @field(after.defaults, name);
        const changed_override = rom != null and @field(before.overrides, name) != @field(after.overrides, name);
        if (changed_default) store(field, null, @field(after.defaults, name));
        if (changed_override) store(field, rom, @field(after.overrides, name));
        if (changed_default or changed_override) switch (field) {
            .volume => launch.volume = null,
            .muted => launch.muted = null,
            else => {},
        };
    }
}
