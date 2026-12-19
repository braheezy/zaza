//! PCM handoff from the emulator to the desktop audio callback.
const std = @import("std");
const zaza = @import("libzaza");
const Buffer = @This();

pub const default_priming_samples = 1100;
const capacity = 4096;
const no_cutoff = std.math.maxInt(u64);
const Stereo = [2]i16;
const Cursor = std.atomic.Value(u32);

frames: [capacity]Stereo = undefined,
published: Cursor = Cursor.init(0),
consumed: Cursor = Cursor.init(0),
// Only the audio callback advances consumed. It applies this cutoff after a restore.
discard_before: std.atomic.Value(u64) = .init(no_cutoff),
source_rate: std.atomic.Value(u32) = .init(zaza.sample_rate),
fraction: u32 = 0,
primed: bool = false,
// Only the audio callback updates pacing. Read the totals after stopping the player.
pacing: ?Pacing = null,
priming_samples: u32 = default_priming_samples,
// The UI may change the reserve while the callback is running.
extra_frame: std.atomic.Value(bool) = .init(false),
rate: u32,
channels: usize,
volume: std.atomic.Value(u8),
muted: std.atomic.Value(bool),
filter: std.atomic.Value(@import("audio_settings.zig").Filter) = .init(.off),
// Only the callback owns the one-pole low-pass history.
history: [2]f32 = @splat(0),

/// Compensate for drift between the sound device and the emulation clock.
/// Keep about two GBA frames in reserve after filling each output request.
pub const Pacing = struct {
    const limit: f32 = @as(f32, zaza.sample_rate) / 400; // About 0.25% pitch change at most.
    filtered_error: f32 = 0,
    recovering: bool = false,
    underruns: u64 = 0,
    missing_frames: u64 = 0,
    callbacks: u64 = 0,
    queued_total: u64 = 0,

    fn rate(self: *const Pacing) u32 {
        // Drain excess samples over roughly five seconds. A shallow queue
        // produces a negative correction, so the resampler consumes less.
        const adjustment: i32 = @intFromFloat(@round(std.math.clamp(self.filtered_error / 5, -limit, limit)));
        return @intCast(@as(i32, zaza.sample_rate) + adjustment);
    }

    fn observe(self: *Pacing, remaining: u32, frames: usize, output_rate: u32, target: u32) void {
        // Smooth the sawtooth from per-frame publication over half a second.
        const weight = @min(1.0, 2.0 * @as(f32, @floatFromInt(frames)) / @as(f32, @floatFromInt(output_rate)));
        const err = @as(f32, @floatFromInt(remaining)) - @as(f32, @floatFromInt(target));
        self.filtered_error += weight * (err - self.filtered_error);
        self.callbacks += 1;
        self.queued_total += remaining;
    }
};

pub fn publish(self: *Buffer, bytes: []const u8) usize {
    std.debug.assert(bytes.len % 4 == 0);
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
    return count;
}

pub fn setSourceRate(self: *Buffer, rate: u32) void {
    if (self.source_rate.load(.monotonic) == rate) return;
    self.discardQueued();
    self.source_rate.store(rate, .release);
}

pub fn discardQueued(self: *Buffer) void {
    self.discard_before.store(self.published.load(.acquire), .release);
}

