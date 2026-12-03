//! Saved controller layouts and live physical input for the Settings editor.
const std = @import("std");
const objc = @import("objc");
const Gamepad = @import("../gamepad.zig");
const Layout = Gamepad.Layout;
const Id = objc.objc.Id;
const send = objc.objc.msgSend;
const string = objc.foundation.String.stringWithUTF8String;

fn defaults() *Id {
    return send(objc.objc.ExternClass("NSUserDefaults", Id, objc.foundation.ObjectInterface, &.{}).class(), "standardUserDefaults", *Id, .{});
}

fn key(rom: ?[32]u8, buf: *[96]u8) *objc.foundation.String {
    return string(@import("../scoped_settings.zig").preferenceKey("ZazaControllerBindings", rom, buf));
}

pub fn load(rom: ?[32]u8) ?Layout {
    var buf: [96]u8 = undefined;
    const value = send(defaults(), "stringForKey:", ?*Id, .{key(rom, &buf)}) orelse return null;
    return Layout.decode(std.mem.span(send(value, "UTF8String", [*:0]const u8, .{}))) catch null;
}

pub fn effective(rom: ?[32]u8) Layout {
    if (rom != null) if (load(rom)) |local| return local;
    return load(null) orelse .{};
}

pub fn store(rom: ?[32]u8, layout: ?Layout.Masks) void {
    var buf: [96]u8 = undefined;
    const name = key(rom, &buf);
    if (layout) |masks| {
        var storage: [160]u8 = undefined;
        var writer = std.Io.Writer.fixed(&storage);
        std.json.Stringify.value(masks, .{}, &writer) catch unreachable;
        writer.writeByte(0) catch unreachable;
        send(defaults(), "setObject:forKey:", void, .{ string(storage[0 .. writer.end - 1 :0]), name });
    } else send(defaults(), "removeObjectForKey:", void, .{name});
}

pub const Live = struct {
    pad: *const Gamepad,
    previous: ?struct { id: usize, held: u32, session: u32, focused: bool } = null,

    pub fn update(self: *Live, session: u32, focused: bool, web: *Id) !void {
        const sample = self.pad.physical();
        const change: @TypeOf(self.previous.?) = .{
            .id = @intFromPtr(sample.device),
            .held = if (focused) sample.held else 0,
            .session = session,
            .focused = focused,
        };
        if (self.previous) |previous| {
            if (std.meta.eql(previous, change)) return;
        }
        const name: ?[]const u8 = if (sample.name()) |model|
            std.mem.span(send(model, "UTF8String", [*:0]const u8, .{}))
        else if (sample.device != null) "Game controller" else null;
        var out: std.Io.Writer.Allocating = .init(std.heap.page_allocator);
        defer out.deinit();
        try out.writer.writeAll("updateController(");
        try std.json.Stringify.value(.{ .session = session, .name = name, .apple = sample.apple, .held = change.held, .focused = focused }, .{}, &out.writer);
        try out.writer.writeAll(")\x00");
        send(web, "evaluateJavaScript:completionHandler:", void, .{ string(@ptrCast(out.written().ptr)), @as(?*Id, null) });
        self.previous = change;
    }
};
