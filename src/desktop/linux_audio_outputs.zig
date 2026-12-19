//! One Mach context watches the device list. Only the UI thread opens or
//! closes streams after the startup task returns.
const std = @import("std");
const sysaudio = @import("mach").sysaudio;
const Playback = @import("desktop_audio.zig");
const Mix = @import("audio_settings.zig");
const Prefs = @import("preferences.zig");
const Outputs = @This();
const Allocator = std.mem.Allocator;
pub const setting = "linux_audio_output";

allocator: Allocator,
context: ?sysaudio.Context = null,
changed: std.atomic.Value(bool) = .init(true),
active: ?*Stream = null,
audio_stats: bool = false,
enabled: bool = true,

const Stream = struct {
    playback: Playback,
    key: []const u8,
    // Mach refresh frees the device list, but the player borrows its channel map.
    channels: [31]sysaudio.ChannelPosition,
};

pub fn preference() []const u8 {
    return Prefs.user.get(null, setting) orelse "";
}

fn notify(data: ?*anyopaque) void {
    const self: *Outputs = @ptrCast(@alignCast(data.?));
    self.changed.store(true, .release);
}

pub fn refresh(self: *Outputs) !void {
    _ = self.changed.swap(false, .acq_rel);
    if (self.context == null) self.context = try sysaudio.Context.init(null, self.allocator, .{
        .app_name = "Zaza",
        .deviceChangeFn = notify,
        .user_data = self,
    });
    try self.context.?.refresh();
}

pub const Item = struct { key: []const u8, name: []const u8 };
fn usable(device: sysaudio.Device) bool {
    return device.mode == .playback and device.channels.len > 0 and device.channels.len <= 31;
}

pub fn items(self: *Outputs, a: Allocator) ![]const Item {
    const ctx = self.context orelse return &.{};
    var list: std.ArrayList(Item) = .empty;
    for (ctx.devices()) |device| {
        if (!usable(device)) continue;
        try list.append(a, .{ .key = try std.fmt.allocPrint(a, "{x}", .{device.id}), .name = try a.dupe(u8, device.name) });
    }
    return list.items;
}

fn choose(self: *Outputs, a: Allocator, key: []const u8) !?sysaudio.Device {
    const ctx = self.context orelse return null;
    var fallback = ctx.defaultDevice(.playback);
    if (fallback) |device| {
        if (!usable(device)) fallback = null;
    }
    for (ctx.devices()) |device| {
        if (!usable(device)) continue;
        if (fallback == null) fallback = device;
        if (key.len != 0 and std.mem.eql(u8, key, try std.fmt.allocPrint(a, "{x}", .{device.id}))) return device;
    }
    return fallback;
}

pub fn sync(self: *Outputs, mix: Mix) !?*Playback {
    if (!self.enabled) return null;
    if (self.changed.load(.acquire) or self.context == null) try self.refresh();
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    var device = try self.choose(arena.allocator(), preference()) orelse {
        self.close();
        return null;
    };
    const rate = device.sample_rate.clamp(48000);
    if (self.active) |old| {
        if (std.mem.eql(u8, device.id, old.key) and old.playback.format.rate == rate and std.mem.eql(sysaudio.ChannelPosition, device.channels, old.channels[0..old.playback.format.channels])) return &old.playback;
    }
    const next = try self.allocator.create(Stream);
    errdefer self.allocator.destroy(next);
    next.key = try self.allocator.dupe(u8, device.id);
    errdefer self.allocator.free(next.key);
    @memcpy(next.channels[0..device.channels.len], device.channels);
    device.channels = next.channels[0..device.channels.len];
    try next.playback.start(self.allocator, mix, self.context.?, device, .{ .rate = rate, .object = 0, .channels = @intCast(device.channels.len) });
    self.close();
    self.active = next;
    std.log.info("Audio output: {s} ({d} Hz)", .{ device.name, rate });
    return &next.playback;
}

fn close(self: *Outputs) void {
    const old = self.active orelse return;
    const audio = &old.playback;
    audio.deinit();
    if (self.audio_stats) {
        const stats = audio.buffer.pacing.?;
        const queued_ms = stats.queued_total * 1000 / @max(1, stats.callbacks) / @import("libzaza").sample_rate;
        std.debug.print("Audio {d} Hz, {d} complete callbacks, mean queue {d} ms, {d} underruns, {d} missing output frames, {d} dropped source frames\n", .{
            audio.buffer.rate, stats.callbacks, queued_ms, stats.underruns, stats.missing_frames, audio.dropped,
        });
    }
    self.allocator.free(old.key);
    self.allocator.destroy(old);
    self.active = null;
}

pub fn deinit(self: *Outputs) void {
    self.close();
    if (self.context) |ctx| ctx.deinit();
}
