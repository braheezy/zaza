const std = @import("std");
const objc = @import("objc");
const Gamepad = @import("../gamepad.zig");
const Button = @import("libzaza").input.Button;
const Id = objc.objc.Id;
const send = objc.objc.msgSend;
const string = objc.foundation.String.stringWithUTF8String;
fn class(comptime name: []const u8) *objc.objc.Class {
    return objc.objc.ExternClass(name, Id, objc.foundation.ObjectInterface, &.{}).class();
}

/// Borrowed from the library's modal loop. Nested editors temporarily cover the
/// current web view so its document, scroll position and edits stay alive.
pub const Host = struct {
    panel: *Id,
    session: *Id,
    web: *Id,
    closed: bool = false,
    pad: ?*const Gamepad = null,

    fn held(self: Host) @import("libzaza").input.Buttons {
        const pad = self.pad orelse return 0;
        return (Gamepad.Layout{}).map(pad.physical().held).buttons;
    }
};

pub fn newConfiguration() *Id {
    const config = send(class("WKWebViewConfiguration"), "new", *Id, .{});
    const prefs = send(config, "preferences", *Id, .{});
    send(prefs, "setTabFocusesLinks:", void, .{true});
    return config;
}

pub fn run(allocator: std.mem.Allocator, title: [:0]const u8, size: objc.app_kit.Size, html: [*:0]const u8, prefix: []const u8) !?[:0]u8 {
    return runWithAction(null, allocator, title, size, html, prefix, {}, null, null);
}

/// A page can request a secondary modal without closing or reloading its draft.
/// Each click sets the title to "action:" followed by an increasing sequence number.
pub fn runWithAction(host: ?*Host, allocator: std.mem.Allocator, title: [:0]const u8, size: objc.app_kit.Size, html: [*:0]const u8, prefix: []const u8, context: anytype, comptime on_action: ?fn (@TypeOf(context), []const u8, *Id) anyerror!void, comptime on_live: ?fn (@TypeOf(context), u32, bool, *Id) anyerror!void) !?[:0]u8 {
    const frame: objc.core_graphics.Rect = .{ .origin = .{ .x = 0, .y = 0 }, .size = size };
    const config = newConfiguration();
    defer config.release();
    const bounds = if (host) |h| send(h.web, "frame", objc.core_graphics.Rect, .{}) else frame;
    const web = send(send(class("WKWebView"), "alloc", *Id, .{}), "initWithFrame:configuration:", *Id, .{ bounds, config });
    defer web.release();
    const document = if (host != null) try std.fmt.allocPrintSentinel(allocator, "{s}<script>{s}</script>", .{ std.mem.span(html), @embedFile("dialog_gamepad.js") }, 0) else null;
    defer if (document) |owned| allocator.free(owned);
    _ = send(web, "loadHTMLString:baseURL:", ?*Id, .{ string(if (document) |owned| owned.ptr else html), @as(?*Id, null) });
    if (host) |h| {
        const parent = h.web;
        const container = send(parent, "superview", *Id, .{});
        send(web, "setPageZoom:", void, .{send(parent, "pageZoom", f64, .{})});
        send(web, "setAutoresizingMask:", void, .{@as(usize, 18)});
        send(container, "addSubview:", void, .{web});
        send(parent, "setHidden:", void, .{true});
        h.web = web;
        _ = send(h.panel, "makeFirstResponder:", bool, .{web});
        defer {
            h.web = parent;
            send(web, "removeFromSuperview", void, .{});
            send(parent, "setHidden:", void, .{false});
            if (!h.closed) _ = send(h.panel, "makeFirstResponder:", bool, .{parent});
        }
        return poll(h, allocator, prefix, context, on_action, on_live);
    }
    const panel = send(send(class("NSPanel"), "alloc", *Id, .{}), "initWithContentRect:styleMask:backing:defer:", *Id, .{ frame, @as(usize, 3), @as(usize, 2), false });
    defer panel.release();
    @import("../player_windows.zig").setFullScreenRole(panel, .auxiliary);
    send(panel, "setReleasedWhenClosed:", void, .{false});
    send(panel, "setTitle:", void, .{string(title)});
    send(panel, "setContentView:", void, .{web});
    @import("../interface_size.zig").sizePanel(panel, web);
    _ = send(panel, "makeFirstResponder:", bool, .{web});
    const app = objc.app_kit.Application.sharedApplication();
    const session = send(app, "beginModalSessionForWindow:", *Id, .{panel});
    defer {
        send(app, "endModalSession:", void, .{session});
        send(panel, "orderOut:", void, .{@as(?*Id, null)});
    }
    var standalone: Host = .{ .panel = panel, .web = web, .session = session };
    return poll(&standalone, allocator, prefix, context, on_action, on_live);
}

fn poll(host: *Host, allocator: std.mem.Allocator, prefix: []const u8, context: anytype, comptime on_action: ?fn (@TypeOf(context), []const u8, *Id) anyerror!void, comptime on_live: ?fn (@TypeOf(context), u32, bool, *Id) anyerror!void) !?[:0]u8 {
    var last_action: u32 = 0;
    var previous = host.held();
    const web = host.web;
    const panel = host.panel;
    const app = objc.app_kit.Application.sharedApplication();
    while (true) {
        const pool = send(class("NSAutoreleasePool"), "new", *Id, .{});
        defer send(pool, "drain", void, .{});
        if (host.closed or send(app, "runModalSession:", isize, .{host.session}) != -1002 or !send(panel, "isVisible", bool, .{})) {
            host.closed = true;
            return null;
        }
        const until = send(class("NSDate"), "dateWithTimeIntervalSinceNow:", *Id, .{@as(f64, 0.05)});
        send(send(class("NSRunLoop"), "currentRunLoop", *Id, .{}), "runUntilDate:", void, .{until});
        const held = host.held();
        const pressed = held & ~previous;
        previous = held;
        if (pressed != 0 and Gamepad.focused(panel)) {
            inline for (.{ Button.b, Button.a, Button.start, Button.up, Button.down, Button.left, Button.right }) |key| {
                if (pressed & key.mask() != 0) {
                    send(web, "evaluateJavaScript:completionHandler:", void, .{ string("globalThis.dialogGamepad?.('" ++ @tagName(key) ++ "')"), @as(?*Id, null) });
                    break;
                }
            }
        }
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
                    previous = host.held();
                    if (!host.closed) send(panel, "makeKeyAndOrderFront:", void, .{@as(?*Id, null)});
                }
                continue;
            }
        }
        if (std.mem.eql(u8, command, "cancel")) return null;
        if (std.mem.startsWith(u8, command, prefix)) return try allocator.dupeZ(u8, command[prefix.len..]);
    }
}
