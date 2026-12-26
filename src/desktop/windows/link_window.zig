//! Local link session. The panel owns each emulator and its save lock.
const std = @import("std");
const objc = @import("objc");
const zaza = @import("libzaza");
const Menu = @import("../macos_menu.zig");
const cartridge = @import("../../cartridge/cartridge.zig");
const Link = @import("../link_session.zig");
const Playback = @import("../desktop_audio.zig");
const Id = objc.objc.Id;
const Class = objc.objc.Class;
const Rect = objc.core_graphics.Rect;
const send = objc.objc.msgSend;
const string = objc.foundation.String.stringWithUTF8String;
const Ref = *anyopaque;
extern "objc" fn objc_getClass([*:0]const u8) ?*Class;
extern "objc" fn objc_allocateClassPair(*Class, [*:0]const u8, usize) ?*Class;
extern "objc" fn objc_registerClassPair(*Class) void;
extern "objc" fn sel_registerName([*:0]const u8) Ref;
extern "objc" fn class_addMethod(*Class, Ref, *const anyopaque, [*:0]const u8) bool;
extern "CoreFoundation" fn CFDataCreate(?Ref, [*]const u8, isize) ?Ref;
extern "CoreFoundation" fn CFRelease(Ref) void;
extern "CoreGraphics" fn CGColorSpaceCreateDeviceRGB() ?Ref;
extern "CoreGraphics" fn CGDataProviderCreateWithCFData(Ref) ?Ref;
extern "CoreGraphics" fn CGImageCreate(usize, usize, usize, usize, usize, Ref, u32, Ref, ?[*]const f64, bool, u32) ?Ref;

const capacity = zaza.LinkCable.capacity;
const Keys = [capacity]zaza.input.LiveKeys;
var scan_requested = false;
var active_keys: ?*Keys = null;

// Physical macOS key codes; all layouts can be held simultaneously.
const keycodes = [capacity][10]u16{
    .{ 6, 7, 51, 36, 124, 123, 126, 125, 1, 0 }, // Z X Delete Return arrows S A
    .{ 38, 40, 32, 34, 4, 3, 17, 5, 31, 35 }, // J K U I H F T G O P
    .{ 8, 9, 18, 19, 22, 21, 28, 23, 13, 15 }, // C V 1 2 6 4 8 5 W R
    .{ 45, 46, 27, 24, 42, 41, 33, 39, 47, 43 }, // N M - = backslash semicolon [ apostrophe period comma
};
fn keyEvent(_: *Id, selector: Ref, event: *Id) callconv(.c) void {
    const keys = active_keys orelse return;
    const code = send(event, "keyCode", u16, .{});
    if (code == 99 and selector == sel_registerName("keyDown:")) scan_requested = true; // F3
    for (keycodes, keys) |layout, *player| for (layout, 0..) |physical, i| {
        if (code == physical) {
            const b: zaza.input.Button = @enumFromInt(i);
            if (selector == sel_registerName("keyDown:")) player.press(b) else player.release(b);
            return;
        }
    };
}

fn accept(_: *Id, _: Ref) callconv(.c) bool {
    return true;
}

fn inputView() !*Class {
    if (objc_getClass("ZazaLinkInputView")) |cls| return cls;
    const cls = objc_allocateClassPair(objc_getClass("NSView").?, "ZazaLinkInputView", 0) orelse return error.LinkWindowUnavailable;
    if (!class_addMethod(cls, sel_registerName("acceptsFirstResponder"), &accept, "B@:") or
        !class_addMethod(cls, sel_registerName("needsPanelToBecomeKey"), &accept, "B@:") or
        !class_addMethod(cls, sel_registerName("keyDown:"), &keyEvent, "v@:@") or
        !class_addMethod(cls, sel_registerName("keyUp:"), &keyEvent, "v@:@")) return error.LinkWindowUnavailable;
    objc_registerClassPair(cls);
    return cls;
}

fn draw(layer: *Id, space: Ref, player: *zaza.Emulator) !void {
    var frame: zaza.video.Frame = undefined;
    player.snapshotFrame(&frame) catch {
        @memset(std.mem.asBytes(&frame), 0);
    };
    const data = CFDataCreate(null, std.mem.asBytes(&frame), @sizeOf(zaza.video.Frame)) orelse return error.OutOfMemory;
    defer CFRelease(data);
    const provider = CGDataProviderCreateWithCFData(data) orelse return error.OutOfMemory;
    defer CFRelease(provider);
    const image = CGImageCreate(zaza.video.width, zaza.video.height, 8, 24, zaza.video.width * 3, space, 0, provider, null, false, 0) orelse return error.LinkImageUnavailable;
    defer CFRelease(image);
    send(layer, "setContents:", void, .{image});
}

pub fn open(gpa: std.mem.Allocator, io: std.Io, profile: []const u8, options: cartridge.Options, audio_settings: @import("../audio_settings.zig")) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const setup = Menu.chooseLinkSession() orelse return;
    const count = setup.count;
    var paths: [capacity]?[]const u8 = @splat(null);
    inline for (.{ .link_parent, .link_child, .link_third, .link_fourth }, 0..) |kind, i| {
        if (i < count and (i == 0 or !setup.single_pak)) paths[i] = try a.dupe(u8, Menu.chooseFile(kind) orelse return);
    }
    var roms: [capacity]?[]const u8 = @splat(null);
    for (paths[0..count], 0..) |path, i| {
        if (path) |file| roms[i] = try cartridge.loadRom(io, a, file);
    }
    var link = try Link.open(a, io, profile, options, &@import("../preferences.zig").user, roms[0..count], setup.connection);
    var audio: Playback = undefined;
    const live = if (audio.init(gpa, audio_settings)) |_| true else |_| false;
    defer if (live) audio.deinit();
    if (live) link.players()[0].setAudioCapture(&audio.capture);
    const result = play(io, &link, if (live) &audio else null);
    try link.close();
    try result;
}

