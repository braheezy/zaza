//! PCM handoff from the emulator to the desktop audio callback.
const std = @import("std");
const zaza = @import("libzaza");
const Buffer = @This();

pub const Latency = @import("audio_settings.zig").Latency;
pub const default_priming_samples = Latency.balanced.samples();
// Leave room for a complete double-speed batch at the highest threshold.
const capacity = 8192;
const no_cutoff = std.math.maxInt(u64);
const Stereo = [2]i16;
const Cursor = std.atomic.Value(u32);

notification: @import("achievement_sound.zig") = .{},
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
priming_samples: Cursor = .init(default_priming_samples),
resampler: Resampler = .{},
// The UI may change the reserve while the callback is running.
extra_frame: std.atomic.Value(bool) = .init(false),
rate: u32,
channels: usize,
volume: std.atomic.Value(u8),
muted: std.atomic.Value(bool),
filter: std.atomic.Value(@import("audio_settings.zig").Filter) = .init(.off),
// Only the callback owns the one-pole low-pass history.
history: [2]f32 = @splat(0),

// A causal 24-tap Blackman-windowed sinc. Keep 23 retired samples here:
// once consumed is published the producer may overwrite their ring slots.
// The 12-sample delay keeps the lookahead independent of callback size.
const Resampler = struct {
    const radius = 12;
    const resolution = 512;
    const table = blk: {
        @setEvalBranchQuota(200000);
        var weights: [radius * resolution + 1]struct { sinc: f32, window: f32 } = undefined;
        for (&weights, 0..) |*w, i| {
            const x = std.math.pi * @as(f64, @floatFromInt(i)) / resolution;
            w.* = .{
                .sinc = if (i == 0) 1 else @floatCast(@sin(x) / x),
                .window = @floatCast(0.42 + 0.5 * @cos(x / radius) + 0.08 * @cos(2 * x / radius)),
            };
        }
        break :blk weights;
    };

    past: [32]Stereo = undefined,
    cursor: u5 = 0,

    fn reset(self: *Resampler, first: Stereo) void {
        self.past = @splat(first);
        self.cursor = 0;
    }

    fn push(self: *Resampler, frame: Stereo) void {
        self.past[self.cursor] = frame;
        self.cursor +%= 1;
    }

    fn sample(self: *const Resampler, current: Stereo, phase: u32, cutoff: u32) [2]f32 {
        var sum: [2]f32 = @splat(0);
        var total: f32 = 0;
        for (0..2 * radius) |i| {
            const offset: i32 = @as(i32, @intCast(i)) - radius;
            const distance = @abs(offset * resolution + @as(i32, @intCast(phase)));
            const scaled = (distance * cutoff + 32768) >> 16;
            const weight = table[scaled].sinc * table[distance].window;
            const frame = if (i == 0) current else self.past[self.cursor -% @as(u5, @intCast(i))];
            inline for (0..2) |ch| sum[ch] += weight * @as(f32, @floatFromInt(frame[ch]));
            total += weight;
        }
        // Normalize each fractional phase to preserve a constant signal.
        return .{ sum[0] / total, sum[1] / total };
    }
};

/// Compensate for drift between the sound device and the emulation clock.
/// Target the selected reserve after filling each output request.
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

