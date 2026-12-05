//! Local two-cartridge session. The panel owns both emulators and save locks.
const std = @import("std");
const objc = @import("objc");
const zaza = @import("libzaza");
const Menu = @import("../macos_menu.zig");
const cartridge = @import("../../cartridge/cartridge.zig");
const saves = @import("../../state/save_file.zig");
const Playback = @import("../desktop_audio.zig");
const Playtime = @import("../../library/playtime.zig").Timer;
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

const Keys = [2]zaza.input.LiveKeys;
var active_keys: ?*Keys = null;

// Physical macOS key codes; both layouts can be held simultaneously.
const keycodes = [2][10]u16{
    .{ 6, 7, 51, 36, 124, 123, 126, 125, 1, 0 }, // Z X Delete Return arrows S A
    .{ 38, 40, 32, 34, 4, 3, 17, 5, 31, 35 }, // J K U I H F T G O P
};
fn keyEvent(_: *Id, selector: Ref, event: *Id) callconv(.c) void {
    const keys = active_keys orelse return;
    const code = send(event, "keyCode", u16, .{});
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
    const directory = try std.fs.path.join(a, &.{ profile, "Saves" });
    const first = try a.dupe(u8, Menu.chooseFile(.link_parent) orelse return);
    const second = Menu.chooseFile(.link_child) orelse return;
    const players = [2]*zaza.Emulator{ try a.create(zaza.Emulator), try a.create(zaza.Emulator) };
    const config = try options.emulatorOptions(io, a);
    var files: [2]?saves.Session = .{ null, null };
    defer for (files) |f| {
        if (f) |s| s.close(io);
    };
    for (players, [_][]const u8{ first, second }, 0..) |p, path, i| {
        const rom = try cartridge.loadRom(io, a, path);
        try p.init(rom, config);
        if (p.saveMemory().kind == .none) continue;
        var hash: [32]u8 = undefined;
        std.crypto.hash.Blake3.hash(rom, &hash, .{});
        try std.Io.Dir.cwd().createDirPath(io, directory);
        const slot = try std.fmt.allocPrint(a, "{s}/{x}.link{d}.sav", .{ directory, &hash, i + 1 });
        files[i] = try (saves.Options{ .path = slot }).open(io, a, p.saveMemory());
        if (!files[i].?.exists) {
            const original = try std.fmt.allocPrint(a, "{s}/{x}.sav", .{ directory, &hash });
            if ((saves.Options{ .path = original }).loadInitial(io, a, p.saveMemory())) {
                p.saveMemory().dirty = true;
            } else |err| if (err != error.FileNotFound) return err;
        }
    }
    var cable = try zaza.LinkCable.connect(players[0], players[1]);
    defer cable.disconnect();
    var audio: Playback = undefined;
    const live = if (audio.init(gpa, audio_settings)) |_| true else |_| false;
    defer if (live) audio.deinit();
    if (live) players[0].setAudioCapture(&audio.capture);
    const result = play(io, &cable, if (live) &audio else null, profile);
    var save_error: ?anyerror = null;
    for (&files, players) |*f, p| if (f.*) |*s| {
        s.flush(io, p.saveMemory()) catch |err| {
            save_error = err;
        };
    };
    if (save_error) |err| return err;
    try result;
}

fn play(io: std.Io, cable: *zaza.LinkCable, audio: ?*Playback, profile: []const u8) !void {
    const tracking = @import("../preferences.zig").user.trackPlaytime();
    var hashes: [2][40]u8 = undefined;
    const games: usize = if (tracking) count: {
        for (cable.players, &hashes) |player, *hash|
            _ = @import("../../library/library.zig").fingerprint(player.machine.bus.rom, hash);
        break :count if (std.mem.eql(u8, &hashes[0], &hashes[1])) 1 else 2;
    } else 0;
    var timers = [2]Playtime{ .{}, .{} };
    defer for (timers[0..games], hashes[0..games]) |*timer, *hash| {
        timer.flush(io, profile, hash) catch |err| std.log.warn("saving link playtime: {s}", .{@errorName(err)});
    };
    var next_flush = std.Io.Clock.awake.now(io).nanoseconds + std.time.ns_per_min;
    const rect = Rect{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = 960, .height = 320 } };
    const panel = send(send(objc_getClass("NSPanel").?, "alloc", *Id, .{}), "initWithContentRect:styleMask:backing:defer:", *Id, .{ rect, @as(usize, 3), @as(usize, 2), false });
    defer panel.release();
    @import("../player_windows.zig").setFullScreenRole(panel, .auxiliary);
    send(panel, "setReleasedWhenClosed:", void, .{false});
    send(panel, "setTitle:", void, .{string("Local Link Cable")});
    send(panel, "setSubtitle:", void, .{string("Player 1: arrows · Z/X · A/S · Return/Delete     |     Player 2: T/F/G/H · J/K · P/O · I/U")});
    const content = send(send(try inputView(), "alloc", *Id, .{}), "initWithFrame:", *Id, .{rect});
    defer content.release();
    send(panel, "setContentView:", void, .{content});
    var layers: [2]*Id = undefined;
    for (&layers, 0..) |*layer, i| {
        const view = send(send(objc_getClass("NSView").?, "alloc", *Id, .{}), "initWithFrame:", *Id, .{Rect{ .origin = .{ .x = @floatFromInt(i * 480), .y = 0 }, .size = .{ .width = 480, .height = 320 } }});
        defer view.release();
        send(content, "addSubview:", void, .{view});
        send(view, "setWantsLayer:", void, .{true});
        layer.* = send(view, "layer", *Id, .{});
        send(layer.*, "setMagnificationFilter:", void, .{string("nearest")});
    }
    var keys: Keys = .{ .{}, .{} };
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
        const focused = @import("../gamepad.zig").focused(panel);
        if (had_focus and !focused) keys = .{ .{}, .{} };
        had_focus = focused;
        try cable.runFrame(.{ keys[0].sample(), keys[1].sample() });
        if (audio) |p| p.publish();
        const tx = objc_getClass("CATransaction").?;
        send(tx, "begin", void, .{});
        send(tx, "setDisableActions:", void, .{true});
        {
            defer send(tx, "commit", void, .{});
            for (layers, cable.players) |layer, p| try draw(layer, space, p);
        }
        const now = std.Io.Clock.awake.now(io).nanoseconds;
        if (tracking) {
            for (timers[0..games], hashes[0..games]) |*timer, *hash| {
                timer.sample(now, focused);
                if (now >= next_flush) timer.flush(io, profile, hash) catch |err|
                    std.log.warn("saving link playtime: {s}", .{@errorName(err)});
            }
            if (now >= next_flush) next_flush = now + std.time.ns_per_min;
        }
        deadline = @max(now, deadline + zaza.frame_period_ns);
        const date = send(objc_getClass("NSDate").?, "dateWithTimeIntervalSinceNow:", *Id, .{@as(f64, @floatFromInt(deadline - now)) / 1e9});
        send(send(objc_getClass("NSRunLoop").?, "currentRunLoop", *Id, .{}), "runUntilDate:", void, .{date});
    }
}
