//! Local link session. The panel owns each emulator and its save lock.
const std = @import("std");
const objc = @import("objc");
const zaza = @import("libzaza");
const Live = @import("../../netplay/live.zig");
const Netplay = @import("netplay.zig");
const Pad = @import("../gamepad.zig");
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
var pause_requested = false;
var reset_requested = false;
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
    if (code == 49 and selector == sel_registerName("keyDown:") and !send(event, "isARepeat", bool, .{})) pause_requested = true;
    if (code == 96 and selector == sel_registerName("keyDown:") and !send(event, "isARepeat", bool, .{})) reset_requested = true; // F5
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

fn draw(layer: *Id, space: Ref, frame: *const zaza.video.Frame) !void {
    const data = CFDataCreate(null, std.mem.asBytes(frame), @sizeOf(zaza.video.Frame)) orelse return error.OutOfMemory;
    defer CFRelease(data);
    const provider = CGDataProviderCreateWithCFData(data) orelse return error.OutOfMemory;
    defer CFRelease(provider);
    const image = CGImageCreate(zaza.video.width, zaza.video.height, 8, 24, zaza.video.width * 3, space, 0, provider, null, false, 0) orelse return error.LinkImageUnavailable;
    defer CFRelease(image);
    send(layer, "setContents:", void, .{image});
}

pub fn open(gpa: std.mem.Allocator, io: std.Io, profile: []const u8, options: cartridge.Options, audio_settings: @import("../audio_settings.zig"), online: bool, pad: *Pad) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const config = if (online) try Netplay.choose(a) orelse return else null;
    const setup = if (!online) Menu.chooseLinkSession() orelse return else null;
    const count = if (setup) |local| local.count else @as(usize, 2);
    var paths: [capacity]?[]const u8 = @splat(null);
    inline for (.{ .link_parent, .link_child, .link_third, .link_fourth }, 0..) |kind, i| {
        if (i < count and (i == 0 or (if (setup) |local| !local.single_pak else !config.?.same))) paths[i] = try a.dupe(u8, Menu.chooseFile(kind) orelse return);
    }
    var roms: [capacity]?[]const u8 = @splat(null);
    for (paths[0..count], 0..) |path, i| {
        if (path) |file| roms[i] = try cartridge.loadRom(io, a, file);
    }
    if (config) |net| if (net.same) {
        roms[1] = roms[0];
    };
    var link = try Link.open(a, io, profile, options, &@import("../preferences.zig").user, roms[0..count], if (setup) |local| local.connection else .network);
    var audio: Playback = undefined;
    const live = if (audio.init(gpa, audio_settings)) |_| true else |_| false;
    defer if (live) audio.deinit();
    if (live and !online) link.players()[0].setAudioCapture(&audio.capture);
    const result = play(a, io, &link, if (live) &audio else null, config, pad, audio_settings.muted_channels);
    try link.close();
    try result;
}

