const std = @import("std");
const objc = @import("objc");
const Config = @import("../desktop_config.zig");
const Button = @import("libzaza").input.Button;
const Key = Config.Key;
const Id = objc.objc.Id;
const send = objc.objc.msgSend;
const string = objc.foundation.String.stringWithUTF8String;
const preference = "ZazaKeyboardBindings";
const buttons = std.meta.tags(Button);

pub const Bindings = struct {
    keys: std.EnumArray(Button, Key) = .init(.{
        .a = .x,
        .b = .z,
        .l = .a,
        .r = .s,
        .start = .enter,
        .select = .left_shift,
        .up = .up,
        .down = .down,
        .left = .left,
        .right = .right,
    }),

    pub fn button(self: Bindings, key: Key) ?Button {
        for (buttons) |tag| if (self.keys.get(tag) == key) return tag;
        return null;
    }

    pub fn encode(self: Bindings, buf: *[512]u8) [:0]const u8 {
        var w = std.Io.Writer.fixed(buf);
        for (buttons, 0..) |tag, i| {
            if (i != 0) w.writeByte(',') catch unreachable;
            w.writeAll(@tagName(self.keys.get(tag))) catch unreachable;
        }
        w.writeByte(0) catch unreachable;
        return buf[0 .. w.end - 1 :0];
    }

    pub fn decode(value: []const u8) !Bindings {
        var tokens = std.mem.splitScalar(u8, value, ',');
        var result: Bindings = .{};
        var seen = std.EnumSet(Key).initEmpty();
        for (buttons) |tag| {
            const key = std.meta.stringToEnum(Key, tokens.next() orelse return error.InvalidBindings) orelse return error.InvalidBindings;
            if (key == .unknown or seen.contains(key)) return error.InvalidBindings;
            result.keys.set(tag, key);
            seen.insert(key);
        }
        if (tokens.next() != null) return error.InvalidBindings;
        return result;
    }
};

fn class(comptime name: []const u8) *objc.objc.Class {
    return objc.objc.ExternClass(name, Id, objc.foundation.ObjectInterface, &.{}).class();
}

fn defaults() *Id {
    return send(class("NSUserDefaults"), "standardUserDefaults", *Id, .{});
}

pub fn load(rom: ?[32]u8) ?Bindings {
    var buf: [96]u8 = undefined;
    const key = @import("../scoped_settings.zig").preferenceKey(preference, rom, &buf);
    const value = send(defaults(), "stringForKey:", ?*Id, .{string(key)}) orelse return null;
    return Bindings.decode(std.mem.span(send(value, "UTF8String", [*:0]const u8, .{}))) catch null;
}

pub fn effective(rom: ?[32]u8) Bindings {
    if (rom != null) if (load(rom)) |local| return local;
    return load(null) orelse .{};
}

pub fn store(rom: ?[32]u8, layout: ?Bindings) void {
    var buf: [96]u8 = undefined;
    const name = string(@import("../scoped_settings.zig").preferenceKey(preference, rom, &buf));
    if (layout) |bindings| {
        var encoded: [512]u8 = undefined;
        send(defaults(), "setObject:forKey:", void, .{ string(bindings.encode(&encoded)), name });
    } else send(defaults(), "removeObjectForKey:", void, .{name});
}

pub fn edit(current: Bindings, config: *const Config, nested: bool) !?Bindings {
    var html: std.Io.Writer.Allocating = .init(std.heap.page_allocator);
    defer html.deinit();
    try html.writer.writeAll(@embedFile("keyboard.html"));
    const original: Bindings = .{};
    for (buttons) |tag| {
        try html.writer.print("<button class='control {s}' data-name='{s}' data-key='{s}' data-default='{s}'></button>", .{
            @tagName(tag), @tagName(tag), @tagName(current.keys.get(tag)), @tagName(original.keys.get(tag)),
        });
    }
    try html.writer.writeAll("</div><script>const reserved = new Set([");
    for (std.enums.values(Key)) |key| {
        if (config.action(key, .{}) != null) try html.writer.print("'{s}',", .{@tagName(key)});
    }
    try html.writer.writeAll("]);\n");
    if (nested) try html.writer.writeAll("document.querySelector('#save').textContent='Done';\n");
    try html.writer.writeAll("" ++ @embedFile("keyboard.js") ++ "</script>\x00");
    const allocator = std.heap.page_allocator;
    const value = try @import("web_dialog.zig").run(allocator, "Configure Keyboard", .{ .width = 660, .height = 370 }, @ptrCast(html.written().ptr), "save:") orelse return null;
    defer allocator.free(value);
    return try Bindings.decode(value);
}