fn play(io: std.Io, link: *Link, audio: ?*Playback) !void {
    scan_requested = false;
    const players = link.players();
    const rows: usize = (players.len + 1) / 2;
    const rect = Rect{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = 960, .height = @floatFromInt(rows * 344) } };
    const panel = send(send(objc_getClass("NSPanel").?, "alloc", *Id, .{}), "initWithContentRect:styleMask:backing:defer:", *Id, .{ rect, @as(usize, 3), @as(usize, 2), false });
    defer panel.release();
    @import("../player_windows.zig").setFullScreenRole(panel, .auxiliary);
    send(panel, "setReleasedWhenClosed:", void, .{false});
    send(panel, "setTitle:", void, .{string(if (link.cable.wireless != null) "Local Wireless Adapter" else "Local Link Cable")});
    const content = send(send(try inputView(), "alloc", *Id, .{}), "initWithFrame:", *Id, .{rect});
    defer content.release();
    send(panel, "setContentView:", void, .{content});
    var layer_slots: [capacity]*Id = undefined;
    const layers = layer_slots[0..players.len];
    const legends = [_][:0]const u8{
        "P1   Arrows   ·   A/B Z/X   ·   L/R A/S   ·   Start/Select Return/Delete",
        "P2   T/F/G/H   ·   A/B J/K   ·   L/R P/O   ·   Start/Select I/U",
        "P3   8/4/5/6   ·   A/B C/V   ·   L/R R/W   ·   Start/Select 2/1",
        "P4   [ / ; / ' / \\   ·   A/B N/M   ·   L/R ,/.   ·   Start/Select =/-",
    };
    for (layers, 0..) |*layer, i| {
        const x: f64 = @floatFromInt((i % 2) * 480);
        const y: f64 = @floatFromInt((rows - 1 - i / 2) * 344);
        const label = send(objc_getClass("NSTextField").?, "labelWithString:", *Id, .{string(legends[i])});
        send(label, "setFrame:", void, .{Rect{ .origin = .{ .x = x + 6, .y = y + 2 }, .size = .{ .width = 470, .height = 20 } }});
        send(content, "addSubview:", void, .{label});
        const view = send(send(objc_getClass("NSView").?, "alloc", *Id, .{}), "initWithFrame:", *Id, .{Rect{ .origin = .{ .x = x, .y = y + 24 }, .size = .{ .width = 480, .height = 320 } }});
        defer view.release();
        send(content, "addSubview:", void, .{view});
        send(view, "setWantsLayer:", void, .{true});
        layer.* = send(view, "layer", *Id, .{});
        send(layer.*, "setMagnificationFilter:", void, .{string("nearest")});
    }
    var keys: Keys = @splat(.{});
    active_keys = &keys;
    defer active_keys = null;
    _ = send(panel, "makeFirstResponder:", bool, .{content});
    send(panel, "center", void, .{});
    const app = objc.app_kit.Application.sharedApplication();
    const session = send(app, "beginModalSessionForWindow:", *Id, .{panel});
    defer {
        send(app, "endModalSession:", void, .{session});
        send(panel, "orderOut:", void, .{@as(?*Id, null)});
    }
    const space = CGColorSpaceCreateDeviceRGB() orelse return error.OutOfMemory;
    defer CFRelease(space);
    send(panel, "makeKeyAndOrderFront:", void, .{@as(?*Id, null)});
    var had_focus = @import("../gamepad.zig").focused(panel);
    var deadline = std.Io.Clock.awake.now(io).nanoseconds;
    while (true) {
        const pool = send(objc_getClass("NSAutoreleasePool").?, "new", *Id, .{});
        defer pool.release();
        if (send(app, "runModalSession:", isize, .{session}) != -1002 or !send(panel, "isVisible", bool, .{})) break;
        if (scan_requested) {
            scan_requested = false;
            keys = @splat(.{});
            @import("../card.zig").scanLink(io, players) catch |err| std.log.warn("Cannot scan card ({s})", .{@errorName(err)});
            deadline = std.Io.Clock.awake.now(io).nanoseconds;
        }
        const focused = @import("../gamepad.zig").focused(panel);
        if (had_focus and !focused) keys = @splat(.{});
        had_focus = focused;
        var buttons: [capacity]zaza.input.Buttons = undefined;
        for (keys[0..players.len], buttons[0..players.len]) |*key, *bits| bits.* = key.sample();
        try link.cable.runPlayersFrame(buttons[0..players.len]);
        if (audio) |p| p.publish();
        const tx = objc_getClass("CATransaction").?;
        send(tx, "begin", void, .{});
        send(tx, "setDisableActions:", void, .{true});
        {
            defer send(tx, "commit", void, .{});
            for (layers, players) |layer, p| try draw(layer, space, p);
        }
        const now = std.Io.Clock.awake.now(io).nanoseconds;
        link.sample(now, focused);
        deadline = @max(now, deadline + zaza.frame_period_ns);
        const date = send(objc_getClass("NSDate").?, "dateWithTimeIntervalSinceNow:", *Id, .{@as(f64, @floatFromInt(deadline - now)) / 1e9});
        send(send(objc_getClass("NSRunLoop").?, "currentRunLoop", *Id, .{}), "runUntilDate:", void, .{date});
    }
}