fn play(a: std.mem.Allocator, io: std.Io, link: *Link, audio: ?*Playback, config: ?Live.Config, pad: *Pad, muted: u6) !void {
    scan_requested = false;
    pause_requested = false;
    reset_requested = false;
    const players = link.players();
    const count = if (config != null) @as(usize, 1) else players.len;
    const rows: usize = (count + 1) / 2;
    const layout = if (config) |net| Netplay.layout(players[net.index()].machine.bus.rom) else Pad.Layout{};
    const rect = Rect{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = if (config != null) 480 else 960, .height = @floatFromInt(rows * 344) } };
    const panel = send(send(objc_getClass("NSPanel").?, "alloc", *Id, .{}), "initWithContentRect:styleMask:backing:defer:", *Id, .{ rect, @as(usize, 3), @as(usize, 2), false });
    defer panel.release();
    @import("../player_windows.zig").setFullScreenRole(panel, .auxiliary);
    send(panel, "setReleasedWhenClosed:", void, .{false});
    send(panel, "setTitle:", void, .{string(if (config) |net| Netplay.waiting(net.endpoint.host) else if (link.cable.wireless != null) "Local Wireless Adapter" else "Local Link Cable")});
    const content = send(send(try inputView(), "alloc", *Id, .{}), "initWithFrame:", *Id, .{rect});
    defer content.release();
    send(panel, "setContentView:", void, .{content});
    var layer_slots: [capacity]*Id = undefined;
    const layers = layer_slots[0..count];
    const legends = [_][:0]const u8{
        "P1   Arrows   ·   A/B Z/X   ·   L/R A/S   ·   Start/Select Return/Delete",
        "P2   T/F/G/H   ·   A/B J/K   ·   L/R P/O   ·   Start/Select I/U",
        "P3   8/4/5/6   ·   A/B C/V   ·   L/R R/W   ·   Start/Select 2/1",
        "P4   [ / ; / ' / \\   ·   A/B N/M   ·   L/R ,/.   ·   Start/Select =/-",
    };
    for (layers, 0..) |*layer, i| {
        const x: f64 = @floatFromInt((i % 2) * 480);
        const y: f64 = @floatFromInt((rows - 1 - i / 2) * 344);
        const label = send(objc_getClass("NSTextField").?, "labelWithString:", *Id, .{string(if (config != null) "Arrows · A/B Z/X · L/R A/S · Return/Delete · Space pause/resume" else legends[i])});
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
    const network = if (config) |net| try Live.start(a, io, net, &link.cable, muted) else null;
    defer if (network) |net| net.stop();
    var frame: zaza.video.Frame = undefined;
    var shown: u64 = 0;
    var last_status: ?Live.Control.Status = null;
    var had_focus = @import("../gamepad.zig").focused(panel);
    var deadline = std.Io.Clock.awake.now(io).nanoseconds;
    while (true) {
        const pool = send(objc_getClass("NSAutoreleasePool").?, "new", *Id, .{});
        defer pool.release();
        if (send(app, "runModalSession:", isize, .{session}) != -1002 or !send(panel, "isVisible", bool, .{})) break;
        if (scan_requested and network == null) {
            scan_requested = false;
            keys = @splat(.{});
            @import("../card.zig").scanLink(io, players) catch |err| std.log.warn("Cannot scan card ({s})", .{@errorName(err)});
            deadline = std.Io.Clock.awake.now(io).nanoseconds;
        }
        const focused = @import("../gamepad.zig").focused(panel);
        if (had_focus and !focused) keys = @splat(.{});
        had_focus = focused;
        var redraw = true;
        if (network) |net| {
            if (pause_requested) {
                pause_requested = false;
                net.requestPause();
            }
            if (reset_requested) {
                reset_requested = false;
                net.control.voteReset(io);
            }
            const buttons = keys[0].sample() | layout.map(pad.physical().held).buttons;
            const next = try net.poll(buttons, focused, &frame, if (audio) |p| &p.buffer else null);
            redraw = next != shown;
            const state = net.status();
            if (state.peer_left) break;
            if ((next != 0 or state.retry_seconds != 0 or state.reconnects != 0) and (last_status == null or !std.meta.eql(last_status.?, state))) {
                var title_buf: [160]u8 = undefined;
                send(panel, "setTitle:", void, .{string(Netplay.title(&title_buf, net.config.endpoint.host, state))});
                last_status = state;
            }
            shown = next;
        } else {
            var buttons: [capacity]zaza.input.Buttons = undefined;
            for (keys[0..players.len], buttons[0..players.len]) |*key, *bits| bits.* = key.sample();
            try link.cable.runPlayersFrame(buttons[0..players.len]);
            if (audio) |p| p.publish();
        }
        const tx = objc_getClass("CATransaction").?;
        send(tx, "begin", void, .{});
        send(tx, "setDisableActions:", void, .{true});
        {
            defer send(tx, "commit", void, .{});
            if (redraw) for (layers, 0..) |layer, i| {
                if (network == null) players[i].snapshotFrame(&frame) catch {
                    @memset(std.mem.asBytes(&frame), 0);
                };
                try draw(layer, space, &frame);
            };
        }
        const now = std.Io.Clock.awake.now(io).nanoseconds;
        link.sample(now, focused and (network == null or (shown > 0 and !last_status.?.paused and !last_status.?.stalled)));
        deadline = @max(now, deadline + zaza.frame_period_ns);
        const date = send(objc_getClass("NSDate").?, "dateWithTimeIntervalSinceNow:", *Id, .{@as(f64, @floatFromInt(deadline - now)) / 1e9});
        send(send(objc_getClass("NSRunLoop").?, "currentRunLoop", *Id, .{}), "runUntilDate:", void, .{date});
    }
}
