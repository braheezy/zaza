//! Core Audio enumerates hardware by transient object ID. Persist the UID so the
//! same device can be found after a reconnect or a reboot.
const std = @import("std");
const objc = @import("objc");
const Outputs = @This();
const Allocator = std.mem.Allocator;
const Address = extern struct { selector: u32, scope: u32 = tag("glob"), element: u32 = 0 };
const Listener = *const fn (u32, u32, [*]const Address, ?*anyopaque) callconv(.c) i32;

extern "CoreAudio" fn AudioObjectGetPropertyDataSize(u32, *const Address, u32, ?*const anyopaque, *u32) i32;
extern "CoreAudio" fn AudioObjectGetPropertyData(u32, *const Address, u32, ?*const anyopaque, *u32, *anyopaque) i32;
extern "CoreAudio" fn AudioObjectAddPropertyListener(u32, *const Address, Listener, ?*anyopaque) i32;
extern "CoreAudio" fn AudioObjectRemovePropertyListener(u32, *const Address, Listener, ?*anyopaque) i32;

const system = 1;
const devices: Address = .{ .selector = tag("dev#") };
const default_output: Address = .{ .selector = tag("dOut") };
pub var revision: std.atomic.Value(u32) = .init(0);

pub const Format = struct { object: u32, channels: u8, rate: u24 };
pub const Device = struct { key: []const u8, name: []const u8, format: Format };
items: []const Device = &.{},
default_id: u32 = 0,

fn tag(comptime code: *const [4]u8) u32 {
    return std.mem.readInt(u32, code, .big);
}

fn notify(_: u32, _: u32, _: [*]const Address, _: ?*anyopaque) callconv(.c) i32 {
    _ = revision.fetchAdd(1, .release);
    return 0;
}

pub fn watch() !void {
    if (AudioObjectAddPropertyListener(system, &devices, notify, null) != 0) return error.AudioNotificationsUnavailable;
    errdefer _ = AudioObjectRemovePropertyListener(system, &devices, notify, null);
    if (AudioObjectAddPropertyListener(system, &default_output, notify, null) != 0) return error.AudioNotificationsUnavailable;
}

pub fn unwatch() void {
    _ = AudioObjectRemovePropertyListener(system, &default_output, notify, null);
    _ = AudioObjectRemovePropertyListener(system, &devices, notify, null);
}

fn property(comptime T: type, id: u32, address: Address) ?T {
    var size: u32 = @sizeOf(T);
    var value: T = undefined;
    if (AudioObjectGetPropertyData(id, &address, 0, null, &size, @ptrCast(&value)) != 0 or size != @sizeOf(T)) return null;
    return value;
}

fn string(a: Allocator, id: u32, selector: u32) !?[]const u8 {
    const obj = property(?*objc.objc.Id, id, .{ .selector = selector }) orelse return null;
    const value = obj orelse return null;
    defer value.release();
    const bytes = objc.objc.msgSend(value, "UTF8String", ?[*:0]const u8, .{}) orelse return null;
    return try a.dupe(u8, std.mem.span(bytes));
}

fn channelCount(a: Allocator, id: u32) !u8 {
    const address: Address = .{ .selector = tag("slay"), .scope = tag("outp") };
    const Buffer = extern struct { channels: u32, size: u32, data: ?*anyopaque };
    const List = extern struct { count: u32, first: Buffer };
    var size: u32 = 0;
    if (AudioObjectGetPropertyDataSize(id, &address, 0, null, &size) != 0 or size < @sizeOf(List)) return 0;
    const bytes = try a.alignedAlloc(u8, .of(List), size);
    defer a.free(bytes);
    if (AudioObjectGetPropertyData(id, &address, 0, null, &size, bytes.ptr) != 0 or size < @sizeOf(List)) return 0;
    const list: *const List = @ptrCast(bytes.ptr);
    if (list.count > (size - @offsetOf(List, "first")) / @sizeOf(Buffer)) return 0;
    const buffers: [*]const Buffer = @ptrCast(&list.first);
    var count: u32 = 0;
    for (buffers[0..list.count]) |b| count +|= b.channels;
    return @intCast(@min(2, count));
}

/// All returned names and keys belong to the caller's arena.
pub fn scan(a: Allocator) !Outputs {
    var size: u32 = 0;
    if (AudioObjectGetPropertyDataSize(system, &devices, 0, null, &size) != 0 or size % 4 != 0) return error.AudioDeviceListUnavailable;
    if (size == 0) return .{};
    const ids = try a.alloc(u32, size / 4);
    if (AudioObjectGetPropertyData(system, &devices, 0, null, &size, ids.ptr) != 0) return error.AudioDeviceListUnavailable;
    var items: std.ArrayList(Device) = .empty;
    for (ids[0 .. size / 4]) |id| {
        const channels = try channelCount(a, id);
        if (channels == 0) continue;
        const rate = property(f64, id, .{ .selector = tag("nsrt") }) orelse continue;
        if (!(rate >= 8000 and rate <= std.math.maxInt(u24))) continue;
        const uid = try string(a, id, tag("uid ")) orelse continue;
        const name = try string(a, id, tag("lnam")) orelse continue;
        // Hex preserves arbitrary device UIDs in the plain-text INI.
        try items.append(a, .{ .key = try std.fmt.allocPrint(a, "{x}", .{uid}), .name = name, .format = .{ .object = id, .channels = channels, .rate = @intFromFloat(rate) } });
    }
    return .{ .items = items.items, .default_id = property(u32, system, default_output) orelse 0 };
}

pub fn choose(self: Outputs, key: []const u8) ?Device {
    var fallback: ?Device = null;
    for (self.items) |device| {
        if (std.mem.eql(u8, key, device.key)) return device;
        if (device.format.object == self.default_id) fallback = device;
    }
    return fallback;
}

pub fn preference() []const u8 {
    return @import("preferences.zig").user.get(null, "audio_output") orelse "";
}

test "audio output follows the default or the saved UID across disconnect and reconnect" {
    const speakers: Device = .{ .key = "aa", .name = "Output", .format = .{ .object = 7, .channels = 2, .rate = 48000 } };
    var headset = speakers;
    headset.key = "bb";
    headset.format.object = 19;
    var outputs: Outputs = .{ .items = &.{ speakers, headset }, .default_id = 7 };
    try std.testing.expectEqual(7, outputs.choose("").?.format.object);
    try std.testing.expectEqual(19, outputs.choose("bb").?.format.object);
    outputs.items = &.{speakers};
    try std.testing.expectEqual(7, outputs.choose("bb").?.format.object);
    headset.format.object = 21;
    outputs.items = &.{ speakers, headset };
    outputs.default_id = 21;
    try std.testing.expectEqual(21, outputs.choose("bb").?.format.object);
    try std.testing.expectEqual(21, outputs.choose("").?.format.object);
    outputs = .{};
    try std.testing.expectEqual(null, outputs.choose("bb"));
}