pub fn setLatency(self: *Buffer, latency: Latency) void {
    const samples = latency.samples();
    if (self.priming_samples.swap(samples, .monotonic) != samples) self.discardQueued();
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
    // Notifications also play while the emulator is paused or priming.
    const volume = if (self.muted.load(.monotonic)) 0 else self.volume.load(.monotonic);
    defer self.notification.mix(output, self.rate, self.channels, volume);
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
    const priming = self.priming_samples.load(.monotonic);
    const source_rate = if (pacing) |p| p.rate() else nominal;
    if (!self.primed) {
        // Double speed publishes two emulated frames per producer tick.
        var target: usize = if (nominal > zaza.sample_rate) 2 * priming else priming;
        if (pacing != null) {
            // PulseAudio can request a larger block on startup. Leave one
            // sample in reserve before starting or resuming playback.
            target = @max(target + reserve, @min(capacity, (frames * source_rate + self.fraction) / self.rate + 2));
        }
        if (head -% tail < target) {
            if (pacing) |p| if (p.recovering) {
                p.missing_frames += frames;
            };
            return;
        }
        if (pacing) |p| p.recovering = false;
        self.resampler.reset(self.frames[tail % capacity]);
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
    // Keep the filter engaged across small pacing corrections at native rate.
    const bypass = pacing == null and nominal == self.rate;
    // Q16 ratio contracts the passband when downsampling, including 2x speed.
    const filter_cutoff: u32 = @intCast(@min(65536, (@as(u64, self.rate) << 16) / source_rate));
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
        const current = self.frames[tail % capacity];
        const inputs: [2]f32 = if (bypass)
            .{ @floatFromInt(current[0]), @floatFromInt(current[1]) }
        else
            self.resampler.sample(current, @intCast((@as(u64, self.fraction) * Resampler.resolution + self.rate / 2) / self.rate), filter_cutoff);
        var pair: Stereo = undefined;
        for (&pair, inputs, &self.history) |*out, input, *previous| {
            // Track the dry signal during bypass so enabling starts at the current level.
            previous.* += gain * (input - previous.*);
            // A band-limited reconstruction can overshoot full-scale PCM.
            const level = (if (hz == 0) input else previous.*) * @as(f32, @floatFromInt(volume)) / 100;
            out.* = @intFromFloat(@round(std.math.clamp(level, -32768, 32767)));
        }
        const offset = i * frame_size;
        if (self.channels == 1) {
            const mono: i16 = @intCast(@divTrunc(@as(i32, pair[0]) + pair[1], 2));
            std.mem.writeInt(i16, output[offset..][0..2], mono, .little);
        } else {
            std.mem.writeInt(i16, output[offset..][0..2], pair[0], .little);
            std.mem.writeInt(i16, output[offset + 2 ..][0..2], pair[1], .little);
        }
        if (!bypass) {
            for (0..advance) |n| self.resampler.push(self.frames[(tail +% @as(u32, @intCast(n))) % capacity]);
        }
        tail +%= advance;
        self.fraction = (self.fraction + source_rate) % self.rate;
    }
    if (pacing) |p| if (self.primed) {
        p.observe(head -% tail, frames, self.rate, priming + reserve);
    };
    self.consumed.store(tail, .release);
}

test "desktop audio filter attenuates alternating samples independently and clears on discard" {
    var buffer: Buffer = .{ .rate = zaza.sample_rate, .channels = 2, .volume = .init(100), .muted = .init(false), .priming_samples = .init(2) };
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

test "desktop audio latency changes re-prime once and clear the sinc history" {
    var buffer: Buffer = .{ .rate = 48000, .channels = 2, .volume = .init(100), .muted = .init(false) };
    var input: [1800 * 4]u8 = @splat(42);
    var output: [128 * 4]u8 = undefined;
    buffer.setLatency(.low);
    try std.testing.expectEqual(800, buffer.publish(input[0 .. 800 * 4]));
    render(&buffer, &output);
    try std.testing.expect(std.mem.allEqual(u8, &output, 42));

    buffer.setLatency(.high);
    @memset(&input, 0);
    try std.testing.expectEqual(1799, buffer.publish(input[4..]));
    render(&buffer, &output);
    try std.testing.expect(!buffer.primed);
    buffer.setLatency(.high);
    try std.testing.expectEqual(1, buffer.publish(input[0..4]));
    render(&buffer, &output);
    try std.testing.expect(buffer.primed);
    try std.testing.expect(std.mem.allEqual(u8, &output, 0));
}

test "desktop audio double speed rejects frequencies above output Nyquist across callbacks" {
    var buffer: Buffer = .{ .rate = 44100, .channels = 2, .volume = .init(100), .muted = .init(false) };
    buffer.setSourceRate(2 * zaza.sample_rate);
    var input: [2400 * 4]u8 = @splat(0);
    for (0..2400) |i| std.mem.writeInt(i16, input[4 * i ..][0..2], if (i % 2 == 0) 20000 else -20000, .little);
    try std.testing.expectEqual(2400, buffer.publish(&input));
    var output: [256 * 4]u8 = undefined;
    render(&buffer, output[0 .. 48 * 4]);
    try std.testing.expect(std.mem.readInt(i16, output[0..2], .little) > 19000);
    render(&buffer, &output);
    try std.testing.expect(buffer.primed);
    for (0..256) |i| {
        try std.testing.expect(@abs(std.mem.readInt(i16, output[4 * i ..][0..2], .little)) < 100);
        try std.testing.expectEqual(0, std.mem.readInt(i16, output[4 * i + 2 ..][0..2], .little));
    }
}

test "desktop audio RetroAchievements chime respects mute and works while paused" {
    var buffer: Buffer = .{ .rate = 48000, .channels = 2, .volume = .init(100), .muted = .init(false) };
    defer buffer.notification.deinit();
    buffer.setSourceRate(0);
    var output: [1024]u8 = undefined;
    try buffer.notification.play(&.{}, false);
    render(&buffer, &output);
    try std.testing.expect(!std.mem.allEqual(u8, &output, 0));
    buffer.muted.store(true, .release);
    render(&buffer, &output);
    try std.testing.expect(std.mem.allEqual(u8, &output, 0));
    buffer.muted.store(false, .release);
    try buffer.notification.play(&.{ .mode = .off }, false);
    render(&buffer, &output);
    try std.testing.expect(std.mem.allEqual(u8, &output, 0));
}
