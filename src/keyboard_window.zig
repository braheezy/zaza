const std = @import("std");
const objc = @import("objc");
const Config = @import("desktop_config.zig");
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

    fn decode(value: []const u8) !Bindings {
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

pub fn load() Bindings {
    const value = send(defaults(), "stringForKey:", ?*Id, .{string(preference)}) orelse return .{};
    return Bindings.decode(std.mem.span(send(value, "UTF8String", [*:0]const u8, .{}))) catch .{};
}

pub fn edit(current: Bindings, config: *const Config) !?Bindings {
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
    try html.writer.writeAll("]);\n" ++ @embedFile("keyboard.js") ++ "</script>\x00");
    const frame: objc.core_graphics.Rect = .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = 660, .height = 370 } };
    const panel = send(send(class("NSPanel"), "alloc", *Id, .{}), "initWithContentRect:styleMask:backing:defer:", *Id, .{ frame, @as(usize, 3), @as(usize, 2), false });
    defer panel.release();
    send(panel, "setReleasedWhenClosed:", void, .{false});
    send(panel, "setTitle:", void, .{string("Configure Keyboard")});
    send(panel, "center", void, .{});
    const web = send(send(class("WKWebView"), "alloc", *Id, .{}), "initWithFrame:", *Id, .{frame});
    defer web.release();
    send(panel, "setContentView:", void, .{web});
    _ = send(panel, "makeFirstResponder:", bool, .{web});
    _ = send(web, "loadHTMLString:baseURL:", ?*Id, .{ string(@ptrCast(html.written().ptr)), @as(?*Id, null) });
    const app = objc.app_kit.Application.sharedApplication();
    const session = send(app, "beginModalSessionForWindow:", *Id, .{panel});
    defer {
        send(app, "endModalSession:", void, .{session});
        send(panel, "orderOut:", void, .{@as(?*Id, null)});
    }
    while (true) {
        const pool = send(class("NSAutoreleasePool"), "new", *Id, .{});
        defer send(pool, "drain", void, .{});
        if (send(app, "runModalSession:", isize, .{session}) != -1002 or !send(panel, "isVisible", bool, .{})) return null;
        const until = send(class("NSDate"), "dateWithTimeIntervalSinceNow:", *Id, .{@as(f64, 0.05)});
        send(send(class("NSRunLoop"), "currentRunLoop", *Id, .{}), "runUntilDate:", void, .{until});
        const title = send(web, "title", ?*Id, .{}) orelse continue;
        const command = std.mem.span(send(title, "UTF8String", [*:0]const u8, .{}));
        if (std.mem.eql(u8, command, "cancel")) return null;
        if (std.mem.startsWith(u8, command, "save:")) {
            const value = command["save:".len..];
            const result = try Bindings.decode(value);
            send(defaults(), "setObject:forKey:", void, .{ string(value), string(preference) });
            return result;
        }
    }
}
