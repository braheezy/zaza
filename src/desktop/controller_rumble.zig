//! AppKit-thread owner of the active gamepad's Core Haptics objects.
const std = @import("std");
const objc = @import("objc");
const Id = objc.objc.Id;
const send = objc.objc.msgSend;
const Self = @This();

extern "GameController" const GCHapticsLocalityDefault: *Id;
extern "CoreHaptics" const CHHapticEventTypeHapticContinuous: *Id;

device: ?*Id = null,
capable: bool = false,
engine: ?*Id = null,
player: ?*Id = null,
playing: bool = false,
next_start: i96 = 0,
test_until: i96 = 0,

fn Class(comptime name: [:0]const u8) type {
    return objc.objc.ExternClass(name, Id, objc.foundation.ObjectInterface, &.{});
}

pub fn attach(self: *Self, device: ?*Id) void {
    if (device == self.device) return;
    self.close();
    const pad = device orelse return;
    self.device = send(pad, "retain", *Id, .{});
    const haptics = send(pad, "haptics", ?*Id, .{}) orelse return;
    const localities = send(haptics, "supportedLocalities", *Id, .{});
    self.capable = send(localities, "containsObject:", bool, .{GCHapticsLocalityDefault});
}

fn prepare(self: *Self) bool {
    if (self.player != null) return true;
    const haptics = send(self.device.?, "haptics", ?*Id, .{}) orelse return false;
    const engine = send(haptics, "createEngineWithLocality:", ?*Id, .{GCHapticsLocalityDefault}) orelse return false;
    self.engine = send(engine, "retain", *Id, .{});
    const empty = send(Class("NSArray").class(), "array", *Id, .{});
    const event = send(send(Class("CHHapticEvent").class(), "alloc", *Id, .{}), "initWithEventType:parameters:relativeTime:duration:", ?*Id, .{ CHHapticEventTypeHapticContinuous, empty, @as(f64, 0), @as(f64, 1) }) orelse return false;
    defer event.release();
    const events = send(Class("NSArray").class(), "arrayWithObject:", *Id, .{event});
    const no_error: ?*?*Id = null;
    const pattern = send(send(Class("CHHapticPattern").class(), "alloc", *Id, .{}), "initWithEvents:parameters:error:", ?*Id, .{ events, empty, no_error }) orelse return false;
    defer pattern.release();
    if (!send(engine, "startAndReturnError:", bool, .{no_error})) return false;
    const player = send(engine, "createPlayerWithPattern:error:", ?*Id, .{ pattern, no_error }) orelse return false;
    self.player = send(player, "retain", *Id, .{});
    return true;
}

fn releaseEngine(self: *Self) void {
    if (self.player) |p| p.release();
    if (self.engine) |e| {
        send(e, "stopWithCompletionHandler:", void, .{@as(?*Id, null)});
        e.release();
    }
    self.player = null;
    self.engine = null;
    self.playing = false;
}

pub fn update(self: *Self, now: i96, game_on: bool) void {
    if (!self.capable) return;
    if (!game_on and now >= self.test_until) {
        if (self.playing) {
            _ = send(self.player.?, "stopAtTime:error:", bool, .{ @as(f64, 0), @as(?*?*Id, null) });
            self.playing = false;
            self.next_start = 0;
        }
        return;
    }
    if (now < self.next_start) return;
    if (self.prepare() and send(self.player.?, "startAtTime:error:", bool, .{ @as(f64, 0), @as(?*?*Id, null) })) {
        self.playing = true;
        self.next_start = now + 900 * std.time.ns_per_ms;
    } else {
        self.releaseEngine();
        self.next_start = now + std.time.ns_per_s;
    }
}

pub fn close(self: *Self) void {
    self.releaseEngine();
    if (self.device) |d| d.release();
    self.* = .{};
}
