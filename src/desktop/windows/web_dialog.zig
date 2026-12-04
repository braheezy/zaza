const std = @import("std");
const objc = @import("objc");
const Id = objc.objc.Id;
const send = objc.objc.msgSend;
const string = objc.foundation.String.stringWithUTF8String;
fn class(comptime name: []const u8) *objc.objc.Class {
    return objc.objc.ExternClass(name, Id, objc.foundation.ObjectInterface, &.{}).class();
}

pub fn newConfiguration() *Id {
    const config = send(class("WKWebViewConfiguration"), "new", *Id, .{});
    const prefs = send(config, "preferences", *Id, .{});
    send(prefs, "setTabFocusesLinks:", void, .{true});
    return config;
}

pub fn run(allocator: std.mem.Allocator, title: [:0]const u8, size: objc.app_kit.Size, html: [*:0]const u8, prefix: []const u8) !?[:0]u8 {
    return runWithAction(allocator, title, size, html, prefix, {}, null, null);
}

/// A page can request a secondary modal without closing or reloading its draft.
/// Each click sets the title to "action:" followed by an increasing sequence number.
pub fn runWithAction(allocator: std.mem.Allocator, title: [:0]const u8, size: objc.app_kit.Size, html: [*:0]const u8, prefix: []const u8, context: anytype, comptime on_action: ?fn (@TypeOf(context), []const u8, *Id) anyerror!void, comptime on_live: ?fn (@TypeOf(context), u32, bool, *Id) anyerror!void) !?[:0]u8 {
    var last_action: u32 = 0;
    const frame: objc.core_graphics.Rect = .{ .origin = .{ .x = 0, .y = 0 }, .size = size };
    const panel = send(send(class("NSPanel"), "alloc", *Id, .{}), "initWithContentRect:styleMask:backing:defer:", *Id, .{ frame, @as(usize, 3), @as(usize, 2), false });
    defer panel.release();
    @import("../player_windows.zig").setFullScreenRole(panel, .auxiliary);
    send(panel, "setReleasedWhenClosed:", void, .{false});
    send(panel, "setTitle:", void, .{string(title)});
    const config = newConfiguration();
    defer config.release();
    const web = send(send(class("WKWebView"), "alloc", *Id, .{}), "initWithFrame:configuration:", *Id, .{ frame, config });
    defer web.release();
    send(panel, "setContentView:", void, .{web});
    @import("../interface_size.zig").sizePanel(panel, web);
    _ = send(panel, "makeFirstResponder:", bool, .{web});
    _ = send(web, "loadHTMLString:baseURL:", ?*Id, .{ string(html), @as(?*Id, null) });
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
        const page_title = send(web, "title", ?*Id, .{}) orelse continue;
        const command = std.mem.span(send(page_title, "UTF8String", [*:0]const u8, .{}));
        if (on_live) |update| {
            if (std.mem.startsWith(u8, command, "live:")) {
                const session_id = std.fmt.parseInt(u32, command["live:".len..], 10) catch continue;
                try update(context, session_id, @import("../gamepad.zig").focused(panel), web);
                continue;
            }
        }
        if (on_action) |invoke| {
            if (std.mem.startsWith(u8, command, "action:")) {
                const request = command["action:".len..];
                const split = std.mem.indexOfScalar(u8, request, ':') orelse continue;
                const sequence = std.fmt.parseInt(u32, request[0..split], 10) catch continue;
                if (sequence > last_action) {
                    last_action = sequence;
                    try invoke(context, request[split + 1 ..], web);
                    send(panel, "makeKeyAndOrderFront:", void, .{@as(?*Id, null)});
                }
                continue;
            }
        }
        if (std.mem.eql(u8, command, "cancel")) return null;
        if (std.mem.startsWith(u8, command, prefix)) return try allocator.dupeZ(u8, command[prefix.len..]);
    }
}
