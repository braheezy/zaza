//! The non-key panel lets the mouse control tilt while keyboard events stay in the player.
const std = @import("std");
const objc = @import("objc");
const Axes = @import("libzaza").Tilt.Axes;
const Web = @import("web_dialog.zig");
const Id = objc.objc.Id;
const Class = objc.objc.Class;
const send = objc.objc.msgSend;
const string = objc.foundation.String.stringWithUTF8String;
const Rect = objc.core_graphics.Rect;
const Pad = @This();

panel: *Id,
web: *Id,
parent: *objc.app_kit.Window,
attached: bool = true,
last_frame: ?Rect = null,
sequence: u32 = 0,
axes: Axes = .{},
last_stick: Axes = .{},
command_id: u32 = 0,
request: Request = .none,
motion_ui: ?MotionUI = null,

pub const Request = enum { none, enable, disable, center };

const MotionUI = struct { available: bool, selected: bool };

extern "objc" fn objc_allocateClassPair(super: *Class, name: [*:0]const u8, extra: usize) ?*Class;
extern "objc" fn objc_registerClassPair(cls: *Class) void;
extern "objc" fn sel_registerName(name: [*:0]const u8) *anyopaque;
extern "objc" fn class_addMethod(cls: *Class, sel: *anyopaque, imp: *const anyopaque, types: [*:0]const u8) bool;
var panel_class: ?*Class = null;

fn class(comptime name: []const u8) *Class {
    return objc.objc.ExternClass(name, Id, objc.foundation.ObjectInterface, &.{}).class();
}

fn canBecomeKey(_: *Id, _: *anyopaque) callconv(.c) bool {
    return false;
}

pub fn open(parent: *objc.app_kit.Window) !Pad {
    if (panel_class == null) {
        const cls = objc_allocateClassPair(class("NSPanel"), "ZazaTiltPanel", 0) orelse return error.PanelUnavailable;
        if (!class_addMethod(cls, sel_registerName("canBecomeKeyWindow"), &canBecomeKey, "B@:")) return error.PanelUnavailable;
        objc_registerClassPair(cls);
        panel_class = cls;
    }
    const bounds: Rect = .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = 234, .height = 249 } };
    const panel = send(send(panel_class.?, "alloc", *Id, .{}), "initWithContentRect:styleMask:backing:defer:", *Id, .{ bounds, @as(usize, 1 | 128), @as(usize, 2), false });
    errdefer panel.release();
    send(panel, "setMovable:", void, .{false});
    send(panel, "setHidesOnDeactivate:", void, .{true});
    send(panel, "setFloatingPanel:", void, .{true});
    send(panel, "setTitle:", void, .{string("Tilt Pad")});
    send(panel, "setReleasedWhenClosed:", void, .{false});
    @import("../player_windows.zig").setFullScreenRole(panel, .auxiliary);
    const config = Web.newConfiguration();
    defer config.release();
    const web = send(send(class("WKWebView"), "alloc", *Id, .{}), "initWithFrame:configuration:", *Id, .{ bounds, config });
    defer web.release();
    send(panel, "setContentView:", void, .{web});
    try @import("../appearance.zig").load(web, @embedFile("tilt_pad.html"), null);
    send(parent, "addChildWindow:ordered:", void, .{ panel, @as(isize, 1) });
    Web.placeBeside(panel, parent);
    send(panel, "orderFront:", void, .{@as(?*Id, null)});
    return .{ .panel = panel, .web = web, .parent = parent };
}

pub fn close(self: *Pad) void {
    if (self.attached) send(self.parent, "removeChildWindow:", void, .{self.panel});
    send(self.panel, "close", void, .{});
    self.panel.release();
}

pub fn poll(self: *Pad, stick: Axes, available: bool, motion: ?Axes) Axes {
    var redraw = false;
    if (send(self.web, "title", ?*Id, .{})) |title| {
        const s = std.mem.span(send(title, "UTF8String", [*:0]const u8, .{}));
        var parts = std.mem.splitScalar(u8, s, ':');
        if (std.fmt.parseInt(u32, parts.next().?, 10)) |seq| {
            const x = std.fmt.parseInt(i8, parts.next() orelse "", 10) catch return self.axes;
            const y = std.fmt.parseInt(i8, parts.next() orelse "", 10) catch return self.axes;
            const docked = std.mem.eql(u8, parts.next() orelse "", "1");
            const id = std.fmt.parseInt(u32, parts.next() orelse "", 10) catch return self.axes;
            if (id != self.command_id) {
                self.command_id = id;
                self.request = std.meta.stringToEnum(Request, parts.next() orelse "") orelse .none;
            }
            const ui: MotionUI = .{ .available = available, .selected = motion != null };
            if (self.motion_ui == null or !std.meta.eql(self.motion_ui.?, ui)) {
                const js = if (ui.selected) "window.motionState(true,true)" else if (available) "window.motionState(true,false)" else "window.motionState(false,false)";
                send(self.web, "evaluateJavaScript:completionHandler:", void, .{ string(js), @as(?*Id, null) });
                redraw = self.motion_ui != null;
                self.motion_ui = ui;
            }
            if (docked != self.attached) {
                if (docked) send(self.parent, "addChildWindow:ordered:", void, .{ self.panel, @as(isize, 1) }) else send(self.parent, "removeChildWindow:", void, .{self.panel});
                send(self.panel, "setMovable:", void, .{!docked});
                self.attached = docked;
                self.last_frame = null;
            }
            if (seq != self.sequence) {
                if (motion == null) self.axes = .{ .x = std.math.clamp(x, -100, 100), .y = std.math.clamp(y, -100, 100) };
                self.sequence = seq;
            }
        } else |_| {}
    }
    if (self.attached) {
        const frame = send(self.parent, "frame", Rect, .{});
        if (self.last_frame == null or !std.meta.eql(self.last_frame.?, frame)) Web.placeBeside(self.panel, self.parent);
        self.last_frame = frame;
    }
    const live = motion orelse stick;
    if (redraw or (if (motion != null) live != self.axes else stick != self.last_stick)) {
        self.axes = live;
        self.last_stick = stick;
        var buf: [64]u8 = undefined;
        const js = std.fmt.bufPrintZ(&buf, "window.stick?.({d},{d})", .{ live.x, live.y }) catch unreachable;
        send(self.web, "evaluateJavaScript:completionHandler:", void, .{ string(js), @as(?*Id, null) });
    }
    return self.axes;
}
