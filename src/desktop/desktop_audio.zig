// Single producer (emulation thread), single consumer (Mach audio callback).
const std = @import("std");
const zaza = @import("libzaza");
const sysaudio = @import("mach").sysaudio;
const Outputs = @import("macos_audio_outputs.zig");
const Playback = @This();

const Buffer = @import("playback_buffer.zig");

format: Outputs.Format,
context: sysaudio.Context,
player: sysaudio.Player,
pcm: std.Io.Writer.Allocating,
capture: zaza.AudioCapture,
buffer: Buffer,
dropped: u64 = 0,
idle: @import("idle.zig").Audio = .{},

// The callback retains this address until player.deinit stops the stream.
pub fn init(self: *Playback, allocator: std.mem.Allocator, settings: @import("audio_settings.zig")) !void {
    if (@import("builtin").os.tag == .linux) {
        const context = try sysaudio.Context.init(null, allocator, .{ .app_name = "Zaza" });
        errdefer context.deinit();
        try context.refresh();
        const device = context.defaultDevice(.playback) orelse return error.NoPlaybackDevice;
        return self.start(allocator, settings, context, device, .{ .object = 0, .channels = @intCast(device.channels.len), .rate = device.sample_rate.clamp(48000) });
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const outputs = try Outputs.scan(arena.allocator());
    const device = outputs.choose(Outputs.preference()) orelse return error.NoPlaybackDevice;
    try self.open(allocator, settings, device.format);
}

var stereo = [_]sysaudio.ChannelPosition{ .front_left, .front_right };
var mono_layout = [_]sysaudio.ChannelPosition{.front_center};

pub fn open(self: *Playback, allocator: std.mem.Allocator, settings: @import("audio_settings.zig"), format: Outputs.Format) !void {
    var context = try sysaudio.Context.init(.coreaudio, allocator, .{ .app_name = "Zaza" });
    errdefer context.deinit();
    var id_buf: [16]u8 = undefined;
    const device: sysaudio.Device = .{
        .id = try std.fmt.bufPrintZ(&id_buf, "{d}", .{format.object}),
        .name = "Output",
        .mode = .playback,
        .channels = if (format.channels == 1) &mono_layout else &stereo,
        .formats = &.{.i16},
        .sample_rate = .{ .min = format.rate, .max = format.rate },
    };
    try self.start(allocator, settings, context, device, format);
}

fn start(self: *Playback, allocator: std.mem.Allocator, settings: @import("audio_settings.zig"), context: sysaudio.Context, device: sysaudio.Device, format: Outputs.Format) !void {
    var player = try context.createPlayer(device, Buffer.render, .{
        .format = .i16,
        .sample_rate = format.rate,
        .user_data = &self.buffer,
    });
    errdefer player.deinit();
    self.* = .{
        .format = format,
        .context = context,
        .player = player,
        .pcm = .init(allocator),
        .capture = .{ .writer = &self.pcm.writer, .muted_channels = settings.muted_channels },
        .buffer = .{
            .pacing = if (@import("builtin").os.tag == .linux) .{} else null,
            .rate = player.sampleRate(),
            .channels = player.channels().len,
            .filter = .init(settings.filter),
            .volume = .init(settings.volume),
            .muted = .init(settings.muted),
        },
    };
    errdefer self.pcm.deinit();
    if (self.player.format() != .i16) return error.UnsupportedAudioFormat;
    try self.player.start();
}

pub fn deinit(self: *Playback) void {
    self.player.deinit();
    self.context.deinit();
    self.pcm.deinit();
}

pub fn publish(self: *Playback) void {
    const pcm = self.pcm.written();
    const accepted = self.buffer.publish(pcm);
    self.dropped += pcm.len / 4 - accepted;
    self.pcm.clearRetainingCapacity();
    self.capture.bytes = 0;
}

pub fn updateIdle(self: *Playback, now_ns: i96, produced: bool) void {
    const should_pause = self.idle.desired(now_ns, produced) orelse return;
    const result = if (should_pause) self.player.pause() else self.player.play();
    result catch |err| {
        self.idle.retry_after = now_ns + std.time.ns_per_s;
        std.log.warn("changing idle audio state: {s}", .{@errorName(err)});
        return;
    };
    self.idle.suspended = should_pause;
}
