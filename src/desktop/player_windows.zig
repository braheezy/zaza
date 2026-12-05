//! Each window runs the full Mach player. AppKit identifies live peers by executable URL.
const std = @import("std");
const objc = @import("objc");
const ns = objc.foundation;
const Id = objc.objc.Id;
const Class = objc.objc.Class;
const send = objc.objc.msgSend;
const string = ns.String.stringWithUTF8String;
const Selector = *opaque {};

extern "c" fn NSTemporaryDirectory() *Id;
extern "objc" fn sel_registerName([*:0]const u8) Selector;
extern "objc" fn class_addMethod(*Class, Selector, *const anyopaque, [*:0]const u8) bool;
extern "objc" fn object_getClass(*Class) *Class;

fn class(comptime name: []const u8) *Class {
    return objc.objc.ExternClass(name, Id, ns.ObjectInterface, &.{}).class();
}

fn current() *Id {
    return send(class("NSRunningApplication"), "currentApplication", *Id, .{});
}

pub fn launch(io: std.Io, gpa: std.mem.Allocator) !void {
    return launchWindow(io, gpa, null);
}

pub fn launchWindow(io: std.Io, gpa: std.mem.Allocator, replay: ?[]const u8) !void {
    const path = try std.process.executablePathAlloc(io, gpa);
    defer gpa.free(path);
    const url = send(class("NSURL"), "fileURLWithFileSystemRepresentation:isDirectory:relativeToURL:", *Id, .{ path.ptr, false, @as(?*Id, null) });
    const task = send(class("NSTask"), "new", *Id, .{});
    defer task.release();
    send(task, "setExecutableURL:", void, .{url});
    const arg = if (replay) |zip| try gpa.dupeZ(u8, zip) else null;
    defer if (arg) |owned| gpa.free(owned);
    const args = send(class("NSArray"), "arrayWithObject:", *Id, .{string(arg orelse "--new-window")});
    send(task, "setArguments:", void, .{args});
    var failure: ?*Id = null;
    if (!send(task, "launchAndReturnError:", bool, .{&failure})) {
        if (failure) |err| {
            const alert = send(class("NSAlert"), "alertWithError:", *Id, .{err});
            _ = send(alert, "runModal", isize, .{});
            return;
        }
        return error.PlayerLaunchFailed;
    }
}

pub fn bringForward() void {
    const app = objc.app_kit.Application.sharedApplication();
    send(app, "activateIgnoringOtherApps:", void, .{true});
}

// NSWindowCollectionBehavior's fullscreen roles are mutually exclusive.
const FullScreenRole = enum(usize) { primary = 1 << 7, auxiliary = 1 << 8, none = 1 << 9 };

pub fn setFullScreenRole(window: anytype, role: FullScreenRole) void {
    const role_mask = @intFromEnum(FullScreenRole.primary) | @intFromEnum(FullScreenRole.auxiliary) | @intFromEnum(FullScreenRole.none);
    const behavior = send(window, "collectionBehavior", usize, .{});
    send(window, "setCollectionBehavior:", void, .{(behavior & ~role_mask) | @intFromEnum(role)});
}

// Launch Services owns liveness. The temporary label only supplies the game title.
fn labelPath(player: *Id) *Id {
    const pid = send(player, "processIdentifier", i32, .{});
    var buf: [48]u8 = undefined;
    const name = std.fmt.bufPrintZ(&buf, "zaza-player-{d}.txt", .{pid}) catch unreachable;
    return send(NSTemporaryDirectory(), "stringByAppendingPathComponent:", *Id, .{string(name)});
}

pub fn publishTitle(title: [:0]const u8) void {
    _ = send(string(title), "writeToFile:atomically:encoding:error:", bool, .{ labelPath(current()), true, @as(usize, 4), @as(?*Id, null) });
}

pub fn forgetTitle() void {
    const files = send(class("NSFileManager"), "defaultManager", *Id, .{});
    _ = send(files, "removeItemAtPath:error:", bool, .{ labelPath(current()), @as(?*Id, null) });
}

pub fn install(menu: *Id, target: *Class) !void {
    if (!class_addMethod(object_getClass(target), sel_registerName("menuNeedsUpdate:"), &update, "v@:@")) return error.PlayerMenuUnavailable;
    if (!class_addMethod(object_getClass(target), sel_registerName("focusPlayer:"), &focus, "v@:@")) return error.PlayerMenuUnavailable;
    send(menu, "setAutoenablesItems:", void, .{false});
    send(menu, "setDelegate:", void, .{target});
    update(target, sel_registerName("menuNeedsUpdate:"), menu);
}

fn update(target: *Class, _: Selector, menu: *Id) callconv(.c) void {
    send(menu, "removeAllItems", void, .{});
    const mine = current();
    const executable = executablePath(mine) orelse return;
    const workspace = send(class("NSWorkspace"), "sharedWorkspace", *Id, .{});
    const apps = send(workspace, "runningApplications", *Id, .{});
    for (0..send(apps, "count", usize, .{})) |i| {
        const peer = send(apps, "objectAtIndex:", *Id, .{i});
        const path = executablePath(peer) orelse continue;
        if (!send(path, "isEqualToString:", bool, .{executable})) continue;
        if (send(peer, "isTerminated", bool, .{})) continue;
        const title = send(class("NSString"), "stringWithContentsOfFile:encoding:error:", ?*ns.String, .{ labelPath(peer), @as(usize, 4), @as(?*Id, null) }) orelse string("Empty Player");
        const item = send(menu, "addItemWithTitle:action:keyEquivalent:", *Id, .{ title, sel_registerName("focusPlayer:"), string("") });
        send(item, "setTarget:", void, .{target});
        send(item, "setRepresentedObject:", void, .{peer});
        const selected = send(mine, "isEqual:", bool, .{peer});
        send(item, "setState:", void, .{@as(isize, @intFromBool(selected))});
    }
}

fn executablePath(player: *Id) ?*Id {
    const url = send(player, "executableURL", ?*Id, .{}) orelse return null;
    const path = send(url, "path", ?*Id, .{}) orelse return null;
    return send(path, "stringByResolvingSymlinksInPath", *Id, .{});
}

fn focus(_: *Class, _: Selector, item: *Id) callconv(.c) void {
    const peer = send(item, "representedObject", *Id, .{});
    _ = send(peer, "activateWithOptions:", bool, .{@as(usize, 1)});
}
