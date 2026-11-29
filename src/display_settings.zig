const std = @import("std");
const objc = @import("objc");
const Id = objc.objc.Id;
const send = objc.objc.msgSend;
const string = objc.foundation.String.stringWithUTF8String;
const AudioSettings = @import("audio_settings.zig");
const Settings = @This();

// Field order also defines the rows in the settings panel.
pub const Field = enum(usize) { profile, scaling, filtering };
const keys = [_][:0]const u8{ "ZazaDisplayProfile", "ZazaFractionalScaling", "ZazaBicubic" };
defaults: [3]u2,
overrides: [3]?u2,

pub fn effective(self: Settings, field: Field) u2 {
    const i = @intFromEnum(field);
    return self.overrides[i] orelse self.defaults[i];
}

fn key(field: Field, rom: ?[32]u8, buf: *[96]u8) [:0]const u8 {
    const base = keys[@intFromEnum(field)];
    return if (rom) |hash| std.fmt.bufPrintZ(buf, "{s}:{x}", .{ base, &hash }) catch unreachable else base;
}

fn preferences() *Id {
    return send(objc.objc.ExternClass("NSUserDefaults", Id, objc.foundation.ObjectInterface, &.{}).class(), "standardUserDefaults", *Id, .{});
}

fn read(field: Field, rom: ?[32]u8) ?u2 {
    var buf: [96]u8 = undefined;
    const num = send(preferences(), "objectForKey:", ?*Id, .{string(key(field, rom, &buf))}) orelse return null;
    if (!send(num, "isKindOfClass:", bool, .{objc.objc.ExternClass("NSNumber", Id, objc.foundation.ObjectInterface, &.{}).class()})) return null;
    const n = send(num, "integerValue", isize, .{});
    return if (n >= 0 and n <= maximum(field)) @intCast(n) else null;
}

fn maximum(field: Field) u2 {
    return if (field == .profile) 2 else 1;
}

pub fn load(rom: ?[32]u8) Settings {
    var settings: Settings = undefined;
    for (std.enums.values(Field), 0..) |field, i| {
        settings.defaults[i] = read(field, null) orelse 0;
        settings.overrides[i] = if (rom != null) read(field, rom) else null;
    }
    return settings;
}

pub fn store(field: Field, rom: ?[32]u8, value: ?u2) void {
    var buf: [96]u8 = undefined;
    const name = string(key(field, rom, &buf));
    if (value) |v| send(preferences(), "setInteger:forKey:", void, .{ @as(isize, v), name }) else send(preferences(), "removeObjectForKey:", void, .{name});
}

pub fn edit(a: std.mem.Allocator, rom: ?[32]u8, title: ?[]const u8, audio: ?AudioSettings, context: anytype, comptime configure_keyboard: fn (@TypeOf(context)) void) !?AudioSettings {
    const before = load(rom);
    var html: std.Io.Writer.Allocating = .init(a);
    defer html.deinit();
    try html.writer.writeAll(@embedFile("display_settings.html") ++ "<textarea hidden id='initial'>");
    const json = try std.json.Stringify.valueAlloc(a, .{ .settings = before, .game = title, .audio = audio }, .{});
    defer a.free(json);
    try @import("library_page.zig").escaped(&html.writer, json);
    try html.writer.writeAll("</textarea><script>" ++ @embedFile("display_settings.js") ++ "</script>\x00");
    const reply = try @import("web_dialog.zig").runWithAction(a, "Settings", .{ .width = 520, .height = 404 }, @ptrCast(html.written().ptr), "settings:", context, configure_keyboard) orelse return null;
    defer a.free(reply);
    const parsed = try std.json.parseFromSlice(struct { settings: Settings, audio: ?AudioSettings }, a, reply, .{});
    defer parsed.deinit();
    if (parsed.value.audio) |sound| {
        if (sound.volume > 100) return error.InvalidVolume;
    }
    const after = parsed.value.settings;
    for (std.enums.values(Field), 0..) |field, i| {
        if (after.defaults[i] > maximum(field) or (after.overrides[i] orelse 0) > maximum(field)) return error.InvalidDisplaySetting;
    }
    for (std.enums.values(Field), 0..) |field, i| {
        if (before.defaults[i] != after.defaults[i]) store(field, null, after.defaults[i]);
        if (rom != null and before.overrides[i] != after.overrides[i]) store(field, rom, after.overrides[i]);
    }
    return parsed.value.audio;
}
