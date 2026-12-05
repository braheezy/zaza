// Single producer (emulation thread), single consumer (Mach audio callback).
const std = @import("std");
const zaza = @import("libzaza");
const sysaudio = @import("mach").sysaudio;
const Outputs = @import("macos_audio_outputs.zig");
const Playback = @This();

const capacity = 4096;
const no_cutoff = std.math.maxInt(u64);
const Stereo = [2]i16;
const Cursor = std.atomic.Value(u32);

format: Outputs.Format,
context: sysaudio.Context,
player: sysaudio.Player,
pcm: std.Io.Writer.Allocating,
capture: zaza.AudioCapture,
frames: [capacity]Stereo = undefined,
published: Cursor = Cursor.init(0),
consumed: Cursor = Cursor.init(0),
// Only the audio callback advances consumed. It applies this cutoff after a restore.
discard_before: std.atomic.Value(u64) = .init(no_cutoff),
source_rate: std.atomic.Value(u32) = .init(zaza.sample_rate),
fraction: u32 = 0,
primed: bool = false,
rate: u32,
channels: usize,
volume: std.atomic.Value(u8),
muted: std.atomic.Value(bool),

// The callback retains this address until player.deinit stops the stream.
pub fn init(self: *Playback, allocator: std.mem.Allocator, settings: @import("audio_settings.zig")) !void {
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
    var player = try context.createPlayer(device, render, .{
        .format = .i16,
        .sample_rate = device.sample_rate.max,
        .user_data = self,
    });
    errdefer player.deinit();
    self.* = .{
        .format = format,
        .context = context,
        .player = player,
        .pcm = .init(allocator),
        .capture = .{ .writer = &self.pcm.writer, .muted_channels = settings.muted_channels },
        .rate = player.sampleRate(),
        .channels = player.channels().len,
        .volume = .init(settings.volume),
        .muted = .init(settings.muted),
    };
    try self.player.start();
}

pub fn deinit(self: *Playback) void {
    self.player.deinit();
    self.context.deinit();
    self.pcm.deinit();
}

pub fn publish(self: *Playback) void {
    const bytes = self.pcm.written();
    const head = self.published.load(.monotonic);
    const tail = self.consumed.load(.acquire);
    const count = @min(bytes.len / 4, capacity - (head -% tail));
    for (0..count) |i| {
        self.frames[(head +% @as(u32, @intCast(i))) % capacity] = .{
            std.mem.readInt(i16, bytes[i * 4 ..][0..2], .little),
            std.mem.readInt(i16, bytes[i * 4 + 2 ..][0..2], .little),
        };
    }
    self.published.store(head +% @as(u32, @intCast(count)), .release);
    self.pcm.clearRetainingCapacity();
    self.capture.bytes = 0;
}

pub fn setSourceRate(self: *Playback, rate: u32) void {
    if (self.source_rate.load(.monotonic) == rate) return;
    self.discardQueued();
    self.source_rate.store(rate, .release);
}

pub fn discardQueued(self: *Playback) void {
    self.discard_before.store(self.published.load(.acquire), .release);
}

fn render(user_data: ?*anyopaque, output: []u8) void {
    const self: *Playback = @ptrCast(@alignCast(user_data.?));
    @memset(output, 0);
    const cutoff = self.discard_before.swap(no_cutoff, .acq_rel);
    var tail = self.consumed.load(.monotonic);
    if (cutoff != no_cutoff) {
        const cursor: u32 = @intCast(cutoff);
        if (cursor -% tail <= capacity) {
            tail = cursor;
            self.consumed.store(tail, .release);
        }
        self.primed = false;
        self.fraction = 0;
    }
    const source_rate = self.source_rate.load(.acquire);
    if (source_rate == 0) return;
    const head = self.published.load(.acquire);
    // Accumulate two video frames of source audio after startup or an underrun.
    if (!self.primed and head -% tail < (if (source_rate > zaza.sample_rate) @as(u32, 2200) else 1100)) return;
    self.primed = true;
    // Consume muted audio on schedule so unmuting picks up at the current frame.
    const volume = if (self.muted.load(.monotonic)) 0 else self.volume.load(.monotonic);
    const frame_size = self.channels * 2;
    for (0..output.len / frame_size) |i| {
        const advance = (self.fraction + source_rate) / self.rate;
        if (head -% tail < @max(2, advance)) {
            self.primed = false;
            break;
        }
        const a = self.frames[tail % capacity];
        const b = self.frames[(tail +% 1) % capacity];
        var pair: Stereo = undefined;
        for (&pair, a, b) |*out, first, second| {
            const delta = @as(i64, second) - first;
            const sample = first + @divTrunc(delta * self.fraction, self.rate);
            out.* = @intCast(@divTrunc(sample * volume, 100));
        }
        const offset = i * frame_size;
        if (self.channels == 1) {
            const mono: i16 = @intCast(@divTrunc(@as(i32, pair[0]) + pair[1], 2));
            std.mem.writeInt(i16, output[offset..][0..2], mono, .little);
        } else {
            std.mem.writeInt(i16, output[offset..][0..2], pair[0], .little);
            std.mem.writeInt(i16, output[offset + 2 ..][0..2], pair[1], .little);
        }
        tail +%= advance;
        self.fraction = (self.fraction + source_rate) % self.rate;
    }
    self.consumed.store(tail, .release);
}