pub fn render(user_data: ?*anyopaque, output: []u8) void {
    const self: *Buffer = @ptrCast(@alignCast(user_data.?));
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
        if (self.pacing) |*p| {
            p.filtered_error = 0;
            p.recovering = false;
        }
    }
    const nominal = self.source_rate.load(.acquire);
    if (nominal == 0) return;
    const head = self.published.load(.acquire);
    const frame_size = self.channels * 2;
    const frames = output.len / frame_size;
    const pacing = if (nominal == zaza.sample_rate and self.pacing != null) &self.pacing.? else null;
    const reserve: u32 = if (pacing != null and self.extra_frame.load(.monotonic)) default_priming_samples / 2 else 0;
    const source_rate = if (pacing) |p| p.rate() else nominal;
    if (!self.primed) {
        // Double speed publishes two emulated frames per producer tick.
        var target: usize = if (nominal > zaza.sample_rate) 2 * self.priming_samples else self.priming_samples;
        if (pacing != null) {
            // PulseAudio can request a larger block on startup. Leave one
            // sample for interpolation before starting or resuming playback.
            target = @max(target + reserve, @min(capacity, (frames * source_rate + self.fraction) / self.rate + 2));
        }
        if (head -% tail < target) {
            if (pacing) |p| if (p.recovering) {
                p.missing_frames += frames;
            };
            return;
        }
        if (pacing) |p| p.recovering = false;
        self.history = @splat(0);
        self.primed = true;
    }
    const hz: f32 = switch (self.filter.load(.monotonic)) {
        .off => 0,
        .light => 8000,
        .strong => 3500,
    };
    const gain = if (hz == 0) 1 else 1 - @exp(-2 * std.math.pi * hz / @as(f32, @floatFromInt(self.rate)));
    // Consume muted audio on schedule so unmuting picks up at the current frame.
    const volume = if (self.muted.load(.monotonic)) 0 else self.volume.load(.monotonic);
    for (0..frames) |i| {
        const advance = (self.fraction + source_rate) / self.rate;
        if (head -% tail < @max(2, advance)) {
            self.primed = false;
            if (pacing) |p| {
                p.recovering = true;
                p.underruns += 1;
                p.missing_frames += frames - i;
                p.filtered_error = 0;
            }
            break;
        }
        const a = self.frames[tail % capacity];
        const b = self.frames[(tail +% 1) % capacity];
        var pair: Stereo = undefined;
        for (&pair, a, b, &self.history) |*out, first, second, *previous| {
            const delta = @as(i64, second) - first;
            const sample = first + @divTrunc(delta * self.fraction, self.rate);
            const input: f32 = @floatFromInt(sample);
            // Track the dry signal during bypass so enabling starts at the current level.
            previous.* += gain * (input - previous.*);
            const filtered: i64 = if (hz == 0) sample else @intFromFloat(@round(previous.*));
            out.* = @intCast(@divTrunc(filtered * volume, 100));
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
    if (pacing) |p| if (self.primed) {
        p.observe(head -% tail, frames, self.rate, default_priming_samples + reserve);
    };
    self.consumed.store(tail, .release);
}

test "desktop audio filter attenuates alternating samples independently and clears on discard" {
    var buffer: Buffer = .{ .rate = zaza.sample_rate, .channels = 2, .volume = .init(100), .muted = .init(false), .priming_samples = 2 };
    var input: [33 * 4]u8 = @splat(0);
    for (0..33) |i| std.mem.writeInt(i16, input[4 * i ..][0..2], if (i % 2 == 0) 12000 else -12000, .little);
    var output: [32 * 4]u8 = undefined;
    var peak: i16 = 12001;
    for (std.enums.values(@import("audio_settings.zig").Filter)) |mode| {
        buffer.filter.store(mode, .monotonic);
        try std.testing.expectEqual(33, buffer.publish(&input));
        render(&buffer, &output);
        if (mode == .off) try std.testing.expectEqualSlices(u8, input[0..output.len], &output);
        const level = std.mem.readInt(i16, output[120..122], .little);
        try std.testing.expect(level > 0 and level < peak);
        peak = level;
        try std.testing.expectEqual(0, std.mem.readInt(i16, output[122..124], .little));
        buffer.discardQueued();
    }
    @memset(&input, 0);
    _ = buffer.publish(&input);
    render(&buffer, &output);
    try std.testing.expect(std.mem.allEqual(u8, &output, 0));
}

test "desktop audio pacing corrects drift in both directions without losing frames" {
    const pcm = [_]u8{0} ** (3000 * 4);
    var output: [512 * 4]u8 = undefined;
    // Model a slow or fast producer clock, with a deep or shallow initial queue.
    for ([_]u32{ 44100, 48000 }, [_]usize{ 3000, 1200 }, [_]usize{ 32775, 32761 }) |rate, initial, incoming| {
        var buf: Buffer = .{ .rate = rate, .channels = 2, .volume = .init(100), .muted = .init(false), .pacing = .{} };
        try std.testing.expectEqual(initial, buf.publish(pcm[0 .. initial * 4]));
        var produced: usize = 0;
        for (0..3500) |i| {
            render(&buf, &output);
            const next = (i + 1) * 512 * incoming / rate;
            try std.testing.expectEqual(next - produced, buf.publish(pcm[0 .. 4 * (next - produced)]));
            produced = next;
        }
        const remaining = buf.published.load(.monotonic) -% buf.consumed.load(.monotonic);
        const queue = remaining - 512 * incoming / rate;
        try std.testing.expect(queue >= 1040 and queue <= 1160);
        try std.testing.expectEqual(0, buf.pacing.?.underruns);
        try std.testing.expectEqual(3500, buf.pacing.?.callbacks);
    }
}

test "desktop audio pacing separates startup silence from underrun and recovery" {
    var buf: Buffer = .{ .rate = zaza.sample_rate, .channels = 2, .volume = .init(100), .muted = .init(false), .pacing = .{} };
    const pcm = [_]u8{1} ** (1500 * 4);
    var output: [1200 * 4]u8 = undefined;
    const stats = &buf.pacing.?;
    _ = buf.publish(pcm[0 .. 1100 * 4]);
    render(&buf, &output);
    try std.testing.expectEqual(0, buf.consumed.load(.monotonic));
    try std.testing.expectEqual(0, stats.missing_frames);
    _ = buf.publish(pcm[0 .. 400 * 4]);
    render(&buf, &output);
    try std.testing.expectEqual(1, stats.callbacks);
    render(&buf, output[0 .. 512 * 4]);
    try std.testing.expectEqual(1, stats.underruns);
    // The resampler can stretch the remaining input. Count silence in the
    // actual output rather than assuming one output frame per source frame.
    const missing = std.mem.count(u8, output[0 .. 512 * 4], &.{0}) / 4;
    try std.testing.expect(missing > 0 and missing < 512);
    try std.testing.expectEqual(missing, stats.missing_frames);
    render(&buf, output[0 .. 512 * 4]);
    try std.testing.expectEqual(missing + 512, stats.missing_frames);
    _ = buf.publish(&pcm);
    render(&buf, output[0 .. 512 * 4]);
    try std.testing.expectEqual(1, stats.underruns);
    try std.testing.expectEqual(2, stats.callbacks);
    buf.discardQueued();
    render(&buf, &output);
    try std.testing.expectEqual(0, stats.filtered_error);
    try std.testing.expectEqual(missing + 512, stats.missing_frames);
}

test "desktop audio reserves an extra frame for a late link update and resets on exit" {
    var buf: Buffer = .{ .rate = zaza.sample_rate, .channels = 2, .volume = .init(100), .muted = .init(false), .pacing = .{} };
    const pcm = [_]u8{1} ** (550 * 4);
    var out: [500 * 4]u8 = undefined;
    buf.extra_frame.store(true, .monotonic);
    for (0..2) |_| _ = buf.publish(&pcm);
    render(&buf, &out);
    try std.testing.expect(!buf.primed);
    _ = buf.publish(&pcm);
    // The producer stalls for three device callbacks.
    for (0..3) |_| render(&buf, &out);
    try std.testing.expectEqual(0, buf.pacing.?.underruns);
    try std.testing.expectEqual(3, buf.pacing.?.callbacks);
    buf.extra_frame.store(false, .monotonic);
    buf.discardQueued();
    for (0..2) |_| _ = buf.publish(&pcm);
    render(&buf, &out);
    try std.testing.expect(buf.primed);
    try std.testing.expectEqual(4, buf.pacing.?.callbacks);
}
